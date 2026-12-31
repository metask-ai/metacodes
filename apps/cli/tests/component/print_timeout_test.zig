const std = @import("std");
const builtin = @import("builtin");
const harness = @import("harness");
const core = @import("test_core");
const cli_args = @import("cli_arguments.zig");
const runner_app = @import("metacodes-runner").app_root;
const runner_headless = @import("metacodes-runner").headless;
const ppaths = @import("platform").paths;
const psignal = @import("platform").signal;

const testing = std.testing;

const REPLY_SSE =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_1\",\"role\":\"assistant\",\"model\":\"claude-sonnet-4-6\",\"usage\":{\"input_tokens\":10,\"output_tokens\":2}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"fast-reply-marker\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":2}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

const PARTIAL_STALL_SSE =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_p1\",\"role\":\"assistant\",\"model\":\"claude-sonnet-4-6\",\"usage\":{\"input_tokens\":10,\"output_tokens\":2}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"partial-before-stall\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":2}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

const STEP_ONE_TOOL_SSE =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_s1\",\"role\":\"assistant\",\"model\":\"claude-sonnet-4-6\",\"usage\":{\"input_tokens\":10,\"output_tokens\":5}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"step-one-completed-marker\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":1,\"content_block\":{\"type\":\"tool_use\",\"id\":\"toolu_step1\",\"name\":\"Bash\",\"input\":{}}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":1,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"command\\\":\\\"echo step1-ok\\\"}\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":1}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"},\"usage\":{\"output_tokens\":5}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

const BACKGROUND_WAIT_SSE =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_bg2\",\"role\":\"assistant\",\"model\":\"claude-sonnet-4-6\",\"usage\":{\"input_tokens\":10,\"output_tokens\":5}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"waiting-for-background-job\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":5}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

const START_BG_AGENT_SSE =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_bg_agent\",\"role\":\"assistant\",\"model\":\"claude-sonnet-4-6\",\"usage\":{\"input_tokens\":10,\"output_tokens\":5}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"toolu_bg_agent\",\"name\":\"Task\",\"input\":{}}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"description\\\":\\\"slow child\\\",\\\"prompt\\\":\\\"wait on server\\\",\\\"subagent_type\\\":\\\"general-purpose\\\",\\\"run_in_background\\\":true}\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"},\"usage\":{\"output_tokens\":5}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

const OVERLOADED_BODY = "{\"type\":\"error\",\"error\":{\"type\":\"overloaded_error\",\"message\":\"fake overload\"}}";

