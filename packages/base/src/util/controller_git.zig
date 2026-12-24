//! Every Git command the controller runs starts here. With repository programs
//! disabled it executes no candidate code: no hooks (files or configured), no
//! fsmonitor, no content filters, and no transport, which Git would start to
//! fetch an object the repository lacks. Keep these overrides out of the
//! repository's durable configuration and the user's own Git commands.
const std = @import("std");
const builtin = @import("builtin");
const platform = @import("platform");
const process = platform.process;
const pfs = platform.fs;
const log = @import("log.zig");
const AbortSignal = @import("abort.zig").AbortSignal;

pub const Error = error{ OutOfMemory, Aborted, GitFailed };

/// Owned argv prefix. Append the fixed Git operation after `items`.
pub const Prefix = struct {
    items: [][]const u8,

    pub fn deinit(self: Prefix, gpa: std.mem.Allocator) void {
        for (self.items) |item| gpa.free(item);
        gpa.free(self.items);
    }
};

pub const RepositoryPrograms = enum {
    configured,
    disabled,

    pub fn disabledWhen(condition: bool) RepositoryPrograms {
        return if (condition) .disabled else .configured;
    }
};

pub const Submodules = enum { stay_out, look };

const system_dirs = [_][]const u8{ "/usr/bin", "/bin" };
const developer_dirs = [_][]const u8{
    "/var/db/xcode_select_link/usr/bin",
    "/Applications/Xcode.app/Contents/Developer/usr/bin",
    "/Library/Developer/CommandLineTools/usr/bin",
};

pub const Lookup = enum {
    system_first,
    session_path,
    sandboxed,

    fn dirs(self: Lookup) []const []const u8 {
        return switch (self) {
            .system_first => &system_dirs,
            .sandboxed => if (builtin.os.tag == .macos) &developer_dirs else &system_dirs,
            .session_path => &.{},
        };
    }
};

const fixed = [_][]const u8{
    "--no-pager",
    "-c",
    "core.fsmonitor=false",
    "-c",
    "core.hooksPath=/dev/null",
    "-c",
    "submodule.recurse=false",
    "-c",
    "protocol.allow=never",
    "-c",
    "protocol.file.allow=never",
    "-c",
    "protocol.git.allow=never",
    "-c",
    "protocol.ssh.allow=never",
    "-c",
    "protocol.http.allow=never",
    "-c",
    "protocol.https.allow=never",
    "-c",
    "protocol.ext.allow=never",
};
const Override = struct { section: []const u8, settings: []const []const u8 };
const overrides = [_]Override{
    .{ .section = "filter.", .settings = &.{ ".clean=", ".smudge=", ".process=", ".required=false" } },
    .{ .section = "hook.", .settings = &.{".enabled=false"} },
    .{ .section = "protocol.", .settings = &.{".allow=never"} },
};
const override_keys = "^(filter\\..*\\.(clean|smudge|process|required)|hook\\..*\\.(command|event|enabled)|protocol\\..*\\.allow)$";
pub const stay_out_of_submodules = "--ignore-submodules=dirty";
const max_config_bytes = 64 * 1024;
const max_drivers = 128;

pub fn argv(arena: std.mem.Allocator, cwd: ?[]const u8, args: []const []const u8, programs: RepositoryPrograms, abort: ?*const AbortSignal) Error![]?[*:0]const u8 {
    return argvWith(arena, if (programs == .disabled) .sandboxed else .system_first, cwd, args, programs, .stay_out, abort);
}

