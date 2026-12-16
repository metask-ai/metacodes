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
    limits: policy.Limits,
};

pub const Prepared = struct {
    allocator: std.mem.Allocator,
    json: []u8,
    gate: ?*sdk.RequestGateLease,
    evaluation: ?*Evaluation,
    max_turns: u32,

    pub fn init(gpa: std.mem.Allocator, source: policy.Source, config: @import("metacodes-base").app.session_inputs.TurnPolicy, bindings: Bindings) !Prepared {
        const allowed_tools = if (bindings.evaluation) |owner| owner.allowedTools() else null;
        const json = try policy.constraintsJson(gpa, source, config, bindings.limits, bindings.journal_available, allowed_tools);
        errdefer gpa.free(json);
        const gate = if (source == .prompt and bindings.evaluation != null) try bindings.evaluation.?.gate(bindings.model) else null;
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
