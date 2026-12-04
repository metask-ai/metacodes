const std = @import("std");
const sdk = @import("agentcore-sdk");
const wire = sdk.types;

var active: ?*Gate = null;

pub const Gate = struct {
    source: sdk.Api,
    raw: wire.ApiV1,
    session: wire.SessionApiV1,
    jobs: wire.JobsApiV1,
    status: u32,
    stop_status: ?u32 = null,
    callbacks: ?wire.SessionCallbacksV1 = null,
    destroy_context: ?*anyopaque = null,
    before_destroy: ?*const fn (*anyopaque) void = null,

    pub fn install(self: *Gate, source: sdk.Api, status: u32) void {
        std.debug.assert(active == null);
        self.* = .{ .source = source, .raw = source.raw.*, .session = source.raw.session.?.*, .jobs = source.raw.jobs.?.*, .status = status };
        self.raw.session = &self.session;
        self.raw.jobs = &self.jobs;
        self.session.create = create;
        self.session.destroy = destroy;
        self.jobs.stop_all = stop;
        active = self;
    }

    pub fn api(self: *Gate) !sdk.Api {
        return sdk.Api.validate(&self.raw);
    }

    pub fn deinit(self: *Gate) void {
        if (active == self) active = null;
    }

    fn create(runtime: ?*wire.RuntimeHandle, config: ?*const wire.SessionCreateConfigV1, callbacks: ?*const wire.SessionCallbacksV1, out: ?*?*wire.SessionHandle, diagnostic: ?*wire.OwnedBytesV1) callconv(.c) u32 {
        const self = active.?;
        const status = self.source.session().create()(runtime, config, callbacks, out, diagnostic);
        if (status == wire.STATUS_OK) self.callbacks = callbacks.?.*;
        return status;
    }

    fn destroy(handle: ?*wire.SessionHandle, diagnostic: ?*wire.OwnedBytesV1) callconv(.c) u32 {
        const self = active.?;
        if (self.before_destroy) |before| before(self.destroy_context.?);
        if (self.status == wire.STATUS_OK) return self.source.session().destroy()(handle, diagnostic);
        if (diagnostic) |out| out.* = .{ .ptr = null, .len = 0 };
        return self.status;
    }

    fn stop(handle: ?*wire.SessionHandle, diagnostic: ?*wire.OwnedBytesV1) callconv(.c) u32 {
        const self = active.?;
        if (self.stop_status) |status| if (status != wire.STATUS_OK) {
            if (diagnostic) |out| out.* = .{ .ptr = null, .len = 0 };
            return status;
        };
        return self.source.jobs().stopAll()(handle, diagnostic);
    }
};
