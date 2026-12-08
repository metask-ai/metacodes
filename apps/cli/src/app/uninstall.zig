const std = @import("std");
const builtin = @import("builtin");
const platform = @import("platform");
const install = @import("install.zig");
const update = @import("update.zig");
const state_root = @import("metacodes-base").util.state_root;

const is_windows = builtin.os.tag == .windows;
const process_scan = platform.process_scan;
const exe_name = if (is_windows) "metacodes.exe" else "metacodes";

pub const Options = struct {
    prefix: []const u8,
    executable: []const u8,
    launcher: ?[]const u8 = null,
    self_pid: ?process_scan.Pid = null,
    stop_wait_ms: u64 = 10_000,
};

pub const Outcome = struct {
    prefix: []const u8,
    kept_state_root: ?[]const u8,
    launcher: ?[]const u8,
    stopped_services: []const process_scan.Pid,
    removal: Removal,
};

pub const Removal = union(enum) {
    removed,
    after_exit: Cleanup,
};

pub const Cleanup = struct {
    files: []const []const u8,
    dirs: []const []const u8,
    log: []const u8,
};

const RelPath = []const []const u8;

const record_path: RelPath = blk: {
    var parts: []const []const u8 = &.{};
    var components = std.mem.tokenizeScalar(u8, state_root.manifest_relative_path, '/');
    while (components.next()) |part| parts = parts ++ &[_][]const u8{part};
    break :blk parts;
};
const held_until_exit: []const RelPath = if (is_windows) &.{ &.{ "bin", exe_name }, record_path } else &.{record_path};

pub fn run(arena: std.mem.Allocator, io: std.Io, options: Options, out: *std.Io.Writer) anyerror!Outcome {
    const log: update.Log = .{ .w = out, .label = "uninstall" };
    if (!std.fs.path.isAbsolute(options.prefix) or std.fs.path.dirname(options.prefix) == null) return error.UnsafePrefix;
    const expected_executable = try std.fs.path.join(arena, &.{ options.prefix, "bin", exe_name });
    if (!samePath(expected_executable, options.executable)) return error.NotAnInstall;
    const record = install.readRecord(arena, io, options.prefix) catch |err| return switch (err) {
        error.NoInstallRecord => error.NotAnInstall,
        error.InvalidInstallRecord => error.InvalidInstallRecord,
        else => err,
    };
    const self_pid: process_scan.Pid = options.self_pid orelse @intCast(platform.process.currentPid());
    try refuseSessions(arena, io, options.prefix, self_pid, log);

    const launcher = try ownedLauncher(arena, io, options.launcher, options.executable);
    if (options.launcher != null and launcher == null) {
        log.note("left {s} alone: it is not this install's launcher", .{options.launcher.?});
    }
    const recorded_root = if (std.fs.path.isAbsolute(record.state_root))
        try arena.dupe(u8, record.state_root)
    else
        try std.fs.path.join(arena, &.{ options.prefix, record.state_root });
    const kept_state_root: ?[]const u8 = if (!inside(options.prefix, recorded_root)) recorded_root else null;
    if (kept_state_root != null) {
        const previous = try std.fs.path.join(arena, &.{ options.prefix, "state" });
        if (try holdsEntries(arena, io, previous)) {
            log.note("previous state remains in {s}; move it outside the install prefix or back it up and remove the original before uninstalling", .{previous});
            return error.PreviousStateRemains;
        }
    }
    if (is_windows) try refuseCurrentDirectoryInside(options.prefix, log);

    const stopped = try update.stopServices(arena, io, options.prefix, self_pid, options.stop_wait_ms, log, "");
    if (stopped.len > 0) try refuseSessions(arena, io, options.prefix, self_pid, log);

    if (try removeExcept(arena, io, options.prefix, held_until_exit, log)) return error.RemovalIncomplete;
    const removal: Removal = if (is_windows) .{
        .after_exit = try scheduleCleanup(arena, io, self_pid, options.prefix, launcher, log),
    } else blk: {
        if (launcher) |path| {
            try std.Io.Dir.cwd().deleteFile(io, path);
            log.note("removed the launcher {s}", .{path});
        }
        try std.Io.Dir.cwd().deleteTree(io, options.prefix);
        log.note("removed {s}", .{options.prefix});
        break :blk .removed;
    };
    if (kept_state_root) |path| {
        log.note("kept the outside state root {s}", .{path});
    } else {
        log.note("removed the install's state root with it", .{});
    }
    return .{
        .prefix = options.prefix,
        .kept_state_root = kept_state_root,
        .launcher = launcher,
        .stopped_services = stopped,
        .removal = removal,
    };
}

