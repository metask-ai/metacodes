//! LSP client:一个 client = 一个 language server 子进程 + 一个 reader 线程(对齐 hermes client.py)。
//!
//! **线程模型**(裁剪 std 无 Thread.Mutex,全仓惯例用 std.c.pthread_*):
//!   - reader 线程独占 transport.readMessage() 读循环,按 classify 路由:
//!       response → 唤醒对应 pending future(id 关联);
//!       textDocument/publishDiagnostics → 存 per-path 诊断 + **push_counter++** + broadcast;
//!       server→client request → 回 method-not-found(passive 模式不支持任何服务端请求)。
//!   - 主(agent)线程调 sendRequest(写 stdin + 等 pending cond)/ waitForDiagnostics(等 push_counter)。
//!   - transport:reader 只读 stdout_fd,主只写 stdin_fd,fd 不同 → 无需锁 transport 自身。
//!     **约束**:sendRequest/sendNotification 由**单一 caller 线程**串行调(Edit 工具顺序调用满足)。
//!
//! **等诊断的同步原语 = 单调计数器**(hermes 血泪:纯 condvar 有 sticky/丢信号陷阱):waiter 快照
//! push_counter,任何 increment 都重查 version 谓词(published_version >= sent_version)。
//! **seed-on-first-push**(TS 系):首个 publishDiagnostics 只存不 signal,防 waiter 命中 pre-edit 旧诊断。
const std = @import("std");
const sync = @import("platform").sync;
const pprocess = @import("platform").process;
const transport_mod = @import("transport.zig");
const protocol = @import("protocol.zig");
const reporter = @import("reporter.zig");
const lsp_symbols = @import("symbols.zig");
const util_json = @import("metacodes-base").util.json;
const util_time = @import("metacodes-base").util.time;

pub const LspSymbols = lsp_symbols.LspSymbols;

pub const Transport = transport_mod.Transport;

// M2:initialize 从 45s 降到 12s——首次 spawn 慢 server(rust-analyzer/clangd)超 12s 直接标 broken 不
// 阻塞后续编辑(下次编辑该 server 已 broken→立即返空,不再等)。多数 server(zls/pyright)<3s。
const INITIALIZE_TIMEOUT_MS: u64 = 12_000;
const REQUEST_TIMEOUT_MS: u64 = 10_000;
/// cond 等待的轮询步长:每步查一次 abort,保证 Ctrl+C 在 ~150ms 内中断(而非死等到 timeout)。
const WAIT_POLL_MS: u64 = 150;

const WaitDeadline = struct {
    at_ns: util_time.Nanos,

    fn after(timeout_ms: u64) WaitDeadline {
        return .{ .at_ns = util_time.nowNs() + @as(util_time.Nanos, timeout_ms) * std.time.ns_per_ms };
    }

    fn nextSliceNs(self: WaitDeadline) ?u64 {
        const left_ns = self.at_ns - util_time.nowNs();
        if (left_ns <= 0) return null;
        const slice_ns: u64 = @intCast(@min(left_ns, WAIT_POLL_MS * std.time.ns_per_ms));
        return slice_ns;
    }
};

/// 一次等待里睡满(timedWait 超时返回)的分片时长之和。墙钟含调度延迟,这个和不含:
/// 测试据此判断等待没有越过 deadline 多睡一片(#741)。被唤醒的分片不计。
const SleptTime = struct {
    ns: u64 = 0,

    fn wait(self: *SleptTime, cond: *sync.Condition, mutex: *sync.Mutex, slice_ns: u64) void {
        if (@import("builtin").is_test) AbortAtFirstSlice.beginSlice(slice_ns);
        const traffic: ?*WaitTraffic = if (@import("builtin").is_test) WaitTraffic.active else null;
        if (traffic) |t| {
            if (t.wakeups < MIN_WAKEUPS) t.next.post(testing.io);
        }
        if (cond.timedWait(mutex, slice_ns)) {
            if (traffic) |t| t.wakeups += 1;
        } else self.ns += slice_ns;
    }
};

pub const DiagnosticsWait = enum { published, skipped_silent, timed_out, aborted, server_exited };

pub const WaitToken = struct {
    pushes: u64,
    received: u64,
};

/// 请求的 pending future:reader 填 result 后 broadcast,sendRequest 醒来取走。
const Pending = struct {
    done: bool = false,
    result: ?[]u8 = null, // owned:response 的整条 body(result 或 error 都在里面)
};

/// 某文件的一批诊断:arena 拥有诊断字符串,diags 借 arena。
const DiagSet = struct {
    arena: std.heap.ArenaAllocator,
    diags: []reporter.Diagnostic,
    version: i64,
    received: u64 = 0,
    fn deinit(self: *DiagSet) void {
        self.arena.deinit();
    }
};