const RunResult = struct {
    exit_code: i32,
    stdout: []const u8,
    stderr: []const u8,
    elapsed_ms: i64,
    state_dir: []const u8,
    work_dir: []const u8,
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

    fn runWithServer(self: *Case, server: *harness.MockServer, extra_args: []const []const u8) !RunResult {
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
        };
        for (base) |arg| try argv.append(a, (try a.dupeZ(u8, arg)).ptr);
        for (extra_args) |arg| try argv.append(a, (try a.dupeZ(u8, arg)).ptr);
        try argv.append(a, null);

        const started_ms = core.util_time.nowMs();
        const out = try core.tools_common.spawnCaptureWithStderrTimed(
            argv.items,
            a,
            null,
            20_000,
            null,
            core.tools_common.MAX_SPAWN_CAPTURE_BYTES,
            work,
        );
        const elapsed_ms = core.util_time.nowMs() - started_ms;
        return .{
            .exit_code = out.exit_code,
            .stdout = out.stdout,
            .stderr = out.stderr,
            .elapsed_ms = elapsed_ms,
            .state_dir = state,
            .work_dir = work,
        };
    }

    fn runWithServerAndSigint(self: *Case, server: *harness.MockServer, extra_args: []const []const u8) !RunResult {
        const a = self.arena_state.allocator();
        self.runs += 1;
        const state_name = try std.fmt.allocPrint(a, "state{d}", .{self.runs});
        const work_name = try std.fmt.allocPrint(a, "work{d}", .{self.runs});
        try self.tmp.dir.createDirPath(testing.io, state_name);
        try self.tmp.dir.createDirPath(testing.io, work_name);
        const state = try std.fs.path.join(a, &.{ self.root, state_name });
        const work = try std.fs.path.join(a, &.{ self.root, work_name });
        const stdout_path = try std.fs.path.join(a, &.{ self.root, try std.fmt.allocPrint(a, "stdout{d}", .{self.runs}) });
        const stderr_path = try std.fs.path.join(a, &.{ self.root, try std.fmt.allocPrint(a, "stderr{d}", .{self.runs}) });

        var argv: std.ArrayList([]const u8) = .empty;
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
        };
        try argv.appendSlice(a, &base);
        try argv.appendSlice(a, extra_args);

        const started_ms = core.util_time.nowMs();
        const exit_code = blk: {
            const stdout_file = try std.Io.Dir.cwd().createFile(testing.io, stdout_path, .{});
            defer stdout_file.close(testing.io);
            const stderr_file = try std.Io.Dir.cwd().createFile(testing.io, stderr_path, .{});
            defer stderr_file.close(testing.io);
            var child = try std.process.spawn(testing.io, .{
                .argv = argv.items,
                .cwd = .{ .path = work },
                .stdin = .ignore,
                .stdout = .{ .file = stdout_file },
                .stderr = .{ .file = stderr_file },
            });
            errdefer child.kill(testing.io);
            const pid = child.id.?;
            const req_deadline = core.util_time.nowMs() + 10_000;
            while (core.util_time.nowMs() < req_deadline) : (core.util_time.sleepMs(20)) {
                if (tryPollExit(pid)) |early| break :blk early;
                if (server.requestCount() > 0) break;
            }
            if (server.requestCount() == 0) {
                std.posix.kill(pid, .KILL) catch {};
                _ = waitExitWithin(pid, core.util_time.nowMs() + 5_000) catch {};
                return error.RequestNeverArrived;
            }
            core.util_time.sleepMs(100);
            try std.posix.kill(pid, .INT);
            break :blk try waitExitWithin(pid, core.util_time.nowMs() + 10_000);
        };
        const elapsed_ms = core.util_time.nowMs() - started_ms;
        return .{
            .exit_code = exit_code,
            .stdout = try std.Io.Dir.cwd().readFileAlloc(testing.io, stdout_path, a, .limited(1024 * 1024)),
            .stderr = try std.Io.Dir.cwd().readFileAlloc(testing.io, stderr_path, a, .limited(1024 * 1024)),
            .elapsed_ms = elapsed_ms,
            .state_dir = state,
            .work_dir = work,
        };
    }

    fn runRawArgs(self: *Case, args: []const []const u8) !RunResult {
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
        };
        for (base) |arg| try argv.append(a, (try a.dupeZ(u8, arg)).ptr);
        for (args) |arg| try argv.append(a, (try a.dupeZ(u8, arg)).ptr);
        try argv.append(a, null);

        const started_ms = core.util_time.nowMs();
        const out = try core.tools_common.spawnCaptureWithStderrTimed(
            argv.items,
            a,
            null,
            10_000,
            null,
            core.tools_common.MAX_SPAWN_CAPTURE_BYTES,
            work,
        );
        const elapsed_ms = core.util_time.nowMs() - started_ms;
        return .{
            .exit_code = out.exit_code,
            .stdout = out.stdout,
            .stderr = out.stderr,
            .elapsed_ms = elapsed_ms,
            .state_dir = state,
            .work_dir = work,
        };
    }
};

fn decodeWaitStatus(status: c_int) i32 {
    const raw: u32 = @bitCast(status);
    if (std.c.W.IFEXITED(raw)) return std.c.W.EXITSTATUS(raw);
    if (std.c.W.IFSIGNALED(raw)) return 128 + @as(i32, @intCast(@intFromEnum(std.c.W.TERMSIG(raw))));
    return -1;
}

fn tryPollExit(pid: std.posix.pid_t) ?i32 {
    var status: c_int = 0;
    const reaped = std.c.waitpid(pid, &status, std.c.W.NOHANG);
    if (reaped == pid) return decodeWaitStatus(status);
    return null;
}

fn waitExitWithin(pid: std.posix.pid_t, deadline_ms: i64) !i32 {
    while (true) : (core.util_time.sleepMs(10)) {
        if (tryPollExit(pid)) |code| return code;
        if (core.util_time.nowMs() >= deadline_ms) {
            std.posix.kill(pid, .KILL) catch {};
            return error.InterruptTooSlow;
        }
    }
}

fn hasExactLine(haystack: []const u8, expected: []const u8) bool {
    var it = std.mem.splitScalar(u8, haystack, '\n');
    while (it.next()) |line| {
        const clean = std.mem.trimEnd(u8, line, "\r");
        if (std.mem.eql(u8, clean, expected)) return true;
    }
    return false;
}

