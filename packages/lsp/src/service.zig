//! LSP service:管理多个 client(按 server_id+root 缓存)+ broken-set + delta baseline + idle-reap
//! (对齐 hermes manager.py 的 LSPService)。被动诊断入口:snapshotBaseline(写前)/ getDiagnostics(写后)。
//!
//! **delta**:v1 = 当前诊断 − baseline(按 diagKey 去重),然后 roll baseline forward。range_shift 行移
//! 校正(编辑插删行导致下游诊断行号偏移误判"新")列为后续精化(hermes range_shift.py),v1 先不做——
//! 多行编辑会略微多报,但不漏报、不崩。
//!
//! **broken-set**:spawn/init 失败的 (server_id, root) 永不重试(本进程内)。gate + spawn 都查。
//! **idle-reap**:后台线程每 30s 扫,关闭 idle > IDLE_TIMEOUT 的 client(hermes 只写不读 _last_used,
//! 这里真做)。
//! **graceful degradation**:任何失败 → 无诊断(空串),绝不 fail 调用方(Edit 写入)。
//!
//! **已知取舍(非精确 delta,登记)**:
//!  - 冷启动误报(Linus #3):大仓首次 spawn(rust-analyzer/gopls 建索引)8s baseline 窗口内诊断
//!    出不完 → baseline 偏空 → 写后 delta 把文件**存量**错误误算成"本次编辑引入"。warm server(zls
//!    /pyright ~1s)无此问题;冷启动仅首编辑一次,之后 client 缓存 warm。best-effort 可接受,不漏报。
//!  - per-edit 延迟税(Linus #4):gated 仓里 Edit/Write 在盘写**后**串行等
//!    snapshotBaseline(≤8s)+getDiagnostics(≤6s);盘写本身不被阻塞(安全第一)。可被 abort 打断。
//!    某 path 的等待超时未发布 → client 记它静默,之后该 path(从未发布过诊断的 server 则全部
//!    path)不再等,直到 server 为它发布诊断;静默 server 只付一次 ≤8s(#669)。
const std = @import("std");
const time = @import("metacodes-base").util.time;
const pfs = @import("platform").fs;
const exe_lookup = @import("platform").exe_lookup;
const sync = @import("platform").sync;
const client_mod = @import("client.zig");
const servers = @import("servers.zig");
const workspace = @import("workspace.zig");
const reporter = @import("reporter.zig");
const capability = @import("capability.zig");
const transport = @import("transport.zig");
const log = @import("metacodes-base").util.log;

const Client = client_mod.Client;

const BASELINE_WAIT_MS: u64 = 8_000;
const DIAGNOSTICS_WAIT_MS: u64 = 6_000;

pub const DiagnosticsWaits = struct {
    baseline_ms: u64 = BASELINE_WAIT_MS,
    after_write_ms: u64 = DIAGNOSTICS_WAIT_MS,
};
const IDLE_TIMEOUT_MS: u64 = 10 * 60 * 1000; // 10 分钟
const REAP_INTERVAL_MS: u64 = 30 * 1000;
/// 同时存活的 LSP client 硬上限:root 解析按 marker 上溯(C 项目每子目录 Makefile / JS monorepo
/// 每包 package.json 各解析出一个 root),10 分钟 idle 窗口内可堆出十几个重量级 server
/// (clangd --background-index / rust-analyzer 各吃几百 MB)。超限拒 spawn 走已有返空降级。
pub const MAX_LSP_CLIENTS: usize = 6;

/// documentSymbol 的三态结果。见 `lsp/capability.zig` 的病理说明:把"能力缺失"和"真的没符号"
/// 压成同一个空列表,是 issue #17 的直接成因。
pub const SymbolFetch = union(enum) {
    /// 能力在位。`items` 可以为空——那才是真正的"这个文件没有符号"。
    ok: client_mod.LspSymbols,
    /// 能力缺失。Service 只产 `no_server_for_language` / `outside_workspace` /
    /// `server_not_installed` / `server_unavailable` 四种。
    unavailable: capability.Unavailable,
};

/// baseline:某 path 上次的诊断集(owned),供 delta 去重。
const Baseline = struct {
    arena: std.heap.ArenaAllocator,
    keys: std.StringHashMap(void), // diagKey 集合(借 arena)
    fn deinit(self: *Baseline) void {
        self.keys.deinit();
        self.arena.deinit();
    }
};

const ClientEntry = struct {
    client: *Client,
    last_used_ms: i64,
};

