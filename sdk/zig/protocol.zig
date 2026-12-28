//! Typed JSON protocol shipped beside the AgentCore binary ABI v1.
//!
//! This module is source-free: it mirrors the stable wire contract without
//! importing metacodes implementation modules. Known payloads ignore additive
//! fields. Unknown observation events are preserved for forward compatibility;
//! unknown UI/control messages and invalid known payloads fail closed.

const std = @import("std");

pub const AgentJob = struct {
    kind: []const u8,
    id: []const u8,
    status: enum { running, done, failed, killed },
    description: []const u8,
    agent_type: []const u8,
    foreground: bool,
    turns: u32,
    tool_calls: u32,
    tokens: u64,
    started_ms: i64,
    current_tool: ?[]const u8 = null,
    current_tool_input: ?[]const u8 = null,
};

pub fn decodeAgentJob(allocator: std.mem.Allocator, encoded: []const u8) DecodeError!std.json.Parsed(AgentJob) {
    const parsed = std.json.parseFromSlice(AgentJob, allocator, encoded, .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = true,
        .duplicate_field_behavior = .@"error",
    }) catch |err| return normalizeDecodeError(err);
    errdefer parsed.deinit();
    if (!std.mem.eql(u8, parsed.value.kind, "agent") or parsed.value.id.len == 0) return error.InvalidPayload;
    return parsed;
}

test "agent action projection preserves unknown old fields and known empty actions" {
    const a = std.testing.allocator;
    const prefix = "{\"kind\":\"agent\",\"id\":\"agent_1\",\"status\":\"running\",\"description\":\"probe\",\"agent_type\":\"Explore\",\"foreground\":false,\"turns\":0,\"tool_calls\":0,\"tokens\":0,\"started_ms\":1";
    var legacy = try decodeAgentJob(a, prefix ++ "}");
    defer legacy.deinit();
    try std.testing.expect(legacy.value.current_tool == null);
    try std.testing.expect(legacy.value.current_tool_input == null);
    var empty = try decodeAgentJob(a, prefix ++ ",\"current_tool\":\"\",\"current_tool_input\":\"\"}");
    defer empty.deinit();
    try std.testing.expectEqualStrings("", empty.value.current_tool.?);
    try std.testing.expectEqualStrings("", empty.value.current_tool_input.?);
    try std.testing.expectError(error.InvalidPayload, decodeAgentJob(a, prefix ++ ",\"current_tool\":false}"));
}

pub const ScheduledJob = struct {
    kind: []const u8,
    id: []const u8,
    next_fire_unix: i64,
    recurring: ?[]const u8,
    dynamic_wakeup: ?bool = null,
};

pub fn decodeScheduledJob(allocator: std.mem.Allocator, encoded: []const u8) DecodeError!std.json.Parsed(ScheduledJob) {
    const parsed = std.json.parseFromSlice(ScheduledJob, allocator, encoded, .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = true,
        .duplicate_field_behavior = .@"error",
    }) catch |err| return normalizeDecodeError(err);
    errdefer parsed.deinit();
    if (!std.mem.eql(u8, parsed.value.kind, "scheduled") or parsed.value.id.len != 12) return error.InvalidPayload;
    for (parsed.value.id) |c| if (!std.ascii.isDigit(c) and !(c >= 'a' and c <= 'f')) return error.InvalidPayload;
    return parsed;
}

test "scheduled job decoder preserves unknown dynamic wakeup identity from old libraries" {
    const a = std.testing.allocator;
    const prefix = "{\"kind\":\"scheduled\",\"id\":\"0123456789ab\",\"next_fire_unix\":42,\"recurring\":null";
    var legacy = try decodeScheduledJob(a, prefix ++ "}");
    defer legacy.deinit();
    try std.testing.expect(legacy.value.dynamic_wakeup == null);
    inline for (.{ false, true }) |dynamic| {
        var parsed = try decodeScheduledJob(a, prefix ++ ",\"dynamic_wakeup\":" ++ (if (dynamic) "true" else "false") ++ "}");
        defer parsed.deinit();
        try std.testing.expectEqual(@as(?bool, dynamic), parsed.value.dynamic_wakeup);
    }
    try std.testing.expectError(error.InvalidPayload, decodeScheduledJob(a, prefix ++ ",\"dynamic_wakeup\":\"false\"}"));
}

pub const PermissionChoice = enum {
    deny_once,
    deny_session,
    allow_once,
    allow_session,
    deny_tool,
    allow_tool,
};

pub const PermissionDecision = enum {
    deny,
    ask,
    allow,
};

pub const PermissionDecisionSource = enum {
    core_safety,
    active_skill,
    explicit_deny,
    session_deny,
    explicit_ask,
    explicit_allow,
    session_allow,
    builtin_classification,
    mode_fallback,
    callback,
};

pub const PermissionCallbackOutcome = enum {
    answered,
    user_cancelled,
    unavailable,
    contract_failure,
};

pub const PermissionToolNamespace = enum {
    builtin,
    host,
    mcp,
};

pub const PermissionTool = struct {
    namespace: PermissionToolNamespace,
    name: []const u8,
    binding: []const u8,
    server: ?[]const u8 = null,
};

/// How far a Session answer reaches. `exact_arguments`: the same Tool and the
/// same canonical arguments. `file_target`: built-in Write or Edit on the
/// same canonical file, whatever the content or edit strings.
pub const PermissionCandidateScope = enum {
    exact_arguments,
    file_target,
};

pub const PermissionCandidate = struct {
    rule_id: []const u8,
    scope: PermissionCandidateScope,
    /// `file_target`: the canonical file the Session answer covers, to show
    /// the user. Always present on the wire; null for `exact_arguments`.
    target: ?[]const u8,
};

/// Exact Revision 36 Permission callback request. Unlike AskUserQuestion this
/// is a flat typed object, identified by `type == "permission"`. `reason` is
/// present only as "credential_to_file" for a call that writes a stored
/// password out.
pub const PermissionRequest = struct {
    type: []const u8,
    request_id: []const u8,
    session_id: []const u8,
    run_id: u64,
    tool_call_id: []const u8,
    hard_to_undo: bool,
    tool: PermissionTool,
    canonical_arguments_digest: []const u8,
    policy_generation: u64,
    arguments_json: []const u8,
    responses: []const PermissionChoice,
    candidate: ?PermissionCandidate,
    reason: ?[]const u8 = null,
};

/// The response echoes the request and policy generation. Session-scoped
/// choices additionally echo the exact candidate rule id.
pub const PermissionResponse = struct {
    permission: PermissionChoice,
    request_id: []const u8,
    policy_generation: u64,
    rule_id: ?[]const u8 = null,
};

/// Normalized observation emitted for every canonical Permission decision or
/// callback outcome. It contains identities and digests, never credentials or
/// raw Tool arguments.
pub const PermissionProvenance = struct {
    decision: PermissionDecision,
    source: PermissionDecisionSource,
    matched_rule_id: ?[]const u8,
    session_id: []const u8,
    run_id: u64,
    tool_call_id: []const u8,
    request_id: ?[]const u8,
    tool: PermissionTool,
    canonical_arguments_digest: []const u8,
    policy_generation: u64,
    used_session_rule: bool,
    callback_outcome: ?PermissionCallbackOutcome,
    response: ?PermissionChoice,
};

pub const UsageDelta = struct {
    input_tokens: u64 = 0,
    output_tokens: u64 = 0,
    cache_read_input_tokens: u64 = 0,
    cache_creation_input_tokens: u64 = 0,
};

pub const RunStatePhase = enum {
    starting,
    waiting,
    generating,
    executing_tools,
    waiting_ui,
    retrying,
    compacting,
    finalizing,
    completed,
    failed,
    aborted,
    poisoned,
};

pub const RunStateTool = struct {
    tool_call_id: []const u8,
    name: []const u8,
};

/// What a `waiting` Run waits for before its first request.
pub const RunWaitReason = enum {
    /// The Session's TinyKG knowledge graph, still starting.
    knowledge_graph,
};

pub const RunState = struct {
    run_id: u64,
    transition_seq: u64,
    phase: RunStatePhase,
    turn: u32,
    tool_calls: u32,
    in_flight_tools: []const RunStateTool,
    /// Set exactly when `phase` is `waiting`.
    waiting_for: ?RunWaitReason = null,
};

/// What kind of model failure this was: transport facts and the provider's
/// technical error types, never billing. `payment_required` is HTTP 402.
pub const ModelErrorCategory = enum {
    authentication,
    permission,
    payment_required,
    not_found,
    invalid_request,
    context_window,
    rate_limited,
    overloaded,
    server_error,
    timeout,
    connection,
    stream_interrupted,
    output_limit,
    unexpected_html,
    unknown,
};

/// Whether sending the same request again can be expected to help. `unknown`
/// when an upstream code AgentCore does not recognize qualifies the answer.
pub const ModelErrorRetry = enum { retryable, not_retryable, unknown };

/// Why a Run stopped with `STOP_API_ERROR`. Exactly one per such Run, before
/// its terminal `run_state`. Status and stop reason are unchanged by it.
pub const ModelError = struct {
    run_id: u64,
    category: ModelErrorCategory,
    /// The upstream's most specific identifier, as sent: never interpreted, so
    /// a code no version of this SDK has heard of still arrives. Null if none.
    code: ?[]const u8 = null,
    /// The upstream's `type`, when it sent one.
    type: ?[]const u8 = null,
    /// Safe to display: redacted, bounded, free of control bytes. Never empty.
    message: []const u8,
    http_status: ?u16 = null,
    request_id: ?[]const u8 = null,
    retry: ModelErrorRetry,
    retry_after_ms: ?u64 = null,
    /// Physical attempts of the request that failed.
    attempts: u32,
    /// A string field above was cut at its size limit.
    truncated: bool = false,
    synthetic_message: bool = false,
    elapsed_ms: u64 = 0,
};

pub const FileReferenceLocator = union(enum) {
    workspace_path: []const u8,
    absolute_path: []const u8,
    uri: []const u8,
};

pub const FileReferencePosition = struct {
    line: u32,
    column: u32,
};

pub const FileReferenceRange = struct {
    start: FileReferencePosition,
    end: FileReferencePosition,
};

pub const FileReference = struct {
    locator: FileReferenceLocator,
    title: []const u8,
    kind: []const u8,
    range: ?FileReferenceRange = null,
};

pub const MAX_FILE_REFS_PER_TOOL_RESULT_V1: usize = 32;
pub const MAX_FILE_REF_PATH_BYTES_V1: usize = 4096;
pub const MAX_FILE_REF_URI_BYTES_V1: usize = 8192;
pub const MAX_FILE_REF_TITLE_BYTES_V1: usize = 256;
pub const MAX_FILE_REF_KIND_BYTES_V1: usize = 64;

/// What happened to one target in a typed file-tool invocation.
pub const FileChangeKind = enum {
    created,
    modified,
    deleted,
    moved,
};

/// Whether the intended per-file change reached the filesystem.
pub const FileChangeStatus = enum {
    applied,
    no_change,
    failed,
    rejected,
    partial,
};

/// One actual file-tool outcome. Every slice is owned by the
/// `ParsedCoreEvent` returned by `decodeCoreEvent`.
pub const FileChangeRecord = struct {
    locator: FileReferenceLocator,
    from_locator: ?FileReferenceLocator = null,
    kind: FileChangeKind,
    status: FileChangeStatus,
    tool: []const u8,
    tool_use_id: []const u8,
    agent_depth: u8,
    before_bytes: u64,
    after_bytes: u64,
    unified_diff: ?[]const u8 = null,
    diff_complete: bool = true,
};

pub const MAX_FILE_CHANGES_PER_TOOL_RESULT_V1: usize = 64;
pub const MAX_UNIFIED_DIFF_BYTES_V1: usize = 256 * 1024;

/// AgentLoop's authoritative classification of one closed visible-output
/// segment. Consumers must not infer these states from Provider stream edges.
pub const OutputSegmentDisposition = enum {
    commentary,
    final,
    continued,
    partial,
    discarded,
};

/// Where a section of the system prompt came from (#184).
pub const PromptSectionOrigin = enum {
    kernel,
    host,
};

/// What a Host may do with a section: `locked` and `generated` never change;
/// `replaceable` takes new text; `removable` takes new text or is removed.
pub const PromptSectionClass = enum {
    locked,
    replaceable,
    removable,
    generated,
};

/// One section of a rendered system prompt, in render order.
pub const PromptManifestSection = struct {
    id: []const u8,
    order: i64,
    origin: PromptSectionOrigin,
    class: PromptSectionClass,
    /// Lowercase hex SHA-256 of the section text.
    sha256: []const u8,
};

/// What a rendered system prompt is made of, and the lowercase hex SHA-256
/// of the whole prompt.
pub const PromptManifest = struct {
    sha256: []const u8,
    sections: []const PromptManifestSection,
};

pub const MAX_PROMPT_MANIFEST_SECTIONS_V1: usize = 128;

/// Revision 23: a Session goal's status. `usage_limited` and
/// `budget_limited` are reached by the runtime, never requested.
pub const GoalStatus = enum { active, paused, blocked, usage_limited, budget_limited, complete };

/// Revision 23: a Session goal, as `goal->get` writes it under `"goal"` and
/// a `goal_updated` event carries it. Tokens are non-cached input plus
/// output; time is the wall time of the Runs that charged it.
pub const Goal = struct {
    id: []const u8,
    objective: []const u8,
    status: GoalStatus,
    token_budget: ?u64,
    tokens_used: u64,
    time_used_ms: u64,
    created_at_ms: i64,
    updated_at_ms: i64,
};

/// `goal->get`'s document.
pub const GoalDocument = struct {
    goal: ?Goal,
};

pub const PromptSectionOp = enum {
    add,
    replace,
    remove,
};

/// One entry of a Session prompt profile, as `describe` reports it.
pub const PromptProfileSection = struct {
    op: PromptSectionOp,
    id: []const u8,
    order: i64,
    text: []const u8,
    interpolate: bool,
};

pub const MAX_PROMPT_PROFILE_SECTIONS_V1: usize = 64;

pub const TeamworkSnapshot = struct {
    run_id: []const u8,
    goal: []const u8,
    phase: []const u8,
    done: u32,
    total: u32,
    seats: []const struct { id: []const u8, role: []const u8, harness: []const u8, status: []const u8 },
    budget: struct { cap_usd: f64, spent_usd: f64 },
    audit: struct { used: u32, max: u32, last: ?[]const u8 },
    candidates: []const struct { candidate: u32, status: []const u8 },
};

pub const WaitNoticeKind = enum {
    waiting_head,
    retrying_head_timeout,
    waiting_body,
    @"unreachable",
    connection_dropped,
    service_busy,
};

pub const RetryReason = enum {
    connection_failed,
    dns_failed,
    head_timeout,
    tls_failed,
    rate_limited,
    overloaded,
    server_error,
    stream_interrupted,
};

pub const WaitNotice = struct {
    seq: u64 = 0,
    active: bool,
    kind: WaitNoticeKind,
    elapsed_ms: u64 = 0,
    remaining_delay_ms: u64 = 0,
    attempt: u32 = 0,
    max: u32 = 0,
    reason: ?RetryReason = null,
    leave_recovery_note: bool = false,
    outage_elapsed_ms: u64 = 0,
};

pub const RetryAttempt = struct {
    attempt: u32,
    max: u32,
    outage_elapsed_ms: u64 = 0,
    reason: RetryReason = .connection_failed,
};

