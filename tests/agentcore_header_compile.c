#include <metask/agentcore.h>

_Static_assert(METASK_AGENTCORE_ABI_REVISION == 39,
               "AgentCore revision changed");
_Static_assert(sizeof(metask_agentcore_runtime_config_v1) == 96,
               "RuntimeConfigV1 layout changed");
_Static_assert(offsetof(metask_agentcore_runtime_config_v1, settings) == 88,
               "RuntimeConfigV1 settings moved");
_Static_assert(sizeof(metask_agentcore_runtime_settings_v1) == 136,
               "RuntimeSettingsV1 layout changed");
_Static_assert(sizeof(metask_agentcore_model_price_v1) == 72,
               "ModelPriceV1 layout changed");
_Static_assert(METASK_AGENTCORE_PREVIEW_ALL == 0x7fULL,
               "preview bits changed");
_Static_assert(sizeof(metask_agentcore_api_v1) == 144,
               "AgentCore root layout changed");
_Static_assert(offsetof(metask_agentcore_api_v1, provider) == 88,
               "AgentCore root provider table moved");
_Static_assert(sizeof(metask_agentcore_provider_api_v1) == 56,
               "Provider table layout changed");
_Static_assert(offsetof(metask_agentcore_provider_api_v1, probe) == 48,
               "Provider table probe moved");
_Static_assert(offsetof(metask_agentcore_api_v1, models) == 96 &&
                   offsetof(metask_agentcore_api_v1, agents) == 104,
               "AgentCore root models and agents tables moved");
_Static_assert(sizeof(metask_agentcore_models_api_v1) == 40 &&
                   sizeof(metask_agentcore_agents_api_v1) == 16,
               "Models and Agents table layouts changed");
_Static_assert(offsetof(metask_agentcore_mcp_api_v1, logout) == 96 &&
                   offsetof(metask_agentcore_skill_api_v1, set_overrides) == 32,
               "MCP and Skill management slots moved");
_Static_assert(METASK_AGENTCORE_MAX_JSON_REQUEST_BYTES_V1 == 65536ULL,
               "provider request byte limit changed");
_Static_assert(METASK_AGENTCORE_STATUS_CONFIG_CONFLICT == 34u,
               "config conflict status changed");
_Static_assert(METASK_AGENTCORE_STATUS_CHECKPOINT_SUPERSEDED == 35u,
               "checkpoint superseded status changed");
_Static_assert(METASK_AGENTCORE_STATUS_TRANSCRIPT_FORMAT_UNSUPPORTED == 36u,
               "transcript format unsupported status changed");
_Static_assert(METASK_AGENTCORE_STATUS_SESSION_HANDOFF_IN_PROGRESS == 37u,
               "session hand-over status changed");
_Static_assert(METASK_AGENTCORE_MAX_WRITER_PRODUCT_BYTES_V1 == 128ULL &&
                   METASK_AGENTCORE_TRANSCRIPT_ERROR_UNSUPPORTED_FORMAT == 8u &&
                   offsetof(metask_agentcore_runtime_settings_v1, writer_product) == 104 &&
                   offsetof(metask_agentcore_runtime_settings_v1, sessions_dir) == 120,
               "RuntimeSettingsV1 writer_product, sessions_dir or transcript error code changed");
_Static_assert(offsetof(metask_agentcore_session_restore_config_v1, run_control_flags) == 32 &&
                   offsetof(metask_agentcore_session_restore_config_v1, reserved1) == 36 &&
                   offsetof(metask_agentcore_session_restore_config_v1, reserved) == 40,
               "Session restore config layout changed");
_Static_assert(offsetof(metask_agentcore_api_v1, auth) == 80,
               "AgentCore root auth table moved");
_Static_assert(sizeof(metask_agentcore_auth_api_v1) == 80,
               "Auth table layout changed");
_Static_assert(offsetof(metask_agentcore_auth_api_v1, import_token_response) == 72,
               "Auth table import_token_response moved");
_Static_assert(METASK_AGENTCORE_MAX_AUTH_REQUEST_BYTES_V1 == 4096ULL,
               "auth request byte limit changed");
_Static_assert(sizeof(metask_agentcore_run_options_v1) == 40,
               "RunOptionsV1 layout changed");
_Static_assert(offsetof(metask_agentcore_run_options_v1, stream_retry_budget) == 32,
               "RunOptionsV1 stream retry budget moved");
_Static_assert(METASK_AGENTCORE_MAX_STREAM_RETRY_BUDGET_V1 == 8u,
               "stream retry budget limit changed");
_Static_assert(sizeof(metask_agentcore_runtime_api_v1) == 48,
               "Runtime table layout changed");
