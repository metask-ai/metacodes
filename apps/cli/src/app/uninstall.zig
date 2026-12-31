const std = @import("std");
const builtin = @import("builtin");
const platform = @import("platform");
const install = @import("install.zig");
const metacode_alias = @import("metacode_alias.zig");
const update = @import("update.zig");
const state_root = @import("metacodes-base").util.state_root;
const product_executable = @import("metacodes-base").util.product_executable;
const rules_layout = @import("metacodes-base").util.project_rules_layout;

const is_windows = builtin.os.tag == .windows;
const process_scan = platform.process_scan;
const exe_name = if (is_windows) "metacodes.exe" else "metacodes";

pub const Options = struct {
    prefix: []const u8,
    executable: []const u8,
    launcher: ?[]const u8 = null,
    home: ?[]const u8 = null,
    metacode_data_dir: ?[]const u8 = null,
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
    required: []const []const u8,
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
    const shared_homes = try defaultSharedHomes(arena, log);
    return runWithSharedHomes(arena, io, options, shared_homes, out);
}

fn defaultSharedHomes(arena: std.mem.Allocator, log: update.Log) ![]const []const u8 {
    return collectSharedHomes(arena, platform.paths.metaskHomeEnv(), platform.paths.homeDir(), is_windows, log);
}

fn isAbsoluteForStyle(path: []const u8, windows_style: bool) bool {
    if (windows_style == is_windows) return std.fs.path.isAbsolute(path);
    if (windows_style) {
        if (path.len >= 3 and std.ascii.isAlphabetic(path[0]) and path[1] == ':' and (path[2] == '\\' or path[2] == '/')) return true;
        return path.len >= 2 and ((path[0] == '\\' and path[1] == '\\') or (path[0] == '/' and path[1] == '/'));
    }
    return path.len >= 1 and path[0] == '/';
}

fn collectSharedHomes(
    arena: std.mem.Allocator,
    metask_home_opt: ?[]const u8,
    home_opt: ?[]const u8,
    windows_style: bool,
    log: update.Log,
) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    if (metask_home_opt) |metask_home| {
        if (metask_home.len > 0) {
            if (platform.fs.win32VerbatimForm(metask_home) == .unsupported) {
                log.note("refused to uninstall: METASK_HOME ({s}) is an unsupported verbatim path and cannot be verified safely", .{metask_home});
                return error.ContainsSharedSessions;
            }
            const stripped = try stripVerbatimNormalizedStrict(arena, metask_home, windows_style);
            if (!isAbsoluteForStyle(stripped, windows_style)) {
                log.note("refused to uninstall: METASK_HOME ({s}) is not a valid absolute path and cannot be verified safely", .{metask_home});
                return error.ContainsSharedSessions;
            }
            try list.append(arena, try arena.dupe(u8, metask_home));
        }
    }
    if (home_opt) |home| {
        if (home.len > 0) {
            try list.append(arena, try std.fs.path.join(arena, &.{ home, ".metask" }));
        }
    }
    return list.items;
}

fn runWithSharedHomes(
    arena: std.mem.Allocator,
    io: std.Io,
    options: Options,
    shared_homes: []const []const u8,
    out: *std.Io.Writer,
) anyerror!Outcome {
    const log: update.Log = .{ .w = out, .label = "uninstall" };
    if (!std.fs.path.isAbsolute(options.prefix) or std.fs.path.dirname(options.prefix) == null) return error.UnsafePrefix;
    const expected_executable = try std.fs.path.join(arena, &.{ options.prefix, "bin", exe_name });
    if (!samePath(expected_executable, options.executable)) return error.NotAnInstall;
    const record = install.readRecord(arena, io, options.prefix) catch |err| return switch (err) {
        error.NoInstallRecord => error.NotAnInstall,
        error.InvalidInstallRecord => error.InvalidInstallRecord,
        else => err,
    };
    const overlaps_prefix = overlapsSharedMetask(arena, options.prefix, shared_homes) catch |err| switch (err) {
        error.ContainsSharedSessions => {
            log.note("refused to uninstall {s}: could not safely verify overlap with the shared metask directory", .{options.prefix});
            return error.ContainsSharedSessions;
        },
        else => return err,
    };
    if (overlaps_prefix) {
        log.note("refused to uninstall {s}: it overlaps the shared metask directory", .{options.prefix});
        return error.ContainsSharedSessions;
    }
    const self_pid: process_scan.Pid = options.self_pid orelse @intCast(platform.process.currentPid());
    try refuseSessions(arena, io, options.prefix, self_pid, log);

    const launcher = try ownedLauncher(arena, io, options.launcher, options.executable);
    if (options.launcher != null and launcher == null) {
        log.note("left {s} alone: it is not this install's launcher", .{options.launcher.?});
    }
    const state = try classifyStateRoot(arena, options.prefix, record.state_root);
    const recorded_root = switch (state) {
        inline else => |path| path,
    };
    var kept_state_root: ?[]const u8 = switch (state) {
        .inside => null,
        .outside => |path| path,
    };
    var kept_shared_metask = false;
    if (kept_state_root == null) {
        if (try guardInsideStateRoot(arena, recorded_root, shared_homes, log)) |kept| {
            kept_state_root = kept;
            kept_shared_metask = true;
        }
    }
    if (kept_state_root != null) {
        const previous = try std.fs.path.join(arena, &.{ options.prefix, "state" });
        if (try holdsEntries(arena, io, previous)) {
            log.note("previous state remains in {s}; move it outside the install prefix or back it up and remove the original before uninstalling", .{previous});
            return error.PreviousStateRemains;
        }
    }
    if (is_windows) try refuseCurrentDirectoryInside(options.prefix, log);
    for (held_until_exit) |rel| {
        if (try linkedAncestor(arena, options.prefix, try joinRel(arena, options.prefix, rel), false)) |link| {
            log.note("{s} is a link to elsewhere, so this install's own files cannot be told apart from others; nothing was removed", .{link});
            return error.LinkInInstall;
        }
    }
    const owned = try ownedPaths(arena, io, options.prefix, if (kept_state_root == null) recorded_root else null, log);

    const stopped = try update.stopServices(arena, io, options.prefix, self_pid, options.stop_wait_ms, log, "");
    if (stopped.len > 0) try refuseSessions(arena, io, options.prefix, self_pid, log);

    if (!is_windows) {
        if (launcher) |path| {
            try std.Io.Dir.cwd().deleteFile(io, path);
            log.note("removed the launcher {s}", .{path});
        }
        metacode_alias.removeAndRestorePosix(arena, io, .{
            .prefix = options.prefix,
            .executable = options.executable,
            .launcher = launcher orelse options.launcher,
            .home = options.home,
            .metacode_data_dir = options.metacode_data_dir,
            .log_prefix = "uninstall",
        }, out);
    }
    if (try removeOwned(arena, io, options.prefix, owned, log) or owned.kept_unchecked) return error.RemovalIncomplete;
    const foreign = try foreignEntries(arena, io, options.prefix, held_until_exit);
    if (foreign.len > 0) {
        log.note("left these in {s}: the installer did not put them there", .{options.prefix});
        for (foreign) |path| log.w.print("  {s}\n", .{path}) catch {};
    }
    const removal: Removal = if (is_windows) .{
        .after_exit = try scheduleCleanup(arena, io, self_pid, options.prefix, launcher, foreign.len == 0, shared_homes, log),
    } else blk: {
        for (held_until_exit) |rel| try std.Io.Dir.cwd().deleteFile(io, try joinRel(arena, options.prefix, rel));
        try pruneDirs(arena, io, options.prefix, try ancestorDirs(arena, options.prefix, held_until_exit));
        if (foreign.len == 0) {
            try std.Io.Dir.cwd().deleteDir(io, options.prefix);
            log.note("removed {s}", .{options.prefix});
        } else {
            log.note("removed this install's files from {s} and kept the folder", .{options.prefix});
        }
        break :blk .removed;
    };
    logKeptStateRoot(log, kept_state_root, kept_shared_metask, owned.kept_rules);
    if (kept_state_root) |root| logSharedLean(arena, io, root, log);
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

const Owned = struct {
    files: []const []const u8,
    trees: []const []const u8,
    dirs: []const []const u8,
    kept_unchecked: bool = false,
    kept_rules: bool = false,
};

fn ownedPaths(arena: std.mem.Allocator, io: std.Io, prefix: []const u8, inside_state_root: ?[]const u8, log: update.Log) !Owned {
    const manifest = install.readInstalledUnitManifest(arena, io, prefix) catch |err| {
        log.note("cannot read {s}{c}manifest.json ({s}), so which files the installer put in {s} is unknown", .{ prefix, std.fs.path.sep, @errorName(err), prefix });
        return error.InstallFilesUnknown;
    };
    var files: std.ArrayList([]const u8) = .empty;
    var trees: std.ArrayList([]const u8) = .empty;
    var anchors: std.ArrayList([]const u8) = .empty;
    for (manifest.files) |file| try files.append(arena, try joinListed(arena, prefix, &.{}, file.path, log));
    try files.append(arena, try joinRel(arena, prefix, &.{"manifest.json"}));
    try files.append(arena, try joinRel(arena, prefix, record_path));
    const sdk_rel: RelPath = &.{ "sdk", "agentcore" };
    const sdk_root = try joinRel(arena, prefix, sdk_rel);
    if (std.Io.Dir.cwd().access(io, try std.fs.path.join(arena, &.{ sdk_root, "manifest.json" }), .{})) {
        const sdk = install.readSdkManifest(arena, io, sdk_root) catch |err| {
            log.note("cannot read {s}{c}manifest.json ({s}), so which SDK files the installer put there is unknown", .{ sdk_root, std.fs.path.sep, @errorName(err) });
            return error.InstallFilesUnknown;
        };
        for (sdk.files) |file| try files.append(arena, try joinListed(arena, prefix, sdk_rel, file.path, log));
        try files.append(arena, try joinRel(arena, prefix, &.{ "sdk", "agentcore", "manifest.json" }));
    } else |_| {}
    try trees.append(arena, try joinRel(arena, prefix, &.{".update"}));
    try appendLeanPaths(arena, io, prefix, &files, &trees);
    if (is_windows) {
        try files.appendSlice(arena, try metacode_alias.ownedWindowsAliases(arena, io, prefix));
    }
    var kept_unchecked = false;
    var kept_rules = false;
    if (inside_state_root) |root| {
        if (!samePath(root, prefix)) kept_unchecked = try appendStateRoot(arena, io, root, &files, &trees, &kept_rules, log);
    }
    try anchors.append(arena, try joinRel(arena, prefix, &.{ "state", "x" }));
    try anchors.appendSlice(arena, files.items);
    try anchors.appendSlice(arena, trees.items);
    return .{ .files = files.items, .trees = trees.items, .dirs = try ancestorsOf(arena, prefix, anchors.items), .kept_unchecked = kept_unchecked, .kept_rules = kept_rules };
}

const lean_kernel_name = if (is_windows) "metacodes-lean-kernel.exe" else "metacodes-lean-kernel";

fn appendLeanPaths(arena: std.mem.Allocator, io: std.Io, prefix: []const u8, files: *std.ArrayList([]const u8), trees: *std.ArrayList([]const u8)) !void {
    for ([_][]const u8{ lean_kernel_name, lean_kernel_name ++ ".provenance.json", lean_kernel_name ++ ".build-receipt.json", "install.lock" }) |name| {
        try files.append(arena, try joinRel(arena, prefix, &.{ "libexec", "metacodes", name }));
    }
    for ([_][]const u8{ "staging", "downloads" }) |name| try trees.append(arena, try joinRel(arena, prefix, &.{ "libexec", "metacodes", name }));
    try appendLeftovers(arena, io, prefix, &.{ "libexec", "metacodes" }, files, trees);
    try appendLeftovers(arena, io, prefix, &.{"bin"}, files, trees);
}

fn appendLeftovers(arena: std.mem.Allocator, io: std.Io, prefix: []const u8, rel: RelPath, files: *std.ArrayList([]const u8), trees: *std.ArrayList([]const u8)) !void {
    const dir_path = try joinRel(arena, prefix, rel);
    var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        const in_libexec = rel.len == 2;
        const leftover = if (in_libexec)
            std.mem.startsWith(u8, entry.name, "retired-") or std.mem.startsWith(u8, entry.name, ".tmp-lean-") or (entry.kind != .directory and std.mem.endsWith(u8, entry.name, ".old"))
        else
            entry.kind != .directory and product_executable.isOldExecutableName(entry.name);
        if (!leftover) continue;
        const path = try std.fs.path.join(arena, &.{ dir_path, entry.name });
        try (if (entry.kind == .directory) trees else files).append(arena, path);
    }
}

