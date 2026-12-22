const std = @import("std");
const builtin = @import("builtin");
const launch = @import("metacodes-base").app.startup;
const KernelCommand = @import("metacodes-base").kernel_command.KernelCommand;
const platform = @import("metacodes-internal").platform;
const paths = platform.paths;
const process = platform.process;
const feedback_reproduce = @import("feedback_reproduce.zig");
const resume_hint = @import("resume_hint.zig");

pub const runner_subcommand = "runner";

pub fn exitProcess(code: u8) noreturn {
    platform.terminal.exitProcess(code);
}

pub fn kernelCommand(argv: []const [:0]const u8, leading: usize) ?KernelCommand {
    const index = 1 + leading;
    if (index >= argv.len) return null;
    return std.meta.stringToEnum(KernelCommand, argv[index]);
}

pub fn isRunnerSubcommand(argv: []const [:0]const u8, leading: usize) bool {
    const index = 1 + leading;
    return index < argv.len and std.mem.eql(u8, argv[index], runner_subcommand);
}

pub fn stripRunnerSubcommand(arena: std.mem.Allocator, argv: []const [:0]const u8, leading: usize) error{OutOfMemory}![]const [:0]const u8 {
    const index = 1 + leading;
    if (index >= argv.len or !std.mem.eql(u8, argv[index], runner_subcommand)) return argv;
    var stripped = try arena.alloc([:0]const u8, argv.len - 1);
    @memcpy(stripped[0..index], argv[0..index]);
    @memcpy(stripped[index..], argv[index + 1 ..]);
    return stripped;
}

pub fn argsFromSlice(arena: std.mem.Allocator, argv: []const [:0]const u8) error{ OutOfMemory, InvalidUtf8 }!std.process.Args {
    if (builtin.os.tag == .windows) {
        const opt_argv = try arena.alloc(?[*:0]const u8, argv.len);
        for (argv, opt_argv) |src, *dst| dst.* = src.ptr;
        const cmdline_w = try process.buildWindowsCmdline(arena, opt_argv);
        return .{ .vector = cmdline_w };
    }
    const ptrs = try arena.alloc([*:0]const u8, argv.len);
    for (argv, ptrs) |src, *dst| dst.* = src.ptr;
    return .{ .vector = ptrs };
}

pub fn opensRestoredSession(argv: []const [:0]const u8, leading: usize) bool {
    const rest = argv[@min(argv.len, 2 + leading)..];
    if (rest.len == 0 or !std.mem.eql(u8, rest[0], "reproduce")) return false;
    for (rest[1..]) |arg| {
        if (std.mem.eql(u8, arg, "--no-resume") or std.mem.eql(u8, arg, "--restored-json")) return false;
    }
    return true;
}

pub fn reproduceThenOpen(arena: std.mem.Allocator, restored: feedback_reproduce.RestoredSession, command_name: []const u8) noreturn {
    if (restored.model) |model| std.debug.print("Resuming with the reported model {s} (switch with /model)\n", .{model});
    var exe_buf: [std.fs.max_path_bytes]u8 = undefined;
    const self = paths.selfExePath(&exe_buf) orelse {
        var hint_buf: [std.fs.max_path_bytes * 4 + 256]u8 = undefined;
        var w: std.Io.Writer = .fixed(&hint_buf);
        const outcome = writeFallbackResumeHint(arena, &w, command_name, restored) catch |err| switch (err) {
            error.Unquotable => exitProcess(1),
            else => {
                std.debug.print("Resume it with: {s} --resume\n", .{command_name});
                exitProcess(1);
            },
        };
        std.debug.print("Resume it with: {s}\n", .{w.buffered()});
        if (outcome.fallback) std.debug.print("{s}\n", .{resume_hint.windows_fallback_note});
        exitProcess(1);
    };
    const resume_args = buildResumeArgs(arena, restored) catch exitProcess(2);
    const self_z = arena.dupeZ(u8, self) catch exitProcess(2);
    const child_argv = childArgv(arena, self_z, resume_args) catch exitProcess(2);
    launch.restoreProcess();
    const err = process.execReplacing(child_argv);
    var code_buf: [32]u8 = undefined;
    const why = if (process.takeLastSpawnFailure()) |failure| failure.describeCode(&code_buf) else @errorName(err);
    std.debug.print("error: cannot start {s}: {s}\n", .{ self_z, why });
    exitProcess(2);
}

