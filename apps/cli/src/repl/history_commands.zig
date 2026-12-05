const std = @import("std");
const sdk = @import("agentcore-sdk");
const abi_session = @import("../abi_session.zig");
const Session = abi_session.Session;
const wire = sdk.types;

pub const edit_usage = "usage: /edit <message number> <new text> (`/edit` alone lists the messages you can edit)";

pub const EditError = error{ MissingEditText, InvalidPosition, PositionOutOfRange, NotUserMessage, PositionCompacted, Busy, Refused, OutOfMemory };

pub const Edit = struct {
    position: u64,
    text: []const u8,

    pub fn parse(args: []const u8) EditError!Edit {
        const trimmed = std.mem.trim(u8, args, " \t\r\n");
        const split = std.mem.indexOfAny(u8, trimmed, " \t\r\n") orelse return error.MissingEditText;
        const text = std.mem.trim(u8, trimmed[split..], " \t\r\n");
        if (text.len == 0) return error.MissingEditText;
        const position = std.fmt.parseInt(u64, trimmed[0..split], 10) catch return error.InvalidPosition;
        if (position == 0) return error.InvalidPosition;
        return .{ .position = position, .text = text };
    }
};

pub fn editRefusal(err: EditError) []const u8 {
    return switch (err) {
        error.MissingEditText => edit_usage,
        error.InvalidPosition => "edit refused: the message number must be a positive whole number (InvalidPosition)",
        error.PositionOutOfRange => "edit refused: there is no message at that position (PositionOutOfRange)",
        error.NotUserMessage => "edit refused: that message is not one you wrote; only your own messages can be edited (NotUserMessage)",
        error.PositionCompacted => "edit refused: that message was compacted into a summary, so the context before it cannot be reconstructed (PositionCompacted)",
        error.Busy => "edit refused: the session is busy (Busy)",
        error.Refused => "edit refused by the session (Refused)",
        error.OutOfMemory => "edit refused: out of memory (OutOfMemory)",
    };
}

pub fn rewind(session: *Session, position: u64) EditError!void {
    var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
    defer session.api.bufferRelease()(&diagnostic);
    const status = session.api.sessionControl().rewindToUserMessage()(session.handle, position, &diagnostic);
    switch (status) {
        wire.STATUS_OK => {},
        wire.STATUS_MESSAGE_POSITION_OUT_OF_RANGE => return error.PositionOutOfRange,
        wire.STATUS_NOT_USER_MESSAGE => return error.NotUserMessage,
        wire.STATUS_MESSAGE_POSITION_COMPACTED => return error.PositionCompacted,
        wire.STATUS_BUSY => return error.Busy,
        wire.STATUS_OUT_OF_MEMORY => return error.OutOfMemory,
        else => return error.Refused,
    }
    session.refresh() catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Busy => error.Busy,
        else => error.Refused,
    };
}

pub const Compacted = union(enum) {
    compacted: struct { before_tokens: u64, after_tokens: u64 },
    no_change: abi_session.ContextReading,
    degraded,
    aborted,
};

pub const CompactError = error{ OutOfMemory, Busy, Refused, InvalidResult };

pub fn compact(session: *Session, operation_id: u64) CompactError!Compacted {
    const result = session.compact(operation_id) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Busy => error.Busy,
        else => error.Refused,
    };
    session.refresh() catch {};
    return switch (result.outcome_code) {
        wire.COMPACT_COMPACTED => .{ .compacted = .{ .before_tokens = result.before_context_tokens, .after_tokens = result.after_context_tokens } },
        wire.COMPACT_NO_CHANGE => .{ .no_change = .{
            .estimated_tokens = result.before_context_tokens,
            .window_tokens = result.window_tokens,
            .manual_compact_threshold = result.manual_compact_threshold,
        } },
        wire.COMPACT_DEGRADED => .degraded,
        wire.COMPACT_ABORTED => .aborted,
        else => error.InvalidResult,
    };
}

pub const Compaction = struct {
    session: *Session,
    operation_id: u64,
    outcome: CompactError!Compacted = error.Refused,
    done: std.atomic.Value(bool) = .init(false),

    pub fn begin(session: *Session) Compaction {
        return .{ .session = session, .operation_id = session.last_compact_id +| 1 };
    }

    pub fn run(self: *Compaction) void {
        self.outcome = compact(self.session, self.operation_id);
        self.done.store(true, .release);
    }

    pub fn finished(self: *const Compaction) bool {
        return self.done.load(.acquire);
    }

    pub fn abort(self: *Compaction) void {
        self.session.abortCompact(self.operation_id);
    }
};

pub fn writeNoChange(w: *std.Io.Writer, messages: u64, reading: abi_session.ContextReading) std.Io.Writer.Error!void {
    if (messages == 0) return w.writeAll("Nothing to compact: 0 messages.\n");
    if (reading.estimated_tokens > reading.manual_compact_threshold) return w.print("Nothing to compact: {d} messages, too few to compact.\n", .{messages});
    var used_buf: [16]u8 = undefined;
    var window_buf: [16]u8 = undefined;
    var threshold_buf: [16]u8 = undefined;
    try w.print("Nothing to compact: {d} messages use about {s} of {s} tokens, and /compact acts past {s}. Nearer the limit, metacodes compacts on its own and keeps a summary.\n", .{
        messages,
        approxTokens(&used_buf, reading.estimated_tokens),
        approxTokens(&window_buf, reading.window_tokens),
        approxTokens(&threshold_buf, reading.manual_compact_threshold),
    });
}

pub fn writeContextLine(w: *std.Io.Writer, reading: abi_session.ContextReading) std.Io.Writer.Error!void {
    var used_buf: [16]u8 = undefined;
    var window_buf: [16]u8 = undefined;
    const window = reading.window_tokens;
    try w.print("  Context:     about {s} of {s} tokens ({d}%)\n", .{
        approxTokens(&used_buf, reading.estimated_tokens),
        approxTokens(&window_buf, window),
        if (window == 0) 0 else @min(100, reading.estimated_tokens * 100 / window),
    });
}

fn approxTokens(buf: []u8, tokens: u64) []const u8 {
    if (tokens >= 1_000_000) return std.fmt.bufPrint(buf, "{d:.1}M", .{@as(f64, @floatFromInt(tokens)) / 1_000_000.0}) catch "?";
    if (tokens >= 1_000) return std.fmt.bufPrint(buf, "{d:.1}K", .{@as(f64, @floatFromInt(tokens)) / 1_000.0}) catch "?";
    return std.fmt.bufPrint(buf, "{d}", .{tokens}) catch "?";
}
