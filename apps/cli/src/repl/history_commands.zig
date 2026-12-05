const std = @import("std");
const sdk = @import("agentcore-sdk");
const Session = @import("../abi_session.zig").Session;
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
    no_change,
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
        wire.COMPACT_NO_CHANGE => .no_change,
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
