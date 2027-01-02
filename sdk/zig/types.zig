//! Declarations for the source-free AgentCore binary ABI v1 (experimental).

/// ABI v1 is experimental; the 2026-07-17 freeze was retracted (see
/// doc/AGENTCORE_BINARY_ABI.md, Status). No stability promise: layouts and
/// semantics may change incompatibly between commits. Pin an exact bundle.
pub const ABI_VERSION_V1: u32 = 1;
pub const ABI_V1_EXTENSIONS: u32 = 0x00010001;
pub const ABI_REVISION: u32 = 40;

comptime {
    if (@sizeOf(usize) != 8)
        @compileError("AgentCore ABI v1 requires a 64-bit pointer ABI");
}

pub const Status = enum(u32) {
    ok = 0,
    invalid_argument = 1,
    out_of_memory = 2,
    busy = 3,
    stale_run = 4,
    too_late = 5,
    invalid_state = 6,
    core_error = 7,
    callback_failed = 8,
    internal_error = 9,
    resource_limit = 10,
    skill_catalog_invalid = 11,
    stale_catalog = 12,
    skill_not_found = 13,
    invalid_skill_arguments = 14,
    skill_policy_violation = 15,
    skill_unavailable = 16,
    stale_compact = 17,
    checkpoint_budget_required = 18,
    checkpoint_corrupt = 19,
    checkpoint_unsupported = 20,
    checkpoint_incompatible = 21,
    checkpoint_io = 22,
    logical_session_conflict = 23,
    mcp_not_refreshed = 24,
    invalid_mcp_selection = 25,
    skill_catalog_incomplete = 27,
    image_input_unsupported = 28,
    /// Revision 21: a Run with an image was refused because nothing - the
    /// Host's declarations, a provider catalog, or the built-in model-family
    /// table - says the model takes images. A declaration fixes it; another
    /// model is not required.
    image_input_capability_unknown = 29,
    /// Revision 23: the goal operation needs a goal, or an active one, that
    /// the Session does not have: no goal, a refused transition (pausing a
    /// goal that is not active, resuming one whose budget is used up,
    /// blocking a complete one), or a goal-continuation Run without an
    /// active goal. Nothing changed; the diagnostic names the reason.
    goal_conflict = 30,
    /// Revision 27 (#441): `rewind_to_user_message` found no message at the
    /// position. Nothing changed.
    message_position_out_of_range = 31,
    /// Revision 27: the message at the position is not one the user wrote (an
    /// assistant reply, a tool result, or runtime-written text). Nothing
    /// changed.
    not_user_message = 32,
    /// Revision 27: the message lies behind the compact boundary, where only a
    /// summary stands for the context before it. Nothing changed.
    message_position_compacted = 33,
    /// Revision 30: `config.json` moved past the request's
    /// `expected_revision`. Nothing was written.
    config_conflict = 34,
    checkpoint_superseded = 35,
    transcript_format_unsupported = 36,
    session_handoff_in_progress = 37,

    pub fn fromCode(code: u32) error{UnknownStatus}!Status {
        return switch (code) {
            @intFromEnum(Status.ok) => .ok,
            @intFromEnum(Status.invalid_argument) => .invalid_argument,
            @intFromEnum(Status.out_of_memory) => .out_of_memory,
            @intFromEnum(Status.busy) => .busy,
            @intFromEnum(Status.stale_run) => .stale_run,
            @intFromEnum(Status.too_late) => .too_late,
            @intFromEnum(Status.invalid_state) => .invalid_state,
            @intFromEnum(Status.core_error) => .core_error,
            @intFromEnum(Status.callback_failed) => .callback_failed,
            @intFromEnum(Status.internal_error) => .internal_error,
            @intFromEnum(Status.resource_limit) => .resource_limit,
            @intFromEnum(Status.skill_catalog_invalid) => .skill_catalog_invalid,
            @intFromEnum(Status.stale_catalog) => .stale_catalog,
            @intFromEnum(Status.skill_not_found) => .skill_not_found,
            @intFromEnum(Status.invalid_skill_arguments) => .invalid_skill_arguments,
            @intFromEnum(Status.skill_policy_violation) => .skill_policy_violation,
            @intFromEnum(Status.skill_unavailable) => .skill_unavailable,
            @intFromEnum(Status.stale_compact) => .stale_compact,
            @intFromEnum(Status.checkpoint_budget_required) => .checkpoint_budget_required,
            @intFromEnum(Status.checkpoint_corrupt) => .checkpoint_corrupt,
            @intFromEnum(Status.checkpoint_unsupported) => .checkpoint_unsupported,
            @intFromEnum(Status.checkpoint_incompatible) => .checkpoint_incompatible,
            @intFromEnum(Status.checkpoint_io) => .checkpoint_io,
            @intFromEnum(Status.logical_session_conflict) => .logical_session_conflict,
            @intFromEnum(Status.mcp_not_refreshed) => .mcp_not_refreshed,
            @intFromEnum(Status.invalid_mcp_selection) => .invalid_mcp_selection,
            @intFromEnum(Status.skill_catalog_incomplete) => .skill_catalog_incomplete,
            @intFromEnum(Status.image_input_unsupported) => .image_input_unsupported,
            @intFromEnum(Status.image_input_capability_unknown) => .image_input_capability_unknown,
            @intFromEnum(Status.goal_conflict) => .goal_conflict,
            @intFromEnum(Status.message_position_out_of_range) => .message_position_out_of_range,
            @intFromEnum(Status.not_user_message) => .not_user_message,
            @intFromEnum(Status.message_position_compacted) => .message_position_compacted,
            @intFromEnum(Status.config_conflict) => .config_conflict,
            @intFromEnum(Status.checkpoint_superseded) => .checkpoint_superseded,
            @intFromEnum(Status.transcript_format_unsupported) => .transcript_format_unsupported,
            @intFromEnum(Status.session_handoff_in_progress) => .session_handoff_in_progress,
            else => error.UnknownStatus,
        };
    }
};

pub const STATUS_OK: u32 = @intFromEnum(Status.ok);
pub const STATUS_INVALID_ARGUMENT: u32 = @intFromEnum(Status.invalid_argument);
pub const STATUS_OUT_OF_MEMORY: u32 = @intFromEnum(Status.out_of_memory);
pub const STATUS_BUSY: u32 = @intFromEnum(Status.busy);
pub const STATUS_STALE_RUN: u32 = @intFromEnum(Status.stale_run);
pub const STATUS_TOO_LATE: u32 = @intFromEnum(Status.too_late);
pub const STATUS_INVALID_STATE: u32 = @intFromEnum(Status.invalid_state);
pub const STATUS_CORE_ERROR: u32 = @intFromEnum(Status.core_error);
pub const STATUS_CALLBACK_FAILED: u32 = @intFromEnum(Status.callback_failed);
pub const STATUS_INTERNAL_ERROR: u32 = @intFromEnum(Status.internal_error);
pub const STATUS_RESOURCE_LIMIT: u32 = @intFromEnum(Status.resource_limit);
pub const STATUS_SKILL_CATALOG_INVALID: u32 = @intFromEnum(Status.skill_catalog_invalid);
pub const STATUS_STALE_CATALOG: u32 = @intFromEnum(Status.stale_catalog);
pub const STATUS_SKILL_NOT_FOUND: u32 = @intFromEnum(Status.skill_not_found);
pub const STATUS_INVALID_SKILL_ARGUMENTS: u32 = @intFromEnum(Status.invalid_skill_arguments);
pub const STATUS_SKILL_POLICY_VIOLATION: u32 = @intFromEnum(Status.skill_policy_violation);
pub const STATUS_SKILL_UNAVAILABLE: u32 = @intFromEnum(Status.skill_unavailable);
pub const STATUS_STALE_COMPACT: u32 = @intFromEnum(Status.stale_compact);
pub const STATUS_CHECKPOINT_BUDGET_REQUIRED: u32 = @intFromEnum(Status.checkpoint_budget_required);
pub const STATUS_CHECKPOINT_CORRUPT: u32 = @intFromEnum(Status.checkpoint_corrupt);
pub const STATUS_CHECKPOINT_UNSUPPORTED: u32 = @intFromEnum(Status.checkpoint_unsupported);
pub const STATUS_CHECKPOINT_INCOMPATIBLE: u32 = @intFromEnum(Status.checkpoint_incompatible);
pub const STATUS_CHECKPOINT_IO: u32 = @intFromEnum(Status.checkpoint_io);
pub const STATUS_LOGICAL_SESSION_CONFLICT: u32 = @intFromEnum(Status.logical_session_conflict);
pub const STATUS_MCP_NOT_REFRESHED: u32 = @intFromEnum(Status.mcp_not_refreshed);
pub const STATUS_INVALID_MCP_SELECTION: u32 = @intFromEnum(Status.invalid_mcp_selection);
pub const STATUS_SKILL_CATALOG_INCOMPLETE: u32 = @intFromEnum(Status.skill_catalog_incomplete);
pub const STATUS_IMAGE_INPUT_UNSUPPORTED: u32 = @intFromEnum(Status.image_input_unsupported);
pub const STATUS_IMAGE_INPUT_CAPABILITY_UNKNOWN: u32 = @intFromEnum(Status.image_input_capability_unknown);
pub const STATUS_GOAL_CONFLICT: u32 = @intFromEnum(Status.goal_conflict);
pub const STATUS_MESSAGE_POSITION_OUT_OF_RANGE: u32 = @intFromEnum(Status.message_position_out_of_range);
pub const STATUS_NOT_USER_MESSAGE: u32 = @intFromEnum(Status.not_user_message);
pub const STATUS_MESSAGE_POSITION_COMPACTED: u32 = @intFromEnum(Status.message_position_compacted);
pub const STATUS_CONFIG_CONFLICT: u32 = @intFromEnum(Status.config_conflict);
pub const STATUS_CHECKPOINT_SUPERSEDED: u32 = @intFromEnum(Status.checkpoint_superseded);
pub const STATUS_TRANSCRIPT_FORMAT_UNSUPPORTED: u32 = @intFromEnum(Status.transcript_format_unsupported);
pub const STATUS_SESSION_HANDOFF_IN_PROGRESS: u32 = @intFromEnum(Status.session_handoff_in_progress);

pub const ProviderKind = enum(u32) {
    anthropic = 1,
    openai = 2,
    gemini = 3,
    bedrock = 4,

    pub fn fromCode(code: u32) error{UnknownProviderKind}!ProviderKind {
        return switch (code) {
            @intFromEnum(ProviderKind.anthropic) => .anthropic,
            @intFromEnum(ProviderKind.openai) => .openai,
            @intFromEnum(ProviderKind.gemini) => .gemini,
            @intFromEnum(ProviderKind.bedrock) => .bedrock,
            else => error.UnknownProviderKind,
        };
    }
};

pub const PROVIDER_ANTHROPIC: u32 = @intFromEnum(ProviderKind.anthropic);
pub const PROVIDER_OPENAI: u32 = @intFromEnum(ProviderKind.openai);
pub const PROVIDER_GEMINI: u32 = @intFromEnum(ProviderKind.gemini);
pub const PROVIDER_BEDROCK: u32 = @intFromEnum(ProviderKind.bedrock);
/// Use the selected provider's existing default wire protocol.
pub const PROTOCOL_DEFAULT: u32 = 0;
/// OpenAI `POST /v1/responses`. Other providers reject this code.
pub const OPENAI_PROTOCOL_RESPONSES: u32 = 1;

pub const PERMISSION_DEFAULT: u32 = 1;
pub const PERMISSION_ACCEPT_EDITS: u32 = 2;
pub const PERMISSION_AUTO: u32 = 3;
pub const PERMISSION_DONT_ASK: u32 = 4;
pub const PERMISSION_FULL_ACCESS: u32 = 5;

pub const PermissionMode = enum(u32) {
    default = PERMISSION_DEFAULT,
    accept_edits = PERMISSION_ACCEPT_EDITS,
    auto = PERMISSION_AUTO,
    dont_ask = PERMISSION_DONT_ASK,
    full_access = PERMISSION_FULL_ACCESS,

    const std = @import("std");
    const Spelling = struct { name: []const u8, mode: PermissionMode };
    const spellings = [_]Spelling{
        .{ .name = "default", .mode = .default },
        .{ .name = "acceptEdits", .mode = .accept_edits },
        .{ .name = "auto", .mode = .auto },
        .{ .name = "dontAsk", .mode = .dont_ask },
        .{ .name = "bypassPermissions", .mode = .full_access },
        .{ .name = "accept_edits", .mode = .accept_edits },
        .{ .name = "dont_ask", .mode = .dont_ask },
        .{ .name = "bypass_permissions", .mode = .full_access },
        .{ .name = "prompt", .mode = .default },
        .{ .name = "bypass", .mode = .full_access },
        .{ .name = "full_access", .mode = .full_access },
    };

    pub fn parseName(name: []const u8) ?PermissionMode {
        var buf: [32]u8 = undefined;
        if (name.len > buf.len) return null;
        for (name, 0..) |ch, i| buf[i] = if (ch == '-') '_' else ch;
        const normalized = buf[0..name.len];
        for (spellings) |spelling| {
            if (std.mem.eql(u8, spelling.name, name) or std.mem.eql(u8, spelling.name, normalized)) return spelling.mode;
        }
        return null;
    }

    pub fn canonicalName(mode: PermissionMode) []const u8 {
        return switch (mode) {
            .default => "default",
            .accept_edits => "acceptEdits",
            .auto => "auto",
            .dont_ask => "dontAsk",
            .full_access => "bypassPermissions",
        };
    }

    pub fn fromCode(code: u32) ?PermissionMode {
        return std.enums.fromInt(PermissionMode, code);
    }
};

pub const LOG_LEVEL_FROM_ENVIRONMENT: u32 = 0;
pub const LOG_LEVEL_DEBUG: u32 = 1;
pub const LOG_LEVEL_INFO: u32 = 2;
pub const LOG_LEVEL_WARN: u32 = 3;
pub const LOG_LEVEL_ERROR: u32 = 4;
pub const LOG_STDERR_ALLOWED: u32 = 0;
pub const LOG_STDERR_SUPPRESSED: u32 = 1;
pub const INSTALL_LAYOUT_DEVELOPMENT: u32 = 0;
pub const INSTALL_LAYOUT_RELEASE: u32 = 1;
pub const SIGNAL_POLICY_DEFAULT: u32 = 0;
pub const SIGNAL_POLICY_SIGPIPE_IGNORED: u32 = 1;
pub const RUN_CONTROL_RECORD_ABANDONED: u32 = 1 << 0;
pub const RUN_CONTROL_ENFORCE_PROJECT_RULES: u32 = 1 << 1;
pub const RUN_CONTROL_ALL: u32 = RUN_CONTROL_RECORD_ABANDONED | RUN_CONTROL_ENFORCE_PROJECT_RULES;
pub const TELEMETRY_OFF: u32 = 0;
pub const TELEMETRY_ON: u32 = 1;

pub const PREVIEW_EXECUTE_CODE: u64 = 1 << 0;
pub const PREVIEW_TEAMWORK: u64 = 1 << 1;
pub const PREVIEW_COMMENT_GUARD: u64 = 1 << 2;
pub const PREVIEW_BACKGROUND_WATCHDOG: u64 = 1 << 3;
pub const PREVIEW_MONITOR_EVENTS: u64 = 1 << 4;
pub const PREVIEW_TASK_EVIDENCE: u64 = 1 << 5;
pub const PREVIEW_TASK_VERIFICATION: u64 = 1 << 6;
pub const PREVIEW_ALL: u64 = PREVIEW_EXECUTE_CODE | PREVIEW_TEAMWORK | PREVIEW_COMMENT_GUARD |
    PREVIEW_BACKGROUND_WATCHDOG | PREVIEW_MONITOR_EVENTS | PREVIEW_TASK_EVIDENCE |
    PREVIEW_TASK_VERIFICATION;

pub const SHELL_DISABLED: u32 = 1;
/// Eager platform probe: macOS Seatbelt / Linux bubblewrap + seccomp.
/// An unavailable executor refuses Session creation; the ABI layout is unchanged.
pub const SHELL_SANDBOXED: u32 = 2;
pub const SHELL_UNRESTRICTED: u32 = 3;
/// Session-stable execution evidence profile. Journal records are outside
/// Conversation/request projection and do not grant automatic replay.
pub const RUN_JOURNAL_EPHEMERAL: u32 = 0;
pub const RUN_JOURNAL_DURABLE_WORKSPACE: u32 = 1;

pub const ABORT_USER_REQUEST: u32 = 1;
pub const ABORT_TIMEOUT: u32 = 2;

