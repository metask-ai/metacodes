const std = @import("std");
const builtin = @import("builtin");
const harness = @import("harness");
const core = @import("test_core");

const io = std.testing.io;
const JOURNAL = "tool-observations.jsonl";
const LEASE = "tool-observations.lock";
const EXIT_BOUND_MS = 15_000;
const HANGUP: std.posix.SIG = if (builtin.os.tag == .windows) undefined else .HUP;

const QUICK_REPLY =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_q\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"quick\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":1}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

const TOUCH_CALL =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_t\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"tu_1\",\"name\":\"Bash\",\"input\":{}}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"command\\\":\\\"echo x > made.txt\\\"}\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"},\"usage\":{\"output_tokens\":5}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

const SLOW_REPLY =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_s\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"tok1 \"}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"tok2 \"}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"tok3 \"}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"tok4 \"}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"tok5\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":5}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

const Scratch = struct {
    arena_state: std.heap.ArenaAllocator,
    tmp: std.testing.TmpDir,
    root: []const u8,
    state: []const u8,
    work: []const u8,
    home: []const u8,

    fn init(self: *Scratch) !void {
        self.arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        errdefer self.arena_state.deinit();
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        const a = self.arena_state.allocator();
        for ([_][]const u8{ "state", "work", "home" }) |sub| try self.tmp.dir.createDirPath(io, sub);
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const len = try self.tmp.dir.realPath(io, &buf);
        self.root = try a.dupe(u8, buf[0..len]);
        self.state = try std.fs.path.join(a, &.{ self.root, "state" });
        self.work = try std.fs.path.join(a, &.{ self.root, "work" });
        self.home = try std.fs.path.join(a, &.{ self.root, "home" });
    }

    fn deinit(self: *Scratch) void {
        self.tmp.cleanup();
        self.arena_state.deinit();
    }

    fn arena(self: *Scratch) std.mem.Allocator {
        return self.arena_state.allocator();
    }

    fn argv(self: *Scratch, wrapper: []const []const u8, extra_env: []const []const u8, args: []const []const u8) ![]const []const u8 {
        const runner = std.c.getenv("METACODES_TEST_RUNNER_BIN") orelse return error.SkipZigTest;
        const a = self.arena();
        var list: std.ArrayList([]const u8) = .empty;
        try list.appendSlice(a, &.{
            "/usr/bin/env",
            "-i",
            try std.fmt.allocPrint(a, "HOME={s}", .{self.home}),
            "PATH=/usr/bin:/bin",
            "TZ=UTC",
            "LANG=C",
            "METACODES_KG_AUTOSTART=0",
            "METACODES_JEV_URL=off",
            "METACODES_NO_PROBE=1",
            "METACODES_NO_UPDATE_CHECK=1",
        });
        try list.appendSlice(a, extra_env);
        try list.appendSlice(a, wrapper);
        try list.append(a, std.mem.span(runner));
        try list.appendSlice(a, args);
        return list.items;
    }

    fn promptArgs(self: *Scratch, server: *harness.MockServer, extra: []const []const u8) ![]const []const u8 {
        const a = self.arena();
        var list: std.ArrayList([]const u8) = .empty;
        try list.appendSlice(a, &.{ "--state-dir", self.state, "--api-key", "sk-lifecycle", "--base-url", try server.urlOwned(a), "--permission", "bypassPermissions" });
        try list.appendSlice(a, extra);
        try list.appendSlice(a, &.{ "-p", "count slowly" });
        return list.items;
    }

    fn run(self: *Scratch, extra_env: []const []const u8, args: []const []const u8) !core.tools_common.SpawnOut {
        const a = self.arena();
        var raw: std.ArrayList(?[*:0]const u8) = .empty;
        for (try self.argv(&.{}, extra_env, args)) |arg| try raw.append(a, (try a.dupeZ(u8, arg)).ptr);
        try raw.append(a, null);
        return core.tools_common.spawnCaptureWithStderrTimed(raw.items, a, null, 60_000, null, core.tools_common.MAX_SPAWN_CAPTURE_BYTES, self.work);
    }

    fn spawn(self: *Scratch, wrapper: []const []const u8, args: []const []const u8) !std.process.Child {
        return std.process.spawn(io, .{
            .argv = try self.argv(wrapper, &.{}, args),
            .cwd = .{ .path = self.work },
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        });
    }

    fn sessionDir(self: *Scratch) ![]const u8 {
        const a = self.arena();
        var found: ?[]const u8 = null;
        var dir = try std.Io.Dir.cwd().openDir(io, self.state, .{ .iterate = true });
        defer dir.close(io);
        var walker = try dir.walk(a);
        defer walker.deinit();
        while (try walker.next(io)) |entry| {
            if (entry.kind != .file or !std.mem.eql(u8, entry.basename, JOURNAL)) continue;
            if (found != null) return error.MoreThanOneSession;
            found = try std.fs.path.join(a, &.{ self.state, std.fs.path.dirname(entry.path) orelse "." });
        }
        return found orelse error.NoSessionJournal;
    }

    fn lastRunFinished(self: *Scratch, session: []const u8) !struct { run_started: usize, last_is_finished: bool, stop_reason: []const u8 } {
        const a = self.arena();
        const bytes = try std.Io.Dir.cwd().readFileAlloc(io, try std.fs.path.join(a, &.{ session, JOURNAL }), a, .limited(16 << 20));
        var started: usize = 0;
        var last_kind: []const u8 = "";
        var stop_reason: []const u8 = "";
        var lines = std.mem.tokenizeScalar(u8, bytes, '\n');
        while (lines.next()) |line| {
            const value = try std.json.parseFromSliceLeaky(std.json.Value, a, line, .{});
            const event = value.object.get("event").?.object;
            const kind = event.keys()[0];
            last_kind = kind;
            if (std.mem.eql(u8, kind, "run_started")) started += 1;
            if (std.mem.eql(u8, kind, "run_finished")) {
                stop_reason = event.get("run_finished").?.object.get("stop_reason").?.string;
            }
        }
        return .{ .run_started = started, .last_is_finished = std.mem.eql(u8, last_kind, "run_finished"), .stop_reason = stop_reason };
    }

    fn leaseExists(self: *Scratch, session: []const u8) bool {
        const path = std.fs.path.join(self.arena(), &.{ session, LEASE }) catch return true;
        std.Io.Dir.cwd().access(io, path, .{}) catch return false;
        return true;
    }
};

