const std = @import("std");
const builtin = @import("builtin");
const harness = @import("harness");
const core = @import("test_core");
const runner = @import("metacodes-runner");
const pfs = @import("platform").fs;
const ppaths = @import("platform").paths;
const psync = @import("platform").sync;
const psignal = @import("platform").signal;
const state_root = @import("metacodes-base").util.state_root;

const testing = std.testing;

const REPLY_SSE_PREFIX =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_1\",\"role\":\"assistant\",\"model\":\"claude-sonnet-4-6\",\"usage\":{\"input_tokens\":10,\"output_tokens\":2}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n";

const REPLY_SSE_TAIL =
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"retry-line-reply-marker\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":2}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

const REPLY_SSE = REPLY_SSE_PREFIX ++ REPLY_SSE_TAIL;

const ASK_SSE =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_a\",\"role\":\"assistant\",\"model\":\"claude-sonnet-4-6\",\"usage\":{\"input_tokens\":7,\"output_tokens\":0}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"tu_ask\",\"name\":\"AskUserQuestion\",\"input\":{}}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"questions\\\":[{\\\"question\\\":\\\"Favorite color?\\\",\\\"header\\\":\\\"Color\\\",\\\"options\\\":[{\\\"label\\\":\\\"Red\\\",\\\"description\\\":\\\"r\\\"},{\\\"label\\\":\\\"Blue\\\",\\\"description\\\":\\\"b\\\"}],\\\"multiSelect\\\":false}]}\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"},\"usage\":{\"output_tokens\":3}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

const DONE_SSE_PREFIX =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_b\",\"role\":\"assistant\",\"model\":\"claude-sonnet-4-6\",\"usage\":{\"input_tokens\":9,\"output_tokens\":0}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n";

const DONE_SSE_TAIL =
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"resumed-reply-marker\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":2}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

const DONE_SSE = DONE_SSE_PREFIX ++ DONE_SSE_TAIL;

const WAIT_HEAD_PREFIX = "Still waiting for a response \xc2\xb7 ";
const WAIT_BODY_PREFIX = "No new content for ";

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

    fn runWithArgs(self: *Case, server: *harness.MockServer, extra_args: []const []const u8) !Run {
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
        for (extra_args) |arg| try argv.append(a, (try a.dupeZ(u8, arg)).ptr);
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

    fn run(self: *Case, server: *harness.MockServer, json: bool) !Run {
        const extra: []const []const u8 = if (json) &.{"--json"} else &.{};
        return self.runWithArgs(server, extra);
    }

    fn runWithProxyEnv(
        self: *Case,
        base_url: []const u8,
        extra_env: []const []const u8,
        extra_args: []const []const u8,
    ) !Run {
        const a = self.arena_state.allocator();
        self.runs += 1;
        const state_name = try std.fmt.allocPrint(a, "pstate{d}", .{self.runs});
        const work_name = try std.fmt.allocPrint(a, "pwork{d}", .{self.runs});
        try self.tmp.dir.createDirPath(testing.io, state_name);
        try self.tmp.dir.createDirPath(testing.io, work_name);
        const state = try std.fs.path.join(a, &.{ self.root, state_name });
        const work = try std.fs.path.join(a, &.{ self.root, work_name });
        var argv: std.ArrayList(?[*:0]const u8) = .empty;
        const env_head = [_][]const u8{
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
        };
        for (env_head) |arg| try argv.append(a, (try a.dupeZ(u8, arg)).ptr);
        for (extra_env) |arg| try argv.append(a, (try a.dupeZ(u8, arg)).ptr);
        try argv.append(a, (try a.dupeZ(u8, self.cli)).ptr);
        if (extra_args.len == 1 and std.mem.eql(u8, extra_args[0], "--help")) {
            try argv.append(a, (try a.dupeZ(u8, "--help")).ptr);
        } else {
            const cli_base = [_][]const u8{
                "--state-dir",
                state,
                "--sessions-dir",
                state,
                "--base-url",
                base_url,
                "--api-key",
                "sk-ant-test-local",
                "--model",
                "claude-sonnet-4-6",
                "--no-lsp",
                "-p",
                "hi",
            };
            for (cli_base) |arg| try argv.append(a, (try a.dupeZ(u8, arg)).ptr);
            for (extra_args) |arg| try argv.append(a, (try a.dupeZ(u8, arg)).ptr);
        }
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

test "L2 metacodes -p --stream-json emits retry_notice and retry_attempt events on retries" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena_state.allocator();

    var unavailable = try harness.MockServer.startHttpCassette(
        &.{ OVERLOADED_BODY, REPLY_SSE },
        &.{ UNAVAILABLE, OK },
    );
    defer unavailable.stop();
    const out = try case.runWithArgs(unavailable, &.{ "--json", "--stream-json" });
    errdefer std.debug.print("stream-json exit {d}\nstdout:\n{s}\nstderr:\n{s}\n", .{ out.exit_code, out.stdout, out.stderr });
    try testing.expectEqual(@as(i32, 0), out.exit_code);
    try testing.expectEqual(@as(usize, 2), unavailable.requestCount());

    var saw_retry_notice = false;
    var saw_retry_attempt = false;
    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, out.stdout, "\n"), '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        const parsed = try std.json.parseFromSlice(std.json.Value, a, line, .{});
        defer parsed.deinit();
        const obj = parsed.value.object;
        const kind = obj.get("type") orelse continue;
        if (std.mem.eql(u8, kind.string, "retry_notice")) {
            saw_retry_notice = true;
            const delay_pos = std.mem.indexOf(u8, line, "\"delay_ms\":") orelse return error.MissingField;
            const next_pos = std.mem.indexOf(u8, line, "\"next_attempt\":") orelse return error.MissingField;
            try testing.expect(std.mem.startsWith(u8, line, "{\"type\":\"retry_notice\",\"attempt\":1,\"max\":"));
            try testing.expect(delay_pos < next_pos);
            try testing.expectEqual(@as(i64, 1), (obj.get("attempt") orelse return error.MissingField).integer);
            try testing.expectEqual(@as(i64, 2), (obj.get("next_attempt") orelse return error.MissingField).integer);
            try testing.expectEqualStrings("overloaded", (obj.get("reason") orelse return error.MissingField).string);
        } else if (std.mem.eql(u8, kind.string, "retry_attempt")) {
            saw_retry_attempt = true;
            try testing.expectEqual(@as(i64, 2), (obj.get("attempt") orelse return error.MissingField).integer);
            try testing.expectEqualStrings("overloaded", (obj.get("reason") orelse return error.MissingField).string);
        }
    }
    try testing.expect(saw_retry_notice);
    try testing.expect(saw_retry_attempt);
}

const EnvGuard = struct {
    name: [*:0]const u8,
    previous: ?[:0]u8,

    fn set(name: [*:0]const u8, value: ?[*:0]const u8) !EnvGuard {
        const previous = if (std.c.getenv(name)) |raw| try testing.allocator.dupeZ(u8, std.mem.span(raw)) else null;
        if (value) |v| ppaths.setEnv(name, v) else ppaths.unsetEnv(name);
        return .{ .name = name, .previous = previous };
    }

    fn restore(self: *EnvGuard) void {
        if (self.previous) |previous| {
            ppaths.setEnv(self.name, previous.ptr);
            testing.allocator.free(previous);
        } else {
            ppaths.unsetEnv(self.name);
        }
    }
};

const INPROC_SCRUBBED = [_][*:0]const u8{
    "CODEX_HOME",
    "METACODES_BASE_URL",
    "METACODES_CONFIG_FILE",
    "METACODES_AUTH_FILE",
    "METACODES_PROVIDER",
    "METACODES_MODEL",
    "ANTHROPIC_BASE_URL",
    "ANTHROPIC_API_KEY",
    "METASK_GATEWAY_URL",
    "METACODES_KG_TRANSPORT",
    "METACODES_KG_BIN",
    "METACODES_KG_STORE",
    "CLAUDE_CODE_DISABLE_CLAUDE_MDS",
};