fn refuseSessions(arena: std.mem.Allocator, io: std.Io, prefix: []const u8, self_pid: process_scan.Pid, log: update.Log) !void {
    const processes = process_scan.listUnder(arena, io, prefix) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => return error.ProcessScanFailed,
    };
    const classes = try update.classify(arena, processes, prefix, self_pid);
    if (classes.sessions.len == 0) return;
    log.note("these processes still run from {s}:", .{prefix});
    for (classes.sessions) |process| log.w.print("  pid {d}  {s}\n", .{ process.pid, process.exe }) catch {};
    log.note("end these sessions first; this install's TinyKG service is stopped by uninstall itself", .{});
    return error.ProcessesRunning;
}

fn refuseCurrentDirectoryInside(prefix: []const u8, log: update.Log) !void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd = platform.fs.getCwd(&buf) orelse return;
    if (!inside(prefix, cwd)) return;
    log.note("the current directory {s} is inside {s}, and Windows cannot remove a folder a program is in; change to another directory and run uninstall again", .{ cwd, prefix });
    return error.CurrentDirectoryInside;
}

fn removeExcept(arena: std.mem.Allocator, io: std.Io, dir_path: []const u8, kept: []const RelPath, log: update.Log) !bool {
    var names: std.ArrayList([]const u8) = .empty;
    {
        var dir = try std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true });
        defer dir.close(io);
        var iterator = dir.iterate();
        while (try iterator.next(io)) |entry| try names.append(arena, try arena.dupe(u8, entry.name));
    }
    var failed = false;
    for (names.items) |name| {
        const path = try std.fs.path.join(arena, &.{ dir_path, name });
        var below: std.ArrayList(RelPath) = .empty;
        var keep_entry = false;
        for (kept) |rel| {
            if (!sameName(rel[0], name)) continue;
            if (rel.len == 1) keep_entry = true else try below.append(arena, rel[1..]);
        }
        if (keep_entry) continue;
        const path_z = try arena.dupeZ(u8, path);
        if (below.items.len > 0 and !platform.fs.isSymlink(path_z.ptr)) {
            if (try removeExcept(arena, io, path, below.items, log)) failed = true;
            continue;
        }
        std.Io.Dir.cwd().deleteTree(io, path) catch |err| {
            log.note("could not remove {s}: {s}", .{ path, @errorName(err) });
            failed = true;
        };
    }
    return failed;
}

fn scheduleCleanup(arena: std.mem.Allocator, io: std.Io, self_pid: process_scan.Pid, prefix: []const u8, launcher: ?[]const u8, log: update.Log) !Cleanup {
    const cleanup = try cleanupPlan(arena, prefix, held_until_exit, launcher, platform.paths.tempDir(), self_pid);
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = cleanup.log, .data = try cleanupHeader(arena, self_pid, prefix, cleanup) }) catch |err| {
        log.note("could not write the cleanup record {s}: {s}", .{ cleanup.log, @errorName(err) });
        return error.CleanupNotStarted;
    };
    errdefer std.Io.Dir.cwd().deleteFile(io, cleanup.log) catch {};
    const argv = try cleanupArgv(arena, systemRoot(try platform.paths.environment(arena)), try cleanupScript(arena, self_pid, cleanup));
    const null_fd = platform.fs.open(platform.paths.null_device, .{ .ACCMODE = .WRONLY }, 0);
    if (null_fd < 0) return error.CleanupNotStarted;
    defer platform.fs.close(null_fd);
    platform.process.spawnService(argv, null_fd) catch |err| {
        log.note("could not start the cleanup process {s}: {s}", .{ std.mem.span(argv[0].?), @errorName(err) });
        return error.CleanupNotStarted;
    };
    log.note("removed {s} except what this process holds; a cleanup process removes the rest when it exits:", .{prefix});
    for (cleanup.files) |path| log.w.print("  {s}\n", .{path}) catch {};
    log.note("the cleanup records whether it finished in {s}", .{cleanup.log});
    return cleanup;
}