fn waitForRequest(server: *harness.MockServer) !void {
    const deadline = core.util_time.nowMs() + 30_000;
    while (server.requestCount() == 0) : (core.util_time.sleepMs(10)) {
        if (core.util_time.nowMs() >= deadline) return error.RunnerNeverAsked;
    }
}

fn waitExit(pid: std.posix.pid_t) !i32 {
    const deadline = core.util_time.nowMs() + EXIT_BOUND_MS;
    while (true) : (core.util_time.sleepMs(10)) {
        var status: c_int = 0;
        const reaped = std.c.waitpid(pid, &status, std.c.W.NOHANG);
        if (reaped < 0) return error.WaitFailed;
        if (reaped == pid) {
            const raw: u32 = @bitCast(status);
            if (std.c.W.IFEXITED(raw)) return std.c.W.EXITSTATUS(raw);
            if (std.c.W.IFSIGNALED(raw)) return 128 + @as(i32, @intCast(@intFromEnum(std.c.W.TERMSIG(raw))));
            return error.ChildStoppedUnexpectedly;
        }
        if (core.util_time.nowMs() >= deadline) {
            std.posix.kill(pid, .KILL) catch {};
            _ = std.c.waitpid(pid, &status, 0);
            return error.RunnerDidNotExit;
        }
    }
}

fn spawnWithDefaultTerminateSignals(scratch: *Scratch, args: []const []const u8) !std.process.Child {
    const signals = [_]std.posix.SIG{ .TERM, .HUP };
    const default: std.posix.Sigaction = .{ .handler = .{ .handler = std.posix.SIG.DFL }, .mask = std.posix.sigemptyset(), .flags = 0 };
    var saved: [signals.len]std.posix.Sigaction = undefined;
    for (signals, &saved) |sig, *previous| std.posix.sigaction(sig, &default, previous);
    defer for (signals, saved) |sig, previous| std.posix.sigaction(sig, &previous, null);

    var unblock = std.posix.sigemptyset();
    for (signals) |sig| std.posix.sigaddset(&unblock, sig);
    var saved_mask: std.posix.sigset_t = undefined;
    std.posix.sigprocmask(std.posix.SIG.UNBLOCK, &unblock, &saved_mask);
    defer std.posix.sigprocmask(std.posix.SIG.SETMASK, &saved_mask, null);

    return scratch.spawn(&.{}, args);
}

fn stopMidRun(sig: std.posix.SIG) !void {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var scratch: Scratch = undefined;
    try scratch.init();
    defer scratch.deinit();
    var server = try harness.MockServer.startCassette(&.{SLOW_REPLY}, 1_000);
    defer server.stop();

    const child = try spawnWithDefaultTerminateSignals(&scratch, try scratch.promptArgs(server, &.{}));
    const pid = child.id.?;
    try waitForRequest(server);
    core.util_time.sleepMs(1_500);
    try std.posix.kill(pid, sig);
    _ = try waitExit(pid);

    const session = try scratch.sessionDir();
    const journal = try scratch.lastRunFinished(session);
    try std.testing.expectEqual(@as(usize, 1), journal.run_started);
    try std.testing.expect(journal.last_is_finished);
    try std.testing.expect(!std.mem.eql(u8, journal.stop_reason, "end_turn"));
    try std.testing.expect(!scratch.leaseExists(session));
}

test "L2 runner: SIGTERM during a Run stops it, closes its journal with run_finished and gives the lease up" {
    try stopMidRun(.TERM);
}

test "L2 runner: SIGHUP during a Run stops it, closes its journal with run_finished and gives the lease up" {
    try stopMidRun(HANGUP);
}

