const std = @import("std");

pub fn fileSha256(io: std.Io, path: []const u8) ![64]u8 {
    var file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    var read_buffer: [64 * 1024]u8 = undefined;
    var reader = file.reader(io, &read_buffer);
    var hash_buffer: [64]u8 = undefined;
    var hashing: std.Io.Writer.Hashing(std.crypto.hash.sha2.Sha256) = .init(&hash_buffer);
    _ = reader.interface.streamRemaining(&hashing.writer) catch |err| switch (err) {
        error.ReadFailed => return reader.err.?,
        error.WriteFailed => unreachable,
    };
    try hashing.writer.flush();
    return std.fmt.bytesToHex(hashing.hasher.finalResult(), .lower);
}

const testing = std.testing;

test "fileSha256 matches empty and multi-buffer payloads" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(testing.io, &root_buf);
    const root = root_buf[0..root_len];

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try tmp.dir.writeFile(testing.io, .{ .sub_path = "empty", .data = "" });
    const empty_path = try std.fs.path.join(arena, &.{ root, "empty" });
    try testing.expectEqualStrings(
        "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
        &(try fileSha256(testing.io, empty_path)),
    );

    const big = try arena.alloc(u8, 128 * 1024 + 17);
    for (big, 0..) |*b, i| b.* = @intCast((i * 31 + 7) % 251);
    var expected_raw: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(big, &expected_raw, .{});
    const expected_hex = std.fmt.bytesToHex(expected_raw, .lower);

    try tmp.dir.writeFile(testing.io, .{ .sub_path = "big", .data = big });
    const big_path = try std.fs.path.join(arena, &.{ root, "big" });
    try testing.expectEqualStrings(&expected_hex, &(try fileSha256(testing.io, big_path)));

    const missing_path = try std.fs.path.join(arena, &.{ root, "missing" });
    try testing.expectError(error.FileNotFound, fileSha256(testing.io, missing_path));
}
