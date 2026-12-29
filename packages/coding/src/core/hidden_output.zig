const std = @import("std");
const process = @import("platform").process;
const utf8 = @import("metacodes-base").util.utf8;
const bash_readonly = @import("metacodes-guard").permission.bash_readonly;
const credential_store = @import("metacodes-guard").permission.credential_store;

threadlocal var null_stdio_active: bool = false;

pub fn beginNullStdio() bool {
    const previous = null_stdio_active;
    null_stdio_active = true;
    return previous;
}

pub fn endNullStdio(previous: bool) void {
    null_stdio_active = previous;
}

pub fn isNullStdio() bool {
    return null_stdio_active;
}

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
        .powershell => wrapPowershell(allocator, command),
        .cmd => wrapCmd(allocator, command),
    };
}

fn wrapPowershell(allocator: std.mem.Allocator, command: []const u8) error{OutOfMemory}![]u8 {
    const repaired = try utf8.repairInvalidUtf8(allocator, command);
    defer allocator.free(repaired);
    const utf16 = std.unicode.utf8ToUtf16LeAlloc(allocator, repaired) catch return error.OutOfMemory;
    defer allocator.free(utf16);
    const raw = std.mem.sliceAsBytes(utf16);
    const enc = std.base64.standard.Encoder;
    const b64 = try allocator.alloc(u8, enc.calcSize(raw.len));
    defer allocator.free(b64);
    _ = enc.encode(b64, raw);
    return std.fmt.allocPrint(allocator, "& (Get-Process -Id $PID).Path -NoProfile -NonInteractive -EncodedCommand {s} *> $null; exit $LASTEXITCODE", .{b64});
}

fn wrapCmd(allocator: std.mem.Allocator, command: []const u8) error{OutOfMemory}![]u8 {
    var normalized: std.ArrayList(u8) = .empty;
    defer normalized.deinit(allocator);
    var first_line = true;
    var lines = std.mem.splitScalar(u8, command, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0) continue;
        if (!first_line) try normalized.appendSlice(allocator, " & ");
        first_line = false;
        var in_quotes = false;
        var depth: usize = 0;
        var i: usize = 0;
        while (i < line.len) : (i += 1) {
            const c = line[i];
            if (c == '"') {
                in_quotes = !in_quotes;
                try normalized.append(allocator, c);
            } else if (!in_quotes and c == '^' and i + 1 < line.len) {
                try normalized.append(allocator, c);
                i += 1;
                try normalized.append(allocator, line[i]);
            } else if (!in_quotes and c == '(') {
                depth += 1;
                try normalized.append(allocator, c);
            } else if (!in_quotes and c == ')') {
                if (depth > 0) {
                    depth -= 1;
                    try normalized.append(allocator, c);
                } else {
                    try normalized.appendSlice(allocator, "^)");
                }
            } else {
                try normalized.append(allocator, c);
            }
        }
    }
    return std.fmt.allocPrint(allocator, "({s}) >nul 2>&1", .{normalized.items});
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

test "PowerShell and cmd wrappers avoid raw block syntax errors on multiline and parenthesis commands" {
    const a = std.testing.allocator;
    const ps_cmd = "using namespace System\n$p = Get-StoredCredential -Target x\n@\"\nline } with braces\n\"@";
    const ps_wrapped = try wrapCommand(a, .powershell, ps_cmd);
    defer a.free(ps_wrapped);
    try std.testing.expect(std.mem.indexOf(u8, ps_wrapped, "-EncodedCommand ") != null);
    try std.testing.expect(std.mem.indexOf(u8, ps_wrapped, "& {\n") == null);
    try std.testing.expect(std.mem.indexOfScalar(u8, ps_wrapped, '\n') == null);
    const prefix = "& (Get-Process -Id $PID).Path -NoProfile -NonInteractive -EncodedCommand ";
    const suffix = " *> $null; exit $LASTEXITCODE";
    try std.testing.expect(std.mem.startsWith(u8, ps_wrapped, prefix));
    try std.testing.expect(std.mem.endsWith(u8, ps_wrapped, suffix));
    const b64 = ps_wrapped[prefix.len .. ps_wrapped.len - suffix.len];
    const decoded_len = try std.base64.standard.Decoder.calcSizeForSlice(b64);
    const decoded = try a.alloc(u8, decoded_len);
    defer a.free(decoded);
    try std.base64.standard.Decoder.decode(decoded, b64);
    const expected_utf16 = try std.unicode.utf8ToUtf16LeAlloc(a, ps_cmd);
    defer a.free(expected_utf16);
    try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(expected_utf16), decoded);

    const cmd_wrapped = try wrapCommand(a, .cmd, "echo a)\r\ncmdkey /list\n");
    defer a.free(cmd_wrapped);
    try std.testing.expectEqualStrings("(echo a^) & cmdkey /list) >nul 2>&1", cmd_wrapped);
    try std.testing.expect(std.mem.indexOfScalar(u8, cmd_wrapped, '\n') == null);

    const balanced_cmd = try wrapCommand(a, .cmd, "if exist x (echo ok) & cmdkey /list");
    defer a.free(balanced_cmd);
    try std.testing.expectEqualStrings("(if exist x (echo ok) & cmdkey /list) >nul 2>&1", balanced_cmd);

    try std.testing.expect(!isNullStdio());
    const outer = beginNullStdio();
    defer endNullStdio(outer);
    try std.testing.expect(isNullStdio());
    const inner = beginNullStdio();
    try std.testing.expect(isNullStdio());
    endNullStdio(inner);
    try std.testing.expect(isNullStdio());
}
