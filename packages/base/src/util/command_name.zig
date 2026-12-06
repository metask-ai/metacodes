const std = @import("std");

pub const max_len = 64;

pub fn isCommandName(name: []const u8) bool {
    if (name.len == 0 or name.len > max_len or name[0] == '-' or name[0] == '.') return false;
    for (name) |c| switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9', '.', '_', '+', '-' => {},
        else => return false,
    };
    return true;
}

test "a command name is one shell word of at most max_len bytes: letters, digits and ._+-, not starting with - or ." {
    for ([_][]const u8{ "metacodes", "metacodes-dev", "mc_2.1+x", "a" ** max_len }) |name| try std.testing.expect(isCommandName(name));
    for ([_][]const u8{ "", "-zsh", ".hidden", "bin/mc", "my mc", "mc;rm", "mc`x`", "a\nb", "a" ** (max_len + 1) }) |name| try std.testing.expect(!isCommandName(name));
}