pub const Client = struct {
    allocator: std.mem.Allocator,
    transport: Transport,
    reader_thread: ?std.Thread = null,

    mutex: sync.Mutex = .{},
    cond: sync.Condition = .{},
    /// 最近一次结束的 sendRequest / waitForDiagnostics 睡满的分片时长,只供测试读取(#741)。
    last_wait_slept_ns: u64 = 0,

    pending: std.AutoHashMap(i64, *Pending),
    next_id: i64 = 1,

    diagnostics: std.StringHashMap(DiagSet), // path(owned key) → DiagSet
    files: std.StringHashMap(i64), // 已 open 文件 path(owned key) → 当前 version
    push_counter: u64 = 0,
    received_counter: u64 = 0,

    running: bool = true,
    seed_first_push: bool = false, // TS 系:首 push 不 signal
    seeded_paths: std.StringHashMap(void), // 已"吃掉首 push"的 path
    silent_paths: std.StringHashMap(void),
    published_any: bool = false,
    server_silent: bool = false,
    abort: ?transport_mod.AbortCheck = null, // M2:agent 的 abort;等待时轮询,Ctrl+C 可中断

    pub fn create(allocator: std.mem.Allocator, argv: []const ?[*:0]const u8, seed_first_push: bool, abort: ?transport_mod.AbortCheck) !*Client {
        const self = try allocator.create(Client);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .transport = try Transport.spawn(allocator, argv),
            .pending = std.AutoHashMap(i64, *Pending).init(allocator),
            .diagnostics = std.StringHashMap(DiagSet).init(allocator),
            .files = std.StringHashMap(i64).init(allocator),
            .seeded_paths = std.StringHashMap(void).init(allocator),
            .silent_paths = std.StringHashMap(void).init(allocator),
            .seed_first_push = seed_first_push,
            .abort = abort,
        };
        self.transport.abort = abort; // reader 的 readMessage 也 abort-aware
        self.reader_thread = try @import("platform").thread.spawn(.full, readerLoop, .{self});
        return self;
    }

    /// 持锁调用:cond 等一步(WAIT_POLL_MS 或被 signal),返回 true 表示应继续等(未 abort/未超总 deadline)。
    /// 分片轮询让 abort 在 ~WAIT_POLL_MS 内生效(cond_timedwait 本身不查 abort)。
    fn abortedDuringWait(self: *Client) bool {
        if (self.abort) |ab| return ab.isAborted();
        return false;
    }

    fn lock(self: *Client) void {
        _ = self.mutex.lock();
    }
    fn unlock(self: *Client) void {
        _ = self.mutex.unlock();
    }

    // ── reader 线程 ────────────────────────────────────────────────────────
    fn readerLoop(self: *Client) void {
        while (true) {
            const msg = self.transport.readMessage() catch {
                // EOF/Aborted/ReadFailed → server 死了。唤醒所有 waiter,退出。
                self.lock();
                self.running = false;
                _ = self.cond.broadcast();
                self.unlock();
                return;
            };
            defer self.allocator.free(msg);
            self.dispatch(msg);
        }
    }

    fn dispatch(self: *Client, msg: []const u8) void {
        var parsed = std.json.parseFromSlice(std.json.Value, self.allocator, msg, .{}) catch return;
        defer parsed.deinit();
        const c = protocol.classify(parsed.value);
        switch (c.kind) {
            .response => if (c.id) |id| self.resolveResponse(id, msg),
            .notification => if (c.method) |m| self.handleNotification(m, parsed.value),
            .request => if (c.id) |id| self.replyMethodNotFound(id),
            .invalid => {},
        }
    }

    fn resolveResponse(self: *Client, id: i64, msg: []const u8) void {
        self.lock();
        defer self.unlock();
        if (self.pending.get(id)) |p| {
            p.result = self.allocator.dupe(u8, msg) catch null;
            p.done = true;
            _ = self.cond.broadcast();
        }
    }

    fn replyMethodNotFound(self: *Client, id: i64) void {
        const reply = protocol.makeMethodNotFound(self.allocator, id) catch return;
        defer self.allocator.free(reply);
        self.transport.sendMessage(reply) catch {};
    }

    fn handleNotification(self: *Client, method: []const u8, root: std.json.Value) void {
        if (!std.mem.eql(u8, method, "textDocument/publishDiagnostics")) return;
        const params = root.object.get("params") orelse return;
        if (params != .object) return;
        const uri = (params.object.get("uri") orelse return);
        if (uri != .string) return;
        const path = uriToPath(self.allocator, uri.string) catch return;
        defer self.allocator.free(path);
        const version: i64 = if (params.object.get("version")) |v| (if (v == .integer) v.integer else -1) else -1;

        // 解析诊断数组 → DiagSet(arena owned)。
        var ds = parseDiagnostics(self.allocator, params.object.get("diagnostics"), version) catch return;

        self.lock();
        defer self.unlock();
        self.received_counter += 1;
        ds.received = self.received_counter;
        // 存/替换该 path 的诊断(free 旧的)。key 需 owned。
        self.storeDiagnostics(path, &ds);
        self.published_any = true;
        self.server_silent = false;
        if (self.silent_paths.fetchRemove(path)) |kv| self.allocator.free(kv.key);

        // seed-on-first-push:首个 push 只存不 signal(防 waiter 命中 pre-edit 基线)。
        if (self.seed_first_push and !self.seeded_paths.contains(path)) {
            const k = self.allocator.dupe(u8, path) catch {
                // dupe 失败 → 保守当作已 seed(不再吞),直接 signal。
                self.push_counter += 1;
                _ = self.cond.broadcast();
                return;
            };
            self.seeded_paths.put(k, {}) catch self.allocator.free(k);
            return; // 吞掉首 push,不 signal
        }
        self.push_counter += 1;
        _ = self.cond.broadcast();
    }

    /// 持锁调用:存 path→ds,free 旧 DiagSet;key owned(首次 dupe)。
    fn storeDiagnostics(self: *Client, path: []const u8, ds: *DiagSet) void {
        if (self.diagnostics.getEntry(path)) |e| {
            e.value_ptr.deinit();
            e.value_ptr.* = ds.*;
            return;
        }
        const k = self.allocator.dupe(u8, path) catch {
            ds.deinit();
            return;
        };
        self.diagnostics.put(k, ds.*) catch {
            self.allocator.free(k);
            ds.deinit();
        };
    }

    // ── 请求/通知(主线程)────────────────────────────────────────────────
    /// 发 request 并阻塞等 response(timeout)。返回 response 整条 body(owned),超时/死亡 → error。
    fn sendRequest(self: *Client, method: []const u8, params_json: ?[]const u8, timeout_ms: u64) ![]u8 {
        var p = Pending{};
        self.lock();
        const id = self.next_id;
        self.next_id += 1;
        // put 失败:立刻解锁返回,p 未进 map,无竞态。
        self.pending.put(id, &p) catch |e| {
            self.unlock();
            return e;
        };
        self.unlock();
        // errdefer:sendMessage 前失败也要把 p 从 map 摘掉(否则 reader 写已析构栈变量 = UAF)。
        errdefer {
            self.lock();
            _ = self.pending.remove(id);
            self.unlock();
        }

        const req = try protocol.makeRequest(self.allocator, id, method, params_json);
        defer self.allocator.free(req);
        try self.transport.sendMessage(req);

        // **remove + 取 result 原子在同一持锁内**(Linus ①):关掉 timeout 与 late-response 的竞态窗口。
        // remove 后 reader 的 get(id)=null,再不能写 p;已写入的 result 在此被捕获。
        self.lock();
        const deadline = WaitDeadline.after(timeout_ms);
        var slept: SleptTime = .{};
        while (!p.done and self.running and !self.abortedDuringWait()) {
            const slice_ns = deadline.nextSliceNs() orelse break;
            slept.wait(&self.cond, &self.mutex, slice_ns);
        }
        self.last_wait_slept_ns = slept.ns;
        _ = self.pending.remove(id);
        const result = p.result;
        const done = p.done;
        self.unlock();
        if (!done) {
            if (result) |r| self.allocator.free(r); // 极端:超时后、remove 前 reader 刚写入 → 释放不泄漏
            return error.Timeout;
        }
        return result orelse error.NoResult;
    }

    fn sendNotification(self: *Client, method: []const u8, params_json: ?[]const u8) !void {
        const n = try protocol.makeNotification(self.allocator, method, params_json);
        defer self.allocator.free(n);
        try self.transport.sendMessage(n);
    }

    // ── 生命周期 ────────────────────────────────────────────────────────
    /// initialize 握手:发 initialize + 等 response + 发 initialized。root_uri 如 "file:///abs/path"。
    pub fn initialize(self: *Client, root_uri: []const u8) !void {
        var pbuf: std.ArrayList(u8) = .empty;
        defer pbuf.deinit(self.allocator);
        try pbuf.appendSlice(self.allocator, "{\"processId\":");
        var idbuf: [16]u8 = undefined;
        try pbuf.appendSlice(self.allocator, try std.fmt.bufPrint(&idbuf, "{d}", .{pprocess.currentPid()}));
        try pbuf.appendSlice(self.allocator, ",\"rootUri\":");
        try appendJsonStr(&pbuf, self.allocator, root_uri);
        // 声明支持 publishDiagnostics + utf-16(LSP 默认)。passive 模式能力最小化。
        try pbuf.appendSlice(self.allocator,
            \\,"capabilities":{"textDocument":{"publishDiagnostics":{"relatedInformation":false},"documentSymbol":{"hierarchicalDocumentSymbolSupport":true}},"general":{"positionEncodings":["utf-16"]}},"workspaceFolders":null}
        );
        const resp = try self.sendRequest("initialize", pbuf.items, INITIALIZE_TIMEOUT_MS);
        self.allocator.free(resp);
        try self.sendNotification("initialized", "{}");
    }

    /// open/touch 文件:首次 didOpen version0,后续 didChange(整文档替换)version+1。
    /// **返回 wait_token = 发送前的 push_counter 快照**——waitForDiagnostics 等 counter 涨过它,
    /// 即"本次 didOpen/didChange 之后到达的新 publishDiagnostics"。不靠 version(zls 等 server 不带 version)。
    /// text 是文件当前全文。
    fn normalizePathKey(self: *Client, path: []const u8) ![]u8 {
        const uri = try pathToUri(self.allocator, path);
        defer self.allocator.free(uri);
        return uriToPath(self.allocator, uri);
    }

    pub fn openFile(self: *Client, path: []const u8, text: []const u8) !WaitToken {
        const key = try self.normalizePathKey(path);
        defer self.allocator.free(key);
        self.lock();
        const wait_token: WaitToken = .{ .pushes = self.push_counter, .received = self.received_counter }; // 发送前快照:之后任何 push 都涨过它
        const existing = self.files.get(key);
        self.unlock();

        const uri = try pathToUri(self.allocator, key);
        defer self.allocator.free(uri);
        const lang_id = languageIdForPath(key);

        if (existing) |ver| {
            const new_ver = ver + 1;
            // didChange 整文档替换。
            var params: std.ArrayList(u8) = .empty;
            defer params.deinit(self.allocator);
            try params.appendSlice(self.allocator, "{\"textDocument\":{\"uri\":");
            try appendJsonStr(&params, self.allocator, uri);
            var vb: [16]u8 = undefined;
            try params.appendSlice(self.allocator, ",\"version\":");
            try params.appendSlice(self.allocator, try std.fmt.bufPrint(&vb, "{d}", .{new_ver}));
            try params.appendSlice(self.allocator, "},\"contentChanges\":[{\"text\":");
            try appendJsonStr(&params, self.allocator, text);
            try params.appendSlice(self.allocator, "}]}");
            try self.sendNotification("textDocument/didChange", params.items);
            self.lock();
            self.files.getEntry(key).?.value_ptr.* = new_ver;
            self.unlock();
            return wait_token;
        } else {
            var params: std.ArrayList(u8) = .empty;
            defer params.deinit(self.allocator);
            try params.appendSlice(self.allocator, "{\"textDocument\":{\"uri\":");
            try appendJsonStr(&params, self.allocator, uri);
            try params.appendSlice(self.allocator, ",\"languageId\":");
            try appendJsonStr(&params, self.allocator, lang_id);
            try params.appendSlice(self.allocator, ",\"version\":0,\"text\":");
            try appendJsonStr(&params, self.allocator, text);
            try params.appendSlice(self.allocator, "}}");
            try self.sendNotification("textDocument/didOpen", params.items);
            const k = try self.allocator.dupe(u8, key);
            self.lock();
            self.files.put(k, 0) catch self.allocator.free(k);
            self.unlock();
            return wait_token;
        }
    }

    /// didSave(某些 linter 只在 save 时重扫)。
    pub fn didSave(self: *Client, path: []const u8) !void {
        const uri = try pathToUri(self.allocator, path);
        defer self.allocator.free(uri);
        var params: std.ArrayList(u8) = .empty;
        defer params.deinit(self.allocator);
        try params.appendSlice(self.allocator, "{\"textDocument\":{\"uri\":");
        try appendJsonStr(&params, self.allocator, uri);
        try params.appendSlice(self.allocator, "}}");
        try self.sendNotification("textDocument/didSave", params.items);
    }

    /// 请求 `textDocument/documentSymbol` 并解析为展平符号列表。文件须已 openFile(didOpen)。
    /// 同步阻塞(走 sendRequest pending 机制,REQUEST_TIMEOUT_MS 上限,可 abort)。
    /// server 无符号能力/超时/空 → 返回空 LspSymbols(caller deinit)。gpa 拥有返回 arena。
    pub fn documentSymbol(self: *Client, gpa: std.mem.Allocator, path: []const u8) !LspSymbols {
        const uri = try pathToUri(self.allocator, path);
        defer self.allocator.free(uri);
        var params: std.ArrayList(u8) = .empty;
        defer params.deinit(self.allocator);
        try params.appendSlice(self.allocator, "{\"textDocument\":{\"uri\":");
        try appendJsonStr(&params, self.allocator, uri);
        try params.appendSlice(self.allocator, "}}");

        const resp = try self.sendRequest("textDocument/documentSymbol", params.items, REQUEST_TIMEOUT_MS);
        defer self.allocator.free(resp);

        // resp = {"jsonrpc":..,"id":N,"result":[...]} 或含 error。取 result 交解析器。
        var parsed = std.json.parseFromSlice(std.json.Value, gpa, resp, .{}) catch {
            return lsp_symbols.parse(gpa, .null); // 解析失败 → 空(best-effort)
        };
        defer parsed.deinit();
        const result: std.json.Value = if (parsed.value == .object)
            (parsed.value.object.get("result") orelse .null)
        else
            .null;
        return lsp_symbols.parse(gpa, result);
    }

    /// 等一个**新** publishDiagnostics 到达(push_counter 涨过 wait_token)。wait_token 来自 openFile
    /// 发送前的快照,故这是"本次 didOpen/didChange 之后的诊断"。到点/超时/server 死 → 返回。
    /// **不靠 version**——zls 等 server 的 publishDiagnostics 不带 version,version 谓词会误命中旧诊断。
    /// 单文件 Edit 场景 push 都是本文件的,counter 即足够;多文件并发是 v1 已知局限(登记)。
    pub fn waitForDiagnostics(self: *Client, path: []const u8, wait_token: WaitToken, timeout_ms: u64) DiagnosticsWait {
        const owned_key = self.normalizePathKey(path) catch null;
        defer if (owned_key) |k| self.allocator.free(k);
        const key = owned_key orelse path;
        self.lock();
        defer self.unlock();
        if (self.server_silent or self.silent_paths.contains(key)) return .skipped_silent;
        const deadline = WaitDeadline.after(timeout_ms);
        var slept: SleptTime = .{};
        while (self.running and self.push_counter <= wait_token.pushes and !self.abortedDuringWait()) {
            const slice_ns = deadline.nextSliceNs() orelse break;
            slept.wait(&self.cond, &self.mutex, slice_ns);
        }
        self.last_wait_slept_ns = slept.ns;
        if (self.push_counter > wait_token.pushes) return .published;
        if (!self.running) return .server_exited;
        if (self.abortedDuringWait()) return .aborted;
        if (!self.receivedSince(key, wait_token)) self.markSilent(key);
        return .timed_out;
    }

    fn receivedSince(self: *Client, path: []const u8, wait_token: WaitToken) bool {
        const ds = self.diagnostics.get(path) orelse return false;
        return ds.received > wait_token.received;
    }

    fn markSilent(self: *Client, path: []const u8) void {
        if (!self.published_any) self.server_silent = true;
        if (self.silent_paths.contains(path)) return;
        const k = self.allocator.dupe(u8, path) catch return;
        self.silent_paths.put(k, {}) catch self.allocator.free(k);
    }

    /// 拷贝 path 当前诊断到 caller allocator(owned;调用方 free 每条的 message/code/source + 外层)。
    /// 无 → 空 slice。
    pub fn diagnosticsFor(self: *Client, alloc: std.mem.Allocator, path: []const u8) ![]reporter.Diagnostic {
        const key = try self.normalizePathKey(path);
        defer self.allocator.free(key);
        self.lock();
        defer self.unlock();
        const ds = self.diagnostics.get(key) orelse return try alloc.alloc(reporter.Diagnostic, 0);
        const out = try alloc.alloc(reporter.Diagnostic, ds.diags.len);
        var filled: usize = 0;
        errdefer {
            for (out[0..filled]) |d| freeDiag(alloc, d);
            alloc.free(out);
        }
        for (ds.diags, 0..) |d, i| {
            out[i] = .{
                .severity = d.severity,
                .line = d.line,
                .col = d.col,
                .end_line = d.end_line,
                .end_col = d.end_col,
                .message = try alloc.dupe(u8, d.message),
                .code = try alloc.dupe(u8, d.code),
                .source = try alloc.dupe(u8, d.source),
            };
            filled += 1;
        }
        return out;
    }

    pub fn shutdown(self: *Client) void {
        self.shutdownWithTimeout(2000);
    }

    /// Shared lifecycle implementation. Production keeps the conservative 2 s
    /// LSP grace period; the stubborn-server regression injects a shorter
    /// finite deadline so it proves timeout -> TERM -> KILL escalation without
    /// turning the suite into a timer benchmark.
    fn shutdownWithTimeout(self: *Client, request_timeout_ms: u64) void {
        // 发 shutdown + exit(best-effort),再终止子进程 → reader EOF → join → 才关 fd(顺序防 UAF)。
        const resp = self.sendRequest("shutdown", null, request_timeout_ms) catch null;
        if (resp) |r| self.allocator.free(r);
        self.sendNotification("exit", null) catch {};
        self.transport.terminate(); // 杀子进程(TERM→KILL 升级)→ 子进程死 → reader 的 read 返 EOF
        if (self.reader_thread) |t| t.join(); // reader 退出(读到 EOF)
        self.transport.deinit(); // reader 已 join,现在关 stdout_fd + free read_buf 才安全

        // 清理 map(reader 已退,单线程安全)。
        var dit = self.diagnostics.iterator();
        while (dit.next()) |e| {
            self.allocator.free(e.key_ptr.*);
            e.value_ptr.deinit();
        }
        self.diagnostics.deinit();
        var fit = self.files.keyIterator();
        while (fit.next()) |k| self.allocator.free(k.*);
        self.files.deinit();
        var sit = self.seeded_paths.keyIterator();
        while (sit.next()) |k| self.allocator.free(k.*);
        self.seeded_paths.deinit();
        var silent_it = self.silent_paths.keyIterator();
        while (silent_it.next()) |k| self.allocator.free(k.*);
        self.silent_paths.deinit();
        self.pending.deinit();
        const a = self.allocator;
        a.destroy(self);
    }
};

