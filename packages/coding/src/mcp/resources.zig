const std = @import("std");
const McpClient = @import("client.zig").McpClient;
const McpSessionEntry = @import("../core/mcp_session.zig").McpSessionEntry;
const AbortSignal = @import("metacodes-base").util.abort.AbortSignal;
const result_budget = @import("metacodes-kernel").result_budget;
const ToolResultBody = @import("../core/tool_result.zig").ToolResultBody;

pub const Client = struct {
    mcp: *McpClient,

    pub fn list(self: Client, allocator: std.mem.Allocator, abort: ?*const AbortSignal) ![]u8 {
        const bytes = try self.mcp.listResourcesAbortable(abort);
        defer self.mcp.allocator.free(bytes);
        return allocator.dupe(u8, bytes);
    }

    pub fn read(self: Client, allocator: std.mem.Allocator, uri: []const u8, abort: ?*const AbortSignal) ![]u8 {
        const bytes = try self.mcp.readResourceAbortable(uri, abort);
        defer self.mcp.allocator.free(bytes);
        return allocator.dupe(u8, bytes);
    }

    pub fn listBody(self: Client, allocator: std.mem.Allocator, root: []const u8, budget: result_budget.Budget, abort: ?*const AbortSignal) !ToolResultBody {
        return self.mcp.listResourcesBody(allocator, root, budget, abort);
    }

    pub fn readBody(self: Client, allocator: std.mem.Allocator, uri: []const u8, root: []const u8, budget: result_budget.Budget, abort: ?*const AbortSignal) !ToolResultBody {
        return self.mcp.readResourceBody(allocator, uri, root, budget, abort);
    }
};

pub const Server = struct {
    name: []const u8,
    client: Client,
};

pub const Sources = union(enum) {
    sessions: []const McpSessionEntry,
    resources: []const Server,

    pub fn len(self: Sources) usize {
        return switch (self) {
            .sessions => |items| items.len,
            .resources => |items| items.len,
        };
    }

    pub fn iterator(self: Sources) Iterator {
        return .{ .sources = self };
    }

    pub const Iterator = struct {
        sources: Sources,
        index: usize = 0,

        pub fn next(self: *Iterator) ?Server {
            if (self.index == self.sources.len()) return null;
            const index = self.index;
            self.index += 1;
            return switch (self.sources) {
                .sessions => |items| .{ .name = items[index].name, .client = .{ .mcp = items[index].client } },
                .resources => |items| items[index],
            };
        }
    };
};

test "MCP resources share product and catalog bytes and use the result allocator" {
    const runtime = @import("runtime.zig");
    const fixture = @import("test_support.zig");
    const allocator = std.testing.allocator;
    var peer = fixture.Server{};
    const catalog_client = switch (runtime.connectServer(std.heap.c_allocator, .{
        .connector = peer.connector(),
        .transport = .stdio,
        .server_binding_identity = @splat(1),
        .client = .{ .name = "resources", .version = "1" },
    })) {
        .client => |client| client,
        .failed => return error.ConnectFailed,
    };
    defer catalog_client.deinit();
    var product_peer = fixture.Server{};
    var opener = runtime.HostOpener{
        .gpa = allocator,
        .connector = product_peer.connector(),
        .transport = .stdio,
        .timeout_ms = 1000,
    };
    var product_client = switch (@import("client.zig").establish(allocator, .{
        .opener = opener.interface(),
        .transport_kind = .stdio,
        .policy = .auto,
        .profile = @import("client.zig").Profile.product,
        .client = .{ .name = "resources", .version = "1" },
    })) {
        .connected => |client| client,
        .failed => return error.ConnectFailed,
    };
    defer product_client.close();
    const product = Client{ .mcp = &product_client };
    const catalog_client_resources = Client{ .mcp = &catalog_client.mcp };
    const legacy_list = try product.list(allocator, null);
    defer allocator.free(legacy_list);
    const catalog_list = try catalog_client_resources.list(allocator, null);
    defer allocator.free(catalog_list);
    try std.testing.expectEqualStrings(legacy_list, catalog_list);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var body = try catalog_client_resources.readBody(allocator, "memory://note", root, .{}, null);
    defer body.deinit(allocator);
    const legacy_read = try product.read(allocator, "memory://note", null);
    defer allocator.free(legacy_read);
    var rendered = try body.render(allocator);
    defer rendered.deinit(allocator);
    try std.testing.expectEqualStrings(legacy_read, rendered.bytes);
}
