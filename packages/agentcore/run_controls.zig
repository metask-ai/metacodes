const std = @import("std");
const wire = @import("metask_agentcore_types");
const auth = @import("auth.zig");
const provider = @import("provider.zig");
const agent_session = @import("metacodes-session").core.agent_session;
const run_policy = @import("metacodes-session").core.run_policy;
const check_gate = @import("metacodes-coding").core.check_gate;
const isolated_verifier = @import("metacodes-coding").core.isolated_verifier;
const learning_turn = @import("metacodes-coding").core.learning_turn;
const test_integrity = @import("metacodes-coding").core.test_integrity;
const stall_gate = @import("metacodes-coding").core.stall_gate;
const delivery_cadence = @import("metacodes-coding").core.delivery_cadence;

const allocator = std.heap.c_allocator;
const Failure = auth.Failure;
const Error = auth.Error;
const Writer = auth.Writer;

const CheckGateRequest = struct {
    command: []const u8,
    mode: check_gate.Mode = .enforce,
    max_continuations: u8 = check_gate.DEFAULT_MAX_CONTINUATIONS,
    timeout_ms: u64 = check_gate.CHECK_TIMEOUT_MS,
};

const VerifierRequest = struct {
    mode: isolated_verifier.Mode = .enforce,
    model: ?[]const u8 = null,
};

const LearningRequest = struct {
    mode: learning_turn.Mode = .enforce,
    task_hint: []const u8 = "",
};

const IntegrityRequest = struct {
    mode: test_integrity.Mode = .enforce,
};

const StallRequest = struct {
    mode: stall_gate.Mode = .enforce,
    repeat_rounds: u32 = stall_gate.DEFAULT_REPEAT_ROUNDS,
    repeat_calls: u32 = stall_gate.DEFAULT_REPEAT_CALLS,
    stale_rounds: u32 = stall_gate.DEFAULT_STALE_ROUNDS,
};

const CadenceRequest = struct {
    observe: bool = false,
    first: u32 = delivery_cadence.DEFAULT_FIRST_THRESHOLD,
    second: u32 = delivery_cadence.DEFAULT_SECOND_THRESHOLD,
};

const PolicyRequest = struct {
    cost_budget_usd: ?f64 = null,
    check_gate: ?CheckGateRequest = null,
    isolated_verifier: ?VerifierRequest = null,
    learning_turn: ?LearningRequest = null,
    test_integrity: ?IntegrityRequest = null,
    stall_gate: ?StallRequest = null,
    delivery_cadence: ?CadenceRequest = null,
    progress_updates_observe: bool = false,
};

pub fn parsePolicy(arena: std.mem.Allocator, request_json: []const u8, failure: *Failure) Error!run_policy.RunPolicy {
    const request = try provider.parse(PolicyRequest, arena, request_json, failure);
    const policy: run_policy.RunPolicy = .{
        .cost_budget_usd = request.cost_budget_usd,
        .check_gate = if (request.check_gate) |gate| .{
            .command = gate.command,
            .mode = gate.mode,
            .max_continuations = gate.max_continuations,
            .timeout_ms = gate.timeout_ms,
        } else null,
        .isolated_verifier = if (request.isolated_verifier) |verifier| .{ .mode = verifier.mode, .model = verifier.model } else null,
        .learning_turn = if (request.learning_turn) |turn| .{ .mode = turn.mode, .task_hint = turn.task_hint } else null,
        .test_integrity = if (request.test_integrity) |integrity| integrity.mode else null,
        .stall_gate = if (request.stall_gate) |stall| .{ .mode = stall.mode, .thresholds = .{
            .repeat_rounds = stall.repeat_rounds,
            .repeat_calls = stall.repeat_calls,
            .stale_rounds = stall.stale_rounds,
        } } else null,
        .delivery_cadence = if (request.delivery_cadence) |cadence| .{ .observe = cadence.observe, .thresholds = .{
            .first = cadence.first,
            .second = cadence.second,
        } } else null,
        .progress_updates_observe = request.progress_updates_observe,
    };
    run_policy.validate(policy) catch return provider.reject(failure, wire.STATUS_INVALID_ARGUMENT, "the run policy is not valid", "invalid_run_policy", &.{.{ .key = "problem", .value = problem(policy) }});
    return policy;
}

