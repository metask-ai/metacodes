const std = @import("std");
const builtin = @import("builtin");

const is_windows = builtin.os.tag == .windows;

/// The executable a launcher written by `launcherBody` runs, or null when
/// `body` is anything else (another script, a binary). Any form
/// `launcherBody` has written reads back: the marker line and the `exec`
/// line are all it looks at.
pub fn launcherTarget(arena: std.mem.Allocator, body: []const u8) !?[]const u8 {
    var target: std.ArrayList(u8) = .empty;
    if (is_windows) return windowsLauncherTarget(arena, body);
    if (std.mem.indexOf(u8, body, "\n# metacodes launcher written by `metacodes install`\n") == null) return null;
    const start = (std.mem.indexOf(u8, body, "\nexec '") orelse return null) + "\nexec '".len;
    var i = start;
    while (true) {
        const close = std.mem.indexOfScalarPos(u8, body, i, '\'') orelse return null;
        try target.appendSlice(arena, body[i..close]);
        // `'\''` is a closed quote, an escaped quote, and a reopened one.
        if (std.mem.startsWith(u8, body[close..], "'\\''")) {
            try target.append(arena, '\'');
            i = close + 4;
            continue;
        }
        break;
    }
    return target.items;
}

pub fn windowsLauncherTarget(arena: std.mem.Allocator, body: []const u8) !?[]const u8 {
    var target: std.ArrayList(u8) = .empty;
    const open = (std.mem.indexOf(u8, body, "@\"") orelse return null) + 2;
    const end = std.mem.lastIndexOf(u8, body, "\" %*") orelse return null;
    if (end < open) return null;
    var i: usize = open;
    while (i < end) : (i += 1) {
        try target.append(arena, body[i]);
        if (body[i] == '%' and i + 1 < end and body[i + 1] == '%') i += 1;
    }
    return target.items;
}

pub fn windowsLauncherBody(arena: std.mem.Allocator, executable: []const u8) ![]const u8 {
    var quoted: std.ArrayList(u8) = .empty;
    for (executable) |c| {
        if (c == '%') try quoted.append(arena, '%');
        try quoted.append(arena, c);
    }
    return std.fmt.allocPrint(
        arena,
        "@echo off\r\n" ++
            "setlocal\r\n" ++
            "for /f \"tokens=2 delims=:.\" %%a in ('chcp') do set \"METACODES_CODEPAGE=%%a\"\r\n" ++
            "chcp 65001 >nul\r\n" ++
            "set \"{s}=%~f0\"\r\n" ++
            "@\"{s}\" %*\r\n" ++
            "set \"METACODES_EXIT=%ERRORLEVEL%\"\r\n" ++
            "chcp %METACODES_CODEPAGE% >nul\r\n" ++
            "exit /b %METACODES_EXIT%\r\n",
        .{ @import("platform").paths.launcher_env_name, quoted.items },
    );
}

/// The launcher script for `executable`, quoted so that no character of the
/// path is interpreted by the shell (POSIX) or by cmd's `%` expansion.
///
/// The POSIX script exports its own path (`$0`) as `METACODES_LAUNCHER`
/// first: `exec` hands the executable its own path as argv[0], the same for
/// every install, so this is how a run learns that the user typed
/// `metacodes-dev` and names that command in its messages
/// (app/invocation.zig, #482). Argv[0] itself is left alone, so `ps` still
/// shows the install's path, which `install.sh --uninstall` looks for.
pub fn launcherBody(arena: std.mem.Allocator, executable: []const u8) ![]const u8 {
    var quoted: std.ArrayList(u8) = .empty;
    if (is_windows) return windowsLauncherBody(arena, executable);
    try quoted.append(arena, '\'');
    for (executable) |c| {
        if (c == '\'') try quoted.appendSlice(arena, "'\\''") else try quoted.append(arena, c);
    }
    try quoted.append(arena, '\'');
    return std.fmt.allocPrint(
        arena,
        "#!/bin/sh\n# metacodes launcher written by `metacodes install`\nexport {s}=\"$0\"\nexec {s} \"$@\"\n",
        .{ @import("platform").paths.launcher_env_name, quoted.items },
    );
}

test "W-P0-04 windowsLauncherBody: sets METACODES_LAUNCHER from %~f0, switches to UTF-8 and restores the code page" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const body = try windowsLauncherBody(arena, "C:\\中文\\bin\\metacodes.exe");
    try std.testing.expect(std.mem.indexOf(u8, body, "for /f \"tokens=2 delims=:.\" %%a in ('chcp') do set \"METACODES_CODEPAGE=%%a\"\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "setlocal\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "chcp 65001 >nul\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "set \"METACODES_LAUNCHER=%~f0\"\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "@\"C:\\中文\\bin\\metacodes.exe\" %*\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "set \"METACODES_EXIT=%ERRORLEVEL%\"\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "chcp %METACODES_CODEPAGE% >nul\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "exit /b %METACODES_EXIT%\r\n") != null);
}

test "W-P0-04 windowsLauncherTarget reads back what windowsLauncherBody wrote, % included, and rejects other scripts" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const body = try windowsLauncherBody(arena, "D:\\100%\\metacodes.exe");
    try std.testing.expectEqualStrings("D:\\100%\\metacodes.exe", (try windowsLauncherTarget(arena, body)).?);
    try std.testing.expect((try windowsLauncherTarget(arena, "@echo hello\r\n")) == null);
    try std.testing.expectEqualStrings("C:\\bin\\metacodes.exe", (try windowsLauncherTarget(arena, "@\"C:\\bin\\metacodes.exe\" %*\r\n")).?);
}
