const std = @import("std");
const builtin = @import("builtin");
const core = @import("test_core");

const testing = std.testing;

const PATH_VARIABLES = [_][]const u8{
    "METACODES_AUTH_FILE",
    "METACODES_OAUTH_DIR",
    "METACODES_KG_CONFIG",
    "METACODES_LOG_FILE",
    "METACODES_RECORD_DIR",
    "METACODES_LEAN_KERNEL_PATH",
    "RG_BIN",
};

const Run = struct {
    exit_code: i32,
    stdout: []const u8,
    stderr: []const u8,
};

fn cliPath(a: std.mem.Allocator) ![]const u8 {
    const raw = std.c.getenv("METACODES_TEST_CLI_BIN") orelse return error.SkipZigTest;
    return std.Io.Dir.cwd().realPathFileAlloc(testing.io, std.mem.span(raw), a);
}

fn runCli(a: std.mem.Allocator, cli: []const u8, work: []const u8, extra_env: []const []const u8, args: []const []const u8) !Run {
    var argv: std.ArrayList(?[*:0]const u8) = .empty;
    const base = [_][]const u8{
        "/usr/bin/env",
        "PATH=/usr/bin:/bin",
        "METACODES_KG_AUTOSTART=0",
        "METACODES_JEV_URL=off",
        "METACODES_NO_PROBE=1",
    };
    for (base) |arg| try argv.append(a, (try a.dupeZ(u8, arg)).ptr);
    for (extra_env) |assignment| try argv.append(a, (try a.dupeZ(u8, assignment)).ptr);
    try argv.append(a, (try a.dupeZ(u8, cli)).ptr);
    for (args) |arg| try argv.append(a, (try a.dupeZ(u8, arg)).ptr);
    try argv.append(a, null);
    const out = try core.tools_common.spawnCaptureWithStderrTimed(
        argv.items,
        a,
        null,
        60_000,
        null,
        core.tools_common.MAX_SPAWN_CAPTURE_BYTES,
        work,
    );
    return .{ .exit_code = out.exit_code, .stdout = out.stdout, .stderr = out.stderr };
}

test "logout: an empty METACODES_AUTH_FILE or METACODES_OAUTH_DIR finds no state root, as an unset one does" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cli = try cliPath(arena);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var work_buf: [std.fs.max_path_bytes]u8 = undefined;
    const work = work_buf[0..try tmp.dir.realPath(testing.io, &work_buf)];
    for ([_][]const u8{ "METACODES_AUTH_FILE=", "METACODES_OAUTH_DIR=" }) |empty| {
        const set_empty = try runCli(arena, cli, work, &.{empty}, &.{ "logout", "--provider", "metask" });
        const unset = try runCli(arena, cli, work, &.{}, &.{ "logout", "--provider", "metask" });
        try testing.expect(std.mem.indexOf(u8, unset.stdout, "No state root") != null or std.mem.indexOf(u8, unset.stderr, "No state root") != null);
        try testing.expectEqualStrings(unset.stdout, set_empty.stdout);
        try testing.expectEqualStrings(unset.stderr, set_empty.stderr);
        try testing.expectEqual(unset.exit_code, set_empty.exit_code);
    }
}

test "doctor: every path variable set to the empty string reports exactly what it reports unset" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cli = try cliPath(arena);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "state");
    try tmp.dir.createDirPath(testing.io, "home");
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    const state = try std.fs.path.join(arena, &.{ root, "state" });
    const home = try std.fs.path.join(arena, &.{ root, "home" });
    const home_env = try std.fmt.allocPrint(arena, "HOME={s}", .{home});
    for (PATH_VARIABLES) |name| {
        const empty = try std.fmt.allocPrint(arena, "{s}=", .{name});
        const set_empty = try runCli(arena, cli, root, &.{ home_env, empty }, &.{ "--state-dir", state, "doctor", "--json" });
        const unset = try runCli(arena, cli, root, &.{home_env}, &.{ "--state-dir", state, "doctor", "--json" });
        try testing.expectEqual(unset.exit_code, set_empty.exit_code);
        try testing.expectEqualStrings(unset.stdout, set_empty.stdout);
    }
}

test "providers list: an empty METACODES_CONFIG_FILE reads <state root>/config.json, as an unset one does" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cli = try cliPath(arena);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "state");
    try tmp.dir.createDirPath(testing.io, "home");
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "state/config.json",
        .data =
        \\{"custom_providers": {"house-relay": {
        \\  "display_name": "House relay",
        \\  "credential_kinds": ["api_key"],
        \\  "env_aliases": [{"name": "HOUSE_RELAY_KEY", "kind": "api_key", "canonical": true}],
        \\  "channels": [{"id": "primary", "base_url": "https://relay.example.com/v1", "protocol": "openai_chat"}],
        \\  "models": [{"request_model_id": "relay-model", "display_name": "Relay model"}]}}}
        ,
    });
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    const state = try std.fs.path.join(arena, &.{ root, "state" });
    const home = try std.fs.path.join(arena, &.{ root, "home" });
    const home_env = try std.fmt.allocPrint(arena, "HOME={s}", .{home});
    const unset = try runCli(arena, cli, root, &.{home_env}, &.{ "--state-dir", state, "providers", "list" });
    const set_empty = try runCli(arena, cli, root, &.{ home_env, "METACODES_CONFIG_FILE=" }, &.{ "--state-dir", state, "providers", "list" });
    errdefer std.debug.print("unset:\n{s}{s}\nempty:\n{s}{s}\n", .{ unset.stdout, unset.stderr, set_empty.stdout, set_empty.stderr });
    try testing.expectEqual(@as(i32, 0), unset.exit_code);
    try testing.expect(std.mem.indexOf(u8, unset.stdout, "house-relay  House relay") != null);
    try testing.expectEqual(unset.exit_code, set_empty.exit_code);
    try testing.expectEqualStrings(unset.stdout, set_empty.stdout);
}
