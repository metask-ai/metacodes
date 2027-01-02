"""ctypes projection of the AgentCore C ABI (sdk/metask/agentcore.h).

Only the slice the high-level API uses is declared. Every struct mirrors the
header field for field; the library rejects a wrong ``struct_size`` with
INVALID_ARGUMENT, so a layout drift fails loudly instead of corrupting memory.
The Revision this module speaks is pinned in ``ABI_REVISION``; discovery
refuses any other library.
"""

from __future__ import annotations

import ctypes
import json
import os
import sys
from pathlib import Path
from typing import Any, Dict, List, Optional, TypedDict, cast

ABI_V1 = 1
ABI_V1_EXTENSIONS = 0x00010001
ABI_REVISION = 40
AUTO_TITLE_DEFAULT = 0
AUTO_TITLE_ON = 1
AUTO_TITLE_OFF = 2
SYNC_GATE_OFF = 0
SYNC_GATE_ON = 1

# Status codes (METASK_AGENTCORE_STATUS_*).
STATUS_NAMES = {
    0: "OK",
    1: "INVALID_ARGUMENT",
    2: "OUT_OF_MEMORY",
    3: "BUSY",
    4: "STALE_RUN",
    5: "TOO_LATE",
    6: "INVALID_STATE",
    7: "CORE_ERROR",
    8: "CALLBACK_FAILED",
    9: "INTERNAL_ERROR",
    10: "RESOURCE_LIMIT",
    11: "SKILL_CATALOG_INVALID",
    12: "STALE_CATALOG",
    13: "SKILL_NOT_FOUND",
    14: "INVALID_SKILL_ARGUMENTS",
    15: "SKILL_POLICY_VIOLATION",
    16: "SKILL_UNAVAILABLE",
    17: "STALE_COMPACT",
    18: "CHECKPOINT_BUDGET_REQUIRED",
    19: "CHECKPOINT_CORRUPT",
    20: "CHECKPOINT_UNSUPPORTED",
    21: "CHECKPOINT_INCOMPATIBLE",
    22: "CHECKPOINT_IO",
    23: "LOGICAL_SESSION_CONFLICT",
    24: "MCP_NOT_REFRESHED",
    25: "INVALID_MCP_SELECTION",
    27: "SKILL_CATALOG_INCOMPLETE",
    28: "IMAGE_INPUT_UNSUPPORTED",
    29: "IMAGE_INPUT_CAPABILITY_UNKNOWN",
    30: "GOAL_CONFLICT",
    31: "MESSAGE_POSITION_OUT_OF_RANGE",
    32: "NOT_USER_MESSAGE",
    33: "MESSAGE_POSITION_COMPACTED",
    34: "CONFIG_CONFLICT",
    35: "CHECKPOINT_SUPERSEDED",
    36: "TRANSCRIPT_FORMAT_UNSUPPORTED",
    37: "SESSION_HANDOFF_IN_PROGRESS",
}
STATUS_OK = 0
STATUS_CALLBACK_FAILED = 8

PROVIDERS = {"anthropic": 1, "openai": 2, "gemini": 3, "bedrock": 4}
PROTOCOL_DEFAULT = 0
OPENAI_PROTOCOL_RESPONSES = 1
CAPABILITY_SUPPORTED = 1
CAPABILITY_UNSUPPORTED = 2
MAX_MODEL_CAPABILITIES = 256
PERMISSION_MODE_NAMES = {
    1: "default",
    2: "acceptEdits",
    3: "auto",
    4: "dontAsk",
    5: "bypassPermissions",
}
PERMISSION_MODES = {
    "default": 1,
    "acceptEdits": 2,
    "auto": 3,
    "dontAsk": 4,
    "bypassPermissions": 5,
    "accept_edits": 2,
    "dont_ask": 4,
    "bypass_permissions": 5,
    "prompt": 1,
    "bypass": 5,
    "full_access": 5,
}


def permission_mode_code(name: str) -> Optional[int]:
    if len(name) > 32:
        return None
    return PERMISSION_MODES.get(name, PERMISSION_MODES.get(name.replace("-", "_")))


SHELL_POLICIES = {"disabled": 1, "sandboxed": 2, "unrestricted": 3}
LOG_LEVEL_FROM_ENVIRONMENT = 0
LOG_LEVEL_DEBUG = 1
LOG_LEVEL_INFO = 2
LOG_LEVEL_WARN = 3
LOG_LEVEL_ERROR = 4
LOG_STDERR_ALLOWED = 0
LOG_STDERR_SUPPRESSED = 1
INSTALL_LAYOUT_DEVELOPMENT = 0
INSTALL_LAYOUT_RELEASE = 1
SIGNAL_POLICY_DEFAULT = 0
SIGNAL_POLICY_SIGPIPE_IGNORED = 1
RUN_CONTROL_RECORD_ABANDONED = 1
RUN_CONTROL_ENFORCE_PROJECT_RULES = 2
TELEMETRY_OFF = 0
TELEMETRY_ON = 1
PREVIEW_EXECUTE_CODE = 1 << 0
PREVIEW_TEAMWORK = 1 << 1
PREVIEW_COMMENT_GUARD = 1 << 2
PREVIEW_BACKGROUND_WATCHDOG = 1 << 3
PREVIEW_MONITOR_EVENTS = 1 << 4
PREVIEW_TASK_EVIDENCE = 1 << 5
PREVIEW_TASK_VERIFICATION = 1 << 6
PREVIEW_ALL = (
    PREVIEW_EXECUTE_CODE
    | PREVIEW_TEAMWORK
    | PREVIEW_COMMENT_GUARD
    | PREVIEW_BACKGROUND_WATCHDOG
    | PREVIEW_MONITOR_EVENTS
    | PREVIEW_TASK_EVIDENCE
    | PREVIEW_TASK_VERIFICATION
)
MAX_MODEL_PRICES = 256
ABORT_USER_REQUEST = 1
STOP_REASONS = {
    1: "end_turn",
    2: "max_turns",
    3: "aborted",
    4: "tool_error",
    5: "api_error",
    6: "tool_loop",
    7: "checkpoint_budget_exhausted",
    8: "checkpoint_resource_limit",
    9: "budget",
    10: "backgrounded",
}
TRANSCRIPT_OUTCOMES = {
    0: "none",
    1: "written",
    2: "failed",
}
TRANSCRIPT_ERRORS = {
    0: None,
    1: "permission_denied",
    2: "no_space",
    3: "path_not_found",
    4: "path_too_long",
    5: "lock_busy",
    6: "out_of_memory",
    7: "io_error",
    8: "unsupported_format",
}
RUN_INPUT_TEXT = 1
CALLBACK_FLAG_DIAGNOSTIC_EVENTS = 1
CALLBACK_FLAG_EXTENDED_EVENTS = 2
CALLBACK_FLAG_BACKGROUND_HOST_TOOLS = 4
CALLBACK_FLAGS_ALL = 7

