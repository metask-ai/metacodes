const std = @import("std");
const builtin = @import("builtin");
const harness = @import("harness");
const core = @import("test_core");

const testing = std.testing;

const REPLY_SSE =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_1\",\"role\":\"assistant\",\"model\":\"claude-sonnet-4-6\",\"usage\":{\"input_tokens\":10,\"output_tokens\":2}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"retry-line-reply-marker\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":2}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

const OVERLOADED_BODY = "{\"type\":\"error\",\"error\":{\"type\":\"overloaded_error\",\"message\":\"fake overload\"}}";
const UNAVAILABLE = "HTTP/1.1 503 Service Unavailable";
const OK = "HTTP/1.1 200 OK";

const RETRY_LINE_PREFIX = "model request attempt ";

const Run = struct {
    exit_code: i32,
    stdout: []const u8,
    stderr: []const u8,
};

const Case = struct {
    arena_state: std.heap.ArenaAllocator,
    tmp: testing.TmpDir,
    cli: []const u8,
    root: []const u8,
    runs: u32 = 0,

    fn init(self: *Case) !void {
        const raw_cli = std.c.getenv("METACODES_TEST_CLI_BIN") orelse return error.SkipZigTest;
        self.arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        errdefer self.arena_state.deinit();
        const a = self.arena_state.allocator();
        self.tmp = testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        var root_buf: [std.fs.max_path_bytes]u8 = undefined;
        self.root = try a.dupe(u8, root_buf[0..try self.tmp.dir.realPath(testing.io, &root_buf)]);
        self.cli = try std.Io.Dir.cwd().realPathFileAlloc(testing.io, std.mem.span(raw_cli), a);
        self.runs = 0;
    }

    fn deinit(self: *Case) void {
        self.tmp.cleanup();
        self.arena_state.deinit();
    }

    fn run(self: *Case, server: *harness.MockServer, json: bool) !Run {
        const a = self.arena_state.allocator();
        self.runs += 1;
        const state_name = try std.fmt.allocPrint(a, "state{d}", .{self.runs});
        const work_name = try std.fmt.allocPrint(a, "work{d}", .{self.runs});
        try self.tmp.dir.createDirPath(testing.io, state_name);
        try self.tmp.dir.createDirPath(testing.io, work_name);
        const state = try std.fs.path.join(a, &.{ self.root, state_name });
        const work = try std.fs.path.join(a, &.{ self.root, work_name });
        var argv: std.ArrayList(?[*:0]const u8) = .empty;
        const base = [_][]const u8{
            "/usr/bin/env",
            "-i",
            try std.fmt.allocPrint(a, "HOME={s}", .{self.root}),
            "PATH=/usr/bin:/bin",
            "TZ=UTC",
            "METACODES_KG_AUTOSTART=0",
            "METACODES_JEV_URL=off",
            "METACODES_NO_PROBE=1",
            "METACODES_NO_UPDATE_CHECK=1",
            "TTY_SKIP_MODEL=1",
            self.cli,
            "--state-dir",
            state,
            "--sessions-dir",
            state,
            "--base-url",
            try server.urlOwned(a),
            "--api-key",
            "sk-ant-test-local",
            "--model",
            "claude-sonnet-4-6",
            "--no-lsp",
            "-p",
            "hi",
        };
        for (base) |arg| try argv.append(a, (try a.dupeZ(u8, arg)).ptr);
        if (json) try argv.append(a, (try a.dupeZ(u8, "--json")).ptr);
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
};

fn retryLines(a: std.mem.Allocator, stderr: []const u8) ![]const []const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, stderr, '\n');
    while (it.next()) |line| {
        if (std.mem.startsWith(u8, line, RETRY_LINE_PREFIX)) try lines.append(a, line);
    }
    return lines.toOwnedSlice(a);
}

fn expectRetryLine(line: []const u8, failed_attempt: u32, failure: []const u8) !void {
    var buf: [64]u8 = undefined;
    const head = try std.fmt.bufPrint(&buf, "{s}{d}/", .{ RETRY_LINE_PREFIX, failed_attempt });
    errdefer std.debug.print("retry line: {s}\n", .{line});
    try testing.expect(std.mem.startsWith(u8, line, head));
    const after = std.mem.indexOf(u8, line, " failed after ") orelse return error.NoWaitedTime;
    const reason = std.mem.indexOfPos(u8, line, after, "s: ") orelse return error.NoFailureReason;
    const named = line[reason + "s: ".len ..];
    try testing.expect(std.mem.startsWith(u8, named, failure));
    try testing.expect(named.len > 0 and named[0] != ';');
    try testing.expect(std.mem.indexOfPos(u8, line, reason, "; retrying in ") != null);
    try testing.expect(std.mem.endsWith(u8, line, "s"));
}

fn baseline(case: *Case, json: bool) !Run {
    var server = try harness.MockServer.startCassette(&.{REPLY_SSE}, 0);
    defer server.stop();
    const out = try case.run(server, json);
    errdefer std.debug.print("baseline exit {d}\nstdout:\n{s}\nstderr:\n{s}\n", .{ out.exit_code, out.stdout, out.stderr });
    try testing.expectEqual(@as(i32, 0), out.exit_code);
    try testing.expectEqual(@as(usize, 0), (try retryLines(case.arena_state.allocator(), out.stderr)).len);
    try testing.expect(std.mem.indexOf(u8, out.stdout, "retry-line-reply-marker") != null);
    return out;
}

test "L2 metacodes -p writes one stderr line before each model request retry, with the attempt, the limit, the failure and the wait, and leaves stdout and --json unchanged" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena_state.allocator();

    for ([_]bool{ false, true }) |json| {
        const clean = try baseline(&case, json);

        var unavailable = try harness.MockServer.startHttpCassette(
            &.{ OVERLOADED_BODY, OVERLOADED_BODY, REPLY_SSE },
            &.{ UNAVAILABLE, UNAVAILABLE, OK },
        );
        defer unavailable.stop();
        const retried = try case.run(unavailable, json);
        errdefer std.debug.print("json {any} exit {d}\nstdout:\n{s}\nstderr:\n{s}\n", .{ json, retried.exit_code, retried.stdout, retried.stderr });
        try testing.expectEqual(@as(i32, 0), retried.exit_code);
        try testing.expectEqual(@as(usize, 3), unavailable.requestCount());
        try testing.expectEqualStrings(clean.stdout, retried.stdout);
        const lines = try retryLines(a, retried.stderr);
        try testing.expectEqual(@as(usize, 2), lines.len);
        try expectRetryLine(lines[0], 1, "ServiceUnavailable");
        try expectRetryLine(lines[1], 2, "ServiceUnavailable");
    }

    const clean = try baseline(&case, false);
    var cut = try harness.MockServer.startCassetteMidStreamCut(&.{ REPLY_SSE, REPLY_SSE }, 0);
    defer cut.stop();
    const reissued = try case.run(cut, false);
    errdefer std.debug.print("cut exit {d}\nstdout:\n{s}\nstderr:\n{s}\n", .{ reissued.exit_code, reissued.stdout, reissued.stderr });
    try testing.expectEqual(@as(i32, 0), reissued.exit_code);
    try testing.expectEqual(@as(usize, 2), cut.requestCount());
    try testing.expectEqualStrings(clean.stdout, reissued.stdout);
    const lines = try retryLines(a, reissued.stderr);
    try testing.expectEqual(@as(usize, 1), lines.len);
    try expectRetryLine(lines[0], 1, "");
}
