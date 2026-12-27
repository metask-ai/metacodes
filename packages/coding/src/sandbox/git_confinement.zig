const std = @import("std");
const builtin = @import("builtin");
const platform = @import("platform");
const pfs = platform.fs;
const process = platform.process;
const log = @import("metacodes-base").util.log;
const base_fs = @import("metacodes-base").util.fs;
const controller_git = @import("metacodes-base").util.controller_git;
const AbortSignal = @import("metacodes-base").util.abort.AbortSignal;
const guard_sandbox = @import("metacodes-guard").sandbox;
const hidden_paths = guard_sandbox.hidden_paths;
const SandboxSettings = guard_sandbox.config.SandboxSettings;
const filesystem = @import("filesystem.zig");
const ToolContext = @import("../tools/context.zig").ToolContext;

pub const Error = error{
    OutOfMemory,
    Aborted,
    GitFailed,
    WorkspaceHidden,
    HiddenPathsMoved,
    UnsupportedRepositoryLayout,
};

pub const Movement = hidden_paths.Movement;
pub const Watch = hidden_paths.Watch;

pub const Hidden = struct {
    excludes: []const []const u8 = &.{},
    paths: []const Path = &.{},

    pub const Path = struct { relative: []const u8, absolute: []const u8 };

    pub fn holds(self: Hidden, relative: []const u8) bool {
        for (self.paths) |path| if (isWithin(path.relative, relative)) return true;
        return false;
    }
};

pub const Unseen = struct {
    path: []const u8,
    movement: Movement,

    pub fn describe(self: Unseen) []const u8 {
        return switch (self.movement) {
            .unchanged => "its size and times are as they were when the run started",
            .changed => "its size or times changed during the run",
            .unknown => "whether it changed is unknown",
        };
    }
};

pub const Place = union(enum) { host, confined: []const []const u8 };

pub const Call = struct {
    repo: []const u8,
    args: []const []const u8,
    place: Place = .host,
    index: ?[]const u8 = null,
    env: []const []const u8 = &.{},
    stdin: ?[]const u8 = null,
    timeout_ms: u64 = 60_000,
    max_bytes: usize = 64 * 1024 * 1024,
    submodules: controller_git.Submodules = .stay_out,
    abort: ?*const AbortSignal = null,
};

pub const Output = struct {
    gpa: std.mem.Allocator,
    exit_code: i32,
    stdout: []u8,
    stderr: []u8,

    pub fn deinit(self: *Output) void {
        self.gpa.free(self.stdout);
        self.gpa.free(self.stderr);
        self.* = undefined;
    }
};