pub fn freeDiag(alloc: std.mem.Allocator, d: reporter.Diagnostic) void {
    alloc.free(d.message);
    alloc.free(d.code);
    alloc.free(d.source);
}

pub fn freeDiags(alloc: std.mem.Allocator, diags: []reporter.Diagnostic) void {
    for (diags) |d| freeDiag(alloc, d);
    alloc.free(diags);
}

// ── helpers ────────────────────────────────────────────────────────────────

fn parseDiagnostics(alloc: std.mem.Allocator, diags_v: ?std.json.Value, version: i64) !DiagSet {
    var arena = std.heap.ArenaAllocator.init(alloc);
    errdefer arena.deinit();
    const aa = arena.allocator();
    var list: std.ArrayList(reporter.Diagnostic) = .empty;
    if (diags_v) |dv| {
        if (dv == .array) {
            for (dv.array.items) |item| {
                if (item != .object) continue;
                const o = item.object;
                const range = o.get("range") orelse continue;
                if (range != .object) continue;
                const start = range.object.get("start") orelse continue;
                const end = range.object.get("end") orelse start;
                const sev: reporter.Severity = if (o.get("severity")) |s| (if (s == .integer) sevFromInt(s.integer) else .err) else .err;
                const msg = if (o.get("message")) |m| (if (m == .string) m.string else "") else "";
                const code = codeToStr(o.get("code"));
                const src = if (o.get("source")) |s| (if (s == .string) s.string else "") else "";
                try list.append(aa, .{
                    .severity = sev,
                    .line = jint(start.object.get("line")),
                    .col = jint(start.object.get("character")),
                    .end_line = jint(end.object.get("line")),
                    .end_col = jint(end.object.get("character")),
                    .message = try aa.dupe(u8, msg),
                    .code = try aa.dupe(u8, code),
                    .source = try aa.dupe(u8, src),
                });
            }
        }
    }
    return .{ .arena = arena, .diags = try list.toOwnedSlice(aa), .version = version };
}