pub const CoreEvent = union(enum) {
    text_chunk: []const u8,
    thinking_chunk: []const u8,
    output_segment_begin: struct {
        index: u32,
        turn: u32,
        group: u32,
    },
    output_segment_end: struct {
        index: u32,
        turn: u32,
        group: u32,
        disposition: OutputSegmentDisposition,
        bytes: u64,
    },
    /// Revision 28 (#452): a Run re-issues a provider attempt that showed
    /// output (each request's own re-issue, #461, or under its
    /// `RunOptionsV1.stream_retry_budget`), and the `thinking_chunk`s delivered
    /// while visible-output segment `index` was open (`bytes` in total) belong
    /// to that withdrawn attempt: remove them, as a `discarded` segment's text.
    /// Follows that segment's `output_segment_end`; `turn` is 1-based and
    /// `bytes` is never zero.
    thinking_discarded: struct {
        index: u32,
        turn: u32,
        group: u32,
        bytes: u64,
    },
    tool_start: struct {
        id: []const u8,
        name: []const u8,
        input: []const u8,
    },
    tool_progress: struct {
        id: []const u8,
        text: []const u8,
    },
    progress: struct {
        turn: u32,
        tool_name: []const u8,
        tool_input: []const u8,
        tool_calls: u32,
    },
    tool_result: struct {
        id: []const u8,
        name: []const u8,
        input: []const u8,
        content: []const u8,
        is_error: bool,
        elapsed_ms: u64 = 0,
        file_refs: ?[]const FileReference = null,
    },
    file_changes: struct {
        id: []const u8,
        name: []const u8,
        changes: []const FileChangeRecord,
        overflow: bool = false,
        lost: bool = false,
    },
    usage: UsageDelta,
    context_warning: struct {
        current_tokens: u64,
        warning_threshold: u64,
        auto_compact_threshold: u64,
        blocking_limit: u64,
        level: []const u8,
    },
    auto_compact: struct {
        dropped: u32,
        kept: u32,
        before_tokens: u64 = 0,
        after_tokens: u64 = 0,
        cause: []const u8 = "trigger",
    },
    retry_notice: struct {
        attempt: u32,
        next_attempt: u32 = 0,
        max: u32,
        delay_ms: u64,
        outage_elapsed_ms: u64 = 0,
        retracted_visible_output: bool = false,
        reason: RetryReason = .connection_failed,
    },
    wait_notice: WaitNotice,
    retry_attempt: RetryAttempt,
    /// Revision 20: an input accepted by `submit_input` was appended to the
    /// Conversation as a user record before request `turn` (1-based).
    /// `sequence` is its receipt sequence; within a Run they arrive strictly
    /// increasing, in Conversation order. Adoption is not provider receipt.
    /// A missed event proves nothing: reconcile with the RunResultV1 counts.
    input_adopted: struct {
        input_id: u64,
        sequence: u32,
        turn: u32,
    },
    run_state: RunState,
    /// The structured reason a Run stopped with `STOP_API_ERROR`.
    model_error: ModelError,
    permission_provenance: PermissionProvenance,
    /// The system prompt this Run sends differs from the previous Run's (the
    /// Session's first Run, a profile change, a model or tool-surface change).
    /// Delivered once, before the Run's first provider request.
    prompt_manifest: PromptManifest,
    /// Revision 23: the Session's goal changed during a Run - its budget ran
    /// out (`budget_limited`), or the Run ended and its usage and time are on
    /// the goal.
    goal_updated: Goal,
    /// The model asked the Host to notify the user with `PushNotification`.
    notification: struct {
        message: []const u8,
    },
    stream_begin: ?struct {},
    clear_current_tool: ?struct {},
    ui_request_resolved: ?struct {},
    config_changed: struct { mode: []const u8 },
    session_lifecycle: union(enum) { created: []const u8, closed: []const u8 },
    agent_lifecycle: union(enum) {
        spawned: struct { id: []const u8, agent_type: []const u8, desc: []const u8, foreground: bool },
        status: struct { id: []const u8, state: []const u8, turns: u32, tool_calls: u32 },
        done: struct { id: []const u8, state: []const u8, turns: u32, tool_calls: u32, tokens: u64 },
    },
    tasks_changed: union(enum) {
        invalidated,
        task: struct { id: []const u8, state: []const u8, claimed_by: []const u8 },
    },
    diag_turn_begin: struct { trace_id: [12]u8, depth: u8, turn: u32 },
    diag_turn_end: struct { trace_id: [12]u8, depth: u8, turn: u32, tool_calls: u32 },
    diag_model_request: struct { trace_id: [12]u8, depth: u8, turn: u32, attempt: u32, elapsed_ms: u64, outcome: []const u8 },
    diag_compact_request: struct { trace_id: [12]u8, depth: u8, turn: u32, elapsed_ms: u64, outcome: []const u8, cause: []const u8 },
    diag_compact_begin: struct { trace_id: [12]u8, depth: u8, turn: u32, cause: []const u8 },
    diag_compact_end: struct { trace_id: [12]u8, depth: u8, turn: u32, elapsed_ms: u64, outcome: []const u8, cause: []const u8 },
    diag_tool_stage: struct { trace_id: [12]u8, depth: u8, turn: u32, tool_calls: u32, elapsed_ms: u64 },
    diag_breaker_tripped: struct { trace_id: [12]u8, depth: u8, same_err_count: u32 },
    diag_cache_break: struct { trace_id: [12]u8, depth: u8, cache_read: u64, cache_creation: u64 },
    diag_continuation: struct { trace_id: [12]u8, depth: u8, n: u32, max: u32 },
    diag_run_end: struct { trace_id: [12]u8, depth: u8, turns: u32, tool_calls: u32, stop_reason_name: []const u8 },
    context_projection: struct {
        kind: []const u8,
        changed_items: u32,
        bytes_before: u64,
        bytes_after: u64,
        active_messages: u32,
        cause: []const u8,
    },
    policy_decision: struct {
        trace_id: [12]u8,
        depth: u8,
        id: []const u8,
        tool: []const u8,
        decision: []const u8,
        source: []const u8,
        allowed: bool,
    },
    environment_fault: struct {
        tool: []const u8,
        code: []const u8,
        detail: []const u8,
        count: u32,
        limit: u32,
    },
    ui_request_pending: struct {
        tool_use_id: []const u8,
        request_json: []const u8,
    },
    set_current_tool: struct {
        name: []const u8,
    },
    stream_done,
    teamwork_snapshot: TeamworkSnapshot,
    teamwork_event: struct {
        change: struct { kind: []const u8, seat: ?[]const u8 = null, from: ?[]const u8, to: []const u8 },
        snapshot: TeamworkSnapshot,
    },
    request_overrides_unsent: RequestOverridesUnsent,
    session_title_updated: SessionTitleUpdated,
};

pub const RequestOverridesUnsent = struct {
    fields: []const []const u8,
    protocol: []const u8,
    message: []const u8,
};

pub const SessionTitleUpdatedUsage = struct {
    input_tokens: u64,
    output_tokens: u64,
    cost_usd: f64,
};

pub const SessionTitleUpdated = struct {
    session_id: []const u8,
    title: []const u8,
    display_label: []const u8,
    title_source: []const u8,
    usage: ?SessionTitleUpdatedUsage = null,
};

/// A valid, single-tag observation event added after this SDK was shipped.
/// `payload_json` is an owned, normalized JSON encoding of the tag payload.
pub const UnknownCoreEvent = struct {
    tag: []const u8,
    payload_json: []const u8,
};

pub const DecodedCoreEvent = union(enum) {
    known: CoreEvent,
    unknown: UnknownCoreEvent,
};

pub const AskOption = struct {
    label: []const u8,
    description: []const u8,
    preview: []const u8 = "",
};

pub const AskQuestion = struct {
    question: []const u8,
    header: []const u8,
    multi: bool,
    options: []const AskOption,
};

pub const MAX_ANSWER_VALUES_PER_QUESTION_V1: usize = 64;

pub const Answer = struct {
    values: []const []const u8,
};

pub const UiRequest = union(enum) {
    ask_question: []const AskQuestion,
    permission: PermissionRequest,
};

pub const UiResponse = union(enum) {
    answers: []const Answer,
    permission: PermissionResponse,
};

pub const SkillCatalogHealth = enum {
    healthy,
    degraded,
};

pub const SkillCatalogIssueCode = enum {
    invalid_definition,
    source_conflict,
    invalid_resource,
    invalid_invocation_name,
};

pub const SkillCatalogIssueKind = enum {
    invalid,
    unavailable,
    conflict,
};

pub const SkillCatalogResourceReason = enum {
    file_too_large,
    skill_too_large,
    too_many_files,
    too_many_entries,
    directory_too_deep,
    path_too_long,
    unsupported_entry,
    resource_unavailable,
    resource_changed,
};

pub const SkillSourceScope = enum {
    user,
    workspace,
};

pub const SkillArgumentSchema = struct {
    schema: []const u8,
    max_values: u32,
    names: []const []const u8,
};

pub const SkillSourceProjection = struct {
    provider_id: []const u8,
    source_scope: SkillSourceScope,
    source_instance_id: []const u8,
    contribution_id: []const u8,
};

pub const SkillDescriptor = struct {
    skill_id: []const u8,
    skill_policy_key: []const u8,
    invocation_name: []const u8,
    source: SkillSourceProjection,
    content_revision: []const u8,
    display_name: []const u8,
    description: []const u8,
    argument_hint: []const u8,
    user_invocable: bool,
    argument_schema: SkillArgumentSchema,
};

pub const SkillCatalogIssue = struct {
    kind: SkillCatalogIssueKind,
    code: SkillCatalogIssueCode,
    reason: ?SkillCatalogResourceReason,
    skill_policy_key: ?[]const u8,
    provider_id: []const u8,
    source_scope: SkillSourceScope,
    source_instance_id: []const u8,
};

/// Source-free projection of the `metask.skill-catalog/v1` descriptor.
/// It deliberately excludes Skill bodies, physical paths, and policy state.
pub const SkillCatalog = struct {
    schema: []const u8,
    catalog_scope_id: []const u8,
    catalog_revision: []const u8,
    health: SkillCatalogHealth,
    skills: []const SkillDescriptor,
    issues: []const SkillCatalogIssue,
};

pub const McpCatalogServer = struct {
    server_binding_identity: []const u8,
    namespace: []const u8,
    negotiated_protocol: []const u8,
    server_fingerprint: []const u8,
    cache_scope: []const u8,
    fresh: bool,
    ttl_remaining_ms: u64,
    tool_offset: u32,
    tool_count: u32,
};

pub const McpCatalogTool = struct {
    server_binding_identity: []const u8,
    canonical_name: []const u8,
    schema_fingerprint: []const u8,
    permission_binding: []const u8,
};

pub const McpCatalogIssue = struct {
    issue_id: []const u8,
    server_binding_identity: []const u8,
    tool_name: ?[]const u8,
    kind: []const u8,
    detail: []const u8,
};

pub const McpCatalog = struct {
    schema: []const u8,
    catalog_generation: u64,
    catalog_fingerprint: []const u8,
    servers: []const McpCatalogServer,
    tools: []const McpCatalogTool,
    issues: []const McpCatalogIssue,
};

pub const AuthoritySubsystem = enum {
    skill,
    permission,
    mcp,
};

pub const AuthorityIssueReason = enum {
    unavailable,
    identity_changed,
    schema_changed,
    policy_changed,
    authority_narrowed,
};

pub const AuthorityIssue = struct {
    issue_id: []const u8,
    subsystem: AuthoritySubsystem,
    reason: AuthorityIssueReason,
    skill_id: ?[]const u8,
    permission_rule_id: ?[]const u8,
    server_binding_identity: ?[]const u8,
    authority_binding: ?[]const u8,
    canonical_name: ?[]const u8,
};

pub const SessionMcpTool = struct {
    model_name: []const u8,
    namespace: []const u8,
    canonical_name: []const u8,
    server_binding_identity: []const u8,
    schema_fingerprint: []const u8,
    permission_binding: []const u8,
    negotiated_protocol: []const u8,
};

pub const LogicalSessionOrigin = enum {
    fresh,
    restored,
};

/// Revision 21: who answered whether a model takes image input. `unknown`
/// means nothing did; such a model is refused with
/// STATUS_IMAGE_INPUT_CAPABILITY_UNKNOWN until the Host declares it.
pub const ImageInputSource = enum { unknown, model_family, catalog, host };

pub const SessionLifecycle = enum {
    idle,
    busy,
    poisoned,
};

pub const RestoreHealth = enum {
    complete,
    degraded,
};

/// A Session's permission mode, named as its PERMISSION_* constant.
pub const PermissionMode = enum {
    default,
    accept_edits,
    auto,
    dont_ask,
    full_access,
};

pub const DurableBudgetOutcome = enum {
    none,
    budget_required,
    budget_exhausted,
    resource_limit,
};

pub const ProjectRules = enum { ignored, enforced };
pub const AbandonedRun = enum { fail_closed, record_abandoned };

pub const SessionDescription = struct {
    schema: []const u8,
    run_control: struct {
        project_rules: ProjectRules,
        abandoned_run: AbandonedRun,
        abandoned_notice: ?[]const u8 = null,
    },
    session_id: []const u8,
    origin: LogicalSessionOrigin,
    lifecycle: SessionLifecycle,
    registered: bool,
    last_run_id: u64,
    last_compact_id: u64,
    checkpoint_generation: u64,
    policy_generation: u64,
    /// The mode the next permission decision uses; `policy_generation` is
    /// the generation it belongs to.
    permission_mode: PermissionMode,
    catalog_generation: u64,
    model: []const u8,
    max_input_tokens: ?u32 = null,
    max_tokens: ?u32 = null,
    per_result_bytes: ?u32 = null,
    per_turn_bytes: ?u32 = null,
    /// Revision 21: whether `model` takes image input and who said so.
    image_input: struct {
        supported: bool,
        source: ImageInputSource,
    },
    conversation: struct {
        message_count: u64,
        compact_boundary: u64,
    },
    /// Revision 31: the context the next request carries (an estimate from
    /// the last reported usage onward), the model's input window, and the
    /// size `compact` acts past; below it `compact` changes nothing.
    context: struct {
        estimated_tokens: u64,
        window_tokens: u64,
        manual_compact_threshold: u64,
    },
    skill: struct {
        catalog_revision: ?[]const u8,
    },
    mcp: struct {
        selection_fingerprint: []const u8,
        tools: []const SessionMcpTool,
    },
    budget: struct {
        hard_bytes: u64,
        soft_bytes: u64,
        durable_usage_bytes: u64,
        available_bytes: u64,
        compaction_recommended: bool,
        last_outcome: DurableBudgetOutcome,
        required_bytes: u64,
    },
    restore: struct {
        health: RestoreHealth,
        invalidated_skill_authority: u32,
        invalidated_permission_rules: u32,
        invalidated_mcp_bindings: u32,
        issues: []const AuthorityIssue,
    },
    prompt: struct {
        /// The profile every Run renders from; empty without one.
        profile: []const PromptProfileSection,
        /// The latest Run's system prompt; null before the first Run.
        manifest: ?PromptManifest,
    },
    web_search: ?SessionWebSearch = null,
};

pub const WebSearchCredential = enum { own, route };

pub const SessionWebSearch = struct {
    base_url: []const u8,
    model: ?[]const u8 = null,
    auth_scheme: ?[]const u8 = null,
    credential: WebSearchCredential,
};

pub const WebSearchBackend = struct {
    base_url: []const u8,
    model: ?[]const u8 = null,
    api_key: ?[]const u8 = null,
    auth_scheme: ?[]const u8 = null,
};

pub const SetRouteRequest = struct {
    provider_kind_code: u32,
    protocol_kind_code: u32 = 0,
    base_url: ?[]const u8 = null,
    api_key: []const u8,
    model: []const u8,
    auth_scheme: ?[]const u8 = null,
    web_search: ?WebSearchBackend = null,
};

pub fn encodeSetRouteRequest(allocator: std.mem.Allocator, request: SetRouteRequest) error{OutOfMemory}![]u8 {
    return std.json.Stringify.valueAlloc(allocator, request, .{ .emit_null_optional_fields = false }) catch error.OutOfMemory;
}

pub const SkillRestoreDisposition = enum {
    not_bound,
    restored,
    narrowed,
    unavailable,
    changed,
};

pub const RestoreReport = struct {
    schema: []const u8,
    health: RestoreHealth,
    session_id: []const u8,
    checkpoint_generation: u64,
    policy_generation: u64,
    catalog_generation: u64,
    skill: struct {
        disposition: SkillRestoreDisposition,
        checkpoint_enabled: u32,
        restored_enabled: u32,
        invalidated: u32,
    },
    permission: struct {
        restored_rules: u32,
        invalidated_rules: u32,
    },
    mcp: struct {
        restored_bindings: u32,
        invalidated_bindings: u32,
    },
    issues: []const AuthorityIssue,
};

pub const ParsedCoreEvent = std.json.Parsed(DecodedCoreEvent);
pub const ParsedUiRequest = std.json.Parsed(UiRequest);
pub const ParsedUiResponse = std.json.Parsed(UiResponse);
pub const ParsedSkillCatalog = std.json.Parsed(SkillCatalog);
pub const ParsedMcpCatalog = std.json.Parsed(McpCatalog);
pub const ParsedSessionDescription = std.json.Parsed(SessionDescription);
pub const ParsedRestoreReport = std.json.Parsed(RestoreReport);

pub const MAX_SKILL_CATALOG_DESCRIPTOR_BYTES_V1: usize = 4 * 1024 * 1024;
pub const MAX_SKILL_CATALOG_SKILLS_V1: usize = 1024;
pub const MAX_SKILL_FILE_CONTENT_BYTES_V1: usize = 16 * 1024 * 1024;
pub const MAX_SKILL_CONTENT_BYTES_V1: usize = 32 * 1024 * 1024;
pub const MAX_SKILL_FILES_V1: usize = 1024;
pub const MAX_SKILL_ENTRIES_V1: usize = 4096;
pub const MAX_SKILL_DIRECTORY_DEPTH_V1: usize = 64;
pub const MAX_SKILL_RELATIVE_PATH_BYTES_V1: usize = 4096;
pub const MAX_SKILL_CATALOG_CONTENT_BYTES_V1: usize = 64 * 1024 * 1024;
pub const MAX_SKILL_CATALOG_FILES_V1: usize = 16384;
pub const MAX_SKILL_CATALOG_TRAVERSAL_ENTRIES_V1: usize = 65536;
pub const MAX_SKILL_RUNTIME_RETAINED_SNAPSHOT_BYTES_V1: usize = 256 * 1024 * 1024;
pub const MAX_SKILL_ARGUMENT_VALUES_V1: usize = 64;
pub const MAX_SKILL_ARGUMENT_JSON_BYTES_V1: usize = 1024 * 1024;
pub const MAX_DESCRIPTION_JSON_BYTES_V1: usize = 16 * 1024 * 1024;
pub const MAX_MCP_SERVERS_V1: usize = 64;
pub const MAX_MCP_TOOLS_V1: usize = 1024;
pub const MAX_AUTHORITY_ISSUES_V1: usize = 4096;
pub const MAX_PERMISSION_ARGUMENT_JSON_BYTES_V1: usize = 1024 * 1024;

pub const DecodeError = error{
    OutOfMemory,
    MalformedJson,
    UnknownTag,
    InvalidPayload,
};

pub const EncodeError = error{
    OutOfMemory,
    MismatchedResponse,
    InvalidResponse,
};

pub const SkillCatalogDecodeError = DecodeError || error{ResourceLimit};

pub const SkillArgumentsEncodeError = error{
    OutOfMemory,
    InvalidArguments,
    ResourceLimit,
};