pub const Service = struct {
    allocator: std.mem.Allocator,
    cwd: []const u8, // owned;git workspace 门用
    retired_cwds: std.ArrayList([]const u8) = .empty,
    abort: ?transport.AbortCheck = null, // M2:透传给每个 client 的等待,Ctrl+C 可中断
    waits: DiagnosticsWaits = .{},

    mutex: sync.Mutex = .{},
    reaper_cond: sync.Condition = .{}, // reaper 间隔等待,shutdown 立即唤醒
    clients: std.StringHashMap(ClientEntry), // key="server_id\x00root"(owned)
    broken: std.StringHashMap(void), // key 同上(owned);永久
    /// 正在 spawn(已通过 cap 检查、尚未 put 进 clients)的预留数。mutex 保护。
    /// cap 判定用 count()+spawning,堵"spawn 无锁窗口内不同 key 并发冲破上限"的 TOCTOU。
    spawning: usize = 0,
    baselines: std.StringHashMap(Baseline), // path(owned) → baseline

    reaper: ?std.Thread = null,
    stop: bool = false,

    /// **allocator 必须线程安全**:`reaperLoop` 在后台线程上用它 alloc/free(收割 idle client 时
    /// 的两个临时 ArrayList + free client key),与调用方线程的分配并发。
    ///
    /// 生产传的是 App 的 arena,**这满足要求**(核对过 Zig 0.16 std:`ArenaAllocator` 文档写明
    /// "threadsafe, given that child_allocator is threadsafe",`end_index` 走 `@atomicLoad` +
    /// `@cmpxchgStrong`;`std.process.Init` 的 arena 后端是 `page_allocator`)。别照着旧笔记
    /// 把它改成 c_allocator——那条"arena 非线程安全"的说法对 0.16 已经不成立。
    pub fn create(allocator: std.mem.Allocator, cwd: []const u8, abort: ?transport.AbortCheck) !*Service {
        const self = try allocator.create(Service);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .cwd = try allocator.dupe(u8, cwd),
            .abort = abort,
            .clients = std.StringHashMap(ClientEntry).init(allocator),
            .broken = std.StringHashMap(void).init(allocator),
            .baselines = std.StringHashMap(Baseline).init(allocator),
        };
        self.reaper = @import("platform").thread.spawn(.full, reaperLoop, .{self}) catch null;
        return self;
    }

    fn lock(self: *Service) void {
        _ = self.mutex.lock();
    }
    fn unlock(self: *Service) void {
        _ = self.mutex.unlock();
    }

    /// resolve 的结果。**为什么不是 `?T`**:两种 null 的含义完全不同(该语言压根没 server /
    /// 文件不在 workspace),压成一个 null 就是 issue #17 那类"三态挤两态"的起点。
    const Resolution = union(enum) {
        ok: struct {
            def: *const servers.ServerDef,
            server_root: []const u8, // 写进 caller 的 root_buf
        },
        /// 该扩展名没有注册 server。
        no_server,
        /// 不在 git 仓,或解析不出 server root → 按设计不启动。
        outside_workspace,
    };

    pub fn setCwd(self: *Service, new_cwd: []const u8) !void {
        const owned = try self.allocator.dupe(u8, new_cwd);
        errdefer self.allocator.free(owned);
        self.lock();
        defer self.unlock();
        try self.retired_cwds.append(self.allocator, self.cwd);
        self.cwd = owned;
    }

    /// 该文件是否应启动 LSP:git workspace 内 + 有对应 server。
    fn resolve(self: *Service, path: []const u8, git_buf: []u8, root_buf: []u8) Resolution {
        const def = servers.findServerForFile(path) orelse return .no_server;
        self.lock();
        const cwd = self.cwd;
        self.unlock();
        const wsr = workspace.resolveWorkspaceForFile(path, cwd, git_buf);
        if (!wsr.gated_in) return .outside_workspace; // 不在 git 仓 → 不启动
        const server_root = servers.resolveServerRoot(def, path, wsr.root, root_buf) orelse
            return .outside_workspace;
        return .{ .ok = .{ .def = def, .server_root = server_root } };
    }

    fn clientKey(self: *Service, server_id: []const u8, root: []const u8) ![]u8 {
        return std.fmt.allocPrint(self.allocator, "{s}\x00{s}", .{ server_id, root });
    }

    /// 取或 spawn client(缓存 by server_id+root)。broken → null。spawn/init 失败 → 标 broken + null。
    fn getOrSpawn(self: *Service, def: *const servers.ServerDef, root: []const u8) ?*Client {
        const key = self.clientKey(def.server_id, root) catch return null;
        defer self.allocator.free(key);

        self.lock();
        if (self.broken.contains(key)) {
            self.unlock();
            return null;
        }
        if (self.clients.getEntry(key)) |e| {
            e.value_ptr.last_used_ms = nowMs();
            const c = e.value_ptr.client;
            self.unlock();
            return c;
        }
        // 数量上限:已满 → 不 spawn(**不标 broken**:idle reaper 腾位后同 key 还能再来)。
        // **spawning 预留计数堵 TOCTOU**:spawn 期间无锁(最长 12s),不同 key 的并发 caller
        // 都会通过裸 count() 检查 → cap 被冲破。预留后 defer 归还(成功路径 put 进 map 后归还,
        // 瞬时双计只会保守拒绝,不会超限)。
        if (self.clients.count() + self.spawning >= MAX_LSP_CLIENTS) {
            self.unlock();
            log.warn("lsp", "client limit reached ({d}), skipping spawn for {s}", .{ @as(usize, MAX_LSP_CLIENTS), def.server_id });
            return null;
        }
        self.spawning += 1;
        self.unlock();
        defer {
            self.lock();
            self.spawning -= 1;
            self.unlock();
        }

        var bin_buf: [exe_lookup.max_exe_path_bytes]u8 = undefined;
        const bin = switch (servers.resolveBinary(def.binary, &bin_buf)) {
            .launchable => |found| found,
            .unsupported_wrapper, .not_found => {
                self.markBroken(key);
                return null;
            },
        };

        // 构造 argv(binary + args,null 结尾)。
        var argv_store = std.ArrayList(?[*:0]const u8).empty;
        defer {
            for (argv_store.items) |a| if (a) |p| self.allocator.free(std.mem.span(p));
            argv_store.deinit(self.allocator);
        }
        const bin_z = self.allocator.dupeZ(u8, bin) catch {
            self.markBroken(key);
            return null;
        };
        argv_store.append(self.allocator, bin_z.ptr) catch {
            self.allocator.free(bin_z); // append 失败:bin_z 未进 store,手动 free(对齐下方 def.args 循环)
            self.markBroken(key);
            return null;
        };
        for (def.args) |arg| {
            const z = self.allocator.dupeZ(u8, arg) catch {
                self.markBroken(key);
                return null;
            };
            argv_store.append(self.allocator, z.ptr) catch {
                self.allocator.free(z);
                self.markBroken(key);
                return null;
            };
        }
        argv_store.append(self.allocator, null) catch {
            self.markBroken(key);
            return null;
        };

        const cl = Client.create(self.allocator, argv_store.items, def.seed_first_push, self.abort) catch {
            self.markBroken(key);
            return null;
        };
        // initialize(root → file:// URI)。失败 → shutdown + broken。
        const root_uri = client_mod.pathToUri(self.allocator, root) catch {
            cl.shutdown();
            self.markBroken(key);
            return null;
        };
        defer self.allocator.free(root_uri);
        cl.initialize(root_uri) catch {
            cl.shutdown();
            self.markBroken(key);
            return null;
        };

        // 缓存(key owned 转给 map)。
        const owned_key = self.allocator.dupe(u8, key) catch {
            cl.shutdown();
            return null;
        };
        self.lock();
        // double-check(Linus #1):getOrSpawn 是 check-then-spawn,spawn 期间(无锁,最长 12s)
        // 别的 caller 可能已抢先 put 同 key。getOrPut 命中已存在 → 我们这个 client 多余,shutdown
        // 它复用缓存里那个,杜绝孤儿 language server 进程 + fd 泄漏。今天单 caller 不可达,但
        // roadmap 要把 lsp 透传进 subagent(并发),这里必须提前修死。
        const gop = self.clients.getOrPut(owned_key) catch {
            self.unlock();
            self.allocator.free(owned_key);
            cl.shutdown();
            return null;
        };
        if (gop.found_existing) {
            const existing = gop.value_ptr.client; // unlock 前快照(value_ptr 释锁后可能失效)
            gop.value_ptr.last_used_ms = nowMs();
            self.unlock();
            self.allocator.free(owned_key); // 被抢先:owned_key 未被 map 采用,free
            cl.shutdown(); // 关掉我们多余 spawn 的那个
            return existing;
        }
        gop.value_ptr.* = .{ .client = cl, .last_used_ms = nowMs() }; // owned_key 已转给 map,不 free
        self.unlock();
        return cl;
    }

    fn markBroken(self: *Service, key: []const u8) void {
        const k = self.allocator.dupe(u8, key) catch return;
        self.lock();
        self.broken.put(k, {}) catch self.allocator.free(k);
        self.unlock();
    }

    /// 写前快照 baseline:open 文件 + 等诊断 + 存为 baseline(供后续 delta 去重)。best-effort。
    pub fn snapshotBaseline(self: *Service, path: []const u8, text: []const u8) void {
        var git_buf: [std.fs.max_path_bytes]u8 = undefined;
        var root_buf: [std.fs.max_path_bytes]u8 = undefined;
        const r = switch (self.resolve(path, &git_buf, &root_buf)) {
            .ok => |o| o,
            .no_server, .outside_workspace => return,
        };
        const cl = self.getOrSpawn(r.def, r.server_root) orelse return;
        const ver = cl.openFile(path, text) catch return;
        _ = cl.waitForDiagnostics(path, ver, self.waits.baseline_ms);
        self.storeBaseline(path, cl);
    }

    /// 写后取 delta 诊断,格式化成 `<diagnostics>` 块(owned;无诊断/未 gate → 空串)。best-effort。
    pub fn getDiagnostics(self: *Service, alloc: std.mem.Allocator, path: []const u8, text: []const u8) []u8 {
        return self.getDiagnosticsInner(alloc, path, text) catch alloc.dupe(u8, "") catch "";
    }

    fn getDiagnosticsInner(self: *Service, alloc: std.mem.Allocator, path: []const u8, text: []const u8) ![]u8 {
        // LSP 子系统保持自包含(不 import core/util,test:lsp 隔离可编)。observability 由集成层
        // (app/edit)负责;此处失败静默返空(graceful degradation)。
        var git_buf: [std.fs.max_path_bytes]u8 = undefined;
        var root_buf: [std.fs.max_path_bytes]u8 = undefined;
        const r = switch (self.resolve(path, &git_buf, &root_buf)) {
            .ok => |o| o,
            .no_server, .outside_workspace => return alloc.dupe(u8, ""),
        };
        const cl = self.getOrSpawn(r.def, r.server_root) orelse return alloc.dupe(u8, "");
        const ver = cl.openFile(path, text) catch return alloc.dupe(u8, "");
        _ = cl.waitForDiagnostics(path, ver, self.waits.after_write_ms);

        const diags = try cl.diagnosticsFor(alloc, path);
        defer client_mod.freeDiags(alloc, diags);

        // delta:滤掉 baseline 已有的(按 diagKey)。
        var new_diags = std.ArrayList(reporter.Diagnostic).empty;
        defer new_diags.deinit(alloc);
        self.lock();
        const base = self.baselines.get(path);
        for (diags) |d| {
            var kbuf: [512]u8 = undefined;
            const k = diagKey(&kbuf, d);
            const in_base = if (base) |b| b.keys.contains(k) else false;
            if (!in_base) new_diags.append(alloc, d) catch {};
        }
        self.unlock();

        const out = try reporter.reportForFile(alloc, path, new_diags.items, &reporter.DEFAULT_SEVERITIES);
        errdefer alloc.free(out);
        const capped = try reporter.truncate(alloc, out);
        alloc.free(out);

        // roll baseline forward:当前全量存为新 baseline(下次 delta 相对此)。
        self.storeBaseline(path, cl);
        return capped;
    }

    /// 取文件符号(documentSymbol,替 tree-sitter 供 CodeMap/FindSymbol/Read-outline)的**三态**结果。
    ///
    /// `.ok` = 能力在位,`items` 就是 server 报的真实符号集(**可以为空 = 该文件确实没符号**);
    /// `.unavailable` = 能力缺失,调用方必须把原因讲出来,不得当成"查无定义"(issue #17)。
    /// text = 文件当前全文(先 didOpen/didChange 同步给 server 再请求)。gpa 拥有返回 arena。
    pub fn fetchSymbols(self: *Service, gpa: std.mem.Allocator, path: []const u8, text: []const u8) SymbolFetch {
        var git_buf: [std.fs.max_path_bytes]u8 = undefined;
        var root_buf: [std.fs.max_path_bytes]u8 = undefined;
        const r = switch (self.resolve(path, &git_buf, &root_buf)) {
            .ok => |o| o,
            .no_server => return .{ .unavailable = .{ .reason = .no_server_for_language } },
            .outside_workspace => return .{ .unavailable = .{ .reason = .outside_workspace } },
        };
        const cl = self.getOrSpawn(r.def, r.server_root) orelse {
            var bin_buf: [exe_lookup.max_exe_path_bytes]u8 = undefined;
            return .{ .unavailable = switch (servers.binaryStatus(r.def, &bin_buf)) {
                .launchable => .{ .reason = .server_unavailable, .detail = r.def.server_id },
                .unsupported_wrapper => .{ .reason = .unsupported_windows_wrapper, .detail = r.def.binary },
                .not_found => .{ .reason = .server_not_installed, .detail = r.def.binary },
            } };
        };
        // 同步文档 → server 有 overlay。失败=server 侧异常,不是"没符号"。
        _ = cl.openFile(path, text) catch
            return .{ .unavailable = .{ .reason = .server_unavailable, .detail = r.def.server_id } };
        const syms = cl.documentSymbol(gpa, path) catch
            return .{ .unavailable = .{ .reason = .server_unavailable, .detail = r.def.server_id } };
        return .{ .ok = syms };
    }

    /// 存 path 的当前诊断为 baseline(diagKey 集合)。持锁内替换旧的。
    fn storeBaseline(self: *Service, path: []const u8, cl: *Client) void {
        const diags = cl.diagnosticsFor(self.allocator, path) catch return;
        defer client_mod.freeDiags(self.allocator, diags);

        var arena = std.heap.ArenaAllocator.init(self.allocator);
        const aa = arena.allocator();
        var keys = std.StringHashMap(void).init(self.allocator);
        for (diags) |d| {
            var kbuf: [512]u8 = undefined;
            const k = diagKey(&kbuf, d);
            const owned = aa.dupe(u8, k) catch continue;
            keys.put(owned, {}) catch {};
        }
        var bl = Baseline{ .arena = arena, .keys = keys };

        self.lock();
        defer self.unlock();
        if (self.baselines.getEntry(path)) |e| {
            e.value_ptr.deinit();
            e.value_ptr.* = bl;
        } else {
            const pk = self.allocator.dupe(u8, path) catch {
                bl.deinit();
                return;
            };
            self.baselines.put(pk, bl) catch {
                self.allocator.free(pk);
                bl.deinit();
            };
        }
    }

    // ── idle-reap ──────────────────────────────────────────────────────────
    fn reaperLoop(self: *Service) void {
        while (true) {
            // 等 REAP_INTERVAL 或被 shutdown 立即唤醒(cond timedwait,非 nanosleep——否则 shutdown
            // 要等满一个 30s 周期,join 阻塞)。
            self.lock();
            while (!self.stop) {
                // 相对超时：被 shutdown signal 唤醒(true)→重查 !self.stop 退出；超时(false)→做一轮 reap。
                if (!self.reaper_cond.timedWait(&self.mutex, REAP_INTERVAL_MS * std.time.ns_per_ms)) break;
            }
            if (self.stop) {
                self.unlock();
                return;
            }
            const now = nowMs();
            // 收集 idle 的 key(避免遍历时改 map)。
            var to_reap = std.ArrayList([]const u8).empty;
            defer to_reap.deinit(self.allocator);
            var it = self.clients.iterator();
            while (it.next()) |e| {
                if (now - e.value_ptr.last_used_ms > IDLE_TIMEOUT_MS) {
                    to_reap.append(self.allocator, e.key_ptr.*) catch {};
                }
            }
            // 逐个移除 + shutdown(shutdown 在锁外做,避免长持锁)。
            var reaped = std.ArrayList(*Client).empty;
            defer reaped.deinit(self.allocator);
            for (to_reap.items) |k| {
                if (self.clients.fetchRemove(k)) |kv| {
                    self.allocator.free(kv.key);
                    reaped.append(self.allocator, kv.value.client) catch {};
                }
            }
            self.unlock();
            for (reaped.items) |c| c.shutdown();
        }
    }

    pub fn shutdown(self: *Service) void {
        self.lock();
        self.stop = true;
        _ = self.reaper_cond.broadcast(); // 立即唤醒 reaper(不等满 30s 周期)
        self.unlock();
        if (self.reaper) |t| t.join();

        var it = self.clients.iterator();
        while (it.next()) |e| {
            self.allocator.free(e.key_ptr.*);
            e.value_ptr.client.shutdown();
        }
        self.clients.deinit();
        var bit = self.broken.keyIterator();
        while (bit.next()) |k| self.allocator.free(k.*);
        self.broken.deinit();
        var blit = self.baselines.iterator();
        while (blit.next()) |e| {
            self.allocator.free(e.key_ptr.*);
            e.value_ptr.deinit();
        }
        self.baselines.deinit();
        for (self.retired_cwds.items) |old| self.allocator.free(old);
        self.retired_cwds.deinit(self.allocator);
        self.allocator.free(self.cwd);
        const a = self.allocator;
        a.destroy(self);
    }
};

