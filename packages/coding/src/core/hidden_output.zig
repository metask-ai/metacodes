const std = @import("std");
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
};

const EXITED = NOTE_PREFIX ++ " Exit code {d}. " ++ NOTE_SUFFIX;
const RUNNING = NOTE_PREFIX ++ " It has not exited yet. " ++ NOTE_SUFFIX;
const STOPPED = NOTE_PREFIX ++ " It was stopped before it exited. " ++ NOTE_SUFFIX;

pub fn note(allocator: std.mem.Allocator, exit: Exit) error{OutOfMemory}![]u8 {
    return switch (exit) {
        .running => allocator.dupe(u8, RUNNING),
        .exited => |code| std.fmt.allocPrint(allocator, EXITED, .{code}),
        .stopped => allocator.dupe(u8, STOPPED),
    };
}

pub fn writeNote(writer: *std.Io.Writer, exit: Exit) std.Io.Writer.Error!void {
    return switch (exit) {
        .running => writer.writeAll(RUNNING),
        .exited => |code| writer.print(EXITED, .{code}),
        .stopped => writer.writeAll(STOPPED),
    };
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
