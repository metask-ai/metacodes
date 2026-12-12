const std = @import("std");

pub const app_root = @import("app.zig");
pub const app = struct {
    pub const aliases = @import("app/aliases.zig");
    pub const invocation = @import("app/invocation.zig");
    pub const launcher = @import("app/launcher.zig");
    pub const mcp_hotplug = @import("app/mcp_hotplug.zig");
    pub const mcp_startup = @import("metacodes-internal").mcp.startup;
    pub const metask_session_list = @import("app/metask_session_list.zig");
    pub const presets = @import("app/presets.zig");
    pub const route_state = @import("app/route_state.zig");
    pub const route_strings = @import("app/route_strings.zig");
    pub const sign_out = @import("app/sign_out.zig");
    pub const startup_order = @import("app/startup_order.zig");
    pub const state_env = @import("app/state_env.zig");
    pub const teammate_route = @import("app/teammate_route.zig");
};
pub const routing = @import("routing.zig");
pub const configuration = @import("configuration.zig");
pub const feedback = @import("feedback.zig");
pub const feedback_bundle = @import("feedback_bundle.zig");
pub const feedback_reproduce = @import("feedback_reproduce.zig");
pub const feedback_send = @import("feedback_send.zig");
pub const headless = @import("headless.zig");
pub const import_cli = @import("import_cli.zig");
pub const kernel_commands = @import("kernel_commands.zig");
pub const key_sign_in = @import("key_sign_in.zig");
pub const login_status = @import("login_status.zig");
pub const model_picker = @import("model_picker.zig");
pub const next_step = @import("next_step.zig");
pub const resume_hint = @import("resume_hint.zig");
pub const sealed_cli = @import("sealed_cli.zig");
pub const arguments = @import("arguments.zig");
pub const startup = @import("startup.zig");
pub const stream_json_backend = @import("stream_json_backend.zig");
pub const teamwork_host = @import("teamwork_host.zig");
pub const web_surface = @import("web_surface.zig");

test {
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(app);
}