EVENT_CONTINUE = 0
EVENT_FATAL = 1
UI_ANSWERED = 0
UI_UNAVAILABLE = 1
HOST_OK = 0
HOST_FAILED = 1
MAX_TURNS = 1000
# Revision 28: RunOptions.stream_retry_budget runs from 0 to this.
MAX_STREAM_RETRY_BUDGET = 8

BUILTIN_TOOLS = (
    "ExecuteCode",
    "Read",
    "Write",
    "Edit",
    "Glob",
    "Grep",
    "Bash",
    "BashOutput",
    "KillShell",
    "WebSearch",
    "WebFetch",
    "AskUserQuestion",
    "ListMcpResourcesTool",
    "EnterWorktree",
    "ExitWorktree",
    "ToolSearch",
    "CallTool",
    "ReadMcpResourceTool",
    "Agent", "Task", "TaskBatch",
    "TaskCreate",
    "TaskUpdate",
    "TaskList",
    "TaskGet",
    "TaskStop",
)


class BytesView(ctypes.Structure):
    _fields_ = [("ptr", ctypes.c_void_p), ("len", ctypes.c_uint64)]


class OwnedBytes(ctypes.Structure):
    _fields_ = [("ptr", ctypes.c_void_p), ("len", ctypes.c_uint64)]


class RunContext(ctypes.Structure):
    _fields_ = [
        ("struct_size", ctypes.c_uint32),
        ("reserved0", ctypes.c_uint32),
        ("session", ctypes.c_void_p),
        ("run_id", ctypes.c_uint64),
        ("session_id", BytesView),
        ("job_id", BytesView),
    ]


HostExecuteFn = ctypes.CFUNCTYPE(
    ctypes.c_uint32,
    ctypes.c_void_p,
    ctypes.POINTER(RunContext),
    BytesView,
    ctypes.POINTER(OwnedBytes),
)
HostReleaseFn = ctypes.CFUNCTYPE(None, ctypes.c_void_p, ctypes.POINTER(OwnedBytes))


class HostTool(ctypes.Structure):
    _fields_ = [
        ("struct_size", ctypes.c_uint32),
        ("reserved0", ctypes.c_uint32),
        ("ctx", ctypes.c_void_p),
        ("name", BytesView),
        ("description", BytesView),
        ("input_schema_json", BytesView),
        ("execute", HostExecuteFn),
        ("release_result", HostReleaseFn),
        ("reserved", ctypes.c_uint64 * 2),
    ]


class ModelPrice(ctypes.Structure):
    _fields_ = [
        ("struct_size", ctypes.c_uint32),
        ("reserved0", ctypes.c_uint32),
        ("model", BytesView),
        ("input_per_mtok", ctypes.c_double),
        ("output_per_mtok", ctypes.c_double),
        ("cache_read_per_mtok", ctypes.c_double),
        ("cache_write_per_mtok", ctypes.c_double),
        ("reserved", ctypes.c_uint64 * 2),
    ]


class RuntimeSettings(ctypes.Structure):
    _fields_ = [
        ("struct_size", ctypes.c_uint32),
        ("log_level_code", ctypes.c_uint32),
        ("log_modules", BytesView),
        ("log_file", BytesView),
        ("state_dir", BytesView),
        ("model_prices", ctypes.POINTER(ModelPrice)),
        ("model_price_count", ctypes.c_uint64),
        ("log_stderr_code", ctypes.c_uint32),
        ("install_layout_code", ctypes.c_uint32),
        ("signal_policy_code", ctypes.c_uint32),
        ("telemetry_code", ctypes.c_uint32),
        ("kg_service_executable", BytesView),
        ("writer_product", BytesView),
        ("sessions_dir", BytesView),
    ]