pub const GitConfinement = struct {
    sandbox: ?*const SandboxSettings = null,
    home_dir: []const u8 = "",
    watch: ?*const Watch = null,
    host_lookup: ?controller_git.Lookup = null,

    pub fn isOn(self: GitConfinement) bool {
        return guard_sandbox.config.isOn(self.sandbox);
    }

    pub fn programs(self: GitConfinement) controller_git.RepositoryPrograms {
        return .disabledWhen(self.isOn());
    }

    fn noteWritable(self: GitConfinement, repo: []const u8) error{OutOfMemory}!void {
        if (self.isOn()) try guard_sandbox.exec.noteWritable(self.sandbox.?, repo, self.home_dir, &.{});
    }

    fn lookup(self: GitConfinement, without_sandbox: controller_git.Lookup) controller_git.Lookup {
        return if (self.isOn()) .sandboxed else self.host_lookup orelse without_sandbox;
    }

    pub fn wrap(self: GitConfinement, allocator: std.mem.Allocator, repo: []const u8, writable: []const []const u8, argv: []const ?[*:0]const u8) !?filesystem.SearchCommand {
        var ctx = ToolContext.simple(allocator);
        ctx.sandbox = self.sandbox;
        ctx.home_dir = self.home_dir;
        ctx.cwd_abs = repo;
        return filesystem.wrapArgvWithin(&ctx, argv, .{ .only = writable });
    }

    pub fn run(self: GitConfinement, gpa: std.mem.Allocator, call: Call) Error!Output {
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        try self.noteWritable(call.repo);
        const plain = try controller_git.argvWith(arena, self.lookup(.system_first), call.repo, call.args, .disabled, call.submodules, call.abort);
        var argv: std.ArrayList(?[*:0]const u8) = .empty;
        try argv.append(arena, plain[0]);
        if (call.index) |index| try argv.append(arena, (try std.fmt.allocPrintSentinel(arena, "GIT_INDEX_FILE={s}", .{index}, 0)).ptr);
        for (call.env) |assignment| try argv.append(arena, (try arena.dupeZ(u8, assignment)).ptr);
        try argv.append(arena, plain[1]);
        if (call.index != null) try argv.appendSlice(arena, &.{ "-c", "core.splitIndex=false" });
        try argv.appendSlice(arena, plain[2..]);

        return self.start(gpa, call.repo, argv.items, call.place, call.stdin, call.timeout_ms, call.max_bytes, .complete, call.abort);
    }

    fn start(self: GitConfinement, gpa: std.mem.Allocator, repo: []const u8, argv: []const ?[*:0]const u8, place: Place, stdin: ?[]const u8, timeout_ms: u64, max_bytes: usize, wanted: enum { complete, partial }, abort: ?*const AbortSignal) Error!Output {
        var confined: ?filesystem.SearchCommand = switch (place) {
            .host => null,
            .confined => |writable| self.wrap(gpa, repo, writable, argv) catch |err|
                return if (err == error.OutOfMemory) error.OutOfMemory else error.GitFailed,
        };
        defer if (confined) |*command| command.deinit();
        const command: []const ?[*:0]const u8 = if (confined) |wrapped| wrapped.argv else argv;
        var described: [1024]u8 = undefined;
        log.info("spawn", "exec argv=[{s}] timeout_ms={d}", .{ process.describeArgv(&described, command), timeout_ms });
        const captured = process.captureWithSpawnRetry(command, gpa, .{
            .timeout_ms = timeout_ms,
            .max_bytes = max_bytes,
            .want_stderr = true,
            .stdin_data = stdin,
            .abort_ctx = @ptrCast(abort),
            .abort_poll = if (abort != null) controller_git.pollAbort else null,
        }) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.Aborted => error.Aborted,
            else => error.GitFailed,
        };
        var out = Output{ .gpa = gpa, .exit_code = captured.exit_code, .stdout = captured.stdout, .stderr = captured.stderr };
        if (wanted == .complete and !captured.capture_complete) {
            out.deinit();
            return error.GitFailed;
        }
        return out;
    }

    pub fn text(self: GitConfinement, gpa: std.mem.Allocator, call: Call) Error![]u8 {
        var out = try self.run(gpa, call);
        defer out.deinit();
        if (out.exit_code != 0) {
            log.warn("sandbox", "Git {s} failed in {s}: {s}", .{ call.args[0], call.repo, std.mem.trimEnd(u8, out.stderr, "\r\n") });
            return error.GitFailed;
        }
        return gpa.dupe(u8, std.mem.trimEnd(u8, out.stdout, "\r\n "));
    }

    pub fn hiddenIn(self: GitConfinement, arena: std.mem.Allocator, repo: []const u8, abort: ?*const AbortSignal) Error!Hidden {
        const sandbox = self.sandbox orelse return .{};
        if (!sandbox.enabled or sandbox.deny_read.len == 0) return .{};
        const here = (try physicalPath(arena, repo)) orelse return error.GitFailed;
        const top = try self.topOf(arena, repo, abort);
        var excludes: std.ArrayList([]const u8) = .empty;
        var paths: std.ArrayList(Hidden.Path) = .empty;
        for (sandbox.deny_read) |raw| {
            const expanded = try hidden_paths.expandHome(arena, raw, self.home_dir);
            const settled = std.fs.path.isAbsolute(expanded);
            const absolute = if (settled) expanded else try std.fs.path.resolve(arena, &.{ here, expanded });
            if (!meets(top, absolute) and !meets(top, try hidden_paths.settledForm(arena, absolute))) continue;
            if (!try hidden_paths.stillSettled(arena, absolute)) {
                if (settled or !listed(sandbox.deny_read, try hidden_paths.settledForm(arena, absolute))) return error.HiddenPathsMoved;
                continue;
            }
            if (isWithin(absolute, top)) return error.WorkspaceHidden;
            if (!isWithin(top, absolute)) continue;
            const relative = std.mem.trimStart(u8, absolute[top.len..], "/");
            const repeated = for (paths.items) |path| {
                if (std.mem.eql(u8, path.relative, relative)) break true;
            } else false;
            if (repeated) continue;
            try paths.append(arena, .{ .relative = relative, .absolute = absolute });
            try excludes.append(arena, try excluding(arena, relative));
        }
        return .{ .excludes = excludes.items, .paths = paths.items };
    }

    pub fn unseen(self: GitConfinement, arena: std.mem.Allocator, repo: []const u8, abort: ?*const AbortSignal) Error![]const Unseen {
        const hidden = try self.hiddenIn(arena, repo, abort);
        var out: std.ArrayList(Unseen) = .empty;
        for (hidden.paths) |path| {
            const movement: Movement = if (self.watch) |watch| try watch.movement(path.absolute) else .unknown;
            const path_z = try arena.dupeZ(u8, path.absolute);
            const present = pfs.pathKindNoFollow(path_z.ptr) != .missing;
            if (!present and movement != .changed) {
                const tracked = try self.text(arena, .{ .repo = repo, .args = &.{ "ls-files", "-z", "--", try including(arena, path.relative) }, .abort = abort });
                if (tracked.len == 0) continue;
            }
            try out.append(arena, .{ .path = path.relative, .movement = movement });
        }
        return out.items;
    }

    pub fn changedHidden(self: GitConfinement, gpa: std.mem.Allocator, repo: []const u8, abort: ?*const AbortSignal) error{ OutOfMemory, Aborted }!?[]u8 {
        if (self.watch == null) return null;
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const paths = self.unseen(arena, repo, abort) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.Aborted => error.Aborted,
            error.HiddenPathsMoved => try gpa.dupe(u8, try self.movedPath(arena)),
            error.GitFailed, error.WorkspaceHidden, error.UnsupportedRepositoryLayout => null,
        };
        var changed: std.ArrayList([]const u8) = .empty;
        for (paths) |path| if (path.movement == .changed) try changed.append(arena, path.path);
        return if (changed.items.len > 0) try std.mem.join(gpa, ", ", changed.items) else null;
    }

    fn movedPath(self: GitConfinement, arena: std.mem.Allocator) error{OutOfMemory}![]const u8 {
        for (self.sandbox.?.deny_read) |path| {
            if (std.fs.path.isAbsolute(path) and !try hidden_paths.stillSettled(arena, path)) return path;
        }
        return "a denyRead path";
    }

    pub fn walk(self: GitConfinement, gpa: std.mem.Allocator, repo: []const u8, args: []const []const u8, scope: enum { whole_repository, as_given }, limits: struct { timeout_ms: u64, max_bytes: usize, lookup: controller_git.Lookup = .system_first }, abort: ?*const AbortSignal) Error!Output {
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const hidden = try self.hiddenIn(arena, repo, abort);
        const whole: []const []const u8 = if (scope == .whole_repository and hidden.excludes.len > 0) &.{ "--", ":/" } else &.{};
        const all_args = try std.mem.concat(arena, []const u8, &.{ args, whole, hidden.excludes });
        try self.noteWritable(repo);
        const plain = try controller_git.argvWith(arena, self.lookup(limits.lookup), repo, all_args, self.programs(), .stay_out, abort);
        const argv = if (self.isOn()) plain else try std.mem.concat(arena, ?[*:0]const u8, &.{ plain[0..2], &.{ "-c", "core.fsmonitor=false" }, plain[2..] });
        return self.start(gpa, repo, argv, .{ .confined = &.{} }, null, limits.timeout_ms, limits.max_bytes, .partial, abort);
    }

    fn topOf(self: GitConfinement, arena: std.mem.Allocator, repo: []const u8, abort: ?*const AbortSignal) Error![]const u8 {
        const named = try self.text(arena, .{ .repo = repo, .args = &.{ "rev-parse", "--show-toplevel" }, .abort = abort });
        return (try physicalPath(arena, named)) orelse error.GitFailed;
    }
};