test "L2 runner: a hangup inherited as ignored stays ignored and the Run finishes" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var scratch: Scratch = undefined;
    try scratch.init();
    defer scratch.deinit();
    var server = try harness.MockServer.startCassette(&.{SLOW_REPLY}, 300);
    defer server.stop();

    const child = try scratch.spawn(&.{ "/bin/sh", "-c", "trap '' HUP; exec \"$@\"", "sh" }, try scratch.promptArgs(server, &.{}));
    const pid = child.id.?;
    try waitForRequest(server);
    core.util_time.sleepMs(500);
    try std.posix.kill(pid, HANGUP);
    try std.testing.expectEqual(@as(i32, 0), try waitExit(pid));

    const journal = try scratch.lastRunFinished(try scratch.sessionDir());
    try std.testing.expect(journal.last_is_finished);
    try std.testing.expectEqualStrings("end_turn", journal.stop_reason);
}

test "L2 runner: the legacy METACODES_EVAL_METADATA channel is refused before any request" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var scratch: Scratch = undefined;
    try scratch.init();
    defer scratch.deinit();
    var server = try harness.MockServer.startCassette(&.{QUICK_REPLY}, 0);
    defer server.stop();

    const out = try scratch.run(&.{"METACODES_EVAL_METADATA={}"}, try scratch.promptArgs(server, &.{}));
    try std.testing.expect(out.exit_code != 0);
    try std.testing.expect(std.mem.indexOf(u8, out.stderr, "InsecureEvaluationMetadataChannel") != null);
    try std.testing.expectEqual(@as(usize, 0), server.requestCount());
}

test "L2 runner: a --plugin-dir that does not exist stops the start before any request" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var scratch: Scratch = undefined;
    try scratch.init();
    defer scratch.deinit();
    var server = try harness.MockServer.startCassette(&.{QUICK_REPLY}, 0);
    defer server.stop();

    const missing = try std.fs.path.join(scratch.arena(), &.{ scratch.root, "no-such-plugin" });
    const out = try scratch.run(&.{}, try scratch.promptArgs(server, &.{ "--plugin-dir", missing }));
    try std.testing.expect(out.exit_code != 0);
    try std.testing.expect(std.mem.indexOf(u8, out.stderr, "InvalidPackageRoot") != null);
    try std.testing.expectEqual(@as(usize, 0), server.requestCount());
}

test "L2 runner: on the Metask provider each completed request leaves one ledger record with its request id and usage" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var scratch: Scratch = undefined;
    try scratch.init();
    defer scratch.deinit();
    var server = try harness.MockServer.startRepeatingStatus(QUICK_REPLY, "HTTP/1.1 200 OK", "x-metask-request-id: req-ledger-1\r\n");
    defer server.stop();

    const a = scratch.arena();
    const url = try server.urlOwned(a);
    const origin = url[0 .. std.mem.indexOf(u8, url, "/v1/") orelse url.len];
    const out = try scratch.run(&.{try std.fmt.allocPrint(a, "METASK_GATEWAY_URL={s}", .{origin})}, &.{ "--state-dir", scratch.state, "--provider", "metask", "--api-key", "sk-ledger", "--base-url", url, "--model", "ledger-model", "-p", "say hi" });
    try std.testing.expectEqual(@as(i32, 0), out.exit_code);
    try std.testing.expectEqual(@as(usize, 1), server.requestCount());

    const ledger = try std.Io.Dir.cwd().readFileAlloc(io, try std.fs.path.join(a, &.{ scratch.state, "ledger", "metask.ndjson" }), a, .limited(1 << 20));
    var lines = std.mem.tokenizeScalar(u8, ledger, '\n');
    const line = lines.next() orelse return error.NoLedgerRecord;
    try std.testing.expect(lines.next() == null);
    const record = (try std.json.parseFromSliceLeaky(std.json.Value, a, line, .{})).object;
    try std.testing.expectEqualStrings("completed", record.get("outcome").?.string);
    try std.testing.expectEqual(@as(i64, 200), record.get("http_status").?.integer);
    try std.testing.expectEqualStrings("req-ledger-1", record.get("server_request_id").?.string);
    try std.testing.expectEqualStrings("anthropic_messages", record.get("protocol").?.string);
    try std.testing.expectEqualStrings("ledger-model", record.get("model").?.string);
    try std.testing.expect(record.get("input_tokens").?.integer > 0);
    try std.testing.expect(record.get("output_tokens").?.integer > 0);
}

test "L2 runner: a route without a Metask gateway writes no Metask ledger" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var scratch: Scratch = undefined;
    try scratch.init();
    defer scratch.deinit();
    var server = try harness.MockServer.startCassette(&.{QUICK_REPLY}, 0);
    defer server.stop();

    const a = scratch.arena();
    const out = try scratch.run(&.{}, &.{ "--state-dir", scratch.state, "--api-key", "sk-ledger", "--base-url", try server.urlOwned(a), "-p", "say hi" });
    try std.testing.expectEqual(@as(i32, 0), out.exit_code);
    const path = try std.fs.path.join(a, &.{ scratch.state, "ledger", "metask.ndjson" });
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, path, .{}));
}