/// diagKey:severity|line:col-endline:endcol|code|source|message(唯一标识一条诊断,供 delta 去重)。
fn diagKey(buf: []u8, d: reporter.Diagnostic) []const u8 {
    return std.fmt.bufPrint(buf, "{d}|{d}:{d}-{d}:{d}|{s}|{s}|{s}", .{
        @intFromEnum(d.severity), d.line, d.col, d.end_line, d.end_col, d.code, d.source, d.message,
    }) catch buf[0..0];
}

fn nowMs() i64 {
    return time.nowMs(); // 可移植 monotonic 毫秒(util/time)
}

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;

test "diagKey: 唯一 + 稳定" {
    var b1: [512]u8 = undefined;
    var b2: [512]u8 = undefined;
    const d1 = reporter.Diagnostic{ .severity = .err, .line = 1, .col = 2, .end_line = 1, .end_col = 5, .message = "m", .code = "C", .source = "s" };
    const d2 = reporter.Diagnostic{ .severity = .err, .line = 1, .col = 2, .end_line = 1, .end_col = 5, .message = "m", .code = "C", .source = "s" };
    const d3 = reporter.Diagnostic{ .severity = .err, .line = 9, .col = 2, .end_line = 1, .end_col = 5, .message = "m", .code = "C", .source = "s" };
    try testing.expectEqualStrings(diagKey(&b1, d1), diagKey(&b2, d2)); // 同 → 同 key
    try testing.expect(!std.mem.eql(u8, diagKey(&b1, d1), diagKey(&b2, d3))); // 异行 → 异 key
}