fn sevFromInt(v: i64) reporter.Severity {
    return switch (v) {
        1 => .err,
        2 => .warn,
        3 => .info,
        else => .hint,
    };
}
fn jint(v: ?std.json.Value) u32 {
    if (v) |x| if (x == .integer and x.integer >= 0) return @intCast(x.integer);
    return 0;
}
fn codeToStr(v: ?std.json.Value) []const u8 {
    if (v) |x| return switch (x) {
        .string => x.string,
        else => "", // code 可能是 integer;简化只取 string code
    };
    return "";
}

fn isUriUnreserved(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '-' or c == '.' or c == '_' or c == '~';
}

fn isWindowsSlash(c: u8) bool {
    return c == '\\' or c == '/';
}

fn appendPercentEncoded(out: *std.ArrayList(u8), alloc: std.mem.Allocator, bytes: []const u8, map_backslash: bool) !void {
    const hex = "0123456789ABCDEF";
    for (bytes) |raw| {
        const c = if (map_backslash and raw == '\\') '/' else raw;
        if (isUriUnreserved(c) or c == '/') {
            try out.append(alloc, c);
        } else {
            try out.appendSlice(alloc, &.{ '%', hex[c >> 4], hex[c & 0x0F] });
        }
    }
}

fn percentDecodeAlloc(alloc: std.mem.Allocator, raw: []const u8, map_slash_to_backslash: bool) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var i: usize = 0;
    while (i < raw.len) {
        if (raw[i] == '%' and i + 2 < raw.len) {
            const hi = std.fmt.charToDigit(raw[i + 1], 16) catch null;
            const lo = std.fmt.charToDigit(raw[i + 2], 16) catch null;
            if (hi != null and lo != null) {
                const b = (hi.? << 4) | lo.?;
                try out.append(alloc, if (map_slash_to_backslash and b == '/') '\\' else b);
                i += 3;
                continue;
            }
        }
        try out.append(alloc, if (map_slash_to_backslash and raw[i] == '/') '\\' else raw[i]);
        i += 1;
    }
    return out.toOwnedSlice(alloc);
}