fn buildBashToolSse(a: std.mem.Allocator, tool_id: []const u8, command: []const u8, background: bool) ![]u8 {
    var input_json: std.Io.Writer.Allocating = .init(a);
    defer input_json.deinit();
    try input_json.writer.writeAll("{\"command\":");
    try std.json.Stringify.value(command, .{}, &input_json.writer);
    if (background) try input_json.writer.writeAll(",\"run_in_background\":true");
    try input_json.writer.writeByte('}');

    var partial_json_escaped: std.Io.Writer.Allocating = .init(a);
    defer partial_json_escaped.deinit();
    try std.json.Stringify.value(input_json.written(), .{}, &partial_json_escaped.writer);

    return std.fmt.allocPrint(
        a,
        "data: {{\"type\":\"message_start\",\"message\":{{\"id\":\"msg_b\",\"role\":\"assistant\",\"model\":\"claude-sonnet-4-6\",\"usage\":{{\"input_tokens\":10,\"output_tokens\":5}}}}}}\n\n" ++
            "data: {{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{{\"type\":\"tool_use\",\"id\":\"{s}\",\"name\":\"Bash\",\"input\":{{}}}}}}\n\n" ++
            "data: {{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{{\"type\":\"input_json_delta\",\"partial_json\":{s}}}}}\n\n" ++
            "data: {{\"type\":\"content_block_stop\",\"index\":0}}\n\n" ++
            "data: {{\"type\":\"message_delta\",\"delta\":{{\"stop_reason\":\"tool_use\"}},\"usage\":{{\"output_tokens\":5}}}}\n\n" ++
            "data: {{\"type\":\"message_stop\"}}\n\n",
        .{ tool_id, partial_json_escaped.written() },
    );
}

fn findTranscriptPath(a: std.mem.Allocator, state_dir: []const u8, session_id: []const u8) ![]u8 {
    const projects = try std.fs.path.join(a, &.{ state_dir, "projects" });
    var proj_dir = try std.Io.Dir.openDirAbsolute(testing.io, projects, .{ .iterate = true });
    defer proj_dir.close(testing.io);
    var it = proj_dir.iterate();
    while (try it.next(testing.io)) |entry| {
        if (entry.kind != .directory) continue;
        const candidate = try std.fs.path.join(a, &.{ projects, entry.name, session_id, "transcript.jsonl" });
        if (std.Io.Dir.cwd().access(testing.io, candidate, .{})) |_| {
            return candidate;
        } else |_| {}
    }
    return error.TranscriptNotFound;
}

fn assertPidDead(pid: std.c.pid_t) !void {
    try testing.expect(pid > 1);
    var attempts: usize = 0;
    while (attempts < 20) : (attempts += 1) {
        if (std.c.kill(pid, @enumFromInt(0)) != 0 and core.platform_fs.lastErrnoIs(.SRCH)) return;
        core.util_time.sleepMs(50);
    }
    _ = std.c.kill(pid, std.c.SIG.KILL);
    return error.ChildProcessStillAlive;
}

fn readPidsAndAssertAllDead(a: std.mem.Allocator, pid_path: []const u8, expected_count: usize) !void {
    const raw = try std.Io.Dir.cwd().readFileAlloc(testing.io, pid_path, a, .limited(256));
    var count: usize = 0;
    var it = std.mem.tokenizeAny(u8, raw, " \t\r\n");
    while (it.next()) |tok| {
        const pid = try std.fmt.parseInt(std.c.pid_t, tok, 10);
        try assertPidDead(pid);
        count += 1;
    }
    try testing.expectEqual(expected_count, count);
}

test "L2 print timeout: unresponsive server stops on time with stderr notice and exit 1" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var case: Case = undefined;
    try case.init();
    defer case.deinit();

    var server = try harness.MockServer.startCassetteSilent(&.{REPLY_SSE}, 0, 0);
    defer server.stop();

    const out = try case.runWithServer(server, &.{ "-p", "hello", "--timeout", "2" });
    errdefer std.debug.print("exit={d} elapsed_ms={d}\nstdout:\n{s}\nstderr:\n{s}\n", .{ out.exit_code, out.elapsed_ms, out.stdout, out.stderr });
    try testing.expectEqual(@as(i32, 1), out.exit_code);
    try testing.expect(out.elapsed_ms >= 1500 and out.elapsed_ms < 10_000);
    try testing.expect(hasExactLine(out.stderr, "timed out after 2 s"));
    try testing.expect(std.mem.indexOf(u8, out.stderr, "the run was interrupted") == null);
    try testing.expect(server.requestCount() >= 1);
}

test "L2 print timeout: retry backoff wait stops on time with stderr notice and exit 1" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var case: Case = undefined;
    try case.init();
    defer case.deinit();

    var server = try harness.MockServer.startRepeatingStatus(
        OVERLOADED_BODY,
        "HTTP/1.1 503 Service Unavailable",
        "Retry-After: 30\r\n",
    );
    defer server.stop();

    const out = try case.runWithServer(server, &.{ "--timeout", "2", "-p", "hello" });
    errdefer std.debug.print("exit={d} elapsed_ms={d} requests={d}\nstdout:\n{s}\nstderr:\n{s}\n", .{ out.exit_code, out.elapsed_ms, server.requestCount(), out.stdout, out.stderr });
    try testing.expectEqual(@as(i32, 1), out.exit_code);
    try testing.expect(out.elapsed_ms >= 1500 and out.elapsed_ms < 10_000);
    try testing.expectEqual(@as(usize, 1), server.requestCount());
    try testing.expect(hasExactLine(out.stderr, "timed out after 2 s"));
}

