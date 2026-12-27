const std = @import("std");

pub const Slice = extern struct {
    ptr: ?[*]const u8 = null,
    len: usize = 0,

    pub const empty: Slice = .{ .ptr = null, .len = 0 };

    pub fn fromBytes(bytes: []const u8) Slice {
        if (bytes.len == 0) return empty;
        return .{ .ptr = bytes.ptr, .len = bytes.len };
    }
};

pub const LaunchOptions = extern struct {
    struct_size: usize = @sizeOf(LaunchOptions),
    args_ptr: ?[*]const Slice = null,
    args_len: usize = 0,
    invoked_command: Slice = .empty,
    newline: Slice = .empty,
    recovered_state: Slice = .empty,
    has_invoked_command: u8 = 0,
    has_newline: u8 = 0,
    has_recovered_state: u8 = 0,
    has_sessions_root: u8 = 0,
    sandbox_unused: u8 = 0,
    _reserved: [3]u8 = .{ 0, 0, 0 },
    sessions_root: Slice = .empty,
};

pub const Entry = *const fn (*const LaunchOptions) callconv(.c) c_int;

pub const Mode = enum {
    external,
    staticlib,
    off,
};

pub fn exitCodeFromC(code: c_int) u8 {
    if (code >= 0 and code <= 255) return @intCast(code);
    return 1;
}

pub fn buildOptions(
    arena: std.mem.Allocator,
    args: []const []const u8,
    invoked_command: ?[]const u8,
    newline: ?[]const u8,
    recovered_state: ?[]const u8,
    sessions_root: ?[]const u8,
    sandbox_unused: bool,
) error{OutOfMemory}!LaunchOptions {
    var opts: LaunchOptions = .{};
    if (args.len > 0) {
        const slices = try arena.alloc(Slice, args.len);
        for (args, slices) |arg, *slot| slot.* = Slice.fromBytes(arg);
        opts.args_ptr = slices.ptr;
        opts.args_len = slices.len;
    }
    if (invoked_command) |cmd| {
        if (cmd.len > 0) {
            opts.has_invoked_command = 1;
            opts.invoked_command = Slice.fromBytes(cmd);
        }
    }
    if (newline) |nl| {
        if (nl.len > 0) {
            opts.has_newline = 1;
            opts.newline = Slice.fromBytes(nl);
        }
    }
    if (recovered_state) |rec| {
        if (rec.len > 0) {
            opts.has_recovered_state = 1;
            opts.recovered_state = Slice.fromBytes(rec);
        }
    }
    if (sessions_root) |root| {
        if (root.len > 0) {
            opts.has_sessions_root = 1;
            opts.sessions_root = Slice.fromBytes(root);
        }
    }
    opts.sandbox_unused = @intFromBool(sandbox_unused);
    return opts;
}

