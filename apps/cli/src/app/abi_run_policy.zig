const std = @import("std");
const sdk = @import("agentcore-sdk");
const policy = @import("run_policy.zig");
const AbortSignal = @import("metacodes-base").util.abort.AbortSignal;
pub const Evaluation = @import("abi_evaluation.zig").Evaluation;

pub const Bindings = struct {
    journal_available: bool,
    evaluation: ?*Evaluation,
    model: policy.ModelContext,
    abort: *AbortSignal,
    integrity_report: *policy.IntegrityReport,
    limits: policy.Limits,
};

const Check = struct { command: []const u8, mode: []const u8, max_continuations: u8, timeout_ms: u64 };
const Verifier = struct { mode: []const u8, model: ?[]const u8 };
const Learning = struct { mode: []const u8, task_hint: []const u8 };
const Integrity = struct { mode: []const u8 };
const Stall = struct { mode: []const u8 };
const Cadence = struct { observe: bool, first: u32, second: u32 };

pub const Prepared = struct {
    allocator: std.mem.Allocator,
    json: []u8,
    gate: ?*sdk.RequestGateLease,
    evaluation: ?*Evaluation,
    max_turns: u32,

    pub fn init(gpa: std.mem.Allocator, source: policy.Source, config: anytype, bindings: Bindings) !Prepared {
        const runtime = if (bindings.evaluation) |owner| &owner.runtime else null;
        const native = policy.assemble(source, config, .{
            .evaluation = null,
            .abort = bindings.abort,
            .integrity_report = bindings.integrity_report,
            .limits = bindings.limits,
        });
        const gates = native.gates;
        const json = try std.json.Stringify.valueAlloc(gpa, .{
            .journal = source.projectRules() and bindings.journal_available,
            .project_rules = source.projectRules() and bindings.journal_available,
            .progress_updates = gates.progress_updates,
            .allowed_tools = if (source.evaluationRuntime(runtime)) |evaluation| evaluation.parsed.value.allowed_tools else null,
            .policy = .{
                .cost_budget_usd = native.control.cost_budget_usd,
                .check_gate = if (gates.check_gate) |g| Check{ .command = g.command, .mode = @tagName(g.mode), .max_continuations = g.max_continuations, .timeout_ms = g.timeout_ms } else null,
                .isolated_verifier = if (gates.isolated_verifier) |g| Verifier{ .mode = @tagName(g.mode), .model = g.model } else null,
                .learning_turn = if (gates.learning_turn) |g| Learning{ .mode = @tagName(g.mode), .task_hint = g.task_hint } else null,
                .test_integrity = if (gates.test_integrity) |g| Integrity{ .mode = @tagName(g.mode) } else null,
                .stall_gate = if (gates.stall_gate) |mode| Stall{ .mode = @tagName(mode) } else null,
                .delivery_cadence = if (gates.delivery_cadence or gates.delivery_cadence_observe) Cadence{
                    .observe = gates.delivery_cadence_observe,
                    .first = gates.delivery_cadence_thresholds.first,
                    .second = gates.delivery_cadence_thresholds.second,
                } else null,
                .progress_updates_observe = gates.progress_updates_observe,
            },
        }, .{});
        errdefer gpa.free(json);
        const gate = if (source.primary() and bindings.evaluation != null) try bindings.evaluation.?.gate(bindings.model) else null;
        if (bindings.evaluation) |owner| owner.retain();
        return .{ .allocator = gpa, .json = json, .gate = gate, .evaluation = bindings.evaluation, .max_turns = bindings.limits.max_turns };
    }

    pub fn clone(self: *const Prepared, gpa: std.mem.Allocator) !Prepared {
        const json = try gpa.dupe(u8, self.json);
        errdefer gpa.free(json);
        if (self.gate) |gate| {
            const desc = gate.descriptor(self.json);
            if (desc.retain.?(desc.ctx) != sdk.types.STATUS_OK) return error.CallbackFailed;
        }
        if (self.evaluation) |owner| owner.retain();
        return .{ .allocator = gpa, .json = json, .gate = self.gate, .evaluation = self.evaluation, .max_turns = self.max_turns };
    }

    pub fn deinit(self: *Prepared) void {
        self.allocator.free(self.json);
        if (self.gate) |gate| gate.release();
        if (self.evaluation) |owner| owner.release();
        self.* = undefined;
    }

    pub fn descriptor(self: *const Prepared) sdk.types.RunConstraintsV1 {
        if (self.gate) |gate| return gate.descriptor(self.json);
        var result = std.mem.zeroes(sdk.types.RunConstraintsV1);
        result.struct_size = @sizeOf(sdk.types.RunConstraintsV1);
        result.policy_json = sdk.bytesView(self.json);
        return result;
    }

    pub fn apply(self: *const Prepared, options: *sdk.types.RunOptionsV1) void {
        options.max_turns = self.max_turns;
    }

    pub fn bind(self: *const Prepared, session: []const u8, run_id: u64) !void {
        if (self.gate) |gate| try Evaluation.bind(gate, session, run_id);
    }
};