test "L2 print timeout: --json emits valid JSON document showing timeout and writes stderr line" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena_state.allocator();

    var server = try harness.MockServer.startCassetteSilent(&.{REPLY_SSE}, 0, 0);
    defer server.stop();

    const out = try case.runWithServer(server, &.{ "-p", "hello", "--timeout", "2", "--json" });
    errdefer std.debug.print("exit={d} elapsed_ms={d}\nstdout:\n{s}\nstderr:\n{s}\n", .{ out.exit_code, out.elapsed_ms, out.stdout, out.stderr });
    try testing.expectEqual(@as(i32, 1), out.exit_code);
    try testing.expect(out.elapsed_ms < 10_000);
    try testing.expect(hasExactLine(out.stderr, "timed out after 2 s"));

    const trimmed = std.mem.trim(u8, out.stdout, " \t\r\n");
    try testing.expect(trimmed.len > 0);
    var parsed = try std.json.parseFromSlice(std.json.Value, a, trimmed, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try testing.expectEqualStrings("result", obj.get("type").?.string);
    try testing.expectEqualStrings("timeout", obj.get("stop_reason").?.string);
    try testing.expectEqual(@as(i64, 2), obj.get("timeout_seconds").?.integer);
    try testing.expectEqualStrings("timed out after 2 s", obj.get("error").?.string);
}

test "L2 print timeout: --stream-json emits valid NDJSON lines showing timeout and writes stderr line" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena_state.allocator();

    const prefix_end = std.mem.indexOf(u8, PARTIAL_STALL_SSE, "\"content_block_stop\"") orelse return error.InvalidFixture;

    for ([_]bool{ false, true }) |with_json| {
        var server = try harness.MockServer.startCassetteSilent(&.{PARTIAL_STALL_SSE}, 0, prefix_end);
        defer server.stop();

        var extra: std.ArrayList([]const u8) = .empty;
        if (with_json) {
            try extra.appendSlice(a, &.{ "-p", "hello", "--timeout=2", "--stream-json", "--json" });
        } else {
            try extra.appendSlice(a, &.{ "--timeout=2", "-p", "hello", "--stream-json" });
        }

        const out = try case.runWithServer(server, extra.items);
        errdefer std.debug.print("with_json={any} exit={d} elapsed_ms={d}\nstdout:\n{s}\nstderr:\n{s}\n", .{ with_json, out.exit_code, out.elapsed_ms, out.stdout, out.stderr });
        try testing.expectEqual(@as(i32, 1), out.exit_code);
        try testing.expect(out.elapsed_ms < 10_000);
        try testing.expect(hasExactLine(out.stderr, "timed out after 2 s"));

        var saw_run_end = false;
        var saw_result = false;
        var lines = std.mem.splitScalar(u8, std.mem.trim(u8, out.stdout, "\r\n"), '\n');
        while (lines.next()) |line| {
            if (line.len == 0) continue;
            var parsed = try std.json.parseFromSlice(std.json.Value, a, line, .{});
            defer parsed.deinit();
            const obj = parsed.value.object;
            const kind = obj.get("type").?.string;
            if (std.mem.eql(u8, kind, "run_end")) {
                saw_run_end = true;
                try testing.expectEqualStrings("timeout", obj.get("stop_reason").?.string);
            } else if (std.mem.eql(u8, kind, "result")) {
                saw_result = true;
                try testing.expectEqualStrings("timeout", obj.get("stop_reason").?.string);
                try testing.expectEqual(@as(i64, 2), obj.get("timeout_seconds").?.integer);
                try testing.expectEqualStrings("timed out after 2 s", obj.get("error").?.string);
            }
        }
        try testing.expect(saw_run_end);
        try testing.expect(saw_result);
    }
}