fn cleanupPlan(arena: std.mem.Allocator, prefix: []const u8, held: []const RelPath, launcher: ?[]const u8, temp_dir: []const u8, self_pid: process_scan.Pid) !Cleanup {
    var files: std.ArrayList([]const u8) = .empty;
    var dirs: std.ArrayList([]const u8) = .empty;
    for (held) |rel| {
        try files.append(arena, try joinRel(arena, prefix, rel));
        var depth = rel.len - 1;
        while (depth > 0) : (depth -= 1) {
            const dir = try joinRel(arena, prefix, rel[0..depth]);
            for (dirs.items) |known| {
                if (samePath(known, dir)) break;
            } else try dirs.append(arena, dir);
        }
    }
    std.mem.sort([]const u8, dirs.items, {}, deeperFirst);
    try dirs.append(arena, prefix);
    if (launcher) |path| try files.append(arena, path);
    return .{
        .files = files.items,
        .dirs = dirs.items,
        .log = try std.fmt.allocPrint(arena, "{s}{c}metacodes-uninstall-{d}.log", .{ std.mem.trimEnd(u8, temp_dir, "\\/"), std.fs.path.sep, self_pid }),
    };
}

fn deeperFirst(_: void, a: []const u8, b: []const u8) bool {
    return separators(a) > separators(b);
}

fn separators(path: []const u8) usize {
    return std.mem.count(u8, path, "/") + std.mem.count(u8, path, "\\");
}

fn joinRel(arena: std.mem.Allocator, prefix: []const u8, rel: RelPath) ![]const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    try parts.append(arena, prefix);
    try parts.appendSlice(arena, rel);
    return std.fs.path.join(arena, parts.items);
}

fn cleanupHeader(arena: std.mem.Allocator, self_pid: process_scan.Pid, prefix: []const u8, cleanup: Cleanup) ![]const u8 {
    var text: std.Io.Writer.Allocating = .init(arena);
    try text.writer.print("metacodes uninstall (pid {d}) removed {s} except these, which a cleanup process removes after it exits:\r\n", .{ self_pid, prefix });
    for (cleanup.files) |path| try text.writer.print("  {s}\r\n", .{path});
    for (cleanup.dirs) |path| try text.writer.print("  {s}\r\n", .{path});
    try text.writer.writeAll("The cleanup adds a line starting with \"removed\" or \"FAILED\". If neither follows, it did not finish: delete what is left by hand.\r\n");
    return text.written();
}