pub fn argvWith(arena: std.mem.Allocator, lookup: Lookup, cwd: ?[]const u8, args: []const []const u8, programs: RepositoryPrograms, submodules: Submodules, abort: ?*const AbortSignal) Error![]?[*:0]const u8 {
    var list: std.ArrayList(?[*:0]const u8) = .empty;
    try list.append(arena, "/usr/bin/env");
    const git: []const []const u8 = switch (programs) {
        .configured => &.{try executable(arena, lookup, cwd orelse ".")},
        .disabled => (try prefix(arena, lookup, cwd orelse ".", abort)).items,
    };
    for (git) |arg| try list.append(arena, (try arena.dupeZ(u8, arg)).ptr);
    const status = std.mem.eql(u8, args[0], "status");
    const diff = std.mem.eql(u8, args[0], "diff");
    const stay_out = programs == .disabled and submodules == .stay_out;
    if (stay_out and (status or diff)) try list.append(arena, "--no-optional-locks");
    if (cwd) |dir| try list.appendSlice(arena, &.{ "-C", (try arena.dupeZ(u8, dir)).ptr });
    try list.append(arena, (try arena.dupeZ(u8, args[0])).ptr);
    if (programs == .disabled) {
        if (stay_out and (status or diff)) try list.append(arena, stay_out_of_submodules);
        if (diff) try list.appendSlice(arena, &.{ "--no-ext-diff", "--no-textconv", "--submodule=short" });
    }
    for (args[1..]) |arg| try list.append(arena, (try arena.dupeZ(u8, arg)).ptr);
    try list.append(arena, null);
    return list.items;
}

/// Discover filter, hook and protocol names without running them, including
/// included config, then override each for this invocation only. Empty filter commands
/// pass bytes through without starting even an identity helper process.
fn prefix(gpa: std.mem.Allocator, lookup: Lookup, cwd: []const u8, abort: ?*const AbortSignal) Error!Prefix {
    const git = try executable(gpa, lookup, cwd);
    defer gpa.free(git);
    const query = [_]?[*:0]const u8{
        "/usr/bin/env", git.ptr,                    "--no-pager",  "-c",         "core.fsmonitor=false",
        "-c",           "core.hooksPath=/dev/null", "config",      "--includes", "--null",
        "--name-only",  "--get-regexp",             override_keys, null,
    };
    const timeout_ms = 30_000;
    var described: [1024]u8 = undefined;
    log.info("spawn", "exec argv=[{s}] timeout_ms={d}", .{ process.describeArgv(&described, &query), timeout_ms });
    const out = process.captureWithSpawnRetry(&query, gpa, .{
        .timeout_ms = timeout_ms,
        .max_bytes = max_config_bytes,
        .want_stderr = true,
        .abort_ctx = @ptrCast(abort),
        .abort_poll = if (abort != null) pollAbort else null,
        .cwd = cwd,
    }) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Aborted => error.Aborted,
        else => error.GitFailed,
    };
    defer gpa.free(out.stdout);
    defer gpa.free(out.stderr);
    // Exit 1 means there are no matching keys. A truncated query must never
    // leave one executable driver outside the override set.
    if (!out.capture_complete or (out.exit_code != 0 and out.exit_code != 1)) return error.GitFailed;
    if (out.stdout.len != 0 and out.stdout[out.stdout.len - 1] != 0) return error.GitFailed;

    var items: std.ArrayList([]const u8) = .empty;
    defer items.deinit(gpa);
    errdefer for (items.items) |item| gpa.free(item);
    try push(gpa, &items, git);
    for (fixed) |arg| try push(gpa, &items, arg);
    var drivers: std.StringHashMap(void) = .init(gpa);
    defer drivers.deinit();
    var keys = std.mem.splitScalar(u8, out.stdout, 0);
    while (keys.next()) |key| {
        if (key.len == 0) continue;
        const last = std.mem.lastIndexOfScalar(u8, key, '.') orelse return error.GitFailed;
        const override = for (overrides) |candidate| {
            if (std.mem.startsWith(u8, key, candidate.section) and last > candidate.section.len) break candidate;
        } else return error.GitFailed;
        const driver = key[0..last];
        // `git -c` splits at the first '='. A legal config subsection can
        // contain it, but cannot be overridden faithfully with this syntax.
        if (std.mem.indexOfScalar(u8, driver, '=') != null) return error.GitFailed;
        const entry = try drivers.getOrPut(driver);
        if (entry.found_existing) continue;
        if (drivers.count() > max_drivers) return error.GitFailed;
        for (override.settings) |suffix| {
            try push(gpa, &items, "-c");
            const setting = try std.fmt.allocPrint(gpa, "{s}{s}", .{ driver, suffix });
            defer gpa.free(setting);
            try push(gpa, &items, setting);
        }
    }
    return .{ .items = try items.toOwnedSlice(gpa) };
}

