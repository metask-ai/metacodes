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
pub const windows_alias_marker = "rem metacodes alias written by `metacodes install`";
pub const windows_legacy_alias_marker = "rem metacodes legacy alias written by `metacodes install`";

fn appendPosixSingleQuoted(arena: std.mem.Allocator, out: *std.ArrayList(u8), text: []const u8) !void {
    try out.append(arena, '\'');
    for (text) |c| {
        if (c == '\'') try out.appendSlice(arena, "'\\''") else try out.append(arena, c);
    }
    try out.append(arena, '\'');
}

fn appendWindowsPercentQuoted(arena: std.mem.Allocator, out: *std.ArrayList(u8), text: []const u8) !void {
    for (text) |c| {
        if (c == '%') try out.append(arena, '%');
        try out.append(arena, c);
    }
}

fn hasNonAscii(text: []const u8) bool {
    for (text) |c| {
        if (c >= 0x80) return true;
    }
    return false;
}

pub fn posixAliasBody(
    arena: std.mem.Allocator,
    executable: []const u8,
    sibling_metacodes: []const u8,
    sibling_legacy: []const u8,
) ![]const u8 {
    var quoted_exe: std.ArrayList(u8) = .empty;
    var quoted_sibling: std.ArrayList(u8) = .empty;
    var quoted_legacy: std.ArrayList(u8) = .empty;
    try appendPosixSingleQuoted(arena, &quoted_exe, executable);
    try appendPosixSingleQuoted(arena, &quoted_sibling, sibling_metacodes);
    try appendPosixSingleQuoted(arena, &quoted_legacy, sibling_legacy);
    return std.fmt.allocPrint(
        arena,
        "#!/bin/sh\n" ++
            "# metacodes launcher written by `metacodes install`\n" ++
            "if [ \"x${{1:-}}\" = \"xuninstall\" ]; then\n" ++
            "  printf '%s\\n' 'metacode now starts MetaCodes. To uninstall MetaCodes, run: metacodes uninstall' 'To remove the previous MetaCode CLI, delete metacode-legacy beside this command (do not run `metacode-legacy uninstall`, which removes this `metacode` command instead).' >&2\n" ++
            "  exit 1\n" ++
            "fi\n" ++
            "if [ -x {s} ] && [ ! -d {s} ]; then\n" ++
            "  export {s}={s}\n" ++
            "exec {s} \"$@\"\n" ++
            "fi\n" ++
            "if [ -x {s} ] && [ ! -d {s} ]; then\n" ++
            "  exec {s} \"$@\"\n" ++
            "fi\n" ++
            "printf '%s\\n' 'MetaCodes has been removed.' >&2\n" ++
            "exit 127\n",
        .{
            quoted_exe.items,
            quoted_exe.items,
            @import("platform").paths.launcher_env_name,
            quoted_sibling.items,
            quoted_exe.items,
            quoted_legacy.items,
            quoted_legacy.items,
            quoted_legacy.items,
        },
    );
}

pub fn windowsAliasBody(arena: std.mem.Allocator) ![]const u8 {
    return arena.dupe(
        u8,
        "@echo off\r\n" ++
            windows_alias_marker ++ "\r\n" ++
            "setlocal DisableDelayedExpansion\r\n" ++
            "set _a=.%1.\r\n" ++
            "setlocal EnableDelayedExpansion\r\n" ++
            "if defined _a set _a=!_a:\"=!\r\n" ++
            "if /i \"!_a!\"==\".uninstall.\" goto :refuse_uninstall\r\n" ++
            "endlocal\r\n" ++
            "if not exist \"%~dp0metacodes.exe\" goto :missing\r\n" ++
            "endlocal & goto #_undefined_# 2>NUL || @\"%~dp0metacodes.exe\" %*\r\n" ++
            ":refuse_uninstall\r\n" ++
            "endlocal\r\n" ++
            "endlocal\r\n" ++
            ">&2 echo metacode now starts MetaCodes. To uninstall MetaCodes, run: metacodes uninstall\r\n" ++
            ">&2 echo To remove the previous MetaCode CLI, uninstall or remove it from its own directory.\r\n" ++
            "exit /b 1\r\n" ++
            ":missing\r\n" ++
            "if exist \"%~dp0metacode-legacy.cmd\" goto :legacy\r\n" ++
            "endlocal\r\n" ++
            ">&2 echo MetaCodes has been removed.\r\n" ++
            "exit /b 127\r\n" ++
            ":legacy\r\n" ++
            "endlocal & goto #_undefined_# 2>NUL || @\"%~dp0metacode-legacy.cmd\" %*\r\n",
    );
}