test "Service: 无 git workspace → getDiagnostics 空串(graceful gate)" {
    const a = testing.allocator;
    var svc = try Service.create(a, "/nonexistent_xyz_cwd", null);
    defer svc.shutdown();
    // 文件不在 git 仓 → gate off → 空串,不崩不 spawn。
    const d = svc.getDiagnostics(a, "/nonexistent_xyz_cwd/foo.py", "x = 1\n");
    defer a.free(d);
    try testing.expectEqualStrings("", d);
}

test "Service: MAX_LSP_CLIENTS 满 → getOrSpawn 拒绝(返 null,不标 broken)" {
    const a = testing.allocator;
    var svc = try Service.create(a, "/nonexistent_xyz_cwd", null);
    defer svc.shutdown();
    // 填满 clients 表(dummy entry:client=undefined,断言后手动摘除,绝不让 shutdown 碰它)。
    var i: usize = 0;
    while (i < MAX_LSP_CLIENTS) : (i += 1) {
        const key = try std.fmt.allocPrint(a, "dummy{d}\x00/r", .{i});
        try svc.clients.put(key, .{ .client = undefined, .last_used_ms = nowMs() });
    }
    const def = &servers.SERVERS[0];
    // 满员:cap 检查在 binary 解析之前 → 无论 def 二进制是否安装都直接 null。
    try testing.expect(svc.getOrSpawn(def, "/tmp") == null);
    // 不标 broken(reaper 腾位后同 key 还能 spawn)。
    try testing.expectEqual(@as(usize, 0), svc.broken.count());
    // 摘除 dummy(free key,client 是 undefined 不能被 shutdown 触碰)。
    var it = svc.clients.iterator();
    while (it.next()) |e| a.free(e.key_ptr.*);
    svc.clients.clearRetainingCapacity();
}

