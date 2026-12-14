//! L2: a frontend's capability frame (doc/WIRE_PROTOCOL.md §2) changes what
//! it is asked. Two Hosts, each driven the way its frontend drives it:
//!
//! - the bundled HTTP surface (`WebServer` + `WebBackend`) over loopback. The
//!   test is the browser: it POSTs the frame, reads `/events` and answers
//!   `/respond`, while a tool asks for custom UIs through
//!   `ToolContext.requestUiCustom`.
//! - `SessionHost`, a real AgentSession against a MockServer provider:
//!   AskUserQuestion and a Write permission prompt, routed by the frame the
//!   Host handed to `HostedSession.declareCapabilities`.
//!
//! Every request is shown both ways: announced and answered while the
//! frontend renders it (or never declared), and `ui_request_unavailable`
//! with no announcement, no round trip and the tool's own fallback once the
//! declaration leaves it out. The tool results the provider receives are
//! checked word for word: a request the frontend cannot render reads as
//! that, never as the user's refusal, and a real refusal keeps its wording.

const std = @import("std");
const cc = @import("cc");
const native = @import("../helpers/web_native.zig");
const core = @import("test_core");
const pnet = @import("platform").net;

const EventJournal = core.event_journal.EventJournal;
const WebBackend = cc.web_backend.WebBackend;
const WebServer = cc.web_server.WebServer;

// ── journal helpers ──────────────────────────────────────────────────────────

/// Waits until `needle` occurs in at least `count` journal lines.
fn waitFor(journal: *EventJournal, needle: []const u8, count: usize) !void {
    var waited: u64 = 0;
    while (waited < 10_000) : (waited += 20) {
        if (try countLines(journal, needle) >= count) return;
        core.util_time.sleepMs(20);
    }
    std.debug.print("journal never showed {d}x {s}\n", .{ count, needle });
    return error.JournalTimeout;
}

fn countLines(journal: *EventJournal, needle: []const u8) !usize {
    const a = std.testing.allocator;
    const lines = (try journal.waitSince(a, 0, 1)) orelse return 0;
    defer {
        for (lines) |line| a.free(line);
        a.free(lines);
    }
    var seen: usize = 0;
    for (lines) |line| {
        if (std.mem.indexOf(u8, line, needle) != null) seen += 1;
    }
    return seen;
}

/// The id of the newest `ui_request` line.
fn newestRequestId(journal: *EventJournal) !u64 {
    const a = std.testing.allocator;
    const lines = (try journal.waitSince(a, 0, 1)) orelse return error.NoRequest;
    defer {
        for (lines) |line| a.free(line);
        a.free(lines);
    }
    const key = "\"type\":\"ui_request\",\"id\":";
    var id: ?u64 = null;
    for (lines) |line| {
        const at = std.mem.indexOf(u8, line, key) orelse continue;
        const rest = line[at + key.len ..];
        id = try std.fmt.parseInt(u64, rest[0 .. std.mem.indexOfScalar(u8, rest, ',') orelse continue], 10);
    }
    return id orelse error.NoRequest;
}

// ── the HTTP surface ─────────────────────────────────────────────────────────