fn isAbsent(err: anyerror) bool {
    return err == error.FileNotFound or err == error.NotDir;
}

fn keepUnchecked(log: update.Log, path: []const u8, err: anyerror) void {
    log.note("kept {s}: it could not be checked for project rules ({s}); remove it yourself once you have checked it", .{ path, @errorName(err) });
}

fn appendStateRoot(arena: std.mem.Allocator, io: std.Io, root: []const u8, files: *std.ArrayList([]const u8), trees: *std.ArrayList([]const u8), kept_rules: *bool, log: update.Log) !bool {
    const projects = try std.fs.path.join(arena, &.{ root, rules_layout.projects_dir });
    var kept: std.ArrayList([]const u8) = .empty;
    var unchecked = false;
    var removable: std.ArrayList([]const u8) = .empty;
    var removable_dirs: std.ArrayList([]const u8) = .empty;
    if (std.Io.Dir.cwd().openDir(io, projects, .{ .iterate = true })) |opened| {
        var projects_dir = opened;
        defer projects_dir.close(io);
        var it = projects_dir.iterate();
        while (it.next(io) catch |err| {
            keepUnchecked(log, root, err);
            return true;
        }) |entry| {
            const project = try std.fs.path.join(arena, &.{ projects, entry.name });
            if (entry.kind != .directory) {
                try removable.append(arena, project);
                continue;
            }
            const rules = try std.fs.path.join(arena, &.{ project, rules_layout.rules_dir });
            std.Io.Dir.cwd().access(io, rules, .{}) catch |err| {
                if (isAbsent(err)) {
                    try removable_dirs.append(arena, project);
                } else {
                    keepUnchecked(log, project, err);
                    unchecked = true;
                }
                continue;
            };
            var project_dir = std.Io.Dir.cwd().openDir(io, project, .{ .iterate = true }) catch |err| {
                keepUnchecked(log, project, err);
                unchecked = true;
                continue;
            };
            defer project_dir.close(io);
            var project_items: std.ArrayList([]const u8) = .empty;
            var project_dirs: std.ArrayList([]const u8) = .empty;
            var inner = project_dir.iterate();
            var listed = true;
            while (true) {
                const item = inner.next(io) catch |err| {
                    keepUnchecked(log, project, err);
                    listed = false;
                    break;
                } orelse break;
                if (sameName(item.name, rules_layout.rules_dir)) continue;
                const path = try std.fs.path.join(arena, &.{ project, item.name });
                try (if (item.kind == .directory) &project_dirs else &project_items).append(arena, path);
            }
            if (!listed) {
                unchecked = true;
                continue;
            }
            try kept.append(arena, rules);
            try removable.appendSlice(arena, project_items.items);
            try removable_dirs.appendSlice(arena, project_dirs.items);
        }
    } else |err| {
        if (!isAbsent(err)) {
            keepUnchecked(log, root, err);
            return true;
        }
    }
    if (kept.items.len == 0 and !unchecked) {
        try trees.append(arena, root);
        return false;
    }
    var dir = std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch |err| {
        keepUnchecked(log, root, err);
        return true;
    };
    defer dir.close(io);
    var root_items: std.ArrayList([]const u8) = .empty;
    var root_dirs: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (it.next(io) catch |err| {
        keepUnchecked(log, root, err);
        return true;
    }) |entry| {
        if (sameName(entry.name, rules_layout.projects_dir)) continue;
        const path = try std.fs.path.join(arena, &.{ root, entry.name });
        try (if (entry.kind == .directory) &root_dirs else &root_items).append(arena, path);
    }
    try files.appendSlice(arena, root_items.items);
    try trees.appendSlice(arena, root_dirs.items);
    try files.appendSlice(arena, removable.items);
    try trees.appendSlice(arena, removable_dirs.items);
    for (kept.items) |rules| log.note("kept {s}: your project rules and their evidence", .{rules});
    kept_rules.* = kept.items.len > 0;
    return unchecked;
}

fn joinListed(arena: std.mem.Allocator, prefix: []const u8, base: RelPath, listed: []const u8, log: update.Log) ![]const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    try parts.appendSlice(arena, base);
    var components = std.mem.tokenizeAny(u8, listed, "/\\");
    while (components.next()) |part| {
        if (std.mem.eql(u8, part, "..") or std.mem.eql(u8, part, ".")) {
            log.note("the manifest lists {s}, which is not a path inside the install", .{listed});
            return error.InstallFilesUnknown;
        }
        try parts.append(arena, part);
    }
    if (listed.len == 0 or std.fs.path.isAbsolute(listed) or parts.items.len == base.len or (listed.len > 1 and listed[1] == ':')) {
        log.note("the manifest lists {s}, which is not a path inside the install", .{listed});
        return error.InstallFilesUnknown;
    }
    return joinRel(arena, prefix, parts.items);
}