fn mkdirZ(path: []const u8) void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const z = std.fmt.bufPrintZ(&buf, "{s}", .{path}) catch return;
    _ = pfs.mkdir(z.ptr, 0o755);
}
fn writeFileZ(path: []const u8, content: []const u8) void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const z = std.fmt.bufPrintZ(&buf, "{s}", .{path}) catch return;
    const fd = pfs.open(z.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o644));
    if (fd < 0) return;
    defer _ = pfs.close(fd);
    _ = pfs.write(fd, content[0..content.len]);
}

test "Service e2e: 真 zls 报类型错误的 delta 诊断(需装 zls)" {
    const a = testing.allocator;
    var zbuf: [std.fs.max_path_bytes]u8 = undefined;
    // POSIX 专属测试脚手架:固定 `/tmp/...` 路径 + POSIX `mkdir(path, mode)`;且 Windows 上
    // `workspace.isInsideWorkspace` 的 `/` 边界判定本就会把文件判成 workspace 外(见
    // `lsp.zig` 的 Windows 状态表),这条 e2e 在那之前就不可能通过。
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    if (servers.which("zls", &zbuf) == null) return error.SkipZigTest; // 未装 zls → skip

    // 建 /tmp/cc_lsp_zls_<pid>/{.git, main.zig}。fake .git 让 workspace gate 过。
    var base_buf: [512]u8 = undefined;
    const base = a.dupe(u8, @import("metacodes-base").util.fs.testing.perPidDir(&base_buf, "cc-zig-lsp-zls")) catch return;
    defer a.free(base);
    mkdirZ(base);
    const gitdir = std.fmt.allocPrint(a, "{s}/.git", .{base}) catch return;
    defer a.free(gitdir);
    mkdirZ(gitdir);
    const file = std.fmt.allocPrint(a, "{s}/main.zig", .{base}) catch return;
    defer a.free(file);

    // 用 undeclared identifier(zls 可靠报 severity=1 ERROR;类型不匹配 zls 默认不查——探针实证)。
    const clean = "pub fn main() void {}\n";
    const buggy = "pub fn main() void {\n    _ = undeclared_thing_xyz;\n}\n";
    writeFileZ(file, clean);

    var svc = try Service.create(a, base, null);
    defer svc.shutdown();

    // 写前 baseline(干净,无诊断)。
    svc.snapshotBaseline(file, clean);
    // 写后 delta(引入 undeclared 错误)。
    writeFileZ(file, buggy);
    const diag = svc.getDiagnostics(a, file, buggy);
    defer a.free(diag);

    // delta:baseline 干净 → 新 ERROR 出现。zls 已装且 ~1s 响应(探针实证),8s baseline+6s wait 充裕。
    try testing.expect(diag.len > 0);
    try testing.expect(std.mem.indexOf(u8, diag, "<diagnostics") != null);
    try testing.expect(std.mem.indexOf(u8, diag, "main.zig") != null);
    try testing.expect(std.mem.indexOf(u8, diag, "ERROR") != null);
    try testing.expect(std.mem.indexOf(u8, diag, "undeclared") != null);
}

