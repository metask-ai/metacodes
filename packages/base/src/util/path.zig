//! 统一路径归一化层(纯字符串变换,不碰文件系统)。
//!
//! 为什么需要:工具用 execve(不经 shell)或直接 syscall(openat/open/chdir)落地路径,
//! `~` 是 **shell** 展开语法,这两条路都不认 → `~/foo` 被当成字面名为 `~` 的目录 → 找不到。
//! 本模块在路径进 syscall/execve **之前**做归一化:展开 `~`、折叠 `//`/`.`/`..`、拦 null byte。
//!
//! 设计决策(对齐 cc/src/utils/path.ts,见 doc 计划):
//! - **默认只展开 `~` + 词法折叠,不 resolve 到绝对**:resolve 相对→绝对会改变 rg 输出的
//!   路径前缀(`src/x`→`/abs/src/x`),破坏现有输出契约。`resolve_relative` 作可选参数留接口。
//! - **不展开 `$VAR`/`%VAR%`**:`$` 在 POSIX 路径里是合法文件名字符,展开会破坏 `cost$5.txt`。
//!   需要变量的走 Bash 工具(经 shell 自己展开)。
//! - **Windows 预留**:分隔符用 `std.fs.path.sep`;HOME 由调用方传入(不在此读 getenv);
//!   盘符/UNC 处理留 `normalizeWindowsPrefix` 桩(POSIX no-op)。
//!
//! traversal 校验只匹配作为**完整路径段**的 `..`(段边界由 sep 界定),不误杀 `my..file.txt`。

const std = @import("std");
const builtin = @import("builtin");
const fs = @import("fs.zig");

const sep = std.fs.path.sep;

pub const PathError = error{
    EmbeddedNullByte, // 路径含 \0(C 字符串会被截断 → 静默读错文件,安全洞)
    NoHome, // 路径以 ~ 开头但 home 为空
    PathTooLong,
    OutOfMemory,
    GetCwdFailed, // resolve_relative=true 且 base_dir 空时回退 getCwd 失败
};

pub const NormalizeOptions = struct {
    /// 调用方传 ctx.home_dir(可空)。展开 `~` 用。
    home: []const u8,
    /// 调用方传 ctx.cwd_abs(可空)。resolve_relative 时用;空则回退 getCwd。
    base_dir: []const u8 = "",
    /// 默认 false(只展开 ~ + 词法折叠)；embedding AgentSession 开启后，相对路径 resolve 成绝对。
    resolve_relative: bool = false,
};

/// 归一化一个用户/模型提供的路径。返回 allocator-owned 新串。
///
/// 严格顺序:
///   ① null byte 检查 → EmbeddedNullByte
///   ② trim 后为空 → "." (resolve_relative 则为 base_dir)
///   ③ ~ / ~/x 展开(home 空 → NoHome)。**先于词法折叠与 traversal 校验**
///   ④ (Windows)盘符/UNC 前缀归一化 —— POSIX 为 no-op
///   ⑤ resolve_relative 且非绝对 → 前缀 base_dir(或 getCwd)
///   ⑥ 词法折叠:重复 sep、移除 "." 段、消解 ".." 段(保留越根的 ..,留给 traversal 校验抓)
pub fn normalize(allocator: std.mem.Allocator, path: []const u8, opts: NormalizeOptions) PathError![]u8 {
    // ① null byte:所有工具最终落 C 字符串,\0 截断是静默安全洞,最前面一次拦掉。
    if (std.mem.indexOfScalar(u8, path, 0) != null) return error.EmbeddedNullByte;

    // ② trim 空白后为空
    const trimmed = std.mem.trim(u8, path, " \t\r\n");
    if (trimmed.len == 0) {
        const base = if (opts.resolve_relative) try resolveBase(allocator, opts) else null;
        if (base) |b| return b; // resolveBase 已 owned
        return allocator.dupe(u8, ".");
    }

    // ③ ~ 展开(先于一切)。生成中间 owned 串 expanded。
    var expanded_buf: ?[]u8 = null;
    defer if (expanded_buf) |b| allocator.free(b);
    const expanded: []const u8 = blk: {
        if (std.mem.eql(u8, trimmed, "~")) {
            if (opts.home.len == 0) return error.NoHome;
            break :blk opts.home;
        }
        if (std.mem.startsWith(u8, trimmed, "~/")) {
            if (opts.home.len == 0) return error.NoHome;
            // home + sep + rest(rest 去掉 "~/")
            const rest = trimmed[2..];
            const joined = try std.fmt.allocPrint(allocator, "{s}{c}{s}", .{ opts.home, sep, rest });
            expanded_buf = joined;
            break :blk joined;
        }
        // ~user/... 不碰(需 passwd 查询;工具场景几乎不用),原样进折叠。
        break :blk trimmed;
    };

    // ④ Windows 盘符/UNC 前缀(POSIX no-op)。
    // 返回可能 owned 的串;owned 时挂 win_buf 释放。
    var win_buf: ?[]u8 = null;
    defer if (win_buf) |b| allocator.free(b);
    const after_win = try normalizeWindowsPrefix(allocator, expanded, &win_buf);

    // ⑤ resolve_relative:非绝对 → 前缀 base。
    var resolved_buf: ?[]u8 = null;
    defer if (resolved_buf) |b| allocator.free(b);
    const to_fold: []const u8 = blk: {
        if (opts.resolve_relative and !std.fs.path.isAbsolute(after_win)) {
            const base = try resolveBase(allocator, opts);
            defer allocator.free(base);
            const joined = try std.fmt.allocPrint(allocator, "{s}{c}{s}", .{ base, sep, after_win });
            resolved_buf = joined;
            break :blk joined;
        }
        break :blk after_win;
    };

    // ⑥ 词法折叠。
    return foldLexical(allocator, to_fold);
}

/// 词法折叠:split on sep → 丢空段和 "." → ".." 弹栈(保留越根的 ..)→ 重组。
/// 保留绝对性(首字符是 sep)。不碰文件系统(不解析 symlink,路径不存在也能折叠)。
fn foldLexical(allocator: std.mem.Allocator, path: []const u8) PathError![]u8 {
    return foldLexicalForPlatform(allocator, path, @import("builtin").os.tag == .windows);
}

fn foldLexicalForPlatform(allocator: std.mem.Allocator, path: []const u8, win: bool) PathError![]u8 {
    var body = switch (toolPathForm(path, win)) {
        .verbatim_drive => |rest| rest,
        .plain, .network_or_device => path,
    };
    var drive: []const u8 = "";
    if (win and body.len >= 2 and std.ascii.isAlphabetic(body[0]) and body[1] == ':') {
        drive = body[0..2];
        body = body[2..];
    }
    const is_abs = body.len > 0 and isSepChar(body[0], win);
    const rooted = is_abs or drive.len > 0;

    var segs = std.ArrayList([]const u8).empty;
    defer segs.deinit(allocator);

    var start: usize = 0;
    var i: usize = 0;
    while (i <= body.len) : (i += 1) {
        if (i != body.len and !isSepChar(body[i], win)) continue;
        const s = body[start..i];
        start = i + 1;
        if (s.len == 0) continue; // 重复/前导/尾随分隔符
        if (std.mem.eql(u8, s, ".")) continue; // "." 段移除
        if (std.mem.eql(u8, s, "..")) {
            if (segs.items.len > 0 and !std.mem.eql(u8, segs.items[segs.items.len - 1], "..")) {
                _ = segs.pop();
                continue;
            }
            if (rooted) continue; // 已到根/驱动器根 → 丢弃
            // 相对越根:保留 ".." 段
        }
        try segs.append(allocator, s);
    }

    // 重组(输出 '/')。
    var out = std.ArrayList(u8).empty;
    defer out.deinit(allocator);
    if (drive.len > 0) try out.appendSlice(allocator, drive);
    if (rooted) try out.append(allocator, '/');
    for (segs.items, 0..) |s, k| {
        if (k > 0) try out.append(allocator, '/');
        try out.appendSlice(allocator, s);
    }
    if (out.items.len == 0) {
        return allocator.dupe(u8, if (is_abs) "/" else ".");
    }
    return out.toOwnedSlice(allocator);
}