test "L2 runner: the Metask provider routed outside its gateway writes no Metask ledger" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var scratch: Scratch = undefined;
    try scratch.init();
    defer scratch.deinit();
    var server = try harness.MockServer.startCassette(&.{QUICK_REPLY}, 0);
    defer server.stop();

    const a = scratch.arena();
    const out = try scratch.run(&.{"METASK_GATEWAY_URL=https://gw.example.com"}, &.{ "--state-dir", scratch.state, "--provider", "metask", "--api-key", "sk-ledger", "--base-url", try server.urlOwned(a), "--model", "ledger-model", "-p", "say hi" });
    try std.testing.expectEqual(@as(i32, 0), out.exit_code);
    try std.testing.expectEqual(@as(usize, 1), server.requestCount());
    const path = try std.fs.path.join(a, &.{ scratch.state, "ledger", "metask.ndjson" });
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, path, .{}));
}

test "L2 runner: a custom provider under the Metask gateway writes a Metask ledger record" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var scratch: Scratch = undefined;
    try scratch.init();
    defer scratch.deinit();
    var server = try harness.MockServer.startCassette(&.{QUICK_REPLY}, 0);
    defer server.stop();

    const a = scratch.arena();
    const url = try server.urlOwned(a);
    const origin = url[0 .. std.mem.indexOf(u8, url, "/v1/") orelse url.len];
    const config = try std.fmt.allocPrint(a,
        \\{{"custom_providers": {{"house-relay": {{
        \\  "credential_kinds": ["api_key"],
        \\  "channels": [{{"id":"messages","base_url":"{s}","protocol":"anthropic_messages"}}],
        \\  "models": [{{"request_model_id":"ledger-model"}}]}}}}}}
    , .{origin});
    try scratch.tmp.dir.writeFile(io, .{ .sub_path = "state/config.json", .data = config });
    const out = try scratch.run(&.{try std.fmt.allocPrint(a, "METASK_GATEWAY_URL={s}", .{origin})}, &.{ "--state-dir", scratch.state, "--provider", "house-relay", "--api-key", "sk-ledger", "--model", "ledger-model", "-p", "say hi" });
    try std.testing.expectEqual(@as(i32, 0), out.exit_code);
    try std.testing.expectEqual(@as(usize, 1), server.requestCount());
    const ledger = try std.Io.Dir.cwd().readFileAlloc(io, try std.fs.path.join(a, &.{ scratch.state, "ledger", "metask.ndjson" }), a, .limited(1 << 20));
    var lines = std.mem.tokenizeScalar(u8, ledger, '\n');
    const line = lines.next() orelse return error.NoLedgerRecord;
    try std.testing.expect(lines.next() == null);
    const record = (try std.json.parseFromSliceLeaky(std.json.Value, a, line, .{})).object;
    try std.testing.expectEqualStrings("metask", record.get("provider_id").?.string);
    try std.testing.expectEqualStrings("anthropic_messages", record.get("protocol").?.string);
    try std.testing.expectEqualStrings("completed", record.get("outcome").?.string);
}

test "L2 runner --image rejects text .png and relabels JPEG bytes in .png" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var scratch: Scratch = undefined;
    try scratch.init();
    defer scratch.deinit();
    const a = scratch.arena();

    try scratch.tmp.dir.writeFile(io, .{
        .sub_path = "work/sample.png",
        .data = "Preview unavailable. This is a synthetic test placeholder.\n",
    });
    const jpeg = [_]u8{ 0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10 };
    try scratch.tmp.dir.writeFile(io, .{ .sub_path = "work/photo.png", .data = &jpeg });

    var server = try harness.MockServer.startCassette(&.{QUICK_REPLY}, 0);
    defer server.stop();
    const url = try server.urlOwned(a);

    const bad = try scratch.run(&.{}, &.{
        "--state-dir",
        scratch.state,
        "--api-key",
        "sk-image",
        "--base-url",
        url,
        "--image",
        "sample.png",
        "-p",
        "describe",
    });
    try std.testing.expect(bad.exit_code != 0);
    try std.testing.expect(std.mem.indexOf(
        u8,
        bad.stderr,
        "error: --image sample.png: the extension says PNG but the file is not an image: it looks like UTF-8 text (59 bytes, starts with \"Preview unavailable. This is a s…\")",
    ) != null);
    try std.testing.expectEqual(@as(usize, 0), server.requestCount());

    const good = try scratch.run(&.{}, &.{
        "--state-dir",
        scratch.state,
        "--api-key",
        "sk-image",
        "--base-url",
        url,
        "--image",
        "photo.png",
        "-p",
        "describe",
    });
    try std.testing.expectEqual(@as(i32, 0), good.exit_code);
    try std.testing.expectEqual(@as(usize, 1), server.requestCount());
    const body = server.lastRequest().?.body();
    try std.testing.expect(std.mem.indexOf(u8, body, "{\"type\":\"image\",\"source\":{\"type\":\"base64\",\"media_type\":\"image/jpeg\",\"data\":\"/9j/4AAQ\"}}") != null);
}

const LARGE_IMAGE_SESSION = "0123456789abcdef0123a1a1";

