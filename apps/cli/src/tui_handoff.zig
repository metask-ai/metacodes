const std = @import("std");
const builtin = @import("builtin");
const paths = @import("platform").paths;
const process = @import("platform").process;
const pfs = @import("platform").fs;
const terminal = @import("platform").terminal;

pub const tui_file = if (builtin.os.tag == .windows) "metacodes-tui.exe" else "metacodes-tui";
pub const choice_env_name = "METACODES_TUI";
pub const newline_env_name = "METACODES_TUI_NEWLINE";
pub const sessions_root_env_name = "METACODES_TUI_SESSIONS_ROOT";
pub const sandbox_env_name = "METACODES_TUI_SANDBOX_UNUSED";
pub const cli_bin_env_name = "METACODES_TUI_CLI";
pub const zig_flag = "--zig-tui";

var saved_argv: []const [:0]const u8 = &.{};

fn valueOf(environment: []const [:0]const u8, wanted: []const u8) ?[]const u8 {
    for (environment) |entry| {
        const eq = std.mem.indexOfScalar(u8, entry, '=') orelse continue;
        const name = entry[0..eq];
        const named = if (builtin.os.tag == .windows) std.ascii.eqlIgnoreCase(name, wanted) else std.mem.eql(u8, name, wanted);
        if (named) return entry[eq + 1 ..];
    }
    return null;
}

pub fn asksForZig(environment: []const [:0]const u8) bool {
    const chosen = valueOf(environment, choice_env_name) orelse return false;
    return std.ascii.eqlIgnoreCase(std.mem.trim(u8, chosen, " \t"), "zig");
}

pub fn hasZigFlag(argv: []const [:0]const u8) bool {
    if (argv.len < 2) return false;
    for (argv[1..]) |arg| {
        if (std.mem.eql(u8, arg, zig_flag)) return true;
    }
    return false;
}

pub fn childArgv(arena: std.mem.Allocator, program: [:0]const u8, args: []const [:0]const u8) error{OutOfMemory}![]?[*:0]const u8 {
    const out = try arena.alloc(?[*:0]const u8, args.len + 2);
    out[0] = program.ptr;
    for (args, out[1 .. args.len + 1]) |arg, *slot| slot.* = arg.ptr;
    out[args.len + 1] = null;
    return out;
}

pub fn begin(argv: []const [:0]const u8) void {
    saved_argv = argv;
    if (!hasZigFlag(argv)) return;
    std.debug.print("error: {s} was removed along with the built-in interface; metacodes-tui is the terminal interface now\nFix: drop {s}\n", .{ zig_flag, zig_flag });
    std.process.exit(2);
}

pub fn target(arena: std.mem.Allocator) [:0]const u8 {
    const environment = paths.environment(arena) catch std.process.exit(2);
    if (asksForZig(environment)) {
        std.debug.print("error: {s}=zig chose the built-in interface, which was removed; metacodes-tui is the terminal interface now\nFix: unset {s}\n", .{ choice_env_name, choice_env_name });
        std.process.exit(2);
    }
    var exe_buf: [std.fs.max_path_bytes]u8 = undefined;
    const self_path = paths.selfExeRealPath(&exe_buf) orelse {
        std.debug.print("error: an interactive session runs in {s}, but the path of this executable cannot be read\n", .{tui_file});
        std.process.exit(2);
    };
    const tui = std.fs.path.joinZ(arena, &.{ std.fs.path.dirname(self_path) orelse ".", tui_file }) catch std.process.exit(2);
    if (!pfs.exists(tui)) {
        std.debug.print("error: an interactive session runs in {s}, which is missing\nFix: reinstall so that {s} from the same release sits next to {s}; in a source checkout, scripts/install.sh --dev builds it. -p/--print runs a headless session without it\n", .{ tui, tui_file, self_path });
        std.process.exit(2);
    }
    return tui;
}

pub fn setCliBinEnv() void {
    if (paths.envIsSet(cli_bin_env_name)) return;
    var exe_buf: [std.fs.max_path_bytes]u8 = undefined;
    if (paths.selfExeRealPath(&exe_buf)) |self_path| {
        paths.setEnvUtf8(cli_bin_env_name, self_path) catch {};
    }
}

pub fn handOver(arena: std.mem.Allocator, tui: [:0]const u8, command_name: []const u8, newline_state: [:0]const u8) noreturn {
    const name_z = arena.dupeZ(u8, command_name) catch std.process.exit(2);
    paths.setEnv(paths.invoked_command_env_name, name_z.ptr);
    paths.setEnv(newline_env_name, newline_state.ptr);
    setCliBinEnv();
    const args = if (saved_argv.len > 0) saved_argv[1..] else saved_argv;
    const argv = childArgv(arena, tui, args) catch std.process.exit(2);
    terminal.restoreConsoleCp();
    const err = process.execReplacing(argv);
    terminal.initConsoleUtf8();
    var code_buf: [32]u8 = undefined;
    const why = if (process.takeLastSpawnFailure()) |failure| failure.describeCode(&code_buf) else @errorName(err);
    std.debug.print("error: cannot start {s}: {s}\nFix: reinstall metacodes from the release built for this machine. -p/--print runs a headless session without it\n", .{ tui, why });
    std.process.exit(2);
}

test "METACODES_TUI=zig is what asks for the removed interface, and nothing else in it does" {
    try std.testing.expect(!asksForZig(&.{ "HOME=/h", "PATH=/bin" }));
    try std.testing.expect(asksForZig(&.{ "HOME=/h", "METACODES_TUI=zig" }));
    try std.testing.expect(asksForZig(&.{"METACODES_TUI= ZIG "}));
    try std.testing.expect(!asksForZig(&.{"METACODES_TUI=rust"}));
    try std.testing.expect(!asksForZig(&.{"METACODES_TUI="}));
    try std.testing.expect(!asksForZig(&.{"METACODES_TUIX=zig"}));
    try std.testing.expect(!asksForZig(&.{"METACODES_API_KEY_FD=3"}));
    try std.testing.expectEqual(builtin.os.tag == .windows, asksForZig(&.{"metacodes_tui=zig"}));
}

test "--zig-tui is found wherever it stands after argv[0]" {
    try std.testing.expect(!hasZigFlag(&.{ "metacodes", "--model", "x" }));
    try std.testing.expect(!hasZigFlag(&.{"--zig-tui"}));
    try std.testing.expect(!hasZigFlag(&.{}));
    try std.testing.expect(hasZigFlag(&.{ "metacodes", "--model", "x", "--zig-tui", "--resume", "s" }));
    try std.testing.expect(hasZigFlag(&.{ "metacodes", "--zig-tui" }));
}

test "the child sees the program first and the arguments after it, ended by null" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const out = try childArgv(arena_state.allocator(), "/p/metacodes-tui", &.{ "--resume", "s" });
    try std.testing.expectEqual(@as(usize, 4), out.len);
    try std.testing.expectEqualStrings("/p/metacodes-tui", std.mem.span(out[0].?));
    try std.testing.expectEqualStrings("s", std.mem.span(out[2].?));
    try std.testing.expect(out[3] == null);
}
