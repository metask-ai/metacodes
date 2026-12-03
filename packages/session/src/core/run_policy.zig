const std = @import("std");
const check_gate = @import("metacodes-coding").core.check_gate;
const isolated_verifier = @import("metacodes-coding").core.isolated_verifier;
const learning_turn = @import("metacodes-coding").core.learning_turn;
const test_integrity = @import("metacodes-coding").core.test_integrity;
const stall_gate = @import("metacodes-coding").core.stall_gate;
const delivery_cadence = @import("metacodes-coding").core.delivery_cadence;

pub const Cadence = struct {
    observe: bool = false,
    thresholds: delivery_cadence.Thresholds = .{},
};

pub const Stall = struct {
    mode: stall_gate.Mode,
    thresholds: stall_gate.Thresholds = .{},
};

pub const RunPolicy = struct {
    cost_budget_usd: ?f64 = null,
    check_gate: ?check_gate.Options = null,
    isolated_verifier: ?isolated_verifier.Options = null,
    learning_turn: ?learning_turn.Options = null,
    test_integrity: ?test_integrity.Mode = null,
    stall_gate: ?Stall = null,
    delivery_cadence: ?Cadence = null,
    progress_updates_observe: bool = false,
};

pub const Error = error{ OutOfMemory, InvalidRunPolicy };

pub const Owned = struct {
    arena: std.heap.ArenaAllocator,
    policy: RunPolicy,

    pub fn initEmpty(gpa: std.mem.Allocator) Owned {
        return .{ .arena = std.heap.ArenaAllocator.init(gpa), .policy = .{} };
    }

    pub fn initCopy(gpa: std.mem.Allocator, policy: RunPolicy) Error!Owned {
        try validate(policy);
        var owned: Owned = .{ .arena = std.heap.ArenaAllocator.init(gpa), .policy = policy };
        errdefer owned.arena.deinit();
        const arena = owned.arena.allocator();
        if (owned.policy.check_gate) |*gate| gate.command = try arena.dupe(u8, gate.command);
        if (owned.policy.isolated_verifier) |*verifier| {
            if (verifier.model) |model| verifier.model = try arena.dupe(u8, model);
        }
        if (owned.policy.learning_turn) |*turn| {
            turn.task_hint = try arena.dupe(u8, turn.task_hint);
            turn.run_label = try arena.dupe(u8, turn.run_label);
        }
        return owned;
    }

    pub fn deinit(self: *Owned) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

pub fn validate(policy: RunPolicy) error{InvalidRunPolicy}!void {
    if (policy.cost_budget_usd) |budget| {
        if (!std.math.isFinite(budget) or budget <= 0) return error.InvalidRunPolicy;
    }
    if (policy.check_gate) |gate| {
        if (std.mem.trim(u8, gate.command, " \t\r\n").len == 0) return error.InvalidRunPolicy;
    }
    if (policy.check_gate == null and (policy.isolated_verifier != null or policy.learning_turn != null))
        return error.InvalidRunPolicy;
    if (policy.delivery_cadence) |cadence| {
        if (cadence.thresholds.first == 0 or cadence.thresholds.second <= cadence.thresholds.first) return error.InvalidRunPolicy;
    }
}

test "a copied run policy owns its strings and outlives the caller's buffers" {
    var command = "zig build test".*;
    var model = "verifier-model".*;
    var owned = try Owned.initCopy(std.testing.allocator, .{
        .cost_budget_usd = 2.5,
        .check_gate = .{ .command = &command, .mode = .enforce },
        .isolated_verifier = .{ .mode = .observe, .model = &model },
    });
    defer owned.deinit();
    @memset(&command, 'x');
    @memset(&model, 'y');
    try std.testing.expectEqualStrings("zig build test", owned.policy.check_gate.?.command);
    try std.testing.expectEqualStrings("verifier-model", owned.policy.isolated_verifier.?.model.?);
}

test "a verifier or learning turn without a check gate, a blank command or a non-positive budget is refused" {
    try std.testing.expectError(error.InvalidRunPolicy, validate(.{ .isolated_verifier = .{ .mode = .enforce } }));
    try std.testing.expectError(error.InvalidRunPolicy, validate(.{ .learning_turn = .{ .mode = .observe } }));
    try std.testing.expectError(error.InvalidRunPolicy, validate(.{ .check_gate = .{ .command = "  ", .mode = .enforce } }));
    try std.testing.expectError(error.InvalidRunPolicy, validate(.{ .cost_budget_usd = 0 }));
    try std.testing.expectError(error.InvalidRunPolicy, validate(.{ .cost_budget_usd = std.math.inf(f64) }));
    try std.testing.expectError(error.InvalidRunPolicy, validate(.{ .delivery_cadence = .{ .thresholds = .{ .first = 5, .second = 5 } } }));
    try validate(.{});
}
