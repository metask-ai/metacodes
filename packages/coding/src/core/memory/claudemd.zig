//! 通道 A:CLAUDE.md 加载链。
//!
//! 对齐 cc/src/utils/claudemd.ts:getMemoryFiles。职责:
//!   1. 向上递归收集 cwd→root 每层的 CLAUDE.md / .claude/CLAUDE.md / CLAUDE.local.md
//!   2. 加 User 级 ~/.claude/CLAUDE.md + ~/.metacodes/AGENTS.md(原生)
//!   3. 每个文件过 @import 递归内联(import.zig)
//!   4. 每块带标签 `Contents of <abs> (<desc>):`
//!   5. 顺序:User → Project(根→cwd) → Local,后加载者优先级最高(对齐 cc)
//!
//! 输出是**拼接好的纯文本**(不含 system-reminder 包裹)——包裹由 user_context.zig 做,
//! 因为同一文本既要进主 session user-context,也要进 subagent system prompt(preload)。
//!
//! AutoMem(memdir MEMORY.md)不在此加载——由 memdir.zig 单独追加(它有截断逻辑)。

const std = @import("std");
const pfs = @import("platform").fs;
const import_mod = @import("import.zig");

/// cc claudemd.ts:89 原文,一字不差。注入在 claudeMd 段最前。
pub const MEMORY_INSTRUCTION_PROMPT =
    "Codebase and user instructions are shown below. Be sure to adhere to these instructions. IMPORTANT: These instructions OVERRIDE any default behavior and you MUST follow them exactly as written.";

/// 各层描述字面量(对齐 cc,本会话 system-reminder 实证)。
const DESC_USER = "user's private global instructions for all projects";
const DESC_PROJECT = "project instructions, checked into the codebase";
const DESC_LOCAL = "user's private project instructions, not checked into git";

pub const LoadOptions = struct {
    /// 起始目录(通常 cwd)。从此向上递归到文件系统根收集 Project/Local 链。
    cwd: []const u8 = "",
    /// HOME,用于 User 级 ~/.claude/CLAUDE.md 与 import 的 `~` 展开。
    home: []const u8 = "",
    /// 状态根(util/state_root.zig):User 级 `<state_root>/AGENTS.md`。"" 跳过。
    state_root: []const u8 = "",
};

/// 读文件全文(posix,仿 import.zig)。返回 owned;不存在/读失败返回对应 error。
fn readFileAlloc(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    const path_z = try allocator.dupeZ(u8, path);
    defer allocator.free(path_z);
    const fd = pfs.openZ(path_z, .{ .ACCMODE = .RDONLY }, 0) catch return error.NotFound;
    defer pfs.close(fd);
    var buf: [65536]u8 = undefined;
    var result = std.ArrayList(u8).empty;
    errdefer result.deinit(allocator);
    var total: usize = 0;
    while (true) {
        const n = pfs.readZ(fd, &buf) catch return error.ReadError;
        if (n == 0) break;
        total += n;
        if (total > 4 * 1024 * 1024) return error.FileTooLarge;
        try result.appendSlice(allocator, buf[0..n]);
    }
    return result.toOwnedSlice(allocator);
}

/// 把单个 CLAUDE.md 文件读出 → @import 展开 → 带标签写进 out。
/// 文件不存在/空 静默跳过。base_dir = 文件所在目录(import 基准)。
fn appendFile(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    abs_path: []const u8,
    desc: []const u8,
    home: []const u8,
) !void {
    const raw = readFileAlloc(allocator, abs_path) catch return;
    defer allocator.free(raw);
    if (std.mem.trim(u8, raw, " \t\r\n").len == 0) return;

    const base_dir = std.fs.path.dirname(abs_path) orelse ".";
    const expanded = import_mod.expandImports(allocator, raw, base_dir, home) catch try allocator.dupe(u8, raw);
    defer allocator.free(expanded);

    if (out.items.len > 0) try out.appendSlice(allocator, "\n\n");
    const header = try std.fmt.allocPrint(allocator, "Contents of {s} ({s}):\n\n", .{ abs_path, desc });
    defer allocator.free(header);
    try out.appendSlice(allocator, header);
    try out.appendSlice(allocator, expanded);
}