class RuntimeConfig(ctypes.Structure):
    _fields_ = [
        ("struct_size", ctypes.c_uint32),
        ("reserved0", ctypes.c_uint32),
        ("builtin_tools", ctypes.POINTER(BytesView)),
        ("builtin_tool_count", ctypes.c_uint64),
        ("host_tools", ctypes.POINTER(HostTool)),
        ("host_tool_count", ctypes.c_uint64),
        ("mcp_servers", ctypes.c_void_p),
        ("mcp_server_count", ctypes.c_uint64),
        ("mcp_catalog_limits", ctypes.c_void_p),
        ("enable_teams", ctypes.c_uint64),
        ("preview", ctypes.c_uint64),
        ("progress_updates", ctypes.c_uint64),
        ("settings", ctypes.POINTER(RuntimeSettings)),
    ]


OnEventFn = ctypes.CFUNCTYPE(
    ctypes.c_uint32, ctypes.c_void_p, ctypes.POINTER(RunContext), BytesView
)
OnUiRequestFn = ctypes.CFUNCTYPE(
    ctypes.c_uint32,
    ctypes.c_void_p,
    ctypes.POINTER(RunContext),
    BytesView,
    ctypes.POINTER(OwnedBytes),
)
ReleaseResponseFn = ctypes.CFUNCTYPE(None, ctypes.c_void_p, ctypes.POINTER(OwnedBytes))
OnPendingInputFn = ctypes.CFUNCTYPE(ctypes.c_uint32, ctypes.c_void_p, ctypes.POINTER(RunContext))
RUN_INPUT_CONTINUE_HISTORY = 5


class SessionCallbacks(ctypes.Structure):
    _fields_ = [
        ("struct_size", ctypes.c_uint32),
        ("reserved0", ctypes.c_uint32),
        ("ctx", ctypes.c_void_p),
        ("on_event", OnEventFn),
        ("on_ui_request", OnUiRequestFn),
        ("release_response", ReleaseResponseFn),
        ("reserved", ctypes.c_uint64 * 4),
        ("flags", ctypes.c_uint64),
        ("on_pending_input", OnPendingInputFn),
    ]


class PermissionRuleSet(ctypes.Structure):
    _fields_ = [
        ("struct_size", ctypes.c_uint32),
        ("reserved0", ctypes.c_uint32),
        ("allow", ctypes.POINTER(BytesView)),
        ("allow_count", ctypes.c_uint64),
        ("ask", ctypes.POINTER(BytesView)),
        ("ask_count", ctypes.c_uint64),
        ("deny", ctypes.POINTER(BytesView)),
        ("deny_count", ctypes.c_uint64),
        ("reserved", ctypes.c_uint64 * 4),
    ]


class ModelProfile(ctypes.Structure):
    _fields_ = [
        ("struct_size", ctypes.c_uint32),
        ("reserved0", ctypes.c_uint32),
        ("max_input_tokens", ctypes.c_uint64),
        ("max_tokens", ctypes.c_uint64),
        ("reserved", ctypes.c_uint64 * 6),
    ]


class ModelCapability(ctypes.Structure):
    _fields_ = [
        ("struct_size", ctypes.c_uint32),
        ("image_input_code", ctypes.c_uint32),
        ("model", BytesView),
        ("profile", ctypes.POINTER(ModelProfile)),
        ("reserved1", ctypes.c_uint64),
    ]


class SessionHostConfig(ctypes.Structure):
    _fields_ = [
        ("struct_size", ctypes.c_uint32),
        ("provider_kind_code", ctypes.c_uint32),
        ("permission_mode_code", ctypes.c_uint32),
        ("shell_policy_code", ctypes.c_uint32),
        ("api_key", BytesView),
        ("base_url", BytesView),
        ("workspace_root", BytesView),
        ("workspace_home", BytesView),
        ("allowed_tools", ctypes.POINTER(BytesView)),
        ("allowed_tool_count", ctypes.c_uint64),
        ("skill_catalog", ctypes.c_void_p),
        ("skill_policy", ctypes.c_void_p),
        ("permission_rules", ctypes.POINTER(PermissionRuleSet)),
        ("mcp_selection", ctypes.c_void_p),
        ("durable_budget", ctypes.c_void_p),
        ("run_journal_mode_code", ctypes.c_uint32),
        ("protocol_kind_code", ctypes.c_uint32),
        ("model_capabilities", ctypes.POINTER(ModelCapability)),
        ("model_capability_count", ctypes.c_uint64),
        ("team", ctypes.c_void_p),
    ]


class SessionCreateConfig(ctypes.Structure):
    _fields_ = [
        ("struct_size", ctypes.c_uint32),
        ("reserved0", ctypes.c_uint32),
        ("host", ctypes.POINTER(SessionHostConfig)),
        ("model", BytesView),
        ("prompt_profile", ctypes.c_void_p),
        ("persist_transcript", ctypes.c_uint32),
        ("run_control_flags", ctypes.c_uint32),
        ("saved_session_id", BytesView),
        ("new_session_id", BytesView),
        ("auto_title_code", ctypes.c_uint32),
        ("sync_gate_code", ctypes.c_uint32),
    ]


class SessionInitializeConfig(ctypes.Structure):
    _fields_ = [
        ("struct_size", ctypes.c_uint32),
        ("reserved0", ctypes.c_uint32),
        ("create_config", ctypes.POINTER(SessionCreateConfig)),
        ("restore_config", ctypes.c_void_p),
        ("initial_goal_json", BytesView),
        ("restore_transcript", ctypes.c_uint32),
        ("sync_gate_code", ctypes.c_uint32),
    ]


class RunInputPart(ctypes.Structure):
    _fields_ = [
        ("struct_size", ctypes.c_uint32),
        ("kind_code", ctypes.c_uint32),
        ("text", BytesView),
        ("media_type", BytesView),
        ("data", BytesView),
        ("reserved", ctypes.c_uint64 * 2),
    ]