const InProcEnv = struct {
    arena_state: std.heap.ArenaAllocator,
    tmp: testing.TmpDir,
    root: []const u8,
    guards: [INPROC_SCRUBBED.len + 6]EnvGuard,

    fn init(self: *InProcEnv) !void {
        state_root.resetForTest();
        self.arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        errdefer self.arena_state.deinit();
        const a = self.arena_state.allocator();
        self.tmp = testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        var root_buf: [std.fs.max_path_bytes]u8 = undefined;
        self.root = try a.dupe(u8, root_buf[0..try self.tmp.dir.realPath(testing.io, &root_buf)]);
        const home_z = try a.dupeZ(u8, self.root);
        var set_count: usize = 0;
        errdefer {
            state_root.resetForTest();
            var i = set_count;
            while (i > 0) {
                i -= 1;
                self.guards[i].restore();
            }
        }
        const fixed = [_]struct { name: [*:0]const u8, value: [*:0]const u8 }{
            .{ .name = "HOME", .value = home_z.ptr },
            .{ .name = "METACODES_KG_AUTOSTART", .value = "0" },
            .{ .name = "METACODES_JEV_URL", .value = "off" },
            .{ .name = "METACODES_NO_PROBE", .value = "1" },
            .{ .name = "METACODES_NO_UPDATE_CHECK", .value = "1" },
            .{ .name = "TTY_SKIP_MODEL", .value = "1" },
        };
        for (fixed) |entry| {
            self.guards[set_count] = try EnvGuard.set(entry.name, entry.value);
            set_count += 1;
        }
        for (INPROC_SCRUBBED) |name| {
            self.guards[set_count] = try EnvGuard.set(name, null);
            set_count += 1;
        }
    }

    fn deinit(self: *InProcEnv) void {
        state_root.resetForTest();
        var i = self.guards.len;
        while (i > 0) {
            i -= 1;
            self.guards[i].restore();
        }
        self.tmp.cleanup();
        self.arena_state.deinit();
    }

    fn makeStateDir(self: *InProcEnv, name: []const u8) ![:0]const u8 {
        const a = self.arena_state.allocator();
        try self.tmp.dir.createDirPath(testing.io, name);
        const full = try std.fs.path.join(a, &.{ self.root, name });
        return a.dupeZ(u8, full);
    }
};

const StdioCapture = struct {
    out_path: []const u8,
    err_path: []const u8,
    out_fd: pfs.Fd,
    err_fd: pfs.Fd,
    saved_stdout: c_int,
    saved_stderr: c_int,
    restored: bool = false,

    fn begin(a: std.mem.Allocator, root: []const u8, tag: []const u8) !StdioCapture {
        if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
        const out_path = try std.fmt.allocPrint(a, "{s}/stdout-{s}.log", .{ root, tag });
        const err_path = try std.fmt.allocPrint(a, "{s}/stderr-{s}.log", .{ root, tag });
        const out_fd = pfs.openZ(out_path, .{ .ACCMODE = .RDWR, .CREAT = true, .TRUNC = true }, 0o600) catch return error.OpenFailed;
        errdefer _ = pfs.close(out_fd);
        const err_fd = pfs.openZ(err_path, .{ .ACCMODE = .RDWR, .CREAT = true, .TRUNC = true }, 0o600) catch return error.OpenFailed;
        errdefer _ = pfs.close(err_fd);
        const saved_stdout = std.c.dup(1);
        if (saved_stdout < 0) return error.DupFailed;
        errdefer _ = pfs.close(saved_stdout);
        const saved_stderr = std.c.dup(2);
        if (saved_stderr < 0) return error.DupFailed;
        errdefer _ = pfs.close(saved_stderr);
        if (std.c.dup2(out_fd, 1) < 0) return error.Dup2Failed;
        if (std.c.dup2(err_fd, 2) < 0) {
            _ = std.c.dup2(saved_stdout, 1);
            return error.Dup2Failed;
        }
        return .{
            .out_path = out_path,
            .err_path = err_path,
            .out_fd = out_fd,
            .err_fd = err_fd,
            .saved_stdout = saved_stdout,
            .saved_stderr = saved_stderr,
        };
    }

    fn restore(self: *StdioCapture) void {
        if (comptime builtin.os.tag == .windows) return;
        if (self.restored) return;
        self.restored = true;
        _ = std.c.dup2(self.saved_stdout, 1);
        _ = std.c.dup2(self.saved_stderr, 2);
        _ = pfs.close(self.saved_stdout);
        _ = pfs.close(self.saved_stderr);
        _ = pfs.close(self.out_fd);
        _ = pfs.close(self.err_fd);
    }

    fn readAll(self: *StdioCapture, a: std.mem.Allocator) !struct { stdout: []const u8, stderr: []const u8 } {
        self.restore();
        return .{
            .stdout = try std.Io.Dir.cwd().readFileAlloc(testing.io, self.out_path, a, .limited(256 * 1024)),
            .stderr = try std.Io.Dir.cwd().readFileAlloc(testing.io, self.err_path, a, .limited(256 * 1024)),
        };
    }
};

fn noHelp() void {}

fn countOccurrences(haystack: []const u8, needle: []const u8) usize {
    if (needle.len == 0) return 0;
    var count: usize = 0;
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, haystack, pos, needle)) |idx| {
        count += 1;
        pos = idx + needle.len;
    }
    return count;
}

fn readFileCount(path: []const u8, needle: []const u8) usize {
    const fd = pfs.openZ(path, .{ .ACCMODE = .RDONLY }, 0) catch return 0;
    defer _ = pfs.close(fd);
    var buf: [16 * 1024]u8 = undefined;
    var total: usize = 0;
    while (total < buf.len) {
        const n = pfs.read(fd, buf[total..]);
        if (n <= 0) break;
        total += @intCast(n);
    }
    return countOccurrences(buf[0..total], needle);
}

const HeadGateWaiter = struct {
    server: *harness.MockServer,
    watch_path: []const u8,
    needle: []const u8,
    min_count: usize,
    stop: std.atomic.Value(bool) = .init(false),

    fn run(ctx: *HeadGateWaiter) void {
        defer ctx.server.releaseGatedResponse();
        var gate_tries: usize = 0;
        while (!ctx.server.response_gate_entered.load(.acquire)) : (gate_tries += 1) {
            if (ctx.stop.load(.acquire) or gate_tries >= 12_000) return;
            psync.sleepMs(5);
        }
        var tries: usize = 0;
        while (tries < 200) : (tries += 1) {
            if (ctx.stop.load(.acquire)) return;
            if (readFileCount(ctx.watch_path, ctx.needle) >= ctx.min_count) return;
            psync.sleepMs(25);
        }
    }

    fn finish(ctx: *HeadGateWaiter, thread: std.Thread) void {
        ctx.stop.store(true, .release);
        ctx.server.releaseGatedResponse();
        thread.join();
    }
};

fn initHeadlessApp(
    arena: std.mem.Allocator,
    app_alloc: std.mem.Allocator,
    io: std.Io,
    state_z: [:0]const u8,
    server: *harness.MockServer,
    extra_args: []const [*:0]const u8,
) !*runner.app_root.App {
    const url = try server.urlOwned(arena);
    const url_z = try arena.dupeZ(u8, url);
    var argv: std.ArrayList([*:0]const u8) = .empty;
    const base = [_][*:0]const u8{
        "metacodes",
        "--permission",
        "bypassPermissions",
        "--state-dir",
        state_z.ptr,
        "--sessions-dir",
        state_z.ptr,
        "--base-url",
        url_z.ptr,
        "--api-key",
        "sk-ant-test-local",
        "--model",
        "claude-sonnet-4-6",
        "--no-lsp",
    };
    for (base) |arg| try argv.append(arena, arg);
    for (extra_args) |arg| try argv.append(arena, arg);
    const config = runner.startup.parseArgsForTest(argv.items, arena, noHelp);
    try testing.expect(config.parse_error == null);
    return runner.app_root.App.init(app_alloc, io, config, "sk-ant-test-local");
}

fn countWaitStderrLines(stderr: []const u8) !struct { head: usize, body: usize } {
    var head: usize = 0;
    var body: usize = 0;
    var it = std.mem.splitScalar(u8, stderr, '\n');
    while (it.next()) |line| {
        if (std.mem.startsWith(u8, line, WAIT_HEAD_PREFIX)) {
            try testing.expect(std.mem.indexOf(u8, line, "esc to stop") == null);
            try testing.expect(std.mem.indexOf(u8, line, WAIT_BODY_PREFIX) == null);
            try testing.expect(std.mem.indexOf(u8, line, RETRY_LINE_PREFIX) == null);
            head += 1;
        } else if (std.mem.startsWith(u8, line, WAIT_BODY_PREFIX)) {
            try testing.expect(std.mem.indexOf(u8, line, "esc to stop") == null);
            try testing.expect(std.mem.indexOf(u8, line, WAIT_HEAD_PREFIX) == null);
            try testing.expect(std.mem.indexOf(u8, line, RETRY_LINE_PREFIX) == null);
            body += 1;
        }
    }
    return .{ .head = head, .body = body };
}

