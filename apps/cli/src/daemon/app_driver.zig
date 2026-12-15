const std = @import("std");
const SessionId = @import("metacodes-base").util.session_id.SessionId;
const web_session = @import("../web/session.zig");
const SessionHost = @import("registry.zig").SessionHost;
const abort = @import("metacodes-base").util.abort;

pub fn attach(binding: *web_session.SessionBinding, gpa: std.mem.Allocator, id: SessionId) !*SessionHost {
    const kernel = @import("../kernel_runtime.zig").started() orelse return error.RuntimeNotStarted;
    const host = try SessionHost.create(gpa, id, @ptrCast(&binding.state), driverFn, null, null);
    const resources = try @import("../web/abi_host.zig").OwnedBackend.adopt(gpa, &host.journal, host, SessionHost.releaseAfterSession);
    resources.inbox = &host.inbox;
    try binding.open(gpa, kernel, resources, &host.generating);
    web_session.journalSessionLifecycle(&host.journal, gpa, .{ .created = id.asSlice() });
    return host;
}

pub fn abortFn(ctx: *anyopaque, reason: abort.Reason) void {
    const state: *const web_session.StateSource = @ptrCast(@alignCast(ctx));
    state.interrupt(reason);
}

pub fn driverFn(host: *SessionHost, ctx: *anyopaque) void {
    const state: *const web_session.StateSource = @ptrCast(@alignCast(ctx));
    _ = web_session.drive(state, host.allocator, .{ .daemon = &host.stop_flag });
}
