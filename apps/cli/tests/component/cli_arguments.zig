const std = @import("std");
const startup = @import("metacodes-runner").startup;
const cc = @import("cc");

pub fn parse(argv: []const [*:0]const u8, allocator: std.mem.Allocator) startup.arguments.Config {
    return startup.parseArgsForTest(argv, allocator, cc.printHelp);
}
