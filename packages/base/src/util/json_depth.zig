const std = @import("std");

pub const max_depth: usize = 100;
pub const writer_max_depth: usize = 256;

pub const Error = error{JsonNestingTooDeep};
pub const ParseError = Error || std.json.ParseError(std.json.Scanner);

pub fn exceeds(bytes: []const u8, limit: usize) bool {
    var depth: usize = 0;
    var in_string = false;
    var escaped = false;
    for (bytes) |c| {
        if (in_string) {
            if (escaped) {
                escaped = false;
            } else if (c == '\\') {
                escaped = true;
            } else if (c == '"') {
                in_string = false;
            }
            continue;
        }
        switch (c) {
            '"' => in_string = true,
            '[', '{' => {
                depth += 1;
                if (depth > limit) return true;
            },
            ']', '}' => depth -|= 1,
            else => {},
        }
    }
    return false;
}

pub fn check(bytes: []const u8) Error!void {
    if (exceeds(bytes, max_depth)) return error.JsonNestingTooDeep;
}

pub fn parseFromSlice(
    comptime T: type,
    allocator: std.mem.Allocator,
    bytes: []const u8,
    options: std.json.ParseOptions,
) ParseError!std.json.Parsed(T) {
    try check(bytes);
    return std.json.parseFromSlice(T, allocator, bytes, options);
}

pub fn parseFromSliceLeaky(
    comptime T: type,
    allocator: std.mem.Allocator,
    bytes: []const u8,
    options: std.json.ParseOptions,
) ParseError!T {
    try check(bytes);
    return std.json.parseFromSliceLeaky(T, allocator, bytes, options);
}

pub fn valueExceeds(value: std.json.Value, limit: usize) bool {
    switch (value) {
        .array => |array| return itemsExceed(array.items, limit),
        .object => |object| return itemsExceed(object.values(), limit),
        else => return false,
    }
}

fn itemsExceed(items: []const std.json.Value, limit: usize) bool {
    if (limit == 0) return true;
    for (items) |item| if (valueExceeds(item, limit - 1)) return true;
    return false;
}

pub fn checkValue(value: std.json.Value) Error!void {
    if (valueExceeds(value, max_depth)) return error.JsonNestingTooDeep;
}

pub fn anyExceeds(v: anytype, limit: usize) bool {
    const T = @TypeOf(v);
    if (T == std.json.Value) return valueExceeds(v, limit);
    if (T == std.json.ObjectMap) return itemsExceed(v.values(), limit);
    if (T == std.json.Array) return itemsExceed(v.items, limit);
    switch (@typeInfo(T)) {
        .optional => return if (v) |inner| anyExceeds(inner, limit) else false,
        .pointer => |pointer| switch (pointer.size) {
            .one => return anyExceeds(v.*, limit),
            .slice => {
                if (pointer.child == u8) return false;
                if (!containsValue(pointer.child)) return false;
                if (limit == 0) return v.len != 0;
                for (v) |item| if (anyExceeds(item, limit - 1)) return true;
                return false;
            },
            else => return false,
        },
        .array => |array| {
            if (array.child == u8 or !containsValue(array.child)) return false;
            if (limit == 0) return v.len != 0;
            for (v) |item| if (anyExceeds(item, limit - 1)) return true;
            return false;
        },
        .@"struct" => |info| {
            if (!containsValue(T)) return false;
            if (limit == 0) return true;
            inline for (info.fields) |field| {
                if (anyExceeds(@field(v, field.name), limit - 1)) return true;
            }
            return false;
        },
        .@"union" => |info| {
            if (info.tag_type == null or !containsValue(T)) return false;
            if (limit == 0) return true;
            switch (v) {
                inline else => |payload| return anyExceeds(payload, limit - 1),
            }
        },
        else => return false,
    }
}

fn containsValue(comptime T: type) bool {
    comptime var seen: []const type = &.{};
    return comptime containsValueSeen(T, &seen);
}

fn containsValueSeen(comptime T: type, comptime seen: *[]const type) bool {
    if (T == std.json.Value or T == std.json.ObjectMap or T == std.json.Array) return true;
    for (seen.*) |s| if (s == T) return false;
    seen.* = seen.* ++ [_]type{T};
    return switch (@typeInfo(T)) {
        .optional => |info| containsValueSeen(info.child, seen),
        .pointer => |info| info.size != .many and info.size != .c and containsValueSeen(info.child, seen),
        .array => |info| containsValueSeen(info.child, seen),
        .@"struct" => |info| blk: {
            for (info.fields) |field| if (containsValueSeen(field.type, seen)) break :blk true;
            break :blk false;
        },
        .@"union" => |info| blk: {
            for (info.fields) |field| if (containsValueSeen(field.type, seen)) break :blk true;
            break :blk false;
        },
        else => false,
    };
}

pub fn write(
    v: anytype,
    options: std.json.Stringify.Options,
    writer: *std.Io.Writer,
) (Error || std.Io.Writer.Error)!void {
    if (anyExceeds(v, writer_max_depth)) return error.JsonNestingTooDeep;
    try std.json.Stringify.value(v, options, writer);
}