test "L2 headless.run -p and -p --json emit waiting_head and waiting_body repeat stderr lines with zero stdout diff" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    var env: InProcEnv = undefined;
    try env.init();
    defer env.deinit();
    const a = env.arena_state.allocator();

    for ([_]bool{ false, true }) |json_output| {
        const tag = if (json_output) "json" else "plain";
        const extra: []const [*:0]const u8 = if (json_output) &.{ "-p", "hi", "--json" } else &.{ "-p", "hi" };

        const base_state = try env.makeStateDir(try std.fmt.allocPrint(a, "run-base-{s}", .{tag}));
        var fast_server = try harness.MockServer.startCassette(&.{REPLY_SSE}, 0);
        defer fast_server.stop();
        const baseline_res = blk: {
            var io_rt = psignal.threadedIo(std.heap.c_allocator, .{});
            defer io_rt.deinit();
            const app = try initHeadlessApp(a, std.heap.c_allocator, io_rt.io(), base_state, fast_server, extra);
            defer app.deinit();
            var cap = try StdioCapture.begin(a, env.root, try std.fmt.allocPrint(a, "run-base-{s}", .{tag}));
            defer cap.restore();
            const code = try runner.headless.run(app, std.heap.c_allocator, "hi", null, json_output, null);
            const captured = try cap.readAll(a);
            try testing.expectEqual(@as(u8, 0), code);
            break :blk captured;
        };
        const base_counts = try countWaitStderrLines(baseline_res.stderr);
        try testing.expectEqual(@as(usize, 0), base_counts.head);
        try testing.expectEqual(@as(usize, 0), base_counts.body);

        const wait_state = try env.makeStateDir(try std.fmt.allocPrint(a, "run-wait-{s}", .{tag}));
        var slow_server = try harness.MockServer.startCassetteDelayedBurst(&.{REPLY_SSE}, 0, REPLY_SSE_PREFIX.len, 1100);
        defer slow_server.stop();
        slow_server.gateResponseAt(0);
        const delayed_res = blk: {
            var io_rt = psignal.threadedIo(std.heap.c_allocator, .{});
            defer io_rt.deinit();
            const app = try initHeadlessApp(a, std.heap.c_allocator, io_rt.io(), wait_state, slow_server, extra);
            defer app.deinit();
            app.api_client.abort_registry.wait_tuning = .{
                .head_notice_ms = 80,
                .body_notice_ms = 80,
                .repeat_interval_ms = 180,
                .outage_debounce_ms = 2_000,
                .recovery_note_ms = 30_000,
            };
            var cap = try StdioCapture.begin(a, env.root, try std.fmt.allocPrint(a, "run-wait-{s}", .{tag}));
            defer cap.restore();
            var waiter_ctx = HeadGateWaiter{
                .server = slow_server,
                .watch_path = cap.err_path,
                .needle = WAIT_HEAD_PREFIX,
                .min_count = 2,
            };
            const waiter = try std.Thread.spawn(.{}, HeadGateWaiter.run, .{&waiter_ctx});
            const run_res = runner.headless.run(app, std.heap.c_allocator, "hi", null, json_output, null);
            waiter_ctx.finish(waiter);
            const code = try run_res;
            const captured = try cap.readAll(a);
            try testing.expectEqual(@as(u8, 0), code);
            break :blk captured;
        };

        try testing.expectEqualStrings(baseline_res.stdout, delayed_res.stdout);
        const wait_counts = try countWaitStderrLines(delayed_res.stderr);
        errdefer std.debug.print("run[{s}] head={d} body={d} reqs={d}\nstderr:\n{s}\n", .{ tag, wait_counts.head, wait_counts.body, slow_server.requestCount(), delayed_res.stderr });
        try testing.expect(wait_counts.head >= 2);
        try testing.expect(wait_counts.body >= 2);
    }
}

test "L2 headless.resumeSuspended -p and -p --json emit waiting_head and waiting_body repeat stderr lines with zero stdout diff" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    var env: InProcEnv = undefined;
    try env.init();
    defer env.deinit();
    const a = env.arena_state.allocator();
    const sid: [:0]const u8 = "0123456789abcdef01234570";
    const answer_json: [:0]const u8 = "{\"answers\":{\"Favorite color?\":\"Red\"}}";

    for ([_]bool{ false, true }) |json_output| {
        const tag = if (json_output) "json" else "plain";
        const resume_extra: []const [*:0]const u8 = if (json_output)
            &.{ "--resume-response", answer_json.ptr, "--session", sid.ptr, "--json" }
        else
            &.{ "--resume-response", answer_json.ptr, "--session", sid.ptr };

        const base_state = try env.makeStateDir(try std.fmt.allocPrint(a, "resume-base-{s}", .{tag}));
        {
            var ask_server = try harness.MockServer.startCassette(&.{ASK_SSE}, 0);
            defer ask_server.stop();
            var io_rt = psignal.threadedIo(std.heap.c_allocator, .{});
            defer io_rt.deinit();
            const app = try initHeadlessApp(a, std.heap.c_allocator, io_rt.io(), base_state, ask_server, &.{ "--suspendable", "--session", sid.ptr, "-p", "ask" });
            defer app.deinit();
            var cap = try StdioCapture.begin(a, env.root, try std.fmt.allocPrint(a, "suspend-base-{s}", .{tag}));
            defer cap.restore();
            const code = try runner.headless.run(app, std.heap.c_allocator, "ask", null, false, null);
            cap.restore();
            try testing.expectEqual(@as(u8, 2), code);
        }

        const baseline_res = blk: {
            var fast_server = try harness.MockServer.startCassette(&.{DONE_SSE}, 0);
            defer fast_server.stop();
            var io_rt = psignal.threadedIo(std.heap.c_allocator, .{});
            defer io_rt.deinit();
            const app = try initHeadlessApp(a, std.heap.c_allocator, io_rt.io(), base_state, fast_server, resume_extra);
            defer app.deinit();
            var cap = try StdioCapture.begin(a, env.root, try std.fmt.allocPrint(a, "resume-base-{s}", .{tag}));
            defer cap.restore();
            const code = try runner.headless.resumeSuspended(app, std.heap.c_allocator, answer_json, json_output);
            const captured = try cap.readAll(a);
            try testing.expectEqual(@as(u8, 0), code);
            break :blk captured;
        };
        const base_counts = try countWaitStderrLines(baseline_res.stderr);
        try testing.expectEqual(@as(usize, 0), base_counts.head);
        try testing.expectEqual(@as(usize, 0), base_counts.body);

        const wait_state = try env.makeStateDir(try std.fmt.allocPrint(a, "resume-wait-{s}", .{tag}));
        {
            var ask_server = try harness.MockServer.startCassette(&.{ASK_SSE}, 0);
            defer ask_server.stop();
            var io_rt = psignal.threadedIo(std.heap.c_allocator, .{});
            defer io_rt.deinit();
            const app = try initHeadlessApp(a, std.heap.c_allocator, io_rt.io(), wait_state, ask_server, &.{ "--suspendable", "--session", sid.ptr, "-p", "ask" });
            defer app.deinit();
            var cap = try StdioCapture.begin(a, env.root, try std.fmt.allocPrint(a, "suspend-wait-{s}", .{tag}));
            defer cap.restore();
            const code = try runner.headless.run(app, std.heap.c_allocator, "ask", null, false, null);
            cap.restore();
            try testing.expectEqual(@as(u8, 2), code);
        }

        const delayed_res = blk: {
            var slow_server = try harness.MockServer.startCassetteDelayedBurst(&.{DONE_SSE}, 0, DONE_SSE_PREFIX.len, 1100);
            defer slow_server.stop();
            slow_server.gateResponseAt(0);
            var io_rt = psignal.threadedIo(std.heap.c_allocator, .{});
            defer io_rt.deinit();
            const app = try initHeadlessApp(a, std.heap.c_allocator, io_rt.io(), wait_state, slow_server, resume_extra);
            defer app.deinit();
            app.api_client.abort_registry.wait_tuning = .{
                .head_notice_ms = 80,
                .body_notice_ms = 80,
                .repeat_interval_ms = 180,
                .outage_debounce_ms = 2_000,
                .recovery_note_ms = 30_000,
            };
            var cap = try StdioCapture.begin(a, env.root, try std.fmt.allocPrint(a, "resume-wait-{s}", .{tag}));
            defer cap.restore();
            var waiter_ctx = HeadGateWaiter{
                .server = slow_server,
                .watch_path = cap.err_path,
                .needle = WAIT_HEAD_PREFIX,
                .min_count = 2,
            };
            const waiter = try std.Thread.spawn(.{}, HeadGateWaiter.run, .{&waiter_ctx});
            const run_res = runner.headless.resumeSuspended(app, std.heap.c_allocator, answer_json, json_output);
            waiter_ctx.finish(waiter);
            const code = try run_res;
            const captured = try cap.readAll(a);
            try testing.expectEqual(@as(u8, 0), code);
            break :blk .{
                .stdout = captured.stdout,
                .stderr = captured.stderr,
                .requests = slow_server.requestCount(),
            };
        };

        try testing.expectEqualStrings(baseline_res.stdout, delayed_res.stdout);
        const wait_counts = try countWaitStderrLines(delayed_res.stderr);
        errdefer std.debug.print("resume[{s}] head={d} body={d} reqs={d}\nstderr:\n{s}\n", .{ tag, wait_counts.head, wait_counts.body, delayed_res.requests, delayed_res.stderr });
        try testing.expect(wait_counts.head >= 2);
        try testing.expect(wait_counts.body >= 2);
    }
}

