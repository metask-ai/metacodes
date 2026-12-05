const std = @import("std");
const types = @import("metask_agentcore_types");

pub const Request = struct {
    session_id: []const u8,
    run_id: u64,
    max_input_tokens: u64,
    max_output_tokens: u64,
};

pub const Lease = struct {
    allocator: std.mem.Allocator,
    refs: std.atomic.Value(usize) = .init(1),
    ctx: *anyopaque,
    allows: *const fn (*anyopaque, Request) anyerror!bool,
    destroy: *const fn (*anyopaque) void,

    pub fn create(allocator: std.mem.Allocator, ctx: *anyopaque, allows: *const fn (*anyopaque, Request) anyerror!bool, destroy: *const fn (*anyopaque) void) !*Lease {
        const self = try allocator.create(Lease);
        self.* = .{ .allocator = allocator, .ctx = ctx, .allows = allows, .destroy = destroy };
        return self;
    }

    pub fn release(self: *Lease) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        self.destroy(self.ctx);
        self.allocator.destroy(self);
    }

    pub fn descriptor(self: *Lease, policy_json: []const u8) types.RunConstraintsV1 {
        return .{
            .struct_size = @sizeOf(types.RunConstraintsV1),
            .reserved0 = 0,
            .policy_json = .{ .ptr = if (policy_json.len == 0) null else policy_json.ptr, .len = policy_json.len },
            .ctx = self,
            .on_request = request,
            .retain = retain,
            .release = drop,
            .reserved = .{ 0, 0 },
        };
    }

    fn retain(ctx: ?*anyopaque) callconv(.c) u32 {
        const self: *Lease = @ptrCast(@alignCast(ctx.?));
        _ = self.refs.fetchAdd(1, .monotonic);
        return types.STATUS_OK;
    }

    fn drop(ctx: ?*anyopaque) callconv(.c) void {
        const self: *Lease = @ptrCast(@alignCast(ctx.?));
        self.release();
    }

    fn request(ctx: ?*anyopaque, run_ptr: ?*const types.RunContextV1, bound_ptr: ?*const types.RequestBoundV1) callconv(.c) u32 {
        const self: *Lease = @ptrCast(@alignCast(ctx.?));
        const run = run_ptr orelse return 2;
        const bound = bound_ptr orelse return 2;
        const allowed = self.allows(self.ctx, .{
            .session_id = run.session_id.ptr.?[0..@intCast(run.session_id.len)],
            .run_id = run.run_id,
            .max_input_tokens = bound.max_input_tokens,
            .max_output_tokens = bound.max_output_tokens,
        }) catch return 2;
        return @intFromBool(allowed);
    }
};

test "request gate lease outlives its caller and contains callback errors" {
    const State = struct {
        destroyed: bool = false,
        fn allows(_: *anyopaque, _: Request) !bool {
            return error.Rejected;
        }
        fn destroy(raw: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.destroyed = true;
        }
    };
    var state: State = .{};
    const lease = try Lease.create(std.testing.allocator, &state, State.allows, State.destroy);
    const descriptor = lease.descriptor("{}");
    try std.testing.expectEqual(types.STATUS_OK, descriptor.retain.?(descriptor.ctx));
    lease.release();
    try std.testing.expect(!state.destroyed);
    var run = std.mem.zeroes(types.RunContextV1);
    run.session_id = .{ .ptr = "test".ptr, .len = 4 };
    const bound: types.RequestBoundV1 = .{ .struct_size = @sizeOf(types.RequestBoundV1), .reserved0 = 0, .max_input_tokens = 1, .max_output_tokens = 2 };
    try std.testing.expectEqual(@as(u32, 2), descriptor.on_request.?(descriptor.ctx, &run, &bound));
    descriptor.release.?(descriptor.ctx);
    try std.testing.expect(state.destroyed);
}
