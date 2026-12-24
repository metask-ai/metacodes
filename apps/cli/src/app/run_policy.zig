const std = @import("std");

pub const Source = enum { prompt, skill, macro };

const inputs = @import("metacodes-base").app.session_inputs;
const platform_paths = @import("platform").paths;
const TurnPolicy = inputs.TurnPolicy;
pub const ModelContext = inputs.Turn.Model;

pub const Limits = struct {
    max_turns: u32,
    cost_budget_usd: ?f64,
};

const Mode = TurnPolicy.Mode;
const Gate = struct { mode: Mode };
const Learning = struct { mode: Mode, task_hint: []const u8 };

pub fn interactiveStall(setting: inputs.StallGate) ?Mode {
    return switch (setting) {
        .host_default, .enforce => .enforce,
        .observe => .observe,
        .off => null,
    };
}

const Policy = struct {
    cost_budget_usd: ?f64,
    check_gate: ?TurnPolicy.Check = null,
    isolated_verifier: ?TurnPolicy.Verifier = null,
    learning_turn: ?Learning = null,
    test_integrity: ?Gate = null,
    stall_gate: ?Gate = null,
    delivery_cadence: ?TurnPolicy.Cadence = null,
    progress_updates_observe: bool = false,

    pub fn jsonStringify(self: Policy, out: *std.json.Stringify) !void {
        try out.beginObject();
        inline for (std.meta.fields(Policy)) |field| {
            try out.objectField(field.name);
            try out.write(@field(self, field.name));
        }
        try out.endObject();
    }

    fn init(source: Source, config: TurnPolicy, cost: ?f64, task_hint: []const u8) Policy {
        var policy: Policy = .{ .cost_budget_usd = cost };
        if (source != .prompt) return policy;
        policy.check_gate = config.check_gate;
        policy.isolated_verifier = config.isolated_verifier;
        if (config.learning_turn) |learning| {
            policy.learning_turn = .{ .mode = learning, .task_hint = task_hint };
        }
        if (config.test_integrity) |integrity| policy.test_integrity = .{ .mode = integrity };
        if (interactiveStall(config.stall_gate)) |stall| policy.stall_gate = .{ .mode = stall };
        policy.delivery_cadence = config.delivery_cadence;
        policy.progress_updates_observe = config.progress_updates_observe;
        return policy;
    }
};

pub fn constraintsJson(gpa: std.mem.Allocator, source: Source, config: TurnPolicy, limits: Limits, journal_available: bool, allowed_tools: ?[]const []const u8) ![]u8 {
    const journal = source != .macro and journal_available;
    const task_hint = try platform_paths.envUtf8(gpa, "METACODES_TASK_HINT");
    defer if (task_hint) |hint| gpa.free(hint);
    return std.json.Stringify.valueAlloc(gpa, .{
        .journal = journal,
        .project_rules = journal,
        .progress_updates = source == .prompt and config.progress_updates,
        .allowed_tools = if (source == .prompt) allowed_tools else null,
        .policy = Policy.init(source, config, limits.cost_budget_usd, task_hint orelse ""),
    }, .{ .emit_null_optional_fields = false });
}
