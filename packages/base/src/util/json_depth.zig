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
    if (comptime hasCustomJsonStringify(T)) return customExceeds(v, limit);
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

fn hasCustomJsonStringify(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct", .@"union", .@"enum" => std.meta.hasFn(T, "jsonStringify"),
        else => false,
    };
}

const DepthProbe = struct {
    limit: usize,
    depth: usize = 0,
    raw_depth: usize = 0,
    raw_in_string: bool = false,
    raw_escaped: bool = false,
    in_raw_value: bool = false,
    exceeded: bool = false,
    options: std.json.Stringify.Options = .{},
    raw_writer: std.Io.Writer = undefined,
    writer: *std.Io.Writer = undefined,

    fn init(self: *DepthProbe, limit: usize) void {
        self.* = .{
            .limit = limit,
            .raw_writer = .{
                .vtable = &.{ .drain = drain },
                .buffer = &.{},
            },
        };
        self.writer = &self.raw_writer;
    }

    fn fail(self: *DepthProbe) std.Io.Writer.Error {
        self.exceeded = true;
        return error.WriteFailed;
    }

    fn scanRaw(self: *DepthProbe, bytes: []const u8) std.Io.Writer.Error!void {
        if (!self.in_raw_value) return;
        for (bytes) |c| {
            if (self.raw_in_string) {
                if (self.raw_escaped) {
                    self.raw_escaped = false;
                } else if (c == '\\') {
                    self.raw_escaped = true;
                } else if (c == '"') {
                    self.raw_in_string = false;
                }
                continue;
            }
            switch (c) {
                '"' => self.raw_in_string = true,
                '[', '{' => {
                    self.raw_depth += 1;
                    if (self.depth + self.raw_depth > self.limit) return self.fail();
                },
                ']', '}' => self.raw_depth -|= 1,
                else => {},
            }
        }
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *DepthProbe = @alignCast(@fieldParentPtr("raw_writer", w));
        if (w.end > 0) {
            try self.scanRaw(w.buffer[0..w.end]);
            w.end = 0;
        }
        const slice = data[0 .. data.len - 1];
        const pattern = data[slice.len];
        var written: usize = 0;
        for (slice) |bytes| {
            try self.scanRaw(bytes);
            written += bytes.len;
        }
        if (pattern.len > 0) {
            var i: usize = 0;
            while (i < splat) : (i += 1) {
                try self.scanRaw(pattern);
            }
            written += pattern.len * splat;
        }
        return written;
    }

    pub fn beginObject(self: *DepthProbe) std.Io.Writer.Error!void {
        if (self.depth >= self.limit) return self.fail();
        self.depth += 1;
    }

    pub fn endObject(self: *DepthProbe) std.Io.Writer.Error!void {
        self.depth -|= 1;
    }

    pub fn beginArray(self: *DepthProbe) std.Io.Writer.Error!void {
        if (self.depth >= self.limit) return self.fail();
        self.depth += 1;
    }

    pub fn endArray(self: *DepthProbe) std.Io.Writer.Error!void {
        self.depth -|= 1;
    }

    pub fn objectField(self: *DepthProbe, _: []const u8) std.Io.Writer.Error!void {
        if (self.exceeded) return error.WriteFailed;
    }

    pub fn objectFieldRaw(self: *DepthProbe, _: []const u8) std.Io.Writer.Error!void {
        if (self.exceeded) return error.WriteFailed;
    }

    pub fn beginObjectFieldRaw(self: *DepthProbe) std.Io.Writer.Error!void {
        if (self.exceeded) return error.WriteFailed;
    }

    pub fn endObjectFieldRaw(self: *DepthProbe) void {
        _ = self;
    }

    pub fn beginWriteRaw(self: *DepthProbe) std.Io.Writer.Error!void {
        if (self.exceeded) return error.WriteFailed;
        self.in_raw_value = true;
        self.raw_depth = 0;
        self.raw_in_string = false;
        self.raw_escaped = false;
    }

    pub fn endWriteRaw(self: *DepthProbe) void {
        self.in_raw_value = false;
        self.raw_depth = 0;
        self.raw_in_string = false;
        self.raw_escaped = false;
    }

    pub fn print(self: *DepthProbe, comptime fmt: []const u8, args: anytype) std.Io.Writer.Error!void {
        try self.beginWriteRaw();
        defer self.endWriteRaw();
        try self.writer.print(fmt, args);
    }

    pub fn write(self: *DepthProbe, value: anytype) std.Io.Writer.Error!void {
        if (self.exceeded) return error.WriteFailed;
        if (anyExceeds(value, self.limit - self.depth)) return self.fail();
    }
};

