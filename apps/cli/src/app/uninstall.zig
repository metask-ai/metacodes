const std = @import("std");
const builtin = @import("builtin");
const platform = @import("platform");
const install = @import("install.zig");

const is_windows = builtin.os.tag == .windows;
const process_scan = platform.process_scan;

pub const Options = struct {
    prefix: []const u8,
    executable: []const u8,
    launcher: ?[]const u8 = null,
    self_pid: ?process_scan.Pid = null,
};

pub const Outcome = struct {
    prefix: []const u8,
    kept_state_root: ?[]const u8,
    launcher: ?[]const u8,
    scheduled: bool,
};

pub fn run(arena: std.mem.Allocator, io: std.Io, options: Options, log: *std.Io.Writer) !Outcome {
    if (!std.fs.path.isAbsolute(options.prefix) or std.fs.path.dirname(options.prefix) == null) return error.UnsafePrefix;
    const expected_executable = try std.fs.path.join(arena, &.{ options.prefix, "bin", if (is_windows) "metacodes.exe" else "metacodes" });
    if (!samePath(expected_executable, options.executable)) return error.NotAnInstall;
    const record = install.readRecord(arena, io, options.prefix) catch |err| return switch (err) {
        error.NoInstallRecord => error.NotAnInstall,
        error.InvalidInstallRecord => error.InvalidInstallRecord,
        else => err,
    };
    const self_pid: process_scan.Pid = options.self_pid orelse @intCast(platform.process.currentPid());
    const processes = process_scan.listUnder(arena, io, options.prefix) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => return error.ProcessScanFailed,
    };
    var running: std.ArrayList(process_scan.Process) = .empty;
    for (processes) |process| {
        if (process.pid != self_pid) try running.append(arena, process);
    }
    if (running.items.len > 0) {
        try log.print("uninstall: these processes still run from {s}:\n", .{options.prefix});
        for (running.items) |process| try log.print("  pid {d}  {s}\n", .{ process.pid, process.exe });
        try log.writeAll("uninstall: stop them first, including kgd and open sessions\n");
        return error.ProcessesRunning;
    }

    const launcher = try ownedLauncher(arena, io, options.launcher, options.executable);
    if (options.launcher != null and launcher == null) {
        try log.print("uninstall: left {s} alone: it is not this install's launcher\n", .{options.launcher.?});
    }
    const recorded_root = if (std.fs.path.isAbsolute(record.state_root))
        try arena.dupe(u8, record.state_root)
    else
        try std.fs.path.join(arena, &.{ options.prefix, record.state_root });
    const kept_state_root: ?[]const u8 = if (!inside(options.prefix, recorded_root)) recorded_root else null;
    if (kept_state_root != null) {
        const previous = try std.fs.path.join(arena, &.{ options.prefix, "state" });
        if (try holdsEntries(arena, io, previous)) {
            try log.print("uninstall: previous state remains in {s}; move it outside the install prefix or back it up and remove the original before uninstalling\n", .{previous});
            return error.PreviousStateRemains;
        }
    }
    const outcome: Outcome = .{
        .prefix = options.prefix,
        .kept_state_root = kept_state_root,
        .launcher = launcher,
        .scheduled = is_windows,
    };
    if (is_windows) {
        try scheduleWindowsCleanup(arena, self_pid, options.prefix, launcher);
        try log.print("uninstall: removal of {s} starts when this process exits\n", .{options.prefix});
    } else {
        if (launcher) |path| {
            try std.Io.Dir.cwd().deleteFile(io, path);
            try log.print("uninstall: removed the launcher {s}\n", .{path});
        }
        try std.Io.Dir.cwd().deleteTree(io, options.prefix);
        try log.print("uninstall: removed {s}\n", .{options.prefix});
    }
    if (kept_state_root) |path| {
        try log.print("uninstall: kept the outside state root {s}\n", .{path});
    } else {
        try log.writeAll("uninstall: removed the install's state root with it\n");
    }
    return outcome;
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

fn samePath(a: []const u8, b: []const u8) bool {
    const stripped_a = stripVerbatim(a);
    const stripped_b = stripVerbatim(b);
    return if (is_windows) std.ascii.eqlIgnoreCase(stripped_a, stripped_b) else std.mem.eql(u8, stripped_a, stripped_b);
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

fn scheduleWindowsCleanup(arena: std.mem.Allocator, self_pid: process_scan.Pid, prefix: []const u8, launcher: ?[]const u8) !void {
    if (!is_windows) return;
    const command = try windowsCleanupCommand(arena, self_pid, prefix, launcher);
    const command_z = try arena.dupeZ(u8, command);
    const argv = [_]?[*:0]const u8{
        "powershell.exe",
        "-NoLogo",
        "-NoProfile",
        "-NonInteractive",
        "-Command",
        command_z.ptr,
        null,
    };
    try platform.process.spawnDetached(&argv, true);
}

fn windowsCleanupCommand(arena: std.mem.Allocator, self_pid: process_scan.Pid, prefix: []const u8, launcher: ?[]const u8) ![]const u8 {
    const prefix_literal = try powershellLiteral(arena, prefix);
    const remove_launcher = if (launcher) |path|
        try std.fmt.allocPrint(arena, " Remove-Item -LiteralPath {s} -Force -ErrorAction Stop;", .{try powershellLiteral(arena, path)})
    else
        "";
    return std.fmt.allocPrint(
        arena,
        "Wait-Process -Id {d} -ErrorAction SilentlyContinue; Remove-Item -LiteralPath {s} -Recurse -Force -ErrorAction Stop;{s}",
        .{ self_pid, prefix_literal, remove_launcher },
    );
}

fn powershellLiteral(arena: std.mem.Allocator, value: []const u8) ![]const u8 {
    const escaped = try std.mem.replaceOwned(u8, arena, value, "'", "''");
    return std.fmt.allocPrint(arena, "'{s}'", .{escaped});
}

test "windows cleanup waits for the CLI and quotes literal paths" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const command = try windowsCleanupCommand(arena_state.allocator(), 42, "C:\\Users\\A' B\\mc", "C:\\Users\\A' B\\bin\\metacodes.cmd");
    try std.testing.expectEqualStrings(
        "Wait-Process -Id 42 -ErrorAction SilentlyContinue; Remove-Item -LiteralPath 'C:\\Users\\A'' B\\mc' -Recurse -Force -ErrorAction Stop; Remove-Item -LiteralPath 'C:\\Users\\A'' B\\bin\\metacodes.cmd' -Force -ErrorAction Stop;",
        command,
    );
}