pub fn decodeCoreEvent(allocator: std.mem.Allocator, encoded: []const u8) DecodeError!ParsedCoreEvent {
    const arena = allocator.create(std.heap.ArenaAllocator) catch return error.OutOfMemory;
    errdefer allocator.destroy(arena);
    arena.* = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();

    // The known-event path is hot (especially text_chunk/tool_progress), so
    // inspect only the first object key before doing one typed parse. Building
    // a complete dynamic Value and then a second typed representation doubled
    // allocation and copying for every event.
    var scanner = std.json.Scanner.initCompleteInput(a, encoded);
    defer scanner.deinit();
    const begin = scanner.next() catch |err| return normalizeDecodeError(err);
    if (begin != .object_begin) return error.InvalidPayload;
    const tag_token = scanner.nextAllocMax(a, .alloc_if_needed, encoded.len) catch |err|
        return normalizeDecodeError(err);
    const tag = switch (tag_token) {
        .string => |value| value,
        .allocated_string => |value| value,
        else => return error.InvalidPayload,
    };
    if (std.meta.stringToEnum(std.meta.Tag(CoreEvent), tag) != null) {
        const known = std.json.parseFromSliceLeaky(CoreEvent, a, encoded, .{
            .allocate = .alloc_always,
            .ignore_unknown_fields = true,
            .duplicate_field_behavior = .@"error",
        }) catch |err| return normalizeDecodeError(err);
        switch (known) {
            .permission_provenance => |value| try validatePermissionProvenance(value),
            .prompt_manifest => |value| try validatePromptManifest(value),
            .goal_updated => |value| try validateGoal(value),
            .tool_result => |value| try validateFileReferences(value.file_refs),
            .file_changes => |value| try validateFileChanges(value.changes),
            .input_adopted => |value| if (value.input_id == 0 or value.sequence == 0 or value.turn == 0)
                return error.InvalidPayload,
            .thinking_discarded => |value| if (value.turn == 0 or value.bytes == 0)
                return error.InvalidPayload,
            .model_error => |value| if (value.run_id == 0 or value.message.len == 0 or (value.attempts == 0 and value.http_status != null))
                return error.InvalidPayload,
            .notification => |value| if (value.message.len == 0) return error.InvalidPayload,
            .request_overrides_unsent => |value| if (value.fields.len == 0 or value.protocol.len == 0 or value.message.len == 0)
                return error.InvalidPayload,
            .session_title_updated => |value| if (value.session_id.len == 0 or
                !(std.mem.eql(u8, value.title_source, "user") or std.mem.eql(u8, value.title_source, "auto") or std.mem.eql(u8, value.title_source, "guess")))
                return error.InvalidPayload,
            else => {},
        }
        return .{ .arena = arena, .value = .{ .known = known } };
    }

    // Unknown observation tags are rare and need an owned normalized payload,
    // so only this compatibility path pays for a dynamic JSON tree.
    const root = std.json.parseFromSliceLeaky(std.json.Value, a, encoded, .{
        .allocate = .alloc_always,
        .duplicate_field_behavior = .@"error",
    }) catch |err| return normalizeDecodeError(err);
    if (root != .object or root.object.count() != 1) return error.InvalidPayload;
    var fields = root.object.iterator();
    const field = fields.next() orelse return error.InvalidPayload;
    const payload_json = std.json.Stringify.valueAlloc(a, field.value_ptr.*, .{}) catch return error.OutOfMemory;
    return .{
        .arena = arena,
        .value = .{ .unknown = .{
            .tag = field.key_ptr.*,
            .payload_json = payload_json,
        } },
    };
}

fn validPromptSectionId(id: []const u8) bool {
    const name = if (std.mem.startsWith(u8, id, "metacodes:"))
        id["metacodes:".len..]
    else if (std.mem.startsWith(u8, id, "host:"))
        id["host:".len..]
    else
        return false;
    if (name.len == 0 or name.len > 64 or
        !(std.ascii.isLower(name[0]) or std.ascii.isDigit(name[0])))
        return false;
    for (name) |byte| {
        if (!std.ascii.isLower(byte) and !std.ascii.isDigit(byte) and
            byte != '.' and byte != '_' and byte != '-')
            return false;
    }
    return true;
}

/// A goal the runtime could have written: a 24-character lowercase hex id,
/// a stored-form objective of at most 4000 code points, and a positive
/// budget if any.
pub fn validateGoal(goal: Goal) DecodeError!void {
    if (goal.id.len != 24 or goal.objective.len == 0) return error.InvalidPayload;
    for (goal.id) |c| if (!((c >= '0' and c <= '9') or (c >= 'a' and c <= 'f'))) return error.InvalidPayload;
    const codepoints = std.unicode.utf8CountCodepoints(goal.objective) catch return error.InvalidPayload;
    if (codepoints > 4000 or !std.mem.eql(u8, std.mem.trim(u8, goal.objective, " \t\r\n"), goal.objective))
        return error.InvalidPayload;
    if (goal.token_budget) |budget| if (budget == 0) return error.InvalidPayload;
}

/// Parses `goal->get`'s document into `arena`, validated like the event.
pub fn decodeGoalDocument(arena: std.mem.Allocator, encoded: []const u8) DecodeError!GoalDocument {
    const document = std.json.parseFromSliceLeaky(GoalDocument, arena, encoded, .{
        .allocate = .alloc_always,
        .duplicate_field_behavior = .@"error",
    }) catch |err| return normalizeDecodeError(err);
    if (document.goal) |goal| try validateGoal(goal);
    return document;
}

fn validatePromptManifest(manifest: PromptManifest) DecodeError!void {
    if (!lowerHex64(manifest.sha256) or manifest.sections.len > MAX_PROMPT_MANIFEST_SECTIONS_V1)
        return error.InvalidPayload;
    for (manifest.sections, 0..) |section, index| {
        if (!validPromptSectionId(section.id) or !lowerHex64(section.sha256))
            return error.InvalidPayload;
        if (index != 0) {
            const previous = manifest.sections[index - 1];
            if (previous.order > section.order or (previous.order == section.order and
                std.mem.order(u8, previous.id, section.id) != .lt))
                return error.InvalidPayload;
        }
    }
}

fn validatePromptProfile(sections: []const PromptProfileSection) DecodeError!void {
    if (sections.len > MAX_PROMPT_PROFILE_SECTIONS_V1) return error.InvalidPayload;
    for (sections) |section| {
        if (!validPromptSectionId(section.id) or !std.unicode.utf8ValidateSlice(section.text))
            return error.InvalidPayload;
    }
}

fn validateFileReferences(refs: ?[]const FileReference) DecodeError!void {
    const values = refs orelse return;
    if (values.len > MAX_FILE_REFS_PER_TOOL_RESULT_V1) return error.InvalidPayload;
    for (values) |ref| {
        if (ref.title.len > MAX_FILE_REF_TITLE_BYTES_V1 or ref.kind.len > MAX_FILE_REF_KIND_BYTES_V1)
            return error.InvalidPayload;
        try validateFileLocator(ref.locator);
        if (ref.range) |range| {
            if (range.start.line == 0 or range.end.line == 0 or
                range.start.column == 0 or range.end.column == 0)
                return error.InvalidPayload;
            if (range.end.line < range.start.line or
                (range.end.line == range.start.line and range.end.column < range.start.column))
                return error.InvalidPayload;
        }
    }
}

fn validateFileLocator(locator: FileReferenceLocator) DecodeError!void {
    switch (locator) {
        .workspace_path, .absolute_path => |path| {
            if (path.len > MAX_FILE_REF_PATH_BYTES_V1) return error.InvalidPayload;
        },
        .uri => |uri| {
            if (uri.len > MAX_FILE_REF_URI_BYTES_V1) return error.InvalidPayload;
        },
    }
}

fn validateFileChanges(changes: []const FileChangeRecord) DecodeError!void {
    if (changes.len > MAX_FILE_CHANGES_PER_TOOL_RESULT_V1) return error.InvalidPayload;
    for (changes) |change| {
        try validateFileLocator(change.locator);
        if (change.from_locator) |locator| try validateFileLocator(locator);
        if (change.unified_diff) |diff| {
            if (diff.len > MAX_UNIFIED_DIFF_BYTES_V1) return error.InvalidPayload;
        }
    }
}

pub fn decodeUiRequest(allocator: std.mem.Allocator, encoded: []const u8) DecodeError!ParsedUiRequest {
    const arena = allocator.create(std.heap.ArenaAllocator) catch return error.OutOfMemory;
    errdefer allocator.destroy(arena);
    arena.* = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    const root = std.json.parseFromSliceLeaky(std.json.Value, a, encoded, .{
        .allocate = .alloc_always,
        .duplicate_field_behavior = .@"error",
    }) catch |err| return normalizeDecodeError(err);
    if (root != .object) return error.InvalidPayload;
    if (root.object.get("type")) |kind| {
        if (kind != .string or !std.mem.eql(u8, kind.string, "permission"))
            return error.UnknownTag;
        const request = std.json.parseFromSliceLeaky(PermissionRequest, a, encoded, .{
            .allocate = .alloc_always,
            .ignore_unknown_fields = true,
            .duplicate_field_behavior = .@"error",
        }) catch |err| return normalizeDecodeError(err);
        try validatePermissionRequest(a, request);
        return .{ .arena = arena, .value = .{ .permission = request } };
    }
    if (root.object.get("ask_question") != null) {
        if (root.object.count() != 1) return error.InvalidPayload;
        const request = std.json.parseFromSliceLeaky(UiRequest, a, encoded, .{
            .allocate = .alloc_always,
            .ignore_unknown_fields = true,
            .duplicate_field_behavior = .@"error",
        }) catch |err| return normalizeDecodeError(err);
        return .{ .arena = arena, .value = request };
    }
    return error.UnknownTag;
}

/// Primarily used by the binary facade to validate Host-owned response bytes
/// against the same source-free schema shipped to consumers.
pub fn decodeUiResponse(allocator: std.mem.Allocator, encoded: []const u8) DecodeError!ParsedUiResponse {
    const arena = allocator.create(std.heap.ArenaAllocator) catch return error.OutOfMemory;
    errdefer allocator.destroy(arena);
    arena.* = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    const root = std.json.parseFromSliceLeaky(std.json.Value, a, encoded, .{
        .allocate = .alloc_always,
        .duplicate_field_behavior = .@"error",
    }) catch |err| return normalizeDecodeError(err);
    if (root != .object) return error.InvalidPayload;
    if (root.object.get("answers") != null) {
        if (root.object.count() != 1) return error.InvalidPayload;
        const response = std.json.parseFromSliceLeaky(UiResponse, a, encoded, .{
            .allocate = .alloc_always,
            .ignore_unknown_fields = true,
            .duplicate_field_behavior = .@"error",
        }) catch |err| return normalizeDecodeError(err);
        return .{ .arena = arena, .value = response };
    }
    if (root.object.get("permission") != null) {
        const response = std.json.parseFromSliceLeaky(PermissionResponse, a, encoded, .{
            .allocate = .alloc_always,
            .ignore_unknown_fields = true,
            .duplicate_field_behavior = .@"error",
        }) catch |err| return normalizeDecodeError(err);
        try validatePermissionResponse(response);
        return .{ .arena = arena, .value = .{ .permission = response } };
    }
    return error.UnknownTag;
}

/// Decodes and owns a `metask.skill-catalog/v1` descriptor. The returned value
/// is independent of the AgentCore-owned ABI output buffer, so that buffer may
/// be released immediately after this call succeeds.
pub fn decodeSkillCatalog(
    allocator: std.mem.Allocator,
    encoded: []const u8,
) SkillCatalogDecodeError!ParsedSkillCatalog {
    if (encoded.len > MAX_SKILL_CATALOG_DESCRIPTOR_BYTES_V1)
        return error.ResourceLimit;
    var parsed = try decode(SkillCatalog, allocator, encoded);
    errdefer parsed.deinit();
    try validateSkillCatalog(parsed.value);
    return parsed;
}

pub fn decodeMcpCatalog(
    allocator: std.mem.Allocator,
    encoded: []const u8,
) SkillCatalogDecodeError!ParsedMcpCatalog {
    if (encoded.len > MAX_DESCRIPTION_JSON_BYTES_V1) return error.ResourceLimit;
    var parsed = try decode(McpCatalog, allocator, encoded);
    errdefer parsed.deinit();
    try validateMcpCatalog(parsed.value);
    return parsed;
}

pub fn decodeSessionDescription(
    allocator: std.mem.Allocator,
    encoded: []const u8,
) SkillCatalogDecodeError!ParsedSessionDescription {
    if (encoded.len > MAX_DESCRIPTION_JSON_BYTES_V1) return error.ResourceLimit;
    var parsed = try decode(SessionDescription, allocator, encoded);
    errdefer parsed.deinit();
    try validateSessionDescription(parsed.value);
    return parsed;
}

pub fn decodeRestoreReport(
    allocator: std.mem.Allocator,
    encoded: []const u8,
) SkillCatalogDecodeError!ParsedRestoreReport {
    if (encoded.len > MAX_DESCRIPTION_JSON_BYTES_V1) return error.ResourceLimit;
    var parsed = try decode(RestoreReport, allocator, encoded);
    errdefer parsed.deinit();
    try validateRestoreReport(parsed.value);
    return parsed;
}

pub fn encodeUiResponse(allocator: std.mem.Allocator, request: UiRequest, response: UiResponse) EncodeError![]u8 {
    return switch (request) {
        .ask_question => |questions| switch (response) {
            .answers => |answers| {
                if (answers.len != questions.len) return error.InvalidResponse;
                for (questions, answers) |question, answer| {
                    if (question.options.len == 0) return error.InvalidResponse;
                    if (question.multi) {
                        if (answer.values.len == 0 or answer.values.len > MAX_ANSWER_VALUES_PER_QUESTION_V1)
                            return error.InvalidResponse;
                    } else if (answer.values.len != 1) {
                        return error.InvalidResponse;
                    }
                }
                const dto = struct { answers: []const Answer }{ .answers = answers };
                return std.json.Stringify.valueAlloc(allocator, dto, .{}) catch error.OutOfMemory;
            },
            else => error.MismatchedResponse,
        },
        .permission => |permission_request| switch (response) {
            .permission => |permission_response| {
                try validatePermissionResponseForRequest(permission_request, permission_response);
                return std.json.Stringify.valueAlloc(allocator, permission_response, .{}) catch error.OutOfMemory;
            },
            else => error.MismatchedResponse,
        },
    };
}

/// Encodes the only valid non-empty Skill argument wire shape. The returned
/// bytes are allocator-owned and remain borrowed by `sessionRunSkill` only for
/// that synchronous call.
pub fn encodeSkillArguments(
    allocator: std.mem.Allocator,
    values: []const []const u8,
) SkillArgumentsEncodeError![]u8 {
    if (values.len > MAX_SKILL_ARGUMENT_VALUES_V1)
        return error.InvalidArguments;
    var raw_values_bytes: usize = 0;
    for (values) |value| {
        raw_values_bytes = std.math.add(
            usize,
            raw_values_bytes,
            value.len,
        ) catch return error.ResourceLimit;
        if (raw_values_bytes > MAX_SKILL_ARGUMENT_JSON_BYTES_V1)
            return error.ResourceLimit;
        if (!std.unicode.utf8ValidateSlice(value))
            return error.InvalidArguments;
    }

    const payload = struct { values: []const []const u8 }{ .values = values };
    var count_buffer: [256]u8 = undefined;
    var discarding: std.Io.Writer.Discarding = .init(&count_buffer);
    std.json.Stringify.value(payload, .{}, &discarding.writer) catch
        return error.OutOfMemory;
    const encoded_len_u64 = discarding.fullCount();
    if (encoded_len_u64 > MAX_SKILL_ARGUMENT_JSON_BYTES_V1 or
        encoded_len_u64 > std.math.maxInt(usize))
        return error.ResourceLimit;
    const encoded_len: usize = @intCast(encoded_len_u64);

    var allocating = std.Io.Writer.Allocating.initCapacity(
        allocator,
        encoded_len,
    ) catch return error.OutOfMemory;
    defer allocating.deinit();
    std.json.Stringify.value(payload, .{}, &allocating.writer) catch
        return error.OutOfMemory;
    const encoded = allocating.toOwnedSlice() catch return error.OutOfMemory;
    std.debug.assert(encoded.len == encoded_len);
    return encoded;
}

pub const MAX_PROVIDER_CHANNELS: usize = 16;
pub const MAX_PROVIDER_MODELS: usize = 128;

pub const ProviderRefusalKind = enum {
    revision_conflict,
    lock_busy,
    write_failed,
    config_unreadable,
    unknown_provider,
    invalid_id,
    builtin_id,
    no_models,
    definition_unreadable,
    rejected,
    config_invalid,
    exists,
    not_found,
    nothing_to_replace,
    invalid_display_name,
    unknown_dialect,
    invalid_auth,
    key_env,
    unknown_protocol,
    duplicate_protocol,
    missing_address,
    invalid_base_url,
    missing_protocol,
    no_channels,
    too_many_channels,
    key_would_move,
    too_many_models,
    not_defined,
    not_configured,
    config_unavailable,
    missing_model,
    unknown_model,
    invalid_effort,
    selection_rejected,
};

pub const McpRefusalKind = enum {
    lock_busy,
    config_invalid,
    write_failed,
    invalid_name,
    missing_entry,
    invalid_entry,
    configured_elsewhere,
    server_exists,
    legacy_entry,
    server_not_found,
    unknown_server,
    stdio_server,
    remove_failed,
    sends_authorization,
};

pub const ProviderRefusal = struct {
    @"error": ProviderRefusalKind,
    auth: ?[]const u8 = null,
    dialect: ?[]const u8 = null,
    model: ?[]const u8 = null,
    effort: ?[]const u8 = null,
    reason: ?[]const u8 = null,
    id: ?[]const u8 = null,
    builtin: ?[]const u8 = null,
    path: ?[]const u8 = null,
    cause: ?[]const u8 = null,
    name: ?[]const u8 = null,
    problem: ?[]const u8 = null,
    provider: ?[]const u8 = null,
    suggestion: ?[]const u8 = null,
    protocol: ?[]const u8 = null,
    base_url: ?[]const u8 = null,
    origin: ?[]const u8 = null,
    key_path: ?[]const u8 = null,
    stage: ?[]const u8 = null,
};

pub fn decodeProviderRefusal(allocator: std.mem.Allocator, encoded: []const u8) DecodeError!std.json.Parsed(ProviderRefusal) {
    return decode(ProviderRefusal, allocator, encoded);
}

pub const McpRefusal = struct {
    @"error": McpRefusalKind,
    name: ?[]const u8 = null,
    path: ?[]const u8 = null,
    label: ?[]const u8 = null,
    legacy: ?[]const u8 = null,
    problem: ?[]const u8 = null,
    cause: ?[]const u8 = null,
};

pub fn decodeMcpRefusal(allocator: std.mem.Allocator, encoded: []const u8) DecodeError!std.json.Parsed(McpRefusal) {
    return decode(McpRefusal, allocator, encoded);
}

pub const AuthRevocation = enum { revoked, nothing_stored, not_offered, failed, timed_out };

