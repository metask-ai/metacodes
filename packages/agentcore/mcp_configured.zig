const std = @import("std");
const core = @import("core_imports.zig");

const Servers = core.mcp_configured.Servers;
const DynRegistry = core.tools_dynamic.DynRegistry;

pub const Surface = struct {
    allocator: std.mem.Allocator,
    inner: core.agent_session.RunToolSurface,
    inner_count: usize,
    registry: *const DynRegistry,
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
        if (!defer_tools) {
            for (definitions.items[inner.definitions.len..]) |*definition| definition.deferred = false;
        }
        return .{
            .allocator = allocator,
            .inner = inner,
            .inner_count = inner.definitions.len,
            .registry = &servers.registry,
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
        };
    }

    fn nameAt(raw: *const anyopaque, index: usize) ?[]const u8 {
        const self: *const Surface = @ptrCast(@alignCast(raw));
        if (index < self.inner_count) return self.inner.dispatcher.nameAt(index);
        if (index >= self.definitions.len) return null;
        return self.definitions[index].name;
    }
};
