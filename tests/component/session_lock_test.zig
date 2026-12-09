const std = @import("std");
const builtin = @import("builtin");
const pfs = @import("platform").fs;
const harness = @import("harness");
const cc = @import("test_core");

const SessionHost = cc.session_host.SessionHost;
const EventJournal = cc.event_journal.EventJournal;

fn textSse(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator, "data: {{\"type\":\"message_start\",\"message\":{{\"id\":\"msg_t\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{{\"input_tokens\":1,\"output_tokens\":1}}}}}}\n\n" ++
        "data: {{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{{\"type\":\"text\",\"text\":\"\"}}}}\n\n" ++
        "data: {{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{{\"type\":\"text_delta\",\"text\":\"{s}\"}}}}\n\n" ++
        "data: {{\"type\":\"content_block_stop\",\"index\":0}}\n\n" ++
        "data: {{\"type\":\"message_delta\",\"delta\":{{\"stop_reason\":\"end_turn\"}},\"usage\":{{\"output_tokens\":1}}}}\n\n" ++
        "data: {{\"type\":\"message_stop\"}}\n\n", .{text});
}

fn subdir(tmp: *std.testing.TmpDir, name: []const u8, buffer: []u8) ![]const u8 {
    try tmp.dir.createDirPath(std.testing.io, name);
    var sub = try tmp.dir.openDir(std.testing.io, name, .{});
    defer sub.close(std.testing.io);
    const len = try sub.realPath(std.testing.io, buffer);
    return buffer[0..len];
}

fn waitFor(journal: *EventJournal, needle: []const u8, count: usize) !void {
    const a = std.testing.allocator;
    var waited: u64 = 0;
    while (waited < 10_000) : (waited += 20) {
        var seen: usize = 0;
        if (try journal.waitSince(a, 0, 20)) |lines| {
            defer {
                for (lines) |line| a.free(line);
                a.free(lines);
            }
            for (lines) |line| {
                if (std.mem.indexOf(u8, line, needle) != null) seen += 1;
            }
        }
        if (seen >= count) return;
        std.Io.sleep(std.testing.io, .fromMilliseconds(20), .awake) catch {};
    }
    return error.JournalTimeout;
}