fn customExceeds(v: anytype, limit: usize) bool {
    var probe: DepthProbe = undefined;
    probe.init(limit);
    v.jsonStringify(&probe) catch return true;
    return probe.exceeded;
}

fn containsValue(comptime T: type) bool {
    comptime var seen: []const type = &.{};
    return comptime containsValueSeen(T, &seen);
}

fn containsValueSeen(comptime T: type, comptime seen: *[]const type) bool {
    if (T == std.json.Value or T == std.json.ObjectMap or T == std.json.Array) return true;
    if (hasCustomJsonStringify(T)) return true;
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

test "write counts the levels a custom jsonStringify adds and rejects over-deep custom output" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const TwoLevelBox = struct {
        inner: std.json.Value,

        pub fn jsonStringify(self: @This(), jw: anytype) !void {
            try jw.beginObject();
            try jw.objectField("outer");
            try jw.beginObject();
            try jw.objectField("inner");
            try jw.write(self.inner);
            try jw.endObject();
            try jw.endObject();
        }
    };

    const at_limit = try std.json.parseFromSliceLeaky(std.json.Value, arena, try nested(arena, "", writer_max_depth - 2, ""), .{});
    try testing.expect(!anyExceeds(TwoLevelBox{ .inner = at_limit }, writer_max_depth));
    _ = try writeAlloc(arena, TwoLevelBox{ .inner = at_limit }, .{});

    const over_by_one = try std.json.parseFromSliceLeaky(std.json.Value, arena, try nested(arena, "", writer_max_depth - 1, ""), .{});
    try testing.expect(anyExceeds(TwoLevelBox{ .inner = over_by_one }, writer_max_depth));
    try testing.expectError(error.JsonNestingTooDeep, writeAlloc(arena, TwoLevelBox{ .inner = over_by_one }, .{}));

    const DynamicDeep = struct {
        levels: usize,

        pub fn jsonStringify(self: @This(), jw: anytype) !void {
            var i: usize = 0;
            while (i < self.levels) : (i += 1) try jw.beginArray();
            var j: usize = 0;
            while (j < self.levels) : (j += 1) try jw.endArray();
        }
    };
    const Outer = struct { item: DynamicDeep };
    try testing.expect(anyExceeds(Outer{ .item = .{ .levels = 300 } }, writer_max_depth));
    try testing.expectError(error.JsonNestingTooDeep, writeAlloc(arena, Outer{ .item = .{ .levels = 300 } }, .{}));
    try testing.expect(!anyExceeds(Outer{ .item = .{ .levels = 2 } }, writer_max_depth));

    const RawDeep = struct {
        raw: []const u8,

        pub fn jsonStringify(self: @This(), jw: anytype) !void {
            try jw.beginWriteRaw();
            try jw.writer.writeAll(self.raw);
            jw.endWriteRaw();
        }
    };
    const deep_raw = try nested(arena, "", 300, "");
    try testing.expect(anyExceeds(RawDeep{ .raw = deep_raw }, writer_max_depth));
    try testing.expectError(error.JsonNestingTooDeep, writeAlloc(arena, RawDeep{ .raw = deep_raw }, .{}));
}
