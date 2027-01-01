//! Settings 5 层文件加载:把 managed / cli / local_project / shared_project / user
//! 5 处的 JSON 都读出来,各自解析成 Layer,聚合成 MergedSettings。
//!
//! 单层文件不存在 / 解析失败 → 只 log,不阻塞其它层和启动。

const std = @import("std");
const json_depth = @import("metacodes-base").util.json_depth;
const builtin = @import("builtin");
const pfs = @import("platform").fs;
const settings = @import("settings.zig");
const log = @import("metacodes-base").util.log;

pub const Paths = struct {
    /// managed-settings.json 系统级路径(可空,空就只查默认)
    managed: ?[]const u8 = null,
    /// CLI --settings <path>(可空)
    cli: ?[]const u8 = null,
    /// project 根目录(用于推导 .claude/settings*.json),可空则跳过 project 两层
    project_root: ?[]const u8 = null,
    /// HOME(用于 ~/.claude/settings.json),可空则取 $HOME
    home: ?[]const u8 = null,
    /// CLI inline 规则(--allowedTools / --disallowedTools / --add-dir),逗号分隔。
    cli_allow: ?[]const u8 = null,
    cli_deny: ?[]const u8 = null,
    /// --add-dir 多值,用 \x00 分隔。
    cli_dirs: ?[]const u8 = null,
};

/// 加载所有 5 层,聚合返回。caller 负责 deinit。
pub fn load(alloc: std.mem.Allocator, paths: Paths) !settings.MergedSettings {
    var layers: std.ArrayList(settings.Layer) = .empty;
    errdefer {
        for (layers.items) |L| {
            for (L.allow) |r| alloc.free(r.raw);
            for (L.ask) |r| alloc.free(r.raw);
            for (L.deny) |r| alloc.free(r.raw);
            alloc.free(L.allow);
            alloc.free(L.ask);
            alloc.free(L.deny);
            for (L.additional_directories) |d| alloc.free(d);
            alloc.free(L.additional_directories);
        }
        layers.deinit(alloc);
    }

    // 顺序:managed 最高优先(放第一,但 evaluate 按 deny→allow→ask 走,
    //       deny 在哪一层都先扫,所以放第一只对 allow/ask 决胜有意义)
    try maybePushFile(alloc, &layers, .managed, defaultManagedPath(paths), false);

    // CLI inline layer(--allowedTools/--disallowedTools/--add-dir)在 --settings 文件之前
    if (paths.cli_allow != null or paths.cli_deny != null or paths.cli_dirs != null) {
        const L = try settings.buildInlineLayer(alloc, .cli, paths.cli_allow, null, paths.cli_deny, paths.cli_dirs);
        errdefer L.deinit(alloc);
        try layers.append(alloc, L);
    }
    try maybePushFile(alloc, &layers, .cli, paths.cli, true);

    if (paths.project_root) |root| {
        var buf1: [std.fs.max_path_bytes]u8 = undefined;
        const local = std.fmt.bufPrint(&buf1, "{s}/.claude/settings.local.json", .{root}) catch null;
        if (local) |p| try maybePushFile(alloc, &layers, .local_project, p, false);

        var buf2: [std.fs.max_path_bytes]u8 = undefined;
        const shared = std.fmt.bufPrint(&buf2, "{s}/.claude/settings.json", .{root}) catch null;
        if (shared) |p| try maybePushFile(alloc, &layers, .shared_project, p, false);
    }

    // HOME / Windows USERPROFILE(paths.home 优先,回退可移植 homeDir)。
    const home_path = paths.home orelse @import("platform").paths.homeDir();
    if (home_path) |h| {
        var buf3: [std.fs.max_path_bytes]u8 = undefined;
        const user = std.fmt.bufPrint(&buf3, "{s}/.claude/settings.json", .{h}) catch null;
        if (user) |p| try maybePushFile(alloc, &layers, .user, p, false);
    }

    return settings.MergedSettings{
        .layers = try layers.toOwnedSlice(alloc),
        .allocator = alloc,
    };
}