pub const StopReason = enum(u32) {
    end_turn = 1,
    max_turns = 2,
    aborted = 3,
    tool_error = 4,
    api_error = 5,
    tool_loop = 6,
    checkpoint_budget_exhausted = 7,
    checkpoint_resource_limit = 8,
    budget = 9,
    backgrounded = 10,

    pub fn fromCode(code: u32) error{UnknownStopReason}!StopReason {
        return switch (code) {
            @intFromEnum(StopReason.end_turn) => .end_turn,
            @intFromEnum(StopReason.max_turns) => .max_turns,
            @intFromEnum(StopReason.aborted) => .aborted,
            @intFromEnum(StopReason.tool_error) => .tool_error,
            @intFromEnum(StopReason.api_error) => .api_error,
            @intFromEnum(StopReason.tool_loop) => .tool_loop,
            @intFromEnum(StopReason.checkpoint_budget_exhausted) => .checkpoint_budget_exhausted,
            @intFromEnum(StopReason.checkpoint_resource_limit) => .checkpoint_resource_limit,
            @intFromEnum(StopReason.budget) => .budget,
            @intFromEnum(StopReason.backgrounded) => .backgrounded,
            else => error.UnknownStopReason,
        };
    }
};

pub const STOP_END_TURN: u32 = @intFromEnum(StopReason.end_turn);
pub const STOP_MAX_TURNS: u32 = @intFromEnum(StopReason.max_turns);
pub const STOP_ABORTED: u32 = @intFromEnum(StopReason.aborted);
pub const STOP_TOOL_ERROR: u32 = @intFromEnum(StopReason.tool_error);
pub const STOP_API_ERROR: u32 = @intFromEnum(StopReason.api_error);
pub const STOP_TOOL_LOOP: u32 = @intFromEnum(StopReason.tool_loop);
pub const STOP_CHECKPOINT_BUDGET_EXHAUSTED: u32 = @intFromEnum(StopReason.checkpoint_budget_exhausted);
pub const STOP_CHECKPOINT_RESOURCE_LIMIT: u32 = @intFromEnum(StopReason.checkpoint_resource_limit);
pub const STOP_BUDGET: u32 = @intFromEnum(StopReason.budget);
pub const STOP_BACKGROUNDED: u32 = @intFromEnum(StopReason.backgrounded);

/// V1 resource limits guard allocation-amplifying Host inputs. They are part
/// of the public contract, not a claim that the same-process Host is untrusted.
pub const MAX_TOOL_COUNT_V1: u64 = 1024;
pub const MAX_TOOL_SCHEMA_BYTES_V1: u64 = 1024 * 1024;
pub const MAX_TOOL_SCHEMA_DEPTH_V1: u32 = 32;
pub const MAX_TOOL_SCHEMA_PROPERTIES_V1: u64 = 1024;
pub const MAX_UI_RESPONSE_BYTES_V1: u64 = 1024 * 1024;
pub const MAX_HOST_TOOL_RESULT_BYTES_V1: u64 = 16 * 1024 * 1024;
pub const MAX_HOST_STREAM_ARTIFACT_BYTES_V1: u64 = 128 * 1024 * 1024;
pub const MAX_MCP_TOOL_RESPONSE_BYTES_V1: u64 = 129 * 1024 * 1024;
pub const MAX_TOOL_ERROR_PAYLOAD_BYTES_V1: u64 = 1024 * 1024;
pub const MAX_SESSION_ID_BYTES_V1: u64 = 64;
pub const MAX_JOB_ID_BYTES_V1: u64 = 32;
pub const MAX_METADATA_STRING_BYTES_V1: u64 = 1024 * 1024;
pub const MAX_RUNTIME_METADATA_BYTES_V1: u64 = 16 * 1024 * 1024;
pub const MAX_SESSION_METADATA_BYTES_V1: u64 = 4 * 1024 * 1024;
pub const MAX_PROMPT_BYTES_V1: u64 = 16 * 1024 * 1024;
pub const MAX_RUN_INPUT_PARTS_V1: u64 = 64;
/// Revision 20: Host inputs one Run may accept through `submit_input`,
/// adopted or not, and the text bytes of all of them together.
pub const MAX_SUBMITTED_INPUTS_V1: u64 = 64;
pub const MAX_SUBMITTED_INPUT_BYTES_V1: u64 = 16 * 1024 * 1024;
/// Revision 25: the longest credential `session.update_credential` accepts.
pub const MAX_CREDENTIAL_BYTES_V1: u64 = 16 * 1024;
pub const MAX_AUTH_REQUEST_BYTES_V1: u64 = 4 * 1024;
pub const MAX_JSON_REQUEST_BYTES_V1: u64 = 64 * 1024;
pub const MCP_TOOL_PREFIX = "mcp__";
pub const MCP_TOOL_SEPARATOR = "__";
pub const MAX_ASK_QUESTIONS_V1: u64 = 9;
pub const ASK_CHAT_SENTINEL = "\x00__cc_chat_about_this__";
/// Base64 payload cap for one image part. This is exactly the standard base64
/// encoding of the Read tool's 3.75 MB raw-image limit, so an image that the
/// built-in Read tool can attach is also submittable through the ABI.
pub const MAX_RUN_INPUT_IMAGE_DATA_BYTES_V1: u64 = 5_000_000;
/// Revision 21: Host model-capability declarations per Session host config,
/// and the bytes of one declared model name.
pub const MAX_MODEL_CAPABILITIES_V1: u64 = 256;
pub const MAX_MODEL_CAPABILITY_MODEL_BYTES_V1: u64 = 256;
pub const MAX_MODEL_PRICES_V1: u64 = 256;
pub const MAX_MODEL_PRICE_MODEL_BYTES_V1: u64 = 256;
pub const MAX_LOG_MODULES_BYTES_V1: u64 = 4096;
pub const MAX_WRITER_PRODUCT_BYTES_V1: u64 = 128;
pub const MAX_SKILL_CATALOG_SKILLS_V1: u64 = 1024;
pub const MAX_SKILL_CATALOG_DESCRIPTOR_BYTES_V1: u64 = 4 * 1024 * 1024;
pub const MAX_SKILL_FILE_CONTENT_BYTES_V1: u64 = 16 * 1024 * 1024;
pub const MAX_SKILL_CONTENT_BYTES_V1: u64 = 32 * 1024 * 1024;
pub const MAX_SKILL_FILES_V1: u64 = 1024;
pub const MAX_SKILL_ENTRIES_V1: u64 = 4096;
pub const MAX_SKILL_DIRECTORY_DEPTH_V1: u64 = 64;
pub const MAX_SKILL_RELATIVE_PATH_BYTES_V1: u64 = 4096;
pub const MAX_SKILL_CATALOG_CONTENT_BYTES_V1: u64 = 64 * 1024 * 1024;
pub const MAX_SKILL_CATALOG_FILES_V1: u64 = 16384;
pub const MAX_SKILL_CATALOG_TRAVERSAL_ENTRIES_V1: u64 = 65536;
pub const MAX_SKILL_RUNTIME_RETAINED_SNAPSHOT_BYTES_V1: u64 = 256 * 1024 * 1024;
pub const MAX_SKILL_ARGUMENT_VALUES_V1: u64 = 64;
pub const MAX_SKILL_ARGUMENT_JSON_BYTES_V1: u64 = 1024 * 1024;
pub const MAX_PERMISSION_RULES_V1: u64 = 1024;
pub const MAX_PERMISSION_RULE_BYTES_V1: u64 = 64 * 1024;
pub const MAX_PERMISSION_RULE_TOTAL_BYTES_V1: u64 = 1024 * 1024;
pub const MAX_PERMISSION_ARGUMENT_JSON_BYTES_V1: u64 = 1024 * 1024;
pub const MAX_MCP_SERVERS_V1: u64 = 64;
pub const MAX_MCP_NAMESPACE_BYTES_V1: u64 = 24;
pub const MAX_MCP_CATALOG_ISSUES_V1: u64 = 4096;
pub const MAX_MCP_FRAME_BYTES_V1: u64 = 8 * 1024 * 1024;
pub const MAX_MCP_TOOLS_V1: u64 = 1024;
pub const MAX_MCP_TOOL_NAME_BYTES_V1: u64 = 256;
pub const MAX_MCP_TEXT_BYTES_V1: u64 = 64 * 1024;
pub const MAX_MCP_SCHEMA_BYTES_V1: u64 = 1024 * 1024;
pub const MAX_MCP_CURSOR_BYTES_V1: u64 = 16 * 1024;
pub const MAX_MCP_PROTOCOL_VERSIONS_V1: u64 = 16;
pub const MAX_CHECKPOINT_BYTES_V1: u64 = 1024 * 1024 * 1024;
pub const MAX_CHECKPOINT_CHUNK_BYTES_V1: u32 = 1024 * 1024;
pub const MAX_DESCRIPTION_JSON_BYTES_V1: u64 = 16 * 1024 * 1024;
pub const MAX_SKILL_SOURCES_V1: u64 = 64;
pub const MAX_SKILL_SOURCE_ID_BYTES_V1: u64 = 128;
pub const MAX_PROCESS_PLUGIN_SOURCES_V1: u64 = 64;
pub const MAX_TURNS_V1: u32 = 1000;
/// Revision 28 (#452): the most `RunOptionsV1.stream_retry_budget` allows.
pub const MAX_STREAM_RETRY_BUDGET_V1: u32 = 8;
/// Prompt profile limits (#184): entries, one section's text, and every
/// entry's text together. Ids are `metacodes:<name>` or `host:<name>` with a
/// name of at most 64 bytes.
pub const MAX_PROMPT_PROFILE_SECTIONS_V1: u64 = 64;
pub const MAX_PROMPT_SECTION_TEXT_BYTES_V1: u64 = 64 * 1024;
pub const MAX_PROMPT_PROFILE_TEXT_BYTES_V1: u64 = 256 * 1024;
/// Per-Run context block limits: blocks, one label, one text, and every
/// label and text together.
pub const MAX_CONTEXT_BLOCKS_V1: u64 = 32;
pub const MAX_CONTEXT_BLOCK_LABEL_BYTES_V1: u64 = 64;
pub const MAX_CONTEXT_BLOCK_TEXT_BYTES_V1: u64 = 64 * 1024;
pub const MAX_CONTEXT_BLOCKS_TOTAL_BYTES_V1: u64 = 256 * 1024;

pub const PROMPT_OP_ADD: u32 = 1;
pub const PROMPT_OP_REPLACE: u32 = 2;
pub const PROMPT_OP_REMOVE: u32 = 3;

pub const PLUGIN_LAYER_BUILTIN: u32 = 1;
pub const PLUGIN_LAYER_PERSONAL: u32 = 2;
pub const PLUGIN_LAYER_PROJECT: u32 = 3;
pub const PLUGIN_LAYER_SESSION: u32 = 4;
pub const PLUGIN_LAYER_MANAGED: u32 = 5;

pub const RUN_INPUT_TEXT: u32 = 1;
pub const RUN_INPUT_SKILL: u32 = 2;
pub const RUN_INPUT_MULTIMODAL: u32 = 3;
/// Revision 23: continue toward the Session's active goal. Every input field
/// is empty; the runtime writes the Run's input from the goal.
pub const RUN_INPUT_GOAL_CONTINUATION: u32 = 4;
pub const RUN_INPUT_CONTINUE_HISTORY: u32 = 5;

pub const RUN_INPUT_PART_TEXT: u32 = 1;
pub const RUN_INPUT_PART_IMAGE: u32 = 2;
/// Revision 21 `ModelCapabilityV1.image_input_code` values. From Revision 32
/// zero makes no statement about image input; the entry must then carry a
/// profile with a nonzero limit.
pub const CAPABILITY_SUPPORTED: u32 = 1;
pub const CAPABILITY_UNSUPPORTED: u32 = 2;
/// Revision 22 `RunOptionsV1.time_context_code`: how the runtime tells the
/// model today's date and time zone for a Run (a `currentDate` context block).
/// SYSTEM (zero, the default) uses the process's time zone; UTC_OFFSET uses
/// `utc_offset_minutes`; OFF adds nothing. A Host block labeled `currentDate`
/// is the Run's time context and suppresses the runtime's under SYSTEM.
pub const TIME_CONTEXT_SYSTEM: u32 = 0;
pub const TIME_CONTEXT_UTC_OFFSET: u32 = 1;
pub const TIME_CONTEXT_OFF: u32 = 2;
/// Revision 22: `utc_offset_minutes` bounds (UTC-14:00 .. UTC+14:00).
pub const MIN_UTC_OFFSET_MINUTES_V1: i32 = -14 * 60;
pub const MAX_UTC_OFFSET_MINUTES_V1: i32 = 14 * 60;
/// Revision 23 `GoalUpdateV1.fields` bits: which of its fields apply.
pub const GOAL_FIELD_OBJECTIVE: u32 = 1 << 0;
pub const GOAL_FIELD_TOKEN_BUDGET: u32 = 1 << 1;
pub const GOAL_FIELD_ACTION: u32 = 1 << 2;
/// Revision 23 `GoalUpdateV1.action_code` values. PAUSE needs an active (or
/// paused) goal; ACTIVATE resumes any other status unless the budget is used
/// up; BLOCK refuses a complete goal.
pub const GOAL_ACTION_PAUSE: u32 = 1;
pub const GOAL_ACTION_ACTIVATE: u32 = 2;
pub const GOAL_ACTION_COMPLETE: u32 = 3;
pub const GOAL_ACTION_BLOCK: u32 = 4;
/// Revision 23: an objective is trimmed, then 1..4000 code points of UTF-8;
/// views longer than MAX_GOAL_OBJECTIVE_BYTES_V1 are refused undecoded.
pub const MAX_GOAL_OBJECTIVE_CODEPOINTS_V1: u64 = 4000;
pub const MAX_GOAL_OBJECTIVE_BYTES_V1: u64 = 16_384;
/// Revision 24 `TeamConfigV1.role_code` values (issue #277). A lead creates
/// the team and delegates with `SpawnTeammate` (a host spawn request); a
/// member joins the roster on create and talks through `SendMessage`.
pub const TEAM_ROLE_LEAD: u32 = 1;
pub const TEAM_ROLE_MEMBER: u32 = 2;
/// Revision 24: a team name / member name is non-empty and at most this many
/// bytes; a session id / lease is the canonical 24 lowercase-hex characters.
pub const MAX_TEAM_NAME_BYTES_V1: u64 = 64;
pub const MAX_TEAM_MEMBER_BYTES_V1: u64 = 64;

pub const SKILL_SOURCE_USER: u32 = 1;
pub const SKILL_SOURCE_WORKSPACE: u32 = 2;

pub const COMPACT_COMPACTED: u32 = 1;
pub const COMPACT_NO_CHANGE: u32 = 2;
pub const COMPACT_DEGRADED: u32 = 3;
pub const COMPACT_ABORTED: u32 = 4;

pub const RUN_CHECKPOINT_NONE: u32 = 0;
pub const RUN_CHECKPOINT_BUDGET_REQUIRED: u32 = 1;
pub const RUN_CHECKPOINT_BUDGET_EXHAUSTED: u32 = 2;
pub const RUN_CHECKPOINT_RESOURCE_LIMIT: u32 = 3;
pub const RUN_RESULT_COMPACTION_RECOMMENDED: u32 = 1 << 0;

pub const TRANSCRIPT_OUTCOME_NONE: u32 = 0;
pub const TRANSCRIPT_OUTCOME_WRITTEN: u32 = 1;
pub const TRANSCRIPT_OUTCOME_FAILED: u32 = 2;

pub const TRANSCRIPT_ERROR_NONE: u32 = 0;
pub const TRANSCRIPT_ERROR_PERMISSION_DENIED: u32 = 1;
pub const TRANSCRIPT_ERROR_NO_SPACE: u32 = 2;
pub const TRANSCRIPT_ERROR_PATH_NOT_FOUND: u32 = 3;
pub const TRANSCRIPT_ERROR_PATH_TOO_LONG: u32 = 4;
pub const TRANSCRIPT_ERROR_LOCK_BUSY: u32 = 5;
pub const TRANSCRIPT_ERROR_OUT_OF_MEMORY: u32 = 6;
pub const TRANSCRIPT_ERROR_IO: u32 = 7;
pub const TRANSCRIPT_ERROR_UNSUPPORTED_FORMAT: u32 = 8;