test "provider and MCP refusal decoders retain fields and reject unknown reasons" {
    var provider = try decodeProviderRefusal(std.testing.allocator, "{\"error\":\"lock_busy\",\"path\":\"config.json\",\"extra\":true}");
    defer provider.deinit();
    try std.testing.expectEqual(ProviderRefusalKind.lock_busy, provider.value.@"error");
    try std.testing.expectEqualStrings("config.json", provider.value.path.?);
    var mcp = try decodeMcpRefusal(std.testing.allocator, "{\"error\":\"invalid_entry\",\"problem\":\"missing command\"}");
    defer mcp.deinit();
    try std.testing.expectEqual(McpRefusalKind.invalid_entry, mcp.value.@"error");
    try std.testing.expectEqualStrings("missing command", mcp.value.problem.?);
    try std.testing.expectError(error.InvalidPayload, decodeProviderRefusal(std.testing.allocator, "{\"error\":\"future_reason\"}"));
    try std.testing.expectError(error.InvalidPayload, decodeMcpRefusal(std.testing.allocator, "{\"error\":\"invalid_id\"}"));
    try std.testing.expectError(error.InvalidPayload, decodeProviderRefusal(std.testing.allocator, "{}"));
}
pub const AuthReplaced = enum { nothing_replaced, revoked, failed, timed_out, other_site };
pub const AuthImportErrorKind = enum {
    UnknownProvider,
    ProviderHasNoTokenEndpoint,
    ProviderAcceptsNoOAuthKind,
    InvalidTokenResponse,
    MissingRefreshToken,
    MetaskGatewayMissing,
    MetaskGatewayNotOrigin,
    StoreOpenFailed,
    ClientRecordFailed,
    TokenStoreFailed,
};

pub const AuthHostNotices = struct {
    config_warning: ?[]const u8,
    shadowed_notice: ?[]const u8,
};

pub const AuthMetaskLogout = struct {
    session_path: []const u8,
    auth_file_path: []const u8,
    removed: struct { session: bool, auth_file: bool, key: bool },
    revocation: AuthRevocation,
    default_cleared: bool,
    default_error: ?[]const u8,
    api_key_env: bool,
};

pub const AuthProviderLogout = struct {
    label: []const u8,
    key_grant: bool,
    accepts: struct { key: bool, sign_in: bool },
    removed: struct { key: bool, sign_in: bool },
    revocation: AuthRevocation,
    key_manage_url: ?[]const u8,
};

pub const AuthLogoutResult = struct {
    notices: AuthHostNotices,
    provider: []const u8,
    outcome: union(enum) { metask: AuthMetaskLogout, provider: AuthProviderLogout, unknown },
};

pub const AuthImportRefusal = struct {
    @"error": AuthImportErrorKind,
    cause: ?[]const u8,
};

pub const AuthImportResult = struct {
    notices: AuthHostNotices,
    provider: []const u8,
    outcome: union(enum) { stored: AuthReplaced, refused: AuthImportRefusal },
};

pub fn decodeAuthLogoutResult(allocator: std.mem.Allocator, encoded: []const u8) DecodeError!std.json.Parsed(AuthLogoutResult) {
    var parsed = try decode(std.json.Value, allocator, encoded);
    errdefer parsed.deinit();
    const arena = parsed.arena.allocator();
    const header = try authFields(struct { provider: []const u8, known: bool }, arena, parsed.value);
    return .{ .arena = parsed.arena, .value = .{
        .notices = try authFields(AuthHostNotices, arena, parsed.value),
        .provider = header.provider,
        .outcome = if (!header.known) .unknown else if (std.mem.eql(u8, header.provider, "metask"))
            .{ .metask = try authFields(AuthMetaskLogout, arena, parsed.value) }
        else
            .{ .provider = try authFields(AuthProviderLogout, arena, parsed.value) },
    } };
}

pub fn decodeAuthImportResult(allocator: std.mem.Allocator, encoded: []const u8) DecodeError!std.json.Parsed(AuthImportResult) {
    var parsed = try decode(std.json.Value, allocator, encoded);
    errdefer parsed.deinit();
    const arena = parsed.arena.allocator();
    const header = try authFields(struct { provider: []const u8 }, arena, parsed.value);
    if (parsed.value.object.contains("error") == parsed.value.object.contains("replaced")) return error.InvalidPayload;
    return .{ .arena = parsed.arena, .value = .{
        .notices = try authFields(AuthHostNotices, arena, parsed.value),
        .provider = header.provider,
        .outcome = if (parsed.value.object.contains("error"))
            .{ .refused = try authFields(AuthImportRefusal, arena, parsed.value) }
        else
            .{ .stored = (try authFields(struct { replaced: AuthReplaced }, arena, parsed.value)).replaced },
    } };
}

fn authFields(comptime T: type, arena: std.mem.Allocator, value: std.json.Value) DecodeError!T {
    return std.json.parseFromValueLeaky(T, arena, value, .{ .ignore_unknown_fields = true }) catch |err| return normalizeDecodeError(err);
}

const auth_test_notices = "\"config_warning\":null,\"shadowed_notice\":null,";
const auth_test_metask = "{" ++ auth_test_notices ++
    "\"provider\":\"metask\",\"known\":true,\"session_path\":\"oauth/metask.json\",\"auth_file_path\":\"auth.json\"," ++
    "\"removed\":{\"session\":true,\"auth_file\":false,\"key\":false},\"revocation\":\"revoked\"," ++
    "\"default_cleared\":false,\"default_error\":null,\"api_key_env\":false}";
const auth_test_provider = "{" ++ auth_test_notices ++
    "\"provider\":\"example\",\"known\":true,\"label\":\"Example\",\"key_grant\":false," ++
    "\"accepts\":{\"key\":true,\"sign_in\":true},\"removed\":{\"key\":false,\"sign_in\":true}," ++
    "\"revocation\":\"timed_out\",\"key_manage_url\":null}";
const auth_test_unknown = "{" ++ auth_test_notices ++ "\"provider\":\"unknown\",\"known\":false}";
const auth_test_import = "{" ++ auth_test_notices ++ "\"provider\":\"metask\",\"replaced\":\"other_site\"}";
const auth_test_refusal = "{" ++ auth_test_notices ++ "\"provider\":\"example\",\"error\":\"MissingRefreshToken\",\"cause\":null}";

test "auth codecs decode all logout variants and import outcomes" {
    const a = std.testing.allocator;
    var metask = try decodeAuthLogoutResult(a, auth_test_metask);
    defer metask.deinit();
    try std.testing.expect(metask.value.outcome.metask.removed.session);
    try std.testing.expectEqual(AuthRevocation.revoked, metask.value.outcome.metask.revocation);
    var provider = try decodeAuthLogoutResult(a, auth_test_provider);
    defer provider.deinit();
    try std.testing.expectEqual(AuthRevocation.timed_out, provider.value.outcome.provider.revocation);
    try std.testing.expectEqualStrings("Example", provider.value.outcome.provider.label);
    var unknown = try decodeAuthLogoutResult(a, auth_test_unknown);
    defer unknown.deinit();
    try std.testing.expect(unknown.value.outcome == .unknown);
    var imported = try decodeAuthImportResult(a, auth_test_import);
    defer imported.deinit();
    try std.testing.expectEqual(AuthReplaced.other_site, imported.value.outcome.stored);
    var refused = try decodeAuthImportResult(a, auth_test_refusal);
    defer refused.deinit();
    try std.testing.expectEqual(AuthImportErrorKind.MissingRefreshToken, refused.value.outcome.refused.@"error");
    try std.testing.expect(refused.value.outcome.refused.cause == null);
}

fn expectAuthMissingFields(comptime decodeResult: anytype, encoded: []const u8, path: []const []const u8) !void {
    const a = std.testing.allocator;
    var parsed = try std.json.parseFromSlice(std.json.Value, a, encoded, .{});
    defer parsed.deinit();
    var object = &parsed.value.object;
    for (path) |key| object = &object.getPtr(key).?.object;
    for (object.keys()) |key| {
        var copy = try std.json.parseFromSlice(std.json.Value, a, encoded, .{});
        defer copy.deinit();
        var target = &copy.value.object;
        for (path) |part| target = &target.getPtr(part).?.object;
        try std.testing.expect(target.orderedRemove(key));
        const mutated = try std.json.Stringify.valueAlloc(a, copy.value, .{});
        defer a.free(mutated);
        try std.testing.expectError(error.InvalidPayload, decodeResult(a, mutated));
    }
}

test "auth codecs reject missing required fields including nullable notices and nested removal flags" {
    try expectAuthMissingFields(decodeAuthLogoutResult, auth_test_metask, &.{});
    try expectAuthMissingFields(decodeAuthLogoutResult, auth_test_metask, &.{"removed"});
    try expectAuthMissingFields(decodeAuthLogoutResult, auth_test_provider, &.{});
    try expectAuthMissingFields(decodeAuthLogoutResult, auth_test_provider, &.{"removed"});
    try expectAuthMissingFields(decodeAuthLogoutResult, auth_test_provider, &.{"accepts"});
    try expectAuthMissingFields(decodeAuthLogoutResult, auth_test_unknown, &.{});
    try expectAuthMissingFields(decodeAuthImportResult, auth_test_import, &.{});
    try expectAuthMissingFields(decodeAuthImportResult, auth_test_refusal, &.{});
}

test "auth codecs reject unknown enum values and ambiguous import outcomes" {
    const a = std.testing.allocator;
    for ([_]struct { json: []const u8, field: []const u8, logout: bool }{
        .{ .json = auth_test_metask, .field = "revocation", .logout = true },
        .{ .json = auth_test_provider, .field = "revocation", .logout = true },
        .{ .json = auth_test_import, .field = "replaced", .logout = false },
        .{ .json = auth_test_refusal, .field = "error", .logout = false },
    }) |case| {
        var parsed = try std.json.parseFromSlice(std.json.Value, a, case.json, .{});
        defer parsed.deinit();
        parsed.value.object.getPtr(case.field).?.* = .{ .string = "new_wire_value" };
        const mutated = try std.json.Stringify.valueAlloc(a, parsed.value, .{});
        defer a.free(mutated);
        if (case.logout) {
            try std.testing.expectError(error.InvalidPayload, decodeAuthLogoutResult(a, mutated));
        } else {
            try std.testing.expectError(error.InvalidPayload, decodeAuthImportResult(a, mutated));
        }
    }
    try std.testing.expectError(error.InvalidPayload, decodeAuthImportResult(a, "{" ++ auth_test_notices ++ "\"provider\":\"metask\",\"replaced\":\"revoked\",\"error\":\"UnknownProvider\",\"cause\":null}"));
}

test "auth codecs reject malformed roots and duplicate fields while accepting additive fields" {
    const a = std.testing.allocator;
    for ([_][]const u8{ "null", "[]", "false", "{}" }) |encoded| {
        try std.testing.expectError(error.InvalidPayload, decodeAuthLogoutResult(a, encoded));
        try std.testing.expectError(error.InvalidPayload, decodeAuthImportResult(a, encoded));
    }
    try std.testing.expectError(error.MalformedJson, decodeAuthLogoutResult(a, "{"));
    try std.testing.expectError(error.MalformedJson, decodeAuthImportResult(a, "{"));
    try std.testing.expectError(error.InvalidPayload, decodeAuthLogoutResult(a, "{" ++ auth_test_notices ++ "\"provider\":\"x\",\"provider\":\"y\",\"known\":false}"));
    try std.testing.expectError(error.InvalidPayload, decodeAuthImportResult(a, "{" ++ auth_test_notices ++ "\"provider\":\"x\",\"replaced\":\"revoked\",\"replaced\":\"failed\"}"));
    var logout = try decodeAuthLogoutResult(a, "{" ++ auth_test_notices ++ "\"provider\":\"x\",\"known\":false,\"future\":true}");
    defer logout.deinit();
    try std.testing.expect(logout.value.outcome == .unknown);
    var imported = try decodeAuthImportResult(a, "{" ++ auth_test_notices ++ "\"provider\":\"x\",\"replaced\":\"nothing_replaced\",\"future\":true}");
    defer imported.deinit();
    try std.testing.expectEqual(AuthReplaced.nothing_replaced, imported.value.outcome.stored);
}

fn authLogoutAllocationFailure(a: std.mem.Allocator, encoded: []const u8) !void {
    var parsed = try decodeAuthLogoutResult(a, encoded);
    defer parsed.deinit();
}

fn authImportAllocationFailure(a: std.mem.Allocator, encoded: []const u8) !void {
    var parsed = try decodeAuthImportResult(a, encoded);
    defer parsed.deinit();
}

test "auth codecs release allocations on every failure path" {
    for ([_][]const u8{ auth_test_metask, auth_test_provider, auth_test_unknown }) |encoded|
        try std.testing.checkAllAllocationFailures(std.testing.allocator, authLogoutAllocationFailure, .{encoded});
    for ([_][]const u8{ auth_test_import, auth_test_refusal }) |encoded|
        try std.testing.checkAllAllocationFailures(std.testing.allocator, authImportAllocationFailure, .{encoded});
}

fn decode(comptime T: type, allocator: std.mem.Allocator, encoded: []const u8) DecodeError!std.json.Parsed(T) {
    return std.json.parseFromSlice(T, allocator, encoded, .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = true,
        .duplicate_field_behavior = .@"error",
    }) catch |err| return normalizeDecodeError(err);
}

fn normalizeDecodeError(err: anyerror) DecodeError {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.SyntaxError, error.UnexpectedEndOfInput, error.BufferUnderrun => error.MalformedJson,
        error.UnknownField => error.UnknownTag,
        else => error.InvalidPayload,
    };
}

fn validateSkillCatalog(catalog: SkillCatalog) SkillCatalogDecodeError!void {
    if (!std.mem.eql(u8, catalog.schema, "metask.skill-catalog/v1") or
        !lowerHex64(catalog.catalog_scope_id) or
        !lowerHex64(catalog.catalog_revision))
        return error.InvalidPayload;
    if (catalog.skills.len > MAX_SKILL_CATALOG_SKILLS_V1)
        return error.ResourceLimit;

    switch (catalog.health) {
        .healthy => if (catalog.issues.len != 0) return error.InvalidPayload,
        .degraded => if (catalog.issues.len == 0) return error.InvalidPayload,
    }

    for (catalog.skills, 0..) |skill, index| {
        if (!lowerHex64(skill.skill_id) or
            !std.mem.eql(u8, skill.skill_policy_key, skill.invocation_name) or
            !validInvocationName(skill.invocation_name) or
            !validSourceIdentity(skill.source.provider_id) or
            !validSourceIdentity(skill.source.source_instance_id) or
            !lowerHex64(skill.source.contribution_id) or
            !lowerHex64(skill.content_revision) or
            !std.mem.eql(u8, skill.argument_schema.schema, "metask.skill-arguments/v1") or
            skill.argument_schema.max_values != MAX_SKILL_ARGUMENT_VALUES_V1 or
            !validArgumentNames(skill.argument_schema.names))
            return error.InvalidPayload;
        for (catalog.skills[0..index]) |earlier| {
            if (std.mem.eql(u8, earlier.skill_id, skill.skill_id) or
                std.mem.eql(u8, earlier.skill_policy_key, skill.skill_policy_key))
                return error.InvalidPayload;
        }
    }
    for (catalog.issues) |issue| {
        if ((issue.code == .invalid_resource) != (issue.reason != null))
            return error.InvalidPayload;
        if (issue.skill_policy_key) |name| {
            if (!validInvocationName(name)) return error.InvalidPayload;
        }
        if (!validSourceIdentity(issue.provider_id) or
            !validSourceIdentity(issue.source_instance_id))
            return error.InvalidPayload;
        const expected_kind: SkillCatalogIssueKind = switch (issue.code) {
            .source_conflict => .conflict,
            .invalid_resource => switch (issue.reason.?) {
                .resource_unavailable, .resource_changed => .unavailable,
                else => .invalid,
            },
            .invalid_definition, .invalid_invocation_name => .invalid,
        };
        if (issue.kind != expected_kind) return error.InvalidPayload;
    }
}

fn validatePermissionRequest(
    allocator: std.mem.Allocator,
    request: PermissionRequest,
) DecodeError!void {
    if (!std.mem.eql(u8, request.type, "permission") or
        !lowerHex64(request.request_id) or
        !validSessionId(request.session_id) or
        request.run_id == 0 or
        request.policy_generation == 0 or
        !validBoundedText(request.tool_call_id, 4096) or
        !validPermissionTool(request.tool) or
        !lowerHex64(request.canonical_arguments_digest) or
        request.arguments_json.len == 0 or
        request.arguments_json.len > MAX_PERMISSION_ARGUMENT_JSON_BYTES_V1 or
        !std.unicode.utf8ValidateSlice(request.arguments_json))
        return error.InvalidPayload;
    const arguments = std.json.parseFromSliceLeaky(std.json.Value, allocator, request.arguments_json, .{
        .duplicate_field_behavior = .@"error",
    }) catch |err| return normalizeDecodeError(err);
    if (arguments != .object) return error.InvalidPayload;

    if (request.candidate) |candidate| {
        if (!lowerHex64(candidate.rule_id)) return error.InvalidPayload;
        switch (candidate.scope) {
            .exact_arguments => if (candidate.target != null) return error.InvalidPayload,
            .file_target => {
                const target = candidate.target orelse return error.InvalidPayload;
                if (!validBoundedText(target, MAX_PERMISSION_ARGUMENT_JSON_BYTES_V1) or
                    request.tool.namespace != .builtin or
                    !(std.mem.eql(u8, request.tool.name, "Write") or
                        std.mem.eql(u8, request.tool.name, "Edit")))
                    return error.InvalidPayload;
            },
        }
        if (request.responses.len < 3 or request.responses.len > 6)
            return error.InvalidPayload;
        if (request.responses[0] != .deny_once or
            request.responses[1] != .deny_session or
            request.responses[2] != .allow_once)
            return error.InvalidPayload;
        const allows_session = request.responses.len > 3 and request.responses[3] == .allow_session;
        const tool_wide = request.responses[(if (allows_session) @as(usize, 4) else 3)..];
        const expected_tool_wide: []const PermissionChoice = if (allows_session) &.{ .deny_tool, .allow_tool } else &.{.deny_tool};
        if (tool_wide.len != 0 and !std.mem.eql(PermissionChoice, tool_wide, expected_tool_wide))
            return error.InvalidPayload;
    } else {
        if (request.responses.len != 2 or
            request.responses[0] != .deny_once or
            request.responses[1] != .allow_once)
            return error.InvalidPayload;
    }
}

