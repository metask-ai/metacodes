const std = @import("std");
const startup = @import("startup.zig");
const runner_cli = @import("runner_cli.zig");
const build_options = @import("build_info");

const launch = @import("metacodes-base").app.startup;
const platform_term = @import("metacodes-internal").platform.terminal;
pub const std_options = launch.std_options;

pub fn main(init: std.process.Init) !void {
    @import("metacodes-base").app.invocation.markKgServiceCapable();
    const allocator = init.arena.allocator();
    const argv = try init.minimal.args.toSlice(allocator);
    launch.initializeProcess(argv, build_options.release_layout, runner_cli.printHelp);
    defer launch.restoreProcess();
    if (argv.len > 1 and std.mem.eql(u8, argv[1], "--help-all")) {
        runner_cli.printHelp();
        platform_term.exitProcess(0);
    }
    @import("metacodes-base").app.invocation.recordForwardedCommand(allocator);
    @import("feedback.zig").build = .{ .commit = build_options.commit, .dirty = build_options.dirty };
    const directories = launch.Directories.parse(argv);
    try startup.start(init, directories, runner_cli.frontend());
}