test "L2 headless.run -p --json --stream-json emits wait_notice NDJSON lines for waiting_head and waiting_body" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    var env: InProcEnv = undefined;
    try env.init();
    defer env.deinit();
    const a = env.arena_state.allocator();

    const state_z = try env.makeStateDir("stream-wait");
    var slow_server = try harness.MockServer.startCassetteDelayedBurst(&.{REPLY_SSE}, 0, REPLY_SSE_PREFIX.len, 1100);
    defer slow_server.stop();
    slow_server.gateResponseAt(0);

    const out = blk: {
        var io_rt = psignal.threadedIo(std.heap.c_allocator, .{});
        defer io_rt.deinit();
        const app = try initHeadlessApp(a, std.heap.c_allocator, io_rt.io(), state_z, slow_server, &.{ "-p", "hi", "--json", "--stream-json" });
        defer app.deinit();
        app.api_client.abort_registry.wait_tuning = .{
            .head_notice_ms = 80,
            .body_notice_ms = 80,
            .repeat_interval_ms = 180,
            .outage_debounce_ms = 2_000,
            .recovery_note_ms = 30_000,
        };
        var cap = try StdioCapture.begin(a, env.root, "stream-wait");
        defer cap.restore();
        var waiter_ctx = HeadGateWaiter{
            .server = slow_server,
            .watch_path = cap.out_path,
            .needle = "\"kind\":\"waiting_head\"",
            .min_count = 2,
        };
        const waiter = try std.Thread.spawn(.{}, HeadGateWaiter.run, .{&waiter_ctx});
        const run_res = runner.headless.run(app, std.heap.c_allocator, "hi", null, true, null);
        waiter_ctx.finish(waiter);
        const code = try run_res;
        const captured = try cap.readAll(a);
        try testing.expectEqual(@as(u8, 0), code);
        break :blk captured;
    };

    const err_counts = try countWaitStderrLines(out.stderr);
    try testing.expectEqual(@as(usize, 0), err_counts.head);
    try testing.expectEqual(@as(usize, 0), err_counts.body);

    var head_active: usize = 0;
    var body_active: usize = 0;
    var inactive: usize = 0;
    var saw_result = false;
    var last_seq: i64 = 0;
    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, out.stdout, "\n"), '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        const parsed = try std.json.parseFromSlice(std.json.Value, a, line, .{});
        defer parsed.deinit();
        const obj = parsed.value.object;
        const kind = (obj.get("type") orelse return error.MissingField).string;
        if (std.mem.eql(u8, kind, "wait_notice")) {
            const seq = (obj.get("seq") orelse return error.MissingField).integer;
            try testing.expect(seq > last_seq);
            last_seq = seq;
            const active = (obj.get("active") orelse return error.MissingField).bool;
            const wk = (obj.get("kind") orelse return error.MissingField).string;
            if (active) {
                if (std.mem.eql(u8, wk, "waiting_head")) head_active += 1;
                if (std.mem.eql(u8, wk, "waiting_body")) body_active += 1;
            } else {
                inactive += 1;
            }
        } else if (std.mem.eql(u8, kind, "result")) {
            saw_result = true;
            try testing.expectEqualStrings("retry-line-reply-marker", (obj.get("text") orelse return error.MissingField).string);
        }
    }
    errdefer std.debug.print("stream head={d} body={d} inactive={d} reqs={d}\nstdout:\n{s}\nstderr:\n{s}\n", .{ head_active, body_active, inactive, slow_server.requestCount(), out.stdout, out.stderr });
    try testing.expect(head_active >= 2);
    try testing.expect(body_active >= 2);
    try testing.expect(inactive >= 1);
    try testing.expect(saw_result);
}

test "L2 headless.resumeSuspended --resume-response --json --stream-json emits stream events and single final result" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    var env: InProcEnv = undefined;
    try env.init();
    defer env.deinit();
    const a = env.arena_state.allocator();
    const sid: [:0]const u8 = "0123456789abcdef01234571";
    const answer_json: [:0]const u8 = "{\"answers\":{\"Favorite color?\":\"Blue\"}}";

    const state_z = try env.makeStateDir("resume-stream-wait");
    {
        var ask_server = try harness.MockServer.startCassette(&.{ASK_SSE}, 0);
        defer ask_server.stop();
        var io_rt = psignal.threadedIo(std.heap.c_allocator, .{});
        defer io_rt.deinit();
        const app = try initHeadlessApp(a, std.heap.c_allocator, io_rt.io(), state_z, ask_server, &.{ "--suspendable", "--session", sid.ptr, "-p", "ask" });
        defer app.deinit();
        var cap = try StdioCapture.begin(a, env.root, "suspend-stream-wait");
        defer cap.restore();
        const code = try runner.headless.run(app, std.heap.c_allocator, "ask", null, false, null);
        cap.restore();
        try testing.expectEqual(@as(u8, 2), code);
    }

    var slow_server = try harness.MockServer.startCassetteDelayedBurst(&.{DONE_SSE}, 0, DONE_SSE_PREFIX.len, 1100);
    defer slow_server.stop();
    slow_server.gateResponseAt(0);

    const out = blk: {
        var io_rt = psignal.threadedIo(std.heap.c_allocator, .{});
        defer io_rt.deinit();
        const app = try initHeadlessApp(
            a,
            std.heap.c_allocator,
            io_rt.io(),
            state_z,
            slow_server,
            &.{ "--resume-response", answer_json.ptr, "--session", sid.ptr, "--json", "--stream-json" },
        );
        defer app.deinit();
        app.api_client.abort_registry.wait_tuning = .{
            .head_notice_ms = 80,
            .body_notice_ms = 80,
            .repeat_interval_ms = 180,
            .outage_debounce_ms = 2_000,
            .recovery_note_ms = 30_000,
        };
        var cap = try StdioCapture.begin(a, env.root, "resume-stream-wait");
        defer cap.restore();
        var waiter_ctx = HeadGateWaiter{
            .server = slow_server,
            .watch_path = cap.out_path,
            .needle = "\"kind\":\"waiting_head\"",
            .min_count = 2,
        };
        const waiter = try std.Thread.spawn(.{}, HeadGateWaiter.run, .{&waiter_ctx});
        const run_res = runner.headless.resumeSuspended(app, std.heap.c_allocator, answer_json, true);
        waiter_ctx.finish(waiter);
        const code = try run_res;
        const captured = try cap.readAll(a);
        try testing.expectEqual(@as(u8, 0), code);
        break :blk captured;
    };

    const err_counts = try countWaitStderrLines(out.stderr);
    try testing.expectEqual(@as(usize, 0), err_counts.head);
    try testing.expectEqual(@as(usize, 0), err_counts.body);

    var head_active: usize = 0;
    var body_active: usize = 0;
    var inactive: usize = 0;
    var saw_turn_begin = false;
    var saw_text = false;
    var saw_run_end = false;
    var result_count: usize = 0;
    var last_type: []const u8 = "";
    var last_seq: i64 = 0;
    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, out.stdout, "\n"), '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        const parsed = try std.json.parseFromSlice(std.json.Value, a, line, .{});
        defer parsed.deinit();
        const obj = parsed.value.object;
        const kind = (obj.get("type") orelse return error.MissingField).string;
        last_type = try a.dupe(u8, kind);
        if (std.mem.eql(u8, kind, "turn_begin")) {
            saw_turn_begin = true;
        } else if (std.mem.eql(u8, kind, "wait_notice")) {
            const seq = (obj.get("seq") orelse return error.MissingField).integer;
            try testing.expect(seq > last_seq);
            last_seq = seq;
            const active = (obj.get("active") orelse return error.MissingField).bool;
            const wk = (obj.get("kind") orelse return error.MissingField).string;
            if (active) {
                if (std.mem.eql(u8, wk, "waiting_head")) head_active += 1;
                if (std.mem.eql(u8, wk, "waiting_body")) body_active += 1;
            } else {
                inactive += 1;
            }
        } else if (std.mem.eql(u8, kind, "text")) {
            if (std.mem.indexOf(u8, (obj.get("text") orelse return error.MissingField).string, "resumed-reply-marker") != null) {
                saw_text = true;
            }
        } else if (std.mem.eql(u8, kind, "run_end")) {
            saw_run_end = true;
        } else if (std.mem.eql(u8, kind, "result")) {
            result_count += 1;
            try testing.expectEqualStrings("end_turn", (obj.get("stop_reason") orelse return error.MissingField).string);
            try testing.expectEqualStrings("resumed-reply-marker", (obj.get("text") orelse return error.MissingField).string);
        }
    }
    errdefer std.debug.print(
        "resume-stream head={d} body={d} inactive={d} result_count={d} last={s} reqs={d}\nstdout:\n{s}\nstderr:\n{s}\n",
        .{ head_active, body_active, inactive, result_count, last_type, slow_server.requestCount(), out.stdout, out.stderr },
    );
    try testing.expect(saw_turn_begin);
    try testing.expect(head_active >= 2);
    try testing.expect(body_active >= 2);
    try testing.expect(inactive >= 1);
    try testing.expect(saw_text);
    try testing.expect(saw_run_end);
    try testing.expectEqual(@as(usize, 1), result_count);
    try testing.expectEqualStrings("result", last_type);
}