fn writeLargePng(scratch: *Scratch, name: []const u8, fill: u8) ![]const u8 {
    const a = scratch.arena();
    const bytes = try a.alloc(u8, core.types_mod.MAX_IMAGE_BYTES);
    @memcpy(bytes[0..8], "\x89PNG\r\n\x1a\n");
    @memset(bytes[8..], fill);
    try scratch.tmp.dir.writeFile(io, .{ .sub_path = try std.fs.path.join(a, &.{ "work", name }), .data = bytes });
    return std.fs.path.join(a, &.{ scratch.work, name });
}

fn readToolReply(a: std.mem.Allocator, path: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "data: {{\"type\":\"message_start\",\"message\":{{\"id\":\"msg_read\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{{\"input_tokens\":1,\"output_tokens\":1}}}}}}\n\n" ++
        "data: {{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{{\"type\":\"tool_use\",\"id\":\"tu_read\",\"name\":\"Read\",\"input\":{{}}}}}}\n\n" ++
        "data: {{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{{\"type\":\"input_json_delta\",\"partial_json\":\"{{\\\"file_path\\\":\\\"{s}\\\"}}\"}}}}\n\n" ++
        "data: {{\"type\":\"content_block_stop\",\"index\":0}}\n\n" ++
        "data: {{\"type\":\"message_delta\",\"delta\":{{\"stop_reason\":\"tool_use\"}},\"usage\":{{\"output_tokens\":1}}}}\n\n" ++
        "data: {{\"type\":\"message_stop\"}}\n\n", .{path});
}

fn largeImagePrompt(scratch: *Scratch, url: []const u8, extra: []const []const u8) ![]const []const u8 {
    const a = scratch.arena();
    var list: std.ArrayList([]const u8) = .empty;
    try list.appendSlice(a, &.{ "--state-dir", scratch.state, "--api-key", "sk-image", "--base-url", url, "--permission", "bypassPermissions", "--session", LARGE_IMAGE_SESSION });
    try list.appendSlice(a, extra);
    return list.items;
}

fn transcriptLongestLine(scratch: *Scratch) !usize {
    const a = scratch.arena();
    var dir = try std.Io.Dir.cwd().openDir(io, scratch.state, .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(a);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.eql(u8, entry.basename, "transcript.jsonl")) continue;
        const bytes = try std.Io.Dir.cwd().readFileAlloc(io, try std.fs.path.join(a, &.{ scratch.state, entry.path }), a, .limited(128 << 20));
        var longest: usize = 0;
        var lines = std.mem.splitScalar(u8, bytes, '\n');
        while (lines.next()) |line| longest = @max(longest, line.len);
        return longest;
    }
    return error.NoTranscript;
}

fn inflateFirstImageLine(scratch: *Scratch) !void {
    const a = scratch.arena();
    var dir = try std.Io.Dir.cwd().openDir(io, scratch.state, .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(a);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.eql(u8, entry.basename, "transcript.jsonl")) continue;
        const full_path = try std.fs.path.join(a, &.{ scratch.state, entry.path });
        const bytes = try std.Io.Dir.cwd().readFileAlloc(io, full_path, a, .limited(128 << 20));
        const img_marker = "{\"type\":\"image\",";
        const img_start = std.mem.indexOf(u8, bytes, img_marker) orelse return error.NoImageBlock;
        var depth: usize = 0;
        var in_str = false;
        var escaped = false;
        var img_end: ?usize = null;
        for (bytes[img_start..], img_start..) |ch, idx| {
            if (in_str) {
                if (escaped) {
                    escaped = false;
                } else if (ch == '\\') {
                    escaped = true;
                } else if (ch == '"') {
                    in_str = false;
                }
                continue;
            }
            switch (ch) {
                '"' => in_str = true,
                '{' => depth += 1,
                '}' => {
                    depth -= 1;
                    if (depth == 0) {
                        img_end = idx + 1;
                        break;
                    }
                },
                else => {},
            }
        }
        const end = img_end orelse return error.MalformedImageBlock;
        const img_json = bytes[img_start..end];
        const expanded = try std.fmt.allocPrint(a, "{s},{s}{s}", .{ bytes[0..end], img_json, bytes[end..] });
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = full_path, .data = expanded });
        return;
    }
    return error.NoTranscript;
}

test "L2 runner: a -p session with four 3,750,000-byte images reopens with --session" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var scratch: Scratch = undefined;
    try scratch.init();
    defer scratch.deinit();
    const a = scratch.arena();
    for ([_][]const u8{ "a.png", "b.png", "c.png", "d.png" }, "abcd") |name, fill| _ = try writeLargePng(&scratch, name, fill);

    var server = try harness.MockServer.startCassette(&.{QUICK_REPLY}, 0);
    defer server.stop();
    const url = try server.urlOwned(a);

    const first = try scratch.run(&.{}, try largeImagePrompt(&scratch, url, &.{ "--image", "a.png", "--image", "b.png", "--image", "c.png", "--image", "d.png", "-p", "look" }));
    try std.testing.expectEqual(@as(i32, 0), first.exit_code);
    try std.testing.expect(try transcriptLongestLine(&scratch) > 14 * 1024 * 1024);
    try inflateFirstImageLine(&scratch);
    try std.testing.expect(try transcriptLongestLine(&scratch) > 16 * 1024 * 1024);

    const reopened = try scratch.run(&.{}, try largeImagePrompt(&scratch, url, &.{ "-p", "again" }));
    if (reopened.exit_code != 0) std.debug.print("{s}\n", .{reopened.stderr});
    try std.testing.expectEqual(@as(i32, 0), reopened.exit_code);
    try std.testing.expectEqual(@as(usize, 2), server.requestCount());
    try std.testing.expect(std.mem.indexOf(u8, reopened.stderr, "TranscriptLineTooLarge") == null);
}

