const std = @import("std");
const cli = @import("cc");
const startup = @import("metacodes-runner").startup;
const process = @import("metacodes-base").app.startup;

pub const std_options = process.std_options;
pub const panic = cli.panic;

comptime {
    _ = @import("agentcore-abi");
}

pub fn main(init: std.process.Init) !void {
    const directories = try cli.prepare(init);
    defer process.restoreProcess();
    var terminal: cli.repl_loop.Terminal = .{};
    try startup.start(init, directories, cli.frontend(&terminal));
}