comptime {
    if (@offsetOf(Slice, "ptr") != 0) @compileError("Slice.ptr offset mismatch");
    if (@offsetOf(Slice, "len") != @sizeOf(usize)) @compileError("Slice.len offset mismatch");
    if (@sizeOf(Slice) != 2 * @sizeOf(usize)) @compileError("Slice size mismatch");
    if (@alignOf(Slice) != @alignOf(usize)) @compileError("Slice align mismatch");

    if (@offsetOf(LaunchOptions, "struct_size") != 0) @compileError("struct_size offset mismatch");
    if (@offsetOf(LaunchOptions, "args_ptr") != @sizeOf(usize)) @compileError("args_ptr offset mismatch");
    if (@offsetOf(LaunchOptions, "args_len") != 2 * @sizeOf(usize)) @compileError("args_len offset mismatch");
    if (@offsetOf(LaunchOptions, "invoked_command") != 3 * @sizeOf(usize)) @compileError("invoked_command offset mismatch");
    if (@offsetOf(LaunchOptions, "newline") != 5 * @sizeOf(usize)) @compileError("newline offset mismatch");
    if (@offsetOf(LaunchOptions, "recovered_state") != 7 * @sizeOf(usize)) @compileError("recovered_state offset mismatch");
    if (@offsetOf(LaunchOptions, "has_invoked_command") != 9 * @sizeOf(usize)) @compileError("has_invoked_command offset mismatch");
    if (@offsetOf(LaunchOptions, "has_newline") != 9 * @sizeOf(usize) + 1) @compileError("has_newline offset mismatch");
    if (@offsetOf(LaunchOptions, "has_recovered_state") != 9 * @sizeOf(usize) + 2) @compileError("has_recovered_state offset mismatch");
    if (@offsetOf(LaunchOptions, "has_sessions_root") != 9 * @sizeOf(usize) + 3) @compileError("has_sessions_root offset mismatch");
    if (@offsetOf(LaunchOptions, "sandbox_unused") != 9 * @sizeOf(usize) + 4) @compileError("sandbox_unused offset mismatch");
    if (@offsetOf(LaunchOptions, "_reserved") != 9 * @sizeOf(usize) + 5) @compileError("_reserved offset mismatch");
    if (@offsetOf(LaunchOptions, "sessions_root") != 9 * @sizeOf(usize) + 8) @compileError("sessions_root offset mismatch");
    const expected_size = if (@sizeOf(usize) == 8) 96 else 52;
    if (@sizeOf(LaunchOptions) != expected_size) @compileError("LaunchOptions size mismatch");
    if (@alignOf(LaunchOptions) != @alignOf(usize)) @compileError("LaunchOptions align mismatch");
}

test "buildOptions leaves disabled slices zeroed and sets active slices" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const opts = try buildOptions(arena_state.allocator(), &.{ "--model", "x" }, "metacodes", "shift-enter", null, null, false);
    try std.testing.expectEqual(@sizeOf(LaunchOptions), opts.struct_size);
    try std.testing.expectEqual(@as(usize, 2), opts.args_len);
    try std.testing.expectEqual(@as(u8, 1), opts.has_invoked_command);
    try std.testing.expectEqual(@as(u8, 1), opts.has_newline);
    try std.testing.expectEqual(@as(u8, 0), opts.has_recovered_state);
    try std.testing.expect(opts.recovered_state.ptr == null);
    try std.testing.expectEqual(@as(usize, 0), opts.recovered_state.len);
    try std.testing.expectEqual(@as(u8, 0), opts.has_sessions_root);
    try std.testing.expect(opts.sessions_root.ptr == null);
    try std.testing.expectEqual(@as(usize, 0), opts.sessions_root.len);
}

test "buildOptions hands over the sessions root the runner decided" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const decided = "/home/u/.metacodes";
    const opts = try buildOptions(arena_state.allocator(), &.{}, null, null, null, decided, true);
    try std.testing.expectEqual(@as(u8, 1), opts.sandbox_unused);
    try std.testing.expectEqual(@as(u8, 1), opts.has_sessions_root);
    try std.testing.expectEqualStrings(decided, opts.sessions_root.ptr.?[0..opts.sessions_root.len]);
    const empty = try buildOptions(arena_state.allocator(), &.{}, null, null, null, "", false);
    try std.testing.expectEqual(@as(u8, 0), empty.sandbox_unused);
    try std.testing.expectEqual(@as(u8, 0), empty.has_sessions_root);
    try std.testing.expect(empty.sessions_root.ptr == null);
}

test "exitCodeFromC clamps out of range codes to 1" {
    try std.testing.expectEqual(@as(u8, 0), exitCodeFromC(0));
    try std.testing.expectEqual(@as(u8, 2), exitCodeFromC(2));
    try std.testing.expectEqual(@as(u8, 255), exitCodeFromC(255));
    try std.testing.expectEqual(@as(u8, 1), exitCodeFromC(-1));
    try std.testing.expectEqual(@as(u8, 1), exitCodeFromC(256));
}