fn validatePermissionResponse(response: PermissionResponse) DecodeError!void {
    if (!lowerHex64(response.request_id) or response.policy_generation == 0)
        return error.InvalidPayload;
    switch (response.permission) {
        .deny_once, .allow_once, .deny_tool, .allow_tool => if (response.rule_id != null)
            return error.InvalidPayload,
        .deny_session, .allow_session => if (response.rule_id == null or
            !lowerHex64(response.rule_id.?)) return error.InvalidPayload,
    }
}

fn validatePermissionResponseForRequest(
    request: PermissionRequest,
    response: PermissionResponse,
) EncodeError!void {
    if (!std.mem.eql(u8, request.request_id, response.request_id) or
        request.policy_generation != response.policy_generation or
        !containsPermissionChoice(request.responses, response.permission))
        return error.InvalidResponse;
    switch (response.permission) {
        .deny_once, .allow_once, .deny_tool, .allow_tool => if (response.rule_id != null)
            return error.InvalidResponse,
        .deny_session, .allow_session => {
            const candidate = request.candidate orelse return error.InvalidResponse;
            const rule_id = response.rule_id orelse return error.InvalidResponse;
            if (!std.mem.eql(u8, candidate.rule_id, rule_id))
                return error.InvalidResponse;
        },
    }
}

fn validatePermissionProvenance(value: PermissionProvenance) DecodeError!void {
    if (!validSessionId(value.session_id) or value.run_id == 0 or
        value.policy_generation == 0 or
        !validBoundedText(value.tool_call_id, 4096) or
        !validPermissionTool(value.tool) or
        !lowerHex64(value.canonical_arguments_digest))
        return error.InvalidPayload;
    if (value.matched_rule_id) |rule_id| if (!lowerHex64(rule_id))
        return error.InvalidPayload;
    if (value.request_id) |request_id| if (!lowerHex64(request_id))
        return error.InvalidPayload;
    if (value.source == .callback) {
        const outcome = value.callback_outcome orelse return error.InvalidPayload;
        if (value.request_id == null) return error.InvalidPayload;
        if (outcome == .answered) {
            const response = value.response orelse return error.InvalidPayload;
            if ((value.decision == .allow) !=
                (response == .allow_once or response == .allow_session))
                return error.InvalidPayload;
        } else if (value.response != null) {
            return error.InvalidPayload;
        }
    } else if (value.request_id != null or value.callback_outcome != null or value.response != null) {
        return error.InvalidPayload;
    }
}

fn validateMcpCatalog(catalog: McpCatalog) SkillCatalogDecodeError!void {
    if (!std.mem.eql(u8, catalog.schema, "agentcore.mcp-catalog/v1") or
        !lowerHex64(catalog.catalog_fingerprint))
        return error.InvalidPayload;
    if (catalog.servers.len > MAX_MCP_SERVERS_V1 or
        catalog.tools.len > MAX_MCP_TOOLS_V1 or
        catalog.issues.len > MAX_AUTHORITY_ISSUES_V1)
        return error.ResourceLimit;
    for (catalog.servers) |server| {
        if (!lowerHex64(server.server_binding_identity) or
            !lowerHex64(server.server_fingerprint) or
            !validBoundedText(server.namespace, 128) or
            !validMcpProtocol(server.negotiated_protocol) or
            (!std.mem.eql(u8, server.cache_scope, "private") and
                !std.mem.eql(u8, server.cache_scope, "public")))
            return error.InvalidPayload;
        const end = std.math.add(u32, server.tool_offset, server.tool_count) catch
            return error.InvalidPayload;
        if (end > catalog.tools.len) return error.InvalidPayload;
        for (catalog.tools[server.tool_offset..end]) |tool| {
            if (!std.mem.eql(u8, tool.server_binding_identity, server.server_binding_identity))
                return error.InvalidPayload;
        }
    }
    for (catalog.tools) |tool| try validateMcpIdentity(
        tool.server_binding_identity,
        tool.canonical_name,
        tool.schema_fingerprint,
        tool.permission_binding,
        null,
    );
    for (catalog.issues) |issue| {
        if (!lowerHex64(issue.issue_id) or
            !lowerHex64(issue.server_binding_identity) or
            !validBoundedText(issue.kind, 128) or
            !std.unicode.utf8ValidateSlice(issue.detail))
            return error.InvalidPayload;
        if (issue.tool_name) |name| if (!validBoundedText(name, 128))
            return error.InvalidPayload;
    }
}

fn validateSessionDescription(description: SessionDescription) SkillCatalogDecodeError!void {
    if (!std.mem.eql(u8, description.schema, "agentcore.session-description/v1") or
        !validSessionId(description.session_id) or
        description.policy_generation == 0 or
        !validBoundedText(description.model, 4096) or
        (description.image_input.source == .unknown and description.image_input.supported) or
        description.conversation.compact_boundary > description.conversation.message_count or
        !lowerHex64(description.mcp.selection_fingerprint))
        return error.InvalidPayload;
    if (description.skill.catalog_revision) |revision| if (!lowerHex64(revision))
        return error.InvalidPayload;
    if (description.mcp.tools.len > MAX_MCP_TOOLS_V1 or
        description.restore.issues.len > MAX_AUTHORITY_ISSUES_V1)
        return error.ResourceLimit;
    for (description.mcp.tools) |tool| try validateMcpIdentity(
        tool.server_binding_identity,
        tool.canonical_name,
        tool.schema_fingerprint,
        tool.permission_binding,
        tool.negotiated_protocol,
    );
    if (description.budget.soft_bytes > description.budget.hard_bytes or
        description.budget.durable_usage_bytes > description.budget.hard_bytes or
        description.budget.available_bytes !=
            description.budget.hard_bytes - description.budget.durable_usage_bytes)
        return error.InvalidPayload;
    try validateRestoreSummary(
        description.restore.health,
        description.restore.invalidated_skill_authority,
        description.restore.invalidated_permission_rules,
        description.restore.invalidated_mcp_bindings,
        description.restore.issues,
    );
    try validatePromptProfile(description.prompt.profile);
    if (description.prompt.manifest) |manifest| try validatePromptManifest(manifest);
}

fn validateRestoreReport(report: RestoreReport) SkillCatalogDecodeError!void {
    if (!std.mem.eql(u8, report.schema, "agentcore.restore-report/v1") or
        !validSessionId(report.session_id) or
        report.checkpoint_generation == 0 or
        report.policy_generation == 0)
        return error.InvalidPayload;
    if (report.issues.len > MAX_AUTHORITY_ISSUES_V1) return error.ResourceLimit;
    try validateRestoreSummary(
        report.health,
        report.skill.invalidated,
        report.permission.invalidated_rules,
        report.mcp.invalidated_bindings,
        report.issues,
    );
}

fn validateRestoreSummary(
    health: RestoreHealth,
    invalidated_skill: u32,
    invalidated_permission: u32,
    invalidated_mcp: u32,
    issues: []const AuthorityIssue,
) SkillCatalogDecodeError!void {
    const invalidated = invalidated_skill != 0 or invalidated_permission != 0 or invalidated_mcp != 0;
    if ((health == .complete and (invalidated or issues.len != 0)) or
        (health == .degraded and !invalidated and issues.len == 0))
        return error.InvalidPayload;
    for (issues) |issue| try validateAuthorityIssue(issue);
}

fn validateAuthorityIssue(issue: AuthorityIssue) SkillCatalogDecodeError!void {
    if (!lowerHex64(issue.issue_id)) return error.InvalidPayload;
    if (issue.skill_id) |value| if (!lowerHex64(value)) return error.InvalidPayload;
    if (issue.permission_rule_id) |value| if (!lowerHex64(value)) return error.InvalidPayload;
    if (issue.server_binding_identity) |value| if (!lowerHex64(value)) return error.InvalidPayload;
    if (issue.authority_binding) |value| if (!lowerHex64(value)) return error.InvalidPayload;
    if (issue.canonical_name) |value| if (!validBoundedText(value, 128))
        return error.InvalidPayload;
}

fn validateMcpIdentity(
    server_binding_identity: []const u8,
    canonical_name: []const u8,
    schema_fingerprint: []const u8,
    permission_binding: []const u8,
    negotiated_protocol: ?[]const u8,
) SkillCatalogDecodeError!void {
    if (!lowerHex64(server_binding_identity) or
        !validBoundedText(canonical_name, 128) or
        !lowerHex64(schema_fingerprint) or
        !lowerHex64(permission_binding))
        return error.InvalidPayload;
    if (negotiated_protocol) |protocol| if (!validMcpProtocol(protocol))
        return error.InvalidPayload;
}

fn validPermissionTool(tool: PermissionTool) bool {
    if (!validBoundedText(tool.name, 128) or !lowerHex64(tool.binding)) return false;
    const all_zero = allAsciiZero(tool.binding);
    return if (tool.namespace == .builtin) all_zero else !all_zero;
}

fn containsPermissionChoice(values: []const PermissionChoice, choice: PermissionChoice) bool {
    for (values) |value| if (value == choice) return true;
    return false;
}

fn validSessionId(value: []const u8) bool {
    return value.len == 24 and lowerHex(value);
}

fn validMcpProtocol(value: []const u8) bool {
    return std.mem.eql(u8, value, "2026-07-28") or
        std.mem.eql(u8, value, "2025-11-25") or
        std.mem.eql(u8, value, "2025-06-18");
}

fn validBoundedText(value: []const u8, max: usize) bool {
    return value.len != 0 and value.len <= max and std.unicode.utf8ValidateSlice(value);
}

fn allAsciiZero(value: []const u8) bool {
    for (value) |byte| if (byte != '0') return false;
    return true;
}

fn lowerHex(value: []const u8) bool {
    for (value) |byte| {
        if (!std.ascii.isDigit(byte) and (byte < 'a' or byte > 'f')) return false;
    }
    return true;
}

fn lowerHex64(value: []const u8) bool {
    return value.len == 64 and lowerHex(value);
}

fn validInvocationName(name: []const u8) bool {
    if (name.len == 0 or name.len > 128) return false;
    if (!std.ascii.isAlphanumeric(name[0]) and name[0] != '_') return false;
    for (name[1..]) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and
            byte != '_' and byte != ':' and byte != '-')
            return false;
    }
    return true;
}

fn validSourceIdentity(value: []const u8) bool {
    if (value.len == 0 or value.len > 128) return false;
    for (value) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '.' and byte != '_' and
            byte != ':' and byte != '-') return false;
    }
    return true;
}

fn validArgumentNames(names: []const []const u8) bool {
    if (names.len > MAX_SKILL_ARGUMENT_VALUES_V1) return false;
    for (names, 0..) |name, index| {
        if (name.len == 0 or name.len > 64 or
            (!std.ascii.isAlphabetic(name[0]) and name[0] != '_'))
            return false;
        for (name[1..]) |byte| {
            if (!std.ascii.isAlphanumeric(byte) and byte != '_')
                return false;
        }
        for (names[0..index]) |earlier| {
            if (std.mem.eql(u8, earlier, name)) return false;
        }
    }
    return true;
}

fn testPermissionRequest() PermissionRequest {
    return .{
        .type = "permission",
        .request_id = "1111111111111111111111111111111111111111111111111111111111111111",
        .session_id = "000000000000000000000001",
        .run_id = 9,
        .tool_call_id = "tool-9",
        .hard_to_undo = false,
        .tool = .{
            .namespace = .builtin,
            .name = "Bash",
            .binding = "0000000000000000000000000000000000000000000000000000000000000000",
        },
        .canonical_arguments_digest = "3333333333333333333333333333333333333333333333333333333333333333",
        .policy_generation = 7,
        .arguments_json = "{\"command\":\"git status\"}",
        .responses = &.{ .deny_once, .deny_session, .allow_once, .allow_session },
        .candidate = .{
            .rule_id = "2222222222222222222222222222222222222222222222222222222222222222",
            .scope = .exact_arguments,
            .target = null,
        },
    };
}

test "CoreEvent decoder covers every ABI v1 tag" {
    const cases = [_][]const u8{
        "{\"text_chunk\":\"hello\"}",
        "{\"thinking_chunk\":\"private reasoning\"}",
        "{\"output_segment_begin\":{\"index\":1,\"turn\":2,\"group\":3}}",
        "{\"output_segment_end\":{\"index\":1,\"turn\":2,\"group\":3,\"disposition\":\"final\",\"bytes\":4}}",
        "{\"thinking_discarded\":{\"index\":1,\"turn\":2,\"group\":3,\"bytes\":17}}",
        "{\"tool_start\":{\"id\":\"t1\",\"name\":\"Read\",\"input\":\"{}\"}}",
        "{\"tool_progress\":{\"id\":\"t1\",\"text\":\"working\"}}",
        "{\"progress\":{\"turn\":1,\"tool_name\":\"Read\",\"tool_input\":\"{}\",\"tool_calls\":2}}",
        "{\"tool_result\":{\"id\":\"t1\",\"name\":\"Read\",\"input\":\"{}\",\"content\":\"ok\",\"is_error\":false,\"elapsed_ms\":18446744073709551615}}",
        "{\"file_changes\":{\"id\":\"t2\",\"name\":\"Edit\",\"changes\":[{\"locator\":{\"workspace_path\":\"src/main.zig\"},\"from_locator\":null,\"kind\":\"modified\",\"status\":\"applied\",\"tool\":\"Edit\",\"tool_use_id\":\"t2\",\"agent_depth\":0,\"before_bytes\":1,\"after_bytes\":2,\"unified_diff\":\"+x\\n\",\"diff_complete\":true}],\"overflow\":false,\"lost\":false}}",
        "{\"usage\":{\"input_tokens\":1,\"output_tokens\":2,\"cache_read_input_tokens\":3,\"cache_creation_input_tokens\":4}}",
        "{\"context_warning\":{\"current_tokens\":1,\"warning_threshold\":2,\"auto_compact_threshold\":3,\"blocking_limit\":4,\"level\":\"medium\"}}",
        "{\"auto_compact\":{\"dropped\":1,\"kept\":2,\"before_tokens\":3,\"after_tokens\":4,\"cause\":\"trigger\"}}",
        "{\"retry_notice\":{\"attempt\":1,\"max\":2,\"delay_ms\":3}}",
        "{\"wait_notice\":{\"seq\":1,\"active\":true,\"kind\":\"waiting_head\",\"elapsed_ms\":20000,\"remaining_delay_ms\":0,\"attempt\":0,\"max\":0,\"reason\":null,\"leave_recovery_note\":false,\"outage_elapsed_ms\":0}}",
        "{\"retry_attempt\":{\"attempt\":2,\"max\":3,\"outage_elapsed_ms\":1000,\"reason\":\"connection_failed\"}}",
        "{\"input_adopted\":{\"input_id\":18446744073709551615,\"sequence\":1,\"turn\":2}}",
        "{\"run_state\":{\"run_id\":9,\"transition_seq\":1,\"phase\":\"starting\",\"turn\":0,\"tool_calls\":0,\"in_flight_tools\":[]}}",
        "{\"model_error\":{\"run_id\":9,\"category\":\"overloaded\",\"code\":\"overloaded_error\",\"type\":\"overloaded_error\",\"message\":\"busy\",\"http_status\":529,\"request_id\":\"req-1\",\"retry\":\"retryable\",\"retry_after_ms\":1500,\"attempts\":2,\"truncated\":false}}",
        "{\"permission_provenance\":{\"decision\":\"allow\",\"source\":\"explicit_allow\",\"matched_rule_id\":null,\"session_id\":\"000000000000000000000001\",\"run_id\":1,\"tool_call_id\":\"tool-1\",\"request_id\":null,\"tool\":{\"namespace\":\"builtin\",\"name\":\"Read\",\"binding\":\"0000000000000000000000000000000000000000000000000000000000000000\"},\"canonical_arguments_digest\":\"1111111111111111111111111111111111111111111111111111111111111111\",\"policy_generation\":1,\"used_session_rule\":false,\"callback_outcome\":null,\"response\":null}}",
        "{\"prompt_manifest\":{\"sha256\":\"" ++ "a" ** 64 ++ "\",\"sections\":[{\"id\":\"metacodes:identity\",\"order\":-1000,\"origin\":\"host\",\"class\":\"replaceable\",\"sha256\":\"" ++ "b" ** 64 ++ "\"},{\"id\":\"metacodes:safety-policy\",\"order\":-900,\"origin\":\"kernel\",\"class\":\"locked\",\"sha256\":\"" ++ "c" ** 64 ++ "\"}]}}",
        "{\"goal_updated\":{\"id\":\"0123456789abcdef01234567\",\"objective\":\"ship it\",\"status\":\"budget_limited\",\"token_budget\":100,\"tokens_used\":120,\"time_used_ms\":5,\"created_at_ms\":1,\"updated_at_ms\":2}}",
        "{\"notification\":{\"message\":\"done\"}}",
        "{\"request_overrides_unsent\":{\"fields\":[\"temperature\",\"response_format\"],\"protocol\":\"anthropic_messages\",\"message\":\"Not sent on Anthropic Messages: temperature, response_format.\"}}",
        "{\"session_title_updated\":{\"session_id\":\"0123456789abcdef01234567\",\"title\":\"Fix Windows test timeout\",\"display_label\":\"Fix Windows test timeout\",\"title_source\":\"auto\",\"usage\":{\"input_tokens\":412,\"output_tokens\":18,\"cost_usd\":0.00018}}}",
        "{\"stream_done\":{}}",
        "{\"teamwork_snapshot\":{\"run_id\":\"run-7\",\"goal\":\"Add feature.txt\",\"phase\":\"implementing\",\"done\":0,\"total\":0,\"seats\":[],\"budget\":{\"cap_usd\":5,\"spent_usd\":0},\"audit\":{\"used\":0,\"max\":2,\"last\":null},\"candidates\":[]}}",
        "{\"teamwork_event\":{\"change\":{\"kind\":\"phase\",\"from\":\"approved\",\"to\":\"implementing\"},\"snapshot\":{\"run_id\":\"run-7\",\"goal\":\"Add feature.txt\",\"phase\":\"implementing\",\"done\":0,\"total\":0,\"seats\":[],\"budget\":{\"cap_usd\":5,\"spent_usd\":0},\"audit\":{\"used\":0,\"max\":2,\"last\":null},\"candidates\":[]}}}",
        "{\"stream_begin\":null}",
        "{\"set_current_tool\":{\"name\":\"Read\"}}",
        "{\"clear_current_tool\":null}",
        "{\"config_changed\":{\"mode\":\"default\"}}",
        "{\"session_lifecycle\":{\"created\":\"0123456789abcdef01234567\"}}",
        "{\"agent_lifecycle\":{\"spawned\":{\"id\":\"job_1\",\"agent_type\":\"Explore\",\"desc\":\"look around\",\"foreground\":true}}}",
        "{\"tasks_changed\":{\"invalidated\":{}}}",
        "{\"context_projection\":{\"kind\":\"large_tool_result_truncation\",\"changed_items\":1,\"bytes_before\":10,\"bytes_after\":5,\"active_messages\":3,\"cause\":\"pressure\"}}",
        "{\"environment_fault\":{\"tool\":\"Bash\",\"code\":\"working_directory_unavailable\",\"detail\":\"gone\",\"count\":1,\"limit\":3}}",
        "{\"ui_request_pending\":{\"tool_use_id\":\"tu_3\",\"request_json\":\"{\\\"kind\\\":\\\"video_timeline\\\"}\"}}",
        "{\"ui_request_resolved\":null}",
        "{\"diag_turn_begin\":{\"trace_id\":\"0123456789ab\",\"depth\":0,\"turn\":1}}",
        "{\"diag_turn_end\":{\"trace_id\":\"0123456789ab\",\"depth\":0,\"turn\":1,\"tool_calls\":2}}",
        "{\"diag_model_request\":{\"trace_id\":\"0123456789ab\",\"depth\":0,\"turn\":1,\"attempt\":1,\"elapsed_ms\":30,\"outcome\":\"ok\"}}",
        "{\"diag_compact_request\":{\"trace_id\":\"0123456789ab\",\"depth\":0,\"turn\":2,\"elapsed_ms\":40,\"outcome\":\"ok\",\"cause\":\"threshold\"}}",
        "{\"diag_compact_begin\":{\"trace_id\":\"0123456789ab\",\"depth\":0,\"turn\":2,\"cause\":\"threshold\"}}",
        "{\"diag_compact_end\":{\"trace_id\":\"0123456789ab\",\"depth\":0,\"turn\":2,\"elapsed_ms\":41,\"outcome\":\"ok\",\"cause\":\"threshold\"}}",
        "{\"diag_tool_stage\":{\"trace_id\":\"0123456789ab\",\"depth\":0,\"turn\":1,\"tool_calls\":2,\"elapsed_ms\":7}}",
        "{\"diag_breaker_tripped\":{\"trace_id\":\"0123456789ab\",\"depth\":0,\"same_err_count\":3}}",
        "{\"diag_cache_break\":{\"trace_id\":\"0123456789ab\",\"depth\":0,\"cache_read\":10,\"cache_creation\":20}}",
        "{\"diag_continuation\":{\"trace_id\":\"0123456789ab\",\"depth\":0,\"n\":1,\"max\":3}}",
        "{\"policy_decision\":{\"trace_id\":\"0123456789ab\",\"depth\":0,\"id\":\"tu_1\",\"tool\":\"Bash\",\"decision\":\"allow\",\"source\":\"mode\",\"allowed\":true}}",
        "{\"diag_run_end\":{\"trace_id\":\"0123456789ab\",\"depth\":0,\"turns\":2,\"tool_calls\":3,\"stop_reason_name\":\"end_turn\"}}",
    };
    try std.testing.expectEqual(std.meta.fields(std.meta.Tag(CoreEvent)).len, cases.len);
    var seen = std.EnumSet(std.meta.Tag(CoreEvent)).initEmpty();
    for (cases) |encoded| {
        const parsed = try decodeCoreEvent(std.testing.allocator, encoded);
        defer parsed.deinit();
        switch (parsed.value) {
            .known => |event| seen.insert(std.meta.activeTag(event)),
            .unknown => return error.UnexpectedUnknownEvent,
        }
    }
    try std.testing.expectEqual(std.meta.fields(std.meta.Tag(CoreEvent)).len, seen.count());
}