fn listed(paths: []const []const u8, wanted: []const u8) bool {
    for (paths) |path| if (std.mem.eql(u8, path, wanted)) return true;
    return false;
}

const any_case = if (builtin.os.tag == .macos) ",icase" else "";

fn excluding(arena: std.mem.Allocator, relative: []const u8) error{OutOfMemory}![]const u8 {
    return std.fmt.allocPrint(arena, ":(top,exclude,literal" ++ any_case ++ "){s}", .{relative});
}

fn including(arena: std.mem.Allocator, relative: []const u8) error{OutOfMemory}![]const u8 {
    return std.fmt.allocPrint(arena, ":(top,literal" ++ any_case ++ "){s}", .{relative});
}

fn isWithin(root: []const u8, path: []const u8) bool {
    if (path.len < root.len) return false;
    const head = path[0..root.len];
    const same = if (builtin.os.tag == .macos) std.ascii.eqlIgnoreCase(head, root) else std.mem.eql(u8, head, root);
    return same and (path.len == root.len or root[root.len - 1] == '/' or path[root.len] == '/');
}

fn meets(a: []const u8, b: []const u8) bool {
    return isWithin(a, b) or isWithin(b, a);
}

fn physicalPath(arena: std.mem.Allocator, path: []const u8) error{OutOfMemory}!?[]const u8 {
    const path_z = try arena.dupeZ(u8, path);
    var buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const physical = pfs.finalPath(path_z.ptr, &buf) orelse return null;
    return try arena.dupe(u8, std.mem.span(physical));
}

