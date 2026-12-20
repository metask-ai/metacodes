const std = @import("std");
const cli = @import("cc");
const dispatch = @import("metacodes-runner").dispatch;
const feedback = @import("metacodes-runner").feedback;
const kernel_commands = @import("metacodes-runner").kernel_commands;
const runner_cli = @import("metacodes-runner").runner_cli;
const startup = @import("metacodes-runner").startup;
const process = @import("metacodes-base").app.startup;
const invocation = @import("metacodes-base").app.invocation;
const build_options = @import("build_info");

pub const std_options = process.std_options;

comptime {
    _ = @import("agentcore-abi");
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.arena.allocator();
    const argv = try init.minimal.args.toSlice(allocator);
    const leading = process.Directories.parse(argv);
    if (dispatch.isRunnerSubcommand(argv, leading.consumed)) {
        const stripped = try dispatch.stripRunnerSubcommand(allocator, argv, leading.consumed);
        process.initializeProcess(stripped, build_options.release_layout, runner_cli.printHelp);
        defer process.restoreProcess();
        if (stripped.len > 1 and std.mem.eql(u8, stripped[1], "--help-all")) {
            runner_cli.printHelp();
            dispatch.exitProcess(0);
        }
        invocation.recordInvocation(argv);
        feedback.build = .{ .commit = build_options.commit, .dirty = build_options.dirty };
        var runner_init = init;
        runner_init.minimal.args = try dispatch.argsFromSlice(allocator, stripped);
        try startup.start(runner_init, process.Directories.parse(stripped), runner_cli.frontend());
        return;
    }
    if (dispatch.kernelCommand(argv, leading.consumed) != null) {
        invocation.recordInvocation(argv);
        process.initializeProcess(argv, build_options.release_layout, cli.printHelp);
        defer process.restoreProcess();
        feedback.build = .{ .commit = build_options.commit, .dirty = build_options.dirty };
        leading.apply();
        switch (kernel_commands.runOutcome(init, allocator, leading, dispatch.opensRestoredSession(argv, leading.consumed))) {
            .not_kernel => unreachable,
            .exit => |code| dispatch.exitProcess(code),
            .resume_session => |restored| dispatch.reproduceThenOpen(allocator, restored, invocation.invokedCommand(allocator)),
        }
    }
    const directories = try cli.prepare(init);
    defer process.restoreProcess();
    try startup.start(init, directories, cli.frontend());
}