test "auto_compact carries the cause of a compaction inside a Run (issue #430)" {
    // A Run compacts at its own boundaries; `cause` says which pressure asked.
    // The set is open (a Host must accept a cause it does not know), these
    // are the ones a Revision 28 Run reports.
    const causes = [_][]const u8{
        "pre_sampling_pending_turn_threshold",
        "post_tool_follow_up_threshold",
        "context_window_exceeded_recovery",
        "durable_capacity_threshold",
        "durable_capacity_recovery",
        "summary_fallback",
        "tool_result_pressure",
    };
    for (causes) |cause| {
        const encoded = try std.fmt.allocPrint(
            std.testing.allocator,
            "{{\"auto_compact\":{{\"dropped\":4,\"kept\":10,\"before_tokens\":9000,\"after_tokens\":2000,\"cause\":\"{s}\"}}}}",
            .{cause},
        );
        defer std.testing.allocator.free(encoded);
        const parsed = try decodeCoreEvent(std.testing.allocator, encoded);
        defer parsed.deinit();
        const event = parsed.value.known.auto_compact;
        try std.testing.expectEqualStrings(cause, event.cause);
        try std.testing.expectEqual(@as(u32, 4), event.dropped);
        try std.testing.expectEqual(@as(u64, 2000), event.after_tokens);
    }
}

test "goal events and documents carry only goals the runtime could have written (Revision 23)" {
    const a = std.testing.allocator;
    const good = "{\"id\":\"0123456789abcdef01234567\",\"objective\":\"ship it\",\"status\":\"active\",\"token_budget\":null,\"tokens_used\":0,\"time_used_ms\":0,\"created_at_ms\":1,\"updated_at_ms\":1}";
    const event = try decodeCoreEvent(a, "{\"goal_updated\":" ++ good ++ "}");
    event.deinit();
    for ([_][]const u8{
        "{\"goal_updated\":{\"id\":\"0123456789ABCDEF01234567\",\"objective\":\"ship it\",\"status\":\"active\",\"token_budget\":null,\"tokens_used\":0,\"time_used_ms\":0,\"created_at_ms\":1,\"updated_at_ms\":1}}",
        "{\"goal_updated\":{\"id\":\"0123456789abcdef01234567\",\"objective\":\" ship it\",\"status\":\"active\",\"token_budget\":null,\"tokens_used\":0,\"time_used_ms\":0,\"created_at_ms\":1,\"updated_at_ms\":1}}",
        "{\"goal_updated\":{\"id\":\"0123456789abcdef01234567\",\"objective\":\"ship it\",\"status\":\"active\",\"token_budget\":0,\"tokens_used\":0,\"time_used_ms\":0,\"created_at_ms\":1,\"updated_at_ms\":1}}",
        "{\"goal_updated\":{\"id\":\"0123456789abcdef01234567\",\"objective\":\"ship it\",\"status\":\"done\",\"token_budget\":null,\"tokens_used\":0,\"time_used_ms\":0,\"created_at_ms\":1,\"updated_at_ms\":1}}",
    }) |encoded| try std.testing.expectError(error.InvalidPayload, decodeCoreEvent(a, encoded));

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    try std.testing.expect((try decodeGoalDocument(arena.allocator(), "{\"goal\":null}")).goal == null);
    const document = try decodeGoalDocument(arena.allocator(), "{\"goal\":" ++ good ++ "}");
    try std.testing.expectEqualStrings("ship it", document.goal.?.objective);
    try std.testing.expectEqual(GoalStatus.active, document.goal.?.status);
    try std.testing.expectError(error.InvalidPayload, decodeGoalDocument(arena.allocator(), "{\"goal\":{\"id\":\"x\"}}"));
}

test "decoded strings are owned independently of callback input" {
    const allocator = std.testing.allocator;
    const encoded = try allocator.dupe(u8, "{\"text_chunk\":\"owned\"}");
    var parsed = try decodeCoreEvent(allocator, encoded);
    @memset(encoded, 'x');
    allocator.free(encoded);
    defer parsed.deinit();
    switch (parsed.value) {
        .known => |event| try std.testing.expectEqualStrings("owned", event.text_chunk),
        .unknown => return error.UnexpectedUnknownEvent,
    }
}

test "known payloads accept additive fields" {
    var parsed = try decodeCoreEvent(std.testing.allocator, "{\"retry_notice\":{\"attempt\":1,\"max\":2,\"delay_ms\":3,\"future_hint\":true}}");
    defer parsed.deinit();
    switch (parsed.value) {
        .known => |event| try std.testing.expectEqual(@as(u64, 3), event.retry_notice.delay_ms),
        .unknown => return error.UnexpectedUnknownEvent,
    }

    var ui = try decodeUiRequest(std.testing.allocator, "{\"type\":\"permission\",\"request_id\":\"1111111111111111111111111111111111111111111111111111111111111111\",\"session_id\":\"000000000000000000000001\",\"run_id\":9,\"tool_call_id\":\"tool-9\",\"hard_to_undo\":false,\"tool\":{\"namespace\":\"builtin\",\"name\":\"Bash\",\"binding\":\"0000000000000000000000000000000000000000000000000000000000000000\"},\"canonical_arguments_digest\":\"3333333333333333333333333333333333333333333333333333333333333333\",\"policy_generation\":7,\"arguments_json\":\"{\\\"command\\\":\\\"git status\\\"}\",\"responses\":[\"deny_once\",\"deny_session\",\"allow_once\",\"allow_session\"],\"candidate\":{\"rule_id\":\"2222222222222222222222222222222222222222222222222222222222222222\",\"scope\":\"exact_arguments\",\"target\":null},\"future_hint\":true}");
    defer ui.deinit();
    try std.testing.expectEqualStrings("Bash", ui.value.permission.tool.name);
}

test "a permission request may offer the whole-Tool answers after the others, and only in that order" {
    const a = std.testing.allocator;
    const head = "{\"type\":\"permission\",\"request_id\":\"1111111111111111111111111111111111111111111111111111111111111111\",\"session_id\":\"000000000000000000000001\",\"run_id\":9,\"tool_call_id\":\"tool-9\",\"hard_to_undo\":false,\"tool\":{\"namespace\":\"builtin\",\"name\":\"Bash\",\"binding\":\"0000000000000000000000000000000000000000000000000000000000000000\"},\"canonical_arguments_digest\":\"3333333333333333333333333333333333333333333333333333333333333333\",\"policy_generation\":7,\"arguments_json\":\"{\\\"command\\\":\\\"git status\\\"}\",\"responses\":";
    const tail = ",\"candidate\":{\"rule_id\":\"2222222222222222222222222222222222222222222222222222222222222222\",\"scope\":\"exact_arguments\",\"target\":null}}";
    inline for (.{
        "[\"deny_once\",\"deny_session\",\"allow_once\",\"allow_session\",\"deny_tool\",\"allow_tool\"]",
        "[\"deny_once\",\"deny_session\",\"allow_once\",\"deny_tool\"]",
    }) |responses| {
        var ui = try decodeUiRequest(a, head ++ responses ++ tail);
        ui.deinit();
    }
    inline for (.{
        "[\"deny_once\",\"deny_session\",\"allow_once\",\"allow_tool\"]",
        "[\"deny_once\",\"deny_session\",\"allow_once\",\"allow_session\",\"allow_tool\",\"deny_tool\"]",
        "[\"deny_once\",\"deny_session\",\"allow_once\",\"allow_session\",\"deny_tool\"]",
    }) |responses| {
        try std.testing.expectError(error.InvalidPayload, decodeUiRequest(a, head ++ responses ++ tail));
    }
}

test "a permission request says whether the call is hard to undo, and one that does not say is refused" {
    const a = std.testing.allocator;
    const head = "{\"type\":\"permission\",\"request_id\":\"1111111111111111111111111111111111111111111111111111111111111111\",\"session_id\":\"000000000000000000000001\",\"run_id\":9,\"tool_call_id\":\"tool-9\",";
    const tail = "\"tool\":{\"namespace\":\"builtin\",\"name\":\"Bash\",\"binding\":\"0000000000000000000000000000000000000000000000000000000000000000\"},\"canonical_arguments_digest\":\"3333333333333333333333333333333333333333333333333333333333333333\",\"policy_generation\":7,\"arguments_json\":\"{\\\"command\\\":\\\"rm -rf build\\\"}\",\"responses\":[\"deny_once\",\"allow_once\"],\"candidate\":null}";
    for ([_]bool{ true, false }) |hard| {
        const encoded = try std.mem.concat(a, u8, &.{ head, if (hard) "\"hard_to_undo\":true," else "\"hard_to_undo\":false,", tail });
        defer a.free(encoded);
        var parsed = try decodeUiRequest(a, encoded);
        defer parsed.deinit();
        try std.testing.expectEqual(hard, parsed.value.permission.hard_to_undo);
    }
    const missing = try std.mem.concat(a, u8, &.{ head, tail });
    defer a.free(missing);
    try std.testing.expectError(error.InvalidPayload, decodeUiRequest(a, missing));
}

test "permission candidates name their scope and only file_target names a file" {
    const a = std.testing.allocator;
    const prefix = "{\"type\":\"permission\",\"request_id\":\"1111111111111111111111111111111111111111111111111111111111111111\",\"session_id\":\"000000000000000000000001\",\"run_id\":9,\"tool_call_id\":\"tool-9\",\"hard_to_undo\":false,\"tool\":{\"namespace\":\"builtin\",\"name\":\"";
    const middle = "\",\"binding\":\"0000000000000000000000000000000000000000000000000000000000000000\"},\"canonical_arguments_digest\":\"3333333333333333333333333333333333333333333333333333333333333333\",\"policy_generation\":7,\"arguments_json\":\"{\\\"file_path\\\":\\\"a.txt\\\",\\\"content\\\":\\\"x\\\"}\",\"responses\":[\"deny_once\",\"deny_session\",\"allow_once\",\"allow_session\"],\"candidate\":{\"rule_id\":\"2222222222222222222222222222222222222222222222222222222222222222\",";
    const Case = struct { tool: []const u8, candidate: []const u8 };
    const accepted = [_]Case{
        .{ .tool = "Write", .candidate = "\"scope\":\"file_target\",\"target\":\"/w/a.txt\"}}" },
        .{ .tool = "Edit", .candidate = "\"scope\":\"file_target\",\"target\":\"/w/a.txt\"}}" },
        .{ .tool = "Write", .candidate = "\"scope\":\"exact_arguments\",\"target\":null}}" },
    };
    for (accepted) |case| {
        const encoded = try std.mem.concat(a, u8, &.{ prefix, case.tool, middle, case.candidate });
        defer a.free(encoded);
        var parsed = try decodeUiRequest(a, encoded);
        defer parsed.deinit();
        const candidate = parsed.value.permission.candidate.?;
        if (candidate.scope == .file_target)
            try std.testing.expectEqualStrings("/w/a.txt", candidate.target.?)
        else
            try std.testing.expect(candidate.target == null);
    }
    const refused = [_]Case{
        // Only built-in Write and Edit have a file scope.
        .{ .tool = "Bash", .candidate = "\"scope\":\"file_target\",\"target\":\"/w/a.txt\"}}" },
        // A file scope names its file; an exact one names none.
        .{ .tool = "Write", .candidate = "\"scope\":\"file_target\",\"target\":null}}" },
        .{ .tool = "Write", .candidate = "\"scope\":\"file_target\",\"target\":\"\"}}" },
        .{ .tool = "Write", .candidate = "\"scope\":\"exact_arguments\",\"target\":\"/w/a.txt\"}}" },
        // The field is part of the exact wire shape.
        .{ .tool = "Write", .candidate = "\"scope\":\"exact_arguments\"}}" },
        .{ .tool = "Write", .candidate = "\"scope\":\"directory\",\"target\":\"/w\"}}" },
    };
    for (refused) |case| {
        const encoded = try std.mem.concat(a, u8, &.{ prefix, case.tool, middle, case.candidate });
        defer a.free(encoded);
        if (decodeUiRequest(a, encoded)) |parsed| {
            var owned = parsed;
            owned.deinit();
            return error.TestExpectedError;
        } else |_| {}
    }
}

test "wire integers accept full u32 and u64 ranges" {
    var parsed = try decodeCoreEvent(std.testing.allocator, "{\"progress\":{\"turn\":4294967295,\"tool_name\":\"Read\",\"tool_input\":\"{}\",\"tool_calls\":4294967295}}");
    defer parsed.deinit();
    switch (parsed.value) {
        .known => |event| {
            try std.testing.expectEqual(std.math.maxInt(u32), event.progress.turn);
            try std.testing.expectEqual(std.math.maxInt(u32), event.progress.tool_calls);
        },
        .unknown => return error.UnexpectedUnknownEvent,
    }
}

test "CoreEvent decoder preserves unknown observation tags" {
    var parsed = try decodeCoreEvent(std.testing.allocator, "{\"future_event\":{\"answer\":42}}");
    defer parsed.deinit();
    switch (parsed.value) {
        .known => return error.UnexpectedKnownEvent,
        .unknown => |event| {
            try std.testing.expectEqualStrings("future_event", event.tag);
            try std.testing.expectEqualStrings("{\"answer\":42}", event.payload_json);
        },
    }
}

