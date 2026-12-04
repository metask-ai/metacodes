const std = @import("std");
const wire = @import("metask_agentcore_types");
const core = @import("core_imports.zig");
const auth = @import("auth.zig");
const provider = @import("provider.zig");
const controls = @import("run_controls.zig");
const policy_mod = @import("metacodes-session").core.run_policy;
const request_gate = @import("metacodes-coding").core.request_gate;
const sync = @import("platform").sync;
const allocator = std.heap.c_allocator;

const Patch = struct {
    policy: ?std.json.Value = null,
    journal: ?bool = null,
    project_rules: ?bool = null,
    progress_updates: ?bool = null,
    allowed_tools: ?[]const []const u8 = null,
};

pub const Owned = struct {
    refs: std.atomic.Value(usize) = .init(1),
    mutex: sync.Mutex = .{},
    arena: std.heap.ArenaAllocator,
    policy: policy_mod.Owned,
    patch: Patch,
    callbacks: wire.RunConstraintsV1,
    identity: core.agent_session.RunIdentity,
    handle: *wire.SessionHandle,
    failure_ctx: *anyopaque,
    failure_fn: *const fn (*anyopaque) void,
    retained: bool = false,

    pub fn create(descriptor: *const wire.RunConstraintsV1, base: policy_mod.RunPolicy, journal_available: bool, project_rules: bool, identity: core.agent_session.RunIdentity, handle: *wire.SessionHandle, failure_ctx: *anyopaque, failure_fn: *const fn (*anyopaque) void, failure: *auth.Failure) auth.Error!*Owned {
        if (descriptor.struct_size != @sizeOf(wire.RunConstraintsV1) or descriptor.reserved0 != 0 or !std.mem.allEqual(u64, &descriptor.reserved, 0))
            return provider.invalid(failure, "invalid_run_constraints", &.{});
        if ((descriptor.on_request != null and (descriptor.retain == null or descriptor.release == null)) or
            (descriptor.on_request == null and (descriptor.ctx != null or descriptor.retain != null or descriptor.release != null)))
            return provider.invalid(failure, "invalid_constraint_callbacks", &.{});
        if (descriptor.policy_json.len > wire.MAX_METADATA_STRING_BYTES_V1)
            return auth.refuse(failure, wire.STATUS_RESOURCE_LIMIT, "run constraints exceed the ABI limit");
        if ((descriptor.policy_json.ptr == null) != (descriptor.policy_json.len == 0))
            return provider.invalid(failure, "invalid_run_constraints", &.{});
        const self = allocator.create(Owned) catch return auth.outOfMemory(failure);
        self.* = .{
            .arena = std.heap.ArenaAllocator.init(allocator),
            .policy = policy_mod.Owned.initEmpty(allocator),
            .patch = undefined,
            .callbacks = descriptor.*,
            .identity = identity,
            .handle = handle,
            .failure_ctx = failure_ctx,
            .failure_fn = failure_fn,
        };
        errdefer self.release();
        const a = self.arena.allocator();
        const bytes = if (descriptor.policy_json.ptr) |ptr| ptr[0..@intCast(descriptor.policy_json.len)] else "{}";
        if (!std.unicode.utf8ValidateSlice(bytes)) return provider.invalid(failure, "invalid_run_constraints", &.{});
        const owned_bytes = a.dupe(u8, bytes) catch return auth.outOfMemory(failure);
        const patch = try provider.parse(Patch, a, owned_bytes, failure);
        if ((patch.journal orelse journal_available) == false and (patch.project_rules orelse project_rules))
            return provider.invalid(failure, "project_rules_require_journal", &.{});
        if (!journal_available and (patch.journal == true or patch.project_rules == true))
            return provider.invalid(failure, "run_journal_unavailable", &.{});
        if (patch.allowed_tools) |names| {
            if (names.len > wire.MAX_TOOL_COUNT_V1) return auth.refuse(failure, wire.STATUS_RESOURCE_LIMIT, "too many constrained tools");
            for (names) |name| {
                if (name.len == 0 or name.len > wire.MAX_MCP_TOOL_NAME_BYTES_V1 or std.mem.indexOfScalar(u8, name, 0) != null or !std.unicode.utf8ValidateSlice(name))
                    return provider.invalid(failure, "invalid_constrained_tool", &.{});
            }
        }
        const value = if (patch.policy) |p| try controls.patchPolicy(a, p, base, failure) else base;
        const policy = policy_mod.Owned.initCopy(allocator, value) catch |err| return switch (err) {
            error.OutOfMemory => auth.outOfMemory(failure),
            error.InvalidRunPolicy => provider.invalid(failure, "invalid_run_policy_patch", &.{}),
        };
        self.policy.deinit();
        self.policy = policy;
        self.patch = patch;
        self.callbacks.policy_json = .{ .ptr = owned_bytes.ptr, .len = owned_bytes.len };
        if (descriptor.retain) |retain_fn| {
            if (retain_fn(descriptor.ctx) != wire.STATUS_OK)
                return auth.refuse(failure, wire.STATUS_CALLBACK_FAILED, "constraint context retain failed");
            self.retained = true;
        }
        return self;
    }

    pub fn retain(self: *Owned) void {
        _ = self.refs.fetchAdd(1, .monotonic);
    }

    pub fn release(self: *Owned) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        if (self.retained) self.callbacks.release.?(self.callbacks.ctx);
        self.policy.deinit();
        self.arena.deinit();
        allocator.destroy(self);
    }

    pub fn native(self: *Owned) core.agent_session.RunConstraints {
        return .{
            .policy = if (self.patch.policy != null) &self.policy.policy else null,
            .journal = self.patch.journal,
            .project_rules = self.patch.project_rules,
            .progress_updates = self.patch.progress_updates,
            .request_gate = if (self.callbacks.on_request != null) self.gate() else null,
            .execution_policy = if (self.patch.allowed_tools != null) self.executionPolicy() else null,
        };
    }

    pub fn allowsTool(self: *const Owned, name: []const u8) bool {
        const names = self.patch.allowed_tools orelse return true;
        for (names) |allowed| if (std.mem.eql(u8, name, allowed)) return true;
        return false;
    }

    fn tool(raw: *const anyopaque, name: []const u8) bool {
        const self: *const Owned = @ptrCast(@alignCast(raw));
        return self.allowsTool(name);
    }

    fn invocation(raw: *const anyopaque, name: []const u8, _: []const u8) bool {
        return tool(raw, name);
    }

    fn executionPolicy(self: *Owned) core.tools.ToolExecutionPolicy {
        return .{ .ctx = self, .allowsToolFn = tool, .allowsInvocationFn = invocation };
    }

    fn gate(self: *Owned) request_gate.Gate {
        return .{ .ctx = self, .allows_fn = unbounded, .allows_request_fn = bounded };
    }

    fn unbounded(raw: *anyopaque) bool {
        return bounded(raw, .{ .max_input_tokens = std.math.maxInt(u64), .max_output_tokens = std.math.maxInt(u64) });
    }

    fn bounded(raw: *anyopaque, bound: request_gate.RequestBound) bool {
        const self: *Owned = @ptrCast(@alignCast(raw));
        self.mutex.lock();
        defer self.mutex.unlock();
        var context = std.mem.zeroes(wire.RunContextV1);
        context.struct_size = @sizeOf(wire.RunContextV1);
        context.session = self.handle;
        context.run_id = self.identity.run_id;
        const id = self.identity.session_id.asSlice();
        context.session_id = .{ .ptr = id.ptr, .len = id.len };
        const input = wire.RequestBoundV1{ .struct_size = @sizeOf(wire.RequestBoundV1), .reserved0 = 0, .max_input_tokens = bound.max_input_tokens, .max_output_tokens = bound.max_output_tokens };
        return switch (self.callbacks.on_request.?(self.callbacks.ctx, &context, &input)) {
            0 => false,
            1 => true,
            else => blk: {
                self.failure_fn(self.failure_ctx);
                break :blk false;
            },
        };
    }
};