pub fn pollAbort(ctx: ?*const anyopaque) bool {
    const signal: *const AbortSignal = @ptrCast(@alignCast(ctx.?));
    return signal.isAborted();
}

const Found = struct {
    search_path: u64 = 0,
    buf: [std.fs.max_path_bytes]u8 = undefined,
    len: usize = 0,
};
var found_mutex: platform.sync.Mutex = .{};
var found_by: std.EnumArray(Lookup, Found) = .initFill(.{});

var writable_mutex: platform.sync.Mutex = .{};
var writable_dirs: std.ArrayList([]const u8) = .empty;

pub fn noteWritable(dirs: []const []const u8) error{OutOfMemory}!void {
    const gpa = std.heap.c_allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    for (dirs) |dir| {
        if (!std.fs.path.isAbsolute(dir)) continue;
        const real = try settledPath(arena_state.allocator(), dir);
        writable_mutex.lock();
        defer writable_mutex.unlock();
        const known = for (writable_dirs.items) |noted| {
            if (isWithin(noted, real)) break true;
        } else false;
        if (known) continue;
        const owned = try gpa.dupe(u8, real);
        errdefer gpa.free(owned);
        try writable_dirs.append(gpa, owned);
    }
}

pub fn notedWritable(arena: std.mem.Allocator) error{OutOfMemory}![]const []const u8 {
    writable_mutex.lock();
    defer writable_mutex.unlock();
    return arena.dupe([]const u8, writable_dirs.items);
}

fn settledPath(arena: std.mem.Allocator, path: []const u8) error{OutOfMemory}![]const u8 {
    const whole = try std.fs.path.resolve(arena, &.{path});
    var existing: []const u8 = whole;
    while (true) {
        if (try physicalPath(arena, existing)) |real| {
            const rest = std.mem.trimStart(u8, whole[existing.len..], "/");
            return if (rest.len == 0) real else std.fs.path.join(arena, &.{ real, rest });
        }
        existing = std.fs.path.dirname(existing) orelse return whole;
    }
}

const Step = struct { directory: []const u8, path: [:0]const u8 };

const Steps = struct {
    arena: std.mem.Allocator,
    rest: std.ArrayList([]const u8),
    current: []const u8 = "/",
    links: usize = 0,

    const max_links = 40;

    fn along(arena: std.mem.Allocator, path: []const u8) error{OutOfMemory}!Steps {
        var self: Steps = .{ .arena = arena, .rest = .empty };
        try pushParts(arena, &self.rest, path);
        return self;
    }

    fn next(self: *Steps) error{ OutOfMemory, TooManyLinks }!?Step {
        while (self.rest.pop()) |part| {
            if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
            if (std.mem.eql(u8, part, "..")) {
                self.current = std.fs.path.dirname(self.current) orelse "/";
                continue;
            }
            const step: Step = .{ .directory = self.current, .path = try std.fs.path.joinZ(self.arena, &.{ self.current, part }) };
            var buf: [std.fs.max_path_bytes]u8 = undefined;
            if (pfs.readLink(step.path.ptr, &buf)) |target| {
                self.links += 1;
                if (self.links > max_links) return error.TooManyLinks;
                const owned = try self.arena.dupe(u8, target);
                if (std.fs.path.isAbsolute(owned)) self.current = "/";
                try pushParts(self.arena, &self.rest, owned);
            } else self.current = step.path;
            return step;
        }
        return null;
    }
};

