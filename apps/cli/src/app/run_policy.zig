const std = @import("std");

pub const Source = enum { prompt, skill, macro };

pub const ModelContext = struct {
    provider: []const u8,
    model: []const u8,
    permission_mode: []const u8,
    max_input_tokens: u64,
    max_output_tokens: u64,
};

pub const Limits = struct {
    max_turns: u32,
    cost_budget_usd: ?f64,
};

const Mode = enum { enforce, observe };
const Gate = struct { mode: Mode };
const Verifier = struct { mode: Mode, model: ?[]const u8 };
const Learning = struct { mode: Mode, task_hint: []const u8 };

const Check = struct { command: []const u8, mode: Mode, max_continuations: ?u8 };
const Cadence = struct { observe: bool, first: ?u32, second: ?u32 };

fn mode(enforce: bool, observe: bool) ?Mode {
    if (enforce) return .enforce;
    return if (observe) .observe else null;
}

pub fn interactiveStall(setting: anytype) ?Mode {
    return switch (setting) {
        .host_default, .enforce => .enforce,
        .observe => .observe,
        .off => null,
    };
}

const Policy = struct {
    cost_budget_usd: ?f64,
    check_gate: ?Check = null,
    isolated_verifier: ?Verifier = null,
    learning_turn: ?Learning = null,
    test_integrity: ?Gate = null,
    stall_gate: ?Gate = null,
    delivery_cadence: ?Cadence = null,
    progress_updates_observe: bool = false,

    pub fn jsonStringify(self: Policy, out: *std.json.Stringify) !void {
        try out.beginObject();
        inline for (std.meta.fields(Policy)) |field| {
            try out.objectField(field.name);
            try out.write(@field(self, field.name));
        }
        try out.endObject();
    }

    fn init(source: Source, config: anytype, cost: ?f64) Policy {
        var policy: Policy = .{ .cost_budget_usd = cost };
        if (source != .prompt) return policy;
        if (config.host_check_command) |command| {
            if (mode(config.check_gate, config.check_gate_observe)) |check| {
                policy.check_gate = .{ .command = command, .mode = check, .max_continuations = config.check_gate_max };
                if (mode(config.verifier, config.verifier_observe)) |verifier| {
                    policy.isolated_verifier = .{ .mode = verifier, .model = config.verifier_model };
                }
                if (mode(config.learning_turn, config.learning_turn_observe)) |learning| {
                    policy.learning_turn = .{ .mode = learning, .task_hint = if (std.c.getenv("METACODES_TASK_HINT")) |hint| std.mem.span(hint) else "" };
                }
            }
        }
        if (mode(config.test_integrity, config.test_integrity_observe)) |integrity| policy.test_integrity = .{ .mode = integrity };
        if (interactiveStall(config.stall_gate)) |stall| policy.stall_gate = .{ .mode = stall };
        if (config.delivery_cadence or config.delivery_cadence_observe) {
            policy.delivery_cadence = .{ .observe = config.delivery_cadence_observe, .first = config.delivery_cadence_first, .second = config.delivery_cadence_second };
        }
        policy.progress_updates_observe = config.progress_updates_observe;
        return policy;
    }
};

pub fn constraintsJson(gpa: std.mem.Allocator, source: Source, config: anytype, limits: Limits, journal_available: bool, allowed_tools: ?[]const []const u8) ![]u8 {
    const journal = source != .macro and journal_available;
    return std.json.Stringify.valueAlloc(gpa, .{
        .journal = journal,
        .project_rules = journal,
        .progress_updates = source == .prompt and config.progress_updates,
        .allowed_tools = if (source == .prompt) allowed_tools else null,
        .policy = Policy.init(source, config, limits.cost_budget_usd),
    }, .{ .emit_null_optional_fields = false });
}