test "L2 print timeout: running sleep tool stops on time, kills grandchild process, and preserves completed session history" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena_state.allocator();

    const pid_path = try std.fs.path.join(a, &.{ case.root, "sleep-fg.pids" });
    const sleep_cmd = try std.fmt.allocPrint(a, "sleep 30 & child=$!; printf '%s\\n%s\\n' \"$$\" \"$child\" > '{s}'; wait \"$child\"", .{pid_path});
    const step_two_sse = try buildBashToolSse(a, "toolu_sleep_fg", sleep_cmd, false);

    var server = try harness.MockServer.startCassette(&.{ STEP_ONE_TOOL_SSE, step_two_sse, REPLY_SSE }, 0);
    defer server.stop();

    const sid = "0123456789abcdef01234567";
    const out = try case.runWithServer(server, &.{
        "-p",
        "run two steps",
        "--timeout",
        "3",
        "--permission",
        "bypassPermissions",
        "--session",
        sid,
    });
    errdefer std.debug.print("exit={d} elapsed_ms={d}\nstdout:\n{s}\nstderr:\n{s}\n", .{ out.exit_code, out.elapsed_ms, out.stdout, out.stderr });
    try testing.expectEqual(@as(i32, 1), out.exit_code);
    try testing.expect(out.elapsed_ms >= 2500 and out.elapsed_ms < 12_000);
    try testing.expect(hasExactLine(out.stderr, "timed out after 3 s"));

    try readPidsAndAssertAllDead(a, pid_path, 2);

    const transcript_path = try findTranscriptPath(a, out.state_dir, sid);
    const transcript_bytes = try std.Io.Dir.cwd().readFileAlloc(testing.io, transcript_path, a, .limited(256 * 1024));
    try testing.expect(std.mem.indexOf(u8, transcript_bytes, "run two steps") != null);
    try testing.expect(std.mem.indexOf(u8, transcript_bytes, "step-one-completed-marker") != null);
    try testing.expect(std.mem.indexOf(u8, transcript_bytes, "step1-ok") != null);
}

test "L2 print timeout: background task wait stops on time and kills background child" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena_state.allocator();

    const pid_path = try std.fs.path.join(a, &.{ case.root, "sleep-bg.pids" });
    const bg_cmd = try std.fmt.allocPrint(a, "sleep 30 & child=$!; printf '%s\\n%s\\n' \"$$\" \"$child\" > '{s}'; wait \"$child\"", .{pid_path});
    const bg_tool_sse = try buildBashToolSse(a, "toolu_sleep_bg", bg_cmd, true);

    var server = try harness.MockServer.startCassette(&.{ bg_tool_sse, BACKGROUND_WAIT_SSE }, 0);
    defer server.stop();

    const out = try case.runWithServer(server, &.{
        "--timeout",
        "3",
        "-p",
        "start background job",
        "--permission",
        "bypassPermissions",
    });
    errdefer std.debug.print("exit={d} elapsed_ms={d}\nstdout:\n{s}\nstderr:\n{s}\n", .{ out.exit_code, out.elapsed_ms, out.stdout, out.stderr });
    try testing.expectEqual(@as(i32, 1), out.exit_code);
    try testing.expect(out.elapsed_ms >= 2500 and out.elapsed_ms < 12_000);
    try testing.expect(hasExactLine(out.stderr, "timed out after 3 s"));

    try readPidsAndAssertAllDead(a, pid_path, 2);
}

test "L2 print timeout: prompt completing before timeout exits 0 immediately without waiting" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var case: Case = undefined;
    try case.init();
    defer case.deinit();

    var server = try harness.MockServer.startCassette(&.{REPLY_SSE}, 0);
    defer server.stop();

    const out = try case.runWithServer(server, &.{ "-p", "hello", "--timeout", "30" });
    errdefer std.debug.print("exit={d} elapsed_ms={d}\nstdout:\n{s}\nstderr:\n{s}\n", .{ out.exit_code, out.elapsed_ms, out.stdout, out.stderr });
    try testing.expectEqual(@as(i32, 0), out.exit_code);
    try testing.expect(out.elapsed_ms < 10_000);
    try testing.expect(std.mem.indexOf(u8, out.stdout, "fast-reply-marker") != null);
    try testing.expect(std.mem.indexOf(u8, out.stderr, "timed out after") == null);
}

