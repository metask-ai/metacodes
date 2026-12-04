const std = @import("std");
const pfs = @import("platform").fs;
const hooks = @import("hooks.zig");

const MAX_SETTINGS_BYTES: usize = 4 * 1024 * 1024;

pub const Loaded = struct {
    set: hooks.HookSet,
    diagnostics: hooks.Diagnostics,

    pub fn deinit(self: *Loaded) void {
        self.set.deinit();
        self.diagnostics.deinit();
        self.* = undefined;
    }
};

pub fn load(allocator: std.mem.Allocator, project_dir: []const u8, home: ?[]const u8) !Loaded {
    return loadWith(allocator, project_dir, home, &.{});
}

pub fn loadWith(allocator: std.mem.Allocator, project_dir: ?[]const u8, home: ?[]const u8, unread_settings: []const []const u8) !Loaded {
    var diagnostics = hooks.Diagnostics.init(allocator);
    errdefer diagnostics.deinit();

    const project_settings: ?[]u8 = if (project_dir) |dir| try std.fmt.allocPrint(allocator, "{s}/.claude/settings.json", .{dir}) else null;
    defer if (project_settings) |path| allocator.free(path);
    const home_settings: ?[]u8 = if (home) |h| try std.fmt.allocPrint(allocator, "{s}/.claude/settings.json", .{h}) else null;
    defer if (home_settings) |path| allocator.free(path);

    var layers: std.ArrayList(hooks.Layer) = .empty;
    defer {
        for (layers.items) |layer| allocator.free(layer.content);
        layers.deinit(allocator);
    }
    for ([_]?[]const u8{ project_settings, home_settings }) |maybe_path| {
        const path = maybe_path orelse continue;
        const seen = for (layers.items) |layer| {
            if (std.mem.eql(u8, layer.path, path)) break true;
        } else false;
        if (seen) continue;
        const content = readFile(allocator, path) catch continue;
        layers.append(allocator, .{ .path = path, .content = content }) catch {
            allocator.free(content);
            return error.OutOfMemory;
        };
    }

    const project_local: ?[]u8 = if (project_dir) |dir| try std.fmt.allocPrint(allocator, "{s}/.claude/settings.local.json", .{dir}) else null;
    defer if (project_local) |path| allocator.free(path);
    if (project_local) |path| try reportUnread(allocator, &diagnostics, layers.items, path);
    for (unread_settings) |path| try reportUnread(allocator, &diagnostics, layers.items, path);

    const set = try hooks.parseAndMerge(allocator, layers.items, &diagnostics);
    return .{ .set = set, .diagnostics = diagnostics };
}

fn reportUnread(allocator: std.mem.Allocator, diagnostics: *hooks.Diagnostics, layers: []const hooks.Layer, path: []const u8) !void {
    for (layers) |layer| {
        if (std.mem.eql(u8, layer.path, path)) return;
    }
    const content = readFile(allocator, path) catch return;
    defer allocator.free(content);
    try hooks.reportUnreadFile(allocator, diagnostics, path, content);
}

fn readFile(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    const path_z = try allocator.dupeZ(u8, path);
    defer allocator.free(path_z);
    const fd = pfs.open(path_z.ptr, .{ .ACCMODE = .RDONLY }, @as(std.c.mode_t, 0));
    if (fd < 0) return error.FileNotFound;
    defer _ = pfs.close(fd);
    var content: std.ArrayList(u8) = .empty;
    errdefer content.deinit(allocator);
    var buf: [4096]u8 = undefined;
    while (true) {
        const n = pfs.read(fd, &buf);
        if (n < 0) return error.ReadFailed;
        if (n == 0) break;
        if (content.items.len + @as(usize, @intCast(n)) > MAX_SETTINGS_BYTES) return error.FileTooLarge;
        try content.appendSlice(allocator, buf[0..@intCast(n)]);
    }
    return content.toOwnedSlice(allocator);
}

test "hooks load from the project and home settings and a local settings file with hooks is reported" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "project/.claude");
    try tmp.dir.createDirPath(std.testing.io, "home/.claude");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "project/.claude/settings.json", .data = "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"Bash\",\"hooks\":[{\"type\":\"command\",\"command\":\"true\"}]}]}}" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "home/.claude/settings.json", .data = "{\"hooks\":{\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"true\"}]}]}}" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "project/.claude/settings.local.json", .data = "{\"hooks\":{\"Stop\":[]}}" });
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buf);
    const root = root_buf[0..root_len];
    const project = try std.fs.path.join(allocator, &.{ root, "project" });
    defer allocator.free(project);
    const home = try std.fs.path.join(allocator, &.{ root, "home" });
    defer allocator.free(home);

    var loaded = try load(allocator, project, home);
    defer loaded.deinit();
    try std.testing.expectEqual(@as(usize, 1), loaded.set.pre_tool_use.len);
    try std.testing.expectEqual(@as(usize, 1), loaded.set.stop.len);
    try std.testing.expect(loaded.diagnostics.find(.unread_settings_file) != null);
}

test "a workspace without settings loads no hooks" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buf);
    var loaded = try load(allocator, root_buf[0..root_len], null);
    defer loaded.deinit();
    try std.testing.expect(loaded.set.isEmpty());
    try std.testing.expectEqual(@as(usize, 0), loaded.diagnostics.items().len);
}
