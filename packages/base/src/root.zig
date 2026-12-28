const std = @import("std");

pub const api = struct {
    pub const model_error = @import("api/model_error.zig");
    pub const model_name = @import("api/model_name.zig");
};
pub const app = struct {
    pub const account_catalog = @import("app/account_catalog.zig");
    pub const config_reports = @import("app/config_reports.zig");
    pub const invocation = @import("app/invocation.zig");
    pub const kg_commands = @import("app/kg_commands.zig");
    pub const launcher = @import("app/launcher.zig");
    pub const mcp_probe = @import("app/mcp_probe.zig");
    pub const model_offers = @import("app/model_offers.zig");
    pub const model_aliases = @import("app/model_aliases.zig");
    pub const model_routes = @import("app/model_routes.zig");
    pub const provider_commands = @import("app/provider_commands.zig");
    pub const provider_keys = @import("app/provider_keys.zig");
    pub const session_auth = @import("app/session_auth.zig");
    pub const session_commands = @import("app/session_commands.zig");
    pub const session_host = @import("app/session_host.zig");
    pub const session_inputs = @import("app/session_inputs.zig");
    pub const session_models = @import("app/session_models.zig");
    pub const skill_commands = @import("app/skill_commands.zig");
    pub const skill_sources = @import("app/skill_sources.zig");
    pub const startup = @import("app/startup.zig");
    pub const startup_view = @import("app/startup_view.zig");
    pub const state_recovery = @import("app/state_recovery.zig");
    pub const tui_entry = @import("app/tui_entry.zig");
};
pub const highlight = struct {
    pub const highlight = @import("highlight/highlight.zig");
    pub const hl_adapter = @import("highlight/hl_adapter.zig");
};
pub const evaluation = @import("evaluation.zig");
pub const request_gate = @import("request_gate.zig");
pub const release_contract = @import("release_contract.zig");
pub const symbols = struct {
    pub const symbol = @import("symbols/symbol.zig");
};
pub const tools = struct {
    pub const test_tmp = @import("tools/test_tmp.zig");
};
pub const util = struct {
    pub const abort = @import("util/abort.zig");
    pub const archive_fixture = @import("util/archive_fixture.zig");
    pub const command_name = @import("util/command_name.zig");
    pub const controller_git = @import("util/controller_git.zig");
    pub const curl_download = @import("util/curl_download.zig");
    pub const event_journal = @import("util/event_journal.zig");
    pub const file_digest = @import("util/file_digest.zig");
    pub const file_lock = @import("util/file_lock.zig");
    pub const fs = @import("util/fs.zig");
    pub const http = @import("util/http.zig");
    pub const http_surface = @import("util/http_surface.zig");
    pub const json = @import("util/json.zig");
    pub const json_depth = @import("util/json_depth.zig");
    pub const json_merge = @import("util/json_merge.zig");
    pub const log = @import("util/log.zig");
    pub const model = @import("util/model.zig");
    pub const path = @import("util/path.zig");
    pub const pricing = @import("util/pricing.zig");
    pub const product_executable = @import("util/product_executable.zig");
    pub const project_rules_layout = @import("util/project_rules_layout.zig");
    pub const permission_mode = @import("util/permission_mode.zig");
    pub const reasoning_effort = @import("util/reasoning_effort.zig");
    pub const release_source = @import("util/release_source.zig");
    pub const secure = @import("util/secure.zig");
    pub const session_id = @import("util/session_id.zig");
    pub const spawn = @import("util/spawn.zig");
    pub const span_store = @import("util/span_store.zig");
    pub const state_root = @import("util/state_root.zig");
    pub const time = @import("util/time.zig");
    pub const token_counts = @import("util/token_counts.zig");
    pub const toml = @import("util/toml.zig");
    pub const toolchain = @import("util/toolchain.zig");
    pub const unit_archive = @import("util/unit_archive.zig");
    pub const url = @import("util/url.zig");
    pub const usage = @import("util/usage.zig");
    pub const utf8 = @import("util/utf8.zig");
};
pub const wire_v1 = @import("wire_v1.zig");
pub const transcript_continuation = "Your previous response was cut off by the token limit. Continue exactly where you left off, without repeating.";
pub const kernel_command = @import("kernel_command.zig");
pub const next_step = @import("next_step.zig");
pub const version = @import("version.zig");
pub const version_info = @import("version_info.zig");
pub const platform = @import("platform");

pub const AbortSignal = util.abort.AbortSignal;
pub const RequestId = util.log.RequestId;

test {
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(api);
    std.testing.refAllDecls(app);
    std.testing.refAllDecls(highlight);
    std.testing.refAllDecls(symbols);
    std.testing.refAllDecls(tools);
    std.testing.refAllDecls(util);
}