fn expectNoProxyLeak(text: []const u8) !void {
    try testing.expect(std.mem.indexOf(u8, text, "proxyuser") == null);
    try testing.expect(std.mem.indexOf(u8, text, "proxysecret") == null);
    try testing.expect(std.mem.indexOf(u8, text, "proxy.example.com") == null);
    try testing.expect(std.mem.indexOf(u8, text, "1080") == null);
}

test "L2 metacodes -p warns once on stderr for an unsupported proxy without credentials, keeps stdout unchanged, and stays silent on NO_PROXY or unused proxies" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena_state.allocator();

    const socks_env = "HTTP_PROXY=socks5://proxyuser:proxysecret@proxy.example.com:1080";
    const tainted_env = "HTTP_PROXY=proxyuser:proxysecret@proxy.example.com://1080";
    const unused_https_env = "HTTPS_PROXY=socks5://proxyuser:proxysecret@proxy.example.com:1080";
    const all_socks_env = "ALL_PROXY=socks5://proxyuser:proxysecret@proxy.example.com:1080";
    const expected_socks_notice = "warning: Unsupported socks5 proxy; connecting directly for this session.";
    const expected_generic_notice = "warning: Unsupported proxy configuration; connecting directly for this session.";

    const help_out = try case.runWithProxyEnv("http://api.example.test/v1/messages", &.{all_socks_env}, &.{"--help"});
    try testing.expectEqual(@as(i32, 0), help_out.exit_code);
    try testing.expect(std.mem.indexOf(u8, help_out.stderr, "Unsupported") == null);
    try expectNoProxyLeak(help_out.stderr);

    {
        var loopback_srv = try harness.MockServer.startCassette(&.{REPLY_SSE}, 0);
        defer loopback_srv.stop();
        const loopback_url = try loopback_srv.urlOwned(a);
        const direct_out = try case.runWithProxyEnv(loopback_url, &.{socks_env}, &.{});
        try testing.expectEqual(@as(i32, 0), direct_out.exit_code);
        try testing.expect(std.mem.indexOf(u8, direct_out.stderr, "Unsupported") == null);
        try expectNoProxyLeak(direct_out.stderr);
    }

    if (builtin.os.tag == .macos) {
        for ([_]bool{ false, true }) |json| {
            const mode_args: []const []const u8 = if (json) &.{"--json"} else &.{};
            var clean_srv = try harness.MockServer.startCassette(&.{REPLY_SSE}, 0);
            defer clean_srv.stop();
            const clean_url = try std.fmt.allocPrint(a, "http://127.1:{d}/v1/messages", .{clean_srv.port});
            const clean = try case.runWithProxyEnv(clean_url, &.{}, mode_args);
            try testing.expectEqual(@as(i32, 0), clean.exit_code);

            var two_req_srv = try harness.MockServer.startHttpCassette(
                &.{ OVERLOADED_BODY, REPLY_SSE },
                &.{ UNAVAILABLE, OK },
            );
            defer two_req_srv.stop();
            const target_url = try std.fmt.allocPrint(a, "http://127.1:{d}/v1/messages", .{two_req_srv.port});
            const socks_out = try case.runWithProxyEnv(target_url, &.{socks_env}, mode_args);
            errdefer std.debug.print("socks json={any} exit={d}\nstdout:\n{s}\nstderr:\n{s}\n", .{ json, socks_out.exit_code, socks_out.stdout, socks_out.stderr });
            try testing.expectEqual(@as(i32, 0), socks_out.exit_code);
            try testing.expectEqual(@as(usize, 2), two_req_srv.requestCount());
            try testing.expectEqualStrings(clean.stdout, socks_out.stdout);
            try testing.expectEqual(@as(usize, 1), std.mem.count(u8, socks_out.stderr, expected_socks_notice));
            try expectNoProxyLeak(socks_out.stderr);
            try expectNoProxyLeak(socks_out.stdout);
        }

        var tainted_srv = try harness.MockServer.startCassette(&.{REPLY_SSE}, 0);
        defer tainted_srv.stop();
        const tainted_url = try std.fmt.allocPrint(a, "http://127.1:{d}/v1/messages", .{tainted_srv.port});
        const tainted_out = try case.runWithProxyEnv(tainted_url, &.{tainted_env}, &.{});
        try testing.expectEqual(@as(i32, 0), tainted_out.exit_code);
        try testing.expectEqual(@as(usize, 1), std.mem.count(u8, tainted_out.stderr, expected_generic_notice));
        try expectNoProxyLeak(tainted_out.stderr);

        var noproxy_srv = try harness.MockServer.startCassette(&.{REPLY_SSE}, 0);
        defer noproxy_srv.stop();
        const noproxy_url = try std.fmt.allocPrint(a, "http://127.1:{d}/v1/messages", .{noproxy_srv.port});
        const noproxy_out = try case.runWithProxyEnv(noproxy_url, &.{ socks_env, "NO_PROXY=127.1" }, &.{});
        try testing.expectEqual(@as(i32, 0), noproxy_out.exit_code);
        try testing.expect(std.mem.indexOf(u8, noproxy_out.stderr, "Unsupported") == null);

        var unused_srv = try harness.MockServer.startCassette(&.{REPLY_SSE}, 0);
        defer unused_srv.stop();
        const unused_url = try std.fmt.allocPrint(a, "http://127.1:{d}/v1/messages", .{unused_srv.port});
        const unused_out = try case.runWithProxyEnv(unused_url, &.{unused_https_env}, &.{});
        try testing.expectEqual(@as(i32, 0), unused_out.exit_code);
        try testing.expect(std.mem.indexOf(u8, unused_out.stderr, "Unsupported") == null);
    } else {
        const invalid_target = "http://proxy-notice.invalid:9/v1/messages";
        const socks_out = try case.runWithProxyEnv(invalid_target, &.{ socks_env, "CLAUDE_CODE_MAX_RETRIES=2" }, &.{});
        try testing.expectEqual(@as(usize, 1), std.mem.count(u8, socks_out.stderr, expected_socks_notice));
        try expectNoProxyLeak(socks_out.stderr);

        const noproxy_out = try case.runWithProxyEnv(invalid_target, &.{ socks_env, "NO_PROXY=proxy-notice.invalid", "CLAUDE_CODE_MAX_RETRIES=1" }, &.{});
        try testing.expect(std.mem.indexOf(u8, noproxy_out.stderr, "Unsupported") == null);

        const unused_out = try case.runWithProxyEnv(invalid_target, &.{ unused_https_env, "CLAUDE_CODE_MAX_RETRIES=1" }, &.{});
        try testing.expect(std.mem.indexOf(u8, unused_out.stderr, "Unsupported") == null);
    }
}