fn cleanupScript(arena: std.mem.Allocator, self_pid: process_scan.Pid, cleanup: Cleanup) ![]const u8 {
    var text: std.Io.Writer.Allocating = .init(arena);
    const w = &text.writer;
    try w.writeAll("$ErrorActionPreference = 'Stop'\n$ProgressPreference = 'SilentlyContinue'\n");
    try w.print("$log = {s}\n", .{try powershellLiteral(arena, cleanup.log)});
    try w.print("$files = {s}\n", .{try powershellArray(arena, cleanup.files)});
    try w.print("$dirs = {s}\n", .{try powershellArray(arena, cleanup.dirs)});
    try w.print("try {{ Wait-Process -Id {d} -Timeout 60 -ErrorAction SilentlyContinue }} catch {{}}\n", .{self_pid});
    try w.writeAll(
        \\$failure = 'none'
        \\$left = @()
        \\for ($attempt = 1; $attempt -le 60; $attempt++) {
        \\  try {
        \\    foreach ($file in $files) { if (Test-Path -LiteralPath $file) { Remove-Item -LiteralPath $file -Force } }
        \\    foreach ($dir in $dirs) {
        \\      if (Test-Path -LiteralPath $dir) {
        \\        if (@(Get-ChildItem -LiteralPath $dir -Force).Count -eq 0) { Remove-Item -LiteralPath $dir -Force } else { $failure = "$dir is not empty" }
        \\      }
        \\    }
        \\  } catch { $failure = "$_" }
        \\  $left = @(@($files + $dirs) | Where-Object { Test-Path -LiteralPath $_ })
        \\  if ($left.Count -eq 0) { break }
        \\  Start-Sleep -Milliseconds 500
        \\}
        \\if ($left.Count -eq 0) {
        \\  Add-Content -LiteralPath $log -Encoding UTF8 -Value ('removed ' + ($dirs[-1]))
        \\} else {
        \\  Add-Content -LiteralPath $log -Encoding UTF8 -Value ('FAILED: still there: ' + ($left -join '; ') + '. Last error: ' + $failure)
        \\}
        \\
    );
    return text.written();
}

fn cleanupArgv(arena: std.mem.Allocator, system_root: ?[]const u8, script: []const u8) ![]const ?[*:0]const u8 {
    const powershell: [:0]const u8 = if (system_root) |root|
        try std.fmt.allocPrintSentinel(arena, "{s}\\System32\\WindowsPowerShell\\v1.0\\powershell.exe", .{std.mem.trimEnd(u8, root, "\\/")}, 0)
    else
        "powershell.exe";
    const utf16 = try std.unicode.utf8ToUtf16LeAlloc(arena, script);
    const bytes = std.mem.sliceAsBytes(utf16);
    const encoded = try arena.allocSentinel(u8, std.base64.standard.Encoder.calcSize(bytes.len), 0);
    _ = std.base64.standard.Encoder.encode(encoded, bytes);
    const argv = try arena.alloc(?[*:0]const u8, 9);
    @memcpy(argv, &[_]?[*:0]const u8{ powershell.ptr, "-NoLogo", "-NoProfile", "-NonInteractive", "-OutputFormat", "Text", "-EncodedCommand", encoded.ptr, null });
    return argv;
}

fn systemRoot(environment: []const [:0]const u8) ?[]const u8 {
    for (environment) |entry| {
        const eq = std.mem.indexOfScalarPos(u8, entry, 1, '=') orelse continue;
        if (std.ascii.eqlIgnoreCase(entry[0..eq], "SystemRoot") and eq + 1 < entry.len) return entry[eq + 1 ..];
    }
    return null;
}

const powershell_quotes = [_][]const u8{ "'", "\u{2018}", "\u{2019}", "\u{201A}", "\u{201B}" };

fn powershellLiteral(arena: std.mem.Allocator, value: []const u8) ![]const u8 {
    var text: std.ArrayList(u8) = .empty;
    try text.append(arena, '\'');
    var i: usize = 0;
    outer: while (i < value.len) {
        for (powershell_quotes) |quote| {
            if (std.mem.startsWith(u8, value[i..], quote)) {
                try text.appendSlice(arena, quote);
                try text.appendSlice(arena, quote);
                i += quote.len;
                continue :outer;
            }
        }
        try text.append(arena, value[i]);
        i += 1;
    }
    try text.append(arena, '\'');
    return text.items;
}

fn powershellArray(arena: std.mem.Allocator, values: []const []const u8) ![]const u8 {
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(arena, "@(");
    for (values, 0..) |value, i| {
        if (i > 0) try text.appendSlice(arena, ", ");
        try text.appendSlice(arena, try powershellLiteral(arena, value));
    }
    try text.append(arena, ')');
    return text.items;
}