_Static_assert(offsetof(metask_agentcore_runtime_api_v1, lock_process_spawn) == 24,
               "Runtime table lock_process_spawn moved");
_Static_assert(offsetof(metask_agentcore_runtime_api_v1, unlock_process_spawn) == 32,
               "Runtime table unlock_process_spawn moved");
_Static_assert(offsetof(metask_agentcore_runtime_api_v1, describe_directories) == 40,
               "Runtime table describe_directories moved");
_Static_assert(sizeof(metask_agentcore_session_api_v1) == 88 &&
                   offsetof(metask_agentcore_session_api_v1, run_input_constrained) == 72 &&
                   offsetof(metask_agentcore_session_api_v1, abort_shell) == 80,
               "Session table layout changed");
_Static_assert(METASK_AGENTCORE_MAX_CREDENTIAL_BYTES_V1 == 16384ULL,
               "credential byte limit changed");
_Static_assert(sizeof(metask_agentcore_session_control_api_v1) == 192 &&
                   offsetof(metask_agentcore_session_control_api_v1, poll_events) == 128 &&
                   offsetof(metask_agentcore_session_control_api_v1, append_input) == 136 &&
                   offsetof(metask_agentcore_session_control_api_v1, initialize) == 144 &&
                   offsetof(metask_agentcore_session_control_api_v1, export_state) == 152 &&
                   offsetof(metask_agentcore_session_control_api_v1, rollback_for_retry) == 160 &&
                   offsetof(metask_agentcore_session_control_api_v1, export_increment) == 168 &&
                   offsetof(metask_agentcore_session_control_api_v1, rename_session) == 176 &&
                   offsetof(metask_agentcore_session_control_api_v1, handoff) == 184,
               "Session Control table layout changed");
_Static_assert(sizeof(metask_agentcore_session_create_config_v1) == 88 &&
                   offsetof(metask_agentcore_session_create_config_v1, auto_title_code) == 80 &&
                   offsetof(metask_agentcore_session_create_config_v1, sync_gate_code) == 84 &&
                   METASK_AGENTCORE_SYNC_GATE_OFF == 0u &&
                   METASK_AGENTCORE_SYNC_GATE_ON == 1u &&
                   METASK_AGENTCORE_AUTO_TITLE_DEFAULT == 0u &&
                   METASK_AGENTCORE_AUTO_TITLE_ON == 1u &&
                   METASK_AGENTCORE_AUTO_TITLE_OFF == 2u,
               "Session Create config layout changed");
_Static_assert(sizeof(metask_agentcore_session_initialize_config_v1) == 48 &&
                   offsetof(metask_agentcore_session_initialize_config_v1, initial_goal_json) == 24 &&
                   offsetof(metask_agentcore_session_initialize_config_v1, restore_transcript) == 40 &&
                   offsetof(metask_agentcore_session_initialize_config_v1, sync_gate_code) == 44,
               "Session initialization layout changed");
_Static_assert(sizeof(metask_agentcore_skill_api_v1) == 40,
               "Skill table layout changed");
_Static_assert(sizeof(metask_agentcore_mcp_api_v1) == 112 &&
                   offsetof(metask_agentcore_mcp_api_v1, connect_configured) == 104,
               "MCP table layout changed");
_Static_assert(sizeof(metask_agentcore_goal_api_v1) == 40,
               "Goal table layout changed");
_Static_assert(offsetof(metask_agentcore_api_v1, transcript) == 112 &&
                   offsetof(metask_agentcore_api_v1, jobs) == 120 &&
                   offsetof(metask_agentcore_api_v1, kg) == 128,
               "AgentCore root transcript, jobs and kg tables moved");
_Static_assert(offsetof(metask_agentcore_api_v1, teamwork) == 136 &&
                   sizeof(metask_agentcore_teamwork_api_v1) == 48,
               "AgentCore root teamwork table moved");