inline fn isSepChar(c: u8, win: bool) bool {
    return c == '/' or (win and c == '\\');
}

/// 解析 base_dir:opts.base_dir 非空用它,否则 getCwd。返回 owned。
fn resolveBase(allocator: std.mem.Allocator, opts: NormalizeOptions) PathError![]u8 {
    if (opts.base_dir.len > 0) return allocator.dupe(u8, opts.base_dir);
    return fs.getCwd(allocator) catch return error.GetCwdFailed;
}

/// Windows 盘符 / `/c/Users`→`C:\` / UNC 前缀归一化。
/// POSIX 编译时是 no-op(返回原串借用,不分配,out_buf 保持 null)。
/// Windows 分支待实现(留接口防 NTLM 凭证泄漏等)。
fn normalizeWindowsPrefix(allocator: std.mem.Allocator, path: []const u8, out_buf: *?[]u8) PathError![]const u8 {
    _ = allocator;
    _ = out_buf;
    if (builtin.os.tag != .windows) return path; // POSIX no-op
    // TODO(windows): `/c/Users/...`→`C:\Users\...` 转换;UNC(`\\`)防 NTLM 凭证泄漏。
    // 目前 cc-zig POSIX-only(71 文件绑 execve/openat),Windows 编不过,此处仅占结构位。
    return path;
}

/// traversal 校验:只匹配作为**完整路径段**的 ".."(段首/段尾/被 sep 包裹)。
/// 对齐真 cc 的 /(?:^|[\\/])\.\.(?:[\\/]|$)/。不误杀 `my..file.txt`、`a..b`、`foo..`(单段)。
pub fn containsTraversal(path: []const u8) bool {
    // 安全:`..` 段用 **/ 和(Windows 上)\\** 两种分隔符边界判定。原来只按平台 sep 切,
    // Windows 上 sep='\\' 会漏掉 `/`-分隔路径的 `..`(如 "../x" 整段不等 ".." → 漏判穿越)。
    // POSIX 上 '\\' 是合法文件名字符,不当分隔符。
    const win = @import("builtin").os.tag == .windows;
    var start: usize = 0;
    var i: usize = 0;
    while (i <= path.len) : (i += 1) {
        const at_sep = i == path.len or path[i] == '/' or (win and path[i] == '\\');
        if (at_sep) {
            if (std.mem.eql(u8, path[start..i], "..")) return true;
            start = i + 1;
        }
    }
    return false;
}

pub const ToolPathForm = union(enum) {
    plain,
    verbatim_drive: []const u8,
    network_or_device,
};

pub fn toolPathForm(path: []const u8, windows: bool) ToolPathForm {
    if (!windows) return .plain;
    const text = std.mem.trimStart(u8, path, " \t\r\n");
    if (text.len < 2 or !isSep(text[0]) or !isSep(text[1])) return .plain;
    if (text.len >= 4 and text[2] == '?' and isSep(text[3])) {
        const rest = text[4..];
        if (rest.len >= 2 and std.ascii.isAlphabetic(rest[0]) and rest[1] == ':' and (rest.len == 2 or isSep(rest[2])))
            return .{ .verbatim_drive = rest };
    }
    return .network_or_device;
}

pub fn normalizeChecked(
    allocator: std.mem.Allocator,
    path: []const u8,
    opts: NormalizeOptions,
) (PathError || error{ PathTraversal, UnsupportedNetworkPath })![]u8 {
    const input = switch (toolPathForm(path, builtin.os.tag == .windows)) {
        .plain => path,
        .verbatim_drive => |drive_path| drive_path,
        .network_or_device => return error.UnsupportedNetworkPath,
    };
    const norm = try normalize(allocator, input, opts);
    errdefer allocator.free(norm);
    if (containsTraversal(norm)) return error.PathTraversal;
    return norm;
}

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;

fn expectNorm(expected: []const u8, path: []const u8, opts: NormalizeOptions) !void {
    const got = try normalize(testing.allocator, path, opts);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(expected, got);
}

/// Locate the canonical repository root used as the Runtime workspace scope.
pub fn findRepoRoot(allocator: std.mem.Allocator, start_dir: []const u8) ![]u8 {
    return findRepoRootWith(host_style, allocator, start_dir, {}, defaultExists);
}

fn defaultExists(_: void, path_z: [*:0]const u8) bool {
    return @import("platform").fs.exists(path_z);
}

fn isWindowsVerbatimPrefix(path: []const u8) bool {
    return path.len >= 3 and isSep(path[0]) and isSep(path[1]) and path[2] == '?' and (path.len == 3 or isSep(path[3]));
}

fn findRepoRootPosixWith(
    allocator: std.mem.Allocator,
    start_dir: []const u8,
    ctx: anytype,
    comptime exists_fn: fn (@TypeOf(ctx), [*:0]const u8) bool,
) ![]u8 {
    var buffer: [std.fs.max_path_bytes + 1]u8 = undefined;
    if (start_dir.len >= buffer.len) return error.PathTooLong;
    @memcpy(buffer[0..start_dir.len], start_dir);
    var dir_len = start_dir.len;
    while (dir_len > 1 and isSep(buffer[dir_len - 1])) dir_len -= 1;

    while (dir_len > 0) {
        const suffix = "/.git";
        if (dir_len + suffix.len + 1 >= buffer.len) return error.PathTooLong;
        @memcpy(buffer[dir_len .. dir_len + suffix.len], suffix);
        buffer[dir_len + suffix.len] = 0;
        const path_z: [*:0]const u8 = @ptrCast(&buffer);
        if (exists_fn(ctx, path_z)) return allocator.dupe(u8, buffer[0..dir_len]);
        if (dir_len == 1) break;
        var parent_len = dir_len;
        while (parent_len > 1 and !isSep(buffer[parent_len - 1])) parent_len -= 1;
        while (parent_len > 1 and isSep(buffer[parent_len - 1])) parent_len -= 1;
        if (parent_len == dir_len) break;
        dir_len = parent_len;
    }
    return error.NotInGitRepo;
}

fn findRepoRootWith(
    style: PathStyle,
    allocator: std.mem.Allocator,
    start_dir: []const u8,
    ctx: anytype,
    comptime exists_fn: fn (@TypeOf(ctx), [*:0]const u8) bool,
) ![]u8 {
    if (style == .posix or isWindowsVerbatimPrefix(start_dir)) {
        return findRepoRootPosixWith(allocator, start_dir, ctx, exists_fn);
    }
    var probe_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    if (start_dir.len >= probe_buf.len) return error.PathTooLong;
    const root = parseWindowsRoot(start_dir);
    if (root == .invalid) return error.NotInGitRepo;
    var dir = trimTrailingSepsFor(.windows, start_dir);
    if (dir.len == 0) return error.NotInGitRepo;

    while (true) {
        if (root == .drive and dir.len == windowsRootEnd(root)) {
            const drive_colon = dir[0..2];
            const suffix = "/.git";
            if (drive_colon.len + suffix.len + 1 >= probe_buf.len) return error.PathTooLong;
            @memcpy(probe_buf[0..drive_colon.len], drive_colon);
            @memcpy(probe_buf[drive_colon.len .. drive_colon.len + suffix.len], suffix);
            probe_buf[drive_colon.len + suffix.len] = 0;
            const path_z: [*:0]const u8 = @ptrCast(&probe_buf);
            if (exists_fn(ctx, path_z)) return allocator.dupe(u8, drive_colon);
            return error.NotInGitRepo;
        }
        const suffix_len = "\\.git".len;
        if (dir.len + suffix_len + 1 >= probe_buf.len) return error.PathTooLong;
        const joined = joinChildFor(.windows, dir, ".git", probe_buf[0 .. probe_buf.len - 1]) orelse return error.NotInGitRepo;
        if (exists_fn(ctx, joined.ptr)) return allocator.dupe(u8, dir);
        dir = dirnameFor(.windows, dir) orelse return error.NotInGitRepo;
    }
}

