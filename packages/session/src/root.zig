const std = @import("std");

pub const core = struct {
    pub const agent_session = @import("core/agent_session.zig");
    pub const host_queue = @import("core/host_queue.zig");
    pub const hosted_session = @import("core/hosted_session.zig");
    pub const kg_attachment = @import("core/kg_attachment.zig");
    pub const run_policy = @import("core/run_policy.zig");
    pub const session_autotitle_runner = @import("core/session_autotitle_runner.zig");
    pub const session_host = @import("core/session_host.zig");
};

test {
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(core);
}