pub const Start = union(enum) { empty, commit: []const u8, index: []const u8 };

pub const Staging = struct {
    repo: []const u8,
    state_dir: []const u8,
    start: Start,
    renormalize: bool = false,
    keep_index: ?[:0]const u8 = null,
    timeout_ms: u64 = 60_000,
};

pub fn stageWorkspace(gpa: std.mem.Allocator, confinement: GitConfinement, staging: Staging, abort: ?*const AbortSignal) Error![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const top = try confinement.topOf(arena, staging.repo, abort);

    const walk_dir = try freshDir(arena, staging.state_dir, "walk");
    defer removeTree(gpa, walk_dir);
    const walk_index = try std.fs.path.joinZ(arena, &.{ walk_dir, "index" });
    switch (staging.start) {
        .empty => {},
        .commit => |commit| _ = try confinement.text(arena, .{ .repo = staging.repo, .args = &.{ "read-tree", commit }, .index = walk_index, .timeout_ms = staging.timeout_ms, .abort = abort }),
        .index => |bytes| try writeNew(arena, walk_index, bytes),
    }

    const hidden = try confinement.hiddenIn(arena, staging.repo, abort);
    const nested: []const []const u8 = if (confinement.isOn()) try nestedCheckouts(arena, confinement, staging.repo, top, walk_index, abort) else &.{};
    var pathspec: std.ArrayList([]const u8) = .empty;
    if ((try physicalPath(arena, staging.state_dir))) |state_dir| if (isWithin(top, state_dir) and state_dir.len > top.len)
        try pathspec.append(arena, try excluding(arena, std.mem.trimStart(u8, state_dir[top.len..], "/")));
    try pathspec.appendSlice(arena, hidden.excludes);
    for (nested) |path| try pathspec.append(arena, try excluding(arena, path));
    if (pathspec.items.len > 0) try pathspec.insertSlice(arena, 0, &.{ "--", ":/" });

    const writable: []const []const u8 = if (confinement.isOn()) &.{ walk_dir, try objectsDir(arena, confinement, top, abort) } else &.{};
    const passes: []const []const []const u8 = if (staging.renormalize) &.{ &.{ "add", "--renormalize", "-A" }, &.{ "add", "-A" } } else &.{&.{ "add", "-A" }};
    for (passes) |pass| _ = try confinement.text(arena, .{
        .repo = staging.repo,
        .args = try std.mem.concat(arena, []const u8, &.{ pass, pathspec.items }),
        .index = walk_index,
        .place = .{ .confined = writable },
        .timeout_ms = staging.timeout_ms,
        .abort = abort,
    });

    const index = try freshName(arena, staging.state_dir, "index");
    defer pfs.unlinkPath(index.ptr) catch {};
    const staged = pfs.pathKindNoFollow(walk_index.ptr) != .missing;
    if (staged) try copyOut(arena, walk_index, index);
    for (nested) |path| try stageNestedHead(arena, confinement, staging.repo, top, path, index, abort);
    const tree = try confinement.text(gpa, .{ .repo = staging.repo, .args = &.{"write-tree"}, .index = index, .timeout_ms = staging.timeout_ms, .abort = abort });
    errdefer gpa.free(tree);
    if (staging.keep_index) |kept| {
        if (pfs.pathKindNoFollow(index.ptr) == .missing) {
            pfs.unlinkPath(kept.ptr) catch {};
        } else if (pfs.renameReplace(index.ptr, kept.ptr) != 0) return error.GitFailed;
    }
    return tree;
}

