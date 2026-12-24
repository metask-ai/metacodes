//! Single compilation root for the CLI's component tests (`zig build test:cli`).
//!
//! Keep the inventory here as the source of truth. `build.zig` compiles this
//! graph once and the deterministic runner partitions individual test names
//! across processes, as it does for tests/integration_suite.zig.

comptime {
    _ = @import("component/provider_offer_test.zig");
    _ = @import("component/empty_path_env_test.zig");
    _ = @import("component/abi_cli_parity_test.zig");
    _ = @import("component/credential_route_scope_test.zig");
    _ = @import("component/token_renewal_test.zig");
    _ = @import("component/subagent_request_overrides_test.zig");
    _ = @import("component/provider_cli_key_scope_test.zig");
    _ = @import("component/vendor_dialect_test.zig");
    _ = @import("component/bedrock_converse_test.zig");
    _ = @import("component/provider_oauth_login_test.zig");
    _ = @import("component/chatgpt_codex_test.zig");
    _ = @import("component/provider_key_login_test.zig");
    _ = @import("component/custom_providers_cli_test.zig");
    _ = @import("component/session_import_cli_test.zig");
    _ = @import("component/session_occupancy_process_test.zig");
    _ = @import("component/runner_forward_test.zig");
    _ = @import("component/abi_session_test.zig");
    _ = @import("component/session_checkpoint_test.zig");
    _ = @import("component/wire_line_parity_test.zig");
    _ = @import("component/web_abi_host_test.zig");
    _ = @import("component/repl_run_policy_test.zig");
    _ = @import("component/openrouter_login_test.zig");
    _ = @import("component/kimi_code_provider_test.zig");
    _ = @import("component/plugin_runtime_test.zig");
    _ = @import("component/plugin_process_test.zig");
    _ = @import("component/agent_session_permission_scope_test.zig");
    _ = @import("component/frontend_capabilities_test.zig");
    _ = @import("component/kernel_runtime_test.zig");
    _ = @import("component/permission_names_test.zig");
    _ = @import("component/prompt_tool_coupling_test.zig");
    _ = @import("component/base_url_flag_test.zig");
    _ = @import("component/unknown_flag_test.zig");
    _ = @import("component/cli_help_test.zig");
    _ = @import("component/cli_startup_test.zig");
    _ = @import("component/tui_handoff_test.zig");
    _ = @import("component/launcher_hint_test.zig");
    _ = @import("component/state_env_test.zig");
    _ = @import("component/preset_test.zig");
    _ = @import("component/unbound_session_test.zig");
    _ = @import("component/login_logout_test.zig");
    _ = @import("component/next_step_test.zig");
    _ = @import("component/verification_checkpoint_test.zig");
    _ = @import("component/delivery_cadence_test.zig");
    _ = @import("component/isolated_verifier_test.zig");
    _ = @import("component/learning_end_of_run_test.zig");
    _ = @import("component/message_origin_test.zig");
    _ = @import("component/startup_catalogs_test.zig");
    _ = @import("component/mcp_background_startup_test.zig");
    _ = @import("component/bounded_exit_test.zig");
    _ = @import("component/mcp_permission_test.zig");
    _ = @import("component/builtin_tool_permission_test.zig");
    _ = @import("component/mcp_unavailable_notice_test.zig");
    _ = @import("component/mcp_reconnect_test.zig");
    _ = @import("component/mcp_hotplug_test.zig");
    _ = @import("component/mcp_add_remove_test.zig");
    _ = @import("component/cli_command_prompt_test.zig");
    _ = @import("component/prompt_model_identity_test.zig");
    _ = @import("component/model_switch_compact_test.zig");
    _ = @import("component/symbol_capability_test.zig");
    _ = @import("component/auth_test.zig");
    _ = @import("component/vterm_test.zig");
    _ = @import("component/tui_clear_conversation_test.zig");
    _ = @import("component/skill_overrides_test.zig");
    _ = @import("component/skill_hotplug_test.zig");
    _ = @import("component/comment_preview_entry_test.zig");
    _ = @import("component/openai_responses_test.zig");
    _ = @import("component/web_ui_test.zig");
    _ = @import("component/web_message_config_test.zig");
    _ = @import("component/web_auth_test.zig");
    _ = @import("component/serve_sessions_test.zig");
    _ = @import("component/swarm_process_test.zig");
    _ = @import("component/session_api_parity_test.zig");
    _ = @import("component/job_spool_dir_test.zig");
    _ = @import("component/config_diagnostics_test.zig");
    _ = @import("component/workspace_root_refresh_test.zig");
    _ = @import("component/worktree_root_test.zig");
    _ = @import("component/teammate_worktree_permission_test.zig");
    _ = @import("component/kg_state_test.zig");
    _ = @import("component/jev_default_test.zig");
    _ = @import("component/update_test.zig");
}