pub const MCP_TRANSPORT_STDIO: u32 = 1;
pub const MCP_TRANSPORT_STREAMABLE_HTTP: u32 = 2;
pub const MCP_NEGOTIATION_AUTO: u32 = 1;
pub const MCP_NEGOTIATION_MODERN_ONLY: u32 = 2;
pub const MCP_NEGOTIATION_LEGACY_ONLY: u32 = 3;
pub const MCP_NEGOTIATION_LEGACY_2025_06_ONLY: u32 = 4;
pub const MCP_ERA_2026_07_28: u32 = 1;
pub const MCP_ERA_2025_11_25: u32 = 2;
pub const MCP_ERA_2025_06_18: u32 = 3;
pub const MCP_APPLY_APPLIED: u32 = 1;
pub const MCP_APPLY_SUPERSEDED: u32 = 2;
pub const MCP_APPLY_REJECTED: u32 = 3;
pub const MCP_CONNECTION_DISPOSABLE_PROBE: u32 = 1;
pub const MCP_CONNECTION_ACTUAL: u32 = 2;
pub const MCP_OPEN_OK: u32 = 0;
pub const MCP_OPEN_TIMEOUT: u32 = 1;
pub const MCP_OPEN_NETWORK_ERROR: u32 = 2;
pub const MCP_OPEN_AUTH_ERROR: u32 = 3;
pub const MCP_OPEN_SERVER_ERROR: u32 = 4;
pub const MCP_OPEN_CHILD_EXIT: u32 = 5;
pub const MCP_OPEN_FATAL: u32 = 6;
pub const MCP_EXCHANGE_RESPONSE: u32 = 0;
pub const MCP_EXCHANGE_TIMEOUT: u32 = 1;
pub const MCP_EXCHANGE_NETWORK_ERROR: u32 = 2;
pub const MCP_EXCHANGE_AUTH_ERROR: u32 = 3;
pub const MCP_EXCHANGE_SERVER_ERROR: u32 = 4;
pub const MCP_EXCHANGE_CHILD_EXIT: u32 = 5;
pub const MCP_EXCHANGE_CANCELLED: u32 = 6;
pub const MCP_EXCHANGE_INDETERMINATE: u32 = 7;
pub const MCP_EXCHANGE_FATAL: u32 = 8;
pub const MCP_NOTIFY_OK: u32 = 0;
pub const MCP_NOTIFY_FAILED: u32 = 1;

pub const CHECKPOINT_IO_OK: u32 = 0;
pub const CHECKPOINT_IO_FAILED: u32 = 1;
pub const CHECKPOINT_IO_FATAL: u32 = 2;

pub const CALLBACK_FLAG_DIAGNOSTIC_EVENTS: u64 = 1;
pub const CALLBACK_FLAG_EXTENDED_EVENTS: u64 = 2;
pub const CALLBACK_FLAG_BACKGROUND_HOST_TOOLS: u64 = 4;
pub const CALLBACK_FLAGS_ALL: u64 = CALLBACK_FLAG_DIAGNOSTIC_EVENTS | CALLBACK_FLAG_EXTENDED_EVENTS | CALLBACK_FLAG_BACKGROUND_HOST_TOOLS;

pub const EVENT_TAG_SESSION_TITLE_UPDATED: []const u8 = "session_title_updated";
pub const EVENT_TAG_WAIT_NOTICE: []const u8 = "wait_notice";
pub const EVENT_TAG_RETRY_ATTEMPT: []const u8 = "retry_attempt";

pub const AUTO_TITLE_DEFAULT: u32 = 0;
pub const AUTO_TITLE_ON: u32 = 1;
pub const AUTO_TITLE_OFF: u32 = 2;
pub const SYNC_GATE_OFF: u32 = 0;
pub const SYNC_GATE_ON: u32 = 1;

pub const EVENT_CONTINUE: u32 = 0;
pub const EVENT_FATAL: u32 = 1;
pub const UI_ANSWERED: u32 = 0;
pub const UI_UNAVAILABLE: u32 = 1;
pub const UI_FATAL: u32 = 2;
pub const UI_CANCELLED: u32 = 3;
pub const UI_UNRENDERABLE: u32 = 4;
pub const HOST_OK: u32 = 0;
pub const HOST_FAILED: u32 = 1;
pub const HOST_REJECTED: u32 = 2;
pub const HOST_FATAL: u32 = 3;
pub const HOST_STREAM_MEDIA_TEXT_UTF8: u32 = 1;
pub const HOST_STREAM_MEDIA_JSON: u32 = 2;
pub const HOST_STREAM_MEDIA_BINARY: u32 = 3;
pub const HOST_SINK_OK: u32 = 0;
pub const HOST_SINK_ABORTED: u32 = 1;
pub const HOST_SINK_TOO_LARGE: u32 = 2;
pub const HOST_SINK_FAILED: u32 = 3;
pub const HOST_SINK_CLOSED: u32 = 4;

/// Each published v1 revision is rigid: every struct_size is exact and every
/// reserved field is zero. A Host pins version, revision, and every table size
/// together; revisions may intentionally be breaking while v1 remains
/// experimental.
pub const RuntimeHandle = opaque {};
pub const SessionHandle = opaque {};
pub const SkillCatalogHandle = opaque {};
pub const LoginHandle = opaque {};
pub const McpLoginHandle = opaque {};

pub const BytesViewV1 = extern struct {
    ptr: ?[*]const u8,
    len: u64,
};

pub const OwnedBytesV1 = extern struct {
    ptr: ?[*]u8,
    len: u64,
};

/// Borrowed identity tuple for one admitted Run. A fresh stack-local value may
/// be used for each callback; consumers compare fields, never pointer identity.
pub const RunContextV1 = extern struct {
    struct_size: u32,
    reserved0: u32,
    session: ?*SessionHandle,
    run_id: u64,
    session_id: BytesViewV1,
    job_id: BytesViewV1,
};

/// Canonical empty has no release token. Every other Host callback descriptor
/// is passed to its paired release function exactly once, independent of the
/// callback status. Host owns `host_ctx` through successful Runtime destroy;
/// `run`, its `session_id`, and provider-produced `arguments_json` are borrowed
/// for the callback. HOST_OK carries result text; HOST_FAILED/HOST_REJECTED may
/// carry up to MAX_HOST_TOOL_RESULT_BYTES_V1 of raw error detail, which is
/// subject to MAX_TOOL_ERROR_PAYLOAD_BYTES_V1 after serialization. HOST_FATAL
/// and unknown codes are fatal.
pub const HostExecuteFnV1 = *const fn (
    host_ctx: ?*anyopaque,
    run: ?*const RunContextV1,
    arguments_json: BytesViewV1,
    out_result: ?*OwnedBytesV1,
) callconv(.c) u32;
pub const HostReleaseFnV1 = *const fn (
    host_ctx: ?*anyopaque,
    result: ?*OwnedBytesV1,
) callconv(.c) void;

pub const HostToolV1 = extern struct {
    struct_size: u32,
    reserved0: u32,
    ctx: ?*anyopaque,
    name: BytesViewV1,
    description: BytesViewV1,
    input_schema_json: BytesViewV1,
    execute: ?HostExecuteFnV1,
    release_result: ?HostReleaseFnV1,
    reserved: [2]u64,
};

/// Borrowed write-only sink for one synchronous Host stream callback. The
/// callback must not retain it. AgentCore alone commits or discards the CAS
/// object after the callback returns.
pub const HostResultWriteFnV1 = *const fn (
    sink_ctx: ?*anyopaque,
    bytes: BytesViewV1,
) callconv(.c) u32;

pub const HostResultSinkV1 = extern struct {
    struct_size: u32,
    reserved0: u32,
    ctx: ?*anyopaque,
    write: ?HostResultWriteFnV1,
    max_bytes: u64,
    reserved: [3]u64,
};

/// HOST_OK requires a valid media code and canonical-empty detail. FAILED and
/// REJECTED require media code zero and may return bounded UTF-8 detail through
/// the paired release callback. Partial sink bytes never become visible on a
/// non-OK outcome.
pub const HostStreamExecuteFnV1 = *const fn (
    host_ctx: ?*anyopaque,
    run: ?*const RunContextV1,
    arguments_json: BytesViewV1,
    sink: ?*const HostResultSinkV1,
    out_media_code: ?*u32,
    out_detail: ?*OwnedBytesV1,
) callconv(.c) u32;

pub const HostStreamToolV1 = extern struct {
    struct_size: u32,
    reserved0: u32,
    ctx: ?*anyopaque,
    name: BytesViewV1,
    description: BytesViewV1,
    input_schema_json: BytesViewV1,
    execute_stream: ?HostStreamExecuteFnV1,
    release_detail: ?HostReleaseFnV1,
    reserved: [2]u64,
};

/// MCP transport callbacks are Host-owned. AgentCore passes only borrowed
/// request bytes and copies every successful response before the callback
/// returns. A successful open produces one opaque connection context that is
/// permanently bound to its purpose and requested exact era; its close
/// callback is invoked exactly once. For Streamable HTTP, the Host must attach
/// that era as `MCP-Protocol-Version` after initialization and retain any
/// `MCP-Session-Id` in this connection context. Probe, actual, and reopened
/// exact-era connections must not share session identifiers or mutable
/// protocol state. Credentials and transport handles never enter AgentCore
/// checkpoints. The cancellation descriptor, its context, and callback are
/// borrowed only for the synchronous request/notify callback invocation. A
/// Host must not retain or poll them after that callback returns.
pub const McpIsCancelledFnV1 = *const fn (
    cancellation_ctx: ?*const anyopaque,
) callconv(.c) u32;

pub const McpCancellationV1 = extern struct {
    struct_size: u32,
    reserved0: u32,
    ctx: ?*const anyopaque,
    is_cancelled: ?McpIsCancelledFnV1,
    reserved: [2]u64,
};

pub const McpResponseV1 = extern struct {
    struct_size: u32,
    http_status: u32,
    body: OwnedBytesV1,
    reserved: [2]u64,
};

pub const McpOpenFnV1 = *const fn (
    connector_ctx: ?*anyopaque,
    purpose_code: u32,
    requested_era_code: u32,
    timeout_ms: u32,
    out_connection_ctx: ?*?*anyopaque,
) callconv(.c) u32;
pub const McpRequestFnV1 = *const fn (
    connector_ctx: ?*anyopaque,
    connection_ctx: ?*anyopaque,
    request_json: BytesViewV1,
    timeout_ms: u32,
    cancellation: ?*const McpCancellationV1,
    out_response: ?*McpResponseV1,
) callconv(.c) u32;
/// Streaming `tools/call` exchange. The sink is borrowed for the duration of
/// this callback and must receive the complete JSON-RPC response frame from
/// byte zero. Returning MCP_EXCHANGE_RESPONSE authorizes AgentCore to seal and
/// validate the capture; every other status rolls it back.
pub const McpRequestToolStreamFnV1 = *const fn (
    connector_ctx: ?*anyopaque,
    connection_ctx: ?*anyopaque,
    request_json: BytesViewV1,
    timeout_ms: u32,
    cancellation: ?*const McpCancellationV1,
    response_sink: ?*const HostResultSinkV1,
) callconv(.c) u32;
pub const McpNotifyFnV1 = *const fn (
    connector_ctx: ?*anyopaque,
    connection_ctx: ?*anyopaque,
    notification_json: BytesViewV1,
    timeout_ms: u32,
    cancellation: ?*const McpCancellationV1,
) callconv(.c) u32;
pub const McpCloseFnV1 = *const fn (
    connector_ctx: ?*anyopaque,
    connection_ctx: ?*anyopaque,
) callconv(.c) void;
/// `release_response` is called exactly once for every non-canonical-empty
/// response token, including an invalid `{ ptr != null, len == 0 }` token.
/// AgentCore passes the address of `McpResponseV1.body` itself.
pub const McpReleaseResponseFnV1 = *const fn (
    connector_ctx: ?*anyopaque,
    connection_ctx: ?*anyopaque,
    response_json: ?*OwnedBytesV1,
) callconv(.c) void;
/// AgentCore retains the opaque connector context before an operation returns
/// and releases it after every configured definition and live connection has
/// stopped using it. Both callbacks are mandatory and must be thread-safe.
pub const McpRetainConnectorFnV1 = *const fn (connector_ctx: ?*anyopaque) callconv(.c) void;
pub const McpReleaseConnectorFnV1 = *const fn (connector_ctx: ?*anyopaque) callconv(.c) void;

pub const McpConnectorV1 = extern struct {
    struct_size: u32,
    reserved0: u32,
    ctx: ?*anyopaque,
    open: ?McpOpenFnV1,
    request: ?McpRequestFnV1,
    request_tool_stream: ?McpRequestToolStreamFnV1,
    notify: ?McpNotifyFnV1,
    close: ?McpCloseFnV1,
    release_response: ?McpReleaseResponseFnV1,
    retain_connector: ?McpRetainConnectorFnV1,
    release_connector: ?McpReleaseConnectorFnV1,
    reserved: [1]u64,
};

pub const McpProtocolLimitsV1 = extern struct {
    struct_size: u32,
    reserved0: u32,
    max_frame_bytes: u64,
    max_tools: u64,
    max_tool_name_bytes: u64,
    max_text_bytes: u64,
    max_schema_bytes: u64,
    max_json_depth: u64,
    max_json_nodes: u64,
    max_cursor_bytes: u64,
    max_versions: u64,
    reserved: [2]u64,
};

pub const McpServerV1 = extern struct {
    struct_size: u32,
    transport_code: u32,
    negotiation_policy_code: u32,
    reserved0: u32,
    server_binding_identity: [32]u8,
    namespace: BytesViewV1,
    client_name: BytesViewV1,
    client_version: BytesViewV1,
    timeout_ms: u32,
    reserved1: u32,
    connector: McpConnectorV1,
    protocol_limits: ?*const McpProtocolLimitsV1,
    /// Stable, non-secret identity of every connection-relevant input. A
    /// changed value replaces the ServerInstance; secret bytes and
    /// secret-derived digests must never be supplied here. The value must not
    /// be all zero. MCP Session permission grants are bound to it: change it
    /// whenever the endpoint, the transport target or the authenticated
    /// principal changes, and keep it when only a credential for the same
    /// principal rotates.
    configuration_fingerprint: [32]u8,
};

/// One complete desired MCP server set. Apply is declarative: omitted servers
/// are removed, and `desired_revision` is non-zero and monotonic per Runtime.
pub const McpConfigurationV1 = extern struct {
    struct_size: u32,
    reserved0: u32,
    desired_revision: u64,
    servers: ?[*]const McpServerV1,
    server_count: u64,
    reserved: [4]u64,
};

pub const McpApplyReportV1 = extern struct {
    struct_size: u32,
    disposition_code: u32,
    desired_revision: u64,
    active_revision: u64,
    catalog_generation: u64,
    reserved: [4]u64,
};

pub const McpCatalogLimitsV1 = extern struct {
    struct_size: u32,
    reserved0: u32,
    max_servers: u64,
    max_namespace_bytes: u64,
    max_issues: u64,
    reserved: [4]u64,
};

pub const RuntimeConfigV1 = extern struct {
    struct_size: u32,
    reserved0: u32,
    builtin_tools: ?[*]const BytesViewV1,
    builtin_tool_count: u64,
    host_tools: ?[*]const HostToolV1,
    host_tool_count: u64,
    mcp_servers: ?[*]const McpServerV1,
    mcp_server_count: u64,
    mcp_catalog_limits: ?*const McpCatalogLimitsV1,
    /// Revision 24 (issue #277): nonzero admits the team tools (TeamCreate /
    /// TeamDelete / SendMessage / SpawnTeammate) into the catalog so a team
    /// Session can select them. Teams are opt-in; zero keeps them out.
    enable_teams: u64,
    /// Revision 30: a set of PREVIEW_* bits; 0 enables no preview feature.
    preview: u64,
    /// Revision 30 (#1046): 1 lets a Run whose tool rounds stay silent receive
    /// the bounded progress-update reminder; 0 (the default) never sends it.
    progress_updates: u64,
    settings: ?*const RuntimeSettingsV1,
};

pub const ModelPriceV1 = extern struct {
    struct_size: u32,
    reserved0: u32,
    model: BytesViewV1,
    input_per_mtok: f64,
    output_per_mtok: f64,
    cache_read_per_mtok: f64,
    cache_write_per_mtok: f64,
    reserved: [2]u64,
};

pub const RuntimeSettingsV1 = extern struct {
    struct_size: u32,
    log_level_code: u32,
    log_modules: BytesViewV1,
    log_file: BytesViewV1,
    state_dir: BytesViewV1,
    model_prices: ?[*]const ModelPriceV1,
    model_price_count: u64,
    log_stderr_code: u32,
    install_layout_code: u32,
    signal_policy_code: u32,
    telemetry_code: u32,
    kg_service_executable: BytesViewV1,
    writer_product: BytesViewV1,
    sessions_dir: BytesViewV1,
};