fn childArgv(arena: std.mem.Allocator, program: [:0]const u8, args: []const [:0]const u8) error{OutOfMemory}![]?[*:0]const u8 {
    const argv = try arena.alloc(?[*:0]const u8, args.len + 2);
    argv[0] = program.ptr;
    for (args, argv[1 .. args.len + 1]) |arg, *slot| slot.* = arg.ptr;
    argv[args.len + 1] = null;
    return argv;
}

pub fn buildResumeArgs(arena: std.mem.Allocator, restored: feedback_reproduce.RestoredSession) error{OutOfMemory}![]const [:0]const u8 {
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

pub fn writeFallbackResumeHint(allocator: std.mem.Allocator, w: *std.Io.Writer, command_name: []const u8, restored: feedback_reproduce.RestoredSession) resume_hint.WriteError!resume_hint.ResumeCommandOutcome {
    return resume_hint.writeResumeCommand(
        allocator,
        w,
        command_name,
        if (restored.state_root.len > 0) restored.state_root else null,
        if (restored.sessions_root.len > 0) restored.sessions_root else null,
        restored.hint_target,
        restored.model,
    );
}

test "dispatches the kernel subcommands after an optional --state-dir, and nothing else" {
    try std.testing.expectEqual(KernelCommand.doctor, kernelCommand(&.{ "metacodes", "doctor" }, 0).?);
    try std.testing.expectEqual(KernelCommand.kgd, kernelCommand(&.{ "metacodes", "--state-dir", "/s", "kgd", "--store", "x" }, 2).?);
    try std.testing.expectEqual(KernelCommand.import, kernelCommand(&.{ "metacodes", "--state-dir=/s", "import", "codex" }, 1).?);
    try std.testing.expectEqual(KernelCommand.import, kernelCommand(&.{ "metacodes", "--state-dir", "/s", "--sessions-dir", "/sess", "import", "codex" }, 4).?);
    try std.testing.expect(kernelCommand(&.{"metacodes"}, 0) == null);
    try std.testing.expect(kernelCommand(&.{ "metacodes", "-p", "doctor" }, 0) == null);
    try std.testing.expectEqual(KernelCommand.feedback, kernelCommand(&.{ "metacodes", "feedback", "reproduce" }, 0).?);
    try std.testing.expect(kernelCommand(&.{ "metacodes", "teamwork", "status" }, 0) == null);
    try std.testing.expect(kernelCommand(&.{ "metacodes", "--state-dir", "doctor" }, 2) == null);
}

test "dispatch keeps the command after more than 255 directory arguments" {
    const argv = [_][:0]const u8{"metacodes"} ++ [_][:0]const u8{ "--state-dir", "first" } ** 128 ++
        [_][:0]const u8{ "--sessions-dir=history", "--state-dir=last", "feedback", "reproduce", "report" };
    const dirs = launch.Directories.parse(&argv);
    try std.testing.expectEqualStrings("last", dirs.state_dir.?);
    try std.testing.expectEqualStrings("history", dirs.sessions_dir.?);
    try std.testing.expectEqual(KernelCommand.feedback, kernelCommand(&argv, dirs.consumed).?);
    try std.testing.expect(opensRestoredSession(&argv, dirs.consumed));
}

test "only a feedback reproduce that resumes is restored and opened directly" {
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
    const a = std.testing.allocator;
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    const outcome = try writeFallbackResumeHint(a, &w, "mc", .{
        .session_id = "000001a287d8000000000002",
        .display_label = "fix the build",
        .hint_target = "fix the build",
        .state_root = "/tmp/my state",
        .sessions_root = "/tmp/team's sessions",
        .model = "gpt-5",
    });
    try std.testing.expect(!outcome.fallback);
    if (builtin.os.tag == .windows) {
        try std.testing.expectEqualStrings(
            "mc --state-dir \"/tmp/my state\" --sessions-dir \"/tmp/team's sessions\" --resume \"fix the build\" --model gpt-5",
            w.buffered(),
        );
    } else {
        try std.testing.expectEqualStrings(
            "mc --state-dir '/tmp/my state' --sessions-dir '/tmp/team'\\''s sessions' --resume 'fix the build' --model gpt-5",
            w.buffered(),
        );
    }
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "000001a287d8000000000002") == null);
}