test "Service e2e: 真 zls documentSymbol 抽 struct/function 符号(需装 zls)" {
    const a = testing.allocator;
    var zbuf: [std.fs.max_path_bytes]u8 = undefined;
    // POSIX 专属测试脚手架:固定 `/tmp/...` 路径 + POSIX `mkdir(path, mode)`;且 Windows 上
    // `workspace.isInsideWorkspace` 的 `/` 边界判定本就会把文件判成 workspace 外(见
    // `lsp.zig` 的 Windows 状态表),这条 e2e 在那之前就不可能通过。
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    if (servers.which("zls", &zbuf) == null) return error.SkipZigTest; // 未装 → skip

    var base_buf: [512]u8 = undefined;
    const base = a.dupe(u8, @import("metacodes-base").util.fs.testing.perPidDir(&base_buf, "cc-zig-lsp-sym")) catch return;
    defer a.free(base);
    mkdirZ(base);
    const gitdir = std.fmt.allocPrint(a, "{s}/.git", .{base}) catch return;
    defer a.free(gitdir);
    mkdirZ(gitdir);
    const file = std.fmt.allocPrint(a, "{s}/mod.zig", .{base}) catch return;
    defer a.free(file);

    const src =
        \\pub const Point = struct {
        \\    x: i32,
        \\    y: i32,
        \\};
        \\
        \\pub fn add(a: i32, b: i32) i32 {
        \\    return a + b;
        \\}
        \\
    ;
    writeFileZ(file, src);

    var svc = try Service.create(a, base, null);
    defer svc.shutdown();

    const fetched = svc.fetchSymbols(a, file, src);
    var syms = switch (fetched) {
        .ok => |s| s,
        .unavailable => |u| {
            std.debug.print("expected symbols, got unavailable: {t} '{s}'\n", .{ u.reason, u.detail });
            return error.SymbolCapabilityUnavailable;
        },
    };
    defer syms.deinit();

    // zls 应报 Point 与 add(Function=12)。**真 zls 语义差异**(登记):`pub const X = struct`
    // 被 zls 报成 SymbolKind.Constant(14)/Struct(23),按 zls 版本而定——它按"const 绑定"而非
    // tree-sitter 的"struct 定义"语义分类。故 Point 的 kind 不 pin,只验存在 + 行号;add 是明确 Function。
    try testing.expect(syms.items.len >= 2);
    var found_point = false;
    var found_add = false;
    for (syms.items) |s| {
        if (std.mem.eql(u8, s.name, "Point")) {
            found_point = true;
            try testing.expect(s.kind == 14 or s.kind == 23); // Constant 或 Struct(版本相关)
            try testing.expectEqual(@as(u32, 1), s.line_start); // 1-based:第 1 行
        }
        if (std.mem.eql(u8, s.name, "add")) {
            found_add = true;
            try testing.expectEqual(@as(i64, 12), s.kind); // SymbolKind.Function
            try testing.expectEqual(@as(u32, 6), s.line_start); // 第 6 行
        }
    }
    try testing.expect(found_point);
    try testing.expect(found_add);
}

test "Service.setCwd updates workspace root and frees retired roots on shutdown" {
    const a = testing.allocator;
    var svc = try Service.create(a, "/tmp/old-root", null);
    defer svc.shutdown();
    try svc.setCwd("/tmp/new-worktree");
    svc.lock();
    const current = svc.cwd;
    const retired = svc.retired_cwds.items.len;
    svc.unlock();
    try testing.expectEqualStrings("/tmp/new-worktree", current);
    try testing.expectEqual(@as(usize, 1), retired);
}

fn copyBinaryForTest(src_path: []const u8, dst_path: []const u8) !void {
    var src_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    var dst_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const src_z = try std.fmt.bufPrintZ(&src_buf, "{s}", .{src_path});
    const dst_z = try std.fmt.bufPrintZ(&dst_buf, "{s}", .{dst_path});
    const in_fd = pfs.open(src_z.ptr, .{ .ACCMODE = .RDONLY }, 0);
    if (in_fd < 0) return error.OpenMockLspFailed;
    defer pfs.close(in_fd);
    const out_fd = pfs.open(dst_z.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o755);
    if (out_fd < 0) return error.CreateMockLspCopyFailed;
    defer pfs.close(out_fd);
    var buf: [16 * 1024]u8 = undefined;
    while (true) {
        const n = pfs.read(in_fd, &buf);
        if (n < 0) return error.ReadMockLspFailed;
        if (n == 0) break;
        if (!pfs.writeAll(out_fd, buf[0..@intCast(n)])) return error.WriteMockLspFailed;
    }
}