inline fn isSep(value: u8) bool {
    return value == '/' or value == '\\';
}

test "normalize: ~ 展开" {
    const home = "/Users/x";
    try expectNorm("/Users/x/foo", "~/foo", .{ .home = home });
    try expectNorm("/Users/x", "~", .{ .home = home });
    try expectNorm("/Users/x", "~/", .{ .home = home }); // 尾 sep 折叠
    try expectNorm("/Users/x/a/b", "~/a/b", .{ .home = home });
}

test "normalize: ~user 不碰" {
    // ~user 不展开,原样进折叠(它不是 ~/ 也不是裸 ~)
    try expectNorm("~user/foo", "~user/foo", .{ .home = "/Users/x" });
}

test "normalize: ~ 但 home 空 → NoHome" {
    try testing.expectError(error.NoHome, normalize(testing.allocator, "~/foo", .{ .home = "" }));
    try testing.expectError(error.NoHome, normalize(testing.allocator, "~", .{ .home = "" }));
}

test "normalize: 重复 sep 折叠" {
    try expectNorm("a/b/c", "a//b///c", .{ .home = "" });
    try expectNorm("/a/b", "//a//b", .{ .home = "" }); // 前导多 sep → 单 sep(绝对)
}

test "normalize: . 段移除" {
    try expectNorm("a/b", "./a/./b", .{ .home = "" });
    try expectNorm("a", "a/.", .{ .home = "" });
}

test "normalize: .. 段消解" {
    try expectNorm("a/c", "a/b/../c", .{ .home = "" });
    try expectNorm("/etc", "/usr/../etc", .{ .home = "" });
    try expectNorm("/", "/..", .{ .home = "" }); // 绝对越根 → 根
    try expectNorm("/", "/a/..", .{ .home = "" });
}

test "normalize: 相对越根保留 .. (留给 traversal 抓)" {
    try expectNorm("../x", "../x", .{ .home = "" });
    try expectNorm("../../b", "a/../../../b", .{ .home = "" });
    try expectNorm("..", "..", .{ .home = "" });
}

test "normalize: null byte 拒绝" {
    try testing.expectError(error.EmbeddedNullByte, normalize(testing.allocator, "a\x00b", .{ .home = "" }));
}

test "normalize: 空/纯空白 → ." {
    try expectNorm(".", "", .{ .home = "" });
    try expectNorm(".", "   ", .{ .home = "" });
    try expectNorm(".", " \t\n", .{ .home = "" });
}

test "normalize: 绝对路径原样(已归一)" {
    try expectNorm("/etc/hostname", "/etc/hostname", .{ .home = "" });
}

test "normalize: resolve_relative 前缀 base_dir" {
    try expectNorm("/work/src/x", "src/x", .{ .home = "", .base_dir = "/work", .resolve_relative = true });
    // 绝对路径即使 resolve_relative 也不前缀
    try expectNorm("/etc/x", "/etc/x", .{ .home = "", .base_dir = "/work", .resolve_relative = true });
}

test "containsTraversal: 不误杀合法文件名" {
    try testing.expect(!containsTraversal("my..file.txt"));
    try testing.expect(!containsTraversal("a..b"));
    try testing.expect(!containsTraversal("foo.."));
    try testing.expect(!containsTraversal("...")); // 三点是单段,非 ..
    try testing.expect(!containsTraversal("a/b/c"));
    try testing.expect(!containsTraversal("/etc/hostname"));
}

test "containsTraversal: 真 traversal 命中" {
    try testing.expect(containsTraversal("../x"));
    try testing.expect(containsTraversal("a/../../b"));
    try testing.expect(containsTraversal(".."));
    try testing.expect(containsTraversal("a/.."));
    try testing.expect(containsTraversal("/a/../b"));
}

test "toolPathForm: on Windows a share or device path is refused and a verbatim drive path loses its prefix" {
    for ([_][]const u8{
        "\\\\server\\share\\x",
        "//server/share/x",
        "\\\\?\\UNC\\server\\share\\x",
        "\\\\.\\C:\\x",
        "\\\\.\\pipe\\name",
        "\\\\?\\Volume{0b3d8a4e-0000-0000-0000-100000000000}\\x",
        "//?/UNC/server/share",
        "  \\\\server\\share",
    }) |path| {
        try testing.expect(toolPathForm(path, true) == .network_or_device);
        try testing.expect(toolPathForm(path, false) == .plain);
    }
    try testing.expectEqualStrings("C:\\work\\a.txt", toolPathForm("\\\\?\\C:\\work\\a.txt", true).verbatim_drive);
    try testing.expectEqualStrings("d:/x", toolPathForm("//?/d:/x", true).verbatim_drive);
    try testing.expectEqualStrings("C:", toolPathForm("\\\\?\\C:", true).verbatim_drive);
    for ([_][]const u8{ "C:\\work\\a.txt", "\\work\\a.txt", "/work/a.txt", "a\\\\b", "rel/a.txt", "~/a.txt", "" }) |path| {
        try testing.expect(toolPathForm(path, true) == .plain);
    }
}

test "normalizeChecked: a POSIX path that starts with two slashes keeps folding as before" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const got = try normalizeChecked(testing.allocator, "//server/share/x", .{ .home = "" });
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("/server/share/x", got);
}

test "normalizeChecked: on Windows a share path is refused and a verbatim drive path is normalized" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    try testing.expectError(error.UnsupportedNetworkPath, normalizeChecked(testing.allocator, "\\\\server\\share\\x", .{ .home = "" }));
    try testing.expectError(error.UnsupportedNetworkPath, normalizeChecked(testing.allocator, "//server/share/x", .{ .home = "" }));
    try testing.expectError(error.UnsupportedNetworkPath, normalizeChecked(testing.allocator, "\\\\.\\C:\\x", .{ .home = "" }));
    const got = try normalizeChecked(testing.allocator, "\\\\?\\C:\\work\\.\\a.txt", .{ .home = "" });
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("C:/work/a.txt", got);
    const relative = try normalizeChecked(testing.allocator, "src\\a.txt", .{ .home = "", .base_dir = "\\\\localhost\\C$\\work" });
    defer testing.allocator.free(relative);
    try testing.expectEqualStrings("src/a.txt", relative);
}

test "normalizeChecked: 归一化在前,traversal 在后" {
    // a/b/../c 折叠成 a/c,无 traversal → 通过
    const ok = try normalizeChecked(testing.allocator, "a/b/../c", .{ .home = "" });
    defer testing.allocator.free(ok);
    try testing.expectEqualStrings("a/c", ok);

    // ../x 折叠后仍含 .. → 拒
    try testing.expectError(error.PathTraversal, normalizeChecked(testing.allocator, "../x", .{ .home = "" }));
    // ~ 展开后是干净绝对路径 → 通过
    const home_ok = try normalizeChecked(testing.allocator, "~/foo", .{ .home = "/Users/x" });
    defer testing.allocator.free(home_ok);
    try testing.expectEqualStrings("/Users/x/foo", home_ok);
}

pub const PathStyle = enum { posix, windows };

pub const host_style: PathStyle = if (builtin.os.tag == .windows) .windows else .posix;

const WindowsRoot = union(enum) {
    drive: struct { letter: u8, root_end: usize, body_start: usize },
    unc: struct { server: []const u8, share: []const u8, root_end: usize, body_start: usize },
    device: struct { kind: u8, name: []const u8, root_end: usize, body_start: usize },
    rooted: struct { root_end: usize, body_start: usize },
    relative,
    invalid,
};

fn isStyleSep(style: PathStyle, c: u8) bool {
    return c == '/' or (style == .windows and c == '\\');
}

fn skipWinSeps(path: []const u8, start: usize) usize {
    var i = start;
    while (i < path.len and isSep(path[i])) : (i += 1) {}
    return i;
}