pub fn setRunPolicy(session: *agent_session.AgentSession, request_json: []const u8, failure: *Failure) Error![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const policy = try parsePolicy(arena_state.allocator(), request_json, failure);
    session.setRunPolicy(policy) catch |err| return switch (err) {
        error.OutOfMemory => auth.outOfMemory(failure),
        error.InvalidRunPolicy => provider.reject(failure, wire.STATUS_INVALID_ARGUMENT, "the run policy is not valid", "invalid_run_policy", &.{.{ .key = "problem", .value = problem(policy) }}),
        error.SessionBusy => auth.refuse(failure, wire.STATUS_BUSY, "the run policy changes only while the session is idle"),
        error.InvalidSessionState => auth.refuse(failure, wire.STATUS_INVALID_STATE, "the session can no longer be used"),
    };
    var out = Writer.init();
    defer out.deinit();
    writePolicy(&out, session.runPolicy()) catch return auth.outOfMemory(failure);
    return out.finish() catch auth.outOfMemory(failure);
}

fn problem(policy: run_policy.RunPolicy) []const u8 {
    if (policy.cost_budget_usd) |budget| {
        if (!std.math.isFinite(budget) or budget <= 0) return "cost_budget_usd";
    }
    if (policy.check_gate) |gate| {
        if (std.mem.trim(u8, gate.command, " \t\r\n").len == 0) return "check_gate.command";
    }
    if (policy.check_gate == null and policy.isolated_verifier != null) return "isolated_verifier";
    if (policy.check_gate == null and policy.learning_turn != null) return "learning_turn";
    return "delivery_cadence";
}

pub fn writePolicy(out: *Writer, policy: run_policy.RunPolicy) !void {
    try out.raw("{\"cost_budget_usd\":");
    if (policy.cost_budget_usd) |budget| try out.number(budget) else try out.raw("null");
    try out.raw(",\"check_gate\":");
    if (policy.check_gate) |gate| {
        try out.raw("{\"command\":");
        try out.string(gate.command);
        try out.raw(",\"mode\":");
        try out.string(@tagName(gate.mode));
        try out.raw(",\"max_continuations\":");
        try out.number(gate.max_continuations);
        try out.raw(",\"timeout_ms\":");
        try out.number(gate.timeout_ms);
        try out.raw("}");
    } else try out.raw("null");
    try out.raw(",\"isolated_verifier\":");
    if (policy.isolated_verifier) |verifier| {
        try out.raw("{\"mode\":");
        try out.string(@tagName(verifier.mode));
        try out.raw(",\"model\":");
        try out.optionalString(verifier.model);
        try out.raw("}");
    } else try out.raw("null");
    try out.raw(",\"learning_turn\":");
    if (policy.learning_turn) |turn| {
        try out.raw("{\"mode\":");
        try out.string(@tagName(turn.mode));
        try out.raw(",\"task_hint\":");
        try out.string(turn.task_hint);
        try out.raw("}");
    } else try out.raw("null");
    try out.raw(",\"test_integrity\":");
    if (policy.test_integrity) |mode| {
        try out.raw("{\"mode\":");
        try out.string(@tagName(mode));
        try out.raw("}");
    } else try out.raw("null");
    try out.raw(",\"stall_gate\":");
    if (policy.stall_gate) |stall| {
        try out.raw("{\"mode\":");
        try out.string(@tagName(stall.mode));
        try out.raw(",\"repeat_rounds\":");
        try out.number(stall.thresholds.repeat_rounds);
        try out.raw(",\"repeat_calls\":");
        try out.number(stall.thresholds.repeat_calls);
        try out.raw(",\"stale_rounds\":");
        try out.number(stall.thresholds.stale_rounds);
        try out.raw("}");
    } else try out.raw("null");
    try out.raw(",\"delivery_cadence\":");
    if (policy.delivery_cadence) |cadence| {
        try out.raw("{\"observe\":");
        try out.boolean(cadence.observe);
        try out.raw(",\"first\":");
        try out.number(cadence.thresholds.first);
        try out.raw(",\"second\":");
        try out.number(cadence.thresholds.second);
        try out.raw("}");
    } else try out.raw("null");
    try out.raw(",\"progress_updates_observe\":");
    try out.boolean(policy.progress_updates_observe);
    try out.raw("}");
}