fn isWindowsDrivePrefix(path: []const u8) bool {
    return path.len >= 2 and std.ascii.isAlphabetic(path[0]) and path[1] == ':' and
        (path.len == 2 or isWindowsSlash(path[2]));
}

fn hasUncVerbatimPrefix(path: []const u8) bool {
    return path.len >= 8 and isWindowsSlash(path[0]) and isWindowsSlash(path[1]) and path[2] == '?' and
        isWindowsSlash(path[3]) and std.ascii.eqlIgnoreCase(path[4..7], "UNC") and isWindowsSlash(path[7]);
}

fn hasDriveVerbatimPrefix(path: []const u8) bool {
    return path.len >= 6 and isWindowsSlash(path[0]) and isWindowsSlash(path[1]) and path[2] == '?' and
        isWindowsSlash(path[3]) and isWindowsDrivePrefix(path[4..]);
}

pub fn uriToPath(alloc: std.mem.Allocator, uri: []const u8) ![]u8 {
    if (!std.mem.startsWith(u8, uri, "file://")) return alloc.dupe(u8, uri);
    const rest = uri["file://".len..];
    var authority: []const u8 = "";
    var raw_path: []const u8 = rest;
    if (rest.len > 0 and rest[0] != '/') {
        if (std.mem.indexOfScalar(u8, rest, '/')) |slash| {
            authority = rest[0..slash];
            raw_path = rest[slash..];
        } else {
            authority = rest;
            raw_path = "";
        }
    }
    const decoded = try percentDecodeAlloc(alloc, raw_path, false);
    defer alloc.free(decoded);
    if (authority.len > 0 and !std.ascii.eqlIgnoreCase(authority, "localhost")) {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(alloc);
        try out.appendSlice(alloc, "\\\\");
        try out.appendSlice(alloc, authority);
        for (decoded) |c| try out.append(alloc, if (c == '/') '\\' else c);
        return out.toOwnedSlice(alloc);
    }
    if (decoded.len >= 3 and decoded[0] == '/' and std.ascii.isAlphabetic(decoded[1]) and decoded[2] == ':' and
        (decoded.len == 3 or decoded[3] == '/'))
    {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(alloc);
        try out.append(alloc, std.ascii.toUpper(decoded[1]));
        try out.append(alloc, ':');
        for (decoded[3..]) |c| try out.append(alloc, if (c == '/') '\\' else c);
        return out.toOwnedSlice(alloc);
    }
    return alloc.dupe(u8, decoded);
}

pub fn pathToUri(alloc: std.mem.Allocator, path: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    if (hasUncVerbatimPrefix(path)) {
        try out.appendSlice(alloc, "file://");
        try appendPercentEncoded(&out, alloc, path[8..], true);
        return out.toOwnedSlice(alloc);
    }
    if (hasDriveVerbatimPrefix(path)) {
        const drive = path[4..];
        try out.appendSlice(alloc, "file:///");
        try out.append(alloc, std.ascii.toLower(drive[0]));
        try out.appendSlice(alloc, "%3A");
        try appendPercentEncoded(&out, alloc, drive[2..], true);
        return out.toOwnedSlice(alloc);
    }
    if (path.len >= 2 and isWindowsSlash(path[0]) and isWindowsSlash(path[1])) {
        try out.appendSlice(alloc, "file://");
        try appendPercentEncoded(&out, alloc, path[2..], true);
        return out.toOwnedSlice(alloc);
    }
    if (isWindowsDrivePrefix(path)) {
        try out.appendSlice(alloc, "file:///");
        try out.append(alloc, std.ascii.toLower(path[0]));
        try out.appendSlice(alloc, "%3A");
        try appendPercentEncoded(&out, alloc, path[2..], true);
        return out.toOwnedSlice(alloc);
    }
    try out.appendSlice(alloc, "file://");
    try appendPercentEncoded(&out, alloc, path, false);
    return out.toOwnedSlice(alloc);
}

fn languageIdForPath(path: []const u8) []const u8 {
    const base = std.fs.path.basename(path);
    const dot = std.mem.lastIndexOfScalar(u8, base, '.') orelse return "plaintext";
    const ext = base[dot + 1 ..];
    const table = [_]struct { e: []const u8, id: []const u8 }{
        .{ .e = "zig", .id = "zig" },
        .{ .e = "py", .id = "python" },
        .{ .e = "ts", .id = "typescript" },
        .{ .e = "tsx", .id = "typescriptreact" },
        .{ .e = "js", .id = "javascript" },
        .{ .e = "jsx", .id = "javascriptreact" },
        .{ .e = "go", .id = "go" },
        .{ .e = "rs", .id = "rust" },
        .{ .e = "c", .id = "c" },
        .{ .e = "cpp", .id = "cpp" },
        .{ .e = "h", .id = "c" },
    };
    for (table) |t| if (std.mem.eql(u8, ext, t.e)) return t.id;
    return "plaintext";
}

fn appendJsonStr(out: *std.ArrayList(u8), alloc: std.mem.Allocator, s: []const u8) !void {
    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();
    try util_json.writeJsonString(&aw.writer, s);
    try out.appendSlice(alloc, aw.written());
}

