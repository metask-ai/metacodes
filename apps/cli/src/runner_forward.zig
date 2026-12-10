const std = @import("std");
const paths = @import("platform").paths;
const process = @import("platform").process;
const pfs = @import("platform").fs;

const KernelCommand = @import("metacodes-base").kernel_command.KernelCommand;

pub const runner_file = @import("build_info").runner_executable;

pub fn forwardedCommand(argv: []const [:0]const u8, leading: u8) ?[]const u8 {
    const index = 1 + @as(usize, leading);
    if (index >= argv.len) return null;
    const command = std.meta.stringToEnum(KernelCommand, argv[index]) orelse return null;
    return @tagName(command);
}

fn runnerPath(arena: std.mem.Allocator, subcommand: []const u8, command_name: []const u8) [:0]const u8 {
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
    const name_z = arena.dupeZ(u8, command_name) catch std.process.exit(2);
    paths.setEnv(paths.invoked_command_env_name, name_z.ptr);
    return runner;
}

fn childArgv(arena: std.mem.Allocator, program: [:0]const u8, args: []const [:0]const u8) []?[*:0]const u8 {
    const child_argv = arena.alloc(?[*:0]const u8, args.len + 2) catch std.process.exit(2);
    child_argv[0] = program.ptr;
    for (args, child_argv[1 .. args.len + 1]) |arg, *slot| slot.* = arg.ptr;
    child_argv[args.len + 1] = null;
    return child_argv;
}

fn replaceWith(argv: []const ?[*:0]const u8) noreturn {
    const err = process.execReplacing(argv);
    var code_buf: [32]u8 = undefined;
    const why = if (process.takeLastSpawnFailure()) |failure| failure.describeCode(&code_buf) else @errorName(err);
    std.debug.print("error: cannot start {s}: {s}\n", .{ std.mem.span(argv[0].?), why });
    std.process.exit(2);
}

pub fn run(arena: std.mem.Allocator, argv: []const [:0]const u8, subcommand: []const u8, command_name: []const u8) noreturn {
    replaceWith(childArgv(arena, runnerPath(arena, subcommand, command_name), argv[1..]));
}

pub fn opensRestoredSession(argv: []const [:0]const u8, leading: u8) bool {
    const rest = argv[@min(argv.len, 2 + @as(usize, leading))..];
    if (rest.len == 0 or !std.mem.eql(u8, rest[0], "reproduce")) return false;
    for (rest[1..]) |arg| {
        if (std.mem.eql(u8, arg, "--no-resume") or std.mem.eql(u8, arg, "--restored-json")) return false;
    }
    return true;
}

pub fn reproduceThenOpen(arena: std.mem.Allocator, argv: []const [:0]const u8, command_name: []const u8) noreturn {
    const runner = runnerPath(arena, "feedback", command_name);
    var args: std.ArrayList([:0]const u8) = .empty;
    args.appendSlice(arena, argv[1..]) catch std.process.exit(2);
    const json_path = std.fmt.allocPrintSentinel(arena, "{s}{c}metacodes-restored-{d}.json", .{ paths.tempDir(), std.fs.path.sep, process.currentPid() }, 0) catch std.process.exit(2);
    args.append(arena, "--restored-json") catch std.process.exit(2);
    args.append(arena, json_path) catch std.process.exit(2);
    const code = process.runInherit(childArgv(arena, runner, args.items), true) catch |err| {
        std.debug.print("error: cannot start {s}: {s}\n", .{ runner, @errorName(err) });
        std.process.exit(2);
    };
    if (code != 0) {
        pfs.unlinkPath(json_path) catch {};
        std.process.exit(@intCast(std.math.clamp(code, 1, 255)));
    }
    const restored_line = readSmall(arena, json_path);
    pfs.unlinkPath(json_path) catch {};
    const restored = std.json.parseFromSliceLeaky(RestoredSession, arena, std.mem.trim(u8, restored_line, " \r\n"), .{}) catch {
        std.debug.print("error: {s} did not report the restored session\n", .{runner});
        std.process.exit(1);
    };
    if (restored.model) |model| std.debug.print("Resuming with the reported model {s} (switch with /model)\n", .{model});
    var exe_buf: [std.fs.max_path_bytes]u8 = undefined;
    const self = paths.selfExePath(&exe_buf) orelse {
        std.debug.print("Resume it with: {s} --resume {s}\n", .{ command_name, restored.session_id });
        std.process.exit(1);
    };
    var resume_args: std.ArrayList([:0]const u8) = .empty;
    for ([_][]const u8{ "--state-dir", restored.state_root }) |arg| {
        resume_args.append(arena, arena.dupeZ(u8, arg) catch std.process.exit(2)) catch std.process.exit(2);
    }
    if (restored.sessions_root.len > 0 and !std.mem.eql(u8, restored.sessions_root, restored.state_root)) {
        for ([_][]const u8{ "--sessions-dir", restored.sessions_root }) |arg| {
            resume_args.append(arena, arena.dupeZ(u8, arg) catch std.process.exit(2)) catch std.process.exit(2);
        }
    }
    for ([_][]const u8{ "--resume", restored.session_id }) |arg| {
        resume_args.append(arena, arena.dupeZ(u8, arg) catch std.process.exit(2)) catch std.process.exit(2);
    }
    if (restored.model) |model| for ([_][]const u8{ "--model", model }) |arg| {
        resume_args.append(arena, arena.dupeZ(u8, arg) catch std.process.exit(2)) catch std.process.exit(2);
    };
    replaceWith(childArgv(arena, arena.dupeZ(u8, self) catch std.process.exit(2), resume_args.items));
}

