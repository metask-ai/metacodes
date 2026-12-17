const std = @import("std");
const core = @import("core_imports.zig");
const configured = @import("mcp_configured.zig");
const mcp_session = @import("mcp_session.zig");

pub const Surface = struct {
    inner: core.agent_session.RunToolSurface,
    frame: *core.skills_runtime.policy_frame.PolicyFrame,
    servers: ?*const core.mcp_configured.Servers,
    restrictions: []const mcp_session.SkillRestriction,

    pub fn surface(self: *const Surface) core.agent_session.RunToolSurface {
        return .{ .definitions = self.inner.definitions, .dispatcher = .{ .ctx = self, .dispatchFn = dispatch, .metadataFn = metadata, .nameAtFn = nameAt } };
    }

    fn dispatch(raw: *const anyopaque, ctx: *const core.tool_context.ToolContext, name: []const u8, arguments: []const u8) anyerror!core.tools.ToolDispatchOutcome {
        const self: *const Surface = @ptrCast(@alignCast(raw));
        return dispatchCaptured(self.inner.dispatcher, ctx, name, arguments, self.frame, self.servers, self.restrictions);
    }

    fn metadata(raw: *const anyopaque, name: []const u8) ?core.tools.ToolMeta {
        const self: *const Surface = @ptrCast(@alignCast(raw));
        return self.inner.dispatcher.metadata(name);
    }

    fn nameAt(raw: *const anyopaque, index: usize) ?[]const u8 {
        const self: *const Surface = @ptrCast(@alignCast(raw));
        return self.inner.dispatcher.nameAt(index);
    }
};

pub fn dispatchCaptured(dispatcher: core.tools.ToolDispatcher, ctx: *const core.tool_context.ToolContext, name: []const u8, arguments: []const u8, frame: *core.skills_runtime.policy_frame.PolicyFrame, servers: ?*const core.mcp_configured.Servers, restrictions: []const mcp_session.SkillRestriction) anyerror!core.tools.ToolDispatchOutcome {
    const spawning = std.mem.eql(u8, name, "Agent") or std.mem.eql(u8, name, "Task") or std.mem.eql(u8, name, "TaskBatch") or std.mem.eql(u8, name, "SpawnTeammate");
    if (spawning and ctx.permission_ctx != null and ctx.resource_lease != null) {
        var permission = ctx.permission_ctx.?.scopedDerive(null);
        const resources = try Resources.capture(ctx.resource_lease.?, frame, servers, restrictions, &permission);
        defer resources.release();
        var projected = ctx.*;
        projected.permission_ctx = &permission;
        projected.resource_lease = resources.lease();
        return dispatcher.dispatch(&projected, name, arguments);
    }
    return dispatcher.dispatch(ctx, name, arguments);
}

pub const Resources = struct {
    refs: std.atomic.Value(usize) = .init(1),
    arena: std.heap.ArenaAllocator,
    parent: core.tool_context.ResourceLease,
    frame: *core.skills_runtime.policy_frame.PolicyFrame,
    servers: ?*const core.mcp_configured.Servers,
    restrictions: []const mcp_session.SkillRestriction,
    delegate: ?core.permission.PermissionDecisionOverride,

    pub fn capture(parent: core.tool_context.ResourceLease, frame: *core.skills_runtime.policy_frame.PolicyFrame, servers: ?*const core.mcp_configured.Servers, restrictions: []const mcp_session.SkillRestriction, permission: *core.permission.PermissionContext) !*Resources {
        parent.retain();
        errdefer parent.release();
        return createOwned(parent, frame, servers, restrictions, permission);
    }

    fn createOwned(parent: core.tool_context.ResourceLease, frame: *core.skills_runtime.policy_frame.PolicyFrame, servers: ?*const core.mcp_configured.Servers, restrictions: []const mcp_session.SkillRestriction, permission: *core.permission.PermissionContext) !*Resources {
        const gpa = std.heap.c_allocator;
        const self = try gpa.create(Resources);
        errdefer gpa.destroy(self);
        try frame.retain();
        errdefer frame.release();
        self.* = .{
            .arena = .init(gpa),
            .parent = parent,
            .frame = frame,
            .servers = servers,
            .restrictions = &.{},
            .delegate = permission.decision_override,
        };
        errdefer self.arena.deinit();
        const arena = self.arena.allocator();
        const copies = try arena.alloc(mcp_session.SkillRestriction, restrictions.len);
        for (restrictions, copies) |rule, *copy| copy.* = .{
            .allowed = try copyStrings(arena, rule.allowed),
            .disallowed = try copyStrings(arena, rule.disallowed),
        };
        self.restrictions = copies;
        permission.decision_override = .{ .ctx = self, .decideFn = decide, .decideCallFn = decideCall };
        return self;
    }

    fn copyStrings(arena: std.mem.Allocator, strings: []const []const u8) ![]const []const u8 {
        const copies = try arena.alloc([]const u8, strings.len);
        for (strings, copies) |string, *copy| copy.* = try arena.dupe(u8, string);
        return copies;
    }

    pub fn lease(self: *Resources) core.tool_context.ResourceLease {
        return .{ .ctx = self, .retainFn = retain, .releaseFn = releaseRaw, .forkFn = fork };
    }

    fn retain(raw: *anyopaque) void {
        const self: *Resources = @ptrCast(@alignCast(raw));
        _ = self.refs.fetchAdd(1, .monotonic);
    }

    fn releaseRaw(raw: *anyopaque) void {
        const self: *Resources = @ptrCast(@alignCast(raw));
        self.release();
    }

    pub fn release(self: *Resources) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        self.frame.release();
        self.arena.deinit();
        self.parent.release();
        std.heap.c_allocator.destroy(self);
    }

    fn fork(raw: *anyopaque, permission: *core.permission.PermissionContext) !core.tool_context.ResourceLease {
        const self: *Resources = @ptrCast(@alignCast(raw));
        const parent = try self.parent.fork(permission);
        errdefer parent.release();
        const child = try createOwned(parent, self.frame, self.servers, self.restrictions, permission);
        return child.lease();
    }

    fn allows(self: *const Resources, name: []const u8, arguments: []const u8) bool {
        if (self.servers) |servers| {
            if (servers.registry.find(name) != null) return configured.Surface.allowsSkillRestrictions(servers, name, self.restrictions);
        }
        return self.frame.executionPolicy().allowsInvocation(name, arguments);
    }

    fn decide(raw: *anyopaque, name: []const u8, arguments: []const u8, imported: core.permission.ImportedPermissionDecision) ?core.permission.PermissionResult {
        const self: *Resources = @ptrCast(@alignCast(raw));
        if (!self.allows(name, arguments)) return .deny;
        return if (self.delegate) |delegate| delegate.decide(name, arguments, imported) else null;
    }

    fn decideCall(raw: *anyopaque, tool_call_id: []const u8, name: []const u8, arguments: []const u8, imported: core.permission.ImportedPermissionDecision) ?core.permission.PermissionResult {
        const self: *Resources = @ptrCast(@alignCast(raw));
        if (!self.allows(name, arguments)) return .deny;
        return if (self.delegate) |delegate| delegate.decideCall(tool_call_id, name, arguments, imported) else null;
    }
};