fn nestedCheckouts(arena: std.mem.Allocator, confinement: GitConfinement, repo: []const u8, top: []const u8, index: []const u8, abort: ?*const AbortSignal) Error![]const []const u8 {
    const listing = try confinement.run(arena, .{ .repo = top, .args = &.{ "ls-files", "--stage", "-z" }, .index = index, .abort = abort });
    if (listing.exit_code != 0) {
        log.warn("sandbox", "Git ls-files failed in {s}: {s}", .{ repo, listing.stderr });
        return error.GitFailed;
    }
    var out: std.ArrayList([]const u8) = .empty;
    var entries = std.mem.splitScalar(u8, listing.stdout, 0);
    while (entries.next()) |entry| {
        if (!std.mem.startsWith(u8, entry, "160000 ")) continue;
        const tab = std.mem.indexOfScalar(u8, entry, '\t') orelse return error.GitFailed;
        const path = entry[tab + 1 ..];
        const marker = try std.fs.path.joinZ(arena, &.{ top, path, ".git" });
        if (pfs.pathKindNoFollow(marker.ptr) != .missing) try out.append(arena, path);
    }
    return out.items;
}

fn stageNestedHead(arena: std.mem.Allocator, confinement: GitConfinement, repo: []const u8, top: []const u8, path: []const u8, index: []const u8, abort: ?*const AbortSignal) Error!void {
    const nested = try std.fs.path.join(arena, &.{ top, path });
    const head = try confinement.run(arena, .{ .repo = nested, .args = &.{ "rev-parse", "--verify", "-q", "HEAD^{commit}" }, .place = .{ .confined = &.{} }, .abort = abort });
    const commit = std.mem.trimEnd(u8, head.stdout, "\r\n");
    if (head.exit_code != 0 or !isObjectId(commit)) return error.GitFailed;
    const entry = try std.fmt.allocPrint(arena, "160000,{s},{s}", .{ commit, path });
    _ = try confinement.text(arena, .{ .repo = repo, .args = &.{ "update-index", "--add", "--cacheinfo", entry }, .index = index, .abort = abort });
}

fn isObjectId(value: []const u8) bool {
    if (value.len != 40 and value.len != 64) return false;
    for (value) |byte| if (!std.ascii.isDigit(byte) and !(byte >= 'a' and byte <= 'f')) return false;
    return true;
}

fn objectsDir(arena: std.mem.Allocator, confinement: GitConfinement, repo: []const u8, abort: ?*const AbortSignal) Error![]const u8 {
    const named = try confinement.text(arena, .{ .repo = repo, .args = &.{ "rev-parse", "--path-format=absolute", "--git-common-dir" }, .abort = abort });
    const common = (try physicalPath(arena, named)) orelse return error.GitFailed;
    const expected = guard_sandbox.exec.repositoryGitDir(arena, repo) orelse {
        log.warn("sandbox", "the sandbox does not support the git directory layout of {s}", .{repo});
        return error.UnsupportedRepositoryLayout;
    };
    const objects = try std.fs.path.join(arena, &.{ common, "objects" });
    const physical = (try physicalPath(arena, objects)) orelse return error.GitFailed;
    if (!std.mem.eql(u8, common, expected) or !std.mem.eql(u8, objects, physical)) {
        log.warn("sandbox", "the object store of {s} is not inside its git directory", .{repo});
        return error.UnsupportedRepositoryLayout;
    }
    return objects;
}

pub fn initRepository(gpa: std.mem.Allocator, confinement: GitConfinement, from: []const u8, path: []const u8, object_id: []const u8, shape: enum { bare, checkout }, abort: ?*const AbortSignal) Error!void {
    var args: [5][]const u8 = undefined;
    var list: std.ArrayList([]const u8) = .initBuffer(&args);
    list.appendSliceAssumeCapacity(&.{ "init", "-q" });
    if (object_id.len == 64) list.appendAssumeCapacity("--object-format=sha256");
    if (shape == .bare) list.appendAssumeCapacity("--bare");
    list.appendAssumeCapacity(path);
    gpa.free(try confinement.text(gpa, .{ .repo = from, .args = list.items, .abort = abort }));
}

