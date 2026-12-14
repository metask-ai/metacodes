const std = @import("std");
const json = @import("metacodes-ai").json;
const msg = @import("metacodes-kernel").message;
const util_json = @import("metacodes-base").util.json;
const call_tool = @import("../tools/call_tool.zig");
const dynamic = @import("../tools/dynamic.zig");

pub const Window = struct {
    defs: []const json.ToolDefinition,
    owned: ?[]json.ToolDefinition = null,

    pub fn deinit(self: Window, allocator: std.mem.Allocator) void {
        if (self.owned) |owned| allocator.free(owned);
    }
};

pub fn open(allocator: std.mem.Allocator, tool_defs: []const json.ToolDefinition, compacted: []const msg.Message) !Window {
    if (compacted.len == 0) return .{ .defs = tool_defs };
    var discovered: std.StringHashMapUnmanaged(void) = .empty;
    defer discovered.deinit(allocator);
    try collectDiscovered(allocator, compacted, &discovered);
    if (discovered.count() == 0) return .{ .defs = tool_defs };

    var used: usize = 0;
    for (tool_defs) |definition| {
        if (!definition.deferred and definition.mcp_server != null) used +|= try dynamic.schemaTokens(allocator, definition);
    }
    var owned: ?[]json.ToolDefinition = null;
    errdefer if (owned) |copy| allocator.free(copy);
    for (tool_defs, 0..) |definition, index| {
        if (!definition.deferred or !discovered.contains(definition.name)) continue;
        const tokens = try dynamic.schemaTokens(allocator, definition);
        if (used +| tokens > dynamic.RESIDENT_MCP_SCHEMA_TOKEN_BUDGET) continue;
        used += tokens;
        const copy = owned orelse blk: {
            const duplicated = try allocator.dupe(json.ToolDefinition, tool_defs);
            owned = duplicated;
            break :blk duplicated;
        };
        copy[index].deferred = false;
    }
    return if (owned) |copy| .{ .defs = copy, .owned = copy } else .{ .defs = tool_defs };
}

fn collectDiscovered(allocator: std.mem.Allocator, messages: []const msg.Message, discovered: *std.StringHashMapUnmanaged(void)) !void {
    for (messages) |message| for (message.blocks) |block| switch (block) {
        .tool_use => |use| if (call_tool.resolve(use)) |resolution| switch (resolution) {
            .call => |call| try discovered.put(allocator, call.name, {}),
            .invalid => {},
        },
        .tool_result => |result| try collectSearchHits(allocator, result.content, discovered),
        else => {},
    };
}

const FUNCTIONS_OPEN = "<functions>\n";
const FUNCTION_OPEN = "<function>";
const FUNCTION_CLOSE = "</function>";

fn collectSearchHits(allocator: std.mem.Allocator, content: []const u8, discovered: *std.StringHashMapUnmanaged(void)) !void {
    if (!std.mem.startsWith(u8, content, FUNCTIONS_OPEN)) return;
    var lines = std.mem.splitScalar(u8, content[FUNCTIONS_OPEN.len..], '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, FUNCTION_OPEN) or !std.mem.endsWith(u8, line, FUNCTION_CLOSE)) break;
        const schema = line[FUNCTION_OPEN.len .. line.len - FUNCTION_CLOSE.len];
        const name = util_json.topLevelStringField(schema, "name") orelse continue;
        try discovered.put(allocator, name, {});
    }
}

const testing = std.testing;

fn mcp(name: []const u8, deferred: bool) json.ToolDefinition {
    return .{ .name = name, .description = "d", .input_schema = .{ .type = "object" }, .deferred = deferred, .mcp_server = "s" };
}

test "a window without a compacted prefix keeps the tool list as it is" {
    const defs = [_]json.ToolDefinition{mcp("mcp__s__a", true)};
    const window = try open(testing.allocator, &defs, &.{});
    defer window.deinit(testing.allocator);
    try testing.expectEqual(@as(?[]json.ToolDefinition, null), window.owned);
    try testing.expect(window.defs[0].deferred);
}

test "tools ToolSearch returned or CallTool called before the boundary are resident in the next window, the others stay deferred" {
    const defs = [_]json.ToolDefinition{ mcp("mcp__s__searched", true), mcp("mcp__s__called", true), mcp("mcp__s__untouched", true), mcp("mcp__s__resident", false) };
    var search_blocks = [_]msg.Block{.{ .tool_result = .{
        .tool_use_id = "t1",
        .content = "<functions>\n<function>{\"name\":\"mcp__s__searched\",\"description\":\"d\",\"input_schema\":{\"type\":\"object\"}}</function>\n</functions>\nCall a tool above through CallTool.",
    } }};
    var call_blocks = [_]msg.Block{.{ .tool_use = .{ .id = "t2", .name = "CallTool", .input = "{\"name\":\"mcp__s__called\",\"arguments\":{}}" } }};
    const compacted = [_]msg.Message{
        .{ .role = .user, .blocks = &search_blocks },
        .{ .role = .assistant, .blocks = &call_blocks },
    };
    const window = try open(testing.allocator, &defs, &compacted);
    defer window.deinit(testing.allocator);
    try testing.expect(!window.defs[0].deferred);
    try testing.expect(!window.defs[1].deferred);
    try testing.expect(window.defs[2].deferred);
    try testing.expect(!window.defs[3].deferred);
    try testing.expect(defs[0].deferred);
}

test "discovered tools that would push resident schemas past the budget stay deferred" {
    const description = try testing.allocator.alloc(u8, dynamic.RESIDENT_MCP_SCHEMA_TOKEN_BUDGET * 4);
    defer testing.allocator.free(description);
    @memset(description, 'x');
    var big = mcp("mcp__s__big", true);
    big.description = description;
    const defs = [_]json.ToolDefinition{ big, mcp("mcp__s__small", true) };
    var call_blocks = [_]msg.Block{
        .{ .tool_use = .{ .id = "t1", .name = "CallTool", .input = "{\"name\":\"mcp__s__big\",\"arguments\":{}}" } },
        .{ .tool_use = .{ .id = "t2", .name = "CallTool", .input = "{\"name\":\"mcp__s__small\",\"arguments\":{}}" } },
    };
    const compacted = [_]msg.Message{.{ .role = .assistant, .blocks = &call_blocks }};
    const window = try open(testing.allocator, &defs, &compacted);
    defer window.deinit(testing.allocator);
    try testing.expect(window.defs[0].deferred);
    try testing.expect(!window.defs[1].deferred);
}