fn holdsEntries(arena: std.mem.Allocator, io: std.Io, path: []const u8) !bool {
    const path_z = try arena.dupeZ(u8, path);
    if (platform.fs.isSymlink(path_z.ptr)) return false;
    var dir = std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return false,
        else => return err,
    };
    defer dir.close(io);
    var iterator = dir.iterate();
    return try iterator.next(io) != null;
}

fn inside(prefix: []const u8, path: []const u8) bool {
    if (samePath(prefix, path)) return true;
    const stripped_prefix = stripVerbatim(prefix);
    const stripped_path = stripVerbatim(path);
    if (stripped_path.len <= stripped_prefix.len + 1) return false;
    if (!samePath(stripped_prefix, stripped_path[0..stripped_prefix.len])) return false;
    return stripped_path[stripped_prefix.len] == '/' or (is_windows and stripped_path[stripped_prefix.len] == '\\');
}

fn sameName(a: []const u8, b: []const u8) bool {
    return if (is_windows) std.ascii.eqlIgnoreCase(a, b) else std.mem.eql(u8, a, b);
}

fn samePath(a: []const u8, b: []const u8) bool {
    return sameName(stripVerbatim(a), stripVerbatim(b));
}

fn stripVerbatim(path: []const u8) []const u8 {
    return if (is_windows and std.mem.startsWith(u8, path, "\\\\?\\")) path[4..] else path;
}

fn ownedLauncher(arena: std.mem.Allocator, io: std.Io, candidate: ?[]const u8, executable: []const u8) !?[]const u8 {
    const path = candidate orelse return null;
    const path_z = try arena.dupeZ(u8, path);
    if (platform.fs.isSymlink(path_z.ptr)) return null;
    const body = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(64 << 10)) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    const target = (try install.launcherTarget(arena, body)) orelse return null;
    if (!samePath(target, executable)) return null;
    return path;
}

test "a PowerShell literal doubles every quote PowerShell ends a literal with and keeps the rest" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings("'C:\\Users\\A'' B\\mc'", try powershellLiteral(arena, "C:\\Users\\A' B\\mc"));
    try std.testing.expectEqualStrings("'C:\\Users\\O\u{2019}\u{2019}Brien \u{674E} \u{2018}\u{2018}x\u{201A}\u{201A}\u{201B}\u{201B}\\mc'", try powershellLiteral(arena, "C:\\Users\\O\u{2019}Brien \u{674E} \u{2018}x\u{201A}\u{201B}\\mc"));
    try std.testing.expectEqualStrings("@('a', 'b''c')", try powershellArray(arena, &.{ "a", "b'c" }));
}

