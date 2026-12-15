const std = @import("std");
const sdk = @import("agentcore-sdk");
const foreground = @import("foreground.zig");
const loop_control = @import("loop_control.zig");
const MsgQueue = @import("msg_queue.zig").MsgQueue;
const policy = foreground.run_policy;

pub const Controls = struct {
    backend: @FieldType(foreground.Binding, "backend") = null,
    start_input: @FieldType(foreground.Binding, "start_input") = null,
};

pub const Driver = struct {
    gpa: std.mem.Allocator,
    remaining: *u32,

    pub fn step(self: Driver, frontend: *foreground.Frontend, queue: *MsgQueue, config: @import("metacodes-base").app.session_inputs.TurnPolicy, bindings: policy.Bindings, options: sdk.types.RunOptionsV1, controls: Controls) !?sdk.types.RunResultV1 {
        if (!loop_control.inputReady(self.remaining.*, queue.len(), bindings.abort.isAborted())) return null;
        const client: loop_control.Client = .{ .session = frontend.session(), .remaining = self.remaining };
        const gate = try client.gate(self.gpa, queue.len(), bindings.abort.isAborted());
        if (gate.goal_state == .budget_limited) self.remaining.* = 0;
        self.remaining.* = gate.nextRemaining() orelse return null;
        var prepared = try policy.Prepared.init(self.gpa, .macro, config, bindings);
        defer prepared.deinit();
        const result = try frontend.run(.goal_continuation, options, queue, .{
            .backend = controls.backend,
            .start_input = controls.start_input,
            .policy = &prepared,
        });
        if (frontend.lastGoalStatus() == .budget_limited) self.remaining.* = 0;
        return result;
    }
};
