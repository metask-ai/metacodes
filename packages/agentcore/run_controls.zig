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
const model_tiers = @import("metacodes-ai").api.model_tiers;
const ReasoningEffort = @import("metacodes-ai").types.ReasoningEffort;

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

const TierRequest = struct {
    model: ?[]const u8 = null,
    effort: ?ReasoningEffort = null,

    fn spec(self: ?TierRequest) model_tiers.TierSpec {
        const tier = self orelse return .{};
        return .{ .model = if (tier.model) |model| @constCast(model) else null, .effort = tier.effort };
    }
};

const TiersRequest = struct {
    low: ?TierRequest = null,
    mid: ?TierRequest = null,
    high: ?TierRequest = null,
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
    background_job_notifications: bool = false,
    project_instructions: bool = false,
    session_start_date: bool = false,
    defer_mcp_tools: bool = false,
    harnessmm: bool = false,
    rsi: bool = false,
    rsi_policy: ?[]const u8 = null,
    model_tiers: ?TiersRequest = null,
    configured_mcp: bool = false,
    request_overrides: run_policy.RequestOverrides = .{},
    host_command: ?[]const u8 = null,
};

pub fn parsePolicy(arena: std.mem.Allocator, request_json: []const u8, failure: *Failure) Error!run_policy.RunPolicy {
    const policy = try decodePolicy(arena, request_json, failure);
    if (run_policy.firstProblem(policy)) |problem|
        return provider.reject(failure, wire.STATUS_INVALID_ARGUMENT, "the run policy is not valid", "invalid_run_policy", &.{.{ .key = "problem", .value = problem.field() }});
    return policy;
}

fn decodePolicy(arena: std.mem.Allocator, request_json: []const u8, failure: *Failure) Error!run_policy.RunPolicy {
    const request = try provider.parse(PolicyRequest, arena, request_json, failure);
    return policyFromRequest(request);
}

fn policyFromRequest(request: PolicyRequest) run_policy.RunPolicy {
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
        .background_job_notifications = request.background_job_notifications,
        .project_instructions = request.project_instructions,
        .session_start_date = request.session_start_date,
        .defer_mcp_tools = request.defer_mcp_tools,
        .configured_mcp = request.configured_mcp,
        .request_overrides = request.request_overrides,
        .host_command = request.host_command,
        .harnessmm = request.harnessmm,
        .rsi = request.rsi,
        .rsi_policy = request.rsi_policy,
        .model_tiers = if (request.model_tiers) |tiers| .{
            .low = TierRequest.spec(tiers.low),
            .mid = TierRequest.spec(tiers.mid),
            .high = TierRequest.spec(tiers.high),
        } else null,
    };
    return policy;
}

pub fn patchPolicy(arena: std.mem.Allocator, value: std.json.Value, base: run_policy.RunPolicy, failure: *Failure) Error!run_policy.RunPolicy {
    if (value != .object) return provider.invalid(failure, "invalid_run_policy_patch", &.{});
    var result = base;
    const fields = .{ "cost_budget_usd", "check_gate", "isolated_verifier", "learning_turn", "test_integrity", "stall_gate", "delivery_cadence", "progress_updates_observe" };
    for (value.object.keys()) |key| {
        var found = false;
        inline for (fields) |field| {
            if (std.mem.eql(u8, key, field)) found = true;
        }
        if (!found) return provider.invalid(failure, "invalid_run_policy_patch", &.{});
    }
    const request = std.json.parseFromValueLeaky(PolicyRequest, arena, value, .{}) catch |err| return switch (err) {
        error.OutOfMemory => auth.outOfMemory(failure),
        else => provider.invalid(failure, "invalid_run_policy_patch", &.{}),
    };
    const patch = policyFromRequest(request);
    inline for (fields) |field| {
        if (value.object.contains(field)) @field(result, field) = @field(patch, field);
    }
    if (run_policy.firstProblem(result)) |problem|
        return provider.reject(failure, wire.STATUS_INVALID_ARGUMENT, "the run policy is not valid", "invalid_run_policy", &.{.{ .key = "problem", .value = problem.field() }});
    return result;
}

