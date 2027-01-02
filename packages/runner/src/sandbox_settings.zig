const std = @import("std");
const config = @import("metacodes-internal").sandbox.config;
const json_depth = @import("metacodes-base").util.json_depth;
const internal_path = @import("metacodes-internal").util.path;
const paths = @import("metacodes-internal").platform.paths;
const pfs = @import("metacodes-internal").platform.fs;

pub const not_used_here = "Sandbox is on in your settings, but this interface does not use it: commands run without a sandbox. Only metacodes -p uses it, on macOS and Linux.";

pub const Places = struct {
    flag: ?[]const u8 = null,
    project_dir: ?[]const u8 = null,
    home: ?[]const u8 = null,

    pub fn here(arena: std.mem.Allocator, flag: ?[]const u8) Places {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        return .{
            .flag = flag,
            .project_dir = if (pfs.getCwd(&buf)) |cwd| internal_path.findRepoRoot(arena, cwd) catch null else null,
            .home = paths.homeDir(),
        };
    }
};

pub const Found = struct { settings: config.SandboxSettings, path: []u8 };

pub fn turnedOn(allocator: std.mem.Allocator, places: Places) error{OutOfMemory}!?Found {
    const named = [_]?[]u8{
        if (places.flag) |path| try allocator.dupe(u8, path) else null,
        if (places.project_dir) |dir| try std.fs.path.join(allocator, &.{ dir, ".claude/settings.json" }) else null,
        if (places.home) |dir| try std.fs.path.join(allocator, &.{ dir, ".claude/settings.json" }) else null,
    };
    var kept: ?[]u8 = null;
    defer for (named) |maybe| if (maybe) |path| {
        if (kept == null or kept.?.ptr != path.ptr) allocator.free(path);
    };
    for (named) |maybe| {
        const path = maybe orelse continue;
        const text = read(allocator, path) catch continue;
        defer allocator.free(text);
        var parsed = json_depth.parseFromSlice(std.json.Value, allocator, text, .{}) catch continue;
        defer parsed.deinit();
        var settings = config.parse(allocator, parsed.value) catch continue;
        if (!settings.enabled) {
            settings.deinit();
            continue;
        }
        kept = path;
        return .{ .settings = settings, .path = path };
    }
    return null;
}

pub fn isTurnedOn(allocator: std.mem.Allocator, places: Places) bool {
    var found = (turnedOn(allocator, places) catch return false) orelse return false;
    found.settings.deinit();
    allocator.free(found.path);
    return true;
}

fn read(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    const path_z = try allocator.dupeZ(u8, path);
    defer allocator.free(path_z);
    const fd = try pfs.openZ(path_z, .{ .ACCMODE = .RDONLY }, 0);
    defer pfs.close(fd);
    return @import("metacodes-internal").tools.common.readAllFromFd(fd, allocator);
}

test "the first settings file that turns the sandbox on counts, in the order -p reads them" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(testing.io, &buf)];
    const places: Places = .{
        .flag = try std.fs.path.join(arena, &.{ root, "flag.json" }),
        .project_dir = try std.fs.path.join(arena, &.{ root, "project" }),
        .home = try std.fs.path.join(arena, &.{ root, "home" }),
    };
    for ([_][]const u8{ "project/.claude", "home/.claude" }) |dir| try tmp.dir.createDirPath(testing.io, dir);
    try testing.expect(!isTurnedOn(testing.allocator, places));
    const on = "{\"sandbox\":{\"enabled\":true,\"failIfUnavailable\":true}}";
    for ([_][]const u8{ "home/.claude/settings.json", "project/.claude/settings.json", "flag.json" }) |file| {
        try tmp.dir.writeFile(testing.io, .{ .sub_path = file, .data = "{\"sandbox\":{\"enabled\":false}}" });
        try testing.expectEqual(!std.mem.startsWith(u8, file, "home"), isTurnedOn(testing.allocator, places));
        try tmp.dir.writeFile(testing.io, .{ .sub_path = file, .data = on });
        var found = (try turnedOn(testing.allocator, places)).?;
        defer testing.allocator.free(found.path);
        defer found.settings.deinit();
        try testing.expectEqualStrings(try std.fs.path.resolve(arena, &.{ root, file }), try std.fs.path.resolve(arena, &.{found.path}));
        try testing.expect(found.settings.fail_if_unavailable);
    }
}

test "a settings file nested past 100 levels is skipped instead of turning the sandbox on" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(testing.io, &buf)];
    try tmp.dir.createDirPath(testing.io, "project/.claude");
    const deep = try json_depth.nested(arena, "{\"sandbox\":{\"enabled\":true},\"extra\":", 150, "}");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "project/.claude/settings.json", .data = deep });
    const places: Places = .{
        .project_dir = try std.fs.path.join(arena, &.{ root, "project" }),
    };
    const found = try turnedOn(testing.allocator, places);
    if (found) |entry| {
        var settings = entry.settings;
        settings.deinit();
        testing.allocator.free(entry.path);
    }
    try testing.expect(found == null);
}

test "Places.here skips parent settings outside a repository and finds the repo root inside one" {
    const testing = std.testing;
    const a = testing.allocator;
    const fs_mod = @import("metacodes-base").util.fs;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var root_buf: [512]u8 = undefined;
    const raw_root = fs_mod.testing.uniqueDir(&root_buf, "cc-zig-sb-places");
    defer fs_mod.testing.rmrfBestEffort(raw_root);
    try fs_mod.mkdirParents(raw_root);

    var real_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const real_root_z = pfs.finalPath(raw_root.ptr, &real_buf) orelse return error.TestSetupFailed;
    const real_root = std.mem.span(real_root_z);

    const home = try std.fs.path.join(arena, &.{ real_root, "home" });
    const claude_dir = try std.fs.path.join(arena, &.{ real_root, "parent", ".claude" });
    const child_c_git = try std.fs.path.join(arena, &.{ real_root, "parent", "sub", "C", ".git" });
    const sub_z = try std.fs.path.joinZ(arena, &.{ real_root, "parent", "sub" });
    for ([_][]const u8{ home, claude_dir, child_c_git, sub_z }) |dir| {
        try fs_mod.mkdirParents(dir);
    }
    const settings_file = try std.fs.path.joinZ(arena, &.{ claude_dir, "settings.json" });
    {
        const fd = pfs.open(settings_file.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o600);
        if (fd < 0) return error.TestSetupFailed;
        defer _ = pfs.close(fd);
        _ = pfs.write(fd, "{\"sandbox\":{\"enabled\":true}}");
    }

    var saved_cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const saved_cwd = pfs.getCwd(&saved_cwd_buf) orelse return error.TestSetupFailed;
    const saved_cwd_z = try a.dupeZ(u8, saved_cwd);
    defer a.free(saved_cwd_z);
    if (pfs.chdir(sub_z.ptr) != 0) return error.TestSetupFailed;
    defer _ = pfs.chdir(saved_cwd_z.ptr);

    const outside_places = Places.here(arena, null);
    try testing.expect(outside_places.project_dir == null);
    try testing.expect(!isTurnedOn(a, .{ .project_dir = outside_places.project_dir, .home = home }));

    const parent_git = try std.fs.path.join(arena, &.{ real_root, "parent", ".git" });
    try fs_mod.mkdirParents(parent_git);
    const parent_expected = try std.fs.path.join(arena, &.{ real_root, "parent" });
    const repo_places = Places.here(arena, null);
    const got_project = repo_places.project_dir orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings(parent_expected, got_project);
    try testing.expect(isTurnedOn(a, .{ .project_dir = repo_places.project_dir, .home = home }));
}
