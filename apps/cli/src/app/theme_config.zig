const std = @import("std");
const pfs = @import("platform").fs;
const util_json = @import("metacodes-base").util.json;
const theme_variant = @import("theme_variant.zig");

pub const Variant = theme_variant.Variant;
pub const parseVariant = theme_variant.parseVariant;
pub const variantName = theme_variant.variantName;

pub fn loadObject(alloc: std.mem.Allocator, state_root: []const u8) ?std.json.Parsed(std.json.Value) {
    var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const path_z = std.fmt.bufPrint(&path_buf, "{s}/config.json\x00", .{state_root}) catch return null;
    const path = path_z[0 .. path_z.len - 1];

    const content = readFile(alloc, path) catch return null;
    defer alloc.free(content);

    var parsed = std.json.parseFromSlice(std.json.Value, alloc, content, .{}) catch return null;
    if (parsed.value != .object) {
        parsed.deinit();
        return null;
    }
    return parsed;
}

pub fn loadTheme(alloc: std.mem.Allocator, state_root: []const u8) ?Variant {
    var parsed = loadObject(alloc, state_root) orelse return null;
    defer parsed.deinit();
    const t = parsed.value.object.get("theme") orelse return null;
    if (t != .string) return null;
    return parseVariant(t.string);
}

pub fn store(variant: Variant, state_root: []const u8) !bool {
    if (state_root.len == 0) return false;
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    try saveTheme(arena.allocator(), state_root, variant);
    return true;
}

pub fn saveTheme(alloc: std.mem.Allocator, state_root: []const u8, variant: Variant) !void {
    var dir_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const dir_z = try std.fmt.bufPrint(&dir_buf, "{s}\x00", .{state_root});
    _ = pfs.mkdir(@ptrCast(dir_z.ptr), 0o755);

    var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const path_z = try std.fmt.bufPrint(&path_buf, "{s}/config.json\x00", .{state_root});
    const path = path_z[0 .. path_z.len - 1];

    const old = readFile(alloc, path) catch null;
    defer if (old) |o| alloc.free(o);

    var new_json: []u8 = undefined;
    if (old) |content| {
        if (std.json.parseFromSlice(std.json.Value, alloc, content, .{})) |*parsed_v| {
            var parsed = parsed_v.*;
            defer parsed.deinit();
            if (parsed.value == .object) {
                new_json = try writeWithTheme(alloc, parsed.value, variantName(variant));
            } else {
                new_json = try defaultJson(alloc, variantName(variant));
            }
        } else |_| {
            new_json = try defaultJson(alloc, variantName(variant));
        }
    } else {
        new_json = try defaultJson(alloc, variantName(variant));
    }
    defer alloc.free(new_json);

    try writeFile(path, new_json);
}

fn readFile(alloc: std.mem.Allocator, path: []const u8) ![]u8 {
    var pbuf: [std.fs.max_path_bytes + 1]u8 = undefined;
    if (path.len + 1 > pbuf.len) return error.PathTooLong;
    @memcpy(pbuf[0..path.len], path);
    pbuf[path.len] = 0;
    const fd = pfs.open(@ptrCast(&pbuf), .{ .ACCMODE = .RDONLY }, @as(std.c.mode_t, 0));
    if (fd < 0) return error.FileNotFound;
    defer _ = pfs.close(fd);

    var all: std.ArrayList(u8) = .empty;
    errdefer all.deinit(alloc);
    var buf: [4096]u8 = undefined;
    while (true) {
        const n = pfs.read(fd, buf[0..buf.len]);
        if (n < 0) return error.ReadFailed;
        if (n == 0) break;
        try all.appendSlice(alloc, buf[0..@intCast(n)]);
    }
    return try all.toOwnedSlice(alloc);
}

fn writeFile(path: []const u8, bytes: []const u8) !void {
    var pbuf: [std.fs.max_path_bytes + 1]u8 = undefined;
    if (path.len + 1 > pbuf.len) return error.PathTooLong;
    @memcpy(pbuf[0..path.len], path);
    pbuf[path.len] = 0;
    const fd = pfs.open(@ptrCast(&pbuf), .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o644));
    if (fd < 0) return error.WriteFailed;
    defer _ = pfs.close(fd);

    var written: usize = 0;
    while (written < bytes.len) {
        const n = pfs.write(fd, bytes[written..][0 .. bytes.len - written]);
        if (n < 0) return error.WriteFailed;
        if (n == 0) break;
        written += @intCast(n);
    }
}

