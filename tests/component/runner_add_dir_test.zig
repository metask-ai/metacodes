const std = @import("std");
const builtin = @import("builtin");
const runner = @import("test_runner");
const ppaths = @import("platform").paths;

const testing = std.testing;
const App = runner.app_module.App;

const EnvGuard = struct {
    name: [*:0]const u8,
    previous: ?[:0]u8,

    fn set(name: [*:0]const u8, value: ?[*:0]const u8) !EnvGuard {
        const previous = if (std.c.getenv(name)) |raw| try testing.allocator.dupeZ(u8, std.mem.span(raw)) else null;
        if (value) |v| ppaths.setEnv(name, v) else ppaths.unsetEnv(name);
        return .{ .name = name, .previous = previous };
    }

    fn restore(self: EnvGuard) void {
        if (self.previous) |previous| {
            ppaths.setEnv(self.name, previous.ptr);
            testing.allocator.free(previous);
        } else ppaths.unsetEnv(self.name);
    }
};

fn noHelp() void {}

fn startApp(arena: std.mem.Allocator, io: std.Io, root: []const u8) !*App {
    var config = runner.startup.parseArgsForTest(&.{ "metacodes", "--base-url", "http://127.0.0.1:9/v1/messages", "--model", "test-model" }, arena, noHelp);
    try testing.expect(config.parse_error == null);
    config.state_root = try std.fs.path.join(arena, &.{ root, ".metacodes" });
    return App.init(arena, io, config, "test-key");
}

fn lastAdded(app: *const App) []const u8 {
    const list = app.config.add_dirs orelse return "";
    const start = if (std.mem.lastIndexOfScalar(u8, list, 0)) |index| index + 1 else 0;
    return list[start..];
}

test "runner /add-dir: a missing path and a file are refused, and nothing is added" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(testing.io, &root_buffer)];
    try tmp.dir.createDirPath(testing.io, ".metacodes");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "plain.txt", .data = "" });
    const guards = [_]EnvGuard{
        try EnvGuard.set("HOME", (try arena.dupeZ(u8, root)).ptr),
        try EnvGuard.set("METACODES_NO_PROBE", "1"),
        try EnvGuard.set("METACODES_KG_AUTOSTART", "0"),
        try EnvGuard.set("METACODES_JEV_URL", "off"),
    };
    defer for (guards) |guard| guard.restore();

    var io_runtime = @import("platform").signal.threadedIo(arena, .{});
    defer io_runtime.deinit();
    const app = try startApp(arena, io_runtime.io(), root);
    defer app.deinit();
    const dirs_before = app.additionalDirs().len;

    try testing.expectError(error.FileNotFound, app.addDirectory(try std.fs.path.join(arena, &.{ root, "missing" })));
    try testing.expectError(error.FileNotFound, app.addDirectory("no-such-dir-for-the-add-dir-test"));
    try testing.expectError(error.NotDir, app.addDirectory(try std.fs.path.join(arena, &.{ root, "plain.txt" })));
    try testing.expect(app.config.add_dirs == null);
    try testing.expectEqual(dirs_before, app.additionalDirs().len);
}

test "runner /add-dir: a directory is added by its absolute path, read against the working directory or a leading ~" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(testing.io, &root_buffer)];
    for ([_][]const u8{ ".metacodes", "extra", "proj" }) |dir| try tmp.dir.createDirPath(testing.io, dir);
    const guards = [_]EnvGuard{
        try EnvGuard.set("HOME", (try arena.dupeZ(u8, root)).ptr),
        try EnvGuard.set("METACODES_NO_PROBE", "1"),
        try EnvGuard.set("METACODES_KG_AUTOSTART", "0"),
        try EnvGuard.set("METACODES_JEV_URL", "off"),
    };
    defer for (guards) |guard| guard.restore();

    var io_runtime = @import("platform").signal.threadedIo(arena, .{});
    defer io_runtime.deinit();
    const app = try startApp(arena, io_runtime.io(), root);
    defer app.deinit();
    const dirs_before = app.additionalDirs().len;

    try app.addDirectory(try std.fs.path.join(arena, &.{ root, ".", "extra" }));
    try testing.expectEqualStrings(try std.fs.path.join(arena, &.{ root, "extra" }), app.config.add_dirs.?);
    try testing.expectEqual(dirs_before + 1, app.additionalDirs().len);

    try app.addDirectory("~/proj");
    try testing.expectEqualStrings(try std.fs.path.join(arena, &.{ root, "proj" }), lastAdded(app));

    try app.addDirectory(".");
    try testing.expectEqualStrings(app.cwdAbs(), lastAdded(app));
}