/// Explicit executable authority supplied by the embedding Host. `root` is an
/// absolute package directory containing the strict plugin/process manifests;
/// AgentCore copies all retained state before the create call returns.
pub const ProcessPluginSourceV1 = extern struct {
    struct_size: u32,
    layer_code: u32,
    root: BytesViewV1,
    reserved: [3]u64,
};

/// Optional executable contribution set for `RuntimeApiV1.create`.
/// RuntimeConfigV1 remains byte-for-byte unchanged so executable authority
/// cannot be smuggled through a field that revision 9 required to be zero.
pub const RuntimePluginConfigV1 = extern struct {
    struct_size: u32,
    reserved0: u32,
    process_plugins: ?[*]const ProcessPluginSourceV1,
    process_plugin_count: u64,
    host_stream_tools: ?[*]const HostStreamToolV1,
    host_stream_tool_count: u64,
    reserved: [4]u64,
};

/// Tagged CoreEvent JSON is borrowed for this synchronous callback only.
/// Different Sessions may call the same function concurrently.
pub const OnEventFnV1 = *const fn (
    session_ctx: ?*anyopaque,
    run: ?*const RunContextV1,
    event_json: BytesViewV1,
) callconv(.c) u32;
/// ABI v1 UI requests are synchronous. Only UI_ANSWERED consumes the JSON;
/// descriptor ownership follows the same status-independent rule above.
pub const OnUiRequestFnV1 = *const fn (
    session_ctx: ?*anyopaque,
    run: ?*const RunContextV1,
    request_json: BytesViewV1,
    out_response: ?*OwnedBytesV1,
) callconv(.c) u32;
pub const ReleaseResponseFnV1 = *const fn (
    session_ctx: ?*anyopaque,
    response: ?*OwnedBytesV1,
) callconv(.c) void;

pub const OnPendingInputFnV1 = *const fn (
    session_ctx: ?*anyopaque,
    run: ?*const RunContextV1,
) callconv(.c) u32;

/// Host owns `ctx` through successful Session destroy. AgentCore copies this
/// descriptor during Session creation but never frees `ctx`.
pub const SessionCallbacksV1 = extern struct {
    struct_size: u32,
    reserved0: u32,
    ctx: ?*anyopaque,
    on_event: ?OnEventFnV1,
    on_ui_request: ?OnUiRequestFnV1,
    release_response: ?ReleaseResponseFnV1,
    reserved: [4]u64,
    flags: u64 = 0,
    on_pending_input: ?OnPendingInputFnV1 = null,
};

/// Complete default-deny authorization policy for one exact Catalog. Every
/// listed ID is a concrete source+content `skill_id` from that Catalog. The
/// list is borrowed for the synchronous call and must be unique.
pub const SkillPolicyV1 = extern struct {
    struct_size: u32,
    reserved0: u32,
    granted_skill_ids: ?[*]const BytesViewV1,
    granted_skill_id_count: u64,
    granted_skill_states: ?[*]const u32 = null,
    reserved: [3]u64,
};

pub const SKILL_STATE_ON: u32 = 0;
pub const SKILL_STATE_NAME_ONLY: u32 = 1;
pub const SKILL_STATE_USER_INVOCABLE_ONLY: u32 = 2;
pub const SKILL_STATE_OFF: u32 = 3;

/// Borrowed canonical Tool(specifier) rules. AgentCore validates, copies, and
/// compiles the complete replacement before publishing it.
pub const PermissionRuleSetV1 = extern struct {
    struct_size: u32,
    reserved0: u32,
    allow: ?[*]const BytesViewV1,
    allow_count: u64,
    ask: ?[*]const BytesViewV1,
    ask_count: u64,
    deny: ?[*]const BytesViewV1,
    deny_count: u64,
    reserved: [4]u64,
};

pub const McpSelectorV1 = extern struct {
    struct_size: u32,
    reserved0: u32,
    server_binding_identity: [32]u8,
    tool_name: BytesViewV1,
    reserved: [3]u64,
};

/// A complete replacement for one Session's MCP authority view. Null in a
/// create config means an empty view. During restore this is the current Host
/// ceiling and is intersected with the historical checkpoint selection; a
/// wider current list can never add authority absent from the checkpoint.
pub const McpSelectionV1 = extern struct {
    struct_size: u32,
    reserved0: u32,
    selectors: ?[*]const McpSelectorV1,
    selector_count: u64,
    reserved: [4]u64,
};

pub const DurableBudgetProfileV1 = extern struct {
    struct_size: u32,
    reserved0: u32,
    hard_bytes: u64,
    soft_bytes: u64,
    input_cap_bytes: u64,
    provider_request_cap_bytes: u64,
    provider_result_cap_bytes: u64,
    tool_result_cap_bytes: u64,
    mcp_result_cap_bytes: u64,
    audit_reserve_bytes: u64,
    terminal_reserve_bytes: u64,
    reserved: [4]u64,
};

/// Current Host-owned authority and ephemeral execution configuration shared
/// by fresh creation and restore. No logical Session identity is accepted from
/// the Host. All borrowed data is copied during the synchronous call.
pub const SessionHostConfigV1 = extern struct {
    struct_size: u32,
    provider_kind_code: u32,
    permission_mode_code: u32,
    shell_policy_code: u32,
    /// 1..MAX_CREDENTIAL_BYTES_V1 bytes of printable ASCII (0x21-0x7E), the
    /// rule `session.update_credential` applies too.
    api_key: BytesViewV1,
    base_url: BytesViewV1,
    workspace_root: BytesViewV1,
    workspace_home: BytesViewV1,
    allowed_tools: ?[*]const BytesViewV1,
    allowed_tool_count: u64,
    skill_catalog: ?*SkillCatalogHandle,
    skill_policy: ?*const SkillPolicyV1,
    permission_rules: ?*const PermissionRuleSetV1,
    mcp_selection: ?*const McpSelectionV1,
    durable_budget: ?*const DurableBudgetProfileV1,
    /// One RUN_JOURNAL_* value; durable mode writes below workspace_home.
    run_journal_mode_code: u32,
    /// PROTOCOL_DEFAULT, or a protocol code defined for provider_kind_code.
    protocol_kind_code: u32,
    /// Revision 21: what the Host knows about its models' image input and,
    /// from Revision 32, token limits, borrowed for the call. Null with a
    /// zero count makes no statement. Each entry names one model (matched
    /// ignoring case, at most once) and outranks the built-in model-family
    /// table, models.toml and the provider catalog for the Session's model,
    /// every `set_model` target, and its tool-scoped providers.
    model_capabilities: ?[*]const ModelCapabilityV1,
    model_capability_count: u64,
    /// Revision 24 (issue #277): this Session's place in a host-scheduled
    /// team, borrowed for the call. Null is no team. Requires the Runtime's
    /// `enable_teams`.
    team: ?*const TeamConfigV1,
};

/// Revision 24: a Session's team membership (issue #277). The lead's
/// `team_name` may be empty — its `TeamCreate` names the team; a member names
/// the team it joins and carries the lead's session id and a fresh lease.
pub const TeamConfigV1 = extern struct {
    struct_size: u32,
    /// TEAM_ROLE_LEAD or TEAM_ROLE_MEMBER.
    role_code: u32,
    /// Member: the team to join (required). Lead: empty, or the team name.
    team_name: BytesViewV1,
    /// Member only: this member's name (required).
    member_name: BytesViewV1,
    /// Member only: the lead's session id (24 lowercase hex) it joins under.
    lead_session_id: BytesViewV1,
    /// Member only: a fresh per-spawn lease (24 lowercase hex).
    member_lease: BytesViewV1,
    reserved: [2]u64,
};

pub const ModelProfileV1 = extern struct {
    struct_size: u32 = @sizeOf(ModelProfileV1),
    reserved0: u32 = 0,
    max_input_tokens: u64 = 0,
    max_tokens: u64 = 0,
    reserved: [6]u64 = @splat(0),
};

/// Revision 21: one Host statement about one model.
pub const ModelCapabilityV1 = extern struct {
    struct_size: u32,
    /// Zero, CAPABILITY_SUPPORTED or CAPABILITY_UNSUPPORTED.
    image_input_code: u32,
    /// Non-empty UTF-8, at most MAX_MODEL_CAPABILITY_MODEL_BYTES_V1.
    model: BytesViewV1,
    profile: ?*const ModelProfileV1 = null,
    reserved1: u64 = 0,
};

/// One edit of the kernel system-prompt sections (#184).
/// - PROMPT_OP_ADD: a `host:<name>` section with non-empty `text`, placed by
///   `order` (ties broken by id).
/// - PROMPT_OP_REPLACE: a replaceable or removable `metacodes:<name>` section
///   takes non-empty `text`; `order` is zero.
/// - PROMPT_OP_REMOVE: a removable `metacodes:<name>` section; `text` is
///   canonical empty, `order` and `interpolate` zero.
/// `interpolate` is 0 or 1; with 1, `{{model}}`, `{{workspace_root}}` and
/// `{{platform}}` are substituted and any other `{{...}}` refuses the profile.
pub const PromptSectionV1 = extern struct {
    struct_size: u32,
    op_code: u32,
    id: BytesViewV1,
    order: i64,
    text: BytesViewV1,
    interpolate: u32,
    reserved0: u32,
    reserved: [2]u64,
};

/// A Session prompt profile: edits applied in order to the kernel sections.
/// Borrowed for the synchronous call. Null, or zero sections, is the kernel
/// prompt byte for byte.
pub const PromptProfileV1 = extern struct {
    struct_size: u32,
    reserved0: u32,
    sections: ?[*]const PromptSectionV1,
    section_count: u64,
    reserved: [4]u64,
};

/// Revision 23: a new goal for `goal->set`, borrowed for the call. It
/// replaces any goal: a new id, usage from zero, status active.
pub const GoalSetV1 = extern struct {
    struct_size: u32,
    reserved0: u32,
    /// Trimmed, then 1..MAX_GOAL_OBJECTIVE_CODEPOINTS_V1 code points of UTF-8.
    objective: BytesViewV1,
    /// Tokens the goal may use (non-cached input plus output); 0 = no budget.
    token_budget: u64,
    reserved: [3]u64,
};

/// Revision 23: changes for `goal->update`, borrowed for the call and
/// applied together or not at all - objective, then budget, then action.
pub const GoalUpdateV1 = extern struct {
    struct_size: u32,
    /// A non-empty set of GOAL_FIELD_* bits. A field without its bit is zero.
    fields: u32,
    /// With GOAL_FIELD_OBJECTIVE: the new objective (same rules as set).
    objective: BytesViewV1,
    /// With GOAL_FIELD_TOKEN_BUDGET: the new budget; 0 clears it.
    token_budget: u64,
    /// With GOAL_FIELD_ACTION: one GOAL_ACTION_* value.
    action_code: u32,
    reserved0: u32,
    reserved: [3]u64,
};

/// One Host fact for a single Run (#184): rendered with the Run's other blocks
/// into one `<system-reminder>` text that leads the Run's user record.
pub const ContextBlockV1 = extern struct {
    struct_size: u32,
    reserved0: u32,
    label: BytesViewV1,
    text: BytesViewV1,
    reserved: [2]u64,
};

pub const SessionCreateConfigV1 = extern struct {
    struct_size: u32,
    reserved0: u32,
    host: ?*const SessionHostConfigV1,
    model: BytesViewV1,
    /// Optional. Frozen into the Session (and its checkpoints) at creation;
    /// replaced only through `set_prompt_profile` while idle.
    prompt_profile: ?*const PromptProfileV1,
    persist_transcript: u32,
    run_control_flags: u32,
    saved_session_id: BytesViewV1,
    new_session_id: BytesViewV1,
    auto_title_code: u32 = AUTO_TITLE_DEFAULT,
    sync_gate_code: u32 = SYNC_GATE_OFF,
};

/// One additional directory using the canonical Agent Skill format. Registering
/// a path does not install a `.claude`/`.codex` format adapter.
/// Revision 26: `priority` ranks this source against the other sources of its
/// scope (see SkillCatalogQueryV1); `reserved0` and `reserved` are zero.
pub const SkillSourceV1 = extern struct {
    struct_size: u32,
    scope_code: u32,
    root: BytesViewV1,
    source_instance_id: BytesViewV1,
    priority: i32,
    reserved0: u32,
    skill_namespace: BytesViewV1 = .{ .ptr = null, .len = 0 },
};

/// Resolves the complete effective Catalog for one Workspace authority.
/// Default discovery is limited to user/workspace `.agents/skills`; optional
/// sources add directories in the same canonical format. `reserved0` is zero.
/// Revision 26 source priorities: for one invocation name a Workspace
/// candidate beats every User candidate; within that scope the highest source
/// priority wins, and a tie at the highest is a `source_conflict`. 0 is the
/// priority of every unconfigured source, so zeroed fields keep the earlier
/// resolution. The two `default_*_source_priority` fields set it for
/// `<workspace_home>/.agents/skills` and `<workspace_root>/.agents/skills`;
/// `default_user_source_priority` is ignored when the canonical home and root
/// are equal, since only the Workspace default source is registered then.
pub const SkillCatalogQueryV1 = extern struct {
    struct_size: u32,
    reserved0: u32,
    workspace_root: BytesViewV1,
    workspace_home: BytesViewV1,
    workspace_epoch: BytesViewV1,
    additional_sources: ?[*]const SkillSourceV1,
    additional_source_count: u64,
    default_user_source_priority: i32,
    default_workspace_source_priority: i32,
};

/// One ordered part of a RUN_INPUT_MULTIMODAL user record. Exactly the fields
/// of the declared kind are populated; every other view is canonical empty:
/// - RUN_INPUT_PART_TEXT: `text` is non-empty UTF-8.
/// - RUN_INPUT_PART_IMAGE: `media_type` is one of `image/png`, `image/jpeg`,
///   `image/gif`, `image/webp`; `data` is non-empty standard base64 with `=`
///   padding and no whitespace, at most MAX_RUN_INPUT_IMAGE_DATA_BYTES_V1.
pub const RunInputPartV1 = extern struct {
    struct_size: u32,
    kind_code: u32,
    text: BytesViewV1,
    media_type: BytesViewV1,
    data: BytesViewV1,
    reserved: [2]u64,
};

pub const RunInputV1 = extern struct {
    struct_size: u32,
    kind_code: u32,
    text: BytesViewV1,
    skill_id: BytesViewV1,
    catalog_revision: BytesViewV1,
    arguments_json: BytesViewV1,
    /// RUN_INPUT_MULTIMODAL only: 1..MAX_RUN_INPUT_PARTS_V1 ordered parts,
    /// borrowed for the synchronous call. Null with zero count for every
    /// other kind.
    parts: ?[*]const RunInputPartV1,
    part_count: u64,
    reserved: [2]u64,
};

pub const RunOptionsV1 = extern struct {
    struct_size: u32,
    max_turns: u32,
    /// Optional per-Run Host context for RUN_INPUT_TEXT,
    /// RUN_INPUT_MULTIMODAL and RUN_INPUT_SKILL, borrowed for the synchronous
    /// call. Null with zero count adds nothing.
    context_blocks: ?[*]const ContextBlockV1,
    context_block_count: u64,
    /// Revision 22: one TIME_CONTEXT_* value; zero is TIME_CONTEXT_SYSTEM.
    time_context_code: u32,
    /// Revision 22: minutes east of UTC under TIME_CONTEXT_UTC_OFFSET; zero
    /// under any other code.
    utc_offset_minutes: i32,
    /// Revision 28 (#452): how many more times this Run may re-issue a
    /// request whose accepted stream failed without an answer (a stall, a
    /// stream that ended before its stop report, a dropped connection) after
    /// it showed output, 0..MAX_STREAM_RETRY_BUDGET_V1, beyond the one
    /// re-issue every request has of its own while it started no tool call
    /// (#461). Each re-issue closes its segment `discarded`, withdraws any
    /// thinking with `thinking_discarded`, and emits `retry_notice` before a
    /// cancellable 1000 ms then 3000 ms backoff. Zero grants nothing beyond
    /// that one.
    stream_retry_budget: u32,
    reserved0: u32,
};

