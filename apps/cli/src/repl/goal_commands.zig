const std = @import("std");
const sdk = @import("agentcore-sdk");
const Session = @import("../abi_session.zig").Session;
const wire = sdk.types;

pub const Command = union(enum) {
    view,
    help,
    clear,
    set: []const u8,
    edit: []const u8,
    budget: ?u64,
    pause,
    resume_goal,
    complete,
    blocked,
    run: u32,
    stop,
    invalid,
};

pub fn parse(rest_raw: []const u8) Command {
    const rest = std.mem.trim(u8, rest_raw, " \t");
    if (rest.len == 0 or std.mem.eql(u8, rest, "view") or std.mem.eql(u8, rest, "status")) return .view;
    if (std.mem.eql(u8, rest, "help")) return .help;
    if (std.mem.eql(u8, rest, "clear")) return .clear;
    if (std.mem.startsWith(u8, rest, "set ")) return .{ .set = std.mem.trim(u8, rest[4..], " \t") };
    if (std.mem.startsWith(u8, rest, "edit ")) return .{ .edit = std.mem.trim(u8, rest[5..], " \t") };
    if (std.mem.startsWith(u8, rest, "budget ")) {
        const arg = std.mem.trim(u8, rest[7..], " \t");
        if (std.mem.eql(u8, arg, "none") or std.mem.eql(u8, arg, "clear")) return .{ .budget = null };
        return .{ .budget = std.fmt.parseInt(u64, arg, 10) catch return .invalid };
    }
    if (std.mem.eql(u8, rest, "pause")) return .pause;
    if (std.mem.eql(u8, rest, "resume")) return .resume_goal;
    if (std.mem.eql(u8, rest, "complete")) return .complete;
    if (std.mem.eql(u8, rest, "blocked") or std.mem.eql(u8, rest, "block")) return .blocked;
    if (std.mem.eql(u8, rest, "run") or std.mem.startsWith(u8, rest, "run ")) {
        const text = std.mem.trim(u8, rest["run".len..], " \t");
        if (text.len == 0) return .{ .run = 10 };
        const n = std.fmt.parseInt(u32, text, 10) catch return .invalid;
        return if (n == 0) .invalid else .{ .run = n };
    }
    if (std.mem.eql(u8, rest, "stop")) return .stop;
    return .invalid;
}

pub const Error = error{ OutOfMemory, Refused, Busy, InvalidGoal, InvalidCommand, InvalidBudget };

pub const Snapshot = struct {
    arena: std.heap.ArenaAllocator,
    goal: ?sdk.protocol.Goal,

    pub fn deinit(self: *Snapshot) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

pub const Client = struct {
    session: *Session,
    last_status: u32 = wire.STATUS_OK,
    diagnostic: [512]u8 = undefined,
    diagnostic_len: usize = 0,

    pub fn lastRefusal(self: *const Client) []const u8 {
        return self.diagnostic[0..self.diagnostic_len];
    }

    pub fn read(self: *Client, gpa: std.mem.Allocator) Error!Snapshot {
        var bytes = std.mem.zeroes(wire.OwnedBytesV1);
        defer self.session.api.bufferRelease()(&bytes);
        var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
        defer self.session.api.bufferRelease()(&diagnostic);
        const status = self.session.api.goal().get()(self.session.handle, &bytes, &diagnostic);
        try self.check(status, diagnostic);
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const encoded = if (bytes.ptr) |p| p[0..@intCast(bytes.len)] else return error.InvalidGoal;
        const document = sdk.decodeGoalDocument(arena.allocator(), encoded) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidGoal,
        };
        return .{ .arena = arena, .goal = document.goal };
    }

    pub fn apply(self: *Client, command: Command) Error!void {
        self.last_status = wire.STATUS_OK;
        self.diagnostic_len = 0;
        var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
        defer self.session.api.bufferRelease()(&diagnostic);
        const status = switch (command) {
            .view => return,
            .help, .invalid, .run, .stop => {
                self.last_status = wire.STATUS_INVALID_ARGUMENT;
                return error.InvalidCommand;
            },
            .clear => self.session.api.goal().clear()(self.session.handle, &diagnostic),
            .set => |objective| set: {
                var request = std.mem.zeroes(wire.GoalSetV1);
                request.struct_size = @sizeOf(wire.GoalSetV1);
                request.objective = sdk.bytesView(objective);
                break :set self.session.api.goal().set()(self.session.handle, &request, &diagnostic);
            },
            else => update: {
                var request = std.mem.zeroes(wire.GoalUpdateV1);
                request.struct_size = @sizeOf(wire.GoalUpdateV1);
                switch (command) {
                    .edit => |objective| {
                        request.fields = wire.GOAL_FIELD_OBJECTIVE;
                        request.objective = sdk.bytesView(objective);
                    },
                    .budget => |budget| {
                        if (budget) |value| if (value == 0) {
                            self.last_status = wire.STATUS_INVALID_ARGUMENT;
                            return error.InvalidBudget;
                        };
                        request.fields = wire.GOAL_FIELD_TOKEN_BUDGET;
                        request.token_budget = budget orelse 0;
                    },
                    .pause, .resume_goal, .complete, .blocked => {
                        request.fields = wire.GOAL_FIELD_ACTION;
                        request.action_code = switch (command) {
                            .pause => wire.GOAL_ACTION_PAUSE,
                            .resume_goal => wire.GOAL_ACTION_ACTIVATE,
                            .complete => wire.GOAL_ACTION_COMPLETE,
                            .blocked => wire.GOAL_ACTION_BLOCK,
                            else => unreachable,
                        };
                    },
                    else => unreachable,
                }
                break :update self.session.api.goal().update()(self.session.handle, &request, &diagnostic);
            },
        };
        try self.check(status, diagnostic);
    }

    fn check(self: *Client, status: u32, diagnostic: wire.OwnedBytesV1) Error!void {
        self.last_status = status;
        self.diagnostic_len = 0;
        if (status == wire.STATUS_OK) return;
        if (diagnostic.ptr) |p| {
            self.diagnostic_len = @intCast(@min(diagnostic.len, self.diagnostic.len));
            @memcpy(self.diagnostic[0..self.diagnostic_len], p[0..self.diagnostic_len]);
        }
        return switch (status) {
            wire.STATUS_BUSY => error.Busy,
            wire.STATUS_OUT_OF_MEMORY => error.OutOfMemory,
            else => error.Refused,
        };
    }
};