// ============================================================================
// Tests(用 mock LSP server:tests/_harness/mock_lsp_server.py)
// ============================================================================

const testing = std.testing;
const MOCK_LSP = "tests/_harness/mock_lsp_server.py";
const MOCK_LSP_STUBBORN = "tests/_harness/mock_lsp_stubborn.py";
const X_OK: c_int = 1;

test "Client: initialize + didOpen → publishDiagnostics 端到端(mock LSP server)" {
    const a = testing.allocator;
    // POSIX 专属测试脚手架:mock server 是靠 shebang 直接当 argv[0] 执行的 .py 脚本,
    // Windows 既没有 shebang 也不能用 `_access(X_OK)` 判可执行(mode 只认 0/2/4/6)。
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    // mock 脚本不可执行(如异机)→ skip,不 45s 挂死。
    if (std.c.access(MOCK_LSP, X_OK) != 0) return;

    const argv = [_]?[*:0]const u8{ MOCK_LSP, null };
    var cl = Client.create(a, argv[0..], false, null) catch return;
    defer cl.shutdown();

    try cl.initialize("file:///tmp/proj");
    const path = "/tmp/proj/foo.zig";
    const ver = try cl.openFile(path, "const x = 1;\nconst y = 2;\nbad line here\n");
    _ = cl.waitForDiagnostics(path, ver, 5000);

    const diags = try cl.diagnosticsFor(a, path);
    defer freeDiags(a, diags);
    try testing.expect(diags.len >= 1);
    try testing.expectEqual(reporter.Severity.err, diags[0].severity);
    try testing.expect(std.mem.indexOf(u8, diags[0].message, "MOCK_LSP_DIAG") != null);
    try testing.expectEqualStrings("E123", diags[0].code);
    try testing.expectEqualStrings("mocklsp", diags[0].source);
    try testing.expectEqual(@as(u32, 2), diags[0].line); // 0-based line 2
    try testing.expectEqual(@as(u32, 4), diags[0].col);
}

test "Client: didChange 版本递增 + 诊断刷新(mock)" {
    const a = testing.allocator;
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // POSIX 专属:shebang .py 脚手架
    if (std.c.access(MOCK_LSP, X_OK) != 0) return;
    const argv = [_]?[*:0]const u8{ MOCK_LSP, null };
    var cl = Client.create(a, argv[0..], false, null) catch return;
    defer cl.shutdown();
    try cl.initialize("file:///tmp/proj");
    const path = "/tmp/proj/bar.py";
    const t0 = try cl.openFile(path, "line0\nline1\nx\n"); // wait_token(发送前 counter 快照)
    try testing.expectEqual(@as(u64, 0), t0.pushes); // 首次 didOpen 前 counter=0
    _ = cl.waitForDiagnostics(path, t0, 5000);
    // 二次编辑 → didChange → 新 publishDiagnostics 涨 counter。
    const t1 = try cl.openFile(path, "line0\nline1\nyy\n");
    try testing.expect(t1.pushes >= 1); // 首个 push 后 counter 已涨
    _ = cl.waitForDiagnostics(path, t1, 5000);
    const diags = try cl.diagnosticsFor(a, path);
    defer freeDiags(a, diags);
    try testing.expect(diags.len >= 1); // 刷新后仍有诊断
}

test "Client: shutdown 对 ignore-SIGTERM server 升级 SIGKILL 不挂死(Linus ③ 回归)" {
    const a = testing.allocator;
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // POSIX 专属:shebang .py 脚手架
    if (std.c.access(MOCK_LSP_STUBBORN, X_OK) != 0) return;
    const argv = [_]?[*:0]const u8{ MOCK_LSP_STUBBORN, null };
    var cl = Client.create(a, argv[0..], false, null) catch return;
    try cl.initialize("file:///tmp/proj");
    // 顽固 server 吞 SIGTERM 且不响应 shutdown:短 deadline 超时 → terminate SIGTERM 被吞 →
    // WNOHANG 查未死 → SIGKILL 强杀 → reader EOF → join **有界返回**。到这行没挂死即证升级生效。
    cl.shutdownWithTimeout(100);
}

test "Client: a window without a publish silences the path until the server publishes for it (#669)" {
    const a = testing.allocator;
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    if (std.c.access(MOCK_LSP, X_OK) != 0) return;
    const argv = [_]?[*:0]const u8{ MOCK_LSP, "--skip-first", null };
    var cl = Client.create(a, argv[0..], false, null) catch return;
    defer cl.shutdown();
    try cl.initialize("file:///tmp/proj");
    const path = "/tmp/proj/quiet.zig";

    const t0 = try cl.openFile(path, "a\n");
    try testing.expectEqual(DiagnosticsWait.timed_out, cl.waitForDiagnostics(path, t0, 300));
    // Nothing is in flight, so the silenced path must be skipped without waiting.
    try testing.expectEqual(DiagnosticsWait.skipped_silent, cl.waitForDiagnostics(path, t0, 5000));
    // The mock publishes for "b" at once and may beat the wait, which then sees the publish.
    const t1 = try cl.openFile(path, "b\n");
    const after_edit = cl.waitForDiagnostics(path, t1, 5000);
    try testing.expect(after_edit == .skipped_silent or after_edit == .published);
    cl.lock();
    var polls: usize = 0;
    while (cl.silent_paths.contains(path) and polls < 40) : (polls += 1) {
        _ = cl.cond.timedWait(&cl.mutex, WAIT_POLL_MS * std.time.ns_per_ms);
    }
    const still_silent = cl.silent_paths.contains(path);
    cl.unlock();
    try testing.expect(!still_silent);
    const t2 = try cl.openFile(path, "c\n");
    try testing.expectEqual(DiagnosticsWait.published, cl.waitForDiagnostics(path, t2, 5000));
}

test "Client: a seed push swallowed during the window does not silence the path (#669)" {
    const a = testing.allocator;
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    if (std.c.access(MOCK_LSP, X_OK) != 0) return;
    const argv = [_]?[*:0]const u8{ MOCK_LSP, null };
    var cl = Client.create(a, argv[0..], true, null) catch return;
    defer cl.shutdown();
    try cl.initialize("file:///tmp/proj");
    const path = "/tmp/proj/seeded.ts";

    const t0 = try cl.openFile(path, "a\n");
    try testing.expectEqual(DiagnosticsWait.timed_out, cl.waitForDiagnostics(path, t0, 300));
    const t1 = try cl.openFile(path, "b\n");
    try testing.expectEqual(DiagnosticsWait.published, cl.waitForDiagnostics(path, t1, 5000));
}