fn userCannotReplace(arena: std.mem.Allocator, path: []const u8) error{OutOfMemory}!bool {
    var steps = try Steps.along(arena, path);
    while (steps.next() catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else false) |step| {
        if (!try userCannotChange(arena, step.directory)) return false;
    }
    return userCannotChange(arena, steps.current);
}

fn userCannotChange(arena: std.mem.Allocator, path: []const u8) error{OutOfMemory}!bool {
    const user = std.c.geteuid();
    if (user == 0 or std.c.getuid() != user) return false;
    const path_z = try arena.dupeZ(u8, path);
    const fd = pfs.open(path_z.ptr, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true, .NONBLOCK = true, .CLOEXEC = true }, 0);
    if (fd < 0) return false;
    defer pfs.close(fd);
    const info = pfs.fileInfo(fd) catch return false;
    return info.uid != user and std.c.access(path_z.ptr, std.c.W_OK) != 0;
}

fn leadsThrough(arena: std.mem.Allocator, path: []const u8, dirs: []const []const u8) error{OutOfMemory}!bool {
    var steps = try Steps.along(arena, path);
    while (steps.next() catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else true) |step| {
        for (dirs) |dir| if (isWithin(dir, step.path)) return true;
    }
    return false;
}

fn pushParts(arena: std.mem.Allocator, stack: *std.ArrayList([]const u8), path: []const u8) error{OutOfMemory}!void {
    var parts = std.mem.splitBackwardsScalar(u8, path, '/');
    while (parts.next()) |part| try stack.append(arena, part);
}

pub fn executable(gpa: std.mem.Allocator, lookup: Lookup, cwd: []const u8) error{ OutOfMemory, GitFailed }![:0]u8 {
    if (builtin.os.tag == .windows) return gpa.dupeZ(u8, "git");
    const search_path = (try platform.paths.envOwned(gpa, "PATH")) orelse try gpa.dupe(u8, "");
    defer gpa.free(search_path);
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const workspaces = try workspacesAround(arena, &.{ cwd, "." });
    const key = std.hash.Wyhash.hash(0, search_path);
    const avoid: []const []const u8 = if (lookup == .sandboxed) try std.mem.concat(arena, []const u8, &.{ try notedWritable(arena), workspaces }) else &.{};

    found_mutex.lock();
    defer found_mutex.unlock();
    const found = found_by.getPtr(lookup);
    if (found.len > 0 and found.search_path == key) {
        const known = found.buf[0..found.len];
        if (try mayRun(arena, known, workspaces, avoid)) return gpa.dupeZ(u8, known);
    }
    const chosen = try choose(arena, try searchDirs(arena, lookup, search_path), workspaces, avoid) orelse {
        if (lookup != .sandboxed) return gpa.dupeZ(u8, "git");
        if (try refusal(arena, try searchDirs(arena, lookup, search_path), avoid)) |why| log.warn("sandbox", "{s}", .{why});
        return error.GitFailed;
    };
    if (chosen.len <= found.buf.len) {
        @memcpy(found.buf[0..chosen.len], chosen);
        found.len = chosen.len;
        found.search_path = key;
    }
    return gpa.dupeZ(u8, chosen);
}

pub fn whyNone(arena: std.mem.Allocator, cwd: []const u8) error{OutOfMemory}!?[]const u8 {
    if (builtin.os.tag == .windows) return null;
    const search_path = (try platform.paths.envOwned(arena, "PATH")) orelse "";
    const workspaces = try workspacesAround(arena, &.{ cwd, "." });
    const avoid = try std.mem.concat(arena, []const u8, &.{ try notedWritable(arena), workspaces });
    const dirs = try searchDirs(arena, .sandboxed, search_path);
    return if (try choose(arena, dirs, workspaces, avoid) == null) refusal(arena, dirs, avoid) else null;
}