class RunInput(ctypes.Structure):
    _fields_ = [
        ("struct_size", ctypes.c_uint32),
        ("kind_code", ctypes.c_uint32),
        ("text", BytesView),
        ("skill_id", BytesView),
        ("catalog_revision", BytesView),
        ("arguments_json", BytesView),
        ("parts", ctypes.c_void_p),
        ("part_count", ctypes.c_uint64),
        ("reserved", ctypes.c_uint64 * 2),
    ]


class RunOptions(ctypes.Structure):
    _fields_ = [
        ("struct_size", ctypes.c_uint32),
        ("max_turns", ctypes.c_uint32),
        ("context_blocks", ctypes.c_void_p),
        ("context_block_count", ctypes.c_uint64),
        ("time_context_code", ctypes.c_uint32),
        ("utc_offset_minutes", ctypes.c_int32),
        ("stream_retry_budget", ctypes.c_uint32),
        ("reserved0", ctypes.c_uint32),
    ]


class RunResult(ctypes.Structure):
    _fields_ = [
        ("struct_size", ctypes.c_uint32),
        ("stop_reason_code", ctypes.c_uint32),
        ("turns", ctypes.c_uint32),
        ("tool_calls", ctypes.c_uint32),
        ("checkpoint_outcome_code", ctypes.c_uint32),
        ("result_flags", ctypes.c_uint32),
        ("durable_usage_bytes", ctypes.c_uint64),
        ("required_checkpoint_bytes", ctypes.c_uint64),
        ("input_accepted_count", ctypes.c_uint32),
        ("input_adopted_count", ctypes.c_uint32),
        ("transcript_outcome_code", ctypes.c_uint32),
        ("transcript_error_code", ctypes.c_uint32),
        ("reserved", ctypes.c_uint64 * 2),
    ]


class SubmittedInput(ctypes.Structure):
    _fields_ = [
        ("struct_size", ctypes.c_uint32),
        ("reserved0", ctypes.c_uint32),
        ("input_id", ctypes.c_uint64),
        ("text", BytesView),
        ("reserved", ctypes.c_uint64 * 2),
    ]


class InputReceipt(ctypes.Structure):
    _fields_ = [
        ("struct_size", ctypes.c_uint32),
        ("sequence", ctypes.c_uint32),
        ("reserved", ctypes.c_uint64 * 2),
    ]


_P = ctypes.c_void_p
_DIAG = ctypes.POINTER(OwnedBytes)

RuntimeCreateFn = ctypes.CFUNCTYPE(
    ctypes.c_uint32,
    ctypes.POINTER(RuntimeConfig),
    _P,
    ctypes.POINTER(ctypes.c_void_p),
    _DIAG,
)
RuntimeDestroyFn = ctypes.CFUNCTYPE(ctypes.c_uint32, _P, _DIAG)
SessionCreateFn = ctypes.CFUNCTYPE(
    ctypes.c_uint32,
    _P,
    ctypes.POINTER(SessionCreateConfig),
    ctypes.POINTER(SessionCallbacks),
    ctypes.POINTER(ctypes.c_void_p),
    _DIAG,
)
SessionDestroyFn = ctypes.CFUNCTYPE(ctypes.c_uint32, _P, _DIAG)
SessionStopBackgroundFn = ctypes.CFUNCTYPE(ctypes.c_uint32, _P, _DIAG)
SessionPollEventsFn = ctypes.CFUNCTYPE(ctypes.c_uint32, _P, _DIAG)
SessionAppendInputFn = ctypes.CFUNCTYPE(ctypes.c_uint32, _P, ctypes.POINTER(RunInput), _DIAG)
SessionJsonRequestFn = ctypes.CFUNCTYPE(ctypes.c_uint32, _P, BytesView, _DIAG, _DIAG)
SessionRunInputFn = ctypes.CFUNCTYPE(
    ctypes.c_uint32,
    _P,
    ctypes.c_uint64,
    ctypes.POINTER(RunInput),
    ctypes.POINTER(RunOptions),
    ctypes.POINTER(RunResult),
    _DIAG,
)
SessionAbortFn = ctypes.CFUNCTYPE(ctypes.c_uint32, _P, ctypes.c_uint64, ctypes.c_uint32, _DIAG)
SessionSubmitInputFn = ctypes.CFUNCTYPE(
    ctypes.c_uint32,
    _P,
    ctypes.c_uint64,
    ctypes.POINTER(SubmittedInput),
    ctypes.POINTER(InputReceipt),
    _DIAG,
)
SessionUpdateCredentialFn = ctypes.CFUNCTYPE(ctypes.c_uint32, _P, BytesView, _DIAG)
SessionDescribeFn = ctypes.CFUNCTYPE(ctypes.c_uint32, _P, ctypes.POINTER(OwnedBytes), _DIAG)
JsonRequestFn = ctypes.CFUNCTYPE(ctypes.c_uint32, _P, BytesView, ctypes.POINTER(OwnedBytes), _DIAG)
SessionJsonRequestFn = JsonRequestFn
SessionInitializeFn = ctypes.CFUNCTYPE(
    ctypes.c_uint32, _P, ctypes.POINTER(SessionInitializeConfig),
    ctypes.POINTER(SessionCallbacks), ctypes.POINTER(_P), _DIAG, _DIAG,
)
SessionSetModelFn = ctypes.CFUNCTYPE(ctypes.c_uint32, _P, BytesView, _DIAG)
SessionUpdateRulesFn = ctypes.CFUNCTYPE(
    ctypes.c_uint32, _P, ctypes.POINTER(PermissionRuleSet), _DIAG
)
SessionUpdateModeFn = ctypes.CFUNCTYPE(ctypes.c_uint32, _P, ctypes.c_uint32, _DIAG)
SessionRewindFn = ctypes.CFUNCTYPE(ctypes.c_uint32, _P, ctypes.c_uint64, _DIAG)
BufferReleaseFn = ctypes.CFUNCTYPE(None, ctypes.POINTER(OwnedBytes))
ProcessSpawnLockFn = ctypes.CFUNCTYPE(None)