fn samePhysicalFile(a: []const u8, b: []const u8) bool {
    var a_z: [std.fs.max_path_bytes]u8 = undefined;
    var b_z: [std.fs.max_path_bytes]u8 = undefined;
    var a_buf: [std.fs.max_path_bytes]u8 = undefined;
    var b_buf: [std.fs.max_path_bytes]u8 = undefined;
    const a_path = std.fmt.bufPrintZ(&a_z, "{s}", .{a}) catch return false;
    const b_path = std.fmt.bufPrintZ(&b_z, "{s}", .{b}) catch return false;
    const a_final = pfs.finalPath(a_path.ptr, &a_buf) orelse return false;
    const b_final = pfs.finalPath(b_path.ptr, &b_buf) orelse return false;
    return std.mem.eql(u8, std.mem.span(a_final), std.mem.span(b_final));
}

/// 收集 cwd 向上到根的所有祖先目录,**反转成 根→cwd 顺序**返回(owned 数组,owned 字符串)。
/// 越靠近 cwd 的越靠后 = 优先级越高(对齐 cc dirs.reverse())。
fn ancestorDirs(allocator: std.mem.Allocator, cwd: []const u8) ![][]u8 {
    var list = std.ArrayList([]u8).empty;
    errdefer {
        for (list.items) |d| allocator.free(d);
        list.deinit(allocator);
    }
    var cur: []const u8 = cwd;
    while (true) {
        const duped = try allocator.dupe(u8, cur);
        errdefer allocator.free(duped);
        try list.append(allocator, duped);
        const parent = std.fs.path.dirname(cur) orelse break;
        if (std.mem.eql(u8, parent, cur)) break; // 到根
        cur = parent;
    }
    // 反转:当前 list 是 cwd→根,反成 根→cwd
    std.mem.reverse([]u8, list.items);
    return list.toOwnedSlice(allocator);
}

/// 加载完整 CLAUDE.md 链,返回拼接好的纯文本(owned)。无内容返回空串(owned)。
///
/// 顺序(后者优先级高,放后面):
///   User(~/.claude/CLAUDE.md, <state_root>/AGENTS.md)
///   → Project(根→cwd 每层 CLAUDE.md + .claude/CLAUDE.md)
///   → Local(根→cwd 每层 CLAUDE.local.md)
pub fn load(allocator: std.mem.Allocator, opts: LoadOptions) ![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);

    // 1. User 级
    if (opts.home.len > 0) {
        const user_path = try std.fmt.allocPrint(allocator, "{s}/.claude/CLAUDE.md", .{opts.home});
        defer allocator.free(user_path);
        try appendFile(allocator, &out, user_path, DESC_USER, opts.home);
    }
    if (opts.state_root.len > 0) {
        // metacodes 原生用户级记忆(<state_root>/AGENTS.md,业界通用 AGENTS.md 约定),
        // 放最后 = 用户级最高优先。
        const agent_path = try std.fmt.allocPrint(allocator, "{s}/AGENTS.md", .{opts.state_root});
        defer allocator.free(agent_path);
        try appendFile(allocator, &out, agent_path, DESC_USER, opts.home);
    }

    // 2+3. Project + Local 链(向上递归,根→cwd 顺序)
    if (opts.cwd.len > 0) {
        const dirs = try ancestorDirs(allocator, opts.cwd);
        defer {
            for (dirs) |d| allocator.free(d);
            allocator.free(dirs);
        }
        // Project:每层 <dir>/CLAUDE.md + <dir>/.claude/CLAUDE.md
        for (dirs) |dir| {
            const p1 = try std.fmt.allocPrint(allocator, "{s}/CLAUDE.md", .{dir});
            defer allocator.free(p1);
            const p3 = try std.fmt.allocPrint(allocator, "{s}/AGENTS.md", .{dir});
            defer allocator.free(p3);
            if (!samePhysicalFile(p1, p3)) try appendFile(allocator, &out, p1, DESC_PROJECT, opts.home);

            const p2 = try std.fmt.allocPrint(allocator, "{s}/.claude/CLAUDE.md", .{dir});
            defer allocator.free(p2);
            try appendFile(allocator, &out, p2, DESC_PROJECT, opts.home);

            // AGENTS.md:metacodes 原生 = 业界通用约定同一文件(codex/其它 agent 工具互操作)。
            // 放 CLAUDE.md 之后 = 该层内 AGENTS.md 优先。
            try appendFile(allocator, &out, p3, DESC_PROJECT, opts.home);

            // 收纳进原生目录的变体(<dir>/.metacodes/AGENTS.md),该层最高。
            const p4 = try std.fmt.allocPrint(allocator, "{s}/.metacodes/AGENTS.md", .{dir});
            defer allocator.free(p4);
            try appendFile(allocator, &out, p4, DESC_PROJECT, opts.home);
        }
        // Local:每层 <dir>/CLAUDE.local.md(优先级最高,放最后)
        for (dirs) |dir| {
            const pl = try std.fmt.allocPrint(allocator, "{s}/CLAUDE.local.md", .{dir});
            defer allocator.free(pl);
            try appendFile(allocator, &out, pl, DESC_LOCAL, opts.home);
        }
    }

    return out.toOwnedSlice(allocator);
}

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;