const WINDOW_MS: u64 = 4 * WAIT_POLL_MS;
/// 墙钟上限只兜底等待不收尾;多睡一片由睡满的分片时长判断,这里给负载高的机器留出调度延迟。
const WAIT_HANG_MS: u64 = 2 * WINDOW_MS;
const MIN_WAKEUPS: u64 = 2 * WINDOW_MS / WAIT_POLL_MS;

fn startMock(a: std.mem.Allocator, abort: ?transport_mod.AbortCheck) !*Client {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    if (std.c.access(MOCK_LSP, X_OK) != 0) return error.SkipZigTest;
    const argv = [_]?[*:0]const u8{ MOCK_LSP, "--silent", null };
    const cl = try Client.create(a, argv[0..], false, abort);
    errdefer cl.shutdown();
    try cl.initialize("file:///tmp/proj");
    return cl;
}

fn pushesSoFar(cl: *Client) u64 {
    cl.lock();
    defer cl.unlock();
    return cl.push_counter;
}

fn expectFullWindow(wait: []const u8, elapsed_ms: i64) !void {
    if (elapsed_ms < @as(i64, WINDOW_MS)) {
        std.debug.print("the {s} wait of {d} ms ended after {d} ms\n", .{ wait, WINDOW_MS, elapsed_ms });
        return error.WaitEndedEarly;
    }
    if (elapsed_ms >= @as(i64, WAIT_HANG_MS)) {
        std.debug.print("the {s} wait of {d} ms took {d} ms\n", .{ wait, WINDOW_MS, elapsed_ms });
        return error.WaitHung;
    }
}

fn lastWaitSleptMs(cl: *Client) u64 {
    cl.lock();
    defer cl.unlock();
    return cl.last_wait_slept_ns / std.time.ns_per_ms;
}

fn expectEndsAtWindow(cl: *Client, wait: []const u8, elapsed_ms: i64) !void {
    try expectFullWindow(wait, elapsed_ms);
    const slept_ms = lastWaitSleptMs(cl);
    if (slept_ms >= WINDOW_MS + WAIT_POLL_MS) {
        std.debug.print("the {s} wait of {d} ms slept {d} ms in timed-out slices\n", .{ wait, WINDOW_MS, slept_ms });
        return error.WaitOverran;
    }
}

fn expectWokenOften(wakeups: u64) !void {
    if (wakeups < MIN_WAKEUPS) {
        std.debug.print("only {d} wakeups during the wait, expected at least {d}\n", .{ wakeups, MIN_WAKEUPS });
        return error.WaitNotWokenOften;
    }
}

const AbortAtFirstSlice = struct {
    threadlocal var active: ?*AbortAtFirstSlice = null;

    slices: usize = 0,
    longest_slice_ns: u64 = 0,
    observed: bool = false,

    fn beginSlice(slice_ns: u64) void {
        const self = active orelse return;
        self.slices += 1;
        self.longest_slice_ns = @max(self.longest_slice_ns, slice_ns);
    }

    fn isAborted(ctx: *anyopaque) bool {
        const self: *AbortAtFirstSlice = @ptrCast(@alignCast(ctx));
        if (active != self or self.slices == 0) return false;
        self.observed = true;
        return true;
    }

    fn expectEnded(self: AbortAtFirstSlice, started_ms: i64) !void {
        try testing.expect(self.observed);
        try testing.expectEqual(@as(usize, 1), self.slices);
        try testing.expect(self.longest_slice_ns <= WAIT_POLL_MS * std.time.ns_per_ms);
        try testing.expect(util_time.nowMs() - started_ms < WAIT_HANG_MS);
    }
};

const WaitTraffic = struct {
    threadlocal var active: ?*WaitTraffic = null;

    cl: *Client,
    event: enum { echo, diagnostics },
    next: std.Io.Semaphore = .{},
    wakeups: u64 = 0,
    stop: std.atomic.Value(bool) = .init(false),
    sent: u64 = 0,

    fn start(self: *WaitTraffic) !std.Thread {
        const thread = try @import("platform").thread.spawn(.full, run, .{self});
        active = self;
        return thread;
    }

    fn finish(self: *WaitTraffic, thread: std.Thread) void {
        active = null;
        self.stop.store(true, .release);
        self.next.post(testing.io);
        thread.join();
    }

    fn run(self: *WaitTraffic) void {
        while (true) {
            self.next.waitUncancelable(testing.io);
            if (self.stop.load(.acquire)) return;
            switch (self.event) {
                .echo => {
                    const answer = self.cl.sendRequest("mock/echo", null, REQUEST_TIMEOUT_MS) catch return;
                    self.cl.allocator.free(answer);
                },
                .diagnostics => self.cl.sendNotification("mock/publish", "{\"uri\":\"file:///tmp/proj/other.zig\"}") catch return,
            }
            self.sent += 1;
        }
    }
};

test "Client: a diagnostics wait nothing wakes ends at its timeout (#741)" {
    const cl = try startMock(testing.allocator, null);
    defer cl.shutdown();
    const path = "/tmp/proj/quiet.zig";
    const token = try cl.openFile(path, "a\n");

    const started = util_time.nowMs();
    const outcome = cl.waitForDiagnostics(path, token, WINDOW_MS);
    const elapsed = util_time.nowMs() - started;

    try testing.expectEqual(DiagnosticsWait.timed_out, outcome);
    try expectEndsAtWindow(cl, "diagnostics", elapsed);
}

test "Client: a request wait nothing wakes ends at its timeout (#741)" {
    const cl = try startMock(testing.allocator, null);
    defer cl.shutdown();

    const started = util_time.nowMs();
    const answer = cl.sendRequest("mock/unanswered", null, WINDOW_MS);
    const elapsed = util_time.nowMs() - started;

    try testing.expectError(error.Timeout, answer);
    try expectEndsAtWindow(cl, "request", elapsed);
}

test "Client: a diagnostics wait woken by answers to other requests still lasts its timeout (#741)" {
    const cl = try startMock(testing.allocator, null);
    defer cl.shutdown();
    const path = "/tmp/proj/quiet.zig";
    const token = try cl.openFile(path, "a\n");

    var traffic: WaitTraffic = .{ .cl = cl, .event = .echo };
    const requester = try traffic.start();
    const started = util_time.nowMs();
    const outcome = cl.waitForDiagnostics(path, token, WINDOW_MS);
    const elapsed = util_time.nowMs() - started;
    traffic.finish(requester);

    try testing.expectEqual(DiagnosticsWait.timed_out, outcome);
    try expectFullWindow("diagnostics", elapsed);
    try testing.expect(traffic.sent >= MIN_WAKEUPS);
    try expectWokenOften(traffic.wakeups);
}