fn readSmall(arena: std.mem.Allocator, path: [:0]const u8) []const u8 {
    const fd = pfs.open(path.ptr, .{ .ACCMODE = .RDONLY }, 0);
    if (fd < 0) return "";
    defer pfs.close(fd);
    var out: std.ArrayList(u8) = .empty;
    var buf: [4096]u8 = undefined;
    while (out.items.len < 64 * 1024) {
        const n = pfs.read(fd, &buf);
        if (n <= 0) break;
        out.appendSlice(arena, buf[0..@intCast(n)]) catch return "";
    }
    return out.items;
}

const RestoredSession = struct {
    session_id: []const u8,
    state_root: []const u8,
    sessions_root: []const u8 = "",
    model: ?[]const u8 = null,
};

test "forwards the kernel subcommands after an optional --state-dir, and nothing else" {
    try std.testing.expectEqualStrings("doctor", forwardedCommand(&.{ "metacodes", "doctor" }, 0).?);
    try std.testing.expectEqualStrings("kgd", forwardedCommand(&.{ "metacodes", "--state-dir", "/s", "kgd", "--store", "x" }, 2).?);
    try std.testing.expectEqualStrings("import", forwardedCommand(&.{ "metacodes", "--state-dir=/s", "import", "codex" }, 1).?);
    try std.testing.expectEqualStrings("import", forwardedCommand(&.{ "metacodes", "--state-dir", "/s", "--sessions-dir", "/sess", "import", "codex" }, 4).?);
    try std.testing.expect(forwardedCommand(&.{"metacodes"}, 0) == null);
    try std.testing.expect(forwardedCommand(&.{ "metacodes", "-p", "doctor" }, 0) == null);
    try std.testing.expectEqualStrings("feedback", forwardedCommand(&.{ "metacodes", "feedback", "reproduce" }, 0).?);
    try std.testing.expect(forwardedCommand(&.{ "metacodes", "teamwork", "status" }, 0) == null);
    try std.testing.expect(forwardedCommand(&.{ "metacodes", "--state-dir", "doctor" }, 2) == null);
}

test "only a feedback reproduce that resumes is restored by the runner and opened here" {
    try std.testing.expect(opensRestoredSession(&.{ "metacodes", "feedback", "reproduce", "FB-1" }, 0));
    try std.testing.expect(opensRestoredSession(&.{ "metacodes", "--state-dir", "/s", "feedback", "reproduce", "b.zip" }, 2));
    try std.testing.expect(opensRestoredSession(&.{ "metacodes", "--state-dir", "/s", "--sessions-dir", "/sess", "feedback", "reproduce", "b.zip" }, 4));
    try std.testing.expect(!opensRestoredSession(&.{ "metacodes", "feedback", "reproduce", "b.zip", "--no-resume" }, 0));
    try std.testing.expect(!opensRestoredSession(&.{ "metacodes", "feedback", "--help" }, 0));
    try std.testing.expect(!opensRestoredSession(&.{ "metacodes", "feedback" }, 0));
}