/// Terminal Run summary. All fields are defined on STATUS_OK. On
/// STATUS_CHECKPOINT_BUDGET_REQUIRED, only struct_size,
/// checkpoint_outcome_code, result_flags, durable_usage_bytes and
/// required_checkpoint_bytes are defined; the Run was not admitted and its ID
/// remains reusable. The two input counts are defined on every status: they
/// reconcile `submit_input` after any return, including a poisoning one, and
/// are zero when the Run was not admitted. Every other field is unspecified
/// on every other status.
pub const RunResultV1 = extern struct {
    struct_size: u32,
    stop_reason_code: u32,
    turns: u32,
    tool_calls: u32,
    checkpoint_outcome_code: u32,
    result_flags: u32,
    durable_usage_bytes: u64,
    required_checkpoint_bytes: u64,
    /// Inputs this Run accepted through `submit_input` (Revision 20).
    input_accepted_count: u32,
    /// The accepted inputs this Run appended to the Conversation. Adoption
    /// follows acceptance order, so the inputs whose receipt sequence is at
    /// most this count were adopted and the rest never will be.
    input_adopted_count: u32,
    transcript_outcome_code: u32,
    transcript_error_code: u32,
    reserved: [2]u64,
};

/// Host input for the active Run (`session.submit_input`, Revision 20).
pub const SubmittedInputV1 = extern struct {
    struct_size: u32,
    reserved0: u32,
    /// Host correlation id: non-zero and unique among the inputs this Run
    /// has accepted. It names the input in `input_adopted`.
    input_id: u64,
    /// Non-empty UTF-8 with at least one non-whitespace byte, borrowed for
    /// the call and appended to the Conversation verbatim.
    text: BytesViewV1,
    reserved: [2]u64,
};

/// Written only on STATUS_OK.
pub const InputReceiptV1 = extern struct {
    struct_size: u32,
    /// 1-based acceptance position within the Run. Adoption follows it.
    sequence: u32,
    reserved: [2]u64,
};

/// Terminal manual-compact summary. Fields are defined only when
/// `session_compact` returns STATUS_OK. The before/after values are context-size
/// estimates, not provider billing values; the four usage fields are separate
/// provider usage deltas.
pub const CompactResultV1 = extern struct {
    struct_size: u32,
    outcome_code: u32,
    before_context_tokens: u64,
    after_context_tokens: u64,
    input_tokens: u64,
    output_tokens: u64,
    cache_read_input_tokens: u64,
    cache_creation_input_tokens: u64,
    /// Revision 31: the model's input window and the context size a
    /// manual compact acts past (half the window); below it the outcome is
    /// `COMPACT_NO_CHANGE` with no provider request.
    window_tokens: u64,
    manual_compact_threshold: u64,
    transcript_outcome_code: u32,
    transcript_error_code: u32,
    reserved: [1]u64,
};

pub const CheckpointLimitsV1 = extern struct {
    struct_size: u32,
    reserved0: u32,
    hard_bytes: u64,
    max_section_bytes: u64,
    max_string_bytes: u64,
    max_messages: u64,
    max_blocks_per_message: u64,
    chunk_bytes: u32,
    reserved1: u32,
    reserved: [4]u64,
};

pub const CheckpointWriteFnV1 = *const fn (
    sink_ctx: ?*anyopaque,
    chunk: BytesViewV1,
) callconv(.c) u32;
pub const CheckpointSinkV1 = extern struct {
    struct_size: u32,
    reserved0: u32,
    ctx: ?*anyopaque,
    write: ?CheckpointWriteFnV1,
    reserved: [4]u64,
};

pub const CheckpointReadFnV1 = *const fn (
    source_ctx: ?*anyopaque,
    destination: ?[*]u8,
    capacity: u64,
    out_len: ?*u64,
) callconv(.c) u32;
pub const CheckpointSourceV1 = extern struct {
    struct_size: u32,
    reserved0: u32,
    ctx: ?*anyopaque,
    read: ?CheckpointReadFnV1,
    reserved: [4]u64,
};

pub const CheckpointExportConfigV1 = extern struct {
    struct_size: u32,
    reserved0: u32,
    limits: ?*const CheckpointLimitsV1,
    sink: ?*const CheckpointSinkV1,
    reserved: [4]u64,
};

pub const CheckpointExportResultV1 = extern struct {
    struct_size: u32,
    reserved0: u32,
    checkpoint_generation: u64,
    total_bytes: u64,
    chunk_count: u64,
    digest: [32]u8,
    reserved: [4]u64,
};

pub const SessionRestoreConfigV1 = extern struct {
    struct_size: u32,
    reserved0: u32,
    host: ?*const SessionHostConfigV1,
    source: ?*const CheckpointSourceV1,
    limits: ?*const CheckpointLimitsV1,
    run_control_flags: u32,
    reserved1: u32,
    reserved: [3]u64,
};

pub const SessionInitializeConfigV1 = extern struct {
    struct_size: u32,
    reserved0: u32,
    create_config: ?*const SessionCreateConfigV1,
    restore_config: ?*const SessionRestoreConfigV1,
    initial_goal_json: BytesViewV1,
    restore_transcript: u32,
    sync_gate_code: u32,
};

/// The final OwnedBytesV1 pointer on each AgentCore operation is an optional,
/// write-only diagnostic output. Release a prior diagnostic before reusing
/// its variable. Diagnostic allocation is best-effort and never changes the
/// operation's primary status. Text is human-readable, non-normative, and
/// unstable; consumers must not parse it or branch on its wording.
pub const RuntimeCreateFnV1 = *const fn (
    config: ?*const RuntimeConfigV1,
    plugins: ?*const RuntimePluginConfigV1,
    out_runtime: ?*?*RuntimeHandle,
    out_diagnostic: ?*OwnedBytesV1,
) callconv(.c) u32;
pub const RuntimeDestroyFnV1 = *const fn (?*RuntimeHandle, ?*OwnedBytesV1) callconv(.c) u32;
pub const RuntimeQuerySkillCatalogFnV1 = *const fn (
    runtime: ?*RuntimeHandle,
    query: ?*const SkillCatalogQueryV1,
    out_catalog: ?*?*SkillCatalogHandle,
    out_descriptor_json: ?*OwnedBytesV1,
    out_diagnostic: ?*OwnedBytesV1,
) callconv(.c) u32;
pub const SkillCatalogReleaseFnV1 = *const fn (?*SkillCatalogHandle, ?*OwnedBytesV1) callconv(.c) u32;
pub const RuntimeRefreshMcpFnV1 = *const fn (
    runtime: ?*RuntimeHandle,
    out_catalog_generation: ?*u64,
    out_diagnostic: ?*OwnedBytesV1,
) callconv(.c) u32;
pub const RuntimeDescribeMcpFnV1 = *const fn (
    runtime: ?*RuntimeHandle,
    out_description_json: ?*OwnedBytesV1,
    out_diagnostic: ?*OwnedBytesV1,
) callconv(.c) u32;
pub const RuntimeApplyMcpConfigurationFnV1 = *const fn (
    runtime: ?*RuntimeHandle,
    configuration: ?*const McpConfigurationV1,
    out_report: ?*McpApplyReportV1,
    out_diagnostic: ?*OwnedBytesV1,
) callconv(.c) u32;
pub const SessionCreateFnV1 = *const fn (?*RuntimeHandle, ?*const SessionCreateConfigV1, ?*const SessionCallbacksV1, ?*?*SessionHandle, ?*OwnedBytesV1) callconv(.c) u32;
pub const SessionInitializeFnV1 = *const fn (?*RuntimeHandle, ?*const SessionInitializeConfigV1, ?*const SessionCallbacksV1, ?*?*SessionHandle, ?*OwnedBytesV1, ?*OwnedBytesV1) callconv(.c) u32;
pub const SessionRestoreFnV1 = *const fn (
    runtime: ?*RuntimeHandle,
    config: ?*const SessionRestoreConfigV1,
    callbacks: ?*const SessionCallbacksV1,
    out_session: ?*?*SessionHandle,
    out_restore_report_json: ?*OwnedBytesV1,
    out_diagnostic: ?*OwnedBytesV1,
) callconv(.c) u32;
/// Wait for every Session abort call to return before any subsequent call on
/// the same handle, including destroy. STATUS_OK invalidates the handle; any
/// later call with that pointer is invalid.
pub const SessionDestroyFnV1 = *const fn (?*SessionHandle, ?*OwnedBytesV1) callconv(.c) u32;
pub const SessionPollEventsFnV1 = *const fn (?*SessionHandle, ?*OwnedBytesV1) callconv(.c) u32;
pub const SessionAppendInputFnV1 = *const fn (?*SessionHandle, ?*const RunInputV1, ?*OwnedBytesV1) callconv(.c) u32;
pub const SessionStopBackgroundFnV1 = *const fn (?*SessionHandle, ?*OwnedBytesV1) callconv(.c) u32;
pub const SessionDescribeFnV1 = *const fn (
    session: ?*SessionHandle,
    out_description_json: ?*OwnedBytesV1,
    out_diagnostic: ?*OwnedBytesV1,
) callconv(.c) u32;
pub const SessionSetModelFnV1 = *const fn (?*SessionHandle, BytesViewV1, ?*OwnedBytesV1) callconv(.c) u32;
pub const SessionBindSkillsFnV1 = *const fn (
    session: ?*SessionHandle,
    optional_catalog: ?*SkillCatalogHandle,
    policy: ?*const SkillPolicyV1,
    out_diagnostic: ?*OwnedBytesV1,
) callconv(.c) u32;
pub const SessionUpdatePermissionRulesFnV1 = *const fn (
    session: ?*SessionHandle,
    rules: ?*const PermissionRuleSetV1,
    out_diagnostic: ?*OwnedBytesV1,
) callconv(.c) u32;
pub const SessionUpdateMcpFnV1 = *const fn (
    session: ?*SessionHandle,
    selection: ?*const McpSelectionV1,
    out_diagnostic: ?*OwnedBytesV1,
) callconv(.c) u32;
/// Pre-admission validation, resource-limit, busy, and stale-run failures do
/// not consume `run_id`. Post-admission Skill materialization failure consumes
/// it but leaves the Session reusable after cleanup. Once Conversation or
/// execution begins, OOM/core/callback/internal failure poisons the Session;
/// successful completion, including STOP_ABORTED, returns it idle.
/// Given a valid handle, poisoned state precedes remaining argument validation.
/// V1 cannot recover or import Conversation/history into a poisoned Session.
/// `run_id` is Host-assigned, non-zero, and scoped to one Session. Each
/// admitted Run must use a value strictly greater than the Session's previous
/// admitted value. Pre-admission rejection never advances that value, so an
/// otherwise valid greater ID remains available for retry; zero and stale IDs
/// do not. After admitting `maxInt(u64)`, the Host must create a new Session.
pub const SessionRunInputFnV1 = *const fn (
    session: ?*SessionHandle,
    run_id: u64,
    input: ?*const RunInputV1,
    options: ?*const RunOptionsV1,
    out_result: ?*RunResultV1,
    out_diagnostic: ?*OwnedBytesV1,
) callconv(.c) u32;

/// On a usable Session, zero is invalid. The matching active `run_id` requests
/// cooperative abort; another active ID is stale. While idle, the last admitted
/// ID is too late and every other ID is stale. A poisoned Session returns
/// invalid state regardless of the supplied ID.
pub const SessionAbortFnV1 = *const fn (
    session: ?*SessionHandle,
    run_id: u64,
    reason_code: u32,
    out_diagnostic: ?*OwnedBytesV1,
) callconv(.c) u32;

