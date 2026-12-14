const std = @import("std");
const sync = @import("platform").sync;
const agent_tree = @import("tui/widget/agent_tree.zig");
const Theme = @import("tui/theme.zig").Theme;
const sdk = @import("agentcore-sdk");

pub const Snapshot = sdk.protocol.TeamworkSnapshot;

fn terminal(phase: []const u8) bool {
    for ([_][]const u8{ "done", "failed", "budget_exhausted", "cancelled" }) |name| {
        if (std.mem.eql(u8, phase, name)) return true;
    }
    return false;
}

pub const Board = struct {
    gpa: std.mem.Allocator,
    mutex: sync.Mutex = .{},
    revision: std.atomic.Value(u64) = .init(0),
    held: ?sdk.protocol.ParsedCoreEvent = null,

    fn snapshot(event: sdk.protocol.ParsedCoreEvent) ?Snapshot {
        if (event.value != .known) return null;
        return switch (event.value.known) {
            .teamwork_snapshot => |initial| initial,
            .teamwork_event => |change| change.snapshot,
            else => null,
        };
    }

    pub fn init(gpa: std.mem.Allocator) Board {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *Board) void {
        if (self.held) |held| held.deinit();
        self.* = undefined;
    }

    pub fn observe(self: *Board, bytes: []const u8) sdk.protocol.DecodeError!void {
        const event = try sdk.protocol.decodeCoreEvent(self.gpa, bytes);
        errdefer event.deinit();
        if (snapshot(event) == null) return error.InvalidPayload;
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.held) |old| old.deinit();
        self.held = event;
        _ = self.revision.fetchAdd(1, .release);
    }

    pub fn clear(self: *Board) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.held) |held| held.deinit();
        self.held = null;
        _ = self.revision.fetchAdd(1, .release);
    }

    pub fn hasTerminalSnapshot(self: *Board) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        return terminal(snapshot(self.held orelse return false).?.phase);
    }

    pub fn currentRevision(self: *const Board) u64 {
        return self.revision.load(.acquire);
    }

    pub fn render(self: *Board, gpa: std.mem.Allocator, theme: Theme, max_cols: ?usize, hide_finished: bool) !?[]u8 {
        self.mutex.lock();
        defer self.mutex.unlock();
        const view = snapshot(self.held orelse return null).?;
        if (hide_finished and terminal(view.phase)) return null;
        return try agent_tree.renderTeamwork(gpa, theme, view, max_cols);
    }
};

const testing = std.testing;

test "the board keeps an owned copy and counts revisions" {
    var board = Board.init(testing.allocator);
    defer board.deinit();
    try testing.expect(board.held == null);
    var goal = "Add feature.txt".*;
    const Seat = std.meta.Elem(@FieldType(Snapshot, "seats"));
    var seats = [_]Seat{
        .{ .id = "implementer-1", .role = "implementer", .harness = "metacodes", .status = "done" },
        .{ .id = "reviewer-1", .role = "reviewer", .harness = "claude_code", .status = "working" },
        .{ .id = "implementer-2", .role = "implementer", .harness = "metacodes", .status = "queued" },
    };
    const original: Snapshot = .{
        .run_id = "run-7",
        .goal = &goal,
        .phase = "reviewing",
        .done = 1,
        .total = 3,
        .seats = &seats,
        .budget = .{ .cap_usd = 5, .spent_usd = 0.5 },
        .audit = .{ .used = 0, .max = 2, .last = null },
        .candidates = &.{},
    };
    const bytes = try std.json.Stringify.valueAlloc(testing.allocator, sdk.CoreEvent{ .teamwork_event = .{
        .change = .{ .kind = "seat", .seat = seats[1].id, .from = "queued", .to = "working" },
        .snapshot = original,
    } }, .{});
    try board.observe(bytes);
    testing.allocator.free(bytes);
    seats[1].status = "failed";
    goal[0] = 'X';
    const snapshot = Board.snapshot(board.held.?).?;
    try testing.expectEqual(@as(u64, 1), board.currentRevision());
    try testing.expectEqualStrings("Add feature.txt", snapshot.goal);
    try testing.expectEqualStrings("working", snapshot.seats[1].status);
    try testing.expectEqual(@as(u32, 1), snapshot.done);
    board.clear();
    try testing.expect(board.held == null);
    try testing.expectEqual(@as(u64, 2), board.currentRevision());
}