test "CoreEvent decoder accepts bounded file references and rejects oversized ones" {
    var parsed = try decodeCoreEvent(
        std.testing.allocator,
        "{\"tool_result\":{\"id\":\"t1\",\"name\":\"Read\",\"input\":\"{}\",\"content\":\"ok\",\"is_error\":false,\"file_refs\":[{\"locator\":{\"workspace_path\":\"src/main.zig\"},\"title\":\"main.zig\",\"kind\":\"read\",\"range\":{\"start\":{\"line\":1,\"column\":1},\"end\":{\"line\":2,\"column\":1}}}]}}",
    );
    defer parsed.deinit();
    switch (parsed.value) {
        .known => |event| switch (event) {
            .tool_result => |result| {
                try std.testing.expect(result.file_refs != null);
                try std.testing.expectEqual(@as(usize, 1), result.file_refs.?.len);
                try std.testing.expectEqualStrings("read", result.file_refs.?[0].kind);
                try std.testing.expectEqual(@as(u32, 2), result.file_refs.?[0].range.?.end.line);
            },
            else => return error.UnexpectedEvent,
        },
        .unknown => return error.UnexpectedEvent,
    }

    var oversized = std.ArrayList(u8).empty;
    defer oversized.deinit(std.testing.allocator);
    try oversized.appendSlice(std.testing.allocator, "{\"tool_result\":{\"id\":\"t1\",\"name\":\"Read\",\"input\":\"{}\",\"content\":\"ok\",\"is_error\":false,\"file_refs\":[");
    var i: usize = 0;
    while (i < MAX_FILE_REFS_PER_TOOL_RESULT_V1 + 1) : (i += 1) {
        if (i != 0) try oversized.append(std.testing.allocator, ',');
        try oversized.appendSlice(std.testing.allocator, "{\"locator\":{\"workspace_path\":\"x\"}}");
    }
    try oversized.appendSlice(std.testing.allocator, "]}}");
    try std.testing.expectError(error.InvalidPayload, decodeCoreEvent(std.testing.allocator, oversized.items));
    try std.testing.expectError(error.InvalidPayload, decodeCoreEvent(
        std.testing.allocator,
        "{\"tool_result\":{\"id\":\"t1\",\"name\":\"Read\",\"input\":\"{}\",\"content\":\"ok\",\"is_error\":false,\"file_refs\":[{\"locator\":{\"workspace_path\":\"x\"},\"title\":\"x\",\"kind\":\"read\",\"range\":{\"start\":{\"line\":3,\"column\":1},\"end\":{\"line\":2,\"column\":1}}}]}}",
    ));
}

test "CoreEvent decoder accepts bounded file changes and rejects oversized ones" {
    var parsed = try decodeCoreEvent(
        std.testing.allocator,
        "{\"file_changes\":{\"id\":\"t1\",\"name\":\"ApplyPatch\",\"changes\":[{\"locator\":{\"workspace_path\":\"src/new.zig\"},\"from_locator\":{\"workspace_path\":\"src/old.zig\"},\"kind\":\"moved\",\"status\":\"applied\",\"tool\":\"ApplyPatch\",\"tool_use_id\":\"t1\",\"agent_depth\":1,\"before_bytes\":3,\"after_bytes\":4,\"unified_diff\":\"-old\\n+new\\n\",\"diff_complete\":true}],\"overflow\":false,\"lost\":false}}",
    );
    defer parsed.deinit();
    switch (parsed.value) {
        .known => |event| switch (event) {
            .file_changes => |value| {
                try std.testing.expectEqual(@as(usize, 1), value.changes.len);
                try std.testing.expectEqual(FileChangeKind.moved, value.changes[0].kind);
                try std.testing.expectEqual(FileChangeStatus.applied, value.changes[0].status);
                try std.testing.expectEqualStrings("src/old.zig", value.changes[0].from_locator.?.workspace_path);
                try std.testing.expectEqualStrings("-old\n+new\n", value.changes[0].unified_diff.?);
            },
            else => return error.UnexpectedEvent,
        },
        .unknown => return error.UnexpectedEvent,
    }

    var too_many = std.ArrayList(u8).empty;
    defer too_many.deinit(std.testing.allocator);
    try too_many.appendSlice(std.testing.allocator, "{\"file_changes\":{\"id\":\"t1\",\"name\":\"Edit\",\"changes\":[");
    var i: usize = 0;
    while (i < MAX_FILE_CHANGES_PER_TOOL_RESULT_V1 + 1) : (i += 1) {
        if (i != 0) try too_many.append(std.testing.allocator, ',');
        try too_many.appendSlice(std.testing.allocator, "{\"locator\":{\"workspace_path\":\"x\"},\"kind\":\"modified\",\"status\":\"applied\",\"tool\":\"Edit\",\"tool_use_id\":\"t1\",\"agent_depth\":0,\"before_bytes\":1,\"after_bytes\":2}");
    }
    try too_many.appendSlice(std.testing.allocator, "]}}");
    try std.testing.expectError(error.InvalidPayload, decodeCoreEvent(std.testing.allocator, too_many.items));

    var oversized_diff = std.ArrayList(u8).empty;
    defer oversized_diff.deinit(std.testing.allocator);
    try oversized_diff.appendSlice(std.testing.allocator, "{\"file_changes\":{\"id\":\"t1\",\"name\":\"Edit\",\"changes\":[{\"locator\":{\"workspace_path\":\"x\"},\"kind\":\"modified\",\"status\":\"applied\",\"tool\":\"Edit\",\"tool_use_id\":\"t1\",\"agent_depth\":0,\"before_bytes\":1,\"after_bytes\":2,\"unified_diff\":\"");
    try oversized_diff.appendNTimes(std.testing.allocator, 'x', MAX_UNIFIED_DIFF_BYTES_V1 + 1);
    try oversized_diff.appendSlice(std.testing.allocator, "\"}]}}");
    try std.testing.expectError(error.InvalidPayload, decodeCoreEvent(std.testing.allocator, oversized_diff.items));
}

test "CoreEvent decoder normalizes malformed and invalid inputs" {
    const a = std.testing.allocator;
    try std.testing.expectError(error.MalformedJson, decodeCoreEvent(a, "{"));
    try std.testing.expectError(error.InvalidPayload, decodeCoreEvent(a, "{\"stream_done\":{},\"future_event\":{}}"));
    try std.testing.expectError(error.InvalidPayload, decodeCoreEvent(a, "{\"stream_done\":{},\"stream_done\":{}}"));
    try std.testing.expectError(error.InvalidPayload, decodeCoreEvent(a, "{\"retry_notice\":{\"attempt\":1,\"max\":2}}"));
    try std.testing.expectError(error.InvalidPayload, decodeCoreEvent(a, "{\"request_overrides_unsent\":{\"fields\":[],\"protocol\":\"anthropic_messages\",\"message\":\"Not sent.\"}}"));
    try std.testing.expectError(error.InvalidPayload, decodeCoreEvent(a, "{\"session_title_updated\":{\"session_id\":\"\",\"title\":\"t\",\"display_label\":\"t\",\"title_source\":\"auto\"}}"));
    try std.testing.expectError(error.InvalidPayload, decodeCoreEvent(a, "{\"session_title_updated\":{\"session_id\":\"0123456789abcdef01234567\",\"title\":\"t\",\"display_label\":\"t\",\"title_source\":\"bogus\"}}"));
    try std.testing.expectError(error.InvalidPayload, decodeCoreEvent(a, "{\"retry_notice\":{\"attempt\":-1,\"max\":2,\"delay_ms\":3}}"));
    try std.testing.expectError(error.InvalidPayload, decodeCoreEvent(a, "{\"retry_notice\":{\"attempt\":1,\"max\":2,\"delay_ms\":18446744073709551616}}"));
    {
        const decoded = try decodeCoreEvent(a, "{\"model_error\":{\"run_id\":7,\"category\":\"payment_required\",\"code\":\"never_heard_of_it\",\"type\":null,\"message\":\"Top up\",\"http_status\":402,\"request_id\":\"req-1\",\"retry\":\"not_retryable\",\"retry_after_ms\":null,\"attempts\":2,\"truncated\":false,\"added_later\":true}}");
        defer decoded.deinit();
        const detail = decoded.value.known.model_error;
        try std.testing.expectEqual(@as(u64, 7), detail.run_id);
        try std.testing.expectEqual(ModelErrorCategory.payment_required, detail.category);
        try std.testing.expectEqualStrings("never_heard_of_it", detail.code.?);
        try std.testing.expectEqual(@as(?u16, 402), detail.http_status);
        try std.testing.expectEqual(@as(u32, 2), detail.attempts);
    }
    // A model_error always says which Run, something to show, and how many
    // tries; zero tries only for a request that never left (no HTTP status).
    try std.testing.expectError(error.InvalidPayload, decodeCoreEvent(a, "{\"model_error\":{\"run_id\":0,\"category\":\"unknown\",\"message\":\"m\",\"retry\":\"unknown\",\"attempts\":1}}"));
    try std.testing.expectError(error.InvalidPayload, decodeCoreEvent(a, "{\"model_error\":{\"run_id\":1,\"category\":\"unknown\",\"message\":\"\",\"retry\":\"unknown\",\"attempts\":1}}"));
    try std.testing.expectError(error.InvalidPayload, decodeCoreEvent(a, "{\"model_error\":{\"run_id\":1,\"category\":\"unknown\",\"message\":\"m\",\"http_status\":500,\"retry\":\"unknown\",\"attempts\":0}}"));
    {
        const decoded = try decodeCoreEvent(a, "{\"model_error\":{\"run_id\":1,\"category\":\"context_window\",\"code\":\"message_exceeds_context_window\",\"message\":\"m\",\"http_status\":null,\"retry\":\"not_retryable\",\"attempts\":0}}");
        defer decoded.deinit();
        const detail = decoded.value.known.model_error;
        try std.testing.expectEqual(@as(u32, 0), detail.attempts);
        try std.testing.expectEqual(@as(?u16, null), detail.http_status);
        try std.testing.expectEqualStrings("message_exceeds_context_window", detail.code.?);
    }
    // input_adopted names an accepted input: id, sequence and turn are never zero.
    try std.testing.expectError(error.InvalidPayload, decodeCoreEvent(a, "{\"input_adopted\":{\"input_id\":0,\"sequence\":1,\"turn\":1}}"));
    try std.testing.expectError(error.InvalidPayload, decodeCoreEvent(a, "{\"input_adopted\":{\"input_id\":1,\"sequence\":0,\"turn\":1}}"));
    try std.testing.expectError(error.InvalidPayload, decodeCoreEvent(a, "{\"input_adopted\":{\"input_id\":1,\"sequence\":1,\"turn\":0}}"));
    try std.testing.expectError(error.InvalidPayload, decodeCoreEvent(a, "{\"input_adopted\":{\"input_id\":1,\"sequence\":1}}"));
    // thinking_discarded names a withdrawn attempt: a 1-based turn and the
    // thinking bytes it showed, never zero; the segment identity is required.
    {
        const decoded = try decodeCoreEvent(a, "{\"thinking_discarded\":{\"index\":0,\"turn\":1,\"group\":0,\"bytes\":17,\"added_later\":true}}");
        defer decoded.deinit();
        const withdrawn = decoded.value.known.thinking_discarded;
        try std.testing.expectEqual(@as(u32, 0), withdrawn.index);
        try std.testing.expectEqual(@as(u32, 1), withdrawn.turn);
        try std.testing.expectEqual(@as(u64, 17), withdrawn.bytes);
    }
    try std.testing.expectError(error.InvalidPayload, decodeCoreEvent(a, "{\"thinking_discarded\":{\"index\":0,\"turn\":0,\"group\":0,\"bytes\":17}}"));
    try std.testing.expectError(error.InvalidPayload, decodeCoreEvent(a, "{\"thinking_discarded\":{\"index\":0,\"turn\":1,\"group\":0,\"bytes\":0}}"));
    try std.testing.expectError(error.InvalidPayload, decodeCoreEvent(a, "{\"thinking_discarded\":{\"turn\":1,\"group\":0,\"bytes\":17}}"));
}

test "UiRequest decoder covers every tag and response encoder enforces pairing" {
    const a = std.testing.allocator;
    const requests = [_][]const u8{
        "{\"ask_question\":[{\"question\":\"Continue?\",\"header\":\"Choice\",\"multi\":false,\"options\":[{\"label\":\"Yes\",\"description\":\"Proceed\",\"preview\":\"\"}]}]}",
        "{\"type\":\"permission\",\"request_id\":\"1111111111111111111111111111111111111111111111111111111111111111\",\"session_id\":\"000000000000000000000001\",\"run_id\":9,\"tool_call_id\":\"tool-9\",\"hard_to_undo\":false,\"tool\":{\"namespace\":\"builtin\",\"name\":\"Bash\",\"binding\":\"0000000000000000000000000000000000000000000000000000000000000000\"},\"canonical_arguments_digest\":\"3333333333333333333333333333333333333333333333333333333333333333\",\"policy_generation\":7,\"arguments_json\":\"{\\\"command\\\":\\\"git status\\\"}\",\"responses\":[\"deny_once\",\"deny_session\",\"allow_once\",\"allow_session\"],\"candidate\":{\"rule_id\":\"2222222222222222222222222222222222222222222222222222222222222222\",\"scope\":\"exact_arguments\",\"target\":null}}",
    };
    try std.testing.expectEqual(std.meta.fields(std.meta.Tag(UiRequest)).len, requests.len);
    try std.testing.expectEqual(@as(usize, 2), std.meta.fields(std.meta.Tag(UiResponse)).len);
    for (requests) |encoded| {
        const parsed = try decodeUiRequest(a, encoded);
        parsed.deinit();
    }

    const first_values = [_][]const u8{"Yes"};
    const second_values = [_][]const u8{"需要转义 \"quote\""};
    const answers = [_]Answer{
        .{ .values = &first_values },
        .{ .values = &second_values },
    };
    const ask_request = UiRequest{ .ask_question = &.{
        .{ .question = "First?", .header = "One", .multi = false, .options = &.{.{ .label = "Yes", .description = "Proceed" }} },
        .{ .question = "Second?", .header = "Two", .multi = false, .options = &.{.{ .label = "Custom", .description = "Free text is allowed" }} },
    } };
    const encoded = try encodeUiResponse(a, ask_request, .{ .answers = &answers });
    defer a.free(encoded);
    try std.testing.expectEqualStrings("{\"answers\":[{\"values\":[\"Yes\"]},{\"values\":[\"需要转义 \\\"quote\\\"\"]}]}", encoded);

    const permission_request = UiRequest{ .permission = testPermissionRequest() };
    const permission_response = PermissionResponse{
        .permission = .allow_session,
        .request_id = permission_request.permission.request_id,
        .policy_generation = permission_request.permission.policy_generation,
        .rule_id = permission_request.permission.candidate.?.rule_id,
    };
    const permission = try encodeUiResponse(a, permission_request, .{ .permission = permission_response });
    defer a.free(permission);
    try std.testing.expectEqualStrings("{\"permission\":\"allow_session\",\"request_id\":\"1111111111111111111111111111111111111111111111111111111111111111\",\"policy_generation\":7,\"rule_id\":\"2222222222222222222222222222222222222222222222222222222222222222\"}", permission);
    try std.testing.expectError(error.MismatchedResponse, encodeUiResponse(a, permission_request, .{ .answers = &answers }));
    try std.testing.expectError(error.InvalidResponse, encodeUiResponse(a, ask_request, .{ .answers = answers[0..1] }));
}

test "answer cardinality uses an independent wire cap and preserves free text values" {
    const a = std.testing.allocator;
    const option = [_]AskOption{.{ .label = "Known", .description = "Catalog option" }};
    const multi_request = UiRequest{ .ask_question = &.{.{
        .question = "Choose or explain",
        .header = "Choice",
        .multi = true,
        .options = &option,
    }} };
    const free_text_values = [_][]const u8{ "Known", "free text outside options" };
    const free_text_answers = [_]Answer{.{ .values = &free_text_values }};
    const encoded = try encodeUiResponse(a, multi_request, .{ .answers = &free_text_answers });
    defer a.free(encoded);
    try std.testing.expectEqualStrings(
        "{\"answers\":[{\"values\":[\"Known\",\"free text outside options\"]}]}",
        encoded,
    );

    const empty_values = [_][]const u8{};
    const empty_answers = [_]Answer{.{ .values = &empty_values }};
    try std.testing.expectError(
        error.InvalidResponse,
        encodeUiResponse(a, multi_request, .{ .answers = &empty_answers }),
    );

    var too_many_values: [MAX_ANSWER_VALUES_PER_QUESTION_V1 + 1][]const u8 = undefined;
    for (&too_many_values) |*value| value.* = "x";
    const too_many_answers = [_]Answer{.{ .values = &too_many_values }};
    try std.testing.expectError(
        error.InvalidResponse,
        encodeUiResponse(a, multi_request, .{ .answers = &too_many_answers }),
    );

    const single_request = UiRequest{ .ask_question = &.{.{
        .question = "One answer",
        .header = "One",
        .multi = false,
        .options = &option,
    }} };
    try std.testing.expectError(
        error.InvalidResponse,
        encodeUiResponse(a, single_request, .{ .answers = &free_text_answers }),
    );

    const no_options_request = UiRequest{ .ask_question = &.{.{
        .question = "Impossible",
        .header = "None",
        .multi = true,
        .options = &.{},
    }} };
    try std.testing.expectError(
        error.InvalidResponse,
        encodeUiResponse(a, no_options_request, .{ .answers = &free_text_answers }),
    );
}

test "UiRequest decoder rejects unknown tags and invalid payloads" {
    const a = std.testing.allocator;
    try std.testing.expectError(error.MalformedJson, decodeUiRequest(a, "{"));
    try std.testing.expectError(error.UnknownTag, decodeUiRequest(a, "{\"future\":{}}"));
    try std.testing.expectError(error.InvalidPayload, decodeUiRequest(a, "{\"type\":\"permission\"}"));
    try std.testing.expectError(error.UnknownTag, decodeUiRequest(a, "{\"type\":\"future\"}"));
    try std.testing.expectError(error.InvalidPayload, decodeUiRequest(a, "{\"type\":\"permission\",\"type\":\"permission\"}"));
    try std.testing.expectError(error.InvalidPayload, decodeUiRequest(a, "{\"ask_question\":{}}"));
}

test "UiResponse decoder rejects unknown tags and invalid payloads" {
    const a = std.testing.allocator;
    var permission = try decodeUiResponse(a, "{\"permission\":\"allow_once\",\"request_id\":\"1111111111111111111111111111111111111111111111111111111111111111\",\"policy_generation\":7}");
    defer permission.deinit();
    try std.testing.expectEqual(PermissionChoice.allow_once, permission.value.permission.permission);
    try std.testing.expectError(error.UnknownTag, decodeUiResponse(a, "{\"future\":{}}"));
    try std.testing.expectError(error.InvalidPayload, decodeUiResponse(a, "{\"permission\":\"future\"}"));
    try std.testing.expectError(error.InvalidPayload, decodeUiResponse(a, "{\"permission\":\"allow_once\",\"request_id\":\"1111111111111111111111111111111111111111111111111111111111111111\",\"policy_generation\":7,\"answers\":[]}"));
}

