const std = @import("std");
const paths = @import("platform").paths;
const process = @import("platform").process;
const pfs = @import("platform").fs;

pub const commands = [_][]const u8{ "doctor", "import", "kg", "kgd", "ledger", "sealed" };

pub const runner_file = @import("build_info").runner_executable;

pub fn forwardedCommand(argv: []const [:0]const u8, leading: u8) ?[]const u8 {
    const index = 1 + @as(usize, leading);
    if (index >= argv.len) return null;
    for (commands) |command| {
        if (std.mem.eql(u8, argv[index], command)) return command;
    }
    return null;
}

pub fn run(arena: std.mem.Allocator, argv: []const [:0]const u8, subcommand: []const u8, command_name: []const u8) noreturn {
    var exe_buf: [std.fs.max_path_bytes]u8 = undefined;
    const self_path = paths.selfExeRealPath(&exe_buf) orelse {
        std.debug.print("error: {s} {s} runs in {s}, but the path of this executable cannot be read\n", .{ command_name, subcommand, runner_file });
        std.process.exit(2);
    };
    const runner = std.fs.path.joinZ(arena, &.{ std.fs.path.dirname(self_path) orelse ".", runner_file }) catch std.process.exit(2);
    if (!pfs.exists(runner)) {
        std.debug.print("error: {s} {s} runs in {s}, which is missing\nFix: reinstall so that {s} from the same release sits next to {s}\n", .{ command_name, subcommand, runner, runner_file, self_path });
        std.process.exit(2);
    }
    const child_argv = arena.alloc(?[*:0]const u8, argv.len + 1) catch std.process.exit(2);
    child_argv[0] = runner.ptr;
    for (argv[1..], child_argv[1..argv.len]) |arg, *slot| slot.* = arg.ptr;
    child_argv[argv.len] = null;
    const name_z = arena.dupeZ(u8, command_name) catch std.process.exit(2);
    paths.setEnv(paths.invoked_command_env_name, name_z.ptr);
    const err = process.execReplacing(child_argv);
    var code_buf: [32]u8 = undefined;
    const why = if (process.takeLastSpawnFailure()) |failure| failure.describeCode(&code_buf) else @errorName(err);
    std.debug.print("error: cannot start {s}: {s}\n", .{ runner, why });
    std.process.exit(2);
}

test "forwards the kernel subcommands after an optional --state-dir, and nothing else" {
    try std.testing.expectEqualStrings("doctor", forwardedCommand(&.{ "metacodes", "doctor" }, 0).?);
    try std.testing.expectEqualStrings("kgd", forwardedCommand(&.{ "metacodes", "--state-dir", "/s", "kgd", "--store", "x" }, 2).?);
    try std.testing.expectEqualStrings("import", forwardedCommand(&.{ "metacodes", "--state-dir=/s", "import", "codex" }, 1).?);
    try std.testing.expect(forwardedCommand(&.{"metacodes"}, 0) == null);
    try std.testing.expect(forwardedCommand(&.{ "metacodes", "-p", "doctor" }, 0) == null);
    try std.testing.expect(forwardedCommand(&.{ "metacodes", "feedback", "reproduce" }, 0) == null);
    try std.testing.expect(forwardedCommand(&.{ "metacodes", "teamwork", "status" }, 0) == null);
    try std.testing.expect(forwardedCommand(&.{ "metacodes", "--state-dir", "doctor" }, 2) == null);
}
