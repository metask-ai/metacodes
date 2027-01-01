const std = @import("std");
const cli = @import("cc");
const dispatch = @import("metacodes-runner").dispatch;
const feedback = @import("metacodes-runner").feedback;
const kernel_commands = @import("metacodes-runner").kernel_commands;
const runner_cli = @import("metacodes-runner").runner_cli;
const startup = @import("metacodes-runner").startup;
const process = @import("metacodes-base").app.startup;
const invocation = @import("metacodes-base").app.invocation;
const tui_entry = @import("metacodes-base").app.tui_entry;
const platform_paths = @import("metacodes-base").platform.paths;
const platform_term = @import("metacodes-base").platform.terminal;
const build_options = @import("build_info");

pub const std_options = process.std_options;

comptime {
    _ = @import("agentcore-abi");
}

const tui_mode: tui_entry.Mode = std.meta.stringToEnum(tui_entry.Mode, build_options.tui_mode) orelse .external;

extern fn metacodes_tui_main(options: *const tui_entry.LaunchOptions) callconv(.c) c_int;

fn embeddedTuiEntry() ?tui_entry.Entry {
    if (comptime std.mem.eql(u8, build_options.tui_mode, "staticlib")) {
        return metacodes_tui_main;
    }
    return null;
}

fn isDirectTuiDemo(argv: []const [:0]const u8, leading: usize) bool {
    const index = 1 + leading;
    if (index >= argv.len) return false;
    return std.mem.eql(u8, argv[index], "--demo") or
        std.mem.eql(u8, argv[index], "--fake-script") or
        std.mem.eql(u8, argv[index], "--demo-script");
}

fn asksForZig(environment: []const [:0]const u8) bool {
    for (environment) |entry| {
        const eq = std.mem.indexOfScalar(u8, entry, '=') orelse continue;
        const name = entry[0..eq];
        const named = if (@import("builtin").os.tag == .windows)
            std.ascii.eqlIgnoreCase(name, "METACODES_TUI")
        else
            std.mem.eql(u8, name, "METACODES_TUI");
        if (named) return std.ascii.eqlIgnoreCase(std.mem.trim(u8, entry[eq + 1 ..], " \t"), "zig");
    }
    return false;
}

fn runDirectTui(allocator: std.mem.Allocator, argv: []const [:0]const u8, entry: tui_entry.Entry) noreturn {
    for (argv[1..]) |arg| {
        if (std.mem.eql(u8, arg, "--zig-tui")) {
            std.debug.print("error: --zig-tui was removed along with the built-in interface; metacodes-tui is the terminal interface now\nFix: drop --zig-tui\n", .{});
            platform_term.exitProcess(2);
        }
    }
    const environment = platform_paths.environment(allocator) catch platform_term.exitProcess(2);
    if (asksForZig(environment)) {
        std.debug.print("error: METACODES_TUI=zig chose the built-in interface, which was removed; metacodes-tui is the terminal interface now\nFix: unset METACODES_TUI\n", .{});
        platform_term.exitProcess(2);
    }
    invocation.recordInvocation(argv);
    const raw_args = if (argv.len > 0) argv[1..] else argv;
    const args = allocator.alloc([]const u8, raw_args.len) catch platform_term.exitProcess(2);
    for (raw_args, args) |arg, *slot| slot.* = arg;
    const opts = tui_entry.buildOptions(allocator, args, invocation.invokedCommand(allocator), null, null, null, false) catch platform_term.exitProcess(2);
    platform_term.restoreConsoleCp();
    platform_term.exitProcess(tui_entry.exitCodeFromC(entry(&opts)));
}

pub fn main(init: std.process.Init) !void {
    invocation.markKgServiceCapable();
    const allocator = init.arena.allocator();
    const argv = try init.minimal.args.toSlice(allocator);
    const leading = process.Directories.parse(argv);
    const tui_fn = embeddedTuiEntry();
    cli.configureTui(tui_mode, tui_fn);
    if (tui_fn) |entry| {
        if (isDirectTuiDemo(argv, leading.consumed)) {
            runDirectTui(allocator, argv, entry);
        }
    }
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