test "L2 print timeout: real SIGINT while --timeout is active keeps Ctrl+C behavior without timeout notice" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena_state.allocator();

    {
        var server = try harness.MockServer.startCassetteSilent(&.{REPLY_SSE}, 0, 0);
        defer server.stop();
        const out = try case.runWithServerAndSigint(server, &.{ "-p", "hello", "--timeout", "60" });
        errdefer std.debug.print("plain sigint exit={d} elapsed_ms={d}\nstdout:\n{s}\nstderr:\n{s}\n", .{ out.exit_code, out.elapsed_ms, out.stdout, out.stderr });
        try testing.expectEqual(@as(i32, 1), out.exit_code);
        try testing.expect(out.elapsed_ms < 10_000);
        try testing.expect(std.mem.indexOf(u8, out.stderr, "error: stopped (aborted): the run was interrupted") != null);
        try testing.expect(std.mem.indexOf(u8, out.stderr, "timed out after") == null);
    }

    {
        var server = try harness.MockServer.startCassetteSilent(&.{REPLY_SSE}, 0, 0);
        defer server.stop();
        const out = try case.runWithServerAndSigint(server, &.{ "--timeout", "60", "-p", "hello", "--json" });
        errdefer std.debug.print("json sigint exit={d} elapsed_ms={d}\nstdout:\n{s}\nstderr:\n{s}\n", .{ out.exit_code, out.elapsed_ms, out.stdout, out.stderr });
        try testing.expectEqual(@as(i32, 1), out.exit_code);
        try testing.expect(out.elapsed_ms < 10_000);
        try testing.expect(std.mem.indexOf(u8, out.stderr, "timed out after") == null);
        const trimmed = std.mem.trim(u8, out.stdout, " \t\r\n");
        var parsed = try std.json.parseFromSlice(std.json.Value, a, trimmed, .{});
        defer parsed.deinit();
        const obj = parsed.value.object;
        try testing.expectEqualStrings("aborted", obj.get("stop_reason").?.string);
        try testing.expect(obj.get("timeout_seconds") == null);
        try testing.expect(obj.get("error") == null);
    }
}

