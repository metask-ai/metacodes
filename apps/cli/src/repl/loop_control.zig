const std = @import("std");
const Session = @import("../abi_session.zig").Session;
const goals = @import("goal_commands.zig");
const scheduled = @import("scheduled.zig");

pub const Command = union(enum) {
    status,
    off,
    on: u32,
    invalid,
};

pub fn parse(rest_raw: []const u8) Command {
    const rest = std.mem.trim(u8, rest_raw, " \t");
    if (rest.len == 0 or std.mem.eql(u8, rest, "status")) return .status;
    if (std.mem.eql(u8, rest, "off") or std.mem.eql(u8, rest, "stop")) return .off;
    if (std.mem.eql(u8, rest, "on") or std.mem.startsWith(u8, rest, "on ")) {
        const n_raw = if (rest.len > 2) std.mem.trim(u8, rest[2..], " \t") else "";
        const n = if (n_raw.len == 0) @as(u32, 10) else std.fmt.parseInt(u32, n_raw, 10) catch return .invalid;
        if (n == 0) return .invalid;
        return .{ .on = n };
    }
    return .invalid;
}

pub const GoalState = enum { inactive, active, budget_limited };

pub const Gate = struct {
    remaining: u32,
    queued_count: usize,
    goal_state: GoalState,
    aborted: bool,
    wakeup_pending: bool,

    pub fn ready(self: Gate) bool {
        return self.nextRemaining() != null;
    }

    pub fn nextRemaining(self: Gate) ?u32 {
        if (!inputReady(self.remaining, self.queued_count, self.aborted) or self.goal_state != .active or self.wakeup_pending) return null;
        return self.remaining - 1;
    }
};

pub fn inputReady(remaining: u32, queued_count: usize, aborted: bool) bool {
    return remaining > 0 and queued_count == 0 and !aborted;
}

pub const Error = goals.Error || scheduled.Error || error{ MissingGoal, GoalNotActive };

pub const Client = struct {
    session: *Session,
    remaining: *u32,

    pub fn apply(self: Client, gpa: std.mem.Allocator, command: Command) Error!void {
        switch (command) {
            .status => {},
            .invalid => return error.InvalidCommand,
            .on => |count| {
                if (count == 0) return error.InvalidCommand;
                var client: goals.Client = .{ .session = self.session };
                var snapshot = try client.read(gpa);
                defer snapshot.deinit();
                const goal = snapshot.goal orelse return error.MissingGoal;
                if (goal.status != .active) return error.GoalNotActive;
                self.remaining.* = count;
            },
            .off => {
                var client: scheduled.Client = .{ .session = self.session };
                var snapshot = try client.list(gpa);
                defer snapshot.deinit();
                if (try snapshot.value.dynamicWakeup()) |job| {
                    try client.stop(gpa, job.id);
                }
                self.remaining.* = 0;
            },
        }
    }

    pub fn gate(self: Client, gpa: std.mem.Allocator, queued_count: usize, aborted: bool) Error!Gate {
        var goal_client: goals.Client = .{ .session = self.session };
        var goal = try goal_client.read(gpa);
        defer goal.deinit();
        var job_client: scheduled.Client = .{ .session = self.session };
        var jobs = try job_client.list(gpa);
        defer jobs.deinit();
        return .{
            .remaining = self.remaining.*,
            .queued_count = queued_count,
            .goal_state = if (goal.goal) |current| switch (current.status) {
                .active => .active,
                .budget_limited => .budget_limited,
                else => .inactive,
            } else .inactive,
            .aborted = aborted,
            .wakeup_pending = (try jobs.value.dynamicWakeup()) != null,
        };
    }
};