pub fn writeAlloc(
    allocator: std.mem.Allocator,
    v: anytype,
    options: std.json.Stringify.Options,
) (Error || std.mem.Allocator.Error)![]u8 {
    if (anyExceeds(v, writer_max_depth)) return error.JsonNestingTooDeep;
    return std.json.Stringify.valueAlloc(allocator, v, options);
}

pub fn nested(allocator: std.mem.Allocator, prefix: []const u8, depth: usize, suffix: []const u8) std.mem.Allocator.Error![]u8 {
    const out = try allocator.alloc(u8, prefix.len + 2 * depth + suffix.len);
    @memcpy(out[0..prefix.len], prefix);
    @memset(out[prefix.len..][0..depth], '[');
    @memset(out[prefix.len + depth ..][0..depth], ']');
    @memcpy(out[prefix.len + 2 * depth ..], suffix);
    return out;
}

const testing = std.testing;

test "exceeds counts the levels deep of arrays and objects and ignores brackets inside strings" {
    try testing.expect(!exceeds("{}", 1));
    try testing.expect(exceeds("{\"a\":[]}", 1));
    try testing.expect(!exceeds("{\"a\":\"[[[[\"}", 1));
    try testing.expect(!exceeds("{\"a\":\"\\\"[[[[\"}", 1));
    try testing.expect(!exceeds("[1,[2],{\"b\":3}]", 2));
    try testing.expect(exceeds("[[[]]]", 2));
    try testing.expect(!exceeds("]]]][[", 2));
}

test "the limit admits 100 levels deep and rejects one more" {
    const a = testing.allocator;
    const at = try nested(a, "{\"x\":", max_depth - 1, "}");
    defer a.free(at);
    try check(at);
    var parsed = try parseFromSlice(std.json.Value, a, at, .{});
    parsed.deinit();
    const over = try nested(a, "{\"x\":", max_depth, "}");
    defer a.free(over);
    try testing.expectError(error.JsonNestingTooDeep, check(over));
    try testing.expectError(error.JsonNestingTooDeep, parseFromSlice(std.json.Value, a, over, .{}));
    try testing.expectError(error.JsonNestingTooDeep, parseFromSliceLeaky(struct { x: std.json.Value }, a, over, .{}));
}

test "write refuses a value 300 levels deep, past std's writer, instead of panicking" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const deep = try std.json.parseFromSliceLeaky(std.json.Value, arena, try nested(arena, "", 300, ""), .{});
    try testing.expect(valueExceeds(deep, max_depth));
    try testing.expectError(error.JsonNestingTooDeep, checkValue(deep));
    try testing.expectError(error.JsonNestingTooDeep, writeAlloc(arena, deep, .{}));
    var discarding: std.Io.Writer.Discarding = .init(&.{});
    try testing.expectError(error.JsonNestingTooDeep, write(deep, .{}, &discarding.writer));

    const fits = try std.json.parseFromSliceLeaky(std.json.Value, arena, try nested(arena, "", writer_max_depth, ""), .{});
    try testing.expectEqual(2 * writer_max_depth, (try writeAlloc(arena, fits, .{})).len);
}

test "write counts the levels deep a struct, a slice and an optional add around a Value" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const inner = try std.json.parseFromSliceLeaky(std.json.Value, arena, try nested(arena, "", writer_max_depth - 1, ""), .{});
    const Doc = struct { goal: ?std.json.Value, list: []const std.json.Value = &.{} };
    try testing.expect(!anyExceeds(Doc{ .goal = inner }, writer_max_depth));
    _ = try writeAlloc(arena, Doc{ .goal = inner }, .{});
    const list = [_]std.json.Value{inner};
    try testing.expect(anyExceeds(Doc{ .goal = null, .list = &list }, writer_max_depth));
    try testing.expectError(error.JsonNestingTooDeep, writeAlloc(arena, Doc{ .goal = null, .list = &list }, .{}));
    try testing.expect(!anyExceeds(struct { name: []const u8 }{ .name = "x" }, 0));
}

test "write counts the level a tagged union adds around a Value" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const inner = try std.json.parseFromSliceLeaky(std.json.Value, arena, try nested(arena, "", writer_max_depth, ""), .{});
    const Wrapper = union(enum) { none, value: std.json.Value };
    try testing.expect(anyExceeds(Wrapper{ .value = inner }, writer_max_depth));
    try testing.expectError(error.JsonNestingTooDeep, writeAlloc(arena, Wrapper{ .value = inner }, .{}));
    try testing.expect(anyExceeds(Wrapper{ .none = {} }, 0));
    const fits = try std.json.parseFromSliceLeaky(std.json.Value, arena, try nested(arena, "", writer_max_depth - 1, ""), .{});
    try testing.expect(!anyExceeds(Wrapper{ .value = fits }, writer_max_depth));
}
