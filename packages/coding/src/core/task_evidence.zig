const std = @import("std");
const utf8 = @import("metacodes-base").util.utf8;

const MAX_FIELD_BYTES: usize = 600;
const MAX_REVIEW_BYTES: usize = 64 * 1024;

pub const Closure = struct {
    task_id: []const u8,
    subject: []const u8,
    conclusion: []const u8,
    support: ?Support,
    reopening: ?Reopening = null,

    pub const Support = struct { basis: []const u8, evidence: []const u8 };
    pub const Reopening = struct { reason: []const u8, task_id: []const u8 };
};

pub const Log = struct {
    arena: std.heap.ArenaAllocator,
    closures: std.ArrayList(Closure) = .empty,

    pub fn init(gpa: std.mem.Allocator) Log {
        return .{ .arena = .init(gpa) };
    }

    pub fn deinit(self: *Log) void {
        self.arena.deinit();
    }

    pub fn record(self: *Log, closure: Closure) !void {
        const a = self.arena.allocator();
        try self.closures.append(a, .{
            .task_id = try a.dupe(u8, closure.task_id),
            .subject = try a.dupe(u8, closure.subject),
            .conclusion = try a.dupe(u8, closure.conclusion),
            .support = if (closure.support) |support| .{
                .basis = try a.dupe(u8, support.basis),
                .evidence = try a.dupe(u8, support.evidence),
            } else null,
        });
    }

    pub fn latest(self: *const Log, task_id: []const u8) ?*Closure {
        var index = self.closures.items.len;
        while (index > 0) {
            index -= 1;
            const closure = &self.closures.items[index];
            if (std.mem.eql(u8, closure.task_id, task_id)) return closure;
        }
        return null;
    }

    pub fn noteReopened(self: *Log, task_id: []const u8, reason: []const u8, successor_id: []const u8) !void {
        const closure = self.latest(task_id) orelse return;
        const a = self.arena.allocator();
        closure.reopening = .{ .reason = try a.dupe(u8, reason), .task_id = try a.dupe(u8, successor_id) };
    }
};

pub const REVIEW_HEADER =
    "[task review]\n" ++
    "You are about to finish. These are the conclusions you recorded while closing tasks, each with the " ++
    "basis and evidence you gave. Go through them one at a time and check two things: that the conclusion " ++
    "follows from the basis as it is worded, and that your final answer and every file you produced say the " ++
    "same as the conclusion. Counting the items is not a check. Where something differs, correct the " ++
    "deliverable, or reopen the task with overturned_by and close it again. Then give your final answer.\n";

pub fn renderReview(allocator: std.mem.Allocator, closures: []const Closure) !?[]u8 {
    var concluded = false;
    for (closures) |closure| concluded = concluded or (closure.support != null and closure.reopening == null);
    if (!concluded) return null;

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try out.writer.writeAll(REVIEW_HEADER);
    for (closures, 0..) |closure, index| {
        if (out.written().len >= MAX_REVIEW_BYTES) {
            try out.writer.print("\n{d} more closed tasks are not listed here; read them with TaskGet.\n", .{closures.len - index});
            break;
        }
        try renderClosure(&out.writer, closure);
    }
    return try out.toOwnedSlice();
}

fn renderClosure(writer: *std.Io.Writer, closure: Closure) !void {
    const state = if (closure.reopening != null) " (overturned)" else if (closure.support == null) " (dropped)" else "";
    try writer.print("\n{s}{s}: {s}\n", .{ closure.task_id, state, excerpt(closure.subject) });
    try writer.print("  Conclusion: {s}\n", .{excerpt(closure.conclusion)});
    if (closure.support) |support| {
        try writer.print("  Basis: {s}\n", .{excerpt(support.basis)});
        try writer.print("  Evidence: {s}\n", .{excerpt(support.evidence)});
    }
    if (closure.reopening) |reopening| {
        try writer.print("  Overturned by: {s}\n", .{excerpt(reopening.reason)});
        if (!std.mem.eql(u8, reopening.task_id, closure.task_id)) try writer.print("  Continues in: {s}\n", .{reopening.task_id});
    }
}

fn excerpt(text: []const u8) []const u8 {
    return text[0..utf8.prefixEnd(text, MAX_FIELD_BYTES)];
}
