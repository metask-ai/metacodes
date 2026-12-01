const std = @import("std");

pub const Reuse = enum { whole_prompt, tools_and_system };

pub const Continuation = struct {
    from: usize,
    to: usize,
    reuse: Reuse = .whole_prompt,
};

pub const Break = union(enum) {
    field: []const u8,
    message: usize,
    fewer_messages: struct { earlier: usize, later: usize },
};

const head_fields = [_][]const u8{ "model", "tools", "system" };

pub fn firstBreak(a: std.mem.Allocator, earlier_body: []const u8, later_body: []const u8, reuse: Reuse) !?Break {
    const earlier = try parseObject(a, earlier_body);
    const later = try parseObject(a, later_body);
    for (head_fields) |name| {
        if (!try sameField(a, earlier, later, name)) return .{ .field = name };
    }
    if (reuse == .tools_and_system) return null;

    for ([_]std.json.ObjectMap{ earlier, later }) |object| {
        for (object.keys()) |name| {
            if (std.mem.eql(u8, name, "messages")) continue;
            if (!try sameField(a, earlier, later, name)) return .{ .field = name };
        }
    }
    const earlier_messages = try messages(earlier);
    const later_messages = try messages(later);
    if (later_messages.len < earlier_messages.len) return .{ .fewer_messages = .{ .earlier = earlier_messages.len, .later = later_messages.len } };
    for (earlier_messages, later_messages[0..earlier_messages.len], 0..) |lhs, rhs, index| {
        if (!try sameValue(a, lhs, rhs)) return .{ .message = index };
    }
    return null;
}

pub fn describe(a: std.mem.Allocator, found: Break) ![]const u8 {
    return switch (found) {
        .field => |name| std.fmt.allocPrint(a, "\"{s}\" differs", .{name}),
        .message => |index| std.fmt.allocPrint(a, "messages[{d}] differs", .{index}),
        .fewer_messages => |counts| std.fmt.allocPrint(a, "{d} messages follow {d}", .{ counts.later, counts.earlier }),
    };
}

fn parseObject(a: std.mem.Allocator, body: []const u8) !std.json.ObjectMap {
    const value = try std.json.parseFromSliceLeaky(std.json.Value, a, body, .{});
    if (value != .object) return error.RequestBodyNotObject;
    return value.object;
}

fn messages(object: std.json.ObjectMap) ![]const std.json.Value {
    const value = object.get("messages") orelse return &.{};
    if (value != .array) return error.MessagesNotArray;
    return value.array.items;
}

fn sameField(a: std.mem.Allocator, lhs: std.json.ObjectMap, rhs: std.json.ObjectMap, name: []const u8) !bool {
    const left = lhs.get(name) orelse return rhs.get(name) == null;
    const right = rhs.get(name) orelse return false;
    return sameValue(a, left, right);
}

fn sameValue(a: std.mem.Allocator, lhs: std.json.Value, rhs: std.json.Value) !bool {
    return std.mem.eql(u8, try std.json.Stringify.valueAlloc(a, lhs, .{}), try std.json.Stringify.valueAlloc(a, rhs, .{}));
}