_Static_assert(sizeof(metask_agentcore_transcript_api_v1) == 104 &&
                   offsetof(metask_agentcore_transcript_api_v1, delete_session) == 40 &&
                   offsetof(metask_agentcore_transcript_api_v1, export_session) == 48 &&
                   offsetof(metask_agentcore_transcript_api_v1, rename_session) == 56 &&
                   offsetof(metask_agentcore_transcript_api_v1, set_archived) == 64 &&
                   offsetof(metask_agentcore_transcript_api_v1, migrate_sessions) == 72 &&
                   offsetof(metask_agentcore_transcript_api_v1, session_occupancy) == 80 &&
                   offsetof(metask_agentcore_transcript_api_v1, request_handoff) == 88 &&
                   offsetof(metask_agentcore_transcript_api_v1, import_progress) == 96 &&
                   offsetof(metask_agentcore_run_result_v1, transcript_outcome_code) == 48 &&
                   offsetof(metask_agentcore_run_result_v1, transcript_error_code) == 52 &&
                   offsetof(metask_agentcore_compact_result_v1, transcript_outcome_code) == 72 &&
                   offsetof(metask_agentcore_compact_result_v1, transcript_error_code) == 76 &&
                   sizeof(metask_agentcore_jobs_api_v1) == 56 &&
                   offsetof(metask_agentcore_jobs_api_v1, stop_all) == 48 &&
                   sizeof(metask_agentcore_kg_api_v1) == 32,
               "Transcript, Jobs and Kg table layouts changed");
_Static_assert(offsetof(metask_agentcore_team_api_v1, read_inbox) == 32,
               "Team read_inbox moved");
_Static_assert(offsetof(metask_agentcore_team_api_v1, take_spawn) == 40,
               "Team take_spawn moved");
_Static_assert(sizeof(metask_agentcore_team_api_v1) == 48,
               "Team table layout changed");
_Static_assert(sizeof(metask_agentcore_team_config_v1) == 88,
               "Team config layout changed");
_Static_assert(METASK_AGENTCORE_TEAM_ROLE_LEAD == 1u &&
                   METASK_AGENTCORE_TEAM_ROLE_MEMBER == 2u,
               "team role codes changed");
_Static_assert(METASK_AGENTCORE_MAX_TEAM_NAME_BYTES_V1 == 64u &&
                   METASK_AGENTCORE_MAX_TEAM_MEMBER_BYTES_V1 == 64u,
               "team byte limits changed");
_Static_assert(METASK_AGENTCORE_STATUS_GOAL_CONFLICT == 30u,
               "goal conflict status changed");
_Static_assert(METASK_AGENTCORE_STATUS_MESSAGE_POSITION_OUT_OF_RANGE == 31u &&
                   METASK_AGENTCORE_STATUS_NOT_USER_MESSAGE == 32u &&
                   METASK_AGENTCORE_STATUS_MESSAGE_POSITION_COMPACTED == 33u,
               "rewind refusal statuses changed");
_Static_assert(METASK_AGENTCORE_RUN_INPUT_GOAL_CONTINUATION == 4u,
               "goal continuation input kind changed");

_Static_assert(METASK_AGENTCORE_MAX_SUBMITTED_INPUTS_V1 == 64ULL,
               "submitted input count limit changed");
_Static_assert(METASK_AGENTCORE_MAX_SUBMITTED_INPUT_BYTES_V1 == 16777216ULL,
               "submitted input byte limit changed");
_Static_assert(METASK_AGENTCORE_MAX_SKILL_FILE_CONTENT_BYTES_V1 == 16777216ULL,
               "Skill file limit changed");
_Static_assert(METASK_AGENTCORE_MAX_SKILL_CONTENT_BYTES_V1 == 33554432ULL,
               "Skill content limit changed");
_Static_assert(METASK_AGENTCORE_MAX_SKILL_FILES_V1 == 1024ULL,
               "Skill file-count limit changed");
_Static_assert(METASK_AGENTCORE_MAX_SKILL_ENTRIES_V1 == 4096ULL,
               "Skill entry-count limit changed");
_Static_assert(METASK_AGENTCORE_MAX_SKILL_CATALOG_CONTENT_BYTES_V1 == 67108864ULL,
               "catalog content limit changed");
_Static_assert(METASK_AGENTCORE_MAX_SKILL_RUNTIME_RETAINED_SNAPSHOT_BYTES_V1 == 268435456ULL,
               "Runtime retained-snapshot limit changed");
_Static_assert(METASK_AGENTCORE_PROTOCOL_DEFAULT == 0u,
               "provider protocol default changed");
_Static_assert(METASK_AGENTCORE_OPENAI_PROTOCOL_RESPONSES == 1u,
               "OpenAI Responses protocol code changed");
_Static_assert(sizeof(metask_agentcore_run_input_part_v1) == 72,
               "multimodal part layout changed");
_Static_assert(METASK_AGENTCORE_RUN_INPUT_MULTIMODAL == 3u &&
                   METASK_AGENTCORE_RUN_INPUT_PART_TEXT == 1u &&
                   METASK_AGENTCORE_RUN_INPUT_PART_IMAGE == 2u,
               "multimodal run input codes changed");
_Static_assert(METASK_AGENTCORE_MAX_RUN_INPUT_PARTS_V1 == 64ULL,
               "multimodal part-count limit changed");