/// 测试 helper:把 TmpDir 解析成绝对路径(owned)。
/// realpath 失败**不回退相对路径**:`.zig-cache/tmp/` 是所有并发测试进程共享的目录,
/// 解析失败意味着环境不对(cwd 不是 build root / 目录被并发删掉)。悄悄返回相对路径
/// 只会让下游断言以莫名其妙的方式失败,掩盖真因。报错,让环境问题自己显形。
fn tmpAbsPath(allocator: std.mem.Allocator, tmp: *const std.testing.TmpDir) ![]u8 {
    const rel = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(rel);
    if (rel.len + 1 > std.fs.max_path_bytes) return error.TmpDirPathTooLong;
    var path_z: [std.fs.max_path_bytes]u8 = undefined;
    @memcpy(path_z[0..rel.len], rel);
    path_z[rel.len] = 0;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const res = pfs.realpath(@ptrCast(&path_z), &buf) orelse return error.TmpDirPathUnresolved;
    return allocator.dupe(u8, std.mem.span(@as([*:0]u8, @ptrCast(res))));
}

fn writeFileAt(dir_abs: []const u8, name: []const u8, data: []const u8) !void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrintZ(&buf, "{s}/{s}", .{ dir_abs, name });
    const fd = try pfs.openZ(path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
    defer pfs.close(fd);
    var written: usize = 0;
    while (written < data.len) {
        const n = pfs.write(fd, data[written..]);
        if (n < 0) return error.WriteFailed;
        written += @intCast(n);
    }
}

fn mkdirAt(dir_abs: []const u8, name: []const u8) !void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrintZ(&buf, "{s}/{s}", .{ dir_abs, name });
    if (pfs.mkdir(path, 0o755) != 0 and !pfs.lastErrnoIs(.EXIST)) return error.MkdirFailed;
}

test "load: no own CLAUDE.md in leaf dir contributes nothing from leaf" {
    // 注意:向上递归会吃到真实祖先目录(项目根)的 CLAUDE.md——这是 cc 的正确行为。
    // 故这里只断言"叶子目录没写文件 → 输出里没有叶子目录路径的 Contents 标签"。
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmpAbsPath(a, &tmp);
    defer a.free(dir);

    const out = try load(a, .{ .cwd = dir, .home = "" });
    defer a.free(out);
    // 叶子目录自己的 CLAUDE.md 路径不应作为标签出现(因为不存在)
    const leaf_tag = try std.fmt.allocPrint(a, "Contents of {s}/CLAUDE.md", .{dir});
    defer a.free(leaf_tag);
    try testing.expect(std.mem.indexOf(u8, out, leaf_tag) == null);
}

test "load: project CLAUDE.md with label" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmpAbsPath(a, &tmp);
    defer a.free(dir);
    try writeFileAt(dir, "CLAUDE.md", "PROJECT-RULES-HERE");

    const out = try load(a, .{ .cwd = dir, .home = "" });
    defer a.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "PROJECT-RULES-HERE") != null);
    try testing.expect(std.mem.indexOf(u8, out, "Contents of ") != null);
    try testing.expect(std.mem.indexOf(u8, out, "(project instructions, checked into the codebase):") != null);
}

