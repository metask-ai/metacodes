const std = @import("std");
const types = @import("types.zig");
const runtime = @import("runtime.zig");
const wire = @import("metacodes-coding").core.protocol.wire;

pub const Phase = enum {
    interviewing,
    approved,
    candidates,
    implementing,
    reviewing,
    review_approved,
    auditing,
    merging,
    done,
    failed,
    budget_exhausted,
    cancelled,

    pub fn of(phase: runtime.Phase) Phase {
        return switch (phase) {
            inline else => |tag| @field(Phase, @tagName(tag)),
        };
    }

    pub fn isTerminal(self: Phase) bool {
        return switch (self) {
            .interviewing => false,
            inline else => |tag| @field(runtime.Phase, @tagName(tag)).isTerminal(),
        };
    }
};

pub const Snapshot = struct {
    run_id: types.RunId,
    goal: []const u8,
    phase: Phase,
    seats: []const runtime.SeatSnapshot,
    budget: runtime.BudgetSnapshot,
    audit: runtime.AuditSnapshot,
    candidates: []const runtime.CandidateSnapshot = &.{},

    pub fn ofRun(run: runtime.RunSnapshot) Snapshot {
        return .{
            .run_id = run.run_id,
            .goal = run.goal,
            .phase = .of(run.state.phase()),
            .seats = run.seats,
            .budget = run.budget,
            .audit = run.audit,
            .candidates = run.candidates,
        };
    }

    pub fn seatsDone(self: Snapshot) usize {
        var count: usize = 0;
        for (self.seats) |seat| {
            if (seat.status == .done) count += 1;
        }
        return count;
    }

    pub fn jsonStringify(self: Snapshot, jw: anytype) !void {
        try jw.beginObject();
        try jw.objectField("run_id");
        try jw.write(self.run_id.slice());
        try jw.objectField("goal");
        try jw.write(self.goal);
        try jw.objectField("phase");
        try jw.write(self.phase);
        try jw.objectField("done");
        try jw.write(self.seatsDone());
        try jw.objectField("total");
        try jw.write(self.seats.len);
        try jw.objectField("seats");
        try jw.beginArray();
        for (self.seats) |seat| {
            try jw.write(.{ .id = seat.id.slice(), .role = seat.role, .harness = seat.harness, .status = seat.status });
        }
        try jw.endArray();
        try jw.objectField("budget");
        try jw.write(.{ .cap_usd = self.budget.cap_usd, .spent_usd = self.budget.spent_usd });
        try jw.objectField("audit");
        try jw.write(.{ .used = self.audit.used, .max = self.audit.max, .last = self.audit.last });
        try jw.objectField("candidates");
        try jw.beginArray();
        for (self.candidates, 1..) |candidate, number| {
            try jw.write(.{ .candidate = number, .status = candidate.status });
        }
        try jw.endArray();
        try jw.endObject();
    }
};

pub const Change = union(enum) {
    seat: SeatChange,
    phase: PhaseChange,

    pub const SeatChange = struct {
        id: types.SeatId,
        from: ?types.SeatStatus,
        to: types.SeatStatus,
    };

    pub const PhaseChange = struct {
        from: Phase,
        to: Phase,
    };

    pub fn jsonStringify(self: Change, jw: anytype) !void {
        switch (self) {
            .seat => |seat| try jw.write(.{ .kind = "seat", .seat = seat.id.slice(), .from = seat.from, .to = seat.to }),
            .phase => |phase| try jw.write(.{ .kind = "phase", .from = phase.from, .to = phase.to }),
        }
    }
};

pub const Event = struct {
    change: Change,
    snapshot: Snapshot,
};

pub const Observation = union(enum) {
    teamwork_snapshot: Snapshot,
    teamwork_event: Event,

    pub fn runId(self: Observation) types.RunId {
        return switch (self) {
            .teamwork_snapshot => |snapshot| snapshot.run_id,
            .teamwork_event => |event| event.snapshot.run_id,
        };
    }
};

pub const ObservationSink = struct {
    ctx: *anyopaque,
    publish: *const fn (*anyopaque, Observation) Error!void,

    pub const Error = error{ OutOfMemory, ResourceLimit, CallbackFailed };

    pub fn changes(self: *ObservationSink) Observer {
        return .{ .ctx = self, .notifyFn = change };
    }

    fn change(ctx: *anyopaque, event: *const Event) void {
        const self: *ObservationSink = @ptrCast(@alignCast(ctx));
        self.publish(self.ctx, .{ .teamwork_event = event.* }) catch return;
    }
};

pub const Observer = struct {
    ctx: *anyopaque,
    notifyFn: *const fn (ctx: *anyopaque, event: *const Event) void,

    pub fn notify(self: Observer, event: *const Event) void {
        self.notifyFn(self.ctx, event);
    }
};

pub const Display = struct {
    observer: Observer,
    ctx: *anyopaque,
    showFn: *const fn (ctx: *anyopaque, snapshot: Snapshot) error{OutOfMemory}!void,

    pub fn show(self: Display, snapshot: Snapshot) error{OutOfMemory}!void {
        return self.showFn(self.ctx, snapshot);
    }
};

pub const snapshot_line_type = "teamwork.snapshot";
pub const event_line_type = "teamwork.event";

pub fn writeSnapshotLine(w: *std.Io.Writer, snapshot: Snapshot) std.Io.Writer.Error!void {
    try writeLine(w, snapshot_line_type, snapshot);
}

pub fn writeEventLine(w: *std.Io.Writer, event: *const Event) std.Io.Writer.Error!void {
    try writeLine(w, event_line_type, event);
}

fn writeLine(w: *std.Io.Writer, line_type: []const u8, data: anytype) std.Io.Writer.Error!void {
    var jw: std.json.Stringify = .{ .writer = w };
    try jw.write(.{ .v = wire.SCHEMA_VERSION, .type = line_type, .data = data });
    try w.writeByte('\n');
}

const testing = std.testing;

test "progress: phases mirror the runtime and interviewing precedes them" {
    for (std.enums.values(runtime.Phase)) |phase| {
        try testing.expectEqualStrings(@tagName(phase), @tagName(Phase.of(phase)));
        try testing.expectEqual(phase.isTerminal(), Phase.of(phase).isTerminal());
    }
    try testing.expect(!Phase.interviewing.isTerminal());
}
