const std = @import("std");
const paths = @import("platform").paths;
const process = @import("platform").process;
const pfs = @import("platform").fs;

const KernelCommand = @import("metacodes-base").kernel_command.KernelCommand;

pub const runner_file = @import("build_info").runner_executable;

pub fn forwardedCommand(argv: []const [:0]const u8, leading: usize) ?[]const u8 {
    const index = 1 + leading;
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

pub fn opensRestoredSession(argv: []const [:0]const u8, leading: usize) bool {
    const rest = argv[@min(argv.len, 2 + leading)..];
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
        var hint_buf: [std.fs.max_path_bytes * 4 + 256]u8 = undefined;
        var w: std.Io.Writer = .fixed(&hint_buf);
        writeFallbackResumeHint(&w, command_name, restored) catch {
            std.debug.print("Resume it with: {s} --resume {s}\n", .{ command_name, restored.session_id });
            std.process.exit(1);
        };
        std.debug.print("Resume it with: {s}\n", .{w.buffered()});
        std.process.exit(1);
    };
    const resume_args = buildResumeArgs(arena, restored) catch std.process.exit(2);
    replaceWith(childArgv(arena, arena.dupeZ(u8, self) catch std.process.exit(2), resume_args));
}

fn buildResumeArgs(arena: std.mem.Allocator, restored: RestoredSession) error{OutOfMemory}![]const [:0]const u8 {
    var resume_args: std.ArrayList([:0]const u8) = .empty;
    for ([_][]const u8{ "--state-dir", restored.state_root }) |arg| {
        try resume_args.append(arena, try arena.dupeZ(u8, arg));
    }
    if (restored.sessions_root.len > 0) {
        for ([_][]const u8{ "--sessions-dir", restored.sessions_root }) |arg| {
            try resume_args.append(arena, try arena.dupeZ(u8, arg));
        }
    }
    for ([_][]const u8{ "--resume", restored.session_id }) |arg| {
        try resume_args.append(arena, try arena.dupeZ(u8, arg));
    }
    if (restored.model) |model| for ([_][]const u8{ "--model", model }) |arg| {
        try resume_args.append(arena, try arena.dupeZ(u8, arg));
    };
    return resume_args.items;
}

fn writeShellWord(w: *std.Io.Writer, word: []const u8) std.Io.Writer.Error!void {
    const bare = word.len > 0 and for (word) |c| {
        if (!(std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "/._-+,:@%=", c) != null)) break false;
    } else true;
    if (bare) return w.writeAll(word);
    try w.writeByte('\'');
    for (word) |c| {
        if (c == '\'') try w.writeAll("'\\''") else try w.writeByte(c);
    }
    try w.writeByte('\'');
}

fn writeFallbackResumeHint(w: *std.Io.Writer, command_name: []const u8, restored: RestoredSession) std.Io.Writer.Error!void {
    try writeShellWord(w, command_name);
    if (restored.state_root.len > 0) {
        try w.writeAll(" --state-dir ");
        try writeShellWord(w, restored.state_root);
    }
    if (restored.sessions_root.len > 0) {
        try w.writeAll(" --sessions-dir ");
        try writeShellWord(w, restored.sessions_root);
    }
    try w.writeAll(" --resume ");
    try writeShellWord(w, restored.session_id);
    if (restored.model) |model| {
        if (model.len > 0) {
            try w.writeAll(" --model ");
            try writeShellWord(w, model);
        }
    }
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

test "runner_forward keeps the command after more than 255 directory arguments" {
    const argv = [_][:0]const u8{"metacodes"} ++ [_][:0]const u8{ "--state-dir", "first" } ** 128 ++
        [_][:0]const u8{ "--sessions-dir=history", "--state-dir=last", "feedback", "reproduce", "report" };
    const dirs = @import("metacodes-base").app.startup.Directories.parse(&argv);
    try std.testing.expectEqualStrings("last", dirs.state_dir.?);
    try std.testing.expectEqualStrings("history", dirs.sessions_dir.?);
    try std.testing.expectEqualStrings("feedback", forwardedCommand(&argv, dirs.consumed).?);
    try std.testing.expect(opensRestoredSession(&argv, dirs.consumed));
}

test "only a feedback reproduce that resumes is restored by the runner and opened here" {
    try std.testing.expect(opensRestoredSession(&.{ "metacodes", "feedback", "reproduce", "FB-1" }, 0));
    try std.testing.expect(opensRestoredSession(&.{ "metacodes", "--state-dir", "/s", "feedback", "reproduce", "b.zip" }, 2));
    try std.testing.expect(opensRestoredSession(&.{ "metacodes", "--state-dir", "/s", "--sessions-dir", "/sess", "feedback", "reproduce", "b.zip" }, 4));
    try std.testing.expect(!opensRestoredSession(&.{ "metacodes", "feedback", "reproduce", "b.zip", "--no-resume" }, 0));
    try std.testing.expect(!opensRestoredSession(&.{ "metacodes", "feedback", "--help" }, 0));
    try std.testing.expect(!opensRestoredSession(&.{ "metacodes", "feedback" }, 0));
}

test "buildResumeArgs preserves --sessions-dir even when sessions_root equals state_root" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const args = try buildResumeArgs(arena_state.allocator(), .{
        .session_id = "sess-1",
        .state_root = "/product",
        .sessions_root = "/product",
        .model = "claude-sonnet",
    });
    try std.testing.expectEqual(@as(usize, 8), args.len);
    try std.testing.expectEqualStrings("--state-dir", args[0]);
    try std.testing.expectEqualStrings("/product", args[1]);
    try std.testing.expectEqualStrings("--sessions-dir", args[2]);
    try std.testing.expectEqualStrings("/product", args[3]);
    try std.testing.expectEqualStrings("--resume", args[4]);
    try std.testing.expectEqualStrings("sess-1", args[5]);
    try std.testing.expectEqualStrings("--model", args[6]);
    try std.testing.expectEqualStrings("claude-sonnet", args[7]);
}

test "writeFallbackResumeHint preserves flags and shell-quotes paths with spaces and apostrophes" {
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeFallbackResumeHint(&w, "mc", .{
        .session_id = "sess-2",
        .state_root = "/tmp/my state",
        .sessions_root = "/tmp/team's sessions",
        .model = "gpt-5",
    });
    try std.testing.expectEqualStrings(
        "mc --state-dir '/tmp/my state' --sessions-dir '/tmp/team'\\''s sessions' --resume sess-2 --model gpt-5",
        w.buffered(),
    );
}