test "writeFallbackResumeHint strips terminal escapes and falls back to bare --resume when hint_target is empty" {
    const a = std.testing.allocator;
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    const outcome = try writeFallbackResumeHint(a, &w, "metacodes", .{
        .session_id = "000001a287d8000000000002",
        .display_label = "fix\x1b]0;pwn\x07 build",
        .hint_target = "fix\x1b]0;pwn\x07\x1b[2J build",
        .state_root = "",
        .sessions_root = "",
        .model = null,
    });
    try std.testing.expect(!outcome.fallback);
    if (builtin.os.tag == .windows) {
        try std.testing.expectEqualStrings("metacodes --resume \"fix build\"", w.buffered());
    } else {
        try std.testing.expectEqualStrings("metacodes --resume 'fix build'", w.buffered());
    }
    try std.testing.expect(std.mem.indexOfScalar(u8, w.buffered(), 0x1b) == null);
    try std.testing.expect(std.mem.indexOfScalar(u8, w.buffered(), 0x07) == null);

    w = .fixed(&buf);
    const empty_outcome = try writeFallbackResumeHint(a, &w, "metacodes", .{
        .session_id = "000001a287d8000000000003",
        .display_label = "ambiguous label",
        .hint_target = "",
        .state_root = "",
        .sessions_root = "",
        .model = null,
    });
    try std.testing.expect(!empty_outcome.fallback);
    try std.testing.expectEqualStrings("metacodes --resume", w.buffered());
}

test "stripRunnerSubcommand removes only the runner token after leading directory flags" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    try std.testing.expect(isRunnerSubcommand(&.{ "metacodes", "runner", "--help" }, 0));
    try std.testing.expect(isRunnerSubcommand(&.{ "metacodes", "--state-dir", "/s", "runner", "-p", "hi" }, 2));
    try std.testing.expect(!isRunnerSubcommand(&.{ "metacodes", "-p", "runner" }, 0));
    try std.testing.expect(!isRunnerSubcommand(&.{ "metacodes", "doctor" }, 0));
    try std.testing.expect(!isRunnerSubcommand(&.{ "metacodes", "--state-dir", "runner" }, 2));

    const direct_help = try stripRunnerSubcommand(a, &.{ "metacodes", "runner", "--help" }, 0);
    try std.testing.expectEqual(@as(usize, 2), direct_help.len);
    try std.testing.expectEqualStrings("metacodes", direct_help[0]);
    try std.testing.expectEqualStrings("--help", direct_help[1]);

    const after_dir = try stripRunnerSubcommand(a, &.{ "metacodes", "--state-dir", "/s", "runner", "--sessions-dir", "/sess", "-p", "runner" }, 2);
    try std.testing.expectEqual(@as(usize, 7), after_dir.len);
    try std.testing.expectEqualStrings("metacodes", after_dir[0]);
    try std.testing.expectEqualStrings("--state-dir", after_dir[1]);
    try std.testing.expectEqualStrings("/s", after_dir[2]);
    try std.testing.expectEqualStrings("--sessions-dir", after_dir[3]);
    try std.testing.expectEqualStrings("/sess", after_dir[4]);
    try std.testing.expectEqualStrings("-p", after_dir[5]);
    try std.testing.expectEqualStrings("runner", after_dir[6]);

    const dirs = launch.Directories.parse(after_dir);
    try std.testing.expectEqualStrings("/s", dirs.state_dir.?);
    try std.testing.expectEqualStrings("/sess", dirs.sessions_dir.?);
    try std.testing.expectEqual(@as(usize, 4), dirs.consumed);

    const packed_args = try argsFromSlice(a, after_dir);
    var it = if (builtin.os.tag == .windows)
        try std.process.Args.iterateAllocator(packed_args, a)
    else
        std.process.Args.iterate(packed_args);
    defer it.deinit();
    for (after_dir) |expected| {
        try std.testing.expectEqualStrings(expected, it.next().?);
    }
    try std.testing.expect(it.next() == null);
}