fn closedLoopbackPort() !u16 {
    const net = @import("platform").net;
    const listener = try net.listenLoopback(0, 1);
    const port = listener.port;
    net.closeSocket(listener.sock);
    return port;
}

const ExpiredTlsFixture = struct {
    child: std.process.Child,
    port: u16,

    fn start(a: std.mem.Allocator, dir: []const u8) !ExpiredTlsFixture {
        const script =
            "import os, ssl, socket, subprocess, sys\n" ++
            "d = sys.argv[1]\n" ++
            "with open(f'{d}/ca.cnf', 'w') as f:\n" ++
            "    f.write('[ca]\\ndefault_ca=CA_default\\n[CA_default]\\ndir=' + d + '\\ndatabase=' + d + '/index.txt\\nnew_certs_dir=' + d + '\\nserial=' + d + '/serial\\ndefault_md=sha256\\npolicy=p\\nx509_extensions=v3\\n[p]\\ncommonName=supplied\\n[v3]\\nsubjectAltName=IP:127.0.0.1\\n')\n" ++
            "open(f'{d}/index.txt', 'w').close()\n" ++
            "open(f'{d}/serial', 'w').write('01\\n')\n" ++
            "subprocess.run(['/usr/bin/openssl', 'req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-keyout', f'{d}/ca.key', '-out', f'{d}/ca.pem', '-days', '365', '-subj', '/CN=TestCA'], check=True, stderr=subprocess.DEVNULL)\n" ++
            "subprocess.run(['/usr/bin/openssl', 'req', '-newkey', 'rsa:2048', '-nodes', '-keyout', f'{d}/srv.key', '-out', f'{d}/srv.csr', '-subj', '/CN=127.0.0.1'], check=True, stderr=subprocess.DEVNULL)\n" ++
            "subprocess.run(['/usr/bin/openssl', 'ca', '-batch', '-config', f'{d}/ca.cnf', '-cert', f'{d}/ca.pem', '-keyfile', f'{d}/ca.key', '-in', f'{d}/srv.csr', '-out', f'{d}/srv.pem', '-startdate', '200101000000Z', '-enddate', '200102000000Z'], check=True, stderr=subprocess.DEVNULL)\n" ++
            "ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)\n" ++
            "ctx.load_cert_chain(f'{d}/srv.pem', f'{d}/srv.key')\n" ++
            "ls = socket.socket()\n" ++
            "ls.bind(('127.0.0.1', 0))\n" ++
            "ls.listen(16)\n" ++
            "sys.stdout.write(str(ls.getsockname()[1]) + '\\n')\n" ++
            "sys.stdout.flush()\n" ++
            "while True:\n" ++
            "    try:\n" ++
            "        c, _ = ls.accept()\n" ++
            "    except OSError:\n" ++
            "        break\n" ++
            "    try:\n" ++
            "        s = ctx.wrap_socket(c, server_side=True)\n" ++
            "        s.recv(1024)\n" ++
            "        s.close()\n" ++
            "    except Exception:\n" ++
            "        c.close()\n";
        var child = try std.process.spawn(testing.io, .{
            .argv = &.{ "/usr/bin/python3", "-c", script, dir },
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .ignore,
        });
        errdefer child.kill(testing.io);
        var buf: [64]u8 = undefined;
        var reader = child.stdout.?.reader(testing.io, &buf);
        const line = (try reader.interface.takeDelimiter('\n')) orelse return error.TlsFixtureNoPort;
        _ = a;
        const port = try std.fmt.parseInt(u16, std.mem.trim(u8, line, " \r\n"), 10);
        return .{ .child = child, .port = port };
    }

    fn stop(self: *ExpiredTlsFixture) void {
        self.child.kill(testing.io);
    }
};

