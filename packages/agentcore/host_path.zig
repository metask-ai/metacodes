const std = @import("std");
const wire = @import("metask_agentcore_types");
const pfs = @import("platform").fs;
const auth = @import("auth.zig");

pub const Error = error{ OutOfMemory, UnsupportedVerbatimPath };

pub fn plain(arena: std.mem.Allocator, path: []const u8) Error![]const u8 {
    return pfs.plainWin32Path(arena, path);
}

pub fn refusal(comptime field: []const u8) []const u8 {
    return field ++ " is a Windows verbatim path (\\\\?\\) with no plain drive-letter or UNC spelling of the same file within MAX_PATH";
}

pub fn fromJson(arena: std.mem.Allocator, failure: *auth.Failure, comptime field: []const u8, path: []const u8) auth.Error![]const u8 {
    return plain(arena, path) catch |err| switch (err) {
        error.OutOfMemory => auth.outOfMemory(failure),
        error.UnsupportedVerbatimPath => auth.refuse(failure, wire.STATUS_INVALID_ARGUMENT, refusal(field)),
    };
}

pub fn optionalFromJson(arena: std.mem.Allocator, failure: *auth.Failure, comptime field: []const u8, path: ?[]const u8) auth.Error!?[]const u8 {
    return if (path) |value| try fromJson(arena, failure, field, value) else null;
}

pub fn allFromJson(arena: std.mem.Allocator, failure: *auth.Failure, comptime field: []const u8, paths: []const []const u8) auth.Error![]const []const u8 {
    const plain_paths = arena.alloc([]const u8, paths.len) catch return auth.outOfMemory(failure);
    for (paths, plain_paths) |path, *destination| destination.* = try fromJson(arena, failure, field, path);
    return plain_paths;
}

test "a JSON request's verbatim path gets its plain spelling, and one without is refused naming its field" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var failure: auth.Failure = .{ .status = wire.STATUS_INTERNAL_ERROR, .message = "" };
    try std.testing.expectEqualStrings("\\\\srv\\share\\x", try fromJson(arena, &failure, "cwd", "\\\\?\\UNC\\srv\\share\\x"));
    try std.testing.expectEqualStrings("/plain", (try optionalFromJson(arena, &failure, "cwd", "/plain")).?);
    try std.testing.expectEqual(@as(?[]const u8, null), try optionalFromJson(arena, &failure, "cwd", null));
    const all = try allFromJson(arena, &failure, "directories", &.{ "\\\\?\\C:\\a", "D:\\b" });
    try std.testing.expectEqualStrings("C:\\a", all[0]);
    try std.testing.expectEqualStrings("D:\\b", all[1]);
    try std.testing.expectError(error.Refused, allFromJson(arena, &failure, "directories", &.{ "/ok", "\\\\?\\Volume{1}\\x" }));
    try std.testing.expectEqual(wire.STATUS_INVALID_ARGUMENT, failure.status);
    try std.testing.expectEqualStrings(refusal("directories"), failure.message);
    try std.testing.expectEqual(@as(?[]u8, null), failure.result);
}
