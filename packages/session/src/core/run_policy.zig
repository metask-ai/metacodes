const std = @import("std");
const check_gate = @import("metacodes-coding").core.check_gate;
const isolated_verifier = @import("metacodes-coding").core.isolated_verifier;
const learning_turn = @import("metacodes-coding").core.learning_turn;
const test_integrity = @import("metacodes-coding").core.test_integrity;
const stall_gate = @import("metacodes-coding").core.stall_gate;
const delivery_cadence = @import("metacodes-coding").core.delivery_cadence;
const model_tiers = @import("metacodes-ai").api.model_tiers;

pub const Cadence = struct {
    observe: bool = false,
    thresholds: delivery_cadence.Thresholds = .{},
};

pub const Stall = struct {
    mode: stall_gate.Mode,
    thresholds: stall_gate.Thresholds = .{},
};

pub const ResponseFormat = enum { json_object, json_schema };

pub const RequestOverrides = struct {
    temperature: ?f32 = null,
    top_p: ?f32 = null,
    max_tokens: ?u32 = null,
    prompt_cache_key: ?[]const u8 = null,
    parallel_tool_calls: ?bool = null,
    response_format: ?ResponseFormat = null,

    pub fn eql(a: RequestOverrides, b: RequestOverrides) bool {
        const same_key = if (a.prompt_cache_key) |x| (if (b.prompt_cache_key) |y| std.mem.eql(u8, x, y) else false) else b.prompt_cache_key == null;
        return same_key and std.meta.eql(a.temperature, b.temperature) and std.meta.eql(a.top_p, b.top_p) and
            a.max_tokens == b.max_tokens and a.parallel_tool_calls == b.parallel_tool_calls and a.response_format == b.response_format;
    }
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
    background_job_notifications: bool = false,
    project_instructions: bool = false,
    session_start_date: bool = false,
    defer_mcp_tools: bool = false,
    harnessmm: bool = false,
    rsi: bool = false,
    rsi_policy: ?[]const u8 = null,
    model_tiers: ?model_tiers.ProviderTiers = null,
    configured_mcp: bool = false,
    request_overrides: RequestOverrides = .{},
    host_command: ?[]const u8 = null,
};

pub const host_command_max_len = 64;

pub fn isHostCommand(name: []const u8) bool {
    if (name.len == 0 or name.len > host_command_max_len or name[0] == '-' or name[0] == '.') return false;
    for (name) |c| switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9', '.', '_', '+', '-' => {},
        else => return false,
    };
    return true;
}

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
        if (owned.policy.rsi_policy) |path| owned.policy.rsi_policy = try arena.dupe(u8, path);
        if (owned.policy.request_overrides.prompt_cache_key) |key| owned.policy.request_overrides.prompt_cache_key = try arena.dupe(u8, key);
        if (owned.policy.host_command) |name| owned.policy.host_command = try arena.dupe(u8, name);
        if (owned.policy.model_tiers) |*tiers| {
            inline for (.{ &tiers.low, &tiers.mid, &tiers.high }) |spec| {
                if (spec.model) |model| spec.model = try arena.dupe(u8, model);
            }
        }
        return owned;
    }

    pub fn deinit(self: *Owned) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

pub const Problem = enum {
    cost_budget_usd,
    check_gate_command,
    isolated_verifier_without_check_gate,
    learning_turn_without_check_gate,
    delivery_cadence_thresholds,
    model_tiers,
    rsi_policy,
    request_overrides,
    host_command,

    pub fn field(self: Problem) []const u8 {
        return switch (self) {
            .cost_budget_usd => "cost_budget_usd",
            .check_gate_command => "check_gate.command",
            .isolated_verifier_without_check_gate => "isolated_verifier",
            .learning_turn_without_check_gate => "learning_turn",
            .delivery_cadence_thresholds => "delivery_cadence",
            .model_tiers => "model_tiers",
            .rsi_policy => "rsi_policy",
            .request_overrides => "request_overrides",
            .host_command => "host_command",
        };
    }
};

