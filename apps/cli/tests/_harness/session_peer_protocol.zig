const std = @import("std");

pub const MAX_LINE_BYTES: usize = 256 * 1024;

pub const LockImplementation = enum { current, released_0_18_2 };

pub const SessionChoice = union(enum) {
    new: []const u8,
    saved: []const u8,
};

pub const Roots = struct {
    state_dir: []const u8,
    sessions_dir: []const u8,
    product: []const u8,
    tools: bool = false,
};

pub const SharedCall = enum { session_occupancy, request_handoff, read_messages, list_sessions, rename_session, set_archived, migrate_sessions };

pub const Open = struct {
    roots: Roots,
    workspace: []const u8,
    home: []const u8,
    base_url: []const u8,
    model: []const u8 = "test-model",
    session: SessionChoice,
    sync_gate: bool = false,
};

pub const Command = union(enum) {
    lock: struct { implementation: LockImplementation, dir: []const u8 },
    annotate: struct { at: u64, bytes: []const u8 },
    unlock,
    look: Roots,
    shared: struct { call: SharedCall, request: []const u8 },
    handoff: struct { request: []const u8 },
    open: Open,
    run: struct { text: []const u8 },
    settle,
    close,
    report,
    quit,
};

pub const Holder = union(enum) {
    none,
    unknown,
    process: struct { pid: i64 },
};

pub const Phase = enum { closed, idle, running };

pub const Report = struct {
    phase: Phase,
    holds_lock: bool,
    runs_finished: u64,
};

pub const Reply = union(enum) {
    ready: struct { pid: i64 },
    locked,
    lock_refused: Holder,
    annotated,
    unlocked,
    looking,
    answered: struct { status: u32, json: []const u8 },
    opened,
    open_refused: struct { status: u32, diagnostic: []const u8 },
    started,
    settled: struct { status: u32, stop_reason: u32, diagnostic: []const u8 },
    closed,
    report: Report,
    failed: struct { step: []const u8, cause: []const u8 },
};

pub fn encode(allocator: std.mem.Allocator, value: anytype) error{OutOfMemory}![]u8 {
    const json = try std.json.Stringify.valueAlloc(allocator, value, .{ .escape_unicode = true });
    defer allocator.free(json);
    return std.mem.concat(allocator, u8, &.{ json, "\n" });
}

pub fn decode(comptime T: type, arena: std.mem.Allocator, line: []const u8) !T {
    return std.json.parseFromSliceLeaky(T, arena, std.mem.trimEnd(u8, line, "\r\n"), .{ .allocate = .alloc_always });
}