fn parseUncAfter(path: []const u8, start: usize) WindowsRoot {
    if (start >= path.len or isSep(path[start])) return .invalid;
    var server_end = start;
    while (server_end < path.len and !isSep(path[server_end])) : (server_end += 1) {}
    const server = path[start..server_end];
    if (server.len == 0) return .invalid;
    const share_start = skipWinSeps(path, server_end);
    if (share_start == server_end or share_start >= path.len) return .invalid;
    var share_end = share_start;
    while (share_end < path.len and !isSep(path[share_end])) : (share_end += 1) {}
    const share = path[share_start..share_end];
    if (share.len == 0) return .invalid;
    return .{ .unc = .{
        .server = server,
        .share = share,
        .root_end = share_end,
        .body_start = skipWinSeps(path, share_end),
    } };
}

fn parseWindowsRoot(path: []const u8) WindowsRoot {
    if (path.len == 0) return .invalid;
    if (path.len >= 2 and std.ascii.isAlphabetic(path[0]) and path[1] == ':') {
        if (path.len >= 3 and isSep(path[2])) {
            return .{ .drive = .{
                .letter = std.ascii.toUpper(path[0]),
                .root_end = 3,
                .body_start = skipWinSeps(path, 3),
            } };
        }
        return .invalid;
    }
    if (path.len >= 2 and isSep(path[0]) and isSep(path[1])) {
        if (path.len >= 3 and (path[2] == '?' or path[2] == '.')) {
            if (path.len == 3 or !isSep(path[3])) return .invalid;
            const kind = path[2];
            const after = path[4..];
            if (kind == '?' and after.len >= 3 and std.ascii.isAlphabetic(after[0]) and after[1] == ':' and isSep(after[2])) {
                return .{ .drive = .{
                    .letter = std.ascii.toUpper(after[0]),
                    .root_end = 7,
                    .body_start = skipWinSeps(path, 7),
                } };
            }
            if (kind == '?' and after.len >= 4 and std.ascii.eqlIgnoreCase(after[0..3], "UNC") and isSep(after[3])) {
                return parseUncAfter(path, 8);
            }
            if (after.len == 0 or isSep(after[0])) return .invalid;
            var name_end: usize = 4;
            while (name_end < path.len and !isSep(path[name_end])) : (name_end += 1) {}
            const name = path[4..name_end];
            const root_end = if (name_end < path.len) name_end + 1 else name_end;
            return .{ .device = .{
                .kind = kind,
                .name = name,
                .root_end = root_end,
                .body_start = skipWinSeps(path, name_end),
            } };
        }
        return parseUncAfter(path, 2);
    }
    if (isSep(path[0])) {
        return .{ .rooted = .{
            .root_end = 1,
            .body_start = skipWinSeps(path, 1),
        } };
    }
    return .relative;
}

fn windowsRootsEqual(a: WindowsRoot, b: WindowsRoot) bool {
    return switch (a) {
        .drive => |da| switch (b) {
            .drive => |db| da.letter == db.letter,
            else => false,
        },
        .unc => |ua| switch (b) {
            .unc => |ub| std.ascii.eqlIgnoreCase(ua.server, ub.server) and std.ascii.eqlIgnoreCase(ua.share, ub.share),
            else => false,
        },
        .device => |da| switch (b) {
            .device => |db| da.kind == db.kind and std.ascii.eqlIgnoreCase(da.name, db.name),
            else => false,
        },
        .rooted => b == .rooted,
        .relative => b == .relative,
        .invalid => false,
    };
}

fn windowsBodyStart(root: WindowsRoot) usize {
    return switch (root) {
        .drive => |d| d.body_start,
        .unc => |u| u.body_start,
        .device => |d| d.body_start,
        .rooted => |r| r.body_start,
        .relative => 0,
        .invalid => 0,
    };
}

fn windowsRootEnd(root: WindowsRoot) usize {
    return switch (root) {
        .drive => |d| d.root_end,
        .unc => |u| u.root_end,
        .device => |d| d.root_end,
        .rooted => |r| r.root_end,
        .relative, .invalid => 0,
    };
}

pub fn isAbsoluteFor(style: PathStyle, path: []const u8) bool {
    return switch (style) {
        .posix => path.len > 0 and path[0] == '/',
        .windows => switch (parseWindowsRoot(path)) {
            .drive, .unc, .device => true,
            .rooted, .relative, .invalid => false,
        },
    };
}

pub fn trimTrailingSepsFor(style: PathStyle, path: []const u8) []const u8 {
    if (path.len == 0) return path;
    if (style == .posix) {
        const trimmed = std.mem.trimEnd(u8, path, "/");
        return if (trimmed.len == 0) "/" else trimmed;
    }
    const root = parseWindowsRoot(path);
    switch (root) {
        .invalid => return path,
        .relative => return std.mem.trimEnd(u8, path, "/\\"),
        .drive, .unc, .device, .rooted => {
            const body_start = windowsBodyStart(root);
            const root_end = windowsRootEnd(root);
            var end = path.len;
            while (end > body_start and isSep(path[end - 1])) : (end -= 1) {}
            if (end <= body_start) return path[0..root_end];
            return path[0..end];
        },
    }
}

pub fn dirnameFor(style: PathStyle, path: []const u8) ?[]const u8 {
    if (style == .posix) return std.fs.path.dirnamePosix(path);
    const root = parseWindowsRoot(path);
    switch (root) {
        .invalid => return null,
        .relative => {
            var end = path.len;
            while (end > 0 and isSep(path[end - 1])) : (end -= 1) {}
            if (end == 0) return null;
            var sep_idx = end;
            while (sep_idx > 0 and !isSep(path[sep_idx - 1])) : (sep_idx -= 1) {}
            if (sep_idx == 0) return null;
            while (sep_idx > 0 and isSep(path[sep_idx - 1])) : (sep_idx -= 1) {}
            if (sep_idx == 0) return null;
            return path[0..sep_idx];
        },
        .drive, .unc, .device, .rooted => {
            const body_start = windowsBodyStart(root);
            const root_end = windowsRootEnd(root);
            var end = path.len;
            while (end > body_start and isSep(path[end - 1])) : (end -= 1) {}
            if (end <= body_start) return null;
            var sep_idx = end;
            while (sep_idx > body_start and !isSep(path[sep_idx - 1])) : (sep_idx -= 1) {}
            if (sep_idx == body_start) return path[0..root_end];
            while (sep_idx > body_start and isSep(path[sep_idx - 1])) : (sep_idx -= 1) {}
            if (sep_idx <= body_start) return path[0..root_end];
            return path[0..sep_idx];
        },
    }
}

pub fn joinChildFor(style: PathStyle, dir: []const u8, child: []const u8, out_buf: []u8) ?[:0]const u8 {
    if (dir.len == 0 or child.len == 0) return null;
    if (style == .posix) {
        if (child[0] == '/') return null;
    } else {
        if (parseWindowsRoot(dir) == .invalid) return null;
        if (parseWindowsRoot(child) != .relative) return null;
    }
    if (isStyleSep(style, dir[dir.len - 1])) {
        return std.fmt.bufPrintZ(out_buf, "{s}{s}", .{ dir, child }) catch null;
    }
    const sep_char: u8 = if (style == .windows) '\\' else '/';
    return std.fmt.bufPrintZ(out_buf, "{s}{c}{s}", .{ dir, sep_char, child }) catch null;
}

const MAX_FOLD_SEGMENTS = 128;

fn foldSegments(style: PathStyle, body: []const u8, out: *[MAX_FOLD_SEGMENTS][]const u8) ?usize {
    var len: usize = 0;
    if (style == .posix) {
        var it = std.mem.tokenizeScalar(u8, body, '/');
        while (it.next()) |seg| {
            if (std.mem.eql(u8, seg, ".")) continue;
            if (std.mem.eql(u8, seg, "..")) {
                if (len == 0) return null;
                len -= 1;
                continue;
            }
            if (len >= out.len) return null;
            out[len] = seg;
            len += 1;
        }
        return len;
    }
    var it = std.mem.tokenizeAny(u8, body, "/\\");
    while (it.next()) |seg| {
        if (std.mem.eql(u8, seg, ".")) continue;
        if (std.mem.eql(u8, seg, "..")) {
            if (len == 0) return null;
            len -= 1;
            continue;
        }
        if (len >= out.len) return null;
        out[len] = seg;
        len += 1;
    }
    return len;
}