pub fn firstProblem(policy: RunPolicy) ?Problem {
    if (policy.cost_budget_usd) |budget| {
        if (!std.math.isFinite(budget) or budget <= 0) return .cost_budget_usd;
    }
    if (policy.check_gate) |gate| {
        if (std.mem.trim(u8, gate.command, " \t\r\n").len == 0) return .check_gate_command;
    }
    if (policy.check_gate == null and policy.isolated_verifier != null) return .isolated_verifier_without_check_gate;
    if (policy.check_gate == null and policy.learning_turn != null) return .learning_turn_without_check_gate;
    if (policy.delivery_cadence) |cadence| {
        if (cadence.thresholds.first == 0 or cadence.thresholds.second <= cadence.thresholds.first) return .delivery_cadence_thresholds;
    }
    if (policy.rsi and policy.rsi_policy == null) return .rsi_policy;
    if (policy.rsi_policy) |path| if (!std.fs.path.isAbsolute(path)) return .rsi_policy;
    const overrides = policy.request_overrides;
    if (overrides.temperature) |value| if (!std.math.isFinite(value) or value < 0 or value > 2) return .request_overrides;
    if (overrides.top_p) |value| if (!std.math.isFinite(value) or value < 0 or value > 1) return .request_overrides;
    if (overrides.max_tokens) |value| if (value == 0) return .request_overrides;
    if (overrides.prompt_cache_key) |key| if (key.len == 0) return .request_overrides;
    if (policy.host_command) |name| if (name.len > 0 and !isHostCommand(name)) return .host_command;
    if (policy.model_tiers) |tiers| {
        for ([_]model_tiers.TierSpec{ tiers.low, tiers.mid, tiers.high }) |spec| {
            if (spec.model) |model| if (std.mem.trim(u8, model, " \t\r\n").len == 0) return .model_tiers;
        }
    }
    return null;
}

pub fn validate(policy: RunPolicy) error{InvalidRunPolicy}!void {
    if (firstProblem(policy) != null) return error.InvalidRunPolicy;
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

test "a non-positive or non-finite cost budget is a cost_budget_usd problem" {
    try std.testing.expectEqual(Problem.cost_budget_usd, firstProblem(.{ .cost_budget_usd = 0 }).?);
    try std.testing.expectEqual(Problem.cost_budget_usd, firstProblem(.{ .cost_budget_usd = std.math.inf(f64) }).?);
}

test "a blank check gate command is a check_gate.command problem" {
    try std.testing.expectEqual(Problem.check_gate_command, firstProblem(.{ .check_gate = .{ .command = "  ", .mode = .enforce } }).?);
}

test "an isolated verifier without a check gate is refused" {
    try std.testing.expectEqual(Problem.isolated_verifier_without_check_gate, firstProblem(.{ .isolated_verifier = .{ .mode = .enforce } }).?);
}

test "a learning turn without a check gate is refused" {
    try std.testing.expectEqual(Problem.learning_turn_without_check_gate, firstProblem(.{ .learning_turn = .{ .mode = .observe } }).?);
}

test "delivery cadence thresholds that do not rise are refused" {
    try std.testing.expectEqual(Problem.delivery_cadence_thresholds, firstProblem(.{ .delivery_cadence = .{ .thresholds = .{ .first = 5, .second = 5 } } }).?);
    try std.testing.expectEqual(Problem.delivery_cadence_thresholds, firstProblem(.{ .delivery_cadence = .{ .thresholds = .{ .first = 0, .second = 5 } } }).?);
}

test "an empty policy and a complete one have no problem" {
    try std.testing.expectEqual(@as(?Problem, null), firstProblem(.{}));
    try std.testing.expectEqual(@as(?Problem, null), firstProblem(.{ .cost_budget_usd = 1, .check_gate = .{ .command = "make test", .mode = .enforce }, .isolated_verifier = .{ .mode = .observe }, .learning_turn = .{ .mode = .enforce } }));
}

test "a host command is a bare command name of at most 64 bytes, and an empty one names nothing" {
    for ([_][]const u8{ "metacodes", "metacodes-dev", "mc_2.1+x", "", "a" ** host_command_max_len }) |name| {
        try std.testing.expectEqual(@as(?Problem, null), firstProblem(.{ .host_command = name }));
    }
    for ([_][]const u8{ "-metacodes", ".metacodes", "bin/metacodes", "meta codes", "metacodes`", "a" ** (host_command_max_len + 1) }) |name| {
        try std.testing.expectEqual(Problem.host_command, firstProblem(.{ .host_command = name }).?);
    }
}