fn ancestorsOf(arena: std.mem.Allocator, prefix: []const u8, paths: []const []const u8) ![]const []const u8 {
    var dirs: std.ArrayList([]const u8) = .empty;
    for (paths) |path| {
        var current = std.fs.path.dirname(path);
        while (current) |dir| : (current = std.fs.path.dirname(dir)) {
            if (!inside(prefix, dir) or samePath(prefix, dir)) break;
            for (dirs.items) |known| {
                if (samePath(known, dir)) break;
            } else try dirs.append(arena, dir);
        }
    }
    std.mem.sort([]const u8, dirs.items, {}, deeperFirst);
    return dirs.items;
}

fn ancestorDirs(arena: std.mem.Allocator, prefix: []const u8, held: []const RelPath) ![]const []const u8 {
    var paths: std.ArrayList([]const u8) = .empty;
    for (held) |rel| try paths.append(arena, try joinRel(arena, prefix, rel));
    return ancestorsOf(arena, prefix, paths.items);
}

fn isHeld(arena: std.mem.Allocator, prefix: []const u8, path: []const u8) !bool {
    for (held_until_exit) |rel| {
        if (samePath(try joinRel(arena, prefix, rel), path)) return true;
    }
    return false;
}

fn removeOwned(arena: std.mem.Allocator, io: std.Io, prefix: []const u8, owned: Owned, log: update.Log) !bool {
    var failed = false;
    for (owned.files) |path| {
        if (try isHeld(arena, prefix, path)) continue;
        if (try keptBehindLink(arena, prefix, path, false, log)) continue;
        std.Io.Dir.cwd().deleteFile(io, path) catch |err| switch (err) {
            error.FileNotFound => {},
            else => {
                log.note("could not remove {s}: {s}", .{ path, @errorName(err) });
                failed = true;
            },
        };
    }
    for (owned.trees) |path| {
        if (try keptBehindLink(arena, prefix, path, true, log)) continue;
        std.Io.Dir.cwd().deleteTree(io, path) catch |err| {
            log.note("could not remove {s}: {s}", .{ path, @errorName(err) });
            failed = true;
        };
    }
    try pruneDirs(arena, io, prefix, owned.dirs);
    return failed;
}

fn keptBehindLink(arena: std.mem.Allocator, prefix: []const u8, path: []const u8, include_self: bool, log: update.Log) !bool {
    const link = (try linkedAncestor(arena, prefix, path, include_self)) orelse return false;
    log.note("kept {s}: {s} is a link to elsewhere", .{ path, link });
    return true;
}

fn pruneDirs(arena: std.mem.Allocator, io: std.Io, prefix: []const u8, dirs: []const []const u8) !void {
    for (dirs) |dir| {
        if (try linkedAncestor(arena, prefix, dir, true) != null) continue;
        std.Io.Dir.cwd().deleteDir(io, dir) catch {};
    }
}

fn linkedAncestor(arena: std.mem.Allocator, prefix: []const u8, path: []const u8, include_self: bool) !?[]const u8 {
    const base = stripVerbatim(prefix);
    const target = stripVerbatim(path);
    if (!inside(base, target) or samePath(base, target)) return null;
    var parts: std.ArrayList([]const u8) = .empty;
    var components = std.mem.tokenizeAny(u8, target[base.len..], "/\\");
    while (components.next()) |part| try parts.append(arena, part);
    const checked = if (include_self) parts.items.len else parts.items.len - 1;
    var depth: usize = 1;
    while (depth <= checked) : (depth += 1) {
        const current = try joinRel(arena, prefix, parts.items[0..depth]);
        if (platform.fs.isSymlink((try arena.dupeZ(u8, current)).ptr)) return current;
    }
    return null;
}

const StateRoot = union(enum) {
    inside: []const u8,
    outside: []const u8,
};

fn classifyStateRoot(arena: std.mem.Allocator, prefix: []const u8, recorded: []const u8) !StateRoot {
    const base = try std.fs.path.resolve(arena, &.{stripVerbatim(prefix)});
    const root = if (std.fs.path.isAbsolute(recorded))
        try std.fs.path.resolve(arena, &.{stripVerbatim(recorded)})
    else
        try std.fs.path.resolve(arena, &.{ base, recorded });
    if (inside(base, root) and !samePath(base, root)) {
        return .{ .inside = try std.fs.path.join(arena, &.{ prefix, root[base.len + 1 ..] }) };
    }
    return .{ .outside = root };
}

fn foreignEntries(arena: std.mem.Allocator, io: std.Io, dir_path: []const u8, held: []const RelPath) ![]const []const u8 {
    var found: std.ArrayList([]const u8) = .empty;
    try collectForeign(arena, io, dir_path, held, &found);
    return found.items;
}

fn collectForeign(arena: std.mem.Allocator, io: std.Io, dir_path: []const u8, held: []const RelPath, found: *std.ArrayList([]const u8)) !void {
    var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer dir.close(io);
    var iterator = dir.iterate();
    while (try iterator.next(io)) |entry| {
        const path = try std.fs.path.join(arena, &.{ dir_path, entry.name });
        var below: std.ArrayList(RelPath) = .empty;
        var is_held = false;
        for (held) |rel| {
            if (!sameName(rel[0], entry.name)) continue;
            if (rel.len == 1) is_held = true else try below.append(arena, rel[1..]);
        }
        if (is_held) continue;
        if (below.items.len > 0 and entry.kind == .directory) {
            try collectForeign(arena, io, path, below.items, found);
            continue;
        }
        try found.append(arena, path);
    }
}

fn scheduleCleanup(arena: std.mem.Allocator, io: std.Io, self_pid: process_scan.Pid, prefix: []const u8, launcher: ?[]const u8, prefix_emptied: bool, shared_homes: []const []const u8, log: update.Log) !Cleanup {
    const cleanup = try cleanupPlanWithSharedHomes(arena, prefix, held_until_exit, launcher, platform.paths.tempDir(), self_pid, prefix_emptied, shared_homes);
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
    log.note("removed this install's files from {s} except what this process holds; a cleanup process removes the rest when it exits:", .{prefix});
    for (cleanup.files) |path| log.w.print("  {s}\n", .{path}) catch {};
    log.note("the cleanup records whether it finished in {s}", .{cleanup.log});
    return cleanup;
}

fn cleanupPlan(arena: std.mem.Allocator, prefix: []const u8, held: []const RelPath, launcher: ?[]const u8, temp_dir: []const u8, self_pid: process_scan.Pid, prefix_emptied: bool) !Cleanup {
    return cleanupPlanWithSharedHomes(arena, prefix, held, launcher, temp_dir, self_pid, prefix_emptied, &.{});
}