test "L2 runner: a -p session whose model Read a 3,750,000-byte image reopens with --session" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var scratch: Scratch = undefined;
    try scratch.init();
    defer scratch.deinit();
    const a = scratch.arena();
    const shot = try writeLargePng(&scratch, "shot.png", 'e');

    var server = try harness.MockServer.startCassette(&.{ try readToolReply(a, shot), QUICK_REPLY }, 0);
    defer server.stop();
    const url = try server.urlOwned(a);

    const first = try scratch.run(&.{}, try largeImagePrompt(&scratch, url, &.{ "-p", "read shot.png" }));
    if (first.exit_code != 0) std.debug.print("{s}\n", .{first.stderr});
    try std.testing.expectEqual(@as(i32, 0), first.exit_code);
    try std.testing.expectEqual(@as(usize, 2), server.requestCount());
    try std.testing.expect(try transcriptLongestLine(&scratch) > 4 * 1024 * 1024);

    const reopened = try scratch.run(&.{}, try largeImagePrompt(&scratch, url, &.{ "-p", "again" }));
    if (reopened.exit_code != 0) std.debug.print("{s}\n", .{reopened.stderr});
    try std.testing.expectEqual(@as(i32, 0), reopened.exit_code);
    try std.testing.expectEqual(@as(usize, 3), server.requestCount());
    try std.testing.expect(std.mem.indexOf(u8, reopened.stderr, "ValueTooLong") == null);
}

test "L2 runner: --version prints one line, --verbose prints 9-line identity, and --json prints one JSON document" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var scratch: Scratch = undefined;
    try scratch.init();
    defer scratch.deinit();
    const a = scratch.arena();

    const expected_prefix = try std.fmt.allocPrint(a, "metacodes {s}", .{core.VERSION});

    const short = try scratch.run(&.{}, &.{"--version"});
    try std.testing.expectEqual(@as(i32, 0), short.exit_code);
    try std.testing.expectEqual(@as(usize, 0), short.stderr.len);
    try std.testing.expect(std.mem.endsWith(u8, short.stdout, "\n"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, short.stdout, "\n"));
    try std.testing.expect(std.mem.startsWith(u8, short.stdout, expected_prefix));

    const verbose = try scratch.run(&.{}, &.{ "--version", "--verbose" });
    try std.testing.expectEqual(@as(i32, 0), verbose.exit_code);
    try std.testing.expectEqual(@as(usize, 0), verbose.stderr.len);
    try std.testing.expect(std.mem.endsWith(u8, verbose.stdout, "\n"));
    try std.testing.expectEqual(@as(usize, 9), std.mem.count(u8, verbose.stdout, "\n"));
    try std.testing.expect(std.mem.startsWith(u8, verbose.stdout, short.stdout));
    for ([_][]const u8{ "\ncommit ", "\nzig ", "\ntarget ", "\nagentcore-abi ", "\nconfig-schema ", "\nripgrep ", "\ntinykg ", "\nlayout " }) |needle| {
        try std.testing.expect(std.mem.indexOf(u8, verbose.stdout, needle) != null);
    }

    const verbose_first = try scratch.run(&.{}, &.{ "--verbose", "--version" });
    try std.testing.expectEqual(@as(i32, 0), verbose_first.exit_code);
    try std.testing.expectEqual(@as(usize, 0), verbose_first.stderr.len);
    try std.testing.expectEqualStrings(verbose.stdout, verbose_first.stdout);

    const json_out = try scratch.run(&.{}, &.{ "--version", "--json" });
    try std.testing.expectEqual(@as(i32, 0), json_out.exit_code);
    try std.testing.expectEqual(@as(usize, 0), json_out.stderr.len);
    try std.testing.expect(std.mem.endsWith(u8, json_out.stdout, "\n"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, json_out.stdout, "\n"));
    const doc = (try std.json.parseFromSliceLeaky(std.json.Value, a, json_out.stdout, .{})).object;
    try std.testing.expectEqualStrings("metacodes", doc.get("name").?.string);
    const expected_short = try std.fmt.allocPrint(a, "metacodes {s}\n", .{doc.get("version").?.string});
    try std.testing.expectEqualStrings(expected_short, short.stdout);

    const json_with_verbose = try scratch.run(&.{}, &.{ "--version", "--verbose", "--json" });
    try std.testing.expectEqual(@as(i32, 0), json_with_verbose.exit_code);
    try std.testing.expectEqual(@as(usize, 0), json_with_verbose.stderr.len);
    try std.testing.expectEqualStrings(json_out.stdout, json_with_verbose.stdout);

    for ([_][]const u8{ "--verification-final-gate", "--requirement-ledger", "--learning-turn", "--verifier", "--check-gate" }) |flag| {
        const probe = try scratch.run(&.{}, &.{ flag, "--version" });
        try std.testing.expectEqual(@as(i32, 0), probe.exit_code);
        try std.testing.expectEqual(@as(usize, 0), probe.stderr.len);
        try std.testing.expectEqualStrings(short.stdout, probe.stdout);
    }

    for ([_][]const []const u8{
        &.{ "--not-a-real-bench-feature", "--version" },
        &.{ "--version", "--not-a-real-bench-feature" },
        &.{ "--max-tokens", "bogus", "--version" },
    }) |args| {
        const bad_probe = try scratch.run(&.{}, args);
        try std.testing.expectEqual(@as(i32, 2), bad_probe.exit_code);
    }
}