test "Skill catalog decoder owns and validates the public descriptor" {
    const a = std.testing.allocator;
    const scope_id = "0" ** 64;
    const revision = "1" ** 64;
    const skill_id = "c97ace4c8fef2cee8fa0f3c9f52aab18dbd4f42438afe362ffb8f75ce4c04b84";
    const encoded = try std.fmt.allocPrint(
        a,
        "{{\"schema\":\"metask.skill-catalog/v1\",\"catalog_scope_id\":\"{s}\",\"catalog_revision\":\"{s}\",\"health\":\"healthy\",\"skills\":[{{\"skill_id\":\"{s}\",\"skill_policy_key\":\"review\",\"invocation_name\":\"review\",\"source\":{{\"provider_id\":\"agents.directory\",\"source_scope\":\"workspace\",\"source_instance_id\":\"agents.workspace.default\",\"contribution_id\":\"{s}\"}},\"content_revision\":\"{s}\",\"display_name\":\"Review\",\"description\":\"Review a target\",\"argument_hint\":\"\",\"user_invocable\":true,\"argument_schema\":{{\"schema\":\"metask.skill-arguments/v1\",\"max_values\":64,\"names\":[\"target\"]}}}}],\"issues\":[]}}",
        .{ scope_id, revision, skill_id, scope_id, revision },
    );
    var parsed = try decodeSkillCatalog(a, encoded);
    @memset(encoded, 'x');
    a.free(encoded);
    defer parsed.deinit();

    try std.testing.expectEqual(SkillCatalogHealth.healthy, parsed.value.health);
    try std.testing.expectEqual(@as(usize, 1), parsed.value.skills.len);
    try std.testing.expectEqualStrings("review", parsed.value.skills[0].invocation_name);
    try std.testing.expectEqualStrings(
        "target",
        parsed.value.skills[0].argument_schema.names[0],
    );
}

test "Skill catalog decoder rejects schema and semantic contradictions" {
    const a = std.testing.allocator;
    const hash = "0" ** 64;
    const wrong_schema = try std.fmt.allocPrint(
        a,
        "{{\"schema\":\"future\",\"catalog_scope_id\":\"{s}\",\"catalog_revision\":\"{s}\",\"health\":\"healthy\",\"skills\":[],\"issues\":[]}}",
        .{ hash, hash },
    );
    defer a.free(wrong_schema);
    try std.testing.expectError(
        error.InvalidPayload,
        decodeSkillCatalog(a, wrong_schema),
    );

    const contradictory_health = try std.fmt.allocPrint(
        a,
        "{{\"schema\":\"metask.skill-catalog/v1\",\"catalog_scope_id\":\"{s}\",\"catalog_revision\":\"{s}\",\"health\":\"degraded\",\"skills\":[],\"issues\":[]}}",
        .{ hash, hash },
    );
    defer a.free(contradictory_health);
    try std.testing.expectError(
        error.InvalidPayload,
        decodeSkillCatalog(a, contradictory_health),
    );
}

test "Skill catalog decoder preserves identity semantics for the consumer" {
    const a = std.testing.allocator;
    const hash = "0" ** 64;
    const review_id = "c97ace4c8fef2cee8fa0f3c9f52aab18dbd4f42438afe362ffb8f75ce4c04b84";
    const mismatched = try std.fmt.allocPrint(
        a,
        "{{\"schema\":\"metask.skill-catalog/v1\",\"catalog_scope_id\":\"{s}\",\"catalog_revision\":\"{s}\",\"health\":\"healthy\",\"skills\":[{{\"skill_id\":\"{s}\",\"skill_policy_key\":\"workctl\",\"invocation_name\":\"workctl\",\"source\":{{\"provider_id\":\"agents.directory\",\"source_scope\":\"workspace\",\"source_instance_id\":\"workspace.extra\",\"contribution_id\":\"{s}\"}},\"content_revision\":\"{s}\",\"display_name\":\"Workctl\",\"description\":\"Operate Work Agent\",\"argument_hint\":\"\",\"user_invocable\":true,\"argument_schema\":{{\"schema\":\"metask.skill-arguments/v1\",\"max_values\":64,\"names\":[]}}}}],\"issues\":[]}}",
        .{ hash, hash, review_id, hash, hash },
    );
    defer a.free(mismatched);
    var mismatched_parsed = try decodeSkillCatalog(a, mismatched);
    defer mismatched_parsed.deinit();
    try std.testing.expectEqualStrings(
        review_id,
        mismatched_parsed.value.skills[0].skill_id,
    );

    const skill = SkillDescriptor{
        .skill_id = review_id,
        .skill_policy_key = "review",
        .invocation_name = "review",
        .source = .{
            .provider_id = "agents.directory",
            .source_scope = .workspace,
            .source_instance_id = "agents.workspace.default",
            .contribution_id = hash,
        },
        .content_revision = hash,
        .display_name = "Review",
        .description = "Review code",
        .argument_hint = "",
        .user_invocable = true,
        .argument_schema = .{
            .schema = "metask.skill-arguments/v1",
            .max_values = MAX_SKILL_ARGUMENT_VALUES_V1,
            .names = &.{},
        },
    };
    const duplicate_catalog = SkillCatalog{
        .schema = "metask.skill-catalog/v1",
        .catalog_scope_id = hash,
        .catalog_revision = hash,
        .health = .healthy,
        .skills = &.{ skill, skill },
        .issues = &.{},
    };
    const duplicate = try std.json.Stringify.valueAlloc(a, duplicate_catalog, .{});
    defer a.free(duplicate);
    try std.testing.expectError(error.InvalidPayload, decodeSkillCatalog(a, duplicate));
}

test "Skill catalog decoder enforces the public Skill slot limit" {
    const a = std.testing.allocator;
    const hash = "0" ** 64;
    const skill = SkillDescriptor{
        .skill_id = "c97ace4c8fef2cee8fa0f3c9f52aab18dbd4f42438afe362ffb8f75ce4c04b84",
        .skill_policy_key = "review",
        .invocation_name = "review",
        .source = .{
            .provider_id = "agents.directory",
            .source_scope = .workspace,
            .source_instance_id = "agents.workspace.default",
            .contribution_id = hash,
        },
        .content_revision = hash,
        .display_name = "Review",
        .description = "Review code",
        .argument_hint = "",
        .user_invocable = true,
        .argument_schema = .{
            .schema = "metask.skill-arguments/v1",
            .max_values = MAX_SKILL_ARGUMENT_VALUES_V1,
            .names = &.{},
        },
    };
    const skills = try a.alloc(SkillDescriptor, MAX_SKILL_CATALOG_SKILLS_V1 + 1);
    defer a.free(skills);
    @memset(skills, skill);
    const oversized_catalog = SkillCatalog{
        .schema = "metask.skill-catalog/v1",
        .catalog_scope_id = hash,
        .catalog_revision = hash,
        .health = .healthy,
        .skills = skills,
        .issues = &.{},
    };
    const oversized = try std.json.Stringify.valueAlloc(a, oversized_catalog, .{});
    defer a.free(oversized);
    try expectSkillCatalogDecodeError(error.ResourceLimit, a, oversized);
}

test "Skill catalog decoder exposes typed degraded issues" {
    const a = std.testing.allocator;
    const hash = "0" ** 64;
    const encoded = try std.fmt.allocPrint(
        a,
        "{{\"schema\":\"metask.skill-catalog/v1\",\"catalog_scope_id\":\"{s}\",\"catalog_revision\":\"{s}\",\"health\":\"degraded\",\"skills\":[],\"issues\":[{{\"kind\":\"invalid\",\"code\":\"invalid_definition\",\"reason\":null,\"skill_policy_key\":\"review\",\"provider_id\":\"agents.directory\",\"source_scope\":\"workspace\",\"source_instance_id\":\"workspace.default\"}},{{\"kind\":\"invalid\",\"code\":\"invalid_invocation_name\",\"reason\":null,\"skill_policy_key\":null,\"provider_id\":\"agents.directory\",\"source_scope\":\"user\",\"source_instance_id\":\"user.default\"}},{{\"kind\":\"invalid\",\"code\":\"invalid_resource\",\"reason\":\"file_too_large\",\"skill_policy_key\":\"tinykg\",\"provider_id\":\"agents.directory\",\"source_scope\":\"user\",\"source_instance_id\":\"user.default\"}}]}}",
        .{ hash, hash },
    );
    defer a.free(encoded);
    var parsed = try decodeSkillCatalog(a, encoded);
    defer parsed.deinit();

    try std.testing.expectEqual(SkillCatalogHealth.degraded, parsed.value.health);
    try std.testing.expectEqual(@as(usize, 3), parsed.value.issues.len);
    try std.testing.expectEqual(
        SkillCatalogIssueCode.invalid_definition,
        parsed.value.issues[0].code,
    );
    try std.testing.expectEqualStrings(
        "review",
        parsed.value.issues[0].skill_policy_key.?,
    );
    try std.testing.expectEqual(
        SkillSourceScope.workspace,
        parsed.value.issues[0].source_scope,
    );
    try std.testing.expectEqual(
        SkillCatalogIssueCode.invalid_invocation_name,
        parsed.value.issues[1].code,
    );
    try std.testing.expect(parsed.value.issues[1].skill_policy_key == null);
    try std.testing.expectEqual(
        SkillSourceScope.user,
        parsed.value.issues[1].source_scope,
    );
    try std.testing.expectEqual(
        SkillCatalogIssueCode.invalid_resource,
        parsed.value.issues[2].code,
    );
    try std.testing.expectEqual(
        SkillCatalogResourceReason.file_too_large,
        parsed.value.issues[2].reason.?,
    );
}

test "Skill catalog decoder enforces issue code and resource reason pairing" {
    const a = std.testing.allocator;
    const hash = "0" ** 64;
    const cases = [_][]const u8{
        "{\"kind\":\"invalid\",\"code\":\"invalid_resource\",\"reason\":null,\"skill_policy_key\":\"review\",\"provider_id\":\"agents.directory\",\"source_scope\":\"workspace\",\"source_instance_id\":\"workspace.default\"}",
        "{\"kind\":\"invalid\",\"code\":\"invalid_definition\",\"reason\":\"file_too_large\",\"skill_policy_key\":\"review\",\"provider_id\":\"agents.directory\",\"source_scope\":\"workspace\",\"source_instance_id\":\"workspace.default\"}",
    };
    for (cases) |issue| {
        const encoded = try std.fmt.allocPrint(
            a,
            "{{\"schema\":\"metask.skill-catalog/v1\",\"catalog_scope_id\":\"{s}\",\"catalog_revision\":\"{s}\",\"health\":\"degraded\",\"skills\":[],\"issues\":[{s}]}}",
            .{ hash, hash, issue },
        );
        defer a.free(encoded);
        try std.testing.expectError(error.InvalidPayload, decodeSkillCatalog(a, encoded));
    }
}

fn expectSkillCatalogDecodeError(
    expected: SkillCatalogDecodeError,
    allocator: std.mem.Allocator,
    encoded: []const u8,
) !void {
    var parsed = decodeSkillCatalog(allocator, encoded) catch |err| {
        try std.testing.expectEqual(expected, err);
        return;
    };
    defer parsed.deinit();
    return error.TestExpectedError;
}

test "Skill arguments encoder emits the exact bounded wire shape" {
    const a = std.testing.allocator;
    const values = [_][]const u8{
        "C:\\work\\main.zig",
        "quoted \"target\"\nnext",
    };
    const encoded = try encodeSkillArguments(a, &values);
    defer a.free(encoded);
    try std.testing.expectEqualStrings(
        "{\"values\":[\"C:\\\\work\\\\main.zig\",\"quoted \\\"target\\\"\\nnext\"]}",
        encoded,
    );

    var too_many: [MAX_SKILL_ARGUMENT_VALUES_V1 + 1][]const u8 = undefined;
    for (&too_many) |*value| value.* = "x";
    try std.testing.expectError(
        error.InvalidArguments,
        encodeSkillArguments(a, &too_many),
    );
    const invalid_utf8 = [_]u8{0xff};
    const invalid_values = [_][]const u8{&invalid_utf8};
    try std.testing.expectError(
        error.InvalidArguments,
        encodeSkillArguments(a, &invalid_values),
    );

    const oversized_invalid = try a.alloc(
        u8,
        MAX_SKILL_ARGUMENT_JSON_BYTES_V1 + 1,
    );
    defer a.free(oversized_invalid);
    @memset(oversized_invalid, 0xff);
    try std.testing.expectError(
        error.ResourceLimit,
        encodeSkillArguments(a, &.{oversized_invalid}),
    );

    const escaped = try a.alloc(u8, 200_000);
    defer a.free(escaped);
    @memset(escaped, 0);
    try std.testing.expectError(
        error.ResourceLimit,
        encodeSkillArguments(a, &.{escaped}),
    );
}

test "decoder and encoder normalize allocation failure" {
    var decode_failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, decodeCoreEvent(decode_failing.allocator(), "{\"text_chunk\":\"x\"}"));
    var encode_failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    const values = [_][]const u8{"Yes"};
    const answers = [_]Answer{.{ .values = &values }};
    const request = UiRequest{ .ask_question = &.{.{ .question = "Continue?", .header = "Choice", .multi = false, .options = &.{.{ .label = "Yes", .description = "Proceed" }} }} };
    try std.testing.expectError(error.OutOfMemory, encodeUiResponse(encode_failing.allocator(), request, .{ .answers = &answers }));

    var catalog_failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    try std.testing.expectError(
        error.OutOfMemory,
        decodeSkillCatalog(
            catalog_failing.allocator(),
            "{\"schema\":\"metask.skill-catalog/v1\"}",
        ),
    );
    var arguments_failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    try std.testing.expectError(
        error.OutOfMemory,
        encodeSkillArguments(arguments_failing.allocator(), &.{"x"}),
    );
}

test "#1551 a set_route request writes the web_search backend and leaves out what it does not name" {
    const a = std.testing.allocator;
    const encoded = try encodeSetRouteRequest(a, .{
        .provider_kind_code = 2,
        .protocol_kind_code = 1,
        .api_key = "route-key",
        .model = "route-model",
        .web_search = .{ .base_url = "https://search.example.com/v1/messages", .api_key = "search-key" },
    });
    defer a.free(encoded);
    try std.testing.expectEqualStrings(
        "{\"provider_kind_code\":2,\"protocol_kind_code\":1,\"api_key\":\"route-key\",\"model\":\"route-model\",\"web_search\":{\"base_url\":\"https://search.example.com/v1/messages\",\"api_key\":\"search-key\"}}",
        encoded,
    );
    const plain = try encodeSetRouteRequest(a, .{ .provider_kind_code = 1, .api_key = "k", .model = "m" });
    defer a.free(plain);
    try std.testing.expect(std.mem.indexOf(u8, plain, "web_search") == null);
}

test "Revision 40 decodes unexpected_html model_error, wait_notice, extended retry_notice and retry_attempt" {
    const a = std.testing.allocator;
    {
        var parsed = try decodeCoreEvent(
            a,
            "{\"model_error\":{\"run_id\":3,\"category\":\"unexpected_html\",\"code\":\"html_response\",\"type\":null,\"message\":\"Portal page\",\"http_status\":200,\"request_id\":null,\"retry\":\"not_retryable\",\"retry_after_ms\":null,\"attempts\":1,\"truncated\":false,\"synthetic_message\":true,\"elapsed_ms\":420}}",
        );
        defer parsed.deinit();
        switch (parsed.value) {
            .known => |ev| {
                try std.testing.expectEqual(ModelErrorCategory.unexpected_html, ev.model_error.category);
                try std.testing.expect(ev.model_error.synthetic_message);
                try std.testing.expectEqual(@as(u64, 420), ev.model_error.elapsed_ms);
            },
            .unknown => return error.TestUnexpectedResult,
        }
    }
    {
        var parsed = try decodeCoreEvent(
            a,
            "{\"wait_notice\":{\"seq\":7,\"active\":true,\"kind\":\"unreachable\",\"elapsed_ms\":2500,\"remaining_delay_ms\":1000,\"attempt\":2,\"max\":64,\"reason\":\"connection_failed\",\"leave_recovery_note\":false,\"outage_elapsed_ms\":2500}}",
        );
        defer parsed.deinit();
        switch (parsed.value) {
            .known => |ev| {
                try std.testing.expectEqual(@as(u64, 7), ev.wait_notice.seq);
                try std.testing.expect(ev.wait_notice.active);
                try std.testing.expectEqual(WaitNoticeKind.@"unreachable", ev.wait_notice.kind);
                try std.testing.expectEqual(@as(?RetryReason, .connection_failed), ev.wait_notice.reason);
                try std.testing.expectEqual(@as(u64, 2500), ev.wait_notice.outage_elapsed_ms);
            },
            .unknown => return error.TestUnexpectedResult,
        }
    }
    {
        var parsed = try decodeCoreEvent(
            a,
            "{\"retry_notice\":{\"attempt\":1,\"next_attempt\":2,\"max\":3,\"delay_ms\":1000,\"outage_elapsed_ms\":150,\"retracted_visible_output\":true,\"reason\":\"stream_interrupted\"}}",
        );
        defer parsed.deinit();
        switch (parsed.value) {
            .known => |ev| {
                try std.testing.expectEqual(@as(u32, 2), ev.retry_notice.next_attempt);
                try std.testing.expect(ev.retry_notice.retracted_visible_output);
                try std.testing.expectEqual(RetryReason.stream_interrupted, ev.retry_notice.reason);
                try std.testing.expectEqual(@as(u64, 150), ev.retry_notice.outage_elapsed_ms);
            },
            .unknown => return error.TestUnexpectedResult,
        }
    }
    {
        var parsed = try decodeCoreEvent(
            a,
            "{\"retry_attempt\":{\"attempt\":2,\"max\":3,\"outage_elapsed_ms\":1150,\"reason\":\"stream_interrupted\"}}",
        );
        defer parsed.deinit();
        switch (parsed.value) {
            .known => |ev| {
                try std.testing.expectEqual(@as(u32, 2), ev.retry_attempt.attempt);
                try std.testing.expectEqual(@as(u32, 3), ev.retry_attempt.max);
                try std.testing.expectEqual(@as(u64, 1150), ev.retry_attempt.outage_elapsed_ms);
                try std.testing.expectEqual(RetryReason.stream_interrupted, ev.retry_attempt.reason);
            },
            .unknown => return error.TestUnexpectedResult,
        }
    }
}
