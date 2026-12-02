//! L2: per-message runtime configuration on web and daemon messages (#255).
//!
//! `POST /message` (and the UDS `message` op) may carry `model` and
//! `permission_mode`. The session's driver applies them right before the turn
//! that message starts; the journal shows `config_changed` for each given field,
//! then the turn's `user_message`, then the turn. The provider request carries
//! the new model, `/state` reports the new mode, and the login's saved model
//! selection (what `/model` writes) is left alone. A bad `permission_mode` is
//! refused with 400 before anything is queued; a model the provider cannot
//! serve applies neither field, runs no turn and journals `message_rejected`.
//!
//! A real App (temporary HOME, a MockServer provider) under both drivers: the
//! `--web` loop (`web_session.run`) and the daemon driver
//! (`daemon/app_driver.zig` behind a SessionHost, reached over HTTP and UDS).
//!
//! The same drivers write every journal line as wire v1 (#444,
//! doc/WIRE_PROTOCOL.md): a session's whole journal, through a Run with a
//! permission prompt, a command, a refused message and a Run a `/command`
//! planned, parses line by line as `{"v":1,"type":...}` of a known type, and
//! every line of a Run carries that Run's `run_id` (`expectWireJournal`); the
//! SSE stream and the UDS attachment carry exactly the journal's lines.

const std = @import("std");
const core = @import("test_core");
const pnet = @import("platform").net;
fn request(a: std.mem.Allocator, port: u16, method: []const u8, path: []const u8, body: []const u8, until: ?[]const u8) ![]u8 {
    var buf: [1024]u8 = undefined;
    const raw = try std.fmt.bufPrint(&buf, "{s} {s} HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: {d}\r\n\r\n{s}", .{ method, path, body.len, body });
    return roundtrip(a, port, raw, until);
}

/// Send `raw`, read until `until` appears (null: until the server closes),
/// for at most 10 s: each recv waits 500 ms and a timed-out one is retried, so
/// a reply that arrives only when the driver gets to the message is still read.
fn roundtrip(a: std.mem.Allocator, port: u16, raw: []const u8, until: ?[]const u8) ![]u8 {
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
            if (!pnet.recvRetriable()) break; // the 500 ms timeout: keep waiting
            continue;
        }
        try out.appendSlice(a, chunk[0..@intCast(n)]);
        if (until) |u| {
            if (std.mem.indexOf(u8, out.items, u) != null) break;
        }
    }
    return out.toOwnedSlice(a);
}

/// How a journal line's `type` stands in the wire grammar.
const LineClass = enum { core, host, other };

fn classOf(type_name: []const u8) LineClass {
    inline for (std.meta.fields(core.ui_event.CoreEvent)) |field| {
        if (std.mem.eql(u8, field.name, type_name)) return .core;
    }
    inline for (std.meta.fields(core.wire.HostEvent)) |field| {
        if (std.mem.eql(u8, field.name, type_name)) return .host;
    }
    return .other;
}

/// A web/serve journal, in order, against wire v1: each line is one JSON
/// object with `v` 1 and a `type` of the grammar (`wire.isLineType`). A Run's
/// lines - its `user_message`, the kernel events journaled while it runs, its
/// `run_done` - carry its `run_id`, numbered 1, 2, … in order; no other line
/// carries one and no other host line falls inside a Run. These hosts take no
/// trace ID, so no line has one. Returns how many Runs the journal holds.
fn checkWireJournal(a: std.mem.Allocator, lines: []const []const u8, bad_line: *usize) !u64 {
    var open: ?u64 = null;
    var runs: u64 = 0;
    for (lines, 0..) |line, index| {
        bad_line.* = index;
        try checkWireLine(a, line, &open, &runs);
    }
    bad_line.* = lines.len;
    if (open != null) return error.TestRunNeverEnded;
    return runs;
}