test "L2 SessionHost enforces cross-host exclusive session occupancy while idle and releases on close" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ws_buf: [std.fs.max_path_bytes]u8 = undefined;
    const workspace = try subdir(&tmp, "workspace", &ws_buf);
    var home_buf: [std.fs.max_path_bytes]u8 = undefined;
    const home = try subdir(&tmp, "home", &home_buf);
    var state_buf: [std.fs.max_path_bytes]u8 = undefined;
    const state = try subdir(&tmp, "state", &state_buf);

    const first = try textSse(a, "albatross stored");
    defer a.free(first);
    const second = try textSse(a, "it was albatross");
    defer a.free(second);
    const bodies = [_][]const u8{ first, second };
    var server = try harness.MockServer.startCassette(&bodies, 0);
    defer server.stop();
    const url = try server.urlOwned(a);
    defer a.free(url);

    const config: cc.agent_session.SessionConfig = .{
        .provider_kind = .anthropic,
        .api_key = "test-key",
        .model = "test-model",
        .base_url = url,
        .permission_mode = .default,
        .workspace = .{ .root = workspace, .home = home, .state_root = state },
        .allowed_tools = &.{},
    };

    const rt1 = try cc.agent_session.AgentRuntime.create(a, .{ .builtin_tools = &.{} });
    defer rt1.destroy() catch unreachable;
    var host1 = SessionHost.init(a, rt1, .{});
    defer host1.deinit();

    const rt2 = try cc.agent_session.AgentRuntime.create(a, .{ .builtin_tools = &.{} });
    defer rt2.destroy() catch unreachable;
    var host2 = SessionHost.init(a, rt2, .{});
    defer host2.deinit();

    var hosted: ?*cc.session_host.HostedSession = try host1.open(.{ .config = config });
    const id = hosted.?.id;
    defer if (hosted) |h| {
        host1.release(h);
        host1.close(id) catch {};
    };
    try hosted.?.submit(.{ .text = "remember albatross" });
    try waitFor(&hosted.?.journal, "\"type\":\"run_done\"", 1);
    var snap = try hosted.?.snapshot(a);
    defer snap.deinit(a);
    try std.testing.expectEqual(cc.session_host.Phase.idle, snap.phase);

    try std.testing.expectError(
        error.SessionAlreadyOpen,
        host2.open(.{ .config = config, .id = id, .mode = .@"resume" }),
    );
    try std.testing.expect(host2.acquire(id) == null);

    const listed = try cc.transcript.listSessions(workspace, .{ .path = state }, a);
    defer cc.transcript.freeSessionList(listed, a);
    try std.testing.expectEqual(@as(usize, 1), listed.len);
    try std.testing.expectEqualStrings(id.asSlice(), listed[0].id);

    var conv = cc.conversation.Conversation.init(a);
    defer conv.deinit();
    try cc.transcript.loadTranscript(&conv, listed[0].path, a);
    try std.testing.expectEqual(@as(usize, 2), conv.len());

    try std.testing.expectError(
        error.SessionOpen,
        cc.transcript.deleteSession(a, .{ .path = state }, workspace, id),
    );
    var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const transcript_path = try std.fmt.bufPrintZ(&path_buf, "{s}/transcript.jsonl", .{listed[0].path});
    try std.testing.expect(pfs.exists(transcript_path.ptr));

    host1.release(hosted.?);
    hosted = null;
    try host1.close(id);

    var resumed: ?*cc.session_host.HostedSession = try host2.open(.{ .config = config, .id = id, .mode = .@"resume" });
    defer if (resumed) |r| {
        host2.release(r);
        host2.close(id) catch {};
    };
    try resumed.?.submit(.{ .text = "what word" });
    try waitFor(&resumed.?.journal, "\"type\":\"run_done\"", 1);
    const body = (server.lastRequest() orelse return error.NoRequestCaptured).body();
    try std.testing.expect(std.mem.indexOf(u8, body, "remember albatross") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "albatross stored") != null);

    host2.release(resumed.?);
    resumed = null;
    try host2.close(id);
    try cc.transcript.deleteSession(a, .{ .path = state }, workspace, id);
}

test "L2 SessionLock fd is not inherited by child processes across release" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const session_dir = try subdir(&tmp, "session", &dir_buf);

    var lock = try cc.session_lock.SessionLock.acquire(session_dir);
    defer lock.release();

    const child = try std.process.spawn(std.testing.io, .{
        .argv = &.{ "/bin/sleep", "30" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    const pid = child.id.?;
    defer {
        std.posix.kill(pid, .KILL) catch {};
        var status: c_int = 0;
        _ = std.c.waitpid(pid, &status, 0);
    }

    lock.release();

    var status: c_int = 0;
    try std.testing.expectEqual(@as(std.c.pid_t, 0), std.c.waitpid(pid, &status, std.c.W.NOHANG));

    var reacquired = try cc.session_lock.SessionLock.acquire(session_dir);
    defer reacquired.release();
    try std.testing.expect(reacquired.isHeld());
}

test "L2 a session can reopen while a forked child still holds the pre-exec descriptor" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try subdir(&tmp, "session", &dir_buf);
    var writer = try cc.session_lock.SessionLock.acquire(dir);
    defer writer.release();
    var gate: [2]c_int = undefined;
    if (std.c.pipe(&gate) != 0) return error.PipeFailed;
    defer _ = pfs.close(gate[0]);

    const pid = std.c.fork();
    if (pid == 0) {
        _ = pfs.close(gate[1]);
        var byte: [1]u8 = undefined;
        while (pfs.read(gate[0], &byte) < 0 and pfs.lastErrnoIs(.INTR)) {}
        std.c._exit(0);
    }
    defer {
        _ = pfs.close(gate[1]);
        if (pid > 0) {
            var status: c_int = 0;
            while (std.c.waitpid(pid, &status, 0) < 0 and pfs.lastErrnoIs(.INTR)) {}
        }
    }
    if (pid < 0) return error.ForkFailed;

    try std.testing.expectError(error.SessionAlreadyOpen, cc.session_lock.SessionLock.acquire(dir));
    writer.release();
    var reopened = try cc.session_lock.SessionLock.acquire(dir);
    defer reopened.release();
}