fn writeWithTheme(alloc: std.mem.Allocator, value: std.json.Value, new_theme: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.append(alloc, '{');
    var it = value.object.iterator();
    var first = true;
    var saw_theme = false;
    while (it.next()) |entry| {
        if (!first) try out.append(alloc, ',');
        first = false;
        try out.append(alloc, '"');
        try writeEscaped(&out, alloc, entry.key_ptr.*);
        try out.appendSlice(alloc, "\":");
        if (std.mem.eql(u8, entry.key_ptr.*, "theme")) {
            saw_theme = true;
            try out.append(alloc, '"');
            try writeEscaped(&out, alloc, new_theme);
            try out.append(alloc, '"');
        } else {
            try writeValue(&out, alloc, entry.value_ptr.*);
        }
    }
    if (!saw_theme) {
        if (!first) try out.append(alloc, ',');
        try out.appendSlice(alloc, "\"theme\":\"");
        try writeEscaped(&out, alloc, new_theme);
        try out.append(alloc, '"');
    }
    try out.append(alloc, '}');
    try out.append(alloc, '\n');
    return try out.toOwnedSlice(alloc);
}

fn defaultJson(alloc: std.mem.Allocator, theme_name: []const u8) ![]u8 {
    return std.fmt.allocPrint(alloc, "{{\"theme\":\"{s}\"}}\n", .{theme_name});
}

fn writeEscaped(out: *std.ArrayList(u8), alloc: std.mem.Allocator, s: []const u8) !void {
    try util_json.serializeStringContents(s, out, alloc);
}

fn writeValue(out: *std.ArrayList(u8), alloc: std.mem.Allocator, v: std.json.Value) !void {
    switch (v) {
        .null => try out.appendSlice(alloc, "null"),
        .bool => |b| try out.appendSlice(alloc, if (b) "true" else "false"),
        .integer => |i| try out.print(alloc, "{d}", .{i}),
        .float => |f| try out.print(alloc, "{d}", .{f}),
        .number_string => |s| try out.appendSlice(alloc, s),
        .string => |s| {
            try out.append(alloc, '"');
            try writeEscaped(out, alloc, s);
            try out.append(alloc, '"');
        },
        .array => |arr| {
            try out.append(alloc, '[');
            for (arr.items, 0..) |item, i| {
                if (i > 0) try out.append(alloc, ',');
                try writeValue(out, alloc, item);
            }
            try out.append(alloc, ']');
        },
        .object => |o| {
            try out.append(alloc, '{');
            var it = o.iterator();
            var first = true;
            while (it.next()) |entry| {
                if (!first) try out.append(alloc, ',');
                first = false;
                try out.append(alloc, '"');
                try writeEscaped(out, alloc, entry.key_ptr.*);
                try out.appendSlice(alloc, "\":");
                try writeValue(out, alloc, entry.value_ptr.*);
            }
            try out.append(alloc, '}');
        },
    }
}

const testing = std.testing;

test "defaultJson 形状" {
    const s = try defaultJson(testing.allocator, "dark");
    defer testing.allocator.free(s);
    try testing.expectEqualStrings("{\"theme\":\"dark\"}\n", s);
}

test "writeWithTheme: 改现有字段" {
    const src = "{\"theme\":\"dark\",\"other\":42}";
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, src, .{});
    defer parsed.deinit();
    const out = try writeWithTheme(testing.allocator, parsed.value, "light");
    defer testing.allocator.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "\"theme\":\"light\"") != null);
    try testing.expect(std.mem.indexOf(u8, out, "\"other\":42") != null);
}

test "writeWithTheme: 字段不存在时追加" {
    const src = "{\"other\":\"x\"}";
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, src, .{});
    defer parsed.deinit();
    const out = try writeWithTheme(testing.allocator, parsed.value, "mono");
    defer testing.allocator.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "\"theme\":\"mono\"") != null);
    try testing.expect(std.mem.indexOf(u8, out, "\"other\":\"x\"") != null);
}

test "loadTheme + saveTheme 往返(临时 state_root)" {
    var dir_buf: [512]u8 = undefined;
    const dir = @import("metacodes-base").util.fs.testing.perPidDir(&dir_buf, "cc-zig-thtest");
    _ = pfs.mkdir(dir.ptr, 0o755);
    defer {
        var p1_buf: [256]u8 = undefined;
        const p1 = std.fmt.bufPrint(&p1_buf, "{s}/config.json\x00", .{dir}) catch unreachable;
        pfs.unlinkPath(@ptrCast(p1.ptr)) catch {};
        var p2_buf: [256]u8 = undefined;
        const p2 = std.fmt.bufPrint(&p2_buf, "{s}\x00", .{dir}) catch unreachable;
        _ = pfs.rmdir(@ptrCast(p2.ptr));
        _ = pfs.rmdir(dir.ptr);
    }

    try testing.expect(loadTheme(testing.allocator, dir) == null);

    try saveTheme(testing.allocator, dir, .light);
    const got = loadTheme(testing.allocator, dir).?;
    try testing.expectEqual(Variant.light, got);

    try saveTheme(testing.allocator, dir, .dark);
    const got2 = loadTheme(testing.allocator, dir).?;
    try testing.expectEqual(Variant.dark, got2);
}