const ShellRequest = struct {
    command: []const u8,
};

pub const ShellOutcome = struct {
    record: agent_session.AgentSession.ShellRecord,
    taken: bool = false,

    pub fn takeResult(self: *ShellOutcome) []u8 {
        self.taken = true;
        return self.record.result_json;
    }

    pub fn deinit(self: *ShellOutcome) void {
        if (!self.taken) allocator.free(self.record.result_json);
    }
};

pub fn runShell(session: *agent_session.AgentSession, request_json: []const u8, failure: *Failure) Error!ShellOutcome {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const request = try provider.parse(ShellRequest, arena_state.allocator(), request_json, failure);
    const tool_result = session.runShell(allocator, request.command) catch |err| return switch (err) {
        error.OutOfMemory => auth.outOfMemory(failure),
        error.EmptyCommand => provider.invalid(failure, "empty_command", &.{}),
        error.ShellUnavailable => provider.reject(failure, wire.STATUS_INVALID_STATE, "the session has no shell tool", "shell_unavailable", &.{}),
        error.ShellFailed => provider.reject(failure, wire.STATUS_CORE_ERROR, "the shell command could not be started", "shell_failed", &.{}),
        error.SessionBusy => auth.refuse(failure, wire.STATUS_BUSY, "a shell command runs only while the session is idle"),
        error.InvalidSessionState => auth.refuse(failure, wire.STATUS_INVALID_STATE, "the session can no longer be used"),
    };
    errdefer allocator.free(tool_result.result_json);
    var out = Writer.init();
    defer out.deinit();
    writeShell(&out, tool_result.result_json, tool_result.message_count_before + 1) catch return auth.outOfMemory(failure);
    const encoded = out.finish() catch return auth.outOfMemory(failure);
    allocator.free(tool_result.result_json);
    return .{ .record = .{ .result_json = encoded, .message_count_before = tool_result.message_count_before } };
}

fn writeShell(out: *Writer, result_json: []const u8, message_position: usize) !void {
    try out.raw("{\"result\":");
    try out.string(result_json);
    try out.raw(",\"message_position\":");
    try out.number(message_position);
    try out.raw("}");
}

pub fn reloadHooks(session: *agent_session.AgentSession, failure: *Failure) Error![]u8 {
    const summary = session.reloadHooks() catch |err| return switch (err) {
        error.OutOfMemory => auth.outOfMemory(failure),
        error.SessionBusy => auth.refuse(failure, wire.STATUS_BUSY, "hooks reload only while the session is idle"),
        error.InvalidSessionState => auth.refuse(failure, wire.STATUS_INVALID_STATE, "the session can no longer be used"),
    };
    var out = Writer.init();
    defer out.deinit();
    writeHooks(&out, summary, session.hookDiagnostics()) catch return auth.outOfMemory(failure);
    return out.finish() catch auth.outOfMemory(failure);
}

fn writeHooks(out: *Writer, summary: agent_session.AgentSession.HookSummary, problems: anytype) !void {
    try out.raw("{\"pre_tool_use\":");
    try out.number(summary.pre_tool_use);
    try out.raw(",\"post_tool_use\":");
    try out.number(summary.post_tool_use);
    try out.raw(",\"stop\":");
    try out.number(summary.stop);
    try out.raw(",\"pre_compact\":");
    try out.number(summary.pre_compact);
    try out.raw(",\"post_compact\":");
    try out.number(summary.post_compact);
    try out.raw(",\"problems\":[");
    for (problems, 0..) |entry, index| {
        if (index > 0) try out.raw(",");
        try out.raw("{\"kind\":");
        try out.string(@tagName(entry.kind));
        try out.raw(",\"source\":");
        try out.string(entry.source);
        try out.raw(",\"location\":");
        try out.string(entry.location);
        try out.raw(",\"message\":");
        try out.string(entry.message);
        try out.raw("}");
    }
    try out.raw("]}");
}