test "L2 print timeout: argument validation, ordering, dash-prefixed prompts, and mode rejection" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const valid_orders = [_]struct { argv: []const [*:0]const u8, prompt: []const u8, timeout: ?u64 }{
        .{ .argv = &.{ "metacodes", "-p", "hi", "--timeout", "60" }, .prompt = "hi", .timeout = 60 },
        .{ .argv = &.{ "metacodes", "--timeout", "60", "-p", "hi" }, .prompt = "hi", .timeout = 60 },
        .{ .argv = &.{ "metacodes", "-p", "hi", "--timeout=60" }, .prompt = "hi", .timeout = 60 },
        .{ .argv = &.{ "metacodes", "--timeout=60", "-p", "hi" }, .prompt = "hi", .timeout = 60 },
        .{ .argv = &.{ "metacodes", "--print", "hi", "--timeout", "60" }, .prompt = "hi", .timeout = 60 },
        .{ .argv = &.{ "metacodes", "--timeout", "60", "--print", "hi" }, .prompt = "hi", .timeout = 60 },
        .{ .argv = &.{ "metacodes", "--json", "--timeout", "60", "-p", "hi" }, .prompt = "hi", .timeout = 60 },
        .{ .argv = &.{ "metacodes", "-p", "- list 3 items", "--timeout", "60" }, .prompt = "- list 3 items", .timeout = 60 },
        .{ .argv = &.{ "metacodes", "--timeout", "60", "-p", "- list 3 items" }, .prompt = "- list 3 items", .timeout = 60 },
        .{ .argv = &.{ "metacodes", "-p", "- list 3 items" }, .prompt = "- list 3 items", .timeout = null },
        .{ .argv = &.{ "metacodes", "-p", "-1" }, .prompt = "-1", .timeout = null },
        .{ .argv = &.{ "metacodes", "-p", "-" }, .prompt = "-", .timeout = null },
        .{ .argv = &.{ "metacodes", "-p", "---" }, .prompt = "---", .timeout = null },
        .{ .argv = &.{ "metacodes", "-p", "--no-ff" }, .prompt = "--no-ff", .timeout = null },
        .{ .argv = &.{ "metacodes", "-p", "--version" }, .prompt = "--version", .timeout = null },
        .{ .argv = &.{ "metacodes", "-p", "-h" }, .prompt = "-h", .timeout = null },
        .{ .argv = &.{ "metacodes", "-p", "--help" }, .prompt = "--help", .timeout = null },
    };
    for (valid_orders) |c| {
        const cfg = cli_args.parse(c.argv, a);
        errdefer std.debug.print("unexpected parse_error: {s}\n", .{cfg.parse_error orelse "(none)"});
        try testing.expect(cfg.parse_error == null);
        try testing.expect(!cfg.show_version);
        try testing.expectEqualStrings(c.prompt, cfg.prompt orelse "");
        try testing.expectEqual(c.timeout, cfg.timeout_seconds);
    }

    const invalid_cases = [_]struct { argv: []const [*:0]const u8, needle: []const u8 }{
        .{ .argv = &.{ "metacodes", "-p", "hi", "--timeout" }, .needle = "missing value for --timeout" },
        .{ .argv = &.{ "metacodes", "--timeout" }, .needle = "missing value for --timeout" },
        .{ .argv = &.{ "metacodes", "-p", "hi", "--timeout", "0" }, .needle = "--timeout" },
        .{ .argv = &.{ "metacodes", "-p", "hi", "--timeout", "000" }, .needle = "--timeout" },
        .{ .argv = &.{ "metacodes", "-p", "hi", "--timeout", "-1" }, .needle = "--timeout" },
        .{ .argv = &.{ "metacodes", "-p", "hi", "--timeout", "-60" }, .needle = "--timeout" },
        .{ .argv = &.{ "metacodes", "-p", "hi", "--timeout", "1.5" }, .needle = "--timeout" },
        .{ .argv = &.{ "metacodes", "-p", "hi", "--timeout", "0.5" }, .needle = "--timeout" },
        .{ .argv = &.{ "metacodes", "-p", "hi", "--timeout", "abc" }, .needle = "--timeout" },
        .{ .argv = &.{ "metacodes", "-p", "hi", "--timeout", "" }, .needle = "--timeout" },
        .{ .argv = &.{ "metacodes", "-p", "hi", "--timeout", "10s" }, .needle = "--timeout" },
        .{ .argv = &.{ "metacodes", "-p", "hi", "--timeout=" }, .needle = "--timeout" },
        .{ .argv = &.{ "metacodes", "-p", "hi", "--timeout", "99999999999999999999999999999" }, .needle = "--timeout" },
        .{ .argv = &.{ "metacodes", "-p", "hi", "--timeout", "18446744073709551615" }, .needle = "--timeout" },
        .{ .argv = &.{ "metacodes", "-p", "hi", "--timeout", "18446744074" }, .needle = "--timeout" },
        .{ .argv = &.{ "metacodes", "-p", "hi", "--timeout", "9223372037" }, .needle = "--timeout" },
        .{ .argv = &.{ "metacodes", "-p", "hi", "--timeout", "31536001" }, .needle = "--timeout" },
        .{ .argv = &.{ "metacodes", "--timeout", "10" }, .needle = "requires -p/--print" },
        .{ .argv = &.{ "metacodes", "--model", "m", "--timeout", "10" }, .needle = "requires -p/--print" },
        .{ .argv = &.{ "metacodes", "serve", "--timeout", "10" }, .needle = "requires -p/--print" },
        .{ .argv = &.{ "metacodes", "serve", "8080", "--timeout", "10" }, .needle = "requires -p/--print" },
    };
    for (invalid_cases) |c| {
        const cfg = cli_args.parse(c.argv, a);
        const err = cfg.parse_error orelse return error.ExpectedParseError;
        errdefer std.debug.print("got parse_error='{s}', wanted '{s}'\n", .{ err, c.needle });
        try testing.expect(std.mem.indexOf(u8, err, "unknown flag") == null);
        try testing.expect(std.mem.indexOf(u8, err, c.needle) != null);
    }

    const unknown_cases = [_]struct { argv: []const [*:0]const u8, needle: []const u8 }{
        .{ .argv = &.{ "metacodes", "-p", "--timeout", "60", "hi" }, .needle = "unexpected positional argument '60'" },
        .{ .argv = &.{ "metacodes", "-p", "--unknown-flag", "hello" }, .needle = "unexpected positional argument 'hello'" },
        .{ .argv = &.{ "metacodes", "--", "--timeout" }, .needle = "unknown flag '--'" },
    };
    for (unknown_cases) |c| {
        const cfg = cli_args.parse(c.argv, a);
        const err = cfg.parse_error orelse return error.ExpectedParseError;
        errdefer std.debug.print("got parse_error='{s}', wanted '{s}'\n", .{ err, c.needle });
        try testing.expect(std.mem.indexOf(u8, err, c.needle) != null);
    }

    if (builtin.os.tag == .windows) return;
    var case: Case = undefined;
    try case.init();
    defer case.deinit();

    const proc_cases = [_]struct { args: []const []const u8, needle: []const u8 }{
        .{ .args = &.{ "--timeout", "10" }, .needle = "requires -p/--print" },
        .{ .args = &.{ "serve", "--timeout", "10" }, .needle = "requires -p/--print" },
        .{ .args = &.{ "-p", "hi", "--timeout", "0" }, .needle = "--timeout" },
        .{ .args = &.{ "-p", "hi", "--timeout", "-1" }, .needle = "--timeout" },
        .{ .args = &.{ "-p", "hi", "--timeout", "1.5" }, .needle = "--timeout" },
        .{ .args = &.{ "-p", "hi", "--timeout", "abc" }, .needle = "--timeout" },
        .{ .args = &.{ "-p", "hi", "--timeout" }, .needle = "missing value for --timeout" },
        .{ .args = &.{ "-p", "hi", "--timeout", "99999999999999999999999999999" }, .needle = "--timeout" },
        .{ .args = &.{ "-p", "--timeout", "60", "hi" }, .needle = "unexpected positional argument '60'" },
    };
    for (proc_cases) |c| {
        const out = try case.runRawArgs(c.args);
        errdefer std.debug.print("exit={d}\nstderr:\n{s}\n", .{ out.exit_code, out.stderr });
        try testing.expectEqual(@as(i32, 2), out.exit_code);
        try testing.expect(std.mem.indexOf(u8, out.stderr, "unknown flag") == null);
        try testing.expect(std.mem.indexOf(u8, out.stderr, c.needle) != null);
    }
}