fn request(a: std.mem.Allocator, port: u16, method: []const u8, path: []const u8, body: []const u8, until: ?[]const u8) ![]u8 {
    const raw = try std.fmt.allocPrint(a, "{s} {s} HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: {d}\r\n\r\n{s}", .{ method, path, body.len, body });
    defer a.free(raw);
    const deadline = core.util_time.nowMs() + 10_000;
    const conn = pnet.connectLoopback(port) catch return error.ConnectFailed;
    defer pnet.closeSocket(conn);
    pnet.setRecvTimeoutMs(conn, 500);
    var pos: usize = 0;
    while (pos < raw.len) {
        const n = pnet.send(conn, raw[pos..]);
        if (n > 0) {
            pos += @intCast(n);
        } else if (n == 0 or !pnet.recvRetriable() or core.util_time.nowMs() > deadline) {
            return error.WriteFailed;
        }
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var chunk: [4096]u8 = undefined;
    while (core.util_time.nowMs() <= deadline) {
        const n = pnet.recv(conn, &chunk);
        if (n == 0) break;
        if (n < 0) {
            if (!pnet.recvRetriable()) break;
            continue;
        }
        try out.appendSlice(a, chunk[0..@intCast(n)]);
        if (until) |u| {
            if (std.mem.indexOf(u8, out.items, u) != null) break;
        }
    }
    return out.toOwnedSlice(a);
}

fn responseBody(resp: []const u8) []const u8 {
    const sep = std.mem.indexOf(u8, resp, "\r\n\r\n") orelse return "";
    return resp[sep + 4 ..];
}

const NoState = struct {
    fn state(_: *anyopaque, allocator: std.mem.Allocator) anyerror![]u8 {
        return allocator.dupe(u8, "{}");
    }
};

/// A tool asking for a custom UI on its own thread, as a tool does: the call
/// blocks until the frontend answers.
const CustomAsk = struct {
    requester: core.ui_request.UiRequester,
    kind: []const u8,
    thread: std.Thread = undefined,
    answer: ?[]u8 = null,
    failure: ?anyerror = null,

    fn start(self: *CustomAsk) !void {
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    fn run(self: *CustomAsk) void {
        self.answer = ask(self.requester, self.kind) catch |err| {
            self.failure = err;
            return;
        };
    }

    fn join(self: *CustomAsk) ![]u8 {
        self.thread.join();
        if (self.failure) |err| return err;
        return self.answer.?;
    }
};

/// `ToolContext.requestUiCustom` through `requester`; the answer is
/// testing.allocator's.
fn ask(requester: core.ui_request.UiRequester, kind: []const u8) ![]u8 {
    return askReporting(requester, kind, null);
}

/// `ask`, also handing back (testing.allocator's) the error detail the model
/// would read when the request fails.
fn askReporting(requester: core.ui_request.UiRequester, kind: []const u8, detail_out: ?*?[]u8) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var detail: ?[]const u8 = null;
    const ctx = core.tool_context.ToolContext{ .allocator = arena.allocator(), .ui_requester = requester, .error_detail = &detail };
    const answer = ctx.requestUiCustom(arena.allocator(), kind, "{\"clips\":[1,2]}") catch |err| {
        if (detail_out) |out| out.* = if (detail) |text| try std.testing.allocator.dupe(u8, text) else null;
        return err;
    };
    return std.testing.allocator.dupe(u8, answer);
}

/// Aborts `signal` after 5 s unless stopped first, so a request that should
/// have been answered at once but was announced fails instead of hanging.
const Watchdog = struct {
    signal: *core.util_abort.AbortSignal,
    done: std.atomic.Value(bool) = .init(false),
    thread: std.Thread = undefined,

    fn start(self: *Watchdog) !void {
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    fn run(self: *Watchdog) void {
        var waited: u64 = 0;
        while (waited < 5_000 and !self.done.load(.acquire)) : (waited += 20) core.util_time.sleepMs(20);
        if (!self.done.load(.acquire)) self.signal.abort(.user_interrupt);
    }

    fn stop(self: *Watchdog) void {
        self.done.store(true, .release);
        self.thread.join();
    }
};

test "L2 web: custom kinds reach the frontend only as declared, by exact version; a refused frame changes nothing" {
    const a = std.testing.allocator;
    var journal = EventJournal.init(a);
    defer journal.deinit();
    var wb = WebBackend.init(a, &journal);
    defer wb.deinit();
    var signal = core.util_abort.AbortSignal.init();
    wb.abort = &signal;
    var inbox = cc.web_submission.SubmissionQueue.init(a);
    defer inbox.deinit();
    var dummy: u8 = 0;
    const server = try WebServer.start(a, .{ .version = "0.0.0-test" }, .{
        .journal = &journal,
        .web_backend = &wb,
        .inbox = &inbox,
        .abort = &signal,
        .state_ctx = @ptrCast(&dummy),
        .state_fn = &NoState.state,
    });
    defer server.stop();
    const port = server.port;

    // Undeclared: the frontend receives every kind, the unversioned one too,
    // exactly as before the exchange existed.
    var legacy = CustomAsk{ .requester = native.requester(&wb), .kind = "video_timeline" };
    try legacy.start();
    try waitFor(&journal, "\"kind\":\"custom\",\"request\":{\"kind\":\"video_timeline\"", 1);
    const legacy_id = try newestRequestId(&journal);
    var legacy_body: [96]u8 = undefined;
    const legacy_reply = try request(a, port, "POST", "/respond", try std.fmt.bufPrint(&legacy_body, "{{\"id\":{d},\"result\":{{\"cut\":[0,4]}}}}", .{legacy_id}), null);
    defer a.free(legacy_reply);
    try std.testing.expect(std.mem.indexOf(u8, legacy_reply, "200 OK") != null);
    const legacy_answer = try legacy.join();
    defer a.free(legacy_answer);
    try std.testing.expectEqualStrings("{\"cut\":[0,4]}", legacy_answer);

    // A frame of another version is refused with this core's version and
    // installs nothing.
    const refused = try request(a, port, "POST", "/capabilities", "{\"v\":2,\"type\":\"capabilities\",\"ui_requests\":[]}", null);
    defer a.free(refused);
    try std.testing.expect(std.mem.indexOf(u8, refused, "400 Bad Request") != null);
    try std.testing.expectEqualStrings("{\"v\":1,\"type\":\"capabilities_refused\",\"reason\":\"SchemaVersionMismatch\"}", responseBody(refused));
    try std.testing.expectEqual(@as(?[]u8, null), try wb.acceptedCapabilities(a));
    try std.testing.expectEqual(@as(usize, 0), try countLines(&journal, "capabilities_accepted"));

    // The frontend renders permission prompts and video_timeline@1 only.
    const frame = "{\"v\":1,\"type\":\"capabilities\",\"ui_requests\":[\"permission\"],\"custom\":[\"video_timeline@1\"],\"events\":[\"text_chunk\"]}";
    const accepted = try request(a, port, "POST", "/capabilities", frame, null);
    defer a.free(accepted);
    try std.testing.expect(std.mem.indexOf(u8, accepted, "200 OK") != null);
    const ack = "{\"v\":1,\"type\":\"capabilities_accepted\",\"ui_requests\":[\"permission\"],\"custom\":[\"video_timeline@1\"],\"events\":[\"text_chunk\"],\"ignored\":{\"ui_requests\":[],\"events\":[]}}";
    try std.testing.expectEqualStrings(ack, responseBody(accepted));
    try std.testing.expectEqual(@as(usize, 1), try countLines(&journal, ack));
    const in_force = (try wb.acceptedCapabilities(a)).?;
    defer a.free(in_force);
    try std.testing.expectEqualStrings(ack, in_force);
    // The SSE stream a reconnecting frontend replays shows the declaration.
    const replay = try request(a, port, "GET", "/events?since=0", "", "capabilities_accepted");
    defer a.free(replay);
    try std.testing.expect(std.mem.indexOf(u8, replay, ack) != null);

    // Another major and an unversioned kind: no announcement, no wait, the
    // tool's fallback at once.
    var watchdog = Watchdog{ .signal = &signal };
    try watchdog.start();
    var other_major_detail: ?[]u8 = null;
    defer if (other_major_detail) |text| a.free(text);
    const other_major = askReporting(native.requester(&wb), "video_timeline@2", &other_major_detail);
    const unversioned = ask(native.requester(&wb), "video_timeline");
    watchdog.stop();
    try std.testing.expectError(error.CustomUiUnsupported, other_major);
    try std.testing.expectError(error.CustomUiUnsupported, unversioned);
    // What the model reads if the tool does not recover: the frontend, not
    // the user, is why nothing appeared.
    try std.testing.expectEqualStrings(
        "The custom UI 'video_timeline@2' was not shown: the frontend connected to this session did not declare that it renders this kind. This is not a decision by the user.",
        other_major_detail.?,
    );
    try std.testing.expect(!signal.isAborted());
    try std.testing.expectEqual(@as(usize, 1), try countLines(&journal, "{\"v\":1,\"type\":\"ui_request_unavailable\",\"kind\":\"custom\",\"custom_kind\":\"video_timeline@2\",\"reason\":\"custom_kind_not_declared\"}"));
    try std.testing.expectEqual(@as(usize, 1), try countLines(&journal, "{\"v\":1,\"type\":\"ui_request_unavailable\",\"kind\":\"custom\",\"custom_kind\":\"video_timeline\",\"reason\":\"custom_kind_unversioned\"}"));
    try std.testing.expectEqual(@as(usize, 1), try countLines(&journal, "\"type\":\"ui_request\","));
    try std.testing.expectEqual(@as(u64, 0), wb.pendingId());

    // The declared kind is announced, takes a later id and is answered.
    var declared = CustomAsk{ .requester = native.requester(&wb), .kind = "video_timeline@1" };
    try declared.start();
    try waitFor(&journal, "\"kind\":\"custom\",\"request\":{\"kind\":\"video_timeline@1\"", 1);
    const declared_id = try newestRequestId(&journal);
    try std.testing.expect(declared_id > legacy_id);
    const replacement = try wb.declareCapabilities("{\"v\":1,\"type\":\"capabilities\",\"ui_requests\":[]}");
    defer a.free(replacement);
    var declared_body: [96]u8 = undefined;
    const reply = try request(a, port, "POST", "/respond", try std.fmt.bufPrint(&declared_body, "{{\"id\":{d},\"result\":{{\"cut\":[1,3]}}}}", .{declared_id}), null);
    defer a.free(reply);
    try std.testing.expect(std.mem.indexOf(u8, reply, "200 OK") != null);
    const answer = try declared.join();
    defer a.free(answer);
    try std.testing.expectEqualStrings("{\"cut\":[1,3]}", answer);
    try std.testing.expectError(error.SchemaVersionMismatch, wb.declareCapabilities("{\"v\":2,\"type\":\"capabilities\"}"));
    const current = (try wb.acceptedCapabilities(a)).?;
    defer a.free(current);
    try std.testing.expectEqualStrings(replacement, current);
    try std.testing.expectEqual(@as(usize, 2), try countLines(&journal, "\"type\":\"ui_request\","));
}

// ── SessionHost ──────────────────────────────────────────────────────────────