pub fn setRunPolicy(session: *agent_session.AgentSession, request_json: []const u8, configured_available: bool, failure: *Failure) Error![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const policy = try parsePolicy(arena_state.allocator(), request_json, failure);
    if (policy.configured_mcp and !configured_available)
        return provider.reject(failure, wire.STATUS_INVALID_ARGUMENT, "configured MCP servers need mcp->connect_configured on the Runtime first", "invalid_run_policy", &.{.{ .key = "problem", .value = "configured_mcp" }});
    if (policy.defer_mcp_tools and !(session.tools.contains("ToolSearch") and session.tools.contains("CallTool")))
        return provider.reject(failure, wire.STATUS_INVALID_ARGUMENT, "deferred MCP tools need the Session to offer ToolSearch and CallTool", "invalid_run_policy", &.{.{ .key = "problem", .value = "defer_mcp_tools" }});
    session.setRunPolicy(policy) catch |err| return switch (err) {
        error.OutOfMemory => auth.outOfMemory(failure),
        error.InvalidRunPolicy => provider.reject(failure, wire.STATUS_INVALID_ARGUMENT, "the run policy is not valid", "invalid_run_policy", &.{.{ .key = "problem", .value = if (run_policy.firstProblem(policy)) |found| found.field() else "policy" }}),
        error.RsiPolicyUnusable => provider.reject(failure, wire.STATUS_INVALID_ARGUMENT, "the RSI policy file cannot be read or is not valid", "invalid_run_policy", &.{.{ .key = "problem", .value = "rsi_policy" }}),
        error.SessionBusy => auth.refuse(failure, wire.STATUS_BUSY, "the run policy changes only while the session is idle"),
        error.InvalidSessionState => auth.refuse(failure, wire.STATUS_INVALID_STATE, "the session can no longer be used"),
    };
    var out = Writer.init();
    defer out.deinit();
    writePolicy(&out, session.runPolicy()) catch return auth.outOfMemory(failure);
    return out.finish() catch auth.outOfMemory(failure);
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
    try out.raw(",\"background_job_notifications\":");
    try out.boolean(policy.background_job_notifications);
    try out.raw(",\"project_instructions\":");
    try out.boolean(policy.project_instructions);
    try out.raw(",\"session_start_date\":");
    try out.boolean(policy.session_start_date);
    try out.raw(",\"defer_mcp_tools\":");
    try out.boolean(policy.defer_mcp_tools);
    try out.raw(",\"harnessmm\":");
    try out.boolean(policy.harnessmm);
    try out.raw(",\"rsi\":");
    try out.boolean(policy.rsi);
    try out.raw(",\"rsi_policy\":");
    try out.optionalString(policy.rsi_policy);
    try out.raw(",\"configured_mcp\":");
    try out.boolean(policy.configured_mcp);
    const overrides = policy.request_overrides;
    try out.raw(",\"request_overrides\":{\"temperature\":");
    try out.optionalNumber(overrides.temperature);
    try out.raw(",\"top_p\":");
    try out.optionalNumber(overrides.top_p);
    try out.raw(",\"max_tokens\":");
    try out.optionalNumber(overrides.max_tokens);
    try out.raw(",\"prompt_cache_key\":");
    try out.optionalString(overrides.prompt_cache_key);
    try out.raw(",\"parallel_tool_calls\":");
    if (overrides.parallel_tool_calls) |value| try out.boolean(value) else try out.raw("null");
    try out.raw(",\"response_format\":");
    try out.optionalString(if (overrides.response_format) |format| @tagName(format) else null);
    try out.raw("}");
    try out.raw(",\"model_tiers\":");
    if (policy.model_tiers) |tiers| {
        try out.raw("{\"low\":");
        try writeTier(out, tiers.low);
        try out.raw(",\"mid\":");
        try writeTier(out, tiers.mid);
        try out.raw(",\"high\":");
        try writeTier(out, tiers.high);
        try out.raw("}");
    } else try out.raw("null");
    try out.raw(",\"host_command\":");
    try out.optionalString(policy.host_command);
    try out.raw("}");
}

fn writeTier(out: *Writer, spec: model_tiers.TierSpec) !void {
    try out.raw("{\"model\":");
    try out.optionalString(spec.model);
    try out.raw(",\"effort\":");
    if (spec.effort) |effort| try out.string(@tagName(effort)) else try out.raw("null");
    try out.raw("}");
}