class RuntimeApi(ctypes.Structure):
    _fields_ = [
        ("struct_size", ctypes.c_uint32),
        ("reserved0", ctypes.c_uint32),
        ("create", RuntimeCreateFn),
        ("destroy", RuntimeDestroyFn),
        ("lock_process_spawn", ProcessSpawnLockFn),
        ("unlock_process_spawn", ProcessSpawnLockFn),
        ("describe_directories", JsonRequestFn),
    ]


REQUEST_GATE_DENY = 0
REQUEST_GATE_ALLOW = 1
REQUEST_GATE_FAILED = 2


class RequestBound(ctypes.Structure):
    _fields_ = [("struct_size", ctypes.c_uint32), ("reserved0", ctypes.c_uint32),
                ("max_input_tokens", ctypes.c_uint64), ("max_output_tokens", ctypes.c_uint64)]


OnRequestGateFn = ctypes.CFUNCTYPE(ctypes.c_uint32, _P, ctypes.POINTER(RunContext), ctypes.POINTER(RequestBound))
ConstraintRetainFn = ctypes.CFUNCTYPE(ctypes.c_uint32, _P)
ConstraintReleaseFn = ctypes.CFUNCTYPE(None, _P)


class RunConstraints(ctypes.Structure):
    _fields_ = [("struct_size", ctypes.c_uint32), ("reserved0", ctypes.c_uint32),
                ("policy_json", BytesView), ("ctx", _P), ("on_request", OnRequestGateFn),
                ("retain", ConstraintRetainFn), ("release", ConstraintReleaseFn),
                ("reserved", ctypes.c_uint64 * 2)]


SessionRunInputConstrainedFn = ctypes.CFUNCTYPE(ctypes.c_uint32, _P, ctypes.c_uint64,
    ctypes.POINTER(RunInput), ctypes.POINTER(RunOptions), ctypes.POINTER(RunConstraints),
    ctypes.POINTER(RunResult), _DIAG)
SessionAbortShellFn = ctypes.CFUNCTYPE(ctypes.c_uint32, _P, ctypes.c_uint64, _DIAG)


class SessionApi(ctypes.Structure):
    _fields_ = [
        ("struct_size", ctypes.c_uint32),
        ("reserved0", ctypes.c_uint32),
        ("create", SessionCreateFn),
        ("destroy", SessionDestroyFn),
        ("run_input", SessionRunInputFn),
        ("abort", SessionAbortFn),
        ("submit_input", SessionSubmitInputFn),
        ("update_credential", SessionUpdateCredentialFn),
        ("run_shell", ctypes.c_void_p),
        ("request_background", ctypes.c_void_p),
        ("run_input_constrained", SessionRunInputConstrainedFn),
        ("abort_shell", SessionAbortShellFn),
    ]


class SessionControlApi(ctypes.Structure):
    _fields_ = [
        ("struct_size", ctypes.c_uint32),
        ("reserved0", ctypes.c_uint32),
        ("restore", ctypes.c_void_p),
        ("describe", SessionDescribeFn),
        ("set_model", SessionSetModelFn),
        ("update_permission_rules", SessionUpdateRulesFn),
        ("compact", ctypes.c_void_p),
        ("abort_compact", ctypes.c_void_p),
        ("export_checkpoint", ctypes.c_void_p),
        ("set_prompt_profile", ctypes.c_void_p),
        ("update_permission_mode", SessionUpdateModeFn),
        ("rewind_to_user_message", SessionRewindFn),
        ("set_run_policy", SessionJsonRequestFn),
        ("reload_hooks", ctypes.c_void_p),
        ("set_reasoning_effort", ctypes.c_void_p),
        ("set_route", SessionJsonRequestFn),
        ("set_additional_directories", ctypes.c_void_p),
        ("poll_events", SessionPollEventsFn),
        ("append_input", SessionAppendInputFn),
        ("initialize", SessionInitializeFn),
        ("export_state", ctypes.c_void_p),
        ("rollback_for_retry", ctypes.c_void_p),
        ("export_increment", ctypes.c_void_p),
        ("rename_session", SessionJsonRequestFn),
        ("handoff", SessionJsonRequestFn),
    ]


def _slot_table(name: str, slots: int) -> type:
    fields = [("struct_size", ctypes.c_uint32), ("reserved0", ctypes.c_uint32)]
    fields += [("slot%d" % index, ctypes.c_void_p) for index in range(slots)]
    return type(name, (ctypes.Structure,), {"_fields_": fields})


class JobsApi(ctypes.Structure):
    _fields_ = [
        ("struct_size", ctypes.c_uint32),
        ("reserved0", ctypes.c_uint32),
        ("list", SessionJsonRequestFn),
        ("describe", ctypes.c_void_p),
        ("cancel", ctypes.c_void_p),
        ("take_due", ctypes.c_void_p),
        ("list_tasks", SessionJsonRequestFn),
        ("stop_all", SessionStopBackgroundFn),
    ]


