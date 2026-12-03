const std = @import("std");
const sync = @import("metacodes-internal").platform.sync;
const progress = @import("metacodes-internal").teamwork.progress;

pub const Board = struct {
    gpa: std.mem.Allocator,
    mutex: sync.Mutex = .{},
    revision: std.atomic.Value(u64) = .init(0),
    held: ?progress.Snapshot = null,

    pub const Copy = struct {
        gpa: std.mem.Allocator,
        held: progress.Snapshot,

        pub fn snapshot(self: *const Copy) progress.Snapshot {
            return self.held;
        }

        pub fn deinit(self: *Copy) void {
            freeSnapshot(self.gpa, self.held);
            self.* = undefined;
        }
    };

    pub fn init(gpa: std.mem.Allocator) Board {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *Board) void {
        if (self.held) |held| freeSnapshot(self.gpa, held);
        self.* = undefined;
    }

    pub fn display(self: *Board) progress.Display {
        return .{ .observer = .{ .ctx = self, .notifyFn = onEvent }, .ctx = self, .showFn = show };
    }

    fn onEvent(ctx: *anyopaque, event: *const progress.Event) void {
        const self: *Board = @ptrCast(@alignCast(ctx));
        self.publish(event.snapshot) catch {};
    }

    fn show(ctx: *anyopaque, snapshot: progress.Snapshot) error{OutOfMemory}!void {
        const self: *Board = @ptrCast(@alignCast(ctx));
        return self.publish(snapshot);
    }

    pub fn publish(self: *Board, snapshot: progress.Snapshot) error{OutOfMemory}!void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.held) |held| freeSnapshot(self.gpa, held);
        self.held = null;
        self.held = try dupeSnapshot(self.gpa, snapshot);
        _ = self.revision.fetchAdd(1, .release);
    }

    pub fn clear(self: *Board) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.held) |held| freeSnapshot(self.gpa, held);
        self.held = null;
        _ = self.revision.fetchAdd(1, .release);
    }

    pub fn currentRevision(self: *const Board) u64 {
        return self.revision.load(.acquire);
    }

    pub fn read(self: *Board, gpa: std.mem.Allocator) error{OutOfMemory}!?Copy {
        self.mutex.lock();
        defer self.mutex.unlock();
        const held = self.held orelse return null;
        return .{ .gpa = gpa, .held = try dupeSnapshot(gpa, held) };
    }
};

fn dupeSnapshot(gpa: std.mem.Allocator, snapshot: progress.Snapshot) error{OutOfMemory}!progress.Snapshot {
    const goal = try gpa.dupe(u8, snapshot.goal);
    errdefer gpa.free(goal);
    const seats = try gpa.dupe(@TypeOf(snapshot.seats[0]), snapshot.seats);
    errdefer gpa.free(seats);
    const candidates = try gpa.dupe(@TypeOf(snapshot.candidates[0]), snapshot.candidates);
    var copy = snapshot;
    copy.goal = goal;
    copy.seats = seats;
    copy.candidates = candidates;
    return copy;
}

fn freeSnapshot(gpa: std.mem.Allocator, snapshot: progress.Snapshot) void {
    gpa.free(snapshot.goal);
    gpa.free(snapshot.seats);
    gpa.free(snapshot.candidates);
}

const testing = std.testing;

test "the board keeps an owned copy and counts revisions" {
    const types = @import("metacodes-internal").teamwork.types;
    var board = Board.init(testing.allocator);
    defer board.deinit();
    try testing.expect((try board.read(testing.allocator)) == null);
    var seats = [_]@import("metacodes-internal").teamwork.runtime.SeatSnapshot{
        .{ .id = types.seatIdFor(.implementer, 1), .role = .implementer, .harness = .metacodes, .status = .done },
        .{ .id = types.seatIdFor(.reviewer, 1), .role = .reviewer, .harness = .claude_code, .status = .working },
        .{ .id = types.seatIdFor(.implementer, 2), .role = .implementer, .harness = .claude_code, .status = .queued },
    };
    var goal = "Add feature.txt".*;
    const snapshot: progress.Snapshot = .{
        .run_id = types.RunId.parse("run-7") catch unreachable,
        .goal = &goal,
        .phase = .reviewing,
        .seats = &seats,
        .budget = .{ .cap_usd = 5, .spent_usd = 0.5, .remaining_usd = 4.5, .charges = 1 },
        .audit = .{ .used = 0, .last = null },
    };
    const event: progress.Event = .{ .change = .{ .seat = .{ .id = seats[1].id, .from = .queued, .to = .working } }, .snapshot = snapshot };
    board.display().observer.notify(&event);
    seats[1].status = .failed;
    goal[0] = 'X';
    var copy = (try board.read(testing.allocator)).?;
    defer copy.deinit();
    try testing.expectEqual(@as(u64, 1), board.currentRevision());
    try testing.expectEqualStrings("Add feature.txt", copy.snapshot().goal);
    try testing.expectEqual(types.SeatStatus.working, copy.snapshot().seats[1].status);
    try testing.expectEqual(@as(usize, 1), copy.snapshot().seatsDone());
    board.clear();
    try testing.expect((try board.read(testing.allocator)) == null);
    try testing.expectEqual(@as(u64, 2), board.currentRevision());
}
