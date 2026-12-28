#ifndef METASK_AGENTCORE_H
#define METASK_AGENTCORE_H

#include <stddef.h>
#include <stdint.h>

#if !defined(UINTPTR_MAX) || !defined(UINT64_MAX) || UINTPTR_MAX != UINT64_MAX
#error "AgentCore ABI v1 requires a 64-bit pointer ABI"
#endif

#ifdef __cplusplus
extern "C" {
#endif

/* sdk/zig/types.zig is the normative fixed-layout schema. This header is its
 * Revision 40 C projection; sdk/rust/src/raw.rs is generated from this file.
 * AgentCore ABI v1 remains experimental. Consumers pin an exact bundle and
 * must validate the exact root and mandatory child-table layouts together. */
#define METASK_AGENTCORE_ABI_V1 1u
#define METASK_AGENTCORE_ABI_V1_EXTENSIONS 0x00010001u
#define METASK_AGENTCORE_ABI_REVISION 40u

#define METASK_AGENTCORE_STATUS_OK 0u
#define METASK_AGENTCORE_STATUS_INVALID_ARGUMENT 1u
#define METASK_AGENTCORE_STATUS_OUT_OF_MEMORY 2u
#define METASK_AGENTCORE_STATUS_BUSY 3u
#define METASK_AGENTCORE_STATUS_STALE_RUN 4u
#define METASK_AGENTCORE_STATUS_TOO_LATE 5u
#define METASK_AGENTCORE_STATUS_INVALID_STATE 6u
#define METASK_AGENTCORE_STATUS_CORE_ERROR 7u
#define METASK_AGENTCORE_STATUS_CALLBACK_FAILED 8u
#define METASK_AGENTCORE_STATUS_INTERNAL_ERROR 9u
#define METASK_AGENTCORE_STATUS_RESOURCE_LIMIT 10u
#define METASK_AGENTCORE_STATUS_SKILL_CATALOG_INVALID 11u
#define METASK_AGENTCORE_STATUS_STALE_CATALOG 12u
#define METASK_AGENTCORE_STATUS_SKILL_NOT_FOUND 13u
#define METASK_AGENTCORE_STATUS_INVALID_SKILL_ARGUMENTS 14u
#define METASK_AGENTCORE_STATUS_SKILL_POLICY_VIOLATION 15u
#define METASK_AGENTCORE_STATUS_SKILL_UNAVAILABLE 16u
#define METASK_AGENTCORE_STATUS_STALE_COMPACT 17u
#define METASK_AGENTCORE_STATUS_CHECKPOINT_BUDGET_REQUIRED 18u
#define METASK_AGENTCORE_STATUS_CHECKPOINT_CORRUPT 19u
#define METASK_AGENTCORE_STATUS_CHECKPOINT_UNSUPPORTED 20u
#define METASK_AGENTCORE_STATUS_CHECKPOINT_INCOMPATIBLE 21u
#define METASK_AGENTCORE_STATUS_CHECKPOINT_IO 22u
#define METASK_AGENTCORE_STATUS_LOGICAL_SESSION_CONFLICT 23u
#define METASK_AGENTCORE_STATUS_MCP_NOT_REFRESHED 24u
#define METASK_AGENTCORE_STATUS_INVALID_MCP_SELECTION 25u
#define METASK_AGENTCORE_STATUS_SKILL_CATALOG_INCOMPLETE 27u
#define METASK_AGENTCORE_STATUS_IMAGE_INPUT_UNSUPPORTED 28u
/* Revision 21: nothing (Host declaration, provider catalog, built-in model
 * family) says the model takes images; a declaration fixes it. */
#define METASK_AGENTCORE_STATUS_IMAGE_INPUT_CAPABILITY_UNKNOWN 29u
/* Revision 23: the goal operation needs a goal, or an active one, that the
 * Session does not have: no goal, a refused transition (pausing a goal that is
 * not active, resuming one whose budget is used up, blocking a complete one),
 * or a goal-continuation Run without an active goal. Nothing changed; the
 * diagnostic names the reason. */
#define METASK_AGENTCORE_STATUS_GOAL_CONFLICT 30u
/* Revision 27 (#441): why session_control->rewind_to_user_message refused a
 * position. Each names a position whose preceding context cannot be rebuilt
 * exactly; nothing changed. No message is at that position: */
#define METASK_AGENTCORE_STATUS_MESSAGE_POSITION_OUT_OF_RANGE 31u
/* The message there is not one the user wrote: an assistant reply, a tool
 * result, or text the runtime wrote itself. */
#define METASK_AGENTCORE_STATUS_NOT_USER_MESSAGE 32u
/* The message lies behind the compact boundary; only a summary stands for the
 * context before it. */
#define METASK_AGENTCORE_STATUS_MESSAGE_POSITION_COMPACTED 33u
/* config.json moved past a provider request's expected_revision; nothing was
 * written. */
#define METASK_AGENTCORE_STATUS_CONFIG_CONFLICT 34u
#define METASK_AGENTCORE_STATUS_CHECKPOINT_SUPERSEDED 35u
#define METASK_AGENTCORE_STATUS_TRANSCRIPT_FORMAT_UNSUPPORTED 36u
#define METASK_AGENTCORE_STATUS_SESSION_HANDOFF_IN_PROGRESS 37u

#define METASK_AGENTCORE_PROVIDER_ANTHROPIC 1u
#define METASK_AGENTCORE_PROVIDER_OPENAI 2u
#define METASK_AGENTCORE_PROVIDER_GEMINI 3u
#define METASK_AGENTCORE_PROVIDER_BEDROCK 4u
/* Zero selects the provider's existing default. Protocol-specific values are
 * valid only with the provider named in the macro. */
#define METASK_AGENTCORE_PROTOCOL_DEFAULT 0u
#define METASK_AGENTCORE_OPENAI_PROTOCOL_RESPONSES 1u
#define METASK_AGENTCORE_PERMISSION_DEFAULT 1u
#define METASK_AGENTCORE_PERMISSION_ACCEPT_EDITS 2u
#define METASK_AGENTCORE_PERMISSION_AUTO 3u
#define METASK_AGENTCORE_PERMISSION_DONT_ASK 4u
#define METASK_AGENTCORE_PERMISSION_FULL_ACCESS 5u
/* Permission mode names, as a person or client types them. Each code has one
 * canonical name: DEFAULT "default", ACCEPT_EDITS "acceptEdits", AUTO "auto",
 * DONT_ASK "dontAsk", FULL_ACCESS "bypassPermissions". A name is accepted in
 * its canonical spelling, as snake_case ("accept_edits", "dont_ask",
 * "bypass_permissions") and with hyphens for the underscores
 * ("accept-edits", "dont-ask", "bypass-permissions"); the historical names
 * "prompt" and "bypass" mean DEFAULT and FULL_ACCESS, and "full_access"
 * ("full-access") means FULL_ACCESS. Matching is exact and
 * case-sensitive; any other name, "plan" included, is not a mode. */

/* Revision 30: RuntimeSettingsV1 codes. */
#define METASK_AGENTCORE_LOG_LEVEL_FROM_ENVIRONMENT 0u
#define METASK_AGENTCORE_LOG_LEVEL_DEBUG 1u
#define METASK_AGENTCORE_LOG_LEVEL_INFO 2u
#define METASK_AGENTCORE_LOG_LEVEL_WARN 3u
#define METASK_AGENTCORE_LOG_LEVEL_ERROR 4u
#define METASK_AGENTCORE_LOG_STDERR_ALLOWED 0u
#define METASK_AGENTCORE_LOG_STDERR_SUPPRESSED 1u
#define METASK_AGENTCORE_INSTALL_LAYOUT_DEVELOPMENT 0u
#define METASK_AGENTCORE_INSTALL_LAYOUT_RELEASE 1u
#define METASK_AGENTCORE_SIGNAL_POLICY_DEFAULT 0u
#define METASK_AGENTCORE_SIGNAL_POLICY_SIGPIPE_IGNORED 1u
#define METASK_AGENTCORE_RUN_CONTROL_RECORD_ABANDONED 0x1u
#define METASK_AGENTCORE_RUN_CONTROL_ENFORCE_PROJECT_RULES 0x2u
#define METASK_AGENTCORE_RUN_CONTROL_ALL 0x3u
#define METASK_AGENTCORE_TELEMETRY_OFF 0u
#define METASK_AGENTCORE_TELEMETRY_ON 1u

/* Revision 30: RuntimeConfigV1.preview bits, one per preview feature. */
#define METASK_AGENTCORE_PREVIEW_EXECUTE_CODE 0x1ULL
#define METASK_AGENTCORE_PREVIEW_TEAMWORK 0x2ULL
#define METASK_AGENTCORE_PREVIEW_COMMENT_GUARD 0x4ULL
#define METASK_AGENTCORE_PREVIEW_BACKGROUND_WATCHDOG 0x8ULL
#define METASK_AGENTCORE_PREVIEW_MONITOR_EVENTS 0x10ULL
#define METASK_AGENTCORE_PREVIEW_TASK_EVIDENCE 0x20ULL
#define METASK_AGENTCORE_PREVIEW_TASK_VERIFICATION 0x40ULL
#define METASK_AGENTCORE_PREVIEW_ALL 0x7FULL
#define METASK_AGENTCORE_SHELL_DISABLED 1u
/* Eagerly require macOS Seatbelt or Linux bubblewrap + seccomp at Session create. */
#define METASK_AGENTCORE_SHELL_SANDBOXED 2u
#define METASK_AGENTCORE_SHELL_UNRESTRICTED 3u
/* Run journal mode is Session-stable. Durable records never enter model
 * Conversation/request bytes and do not imply automatic active-Run replay. */
#define METASK_AGENTCORE_RUN_JOURNAL_EPHEMERAL 0u
#define METASK_AGENTCORE_RUN_JOURNAL_DURABLE_WORKSPACE 1u
#define METASK_AGENTCORE_ABORT_USER_REQUEST 1u
#define METASK_AGENTCORE_ABORT_TIMEOUT 2u

#define METASK_AGENTCORE_STOP_END_TURN 1u
#define METASK_AGENTCORE_STOP_MAX_TURNS 2u
#define METASK_AGENTCORE_STOP_ABORTED 3u
#define METASK_AGENTCORE_STOP_TOOL_ERROR 4u
#define METASK_AGENTCORE_STOP_API_ERROR 5u
#define METASK_AGENTCORE_STOP_TOOL_LOOP 6u
#define METASK_AGENTCORE_STOP_CHECKPOINT_BUDGET_EXHAUSTED 7u
#define METASK_AGENTCORE_STOP_CHECKPOINT_RESOURCE_LIMIT 8u
/* The Run reached the cost budget set by session_control->set_run_policy. */
#define METASK_AGENTCORE_STOP_BUDGET 9u
/* The Host asked session->request_background; the Run ended at a turn start. */
#define METASK_AGENTCORE_STOP_BACKGROUNDED 10u

#define METASK_AGENTCORE_MAX_TOOL_COUNT_V1 1024ULL
#define METASK_AGENTCORE_MAX_TOOL_SCHEMA_BYTES_V1 1048576ULL
#define METASK_AGENTCORE_MAX_TOOL_SCHEMA_DEPTH_V1 32u
#define METASK_AGENTCORE_MAX_TOOL_SCHEMA_PROPERTIES_V1 1024ULL
#define METASK_AGENTCORE_MAX_UI_RESPONSE_BYTES_V1 1048576ULL
#define METASK_AGENTCORE_MAX_HOST_TOOL_RESULT_BYTES_V1 16777216ULL
#define METASK_AGENTCORE_MAX_HOST_STREAM_ARTIFACT_BYTES_V1 134217728ULL
#define METASK_AGENTCORE_MAX_MCP_TOOL_RESPONSE_BYTES_V1 135266304ULL
#define METASK_AGENTCORE_MAX_TOOL_ERROR_PAYLOAD_BYTES_V1 1048576ULL
#define METASK_AGENTCORE_MAX_SESSION_ID_BYTES_V1 64ULL
#define METASK_AGENTCORE_MAX_JOB_ID_BYTES_V1 32ULL
#define METASK_AGENTCORE_MAX_METADATA_STRING_BYTES_V1 1048576ULL
#define METASK_AGENTCORE_MAX_RUNTIME_METADATA_BYTES_V1 16777216ULL
#define METASK_AGENTCORE_MAX_SESSION_METADATA_BYTES_V1 4194304ULL
#define METASK_AGENTCORE_MAX_PROMPT_BYTES_V1 16777216ULL
#define METASK_AGENTCORE_MAX_RUN_INPUT_PARTS_V1 64ULL
/* Revision 20: Host inputs one Run may accept through submit_input, adopted
 * or not, and the text bytes of all of them together. */
#define METASK_AGENTCORE_MAX_SUBMITTED_INPUTS_V1 64ULL
#define METASK_AGENTCORE_MAX_SUBMITTED_INPUT_BYTES_V1 16777216ULL
/* Revision 25: the longest credential session->update_credential accepts. */
#define METASK_AGENTCORE_MAX_CREDENTIAL_BYTES_V1 16384ULL
#define METASK_AGENTCORE_MAX_AUTH_REQUEST_BYTES_V1 4096ULL
#define METASK_AGENTCORE_MAX_JSON_REQUEST_BYTES_V1 65536ULL
/* An MCP tool is offered to the model as mcp__<server>__<tool>. */
#define METASK_AGENTCORE_MCP_TOOL_PREFIX "mcp__"
#define METASK_AGENTCORE_MCP_TOOL_SEPARATOR "__"
/* An AskUserQuestion request carries at most this many questions. */
#define METASK_AGENTCORE_MAX_ASK_QUESTIONS_V1 9ULL
/* An answer value equal to these bytes (a NUL byte first, so use
 * METASK_AGENTCORE_ASK_CHAT_SENTINEL_BYTES, not strlen) tells the model the
 * user chose to chat about the question instead of picking an option. */
#define METASK_AGENTCORE_ASK_CHAT_SENTINEL "\0__cc_chat_about_this__"
#define METASK_AGENTCORE_ASK_CHAT_SENTINEL_BYTES 23u
/* Base64 payload cap for one image part: exactly the standard base64 encoding
 * of the built-in Read tool's 3.75 MB raw-image limit. */
#define METASK_AGENTCORE_MAX_RUN_INPUT_IMAGE_DATA_BYTES_V1 5000000ULL
/* Revision 21: model-capability declarations per Session Host config, and the
 * bytes of one declared model name. */
#define METASK_AGENTCORE_MAX_MODEL_CAPABILITIES_V1 256ULL
#define METASK_AGENTCORE_MAX_MODEL_CAPABILITY_MODEL_BYTES_V1 256ULL
#define METASK_AGENTCORE_MAX_MODEL_PRICES_V1 256ULL
#define METASK_AGENTCORE_MAX_MODEL_PRICE_MODEL_BYTES_V1 256ULL
#define METASK_AGENTCORE_MAX_LOG_MODULES_BYTES_V1 4096ULL
#define METASK_AGENTCORE_MAX_WRITER_PRODUCT_BYTES_V1 128ULL
#define METASK_AGENTCORE_MAX_SKILL_CATALOG_SKILLS_V1 1024ULL
#define METASK_AGENTCORE_MAX_SKILL_CATALOG_DESCRIPTOR_BYTES_V1 4194304ULL
#define METASK_AGENTCORE_MAX_SKILL_FILE_CONTENT_BYTES_V1 16777216ULL
#define METASK_AGENTCORE_MAX_SKILL_CONTENT_BYTES_V1 33554432ULL
#define METASK_AGENTCORE_MAX_SKILL_FILES_V1 1024ULL
#define METASK_AGENTCORE_MAX_SKILL_ENTRIES_V1 4096ULL
#define METASK_AGENTCORE_MAX_SKILL_DIRECTORY_DEPTH_V1 64ULL
#define METASK_AGENTCORE_MAX_SKILL_RELATIVE_PATH_BYTES_V1 4096ULL
#define METASK_AGENTCORE_MAX_SKILL_CATALOG_CONTENT_BYTES_V1 67108864ULL
#define METASK_AGENTCORE_MAX_SKILL_CATALOG_FILES_V1 16384ULL
#define METASK_AGENTCORE_MAX_SKILL_CATALOG_TRAVERSAL_ENTRIES_V1 65536ULL
#define METASK_AGENTCORE_MAX_SKILL_RUNTIME_RETAINED_SNAPSHOT_BYTES_V1 268435456ULL
#define METASK_AGENTCORE_MAX_SKILL_ARGUMENT_VALUES_V1 64ULL
#define METASK_AGENTCORE_MAX_SKILL_ARGUMENT_JSON_BYTES_V1 1048576ULL
#define METASK_AGENTCORE_MAX_PERMISSION_RULES_V1 1024ULL
#define METASK_AGENTCORE_MAX_PERMISSION_RULE_BYTES_V1 65536ULL
#define METASK_AGENTCORE_MAX_PERMISSION_RULE_TOTAL_BYTES_V1 1048576ULL
#define METASK_AGENTCORE_MAX_PERMISSION_ARGUMENT_JSON_BYTES_V1 1048576ULL
#define METASK_AGENTCORE_MAX_MCP_SERVERS_V1 64ULL
#define METASK_AGENTCORE_MAX_MCP_NAMESPACE_BYTES_V1 24ULL
#define METASK_AGENTCORE_MAX_MCP_CATALOG_ISSUES_V1 4096ULL
#define METASK_AGENTCORE_MAX_MCP_FRAME_BYTES_V1 8388608ULL
#define METASK_AGENTCORE_MAX_MCP_TOOLS_V1 1024ULL
#define METASK_AGENTCORE_MAX_MCP_TOOL_NAME_BYTES_V1 256ULL
#define METASK_AGENTCORE_MAX_MCP_TEXT_BYTES_V1 65536ULL
#define METASK_AGENTCORE_MAX_MCP_SCHEMA_BYTES_V1 1048576ULL
#define METASK_AGENTCORE_MAX_MCP_CURSOR_BYTES_V1 16384ULL
#define METASK_AGENTCORE_MAX_MCP_PROTOCOL_VERSIONS_V1 16ULL
#define METASK_AGENTCORE_MAX_CHECKPOINT_BYTES_V1 1073741824ULL
#define METASK_AGENTCORE_MAX_CHECKPOINT_CHUNK_BYTES_V1 1048576u
#define METASK_AGENTCORE_MAX_DESCRIPTION_JSON_BYTES_V1 16777216ULL
#define METASK_AGENTCORE_MAX_SKILL_SOURCES_V1 64ULL
#define METASK_AGENTCORE_MAX_SKILL_SOURCE_ID_BYTES_V1 128ULL
#define METASK_AGENTCORE_MAX_PROCESS_PLUGIN_SOURCES_V1 64ULL
#define METASK_AGENTCORE_MAX_TURNS_V1 1000u
/* Revision 28 (#452): the most run_options_v1.stream_retry_budget allows. */
#define METASK_AGENTCORE_MAX_STREAM_RETRY_BUDGET_V1 8u
/* Prompt profile limits: entries, one section's text, and every entry's text
 * together. Ids are metacodes:<name> or host:<name>, name at most 64 bytes. */
#define METASK_AGENTCORE_MAX_PROMPT_PROFILE_SECTIONS_V1 64ULL
#define METASK_AGENTCORE_MAX_PROMPT_SECTION_TEXT_BYTES_V1 65536ULL
#define METASK_AGENTCORE_MAX_PROMPT_PROFILE_TEXT_BYTES_V1 262144ULL
/* Per-Run context block limits: blocks, one label, one text, and every label
 * and text together. */
#define METASK_AGENTCORE_MAX_CONTEXT_BLOCKS_V1 32ULL
#define METASK_AGENTCORE_MAX_CONTEXT_BLOCK_LABEL_BYTES_V1 64ULL
#define METASK_AGENTCORE_MAX_CONTEXT_BLOCK_TEXT_BYTES_V1 65536ULL
#define METASK_AGENTCORE_MAX_CONTEXT_BLOCKS_TOTAL_BYTES_V1 262144ULL

#define METASK_AGENTCORE_PLUGIN_LAYER_BUILTIN 1u
#define METASK_AGENTCORE_PLUGIN_LAYER_PERSONAL 2u
#define METASK_AGENTCORE_PLUGIN_LAYER_PROJECT 3u
#define METASK_AGENTCORE_PLUGIN_LAYER_SESSION 4u
#define METASK_AGENTCORE_PLUGIN_LAYER_MANAGED 5u

#define METASK_AGENTCORE_RUN_INPUT_TEXT 1u
#define METASK_AGENTCORE_RUN_INPUT_SKILL 2u
#define METASK_AGENTCORE_RUN_INPUT_MULTIMODAL 3u
/* Revision 23: continue toward the Session's active goal. Every input field is
 * empty; the runtime writes the Run's input from the goal. */
#define METASK_AGENTCORE_RUN_INPUT_GOAL_CONTINUATION 4u
#define METASK_AGENTCORE_RUN_INPUT_CONTINUE_HISTORY 5u
#define METASK_AGENTCORE_RUN_INPUT_PART_TEXT 1u
#define METASK_AGENTCORE_RUN_INPUT_PART_IMAGE 2u
/* Revision 21 model_capability_v1.image_input_code. From Revision 32 zero
 * makes no statement about image input; the entry must then carry a profile
 * with a nonzero limit. */
#define METASK_AGENTCORE_CAPABILITY_SUPPORTED 1u
#define METASK_AGENTCORE_CAPABILITY_UNSUPPORTED 2u
/* Revision 22 run_options_v1.time_context_code: how the runtime tells the model
 * today's date and time zone (a `currentDate` context block). SYSTEM, the zero
 * default, uses the process's time zone; UTC_OFFSET uses utc_offset_minutes; OFF
 * adds nothing. A Host block labeled `currentDate` suppresses the runtime's under
 * SYSTEM and conflicts with UTC_OFFSET. */
#define METASK_AGENTCORE_TIME_CONTEXT_SYSTEM 0u
#define METASK_AGENTCORE_TIME_CONTEXT_UTC_OFFSET 1u
#define METASK_AGENTCORE_TIME_CONTEXT_OFF 2u
#define METASK_AGENTCORE_MIN_UTC_OFFSET_MINUTES_V1 (-840)
#define METASK_AGENTCORE_MAX_UTC_OFFSET_MINUTES_V1 840
/* Revision 23 goal_update_v1.fields bits: which of its fields apply. */
#define METASK_AGENTCORE_GOAL_FIELD_OBJECTIVE 1u
#define METASK_AGENTCORE_GOAL_FIELD_TOKEN_BUDGET 2u
#define METASK_AGENTCORE_GOAL_FIELD_ACTION 4u
/* Revision 23 goal_update_v1.action_code. PAUSE needs an active (or paused)
 * goal; ACTIVATE resumes any other status unless the budget is used up; BLOCK
 * refuses a complete goal. */
#define METASK_AGENTCORE_GOAL_ACTION_PAUSE 1u
#define METASK_AGENTCORE_GOAL_ACTION_ACTIVATE 2u
#define METASK_AGENTCORE_GOAL_ACTION_COMPLETE 3u
#define METASK_AGENTCORE_GOAL_ACTION_BLOCK 4u
/* Revision 23: an objective is trimmed, then 1..4000 code points of UTF-8;
 * views longer than MAX_GOAL_OBJECTIVE_BYTES_V1 are refused undecoded. */
#define METASK_AGENTCORE_MAX_GOAL_OBJECTIVE_CODEPOINTS_V1 4000u
#define METASK_AGENTCORE_MAX_GOAL_OBJECTIVE_BYTES_V1 16384u
#define METASK_AGENTCORE_PROMPT_OP_ADD 1u
#define METASK_AGENTCORE_PROMPT_OP_REPLACE 2u
#define METASK_AGENTCORE_PROMPT_OP_REMOVE 3u
#define METASK_AGENTCORE_SKILL_SOURCE_USER 1u
#define METASK_AGENTCORE_SKILL_SOURCE_WORKSPACE 2u
#define METASK_AGENTCORE_SKILL_STATE_ON 0u
#define METASK_AGENTCORE_SKILL_STATE_NAME_ONLY 1u
#define METASK_AGENTCORE_SKILL_STATE_USER_INVOCABLE_ONLY 2u
#define METASK_AGENTCORE_SKILL_STATE_OFF 3u
#define METASK_AGENTCORE_COMPACT_COMPACTED 1u
#define METASK_AGENTCORE_COMPACT_NO_CHANGE 2u
#define METASK_AGENTCORE_COMPACT_DEGRADED 3u
#define METASK_AGENTCORE_COMPACT_ABORTED 4u
#define METASK_AGENTCORE_RUN_CHECKPOINT_NONE 0u
#define METASK_AGENTCORE_RUN_CHECKPOINT_BUDGET_REQUIRED 1u
#define METASK_AGENTCORE_RUN_CHECKPOINT_BUDGET_EXHAUSTED 2u
#define METASK_AGENTCORE_RUN_CHECKPOINT_RESOURCE_LIMIT 3u
#define METASK_AGENTCORE_RUN_RESULT_COMPACTION_RECOMMENDED (1u << 0)

#define METASK_AGENTCORE_TRANSCRIPT_OUTCOME_NONE 0u
#define METASK_AGENTCORE_TRANSCRIPT_OUTCOME_WRITTEN 1u
#define METASK_AGENTCORE_TRANSCRIPT_OUTCOME_FAILED 2u

#define METASK_AGENTCORE_TRANSCRIPT_ERROR_NONE 0u
#define METASK_AGENTCORE_TRANSCRIPT_ERROR_PERMISSION_DENIED 1u
#define METASK_AGENTCORE_TRANSCRIPT_ERROR_NO_SPACE 2u
#define METASK_AGENTCORE_TRANSCRIPT_ERROR_PATH_NOT_FOUND 3u
#define METASK_AGENTCORE_TRANSCRIPT_ERROR_PATH_TOO_LONG 4u
#define METASK_AGENTCORE_TRANSCRIPT_ERROR_LOCK_BUSY 5u
#define METASK_AGENTCORE_TRANSCRIPT_ERROR_OUT_OF_MEMORY 6u
#define METASK_AGENTCORE_TRANSCRIPT_ERROR_IO 7u
#define METASK_AGENTCORE_TRANSCRIPT_ERROR_UNSUPPORTED_FORMAT 8u


#define METASK_AGENTCORE_MCP_TRANSPORT_STDIO 1u
#define METASK_AGENTCORE_MCP_TRANSPORT_STREAMABLE_HTTP 2u
#define METASK_AGENTCORE_MCP_NEGOTIATION_AUTO 1u
#define METASK_AGENTCORE_MCP_NEGOTIATION_MODERN_ONLY 2u
#define METASK_AGENTCORE_MCP_NEGOTIATION_LEGACY_ONLY 3u
#define METASK_AGENTCORE_MCP_NEGOTIATION_LEGACY_2025_06_ONLY 4u
#define METASK_AGENTCORE_MCP_ERA_2026_07_28 1u
#define METASK_AGENTCORE_MCP_ERA_2025_11_25 2u
#define METASK_AGENTCORE_MCP_ERA_2025_06_18 3u
#define METASK_AGENTCORE_MCP_APPLY_APPLIED 1u
#define METASK_AGENTCORE_MCP_APPLY_SUPERSEDED 2u
#define METASK_AGENTCORE_MCP_APPLY_REJECTED 3u
#define METASK_AGENTCORE_MCP_CONNECTION_DISPOSABLE_PROBE 1u
#define METASK_AGENTCORE_MCP_CONNECTION_ACTUAL 2u
#define METASK_AGENTCORE_MCP_OPEN_OK 0u
#define METASK_AGENTCORE_MCP_OPEN_TIMEOUT 1u
#define METASK_AGENTCORE_MCP_OPEN_NETWORK_ERROR 2u
#define METASK_AGENTCORE_MCP_OPEN_AUTH_ERROR 3u
#define METASK_AGENTCORE_MCP_OPEN_SERVER_ERROR 4u
#define METASK_AGENTCORE_MCP_OPEN_CHILD_EXIT 5u
#define METASK_AGENTCORE_MCP_OPEN_FATAL 6u
#define METASK_AGENTCORE_MCP_EXCHANGE_RESPONSE 0u
#define METASK_AGENTCORE_MCP_EXCHANGE_TIMEOUT 1u
#define METASK_AGENTCORE_MCP_EXCHANGE_NETWORK_ERROR 2u
#define METASK_AGENTCORE_MCP_EXCHANGE_AUTH_ERROR 3u
#define METASK_AGENTCORE_MCP_EXCHANGE_SERVER_ERROR 4u
#define METASK_AGENTCORE_MCP_EXCHANGE_CHILD_EXIT 5u
#define METASK_AGENTCORE_MCP_EXCHANGE_CANCELLED 6u
#define METASK_AGENTCORE_MCP_EXCHANGE_INDETERMINATE 7u
#define METASK_AGENTCORE_MCP_EXCHANGE_FATAL 8u
#define METASK_AGENTCORE_MCP_NOTIFY_OK 0u
#define METASK_AGENTCORE_MCP_NOTIFY_FAILED 1u
#define METASK_AGENTCORE_CHECKPOINT_IO_OK 0u
#define METASK_AGENTCORE_CHECKPOINT_IO_FAILED 1u
#define METASK_AGENTCORE_CHECKPOINT_IO_FATAL 2u

#define METASK_AGENTCORE_CALLBACK_FLAG_DIAGNOSTIC_EVENTS UINT64_C(1)
#define METASK_AGENTCORE_CALLBACK_FLAG_EXTENDED_EVENTS UINT64_C(2)
#define METASK_AGENTCORE_CALLBACK_FLAG_BACKGROUND_HOST_TOOLS UINT64_C(4)
#define METASK_AGENTCORE_CALLBACK_FLAGS_ALL UINT64_C(7)
#define METASK_AGENTCORE_EVENT_TAG_TEAMWORK_SNAPSHOT "teamwork_snapshot"
#define METASK_AGENTCORE_EVENT_TAG_TEAMWORK_EVENT "teamwork_event"
#define METASK_AGENTCORE_EVENT_TAG_REQUEST_OVERRIDES_UNSENT "request_overrides_unsent"
#define METASK_AGENTCORE_EVENT_TAG_SESSION_TITLE_UPDATED "session_title_updated"
/* Revision 40 bad-network and wait-state observations:
 * - `wait_notice` and `retry_attempt` require
 *   METASK_AGENTCORE_CALLBACK_FLAG_EXTENDED_EVENTS.
 * - `wait_notice` carries `seq`, `active`, `kind`, `elapsed_ms`,
 *   `remaining_delay_ms`, `attempt`, `max`, `reason`,
 *   `leave_recovery_note`, and `outage_elapsed_ms`.
 * - `retry_attempt` carries `attempt`, `max`, `outage_elapsed_ms`, and
 *   `reason`.
 * - `retry_notice` adds `next_attempt`, `outage_elapsed_ms`,
 *   `retracted_visible_output`, and `reason`.
 * - `model_error` adds category `unexpected_html`, `synthetic_message`,
 *   `elapsed_ms`, and structured terminal codes `html_response`,
 *   `endpoint_redirect`, `response_head_timeout`, and
 *   `response_body_timeout`.
 * All duration fields are awake-clock relative milliseconds (sleep
 * excluded); no wall-clock `*_unix_ms` timestamps are emitted. */
#define METASK_AGENTCORE_EVENT_TAG_WAIT_NOTICE "wait_notice"
#define METASK_AGENTCORE_EVENT_TAG_RETRY_ATTEMPT "retry_attempt"

/* SessionCreateConfigV1.auto_title_code values:
 * DEFAULT (0): host did not opt in; background auto-title stays off.
 * ON      (1): opt in to background auto-title (still subject to config.json
 *              "auto_title", METACODES_AUTO_TITLE, TTY_SKIP_MODEL=1, budget,
 *              and the low-cost provider matrix).
 * OFF     (2): explicitly disable background auto-title. */
#define METASK_AGENTCORE_AUTO_TITLE_DEFAULT 0u
#define METASK_AGENTCORE_AUTO_TITLE_ON 1u
#define METASK_AGENTCORE_AUTO_TITLE_OFF 2u
#define METASK_AGENTCORE_SYNC_GATE_OFF 0u
#define METASK_AGENTCORE_SYNC_GATE_ON 1u

#define METASK_AGENTCORE_EVENT_CONTINUE 0u
#define METASK_AGENTCORE_EVENT_FATAL 1u
#define METASK_AGENTCORE_UI_ANSWERED 0u
#define METASK_AGENTCORE_UI_UNAVAILABLE 1u
#define METASK_AGENTCORE_UI_FATAL 2u
#define METASK_AGENTCORE_UI_CANCELLED 3u
#define METASK_AGENTCORE_UI_UNRENDERABLE 4u
#define METASK_AGENTCORE_HOST_OK 0u
#define METASK_AGENTCORE_HOST_FAILED 1u
#define METASK_AGENTCORE_HOST_REJECTED 2u
#define METASK_AGENTCORE_HOST_FATAL 3u
#define METASK_AGENTCORE_HOST_STREAM_MEDIA_TEXT_UTF8 1u
#define METASK_AGENTCORE_HOST_STREAM_MEDIA_JSON 2u
#define METASK_AGENTCORE_HOST_STREAM_MEDIA_BINARY 3u
#define METASK_AGENTCORE_HOST_SINK_OK 0u
#define METASK_AGENTCORE_HOST_SINK_ABORTED 1u
#define METASK_AGENTCORE_HOST_SINK_TOO_LARGE 2u
#define METASK_AGENTCORE_HOST_SINK_FAILED 3u
#define METASK_AGENTCORE_HOST_SINK_CLOSED 4u

typedef struct metask_agentcore_runtime metask_agentcore_runtime;
typedef struct metask_agentcore_session metask_agentcore_session;
typedef struct metask_agentcore_skill_catalog metask_agentcore_skill_catalog;
typedef struct metask_agentcore_login metask_agentcore_login;
typedef struct metask_agentcore_mcp_login metask_agentcore_mcp_login;

typedef struct {
    const uint8_t *ptr;
    uint64_t len;
} metask_agentcore_bytes_view_v1;

typedef struct {
    uint8_t *ptr;
    uint64_t len;
} metask_agentcore_owned_bytes_v1;

typedef struct {
    uint32_t struct_size;
    uint32_t reserved0;
    metask_agentcore_session *session;
    uint64_t run_id;
    metask_agentcore_bytes_view_v1 session_id;
    metask_agentcore_bytes_view_v1 job_id;
} metask_agentcore_run_context_v1;

typedef uint32_t (*metask_agentcore_host_execute_fn_v1)(
    void *, const metask_agentcore_run_context_v1 *,
    metask_agentcore_bytes_view_v1, metask_agentcore_owned_bytes_v1 *);
typedef void (*metask_agentcore_host_release_fn_v1)(
    void *, metask_agentcore_owned_bytes_v1 *);

typedef struct {
    uint32_t struct_size;
    uint32_t reserved0;
    void *ctx;
    metask_agentcore_bytes_view_v1 name;
    metask_agentcore_bytes_view_v1 description;
    metask_agentcore_bytes_view_v1 input_schema_json;
    metask_agentcore_host_execute_fn_v1 execute;
    metask_agentcore_host_release_fn_v1 release_result;
    uint64_t reserved[2];
} metask_agentcore_host_tool_v1;

typedef uint32_t (*metask_agentcore_host_result_write_fn_v1)(
    void *, metask_agentcore_bytes_view_v1);

/* Borrowed for one synchronous callback. The Host must not retain this sink;
 * AgentCore alone commits or rolls back the streamed artifact. */
typedef struct {
    uint32_t struct_size;
    uint32_t reserved0;
    void *ctx;
    metask_agentcore_host_result_write_fn_v1 write;
    uint64_t max_bytes;
    uint64_t reserved[3];
} metask_agentcore_host_result_sink_v1;

typedef uint32_t (*metask_agentcore_host_stream_execute_fn_v1)(
    void *, const metask_agentcore_run_context_v1 *,
    metask_agentcore_bytes_view_v1,
    const metask_agentcore_host_result_sink_v1 *, uint32_t *,
    metask_agentcore_owned_bytes_v1 *);

typedef struct {
    uint32_t struct_size;
    uint32_t reserved0;
    void *ctx;
    metask_agentcore_bytes_view_v1 name;
    metask_agentcore_bytes_view_v1 description;
    metask_agentcore_bytes_view_v1 input_schema_json;
    metask_agentcore_host_stream_execute_fn_v1 execute_stream;
    metask_agentcore_host_release_fn_v1 release_detail;
    uint64_t reserved[2];
} metask_agentcore_host_stream_tool_v1;

typedef uint32_t (*metask_agentcore_mcp_is_cancelled_fn_v1)(const void *);
/* The cancellation descriptor, its ctx, and callback are borrowed only for
 * the synchronous request/notify invocation. The Host MUST NOT retain or poll
 * them after that callback returns. */
typedef struct {
    uint32_t struct_size;
    uint32_t reserved0;
    const void *ctx;
    metask_agentcore_mcp_is_cancelled_fn_v1 is_cancelled;
    uint64_t reserved[2];
} metask_agentcore_mcp_cancellation_v1;

typedef struct {
    uint32_t struct_size;
    uint32_t http_status;
    metask_agentcore_owned_bytes_v1 body;
    uint64_t reserved[2];
} metask_agentcore_mcp_response_v1;

/* Each successful open binds its opaque connection context permanently to
 * purpose_code and requested_era_code. For Streamable HTTP, the Host owns
 * HTTP protocol state: after a successful exact-era initialization it MUST
 * send MCP-Protocol-Version with that era on subsequent requests and MUST
 * retain and send any MCP-Session-Id returned by the server. Probe and actual
 * connections, and connections reopened for a different era, MUST NOT share
 * session identifiers or mutable protocol state. AgentCore closes a
 * mismatched connection and opens a new exact-era connection; the Host MUST
 * NOT switch the era of an existing connection context. */
typedef uint32_t (*metask_agentcore_mcp_open_fn_v1)(
    void *, uint32_t, uint32_t, uint32_t, void **);
typedef uint32_t (*metask_agentcore_mcp_request_fn_v1)(
    void *, void *, metask_agentcore_bytes_view_v1, uint32_t,
    const metask_agentcore_mcp_cancellation_v1 *,
    metask_agentcore_mcp_response_v1 *);
typedef uint32_t (*metask_agentcore_mcp_request_tool_stream_fn_v1)(
    void *, void *, metask_agentcore_bytes_view_v1, uint32_t,
    const metask_agentcore_mcp_cancellation_v1 *,
    const metask_agentcore_host_result_sink_v1 *);
/* Notifications have one committed-success outcome. Any transport, protocol,
 * cancellation, or Host failure returns MCP_NOTIFY_FAILED. */
typedef uint32_t (*metask_agentcore_mcp_notify_fn_v1)(
    void *, void *, metask_agentcore_bytes_view_v1, uint32_t,
    const metask_agentcore_mcp_cancellation_v1 *);
typedef void (*metask_agentcore_mcp_close_fn_v1)(void *, void *);
typedef void (*metask_agentcore_mcp_release_response_fn_v1)(
    void *, void *, metask_agentcore_owned_bytes_v1 *);
typedef void (*metask_agentcore_mcp_retain_connector_fn_v1)(void *);
typedef void (*metask_agentcore_mcp_release_connector_fn_v1)(void *);

/* Host owns connector ctx, credentials, and live connection contexts.
 * retain_connector and release_connector are mandatory and must be thread-safe;
 * they keep ctx alive across Runtime calls. Every successful open is closed
 * exactly once. For a completed Streamable HTTP response, request returns
 * MCP_EXCHANGE_RESPONSE and reports its status and body through
 * metask_agentcore_mcp_response_v1. Stdio responses use http_status == 0.
 * Non-response outcomes use http_status == 0 and an empty body. Every
 * non-canonical-empty body token is released exactly once by passing
 * &response.body to release_response, independent of status. This includes an
 * invalid { ptr != NULL, len == 0 } token. AgentCore copies valid response
 * bytes before release. `request` is only for bounded MCP control frames.
 * `request_tool_stream` is mandatory for tools/call and must write the
 * complete JSON-RPC response from byte zero to the borrowed kernel sink. */
typedef struct {
    uint32_t struct_size;
    uint32_t reserved0;
    void *ctx;
    metask_agentcore_mcp_open_fn_v1 open;
    metask_agentcore_mcp_request_fn_v1 request;
    metask_agentcore_mcp_request_tool_stream_fn_v1 request_tool_stream;
    metask_agentcore_mcp_notify_fn_v1 notify;
    metask_agentcore_mcp_close_fn_v1 close;
    metask_agentcore_mcp_release_response_fn_v1 release_response;
    metask_agentcore_mcp_retain_connector_fn_v1 retain_connector;
    metask_agentcore_mcp_release_connector_fn_v1 release_connector;
    uint64_t reserved[1];
} metask_agentcore_mcp_connector_v1;

typedef struct {
    uint32_t struct_size;
    uint32_t reserved0;
    uint64_t max_frame_bytes;
    uint64_t max_tools;
    uint64_t max_tool_name_bytes;
    uint64_t max_text_bytes;
    uint64_t max_schema_bytes;
    uint64_t max_json_depth;
    uint64_t max_json_nodes;
    uint64_t max_cursor_bytes;
    uint64_t max_versions;
    uint64_t reserved[2];
} metask_agentcore_mcp_protocol_limits_v1;

typedef struct {
    uint32_t struct_size;
    uint32_t transport_code;
    uint32_t negotiation_policy_code;
    uint32_t reserved0;
    uint8_t server_binding_identity[32];
    /* `namespace` is a C++ keyword; this field is named namespace_ without
     * changing the fixed offset or wire meaning. */
    metask_agentcore_bytes_view_v1 namespace_;
    metask_agentcore_bytes_view_v1 client_name;
    metask_agentcore_bytes_view_v1 client_version;
    uint32_t timeout_ms;
    uint32_t reserved1;
    metask_agentcore_mcp_connector_v1 connector;
    const metask_agentcore_mcp_protocol_limits_v1 *protocol_limits;
    /* Nonzero stable, non-secret identity of connection-relevant configuration.
     * MCP Session permission grants are bound to it: change it whenever the
     * endpoint, the transport target or the authenticated principal changes,
     * and keep it when only a credential for the same principal rotates. */
    uint8_t configuration_fingerprint[32];
} metask_agentcore_mcp_server_v1;

typedef struct {
    uint32_t struct_size;
    uint32_t reserved0;
    uint64_t desired_revision;
    const metask_agentcore_mcp_server_v1 *servers;
    uint64_t server_count;
    uint64_t reserved[4];
} metask_agentcore_mcp_configuration_v1;

typedef struct {
    uint32_t struct_size;
    uint32_t disposition_code;
    uint64_t desired_revision;
    uint64_t active_revision;
    uint64_t catalog_generation;
    uint64_t reserved[4];
} metask_agentcore_mcp_apply_report_v1;

typedef struct {
    uint32_t struct_size;
    uint32_t reserved0;
    uint64_t max_servers;
    uint64_t max_namespace_bytes;
    uint64_t max_issues;
    uint64_t reserved[4];
} metask_agentcore_mcp_catalog_limits_v1;

/* Revision 30: a model price in USD per million tokens. model is non-empty
 * UTF-8 of at most METASK_AGENTCORE_MAX_MODEL_PRICE_MODEL_BYTES_V1 bytes and
 * also matches a model named with a leading "provider/" segment; prices are
 * finite and non-negative. */
typedef struct {
    uint32_t struct_size;
    uint32_t reserved0;
    metask_agentcore_bytes_view_v1 model;
    double input_per_mtok;
    double output_per_mtok;
    double cache_read_per_mtok;
    double cache_write_per_mtok;
    uint64_t reserved[2];
} metask_agentcore_model_price_v1;

/* Revision 30: settings of the library's process state, borrowed for the
 * runtime->create call. They are process-wide, not per Runtime. The first
 * create that passes settings validates all of them and applies them before
 * anything else in that create, so before the library creates any I/O; they
 * stay applied if the create then fails for another reason. A later create may
 * pass equal settings; different ones are INVALID_ARGUMENT and change nothing.
 * Null settings change nothing. Nothing is applied when create fails on them.
 * - log_level_code: LOG_LEVEL_FROM_ENVIRONMENT keeps METACODES_LOG; another
 *   code sets the default level before the library writes any log line.
 *   log_modules is then a comma-separated list of module:level entries
 *   (debug, info, warn, error), and must be empty with
 *   LOG_LEVEL_FROM_ENVIRONMENT.
 * - log_file: empty keeps METACODES_LOG_FILE; otherwise an absolute path the
 *   library appends its log to (created 0644). A file the library cannot open
 *   fails create with INVALID_ARGUMENT.
 * - log_stderr_code: LOG_STDERR_SUPPRESSED stops the library writing its log
 *   to stderr, as a Host that draws on the terminal needs.
 * - state_dir: empty resolves the state root from the environment; otherwise
 *   the absolute state root the library reads and writes.
 * - sessions_dir: empty resolves the saved-session root from
 *   METACODES_SESSIONS_DIR and falls back to the resolved state root;
 *   otherwise the absolute root where saved sessions and their transcripts,
 *   locks, journals, spans, and artifacts are stored.
 * - model_prices: the configured price table; zero entries install none.
 * - install_layout_code: INSTALL_LAYOUT_RELEASE resolves bundled executables
 *   (ripgrep) beside the executable before PATH.
 * - signal_policy_code: SIGNAL_POLICY_SIGPIPE_IGNORED declares SIGPIPE
 *   ignored for the process; every I/O the library creates keeps it ignored,
 *   and destroying it leaves SIGPIPE ignored. It must come with the first
 *   create: once the library has created I/O without it, the declaration is
 *   INVALID_ARGUMENT. It cannot be withdrawn.
 * - telemetry_code: TELEMETRY_ON records each Run's spans in the Session's
 *   transcript directory and starts the OTLP exporter the OTEL_* environment
 *   configures, as the CLI does; TELEMETRY_OFF records nothing.
 * - kg_service_executable: empty never starts a knowledge-graph service;
 *   otherwise the absolute path of an executable that serves
 *   `<exe> --state-dir <root> kgd` (the metacodes CLI does). A Session whose
 *   graph finds the install's service down starts it with this executable,
 *   as the CLI starts it with its own. */
typedef struct {
    uint32_t struct_size;
    uint32_t log_level_code;
    metask_agentcore_bytes_view_v1 log_modules;
    metask_agentcore_bytes_view_v1 log_file;
    metask_agentcore_bytes_view_v1 state_dir;
    const metask_agentcore_model_price_v1 *model_prices;
    uint64_t model_price_count;
    uint32_t log_stderr_code;
    uint32_t install_layout_code;
    uint32_t signal_policy_code;
    uint32_t telemetry_code;
    metask_agentcore_bytes_view_v1 kg_service_executable;
    metask_agentcore_bytes_view_v1 writer_product;
    metask_agentcore_bytes_view_v1 sessions_dir;
} metask_agentcore_runtime_settings_v1;

typedef struct {
    uint32_t struct_size;
    uint32_t reserved0;
    const metask_agentcore_bytes_view_v1 *builtin_tools;
    uint64_t builtin_tool_count;
    const metask_agentcore_host_tool_v1 *host_tools;
    uint64_t host_tool_count;
    const metask_agentcore_mcp_server_v1 *mcp_servers;
    uint64_t mcp_server_count;
    const metask_agentcore_mcp_catalog_limits_v1 *mcp_catalog_limits;
    /* Revision 24 (issue #277): nonzero admits the team tools (TeamCreate /
     * TeamDelete / SendMessage / SpawnTeammate) into the catalog so a team
     * Session can select them. Teams are opt-in; zero keeps them out. */
    uint64_t enable_teams;
    /* Revision 30: a set of METASK_AGENTCORE_PREVIEW_* bits; 0 enables no
     * preview feature and an unknown bit is INVALID_ARGUMENT. */
    uint64_t preview;
    /* Revision 30 (#1046): 1 lets a Run whose tool rounds stay silent receive
     * the bounded progress-update reminder; 0 (the default) never sends it. */
    uint64_t progress_updates;
    /* Revision 30: nullable, borrowed for the call. Process-wide: see
     * metask_agentcore_runtime_settings_v1. */
    const metask_agentcore_runtime_settings_v1 *settings;
} metask_agentcore_runtime_config_v1;

/* Explicit executable authority. root is an absolute package directory with
 * strict plugin.json/process.json metadata. AgentCore copies retained state
 * before RuntimeApiV1.create returns. */
typedef struct {
    uint32_t struct_size;
    uint32_t layer_code;
    metask_agentcore_bytes_view_v1 root;
    uint64_t reserved[3];
} metask_agentcore_process_plugin_source_v1;

/* Kept separate from runtime_config_v1 so executable extensions never
 * reinterpret fields that an earlier revision required to be zero. */
typedef struct {
    uint32_t struct_size;
    uint32_t reserved0;
    const metask_agentcore_process_plugin_source_v1 *process_plugins;
    uint64_t process_plugin_count;
    const metask_agentcore_host_stream_tool_v1 *host_stream_tools;
    uint64_t host_stream_tool_count;
    uint64_t reserved[4];
} metask_agentcore_runtime_plugin_config_v1;

typedef uint32_t (*metask_agentcore_on_event_fn_v1)(
    void *, const metask_agentcore_run_context_v1 *, metask_agentcore_bytes_view_v1);
typedef uint32_t (*metask_agentcore_on_ui_request_fn_v1)(
    void *, const metask_agentcore_run_context_v1 *,
    metask_agentcore_bytes_view_v1, metask_agentcore_owned_bytes_v1 *);
typedef void (*metask_agentcore_release_response_fn_v1)(
    void *, metask_agentcore_owned_bytes_v1 *);
typedef uint32_t (*metask_agentcore_on_pending_input_fn_v1)(
    void *, const metask_agentcore_run_context_v1 *);

/* Permission UI requests are the exact flat agentcore Permission v1 JSON
 * shape. Revision 36 adds to "tool" one optional member, "server": the MCP
 * server's name, present only for namespace "mcp" (the Tool's model name is
 * mcp__<server>__<name>). It is not part of the binding. Revision 36 adds one
 * optional member, "reason": it is present only
 * as "credential_to_file" for a Bash or Monitor call that writes a stored
 * password to a file or exports a keychain (that request also has
 * hard_to_undo true and offers no always answer); every other request omits
 * it. Responses echo request_id and policy_generation; Session choices
 * additionally echo candidate.rule_id. CoreEvent permission_provenance carries
 * identities and digests but never raw Tool arguments or credentials. */
typedef struct {
    uint32_t struct_size;
    uint32_t reserved0;
    void *ctx;
    metask_agentcore_on_event_fn_v1 on_event;
    metask_agentcore_on_ui_request_fn_v1 on_ui_request;
    metask_agentcore_release_response_fn_v1 release_response;
    uint64_t reserved[4];
    uint64_t flags;
    metask_agentcore_on_pending_input_fn_v1 on_pending_input;
} metask_agentcore_session_callbacks_v1;

/* Default-deny authorization over concrete skill_id values from exactly one
 * complete catalog descriptor. Empty grants deny every Skill. */
typedef struct {
    uint32_t struct_size;
    uint32_t reserved0;
    const metask_agentcore_bytes_view_v1 *granted_skill_ids;
    uint64_t granted_skill_id_count;
    /* NULL, or one METASK_AGENTCORE_SKILL_STATE_* per granted id. */
    const uint32_t *granted_skill_states;
    uint64_t reserved[3];
} metask_agentcore_skill_policy_v1;

typedef struct {
    uint32_t struct_size;
    uint32_t reserved0;
    const metask_agentcore_bytes_view_v1 *allow;
    uint64_t allow_count;
    const metask_agentcore_bytes_view_v1 *ask;
    uint64_t ask_count;
    const metask_agentcore_bytes_view_v1 *deny;
    uint64_t deny_count;
    uint64_t reserved[4];
} metask_agentcore_permission_rule_set_v1;

typedef struct {
    uint32_t struct_size;
    uint32_t reserved0;
    uint8_t server_binding_identity[32];
    metask_agentcore_bytes_view_v1 tool_name;
    uint64_t reserved[3];
} metask_agentcore_mcp_selector_v1;

typedef struct {
    uint32_t struct_size;
    uint32_t reserved0;
    const metask_agentcore_mcp_selector_v1 *selectors;
    uint64_t selector_count;
    uint64_t reserved[4];
} metask_agentcore_mcp_selection_v1;

typedef struct {
    uint32_t struct_size;
    uint32_t reserved0;
    uint64_t hard_bytes;
    uint64_t soft_bytes;
    uint64_t input_cap_bytes;
    uint64_t provider_request_cap_bytes;
    uint64_t provider_result_cap_bytes;
    uint64_t tool_result_cap_bytes;
    uint64_t mcp_result_cap_bytes;
    uint64_t audit_reserve_bytes;
    uint64_t terminal_reserve_bytes;
    uint64_t reserved[4];
} metask_agentcore_durable_budget_profile_v1;

typedef struct {
    uint32_t struct_size;
    uint32_t reserved0;
    uint64_t max_input_tokens;
    uint64_t max_tokens;
    uint64_t reserved[6];
} metask_agentcore_model_profile_v1;

/* Revision 21: one Host statement about one model's image input; from
 * Revision 32 also its token limits. `model` is non-empty UTF-8 of at most
 * METASK_AGENTCORE_MAX_MODEL_CAPABILITY_MODEL_BYTES_V1 bytes, matched against
 * the model a request names ignoring case. */
typedef struct {
    uint32_t struct_size;
    /* Zero, METASK_AGENTCORE_CAPABILITY_SUPPORTED or _UNSUPPORTED. */
    uint32_t image_input_code;
    metask_agentcore_bytes_view_v1 model;
    const metask_agentcore_model_profile_v1 *profile;
    uint64_t reserved1;
} metask_agentcore_model_capability_v1;

/* Revision 24 (issue #277) team role codes for
 * metask_agentcore_team_config_v1. */
#define METASK_AGENTCORE_TEAM_ROLE_LEAD 1u
#define METASK_AGENTCORE_TEAM_ROLE_MEMBER 2u
#define METASK_AGENTCORE_MAX_TEAM_NAME_BYTES_V1 64u
#define METASK_AGENTCORE_MAX_TEAM_MEMBER_BYTES_V1 64u

/* Revision 24: a Session's team membership (issue #277). The lead's team_name
 * may be empty — its TeamCreate names the team; a member names the team it
 * joins and carries the lead's session id and a fresh lease. */
typedef struct {
    uint32_t struct_size;
    /* METASK_AGENTCORE_TEAM_ROLE_LEAD or _MEMBER. */
    uint32_t role_code;
    /* Member: the team to join (required). Lead: empty, or the team name. */
    metask_agentcore_bytes_view_v1 team_name;
    /* Member only: this member's name (required). */
    metask_agentcore_bytes_view_v1 member_name;
    /* Member only: the lead's session id (24 lowercase hex) it joins under. */
    metask_agentcore_bytes_view_v1 lead_session_id;
    /* Member only: a fresh per-spawn lease (24 lowercase hex). */
    metask_agentcore_bytes_view_v1 member_lease;
    uint64_t reserved[2];
} metask_agentcore_team_config_v1;

/* Current Host authority is shared by fresh creation and restore. Restore
 * intersects this authority with checkpoint state; it never accepts a Host
 * supplied logical Session ID and never widens historical authority. */
typedef struct {
    uint32_t struct_size;
    uint32_t provider_kind_code;
    uint32_t permission_mode_code;
    uint32_t shell_policy_code;
    /* 1..MAX_CREDENTIAL_BYTES_V1 bytes of printable ASCII (0x21-0x7E), the
     * rule session->update_credential applies too. */
    metask_agentcore_bytes_view_v1 api_key;
    metask_agentcore_bytes_view_v1 base_url;
    metask_agentcore_bytes_view_v1 workspace_root;
    metask_agentcore_bytes_view_v1 workspace_home;
    /* Selects the Runtime catalog's built-in and Host-registered tools the
     * Session offers. ReadArtifact is offered automatically; mcp_selection
     * and the Skill catalog can offer further tools. No permission mode adds
     * a tool: under PERMISSION_FULL_ACCESS a list without Read leaves Read
     * unavailable. */
    const metask_agentcore_bytes_view_v1 *allowed_tools;
    uint64_t allowed_tool_count;
    metask_agentcore_skill_catalog *skill_catalog;
    const metask_agentcore_skill_policy_v1 *skill_policy;
    const metask_agentcore_permission_rule_set_v1 *permission_rules;
    const metask_agentcore_mcp_selection_v1 *mcp_selection;
    const metask_agentcore_durable_budget_profile_v1 *durable_budget;
    /* One METASK_AGENTCORE_RUN_JOURNAL_* value. Durable mode writes the
     * unified provider/tool intent-result journal below workspace_home. */
    uint32_t run_journal_mode_code;
    /* METASK_AGENTCORE_PROTOCOL_DEFAULT, or a protocol code defined for
     * provider_kind_code. No URL or model-name inference is performed. */
    uint32_t protocol_kind_code;
    /* Revision 21: borrowed for the call; null with a zero count makes no
     * statement. At most METASK_AGENTCORE_MAX_MODEL_CAPABILITIES_V1 entries,
     * each naming a distinct model. A declaration outranks the built-in model
     * family table, and its token limits outrank models.toml and the provider
     * catalog, for the Session's model, every set_model target, and its
     * tool-scoped providers; restore uses the current Host's declarations. */
    const metask_agentcore_model_capability_v1 *model_capabilities;
    uint64_t model_capability_count;
    /* Revision 24 (issue #277): this Session's place in a host-scheduled team,
     * borrowed for the call. Null is no team. Requires the Runtime's
     * enable_teams. */
    const metask_agentcore_team_config_v1 *team;
} metask_agentcore_session_host_config_v1;

/* One edit of the kernel system-prompt sections. PROMPT_OP_ADD adds a
 * host:<name> section with non-empty text at `order` (ties broken by id).
 * PROMPT_OP_REPLACE gives a replaceable or removable metacodes:<name> section
 * non-empty text; `order` is zero. PROMPT_OP_REMOVE drops a removable
 * metacodes:<name> section; text is canonical empty, order and interpolate
 * zero. With interpolate == 1, {{model}}, {{workspace_root}} and {{platform}}
 * are substituted and any other {{...}} refuses the profile. */
typedef struct {
    uint32_t struct_size;
    uint32_t op_code;
    metask_agentcore_bytes_view_v1 id;
    int64_t order;
    metask_agentcore_bytes_view_v1 text;
    uint32_t interpolate;
    uint32_t reserved0;
    uint64_t reserved[2];
} metask_agentcore_prompt_section_v1;

/* Edits applied in order to the kernel sections; borrowed for the call. Null,
 * or zero sections, is the kernel prompt byte for byte. */
typedef struct {
    uint32_t struct_size;
    uint32_t reserved0;
    const metask_agentcore_prompt_section_v1 *sections;
    uint64_t section_count;
    uint64_t reserved[4];
} metask_agentcore_prompt_profile_v1;

/* Revision 23: a new goal for goal->set, borrowed for the call. It replaces any
 * goal: a new id, usage from zero, status active. */
typedef struct metask_agentcore_goal_set_v1 {
    uint32_t struct_size;
    uint32_t reserved0;
    /* Trimmed, then 1..MAX_GOAL_OBJECTIVE_CODEPOINTS_V1 code points of UTF-8. */
    metask_agentcore_bytes_view_v1 objective;
    /* Tokens the goal may use (non-cached input plus output); 0 = no budget. */
    uint64_t token_budget;
    uint64_t reserved[3];
} metask_agentcore_goal_set_v1;

/* Revision 23: changes for goal->update, borrowed for the call and applied
 * together or not at all - objective, then budget, then action. */
typedef struct metask_agentcore_goal_update_v1 {
    uint32_t struct_size;
    /* A non-empty set of GOAL_FIELD_* bits. A field without its bit is zero. */
    uint32_t fields;
    /* With GOAL_FIELD_OBJECTIVE: the new objective (same rules as set). */
    metask_agentcore_bytes_view_v1 objective;
    /* With GOAL_FIELD_TOKEN_BUDGET: the new budget; 0 clears it. */
    uint64_t token_budget;
    /* With GOAL_FIELD_ACTION: one GOAL_ACTION_* value. */
    uint32_t action_code;
    uint32_t reserved0;
    uint64_t reserved[3];
} metask_agentcore_goal_update_v1;

/* One Host fact for a single Run, rendered with the Run's other blocks into one
 * <system-reminder> text that leads the Run's user record. */
typedef struct {
    uint32_t struct_size;
    uint32_t reserved0;
    metask_agentcore_bytes_view_v1 label;
    metask_agentcore_bytes_view_v1 text;
    uint64_t reserved[2];
} metask_agentcore_context_block_v1;

typedef struct {
    uint32_t struct_size;
    uint32_t reserved0;
    const metask_agentcore_session_host_config_v1 *host;
    metask_agentcore_bytes_view_v1 model;
    /* Optional. Frozen into the Session and its checkpoints at creation and
     * replaced only through session_control->set_prompt_profile while idle. */
    const metask_agentcore_prompt_profile_v1 *prompt_profile;
    /* 1: the Session saves its conversation under
     * <state root>/projects/<workspace hash>/<session id>/ as the CLI does. */
    uint32_t persist_transcript;
    /* RUN_CONTROL_* bits; 0 keeps a Session closed after an abandoned Run and
     * ignores the project's rule bundle. Any bit needs a durable Run journal. */
    uint32_t run_control_flags;
    /* Non-empty: open that saved Session instead of a fresh one. */
    metask_agentcore_bytes_view_v1 saved_session_id;
    /* Non-empty: a fresh Session under this id instead of a generated one.
     * Exclusive with saved_session_id. */
    metask_agentcore_bytes_view_v1 new_session_id;
    /* METASK_AGENTCORE_AUTO_TITLE_*: DEFAULT (0) leaves auto-title off;
     * ON (1) opts in subject to config.json/METACODES_AUTO_TITLE/budget/matrix;
     * OFF (2) disables it. */
    uint32_t auto_title_code;
    uint32_t sync_gate_code;
} metask_agentcore_session_create_config_v1;

/* Revision 26: `priority` ranks this source against the other sources of its
 * scope (see metask_agentcore_skill_catalog_query_v1); reserved fields are
 * zero. */
typedef struct {
    uint32_t struct_size;
    uint32_t scope_code;
    metask_agentcore_bytes_view_v1 root;
    metask_agentcore_bytes_view_v1 source_instance_id;
    int32_t priority;
    uint32_t reserved0;
    /* Empty, or the prefix of every Skill's invocation name: "<namespace>:<name>". */
    metask_agentcore_bytes_view_v1 skill_namespace;
} metask_agentcore_skill_source_v1;

/* Resolves one complete Workspace authority. The raw function-table slot keeps
 * its historical name; SDKs expose this as resolveWorkspaceSkillCatalog.
 * Revision 26 source priorities: for one invocation name a Workspace candidate
 * beats every User candidate; within that scope the highest source priority
 * wins, and a tie at the highest is a source_conflict. 0 is the priority of
 * every unconfigured source, so zeroed fields keep the earlier resolution. The
 * two default_*_source_priority fields set it for
 * <workspace_home>/.agents/skills and <workspace_root>/.agents/skills;
 * default_user_source_priority is ignored when the canonical home and root
 * are equal, since only the Workspace default source is registered then. */
typedef struct {
    uint32_t struct_size;
    uint32_t reserved0;
    metask_agentcore_bytes_view_v1 workspace_root;
    metask_agentcore_bytes_view_v1 workspace_home;
    metask_agentcore_bytes_view_v1 workspace_epoch;
    const metask_agentcore_skill_source_v1 *additional_sources;
    uint64_t additional_source_count;
    int32_t default_user_source_priority;
    int32_t default_workspace_source_priority;
} metask_agentcore_skill_catalog_query_v1;

/* One ordered part of a RUN_INPUT_MULTIMODAL user record. Exactly the fields
 * of the declared kind are populated; every other view is canonical empty.
 * PART_TEXT carries non-empty UTF-8 `text`. PART_IMAGE carries `media_type`
 * (image/png, image/jpeg, image/gif, or image/webp) plus non-empty standard
 * base64 `data` bounded by METASK_AGENTCORE_MAX_RUN_INPUT_IMAGE_DATA_BYTES_V1.
 */
typedef struct {
    uint32_t struct_size;
    uint32_t kind_code;
    metask_agentcore_bytes_view_v1 text;
    metask_agentcore_bytes_view_v1 media_type;
    metask_agentcore_bytes_view_v1 data;
    uint64_t reserved[2];
} metask_agentcore_run_input_part_v1;

typedef struct {
    uint32_t struct_size;
    uint32_t kind_code;
    metask_agentcore_bytes_view_v1 text;
    metask_agentcore_bytes_view_v1 skill_id;
    metask_agentcore_bytes_view_v1 catalog_revision;
    metask_agentcore_bytes_view_v1 arguments_json;
    /* RUN_INPUT_MULTIMODAL only: 1..MAX_RUN_INPUT_PARTS_V1 ordered parts,
     * borrowed for the synchronous call. Null with zero count otherwise. */
    const metask_agentcore_run_input_part_v1 *parts;
    uint64_t part_count;
    uint64_t reserved[2];
} metask_agentcore_run_input_v1;

typedef struct {
    uint32_t struct_size;
    uint32_t max_turns;
    /* Optional per-Run Host context for RUN_INPUT_TEXT, RUN_INPUT_MULTIMODAL and
     * RUN_INPUT_SKILL, borrowed for the call. Null with zero count adds nothing. */
    const metask_agentcore_context_block_v1 *context_blocks;
    uint64_t context_block_count;
    /* Revision 22: one METASK_AGENTCORE_TIME_CONTEXT_* value; zero is SYSTEM. */
    uint32_t time_context_code;
    /* Revision 22: minutes east of UTC under TIME_CONTEXT_UTC_OFFSET
     * (METASK_AGENTCORE_MIN/MAX_UTC_OFFSET_MINUTES_V1); zero otherwise. */
    int32_t utc_offset_minutes;
    /* Revision 28 (#452): how many more times this Run may re-issue a request
     * whose accepted stream failed without an answer (a stall, a stream that
     * ended before its stop report, a dropped connection) after it showed
     * output, 0..MAX_STREAM_RETRY_BUDGET_V1, beyond the one re-issue every
     * request has of its own while it started no tool call (#461). Each
     * re-issue closes its segment `discarded`, withdraws any thinking with
     * `thinking_discarded`, and emits `retry_notice` before a cancellable
     * 1000 ms then 3000 ms backoff. Zero grants nothing beyond that one. */
    uint32_t stream_retry_budget;
    uint32_t reserved0;
} metask_agentcore_run_options_v1;

/* The two input counts (Revision 20) are defined on every session_run_input
 * return, OK or not, and are zero when no Run was admitted. Inputs whose
 * receipt sequence is at most input_adopted_count reached the Conversation;
 * the rest of the input_accepted_count never will. */
typedef struct {
    uint32_t struct_size;
    uint32_t stop_reason_code;
    uint32_t turns;
    uint32_t tool_calls;
    uint32_t checkpoint_outcome_code;
    uint32_t result_flags;
    uint64_t durable_usage_bytes;
    uint64_t required_checkpoint_bytes;
    uint32_t input_accepted_count;
    uint32_t input_adopted_count;
    uint32_t transcript_outcome_code;
    uint32_t transcript_error_code;
    uint64_t reserved[2];
} metask_agentcore_run_result_v1;

/* Host input for the active Run (session->submit_input, Revision 20).
 * input_id is non-zero and unique among the inputs the Run has accepted; text
 * is non-empty UTF-8 with a non-whitespace byte, borrowed for the call and
 * appended to the Conversation verbatim. */
typedef struct {
    uint32_t struct_size;
    uint32_t reserved0;
    uint64_t input_id;
    metask_agentcore_bytes_view_v1 text;
    uint64_t reserved[2];
} metask_agentcore_submitted_input_v1;

/* Written only on OK. sequence is the 1-based acceptance position within the
 * Run; adoption follows it. */
typedef struct {
    uint32_t struct_size;
    uint32_t sequence;
    uint64_t reserved[2];
} metask_agentcore_input_receipt_v1;

typedef struct {
    uint32_t struct_size;
    uint32_t outcome_code;
    uint64_t before_context_tokens;
    uint64_t after_context_tokens;
    uint64_t input_tokens;
    uint64_t output_tokens;
    uint64_t cache_read_input_tokens;
    uint64_t cache_creation_input_tokens;
    /* Revision 31: the model's input window and the context size a manual
     * compact acts past (half the window); below it the outcome is
     * METASK_AGENTCORE_COMPACT_NO_CHANGE with no provider request. */
    uint64_t window_tokens;
    uint64_t manual_compact_threshold;
    uint32_t transcript_outcome_code;
    uint32_t transcript_error_code;
    uint64_t reserved[1];
} metask_agentcore_compact_result_v1;

typedef struct {
    uint32_t struct_size;
    uint32_t reserved0;
    uint64_t hard_bytes;
    uint64_t max_section_bytes;
    uint64_t max_string_bytes;
    uint64_t max_messages;
    uint64_t max_blocks_per_message;
    uint32_t chunk_bytes;
    uint32_t reserved1;
    uint64_t reserved[4];
} metask_agentcore_checkpoint_limits_v1;

typedef uint32_t (*metask_agentcore_checkpoint_write_fn_v1)(
    void *, metask_agentcore_bytes_view_v1);
typedef struct {
    uint32_t struct_size;
    uint32_t reserved0;
    void *ctx;
    metask_agentcore_checkpoint_write_fn_v1 write;
    uint64_t reserved[4];
} metask_agentcore_checkpoint_sink_v1;

typedef uint32_t (*metask_agentcore_checkpoint_read_fn_v1)(
    void *, uint8_t *, uint64_t, uint64_t *);
typedef struct {
    uint32_t struct_size;
    uint32_t reserved0;
    void *ctx;
    metask_agentcore_checkpoint_read_fn_v1 read;
    uint64_t reserved[4];
} metask_agentcore_checkpoint_source_v1;

typedef struct {
    uint32_t struct_size;
    uint32_t reserved0;
    const metask_agentcore_checkpoint_limits_v1 *limits;
    const metask_agentcore_checkpoint_sink_v1 *sink;
    uint64_t reserved[4];
} metask_agentcore_checkpoint_export_config_v1;

typedef struct {
    uint32_t struct_size;
    uint32_t reserved0;
    uint64_t checkpoint_generation;
    uint64_t total_bytes;
    uint64_t chunk_count;
    uint8_t digest[32];
    uint64_t reserved[4];
} metask_agentcore_checkpoint_export_result_v1;

typedef struct {
    uint32_t struct_size;
    uint32_t reserved0;
    const metask_agentcore_session_host_config_v1 *host;
    const metask_agentcore_checkpoint_source_v1 *source;
    const metask_agentcore_checkpoint_limits_v1 *limits;
    uint32_t run_control_flags;
    uint32_t reserved1;
    uint64_t reserved[3];
} metask_agentcore_session_restore_config_v1;

typedef struct {
    uint32_t struct_size;
    uint32_t reserved0;
    const metask_agentcore_session_create_config_v1 *create_config;
    const metask_agentcore_session_restore_config_v1 *restore_config;
    metask_agentcore_bytes_view_v1 initial_goal_json;
    uint32_t restore_transcript;
    uint32_t sync_gate_code;
} metask_agentcore_session_initialize_config_v1;

typedef uint32_t (*metask_agentcore_runtime_create_fn_v1)(
    const metask_agentcore_runtime_config_v1 *,
    const metask_agentcore_runtime_plugin_config_v1 *,
    metask_agentcore_runtime **, metask_agentcore_owned_bytes_v1 *);
typedef uint32_t (*metask_agentcore_runtime_destroy_fn_v1)(
    metask_agentcore_runtime *, metask_agentcore_owned_bytes_v1 *);
/* Revision 30: the library's process-wide child-process serial lock. A Host
 * that creates child processes itself holds it from creating the pipes or
 * inheritable handles a child receives until it has closed its copies of the
 * child's ends, so neither side forks while the other's ends can leak. Any
 * thread; never held across a call into the library. */
typedef void (*metask_agentcore_lock_process_spawn_fn_v1)(void);
typedef void (*metask_agentcore_unlock_process_spawn_fn_v1)(void);
typedef uint32_t (*metask_agentcore_runtime_query_skill_catalog_fn_v1)(
    metask_agentcore_runtime *, const metask_agentcore_skill_catalog_query_v1 *,
    metask_agentcore_skill_catalog **, metask_agentcore_owned_bytes_v1 *,
    metask_agentcore_owned_bytes_v1 *);
typedef uint32_t (*metask_agentcore_skill_catalog_release_fn_v1)(
    metask_agentcore_skill_catalog *, metask_agentcore_owned_bytes_v1 *);
typedef uint32_t (*metask_agentcore_runtime_refresh_mcp_fn_v1)(
    metask_agentcore_runtime *, uint64_t *, metask_agentcore_owned_bytes_v1 *);
typedef uint32_t (*metask_agentcore_runtime_describe_mcp_fn_v1)(
    metask_agentcore_runtime *, metask_agentcore_owned_bytes_v1 *,
    metask_agentcore_owned_bytes_v1 *);
typedef uint32_t (*metask_agentcore_runtime_apply_mcp_configuration_fn_v1)(
    metask_agentcore_runtime *, const metask_agentcore_mcp_configuration_v1 *,
    metask_agentcore_mcp_apply_report_v1 *, metask_agentcore_owned_bytes_v1 *);
typedef uint32_t (*metask_agentcore_session_create_fn_v1)(
    metask_agentcore_runtime *, const metask_agentcore_session_create_config_v1 *,
    const metask_agentcore_session_callbacks_v1 *, metask_agentcore_session **,
    metask_agentcore_owned_bytes_v1 *);
typedef uint32_t (*metask_agentcore_session_restore_fn_v1)(
    metask_agentcore_runtime *, const metask_agentcore_session_restore_config_v1 *,
    const metask_agentcore_session_callbacks_v1 *, metask_agentcore_session **,
    metask_agentcore_owned_bytes_v1 *, metask_agentcore_owned_bytes_v1 *);
typedef uint32_t (*metask_agentcore_session_initialize_fn_v1)(
    metask_agentcore_runtime *, const metask_agentcore_session_initialize_config_v1 *,
    const metask_agentcore_session_callbacks_v1 *, metask_agentcore_session **,
    metask_agentcore_owned_bytes_v1 *, metask_agentcore_owned_bytes_v1 *);
typedef uint32_t (*metask_agentcore_session_destroy_fn_v1)(
    metask_agentcore_session *, metask_agentcore_owned_bytes_v1 *);
typedef uint32_t (*metask_agentcore_session_poll_events_fn_v1)(
    metask_agentcore_session *, metask_agentcore_owned_bytes_v1 *);
typedef uint32_t (*metask_agentcore_session_append_input_fn_v1)(
    metask_agentcore_session *, const metask_agentcore_run_input_v1 *, metask_agentcore_owned_bytes_v1 *);
typedef uint32_t (*metask_agentcore_session_stop_background_fn_v1)(
    metask_agentcore_session *, metask_agentcore_owned_bytes_v1 *);
typedef uint32_t (*metask_agentcore_session_describe_fn_v1)(
    metask_agentcore_session *, metask_agentcore_owned_bytes_v1 *,
    metask_agentcore_owned_bytes_v1 *);
typedef uint32_t (*metask_agentcore_session_set_model_fn_v1)(
    metask_agentcore_session *, metask_agentcore_bytes_view_v1,
    metask_agentcore_owned_bytes_v1 *);
/* The Skill table exposes this atomic Catalog + Policy transaction as
 * bind_policy. */
typedef uint32_t (*metask_agentcore_session_bind_skills_fn_v1)(
    metask_agentcore_session *, metask_agentcore_skill_catalog *,
    const metask_agentcore_skill_policy_v1 *, metask_agentcore_owned_bytes_v1 *);
typedef uint32_t (*metask_agentcore_session_update_permission_rules_fn_v1)(
    metask_agentcore_session *, const metask_agentcore_permission_rule_set_v1 *,
    metask_agentcore_owned_bytes_v1 *);
typedef uint32_t (*metask_agentcore_session_update_mcp_fn_v1)(
    metask_agentcore_session *, const metask_agentcore_mcp_selection_v1 *,
    metask_agentcore_owned_bytes_v1 *);
typedef uint32_t (*metask_agentcore_session_run_input_fn_v1)(
    metask_agentcore_session *, uint64_t, const metask_agentcore_run_input_v1 *,
    const metask_agentcore_run_options_v1 *, metask_agentcore_run_result_v1 *,
    metask_agentcore_owned_bytes_v1 *);
typedef uint32_t (*metask_agentcore_session_abort_fn_v1)(
    metask_agentcore_session *, uint64_t, uint32_t,
    metask_agentcore_owned_bytes_v1 *);
/* Revision 20. Queues more user text for the active Run, appended to the
 * Conversation at its next turn boundary. Like abort it may overlap the
 * matching Run, from any thread or from inside that Run's callbacks. */
typedef uint32_t (*metask_agentcore_session_submit_input_fn_v1)(
    metask_agentcore_session *, uint64_t,
    const metask_agentcore_submitted_input_v1 *,
    metask_agentcore_input_receipt_v1 *, metask_agentcore_owned_bytes_v1 *);
/* Revision 25 (#336). Replaces the Session's provider credential in place:
 * a request reads the credential when it is sent, so every request sent after
 * OK uses it, retries, earlier-created providers and requests still waiting
 * for a connection included; a request already sent keeps the old one and is
 * not interrupted. Provider, scheme, base URL and
 * model stay. Like abort it may overlap a Run, from any thread or from inside
 * that Run's callbacks; concurrent calls are linearized. The credential is
 * borrowed for the call: 1..MAX_CREDENTIAL_BYTES_V1 bytes of printable ASCII
 * (0x21-0x7E). Every refusal keeps the previous credential. Never BUSY. */
typedef uint32_t (*metask_agentcore_session_update_credential_fn_v1)(
    metask_agentcore_session *, metask_agentcore_bytes_view_v1,
    metask_agentcore_owned_bytes_v1 *);
typedef uint32_t (*metask_agentcore_session_compact_fn_v1)(
    metask_agentcore_session *, uint64_t, metask_agentcore_compact_result_v1 *,
    metask_agentcore_owned_bytes_v1 *);
typedef uint32_t (*metask_agentcore_session_abort_compact_fn_v1)(
    metask_agentcore_session *, uint64_t, metask_agentcore_owned_bytes_v1 *);
typedef uint32_t (*metask_agentcore_session_export_increment_fn_v1)(
    metask_agentcore_session *, const metask_agentcore_checkpoint_export_config_v1 *,
    const metask_agentcore_checkpoint_sink_v1 *, const uint8_t (*)[32], uint64_t *,
    metask_agentcore_checkpoint_export_result_v1 *, metask_agentcore_owned_bytes_v1 *);
typedef uint32_t (*metask_agentcore_session_export_checkpoint_fn_v1)(
    metask_agentcore_session *, const metask_agentcore_checkpoint_export_config_v1 *,
    metask_agentcore_checkpoint_export_result_v1 *, metask_agentcore_owned_bytes_v1 *);
/* Replaces the prompt profile while idle; null clears it. The next Run renders
 * from it: one prompt-cache boundary, announced by its prompt_manifest event. */
typedef uint32_t (*metask_agentcore_session_set_prompt_profile_fn_v1)(
    metask_agentcore_session *, const metask_agentcore_prompt_profile_v1 *,
    metask_agentcore_owned_bytes_v1 *);
/* Replaces the permission mode (one METASK_AGENTCORE_PERMISSION_* code) while
 * idle. A change starts a new policy generation and revokes every Session
 * grant; the next permission decision uses the new mode. The current mode is
 * a no-op. Any failure leaves mode, generation and grants unchanged. */
typedef uint32_t (*metask_agentcore_session_update_permission_mode_fn_v1)(
    metask_agentcore_session *, uint32_t, metask_agentcore_owned_bytes_v1 *);
/* Revision 27 (#441): edit-and-rerun's history change, idle-only. Drops the
 * user message at the 1-based position (counted over the full history, as
 * describe's conversation.message_count counts) and everything after it; the
 * next Run's input then takes its place after exactly the context before it.
 * Zero is INVALID_ARGUMENT; MESSAGE_POSITION_OUT_OF_RANGE, NOT_USER_MESSAGE and
 * MESSAGE_POSITION_COMPACTED refuse a position and change nothing. Context
 * only: files and other effects of the dropped turns stay. */
typedef uint32_t (*metask_agentcore_session_rewind_to_user_message_fn_v1)(
    metask_agentcore_session *, uint64_t, metask_agentcore_owned_bytes_v1 *);
/* Revision 23. Writes the Session's goal as JSON, {"goal":null} or
 * {"goal":{...}}. Like describe it is BUSY while a Run, compact, checkpoint or
 * mutation is in progress; a Run reports goal changes as goal_updated events. */
typedef uint32_t (*metask_agentcore_goal_get_fn_v1)(
    metask_agentcore_session *, metask_agentcore_owned_bytes_v1 *,
    metask_agentcore_owned_bytes_v1 *);
/* Revision 23. Replaces any goal with a new active one while idle. Every
 * refusal leaves the goal unchanged; goal->get reads the result. */
typedef uint32_t (*metask_agentcore_goal_set_fn_v1)(
    metask_agentcore_session *, const metask_agentcore_goal_set_v1 *,
    metask_agentcore_owned_bytes_v1 *);
/* Revision 23. Applies an update while idle, all of it or none. GOAL_CONFLICT
 * for no goal or a refused action; nothing changes. */
typedef uint32_t (*metask_agentcore_goal_update_fn_v1)(
    metask_agentcore_session *, const metask_agentcore_goal_update_v1 *,
    metask_agentcore_owned_bytes_v1 *);
/* Revision 23. Removes the goal while idle; without one it changes nothing. */
typedef uint32_t (*metask_agentcore_goal_clear_fn_v1)(
    metask_agentcore_session *, metask_agentcore_owned_bytes_v1 *);
/* Revision 24 (issue #277). Writes this Session's team as JSON: {"team":null}
 * or {"team":{"name","role","members":[{name,session_id,lease_id,status}],
 * "pending_spawns":[{name,prompt,agent_type,effort,model}]}}. BUSY like describe
 * while a Run, compact, checkpoint or mutation runs. */
typedef uint32_t (*metask_agentcore_team_describe_fn_v1)(
    metask_agentcore_session *, metask_agentcore_owned_bytes_v1 *,
    metask_agentcore_owned_bytes_v1 *);
/* Revision 24. Takes the lead's pending inbox as the model input for its next
 * Run, marked read: {"input":null} or {"input":"<text>"}. From Revision 31 a
 * member's inbox too. Idle-only; a team-less Session writes {"input":null}. */
typedef uint32_t (*metask_agentcore_team_poll_fn_v1)(
    metask_agentcore_session *, metask_agentcore_owned_bytes_v1 *,
    metask_agentcore_owned_bytes_v1 *);
typedef uint32_t (*metask_agentcore_auth_status_fn_v1)(
    metask_agentcore_runtime *, metask_agentcore_owned_bytes_v1 *,
    metask_agentcore_owned_bytes_v1 *);
typedef uint32_t (*metask_agentcore_auth_begin_login_fn_v1)(
    metask_agentcore_runtime *, metask_agentcore_bytes_view_v1,
    metask_agentcore_login **, metask_agentcore_owned_bytes_v1 *);
typedef uint32_t (*metask_agentcore_auth_poll_login_fn_v1)(
    metask_agentcore_login *, metask_agentcore_owned_bytes_v1 *,
    metask_agentcore_owned_bytes_v1 *);
typedef uint32_t (*metask_agentcore_auth_submit_login_input_fn_v1)(
    metask_agentcore_login *, metask_agentcore_bytes_view_v1,
    metask_agentcore_owned_bytes_v1 *);
typedef uint32_t (*metask_agentcore_auth_complete_login_fn_v1)(
    metask_agentcore_login *, metask_agentcore_bytes_view_v1,
    metask_agentcore_owned_bytes_v1 *, metask_agentcore_owned_bytes_v1 *);
typedef uint32_t (*metask_agentcore_auth_cancel_login_fn_v1)(
    metask_agentcore_login *, metask_agentcore_owned_bytes_v1 *);
typedef void (*metask_agentcore_auth_release_login_fn_v1)(metask_agentcore_login *);
typedef uint32_t (*metask_agentcore_auth_logout_fn_v1)(
    metask_agentcore_runtime *, metask_agentcore_bytes_view_v1,
    metask_agentcore_owned_bytes_v1 *, metask_agentcore_owned_bytes_v1 *);
typedef uint32_t (*metask_agentcore_auth_import_token_response_fn_v1)(
    metask_agentcore_runtime *, metask_agentcore_bytes_view_v1,
    metask_agentcore_bytes_view_v1, metask_agentcore_owned_bytes_v1 *,
    metask_agentcore_owned_bytes_v1 *);
typedef uint32_t (*metask_agentcore_json_query_fn_v1)(
    metask_agentcore_runtime *, metask_agentcore_owned_bytes_v1 *,
    metask_agentcore_owned_bytes_v1 *);
typedef uint32_t (*metask_agentcore_json_request_fn_v1)(
    metask_agentcore_runtime *, metask_agentcore_bytes_view_v1,
    metask_agentcore_owned_bytes_v1 *, metask_agentcore_owned_bytes_v1 *);
typedef uint32_t (*metask_agentcore_session_json_request_fn_v1)(
    metask_agentcore_session *, metask_agentcore_bytes_view_v1,
    metask_agentcore_owned_bytes_v1 *, metask_agentcore_owned_bytes_v1 *);
typedef uint32_t (*metask_agentcore_session_request_background_fn_v1)(
    metask_agentcore_session *, uint64_t, metask_agentcore_owned_bytes_v1 *);
typedef uint32_t (*metask_agentcore_session_abort_shell_fn_v1)(
    metask_agentcore_session *, uint64_t, metask_agentcore_owned_bytes_v1 *);
typedef uint32_t (*metask_agentcore_mcp_begin_login_fn_v1)(
    metask_agentcore_runtime *, metask_agentcore_bytes_view_v1,
    metask_agentcore_mcp_login **, metask_agentcore_owned_bytes_v1 *);
typedef uint32_t (*metask_agentcore_mcp_poll_login_fn_v1)(
    metask_agentcore_mcp_login *, metask_agentcore_owned_bytes_v1 *,
    metask_agentcore_owned_bytes_v1 *);
typedef uint32_t (*metask_agentcore_mcp_submit_login_input_fn_v1)(
    metask_agentcore_mcp_login *, metask_agentcore_bytes_view_v1,
    metask_agentcore_owned_bytes_v1 *);
typedef uint32_t (*metask_agentcore_mcp_cancel_login_fn_v1)(
    metask_agentcore_mcp_login *, metask_agentcore_owned_bytes_v1 *);
typedef void (*metask_agentcore_mcp_release_login_fn_v1)(metask_agentcore_mcp_login *);
typedef uint32_t (*metask_agentcore_json_keyed_request_fn_v1)(
    metask_agentcore_runtime *, metask_agentcore_bytes_view_v1,
    metask_agentcore_bytes_view_v1, metask_agentcore_owned_bytes_v1 *,
    metask_agentcore_owned_bytes_v1 *);
typedef void (*metask_agentcore_buffer_release_fn_v1)(
    metask_agentcore_owned_bytes_v1 *);

/* Function-table order is fixed within a revision. No earlier revision layout
 * is accepted, probed, aliased, or dispatched. */
typedef struct metask_agentcore_runtime_api_v1 {
    uint32_t struct_size;
    uint32_t reserved0;
    metask_agentcore_runtime_create_fn_v1 create;
    metask_agentcore_runtime_destroy_fn_v1 destroy;
    metask_agentcore_lock_process_spawn_fn_v1 lock_process_spawn;
    metask_agentcore_unlock_process_spawn_fn_v1 unlock_process_spawn;
    metask_agentcore_json_request_fn_v1 describe_directories;
} metask_agentcore_runtime_api_v1;

#define METASK_AGENTCORE_REQUEST_GATE_DENY 0u
#define METASK_AGENTCORE_REQUEST_GATE_ALLOW 1u
#define METASK_AGENTCORE_REQUEST_GATE_FAILED 2u

typedef struct metask_agentcore_request_bound_v1 {
    uint32_t struct_size;
    uint32_t reserved0;
    uint64_t max_input_tokens;
    uint64_t max_output_tokens;
} metask_agentcore_request_bound_v1;

typedef uint32_t (*metask_agentcore_on_request_gate_fn_v1)(void *, const metask_agentcore_run_context_v1 *, const metask_agentcore_request_bound_v1 *);
typedef uint32_t (*metask_agentcore_constraint_retain_fn_v1)(void *);
typedef void (*metask_agentcore_constraint_release_fn_v1)(void *);

typedef struct metask_agentcore_run_constraints_v1 {
    uint32_t struct_size;
    uint32_t reserved0;
    metask_agentcore_bytes_view_v1 policy_json;
    void *ctx;
    metask_agentcore_on_request_gate_fn_v1 on_request;
    metask_agentcore_constraint_retain_fn_v1 retain;
    metask_agentcore_constraint_release_fn_v1 release;
    uint64_t reserved[2];
} metask_agentcore_run_constraints_v1;

typedef uint32_t (*metask_agentcore_session_run_input_constrained_fn_v1)(metask_agentcore_session *, uint64_t, const metask_agentcore_run_input_v1 *, const metask_agentcore_run_options_v1 *, const metask_agentcore_run_constraints_v1 *, metask_agentcore_run_result_v1 *, metask_agentcore_owned_bytes_v1 *);

typedef struct metask_agentcore_session_api_v1 {
    uint32_t struct_size;
    uint32_t reserved0;
    metask_agentcore_session_create_fn_v1 create;
    metask_agentcore_session_destroy_fn_v1 destroy;
    metask_agentcore_session_run_input_fn_v1 run_input;
    metask_agentcore_session_abort_fn_v1 abort;
    metask_agentcore_session_submit_input_fn_v1 submit_input;
    metask_agentcore_session_update_credential_fn_v1 update_credential;
    metask_agentcore_session_json_request_fn_v1 run_shell;
    metask_agentcore_session_request_background_fn_v1 request_background;
    metask_agentcore_session_run_input_constrained_fn_v1 run_input_constrained;
    metask_agentcore_session_abort_shell_fn_v1 abort_shell;
} metask_agentcore_session_api_v1;

typedef struct metask_agentcore_session_control_api_v1 {
    uint32_t struct_size;
    uint32_t reserved0;
    metask_agentcore_session_restore_fn_v1 restore;
    metask_agentcore_session_describe_fn_v1 describe;
    metask_agentcore_session_set_model_fn_v1 set_model;
    metask_agentcore_session_update_permission_rules_fn_v1 update_permission_rules;
    metask_agentcore_session_compact_fn_v1 compact;
    metask_agentcore_session_abort_compact_fn_v1 abort_compact;
    metask_agentcore_session_export_checkpoint_fn_v1 export_checkpoint;
    metask_agentcore_session_set_prompt_profile_fn_v1 set_prompt_profile;
    metask_agentcore_session_update_permission_mode_fn_v1 update_permission_mode;
    metask_agentcore_session_rewind_to_user_message_fn_v1 rewind_to_user_message;
    metask_agentcore_session_json_request_fn_v1 set_run_policy;
    metask_agentcore_session_json_request_fn_v1 reload_hooks;
    metask_agentcore_session_json_request_fn_v1 set_reasoning_effort;
    metask_agentcore_session_json_request_fn_v1 set_route;
    metask_agentcore_session_json_request_fn_v1 set_additional_directories;
    metask_agentcore_session_poll_events_fn_v1 poll_events;
    metask_agentcore_session_append_input_fn_v1 append_input;
    metask_agentcore_session_initialize_fn_v1 initialize;
    metask_agentcore_session_export_checkpoint_fn_v1 export_state;
    metask_agentcore_session_json_request_fn_v1 rollback_for_retry;
    metask_agentcore_session_export_increment_fn_v1 export_increment;
    metask_agentcore_session_json_request_fn_v1 rename_session;
    metask_agentcore_session_json_request_fn_v1 handoff;
} metask_agentcore_session_control_api_v1;

typedef struct metask_agentcore_skill_api_v1 {
    uint32_t struct_size;
    uint32_t reserved0;
    metask_agentcore_runtime_query_skill_catalog_fn_v1 resolve_catalog;
    metask_agentcore_skill_catalog_release_fn_v1 release_catalog;
    metask_agentcore_session_bind_skills_fn_v1 bind_policy;
    metask_agentcore_json_request_fn_v1 set_overrides;
} metask_agentcore_skill_api_v1;

typedef struct metask_agentcore_mcp_api_v1 {
    uint32_t struct_size;
    uint32_t reserved0;
    metask_agentcore_runtime_apply_mcp_configuration_fn_v1 apply_configuration;
    metask_agentcore_runtime_refresh_mcp_fn_v1 refresh;
    metask_agentcore_runtime_describe_mcp_fn_v1 describe;
    metask_agentcore_session_update_mcp_fn_v1 update_selection;
    metask_agentcore_json_request_fn_v1 list_configuration;
    metask_agentcore_json_request_fn_v1 edit_configuration;
    metask_agentcore_mcp_begin_login_fn_v1 begin_login;
    metask_agentcore_mcp_poll_login_fn_v1 poll_login;
    metask_agentcore_mcp_submit_login_input_fn_v1 submit_login_input;
    metask_agentcore_mcp_cancel_login_fn_v1 cancel_login;
    metask_agentcore_mcp_release_login_fn_v1 release_login;
    metask_agentcore_json_request_fn_v1 logout;
    metask_agentcore_json_request_fn_v1 connect_configured;
} metask_agentcore_mcp_api_v1;

/* Revision 23: the Session's goal. */
typedef struct metask_agentcore_goal_api_v1 {
    uint32_t struct_size;
    uint32_t reserved0;
    metask_agentcore_goal_get_fn_v1 get;
    metask_agentcore_goal_set_fn_v1 set;
    metask_agentcore_goal_update_fn_v1 update;
    metask_agentcore_goal_clear_fn_v1 clear;
} metask_agentcore_goal_api_v1;

/* Revision 24 (issue #277): the Session's host-scheduled team. */
typedef struct metask_agentcore_team_api_v1 {
    uint32_t struct_size;
    uint32_t reserved0;
    metask_agentcore_team_describe_fn_v1 describe;
    metask_agentcore_team_poll_fn_v1 poll;
    metask_agentcore_session_json_request_fn_v1 deliver_message;
    metask_agentcore_session_json_request_fn_v1 read_inbox;
    /* Revision 31: takes the lead's oldest pending spawn request,
     * {"spawn":null} or {"spawn":{name,prompt,agent_type,effort,model}}. */
    metask_agentcore_session_json_request_fn_v1 take_spawn;
} metask_agentcore_team_api_v1;

typedef struct metask_agentcore_auth_api_v1 {
    uint32_t struct_size;
    uint32_t reserved0;
    metask_agentcore_auth_status_fn_v1 status;
    metask_agentcore_auth_begin_login_fn_v1 begin_login;
    metask_agentcore_auth_poll_login_fn_v1 poll_login;
    metask_agentcore_auth_submit_login_input_fn_v1 submit_login_input;
    metask_agentcore_auth_complete_login_fn_v1 complete_login;
    metask_agentcore_auth_cancel_login_fn_v1 cancel_login;
    metask_agentcore_auth_release_login_fn_v1 release_login;
    metask_agentcore_auth_logout_fn_v1 logout;
    metask_agentcore_auth_import_token_response_fn_v1 import_token_response;
} metask_agentcore_auth_api_v1;

typedef struct metask_agentcore_provider_api_v1 {
    uint32_t struct_size;
    uint32_t reserved0;
    metask_agentcore_json_query_fn_v1 list;
    metask_agentcore_json_request_fn_v1 describe;
    metask_agentcore_json_keyed_request_fn_v1 add_custom;
    metask_agentcore_json_request_fn_v1 remove_custom;
    metask_agentcore_json_request_fn_v1 set_default;
    metask_agentcore_json_keyed_request_fn_v1 probe;
} metask_agentcore_provider_api_v1;

typedef struct metask_agentcore_models_api_v1 {
    uint32_t struct_size;
    uint32_t reserved0;
    metask_agentcore_json_request_fn_v1 list_offers;
    metask_agentcore_json_request_fn_v1 validate_selection;
    metask_agentcore_json_request_fn_v1 resolve_selection;
    metask_agentcore_json_request_fn_v1 usage_quota;
} metask_agentcore_models_api_v1;

typedef struct metask_agentcore_agents_api_v1 {
    uint32_t struct_size;
    uint32_t reserved0;
    metask_agentcore_json_request_fn_v1 list;
} metask_agentcore_agents_api_v1;

typedef struct metask_agentcore_transcript_api_v1 {
    uint32_t struct_size;
    uint32_t reserved0;
    metask_agentcore_json_request_fn_v1 list_sessions;
    metask_agentcore_json_request_fn_v1 read_messages;
    metask_agentcore_json_request_fn_v1 resolve_session_id;
    metask_agentcore_json_request_fn_v1 import_session;
    metask_agentcore_json_request_fn_v1 delete_session;
    metask_agentcore_json_request_fn_v1 export_session;
    metask_agentcore_json_request_fn_v1 rename_session;
    metask_agentcore_json_request_fn_v1 set_archived;
    metask_agentcore_json_request_fn_v1 migrate_sessions;
    metask_agentcore_json_request_fn_v1 session_occupancy;
    metask_agentcore_json_request_fn_v1 request_handoff;
    metask_agentcore_json_request_fn_v1 import_progress;
} metask_agentcore_transcript_api_v1;

static inline int metask_agentcore_table_covers(uint32_t struct_size, size_t slot_offset) {
    return (size_t)struct_size >= slot_offset + sizeof(void *);
}

typedef struct metask_agentcore_jobs_api_v1 {
    uint32_t struct_size;
    uint32_t reserved0;
    metask_agentcore_session_json_request_fn_v1 list;
    metask_agentcore_session_json_request_fn_v1 describe;
    metask_agentcore_session_json_request_fn_v1 cancel;
    metask_agentcore_session_json_request_fn_v1 take_due;
    metask_agentcore_session_json_request_fn_v1 list_tasks;
    metask_agentcore_session_stop_background_fn_v1 stop_all;
} metask_agentcore_jobs_api_v1;

typedef struct metask_agentcore_kg_api_v1 {
    uint32_t struct_size;
    uint32_t reserved0;
    metask_agentcore_json_request_fn_v1 status;
    metask_agentcore_json_request_fn_v1 plan_view;
    metask_agentcore_json_request_fn_v1 sync;
} metask_agentcore_kg_api_v1;

typedef struct metask_agentcore_teamwork_api_v1 {
    uint32_t struct_size;
    uint32_t reserved0;
    metask_agentcore_json_request_fn_v1 snapshot;
    metask_agentcore_session_json_request_fn_v1 prepare;
    metask_agentcore_session_json_request_fn_v1 interview;
    metask_agentcore_session_json_request_fn_v1 start;
    metask_agentcore_session_json_request_fn_v1 abort_interview;
} metask_agentcore_teamwork_api_v1;

typedef struct metask_agentcore_api_v1 {
    uint32_t struct_size;
    uint32_t abi_version;
    uint32_t abi_revision;
    uint32_t reserved0;
    metask_agentcore_buffer_release_fn_v1 buffer_release;
    const metask_agentcore_runtime_api_v1 *runtime;
    const metask_agentcore_session_api_v1 *session;
    const metask_agentcore_session_control_api_v1 *session_control;
    const metask_agentcore_skill_api_v1 *skill;
    const metask_agentcore_mcp_api_v1 *mcp;
    const metask_agentcore_goal_api_v1 *goal;
    const metask_agentcore_team_api_v1 *team;
    const metask_agentcore_auth_api_v1 *auth;
    const metask_agentcore_provider_api_v1 *provider;
    const metask_agentcore_models_api_v1 *models;
    const metask_agentcore_agents_api_v1 *agents;
    const metask_agentcore_transcript_api_v1 *transcript;
    const metask_agentcore_jobs_api_v1 *jobs;
    const metask_agentcore_kg_api_v1 *kg;
    const metask_agentcore_teamwork_api_v1 *teamwork;
} metask_agentcore_api_v1;

/* The final owned-bytes output of AgentCore calls is optional and write-only.
 * Release it before reusing the variable. MCP/tool/UI callback buffers use
 * their paired Host release functions and must never use api->buffer_release. */
const void *metask_agentcore_get_api(uint32_t requested_abi);

static inline metask_agentcore_bytes_view_v1
metask_agentcore_bytes_view_v1_from(const void *ptr, uint64_t len) {
    metask_agentcore_bytes_view_v1 value;
    value.ptr = (const uint8_t *)ptr;
    value.len = len;
    return value;
}

static inline metask_agentcore_owned_bytes_v1
metask_agentcore_owned_bytes_v1_empty(void) {
    metask_agentcore_owned_bytes_v1 value;
    value.ptr = (uint8_t *)0;
    value.len = 0;
    return value;
}

static inline int
metask_agentcore_api_v1_is_compatible(const metask_agentcore_api_v1 *api) {
    return api != (const metask_agentcore_api_v1 *)0 &&
           ((uintptr_t)api % sizeof(void *)) == 0 &&
           api->struct_size == sizeof(*api) &&
           api->abi_version == METASK_AGENTCORE_ABI_V1 &&
           api->abi_revision == METASK_AGENTCORE_ABI_REVISION &&
           api->reserved0 == 0 &&
           api->buffer_release != (metask_agentcore_buffer_release_fn_v1)0 &&
           api->runtime != (const metask_agentcore_runtime_api_v1 *)0 &&
           ((uintptr_t)api->runtime % sizeof(void *)) == 0 &&
           api->runtime->struct_size == sizeof(*api->runtime) &&
           api->runtime->reserved0 == 0 &&
           api->runtime->create != (metask_agentcore_runtime_create_fn_v1)0 &&
           api->runtime->destroy != (metask_agentcore_runtime_destroy_fn_v1)0 &&
           api->runtime->lock_process_spawn != (metask_agentcore_lock_process_spawn_fn_v1)0 &&
           api->runtime->unlock_process_spawn != (metask_agentcore_unlock_process_spawn_fn_v1)0 &&
           api->runtime->describe_directories != (metask_agentcore_json_request_fn_v1)0 &&
           api->session != (const metask_agentcore_session_api_v1 *)0 &&
           ((uintptr_t)api->session % sizeof(void *)) == 0 &&
           api->session->struct_size >= 72 &&
           api->session->reserved0 == 0 &&
           api->session->create != (metask_agentcore_session_create_fn_v1)0 &&
           api->session->destroy != (metask_agentcore_session_destroy_fn_v1)0 &&
           api->session->run_input != (metask_agentcore_session_run_input_fn_v1)0 &&
           api->session->abort != (metask_agentcore_session_abort_fn_v1)0 &&
           api->session->submit_input !=
               (metask_agentcore_session_submit_input_fn_v1)0 &&
           api->session->update_credential !=
               (metask_agentcore_session_update_credential_fn_v1)0 &&
           api->session->run_shell != (metask_agentcore_session_json_request_fn_v1)0 &&
           api->session->request_background !=
               (metask_agentcore_session_request_background_fn_v1)0 &&
           api->session_control !=
               (const metask_agentcore_session_control_api_v1 *)0 &&
           ((uintptr_t)api->session_control % sizeof(void *)) == 0 &&
           api->session_control->struct_size >= offsetof(metask_agentcore_session_control_api_v1, initialize) &&
           api->session_control->struct_size % sizeof(void *) == 0 &&
           api->session_control->reserved0 == 0 &&
           api->session_control->restore !=
               (metask_agentcore_session_restore_fn_v1)0 &&
           api->session_control->describe !=
               (metask_agentcore_session_describe_fn_v1)0 &&
           api->session_control->set_model !=
               (metask_agentcore_session_set_model_fn_v1)0 &&
           api->session_control->update_permission_rules !=
               (metask_agentcore_session_update_permission_rules_fn_v1)0 &&
           api->session_control->compact !=
               (metask_agentcore_session_compact_fn_v1)0 &&
           api->session_control->abort_compact !=
               (metask_agentcore_session_abort_compact_fn_v1)0 &&
           api->session_control->export_checkpoint !=
               (metask_agentcore_session_export_checkpoint_fn_v1)0 &&
           api->session_control->set_prompt_profile !=
               (metask_agentcore_session_set_prompt_profile_fn_v1)0 &&
           api->session_control->update_permission_mode !=
               (metask_agentcore_session_update_permission_mode_fn_v1)0 &&
           api->session_control->rewind_to_user_message !=
               (metask_agentcore_session_rewind_to_user_message_fn_v1)0 &&
           api->session_control->set_run_policy !=
               (metask_agentcore_session_json_request_fn_v1)0 &&
           api->session_control->reload_hooks !=
               (metask_agentcore_session_json_request_fn_v1)0 &&
           api->session_control->set_reasoning_effort !=
               (metask_agentcore_session_json_request_fn_v1)0 &&
           api->session_control->set_route !=
               (metask_agentcore_session_json_request_fn_v1)0 &&
           api->session_control->set_additional_directories !=
               (metask_agentcore_session_json_request_fn_v1)0 &&
           api->session_control->poll_events != (metask_agentcore_session_poll_events_fn_v1)0 &&
           api->session_control->append_input != (metask_agentcore_session_append_input_fn_v1)0 &&
           (!metask_agentcore_table_covers(api->session_control->struct_size,
                offsetof(metask_agentcore_session_control_api_v1, rename_session)) ||
            api->session_control->rename_session !=
                (metask_agentcore_session_json_request_fn_v1)0) &&
           (!metask_agentcore_table_covers(api->session_control->struct_size,
                offsetof(metask_agentcore_session_control_api_v1, handoff)) ||
            api->session_control->handoff !=
                (metask_agentcore_session_json_request_fn_v1)0) &&
           api->skill != (const metask_agentcore_skill_api_v1 *)0 &&
           ((uintptr_t)api->skill % sizeof(void *)) == 0 &&
           api->skill->struct_size == sizeof(*api->skill) &&
           api->skill->reserved0 == 0 &&
           api->skill->resolve_catalog !=
               (metask_agentcore_runtime_query_skill_catalog_fn_v1)0 &&
           api->skill->release_catalog !=
               (metask_agentcore_skill_catalog_release_fn_v1)0 &&
           api->skill->bind_policy !=
               (metask_agentcore_session_bind_skills_fn_v1)0 &&
           api->skill->set_overrides != (metask_agentcore_json_request_fn_v1)0 &&
           api->mcp != (const metask_agentcore_mcp_api_v1 *)0 &&
           ((uintptr_t)api->mcp % sizeof(void *)) == 0 &&
           api->mcp->struct_size == sizeof(*api->mcp) &&
           api->mcp->reserved0 == 0 &&
           api->mcp->apply_configuration !=
               (metask_agentcore_runtime_apply_mcp_configuration_fn_v1)0 &&
           api->mcp->refresh != (metask_agentcore_runtime_refresh_mcp_fn_v1)0 &&
           api->mcp->describe != (metask_agentcore_runtime_describe_mcp_fn_v1)0 &&
           api->mcp->update_selection !=
               (metask_agentcore_session_update_mcp_fn_v1)0 &&
           api->mcp->list_configuration != (metask_agentcore_json_request_fn_v1)0 &&
           api->mcp->edit_configuration != (metask_agentcore_json_request_fn_v1)0 &&
           api->mcp->begin_login != (metask_agentcore_mcp_begin_login_fn_v1)0 &&
           api->mcp->poll_login != (metask_agentcore_mcp_poll_login_fn_v1)0 &&
           api->mcp->submit_login_input !=
               (metask_agentcore_mcp_submit_login_input_fn_v1)0 &&
           api->mcp->cancel_login != (metask_agentcore_mcp_cancel_login_fn_v1)0 &&
           api->mcp->release_login != (metask_agentcore_mcp_release_login_fn_v1)0 &&
           api->mcp->logout != (metask_agentcore_json_request_fn_v1)0 &&
           api->mcp->connect_configured != (metask_agentcore_json_request_fn_v1)0 &&
           api->goal != (const metask_agentcore_goal_api_v1 *)0 &&
           ((uintptr_t)api->goal % sizeof(void *)) == 0 &&
           api->goal->struct_size == sizeof(*api->goal) &&
           api->goal->reserved0 == 0 &&
           api->goal->get != (metask_agentcore_goal_get_fn_v1)0 &&
           api->goal->set != (metask_agentcore_goal_set_fn_v1)0 &&
           api->goal->update != (metask_agentcore_goal_update_fn_v1)0 &&
           api->goal->clear != (metask_agentcore_goal_clear_fn_v1)0 &&
           api->team != (const metask_agentcore_team_api_v1 *)0 &&
           ((uintptr_t)api->team % sizeof(void *)) == 0 &&
           api->team->struct_size == sizeof(*api->team) &&
           api->team->reserved0 == 0 &&
           api->team->describe != (metask_agentcore_team_describe_fn_v1)0 &&
           api->team->poll != (metask_agentcore_team_poll_fn_v1)0 &&
           api->team->deliver_message != (metask_agentcore_session_json_request_fn_v1)0 &&
           api->team->read_inbox != (metask_agentcore_session_json_request_fn_v1)0 &&
           api->team->take_spawn != (metask_agentcore_session_json_request_fn_v1)0 &&
           api->auth != (const metask_agentcore_auth_api_v1 *)0 &&
           ((uintptr_t)api->auth % sizeof(void *)) == 0 &&
           api->auth->struct_size == sizeof(*api->auth) &&
           api->auth->reserved0 == 0 &&
           api->auth->status != (metask_agentcore_auth_status_fn_v1)0 &&
           api->auth->begin_login != (metask_agentcore_auth_begin_login_fn_v1)0 &&
           api->auth->poll_login != (metask_agentcore_auth_poll_login_fn_v1)0 &&
           api->auth->submit_login_input !=
               (metask_agentcore_auth_submit_login_input_fn_v1)0 &&
           api->auth->complete_login != (metask_agentcore_auth_complete_login_fn_v1)0 &&
           api->auth->cancel_login != (metask_agentcore_auth_cancel_login_fn_v1)0 &&
           api->auth->release_login != (metask_agentcore_auth_release_login_fn_v1)0 &&
           api->auth->logout != (metask_agentcore_auth_logout_fn_v1)0 &&
           api->auth->import_token_response !=
               (metask_agentcore_auth_import_token_response_fn_v1)0 &&
           api->provider != (const metask_agentcore_provider_api_v1 *)0 &&
           ((uintptr_t)api->provider % sizeof(void *)) == 0 &&
           api->provider->struct_size == sizeof(*api->provider) &&
           api->provider->reserved0 == 0 &&
           api->provider->list != (metask_agentcore_json_query_fn_v1)0 &&
           api->provider->describe != (metask_agentcore_json_request_fn_v1)0 &&
           api->provider->add_custom != (metask_agentcore_json_keyed_request_fn_v1)0 &&
           api->provider->remove_custom != (metask_agentcore_json_request_fn_v1)0 &&
           api->provider->set_default != (metask_agentcore_json_request_fn_v1)0 &&
           api->provider->probe != (metask_agentcore_json_keyed_request_fn_v1)0 &&
           api->models != (const metask_agentcore_models_api_v1 *)0 &&
           ((uintptr_t)api->models % sizeof(void *)) == 0 &&
           api->models->struct_size == sizeof(*api->models) &&
           api->models->reserved0 == 0 &&
           api->models->list_offers != (metask_agentcore_json_request_fn_v1)0 &&
           api->models->validate_selection != (metask_agentcore_json_request_fn_v1)0 &&
           api->models->resolve_selection != (metask_agentcore_json_request_fn_v1)0 &&
           api->models->usage_quota != (metask_agentcore_json_request_fn_v1)0 &&
           api->agents != (const metask_agentcore_agents_api_v1 *)0 &&
           ((uintptr_t)api->agents % sizeof(void *)) == 0 &&
           api->agents->struct_size == sizeof(*api->agents) &&
           api->agents->reserved0 == 0 &&
           api->agents->list != (metask_agentcore_json_request_fn_v1)0 &&
           api->transcript != (const metask_agentcore_transcript_api_v1 *)0 &&
           ((uintptr_t)api->transcript % sizeof(void *)) == 0 &&
           api->transcript->struct_size >= offsetof(metask_agentcore_transcript_api_v1, import_progress) &&
           api->transcript->struct_size % sizeof(void *) == 0 &&
           api->transcript->reserved0 == 0 &&
           api->transcript->list_sessions != (metask_agentcore_json_request_fn_v1)0 &&
           api->transcript->read_messages != (metask_agentcore_json_request_fn_v1)0 &&
           api->transcript->resolve_session_id != (metask_agentcore_json_request_fn_v1)0 &&
           api->transcript->import_session != (metask_agentcore_json_request_fn_v1)0 &&
           api->transcript->delete_session != (metask_agentcore_json_request_fn_v1)0 &&
           api->transcript->export_session != (metask_agentcore_json_request_fn_v1)0 &&
           api->transcript->rename_session != (metask_agentcore_json_request_fn_v1)0 &&
           api->transcript->set_archived != (metask_agentcore_json_request_fn_v1)0 &&
           api->transcript->migrate_sessions != (metask_agentcore_json_request_fn_v1)0 &&
           api->transcript->session_occupancy != (metask_agentcore_json_request_fn_v1)0 &&
           api->transcript->request_handoff != (metask_agentcore_json_request_fn_v1)0 &&
           api->jobs != (const metask_agentcore_jobs_api_v1 *)0 &&
           ((uintptr_t)api->jobs % sizeof(void *)) == 0 &&
           api->jobs->struct_size == sizeof(*api->jobs) &&
           api->jobs->reserved0 == 0 &&
           api->jobs->list != (metask_agentcore_session_json_request_fn_v1)0 &&
           api->jobs->describe != (metask_agentcore_session_json_request_fn_v1)0 &&
           api->jobs->cancel != (metask_agentcore_session_json_request_fn_v1)0 &&
           api->jobs->take_due != (metask_agentcore_session_json_request_fn_v1)0 &&
           api->jobs->list_tasks != (metask_agentcore_session_json_request_fn_v1)0 &&
           api->jobs->stop_all != (metask_agentcore_session_stop_background_fn_v1)0 &&
           api->kg != (const metask_agentcore_kg_api_v1 *)0 &&
           ((uintptr_t)api->kg % sizeof(void *)) == 0 &&
           api->kg->struct_size == sizeof(*api->kg) &&
           api->kg->reserved0 == 0 &&
           api->kg->status != (metask_agentcore_json_request_fn_v1)0 &&
           api->kg->plan_view != (metask_agentcore_json_request_fn_v1)0 &&
           api->kg->sync != (metask_agentcore_json_request_fn_v1)0 &&
           api->teamwork != (const metask_agentcore_teamwork_api_v1 *)0 &&
           ((uintptr_t)api->teamwork % sizeof(void *)) == 0 &&
           api->teamwork->struct_size == sizeof(*api->teamwork) &&
           api->teamwork->reserved0 == 0 &&
           api->teamwork->snapshot != (metask_agentcore_json_request_fn_v1)0 &&
           api->teamwork->prepare != (metask_agentcore_session_json_request_fn_v1)0 &&
           api->teamwork->interview != (metask_agentcore_session_json_request_fn_v1)0 &&
           api->teamwork->start != (metask_agentcore_session_json_request_fn_v1)0 &&
           api->teamwork->abort_interview != (metask_agentcore_session_json_request_fn_v1)0;
}

static inline const metask_agentcore_api_v1 *
metask_agentcore_api_v1_discover(void) {
    const metask_agentcore_api_v1 *api =
        (const metask_agentcore_api_v1 *)metask_agentcore_get_api(
            METASK_AGENTCORE_ABI_V1_EXTENSIONS);
    if (api == (const metask_agentcore_api_v1 *)0)
        api = (const metask_agentcore_api_v1 *)metask_agentcore_get_api(
            METASK_AGENTCORE_ABI_V1);
    return metask_agentcore_api_v1_is_compatible(api) ? api : (const metask_agentcore_api_v1 *)0;
}

static inline void
metask_agentcore_owned_bytes_v1_release(
    const metask_agentcore_api_v1 *api,
    metask_agentcore_owned_bytes_v1 *value) {
    if (api != (const metask_agentcore_api_v1 *)0 &&
        api->buffer_release != (metask_agentcore_buffer_release_fn_v1)0 &&
        value != (metask_agentcore_owned_bytes_v1 *)0) {
        api->buffer_release(value);
    }
}

#if defined(__cplusplus) && __cplusplus >= 201103L
#define METASK_AGENTCORE_STATIC_ASSERT(condition, message) static_assert((condition), message)
#elif defined(__STDC_VERSION__) && __STDC_VERSION__ >= 201112L
#define METASK_AGENTCORE_STATIC_ASSERT(condition, message) _Static_assert((condition), message)
#else
#define METASK_AGENTCORE_STATIC_ASSERT(condition, message)
#endif

#define METASK_AGENTCORE_ASSERT_SIZE(type, size) \
    METASK_AGENTCORE_STATIC_ASSERT(sizeof(type) == (size), #type " layout")
#define METASK_AGENTCORE_ASSERT_OFFSET(type, field, offset) \
    METASK_AGENTCORE_STATIC_ASSERT(offsetof(type, field) == (offset), #type "." #field " offset")

METASK_AGENTCORE_STATIC_ASSERT(METASK_AGENTCORE_ABI_REVISION == 40u,
                               "AgentCore revision");
METASK_AGENTCORE_STATIC_ASSERT(METASK_AGENTCORE_MCP_NEGOTIATION_AUTO == 1u,
                               "MCP auto code");
METASK_AGENTCORE_STATIC_ASSERT(METASK_AGENTCORE_MCP_NEGOTIATION_MODERN_ONLY == 2u,
                               "MCP modern-only code");
METASK_AGENTCORE_STATIC_ASSERT(METASK_AGENTCORE_MCP_NEGOTIATION_LEGACY_ONLY == 3u,
                               "MCP legacy-only code");
METASK_AGENTCORE_STATIC_ASSERT(METASK_AGENTCORE_MCP_NEGOTIATION_LEGACY_2025_06_ONLY == 4u,
                               "MCP 2025-06-only code");
METASK_AGENTCORE_STATIC_ASSERT(METASK_AGENTCORE_MCP_ERA_2026_07_28 == 1u &&
                                   METASK_AGENTCORE_MCP_ERA_2025_11_25 == 2u &&
                                   METASK_AGENTCORE_MCP_ERA_2025_06_18 == 3u,
                               "MCP era codes");
METASK_AGENTCORE_STATIC_ASSERT(METASK_AGENTCORE_MCP_APPLY_APPLIED == 1u &&
                                   METASK_AGENTCORE_MCP_APPLY_SUPERSEDED == 2u &&
                                   METASK_AGENTCORE_MCP_APPLY_REJECTED == 3u,
                               "MCP apply disposition codes");

METASK_AGENTCORE_ASSERT_SIZE(metask_agentcore_bytes_view_v1, 16);
METASK_AGENTCORE_ASSERT_SIZE(metask_agentcore_owned_bytes_v1, 16);
METASK_AGENTCORE_ASSERT_SIZE(metask_agentcore_run_context_v1, 56);
METASK_AGENTCORE_ASSERT_SIZE(metask_agentcore_host_tool_v1, 96);
METASK_AGENTCORE_ASSERT_SIZE(metask_agentcore_host_result_sink_v1, 56);
METASK_AGENTCORE_ASSERT_SIZE(metask_agentcore_host_stream_tool_v1, 96);
METASK_AGENTCORE_ASSERT_SIZE(metask_agentcore_mcp_cancellation_v1, 40);
METASK_AGENTCORE_ASSERT_SIZE(metask_agentcore_mcp_response_v1, 40);
METASK_AGENTCORE_ASSERT_SIZE(metask_agentcore_mcp_connector_v1, 88);
METASK_AGENTCORE_ASSERT_SIZE(metask_agentcore_mcp_protocol_limits_v1, 96);
METASK_AGENTCORE_ASSERT_SIZE(metask_agentcore_mcp_server_v1, 232);
METASK_AGENTCORE_ASSERT_SIZE(metask_agentcore_mcp_configuration_v1, 64);
METASK_AGENTCORE_ASSERT_SIZE(metask_agentcore_mcp_apply_report_v1, 64);
METASK_AGENTCORE_ASSERT_SIZE(metask_agentcore_mcp_catalog_limits_v1, 64);
METASK_AGENTCORE_ASSERT_SIZE(metask_agentcore_runtime_config_v1, 96);
METASK_AGENTCORE_ASSERT_SIZE(metask_agentcore_runtime_settings_v1, 136);
METASK_AGENTCORE_STATIC_ASSERT(METASK_AGENTCORE_PREVIEW_ALL ==
                                   (METASK_AGENTCORE_PREVIEW_EXECUTE_CODE | METASK_AGENTCORE_PREVIEW_TEAMWORK |
                                    METASK_AGENTCORE_PREVIEW_COMMENT_GUARD |
                                    METASK_AGENTCORE_PREVIEW_BACKGROUND_WATCHDOG |
                                    METASK_AGENTCORE_PREVIEW_MONITOR_EVENTS |
                                    METASK_AGENTCORE_PREVIEW_TASK_EVIDENCE |
                                    METASK_AGENTCORE_PREVIEW_TASK_VERIFICATION),
                               "preview bits");
METASK_AGENTCORE_ASSERT_SIZE(metask_agentcore_model_price_v1, 72);
METASK_AGENTCORE_ASSERT_SIZE(metask_agentcore_process_plugin_source_v1, 48);
METASK_AGENTCORE_ASSERT_SIZE(metask_agentcore_runtime_plugin_config_v1, 72);
METASK_AGENTCORE_ASSERT_SIZE(metask_agentcore_session_callbacks_v1, 88);
METASK_AGENTCORE_ASSERT_SIZE(metask_agentcore_skill_policy_v1, 56);
METASK_AGENTCORE_ASSERT_SIZE(metask_agentcore_permission_rule_set_v1, 88);
METASK_AGENTCORE_ASSERT_SIZE(metask_agentcore_mcp_selector_v1, 80);
METASK_AGENTCORE_ASSERT_SIZE(metask_agentcore_mcp_selection_v1, 56);
METASK_AGENTCORE_ASSERT_SIZE(metask_agentcore_durable_budget_profile_v1, 112);
METASK_AGENTCORE_ASSERT_SIZE(metask_agentcore_session_host_config_v1, 168);
METASK_AGENTCORE_ASSERT_SIZE(metask_agentcore_model_profile_v1, 72);
METASK_AGENTCORE_ASSERT_SIZE(metask_agentcore_model_capability_v1, 40);
METASK_AGENTCORE_ASSERT_SIZE(metask_agentcore_prompt_section_v1, 72);
METASK_AGENTCORE_ASSERT_SIZE(metask_agentcore_prompt_profile_v1, 56);
METASK_AGENTCORE_ASSERT_SIZE(metask_agentcore_context_block_v1, 56);
METASK_AGENTCORE_ASSERT_SIZE(metask_agentcore_session_create_config_v1, 88);
METASK_AGENTCORE_ASSERT_SIZE(metask_agentcore_skill_source_v1, 64);
METASK_AGENTCORE_ASSERT_SIZE(metask_agentcore_skill_catalog_query_v1, 80);
METASK_AGENTCORE_ASSERT_SIZE(metask_agentcore_run_input_part_v1, 72);
METASK_AGENTCORE_ASSERT_SIZE(metask_agentcore_run_input_v1, 104);
METASK_AGENTCORE_ASSERT_SIZE(metask_agentcore_run_options_v1, 40);
METASK_AGENTCORE_ASSERT_SIZE(metask_agentcore_run_result_v1, 72);
METASK_AGENTCORE_ASSERT_SIZE(metask_agentcore_submitted_input_v1, 48);
METASK_AGENTCORE_ASSERT_SIZE(metask_agentcore_input_receipt_v1, 24);
METASK_AGENTCORE_ASSERT_SIZE(metask_agentcore_compact_result_v1, 88);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_compact_result_v1, window_tokens, 56);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_compact_result_v1, manual_compact_threshold, 64);
METASK_AGENTCORE_ASSERT_SIZE(metask_agentcore_checkpoint_limits_v1, 88);
METASK_AGENTCORE_ASSERT_SIZE(metask_agentcore_checkpoint_sink_v1, 56);
METASK_AGENTCORE_ASSERT_SIZE(metask_agentcore_checkpoint_source_v1, 56);
METASK_AGENTCORE_ASSERT_SIZE(metask_agentcore_checkpoint_export_config_v1, 56);
METASK_AGENTCORE_ASSERT_SIZE(metask_agentcore_checkpoint_export_result_v1, 96);
METASK_AGENTCORE_ASSERT_SIZE(metask_agentcore_session_restore_config_v1, 64);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_session_restore_config_v1, run_control_flags, 32);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_session_restore_config_v1, reserved, 40);
METASK_AGENTCORE_ASSERT_SIZE(metask_agentcore_runtime_api_v1, 48);
METASK_AGENTCORE_ASSERT_SIZE(metask_agentcore_session_api_v1, 88);
METASK_AGENTCORE_ASSERT_SIZE(metask_agentcore_run_constraints_v1, 72);
METASK_AGENTCORE_ASSERT_SIZE(metask_agentcore_request_bound_v1, 24);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_session_api_v1, run_input_constrained, 72);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_session_api_v1, abort_shell, 80);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_run_constraints_v1, on_request, 32);
METASK_AGENTCORE_ASSERT_SIZE(metask_agentcore_session_control_api_v1, 192);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_session_control_api_v1, export_increment, 168);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_session_control_api_v1, rename_session, 176);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_session_control_api_v1, handoff, 184);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_session_control_api_v1, export_state, 152);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_session_control_api_v1, rollback_for_retry, 160);
METASK_AGENTCORE_ASSERT_SIZE(metask_agentcore_session_initialize_config_v1, 48);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_session_initialize_config_v1, initial_goal_json, 24);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_session_initialize_config_v1, restore_transcript, 40);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_session_initialize_config_v1, sync_gate_code, 44);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_session_control_api_v1, initialize, 144);
METASK_AGENTCORE_ASSERT_SIZE(metask_agentcore_skill_api_v1, 40);
METASK_AGENTCORE_ASSERT_SIZE(metask_agentcore_mcp_api_v1, 112);
METASK_AGENTCORE_ASSERT_SIZE(metask_agentcore_goal_api_v1, 40);
METASK_AGENTCORE_ASSERT_SIZE(metask_agentcore_team_api_v1, 48);
METASK_AGENTCORE_ASSERT_SIZE(metask_agentcore_team_config_v1, 88);
METASK_AGENTCORE_ASSERT_SIZE(metask_agentcore_goal_set_v1, 56);
METASK_AGENTCORE_ASSERT_SIZE(metask_agentcore_goal_update_v1, 64);
METASK_AGENTCORE_ASSERT_SIZE(metask_agentcore_auth_api_v1, 80);
METASK_AGENTCORE_ASSERT_SIZE(metask_agentcore_provider_api_v1, 56);
METASK_AGENTCORE_ASSERT_SIZE(metask_agentcore_models_api_v1, 40);
METASK_AGENTCORE_ASSERT_SIZE(metask_agentcore_agents_api_v1, 16);
METASK_AGENTCORE_ASSERT_SIZE(metask_agentcore_transcript_api_v1, 104);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_transcript_api_v1, delete_session, 40);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_transcript_api_v1, export_session, 48);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_transcript_api_v1, rename_session, 56);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_transcript_api_v1, set_archived, 64);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_transcript_api_v1, migrate_sessions, 72);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_transcript_api_v1, session_occupancy, 80);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_transcript_api_v1, request_handoff, 88);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_transcript_api_v1, import_progress, 96);
METASK_AGENTCORE_ASSERT_SIZE(metask_agentcore_jobs_api_v1, 56);
METASK_AGENTCORE_ASSERT_SIZE(metask_agentcore_kg_api_v1, 32);
METASK_AGENTCORE_ASSERT_SIZE(metask_agentcore_teamwork_api_v1, 48);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_teamwork_api_v1, abort_interview, 40);
METASK_AGENTCORE_ASSERT_SIZE(metask_agentcore_api_v1, 144);

METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_run_context_v1, session, 8);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_run_context_v1, run_id, 16);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_run_context_v1, session_id, 24);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_run_context_v1, job_id, 40);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_host_tool_v1, ctx, 8);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_host_result_sink_v1, ctx, 8);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_host_stream_tool_v1, ctx, 8);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_mcp_connector_v1, ctx, 8);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_mcp_response_v1, body, 8);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_mcp_response_v1, reserved, 24);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_mcp_server_v1, connector, 104);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_mcp_server_v1, protocol_limits, 192);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_mcp_server_v1, configuration_fingerprint, 200);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_runtime_config_v1, mcp_servers, 40);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_runtime_config_v1, mcp_catalog_limits, 56);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_runtime_config_v1, enable_teams, 64);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_runtime_config_v1, preview, 72);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_runtime_config_v1, progress_updates, 80);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_runtime_config_v1, settings, 88);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_runtime_settings_v1, log_modules, 8);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_runtime_settings_v1, log_file, 24);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_runtime_settings_v1, state_dir, 40);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_runtime_settings_v1, model_prices, 56);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_runtime_settings_v1, model_price_count, 64);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_runtime_settings_v1, log_stderr_code, 72);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_runtime_settings_v1, install_layout_code, 76);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_runtime_settings_v1, signal_policy_code, 80);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_runtime_settings_v1, telemetry_code, 84);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_runtime_settings_v1, kg_service_executable, 88);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_runtime_settings_v1, writer_product, 104);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_runtime_settings_v1, sessions_dir, 120);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_model_price_v1, model, 8);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_model_price_v1, input_per_mtok, 24);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_model_price_v1, cache_write_per_mtok, 48);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_model_price_v1, reserved, 56);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_process_plugin_source_v1, root, 8);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_runtime_plugin_config_v1, process_plugins, 8);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_runtime_plugin_config_v1, host_stream_tools, 24);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_session_host_config_v1, api_key, 16);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_session_host_config_v1, allowed_tools, 80);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_session_host_config_v1, skill_catalog, 96);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_session_host_config_v1, skill_policy, 104);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_session_host_config_v1, permission_rules, 112);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_session_host_config_v1, mcp_selection, 120);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_session_host_config_v1, durable_budget, 128);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_session_host_config_v1, run_journal_mode_code, 136);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_session_host_config_v1, protocol_kind_code, 140);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_session_host_config_v1, model_capabilities, 144);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_session_host_config_v1, model_capability_count, 152);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_session_host_config_v1, team, 160);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_model_capability_v1, image_input_code, 4);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_model_capability_v1, model, 8);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_model_capability_v1, profile, 24);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_model_capability_v1, reserved1, 32);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_model_profile_v1, reserved0, 4);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_model_profile_v1, max_input_tokens, 8);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_model_profile_v1, max_tokens, 16);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_model_profile_v1, reserved, 24);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_session_create_config_v1, host, 8);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_session_create_config_v1, model, 16);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_session_create_config_v1, prompt_profile, 32);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_session_create_config_v1, persist_transcript, 40);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_session_create_config_v1, run_control_flags, 44);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_session_create_config_v1, saved_session_id, 48);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_session_create_config_v1, new_session_id, 64);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_session_create_config_v1, auto_title_code, 80);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_session_create_config_v1, sync_gate_code, 84);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_prompt_section_v1, id, 8);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_prompt_section_v1, order, 24);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_prompt_section_v1, text, 32);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_prompt_section_v1, interpolate, 48);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_prompt_section_v1, reserved, 56);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_prompt_profile_v1, sections, 8);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_prompt_profile_v1, section_count, 16);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_context_block_v1, label, 8);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_context_block_v1, text, 24);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_skill_catalog_query_v1, additional_sources, 56);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_skill_catalog_query_v1, additional_source_count, 64);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_skill_catalog_query_v1, default_user_source_priority, 72);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_skill_catalog_query_v1, default_workspace_source_priority, 76);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_skill_source_v1, priority, 40);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_skill_source_v1, reserved0, 44);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_skill_source_v1, skill_namespace, 48);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_mcp_selector_v1, tool_name, 40);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_run_input_part_v1, text, 8);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_run_input_part_v1, media_type, 24);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_run_input_part_v1, data, 40);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_run_input_part_v1, reserved, 56);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_run_input_v1, arguments_json, 56);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_run_input_v1, parts, 72);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_run_input_v1, part_count, 80);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_run_input_v1, reserved, 88);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_run_options_v1, context_blocks, 8);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_run_options_v1, context_block_count, 16);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_run_options_v1, time_context_code, 24);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_run_options_v1, utc_offset_minutes, 28);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_run_options_v1, stream_retry_budget, 32);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_run_options_v1, reserved0, 36);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_goal_set_v1, objective, 8);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_goal_set_v1, token_budget, 24);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_goal_update_v1, objective, 8);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_goal_update_v1, token_budget, 24);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_goal_update_v1, action_code, 32);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_api_v1, goal, 64);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_api_v1, team, 72);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_api_v1, auth, 80);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_auth_api_v1, import_token_response, 72);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_api_v1, provider, 88);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_provider_api_v1, probe, 48);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_api_v1, models, 96);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_api_v1, agents, 104);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_api_v1, transcript, 112);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_api_v1, jobs, 120);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_api_v1, kg, 128);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_api_v1, teamwork, 136);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_team_api_v1, read_inbox, 32);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_team_api_v1, take_spawn, 40);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_mcp_api_v1, logout, 96);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_mcp_api_v1, connect_configured, 104);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_skill_api_v1, set_overrides, 32);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_session_control_api_v1, set_prompt_profile, 64);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_session_control_api_v1, update_permission_mode, 72);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_session_control_api_v1, rewind_to_user_message, 80);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_session_control_api_v1, reload_hooks, 96);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_session_control_api_v1, set_reasoning_effort, 104);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_session_control_api_v1, set_route, 112);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_session_control_api_v1, set_additional_directories, 120);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_session_api_v1, request_background, 64);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_run_result_v1, durable_usage_bytes, 24);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_run_result_v1, required_checkpoint_bytes, 32);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_run_result_v1, input_accepted_count, 40);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_run_result_v1, input_adopted_count, 44);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_run_result_v1, transcript_outcome_code, 48);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_run_result_v1, transcript_error_code, 52);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_compact_result_v1, transcript_outcome_code, 72);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_compact_result_v1, transcript_error_code, 76);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_submitted_input_v1, input_id, 8);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_submitted_input_v1, text, 16);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_input_receipt_v1, sequence, 4);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_session_api_v1, submit_input, 40);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_session_api_v1, update_credential, 48);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_checkpoint_export_result_v1, digest, 32);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_api_v1, buffer_release, 16);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_api_v1, runtime, 24);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_api_v1, session, 32);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_api_v1, session_control, 40);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_api_v1, skill, 48);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_api_v1, mcp, 56);

METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_jobs_api_v1, stop_all, 48);

METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_session_callbacks_v1, flags, 72);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_session_callbacks_v1, on_pending_input, 80);

METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_session_control_api_v1, poll_events, 128);
METASK_AGENTCORE_ASSERT_OFFSET(metask_agentcore_session_control_api_v1, append_input, 136);

#undef METASK_AGENTCORE_ASSERT_OFFSET
#undef METASK_AGENTCORE_ASSERT_SIZE
#undef METASK_AGENTCORE_STATIC_ASSERT

#ifdef __cplusplus
}
#endif

#endif