/// Revision 20. Queues more user text for the active Run, which appends it
/// to the Conversation at its next turn boundary. Like abort, it may overlap
/// the matching Run, from any thread or from inside that Run's callbacks.
/// OK writes the receipt. The matching active `run_id` accepts; another
/// active ID is stale; the last admitted ID of an ended (or ending) Run is too
/// late, whatever the Session does afterwards; any other ID is stale. A
/// poisoned Session and a forked Skill Run return invalid state.
pub const SessionSubmitInputFnV1 = *const fn (
    session: ?*SessionHandle,
    run_id: u64,
    input: ?*const SubmittedInputV1,
    out_receipt: ?*InputReceiptV1,
    out_diagnostic: ?*OwnedBytesV1,
) callconv(.c) u32;
/// Revision 25 (#336). Replaces the Session's provider credential in place:
/// a request reads the credential when it is sent, so every request sent
/// after OK uses it, retries, requests of providers created earlier and
/// requests still waiting for a connection included; a request already sent
/// keeps the old one and is not interrupted. Provider, scheme,
/// base URL and model stay. Like abort it may overlap a Run, from any thread
/// or from inside that Run's callbacks; concurrent calls are linearized.
/// The credential is borrowed for the call: 1..MAX_CREDENTIAL_BYTES_V1 bytes
/// of printable ASCII (0x21-0x7E). Empty or other bytes are
/// INVALID_ARGUMENT, longer is RESOURCE_LIMIT, a poisoned Session is
/// INVALID_STATE; every refusal, OUT_OF_MEMORY included, keeps the previous
/// credential. Never BUSY.
pub const SessionUpdateCredentialFnV1 = *const fn (
    session: ?*SessionHandle,
    credential: BytesViewV1,
    out_diagnostic: ?*OwnedBytesV1,
) callconv(.c) u32;
/// Replaces the prompt profile while the Session is idle (#184). Null clears
/// it. The next Run renders its system prompt from the new profile: one
/// prompt-cache boundary, announced by that Run's `prompt_manifest` event.
/// An invalid profile returns INVALID_ARGUMENT with a diagnostic naming the
/// entry and the rule, and leaves the Session unchanged.
pub const SessionSetPromptProfileFnV1 = *const fn (
    session: ?*SessionHandle,
    profile: ?*const PromptProfileV1,
    out_diagnostic: ?*OwnedBytesV1,
) callconv(.c) u32;
/// Replaces the Session's permission mode while idle (#236). The code is one
/// PERMISSION_* value. A change starts a new policy generation and revokes
/// every Session grant (`allow_session` and `deny_session`; the whole-Tool
/// `allow_tool` and `deny_tool` stay); the first
/// permission decision after the call returns uses the new mode. Setting the
/// current mode changes nothing. BUSY, INVALID_STATE and every other failure
/// leave mode, generation and grants unchanged.
pub const SessionUpdatePermissionModeFnV1 = *const fn (
    session: ?*SessionHandle,
    permission_mode_code: u32,
    out_diagnostic: ?*OwnedBytesV1,
) callconv(.c) u32;
/// Revision 27 (#441): edit-and-rerun's history change, idle-only. Drops the
/// user message at the 1-based `position` (counted over the full history, the
/// compacted prefix included, as `describe`'s `conversation.message_count`
/// counts) and everything after it, so the next Run's input takes its place
/// after exactly the context before it. Zero is INVALID_ARGUMENT;
/// MESSAGE_POSITION_OUT_OF_RANGE, NOT_USER_MESSAGE and
/// MESSAGE_POSITION_COMPACTED refuse a position and change nothing. Only the
/// Conversation changes: files and other effects of the dropped turns stay.
pub const SessionRewindToUserMessageFnV1 = *const fn (
    session: ?*SessionHandle,
    position: u64,
    out_diagnostic: ?*OwnedBytesV1,
) callconv(.c) u32;
/// Runs the canonical default best-effort compact policy. Revision 22 accepts
/// no target token budget and does not guarantee fit for a model context.
pub const SessionCompactFnV1 = *const fn (
    session: ?*SessionHandle,
    operation_id: u64,
    out_result: ?*CompactResultV1,
    out_diagnostic: ?*OwnedBytesV1,
) callconv(.c) u32;
pub const SessionAbortCompactFnV1 = *const fn (
    session: ?*SessionHandle,
    operation_id: u64,
    out_diagnostic: ?*OwnedBytesV1,
) callconv(.c) u32;
pub const SessionExportIncrementFnV1 = *const fn (?*SessionHandle, ?*const CheckpointExportConfigV1, ?*const CheckpointSinkV1, ?*const [32]u8, ?*u64, ?*CheckpointExportResultV1, ?*OwnedBytesV1) callconv(.c) u32;
pub const SessionExportCheckpointFnV1 = *const fn (
    session: ?*SessionHandle,
    config: ?*const CheckpointExportConfigV1,
    out_result: ?*CheckpointExportResultV1,
    out_diagnostic: ?*OwnedBytesV1,
) callconv(.c) u32;
/// Revision 23. Writes the Session's goal as JSON, `{"goal":null}` or
/// `{"goal":{...}}` (see doc/AGENTCORE_BINARY_ABI.md, "Goals"). Like
/// describe it is BUSY while a Run, compact, checkpoint or mutation is in
/// progress; a Run reports goal changes through `goal_updated` events.
pub const GoalGetFnV1 = *const fn (
    session: ?*SessionHandle,
    out_goal_json: ?*OwnedBytesV1,
    out_diagnostic: ?*OwnedBytesV1,
) callconv(.c) u32;
/// Revision 23. Replaces any goal with a new active one while idle. Every
/// refusal leaves the goal unchanged; `get` reads the result.
pub const GoalSetFnV1 = *const fn (
    session: ?*SessionHandle,
    goal: ?*const GoalSetV1,
    out_diagnostic: ?*OwnedBytesV1,
) callconv(.c) u32;
/// Revision 23. Applies an update while idle, all of it or none.
/// GOAL_CONFLICT for no goal or a refused action; nothing changes.
pub const GoalUpdateFnV1 = *const fn (
    session: ?*SessionHandle,
    update: ?*const GoalUpdateV1,
    out_diagnostic: ?*OwnedBytesV1,
) callconv(.c) u32;
/// Revision 23. Removes the goal while idle; without one it changes nothing.
pub const GoalClearFnV1 = *const fn (
    session: ?*SessionHandle,
    out_diagnostic: ?*OwnedBytesV1,
) callconv(.c) u32;
/// Revision 24 (issue #277). Writes this Session's team as JSON:
/// `{"team":null}` or `{"team":{"name","role","members":[{name,session_id,
/// lease_id,status}],"pending_spawns":[{name,prompt,agent_type,effort,model}]}}`.
/// BUSY like `describe` while a Run, compact, checkpoint or mutation runs.
pub const TeamDescribeFnV1 = *const fn (
    session: ?*SessionHandle,
    out_team_json: ?*OwnedBytesV1,
    out_diagnostic: ?*OwnedBytesV1,
) callconv(.c) u32;
/// Revision 24. Takes the Session's pending inbox (the lead's, or from
/// Revision 31 a member's) as the model input for its next Run, marked read:
/// `{"input":null}` or `{"input":"<text>"}`. Idle-only; a team-less Session
/// writes `{"input":null}`.
pub const TeamPollFnV1 = *const fn (
    session: ?*SessionHandle,
    out_input_json: ?*OwnedBytesV1,
    out_diagnostic: ?*OwnedBytesV1,
) callconv(.c) u32;
pub const AuthStatusFnV1 = *const fn (
    runtime: ?*RuntimeHandle,
    out_status_json: ?*OwnedBytesV1,
    out_diagnostic: ?*OwnedBytesV1,
) callconv(.c) u32;
pub const AuthBeginLoginFnV1 = *const fn (
    runtime: ?*RuntimeHandle,
    request_json: BytesViewV1,
    out_login: ?*?*LoginHandle,
    out_diagnostic: ?*OwnedBytesV1,
) callconv(.c) u32;
pub const AuthPollLoginFnV1 = *const fn (
    login: ?*LoginHandle,
    out_state_json: ?*OwnedBytesV1,
    out_diagnostic: ?*OwnedBytesV1,
) callconv(.c) u32;
pub const AuthSubmitLoginInputFnV1 = *const fn (
    login: ?*LoginHandle,
    input: BytesViewV1,
    out_diagnostic: ?*OwnedBytesV1,
) callconv(.c) u32;
pub const AuthCompleteLoginFnV1 = *const fn (
    login: ?*LoginHandle,
    request_json: BytesViewV1,
    out_result_json: ?*OwnedBytesV1,
    out_diagnostic: ?*OwnedBytesV1,
) callconv(.c) u32;
pub const AuthCancelLoginFnV1 = *const fn (
    login: ?*LoginHandle,
    out_diagnostic: ?*OwnedBytesV1,
) callconv(.c) u32;
pub const AuthReleaseLoginFnV1 = *const fn (login: ?*LoginHandle) callconv(.c) void;
pub const AuthLogoutFnV1 = *const fn (
    runtime: ?*RuntimeHandle,
    request_json: BytesViewV1,
    out_result_json: ?*OwnedBytesV1,
    out_diagnostic: ?*OwnedBytesV1,
) callconv(.c) u32;
pub const AuthImportTokenResponseFnV1 = *const fn (
    runtime: ?*RuntimeHandle,
    request_json: BytesViewV1,
    token_response: BytesViewV1,
    out_result_json: ?*OwnedBytesV1,
    out_diagnostic: ?*OwnedBytesV1,
) callconv(.c) u32;
pub const JsonQueryFnV1 = *const fn (
    runtime: ?*RuntimeHandle,
    out_result_json: ?*OwnedBytesV1,
    out_diagnostic: ?*OwnedBytesV1,
) callconv(.c) u32;
pub const JsonRequestFnV1 = *const fn (
    runtime: ?*RuntimeHandle,
    request_json: BytesViewV1,
    out_result_json: ?*OwnedBytesV1,
    out_diagnostic: ?*OwnedBytesV1,
) callconv(.c) u32;
pub const SessionJsonRequestFnV1 = *const fn (
    session: ?*SessionHandle,
    request_json: BytesViewV1,
    out_result_json: ?*OwnedBytesV1,
    out_diagnostic: ?*OwnedBytesV1,
) callconv(.c) u32;
pub const SessionRequestBackgroundFnV1 = *const fn (
    session: ?*SessionHandle,
    run_id: u64,
    out_diagnostic: ?*OwnedBytesV1,
) callconv(.c) u32;
pub const SessionAbortShellFnV1 = *const fn (
    session: ?*SessionHandle,
    operation_id: u64,
    out_diagnostic: ?*OwnedBytesV1,
) callconv(.c) u32;
pub const McpBeginLoginFnV1 = *const fn (
    runtime: ?*RuntimeHandle,
    request_json: BytesViewV1,
    out_login: ?*?*McpLoginHandle,
    out_diagnostic: ?*OwnedBytesV1,
) callconv(.c) u32;
pub const McpPollLoginFnV1 = *const fn (
    login: ?*McpLoginHandle,
    out_state_json: ?*OwnedBytesV1,
    out_diagnostic: ?*OwnedBytesV1,
) callconv(.c) u32;
pub const McpSubmitLoginInputFnV1 = *const fn (
    login: ?*McpLoginHandle,
    input: BytesViewV1,
    out_diagnostic: ?*OwnedBytesV1,
) callconv(.c) u32;
pub const McpCancelLoginFnV1 = *const fn (
    login: ?*McpLoginHandle,
    out_diagnostic: ?*OwnedBytesV1,
) callconv(.c) u32;
pub const McpReleaseLoginFnV1 = *const fn (login: ?*McpLoginHandle) callconv(.c) void;
pub const JsonKeyedRequestFnV1 = *const fn (
    runtime: ?*RuntimeHandle,
    request_json: BytesViewV1,
    api_key: BytesViewV1,
    out_result_json: ?*OwnedBytesV1,
    out_diagnostic: ?*OwnedBytesV1,
) callconv(.c) u32;
/// Releases only library-owned diagnostics, never Host-owned tool or UI
/// callback buffers.
pub const BufferReleaseFnV1 = *const fn (?*OwnedBytesV1) callconv(.c) void;
pub const LockProcessSpawnFnV1 = *const fn () callconv(.c) void;
pub const UnlockProcessSpawnFnV1 = *const fn () callconv(.c) void;

pub const RuntimeApiV1 = extern struct {
    struct_size: u32,
    reserved0: u32,
    create: ?RuntimeCreateFnV1,
    destroy: ?RuntimeDestroyFnV1,
    lock_process_spawn: ?LockProcessSpawnFnV1,
    unlock_process_spawn: ?UnlockProcessSpawnFnV1,
    describe_directories: ?JsonRequestFnV1,
};

pub const SessionApiV1 = extern struct {
    struct_size: u32,
    reserved0: u32,
    create: ?SessionCreateFnV1,
    destroy: ?SessionDestroyFnV1,
    run_input: ?SessionRunInputFnV1,
    abort: ?SessionAbortFnV1,
    submit_input: ?SessionSubmitInputFnV1,
    update_credential: ?SessionUpdateCredentialFnV1,
    run_shell: ?SessionJsonRequestFnV1,
    request_background: ?SessionRequestBackgroundFnV1,
    run_input_constrained: ?SessionRunInputConstrainedFnV1 = null,
    abort_shell: ?SessionAbortShellFnV1 = null,
};

pub const REQUEST_GATE_DENY: u32 = 0;
pub const REQUEST_GATE_ALLOW: u32 = 1;
pub const REQUEST_GATE_FAILED: u32 = 2;

pub const RequestBoundV1 = extern struct {
    struct_size: u32,
    reserved0: u32,
    max_input_tokens: u64,
    max_output_tokens: u64,
};

pub const OnRequestGateFnV1 = *const fn (?*anyopaque, ?*const RunContextV1, ?*const RequestBoundV1) callconv(.c) u32;
pub const ConstraintRetainFnV1 = *const fn (?*anyopaque) callconv(.c) u32;
pub const ConstraintReleaseFnV1 = *const fn (?*anyopaque) callconv(.c) void;

pub const RunConstraintsV1 = extern struct {
    struct_size: u32,
    reserved0: u32,
    policy_json: BytesViewV1,
    ctx: ?*anyopaque,
    on_request: ?OnRequestGateFnV1,
    retain: ?ConstraintRetainFnV1,
    release: ?ConstraintReleaseFnV1,
    reserved: [2]u64,
};

pub const SessionRunInputConstrainedFnV1 = *const fn (?*SessionHandle, u64, ?*const RunInputV1, ?*const RunOptionsV1, ?*const RunConstraintsV1, ?*RunResultV1, ?*OwnedBytesV1) callconv(.c) u32;

pub const SessionControlApiV1 = extern struct {
    struct_size: u32,
    reserved0: u32,
    restore: ?SessionRestoreFnV1,
    describe: ?SessionDescribeFnV1,
    set_model: ?SessionSetModelFnV1,
    update_permission_rules: ?SessionUpdatePermissionRulesFnV1,
    compact: ?SessionCompactFnV1,
    abort_compact: ?SessionAbortCompactFnV1,
    export_checkpoint: ?SessionExportCheckpointFnV1,
    set_prompt_profile: ?SessionSetPromptProfileFnV1,
    update_permission_mode: ?SessionUpdatePermissionModeFnV1,
    rewind_to_user_message: ?SessionRewindToUserMessageFnV1,
    set_run_policy: ?SessionJsonRequestFnV1,
    reload_hooks: ?SessionJsonRequestFnV1,
    set_reasoning_effort: ?SessionJsonRequestFnV1,
    set_route: ?SessionJsonRequestFnV1,
    set_additional_directories: ?SessionJsonRequestFnV1,
    poll_events: ?SessionPollEventsFnV1,
    append_input: ?SessionAppendInputFnV1,
    initialize: ?SessionInitializeFnV1 = null,
    export_state: ?SessionExportCheckpointFnV1 = null,
    rollback_for_retry: ?SessionJsonRequestFnV1 = null,
    export_increment: ?SessionExportIncrementFnV1 = null,
    rename_session: ?SessionJsonRequestFnV1 = null,
    handoff: ?SessionJsonRequestFnV1 = null,
};

pub const SkillApiV1 = extern struct {
    struct_size: u32,
    reserved0: u32,
    resolve_catalog: ?RuntimeQuerySkillCatalogFnV1,
    release_catalog: ?SkillCatalogReleaseFnV1,
    bind_policy: ?SessionBindSkillsFnV1,
    set_overrides: ?JsonRequestFnV1,
};

pub const McpApiV1 = extern struct {
    struct_size: u32,
    reserved0: u32,
    apply_configuration: ?RuntimeApplyMcpConfigurationFnV1,
    refresh: ?RuntimeRefreshMcpFnV1,
    describe: ?RuntimeDescribeMcpFnV1,
    update_selection: ?SessionUpdateMcpFnV1,
    list_configuration: ?JsonRequestFnV1,
    edit_configuration: ?JsonRequestFnV1,
    begin_login: ?McpBeginLoginFnV1,
    poll_login: ?McpPollLoginFnV1,
    submit_login_input: ?McpSubmitLoginInputFnV1,
    cancel_login: ?McpCancelLoginFnV1,
    release_login: ?McpReleaseLoginFnV1,
    logout: ?JsonRequestFnV1,
    connect_configured: ?JsonRequestFnV1,
};

/// Revision 23: the Session's goal (see doc/AGENTCORE_BINARY_ABI.md, "Goals").
pub const GoalApiV1 = extern struct {
    struct_size: u32,
    reserved0: u32,
    get: ?GoalGetFnV1,
    set: ?GoalSetFnV1,
    update: ?GoalUpdateFnV1,
    clear: ?GoalClearFnV1,
};

pub const ApiV1 = extern struct {
    struct_size: u32,
    abi_version: u32,
    abi_revision: u32,
    reserved0: u32,
    buffer_release: ?BufferReleaseFnV1,
    runtime: ?*const RuntimeApiV1,
    session: ?*const SessionApiV1,
    session_control: ?*const SessionControlApiV1,
    skill: ?*const SkillApiV1,
    mcp: ?*const McpApiV1,
    goal: ?*const GoalApiV1,
    team: ?*const TeamApiV1,
    auth: ?*const AuthApiV1,
    provider: ?*const ProviderApiV1,
    models: ?*const ModelsApiV1,
    agents: ?*const AgentsApiV1,
    transcript: ?*const TranscriptApiV1,
    jobs: ?*const JobsApiV1,
    kg: ?*const KgApiV1,
    teamwork: ?*const TeamworkApiV1,
};

/// Revision 24 (issue #277): the Session's host-scheduled team.
pub const TeamApiV1 = extern struct {
    struct_size: u32,
    reserved0: u32,
    describe: ?TeamDescribeFnV1,
    poll: ?TeamPollFnV1,
    deliver_message: ?SessionJsonRequestFnV1,
    read_inbox: ?SessionJsonRequestFnV1,
    /// Revision 31: takes the lead's oldest pending spawn request,
    /// `{"spawn":null}` or `{"spawn":{name,prompt,agent_type,effort,model}}`.
    take_spawn: ?SessionJsonRequestFnV1,
};

pub const AuthApiV1 = extern struct {
    struct_size: u32,
    reserved0: u32,
    status: ?AuthStatusFnV1,
    begin_login: ?AuthBeginLoginFnV1,
    poll_login: ?AuthPollLoginFnV1,
    submit_login_input: ?AuthSubmitLoginInputFnV1,
    complete_login: ?AuthCompleteLoginFnV1,
    cancel_login: ?AuthCancelLoginFnV1,
    release_login: ?AuthReleaseLoginFnV1,
    logout: ?AuthLogoutFnV1,
    import_token_response: ?AuthImportTokenResponseFnV1,
};

pub const ProviderApiV1 = extern struct {
    struct_size: u32,
    reserved0: u32,
    list: ?JsonQueryFnV1,
    describe: ?JsonRequestFnV1,
    add_custom: ?JsonKeyedRequestFnV1,
    remove_custom: ?JsonRequestFnV1,
    set_default: ?JsonRequestFnV1,
    probe: ?JsonKeyedRequestFnV1,
};

pub const ModelsApiV1 = extern struct {
    struct_size: u32,
    reserved0: u32,
    list_offers: ?JsonRequestFnV1,
    validate_selection: ?JsonRequestFnV1,
    resolve_selection: ?JsonRequestFnV1,
    usage_quota: ?JsonRequestFnV1,
};

pub const AgentsApiV1 = extern struct {
    struct_size: u32,
    reserved0: u32,
    list: ?JsonRequestFnV1,
};

pub const TranscriptApiV1 = extern struct {
    struct_size: u32,
    reserved0: u32,
    list_sessions: ?JsonRequestFnV1,
    read_messages: ?JsonRequestFnV1,
    resolve_session_id: ?JsonRequestFnV1,
    import_session: ?JsonRequestFnV1,
    delete_session: ?JsonRequestFnV1,
    export_session: ?JsonRequestFnV1,
    rename_session: ?JsonRequestFnV1,
    set_archived: ?JsonRequestFnV1,
    migrate_sessions: ?JsonRequestFnV1,
    session_occupancy: ?JsonRequestFnV1,
    request_handoff: ?JsonRequestFnV1,
    import_progress: ?JsonRequestFnV1,
};

pub const JobsApiV1 = extern struct {
    struct_size: u32,
    reserved0: u32,
    list: ?SessionJsonRequestFnV1,
    describe: ?SessionJsonRequestFnV1,
    cancel: ?SessionJsonRequestFnV1,
    take_due: ?SessionJsonRequestFnV1,
    list_tasks: ?SessionJsonRequestFnV1,
    stop_all: ?SessionStopBackgroundFnV1,
};