pub fn systemManagedPath() ?[]const u8 {
    return switch (builtin.os.tag) {
        .macos => "/Library/Application Support/ClaudeCode/managed-settings.json",
        .linux => "/etc/claude-code/managed-settings.json",
        else => null,
    };
}

fn defaultManagedPath(p: Paths) ?[]const u8 {
    return p.managed orelse systemManagedPath();
}

fn pushBroken(
    alloc: std.mem.Allocator,
    layers: *std.ArrayList(settings.Layer),
    source: settings.Source,
    path: []const u8,
    reason: anyerror,
) !void {
    log.err("settings", "{s} cannot be read or parsed ({s}): the start is default, and bypassPermissions and auto are off", .{ path, @errorName(reason) });
    try layers.append(alloc, settings.brokenLayer(source));
}

fn maybePushFile(
    alloc: std.mem.Allocator,
    layers: *std.ArrayList(settings.Layer),
    source: settings.Source,
    path_opt: ?[]const u8,
    missing_is_broken: bool,
) !void {
    const path = path_opt orelse return;
    if (path.len == 0) return;
    const content = readFile(alloc, path) catch |e| {
        if (e == error.FileNotFound and !missing_is_broken) return;
        return pushBroken(alloc, layers, source, path, e);
    };
    defer alloc.free(content);

    var parsed = json_depth.parseFromSlice(std.json.Value, alloc, content, .{}) catch |e| {
        return pushBroken(alloc, layers, source, path, e);
    };
    defer parsed.deinit();

    const L = settings.parseLayer(alloc, source, parsed.value) catch |e| {
        return pushBroken(alloc, layers, source, path, e);
    };
    errdefer L.deinit(alloc);
    try layers.append(alloc, L);
    log.info("settings", "loaded {s}: allow={d} ask={d} deny={d}", .{
        path,
        L.allow.len,
        L.ask.len,
        L.deny.len,
    });
}

pub fn openSettingsFile(path: [*:0]const u8) pfs.Fd {
    return pfs.openReadShared(path);
}

fn readFile(alloc: std.mem.Allocator, path: []const u8) ![]u8 {
    var pbuf: [std.fs.max_path_bytes + 1]u8 = undefined;
    if (path.len + 1 > pbuf.len) return error.PathTooLong;
    @memcpy(pbuf[0..path.len], path);
    pbuf[path.len] = 0;
    const fd = openSettingsFile(@ptrCast(&pbuf));
    if (fd < 0) return if (pfs.lastErrnoIs(.NOENT)) error.FileNotFound else error.OpenFailed;
    defer _ = pfs.close(fd);

    var all: std.ArrayList(u8) = .empty;
    errdefer all.deinit(alloc);
    var buf: [4096]u8 = undefined;
    while (true) {
        const n = pfs.read(fd, &buf);
        if (n < 0) return error.ReadFailed;
        if (n == 0) break;
        try all.appendSlice(alloc, buf[0..@intCast(n)]);
    }
    return try all.toOwnedSlice(alloc);
}

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;

test "load: inline layer allocation failures release the uncommitted layer" {
    const Build = struct {
        fn run(allocator: std.mem.Allocator, home: []const u8) !void {
            var merged = try load(allocator, .{ .home = home, .cli_allow = "Read,Write", .cli_deny = "Bash(*)", .cli_dirs = "extra\x00other" });
            defer merged.deinit();
        }
    };
    var path_buf: [512]u8 = undefined;
    const home = @import("metacodes-base").tools.test_tmp.path(&path_buf, "settings-allocation-home");
    try testing.checkAllAllocationFailures(testing.allocator, Build.run, .{home});
}