fn cleanupPlanWithSharedHomes(arena: std.mem.Allocator, prefix: []const u8, held: []const RelPath, launcher: ?[]const u8, temp_dir: []const u8, self_pid: process_scan.Pid, prefix_emptied: bool, shared_homes: []const []const u8) !Cleanup {
    if (shared_homes.len > 0 and try overlapsSharedMetask(arena, prefix, shared_homes)) return error.ContainsSharedSessions;
    var files: std.ArrayList([]const u8) = .empty;
    for (held) |rel| try files.append(arena, try joinRel(arena, prefix, rel));
    var dirs: std.ArrayList([]const u8) = .empty;
    try dirs.appendSlice(arena, try ancestorDirs(arena, prefix, held));
    try dirs.append(arena, prefix);
    if (shared_homes.len > 0) {
        for (dirs.items) |dir| {
            if (try overlapsSharedMetask(arena, dir, shared_homes)) return error.ContainsSharedSessions;
        }
    }
    if (launcher) |path| try files.append(arena, path);
    var required: std.ArrayList([]const u8) = .empty;
    try required.appendSlice(arena, files.items);
    if (prefix_emptied) try required.append(arena, prefix);
    return .{
        .files = files.items,
        .dirs = dirs.items,
        .required = required.items,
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
    try text.writer.writeAll("The cleanup may add \"started\", then a line starting with \"removed \" or \"FAILED\". If no result follows, inspect what remains; cleanup may have finished without being able to write its result.\r\n");
    return text.written();
}

fn cleanupScript(arena: std.mem.Allocator, self_pid: process_scan.Pid, cleanup: Cleanup) ![]const u8 {
    var text: std.Io.Writer.Allocating = .init(arena);
    const w = &text.writer;
    try w.writeAll("$ErrorActionPreference = 'Stop'\n$ProgressPreference = 'SilentlyContinue'\n");
    try w.print("$log = {s}\n", .{try powershellLiteral(arena, cleanup.log)});
    try w.print("$files = {s}\n", .{try powershellArray(arena, cleanup.files)});
    try w.print("$dirs = {s}\n", .{try powershellArray(arena, cleanup.dirs)});
    try w.print("$required = {s}\n", .{try powershellArray(arena, cleanup.required)});
    try w.writeAll(
        \\function Write-Log($line, $tries) {
        \\  for ($writeAttempt = 0; $writeAttempt -lt $tries; $writeAttempt++) {
        \\    try {
        \\      Add-Content -LiteralPath $log -Encoding UTF8 -Value $line -ErrorAction Stop
        \\      return
        \\    } catch {
        \\      if ($writeAttempt -eq ($tries - 1)) { throw }
        \\      Start-Sleep -Milliseconds 250
        \\    }
        \\  }
        \\}
        \\try { Write-Log 'started' 8 } catch {}
        \\try {
    );
    try w.writeAll("\n");
    try w.print("  try {{ Wait-Process -Id {d} -Timeout 60 -ErrorAction SilentlyContinue }} catch {{}}\n", .{self_pid});
    try w.writeAll(
        \\$failure = 'none'
        \\$left = @()
        \\for ($attempt = 1; $attempt -le 60; $attempt++) {
        \\  try {
        \\    foreach ($file in $files) { if (Test-Path -LiteralPath $file) { Remove-Item -LiteralPath $file -Force } }
        \\    foreach ($dir in $dirs) {
        \\      if (Test-Path -LiteralPath $dir) {
        \\        if (@(Get-ChildItem -LiteralPath $dir -Force).Count -eq 0) { Remove-Item -LiteralPath $dir -Force }
        \\      }
        \\    }
        \\  } catch { $failure = "$_" }
        \\  $left = @($required | Where-Object { Test-Path -LiteralPath $_ })
        \\  if ($left.Count -eq 0) { break }
        \\  Start-Sleep -Milliseconds 500
        \\}
        \\if ($left.Count -eq 0) {
        \\  $result = 'removed ' + ($required -join '; ')
        \\} else {
        \\  $result = 'FAILED: still there: ' + ($left -join '; ') + '. Last error: ' + $failure
        \\}
        \\} catch {
        \\  $result = 'FAILED: ' + $_
        \\}
        \\try { Write-Log $result 40 } catch {}
    );
    try w.writeAll("\n");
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

fn logSharedLean(arena: std.mem.Allocator, io: std.Io, root: []const u8, log: update.Log) void {
    const lean_dir = std.fs.path.join(arena, &.{ root, "components", "lean-kernel" }) catch return;
    const current = std.fs.path.join(arena, &.{ lean_dir, "current" }) catch return;
    std.Io.Dir.cwd().access(io, current, .{}) catch return;
    log.note("kept the Lean component in {s}, which other installs may share; run metacodes lean remove to remove shared Lean cache", .{lean_dir});
}

fn logKeptStateRoot(log: update.Log, kept_state_root: ?[]const u8, kept_shared_metask: bool, kept_rules: bool) void {
    if (kept_state_root) |path| {
        if (kept_shared_metask) {
            log.note("kept shared metask directory {s}", .{path});
        } else {
            log.note("kept the outside state root {s}", .{path});
        }
    } else if (kept_rules) {
        log.note("kept the install's state root for its project rules", .{});
    } else {
        log.note("removed the install's state root with it", .{});
    }
}

fn stripVerbatimNormalizedStrict(arena: std.mem.Allocator, path: []const u8, windows_style: bool) error{ OutOfMemory, ContainsSharedSessions }![]const u8 {
    if (!windows_style) return path;
    if (std.mem.startsWith(u8, path, "\\\\?\\")) {
        if (platform.fs.win32VerbatimForm(path) == .unsupported) return error.ContainsSharedSessions;
        if (path.len >= 8 and std.ascii.eqlIgnoreCase(path[4..8], "UNC\\")) {
            return try std.fmt.allocPrint(arena, "\\\\{s}", .{path[8..]});
        }
        return path[4..];
    }
    return path;
}

fn normalizeForOverlapStrict(arena: std.mem.Allocator, path: []const u8, windows_style: bool) error{ OutOfMemory, ContainsSharedSessions }![]const u8 {
    const stripped = try stripVerbatimNormalizedStrict(arena, path, windows_style);
    const lexical = if (windows_style == is_windows)
        try std.fs.path.resolve(arena, &.{stripped})
    else
        stripped;
    const copy = try arena.dupe(u8, lexical);
    if (windows_style) {
        for (copy) |*ch| {
            if (ch.* == '/') ch.* = '\\';
        }
    }
    var end = copy.len;
    while (end > 1 and (copy[end - 1] == '/' or (windows_style and copy[end - 1] == '\\'))) : (end -= 1) {
        if (windows_style and end == 3 and std.ascii.isAlphabetic(copy[0]) and copy[1] == ':') break;
    }
    return copy[0..end];
}

fn isVolumeRootedSpelling(path: []const u8) bool {
    return (path.len >= 11 and std.ascii.eqlIgnoreCase(path[0..11], "\\\\?\\Volume{")) or
        (path.len >= 15 and std.ascii.eqlIgnoreCase(path[0..15], "\\\\?\\GLOBALROOT\\"));
}

fn normalizeResolvedPathStrict(arena: std.mem.Allocator, path: []const u8, windows_style: bool) error{ OutOfMemory, ContainsSharedSessions }![]const u8 {
    if (windows_style and isVolumeRootedSpelling(path)) {
        const copy = try arena.dupe(u8, path);
        for (copy) |*ch| {
            if (ch.* == '/') ch.* = '\\';
        }
        var end = copy.len;
        while (end > 1 and copy[end - 1] == '\\') : (end -= 1) {}
        return copy[0..end];
    }
    return normalizeForOverlapStrict(arena, path, windows_style);
}

fn resolvePhysicalStrict(arena: std.mem.Allocator, path: []const u8) error{ OutOfMemory, ContainsSharedSessions }![]const u8 {
    if (platform.fs.win32VerbatimForm(path) == .unsupported) return error.ContainsSharedSessions;
    const plain = try normalizeForOverlapStrict(arena, path, is_windows);
    var tail: std.ArrayList([]const u8) = .empty;
    var current: []const u8 = plain;
    while (true) {
        if (current.len >= std.fs.max_path_bytes) return error.ContainsSharedSessions;
        const cur_z = try arena.dupeZ(u8, current);
        var out: [std.fs.max_path_bytes + 1]u8 = undefined;
        const resolved_opt: ?[]const u8 = if (platform.fs.finalPath(cur_z.ptr, &out)) |resolved_ptr|
            std.mem.span(resolved_ptr)
        else
            platform.fs.finalPathAnyVolume(cur_z.ptr, &out);
        if (resolved_opt) |resolved| {
            var result = try normalizeResolvedPathStrict(arena, resolved, is_windows);
            var i = tail.items.len;
            while (i > 0) {
                i -= 1;
                result = try std.fs.path.join(arena, &.{ result, tail.items[i] });
            }
            return try normalizeResolvedPathStrict(arena, result, is_windows);
        }
        if (platform.fs.pathKindNoFollow(cur_z.ptr) != .missing) return error.ContainsSharedSessions;
        const parent = std.fs.path.dirname(current) orelse return error.ContainsSharedSessions;
        if (samePath(parent, current)) return error.ContainsSharedSessions;
        const base = std.fs.path.basename(current);
        if (base.len > 0) try tail.append(arena, base);
        current = parent;
    }
}

fn sameNameIn(a: []const u8, b: []const u8, windows_style: bool) bool {
    return if (windows_style) std.ascii.eqlIgnoreCase(a, b) else std.mem.eql(u8, a, b);
}

fn insideCanonicalIn(base: []const u8, target: []const u8, windows_style: bool) bool {
    if (sameNameIn(base, target, windows_style)) return true;
    if (target.len <= base.len) return false;
    if (base.len == 1 and base[0] == '/') return target[0] == '/';
    if (windows_style and base.len == 3 and std.ascii.isAlphabetic(base[0]) and base[1] == ':' and base[2] == '\\') {
        return sameNameIn(base, target[0..3], windows_style);
    }
    if (!sameNameIn(base, target[0..base.len], windows_style)) return false;
    return target[base.len] == '/' or (windows_style and target[base.len] == '\\');
}

fn overlapsNormalizedPaths(arena: std.mem.Allocator, a: []const u8, b: []const u8, windows_style: bool) !bool {
    const canon_a = try normalizeForOverlapStrict(arena, a, windows_style);
    const canon_b = try normalizeForOverlapStrict(arena, b, windows_style);
    return sameNameIn(canon_a, canon_b, windows_style) or
        insideCanonicalIn(canon_b, canon_a, windows_style) or
        insideCanonicalIn(canon_a, canon_b, windows_style);
}

const PathNamespace = enum { posix, dos, unc, volume_guid, nt_globalroot };

fn pathNamespace(path: []const u8, windows_style: bool) PathNamespace {
    if (!windows_style) return .posix;
    if (path.len >= 11 and std.ascii.eqlIgnoreCase(path[0..11], "\\\\?\\Volume{")) return .volume_guid;
    if (path.len >= 15 and std.ascii.eqlIgnoreCase(path[0..15], "\\\\?\\GLOBALROOT\\")) return .nt_globalroot;
    if (path.len >= 2 and path[0] == '\\' and path[1] == '\\') return .unc;
    return .dos;
}

fn comparableNamespaces(a: []const u8, b: []const u8, windows_style: bool) bool {
    const space_a = pathNamespace(a, windows_style);
    const space_b = pathNamespace(b, windows_style);
    if (space_a == space_b) return true;
    return (space_a == .dos or space_a == .unc) and (space_b == .dos or space_b == .unc);
}

fn sameNamespaceOverlap(a: []const u8, b: []const u8, windows_style: bool) error{ContainsSharedSessions}!bool {
    if (!comparableNamespaces(a, b, windows_style)) return error.ContainsSharedSessions;
    return sameNameIn(a, b, windows_style) or
        insideCanonicalIn(b, a, windows_style) or
        insideCanonicalIn(a, b, windows_style);
}

fn overlapsSharedMetask(arena: std.mem.Allocator, path: []const u8, shared_homes: []const []const u8) error{ OutOfMemory, ContainsSharedSessions }!bool {
    const canon_path = try resolvePhysicalStrict(arena, path);
    for (shared_homes) |home| {
        if (home.len == 0) continue;
        const canon_home = try resolvePhysicalStrict(arena, home);
        if (try sameNamespaceOverlap(canon_path, canon_home, is_windows)) return true;
    }
    return false;
}

fn guardInsideStateRoot(
    arena: std.mem.Allocator,
    recorded_root: []const u8,
    shared_homes: []const []const u8,
    log: update.Log,
) !?[]const u8 {
    const canon_root = resolvePhysicalStrict(arena, recorded_root) catch |err| switch (err) {
        error.ContainsSharedSessions => {
            log.note("refused to remove {s}: could not safely verify overlap with the shared metask directory", .{recorded_root});
            return error.ContainsSharedSessions;
        },
        else => return err,
    };
    for (shared_homes) |home| {
        if (home.len == 0) continue;
        const canon_home = resolvePhysicalStrict(arena, home) catch |err| switch (err) {
            error.ContainsSharedSessions => {
                log.note("refused to remove {s}: could not safely verify shared metask directory {s}", .{ recorded_root, home });
                return error.ContainsSharedSessions;
            },
            else => return err,
        };
        if (!comparableNamespaces(canon_root, canon_home, is_windows)) {
            log.note("refused to remove {s}: could not compare volume namespaces with shared metask directory {s}", .{ recorded_root, home });
            return error.ContainsSharedSessions;
        }
        if (insideCanonicalIn(canon_root, canon_home, is_windows) and !sameNameIn(canon_root, canon_home, is_windows)) {
            log.note("refused to remove {s}: it contains the shared metask directory {s}", .{ recorded_root, home });
            return error.ContainsSharedSessions;
        }
        if (sameNameIn(canon_root, canon_home, is_windows) or insideCanonicalIn(canon_home, canon_root, is_windows)) {
            return recorded_root;
        }
    }
    return null;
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
    const cleanup = try cleanupPlan(arena, prefix, held, "C:" ++ sep ++ "link" ++ sep ++ "metacodes.cmd", "C:" ++ sep ++ "Temp" ++ sep, 42, true);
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
    try std.testing.expect(std.mem.indexOf(u8, script, "function Write-Log($line, $tries) {") != null);
    try std.testing.expect(std.mem.indexOf(u8, script, "Add-Content -LiteralPath $log -Encoding UTF8 -Value $line -ErrorAction Stop") != null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, script, "Add-Content"));
    try std.testing.expect(std.mem.indexOf(u8, script, "Start-Sleep -Milliseconds 250") != null);
    try std.testing.expect(std.mem.indexOf(u8, script, "try { Write-Log 'started' 8 } catch {}") != null);
    try std.testing.expect(std.mem.indexOf(u8, script, "$result = 'removed ' + ($required -join '; ')") != null);
    try std.testing.expect(std.mem.indexOf(u8, script, "$result = 'FAILED: still there: ' + ($left -join '; ') + '. Last error: ' + $failure") != null);
    try std.testing.expect(std.mem.indexOf(u8, script, "$result = 'FAILED: ' + $_") != null);
    try std.testing.expect(std.mem.indexOf(u8, script, "}\ntry { Write-Log $result 40 } catch {}\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, script, "try {\n  try { Wait-Process -Id 42") != null);
    try std.testing.expect(std.mem.indexOf(u8, script, "$left = @($required | Where-Object { Test-Path -LiteralPath $_ })") != null);

    const header = try cleanupHeader(arena, 42, prefix, cleanup);
    for (cleanup.files) |path| try std.testing.expect(std.mem.indexOf(u8, header, path) != null);
    try std.testing.expect(std.mem.indexOf(u8, header, "\"FAILED\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, header, "\"started\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, header, "cleanup may have finished without being able to write its result") != null);
    try std.testing.expectEqual(@as(usize, 4), cleanup.required.len);
    try std.testing.expectEqualStrings(prefix, cleanup.required[3]);

    const kept = try cleanupPlan(arena, prefix, held, null, "C:" ++ sep ++ "Temp", 42, false);
    try std.testing.expectEqual(@as(usize, 2), kept.required.len);
    for (kept.required) |path| try std.testing.expect(!std.mem.eql(u8, path, prefix));
    try std.testing.expectEqualStrings(prefix, kept.dirs[kept.dirs.len - 1]);
    const kept_script = try cleanupScript(arena, 42, kept);
    try std.testing.expect(std.mem.indexOf(u8, kept_script, "$required = @('" ++ "C:" ++ sep ++ "Users" ++ sep ++ "O\u{2019}\u{2019}Brien \u{674E}" ++ sep ++ "mc" ++ sep ++ "bin" ++ sep ++ "metacodes.exe', 'C:" ++ sep ++ "Users" ++ sep ++ "O\u{2019}\u{2019}Brien \u{674E}" ++ sep ++ "mc" ++ sep ++ "etc" ++ sep ++ "metacodes" ++ sep ++ "install.json')\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, kept_script, "Get-ChildItem -LiteralPath $dir -Force).Count -eq 0) { Remove-Item -LiteralPath $dir -Force }") != null);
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

test "a recorded state root is inside the prefix only when it resolves strictly below it" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const sep = std.fs.path.sep_str;
    const root = if (is_windows) "C:" else "";
    const prefix = root ++ sep ++ "opt" ++ sep ++ "mc";
    try std.testing.expectEqualStrings(prefix ++ sep ++ "state", (try classifyStateRoot(arena, prefix, "state")).inside);
    try std.testing.expectEqualStrings(prefix ++ sep ++ "state", (try classifyStateRoot(arena, prefix, "./x/../state")).inside);
    try std.testing.expectEqualStrings(root ++ sep ++ "opt" ++ sep ++ "keep", (try classifyStateRoot(arena, prefix, "../keep")).outside);
    try std.testing.expectEqualStrings(root ++ sep ++ "opt" ++ sep ++ "keep", (try classifyStateRoot(arena, prefix, "state/../../keep")).outside);
    try std.testing.expectEqualStrings(prefix, (try classifyStateRoot(arena, prefix, ".")).outside);
    try std.testing.expectEqualStrings(root ++ sep ++ "opt" ++ sep ++ "mc-other", (try classifyStateRoot(arena, prefix, prefix ++ "-other")).outside);
    try std.testing.expectEqualStrings(root ++ sep ++ "opt" ++ sep ++ "keep", (try classifyStateRoot(arena, prefix, prefix ++ sep ++ ".." ++ sep ++ "keep")).outside);
    try std.testing.expectEqualStrings(prefix ++ sep ++ "s", (try classifyStateRoot(arena, prefix, prefix ++ sep ++ "s")).inside);
}

test "ownedPaths accepts an installed 0.18.x manifest without build.tui" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const prefix = buf[0..try tmp.dir.realPath(std.testing.io, &buf)];

    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "manifest.json",
        .data = "{\"schema_version\":2,\"name\":\"metacodes-cli\",\"release\":{\"version\":\"0.18.2\",\"channel\":\"stable\"},\"files\":[{\"path\":\"bin/metacodes\",\"sha256\":\"0000000000000000000000000000000000000000000000000000000000000000\"}]}",
    });

    var out: std.Io.Writer.Allocating = .init(arena);
    const owned = try ownedPaths(arena, std.testing.io, prefix, null, .{ .w = &out.writer, .label = "uninstall" });
    try std.testing.expectEqual(@as(usize, 3 + 4), owned.files.len);
    const expected_bin = try std.fs.path.join(arena, &.{ prefix, "bin", "metacodes" });
    try std.testing.expectEqualStrings(expected_bin, owned.files[0]);
    const libexec = try std.fs.path.join(arena, &.{ prefix, "libexec", "metacodes" });
    for (owned.files[3..], [_][]const u8{ lean_kernel_name, lean_kernel_name ++ ".provenance.json", lean_kernel_name ++ ".build-receipt.json", "install.lock" }) |owned_file, name| {
        try std.testing.expectEqualStrings(try std.fs.path.join(arena, &.{ libexec, name }), owned_file);
    }
}

fn writeTestInstallForSharedGuard(arena: std.mem.Allocator, io: std.Io, prefix: []const u8, state_root_field: []const u8) ![]const u8 {
    const bin_dir = try std.fs.path.join(arena, &.{ prefix, "bin" });
    const etc_dir = try std.fs.path.join(arena, &.{ prefix, "etc", "metacodes" });
    try std.Io.Dir.cwd().createDirPath(io, bin_dir);
    try std.Io.Dir.cwd().createDirPath(io, etc_dir);
    const exe = try std.fs.path.join(arena, &.{ bin_dir, exe_name });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = exe, .data = "bin" });
    const manifest = try std.fs.path.join(arena, &.{ prefix, "manifest.json" });
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = manifest,
        .data = "{\"schema_version\":2,\"name\":\"metacodes-cli\",\"release\":{\"version\":\"0.0.0\",\"channel\":\"stable\"},\"files\":[{\"path\":\"bin/" ++ exe_name ++ "\",\"sha256\":\"" ++ "0" ** 64 ++ "\"}]}",
    });
    const record_file = try std.fs.path.join(arena, &.{ etc_dir, "install.json" });
    const record_body = try std.fmt.allocPrint(arena, "{{\"schema_version\":\"metacodes-install-v1\",\"version\":\"0.0.0\",\"state_root\":\"{s}\"}}", .{state_root_field});
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = record_file, .data = record_body });
    return exe;
}