pub fn windowsLegacyAliasBody(arena: std.mem.Allocator, legacy_executable: []const u8) ![]const u8 {
    var quoted: std.ArrayList(u8) = .empty;
    try appendWindowsPercentQuoted(arena, &quoted, legacy_executable);
    if (hasNonAscii(legacy_executable)) {
        return std.fmt.allocPrint(
            arena,
            "@echo off\r\n" ++
                windows_legacy_alias_marker ++ "\r\n" ++
                "setlocal\r\n" ++
                "for /f \"tokens=2 delims=:.\" %%a in ('chcp') do set \"_cp=%%a\"\r\n" ++
                "chcp 65001 >nul\r\n" ++
                "set \"_prog={s}\"\r\n" ++
                "chcp %_cp% >nul\r\n" ++
                "endlocal & goto #_undefined_# 2>NUL || @\"%_prog%\" %*\r\n",
            .{quoted.items},
        );
    }
    return std.fmt.allocPrint(
        arena,
        "@echo off\r\n" ++
            windows_legacy_alias_marker ++ "\r\n" ++
            "setlocal\r\n" ++
            "endlocal & goto #_undefined_# 2>NUL || @\"{s}\" %*\r\n",
        .{quoted.items},
    );
}

pub fn isWindowsAlias(body: []const u8) bool {
    return std.mem.indexOf(u8, body, windows_alias_marker) != null;
}

pub fn isWindowsLegacyAlias(body: []const u8) bool {
    return std.mem.indexOf(u8, body, windows_legacy_alias_marker) != null;
}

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

