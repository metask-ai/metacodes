const web_session = @import("../web/session.zig");
const SessionHost = @import("registry.zig").SessionHost;
const abort = @import("metacodes-base").util.abort;

pub fn abortFn(ctx: *anyopaque, reason: abort.Reason) void {
    const state: *const web_session.StateSource = @ptrCast(@alignCast(ctx));
    state.interrupt(reason);
}

pub fn driverFn(host: *SessionHost, ctx: *anyopaque) void {
    const state: *const web_session.StateSource = @ptrCast(@alignCast(ctx));
    _ = web_session.drive(state, host.allocator, .{ .daemon = &host.stop_flag });
}