fn hasDotSegment(style: PathStyle, body: []const u8) bool {
    if (style == .posix) {
        var it = std.mem.tokenizeScalar(u8, body, '/');
        while (it.next()) |seg| {
            if (std.mem.eql(u8, seg, ".") or std.mem.eql(u8, seg, "..")) return true;
        }
        return false;
    }
    var it = std.mem.tokenizeAny(u8, body, "/\\");
    while (it.next()) |seg| {
        if (std.mem.eql(u8, seg, ".") or std.mem.eql(u8, seg, "..")) return true;
    }
    return false;
}

pub fn foldPathLexicalFor(style: PathStyle, path: []const u8, out_buf: []u8) ?[]const u8 {
    if (path.len == 0) return null;
    if (style == .posix) {
        const is_abs = path[0] == '/';
        const body = if (is_abs) path[1..] else path;
        if (!hasDotSegment(.posix, body)) {
            const trimmed = trimTrailingSepsFor(.posix, path);
            if (trimmed.len > out_buf.len) return null;
            @memcpy(out_buf[0..trimmed.len], trimmed);
            return out_buf[0..trimmed.len];
        }
        var segs: [MAX_FOLD_SEGMENTS][]const u8 = undefined;
        const count = foldSegments(.posix, body, &segs) orelse return null;
        var pos: usize = 0;
        if (is_abs) {
            if (pos >= out_buf.len) return null;
            out_buf[pos] = '/';
            pos += 1;
        }
        for (segs[0..count], 0..) |seg, i| {
            if (i > 0) {
                if (pos >= out_buf.len) return null;
                out_buf[pos] = '/';
                pos += 1;
            }
            if (pos + seg.len > out_buf.len) return null;
            @memcpy(out_buf[pos..][0..seg.len], seg);
            pos += seg.len;
        }
        if (pos == 0) {
            if (out_buf.len == 0) return null;
            out_buf[0] = '.';
            pos = 1;
        }
        return out_buf[0..pos];
    }
    const root = parseWindowsRoot(path);
    if (root == .invalid) return null;
    const body = path[windowsBodyStart(root)..];
    if (!hasDotSegment(.windows, body)) {
        const trimmed = trimTrailingSepsFor(.windows, path);
        if (trimmed.len > out_buf.len) return null;
        @memcpy(out_buf[0..trimmed.len], trimmed);
        return out_buf[0..trimmed.len];
    }
    var segs: [MAX_FOLD_SEGMENTS][]const u8 = undefined;
    const count = foldSegments(.windows, body, &segs) orelse return null;
    const root_end = windowsRootEnd(root);
    if (root_end > out_buf.len) return null;
    @memcpy(out_buf[0..root_end], path[0..root_end]);
    var pos: usize = root_end;
    for (segs[0..count], 0..) |seg, i| {
        const need_sep = i > 0 or (pos > 0 and !isSep(out_buf[pos - 1]));
        if (need_sep) {
            if (pos >= out_buf.len) return null;
            out_buf[pos] = '\\';
            pos += 1;
        }
        if (pos + seg.len > out_buf.len) return null;
        @memcpy(out_buf[pos..][0..seg.len], seg);
        pos += seg.len;
    }
    if (pos == 0) {
        if (out_buf.len == 0) return null;
        out_buf[0] = '.';
        pos = 1;
    }
    return out_buf[0..pos];
}

pub fn resolveAbsoluteFor(style: PathStyle, cwd: []const u8, file_path: []const u8, out_buf: []u8) ?[]const u8 {
    if (file_path.len == 0) return null;
    if (isAbsoluteFor(style, file_path)) {
        if (file_path.len > out_buf.len) return null;
        @memcpy(out_buf[0..file_path.len], file_path);
        return out_buf[0..file_path.len];
    }
    if (style == .posix) {
        const joined = joinChildFor(.posix, cwd, file_path, out_buf) orelse return null;
        return joined[0..joined.len];
    }
    switch (parseWindowsRoot(file_path)) {
        .drive, .unc, .device => unreachable,
        .invalid => return null,
        .rooted => |r| {
            const cwd_root = parseWindowsRoot(cwd);
            switch (cwd_root) {
                .drive, .unc, .device => {
                    const root_end = windowsRootEnd(cwd_root);
                    if (root_end > out_buf.len) return null;
                    @memcpy(out_buf[0..root_end], cwd[0..root_end]);
                    var pos: usize = root_end;
                    if (cwd_root == .drive and pos > 0 and out_buf[pos - 1] == '/') {
                        out_buf[pos - 1] = '\\';
                    }
                    const tail = file_path[r.body_start..];
                    if (tail.len > 0) {
                        if (pos > 0 and !isSep(out_buf[pos - 1])) {
                            if (pos >= out_buf.len) return null;
                            out_buf[pos] = '\\';
                            pos += 1;
                        }
                        if (pos + tail.len > out_buf.len) return null;
                        for (tail, out_buf[pos..][0..tail.len]) |c, *dst| {
                            dst.* = if (c == '/') '\\' else c;
                        }
                        pos += tail.len;
                    }
                    return out_buf[0..pos];
                },
                .rooted, .relative, .invalid => return null,
            }
        },
        .relative => {
            const joined = joinChildFor(.windows, cwd, file_path, out_buf) orelse return null;
            return joined[0..joined.len];
        },
    }
}

fn segmentEqual(style: PathStyle, a: []const u8, b: []const u8) bool {
    return switch (style) {
        .posix => std.mem.eql(u8, a, b),
        .windows => std.ascii.eqlIgnoreCase(a, b),
    };
}

pub fn isWithinFor(style: PathStyle, path: []const u8, root: []const u8) bool {
    if (path.len == 0 or root.len == 0) return false;
    var path_segs: [MAX_FOLD_SEGMENTS][]const u8 = undefined;
    var root_segs: [MAX_FOLD_SEGMENTS][]const u8 = undefined;
    if (style == .posix) {
        const path_abs = path[0] == '/';
        const root_abs = root[0] == '/';
        if (path_abs != root_abs) return false;
        const p_len = foldSegments(.posix, if (path_abs) path[1..] else path, &path_segs) orelse return false;
        const r_len = foldSegments(.posix, if (root_abs) root[1..] else root, &root_segs) orelse return false;
        if (p_len < r_len) return false;
        for (root_segs[0..r_len], path_segs[0..r_len]) |rseg, pseg| {
            if (!std.mem.eql(u8, pseg, rseg)) return false;
        }
        return true;
    }
    const pr = parseWindowsRoot(path);
    const rr = parseWindowsRoot(root);
    if (!windowsRootsEqual(pr, rr)) return false;
    const p_len = foldSegments(.windows, path[windowsBodyStart(pr)..], &path_segs) orelse return false;
    const r_len = foldSegments(.windows, root[windowsBodyStart(rr)..], &root_segs) orelse return false;
    if (p_len < r_len) return false;
    for (root_segs[0..r_len], path_segs[0..r_len]) |rseg, pseg| {
        if (!segmentEqual(.windows, pseg, rseg)) return false;
    }
    return true;
}

