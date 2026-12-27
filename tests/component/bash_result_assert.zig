const std = @import("std");

pub fn expectResult(result: ?[]const u8, is_error: bool, expected: []const []const u8) !void {
    const bytes = result orelse "";
    var matches = result != null and !is_error;
    for (expected) |needle| {
        if (std.mem.indexOf(u8, bytes, needle) == null) matches = false;
    }
    if (matches) return;

    std.debug.print("Bash tool result: is_error={}; result={s}\n", .{ is_error, bytes });
    if (std.mem.indexOf(u8, bytes, "\"shell_crash\":") != null) {
        std.debug.print("The result carries shell_crash: the shell process ended with a Windows error status, see exit_code.\n", .{});
    }
    try std.testing.expect(result != null);
    try std.testing.expect(!is_error);
    for (expected) |needle| {
        std.debug.print("expected result text: {s}\n", .{needle});
        try std.testing.expect(std.mem.indexOf(u8, bytes, needle) != null);
    }
}