pub const Pinned = struct {
    confinement: GitConfinement,
    source: []const u8,
    state_dir: []const u8,
    repo: []const u8,

    pub fn holdTrees(self: Pinned, gpa: std.mem.Allocator, trees: []const []const u8, abort: ?*const AbortSignal) Error!void {
        return self.hold(gpa, &.{"--revs"}, trees, abort);
    }

    pub fn holdCommit(self: Pinned, gpa: std.mem.Allocator, commit: []const u8, abort: ?*const AbortSignal) Error!void {
        return self.hold(gpa, &.{}, &.{commit}, abort);
    }

    fn hold(self: Pinned, gpa: std.mem.Allocator, selection: []const []const u8, roots: []const []const u8, abort: ?*const AbortSignal) Error!void {
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const timeout_ms = 180_000;
        const dir = try freshDir(arena, self.state_dir, "pack");
        defer removeTree(gpa, dir);
        const wanted = try std.mem.concat(arena, u8, &.{ try std.mem.join(arena, "\n", roots), "\n" });
        const name = try self.confinement.text(arena, .{
            .repo = self.source,
            .args = try std.mem.concat(arena, []const u8, &.{ &.{ "-c", "pack.packSizeLimit=0", "pack-objects", "--quiet" }, selection, &.{try std.fs.path.join(arena, &.{ dir, "pack" })} }),
            .stdin = wanted,
            .timeout_ms = timeout_ms,
            .abort = abort,
        });
        if (!isObjectId(name)) return error.GitFailed;
        const file = try std.fmt.allocPrint(arena, "pack-{s}.pack", .{name});
        const store = try self.confinement.text(arena, .{ .repo = self.repo, .args = &.{ "rev-parse", "--path-format=absolute", "--git-path", "objects/pack" }, .abort = abort });
        const made = try std.fs.path.joinZ(arena, &.{ dir, file });
        const held = try std.fs.path.joinZ(arena, &.{ store, file });
        if (pfs.exists(held.ptr)) return;
        if (pfs.renameReplace(made.ptr, held.ptr) != 0) return error.GitFailed;
        _ = try self.confinement.text(arena, .{ .repo = self.repo, .args = &.{ "index-pack", held }, .timeout_ms = timeout_ms, .abort = abort });
    }
};

pub const DirIdentity = struct {
    device: u64,
    inode: u64,

    pub fn of(gpa: std.mem.Allocator, path: []const u8) error{OutOfMemory}!?DirIdentity {
        const path_z = try gpa.dupeZ(u8, path);
        defer gpa.free(path_z);
        const stat = pfs.statNoFollow(path_z.ptr) catch return null;
        return if (stat.kind == .directory) .{ .device = stat.device, .inode = stat.inode } else null;
    }

    pub fn isStillAt(self: DirIdentity, gpa: std.mem.Allocator, path: []const u8) bool {
        const now = (of(gpa, path) catch return false) orelse return false;
        return now.device == self.device and now.inode == self.inode;
    }
};

const LAYOUT_NOTE = "While the sandbox is on, Git can write only to a repository whose .git is a directory, or to a linked worktree of one. This one is a submodule or keeps its Git directory elsewhere (--separate-git-dir), so ask the user to run this Git command.";
const TRANSPORT_NOTE = "This clone fetches missing objects on demand, and Git started here does not use the network while the sandbox is on. Ask the user to fetch them first.";

pub fn refusalNote(gpa: std.mem.Allocator, repo: []const u8, stderr: []const u8) ?[]const u8 {
    if (std.mem.indexOf(u8, stderr, "transport '") != null and std.mem.indexOf(u8, stderr, "not allowed") != null) return TRANSPORT_NOTE;
    const git_dir = guard_sandbox.exec.repositoryGitDir(gpa, repo) orelse return LAYOUT_NOTE;
    gpa.free(git_dir);
    return null;
}

pub fn freshDir(arena: std.mem.Allocator, parent: []const u8, kind: []const u8) Error![:0]u8 {
    const path = try freshName(arena, parent, kind);
    errdefer arena.free(path);
    if (pfs.mkdir(path.ptr, 0o700) != 0) return error.GitFailed;
    return path;
}