pub fn samePathFor(style: PathStyle, a: []const u8, b: []const u8) bool {
    if (a.len == 0 or b.len == 0) return false;
    var a_segs: [MAX_FOLD_SEGMENTS][]const u8 = undefined;
    var b_segs: [MAX_FOLD_SEGMENTS][]const u8 = undefined;
    if (style == .posix) {
        const a_abs = a[0] == '/';
        const b_abs = b[0] == '/';
        if (a_abs != b_abs) return false;
        const a_len = foldSegments(.posix, if (a_abs) a[1..] else a, &a_segs) orelse return false;
        const b_len = foldSegments(.posix, if (b_abs) b[1..] else b, &b_segs) orelse return false;
        if (a_len != b_len) return false;
        for (a_segs[0..a_len], b_segs[0..b_len]) |aseg, bseg| {
            if (!std.mem.eql(u8, aseg, bseg)) return false;
        }
        return true;
    }
    const ar = parseWindowsRoot(a);
    const br = parseWindowsRoot(b);
    if (!windowsRootsEqual(ar, br)) return false;
    const a_len = foldSegments(.windows, a[windowsBodyStart(ar)..], &a_segs) orelse return false;
    const b_len = foldSegments(.windows, b[windowsBodyStart(br)..], &b_segs) orelse return false;
    if (a_len != b_len) return false;
    for (a_segs[0..a_len], b_segs[0..b_len]) |aseg, bseg| {
        if (!segmentEqual(.windows, aseg, bseg)) return false;
    }
    return true;
}

test "dirnameFor and joinChildFor: Windows drive, UNC, mixed slashes, and verbatim roots" {
    try testing.expectEqualStrings("C:\\Proj", dirnameFor(.windows, "C:\\Proj\\src") orelse return error.TestUnexpectedResult);
    try testing.expectEqualStrings("C:\\", dirnameFor(.windows, "C:\\Proj") orelse return error.TestUnexpectedResult);
    try testing.expect(dirnameFor(.windows, "C:\\") == null);
    try testing.expectEqualStrings("C:/Proj\\src", dirnameFor(.windows, "C:/Proj\\src/a.zig") orelse return error.TestUnexpectedResult);
    try testing.expectEqualStrings("\\\\srv\\share", dirnameFor(.windows, "\\\\srv\\share\\proj") orelse return error.TestUnexpectedResult);
    try testing.expect(dirnameFor(.windows, "\\\\srv\\share") == null);
    try testing.expect(dirnameFor(.windows, "\\\\srv\\share\\") == null);
    try testing.expect(dirnameFor(.windows, "\\\\srv") == null);
    try testing.expectEqualStrings("\\\\?\\C:\\", dirnameFor(.windows, "\\\\?\\C:\\Proj") orelse return error.TestUnexpectedResult);
    try testing.expect(dirnameFor(.windows, "\\\\?\\C:\\") == null);
    try testing.expectEqualStrings("\\\\?\\UNC\\srv\\share", dirnameFor(.windows, "\\\\?\\UNC\\srv\\share\\proj") orelse return error.TestUnexpectedResult);
    try testing.expect(dirnameFor(.windows, "\\\\?\\UNC\\srv\\share") == null);
    var buf: [256]u8 = undefined;
    try testing.expectEqualStrings("C:\\.git", joinChildFor(.windows, "C:\\", ".git", &buf) orelse return error.TestUnexpectedResult);
    try testing.expectEqualStrings("C:\\Proj\\.git", joinChildFor(.windows, "C:\\Proj", ".git", &buf) orelse return error.TestUnexpectedResult);
    try testing.expectEqualStrings("\\\\?\\C:\\Proj\\.git", joinChildFor(.windows, "\\\\?\\C:\\Proj", ".git", &buf) orelse return error.TestUnexpectedResult);
    try testing.expectEqualStrings("\\\\srv\\share\\.git", joinChildFor(.windows, "\\\\srv\\share", ".git", &buf) orelse return error.TestUnexpectedResult);
    try testing.expectEqualStrings("/.git", joinChildFor(.posix, "/", ".git", &buf) orelse return error.TestUnexpectedResult);
}

test "isWithinFor and samePathFor: Windows ASCII case-folding only, no non-ASCII folding" {
    try testing.expect(isWithinFor(.windows, "c:/Proj\\src\\a.zig", "C:\\proj"));
    try testing.expect(isWithinFor(.windows, "C:\\a.zig", "C:\\"));
    try testing.expect(!isWithinFor(.windows, "D:\\proj\\a.zig", "C:\\proj"));
    try testing.expect(!isWithinFor(.windows, "C:\\project\\a.zig", "C:\\proj"));
    try testing.expect(!isWithinFor(.windows, "C:\\proj\\Ä\\a.zig", "C:\\proj\\ä"));
    try testing.expect(isWithinFor(.windows, "C:\\proj\\中\\a.zig", "c:/PROJ/中"));
    try testing.expect(isWithinFor(.windows, "\\\\?\\C:\\Proj\\a.zig", "c:\\proj"));
    try testing.expect(isWithinFor(.windows, "C:\\Proj\\a.zig", "\\\\?\\c:\\proj"));
    try testing.expect(isWithinFor(.windows, "\\\\?\\UNC\\SRV\\Share\\a.zig", "\\\\srv\\share"));
    try testing.expect(!isWithinFor(.windows, "\\\\srv\\share2\\a.zig", "\\\\srv\\share"));
    try testing.expect(samePathFor(.windows, "C:/Proj\\", "\\\\?\\c:\\proj"));
    try testing.expect(samePathFor(.windows, "\\\\?\\UNC\\SRV\\Share\\", "\\\\srv\\share"));
    try testing.expect(!samePathFor(.posix, "/Proj", "/proj"));
}

test "isWithinFor and samePathFor: lexical dotdot folding on POSIX (intentional POSIX change) and Windows" {
    try testing.expect(isWithinFor(.posix, "/repo/a/../b.zig", "/repo"));
    try testing.expect(isWithinFor(.posix, "/repo/./a/../b.zig", "/repo"));
    try testing.expect(!isWithinFor(.posix, "/repo/../outside/a.zig", "/repo"));
    try testing.expect(!isWithinFor(.posix, "/../repo/a.zig", "/repo"));
    try testing.expect(!isWithinFor(.posix, "/../a.zig", "/"));
    try testing.expect(isWithinFor(.windows, "C:\\repo\\a\\..\\b.zig", "C:\\repo"));
    try testing.expect(isWithinFor(.windows, "\\\\?\\C:\\repo\\a\\..\\b.zig", "C:\\repo"));
    try testing.expect(!isWithinFor(.windows, "C:\\repo\\..\\outside\\a.zig", "C:\\repo"));
    try testing.expect(!isWithinFor(.windows, "\\\\?\\C:\\repo\\..\\outside\\a.zig", "C:\\repo"));
    try testing.expect(!isWithinFor(.windows, "C:\\..\\repo\\a.zig", "C:\\repo"));
    try testing.expect(!isWithinFor(.windows, "\\\\srv\\share\\repo\\..\\outside\\a.zig", "\\\\srv\\share\\repo"));
    try testing.expect(!isWithinFor(.windows, "\\\\srv\\share\\..\\share\\a.zig", "\\\\srv\\share"));
    try testing.expect(samePathFor(.posix, "/repo/a/..", "/repo"));
    try testing.expect(!samePathFor(.posix, "/../repo", "/repo"));
    try testing.expect(samePathFor(.windows, "C:\\repo\\a\\..", "\\\\?\\c:\\repo"));
    try testing.expect(!samePathFor(.windows, "C:\\repo\\..", "C:\\repo"));
}

test "Windows drive-relative paths C:foo and D:foo are invalid while POSIX keeps them relative" {
    var buf: [256]u8 = undefined;
    try testing.expect(!isAbsoluteFor(.windows, "C:foo"));
    try testing.expect(!isAbsoluteFor(.windows, "D:foo.zig"));
    try testing.expect(!isAbsoluteFor(.windows, "C:"));
    try testing.expect(!isWithinFor(.windows, "C:foo\\a.zig", "C:foo"));
    try testing.expect(!isWithinFor(.windows, "C:foo", "C:\\repo"));
    try testing.expect(!samePathFor(.windows, "C:foo", "C:foo"));
    try testing.expect(dirnameFor(.windows, "C:foo\\bar") == null);
    try testing.expect(joinChildFor(.windows, "C:\\repo", "D:foo.zig", &buf) == null);
    try testing.expect(joinChildFor(.windows, "C:\\repo", "C:", &buf) == null);
    try testing.expect(joinChildFor(.windows, "C:\\repo", "\\outside\\a.zig", &buf) == null);
    try testing.expect(isWithinFor(.posix, "C:foo/a.zig", "C:foo"));
}