const ShellRequest = struct {
    command: []const u8,
    operation_id: ?u64 = null,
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
    const operation: agent_session.AgentSession.ShellOperation = if (request.operation_id) |id| blk: {
        if (id == 0) return provider.reject(failure, wire.STATUS_INVALID_ARGUMENT, "operation_id must be nonzero", "invalid_operation_id", &.{});
        break :blk .{ .id = id };
    } else .unaddressed;
    const tool_result = session.runShell(allocator, request.command, operation) catch |err| return switch (err) {
        error.OutOfMemory => auth.outOfMemory(failure),
        error.StaleOperation => provider.reject(failure, wire.STATUS_INVALID_ARGUMENT, "operation_id is not greater than every operation_id this session has admitted", "stale_operation_id", &.{}),
        error.EmptyCommand => provider.invalid(failure, "empty_command", &.{}),
        error.ShellUnavailable => provider.reject(failure, wire.STATUS_INVALID_STATE, "the session has no shell tool", "shell_unavailable", &.{}),
        error.ShellFailed => provider.reject(failure, wire.STATUS_CORE_ERROR, "the shell command could not be started", "shell_failed", &.{}),
        error.SessionBusy => auth.refuse(failure, wire.STATUS_BUSY, "a shell command runs only while the session is idle"),
        error.InvalidSessionState => auth.refuse(failure, wire.STATUS_INVALID_STATE, "the session can no longer be used"),
    };
    errdefer allocator.free(tool_result.result_json);
    errdefer session.discardShellRecord(tool_result) catch {};
    var out = Writer.init();
    defer out.deinit();
    writeShell(&out, tool_result.result_json, tool_result.message_count_before + 1, tool_result.outcome) catch return auth.outOfMemory(failure);
    const encoded = out.finish() catch return auth.outOfMemory(failure);
    allocator.free(tool_result.result_json);
    return .{ .record = .{ .result_json = encoded, .message_count_before = tool_result.message_count_before, .outcome = tool_result.outcome } };
}

fn writeShell(out: *Writer, result_json: []const u8, message_position: usize, outcome: agent_session.AgentSession.ShellOutcome) !void {
    try out.raw("{\"result\":");
    try out.string(result_json);
    try out.raw(",\"message_position\":");
    try out.number(message_position);
    switch (outcome) {
        .completed => {},
        .interrupted => try out.raw(",\"interrupted\":true"),
    }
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

const OverrideFields = @import("metacodes-ai").api.request_overrides.OverrideFields;

const UnsentWire = struct { protocol: []const u8, label: []const u8 };

fn unsentWire(unsent: agent_session.UnsentOverrides) UnsentWire {
    return switch (unsent.kind) {
        .anthropic => .{ .protocol = "anthropic_messages", .label = "Anthropic Messages" },
        .openai => switch (unsent.openai_protocol) {
            .chat_completions => .{ .protocol = "openai_chat", .label = "OpenAI Chat Completions" },
            .responses => .{ .protocol = "openai_responses", .label = "OpenAI Responses" },
        },
        .gemini => .{ .protocol = "gemini_generate_content", .label = "Gemini" },
        .bedrock => .{ .protocol = "bedrock_converse", .label = "Bedrock Converse" },
    };
}

pub fn encodeUnsentOverridesEvent(a: std.mem.Allocator, unsent: agent_session.UnsentOverrides) ![]u8 {
    const route = unsentWire(unsent);
    var names: std.ArrayList(u8) = .empty;
    defer names.deinit(a);
    var fields: std.ArrayList(u8) = .empty;
    defer fields.deinit(a);
    inline for (comptime std.meta.tags(OverrideFields.Field)) |field| {
        if (unsent.fields.has(field)) {
            if (names.items.len > 0) {
                try names.appendSlice(a, ", ");
                try fields.append(a, ',');
            }
            try names.appendSlice(a, @tagName(field));
            try fields.appendSlice(a, "\"" ++ @tagName(field) ++ "\"");
        }
    }
    const message = try std.fmt.allocPrint(a, "Not sent on {s}: {s}.", .{ route.label, names.items });
    defer a.free(message);
    return std.fmt.allocPrint(a, "{{\"request_overrides_unsent\":{{\"fields\":[{s}],\"protocol\":\"{s}\",\"message\":{f}}}}}", .{ fields.items, route.protocol, std.json.fmt(message, .{}) });
}

test "request_overrides_unsent names each unsent override in order, the route's protocol and one message" {
    const json = try encodeUnsentOverridesEvent(std.testing.allocator, .{
        .fields = .{ .response_format = true, .temperature = true },
        .kind = .bedrock,
        .openai_protocol = .chat_completions,
    });
    defer std.testing.allocator.free(json);
    try std.testing.expectEqualStrings(
        "{\"request_overrides_unsent\":{\"fields\":[\"temperature\",\"response_format\"],\"protocol\":\"bedrock_converse\",\"message\":\"Not sent on Bedrock Converse: temperature, response_format.\"}}",
        json,
    );
}