test "L2 runner -p: a prompt that alone does not fit the model's window fails before any request and is not saved" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var scratch: Scratch = undefined;
    try scratch.init();
    defer scratch.deinit();
    const a = scratch.arena();
    try scratch.tmp.dir.writeFile(io, .{ .sub_path = "state/models.toml", .data = "[models]\n\"window-model\" = 60000\n" });
    var server = try harness.MockServer.startCassette(&.{QUICK_REPLY}, 0);
    defer server.stop();
    const url = try server.urlOwned(a);
    const prompt = try a.alloc(u8, 120 * 1024);
    @memset(prompt, 'p');
    @memcpy(prompt[0..13], "OVERSIZE-MARK");

    const out = try scratch.run(&.{}, &.{ "--state-dir", scratch.state, "--api-key", "sk-window", "--base-url", url, "--model", "window-model", "-p", prompt });
    try std.testing.expect(out.exit_code != 0);
    try std.testing.expect(std.mem.indexOf(u8, out.stderr, "error: The message is about ") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.stderr, "K tokens; this model takes at most ") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.stderr, "It was not sent and is not part of the conversation.") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.stderr, "extends = \"builtin\"") != null);
    try std.testing.expectEqual(@as(usize, 0), server.requestCount());
    try std.testing.expectError(error.NoTranscript, transcriptContaining(&scratch, "OVERSIZE-MARK"));

    const small = try scratch.run(&.{}, &.{ "--state-dir", scratch.state, "--api-key", "sk-window", "--base-url", url, "--model", "window-model", "-p", "say hi" });
    try std.testing.expectEqual(@as(i32, 0), small.exit_code);
    try std.testing.expectEqual(@as(usize, 1), server.requestCount());
    try std.testing.expect(std.mem.indexOf(u8, small.stderr, "extends = \"builtin\"") == null);
}

test "L2 runner -p: fresh install does not write models.toml and extends = builtin suppresses legacy notice" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var scratch: Scratch = undefined;
    try scratch.init();
    defer scratch.deinit();
    const a = scratch.arena();
    var server = try harness.MockServer.startCassette(&.{ QUICK_REPLY, QUICK_REPLY }, 0);
    defer server.stop();
    const url = try server.urlOwned(a);

    const fresh = try scratch.run(&.{}, &.{ "--state-dir", scratch.state, "--api-key", "sk-window", "--base-url", url, "--model", "claude-opus-4-8", "-p", "say hi" });
    try std.testing.expectEqual(@as(i32, 0), fresh.exit_code);
    try std.testing.expectError(error.FileNotFound, scratch.tmp.dir.access(io, "state/models.toml", .{}));
    try std.testing.expectError(error.FileNotFound, scratch.tmp.dir.access(io, "state/.metacodes-models-toml-notice-seen", .{}));
    try std.testing.expectError(error.FileNotFound, scratch.tmp.dir.access(io, "state/.metacodes-metask-base-url-notice-seen", .{}));
    try std.testing.expect(std.mem.indexOf(u8, fresh.stderr, "extends = \"builtin\"") == null);

    const custom = "extends = \"builtin\"\n[models]\n\"override-model\" = 50000\n";
    try scratch.tmp.dir.writeFile(io, .{ .sub_path = "state/models.toml", .data = custom });
    const with_extends = try scratch.run(&.{}, &.{ "--state-dir", scratch.state, "--api-key", "sk-window", "--base-url", url, "--model", "override-model", "-p", "say hi" });
    try std.testing.expectEqual(@as(i32, 0), with_extends.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, with_extends.stderr, "extends = \"builtin\"") == null);
    const after = try scratch.tmp.dir.readFileAlloc(io, "state/models.toml", a, .limited(4096));
    try std.testing.expectEqualStrings(custom, after);
}