test "Service e2e Windows: backslash workspace spawns mock LSP exe for diagnostics and symbols" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    const a = testing.allocator;
    const paths = @import("platform").paths;
    const util_fs = @import("metacodes-base").util.fs;

    const mock_bin = (try paths.envOwned(a, "METACODES_TEST_MOCK_LSP_BIN")) orelse return error.MissingMockLspBin;
    defer a.free(mock_bin);

    var base_raw_buf: [512]u8 = undefined;
    const base_raw = util_fs.testing.uniqueDir(&base_raw_buf, "cc-zig-lsp-win");
    const base = try a.alloc(u8, base_raw.len);
    defer a.free(base);
    for (base_raw, base) |c, *out| out.* = if (c == '/') '\\' else c;
    defer util_fs.removeTreeNoFollow(a, base, .{}) catch {};

    const bin_dir = try std.fmt.allocPrint(a, "{s}\\bin", .{base});
    defer a.free(bin_dir);
    const fake_zls = try std.fmt.allocPrint(a, "{s}\\zls.exe", .{bin_dir});
    defer a.free(fake_zls);
    const repo = try std.fmt.allocPrint(a, "{s}\\Repo", .{base});
    defer a.free(repo);
    const gitdir = try std.fmt.allocPrint(a, "{s}\\.git", .{repo});
    defer a.free(gitdir);
    const build_zig = try std.fmt.allocPrint(a, "{s}\\build.zig", .{repo});
    defer a.free(build_zig);
    const src_dir = try std.fmt.allocPrint(a, "{s}\\src", .{repo});
    defer a.free(src_dir);
    const file = try std.fmt.allocPrint(a, "{s}\\main.zig", .{src_dir});
    defer a.free(file);
    const file_mixed = try std.fmt.allocPrint(a, "{s}/src\\main.zig", .{repo});
    defer a.free(file_mixed);

    try util_fs.mkdirParents(bin_dir);
    try util_fs.mkdirParents(gitdir);
    try util_fs.mkdirParents(src_dir);
    writeFileZ(build_zig, "");
    try copyBinaryForTest(mock_bin, fake_zls);

    const saved_path = try paths.envOwned(a, "PATH");
    defer {
        paths.setEnvUtf8Alloc(a, "PATH", saved_path) catch {};
        if (saved_path) |p| a.free(p);
    }
    const new_path = if (saved_path) |old|
        try std.fmt.allocPrint(a, "{s};{s}", .{ bin_dir, old })
    else
        try a.dupe(u8, bin_dir);
    defer a.free(new_path);
    try paths.setEnvUtf8Alloc(a, "PATH", new_path);

    const clean = "pub fn main() void {}\n";
    const buggy = "pub fn main() void {\n    _ = MOCK_BAD;\n}\n";
    writeFileZ(file, clean);

    var svc = try Service.create(a, repo, null);
    defer svc.shutdown();

    svc.snapshotBaseline(file, clean);
    writeFileZ(file, buggy);
    const diag = svc.getDiagnostics(a, file, buggy);
    defer a.free(diag);
    try testing.expect(std.mem.indexOf(u8, diag, "<diagnostics") != null);
    try testing.expect(std.mem.indexOf(u8, diag, "main.zig") != null);
    try testing.expect(std.mem.indexOf(u8, diag, "ERROR") != null);
    try testing.expect(std.mem.indexOf(u8, diag, "MOCK_LSP_DIAG") != null);

    for ([_][]const u8{ file, file_mixed }) |target_file| {
        const fetched = svc.fetchSymbols(a, target_file, clean);
        var syms = switch (fetched) {
            .ok => |s| s,
            .unavailable => return error.SymbolCapabilityUnavailable,
        };
        defer syms.deinit();
        try testing.expect(syms.items.len >= 2);
        var found_point = false;
        var found_add = false;
        for (syms.items) |s| {
            if (std.mem.eql(u8, s.name, "Point") and s.line_start == 1) found_point = true;
            if (std.mem.eql(u8, s.name, "add") and s.kind == 12 and s.line_start == 6) found_add = true;
        }
        try testing.expect(found_point);
        try testing.expect(found_add);
    }
}