fn searchDirs(arena: std.mem.Allocator, lookup: Lookup, search_path: []const u8) error{OutOfMemory}![]const []const u8 {
    var dirs: std.ArrayList([]const u8) = .empty;
    try dirs.appendSlice(arena, lookup.dirs());
    const system_last = lookup == .sandboxed and builtin.os.tag == .macos;
    var named = std.mem.splitScalar(u8, search_path, ':');
    while (named.next()) |dir| {
        if (!std.fs.path.isAbsolute(dir)) continue;
        if (system_last and isOneOf(&system_dirs, try std.fs.path.resolve(arena, &.{dir}))) continue;
        try dirs.append(arena, dir);
    }
    if (system_last) try dirs.appendSlice(arena, &system_dirs);
    return dirs.items;
}

fn isOneOf(dirs: []const []const u8, dir: []const u8) bool {
    for (dirs) |known| if (std.mem.eql(u8, known, dir)) return true;
    return false;
}

fn choose(arena: std.mem.Allocator, dirs: []const []const u8, workspaces: []const []const u8, avoid: []const []const u8) error{OutOfMemory}!?[]const u8 {
    for (dirs) |dir| {
        const candidate = try std.fs.path.join(arena, &.{ dir, "git" });
        if (try mayRun(arena, candidate, workspaces, avoid)) return candidate;
    }
    return null;
}

fn mayRun(arena: std.mem.Allocator, candidate: []const u8, workspaces: []const []const u8, avoid: []const []const u8) error{OutOfMemory}!bool {
    if (!try runsOutside(arena, candidate, workspaces)) return false;
    if (try runsOutside(arena, candidate, avoid) and !try leadsThrough(arena, candidate, avoid)) return true;
    return userCannotReplace(arena, candidate);
}

fn refusal(arena: std.mem.Allocator, dirs: []const []const u8, avoid: []const []const u8) error{OutOfMemory}!?[]const u8 {
    for (dirs) |dir| {
        const candidate = try std.fs.path.join(arena, &.{ dir, "git" });
        if (!try runsOutside(arena, candidate, &.{}) or try mayRun(arena, candidate, &.{}, avoid)) continue;
        return try std.fmt.allocPrint(arena, "Git was not started: {s} is in, or a link through, a directory sandboxed commands may write, and there is no other git. Install Git in a system directory, or take that directory out of sandbox.filesystem.allowWrite and --add-dir.", .{candidate});
    }
    return null;
}

fn runsOutside(arena: std.mem.Allocator, candidate: []const u8, workspaces: []const []const u8) error{OutOfMemory}!bool {
    const candidate_z = try arena.dupeZ(u8, candidate);
    const mode = pfs.statMode(candidate_z.ptr, true) orelse return false;
    if (mode & 0o170000 != 0o100000 or mode & 0o111 == 0) return false;
    const target = (try physicalPath(arena, candidate)) orelse return false;
    const dir = (try physicalPath(arena, std.fs.path.dirname(candidate) orelse return false)) orelse return false;
    for (workspaces) |workspace| if (isWithin(workspace, target) or isWithin(workspace, dir)) return false;
    return true;
}

fn isWithin(root: []const u8, path: []const u8) bool {
    if (path.len < root.len) return false;
    const head = path[0..root.len];
    if (!(if (builtin.os.tag == .macos) std.ascii.eqlIgnoreCase(head, root) else std.mem.eql(u8, head, root))) return false;
    return path.len == root.len or root[root.len - 1] == '/' or path[root.len] == '/';
}

fn workspacesAround(arena: std.mem.Allocator, starts: []const []const u8) error{OutOfMemory}![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (starts) |start| {
        const here = (try physicalPath(arena, start)) orelse continue;
        if (std.mem.eql(u8, here, "/")) continue;
        try out.append(arena, here);
        var current = here;
        while (true) {
            const marker = try std.fs.path.joinZ(arena, &.{ current, ".git" });
            if (pfs.statNoFollow(marker.ptr)) |stat| {
                try out.append(arena, current);
                if (stat.kind == .regular) if (try mainCheckout(arena, current, marker)) |main| try out.append(arena, main);
                break;
            } else |_| {}
            const parent = std.fs.path.dirname(current) orelse break;
            if (std.mem.eql(u8, parent, "/")) break;
            current = parent;
        }
    }
    return out.items;
}

