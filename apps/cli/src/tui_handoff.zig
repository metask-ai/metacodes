const std = @import("std");
const builtin = @import("builtin");
const paths = @import("platform").paths;
const process = @import("platform").process;
const pfs = @import("platform").fs;
const terminal = @import("platform").terminal;

pub const tui_file = if (builtin.os.tag == .windows) "metacodes-tui.exe" else "metacodes-tui";
pub const choice_env_name = "METACODES_TUI";
pub const key_fd_env_name = "METACODES_API_KEY_FD";
pub const newline_env_name = "METACODES_TUI_NEWLINE";
pub const zig_flag = "--zig-tui";

pub const Choice = enum { rust, zig };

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

pub fn choiceFrom(environment: []const [:0]const u8) Choice {
    if (valueOf(environment, key_fd_env_name)) |fd| if (fd.len > 0) return .zig;
    const chosen = valueOf(environment, choice_env_name) orelse return .rust;
    return if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, chosen, " \t"), "zig")) .zig else .rust;
}

pub fn withoutZigFlag(arena: std.mem.Allocator, argv: []const [:0]const u8) error{OutOfMemory}!?[]const [:0]const u8 {
    var found = false;
    var kept: std.ArrayList([:0]const u8) = .empty;
    for (argv, 0..) |arg, index| {
        if (index > 0 and std.mem.eql(u8, arg, zig_flag)) {
            found = true;
            continue;
        }
        try kept.append(arena, arg);
    }
    if (!found) return null;
    return try kept.toOwnedSlice(arena);
}

pub fn childArgv(arena: std.mem.Allocator, program: [:0]const u8, args: []const [:0]const u8) error{OutOfMemory}![]?[*:0]const u8 {
    const out = try arena.alloc(?[*:0]const u8, args.len + 2);
    out[0] = program.ptr;
    for (args, out[1 .. args.len + 1]) |arg, *slot| slot.* = arg.ptr;
    out[args.len + 1] = null;
    return out;
}

pub fn begin(arena: std.mem.Allocator, argv: []const [:0]const u8) void {
    saved_argv = argv;
    const rest = (withoutZigFlag(arena, argv) catch std.process.exit(2)) orelse return;
    paths.setEnv(choice_env_name, "zig");
    var exe_buf: [std.fs.max_path_bytes]u8 = undefined;
    const self_path = paths.selfExePath(&exe_buf) orelse {
        std.debug.print("error: {s} needs the path of this executable, which cannot be read\n", .{zig_flag});
        std.process.exit(2);
    };
    const self_z = arena.dupeZ(u8, self_path) catch std.process.exit(2);
    replaceWith(childArgv(arena, self_z, if (rest.len > 0) rest[1..] else rest) catch std.process.exit(2));
}

pub fn target(arena: std.mem.Allocator) ?[:0]const u8 {
    const environment = paths.environment(arena) catch return null;
    if (choiceFrom(environment) == .zig) return null;
    var exe_buf: [std.fs.max_path_bytes]u8 = undefined;
    const self_path = paths.selfExeRealPath(&exe_buf) orelse return null;
    const tui = std.fs.path.joinZ(arena, &.{ std.fs.path.dirname(self_path) orelse ".", tui_file }) catch return null;
    return if (pfs.exists(tui)) tui else null;
}

pub fn handOver(arena: std.mem.Allocator, tui: [:0]const u8, command_name: []const u8, newline_state: [:0]const u8) void {
    const name_z = arena.dupeZ(u8, command_name) catch return;
    paths.setEnv(paths.invoked_command_env_name, name_z.ptr);
    paths.setEnv(newline_env_name, newline_state.ptr);
    const args = if (saved_argv.len > 0) saved_argv[1..] else saved_argv;
    const argv = childArgv(arena, tui, args) catch return;
    terminal.restoreConsoleCp();
    const err = process.execReplacing(argv);
    paths.unsetEnv(newline_env_name);
    terminal.initConsoleUtf8();
    var code_buf: [32]u8 = undefined;
    const why = if (process.takeLastSpawnFailure()) |failure| failure.describeCode(&code_buf) else @errorName(err);
    std.debug.print("warning: cannot start {s} ({s}); using the built-in interface\n", .{ tui, why });
}

fn replaceWith(argv: []const ?[*:0]const u8) noreturn {
    const err = process.execReplacing(argv);
    var code_buf: [32]u8 = undefined;
    const why = if (process.takeLastSpawnFailure()) |failure| failure.describeCode(&code_buf) else @errorName(err);
    std.debug.print("error: cannot start {s}: {s}\n", .{ std.mem.span(argv[0].?), why });
    std.process.exit(2);
}

test "METACODES_TUI=zig chooses the zig interface, and nothing else in it does" {
    try std.testing.expectEqual(Choice.rust, choiceFrom(&.{ "HOME=/h", "PATH=/bin" }));
    try std.testing.expectEqual(Choice.zig, choiceFrom(&.{ "HOME=/h", "METACODES_TUI=zig" }));
    try std.testing.expectEqual(Choice.zig, choiceFrom(&.{"METACODES_TUI= ZIG "}));
    try std.testing.expectEqual(Choice.rust, choiceFrom(&.{"METACODES_TUI=rust"}));
    try std.testing.expectEqual(Choice.rust, choiceFrom(&.{"METACODES_TUI="}));
    try std.testing.expectEqual(Choice.rust, choiceFrom(&.{"METACODES_TUIX=zig"}));
    try std.testing.expectEqual(builtin.os.tag == .windows, choiceFrom(&.{"metacodes_tui=zig"}) == .zig);
}

test "a key passed on METACODES_API_KEY_FD keeps the zig interface, which reads it" {
    try std.testing.expectEqual(Choice.zig, choiceFrom(&.{ "METACODES_API_KEY_FD=3", "METACODES_TUI=rust" }));
    try std.testing.expectEqual(Choice.rust, choiceFrom(&.{"METACODES_API_KEY_FD="}));
    try std.testing.expectEqual(Choice.rust, choiceFrom(&.{"METACODES_API_KEY_FDX=3"}));
}

test "--zig-tui is taken out wherever it stands, and argv[0] is kept" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expect(try withoutZigFlag(arena, &.{ "metacodes", "--model", "x" }) == null);
    try std.testing.expect(try withoutZigFlag(arena, &.{"--zig-tui"}) == null);
    const rest = (try withoutZigFlag(arena, &.{ "metacodes", "--model", "x", "--zig-tui", "--resume", "s" })).?;
    try std.testing.expectEqual(@as(usize, 5), rest.len);
    try std.testing.expectEqualStrings("metacodes", rest[0]);
    try std.testing.expectEqualStrings("--resume", rest[3]);
    const only = (try withoutZigFlag(arena, &.{ "metacodes", "--zig-tui", "--zig-tui" })).?;
    try std.testing.expectEqual(@as(usize, 1), only.len);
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