test "uninstall removes inside state_root and preserves outside shared metask directory" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    const prefix = try std.fs.path.join(arena, &.{ root, "opt", "mc" });
    const state = try std.fs.path.join(arena, &.{ prefix, "state" });
    const shared = try std.fs.path.join(arena, &.{ root, "home", ".metask" });
    const marker = try std.fs.path.join(arena, &.{ shared, "sessions", "keep.txt" });
    try std.Io.Dir.cwd().createDirPath(io, state);
    try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(marker).?);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = marker, .data = "keep" });
    const exe = try writeTestInstallForSharedGuard(arena, io, prefix, "state");

    var out_buf: std.Io.Writer.Allocating = .init(arena);
    if (is_windows) {
        const log: update.Log = .{ .w = &out_buf.writer, .label = "uninstall" };
        try std.testing.expect(!try overlapsSharedMetask(arena, prefix, &.{shared}));
        try std.testing.expectEqual(@as(?[]const u8, null), try guardInsideStateRoot(arena, state, &.{shared}, log));
        const owned = try ownedPaths(arena, io, prefix, state, log);
        try std.testing.expect(!try removeOwned(arena, io, prefix, owned, log));
        _ = try cleanupPlanWithSharedHomes(arena, prefix, held_until_exit, null, root, 42, true, &.{shared});
    } else {
        const outcome = try runWithSharedHomes(arena, io, .{
            .prefix = prefix,
            .executable = exe,
            .self_pid = 1,
            .stop_wait_ms = 0,
        }, &.{shared}, &out_buf.writer);
        try std.testing.expectEqual(@as(?[]const u8, null), outcome.kept_state_root);
    }
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, state, .{}));
    try std.testing.expectEqualStrings("keep", try std.Io.Dir.cwd().readFileAlloc(io, marker, arena, .limited(64)));
}