fn freshName(arena: std.mem.Allocator, parent: []const u8, kind: []const u8) Error![:0]u8 {
    var random: [8]u8 = undefined;
    if (!platform.rng.randomBytes(&random)) return error.GitFailed;
    return std.fmt.allocPrintSentinel(arena, "{s}/{s}-{x}", .{ parent, kind, &random }, 0);
}

pub fn writeNew(gpa: std.mem.Allocator, path: []const u8, bytes: []const u8) Error!void {
    const path_z = try gpa.dupeZ(u8, path);
    defer gpa.free(path_z);
    const fd = pfs.open(path_z.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true, .CLOEXEC = true }, 0o600);
    if (fd < 0) return error.GitFailed;
    defer _ = pfs.close(fd);
    if (!pfs.writeAll(fd, bytes)) return error.GitFailed;
}

pub fn readRegular(gpa: std.mem.Allocator, path: [:0]const u8) Error!?[]u8 {
    const max_bytes = 1024 * 1024 * 1024;
    const fd = openRegular(path);
    if (fd < 0) return if (pfs.pathKindNoFollow(path.ptr) == .missing) null else error.GitFailed;
    defer _ = pfs.close(fd);
    const info = pfs.fileInfo(fd) catch return error.GitFailed;
    if (!info.is_regular or info.size > max_bytes) return error.GitFailed;
    var bytes: std.ArrayList(u8) = .empty;
    errdefer bytes.deinit(gpa);
    var chunk: [64 * 1024]u8 = undefined;
    while (true) {
        const n = pfs.readZ(fd, &chunk) catch return error.GitFailed;
        if (n == 0) return try bytes.toOwnedSlice(gpa);
        if (bytes.items.len + n > max_bytes) return error.GitFailed;
        try bytes.appendSlice(gpa, chunk[0..n]);
    }
}

fn openRegular(path: [:0]const u8) pfs.Fd {
    const flags: pfs.O = if (builtin.os.tag == .windows)
        .{ .ACCMODE = .RDONLY, .NOFOLLOW = true, .CLOEXEC = true }
    else
        .{ .ACCMODE = .RDONLY, .NOFOLLOW = true, .NONBLOCK = true, .CLOEXEC = true };
    return pfs.open(path.ptr, flags, 0);
}

fn copyOut(arena: std.mem.Allocator, from: [:0]const u8, to: [:0]const u8) Error!void {
    const max_index_bytes = 1024 * 1024 * 1024;
    const source = openRegular(from);
    if (source < 0) return error.GitFailed;
    defer _ = pfs.close(source);
    const info = pfs.fileInfo(source) catch return error.GitFailed;
    if (!info.is_regular or info.size > max_index_bytes) return error.GitFailed;
    try writeNew(arena, to, "");
    const target = pfs.open(to.ptr, .{ .ACCMODE = .WRONLY, .NOFOLLOW = true, .CLOEXEC = true }, 0);
    if (target < 0) return error.GitFailed;
    defer _ = pfs.close(target);
    const chunk = try arena.alloc(u8, 256 * 1024);
    var copied: u64 = 0;
    while (true) {
        const n = pfs.readZ(source, chunk) catch return error.GitFailed;
        if (n == 0) break;
        copied += n;
        if (copied > max_index_bytes or !pfs.writeAll(target, chunk[0..n])) return error.GitFailed;
    }
    keepOlderTime(target, info.modified_wall_ns);
}

fn keepOlderTime(fd: pfs.Fd, modified_ns: i128) void {
    if (builtin.os.tag == .windows) return;
    const written = pfs.statFd(fd) catch return;
    if (modified_ns >= written.mtime_ns) return;
    const time: std.c.timespec = .{ .sec = @intCast(@divFloor(modified_ns, std.time.ns_per_s)), .nsec = @intCast(@mod(modified_ns, std.time.ns_per_s)) };
    _ = std.c.futimens(fd, &.{ time, time });
}

pub fn removeTree(gpa: std.mem.Allocator, path: []const u8) void {
    var io_runtime = platform.signal.threadedIo(gpa, .{});
    defer io_runtime.deinit();
    std.Io.Dir.cwd().deleteTree(io_runtime.io(), path) catch |err| log.warn("sandbox", "removing {s} failed: {s}", .{ path, @errorName(err) });
}

pub fn ensureDir(path: []const u8) Error!void {
    base_fs.mkdirParents(path) catch return error.GitFailed;
}
