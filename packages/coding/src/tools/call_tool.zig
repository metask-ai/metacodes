const std = @import("std");
const util_json = @import("metacodes-base").util.json;
const msg = @import("metacodes-kernel").message;
const common = @import("metacodes-guard").tools.common;
const ToolContext = @import("context.zig").ToolContext;

pub const NAME = "CallTool";

pub const Resolution = union(enum) {
    call: msg.ToolUse,
    invalid: []const u8,
};

pub fn resolve(requested: msg.ToolUse) ?Resolution {
    if (!std.mem.eql(u8, requested.name, NAME)) return null;
    const name = util_json.topLevelStringField(requested.input, "name") orelse
        return .{ .invalid = "CallTool needs `name`: the exact name of the tool to call" };
    if (name.len == 0 or std.mem.indexOfScalar(u8, name, '\\') != null or std.mem.eql(u8, name, NAME))
        return .{ .invalid = "CallTool `name` must be the exact name of another tool" };
    const arguments = util_json.topLevelObjectField(requested.input, "arguments") orelse
        return .{ .invalid = "CallTool needs `arguments`: a JSON object with the called tool's own arguments" };
    return .{ .call = .{ .id = requested.id, .name = name, .input = arguments } };
}

pub fn execute(ctx: *const ToolContext, _: []const u8) anyerror![]u8 {
    common.setErrorDetail(ctx.error_detail, ctx.allocator, "CallTool runs only as a tool call of the model", .{});
    return error.InvalidCallTool;
}

const testing = std.testing;

test "resolve unwraps CallTool into the named tool with its own arguments" {
    const call = resolve(.{ .id = "t1", .name = NAME, .input = "{\"name\":\"mcp__s__echo\",\"arguments\":{\"text\":\"hi\"}}" }).?.call;
    try testing.expectEqualStrings("t1", call.id);
    try testing.expectEqualStrings("mcp__s__echo", call.name);
    try testing.expectEqualStrings("{\"text\":\"hi\"}", call.input);
}

test "resolve leaves other tools alone and refuses a malformed CallTool" {
    try testing.expect(resolve(.{ .id = "t1", .name = "Read", .input = "{}" }) == null);
    const malformed = [_][]const u8{
        "{\"arguments\":{}}",
        "{\"name\":\"CallTool\",\"arguments\":{}}",
        "{\"name\":\"\",\"arguments\":{}}",
        "{\"name\":\"x\\u0041\",\"arguments\":{}}",
        "{\"name\":\"x\"}",
        "{\"name\":\"x\",\"arguments\":\"{}\"}",
    };
    for (malformed) |input| {
        try testing.expect(resolve(.{ .id = "t1", .name = NAME, .input = input }).? == .invalid);
    }
}