fn checkWireLine(a: std.mem.Allocator, line: []const u8, open: *?u64, runs: *u64) !void {
    const parsed = std.json.parseFromSlice(std.json.Value, a, line, .{}) catch return error.TestLineNotJson;
    defer parsed.deinit();
    if (parsed.value != .object) return error.TestLineNotObject;
    const object = parsed.value.object;
    const version = object.get("v") orelse return error.TestUnversionedLine;
    if (version != .integer or version.integer != core.wire.SCHEMA_VERSION) return error.TestWrongVersion;
    const type_value = object.get("type") orelse return error.TestLineWithoutType;
    if (type_value != .string or !core.wire.isLineType(type_value.string)) return error.TestUnknownLineType;
    const type_name = type_value.string;
    if (object.get("trace_id") != null) return error.TestTraceIdWithoutOne;
    switch (classOf(type_name)) {
        .core => if (object.get("run_id")) |value| {
            try enterRun(open, runs, try runIdOf(value));
        } else if (open.* != null) return error.TestRunEventWithoutRunId,
        .host => {
            const data = object.get("data") orelse return error.TestHostLineWithoutData;
            if (data != .object) return error.TestHostLineWithoutData;
            const run_line = std.mem.eql(u8, type_name, "user_message") or std.mem.eql(u8, type_name, "run_done");
            if (!run_line) {
                if (open.* != null) return error.TestHostLineInsideRun;
                return;
            }
            const trace = data.object.get("trace_id") orelse return error.TestHostLineWithoutTraceId;
            if (trace != .null) return error.TestTraceIdWithoutOne;
            try enterRun(open, runs, try runIdOf(data.object.get("run_id") orelse return error.TestHostLineWithoutRunId));
            if (std.mem.eql(u8, type_name, "run_done")) open.* = null;
        },
        // UI request and capability lines belong to no Run.
        .other => if (object.get("run_id") != null) return error.TestRunIdOnRequestLine,
    }
}

/// A line of Run `run_id`: the Run in progress, or the next one, which it
/// opens (a Run a macro started has no `user_message`).
fn enterRun(open: *?u64, runs: *u64, run_id: u64) !void {
    if (open.*) |current| {
        if (run_id != current) return error.TestLineOfAnotherRun;
        return;
    }
    if (run_id != runs.* + 1) return error.TestRunIdOutOfOrder;
    runs.* = run_id;
    open.* = run_id;
}

fn runIdOf(value: std.json.Value) !u64 {
    if (value != .integer or value.integer < 1) return error.TestBadRunId;
    return @intCast(value.integer);
}

test "#444 the journal check refuses an unversioned line, an unknown type and a Run line without its run_id" {
    const a = std.testing.allocator;
    var bad: usize = 0;
    const user1 = "{\"v\":1,\"type\":\"user_message\",\"data\":{\"run_id\":1,\"trace_id\":null,\"text\":\"hi\",\"replaces\":null}}";
    const done1 = "{\"v\":1,\"type\":\"run_done\",\"data\":{\"run_id\":1,\"trace_id\":null,\"stop_reason\":\"end_turn\",\"error_name\":null,\"model_error\":null}}";
    // What the web/serve host wrote before #444.
    try std.testing.expectError(error.TestUnversionedLine, checkWireJournal(a, &.{"{\"user_message\":\"hi\"}"}, &bad));
    try std.testing.expectError(error.TestUnversionedLine, checkWireJournal(a, &.{"{\"session_lifecycle\":{\"created\":\"x\"}}"}, &bad));
    try std.testing.expectError(error.TestUnknownLineType, checkWireJournal(a, &.{"{\"v\":1,\"type\":\"keepalive\"}"}, &bad));
    try std.testing.expectError(error.TestRunEventWithoutRunId, checkWireJournal(a, &.{ user1, "{\"v\":1,\"type\":\"text_chunk\",\"data\":\"x\"}", done1 }, &bad));
    try std.testing.expectError(error.TestHostLineInsideRun, checkWireJournal(a, &.{ user1, "{\"v\":1,\"type\":\"command_result\",\"data\":{\"command\":\"mode\",\"ok\":true,\"error_name\":null,\"message\":null}}", done1 }, &bad));
    try std.testing.expectError(error.TestRunNeverEnded, checkWireJournal(a, &.{user1}, &bad));
    try std.testing.expectError(error.TestRunIdOutOfOrder, checkWireJournal(a, &.{"{\"v\":1,\"type\":\"text_chunk\",\"run_id\":2,\"data\":\"x\"}"}, &bad));
    try std.testing.expectEqual(@as(u64, 1), try checkWireJournal(a, &.{ "{\"v\":1,\"type\":\"stream_done\",\"data\":null}", user1, "{\"v\":1,\"type\":\"text_chunk\",\"run_id\":1,\"data\":\"x\"}", done1 }, &bad));
}