test "load: 项目 AGENTS.md 与 CLAUDE.md 共存,AGENTS.md 优先;.metacodes/AGENTS.md 该层最高" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmpAbsPath(a, &tmp);
    defer a.free(dir);
    try writeFileAt(dir, "CLAUDE.md", "CLAUDE-CONTENT");
    try writeFileAt(dir, "AGENTS.md", "AGENTS-CONTENT");
    try mkdirAt(dir, ".metacodes");
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const meta_dir = try std.fmt.bufPrint(&buf, "{s}/.metacodes", .{dir});
    try writeFileAt(meta_dir, "AGENTS.md", "META-AGENTS-CONTENT");

    const out = try load(a, .{ .cwd = dir, .home = "" });
    defer a.free(out);
    // 共存都加载(decision:AGENTS.md 原生 + CLAUDE.md cc 互操作)。
    try testing.expect(std.mem.indexOf(u8, out, "CLAUDE-CONTENT") != null);
    try testing.expect(std.mem.indexOf(u8, out, "AGENTS-CONTENT") != null);
    try testing.expect(std.mem.indexOf(u8, out, "META-AGENTS-CONTENT") != null);
    // 同层优先级:CLAUDE.md < AGENTS.md < .metacodes/AGENTS.md(后加载覆盖)。
    try testing.expect(std.mem.indexOf(u8, out, "AGENTS-CONTENT").? > std.mem.indexOf(u8, out, "CLAUDE-CONTENT").?);
    try testing.expect(std.mem.indexOf(u8, out, "META-AGENTS-CONTENT").? > std.mem.indexOf(u8, out, "AGENTS-CONTENT").?);
}

test "load: 用户级 <state_root>/AGENTS.md 与 ~/.claude/CLAUDE.md 共存,原生最高优先" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmpAbsPath(a, &tmp);
    defer a.free(home);
    // 建 ~/.claude/CLAUDE.md + ~/.metacodes/AGENTS.md
    try mkdirAt(home, ".claude");
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const claude_dir = try std.fmt.bufPrint(&buf, "{s}/.claude", .{home});
    try writeFileAt(claude_dir, "CLAUDE.md", "USER-CLAUDE-RULES");
    try mkdirAt(home, ".metacodes");
    var buf2: [std.fs.max_path_bytes]u8 = undefined;
    const meta_dir = try std.fmt.bufPrint(&buf2, "{s}/.metacodes", .{home});
    try writeFileAt(meta_dir, "AGENTS.md", "USER-AGENT-NATIVE-RULES");

    const out = try load(a, .{ .cwd = "", .home = home, .state_root = meta_dir });
    defer a.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "USER-CLAUDE-RULES") != null);
    try testing.expect(std.mem.indexOf(u8, out, "USER-AGENT-NATIVE-RULES") != null);
    // 原生 AGENTS.md 在 CLAUDE.md 之后 = 用户级最高优先。
    try testing.expect(std.mem.indexOf(u8, out, "USER-AGENT-NATIVE-RULES").? > std.mem.indexOf(u8, out, "USER-CLAUDE-RULES").?);
}

test "load: a CLAUDE.md that links to the same layer's AGENTS.md is loaded once" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmpAbsPath(a, &tmp);
    defer a.free(dir);
    try writeFileAt(dir, "AGENTS.md", "SHARED-RULES");
    var link_buf: [std.fs.max_path_bytes]u8 = undefined;
    const link = try std.fmt.bufPrintZ(&link_buf, "{s}/CLAUDE.md", .{dir});
    if (std.c.symlink("AGENTS.md", link.ptr) != 0) return error.SkipZigTest;

    const out = try load(a, .{ .cwd = dir, .home = "" });
    defer a.free(out);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, out, "SHARED-RULES"));
    try testing.expect(std.mem.indexOf(u8, out, "/AGENTS.md (") != null);
}