test "the cleanup removes what this process holds, their folders deepest first, the prefix and the launcher" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const sep = std.fs.path.sep_str;
    const prefix = "C:" ++ sep ++ "Users" ++ sep ++ "O\u{2019}Brien \u{674E}" ++ sep ++ "mc";
    const held: []const RelPath = &.{ &.{ "bin", "metacodes.exe" }, record_path };
    const cleanup = try cleanupPlan(arena, prefix, held, "C:" ++ sep ++ "link" ++ sep ++ "metacodes.cmd", "C:" ++ sep ++ "Temp" ++ sep, 42);
    try std.testing.expectEqual(@as(usize, 3), cleanup.files.len);
    try std.testing.expectEqualStrings(prefix ++ sep ++ "bin" ++ sep ++ "metacodes.exe", cleanup.files[0]);
    try std.testing.expectEqualStrings(prefix ++ sep ++ "etc" ++ sep ++ "metacodes" ++ sep ++ "install.json", cleanup.files[1]);
    try std.testing.expectEqualStrings("C:" ++ sep ++ "link" ++ sep ++ "metacodes.cmd", cleanup.files[2]);
    try std.testing.expectEqual(@as(usize, 4), cleanup.dirs.len);
    try std.testing.expectEqualStrings(prefix ++ sep ++ "etc" ++ sep ++ "metacodes", cleanup.dirs[0]);
    for (cleanup.dirs[1..3]) |dir| {
        const bin = std.mem.eql(u8, dir, prefix ++ sep ++ "bin");
        try std.testing.expect(bin or std.mem.eql(u8, dir, prefix ++ sep ++ "etc"));
    }
    try std.testing.expectEqualStrings(prefix, cleanup.dirs[3]);
    try std.testing.expectEqualStrings("C:" ++ sep ++ "Temp" ++ sep ++ "metacodes-uninstall-42.log", cleanup.log);

    const script = try cleanupScript(arena, 42, cleanup);
    try std.testing.expect(std.mem.indexOf(u8, script, "Wait-Process -Id 42 -Timeout 60") != null);
    try std.testing.expect(std.mem.indexOf(u8, script, "$log = 'C:" ++ sep ++ "Temp" ++ sep ++ "metacodes-uninstall-42.log'\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, script, "$files = @('" ++ "C:" ++ sep ++ "Users" ++ sep ++ "O\u{2019}\u{2019}Brien \u{674E}" ++ sep ++ "mc" ++ sep ++ "bin" ++ sep ++ "metacodes.exe', ") != null);
    try std.testing.expect(std.mem.indexOf(u8, script, ", 'C:" ++ sep ++ "Users" ++ sep ++ "O\u{2019}\u{2019}Brien \u{674E}" ++ sep ++ "mc')\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, script, "Remove-Item -LiteralPath $file -Force") != null);
    try std.testing.expect(std.mem.indexOf(u8, script, "-Recurse") == null);
    try std.testing.expect(std.mem.indexOf(u8, script, "'FAILED: still there: '") != null);

    const header = try cleanupHeader(arena, 42, prefix, cleanup);
    for (cleanup.files) |path| try std.testing.expect(std.mem.indexOf(u8, header, path) != null);
    try std.testing.expect(std.mem.indexOf(u8, header, "\"FAILED\"") != null);
}

test "the cleanup runs the system PowerShell with the script encoded, so no path is reparsed on its command line" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const script = "Remove-Item -LiteralPath 'C:\\O\u{2019}\u{2019}Brien \u{674E}\\x \"y\"'\n";
    const argv = try cleanupArgv(arena, "C:\\Win Dir\\", script);
    try std.testing.expectEqual(@as(usize, 9), argv.len);
    try std.testing.expectEqual(@as(?[*:0]const u8, null), argv[8]);
    try std.testing.expectEqualStrings("C:\\Win Dir\\System32\\WindowsPowerShell\\v1.0\\powershell.exe", std.mem.span(argv[0].?));
    const encoded = std.mem.span(argv[7].?);
    const bytes = try arena.alloc(u8, try std.base64.standard.Decoder.calcSizeForSlice(encoded));
    try std.base64.standard.Decoder.decode(bytes, encoded);
    const units = try arena.alloc(u16, bytes.len / 2);
    for (units, 0..) |*unit, i| unit.* = std.mem.readInt(u16, bytes[2 * i ..][0..2], .little);
    try std.testing.expectEqualStrings(script, try std.unicode.utf16LeToUtf8Alloc(arena, units));

    const cmdline = try platform.process.buildWindowsCmdline(arena, argv);
    try std.testing.expectEqualStrings(
        try std.fmt.allocPrint(arena, "\"C:\\Win Dir\\System32\\WindowsPowerShell\\v1.0\\powershell.exe\" -NoLogo -NoProfile -NonInteractive -OutputFormat Text -EncodedCommand {s}", .{encoded}),
        try std.unicode.utf16LeToUtf8Alloc(arena, cmdline),
    );

    try std.testing.expectEqualStrings("powershell.exe", std.mem.span((try cleanupArgv(arena, null, script))[0].?));
    try std.testing.expectEqualStrings("D:\\W", systemRoot(&.{ "=C:=C:\\x", "SYSTEMROOTX=no", "systemroot=D:\\W" }).?);
    try std.testing.expectEqual(@as(?[]const u8, null), systemRoot(&.{"SystemRoot="}));
}
