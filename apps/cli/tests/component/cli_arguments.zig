const std = @import("std");
const startup = @import("metacodes-runner").startup;
const cc = @import("cc");

pub fn parse(argv: []const [*:0]const u8, allocator: std.mem.Allocator) startup.arguments.Config {
    return startup.parseArgsForTest(argv, allocator, cc.printHelp);
}

pub fn parseWithStdin(argv: []const [*:0]const u8, allocator: std.mem.Allocator, stdin_data: []const u8) startup.arguments.Config {
    return startup.arguments.parseArgsForTestWithStdin(argv, allocator, cc.printHelp, stdin_data);
}
