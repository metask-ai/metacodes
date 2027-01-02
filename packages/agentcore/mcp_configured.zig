const std = @import("std");
const core = @import("core_imports.zig");

const Servers = core.mcp_configured.Servers;
const DynRegistry = core.tools_dynamic.DynRegistry;
const session_permission = @import("session_permission.zig");

pub const Restriction = struct {
    servers: *const Servers,
    parent: core.tools.ToolExecutionPolicy,
    rules: []const @import("mcp_session.zig").SkillRestriction,

    pub fn policy(self: *const Restriction) core.tools.ToolExecutionPolicy {
        return .{ .ctx = self, .allowsToolFn = allowsTool, .allowsInvocationFn = allowsInvocation };
    }

    fn allowsTool(raw: *const anyopaque, name: []const u8) bool {
        const self: *const Restriction = @ptrCast(@alignCast(raw));
        if (self.servers.registry.find(name) != null) return Surface.allowsSkillRestrictions(self.servers, name, self.rules);
        return self.parent.allowsTool(name);
    }

    fn allowsInvocation(raw: *const anyopaque, name: []const u8, arguments: []const u8) bool {
        const self: *const Restriction = @ptrCast(@alignCast(raw));
        if (self.servers.registry.find(name) != null) return Surface.allowsSkillRestrictions(self.servers, name, self.rules);
        return self.parent.allowsInvocation(name, arguments);
    }
};