test "foldLexicalForPlatform: Windows verbatim drive path unwraps while volume, device, and UNC stay un-unwrapped" {
    const got = try foldLexicalForPlatform(testing.allocator, "\\\\?\\C:\\Users\\runneradmin\\AppData\\Local\\Temp\\.tmp1Gjtw1\\extra\\first.txt", true);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("C:/Users/runneradmin/AppData/Local/Temp/.tmp1Gjtw1/extra/first.txt", got);

    const folded = try foldLexicalForPlatform(testing.allocator, "//?/d:/work/./a/../b.txt", true);
    defer testing.allocator.free(folded);
    try testing.expectEqualStrings("d:/work/b.txt", folded);

    const vol = try foldLexicalForPlatform(testing.allocator, "\\\\?\\Volume{0a1b2c3d}\\work\\extra\\first.txt", true);
    defer testing.allocator.free(vol);
    try testing.expectEqualStrings("/?/Volume{0a1b2c3d}/work/extra/first.txt", vol);

    const dev = try foldLexicalForPlatform(testing.allocator, "\\\\.\\PhysicalDrive0", true);
    defer testing.allocator.free(dev);
    try testing.expectEqualStrings("/PhysicalDrive0", dev);

    const unc = try foldLexicalForPlatform(testing.allocator, "\\\\?\\UNC\\srv\\share\\..\\other", true);
    defer testing.allocator.free(unc);
    try testing.expectEqualStrings("/?/UNC/srv/other", unc);
}

const RepoProbeRecorder = struct {
    allocator: std.mem.Allocator,
    present: []const []const u8,
    probes: std.ArrayList([]u8) = .empty,

    fn deinit(self: *RepoProbeRecorder) void {
        for (self.probes.items) |item| self.allocator.free(item);
        self.probes.deinit(self.allocator);
    }

    fn reset(self: *RepoProbeRecorder) void {
        for (self.probes.items) |item| self.allocator.free(item);
        self.probes.clearRetainingCapacity();
    }

    fn exists(self: *RepoProbeRecorder, path_z: [*:0]const u8) bool {
        const span = std.mem.span(path_z);
        const copy = self.allocator.dupe(u8, span) catch unreachable;
        self.probes.append(self.allocator, copy) catch unreachable;
        for (self.present) |item| {
            if (std.mem.eql(u8, span, item)) return true;
        }
        return false;
    }

    fn saw(self: *const RepoProbeRecorder, needle: []const u8) bool {
        for (self.probes.items) |item| {
            if (std.mem.eql(u8, item, needle)) return true;
        }
        return false;
    }
};

test "findRepoRootWith: Windows drive without repo stops at drive root without probing relative C/.git" {
    var rec = RepoProbeRecorder{
        .allocator = testing.allocator,
        .present = &.{ "C/.git", "C\\.git" },
    };
    defer rec.deinit();

    for ([_][]const u8{ "C:\\", "C:/", "C:\\\\" }) |root_in| {
        rec.reset();
        try testing.expectError(error.NotInGitRepo, findRepoRootWith(.windows, testing.allocator, root_in, &rec, RepoProbeRecorder.exists));
        try testing.expectEqual(@as(usize, 1), rec.probes.items.len);
        try testing.expect(!rec.saw("C/.git"));
        try testing.expect(!rec.saw("C\\.git"));
    }

    rec.reset();
    try testing.expectError(error.NotInGitRepo, findRepoRootWith(.windows, testing.allocator, "C:\\work\\sub", &rec, RepoProbeRecorder.exists));
    try testing.expectEqual(@as(usize, 3), rec.probes.items.len);
    try testing.expectEqualStrings("C:\\work\\sub\\.git", rec.probes.items[0]);
    try testing.expectEqualStrings("C:\\work\\.git", rec.probes.items[1]);
    try testing.expect(!rec.saw("C/.git"));
    try testing.expect(!rec.saw("C\\.git"));

    rec.reset();
    try testing.expectError(error.NotInGitRepo, findRepoRootWith(.windows, testing.allocator, "C:/work\\sub/", &rec, RepoProbeRecorder.exists));
    try testing.expectEqual(@as(usize, 3), rec.probes.items.len);
    try testing.expectEqualStrings("C:/work\\sub\\.git", rec.probes.items[0]);
    try testing.expectEqualStrings("C:/work\\.git", rec.probes.items[1]);
    try testing.expect(!rec.saw("C/.git"));
    try testing.expect(!rec.saw("C\\.git"));

    for ([_][]const u8{ "", "C:", "C:foo", "C:foo\\bar" }) |bad_in| {
        rec.reset();
        try testing.expectError(error.NotInGitRepo, findRepoRootWith(.windows, testing.allocator, bad_in, &rec, RepoProbeRecorder.exists));
        try testing.expectEqual(@as(usize, 0), rec.probes.items.len);
    }
}

test "findRepoRootWith: Windows UNC without repo stops at share root without probing server or drive root" {
    var rec = RepoProbeRecorder{
        .allocator = testing.allocator,
        .present = &.{ "\\\\server/.git", "\\\\server\\.git", "//server/.git", "//server\\.git", "\\/.git", "\\.git", "/.git" },
    };
    defer rec.deinit();

    rec.reset();
    try testing.expectError(error.NotInGitRepo, findRepoRootWith(.windows, testing.allocator, "\\\\server\\share\\sub", &rec, RepoProbeRecorder.exists));
    try testing.expectEqual(@as(usize, 2), rec.probes.items.len);
    try testing.expectEqualStrings("\\\\server\\share\\sub\\.git", rec.probes.items[0]);
    try testing.expectEqualStrings("\\\\server\\share\\.git", rec.probes.items[1]);

    rec.reset();
    try testing.expectError(error.NotInGitRepo, findRepoRootWith(.windows, testing.allocator, "\\\\server\\share\\", &rec, RepoProbeRecorder.exists));
    try testing.expectEqual(@as(usize, 1), rec.probes.items.len);
    try testing.expectEqualStrings("\\\\server\\share\\.git", rec.probes.items[0]);

    rec.reset();
    try testing.expectError(error.NotInGitRepo, findRepoRootWith(.windows, testing.allocator, "//server/share/sub/", &rec, RepoProbeRecorder.exists));
    try testing.expectEqual(@as(usize, 2), rec.probes.items.len);
    try testing.expectEqualStrings("//server/share/sub\\.git", rec.probes.items[0]);
    try testing.expectEqualStrings("//server/share\\.git", rec.probes.items[1]);

    for ([_][]const u8{ "\\\\server", "\\\\server\\", "//server", "//server/", "\\\\", "\\\\\\" }) |incomplete| {
        rec.reset();
        try testing.expectError(error.NotInGitRepo, findRepoRootWith(.windows, testing.allocator, incomplete, &rec, RepoProbeRecorder.exists));
        try testing.expectEqual(@as(usize, 0), rec.probes.items.len);
    }
}

