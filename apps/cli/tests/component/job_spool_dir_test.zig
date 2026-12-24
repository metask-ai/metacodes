const std = @import("std");
const builtin = @import("builtin");
const harness = @import("harness");
const core = @import("test_core");
const pfs = @import("platform").fs;

const testing = std.testing;

const BASH_CALL_SSE =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_tool\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"tu_spool\",\"name\":\"Bash\",\"input\":{}}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"command\\\":\\\"printf 'spool-%s' reached\\\"}\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"},\"usage\":{\"output_tokens\":1}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

const REPLY_SSE =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_1\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"done\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":1}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

fn setMode(path: []const u8, mode: c_uint) !void {
    var buffer: [std.fs.max_path_bytes + 1]u8 = undefined;
    const path_z = try std.fmt.bufPrintZ(&buffer, "{s}", .{path});
    if (pfs.chmod(path_z.ptr, mode) != 0) return error.ChmodFailed;
}

const Fixture = struct {
    arena_state: std.heap.ArenaAllocator,
    tmp: testing.TmpDir,
    root: []const u8,
    cli: []const u8,
    shared: []const u8,
    server: *harness.MockServer,
    extra_env: []const []const u8,

    fn init(self: *Fixture) !void {
        self.extra_env = &.{};
        const raw_cli = std.c.getenv("METACODES_TEST_CLI_BIN") orelse return error.SkipZigTest;
        self.arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        errdefer self.arena_state.deinit();
        const a = self.arena_state.allocator();
        self.cli = try std.Io.Dir.cwd().realPathFileAlloc(testing.io, std.mem.span(raw_cli), a);
        self.tmp = testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
        self.root = try a.dupe(u8, root_buffer[0..try self.tmp.dir.realPath(testing.io, &root_buffer)]);
        for ([_][]const u8{ "home", "state", "work/.git", "tmp/metacodes-jobs" }) |dir| try self.tmp.dir.createDirPath(testing.io, dir);
        self.shared = try std.fs.path.join(a, &.{ self.root, "tmp", "metacodes-jobs" });
        try setMode(self.shared, 0o555);
        self.server = try harness.MockServer.startCassette(&.{ BASH_CALL_SSE, REPLY_SSE }, 0);
    }

    fn deinit(self: *Fixture) void {
        self.server.stop();
        setMode(self.shared, 0o755) catch {};
        self.tmp.cleanup();
        self.arena_state.deinit();
    }

    fn run(self: *Fixture, stdin_text: ?[]const u8, cli_args: []const []const u8) !core.tools_common.SpawnOut {
        const a = self.arena_state.allocator();
        var argv: std.ArrayList(?[*:0]const u8) = .empty;
        if (stdin_text) |text| {
            try self.tmp.dir.writeFile(testing.io, .{ .sub_path = "input", .data = text });
            for ([_][]const u8{ "/bin/sh", "-c", "exec \"$@\" < \"$0\"", try std.fs.path.join(a, &.{ self.root, "input" }) }) |arg|
                try argv.append(a, (try a.dupeZ(u8, arg)).ptr);
        }
        const env_args = [_][]const u8{
            "/usr/bin/env",
            "-i",
            try std.fmt.allocPrint(a, "HOME={s}/home", .{self.root}),
            try std.fmt.allocPrint(a, "TMPDIR={s}/tmp", .{self.root}),
            "PATH=/usr/bin:/bin",
            "METACODES_KG_AUTOSTART=0",
            "METACODES_JEV_URL=off",
            "METACODES_NO_PROBE=1",
            "METASK_API_KEY=sk-placeholder-never-sent",
            try std.fmt.allocPrint(a, "METACODES_BASE_URL={s}", .{try self.server.urlOwned(a)}),
            self.cli,
            "--state-dir",
            try std.fs.path.join(a, &.{ self.root, "state" }),
        };
        for (env_args[0..2]) |arg| try argv.append(a, (try a.dupeZ(u8, arg)).ptr);
        for (self.extra_env) |arg| try argv.append(a, (try a.dupeZ(u8, arg)).ptr);
        for (env_args[2..]) |arg| try argv.append(a, (try a.dupeZ(u8, arg)).ptr);
        for (cli_args) |arg| try argv.append(a, (try a.dupeZ(u8, arg)).ptr);
        try argv.append(a, null);
        const work = try std.fs.path.join(a, &.{ self.root, "work" });
        return core.tools_common.spawnCaptureWithStderrTimed(argv.items, a, null, 60_000, null, core.tools_common.MAX_SPAWN_CAPTURE_BYTES, work);
    }

    fn expectBashReached(self: *Fixture) !void {
        try testing.expectEqual(@as(usize, 2), self.server.requestCount());
        const followup = (self.server.requestAt(1) orelse return error.NoRequestCaptured).body();
        try testing.expect(std.mem.indexOf(u8, followup, "spool-reached") != null);
    }
};

test "L2 a read-only metacodes-jobs left in TMPDIR by another account does not stop a Bash session" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    if (std.c.geteuid() == 0) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const out = try fixture.run(null, &.{ "--permission", "bypassPermissions", "-p", "run the spool check" });
    errdefer std.debug.print("exit {d}; stdout:\n{s}\nstderr:\n{s}\n", .{ out.exit_code, out.stdout, out.stderr });
    try testing.expectEqual(@as(i32, 0), out.exit_code);
    try fixture.expectBashReached();
    try testing.expect(std.mem.indexOf(u8, out.stdout, "done") != null);
}

test "L2 a TMPDIR where no private directory can be made moves the spool to /tmp and logs why" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    if (std.c.geteuid() == 0) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const a = fixture.arena_state.allocator();
    const temp = try std.fs.path.join(a, &.{ fixture.root, "tmp" });
    try setMode(temp, 0o555);
    defer setMode(temp, 0o755) catch {};
    fixture.extra_env = &.{"METACODES_LOG=warn"};

    const out = try fixture.run(null, &.{ "--permission", "bypassPermissions", "-p", "run the spool check" });
    errdefer std.debug.print("exit {d}; stdout:\n{s}\nstderr:\n{s}\n", .{ out.exit_code, out.stdout, out.stderr });
    try testing.expectEqual(@as(i32, 0), out.exit_code);
    try fixture.expectBashReached();
    const logged = try std.fmt.allocPrint(a, "no private spool directory under {s} (a directory could not be created there); using /tmp/metacodes-jobs-", .{temp});
    try testing.expect(std.mem.indexOf(u8, out.stderr, logged) != null);
}