fn runCustomCli(
    case: *Case,
    extra_env: []const []const u8,
    cli_args: []const []const u8,
) !Run {
    const a = case.arena_state.allocator();
    case.runs += 1;
    const state_name = try std.fmt.allocPrint(a, "diag-state{d}", .{case.runs});
    const work_name = try std.fmt.allocPrint(a, "diag-work{d}", .{case.runs});
    try case.tmp.dir.createDirPath(testing.io, state_name);
    try case.tmp.dir.createDirPath(testing.io, work_name);
    const state = try std.fs.path.join(a, &.{ case.root, state_name });
    const work = try std.fs.path.join(a, &.{ case.root, work_name });
    var argv: std.ArrayList(?[*:0]const u8) = .empty;
    const base_env = [_][]const u8{
        "/usr/bin/env",
        "-i",
        try std.fmt.allocPrint(a, "HOME={s}", .{case.root}),
        "PATH=/usr/bin:/bin",
        "TZ=UTC",
        "CLAUDE_CODE_MAX_RETRIES=1",
        "METACODES_KG_AUTOSTART=0",
        "METACODES_JEV_URL=off",
        "METACODES_NO_PROBE=1",
        "METACODES_NO_UPDATE_CHECK=1",
        "TTY_SKIP_MODEL=1",
    };
    for (base_env) |arg| try argv.append(a, (try a.dupeZ(u8, arg)).ptr);
    for (extra_env) |arg| try argv.append(a, (try a.dupeZ(u8, arg)).ptr);
    const prefix_args = [_][]const u8{
        case.cli,
        "--state-dir",
        state,
        "--sessions-dir",
        state,
        "--api-key",
        "sk-test-secret-key-999",
        "--model",
        "claude-sonnet-4-6",
        "--no-lsp",
    };
    for (prefix_args) |arg| try argv.append(a, (try a.dupeZ(u8, arg)).ptr);
    for (cli_args) |arg| try argv.append(a, (try a.dupeZ(u8, arg)).ptr);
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

fn expectCleanApiErrorJson(a: std.mem.Allocator, stdout: []const u8) !void {
    const trimmed = std.mem.trimEnd(u8, stdout, "\r\n");
    try testing.expect(std.mem.indexOfScalar(u8, trimmed, '\n') == null);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, trimmed, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try testing.expectEqualStrings("result", (obj.get("type") orelse return error.MissingField).string);
    try testing.expectEqualStrings("api_error", (obj.get("stop_reason") orelse return error.MissingField).string);
    try testing.expectEqualStrings("", (obj.get("text") orelse return error.MissingField).string);
    try testing.expectEqualStrings("none", (obj.get("text_kind") orelse return error.MissingField).string);
}

fn expectNoSecretsAnywhere(run_out: Run, secrets: []const []const u8) !void {
    for (secrets) |needle| {
        if (std.mem.indexOf(u8, run_out.stdout, needle) != null or std.mem.indexOf(u8, run_out.stderr, needle) != null) {
            std.debug.print("unexpected secret '{s}' in output:\nstdout:\n{s}\nstderr:\n{s}\n", .{ needle, run_out.stdout, run_out.stderr });
            return error.TestUnexpectedResult;
        }
    }
}

fn expectNoRawNamesInErrorLines(stderr: []const u8, raw_names: []const []const u8) !void {
    var saw_error_line = false;
    var it = std.mem.splitScalar(u8, stderr, '\n');
    while (it.next()) |line| {
        const trimmed = std.mem.trimEnd(u8, line, "\r");
        if (!std.mem.startsWith(u8, trimmed, "error:")) continue;
        saw_error_line = true;
        for (raw_names) |needle| {
            if (std.mem.indexOf(u8, trimmed, needle) != null) {
                std.debug.print("unexpected raw name '{s}' in user error line:\n{s}\n", .{ needle, trimmed });
                return error.TestUnexpectedResult;
            }
        }
    }
    if (!saw_error_line) {
        std.debug.print("expected user-facing 'error:' line in stderr:\n{s}\n", .{stderr});
        return error.TestUnexpectedResult;
    }
}

test "L2 metacodes -p and -p --json report actionable DNS, port, URL, TLS certificate, and proxy errors while redacting secrets and proxy URLs" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena_state.allocator();

    const closed_port = try closedLoopbackPort();
    const proxy_port = try closedLoopbackPort();
    const proxy_port_str = try std.fmt.allocPrint(a, "{d}", .{proxy_port});
    const closed_http_url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/v1/messages", .{closed_port});

    try case.tmp.dir.createDirPath(testing.io, "tls-fixture");
    const tls_dir = try std.fs.path.join(a, &.{ case.root, "tls-fixture" });
    var tls_srv = try ExpiredTlsFixture.start(a, tls_dir);
    defer tls_srv.stop();
    const expired_https_url = try std.fmt.allocPrint(a, "https://127.0.0.1:{d}/v1/messages", .{tls_srv.port});

    const secrets_banned = [_][]const u8{
        "sk-test-secret-key-999",
        "proxyuser",
        "secretpass",
    };
    const raw_zig_banned = [_][]const u8{
        "UnknownHostName",
        "ConnectionRefused",
        "MalformedEndpoint",
        "CredentialInEndpoint",
        "UnsupportedUriScheme",
        "TlsInitializationFailed",
        "InvalidProxyUrl",
        "RequestFailed",
    };

    const dns_plain = try runCustomCli(&case, &.{}, &.{ "--provider", "anthropic", "--base-url", "https://nonexistent.invalid", "-p", "hi" });
    try testing.expectEqual(@as(i32, 1), dns_plain.exit_code);
    try expectNoSecretsAnywhere(dns_plain, &secrets_banned);
    try expectNoRawNamesInErrorLines(dns_plain.stderr, &raw_zig_banned);
    try testing.expect(std.mem.indexOf(u8, dns_plain.stderr, "error: stopped (api_error, connection, 1 attempt):") != null);
    try testing.expect(std.mem.indexOf(u8, dns_plain.stderr, "DNS") != null);
    {
        const net_idx = std.mem.indexOf(u8, dns_plain.stderr, "network") orelse return error.TestUnexpectedResult;
        const url_idx = std.mem.indexOf(u8, dns_plain.stderr, "endpoint URL") orelse return error.TestUnexpectedResult;
        try testing.expect(net_idx < url_idx);
    }
    const dns_json = try runCustomCli(&case, &.{}, &.{ "--provider", "anthropic", "--base-url", "https://nonexistent.invalid", "-p", "hi", "--json" });
    try testing.expectEqual(@as(i32, 1), dns_json.exit_code);
    try expectNoSecretsAnywhere(dns_json, &secrets_banned);
    try expectCleanApiErrorJson(a, dns_json.stdout);

    const port_plain = try runCustomCli(&case, &.{}, &.{ "--base-url", closed_http_url, "-p", "hi" });
    try testing.expectEqual(@as(i32, 1), port_plain.exit_code);
    try expectNoSecretsAnywhere(port_plain, &secrets_banned);
    try expectNoRawNamesInErrorLines(port_plain.stderr, &raw_zig_banned);
    try testing.expect(std.mem.indexOf(u8, port_plain.stderr, "error: stopped (api_error, connection, 1 attempt):") != null);
    try testing.expect(std.mem.indexOf(u8, port_plain.stderr, "refused") != null);
    const port_json = try runCustomCli(&case, &.{}, &.{ "--base-url", closed_http_url, "-p", "hi", "--json" });
    try testing.expectEqual(@as(i32, 1), port_json.exit_code);
    try expectNoSecretsAnywhere(port_json, &secrets_banned);
    try expectCleanApiErrorJson(a, port_json.stdout);

    const bad_cli_url = try runCustomCli(&case, &.{}, &.{ "--provider", "anthropic", "--base-url", "not-a-url", "-p", "hi" });
    try testing.expectEqual(@as(i32, 2), bad_cli_url.exit_code);
    try expectNoSecretsAnywhere(bad_cli_url, &secrets_banned);
    try expectNoRawNamesInErrorLines(bad_cli_url.stderr, &raw_zig_banned);
    try testing.expect(std.mem.indexOf(u8, bad_cli_url.stderr, "--base-url") != null);

    const cred_cli_url = try runCustomCli(&case, &.{}, &.{ "--provider", "anthropic", "--base-url", "https://proxyuser:secretpass@relay.example.com", "-p", "hi" });
    try testing.expectEqual(@as(i32, 2), cred_cli_url.exit_code);
    try expectNoSecretsAnywhere(cred_cli_url, &secrets_banned);
    try expectNoRawNamesInErrorLines(cred_cli_url.stderr, &raw_zig_banned);

    const bad_env_url_plain = try runCustomCli(&case, &.{"METACODES_BASE_URL=ftp://127.0.0.1:8080/v1/messages"}, &.{ "-p", "hi" });
    try testing.expectEqual(@as(i32, 1), bad_env_url_plain.exit_code);
    try expectNoSecretsAnywhere(bad_env_url_plain, &secrets_banned);
    try expectNoRawNamesInErrorLines(bad_env_url_plain.stderr, &raw_zig_banned);
    try testing.expect(std.mem.indexOf(u8, bad_env_url_plain.stderr, "error: stopped (api_error, invalid_request, 1 attempt):") != null);
    try testing.expect(std.mem.indexOf(u8, bad_env_url_plain.stderr, "--base-url") != null);
    const bad_env_url_json = try runCustomCli(&case, &.{"METACODES_BASE_URL=ftp://127.0.0.1:8080/v1/messages"}, &.{ "-p", "hi", "--json" });
    try testing.expectEqual(@as(i32, 1), bad_env_url_json.exit_code);
    try expectNoSecretsAnywhere(bad_env_url_json, &secrets_banned);
    try expectCleanApiErrorJson(a, bad_env_url_json.stdout);

    const tls_plain = try runCustomCli(&case, &.{}, &.{ "--base-url", expired_https_url, "-p", "hi" });
    try testing.expectEqual(@as(i32, 1), tls_plain.exit_code);
    try expectNoSecretsAnywhere(tls_plain, &secrets_banned);
    try expectNoRawNamesInErrorLines(tls_plain.stderr, &raw_zig_banned);
    {
        const net_idx = std.mem.indexOf(u8, tls_plain.stderr, "network") orelse return error.TestUnexpectedResult;
        const cert_idx = std.mem.indexOf(u8, tls_plain.stderr, "certificate") orelse return error.TestUnexpectedResult;
        try testing.expect(net_idx < cert_idx);
    }
    const tls_json = try runCustomCli(&case, &.{}, &.{ "--base-url", expired_https_url, "-p", "hi", "--json" });
    try testing.expectEqual(@as(i32, 1), tls_json.exit_code);
    try expectNoSecretsAnywhere(tls_json, &secrets_banned);
    try expectCleanApiErrorJson(a, tls_json.stdout);

    {
        const drop_script =
            "import socket, sys\n" ++
            "ls = socket.socket()\n" ++
            "ls.bind(('127.0.0.1', 0))\n" ++
            "ls.listen(8)\n" ++
            "sys.stdout.write(str(ls.getsockname()[1]) + '\\n')\n" ++
            "sys.stdout.flush()\n" ++
            "while True:\n" ++
            "    try:\n" ++
            "        c, _ = ls.accept()\n" ++
            "        c.recv(2048)\n" ++
            "        c.close()\n" ++
            "    except Exception:\n" ++
            "        break\n";
        var drop_srv = try std.process.spawn(testing.io, .{
            .argv = &.{ "/usr/bin/python3", "-c", drop_script },
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .ignore,
        });
        defer drop_srv.kill(testing.io);
        var pbuf: [64]u8 = undefined;
        var preader = drop_srv.stdout.?.reader(testing.io, &pbuf);
        const pline = (try preader.interface.takeDelimiter('\n')) orelse return error.TestUnexpectedResult;
        const drop_port = try std.fmt.parseInt(u16, std.mem.trim(u8, pline, " \r\n"), 10);

        const tls_drop_url = try std.fmt.allocPrint(a, "https://127.0.0.1:{d}/v1/messages", .{drop_port});
        const tls_drop_plain = try runCustomCli(&case, &.{}, &.{ "--base-url", tls_drop_url, "-p", "hi" });
        try testing.expectEqual(@as(i32, 1), tls_drop_plain.exit_code);
        try expectNoSecretsAnywhere(tls_drop_plain, &secrets_banned);
        try expectNoRawNamesInErrorLines(tls_drop_plain.stderr, &raw_zig_banned);
        try testing.expect(std.mem.indexOf(u8, tls_drop_plain.stderr, "encrypted connection disconnected") != null);
        try testing.expect(std.mem.indexOf(u8, tls_drop_plain.stderr, "expired") == null);
        try testing.expect(std.mem.indexOf(u8, tls_drop_plain.stderr, "system clock") == null);

        const http_drop_url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/v1/messages", .{drop_port});
        const http_drop_plain = try runCustomCli(&case, &.{}, &.{ "--base-url", http_drop_url, "-p", "hi" });
        try testing.expectEqual(@as(i32, 1), http_drop_plain.exit_code);
        try expectNoSecretsAnywhere(http_drop_plain, &secrets_banned);
        try expectNoRawNamesInErrorLines(http_drop_plain.stderr, &raw_zig_banned);
        try testing.expect(std.mem.indexOf(u8, http_drop_plain.stderr, "interrupted after connecting") != null);
        try testing.expect(std.mem.indexOf(u8, http_drop_plain.stderr, "Could not connect") == null);
    }

    const proxy_env = try std.fmt.allocPrint(a, "HTTPS_PROXY=http://proxyuser:secretpass@127.0.0.1:{d}", .{proxy_port});
    const proxy_plain = try runCustomCli(&case, &.{proxy_env}, &.{ "--base-url", "https://example.invalid/v1/messages", "-p", "hi" });
    try testing.expectEqual(@as(i32, 1), proxy_plain.exit_code);
    try expectNoSecretsAnywhere(proxy_plain, &secrets_banned);
    try expectNoSecretsAnywhere(proxy_plain, &.{proxy_port_str});
    try expectNoRawNamesInErrorLines(proxy_plain.stderr, &raw_zig_banned);
    try testing.expect(std.mem.indexOf(u8, proxy_plain.stderr, "HTTPS_PROXY") != null);
    const proxy_json = try runCustomCli(&case, &.{proxy_env}, &.{ "--base-url", "https://example.invalid/v1/messages", "-p", "hi", "--json" });
    try testing.expectEqual(@as(i32, 1), proxy_json.exit_code);
    try expectNoSecretsAnywhere(proxy_json, &secrets_banned);
    try expectNoSecretsAnywhere(proxy_json, &.{proxy_port_str});
    try expectCleanApiErrorJson(a, proxy_json.stdout);

    const bad_proxy_plain = try runCustomCli(&case, &.{"HTTPS_PROXY=http://proxyuser:secretpass@127.0.0.1:99999"}, &.{ "--base-url", "https://example.invalid/v1/messages", "-p", "hi" });
    try testing.expectEqual(@as(i32, 1), bad_proxy_plain.exit_code);
    try expectNoSecretsAnywhere(bad_proxy_plain, &secrets_banned);
    try expectNoSecretsAnywhere(bad_proxy_plain, &.{"99999"});
    try expectNoRawNamesInErrorLines(bad_proxy_plain.stderr, &raw_zig_banned);
    try testing.expect(std.mem.indexOf(u8, bad_proxy_plain.stderr, "HTTPS_PROXY") != null);
}