test "findRepoRootWith: Windows subdirectory and UNC share hits return nearest root with original spelling" {
    var rec = RepoProbeRecorder{
        .allocator = testing.allocator,
        .present = &.{ "C:\\repo\\.git", "C:/项目\\.git", "C:/.git", "\\\\server\\share\\.git" },
    };
    defer rec.deinit();

    const repo = try findRepoRootWith(.windows, testing.allocator, "C:\\repo\\sub\\", &rec, RepoProbeRecorder.exists);
    defer testing.allocator.free(repo);
    try testing.expectEqualStrings("C:\\repo", repo);
    try testing.expectEqual(@as(usize, 2), rec.probes.items.len);
    try testing.expectEqualStrings("C:\\repo\\sub\\.git", rec.probes.items[0]);
    try testing.expectEqualStrings("C:\\repo\\.git", rec.probes.items[1]);

    rec.reset();
    const mixed = try findRepoRootWith(.windows, testing.allocator, "C:/项目\\src/", &rec, RepoProbeRecorder.exists);
    defer testing.allocator.free(mixed);
    try testing.expectEqualStrings("C:/项目", mixed);
    try testing.expectEqual(@as(usize, 2), rec.probes.items.len);
    try testing.expectEqualStrings("C:/项目\\src\\.git", rec.probes.items[0]);
    try testing.expectEqualStrings("C:/项目\\.git", rec.probes.items[1]);

    rec.reset();
    const share = try findRepoRootWith(.windows, testing.allocator, "\\\\server\\share\\sub", &rec, RepoProbeRecorder.exists);
    defer testing.allocator.free(share);
    try testing.expectEqualStrings("\\\\server\\share", share);
    try testing.expectEqual(@as(usize, 2), rec.probes.items.len);
    try testing.expectEqualStrings("\\\\server\\share\\sub\\.git", rec.probes.items[0]);
    try testing.expectEqualStrings("\\\\server\\share\\.git", rec.probes.items[1]);

    var deep_path = std.ArrayList(u8).empty;
    defer deep_path.deinit(testing.allocator);
    try deep_path.appendSlice(testing.allocator, "C:\\repo");
    var level: usize = 0;
    while (level < 72) : (level += 1) {
        try deep_path.appendSlice(testing.allocator, "\\s");
    }
    rec.reset();
    const from_deep = try findRepoRootWith(.windows, testing.allocator, deep_path.items, &rec, RepoProbeRecorder.exists);
    defer testing.allocator.free(from_deep);
    try testing.expectEqualStrings("C:\\repo", from_deep);
    try testing.expectEqual(@as(usize, 73), rec.probes.items.len);

    try testing.expectError(error.OutOfMemory, findRepoRootWith(.windows, testing.failing_allocator, "C:\\repo\\sub", &rec, RepoProbeRecorder.exists));

    const max_fit = std.fs.max_path_bytes - 6;
    var long_buf: [std.fs.max_path_bytes + 4]u8 = undefined;
    @memset(&long_buf, 'a');
    long_buf[0] = 'C';
    long_buf[1] = ':';
    long_buf[2] = '\\';
    rec.reset();
    try testing.expectError(error.PathTooLong, findRepoRootWith(.windows, testing.allocator, long_buf[0 .. max_fit + 1], &rec, RepoProbeRecorder.exists));
    try testing.expectEqual(@as(usize, 0), rec.probes.items.len);
}

test "findRepoRoot: POSIX behavior stays unchanged and real filesystem finds git dir and worktree file" {
    var rec = RepoProbeRecorder{
        .allocator = testing.allocator,
        .present = &.{},
    };
    defer rec.deinit();

    try testing.expectError(error.NotInGitRepo, findRepoRootWith(.posix, testing.allocator, "/", &rec, RepoProbeRecorder.exists));
    try testing.expectEqual(@as(usize, 1), rec.probes.items.len);
    try testing.expectEqualStrings("//.git", rec.probes.items[0]);

    rec.reset();
    try testing.expectError(error.NotInGitRepo, findRepoRootWith(.posix, testing.allocator, "/a/b", &rec, RepoProbeRecorder.exists));
    try testing.expectEqual(@as(usize, 3), rec.probes.items.len);
    try testing.expectEqualStrings("/a/b/.git", rec.probes.items[0]);
    try testing.expectEqualStrings("/a/.git", rec.probes.items[1]);
    try testing.expectEqualStrings("//.git", rec.probes.items[2]);

    const pfs = @import("platform").fs;
    var root_buf: [512]u8 = undefined;
    const root = fs.testing.uniqueDir(&root_buf, "cc-zig-reporoot");
    defer fs.testing.rmrfBestEffort(root);

    const outer_git = try std.fmt.allocPrintSentinel(testing.allocator, "{s}/outer/.git", .{root}, 0);
    defer testing.allocator.free(outer_git);
    try fs.mkdirParents(outer_git);

    const leaf = try std.fmt.allocPrintSentinel(testing.allocator, "{s}/outer/inner/leaf", .{root}, 0);
    defer testing.allocator.free(leaf);
    try fs.mkdirParents(leaf);

    const inner_git_file = try std.fmt.allocPrintSentinel(testing.allocator, "{s}/outer/inner/.git", .{root}, 0);
    defer testing.allocator.free(inner_git_file);
    const fd = pfs.open(inner_git_file.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o600);
    if (fd < 0) return error.TestSetupFailed;
    _ = pfs.write(fd, "gitdir: /elsewhere\n");
    _ = pfs.close(fd);

    const inner_expected = try std.fmt.allocPrint(testing.allocator, "{s}/outer/inner", .{root});
    defer testing.allocator.free(inner_expected);
    const got_inner = try findRepoRoot(testing.allocator, leaf);
    defer testing.allocator.free(got_inner);
    try testing.expectEqualStrings(inner_expected, got_inner);

    try pfs.unlinkPath(inner_git_file.ptr);
    const outer_expected = try std.fmt.allocPrint(testing.allocator, "{s}/outer", .{root});
    defer testing.allocator.free(outer_expected);
    const got_outer = try findRepoRoot(testing.allocator, leaf);
    defer testing.allocator.free(got_outer);
    try testing.expectEqualStrings(outer_expected, got_outer);
}

test "findRepoRoot on Windows: real filesystem finds git directory and worktree file" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const pfs = @import("platform").fs;
    var root_buf: [512]u8 = undefined;
    const root_fwd = fs.testing.uniqueDir(&root_buf, "cc-zig-win-reporoot");
    defer fs.testing.rmrfBestEffort(root_fwd);

    const repo_git = try std.fmt.allocPrintSentinel(testing.allocator, "{s}/repo/.git", .{root_fwd}, 0);
    defer testing.allocator.free(repo_git);
    try fs.mkdirParents(repo_git);
    const sub_fwd = try std.fmt.allocPrint(testing.allocator, "{s}/repo/sub/leaf", .{root_fwd});
    defer testing.allocator.free(sub_fwd);
    try fs.mkdirParents(sub_fwd);

    const wt_sub_fwd = try std.fmt.allocPrint(testing.allocator, "{s}/wt/sub", .{root_fwd});
    defer testing.allocator.free(wt_sub_fwd);
    try fs.mkdirParents(wt_sub_fwd);
    const wt_git = try std.fmt.allocPrintSentinel(testing.allocator, "{s}/wt/.git", .{root_fwd}, 0);
    defer testing.allocator.free(wt_git);
    const fd = pfs.open(wt_git.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o600);
    if (fd < 0) return error.TestSetupFailed;
    _ = pfs.write(fd, "gitdir: C:\\elsewhere\n");
    _ = pfs.close(fd);

    const repo_bs = try testing.allocator.dupe(u8, root_fwd);
    defer testing.allocator.free(repo_bs);
    for (repo_bs) |*ch| {
        if (ch.* == '/') ch.* = '\\';
    }
    const expected_repo = try std.fmt.allocPrint(testing.allocator, "{s}\\repo", .{repo_bs});
    defer testing.allocator.free(expected_repo);
    const start_repo = try std.fmt.allocPrint(testing.allocator, "{s}\\repo\\sub\\leaf\\", .{repo_bs});
    defer testing.allocator.free(start_repo);
    const got_repo = try findRepoRoot(testing.allocator, start_repo);
    defer testing.allocator.free(got_repo);
    try testing.expectEqualStrings(expected_repo, got_repo);

    const expected_wt = try std.fmt.allocPrint(testing.allocator, "{s}\\wt", .{repo_bs});
    defer testing.allocator.free(expected_wt);
    const start_wt = try std.fmt.allocPrint(testing.allocator, "{s}\\wt\\sub", .{repo_bs});
    defer testing.allocator.free(start_wt);
    const got_wt = try findRepoRoot(testing.allocator, start_wt);
    defer testing.allocator.free(got_wt);
    try testing.expectEqualStrings(expected_wt, got_wt);
}