pub const TeamworkApiV1 = extern struct {
    struct_size: u32,
    reserved0: u32,
    snapshot: ?JsonRequestFnV1,
    prepare: ?SessionJsonRequestFnV1,
    interview: ?SessionJsonRequestFnV1,
    start: ?SessionJsonRequestFnV1,
    abort_interview: ?SessionJsonRequestFnV1,
};

pub const KgApiV1 = extern struct {
    struct_size: u32,
    reserved0: u32,
    status: ?JsonRequestFnV1,
    plan_view: ?JsonRequestFnV1,
    sync: ?JsonRequestFnV1,
};

test "ABI v1 public layouts are fixed on supported 64-bit targets" {
    const std = @import("std");
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(BytesViewV1));
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(OwnedBytesV1));
    try std.testing.expectEqual(@as(usize, 56), @sizeOf(RunContextV1));
    try std.testing.expectEqual(@as(usize, 96), @sizeOf(HostToolV1));
    try std.testing.expectEqual(@as(usize, 56), @sizeOf(HostResultSinkV1));
    try std.testing.expectEqual(@as(usize, 96), @sizeOf(HostStreamToolV1));
    try std.testing.expectEqual(@as(usize, 40), @sizeOf(McpCancellationV1));
    try std.testing.expectEqual(@as(usize, 40), @sizeOf(McpResponseV1));
    try std.testing.expectEqual(@as(usize, 88), @sizeOf(McpConnectorV1));
    try std.testing.expectEqual(@as(usize, 96), @sizeOf(McpProtocolLimitsV1));
    try std.testing.expectEqual(@as(usize, 232), @sizeOf(McpServerV1));
    try std.testing.expectEqual(@as(usize, 64), @sizeOf(McpConfigurationV1));
    try std.testing.expectEqual(@as(usize, 64), @sizeOf(McpApplyReportV1));
    try std.testing.expectEqual(@as(usize, 64), @sizeOf(McpCatalogLimitsV1));
    try std.testing.expectEqual(@as(usize, 96), @sizeOf(RuntimeConfigV1));
    try std.testing.expectEqual(@as(usize, 48), @sizeOf(ProcessPluginSourceV1));
    try std.testing.expectEqual(@as(usize, 72), @sizeOf(RuntimePluginConfigV1));
    try std.testing.expectEqual(@as(usize, 88), @sizeOf(SessionCallbacksV1));
    try std.testing.expectEqual(@as(usize, 72), @offsetOf(SessionCallbacksV1, "flags"));
    try std.testing.expectEqual(@as(usize, 80), @offsetOf(SessionCallbacksV1, "on_pending_input"));
    try std.testing.expectEqual(@as(usize, 56), @sizeOf(SkillPolicyV1));
    try std.testing.expectEqual(@as(usize, 88), @sizeOf(PermissionRuleSetV1));
    try std.testing.expectEqual(@as(usize, 80), @sizeOf(McpSelectorV1));
    try std.testing.expectEqual(@as(usize, 56), @sizeOf(McpSelectionV1));
    try std.testing.expectEqual(@as(usize, 112), @sizeOf(DurableBudgetProfileV1));
    try std.testing.expectEqual(@as(usize, 168), @sizeOf(SessionHostConfigV1));
    try std.testing.expectEqual(@as(usize, 72), @sizeOf(PromptSectionV1));
    try std.testing.expectEqual(@as(usize, 56), @sizeOf(PromptProfileV1));
    try std.testing.expectEqual(@as(usize, 56), @sizeOf(ContextBlockV1));
    try std.testing.expectEqual(@as(usize, 88), @sizeOf(SessionCreateConfigV1));
    try std.testing.expectEqual(@as(usize, 64), @sizeOf(SkillSourceV1));
    try std.testing.expectEqual(@as(usize, 80), @sizeOf(SkillCatalogQueryV1));
    try std.testing.expectEqual(@as(usize, 72), @sizeOf(RunInputPartV1));
    try std.testing.expectEqual(@as(usize, 104), @sizeOf(RunInputV1));
    try std.testing.expectEqual(@as(usize, 40), @sizeOf(RunOptionsV1));
    try std.testing.expectEqual(@as(usize, 72), @sizeOf(RunResultV1));
    try std.testing.expectEqual(@as(usize, 48), @sizeOf(SubmittedInputV1));
    try std.testing.expectEqual(@as(usize, 24), @sizeOf(InputReceiptV1));
    try std.testing.expectEqual(@as(usize, 88), @sizeOf(CompactResultV1));
    try std.testing.expectEqual(@as(usize, 88), @sizeOf(CheckpointLimitsV1));
    try std.testing.expectEqual(@as(usize, 56), @sizeOf(CheckpointSinkV1));
    try std.testing.expectEqual(@as(usize, 56), @sizeOf(CheckpointSourceV1));
    try std.testing.expectEqual(@as(usize, 56), @sizeOf(CheckpointExportConfigV1));
    try std.testing.expectEqual(@as(usize, 96), @sizeOf(CheckpointExportResultV1));
    try std.testing.expectEqual(@as(usize, 64), @sizeOf(SessionRestoreConfigV1));
    try std.testing.expectEqual(@as(usize, 32), @offsetOf(SessionRestoreConfigV1, "run_control_flags"));
    try std.testing.expectEqual(@as(usize, 36), @offsetOf(SessionRestoreConfigV1, "reserved1"));
    try std.testing.expectEqual(@as(usize, 40), @offsetOf(SessionRestoreConfigV1, "reserved"));
    try std.testing.expectEqual(@as(usize, 48), @sizeOf(RuntimeApiV1));
    try std.testing.expectEqual(@as(usize, 24), @offsetOf(RuntimeApiV1, "lock_process_spawn"));
    try std.testing.expectEqual(@as(usize, 32), @offsetOf(RuntimeApiV1, "unlock_process_spawn"));
    try std.testing.expectEqual(@as(usize, 40), @offsetOf(RuntimeApiV1, "describe_directories"));
    try std.testing.expectEqual(@as(usize, 88), @sizeOf(SessionApiV1));
    try std.testing.expectEqual(@as(usize, 72), @offsetOf(SessionApiV1, "run_input_constrained"));
    try std.testing.expectEqual(@as(usize, 80), @offsetOf(SessionApiV1, "abort_shell"));
    try std.testing.expectEqual(@as(usize, 72), @sizeOf(RunConstraintsV1));
    try std.testing.expectEqual(@as(usize, 24), @sizeOf(RequestBoundV1));
    try std.testing.expectEqual(@as(usize, 32), @offsetOf(RunConstraintsV1, "on_request"));
    try std.testing.expectEqual(@as(usize, 192), @sizeOf(SessionControlApiV1));
    try std.testing.expectEqual(@as(usize, 168), @offsetOf(SessionControlApiV1, "export_increment"));
    try std.testing.expectEqual(@as(usize, 176), @offsetOf(SessionControlApiV1, "rename_session"));
    try std.testing.expectEqual(@as(usize, 184), @offsetOf(SessionControlApiV1, "handoff"));
    try std.testing.expectEqual(@as(usize, 152), @offsetOf(SessionControlApiV1, "export_state"));
    try std.testing.expectEqual(@as(usize, 160), @offsetOf(SessionControlApiV1, "rollback_for_retry"));
    try std.testing.expectEqual(@as(usize, 144), @offsetOf(SessionControlApiV1, "initialize"));
    try std.testing.expectEqual(@as(usize, 48), @sizeOf(SessionInitializeConfigV1));
    try std.testing.expectEqual(@as(usize, 24), @offsetOf(SessionInitializeConfigV1, "initial_goal_json"));
    try std.testing.expectEqual(@as(usize, 40), @offsetOf(SessionInitializeConfigV1, "restore_transcript"));
    try std.testing.expectEqual(@as(usize, 44), @offsetOf(SessionInitializeConfigV1, "sync_gate_code"));
    try std.testing.expectEqual(@as(usize, 128), @offsetOf(SessionControlApiV1, "poll_events"));
    try std.testing.expectEqual(@as(usize, 136), @offsetOf(SessionControlApiV1, "append_input"));
    try std.testing.expectEqual(@as(usize, 40), @sizeOf(SkillApiV1));
    try std.testing.expectEqual(@as(usize, 112), @sizeOf(McpApiV1));
    try std.testing.expectEqual(@as(usize, 40), @sizeOf(GoalApiV1));
    try std.testing.expectEqual(@as(usize, 48), @sizeOf(TeamApiV1));
    try std.testing.expectEqual(@as(usize, 32), @offsetOf(TeamApiV1, "read_inbox"));
    try std.testing.expectEqual(@as(usize, 40), @offsetOf(TeamApiV1, "take_spawn"));
    try std.testing.expectEqual(@as(usize, 88), @sizeOf(TeamConfigV1));
    try std.testing.expectEqual(@as(usize, 56), @sizeOf(GoalSetV1));
    try std.testing.expectEqual(@as(usize, 64), @sizeOf(GoalUpdateV1));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(GoalSetV1, "objective"));
    try std.testing.expectEqual(@as(usize, 24), @offsetOf(GoalSetV1, "token_budget"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(GoalUpdateV1, "objective"));
    try std.testing.expectEqual(@as(usize, 24), @offsetOf(GoalUpdateV1, "token_budget"));
    try std.testing.expectEqual(@as(usize, 32), @offsetOf(GoalUpdateV1, "action_code"));
    try std.testing.expectEqual(@as(usize, 144), @sizeOf(ApiV1));
    try std.testing.expectEqual(@as(usize, 136), @offsetOf(ApiV1, "teamwork"));
    try std.testing.expectEqual(@as(usize, 48), @sizeOf(TeamworkApiV1));
    try std.testing.expectEqual(@as(usize, 112), @offsetOf(ApiV1, "transcript"));
    try std.testing.expectEqual(@as(usize, 120), @offsetOf(ApiV1, "jobs"));
    try std.testing.expectEqual(@as(usize, 128), @offsetOf(ApiV1, "kg"));
    try std.testing.expectEqual(@as(usize, 104), @sizeOf(TranscriptApiV1));
    try std.testing.expectEqual(@as(usize, 40), @offsetOf(TranscriptApiV1, "delete_session"));
    try std.testing.expectEqual(@as(usize, 48), @offsetOf(TranscriptApiV1, "export_session"));
    try std.testing.expectEqual(@as(usize, 56), @offsetOf(TranscriptApiV1, "rename_session"));
    try std.testing.expectEqual(@as(usize, 64), @offsetOf(TranscriptApiV1, "set_archived"));
    try std.testing.expectEqual(@as(usize, 72), @offsetOf(TranscriptApiV1, "migrate_sessions"));
    try std.testing.expectEqual(@as(usize, 80), @offsetOf(TranscriptApiV1, "session_occupancy"));
    try std.testing.expectEqual(@as(usize, 88), @offsetOf(TranscriptApiV1, "request_handoff"));
    try std.testing.expectEqual(@as(usize, 96), @offsetOf(TranscriptApiV1, "import_progress"));
    try std.testing.expectEqual(@as(usize, 56), @sizeOf(JobsApiV1));
    try std.testing.expectEqual(@as(usize, 40), @offsetOf(JobsApiV1, "list_tasks"));
    try std.testing.expectEqual(@as(usize, 48), @offsetOf(JobsApiV1, "stop_all"));
    try std.testing.expectEqual(@as(usize, 32), @sizeOf(KgApiV1));
    try std.testing.expectEqual(@as(usize, 64), @offsetOf(ApiV1, "goal"));
    try std.testing.expectEqual(@as(usize, 72), @offsetOf(ApiV1, "team"));
    try std.testing.expectEqual(@as(usize, 80), @offsetOf(ApiV1, "auth"));
    try std.testing.expectEqual(@as(usize, 80), @sizeOf(AuthApiV1));
    try std.testing.expectEqual(@as(usize, 88), @offsetOf(ApiV1, "provider"));
    try std.testing.expectEqual(@as(usize, 56), @sizeOf(ProviderApiV1));
    try std.testing.expectEqual(@as(usize, 48), @offsetOf(ProviderApiV1, "probe"));
    try std.testing.expectEqual(@as(usize, 96), @offsetOf(ApiV1, "models"));
    try std.testing.expectEqual(@as(usize, 104), @offsetOf(ApiV1, "agents"));
    try std.testing.expectEqual(@as(usize, 40), @sizeOf(ModelsApiV1));
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(AgentsApiV1));
    try std.testing.expectEqual(@as(usize, 96), @offsetOf(McpApiV1, "logout"));
    try std.testing.expectEqual(@as(usize, 104), @offsetOf(McpApiV1, "connect_configured"));
    try std.testing.expectEqual(@as(usize, 32), @offsetOf(SkillApiV1, "set_overrides"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(RunContextV1, "session"));
    try std.testing.expectEqual(@as(usize, 16), @offsetOf(RunContextV1, "run_id"));
    try std.testing.expectEqual(@as(usize, 24), @offsetOf(RunContextV1, "session_id"));
    try std.testing.expectEqual(@as(usize, 40), @offsetOf(RunContextV1, "job_id"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(HostToolV1, "ctx"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(HostResultSinkV1, "ctx"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(HostStreamToolV1, "ctx"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(McpConnectorV1, "ctx"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(McpResponseV1, "body"));
    try std.testing.expectEqual(@as(usize, 24), @offsetOf(McpResponseV1, "reserved"));
    try std.testing.expectEqual(@as(usize, 104), @offsetOf(McpServerV1, "connector"));
    try std.testing.expectEqual(@as(usize, 192), @offsetOf(McpServerV1, "protocol_limits"));
    try std.testing.expectEqual(@as(usize, 200), @offsetOf(McpServerV1, "configuration_fingerprint"));
    try std.testing.expectEqual(@as(usize, 40), @offsetOf(RuntimeConfigV1, "mcp_servers"));
    try std.testing.expectEqual(@as(usize, 56), @offsetOf(RuntimeConfigV1, "mcp_catalog_limits"));
    try std.testing.expectEqual(@as(usize, 64), @offsetOf(RuntimeConfigV1, "enable_teams"));
    try std.testing.expectEqual(@as(usize, 72), @offsetOf(RuntimeConfigV1, "preview"));
    try std.testing.expectEqual(@as(usize, 80), @offsetOf(RuntimeConfigV1, "progress_updates"));
    try std.testing.expectEqual(@as(usize, 88), @offsetOf(RuntimeConfigV1, "settings"));
    try std.testing.expectEqual(@as(usize, 136), @sizeOf(RuntimeSettingsV1));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(RuntimeSettingsV1, "log_modules"));
    try std.testing.expectEqual(@as(usize, 24), @offsetOf(RuntimeSettingsV1, "log_file"));
    try std.testing.expectEqual(@as(usize, 40), @offsetOf(RuntimeSettingsV1, "state_dir"));
    try std.testing.expectEqual(@as(usize, 56), @offsetOf(RuntimeSettingsV1, "model_prices"));
    try std.testing.expectEqual(@as(usize, 64), @offsetOf(RuntimeSettingsV1, "model_price_count"));
    try std.testing.expectEqual(@as(usize, 72), @offsetOf(RuntimeSettingsV1, "log_stderr_code"));
    try std.testing.expectEqual(@as(usize, 76), @offsetOf(RuntimeSettingsV1, "install_layout_code"));
    try std.testing.expectEqual(@as(usize, 80), @offsetOf(RuntimeSettingsV1, "signal_policy_code"));
    try std.testing.expectEqual(@as(usize, 84), @offsetOf(RuntimeSettingsV1, "telemetry_code"));
    try std.testing.expectEqual(@as(usize, 88), @offsetOf(RuntimeSettingsV1, "kg_service_executable"));
    try std.testing.expectEqual(@as(usize, 104), @offsetOf(RuntimeSettingsV1, "writer_product"));
    try std.testing.expectEqual(@as(usize, 120), @offsetOf(RuntimeSettingsV1, "sessions_dir"));
    try std.testing.expectEqual(@as(usize, 72), @sizeOf(ModelPriceV1));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(ModelPriceV1, "model"));
    try std.testing.expectEqual(@as(usize, 24), @offsetOf(ModelPriceV1, "input_per_mtok"));
    try std.testing.expectEqual(@as(usize, 32), @offsetOf(ModelPriceV1, "output_per_mtok"));
    try std.testing.expectEqual(@as(usize, 40), @offsetOf(ModelPriceV1, "cache_read_per_mtok"));
    try std.testing.expectEqual(@as(usize, 48), @offsetOf(ModelPriceV1, "cache_write_per_mtok"));
    try std.testing.expectEqual(@as(usize, 56), @offsetOf(ModelPriceV1, "reserved"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(ProcessPluginSourceV1, "root"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(RuntimePluginConfigV1, "process_plugins"));
    try std.testing.expectEqual(@as(usize, 24), @offsetOf(RuntimePluginConfigV1, "host_stream_tools"));
    try std.testing.expectEqual(@as(usize, 16), @offsetOf(SessionHostConfigV1, "api_key"));
    try std.testing.expectEqual(@as(usize, 80), @offsetOf(SessionHostConfigV1, "allowed_tools"));
    try std.testing.expectEqual(@as(usize, 96), @offsetOf(SessionHostConfigV1, "skill_catalog"));
    try std.testing.expectEqual(@as(usize, 104), @offsetOf(SessionHostConfigV1, "skill_policy"));
    try std.testing.expectEqual(@as(usize, 112), @offsetOf(SessionHostConfigV1, "permission_rules"));
    try std.testing.expectEqual(@as(usize, 120), @offsetOf(SessionHostConfigV1, "mcp_selection"));
    try std.testing.expectEqual(@as(usize, 128), @offsetOf(SessionHostConfigV1, "durable_budget"));
    try std.testing.expectEqual(@as(usize, 136), @offsetOf(SessionHostConfigV1, "run_journal_mode_code"));
    try std.testing.expectEqual(@as(usize, 140), @offsetOf(SessionHostConfigV1, "protocol_kind_code"));
    try std.testing.expectEqual(@as(usize, 144), @offsetOf(SessionHostConfigV1, "model_capabilities"));
    try std.testing.expectEqual(@as(usize, 152), @offsetOf(SessionHostConfigV1, "model_capability_count"));
    try std.testing.expectEqual(@as(usize, 160), @offsetOf(SessionHostConfigV1, "team"));
    try std.testing.expectEqual(@as(usize, 40), @sizeOf(ModelCapabilityV1));
    try std.testing.expectEqual(@as(usize, 4), @offsetOf(ModelCapabilityV1, "image_input_code"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(ModelCapabilityV1, "model"));
    try std.testing.expectEqual(@as(usize, 24), @offsetOf(ModelCapabilityV1, "profile"));
    try std.testing.expectEqual(@as(usize, 32), @offsetOf(ModelCapabilityV1, "reserved1"));
    try std.testing.expectEqual(@as(usize, 72), @sizeOf(ModelProfileV1));
    try std.testing.expectEqual(@as(usize, 4), @offsetOf(ModelProfileV1, "reserved0"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(ModelProfileV1, "max_input_tokens"));
    try std.testing.expectEqual(@as(usize, 16), @offsetOf(ModelProfileV1, "max_tokens"));
    try std.testing.expectEqual(@as(usize, 24), @offsetOf(ModelProfileV1, "reserved"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(SessionCreateConfigV1, "host"));
    try std.testing.expectEqual(@as(usize, 16), @offsetOf(SessionCreateConfigV1, "model"));
    try std.testing.expectEqual(@as(usize, 32), @offsetOf(SessionCreateConfigV1, "prompt_profile"));
    try std.testing.expectEqual(@as(usize, 40), @offsetOf(SessionCreateConfigV1, "persist_transcript"));
    try std.testing.expectEqual(@as(usize, 44), @offsetOf(SessionCreateConfigV1, "run_control_flags"));
    try std.testing.expectEqual(@as(usize, 48), @offsetOf(SessionCreateConfigV1, "saved_session_id"));
    try std.testing.expectEqual(@as(usize, 64), @offsetOf(SessionCreateConfigV1, "new_session_id"));
    try std.testing.expectEqual(@as(usize, 80), @offsetOf(SessionCreateConfigV1, "auto_title_code"));
    try std.testing.expectEqual(@as(usize, 84), @offsetOf(SessionCreateConfigV1, "sync_gate_code"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(PromptSectionV1, "id"));
    try std.testing.expectEqual(@as(usize, 24), @offsetOf(PromptSectionV1, "order"));
    try std.testing.expectEqual(@as(usize, 32), @offsetOf(PromptSectionV1, "text"));
    try std.testing.expectEqual(@as(usize, 48), @offsetOf(PromptSectionV1, "interpolate"));
    try std.testing.expectEqual(@as(usize, 56), @offsetOf(PromptSectionV1, "reserved"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(PromptProfileV1, "sections"));
    try std.testing.expectEqual(@as(usize, 16), @offsetOf(PromptProfileV1, "section_count"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(ContextBlockV1, "label"));
    try std.testing.expectEqual(@as(usize, 24), @offsetOf(ContextBlockV1, "text"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(RunOptionsV1, "context_blocks"));
    try std.testing.expectEqual(@as(usize, 16), @offsetOf(RunOptionsV1, "context_block_count"));
    try std.testing.expectEqual(@as(usize, 24), @offsetOf(RunOptionsV1, "time_context_code"));
    try std.testing.expectEqual(@as(usize, 28), @offsetOf(RunOptionsV1, "utc_offset_minutes"));
    try std.testing.expectEqual(@as(usize, 32), @offsetOf(RunOptionsV1, "stream_retry_budget"));
    try std.testing.expectEqual(@as(usize, 36), @offsetOf(RunOptionsV1, "reserved0"));
    try std.testing.expectEqual(@as(usize, 64), @offsetOf(SessionControlApiV1, "set_prompt_profile"));
    try std.testing.expectEqual(@as(usize, 72), @offsetOf(SessionControlApiV1, "update_permission_mode"));
    try std.testing.expectEqual(@as(usize, 80), @offsetOf(SessionControlApiV1, "rewind_to_user_message"));
    try std.testing.expectEqual(@as(usize, 104), @offsetOf(SessionControlApiV1, "set_reasoning_effort"));
    try std.testing.expectEqual(@as(usize, 112), @offsetOf(SessionControlApiV1, "set_route"));
    try std.testing.expectEqual(@as(usize, 120), @offsetOf(SessionControlApiV1, "set_additional_directories"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(SkillPolicyV1, "granted_skill_ids"));
    try std.testing.expectEqual(@as(usize, 24), @offsetOf(SkillPolicyV1, "granted_skill_states"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(PermissionRuleSetV1, "allow"));
    try std.testing.expectEqual(@as(usize, 24), @offsetOf(PermissionRuleSetV1, "ask"));
    try std.testing.expectEqual(@as(usize, 40), @offsetOf(PermissionRuleSetV1, "deny"));
    try std.testing.expectEqual(@as(usize, 40), @offsetOf(McpSelectorV1, "tool_name"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(CompactResultV1, "before_context_tokens"));
    try std.testing.expectEqual(@as(usize, 24), @offsetOf(CompactResultV1, "input_tokens"));
    try std.testing.expectEqual(@as(usize, 56), @offsetOf(CompactResultV1, "window_tokens"));
    try std.testing.expectEqual(@as(usize, 64), @offsetOf(CompactResultV1, "manual_compact_threshold"));
    try std.testing.expectEqual(@as(usize, 72), @offsetOf(CompactResultV1, "transcript_outcome_code"));
    try std.testing.expectEqual(@as(usize, 76), @offsetOf(CompactResultV1, "transcript_error_code"));
    try std.testing.expectEqual(@as(usize, 80), @offsetOf(CompactResultV1, "reserved"));
    try std.testing.expectEqual(@as(usize, 24), @offsetOf(RunResultV1, "durable_usage_bytes"));
    try std.testing.expectEqual(@as(usize, 32), @offsetOf(RunResultV1, "required_checkpoint_bytes"));
    try std.testing.expectEqual(@as(usize, 40), @offsetOf(RunResultV1, "input_accepted_count"));
    try std.testing.expectEqual(@as(usize, 44), @offsetOf(RunResultV1, "input_adopted_count"));
    try std.testing.expectEqual(@as(usize, 48), @offsetOf(RunResultV1, "transcript_outcome_code"));
    try std.testing.expectEqual(@as(usize, 52), @offsetOf(RunResultV1, "transcript_error_code"));
    try std.testing.expectEqual(@as(usize, 56), @offsetOf(RunResultV1, "reserved"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(SubmittedInputV1, "input_id"));
    try std.testing.expectEqual(@as(usize, 16), @offsetOf(SubmittedInputV1, "text"));
    try std.testing.expectEqual(@as(usize, 32), @offsetOf(SubmittedInputV1, "reserved"));
    try std.testing.expectEqual(@as(usize, 4), @offsetOf(InputReceiptV1, "sequence"));
    try std.testing.expectEqual(@as(usize, 40), @offsetOf(SessionApiV1, "submit_input"));
    try std.testing.expectEqual(@as(usize, 48), @offsetOf(SessionApiV1, "update_credential"));
    try std.testing.expectEqual(@as(usize, 32), @offsetOf(CheckpointExportResultV1, "digest"));
    try std.testing.expectEqual(@as(usize, 40), @offsetOf(SkillCatalogQueryV1, "workspace_epoch"));
    try std.testing.expectEqual(@as(usize, 56), @offsetOf(SkillCatalogQueryV1, "additional_sources"));
    try std.testing.expectEqual(@as(usize, 64), @offsetOf(SkillCatalogQueryV1, "additional_source_count"));
    try std.testing.expectEqual(@as(usize, 72), @offsetOf(SkillCatalogQueryV1, "default_user_source_priority"));
    try std.testing.expectEqual(@as(usize, 76), @offsetOf(SkillCatalogQueryV1, "default_workspace_source_priority"));
    try std.testing.expectEqual(@as(usize, 40), @offsetOf(SkillSourceV1, "priority"));
    try std.testing.expectEqual(@as(usize, 48), @offsetOf(SkillSourceV1, "skill_namespace"));
    try std.testing.expectEqual(@as(usize, 44), @offsetOf(SkillSourceV1, "reserved0"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(RunInputPartV1, "text"));
    try std.testing.expectEqual(@as(usize, 24), @offsetOf(RunInputPartV1, "media_type"));
    try std.testing.expectEqual(@as(usize, 40), @offsetOf(RunInputPartV1, "data"));
    try std.testing.expectEqual(@as(usize, 56), @offsetOf(RunInputPartV1, "reserved"));
    try std.testing.expectEqual(@as(usize, 56), @offsetOf(RunInputV1, "arguments_json"));
    try std.testing.expectEqual(@as(usize, 72), @offsetOf(RunInputV1, "parts"));
    try std.testing.expectEqual(@as(usize, 80), @offsetOf(RunInputV1, "part_count"));
    try std.testing.expectEqual(@as(usize, 88), @offsetOf(RunInputV1, "reserved"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(ApiV1, "abi_revision"));
    try std.testing.expectEqual(@as(usize, 16), @offsetOf(ApiV1, "buffer_release"));
    try std.testing.expectEqual(@as(usize, 24), @offsetOf(ApiV1, "runtime"));
    try std.testing.expectEqual(@as(usize, 32), @offsetOf(ApiV1, "session"));
    try std.testing.expectEqual(@as(usize, 40), @offsetOf(ApiV1, "session_control"));
    try std.testing.expectEqual(@as(usize, 48), @offsetOf(ApiV1, "skill"));
    try std.testing.expectEqual(@as(usize, 56), @offsetOf(ApiV1, "mcp"));
}

test "typed status and stop reason validate every public code" {
    const std = @import("std");
    inline for (std.meta.fields(Status)) |field| {
        const value: Status = @enumFromInt(field.value);
        try std.testing.expectEqual(value, try Status.fromCode(field.value));
    }
    inline for (std.meta.fields(StopReason)) |field| {
        const value: StopReason = @enumFromInt(field.value);
        try std.testing.expectEqual(value, try StopReason.fromCode(field.value));
    }
    try std.testing.expectEqual(Status.skill_catalog_invalid, try Status.fromCode(11));
    try std.testing.expectEqual(Status.skill_unavailable, try Status.fromCode(16));
    try std.testing.expectEqual(Status.stale_compact, try Status.fromCode(17));
    try std.testing.expectEqual(Status.invalid_mcp_selection, try Status.fromCode(25));
    try std.testing.expectError(error.UnknownStatus, Status.fromCode(26));
    try std.testing.expectEqual(Status.skill_catalog_incomplete, try Status.fromCode(27));
    try std.testing.expectEqual(Status.image_input_unsupported, try Status.fromCode(28));
    try std.testing.expectEqual(Status.image_input_capability_unknown, try Status.fromCode(29));
    try std.testing.expectEqual(Status.goal_conflict, try Status.fromCode(30));
    try std.testing.expectEqual(Status.message_position_out_of_range, try Status.fromCode(31));
    try std.testing.expectEqual(Status.not_user_message, try Status.fromCode(32));
    try std.testing.expectEqual(Status.message_position_compacted, try Status.fromCode(33));
    try std.testing.expectEqual(Status.config_conflict, try Status.fromCode(34));
    try std.testing.expectEqual(Status.checkpoint_superseded, try Status.fromCode(35));
    try std.testing.expectEqual(Status.transcript_format_unsupported, try Status.fromCode(36));
    try std.testing.expectEqual(Status.session_handoff_in_progress, try Status.fromCode(37));
    try std.testing.expectError(error.UnknownStatus, Status.fromCode(38));
    try std.testing.expectError(error.UnknownStatus, Status.fromCode(std.math.maxInt(u32)));
    try std.testing.expectError(error.UnknownStopReason, StopReason.fromCode(0));
    try std.testing.expectEqual(StopReason.checkpoint_resource_limit, try StopReason.fromCode(8));
    try std.testing.expectEqual(StopReason.budget, try StopReason.fromCode(9));
    try std.testing.expectEqual(StopReason.backgrounded, try StopReason.fromCode(10));
    try std.testing.expectError(error.UnknownStopReason, StopReason.fromCode(11));
    try std.testing.expectError(error.UnknownStopReason, StopReason.fromCode(std.math.maxInt(u32)));
}

test "typed provider kind validates every public code" {
    const std = @import("std");
    inline for (std.meta.fields(ProviderKind)) |field| {
        const value: ProviderKind = @enumFromInt(field.value);
        try std.testing.expectEqual(value, try ProviderKind.fromCode(field.value));
    }
    try std.testing.expectError(error.UnknownProviderKind, ProviderKind.fromCode(0));
    try std.testing.expectError(error.UnknownProviderKind, ProviderKind.fromCode(5));
    try std.testing.expectError(
        error.UnknownProviderKind,
        ProviderKind.fromCode(std.math.maxInt(u32)),
    );
}

test "permission mode names parse to their codes" {
    const std = @import("std");
    try std.testing.expectEqual(PermissionMode.default, PermissionMode.parseName("default").?);
    try std.testing.expectEqual(PermissionMode.accept_edits, PermissionMode.parseName("accept-edits").?);
    try std.testing.expectEqual(PermissionMode.full_access, PermissionMode.parseName("bypass").?);
    try std.testing.expectEqual(PermissionMode.default, PermissionMode.parseName("prompt").?);
    try std.testing.expect(PermissionMode.parseName("plan") == null);
    try std.testing.expect(PermissionMode.parseName("") == null);
    try std.testing.expectEqualStrings("bypassPermissions", PermissionMode.full_access.canonicalName());
    try std.testing.expectEqual(@as(u32, PERMISSION_DONT_ASK), @intFromEnum(PermissionMode.fromCode(4).?));
    try std.testing.expect(PermissionMode.fromCode(0) == null);
}

test "the revision and the MCP wire codes are the ones the header names" {
    const std = @import("std");
    try std.testing.expectEqual(@as(u32, 40), ABI_REVISION);
    try std.testing.expectEqual(@as(u32, 1), MCP_NEGOTIATION_AUTO);
    try std.testing.expectEqual(@as(u32, 2), MCP_NEGOTIATION_MODERN_ONLY);
    try std.testing.expectEqual(@as(u32, 3), MCP_NEGOTIATION_LEGACY_ONLY);
    try std.testing.expectEqual(@as(u32, 4), MCP_NEGOTIATION_LEGACY_2025_06_ONLY);
    try std.testing.expectEqual(@as(u32, 1), MCP_ERA_2026_07_28);
    try std.testing.expectEqual(@as(u32, 2), MCP_ERA_2025_11_25);
    try std.testing.expectEqual(@as(u32, 3), MCP_ERA_2025_06_18);
    try std.testing.expectEqual(@as(u32, 1), MCP_APPLY_APPLIED);
    try std.testing.expectEqual(@as(u32, 2), MCP_APPLY_SUPERSEDED);
    try std.testing.expectEqual(@as(u32, 3), MCP_APPLY_REJECTED);
}