const ScopedEnv = struct {
    allocator: std.mem.Allocator,
    name: []const u8,
    previous: ?[:0]u8,

    fn set(allocator: std.mem.Allocator, name: []const u8, value: ?[]const u8) !ScopedEnv {
        const previous = try ppaths.envUtf8(allocator, name);
        try ppaths.setEnvUtf8(name, value);
        return .{ .allocator = allocator, .name = name, .previous = previous };
    }

    fn restore(self: *ScopedEnv) void {
        ppaths.setEnvUtf8(self.name, self.previous) catch {};
        if (self.previous) |prev| self.allocator.free(prev);
        self.* = undefined;
    }
};

test "L2 print timeout: background sub-agent is aborted when timeout fires before app deinit" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = try a.dupe(u8, root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)]);
    const state = try std.fs.path.join(a, &.{ root, "state" });
    try tmp.dir.createDirPath(testing.io, "state");

    var env_home = try ScopedEnv.set(testing.allocator, "HOME", root);
    defer env_home.restore();
    var env_kg = try ScopedEnv.set(testing.allocator, "METACODES_KG_AUTOSTART", "0");
    defer env_kg.restore();
    var env_jev = try ScopedEnv.set(testing.allocator, "METACODES_JEV_URL", "off");
    defer env_jev.restore();
    var env_probe = try ScopedEnv.set(testing.allocator, "METACODES_NO_PROBE", "1");
    defer env_probe.restore();
    var env_upd = try ScopedEnv.set(testing.allocator, "METACODES_NO_UPDATE_CHECK", "1");
    defer env_upd.restore();

    var io_runtime = psignal.threadedIo(testing.allocator, .{});
    defer io_runtime.deinit();

    var server = try harness.MockServer.startCassetteSilentFrom(&.{START_BG_AGENT_SSE}, 1);
    defer server.stop();
    const url_z = try a.dupeZ(u8, try server.urlOwned(a));

    var cfg = cli_args.parse(&.{
        "metacodes",
        "--timeout",
        "2",
        "-p",
        "start background sub-agent",
        "--base-url",
        url_z.ptr,
        "--permission",
        "bypassPermissions",
        "--model",
        "claude-sonnet-4-6",
        "--no-lsp",
    }, a);
    try testing.expect(cfg.parse_error == null);
    cfg.state_root = state;
    cfg.sessions_dir = state;

    var app = try runner_app.App.init(testing.allocator, io_runtime.io(), cfg, "sk-ant-test-local");
    defer app.deinit();

    const started_ms = core.util_time.nowMs();
    const exit_code = try runner_headless.run(app, testing.allocator, "start background sub-agent", null, false, null);
    const elapsed_ms = core.util_time.nowMs() - started_ms;
    errdefer std.debug.print("bg subagent timeout: exit={d} elapsed_ms={d} requests={d} reason={s}\n", .{ exit_code, elapsed_ms, server.requestCount(), @tagName(app.abort.reason()) });

    try testing.expectEqual(@as(u8, 1), exit_code);
    try testing.expect(elapsed_ms >= 1500 and elapsed_ms < 10_000);
    try testing.expectEqual(core.util_abort.Reason.timeout, app.abort.reason());
    try testing.expect(server.requestCount() >= 2);

    const jobs = &(app.agent_jobs orelse return error.NoAgentJobs);
    const snaps = try jobs.snapshotJobsForSession(testing.allocator, app.session_id);
    defer @TypeOf(jobs.*).freeSnapshots(testing.allocator, snaps);

    var bg_count: usize = 0;
    for (snaps) |snap| {
        if (snap.foreground) continue;
        bg_count += 1;
        const entry = jobs.getBackgroundForSession(snap.id, app.session_id) orelse return error.BackgroundJobMissing;
        try testing.expect(entry.abort.isAborted());
    }
    try testing.expect(bg_count >= 1);

    const settle_deadline = core.util_time.nowMs() + 5_000;
    while (jobs.runningCountForSession(app.session_id) > 0) : (core.util_time.sleepMs(20)) {
        if (core.util_time.nowMs() >= settle_deadline) return error.BackgroundSubAgentStillRunning;
    }
    try testing.expectEqual(@as(usize, 0), jobs.runningCountForSession(app.session_id));
}