_Static_assert(METASK_AGENTCORE_MAX_RUN_INPUT_IMAGE_DATA_BYTES_V1 == 5000000ULL,
               "image part payload limit changed");
_Static_assert(METASK_AGENTCORE_STATUS_IMAGE_INPUT_UNSUPPORTED == 28u,
               "image capability status changed");
_Static_assert(METASK_AGENTCORE_STATUS_IMAGE_INPUT_CAPABILITY_UNKNOWN == 29u &&
                   METASK_AGENTCORE_CAPABILITY_SUPPORTED == 1u &&
                   METASK_AGENTCORE_CAPABILITY_UNSUPPORTED == 2u,
               "model capability codes changed");
_Static_assert(METASK_AGENTCORE_MAX_MODEL_CAPABILITIES_V1 == 256ULL &&
                   METASK_AGENTCORE_MAX_MODEL_CAPABILITY_MODEL_BYTES_V1 == 256ULL,
               "model capability limits changed");
_Static_assert(sizeof(metask_agentcore_model_capability_v1) == 40 &&
                   sizeof(metask_agentcore_model_profile_v1) == 72 &&
                   offsetof(metask_agentcore_model_capability_v1, profile) == 24 &&
                   offsetof(metask_agentcore_model_capability_v1, reserved1) == 32 &&
                   offsetof(metask_agentcore_model_profile_v1, max_input_tokens) == 8 &&
                   offsetof(metask_agentcore_model_profile_v1, max_tokens) == 16 &&
                   sizeof(metask_agentcore_session_host_config_v1) == 168,
               "model capability layouts changed");
_Static_assert(sizeof(metask_agentcore_prompt_section_v1) == 72 &&
                   sizeof(metask_agentcore_prompt_profile_v1) == 56 &&
                   sizeof(metask_agentcore_context_block_v1) == 56,
               "prompt profile and context block layouts changed");
_Static_assert(METASK_AGENTCORE_PROMPT_OP_ADD == 1u &&
                   METASK_AGENTCORE_PROMPT_OP_REPLACE == 2u &&
                   METASK_AGENTCORE_PROMPT_OP_REMOVE == 3u,
               "prompt profile op codes changed");
_Static_assert(METASK_AGENTCORE_MAX_PROMPT_PROFILE_SECTIONS_V1 == 64ULL &&
                   METASK_AGENTCORE_MAX_PROMPT_SECTION_TEXT_BYTES_V1 == 65536ULL &&
                   METASK_AGENTCORE_MAX_PROMPT_PROFILE_TEXT_BYTES_V1 == 262144ULL &&
                   METASK_AGENTCORE_MAX_CONTEXT_BLOCKS_V1 == 32ULL &&
                   METASK_AGENTCORE_MAX_CONTEXT_BLOCK_LABEL_BYTES_V1 == 64ULL &&
                   METASK_AGENTCORE_MAX_CONTEXT_BLOCK_TEXT_BYTES_V1 == 65536ULL &&
                   METASK_AGENTCORE_MAX_CONTEXT_BLOCKS_TOTAL_BYTES_V1 == 262144ULL,
               "prompt profile and context block limits changed");

const metask_agentcore_api_v1 *agentcore_header_compile_probe(void) {
    return metask_agentcore_api_v1_discover();
}