fn mainCheckout(arena: std.mem.Allocator, checkout: []const u8, marker: [:0]const u8) error{OutOfMemory}!?[]const u8 {
    const fd = pfs.openZ(marker, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true, .NONBLOCK = true }, 0) catch return null;
    defer _ = pfs.close(fd);
    var buf: [std.fs.max_path_bytes + 16]u8 = undefined;
    const n = pfs.readZ(fd, &buf) catch return null;
    const line = std.mem.sliceTo(buf[0..n], '\n');
    if (!std.mem.startsWith(u8, line, "gitdir:")) return null;
    const named = std.mem.trim(u8, line["gitdir:".len..], " \t\r");
    const at = std.mem.lastIndexOf(u8, named, "/.git/worktrees/") orelse return null;
    return physicalPath(arena, try std.fs.path.resolve(arena, &.{ checkout, named[0..at] }));
}

fn physicalPath(arena: std.mem.Allocator, path: []const u8) error{OutOfMemory}!?[]const u8 {
    const path_z = try arena.dupeZ(u8, path);
    var buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const physical = pfs.finalPath(path_z.ptr, &buf) orelse return null;
    return try arena.dupe(u8, std.mem.span(physical));
}

test "the controller finds git on the session's PATH, never inside a workspace" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    for ([_][]const u8{ "repo/.git/worktrees/w", "repo/bin", "repo/deep", "tree", "installed" }) |dir| try tmp.dir.createDirPath(io, dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "tree/.git", .data = try std.fmt.allocPrint(arena, "gitdir: {s}/repo/.git/worktrees/w\n", .{root}) });
    for ([_][]const u8{ "repo/bin/git", "installed/git" }) |file| try tmp.dir.writeFile(io, .{ .sub_path = file, .data = "", .flags = .{ .permissions = .executable_file } });
    try tmp.dir.symLink(io, "repo/bin", "linked", .{ .is_directory = true });

    for ([_][]const u8{ "repo", "repo/deep", "tree" }) |inside| {
        const workspaces = try workspacesAround(arena, &.{try std.fs.path.join(arena, &.{ root, inside })});
        for ([_][]const u8{ "repo/bin/git", "linked/git" }) |planted|
            try std.testing.expect(!try runsOutside(arena, try std.fs.path.join(arena, &.{ root, planted }), workspaces));
        try std.testing.expect(try runsOutside(arena, try std.fs.path.join(arena, &.{ root, "installed/git" }), workspaces));
        try std.testing.expect(!try runsOutside(arena, try std.fs.path.join(arena, &.{ root, "installed/none" }), workspaces));
    }
}

test "the git a sandboxed session starts is in no directory its commands may write, and no link leads through one" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    for ([_][]const u8{ "open/bin", "plain", "file-link", "hop" }) |dir| try tmp.dir.createDirPath(io, dir);
    for ([_][]const u8{ "open/bin/git", "plain/git" }) |file| try tmp.dir.writeFile(io, .{ .sub_path = file, .data = "", .flags = .{ .permissions = .executable_file } });
    try tmp.dir.symLink(io, "../open/bin/git", "file-link/git", .{});
    try tmp.dir.symLink(io, "open/bin", "dir-link", .{ .is_directory = true });
    try tmp.dir.symLink(io, "../plain/git", "open/back", .{});
    try tmp.dir.symLink(io, "../open/back", "hop/git", .{});
    try tmp.dir.symLink(io, "open", "alias", .{ .is_directory = true });

    const open = try settledPath(arena, try std.fs.path.join(arena, &.{ root, "alias" }));
    const avoid = [_][]const u8{open};
    const plain = try std.fs.path.join(arena, &.{ root, "plain" });
    for ([_][]const u8{ "open/bin", "file-link", "dir-link", "hop", "alias/bin" }) |first| {
        errdefer std.debug.print("{s}\n", .{first});
        const dir = try std.fs.path.join(arena, &.{ root, first });
        try std.testing.expectEqualStrings(try std.fs.path.join(arena, &.{ plain, "git" }), (try choose(arena, &.{ dir, plain }, &.{}, &avoid)).?);
        try std.testing.expect(try choose(arena, &.{dir}, &.{}, &avoid) == null);
        try std.testing.expect(std.mem.indexOf(u8, (try refusal(arena, &.{dir}, &avoid)).?, first) != null);
    }
    try std.testing.expect(try refusal(arena, &.{plain}, &avoid) == null);
}

