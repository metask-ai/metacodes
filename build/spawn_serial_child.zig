const std = @import("std");

pub fn main() void {
    var buffer: [256]u8 = undefined;
    var stdin = std.Io.File.stdin().reader(std.Io.Threaded.global_single_threaded.io(), &buffer);
    _ = stdin.interface.discardRemaining() catch {};
}