test "load: cli layer parse + evaluate" {
    const alloc = testing.allocator;

    // per-pid 临时目录(POSIX /tmp,Windows %TEMP%):不再依赖当前驱动器根下的 \tmp,
    // 也不与并发跑的其它测试进程共用一个固定路径(tools/test_tmp.zig 头注释)。
    var path_buf: [512]u8 = undefined;
    const path = @import("metacodes-base").tools.test_tmp.path(&path_buf, "cczig_settings.json");

    const fd = pfs.open(path.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o644));
    if (fd < 0) return error.WriteFailed;
    defer _ = pfs.close(fd);
    defer pfs.unlinkPath(path.ptr) catch {};

    const json_body = "{\"permissions\":{\"allow\":[\"Bash(git *)\"],\"deny\":[\"Bash(git push)\"]}}";
    _ = pfs.write(fd, json_body);

    var ms = try load(alloc, .{ .cli = path, .home = "", .project_root = null, .managed = null });
    defer ms.deinit();

    try testing.expectEqual(@as(usize, 1), ms.layers.len);

    var mctx = @import("rule_spec.zig").MatchContext{};
    try testing.expectEqual(settings.Decision.allow, settings.evaluate(&ms, &mctx, "Bash", "{\"command\":\"git status\"}"));
    try testing.expectEqual(settings.Decision.deny, settings.evaluate(&ms, &mctx, "Bash", "{\"command\":\"git push\"}"));
}

fn writeSettingsFile(path: [:0]const u8, body: []const u8) !void {
    const fd = pfs.open(path.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o644));
    if (fd < 0) return error.WriteFailed;
    defer _ = pfs.close(fd);
    _ = pfs.write(fd, body);
}

test "load: a settings file that does not parse starts in default and bypass stays off" {
    const alloc = testing.allocator;
    var path_buf: [512]u8 = undefined;
    const path = @import("metacodes-base").tools.test_tmp.path(&path_buf, "cczig_broken_settings.json");
    try writeSettingsFile(path, "{\"permissions\":{\"defaultMode\":\"dontAsk\",");
    defer pfs.unlinkPath(path.ptr) catch {};

    var ms = try load(alloc, .{ .cli = path, .home = "", .project_root = null, .managed = null });
    defer ms.deinit();
    try testing.expectEqual(@as(usize, 1), ms.layers.len);
    try testing.expectEqual(@import("mode.zig").Mode.default, settings.startupMode(&ms));
    try testing.expect(!ms.allowsMode(.bypass_permissions));
    try testing.expect(!ms.allowsMode(.auto));
    try testing.expect(ms.isAutoModeDisabled());
}

test "load: a settings file nested 300 levels deep is a broken layer: default start, bypass off" {
    const alloc = testing.allocator;
    var path_buf: [512]u8 = undefined;
    const path = @import("metacodes-base").tools.test_tmp.path(&path_buf, "cczig_deep_settings.json");
    const deep = try json_depth.nested(alloc, "{\"permissions\":{\"defaultMode\":\"dontAsk\",\"allow\":[\"Bash\"]},\"x\":", 300, "}");
    defer alloc.free(deep);
    try writeSettingsFile(path, deep);
    defer pfs.unlinkPath(path.ptr) catch {};

    var ms = try load(alloc, .{ .cli = path, .home = "", .project_root = null, .managed = null });
    defer ms.deinit();
    try testing.expectEqual(@as(usize, 1), ms.layers.len);
    try testing.expectEqual(@as(usize, 0), ms.layers[0].allow.len);
    try testing.expectEqual(@import("mode.zig").Mode.default, settings.startupMode(&ms));
    try testing.expect(!ms.allowsMode(.bypass_permissions));
}

test "load: a settings path that cannot be read starts in default and bypass stays off" {
    const alloc = testing.allocator;
    var path_buf: [512]u8 = undefined;
    const path = @import("metacodes-base").tools.test_tmp.path(&path_buf, "cczig_unreadable_settings");
    _ = pfs.rmdir(path.ptr);
    _ = pfs.mkdir(path.ptr, 0o755);
    defer _ = pfs.rmdir(path.ptr);

    var ms = try load(alloc, .{ .cli = path, .home = "", .project_root = null, .managed = null });
    defer ms.deinit();
    try testing.expectEqual(@import("mode.zig").Mode.default, settings.startupMode(&ms));
    try testing.expect(!ms.allowsMode(.bypass_permissions));
}