test "posixAliasBody is readable by launcherTarget and works under POSIX shells" {
    if (is_windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    const bin_dir = try std.fs.path.join(arena, &.{ root, "opt", "it's", "bin" });
    const link_dir = try std.fs.path.join(arena, &.{ root, "local", "bin" });
    try std.Io.Dir.cwd().createDirPath(io, bin_dir);
    try std.Io.Dir.cwd().createDirPath(io, link_dir);

    const exe = try std.fs.path.join(arena, &.{ bin_dir, "metacodes" });
    const sibling = try std.fs.path.join(arena, &.{ link_dir, "metacodes" });
    const legacy = try std.fs.path.join(arena, &.{ link_dir, "metacode-legacy" });
    const alias = try std.fs.path.join(arena, &.{ link_dir, "metacode" });

    const body = try posixAliasBody(arena, exe, sibling, legacy);
    try std.testing.expectEqualStrings(exe, (try launcherTarget(arena, body)).?);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = alias, .data = body });
    const pfs = @import("platform").fs;
    _ = pfs.chmod((try arena.dupeZ(u8, alias)).ptr, 0o755);

    const probe_script =
        "#!/bin/sh\n" ++
        "printf 'LAUNCHER=%s\\n' \"$METACODES_LAUNCHER\"\n" ++
        "for a in \"$@\"; do printf 'ARG=%s\\n' \"$a\"; done\n" ++
        "exit 42\n";
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = exe, .data = probe_script });
    _ = pfs.chmod((try arena.dupeZ(u8, exe)).ptr, 0o755);

    const process = @import("platform").process;
    const alias_z = try arena.dupeZ(u8, alias);
    const shells = [_][]const u8{ "/bin/sh", "/bin/dash", "/usr/bin/dash", "/bin/busybox" };
    for (shells) |shell| {
        const shell_z = try arena.dupeZ(u8, shell);
        if (!pfs.exists(shell_z.ptr)) continue;
        const is_bb = std.mem.endsWith(u8, shell, "busybox");
        const argv_bb = [_]?[*:0]const u8{ shell_z.ptr, "sh", alias_z.ptr, "a b", "c'd", "$HOME", "中文", null };
        const argv_sh = [_]?[*:0]const u8{ shell_z.ptr, alias_z.ptr, "a b", "c'd", "$HOME", "中文", null };
        const res = try process.capture(if (is_bb) &argv_bb else &argv_sh, arena, .{ .timeout_ms = 30_000, .inherit_env = false });
        try std.testing.expectEqual(@as(i32, 42), res.exit_code);
        const expected = try std.fmt.allocPrint(arena, "LAUNCHER={s}\nARG=a b\nARG=c'd\nARG=$HOME\nARG=中文\n", .{sibling});
        try std.testing.expectEqualStrings(expected, res.stdout);
    }

    {
        const argv = [_]?[*:0]const u8{ alias_z.ptr, "uninstall", null };
        const res = try process.capture(&argv, arena, .{ .timeout_ms = 30_000, .inherit_env = false });
        try std.testing.expect(res.exit_code != 0);
        try std.testing.expectEqualStrings("", res.stdout);
        try std.testing.expect(std.mem.indexOf(u8, res.stderr, "metacodes uninstall") != null);
        try std.testing.expect(std.mem.indexOf(u8, res.stderr, "metacode-legacy") != null);
        try std.Io.Dir.cwd().access(io, exe, .{});
    }

    try std.Io.Dir.cwd().deleteFile(io, exe);
    {
        const argv = [_]?[*:0]const u8{ alias_z.ptr, "--version", null };
        const res = try process.capture(&argv, arena, .{ .timeout_ms = 30_000, .inherit_env = false });
        try std.testing.expect(res.exit_code != 0);
        try std.testing.expect(std.mem.indexOf(u8, res.stderr, "removed") != null);
    }

    const legacy_script =
        "#!/bin/sh\n" ++
        "printf 'LEGACY=%s\\n' \"$1\"\n" ++
        "exit 7\n";
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = legacy, .data = legacy_script });
    _ = pfs.chmod((try arena.dupeZ(u8, legacy)).ptr, 0o755);
    {
        const argv = [_]?[*:0]const u8{ alias_z.ptr, "hello", null };
        const res = try process.capture(&argv, arena, .{ .timeout_ms = 30_000, .inherit_env = false });
        try std.testing.expectEqual(@as(i32, 7), res.exit_code);
        try std.testing.expectEqualStrings("LEGACY=hello\n", res.stdout);
    }
    {
        const argv = [_]?[*:0]const u8{ alias_z.ptr, "uninstall", null };
        const res = try process.capture(&argv, arena, .{ .timeout_ms = 30_000, .inherit_env = false });
        try std.testing.expect(res.exit_code != 0);
        try std.testing.expectEqualStrings("", res.stdout);
        try std.testing.expect(std.mem.indexOf(u8, res.stderr, "metacodes uninstall") != null);
    }
}