# Tables this module does not call; they are validated for size and non-null
# slots exactly like the header's metask_agentcore_api_v1_is_compatible.
SkillApi = _slot_table("SkillApi", 4)
class McpApi(ctypes.Structure):
    _fields_ = [
        ("struct_size", ctypes.c_uint32),
        ("reserved0", ctypes.c_uint32),
        ("apply_configuration", ctypes.c_void_p),
        ("refresh", ctypes.c_void_p),
        ("describe", SessionDescribeFn),
        ("update_selection", ctypes.c_void_p),
        ("list_configuration", ctypes.c_void_p),
        ("edit_configuration", ctypes.c_void_p),
        ("begin_login", ctypes.c_void_p),
        ("poll_login", ctypes.c_void_p),
        ("submit_login_input", ctypes.c_void_p),
        ("cancel_login", ctypes.c_void_p),
        ("release_login", ctypes.c_void_p),
        ("logout", ctypes.c_void_p),
        ("connect_configured", JsonRequestFn),
    ]
GoalApi = _slot_table("GoalApi", 4)
TeamApi = _slot_table("TeamApi", 5)
AuthApi = _slot_table("AuthApi", 9)
ProviderApi = _slot_table("ProviderApi", 6)
ModelsApi = _slot_table("ModelsApi", 4)
AgentsApi = _slot_table("AgentsApi", 1)
class TranscriptApi(ctypes.Structure):
    _fields_ = [
        ("struct_size", ctypes.c_uint32),
        ("reserved0", ctypes.c_uint32),
        ("list_sessions", JsonRequestFn),
        ("read_messages", JsonRequestFn),
        ("resolve_session_id", JsonRequestFn),
        ("import_session", JsonRequestFn),
        ("delete_session", JsonRequestFn),
        ("export_session", JsonRequestFn),
        ("rename_session", JsonRequestFn),
        ("set_archived", JsonRequestFn),
        ("migrate_sessions", JsonRequestFn),
        ("session_occupancy", JsonRequestFn),
        ("request_handoff", JsonRequestFn),
        ("import_progress", JsonRequestFn),
    ]
KgApi = _slot_table("KgApi", 3)


class TeamworkApi(ctypes.Structure):
    _fields_ = [
        ("struct_size", ctypes.c_uint32),
        ("reserved0", ctypes.c_uint32),
        ("snapshot", JsonRequestFn),
        ("prepare", SessionJsonRequestFn),
        ("interview", SessionJsonRequestFn),
        ("start", SessionJsonRequestFn),
        ("abort_interview", SessionJsonRequestFn),
    ]


class ApiV1(ctypes.Structure):
    _fields_ = [
        ("struct_size", ctypes.c_uint32),
        ("abi_version", ctypes.c_uint32),
        ("abi_revision", ctypes.c_uint32),
        ("reserved0", ctypes.c_uint32),
        ("buffer_release", BufferReleaseFn),
        ("runtime", ctypes.POINTER(RuntimeApi)),
        ("session", ctypes.POINTER(SessionApi)),
        ("session_control", ctypes.POINTER(SessionControlApi)),
        ("skill", ctypes.POINTER(SkillApi)),
        ("mcp", ctypes.POINTER(McpApi)),
        ("goal", ctypes.POINTER(GoalApi)),
        ("team", ctypes.POINTER(TeamApi)),
        ("auth", ctypes.POINTER(AuthApi)),
        ("provider", ctypes.POINTER(ProviderApi)),
        ("models", ctypes.POINTER(ModelsApi)),
        ("agents", ctypes.POINTER(AgentsApi)),
        ("transcript", ctypes.POINTER(TranscriptApi)),
        ("jobs", ctypes.POINTER(JobsApi)),
        ("kg", ctypes.POINTER(KgApi)),
        ("teamwork", ctypes.POINTER(TeamworkApi)),
    ]


def covers_slot(table, slot):
    return table.struct_size >= getattr(type(table), slot).offset + ctypes.sizeof(ctypes.c_void_p)


def optional_slot(table, slot):
    return (getattr(table, slot) or None) if covers_slot(table, slot) else None


assert ctypes.sizeof(ApiV1) == 144, "AgentCore root is 144 bytes"
assert ctypes.sizeof(SessionApi) == 88, "AgentCore Session table is 88 bytes"
assert SessionApi.run_input_constrained.offset == 72
assert SessionApi.abort_shell.offset == 80
assert ctypes.sizeof(RunConstraints) == 72
assert RunConstraints.on_request.offset == 32
assert ctypes.sizeof(RequestBound) == 24
assert ctypes.sizeof(SessionCreateConfig) == 88
assert SessionCreateConfig.auto_title_code.offset == 80
assert SessionCreateConfig.sync_gate_code.offset == 84
assert ctypes.sizeof(SessionControlApi) == 192, "AgentCore extended Session Control table is 192 bytes"
assert SessionControlApi.export_state.offset == 152
assert SessionControlApi.initialize.offset == 144
assert SessionControlApi.rename_session.offset == 176
assert SessionControlApi.handoff.offset == 184
assert ctypes.sizeof(SessionInitializeConfig) == 48
assert SessionInitializeConfig.initial_goal_json.offset == 24
assert SessionInitializeConfig.restore_transcript.offset == 40
assert SessionInitializeConfig.sync_gate_code.offset == 44
assert SessionControlApi.poll_events.offset == 128
assert ctypes.sizeof(SessionCallbacks) == 88
assert SessionCallbacks.on_pending_input.offset == 80
assert SessionControlApi.append_input.offset == 136
assert SessionCallbacks.flags.offset == 72
assert ctypes.sizeof(RunOptions) == 40, "AgentCore RunOptionsV1 is 40 bytes"
assert ctypes.sizeof(RunResult) == 72, "AgentCore RunResultV1 is 72 bytes"
assert RunResult.transcript_outcome_code.offset == 48
assert RunResult.transcript_error_code.offset == 52
assert ctypes.sizeof(TranscriptApi) == 104, "AgentCore TranscriptApiV1 is 104 bytes"
assert TranscriptApi.rename_session.offset == 56
assert TranscriptApi.set_archived.offset == 64
assert TranscriptApi.migrate_sessions.offset == 72
assert TranscriptApi.session_occupancy.offset == 80
assert TranscriptApi.request_handoff.offset == 88
assert TranscriptApi.import_progress.offset == 96
assert RuntimeApi.describe_directories.offset == 40