test "uninstall refuses when inside state_root strictly contains METASK_HOME" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    const prefix = try std.fs.path.join(arena, &.{ root, "opt", "mc" });
    const state = try std.fs.path.join(arena, &.{ prefix, "state" });
    const shared = try std.fs.path.join(arena, &.{ state, ".metask" });
    const marker = try std.fs.path.join(arena, &.{ shared, "sessions", "keep.txt" });
    try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(marker).?);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = marker, .data = "keep" });
    const exe = try writeTestInstallForSharedGuard(arena, io, prefix, "state");

    var out_buf: std.Io.Writer.Allocating = .init(arena);
    try std.testing.expectError(error.ContainsSharedSessions, runWithSharedHomes(arena, io, .{
        .prefix = prefix,
        .executable = exe,
        .self_pid = 1,
        .stop_wait_ms = 0,
    }, &.{shared}, &out_buf.writer));
    try std.testing.expectEqualStrings("keep", try std.Io.Dir.cwd().readFileAlloc(io, marker, arena, .limited(64)));
}

test "uninstall excludes recorded state_root equal to or inside shared metask root from owned trees" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    const shared = try std.fs.path.join(arena, &.{ root, "shared", ".metask" });
    const sub = try std.fs.path.join(arena, &.{ shared, "install-state" });
    const marker = try std.fs.path.join(arena, &.{ shared, "sessions", "keep.txt" });
    const prefix = try std.fs.path.join(arena, &.{ root, "opt", "mc" });
    try std.Io.Dir.cwd().createDirPath(io, sub);
    try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(marker).?);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = marker, .data = "keep" });
    const exe = try writeTestInstallForSharedGuard(arena, io, prefix, "state");

    var out_buf: std.Io.Writer.Allocating = .init(arena);
    const kept_equal = try guardInsideStateRoot(arena, shared, &.{shared}, .{ .w = &out_buf.writer, .label = "uninstall" });
    try std.testing.expectEqualStrings(shared, kept_equal.?);
    const kept_sub = try guardInsideStateRoot(arena, sub, &.{shared}, .{ .w = &out_buf.writer, .label = "uninstall" });
    try std.testing.expectEqualStrings(sub, kept_sub.?);
    try std.testing.expectError(error.ContainsSharedSessions, guardInsideStateRoot(arena, root, &.{shared}, .{ .w = &out_buf.writer, .label = "uninstall" }));
    const owned = try ownedPaths(arena, io, prefix, if (kept_equal == null) shared else null, .{ .w = &out_buf.writer, .label = "uninstall" });
    for (owned.trees) |tree| try std.testing.expect(!samePath(tree, shared));

    try platform.test_support.symlinkOrSkip(tmp.dir, io, shared, "opt/mc/state", .{ .is_directory = true });
    if (!is_windows) {
        const outcome = try runWithSharedHomes(arena, io, .{
            .prefix = prefix,
            .executable = exe,
            .self_pid = 1,
            .stop_wait_ms = 0,
        }, &.{shared}, &out_buf.writer);
        try std.testing.expect(outcome.kept_state_root != null);
    } else {
        const state_link = try std.fs.path.join(arena, &.{ prefix, "state" });
        const kept_link = try guardInsideStateRoot(arena, state_link, &.{shared}, .{ .w = &out_buf.writer, .label = "uninstall" });
        try std.testing.expect(kept_link != null);
    }
    try std.testing.expectEqualStrings("keep", try std.Io.Dir.cwd().readFileAlloc(io, marker, arena, .limited(64)));
}

test "uninstall refuses when prefix equals, is inside, or contains shared metask root" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    const shared = try std.fs.path.join(arena, &.{ root, "metask" });
    const inside_prefix = try std.fs.path.join(arena, &.{ shared, "install" });
    const parent_prefix = root;
    try std.Io.Dir.cwd().createDirPath(io, inside_prefix);

    for ([_][]const u8{ shared, inside_prefix, parent_prefix }) |candidate| {
        const exe = try writeTestInstallForSharedGuard(arena, io, candidate, "state");
        var out_buf: std.Io.Writer.Allocating = .init(arena);
        try std.testing.expectError(error.ContainsSharedSessions, runWithSharedHomes(arena, io, .{
            .prefix = candidate,
            .executable = exe,
            .self_pid = 1,
            .stop_wait_ms = 0,
        }, &.{shared}, &out_buf.writer));
        try std.testing.expectError(
            error.ContainsSharedSessions,
            cleanupPlanWithSharedHomes(arena, candidate, held_until_exit, null, root, 42, true, &.{shared}),
        );
    }
}