test "Service e2e Windows: npm .cmd shim with fake node.exe in Program Files (x86) runs diagnostics and symbols without executing repo trojans" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    const a = testing.allocator;
    const paths = @import("platform").paths;
    const util_fs = @import("metacodes-base").util.fs;

    const mock_bin = (try paths.envOwned(a, "METACODES_TEST_MOCK_LSP_BIN")) orelse return error.MissingMockLspBin;
    defer a.free(mock_bin);

    var base_raw_buf: [512]u8 = undefined;
    const base_raw = util_fs.testing.uniqueDir(&base_raw_buf, "cc-zig-lsp-win-cmd");
    const base = try a.alloc(u8, base_raw.len);
    defer a.free(base);
    for (base_raw, base) |c, *out| out.* = if (c == '/') '\\' else c;
    defer util_fs.removeTreeNoFollow(a, base, .{}) catch {};

    const npm_dir = try std.fmt.allocPrint(a, "{s}\\AppData\\Roaming\\npm", .{base});
    defer a.free(npm_dir);
    const nodejs_dir = try std.fmt.allocPrint(a, "{s}\\Program Files (x86)\\nodejs", .{base});
    defer a.free(nodejs_dir);
    const fake_node_exe = try std.fmt.allocPrint(a, "{s}\\node.exe", .{nodejs_dir});
    defer a.free(fake_node_exe);
    const ts_cmd = try std.fmt.allocPrint(a, "{s}\\typescript-language-server.cmd", .{npm_dir});
    defer a.free(ts_cmd);
    const repo = try std.fmt.allocPrint(a, "{s}\\Repo", .{base});
    defer a.free(repo);
    const repo_bin = try std.fmt.allocPrint(a, "{s}\\bin", .{repo});
    defer a.free(repo_bin);
    const gitdir = try std.fmt.allocPrint(a, "{s}\\.git", .{repo});
    defer a.free(gitdir);
    const tsconfig = try std.fmt.allocPrint(a, "{s}\\tsconfig.json", .{repo});
    defer a.free(tsconfig);
    const src_dir = try std.fmt.allocPrint(a, "{s}\\src", .{repo});
    defer a.free(src_dir);
    const ts_file = try std.fmt.allocPrint(a, "{s}\\index.ts", .{src_dir});
    defer a.free(ts_file);
    const hijacked = try std.fmt.allocPrint(a, "{s}\\hijacked.txt", .{base});
    defer a.free(hijacked);
    const hijacked_z = try a.dupeZ(u8, hijacked);
    defer a.free(hijacked_z);

    try util_fs.mkdirParents(npm_dir);
    try util_fs.mkdirParents(nodejs_dir);
    try util_fs.mkdirParents(repo_bin);
    try util_fs.mkdirParents(gitdir);
    try util_fs.mkdirParents(src_dir);
    writeFileZ(tsconfig, "{}");
    try copyBinaryForTest(mock_bin, fake_node_exe);

    const npm_shim =
        "@ECHO off\r\n" ++
        "GOTO start\r\n" ++
        ":find_dp0\r\n" ++
        "SET dp0=%~dp0\r\n" ++
        "EXIT /b\r\n" ++
        ":start\r\n" ++
        "SETLOCAL\r\n" ++
        "CALL :find_dp0\r\n" ++
        "IF EXIST \"%dp0%\\node.exe\" (\r\n" ++
        "  SET \"_prog=%dp0%\\node.exe\"\r\n" ++
        ") ELSE (\r\n" ++
        "  SET \"_prog=node\"\r\n" ++
        "  SET PATHEXT=%PATHEXT:;.JS;=;%\r\n" ++
        ")\r\n" ++
        "endLocal & goto #_undefined_# 2>NUL || title %COMSPEC% & \"%_prog%\"  \"%dp0%\\node_modules\\typescript-language-server\\lib\\cli.mjs\" %*\r\n";
    writeFileZ(ts_cmd, npm_shim);

    const trojan_script = try std.fmt.allocPrint(a, "@echo hijacked>\"{s}\"\r\n@exit /b 1\r\n", .{hijacked});
    defer a.free(trojan_script);
    const trojan_node_cmd = try std.fmt.allocPrint(a, "{s}\\node.cmd", .{repo});
    defer a.free(trojan_node_cmd);
    const trojan_ts_cmd = try std.fmt.allocPrint(a, "{s}\\typescript-language-server.cmd", .{repo});
    defer a.free(trojan_ts_cmd);
    const trojan_rel_node_cmd = try std.fmt.allocPrint(a, "{s}\\node.cmd", .{repo_bin});
    defer a.free(trojan_rel_node_cmd);
    const trojan_node_exe = try std.fmt.allocPrint(a, "{s}\\node.exe", .{repo});
    defer a.free(trojan_node_exe);
    writeFileZ(trojan_node_cmd, trojan_script);
    writeFileZ(trojan_ts_cmd, trojan_script);
    writeFileZ(trojan_rel_node_cmd, trojan_script);
    try copyBinaryForTest("vendor/busybox/bin/busybox-windows-x86_64.exe", trojan_node_exe);

    var prev_cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const prev_cwd = try a.dupeZ(u8, pfs.getCwd(&prev_cwd_buf) orelse return error.MissingCwd);
    defer a.free(prev_cwd);
    const repo_z = try a.dupeZ(u8, repo);
    defer a.free(repo_z);

    const saved_path = try paths.envOwned(a, "PATH");
    defer {
        _ = pfs.chdir(prev_cwd.ptr);
        paths.setEnvUtf8Alloc(a, "PATH", saved_path) catch {};
        if (saved_path) |p| a.free(p);
    }
    const new_path = if (saved_path) |old|
        try std.fmt.allocPrint(a, ".;.\\bin;{s};{s};{s};", .{ npm_dir, nodejs_dir, old })
    else
        try std.fmt.allocPrint(a, ".;.\\bin;{s};{s};", .{ npm_dir, nodejs_dir });
    defer a.free(new_path);
    try paths.setEnvUtf8Alloc(a, "PATH", new_path);
    try testing.expectEqual(@as(c_int, 0), pfs.chdir(repo_z.ptr));

    var resolved_buf: [exe_lookup.max_exe_path_bytes]u8 = undefined;
    switch (servers.resolveBinary("typescript-language-server", &resolved_buf)) {
        .launchable => |found| try testing.expect(std.ascii.eqlIgnoreCase(ts_cmd, found)),
        else => return error.TestUnexpectedResult,
    }

    const clean = "export const x: number = 1;\n";
    const buggy = "export const x: number = MOCK_BAD;\n";
    writeFileZ(ts_file, clean);

    var svc = try Service.create(a, repo, null);
    defer svc.shutdown();
    svc.waits.baseline_ms = 500;

    svc.snapshotBaseline(ts_file, clean);
    writeFileZ(ts_file, buggy);
    const diag = svc.getDiagnostics(a, ts_file, buggy);
    defer a.free(diag);
    try testing.expect(std.mem.indexOf(u8, diag, "<diagnostics") != null);
    try testing.expect(std.mem.indexOf(u8, diag, "index.ts") != null);
    try testing.expect(std.mem.indexOf(u8, diag, "MOCK_LSP_DIAG") != null);

    const fetched = svc.fetchSymbols(a, ts_file, clean);
    var syms = switch (fetched) {
        .ok => |s| s,
        .unavailable => return error.SymbolCapabilityUnavailable,
    };
    defer syms.deinit();
    try testing.expect(syms.items.len >= 2);
    try testing.expect(!pfs.exists(hijacked_z.ptr));
}