test "windowsAliasBody uses npm cmd-shim form and safe uninstall check" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const body = try windowsAliasBody(arena);
    try std.testing.expect(isWindowsAlias(body));
    try std.testing.expect(!isWindowsLegacyAlias(body));
    try std.testing.expect(std.mem.indexOf(u8, body, "endlocal & goto #_undefined_# 2>NUL || @\"%~dp0metacodes.exe\" %*\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "if exist \"%~dp0metacode-legacy.cmd\" goto :legacy\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "endlocal & goto #_undefined_# 2>NUL || @\"%~dp0metacode-legacy.cmd\" %*\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "%~1") == null);
    try std.testing.expect(std.mem.indexOf(u8, body, "setlocal DisableDelayedExpansion\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "set _a=.%1.\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "setlocal EnableDelayedExpansion\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "metacodes uninstall") != null);

    const legacy_ascii = try windowsLegacyAliasBody(arena, "C:\\Users\\a\\AppData\\Local\\metacode\\metacode.exe");
    try std.testing.expect(isWindowsLegacyAlias(legacy_ascii));
    try std.testing.expect(!isWindowsAlias(legacy_ascii));
    try std.testing.expect(std.mem.indexOf(u8, legacy_ascii, "endlocal & goto #_undefined_# 2>NUL || @\"C:\\Users\\a\\AppData\\Local\\metacode\\metacode.exe\" %*\r\n") != null);

    const legacy_pct = try windowsLegacyAliasBody(arena, "D:\\100%\\metacode.exe");
    try std.testing.expect(std.mem.indexOf(u8, legacy_pct, "D:\\100%%\\metacode.exe") != null);

    const legacy_cjk = try windowsLegacyAliasBody(arena, "C:\\Users\\中文\\metacode.exe");
    try std.testing.expect(std.mem.indexOf(u8, legacy_cjk, "chcp 65001 >nul\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, legacy_cjk, "chcp %_cp% >nul\r\n") != null);
}

test "windowsAliasBody passes special arguments, keeps exit code, and blocks uninstall safely on Windows" {
    if (!is_windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    const bin_dir = try std.fs.path.join(arena, &.{ root, "bin" });
    try std.Io.Dir.cwd().createDirPath(io, bin_dir);

    const alias = try std.fs.path.join(arena, &.{ bin_dir, "metacode.cmd" });
    const body = try windowsAliasBody(arena);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = alias, .data = body });

    const process = @import("platform").process;
    const paths = @import("platform").paths;
    const system_root = (try paths.envUtf8(arena, "SystemRoot")) orelse "C:\\Windows";
    const cmd_exe = try std.fmt.allocPrintSentinel(arena, "{s}\\System32\\cmd.exe", .{std.mem.trimEnd(u8, system_root, "\\/")}, 0);
    const driver = try std.fs.path.join(arena, &.{ root, "run.cmd" });
    const driver_z = try arena.dupeZ(u8, driver);

    const runDriver = struct {
        fn call(a: std.mem.Allocator, io_ctx: std.Io, cmd: [*:0]const u8, drv: []const u8, drv_z: [*:0]const u8, script: []const u8) !process.Captured {
            try std.Io.Dir.cwd().writeFile(io_ctx, .{ .sub_path = drv, .data = script });
            const argv = [_]?[*:0]const u8{ cmd, "/d", "/c", drv_z, null };
            return try process.capture(&argv, a, .{ .timeout_ms = 30_000, .inherit_env = true });
        }
        fn pctEscape(a: std.mem.Allocator, s: []const u8) ![]const u8 {
            var buf: std.ArrayList(u8) = .empty;
            try appendWindowsPercentQuoted(a, &buf, s);
            return buf.items;
        }
    };

    const alias_q = try runDriver.pctEscape(arena, alias);
    const marker = try std.fs.path.join(arena, &.{ root, "injected.txt" });
    const marker_q = try runDriver.pctEscape(arena, marker);

    {
        const script = try std.fmt.allocPrint(arena, "@echo off\r\n\"{s}\" uninstall\r\n", .{alias_q});
        const res = try runDriver.call(arena, io, cmd_exe.ptr, driver, driver_z.ptr, script);
        try std.testing.expectEqual(@as(i32, 1), res.exit_code);
        try std.testing.expect(std.mem.indexOf(u8, res.stderr, "metacodes uninstall") != null);
    }

    {
        const script = try std.fmt.allocPrint(arena, "@echo off\r\n\"{s}\" \"u\"ninstall\r\n", .{alias_q});
        const res = try runDriver.call(arena, io, cmd_exe.ptr, driver, driver_z.ptr, script);
        try std.testing.expectEqual(@as(i32, 1), res.exit_code);
        try std.testing.expect(std.mem.indexOf(u8, res.stderr, "metacodes uninstall") != null);
    }

    {
        const script = try std.fmt.allocPrint(arena, "@echo off\r\n\"{s}\" \"a&echo PWNED>{s}\"\r\n", .{ alias_q, marker_q });
        const res = try runDriver.call(arena, io, cmd_exe.ptr, driver, driver_z.ptr, script);
        try std.testing.expectEqual(@as(i32, 127), res.exit_code);
        try std.testing.expect(std.mem.indexOf(u8, res.stderr, "removed") != null);
        try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, marker, .{}));
    }

    {
        const script = try std.fmt.allocPrint(arena, "@echo off\r\n\"{s}\" a\"b&echo PWNED>{s}\"\r\n", .{ alias_q, marker_q });
        const res = try runDriver.call(arena, io, cmd_exe.ptr, driver, driver_z.ptr, script);
        try std.testing.expectEqual(@as(i32, 127), res.exit_code);
        try std.testing.expect(std.mem.indexOf(u8, res.stderr, "removed") != null);
        try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, marker, .{}));
    }

    {
        const script = try std.fmt.allocPrint(arena, "@echo off\r\n\"{s}\" \"a\"\"&echo PWNED>{s}\"\r\n", .{ alias_q, marker_q });
        const res = try runDriver.call(arena, io, cmd_exe.ptr, driver, driver_z.ptr, script);
        try std.testing.expectEqual(@as(i32, 127), res.exit_code);
        try std.testing.expect(std.mem.indexOf(u8, res.stderr, "removed") != null);
        try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, marker, .{}));
    }

    {
        const script = try std.fmt.allocPrint(arena, "@echo off\r\n\"{s}\" --version\r\n", .{alias_q});
        const res = try runDriver.call(arena, io, cmd_exe.ptr, driver, driver_z.ptr, script);
        try std.testing.expectEqual(@as(i32, 127), res.exit_code);
        try std.testing.expect(std.mem.indexOf(u8, res.stderr, "removed") != null);
    }

    const exe_target = try std.fs.path.join(arena, &.{ bin_dir, "metacodes.exe" });
    const legacy_exe = try std.fs.path.join(arena, &.{ root, "legacy-probe.exe" });
    const ps_exe = try std.fmt.allocPrintSentinel(arena, "{s}\\System32\\WindowsPowerShell\\v1.0\\powershell.exe", .{std.mem.trimEnd(u8, system_root, "\\/")}, 0);
    const cs_path = try std.fs.path.join(arena, &.{ root, "probe.cs" });
    const cs_src =
        "using System;\n" ++
        "using System.IO;\n" ++
        "using System.Text;\n" ++
        "class P {\n" ++
        "  static int Main(string[] args) {\n" ++
        "    var outPath = Environment.GetEnvironmentVariable(\"MC_PROBE_OUT\");\n" ++
        "    File.WriteAllLines(outPath, args, new UTF8Encoding(false));\n" ++
        "    return 23;\n" ++
        "  }\n" ++
        "}\n";
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = cs_path, .data = cs_src });
    const compile_script = try std.fmt.allocPrintSentinel(
        arena,
        "Add-Type -Path '{s}' -OutputAssembly '{s}' -OutputType ConsoleApplication",
        .{ cs_path, legacy_exe },
        0,
    );
    const ps_argv = [_]?[*:0]const u8{ ps_exe.ptr, "-NoLogo", "-NoProfile", "-NonInteractive", "-Command", compile_script.ptr, null };
    const built = try process.capture(&ps_argv, arena, .{ .timeout_ms = 60_000, .inherit_env = true });
    if (built.exit_code != 0) return error.SkipZigTest;

    const legacy_cmd = try std.fs.path.join(arena, &.{ bin_dir, "metacode-legacy.cmd" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = legacy_cmd, .data = try windowsLegacyAliasBody(arena, legacy_exe) });
    const legacy_record = try std.fs.path.join(arena, &.{ root, "legacy-args.txt" });
    const legacy_record_q = try runDriver.pctEscape(arena, legacy_record);
    {
        const script = try std.fmt.allocPrint(
            arena,
            "@echo off\r\nchcp 65001 >nul\r\nset \"MC_PROBE_OUT={s}\"\r\n\"{s}\" \"from legacy\" \"a & b\"\r\n",
            .{ legacy_record_q, alias_q },
        );
        const res = try runDriver.call(arena, io, cmd_exe.ptr, driver, driver_z.ptr, script);
        try std.testing.expectEqual(@as(i32, 23), res.exit_code);
        const recorded = try std.Io.Dir.cwd().readFileAlloc(io, legacy_record, arena, .limited(64 << 10));
        try std.testing.expect(std.mem.indexOf(u8, recorded, "from legacy") != null);
        try std.testing.expect(std.mem.indexOf(u8, recorded, "a & b") != null);
    }
    {
        const script = try std.fmt.allocPrint(arena, "@echo off\r\n\"{s}\" uninstall\r\n", .{alias_q});
        const res = try runDriver.call(arena, io, cmd_exe.ptr, driver, driver_z.ptr, script);
        try std.testing.expectEqual(@as(i32, 1), res.exit_code);
        try std.testing.expect(std.mem.indexOf(u8, res.stderr, "metacodes uninstall") != null);
    }

    try std.Io.Dir.cwd().copyFile(legacy_exe, std.Io.Dir.cwd(), exe_target, io, .{});

    const record_path = try std.fs.path.join(arena, &.{ root, "args.txt" });
    const record_path_q = try runDriver.pctEscape(arena, record_path);
    const first_arg_cases = [_][]const u8{
        "你好 世界",
        "a & b",
        "100%!bang!",
        "a^b&c",
    };
    for (first_arg_cases) |arg1| {
        const arg1_q = try runDriver.pctEscape(arena, arg1);
        const script = try std.fmt.allocPrint(
            arena,
            "@echo off\r\nchcp 65001 >nul\r\nset \"MC_PROBE_OUT={s}\"\r\n\"{s}\" \"{s}\"\r\n",
            .{ record_path_q, alias_q, arg1_q },
        );
        const run_res = try runDriver.call(arena, io, cmd_exe.ptr, driver, driver_z.ptr, script);
        try std.testing.expectEqual(@as(i32, 23), run_res.exit_code);
        const recorded = try std.Io.Dir.cwd().readFileAlloc(io, record_path, arena, .limited(64 << 10));
        try std.testing.expectEqualStrings(arg1, std.mem.trimEnd(u8, recorded, "\r\n"));
    }

    {
        const script = try std.fmt.allocPrint(
            arena,
            "@echo off\r\nchcp 65001 >nul\r\nset \"MC_PROBE_OUT={s}\"\r\n\"{s}\" \"hello world\" \"say \\\"hi\\\"\" \"100%%!bang!\" \"a^b&c\" \"中文参数\" --flag=\"x&y\"\r\n",
            .{ record_path_q, alias_q },
        );
        const run_res = try runDriver.call(arena, io, cmd_exe.ptr, driver, driver_z.ptr, script);
        try std.testing.expectEqual(@as(i32, 23), run_res.exit_code);
        const recorded = try std.Io.Dir.cwd().readFileAlloc(io, record_path, arena, .limited(64 << 10));
        try std.testing.expect(std.mem.indexOf(u8, recorded, "hello world") != null);
        try std.testing.expect(std.mem.indexOf(u8, recorded, "say \"hi\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, recorded, "100%!bang!") != null);
        try std.testing.expect(std.mem.indexOf(u8, recorded, "a^b&c") != null);
        try std.testing.expect(std.mem.indexOf(u8, recorded, "中文参数") != null);
        try std.testing.expect(std.mem.indexOf(u8, recorded, "--flag=x&y") != null);
    }
}