test "uninstall shared metask overlap handles Windows case, verbatim prefixes, and symlinks" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    const shared = try std.fs.path.join(arena, &.{ root, "real-metask" });
    const marker = try std.fs.path.join(arena, &.{ shared, "sessions", "s.txt" });
    try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(marker).?);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = marker, .data = "ok" });

    try platform.test_support.symlinkOrSkip(tmp.dir, io, shared, "link-metask", .{ .is_directory = true });
    const link_prefix = try std.fs.path.join(arena, &.{ root, "link-metask" });
    try std.testing.expect(try overlapsSharedMetask(arena, link_prefix, &.{shared}));
    try std.testing.expect(try overlapsSharedMetask(arena, shared, &.{link_prefix}));

    try std.testing.expect(try overlapsNormalizedPaths(arena, "\\\\?\\C:\\Users\\Dev\\.METASK", "c:/users/dev/.metask", true));
    try std.testing.expect(try overlapsNormalizedPaths(arena, "\\\\?\\UNC\\srv\\share\\METASK\\sub", "\\\\srv\\share\\metask", true));
    try std.testing.expect(!try overlapsNormalizedPaths(arena, "C:\\Users\\Dev\\.metask-other", "C:\\Users\\Dev\\.metask", true));

    const ram_root = try normalizeResolvedPathStrict(arena, "\\\\?\\GLOBALROOT\\Device\\ImDisk0\\", true);
    const ram_sub = try normalizeResolvedPathStrict(arena, "\\\\?\\GLOBALROOT\\Device\\ImDisk0/mc/", true);
    const ram_sibling = try normalizeResolvedPathStrict(arena, "\\\\?\\GLOBALROOT\\Device\\ImDisk0-other", true);
    try std.testing.expectEqualStrings("\\\\?\\GLOBALROOT\\Device\\ImDisk0", ram_root);
    try std.testing.expectEqualStrings("\\\\?\\GLOBALROOT\\Device\\ImDisk0\\mc", ram_sub);
    try std.testing.expect(insideCanonicalIn(ram_root, ram_sub, true));
    try std.testing.expect(!insideCanonicalIn(ram_root, ram_sibling, true));
    const vol_path = try normalizeResolvedPathStrict(arena, "\\\\?\\Volume{0b3d8a4e-0000-0000-0000-100000000000}/sub/", true);
    try std.testing.expectEqualStrings("\\\\?\\Volume{0b3d8a4e-0000-0000-0000-100000000000}\\sub", vol_path);
    try std.testing.expect(try sameNamespaceOverlap(ram_root, ram_sub, true));
    try std.testing.expect(!try sameNamespaceOverlap(ram_root, ram_sibling, true));
    try std.testing.expectError(error.ContainsSharedSessions, sameNamespaceOverlap("C:\\Users\\Dev\\.metask", vol_path, true));
    try std.testing.expectError(error.ContainsSharedSessions, sameNamespaceOverlap("C:\\Users\\Dev\\.metask", ram_sub, true));
    try std.testing.expectError(error.ContainsSharedSessions, sameNamespaceOverlap(vol_path, ram_sub, true));
    try std.testing.expect(!try sameNamespaceOverlap("C:\\Users\\Dev\\.metask", "\\\\srv\\share\\metask", true));
    try std.testing.expect(!try sameNamespaceOverlap("\\\\srv\\share\\metacodes", "C:\\Users\\Dev\\.metask", true));
    try std.testing.expectError(error.ContainsSharedSessions, sameNamespaceOverlap("\\\\srv\\share\\metacodes", vol_path, true));

    if (is_windows) {
        try std.testing.expect(try overlapsSharedMetask(arena, "\\\\?\\C:\\Users\\Dev\\.METASK", &.{"c:/users/dev/.metask"}));
        try std.testing.expectError(
            error.ContainsSharedSessions,
            overlapsSharedMetask(arena, "\\\\?\\UNC\\srv\\share\\METASK\\sub", &.{"\\\\srv\\share\\metask"}),
        );
        try std.testing.expect(!try overlapsSharedMetask(arena, "C:\\Users\\Dev\\.metask-other", &.{"C:\\Users\\Dev\\.metask"}));
    } else {
        const sibling = try std.fs.path.join(arena, &.{ root, "real-metask-other" });
        try std.testing.expect(!try overlapsSharedMetask(arena, sibling, &.{shared}));
    }
}

test "uninstall fails closed when shared metask normalization fails or METASK_HOME is unsupported verbatim" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    const prefix = try std.fs.path.join(arena, &.{ root, "opt", "mc" });
    const state = try std.fs.path.join(arena, &.{ prefix, "state" });
    const marker = try std.fs.path.join(arena, &.{ state, "keep.txt" });
    try std.Io.Dir.cwd().createDirPath(io, state);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = marker, .data = "keep" });
    const exe = try writeTestInstallForSharedGuard(arena, io, prefix, "state");

    const volume_metask = "\\\\?\\Volume{0b3d8a4e-0000-0000-0000-100000000000}\\metask";
    for ([_]bool{ true, false }) |windows_style| {
        var log_buf: std.Io.Writer.Allocating = .init(arena);
        try std.testing.expectError(
            error.ContainsSharedSessions,
            collectSharedHomes(arena, volume_metask, root, windows_style, .{ .w = &log_buf.writer, .label = "uninstall" }),
        );
        try std.testing.expect(std.mem.indexOf(u8, log_buf.written(), "unsupported verbatim path") != null);
    }

    {
        var log_buf: std.Io.Writer.Allocating = .init(arena);
        try std.testing.expectError(
            error.ContainsSharedSessions,
            collectSharedHomes(arena, "rel/metask", root, is_windows, .{ .w = &log_buf.writer, .label = "uninstall" }),
        );
        try std.testing.expect(std.mem.indexOf(u8, log_buf.written(), "not a valid absolute path") != null);
    }

    try std.testing.expectError(error.ContainsSharedSessions, overlapsSharedMetask(arena, prefix, &.{volume_metask}));

    var overlong = try arena.alloc(u8, std.fs.max_path_bytes + 32);
    @memcpy(overlong[0..root.len], root);
    @memset(overlong[root.len..], 'a');
    overlong[root.len] = std.fs.path.sep;
    try std.testing.expectError(error.ContainsSharedSessions, overlapsSharedMetask(arena, prefix, &.{overlong}));

    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, overlapsSharedMetask(failing.allocator(), prefix, &.{root}));

    const missing_target = try std.fs.path.join(arena, &.{ root, "never-created-metask" });
    try platform.test_support.symlinkOrSkip(tmp.dir, io, missing_target, "dangling-metask", .{ .is_directory = true });
    const dangling_shared = try std.fs.path.join(arena, &.{ root, "dangling-metask" });
    {
        var out_buf: std.Io.Writer.Allocating = .init(arena);
        try std.testing.expectError(error.ContainsSharedSessions, runWithSharedHomes(arena, io, .{
            .prefix = prefix,
            .executable = exe,
            .self_pid = 1,
            .stop_wait_ms = 0,
        }, &.{dangling_shared}, &out_buf.writer));
        try std.testing.expectEqualStrings("keep", try std.Io.Dir.cwd().readFileAlloc(io, marker, arena, .limited(64)));
    }

    if (!is_windows) {
        const loop_a = try std.fs.path.join(arena, &.{ root, "loop-a" });
        const loop_b = try std.fs.path.join(arena, &.{ root, "loop-b" });
        try tmp.dir.symLink(io, loop_b, "loop-a", .{ .is_directory = true });
        try tmp.dir.symLink(io, loop_a, "loop-b", .{ .is_directory = true });
        var out_buf: std.Io.Writer.Allocating = .init(arena);
        try std.testing.expectError(error.ContainsSharedSessions, runWithSharedHomes(arena, io, .{
            .prefix = prefix,
            .executable = exe,
            .self_pid = 1,
            .stop_wait_ms = 0,
        }, &.{loop_a}, &out_buf.writer));
        try std.testing.expectEqualStrings("keep", try std.Io.Dir.cwd().readFileAlloc(io, marker, arena, .limited(64)));

        const locked_dir = try std.fs.path.join(arena, &.{ root, "locked" });
        const locked_child = try std.fs.path.join(arena, &.{ locked_dir, ".metask" });
        try std.Io.Dir.cwd().createDirPath(io, locked_child);
        const locked_z = try arena.dupeZ(u8, locked_dir);
        try std.testing.expectEqual(@as(c_int, 0), platform.fs.chmod(locked_z.ptr, 0o000));
        defer _ = platform.fs.chmod(locked_z.ptr, 0o755);
        const locked_child_z = try arena.dupeZ(u8, locked_child);
        if (platform.fs.pathKindNoFollow(locked_child_z.ptr) == .unavailable) {
            var eacces_buf: std.Io.Writer.Allocating = .init(arena);
            try std.testing.expectError(error.ContainsSharedSessions, runWithSharedHomes(arena, io, .{
                .prefix = prefix,
                .executable = exe,
                .self_pid = 1,
                .stop_wait_ms = 0,
            }, &.{locked_child}, &eacces_buf.writer));
            try std.testing.expectEqualStrings("keep", try std.Io.Dir.cwd().readFileAlloc(io, marker, arena, .limited(64)));
        }
    }
}