test "a directory commands may write is remembered by its physical path, before it exists too" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings("/nowhere-here/bin", try settledPath(arena, "/nowhere-here/x/../bin"));
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    const later = try std.fs.path.join(arena, &.{ root, "later/bin" });
    try noteWritable(&.{ later, "relative" });
    const noted = try notedWritable(arena);
    for (noted) |dir| try std.testing.expect(std.fs.path.isAbsolute(dir));
    try std.testing.expect(try leadsThrough(arena, try std.fs.path.join(arena, &.{ later, "git" }), noted));
}

test "a sandboxed session looks past the system's stub on macOS until the PATH has been tried" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const dirs = try searchDirs(arena_state.allocator(), .sandboxed, "/opt/x/bin:relative:/usr/bin/:/bin:/usr/local/bin");
    const wanted: []const []const u8 = if (builtin.os.tag == .macos)
        &(developer_dirs ++ [_][]const u8{ "/opt/x/bin", "/usr/local/bin", "/usr/bin", "/bin" })
    else
        &.{ "/usr/bin", "/bin", "/opt/x/bin", "/usr/bin/", "/bin", "/usr/local/bin" };
    try std.testing.expectEqual(wanted.len, dirs.len);
    for (wanted, dirs) |want, dir| try std.testing.expectEqualStrings(want, dir);
}

test "a program the user cannot replace may run although commands may write everywhere" {
    if (builtin.os.tag == .windows or std.c.geteuid() == 0) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expect(try mayRun(arena, "/bin/ls", &.{}, &.{"/"}));
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "git", .data = "", .flags = .{ .permissions = .executable_file } });
    try tmp.dir.symLink(std.testing.io, "/bin/ls", "linked", .{});
    for ([_][]const u8{ "git", "linked" }) |name| {
        const own = try arena.dupeZ(u8, try std.fs.path.join(arena, &.{ root, name }));
        if (std.mem.eql(u8, name, "git")) try std.testing.expectEqual(@as(c_int, 0), pfs.chmod(own.ptr, 0o555));
        try std.testing.expect(!try mayRun(arena, own, &.{}, &.{"/"}));
    }
}

test "a session without a sandbox keeps its lookup when another in the process has one" {
    if (builtin.os.tag == .windows or !pfs.exists("/usr/bin/git")) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    try noteWritable(&.{root});
    const line = try argvWith(arena, .system_first, "/", &.{ "rev-parse", "HEAD" }, .disabled, .stay_out, null);
    try std.testing.expectEqualStrings("/usr/bin/git", std.mem.span(line[1].?));
}

fn push(gpa: std.mem.Allocator, items: *std.ArrayList([]const u8), arg: []const u8) error{OutOfMemory}!void {
    const owned = try gpa.dupe(u8, arg);
    errdefer gpa.free(owned);
    try items.append(gpa, owned);
}

test "the system's git comes first where the caller asks for it, and the session's PATH where it does not" {
    if (builtin.os.tag == .windows or !pfs.exists("/usr/bin/git")) return error.SkipZigTest;
    const system = try executable(std.testing.allocator, .system_first, "/");
    defer std.testing.allocator.free(system);
    try std.testing.expectEqualStrings("/usr/bin/git", system);
    try std.testing.expectEqual(@as(usize, 0), Lookup.session_path.dirs().len);
}