test "load: a missing --settings file is a broken layer: default start, bypass off" {
    const alloc = testing.allocator;
    var path_buf: [512]u8 = undefined;
    const path = @import("metacodes-base").tools.test_tmp.path(&path_buf, "cczig_missing_settings.json");
    _ = pfs.unlinkPath(path.ptr) catch {};

    var ms = try load(alloc, .{ .cli = path, .home = "", .project_root = null, .managed = null });
    defer ms.deinit();
    try testing.expectEqual(@as(usize, 1), ms.layers.len);
    try testing.expectEqual(@import("mode.zig").Mode.default, settings.startupMode(&ms));
    try testing.expect(!ms.allowsMode(.bypass_permissions));
}

test "load: a missing user settings file is no layer, and bypass is the start" {
    const alloc = testing.allocator;
    var home_buf: [512]u8 = undefined;
    const home = @import("metacodes-base").tools.test_tmp.path(&home_buf, "cczig_no_home_settings");
    _ = pfs.rmdir(home.ptr);
    _ = pfs.mkdir(home.ptr, 0o755);
    defer _ = pfs.rmdir(home.ptr);

    var ms = try load(alloc, .{ .home = home, .project_root = null, .managed = null });
    defer ms.deinit();
    try testing.expectEqual(@as(usize, 0), ms.layers.len);
    try testing.expectEqual(@import("mode.zig").Mode.bypass_permissions, settings.startupMode(&ms));
}

test "defaultManagedPath: with no override it is the platform path" {
    const got = defaultManagedPath(.{});
    if (systemManagedPath()) |want| {
        try testing.expectEqualStrings(want, got orelse return error.NoManagedPath);
    } else {
        try testing.expect(got == null);
    }
}

test "load: managed settings outrank the cli layer" {
    const alloc = testing.allocator;
    var managed_buf: [512]u8 = undefined;
    const managed = @import("metacodes-base").tools.test_tmp.path(&managed_buf, "cczig_managed_settings.json");
    var cli_buf: [512]u8 = undefined;
    const cli = @import("metacodes-base").tools.test_tmp.path(&cli_buf, "cczig_managed_cli_settings.json");
    try writeSettingsFile(managed, "{\"permissions\":{\"defaultMode\":\"dontAsk\"}}");
    defer pfs.unlinkPath(managed.ptr) catch {};
    try writeSettingsFile(cli, "{\"permissions\":{\"defaultMode\":\"acceptEdits\"}}");
    defer pfs.unlinkPath(cli.ptr) catch {};

    var ms = try load(alloc, .{ .managed = managed, .cli = cli, .home = "", .project_root = null });
    defer ms.deinit();
    try testing.expectEqual(@import("mode.zig").Mode.dont_ask, settings.startupMode(&ms));
}

test "load: a managed disableBypassPermissionsMode applies to the whole session" {
    const alloc = testing.allocator;
    var managed_buf: [512]u8 = undefined;
    const managed = @import("metacodes-base").tools.test_tmp.path(&managed_buf, "cczig_managed_disable_settings.json");
    var cli_buf: [512]u8 = undefined;
    const cli = @import("metacodes-base").tools.test_tmp.path(&cli_buf, "cczig_managed_disable_cli.json");
    try writeSettingsFile(managed, "{\"permissions\":{\"disableBypassPermissionsMode\":true}}");
    defer pfs.unlinkPath(managed.ptr) catch {};
    try writeSettingsFile(cli, "{\"permissions\":{\"defaultMode\":\"bypassPermissions\"}}");
    defer pfs.unlinkPath(cli.ptr) catch {};

    var ms = try load(alloc, .{ .managed = managed, .cli = cli, .home = "", .project_root = null });
    defer ms.deinit();
    try testing.expectEqual(@import("mode.zig").Mode.default, settings.startupMode(&ms));
}

test "systemManagedPath: macOS and Linux use the documented locations, other systems have none" {
    const expected: ?[]const u8 = switch (builtin.os.tag) {
        .macos => "/Library/Application Support/ClaudeCode/managed-settings.json",
        .linux => "/etc/claude-code/managed-settings.json",
        else => null,
    };
    if (expected) |want| {
        try testing.expectEqualStrings(want, systemManagedPath().?);
    } else {
        try testing.expect(systemManagedPath() == null);
    }
}