def _format_refusal_detail(refusal: Optional[dict]) -> str:
    if not isinstance(refusal, dict):
        return ""
    kind = refusal.get("error") or refusal.get("kind")
    if kind == "ambiguous_session":
        raw_candidates = refusal.get("candidates")
        if isinstance(raw_candidates, list) and raw_candidates:
            rendered = []
            for item in raw_candidates:
                if not isinstance(item, dict):
                    continue
                sid = item.get("session_id")
                if not sid:
                    continue
                label = item.get("display_label") or item.get("title") or ""
                reason = item.get("match_reason") or ""
                parts = [p for p in (label, reason) if p]
                rendered.append(f"{sid} ({', '.join(parts)})" if parts else str(sid))
            if rendered:
                extra = refusal.get("truncated_count")
                suffix = f" (+{extra} more)" if isinstance(extra, int) and extra > 0 else ""
                return "candidates: " + ", ".join(rendered) + suffix
    if kind == "no_matching_session":
        query = refusal.get("query")
        total = refusal.get("total")
        parts = []
        if query is not None:
            parts.append(f"query={query!r}")
        if total is not None:
            parts.append(f"total={total}")
        raw_candidates = refusal.get("candidates")
        if isinstance(raw_candidates, list) and raw_candidates:
            ids = [str(item.get("session_id")) for item in raw_candidates if isinstance(item, dict) and item.get("session_id")]
            if ids:
                parts.append("candidates: " + ", ".join(ids))
        if parts:
            return ", ".join(parts)
    return ""


class SessionCandidate(TypedDict):
    session_id: str
    display_label: str
    source: str
    match_reason: str
    title: str
    last_modified_ns: int
    writer_product: str
    creator_product: str


class AgentCoreError(RuntimeError):
    """An AgentCore call returned a non-OK status."""

    refusal: Optional[Dict[str, Any]]
    candidates: List[SessionCandidate]
    operation: str
    status: int
    status_name: str
    diagnostic: str

    def __init__(
        self, operation: str, status: int, diagnostic: str = "", refusal: Optional[Dict[str, Any]] = None
    ) -> None:
        self.refusal = refusal
        raw_candidates = refusal.get("candidates") if isinstance(refusal, dict) else None
        self.candidates = (
            cast(List[SessionCandidate], [dict(item) for item in raw_candidates if isinstance(item, dict)])
            if isinstance(raw_candidates, list)
            else []
        )
        self.operation = operation
        self.status = status
        self.status_name = STATUS_NAMES.get(status, "UNKNOWN_%d" % status)
        self.diagnostic = diagnostic
        message = "%s failed: %s" % (operation, self.status_name)
        if diagnostic:
            message += ": " + diagnostic
        refusal_detail = _format_refusal_detail(refusal)
        if refusal_detail:
            message += " (" + refusal_detail + ")"
        super().__init__(message)


def _library_file_name() -> str:
    if sys.platform == "darwin":
        return "libmetask_agentcore.dylib"
    if sys.platform == "win32":
        return "metask_agentcore.dll"
    return "libmetask_agentcore.so"


def candidate_library_paths(explicit: Optional[str] = None) -> list:
    """Where the shared library is looked for, in order."""
    name = _library_file_name()
    if explicit:
        return [Path(explicit)]
    paths = []
    env = os.environ.get("METACODES_AGENTCORE_LIB")
    if env:
        paths.append(Path(env))
    paths.append(Path(__file__).resolve().parent / "_lib" / name)
    sdk = os.environ.get("METACODES_AGENTCORE_SDK")
    if sdk:
        paths.append(Path(sdk) / "lib" / name)
    home = Path.home() / ".local" / "opt"
    paths.append(home / "metacodes" / "sdk" / "agentcore" / "lib" / name)
    paths.append(home / "metacodes-dev" / "sdk" / "agentcore" / "lib" / name)
    return paths


