const std = @import("std");
const process = @import("platform").process;
const bash_readonly = @import("metacodes-guard").permission.bash_readonly;
const credential_store = @import("metacodes-guard").permission.credential_store;

pub fn hides(class: credential_store.Class) bool {
    return switch (class) {
        .reads_secret, .writes_secret => true,
        .none, .attributes => false,
    };
}

pub const NOTE_PREFIX = "Output hidden: this command read a stored password.";
pub const NOTE_SUFFIX = "To use the password, pass it to the target program within the same command.";

pub const Exit = union(enum) {
    running,
    exited: i32,
    stopped,
    signaled: u8,
};

const EXITED = NOTE_PREFIX ++ " Exit code {d}. " ++ NOTE_SUFFIX;
const RUNNING = NOTE_PREFIX ++ " It has not exited yet. " ++ NOTE_SUFFIX;
const STOPPED = NOTE_PREFIX ++ " It was stopped before it exited. " ++ NOTE_SUFFIX;
const SIGNALED = NOTE_PREFIX ++ " It was ended by {s}. " ++ NOTE_SUFFIX;

pub fn signalName(signal: u8, buf: *[32]u8) []const u8 {
    if (std.enums.tagName(std.c.SIG, @enumFromInt(signal))) |name| {
        return std.fmt.bufPrint(buf, "SIG{s}", .{name}) catch unreachable;
    }
    return std.fmt.bufPrint(buf, "signal {d}", .{signal}) catch unreachable;
}

pub fn note(allocator: std.mem.Allocator, exit: Exit) error{OutOfMemory}![]u8 {
    return switch (exit) {
        .running => allocator.dupe(u8, RUNNING),
        .exited => |code| std.fmt.allocPrint(allocator, EXITED, .{code}),
        .stopped => allocator.dupe(u8, STOPPED),
        .signaled => |signal| blk: {
            var buf: [32]u8 = undefined;
            break :blk std.fmt.allocPrint(allocator, SIGNALED, .{signalName(signal, &buf)});
        },
    };
}

pub fn noteForOs(allocator: std.mem.Allocator, exit: Exit, os_tag: std.Target.Os.Tag) error{OutOfMemory}![]u8 {
    switch (exit) {
        .exited => |code| {
            var buf: [128]u8 = undefined;
            if (process.windowsCrashText(&buf, os_tag, code)) |crash_text| {
                return std.fmt.allocPrint(allocator, NOTE_PREFIX ++ " Exit code {d}. {s} " ++ NOTE_SUFFIX, .{ code, crash_text });
            }
        },
        else => {},
    }
    return note(allocator, exit);
}

pub fn writeNote(writer: *std.Io.Writer, exit: Exit) std.Io.Writer.Error!void {
    return switch (exit) {
        .running => writer.writeAll(RUNNING),
        .exited => |code| writer.print(EXITED, .{code}),
        .stopped => writer.writeAll(STOPPED),
        .signaled => |signal| blk: {
            var buf: [32]u8 = undefined;
            break :blk writer.print(SIGNALED, .{signalName(signal, &buf)});
        },
    };
}

pub fn writeNoteForOs(writer: *std.Io.Writer, exit: Exit, os_tag: std.Target.Os.Tag) std.Io.Writer.Error!void {
    switch (exit) {
        .exited => |code| {
            var buf: [128]u8 = undefined;
            if (process.windowsCrashText(&buf, os_tag, code)) |crash_text| {
                return writer.print(NOTE_PREFIX ++ " Exit code {d}. {s} " ++ NOTE_SUFFIX, .{ code, crash_text });
            }
        },
        else => {},
    }
    return writeNote(writer, exit);
}

pub fn wrapCommand(allocator: std.mem.Allocator, dialect: bash_readonly.Dialect, command: []const u8) error{OutOfMemory}![]u8 {
    return switch (dialect) {
        .posix_sh => std.fmt.allocPrint(allocator, "exec >/dev/null 2>&1\n{s}", .{command}),
        .powershell => std.fmt.allocPrint(allocator, "& {{\n{s}\n}} *> $null", .{command}),
        .cmd => std.fmt.allocPrint(allocator, "({s}) >nul 2>&1", .{command}),
    };
}

test "the note names the exit code when the command has exited, and says so when it has not" {
    const exited = try note(std.testing.allocator, .{ .exited = 3 });
    defer std.testing.allocator.free(exited);
    try std.testing.expectEqualStrings("Output hidden: this command read a stored password. Exit code 3. To use the password, pass it to the target program within the same command.", exited);

    const running = try note(std.testing.allocator, .running);
    defer std.testing.allocator.free(running);
    try std.testing.expect(std.mem.indexOf(u8, running, "It has not exited yet.") != null);
    const stopped = try note(std.testing.allocator, .stopped);
    defer std.testing.allocator.free(stopped);
    try std.testing.expect(std.mem.indexOf(u8, stopped, "It was stopped before it exited.") != null);
}