test "Client: a request wait woken by diagnostics for another file still lasts its timeout (#741)" {
    const cl = try startMock(testing.allocator, null);
    defer cl.shutdown();
    const pushes_before = pushesSoFar(cl);
    var traffic: WaitTraffic = .{ .cl = cl, .event = .diagnostics };
    const publisher = try traffic.start();
    const started = util_time.nowMs();
    const answer = cl.sendRequest("mock/unanswered", null, WINDOW_MS);
    const elapsed = util_time.nowMs() - started;
    const pushes = pushesSoFar(cl) - pushes_before;
    traffic.finish(publisher);

    try testing.expectError(error.Timeout, answer);
    try expectFullWindow("request", elapsed);
    try testing.expect(pushes >= MIN_WAKEUPS);
    try expectWokenOften(traffic.wakeups);
}

test "Client: an abort still ends a wait at its next poll slice (#741)" {
    var abort: AbortAtFirstSlice = .{};
    const cl = try startMock(testing.allocator, .{ .ctx = &abort, .isAbortedFn = AbortAtFirstSlice.isAborted });
    defer cl.shutdown();
    const path = "/tmp/proj/quiet.zig";
    const token = try cl.openFile(path, "a\n");

    AbortAtFirstSlice.active = &abort;
    defer AbortAtFirstSlice.active = null;
    const diagnostics_started = util_time.nowMs();
    const outcome = cl.waitForDiagnostics(path, token, 10 * WAIT_POLL_MS);
    try testing.expectEqual(DiagnosticsWait.aborted, outcome);
    try abort.expectEnded(diagnostics_started);

    abort = .{};
    const request_started = util_time.nowMs();
    const answer = cl.sendRequest("mock/unanswered", null, 10 * WAIT_POLL_MS);
    try testing.expectError(error.Timeout, answer);
    try abort.expectEnded(request_started);
}

test "pathToUri and uriToPath handle POSIX, Windows drive, UNC, and verbatim paths" {
    const a = testing.allocator;
    const cases = [_]struct { input: []const u8, uri: []const u8, roundtrip: []const u8 }{
        .{ .input = "/tmp/proj/a.zig", .uri = "file:///tmp/proj/a.zig", .roundtrip = "/tmp/proj/a.zig" },
        .{ .input = "/tmp/my proj/a#1.zig", .uri = "file:///tmp/my%20proj/a%231.zig", .roundtrip = "/tmp/my proj/a#1.zig" },
        .{ .input = "C:\\proj\\a.zig", .uri = "file:///c%3A/proj/a.zig", .roundtrip = "C:\\proj\\a.zig" },
        .{ .input = "c:/proj/my file.zig", .uri = "file:///c%3A/proj/my%20file.zig", .roundtrip = "C:\\proj\\my file.zig" },
        .{ .input = "\\\\?\\C:\\proj\\a.zig", .uri = "file:///c%3A/proj/a.zig", .roundtrip = "C:\\proj\\a.zig" },
        .{ .input = "\\\\server\\share\\dir\\a.zig", .uri = "file://server/share/dir/a.zig", .roundtrip = "\\\\server\\share\\dir\\a.zig" },
        .{ .input = "\\\\?\\UNC\\server\\share\\dir\\my file.zig", .uri = "file://server/share/dir/my%20file.zig", .roundtrip = "\\\\server\\share\\dir\\my file.zig" },
        .{ .input = "//server/share/a.zig", .uri = "file://server/share/a.zig", .roundtrip = "\\\\server\\share\\a.zig" },
        .{ .input = "C:", .uri = "file:///c%3A", .roundtrip = "C:" },
    };
    for (cases) |c| {
        const uri = try pathToUri(a, c.input);
        defer a.free(uri);
        try testing.expectEqualStrings(c.uri, uri);
        const decoded = try uriToPath(a, uri);
        defer a.free(decoded);
        try testing.expectEqualStrings(c.roundtrip, decoded);
    }
    const local_drive = try uriToPath(a, "file://localhost/c%3a/proj/a.zig");
    defer a.free(local_drive);
    try testing.expectEqualStrings("C:\\proj\\a.zig", local_drive);
    const local_posix = try uriToPath(a, "file://localhost/tmp/a.zig");
    defer a.free(local_posix);
    try testing.expectEqualStrings("/tmp/a.zig", local_posix);
    const raw_drive = try uriToPath(a, "file:///C:/proj/a.zig");
    defer a.free(raw_drive);
    try testing.expectEqualStrings("C:\\proj\\a.zig", raw_drive);
    const passthrough = try uriToPath(a, "untitled:buffer-1");
    defer a.free(passthrough);
    try testing.expectEqualStrings("untitled:buffer-1", passthrough);

    const oom_check = struct {
        fn run(alloc: std.mem.Allocator) !void {
            const p1 = try uriToPath(alloc, "file://server/share/a.zig");
            alloc.free(p1);
            const p2 = try uriToPath(alloc, "file:///c%3A/proj/a.zig");
            alloc.free(p2);
        }
    };
    try testing.checkAllAllocationFailures(a, oom_check.run, .{});
}

test "Client normalizes Windows path variants across publish, diagnosticsFor, and waitForDiagnostics" {
    const cl = try startMock(testing.allocator, null);
    defer cl.shutdown();

    const canonical = "C:\\proj\\a.zig";
    const alt_slash = "c:/proj/a.zig";
    const alt_verbatim = "\\\\?\\C:\\proj\\a.zig";

    const json_msg =
        \\{"jsonrpc":"2.0","method":"textDocument/publishDiagnostics","params":{"uri":"file:///c%3A/proj/a.zig","version":1,"diagnostics":[{"range":{"start":{"line":0,"character":0},"end":{"line":0,"character":1}},"severity":1,"message":"boom"}]}}
    ;
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, json_msg, .{});
    defer parsed.deinit();

    const before_token: WaitToken = blk: {
        cl.lock();
        defer cl.unlock();
        break :blk .{ .pushes = cl.push_counter, .received = cl.received_counter };
    };
    cl.handleNotification("textDocument/publishDiagnostics", parsed.value);

    for ([_][]const u8{ canonical, alt_slash, alt_verbatim }) |variant| {
        const diags = try cl.diagnosticsFor(testing.allocator, variant);
        defer {
            for (diags) |d| freeDiag(testing.allocator, d);
            testing.allocator.free(diags);
        }
        try testing.expectEqual(@as(usize, 1), diags.len);
        try testing.expectEqualStrings("boom", diags[0].message);

        const outcome = cl.waitForDiagnostics(variant, before_token, 50);
        try testing.expectEqual(DiagnosticsWait.published, outcome);
    }

    const token_a = try cl.openFile(alt_slash, "const x = 1;\n");
    _ = token_a;
    const token_b = try cl.openFile(alt_verbatim, "const x = 2;\n");
    _ = token_b;
    cl.lock();
    defer cl.unlock();
    try testing.expectEqual(@as(usize, 1), cl.files.count());
    try testing.expectEqual(@as(i64, 1), cl.files.get(canonical).?);
}