pub const Surface = struct {
    allocator: std.mem.Allocator,
    inner: core.agent_session.RunToolSurface,
    inner_count: usize,
    registry: *const DynRegistry,
    servers: *const Servers,
    definitions: []core.json.ToolDefinition,

    pub fn init(
        allocator: std.mem.Allocator,
        inner: core.agent_session.RunToolSurface,
        servers: *const Servers,
        defer_tools: bool,
    ) !Surface {
        var definitions: std.ArrayList(core.json.ToolDefinition) = .empty;
        errdefer definitions.deinit(allocator);
        try definitions.appendSlice(allocator, inner.definitions);
        try core.tools.appendDynamicDefinitions(&definitions, allocator, &servers.registry);
        for (definitions.items[inner.definitions.len..]) |definition| {
            if (inner.dispatcher.metadata(definition.name) != null) return error.ConfiguredToolNameConflict;
        }
        if (!defer_tools) {
            for (definitions.items[inner.definitions.len..]) |*definition| definition.deferred = false;
        }
        return .{
            .allocator = allocator,
            .inner = inner,
            .inner_count = inner.definitions.len,
            .registry = &servers.registry,
            .servers = servers,
            .definitions = try definitions.toOwnedSlice(allocator),
        };
    }

    pub fn deinit(self: *Surface) void {
        self.allocator.free(self.definitions);
        self.* = undefined;
    }

    pub fn surface(self: *const Surface) core.agent_session.RunToolSurface {
        return .{
            .definitions = self.definitions,
            .dispatcher = .{
                .ctx = self,
                .dispatchFn = dispatch,
                .metadataFn = metadata,
                .nameAtFn = nameAt,
            },
        };
    }

    fn configuredEntry(self: *const Surface, name: []const u8) ?*const core.tools_dynamic.DynToolEntry {
        for (self.definitions[self.inner_count..]) |definition| {
            if (std.mem.eql(u8, definition.name, name)) return self.registry.find(name);
        }
        return null;
    }

    pub fn permissionIdentity(self: *const Surface, name: []const u8) session_permission.Error!?session_permission.ToolIdentity {
        if (self.configuredEntry(name) == null) return null;
        return permissionIdentityFor(self.allocator, self.servers, name);
    }

    pub fn permissionIdentityFor(allocator: std.mem.Allocator, servers: *const Servers, name: []const u8) session_permission.Error!?session_permission.ToolIdentity {
        const entry = servers.registry.find(name) orelse return null;
        const server_name = entry.mcp_server orelse return error.InvalidIdentity;
        const fingerprint = servers.connectionFingerprint(server_name) orelse return error.InvalidIdentity;
        const binding: *const core.mcp_registry_bridge.McpToolBinding = @ptrCast(@alignCast(entry.ctx_ptr orelse return error.InvalidIdentity));
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var encoded: std.ArrayList(u8) = .empty;
        core.api_request.serializeInputSchema(entry.definition().input_schema, &encoded, arena) catch return error.OutOfMemory;
        const schema = std.json.parseFromSliceLeaky(std.json.Value, arena, encoded.items, .{}) catch return error.InvalidIdentity;
        const schema_fingerprint = core.mcp_canonical.schemaFingerprint(arena, schema, null, .{}) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidIdentity;
        var hash = std.crypto.hash.sha2.Sha256.init(.{});
        hash.update("metacodes-configured-mcp-server-v1\x00");
        hash.update(servers.workspace_root);
        hash.update(&.{0});
        hash.update(server_name);
        var server_binding: [32]u8 = undefined;
        hash.final(&server_binding);
        const identity = core.mcp_canonical.ToolIdentity{ .server_binding_identity = server_binding, .name = binding.mcp_tool_name, .schema_fingerprint = schema_fingerprint };
        return .{ .namespace = .mcp, .name = binding.mcp_tool_name, .binding = identity.permissionBinding(&fingerprint), .server = server_name };
    }

    pub fn permissionRuleName(self: *const Surface, arena: std.mem.Allocator, name: []const u8) !?[]u8 {
        if (self.configuredEntry(name) == null) return null;
        return permissionRuleNameFor(arena, self.servers, name);
    }

    pub fn permissionRuleNameFor(arena: std.mem.Allocator, servers: *const Servers, name: []const u8) !?[]u8 {
        const entry = servers.registry.find(name) orelse return null;
        const binding: *const core.mcp_registry_bridge.McpToolBinding = @ptrCast(@alignCast(entry.ctx_ptr orelse return error.InvalidIdentity));
        return try std.fmt.allocPrint(arena, "{s}__{s}", .{ entry.mcp_server.?, binding.mcp_tool_name });
    }

    pub fn allowsSkillRestrictions(servers: *const Servers, name: []const u8, restrictions: []const @import("mcp_session.zig").SkillRestriction) bool {
        const entry = servers.registry.find(name) orelse return false;
        const binding: *const core.mcp_registry_bridge.McpToolBinding = @ptrCast(@alignCast(entry.ctx_ptr orelse return false));
        return @import("mcp_session.zig").allowsCanonicalSkillRestrictions(entry.mcp_server orelse return false, binding.mcp_tool_name, restrictions);
    }

    fn dispatch(
        raw: *const anyopaque,
        tool_ctx: *const core.tool_context.ToolContext,
        name: []const u8,
        arguments_json: []const u8,
    ) anyerror!core.tools.ToolDispatchOutcome {
        const self: *const Surface = @ptrCast(@alignCast(raw));
        const entry = self.configuredEntry(name) orelse return self.inner.dispatcher.dispatch(tool_ctx, name, arguments_json);
        return .{ .ok = try entry.execute(tool_ctx, arguments_json) };
    }

    fn metadata(raw: *const anyopaque, name: []const u8) ?core.tools.ToolMeta {
        const self: *const Surface = @ptrCast(@alignCast(raw));
        const entry = self.configuredEntry(name) orelse return self.inner.dispatcher.metadata(name);
        return .{
            .kind = .external,
            .category = entry.category orelse .execute,
            .replay = .never,
            .prefetch_safe = false,
            .read_only_hint = entry.mcp_server != null and entry.read_only_hint,
        };
    }

    fn nameAt(raw: *const anyopaque, index: usize) ?[]const u8 {
        const self: *const Surface = @ptrCast(@alignCast(raw));
        if (index < self.inner_count) return self.inner.dispatcher.nameAt(index);
        if (index >= self.definitions.len) return null;
        return self.definitions[index].name;
    }
};