test "L2 metacodes -p preserves mid-reply ContextWindowExceeded compaction and never shadows it with transport classification" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena_state.allocator();

    const resp_ok_big =
        ("data: {\"type\":\"response.output_text.delta\",\"delta\":\"" ++ ("B" ** 2_500) ++ "\"}\n\n") ** 4 ++
        "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"resp_big\",\"usage\":{\"input_tokens\":40,\"output_tokens\":2500}}}\n\n";
    const resp_mid_err =
        "data: {\"type\":\"response.output_text.delta\",\"delta\":\"half \"}\n\n" ++
        "data: {\"type\":\"response.failed\",\"response\":{\"status\":\"failed\",\"error\":{\"code\":\"context_length_exceeded\",\"message\":\"Input exceeds the context limit (85000 tokens).\"}}}\n\n";
    const resp_summary =
        "data: {\"type\":\"response.output_text.delta\",\"delta\":\"COMPACTED_SUMMARY\"}\n\n" ++
        "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"resp_sum\",\"usage\":{\"input_tokens\":40,\"output_tokens\":6}}}\n\n";
    const resp_recovered =
        "data: {\"type\":\"response.output_text.delta\",\"delta\":\"recovered final reply\"}\n\n" ++
        "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"resp_rec\",\"usage\":{\"input_tokens\":40,\"output_tokens\":6}}}\n\n";

    {
        var unrec_srv = try harness.MockServer.startCassette(&.{resp_mid_err}, 0);
        defer unrec_srv.stop();
        const unrec_url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/v1", .{unrec_srv.port});
        const unrec_out = try runCustomCli(&case, &.{}, &.{ "--provider", "openai", "--base-url", unrec_url, "--model", "gpt-6.1-sol", "-p", "hi" });
        try testing.expectEqual(@as(i32, 1), unrec_out.exit_code);
        try testing.expect(std.mem.indexOf(u8, unrec_out.stderr, "api_error, connection") == null);
        try testing.expect(std.mem.indexOf(u8, unrec_out.stderr, "api_error, invalid_request") == null);
        try testing.expect(std.mem.indexOf(u8, unrec_out.stderr, "interrupted after connecting") == null);
        try testing.expect(std.mem.indexOf(u8, unrec_out.stderr, "Could not reach the model endpoint") == null);
    }

    {
        var rec_srv = try harness.MockServer.startCassette(&.{ resp_ok_big, resp_ok_big, resp_ok_big, resp_ok_big, resp_ok_big, resp_mid_err, resp_summary, resp_recovered }, 0);
        defer rec_srv.stop();
        const rec_url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/v1", .{rec_srv.port});
        const state_dir = try std.fs.path.join(a, &.{ case.root, "ctx-rec-state" });
        const work_dir = try std.fs.path.join(a, &.{ case.root, "ctx-rec-work" });
        try case.tmp.dir.createDirPath(testing.io, "ctx-rec-state");
        try case.tmp.dir.createDirPath(testing.io, "ctx-rec-work");

        const runTurn = struct {
            fn call(alloc: std.mem.Allocator, cli: []const u8, root: []const u8, state: []const u8, work: []const u8, url: []const u8, cont: bool, prompt: []const u8) !Run {
                var argv: std.ArrayList(?[*:0]const u8) = .empty;
                const env_args = [_][]const u8{
                    "/usr/bin/env",
                    "-i",
                    try std.fmt.allocPrint(alloc, "HOME={s}", .{root}),
                    "PATH=/usr/bin:/bin",
                    "TZ=UTC",
                    "CLAUDE_CODE_MAX_RETRIES=1",
                    "METACODES_KG_AUTOSTART=0",
                    "METACODES_JEV_URL=off",
                    "METACODES_NO_PROBE=1",
                    "METACODES_NO_UPDATE_CHECK=1",
                    "TTY_SKIP_MODEL=1",
                    cli,
                    "--state-dir",
                    state,
                    "--sessions-dir",
                    state,
                    "--provider",
                    "openai",
                    "--base-url",
                    url,
                    "--api-key",
                    "sk-test-openai-local",
                    "--model",
                    "gpt-6.1-sol",
                    "--no-lsp",
                };
                for (env_args) |arg| try argv.append(alloc, (try alloc.dupeZ(u8, arg)).ptr);
                if (cont) try argv.append(alloc, (try alloc.dupeZ(u8, "--resume")).ptr);
                try argv.append(alloc, (try alloc.dupeZ(u8, "-p")).ptr);
                try argv.append(alloc, (try alloc.dupeZ(u8, prompt)).ptr);
                try argv.append(alloc, null);
                const out = try core.tools_common.spawnCaptureWithStderrTimed(argv.items, alloc, null, 60_000, null, core.tools_common.MAX_SPAWN_CAPTURE_BYTES, work);
                return .{ .exit_code = out.exit_code, .stdout = out.stdout, .stderr = out.stderr };
            }
        }.call;

        var step_idx: usize = 0;
        while (step_idx < 5) : (step_idx += 1) {
            const prompt = try std.fmt.allocPrint(a, "step {d}", .{step_idx + 1});
            const t = try runTurn(a, case.cli, case.root, state_dir, work_dir, rec_url, step_idx > 0, prompt);
            errdefer std.debug.print("step {d} exit={d}\nstderr:\n{s}\n", .{ step_idx + 1, t.exit_code, t.stderr });
            try testing.expectEqual(@as(i32, 0), t.exit_code);
        }
        const final_turn = try runTurn(a, case.cli, case.root, state_dir, work_dir, rec_url, true, "finish now");
        errdefer std.debug.print("final exit={d}\nstdout:\n{s}\nstderr:\n{s}\n", .{ final_turn.exit_code, final_turn.stdout, final_turn.stderr });
        try testing.expectEqual(@as(i32, 0), final_turn.exit_code);
        try testing.expectEqual(@as(usize, 8), rec_srv.requestCount());
        try testing.expect(std.mem.indexOf(u8, final_turn.stdout, "recovered final reply") != null);
        try testing.expect(std.mem.indexOf(u8, final_turn.stderr, "api_error") == null);
    }
}