test "uninstall logs a single clear kept message when preserving a shared metask state_root" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;

    {
        var shared_buf: std.Io.Writer.Allocating = .init(arena);
        logKeptStateRoot(.{ .w = &shared_buf.writer, .label = "uninstall" }, "/shared/.metask", true, false);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, shared_buf.written(), "kept shared metask directory /shared/.metask"));
        try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, shared_buf.written(), "kept the outside state root"));

        var outside_buf: std.Io.Writer.Allocating = .init(arena);
        logKeptStateRoot(.{ .w = &outside_buf.writer, .label = "uninstall" }, "/opt/outside", false, false);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, outside_buf.written(), "kept the outside state root /opt/outside"));
        try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, outside_buf.written(), "kept shared metask directory"));

        var rules_buf: std.Io.Writer.Allocating = .init(arena);
        logKeptStateRoot(.{ .w = &rules_buf.writer, .label = "uninstall" }, null, false, true);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, rules_buf.written(), "kept the install's state root for its project rules"));
        try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, rules_buf.written(), "removed the install's state root with it"));
    }

    if (is_windows) return;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    const shared = try std.fs.path.join(arena, &.{ root, "shared", ".metask" });
    const marker = try std.fs.path.join(arena, &.{ shared, "sessions", "keep.txt" });
    const prefix = try std.fs.path.join(arena, &.{ root, "opt", "mc" });
    try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(marker).?);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = marker, .data = "keep" });
    const exe = try writeTestInstallForSharedGuard(arena, io, prefix, "state");
    try platform.test_support.symlinkOrSkip(tmp.dir, io, shared, "opt/mc/state", .{ .is_directory = true });

    var out_buf: std.Io.Writer.Allocating = .init(arena);
    const outcome = try runWithSharedHomes(arena, io, .{
        .prefix = prefix,
        .executable = exe,
        .self_pid = 1,
        .stop_wait_ms = 0,
    }, &.{shared}, &out_buf.writer);
    try std.testing.expect(outcome.kept_state_root != null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out_buf.written(), "kept shared metask directory"));
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, out_buf.written(), "kept the outside state root"));
}

fn containsPath(list: []const []const u8, path: []const u8) bool {
    for (list) |item| if (std.mem.eql(u8, item, path)) return true;
    return false;
}

test "uninstall keeps a project it cannot check for project rules and reports the removal incomplete" {
    if (is_windows) return error.SkipZigTest;
    if (std.c.geteuid() == 0) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    const root = try std.fs.path.join(arena, &.{ base, "state" });
    const sealed = try std.fs.path.join(arena, &.{ root, rules_layout.projects_dir, "0123456789abcdef" });
    const plain = try std.fs.path.join(arena, &.{ root, rules_layout.projects_dir, "fedcba9876543210" });
    try std.Io.Dir.cwd().createDirPath(std.testing.io, try std.fs.path.join(arena, &.{ sealed, rules_layout.rules_dir }));
    try std.Io.Dir.cwd().createDirPath(std.testing.io, plain);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = try std.fs.path.join(arena, &.{ root, "config.json" }), .data = "{}" });
    const sealed_z = try arena.dupeZ(u8, sealed);
    _ = platform.fs.chmod(sealed_z.ptr, 0o000);
    defer _ = platform.fs.chmod(sealed_z.ptr, 0o755);

    var out: std.Io.Writer.Allocating = .init(arena);
    var files: std.ArrayList([]const u8) = .empty;
    var trees: std.ArrayList([]const u8) = .empty;
    var kept_rules = false;
    try std.testing.expect(try appendStateRoot(arena, std.testing.io, root, &files, &trees, &kept_rules, .{ .w = &out.writer, .label = "uninstall" }));
    try std.testing.expect(!kept_rules);
    try std.testing.expect(!containsPath(trees.items, root));
    try std.testing.expect(!containsPath(trees.items, sealed));
    try std.testing.expect(containsPath(trees.items, plain));
    try std.testing.expect(containsPath(files.items, try std.fs.path.join(arena, &.{ root, "config.json" })));
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "could not be checked for project rules") != null);
}

test "uninstall never deletes a state root it cannot list once project rules were found in it" {
    if (is_windows) return error.SkipZigTest;
    if (std.c.geteuid() == 0) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    const root = try std.fs.path.join(arena, &.{ base, "state" });
    try std.Io.Dir.cwd().createDirPath(std.testing.io, try std.fs.path.join(arena, &.{ root, rules_layout.projects_dir, "0123456789abcdef", rules_layout.rules_dir }));
    const root_z = try arena.dupeZ(u8, root);
    _ = platform.fs.chmod(root_z.ptr, 0o311);
    defer _ = platform.fs.chmod(root_z.ptr, 0o755);

    var out: std.Io.Writer.Allocating = .init(arena);
    var files: std.ArrayList([]const u8) = .empty;
    var trees: std.ArrayList([]const u8) = .empty;
    var kept_rules = false;
    try std.testing.expect(try appendStateRoot(arena, std.testing.io, root, &files, &trees, &kept_rules, .{ .w = &out.writer, .label = "uninstall" }));
    try std.testing.expect(!kept_rules);
    try std.testing.expect(!containsPath(trees.items, root));
    try std.testing.expectEqual(@as(usize, 0), files.items.len);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "could not be checked for project rules") != null);
}

test "uninstall removes metacode alias and restores proven legacy, and owns Windows alias shims" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    const cwd = std.Io.Dir.cwd();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];

    if (is_windows) {
        const prefix = try std.fs.path.join(arena, &.{ root, "opt", "mc" });
        _ = try writeTestInstallForSharedGuard(arena, io, prefix, "state");
        const launcher_mod = @import("metacodes-base").app.launcher;
        const alias_cmd = try std.fs.path.join(arena, &.{ prefix, "bin", "metacode.cmd" });
        const legacy_cmd = try std.fs.path.join(arena, &.{ prefix, "bin", "metacode-legacy.cmd" });
        try cwd.writeFile(io, .{ .sub_path = alias_cmd, .data = try launcher_mod.windowsAliasBody(arena) });
        try cwd.writeFile(io, .{ .sub_path = legacy_cmd, .data = try launcher_mod.windowsLegacyAliasBody(arena, "C:\\old\\metacode.exe") });
        var out: std.Io.Writer.Allocating = .init(arena);
        const owned = try ownedPaths(arena, io, prefix, null, .{ .w = &out.writer, .label = "uninstall" });
        try std.testing.expect(containsPath(owned.files, alias_cmd));
        try std.testing.expect(containsPath(owned.files, legacy_cmd));
        return;
    }

    const home = try std.fs.path.join(arena, &.{ root, "home" });
    const prefix = try std.fs.path.join(arena, &.{ home, ".local", "opt", "metacodes" });
    const link_dir = try std.fs.path.join(arena, &.{ home, ".local", "bin" });
    const data_dir = try std.fs.path.join(arena, &.{ home, ".metacode" });
    try cwd.createDirPath(io, link_dir);
    try cwd.createDirPath(io, data_dir);
    const exe = try writeTestInstallForSharedGuard(arena, io, prefix, "state");

    const launcher_mod = @import("metacodes-base").app.launcher;
    const launcher_path = try std.fs.path.join(arena, &.{ link_dir, "metacodes" });
    const alias_path = try std.fs.path.join(arena, &.{ link_dir, "metacode" });
    const legacy_path = try std.fs.path.join(arena, &.{ link_dir, "metacode-legacy" });
    try cwd.writeFile(io, .{ .sub_path = launcher_path, .data = try launcher_mod.launcherBody(arena, exe) });
    try cwd.writeFile(io, .{ .sub_path = alias_path, .data = try launcher_mod.posixAliasBody(arena, exe, launcher_path, legacy_path) });
    const old_bytes = "ELF...\"format\":\"metacode-distribution-identity-v1\",\"product_version\":\"0.2.33\"...";
    try cwd.writeFile(io, .{ .sub_path = legacy_path, .data = old_bytes });
    try cwd.writeFile(io, .{
        .sub_path = try std.fs.path.join(arena, &.{ data_dir, "install.json" }),
        .data = try std.json.Stringify.valueAlloc(arena, .{
            .source = "website-install-script",
            .install_dir = link_dir,
            .installed_version = "0.2.33",
        }, .{}),
    });

    var out: std.Io.Writer.Allocating = .init(arena);
    _ = try runWithSharedHomes(arena, io, .{
        .prefix = prefix,
        .executable = exe,
        .launcher = launcher_path,
        .home = home,
        .metacode_data_dir = data_dir,
        .self_pid = 1,
        .stop_wait_ms = 0,
    }, &.{}, &out.writer);
    try std.testing.expectEqualStrings(old_bytes, try cwd.readFileAlloc(io, alias_path, arena, .limited(64 << 10)));
    try std.testing.expectError(error.FileNotFound, cwd.access(io, legacy_path, .{}));
}