test "hidden output gives complete text for an external signal, a stop, and a negative exit" {
    const a = std.testing.allocator;
    const signal_exit: Exit = if (comptime @hasField(Exit, "signaled")) .{ .signaled = 15 } else .{ .exited = -15 };
    const killed_exit: Exit = if (comptime @hasField(Exit, "signaled")) .{ .signaled = 9 } else .{ .exited = -9 };
    const unknown_exit: Exit = if (comptime @hasField(Exit, "signaled")) .{ .signaled = 127 } else .{ .exited = -127 };
    const cases = [_]struct { exit: Exit, expected: []const u8, posix_signal: bool = false }{
        .{ .exit = signal_exit, .expected = "Output hidden: this command read a stored password. It was ended by SIGTERM. To use the password, pass it to the target program within the same command.", .posix_signal = true },
        .{ .exit = killed_exit, .expected = "Output hidden: this command read a stored password. It was ended by SIGKILL. To use the password, pass it to the target program within the same command.", .posix_signal = true },
        .{ .exit = unknown_exit, .expected = "Output hidden: this command read a stored password. It was ended by signal 127. To use the password, pass it to the target program within the same command.", .posix_signal = true },
        .{ .exit = .stopped, .expected = "Output hidden: this command read a stored password. It was stopped before it exited. To use the password, pass it to the target program within the same command." },
        .{ .exit = .{ .exited = -1 }, .expected = "Output hidden: this command read a stored password. Exit code -1. To use the password, pass it to the target program within the same command." },
    };
    for (cases) |case| {
        if (@import("builtin").os.tag == .windows and case.posix_signal) continue;
        const actual = try note(a, case.exit);
        defer a.free(actual);
        try std.testing.expectEqualStrings(case.expected, actual);
        var out: std.Io.Writer.Allocating = .init(a);
        defer out.deinit();
        try writeNote(&out.writer, case.exit);
        try std.testing.expectEqualStrings(case.expected, out.written());
    }
}

test "hidden background output adds a crash sentence only for Windows NTSTATUS errors" {
    const a = std.testing.allocator;
    const cases = [_]struct { os_tag: std.Target.Os.Tag, exit: Exit, expected: []const u8 }{
        .{ .os_tag = .windows, .exit = .{ .exited = -1073741819 }, .expected = "Output hidden: this command read a stored password. Exit code -1073741819. Shell/process exited with NTSTATUS 0xC0000005; shell crash, not command exit. To use the password, pass it to the target program within the same command." },
        .{ .os_tag = .windows, .exit = .{ .exited = -1 }, .expected = "Output hidden: this command read a stored password. Exit code -1. To use the password, pass it to the target program within the same command." },
        .{ .os_tag = .windows, .exit = .{ .exited = @bitCast(@as(u32, 0x80000003)) }, .expected = "Output hidden: this command read a stored password. Exit code -2147483645. To use the password, pass it to the target program within the same command." },
        .{ .os_tag = .windows, .exit = .{ .exited = 1 }, .expected = "Output hidden: this command read a stored password. Exit code 1. To use the password, pass it to the target program within the same command." },
        .{ .os_tag = .windows, .exit = .{ .exited = 0 }, .expected = "Output hidden: this command read a stored password. Exit code 0. To use the password, pass it to the target program within the same command." },
        .{ .os_tag = .macos, .exit = .{ .exited = -1073741819 }, .expected = "Output hidden: this command read a stored password. Exit code -1073741819. To use the password, pass it to the target program within the same command." },
        .{ .os_tag = .linux, .exit = .{ .exited = -1073741819 }, .expected = "Output hidden: this command read a stored password. Exit code -1073741819. To use the password, pass it to the target program within the same command." },
        .{ .os_tag = .windows, .exit = .stopped, .expected = "Output hidden: this command read a stored password. It was stopped before it exited. To use the password, pass it to the target program within the same command." },
        .{ .os_tag = .macos, .exit = .{ .signaled = 15 }, .expected = "Output hidden: this command read a stored password. It was ended by SIGTERM. To use the password, pass it to the target program within the same command." },
    };
    for (cases) |case| {
        const actual = if (comptime @hasDecl(@This(), "noteForOs")) try @field(@This(), "noteForOs")(a, case.exit, case.os_tag) else try note(a, case.exit);
        defer a.free(actual);
        try std.testing.expectEqualStrings(case.expected, actual);
        var out: std.Io.Writer.Allocating = .init(a);
        defer out.deinit();
        if (comptime @hasDecl(@This(), "writeNoteForOs")) try @field(@This(), "writeNoteForOs")(&out.writer, case.exit, case.os_tag) else try writeNote(&out.writer, case.exit);
        try std.testing.expectEqualStrings(case.expected, out.written());
    }
}

test "the output of security in interactive mode is hidden, and a keychain listing's is not" {
    try std.testing.expect(hides(credential_store.classify(std.testing.allocator, "cat cmds.txt | security -i")));
    try std.testing.expect(hides(credential_store.classify(std.testing.allocator, "/usr/bin/security -qi < cmds.txt")));
    try std.testing.expect(hides(credential_store.classify(std.testing.allocator, "cat cmds.txt | security -i > out.txt")));
    try std.testing.expect(!hides(credential_store.classify(std.testing.allocator, "security list-keychains")));
    try std.testing.expect(!hides(credential_store.classify(std.testing.allocator, "echo \"security -i\"")));
}

test "a POSIX command is sent to the null device, with its own text after the redirection" {
    const wrapped = try wrapCommand(std.testing.allocator, .posix_sh, "security find-generic-password -s x -w");
    defer std.testing.allocator.free(wrapped);
    try std.testing.expectEqualStrings("exec >/dev/null 2>&1\nsecurity find-generic-password -s x -w", wrapped);
}