void agentcore_revision_fifteen_type_probe(void) {
    metask_agentcore_runtime_config_v1 runtime = {0};
    metask_agentcore_session_host_config_v1 host = {0};
    metask_agentcore_session_create_config_v1 create = {0};
    metask_agentcore_session_restore_config_v1 restore = {0};
    metask_agentcore_mcp_server_v1 server = {0};
    metask_agentcore_mcp_configuration_v1 mcp_configuration = {0};
    metask_agentcore_mcp_apply_report_v1 mcp_report = {0};
    metask_agentcore_run_input_part_v1 part = {0};
    metask_agentcore_run_input_v1 run_input = {0};
    metask_agentcore_checkpoint_export_config_v1 checkpoint = {0};
    metask_agentcore_checkpoint_export_result_v1 checkpoint_result = {0};
    metask_agentcore_prompt_section_v1 prompt_section = {0};
    metask_agentcore_prompt_profile_v1 prompt_profile = {0};
    metask_agentcore_context_block_v1 context_block = {0};
    metask_agentcore_run_options_v1 run_options = {0};
    metask_agentcore_owned_bytes_v1 diagnostic =
        metask_agentcore_owned_bytes_v1_empty();

    runtime.struct_size = (uint32_t)sizeof(runtime);
    host.struct_size = (uint32_t)sizeof(host);
    host.protocol_kind_code = METASK_AGENTCORE_PROTOCOL_DEFAULT;
    create.struct_size = (uint32_t)sizeof(create);
    create.host = &host;
    restore.struct_size = (uint32_t)sizeof(restore);
    restore.host = &host;
    server.struct_size = (uint32_t)sizeof(server);
    server.namespace_ = metask_agentcore_bytes_view_v1_from("probe", 5);
    mcp_configuration.struct_size = (uint32_t)sizeof(mcp_configuration);
    mcp_report.struct_size = (uint32_t)sizeof(mcp_report);
    part.struct_size = (uint32_t)sizeof(part);
    part.kind_code = METASK_AGENTCORE_RUN_INPUT_PART_IMAGE;
    run_input.struct_size = (uint32_t)sizeof(run_input);
    run_input.kind_code = METASK_AGENTCORE_RUN_INPUT_MULTIMODAL;
    run_input.parts = &part;
    run_input.part_count = 1;
    checkpoint.struct_size = (uint32_t)sizeof(checkpoint);
    checkpoint_result.struct_size = (uint32_t)sizeof(checkpoint_result);
    prompt_section.struct_size = (uint32_t)sizeof(prompt_section);
    prompt_section.op_code = METASK_AGENTCORE_PROMPT_OP_REPLACE;
    prompt_section.id = metask_agentcore_bytes_view_v1_from("metacodes:identity", 18);
    prompt_section.text = metask_agentcore_bytes_view_v1_from("You are a probe.", 16);
    prompt_profile.struct_size = (uint32_t)sizeof(prompt_profile);
    prompt_profile.sections = &prompt_section;
    prompt_profile.section_count = 1;
    create.prompt_profile = &prompt_profile;
    context_block.struct_size = (uint32_t)sizeof(context_block);
    context_block.label = metask_agentcore_bytes_view_v1_from("currentDate", 11);
    context_block.text = metask_agentcore_bytes_view_v1_from("Today.", 6);
    run_options.struct_size = (uint32_t)sizeof(run_options);
    run_options.max_turns = 1;
    run_options.context_blocks = &context_block;
    run_options.context_block_count = 1;

    (void)runtime;
    (void)create;
    (void)restore;
    (void)server;
    (void)mcp_configuration;
    (void)mcp_report;
    (void)run_input;
    (void)checkpoint;
    (void)checkpoint_result;
    (void)run_options;
    metask_agentcore_owned_bytes_v1_release((const metask_agentcore_api_v1 *)0,
                                            &diagnostic);
}

void agentcore_revision_fifteen_call_shape_probe(
    const metask_agentcore_api_v1 *api,
    const metask_agentcore_runtime_config_v1 *runtime_config,
    const metask_agentcore_runtime_plugin_config_v1 *plugins,
    metask_agentcore_runtime **runtime,
    metask_agentcore_owned_bytes_v1 *diagnostic) {
    if (api == 0) return;
    (void)api->runtime->create(runtime_config, plugins, runtime, diagnostic);
    (void)api->runtime->destroy(*runtime, diagnostic);
    (void)api->session->create;
    (void)api->session->destroy;
    (void)api->session->run_input;
    (void)api->session->abort;
    {
        metask_agentcore_submitted_input_v1 input = {0};
        metask_agentcore_input_receipt_v1 receipt = {0};
        input.struct_size = (uint32_t)sizeof(input);
        input.input_id = 1;
        input.text = metask_agentcore_bytes_view_v1_from("more", 4);
        (void)api->session->submit_input((metask_agentcore_session *)0, 1, &input,
                                         &receipt, diagnostic);
    }
    (void)api->session->update_credential(
        (metask_agentcore_session *)0,
        metask_agentcore_bytes_view_v1_from("sk-next", 7), diagnostic);
    (void)api->session_control->restore;
    (void)api->session_control->describe;
    (void)api->session_control->set_model;
    (void)api->session_control->update_permission_rules;
    (void)api->session_control->compact;
    (void)api->session_control->abort_compact;
    (void)api->session_control->export_checkpoint;
    (void)api->session_control->set_prompt_profile;
    (void)api->session_control->rewind_to_user_message(
        (metask_agentcore_session *)0, (uint64_t)3, diagnostic);
    (void)api->skill->resolve_catalog;
    (void)api->skill->release_catalog;
    (void)api->skill->bind_policy;
    (void)api->mcp->apply_configuration;
    (void)api->mcp->refresh;
    (void)api->mcp->describe;
    (void)api->mcp->update_selection;
    (void)api->buffer_release;
}