test "L2 runner: METASK_API_BASE_URL alone warns once without leaking URL or key and never redirects requests" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var scratch: Scratch = undefined;
    try scratch.init();
    defer scratch.deinit();
    const a = scratch.arena();
    const secret_url = "https://private-relay.example.invalid/custom/v1?token=leak-token";
    const secret_key = "sk-metask-secret-654321";

    const alone = try scratch.run(
        &.{
            "METASK_API_BASE_URL=" ++ secret_url,
            "METASK_API_KEY=" ++ secret_key,
        },
        &.{ "--state-dir", scratch.state, "--model", "claude-opus-4-8", "--dump-prompt" },
    );
    try std.testing.expectEqual(@as(i32, 0), alone.exit_code);
    const first = std.mem.indexOf(u8, alone.stderr, "METASK_API_BASE_URL") orelse return error.TestExpectedNotice;
    try std.testing.expect(std.mem.indexOfPos(u8, alone.stderr, first + 1, "METASK_API_BASE_URL") == null);
    try std.testing.expect(std.mem.indexOf(u8, alone.stderr, "--base-url") != null);
    try std.testing.expect(std.mem.indexOf(u8, alone.stderr, "METACODES_BASE_URL") != null);
    for ([_][]const u8{ secret_key, secret_url, "private-relay.example.invalid", "/custom/v1", "leak-token" }) |forbidden| {
        try std.testing.expect(std.mem.indexOf(u8, alone.stderr, forbidden) == null);
    }

    const second = try scratch.run(
        &.{
            "METASK_API_BASE_URL=" ++ secret_url,
            "METASK_API_KEY=" ++ secret_key,
        },
        &.{ "--state-dir", scratch.state, "--model", "claude-opus-4-8", "--dump-prompt" },
    );
    try std.testing.expectEqual(@as(i32, 0), second.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, second.stderr, "METASK_API_BASE_URL") == null);

    var server = try harness.MockServer.startCassette(&.{QUICK_REPLY}, 0);
    defer server.stop();
    const url = try server.urlOwned(a);
    const routed = try scratch.run(
        &.{
            "METASK_API_BASE_URL=" ++ secret_url,
            "METASK_API_KEY=" ++ secret_key,
        },
        &.{ "--state-dir", scratch.state, "--base-url", url, "--model", "claude-opus-4-8", "-p", "say hi" },
    );
    try std.testing.expectEqual(@as(i32, 0), routed.exit_code);
    try std.testing.expectEqual(@as(usize, 1), server.requestCount());
    try std.testing.expect(std.mem.indexOf(u8, routed.stderr, "METASK_API_BASE_URL") == null);
    const req = server.requestAt(0) orelse return error.NoRequestCaptured;
    try std.testing.expect(std.mem.indexOf(u8, req.raw, secret_key) != null);
}

fn transcriptContaining(scratch: *Scratch, needle: []const u8) ![]const u8 {
    const a = scratch.arena();
    var dir = try std.Io.Dir.cwd().openDir(io, scratch.state, .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(a);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.eql(u8, entry.basename, "transcript.jsonl")) continue;
        const path = try std.fs.path.join(a, &.{ scratch.state, entry.path });
        const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(128 << 20));
        if (std.mem.indexOf(u8, bytes, needle) != null) return path;
    }
    return error.NoTranscript;
}

test "L2 runner: every run says that there is no sandbox and why, and failIfUnavailable refuses the commands" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const cases = [_]struct { bwrap: []const u8, strict: bool, why: []const u8 }{
        .{ .bwrap = "/nonexistent/bwrap", .strict = false, .why = "bubblewrap is not installed" },
        .{ .bwrap = "/nonexistent/bwrap", .strict = true, .why = "bubblewrap is not installed" },
        .{ .bwrap = "/bin/false", .strict = false, .why = "bubblewrap is installed and cannot create a sandbox" },
        .{ .bwrap = "/bin/false", .strict = true, .why = "bubblewrap is installed and cannot create a sandbox" },
    };
    for (cases) |case| for ([_][]const []const u8{ &.{}, &.{"--json"} }) |extra| {
        errdefer std.debug.print("{s} strict={} json={}\n", .{ case.bwrap, case.strict, extra.len > 0 });
        var scratch: Scratch = undefined;
        try scratch.init();
        defer scratch.deinit();
        const a = scratch.arena();
        try scratch.tmp.dir.createDirPath(io, "home/.claude");
        try scratch.tmp.dir.writeFile(io, .{ .sub_path = "home/.claude/settings.json", .data = try std.fmt.allocPrint(a, "{{\"sandbox\":{{\"enabled\":true,\"failIfUnavailable\":{}}}}}", .{case.strict}) });
        var server = try harness.MockServer.startCassette(&.{ TOUCH_CALL, QUICK_REPLY }, 0);
        defer server.stop();
        const out = try scratch.run(&.{try std.fmt.allocPrint(a, "METACODES_BWRAP={s}", .{case.bwrap})}, try scratch.promptArgs(server, extra));
        try std.testing.expectEqual(@as(i32, 0), out.exit_code);
        for ([_][]const u8{ if (case.strict) "REFUSED" else "NOT sandboxed", case.why, if (case.strict) "sandbox.enabled" else "failIfUnavailable" }) |part| try std.testing.expect(std.mem.indexOf(u8, out.stderr, part) != null);
        if (extra.len > 0) try std.testing.expect(std.mem.indexOf(u8, out.stdout, "\"sandbox\":\"unavailable\"") != null);
        const made = if (scratch.tmp.dir.access(io, "work/made.txt", .{})) true else |_| false;
        try std.testing.expectEqual(!case.strict, made);
        const told = (server.lastRequest() orelse return error.NoRequestCaptured).body();
        try std.testing.expectEqual(case.strict, std.mem.indexOf(u8, told, case.why) != null);
    };
}