class Library:
    """A loaded, validated AgentCore shared library."""

    def __init__(self, path: Path) -> None:
        self.path = path
        self._dll = ctypes.CDLL(str(path))
        get_api = self._dll.metask_agentcore_get_api
        get_api.argtypes = [ctypes.c_uint32]
        get_api.restype = ctypes.c_void_p
        raw = get_api(ABI_V1_EXTENSIONS) or get_api(ABI_V1)
        if not raw:
            raise AgentCoreError("metask_agentcore_get_api", 1, "library returned no ABI v1 table")
        self.api = ctypes.cast(raw, ctypes.POINTER(ApiV1)).contents
        self._validate()

    def _validate(self) -> None:
        api = self.api
        problems = []
        if api.struct_size != ctypes.sizeof(ApiV1):
            problems.append("root struct_size %d" % api.struct_size)
        if api.abi_version != ABI_V1 or api.abi_revision != ABI_REVISION:
            problems.append(
                "ABI v%d revision %d (this package speaks v%d revision %d)"
                % (api.abi_version, api.abi_revision, ABI_V1, ABI_REVISION)
            )
        if not api.buffer_release:
            problems.append("null buffer_release")
        tables = (
            ("runtime", RuntimeApi),
            ("session", SessionApi),
            ("session_control", SessionControlApi),
            ("skill", SkillApi),
            ("mcp", McpApi),
            ("goal", GoalApi),
            ("team", TeamApi),
            ("auth", AuthApi),
            ("provider", ProviderApi),
            ("models", ModelsApi),
            ("agents", AgentsApi),
            ("transcript", TranscriptApi),
            ("jobs", JobsApi),
            ("kg", KgApi),
            ("teamwork", TeamworkApi),
        )
        prefixes = {"session": 72, "session_control": 144, "transcript": 96}
        for name, layout in tables:
            pointer = getattr(api, name)
            if not pointer:
                problems.append("null %s table" % name)
                continue
            table = pointer.contents
            compatible = table.struct_size == ctypes.sizeof(layout)
            if name in prefixes:
                compatible = table.struct_size >= prefixes[name] and table.struct_size % ctypes.alignment(layout) == 0
            if not compatible or table.reserved0 != 0:
                problems.append("%s table size %d" % (name, table.struct_size))
                continue
            for field, _ in layout._fields_[2:]:
                if name == "session" and field in ("run_input_constrained", "abort_shell"):
                    continue
                if name == "session_control" and field in ("initialize", "export_state", "rollback_for_retry", "export_increment"):
                    continue
                if name == "session_control" and field in ("rename_session", "handoff"):
                    if not covers_slot(table, field):
                        continue
                if name == "transcript" and field == "import_progress":
                    continue
                slot = getattr(table, field)
                if not slot:
                    problems.append("null %s.%s" % (name, field))
        if problems:
            raise AgentCoreError(
                "AgentCore discovery",
                1,
                "%s is not a compatible library: %s" % (self.path, "; ".join(problems)),
            )

    def take_diagnostic(self, diagnostic: OwnedBytes) -> str:
        """Read and release one library-owned diagnostic buffer."""
        if not diagnostic.ptr or diagnostic.len == 0:
            return ""
        try:
            return ctypes.string_at(diagnostic.ptr, diagnostic.len).decode("utf-8", "replace")
        finally:
            self.api.buffer_release(ctypes.byref(diagnostic))
            diagnostic.ptr = None
            diagnostic.len = 0

    def take_bytes(self, owned: OwnedBytes) -> bytes:
        """Copy and release one library-owned output buffer."""
        if not owned.ptr or owned.len == 0:
            return b""
        try:
            return ctypes.string_at(owned.ptr, owned.len)
        finally:
            self.api.buffer_release(ctypes.byref(owned))
            owned.ptr = None
            owned.len = 0

    def check(self, operation: str, status: int, diagnostic: OwnedBytes, refusal: bytes = b"") -> None:
        text = self.take_diagnostic(diagnostic)
        if status != STATUS_OK:
            raise AgentCoreError(operation, status, text, decode_refusal(refusal))


def decode_refusal(refusal: bytes) -> Optional[dict]:
    try:
        return json.loads(refusal.decode("utf-8")) if refusal else None
    except ValueError:
        return None


_loaded: Optional[Library] = None


def load(library: Optional[str] = None) -> Library:
    """Load the first library found by `candidate_library_paths`."""
    global _loaded
    if library is None and _loaded is not None:
        return _loaded
    tried = []
    for path in candidate_library_paths(library):
        if path.is_file():
            loaded = Library(path)
            if library is None:
                _loaded = loaded
            return loaded
        tried.append(str(path))
    raise FileNotFoundError(
        "AgentCore shared library not found. Install a wheel that bundles it, "
        "or set METACODES_AGENTCORE_LIB, or METACODES_AGENTCORE_SDK to an AgentCore bundle. "
        "A metacodes install keeps the SDK under <prefix>/sdk/agentcore only when it is installed with one, "
        "and an install or update without one removes it: install it again with "
        "scripts/install.sh --sdk <AgentCore bundle> (or --dev --with-sdk from a checkout), "
        "or install.ps1 -Sdk <AgentCore bundle> on Windows. Tried: "
        + ", ".join(tried)
    )


class ViewArena:
    """Keeps Python bytes alive while C borrows views of them."""

    def __init__(self) -> None:
        self._keep = []

    def view(self, value) -> BytesView:
        if value is None:
            return BytesView(None, 0)
        data = value.encode("utf-8") if isinstance(value, str) else bytes(value)
        if not data:
            return BytesView(None, 0)
        buffer = ctypes.create_string_buffer(data, len(data))
        self._keep.append(buffer)
        return BytesView(ctypes.cast(buffer, ctypes.c_void_p), len(data))

    def views(self, values):
        items = list(values or ())
        if not items:
            return None, 0
        array = (BytesView * len(items))(*[self.view(item) for item in items])
        self._keep.append(array)
        return array, len(items)

    def keep(self, value):
        self._keep.append(value)
        return value


def view_bytes(view: BytesView) -> bytes:
    if not view.ptr or view.len == 0:
        return b""
    return ctypes.string_at(view.ptr, view.len)