test "load: upward recursion root->cwd order" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmpAbsPath(a, &tmp);
    defer a.free(base);
    // base/CLAUDE.md (parent) + base/sub/CLAUDE.md (child)
    try writeFileAt(base, "CLAUDE.md", "PARENT-MARK");
    try mkdirAt(base, "sub");
    const sub = try std.fmt.allocPrint(a, "{s}/sub", .{base});
    defer a.free(sub);
    try writeFileAt(sub, "CLAUDE.md", "CHILD-MARK");

    const out = try load(a, .{ .cwd = sub, .home = "" });
    defer a.free(out);
    const pi = std.mem.indexOf(u8, out, "PARENT-MARK");
    const ci = std.mem.indexOf(u8, out, "CHILD-MARK");
    try testing.expect(pi != null);
    try testing.expect(ci != null);
    // 根→cwd 顺序:parent 在前,child 在后(优先级高)
    try testing.expect(pi.? < ci.?);
}

test "load: @import expanded inside CLAUDE.md" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmpAbsPath(a, &tmp);
    defer a.free(dir);
    try writeFileAt(dir, "CLAUDE.md", "main @extra.md done");
    try writeFileAt(dir, "extra.md", "EXTRA-IMPORTED");

    const out = try load(a, .{ .cwd = dir, .home = "" });
    defer a.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "EXTRA-IMPORTED") != null);
}

test "load: local higher priority than project" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmpAbsPath(a, &tmp);
    defer a.free(dir);
    try writeFileAt(dir, "CLAUDE.md", "PROJECT-PRIORITY-MARK");
    try writeFileAt(dir, "CLAUDE.local.md", "LOCAL-PRIORITY-MARK");

    const out = try load(a, .{ .cwd = dir, .home = "" });
    defer a.free(out);
    const proj = std.mem.indexOf(u8, out, "PROJECT-PRIORITY-MARK").?;
    const local = std.mem.indexOf(u8, out, "LOCAL-PRIORITY-MARK").?;
    try testing.expect(proj < local); // local 放后面 = 优先级高
    try testing.expect(std.mem.indexOf(u8, out, "not checked into git):") != null);
}

test "ancestorDirs and load free every allocation on OutOfMemory" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmpAbsPath(a, &tmp);
    defer a.free(base);

    const leaf = try std.fs.path.join(a, &.{
        base, "d1", "d2", "d3", "d4", "d5", "d6", "d7", "d8", "d9", "d10", "d11", "d12",
    });
    defer a.free(leaf);

    {
        var failing_first_append = testing.FailingAllocator.init(a, .{
            .fail_index = 1,
            .resize_fail_index = 0,
        });
        try testing.expectError(error.OutOfMemory, ancestorDirs(failing_first_append.allocator(), leaf));
        try testing.expectEqual(@as(usize, 1), failing_first_append.allocations);
        try testing.expectEqual(@as(usize, 1), failing_first_append.deallocations);
    }

    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing = testing.FailingAllocator.init(a, .{
            .fail_index = fail_index,
            .resize_fail_index = 0,
        });
        const fa = failing.allocator();
        if (ancestorDirs(fa, leaf)) |dirs| {
            defer {
                for (dirs) |d| fa.free(d);
                fa.free(dirs);
            }
            try testing.expect(!failing.has_induced_failure);
            try testing.expect(dirs.len > 12);
            try testing.expectEqualStrings(leaf, dirs[dirs.len - 1]);
            break;
        } else |err| {
            try testing.expectEqual(error.OutOfMemory, err);
        }
    }
    try testing.expect(fail_index > 12);

    try writeFileAt(base, "CLAUDE.md", "OOM-PROJECT-RULES");
    var load_fail_index: usize = 0;
    while (true) : (load_fail_index += 1) {
        var failing = testing.FailingAllocator.init(a, .{
            .fail_index = load_fail_index,
            .resize_fail_index = 0,
        });
        const fa = failing.allocator();
        if (load(fa, .{ .cwd = base, .home = base, .state_root = base })) |out| {
            fa.free(out);
            if (!failing.has_induced_failure) break;
        } else |err| {
            try testing.expectEqual(error.OutOfMemory, err);
        }
    }
    try testing.expect(load_fail_index > 5);
}
