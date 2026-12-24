//! AgentDef.isolation=worktree 生命周期。创建独立 git worktree；agent 完成后若无任何
//! 工作树或提交变化则自动移除，有变化则保留路径交给父 agent/用户验收。

const std = @import("std");
const teammate_process = @import("../swarm/teammate_process.zig");
const pfs = @import("platform").fs;
const git_confinement = @import("../sandbox/git_confinement.zig");
const GitConfinement = git_confinement.GitConfinement;
const controller_git = @import("metacodes-base").util.controller_git;
const AbortSignal = @import("metacodes-base").util.abort.AbortSignal;

pub const Worktree = struct {
    allocator: std.mem.Allocator,
    path: []u8,
    repo: []u8,
    branch: []u8,
    base_head: []u8,
    made: ?git_confinement.DirIdentity = null,
    confinement: GitConfinement = .{},
    finalized: bool = false,
    kept: ?bool = null,
    cleanup_complete: ?bool = null,

    pub fn create(
        allocator: std.mem.Allocator,
        /// Host state root: worktrees live under `<state_root>/worktrees`.
        state_root: []const u8,
        repo: []const u8,
        sandboxed: ?*const @import("../tools/context.zig").ToolContext,
        abort: anytype,
    ) !Worktree {
        if (state_root.len == 0 or repo.len == 0) return error.AgentWorktreeUnavailable;
        const id = @import("metacodes-kernel").session_id.gen();
        const slug = id.asSlice();
        const path = try std.fmt.allocPrint(allocator, "{s}/worktrees/agent-{s}", .{ state_root, slug });
        errdefer allocator.free(path);
        const repo_owned = try allocator.dupe(u8, repo);
        errdefer allocator.free(repo_owned);
        const branch = try std.fmt.allocPrint(allocator, "metacodes-agent-{s}", .{slug});
        errdefer allocator.free(branch);
        const home = try allocator.dupe(u8, if (sandboxed) |ctx| ctx.home_dir else "");
        errdefer allocator.free(home);
        const confinement: GitConfinement = .{ .sandbox = if (sandboxed) |ctx| ctx.sandbox else null, .home_dir = home };
        const base_head = gitOutput(confinement, allocator, repo, &.{ "rev-parse", "HEAD" }, abort) catch |err| {
            if (err == error.GitFailed and confinement.isOn()) if (sandboxed.?.error_detail) |slot| {
                var why_arena = std.heap.ArenaAllocator.init(allocator);
                defer why_arena.deinit();
                if (try controller_git.whyNone(why_arena.allocator(), repo)) |why|
                    slot.* = std.fmt.allocPrint(sandboxed.?.allocator, "the agent's Git worktree could not be created: {s}", .{why}) catch null;
            };
            return err;
        };
        errdefer allocator.free(base_head);

        var refusal: ?[]u8 = null;
        defer if (refusal) |reason| allocator.free(reason);
        teammate_process.createWorktreeExplained(allocator, path, branch, base_head, repo, if (sandboxed) |ctx| try @import("../sandbox/filesystem.zig").repositoryPrograms(ctx) else .configured, sandboxed, &refusal, abort) catch |err| {
            if (refusal) |reason| if (sandboxed) |ctx| if (@import("../sandbox/filesystem.zig").enabled(ctx)) if (ctx.error_detail) |slot| {
                slot.* = std.fmt.allocPrint(ctx.allocator, "the agent's Git worktree could not be created: {s}", .{reason}) catch null;
            };
            return err;
        };
        return .{
            .allocator = allocator,
            .path = path,
            .repo = repo_owned,
            .branch = branch,
            .base_head = base_head,
            .made = git_confinement.DirIdentity.of(allocator, path) catch null,
            .confinement = confinement,
        };
    }

    /// 返回 true 表示 worktree 有变化并被保留；false 表示干净且已移除。
    /// 检测失败时 fail-safe 保留，绝不误删 agent 产物。
    pub fn finalize(self: *Worktree, abort: anytype) bool {
        if (self.finalized) return self.kept orelse true;
        self.finalized = true;

        if (self.confinement.isOn() and (self.holdsSubmodules(abort) or self.holdsHiddenPaths(abort))) {
            self.kept = true;
            self.cleanup_complete = true;
            return true;
        }
        const status = self.statusOf(abort) catch {
            self.kept = true;
            self.cleanup_complete = false;
            return true;
        };
        defer self.allocator.free(status);
        const head = gitOutput(self.confinement, self.allocator, self.path, &.{ "rev-parse", "HEAD" }, abort) catch {
            self.kept = true;
            self.cleanup_complete = false;
            return true;
        };
        defer self.allocator.free(head);
        if (status.len != 0 or !std.mem.eql(u8, head, self.base_head)) {
            self.kept = true;
            self.cleanup_complete = true;
            return true;
        }

        if (self.made) |made| if (!made.isStillAt(self.allocator, self.path)) {
            self.kept = true;
            self.cleanup_complete = false;
            return true;
        };
        teammate_process.removeWorktreeStrict(self.allocator, self.path, self.repo, self.confinement.programs(), abort) catch {
            self.kept = true;
            self.cleanup_complete = false;
            return true;
        };
        deleteBranch(self.confinement, self.allocator, self.repo, self.branch, abort) catch {
            // removeWorktreeStrict proved the path is gone. Do not lie that
            // the worktree was kept merely because branch cleanup failed;
            // expose the incomplete cleanup as a separate status.
            self.kept = false;
            self.cleanup_complete = false;
            return false;
        };
        self.kept = false;
        self.cleanup_complete = true;
        return false;
    }

    fn statusOf(self: *const Worktree, abort: anytype) ![]u8 {
        if (!self.confinement.isOn()) return self.confinement.text(self.allocator, .{ .repo = self.path, .args = &.{ "status", "--porcelain" }, .submodules = .look, .timeout_ms = 30_000, .abort = abort });
        return self.confinement.text(self.allocator, .{ .repo = self.path, .args = &.{ "status", "--porcelain" }, .place = .{ .confined = &.{} }, .abort = abort });
    }

    fn holdsHiddenPaths(self: *const Worktree, abort: anytype) bool {
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const unseen = self.confinement.unseen(arena_state.allocator(), self.path, abort) catch return true;
        return unseen.len > 0;
    }

    fn holdsSubmodules(self: *const Worktree, abort: anytype) bool {
        const listing = gitOutput(self.confinement, self.allocator, self.path, &.{ "ls-files", "--stage", "-z" }, abort) catch return true;
        defer self.allocator.free(listing);
        var entries = std.mem.splitScalar(u8, listing, 0);
        while (entries.next()) |entry| {
            if (!std.mem.startsWith(u8, entry, "160000 ")) continue;
            const tab = std.mem.indexOfScalar(u8, entry, '\t') orelse return true;
            const marker = std.fmt.allocPrintSentinel(self.allocator, "{s}/{s}/.git", .{ self.path, entry[tab + 1 ..] }, 0) catch return true;
            defer self.allocator.free(marker);
            if (pfs.exists(marker.ptr)) return true;
        }
        return false;
    }

    pub fn deinit(self: *Worktree) void {
        self.allocator.free(self.path);
        self.allocator.free(self.repo);
        self.allocator.free(self.branch);
        self.allocator.free(self.base_head);
        self.allocator.free(self.confinement.home_dir);
        self.* = undefined;
    }
};

/// A disposable, git-isolated copy of a repository's working tree for the
/// isolated verifier (doc/ISOLATED_VERIFIER_DESIGN.md §2.3). Unlike
/// `Worktree` it snapshots the **working tree** (uncommitted and untracked,
/// not ignored), never writes the actor's index, `HEAD`, refs or stash, and is
/// a separate repository whose objects resolve read-only through
/// `objects/info/alternates`. It holds two host-written commits and no
/// history: `base` (the run-start `HEAD`'s tree) and `candidate` (tree **T**,
/// parent `base`). `finalize` always deletes it: a verifier's probes are not
/// products.
pub const Snapshot = struct {
    allocator: std.mem.Allocator,
    /// `<state_root>/verify/<id>`: holds the temporary index and the repository.
    root: []u8,
    /// `<root>/repo`: the snapshot repository, checked out at `candidate`.
    path: []u8,
    /// The actor repository (a copy of the path).
    repo: []u8,
    /// The run-start `HEAD` the snapshot diffs against; null = an empty base.
    base_head: ?[]u8,
    /// Tree id **T** of the actor's working tree at creation.
    tree: []u8,
    base: []u8,
    candidate: []u8,
    confinement: GitConfinement = .{},
    hidden_arena: std.heap.ArenaAllocator,
    unseen: []const git_confinement.Unseen,
    hidden_watch: git_confinement.Watch,
    finalized: bool = false,
    cleanup_complete: ?bool = null,

    pub const MESSAGE_BASE = "metacodes isolated verifier: base";
    pub const MESSAGE_CANDIDATE = "metacodes isolated verifier: candidate";

    pub fn create(
        allocator: std.mem.Allocator,
        state_root: []const u8,
        repo: []const u8,
        /// Run-start `HEAD` (recorded when the check gate is armed); null =
        /// the repository's current `HEAD`, or an empty base when unborn.
        base_head: ?[]const u8,
        confinement: GitConfinement,
        abort: anytype,
    ) !Snapshot {
        if (state_root.len == 0 or repo.len == 0) return error.SnapshotUnavailable;
        const id = @import("metacodes-kernel").session_id.gen();
        const slug = id.asSlice();
        const root = try std.fmt.allocPrint(allocator, "{s}/verify/{s}", .{ state_root, slug });
        errdefer allocator.free(root);
        const path = try std.fmt.allocPrint(allocator, "{s}/repo", .{root});
        errdefer allocator.free(path);
        const repo_owned = try allocator.dupe(u8, repo);
        errdefer allocator.free(repo_owned);
        const head: ?[]u8 = if (base_head) |h| try allocator.dupe(u8, h) else gitOutput(confinement, allocator, repo, &.{ "rev-parse", "--verify", "-q", "HEAD" }, abort) catch null;
        errdefer if (head) |h| allocator.free(h);

        var hidden_arena = std.heap.ArenaAllocator.init(allocator);
        errdefer hidden_arena.deinit();
        const hidden = try confinement.hiddenIn(hidden_arena.allocator(), repo, abort);
        const watched = try hidden_arena.allocator().alloc([]const u8, hidden.paths.len);
        for (watched, hidden.paths) |*slot, hidden_path| slot.* = hidden_path.absolute;
        var hidden_watch = try git_confinement.Watch.take(allocator, watched);
        errdefer hidden_watch.deinit();
        const unseen = try confinement.unseen(hidden_arena.allocator(), repo, abort);

        try git_confinement.ensureDir(root);
        var created = true;
        errdefer if (created) git_confinement.removeTree(allocator, root);

        const tree = try workingTree(allocator, repo, root, head, confinement, abort);
        errdefer allocator.free(tree);
        try git_confinement.initRepository(allocator, confinement, state_root, path, tree, .checkout, abort);
        const pinned: ?git_confinement.Pinned = if (confinement.isOn()) .{ .confinement = confinement, .source = repo, .state_dir = root, .repo = path } else null;
        if (pinned) |held| if (head) |h| try held.holdCommit(allocator, h, abort);
        const base_tree = if (head) |h| blk: {
            if (pinned != null) break :blk try recordedTree(confinement, allocator, path, h, abort);
            const spec = try std.fmt.allocPrint(allocator, "{s}^{{tree}}", .{h});
            defer allocator.free(spec);
            break :blk try gitOutput(confinement, allocator, repo, &.{ "rev-parse", spec }, abort);
        } else try emptyTree(confinement, allocator, repo, root, abort);
        defer allocator.free(base_tree);
        if (pinned) |held| try held.holdTrees(allocator, &.{ base_tree, tree }, abort);
        const source = if (pinned != null) path else repo;
        const base = try gitEnvOutput(confinement, allocator, source, &COMMIT_ENV, &.{ "commit-tree", "--no-gpg-sign", base_tree, "-m", MESSAGE_BASE }, abort);
        errdefer allocator.free(base);
        const candidate = try gitEnvOutput(confinement, allocator, source, &COMMIT_ENV, &.{ "commit-tree", "--no-gpg-sign", tree, "-p", base, "-m", MESSAGE_CANDIDATE }, abort);
        errdefer allocator.free(candidate);

        // Refs, stash and any object the verifier writes stay in the snapshot
        // repository. While the sandbox is on it holds its own copy of both
        // trees; otherwise it reads the source repository's objects.
        if (!confinement.isOn()) {
            const objects = try gitOutput(confinement, allocator, repo, &.{ "rev-parse", "--path-format=absolute", "--git-path", "objects" }, abort);
            defer allocator.free(objects);
            const alternates = try std.fmt.allocPrint(allocator, "{s}/.git/objects/info/alternates", .{path});
            defer allocator.free(alternates);
            const alternates_text = try std.fmt.allocPrint(allocator, "{s}\n", .{objects});
            defer allocator.free(alternates_text);
            try writeFresh(allocator, alternates, alternates_text);
        }
        // Refs are written as plain files and the work tree is filled by
        // `read-tree -u`: no ref transaction, no hooks, no reflog. The
        // snapshot is disposable, so nothing here needs git's durability.
        for ([_][2][]const u8{ .{ "refs/heads/base", base }, .{ "refs/heads/candidate", candidate } }) |ref| {
            const ref_path = try std.fmt.allocPrint(allocator, "{s}/.git/{s}", .{ path, ref[0] });
            defer allocator.free(ref_path);
            const ref_text = try std.fmt.allocPrint(allocator, "{s}\n", .{ref[1]});
            defer allocator.free(ref_text);
            try writeFresh(allocator, ref_path, ref_text);
        }
        const head_path = try std.fmt.allocPrint(allocator, "{s}/.git/HEAD", .{path});
        defer allocator.free(head_path);
        try writeFresh(allocator, head_path, "ref: refs/heads/candidate\n");
        const checkout = try confinement.text(allocator, .{ .repo = path, .args = &.{ "read-tree", "-u", "--reset", "candidate" }, .place = .{ .confined = &.{path} }, .abort = abort });
        allocator.free(checkout);
        created = false;
        return .{
            .allocator = allocator,
            .root = root,
            .path = path,
            .repo = repo_owned,
            .base_head = head,
            .tree = tree,
            .base = base,
            .candidate = candidate,
            .confinement = confinement,
            .hidden_arena = hidden_arena,
            .unseen = unseen,
            .hidden_watch = hidden_watch,
        };
    }

    /// Recompute the actor workspace's tree id (**T′**) the same way.
    /// Owned by the snapshot allocator.
    pub fn currentTree(self: *const Snapshot, abort: anytype) ![]u8 {
        return workingTree(self.allocator, self.repo, self.root, self.base_head, self.confinement, abort);
    }

    /// T′ = T. A failed recomputation counts as changed: the verdict would
    /// otherwise describe a tree nobody can confirm.
    pub fn workspaceUnchanged(self: *const Snapshot, abort: anytype) bool {
        const now = self.currentTree(abort) catch return false;
        defer self.allocator.free(now);
        if (!std.mem.eql(u8, now, self.tree)) return false;
        for (self.hidden_watch.entries) |entry| {
            if ((self.hidden_watch.movement(entry.path) catch return false) == .changed) return false;
        }
        return true;
    }

    /// Delete the snapshot whatever it contains. Returns `cleanup_complete`;
    /// a failed removal is reported, never fatal.
    pub fn finalize(self: *Snapshot) bool {
        if (self.finalized) return self.cleanup_complete orelse false;
        self.finalized = true;
        git_confinement.removeTree(self.allocator, self.root);
        const root_z = self.allocator.dupeZ(u8, self.root) catch {
            self.cleanup_complete = false;
            return false;
        };
        defer self.allocator.free(root_z);
        self.cleanup_complete = !pfs.exists(root_z.ptr);
        return self.cleanup_complete.?;
    }

    pub fn deinit(self: *Snapshot) void {
        if (!self.finalized) _ = self.finalize();
        self.allocator.free(self.root);
        self.allocator.free(self.path);
        self.allocator.free(self.repo);
        if (self.base_head) |h| self.allocator.free(h);
        self.allocator.free(self.tree);
        self.allocator.free(self.base);
        self.allocator.free(self.candidate);
        self.hidden_watch.deinit();
        self.hidden_arena.deinit();
        self.* = undefined;
    }
};

/// The repository's current `HEAD` commit, or null (no git, not a
/// repository, an unborn branch). Owned.
pub fn headOf(confinement: GitConfinement, allocator: std.mem.Allocator, repo: []const u8, abort: anytype) ?[]u8 {
    if (repo.len == 0) return null;
    return gitOutput(confinement, allocator, repo, &.{ "rev-parse", "--verify", "-q", "HEAD" }, abort) catch null;
}

/// Fixed identity and dates: the host's commits are byte-identical for the
/// same trees, and no user configuration is needed to write them.
const COMMIT_ENV = [_][]const u8{
    "GIT_AUTHOR_NAME=metacodes",
    "GIT_AUTHOR_EMAIL=verifier@metacodes.invalid",
    "GIT_AUTHOR_DATE=1700000000 +0000",
    "GIT_COMMITTER_NAME=metacodes",
    "GIT_COMMITTER_EMAIL=verifier@metacodes.invalid",
    "GIT_COMMITTER_DATE=1700000000 +0000",
};

/// Tree id of `repo`'s working tree (tracked plus untracked-not-ignored),
/// staged through a temporary index under `scratch`: the actor's index is
/// never read or written. `base_head` seeds the index (null = empty), so with
/// no files staged the result is the empty tree. `scratch`, when it lies
/// inside `repo`, is excluded.
fn workingTree(allocator: std.mem.Allocator, repo: []const u8, scratch: []const u8, base_head: ?[]const u8, confinement: GitConfinement, abort: ?*const AbortSignal) ![]u8 {
    return git_confinement.stageWorkspace(allocator, confinement, .{
        .repo = repo,
        .state_dir = scratch,
        .start = if (base_head) |head| .{ .commit = head } else .empty,
    }, abort);
}

/// The empty tree's id in `repo`'s object format (an unborn base).
fn emptyTree(confinement: GitConfinement, allocator: std.mem.Allocator, repo: []const u8, scratch: []const u8, abort: anytype) ![]u8 {
    const index = try std.fmt.allocPrint(allocator, "{s}/empty-index", .{scratch});
    defer allocator.free(index);
    const env_index = try std.fmt.allocPrint(allocator, "GIT_INDEX_FILE={s}", .{index});
    defer allocator.free(env_index);
    return gitEnvOutput(confinement, allocator, repo, &.{env_index}, &.{"write-tree"}, abort);
}

fn writeFresh(allocator: std.mem.Allocator, path: []const u8, bytes: []const u8) !void {
    const fresh = try std.fmt.allocPrintSentinel(allocator, "{s}.new", .{path}, 0);
    defer allocator.free(fresh);
    const path_z = try allocator.dupeZ(u8, path);
    defer allocator.free(path_z);
    try git_confinement.writeNew(allocator, fresh, bytes);
    if (pfs.renameReplace(fresh.ptr, path_z.ptr) != 0) return error.SnapshotUnavailable;
}

fn recordedTree(confinement: GitConfinement, allocator: std.mem.Allocator, repo: []const u8, commit: []const u8, abort: anytype) ![]u8 {
    const content = try gitOutput(confinement, allocator, repo, &.{ "cat-file", "commit", commit }, abort);
    defer allocator.free(content);
    const line = std.mem.sliceTo(content, '\n');
    if (!std.mem.startsWith(u8, line, "tree ")) return error.GitFailed;
    return allocator.dupe(u8, line["tree ".len..]);
}

fn gitOutput(
    confinement: GitConfinement,
    allocator: std.mem.Allocator,
    cwd: []const u8,
    args: []const []const u8,
    abort: anytype,
) ![]u8 {
    return gitEnvOutput(confinement, allocator, cwd, &.{}, args, abort);
}

/// `env <assignments> git -C <cwd> <args>`: the same capped, timed spawn for
/// every host git call; `env` carries per-call variables such as
/// `GIT_INDEX_FILE` without touching the process environment.
fn gitEnvOutput(
    confinement: GitConfinement,
    allocator: std.mem.Allocator,
    cwd: []const u8,
    env: []const []const u8,
    args: []const []const u8,
    abort: anytype,
) ![]u8 {
    return confinement.text(allocator, .{ .repo = cwd, .args = args, .env = env, .timeout_ms = 30_000, .abort = abort });
}

fn deleteBranch(confinement: GitConfinement, allocator: std.mem.Allocator, repo: []const u8, branch: []const u8, abort: anytype) !void {
    const out = try gitOutput(confinement, allocator, repo, &.{ "branch", "-D", branch }, abort);
    allocator.free(out);
}

// ── Snapshot tests ──────────────────────────────────────────────────────────

const testing = std.testing;

fn testGit(dir: []const u8, args: []const []const u8) ![]u8 {
    const identity = [_][]const u8{ "-c", "user.name=t", "-c", "user.email=t@t" };
    const with_identity = try std.mem.concat(testing.allocator, []const u8, &.{ &identity, args });
    defer testing.allocator.free(with_identity);
    return gitOutput(.{}, testing.allocator, dir, with_identity, null);
}

fn testWrite(dir: []const u8, name: []const u8, bytes: []const u8) !void {
    const path = try std.fmt.allocPrint(testing.allocator, "{s}/{s}", .{ dir, name });
    defer testing.allocator.free(path);
    const path_z = try testing.allocator.dupeZ(u8, path);
    defer testing.allocator.free(path_z);
    pfs.unlinkPath(path_z.ptr) catch {};
    try git_confinement.writeNew(testing.allocator, path, bytes);
}

fn testExists(dir: []const u8, name: []const u8) !bool {
    const path = try std.fmt.allocPrintSentinel(testing.allocator, "{s}/{s}", .{ dir, name }, 0);
    defer testing.allocator.free(path);
    return pfs.exists(path.ptr);
}

/// A repository with one commit, an ignore rule, a stash entry, a modified
/// tracked file, an untracked file and an ignored file.
fn testRepo(tmp: *std.testing.TmpDir, buf: *[std.fs.max_path_bytes]u8) ![]const u8 {
    const root = buf[0..try tmp.dir.realPath(testing.io, buf)];
    for ([_][]const []const u8{ &.{ "init", "-q" }, &.{ "config", "user.name", "t" }, &.{ "config", "user.email", "t@t" } }) |args| testing.allocator.free(try testGit(root, args));
    try testWrite(root, ".gitignore", "build/\n*.log\n");
    try testWrite(root, "lib.txt", "v1\n");
    for ([_][]const []const u8{ &.{ "add", "-A" }, &.{ "commit", "-q", "-m", "actor history message" } }) |args| testing.allocator.free(try testGit(root, args));
    try testWrite(root, "lib.txt", "stashed\n");
    testing.allocator.free(try testGit(root, &.{ "stash", "-q" }));
    try testWrite(root, "lib.txt", "v2\n");
    try testWrite(root, "new.txt", "untracked\n");
    try testWrite(root, "debug.log", "ignored\n");
    return root;
}

test "Worktree: two made one right after the other have their own directory and branch" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const repo = try testRepo(&tmp, &buf);
    try testWrite(repo, "a.txt", "one\n");
    for ([_][]const []const u8{ &.{ "add", "." }, &.{ "commit", "-qm", "one" } }) |args| gpa.free(try testGit(repo, args));
    var state_tmp = testing.tmpDir(.{});
    defer state_tmp.cleanup();
    var state_buf: [std.fs.max_path_bytes]u8 = undefined;
    const state_root = state_buf[0..try state_tmp.dir.realPath(testing.io, &state_buf)];
    var first = try Worktree.create(gpa, state_root, repo, null, null);
    defer first.deinit();
    var second = try Worktree.create(gpa, state_root, repo, null, null);
    defer second.deinit();
    try testing.expect(!std.mem.eql(u8, first.path, second.path));
    try testing.expect(!std.mem.eql(u8, first.branch, second.branch));
    try testing.expect(!first.finalize(null));
    try testing.expect(try testExists(second.path, "a.txt"));
    try testing.expect(!second.finalize(null));
}

test "Worktree: without a sandbox, work that is only in a submodule keeps the worktree" {
    const gpa = testing.allocator;
    for ([_][]const u8{ "s.txt", "new.txt" }) |edited| {
        errdefer std.debug.print("{s}\n", .{edited});
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const repo = try testRepo(&tmp, &buf);
        var sub_tmp = testing.tmpDir(.{});
        defer sub_tmp.cleanup();
        var sub_buf: [std.fs.max_path_bytes]u8 = undefined;
        const sub = sub_buf[0..try sub_tmp.dir.realPath(testing.io, &sub_buf)];
        for ([_][]const []const u8{ &.{ "init", "-q" }, &.{ "config", "user.name", "t" }, &.{ "config", "user.email", "t@t" } }) |args| gpa.free(try testGit(sub, args));
        try testWrite(sub, "s.txt", "one\n");
        for ([_][]const []const u8{ &.{ "add", "-A" }, &.{ "commit", "-q", "-m", "sub" } }) |args| gpa.free(try testGit(sub, args));
        const head = try testGit(sub, &.{ "rev-parse", "HEAD" });
        defer gpa.free(head);
        const entry = try std.fmt.allocPrint(gpa, "160000,{s},lib", .{head});
        defer gpa.free(entry);
        for ([_][]const []const u8{ &.{ "add", "-A" }, &.{ "update-index", "--add", "--cacheinfo", entry }, &.{ "commit", "-q", "-m", "lib" } }) |args| gpa.free(try testGit(repo, args));

        var state_tmp = testing.tmpDir(.{});
        defer state_tmp.cleanup();
        var state_buf: [std.fs.max_path_bytes]u8 = undefined;
        const state_root = state_buf[0..try state_tmp.dir.realPath(testing.io, &state_buf)];
        var worktree = try Worktree.create(gpa, state_root, repo, null, null);
        defer worktree.deinit();
        const lib = try std.fmt.allocPrintSentinel(gpa, "{s}/lib", .{worktree.path}, 0);
        defer gpa.free(lib);
        _ = pfs.rmdir(lib.ptr);
        try testClone(sub, lib);
        try testWrite(lib, edited, "work\n");
        try testing.expect(worktree.finalize(null));
        try testing.expectEqual(true, worktree.cleanup_complete);
        const kept = try std.fmt.allocPrint(gpa, "lib/{s}", .{edited});
        defer gpa.free(kept);
        try testing.expect(try testExists(worktree.path, kept));
    }
}

fn testClone(from: []const u8, to: []const u8) !void {
    const gpa = testing.allocator;
    const from_z = try gpa.dupeZ(u8, from);
    defer gpa.free(from_z);
    const to_z = try gpa.dupeZ(u8, to);
    defer gpa.free(to_z);
    const out = try @import("platform").process.capture(&.{ "/usr/bin/env", "git", "clone", "-q", "--no-hardlinks", from_z.ptr, to_z.ptr, null }, gpa, .{ .timeout_ms = 30_000, .max_bytes = 64 << 10 });
    defer gpa.free(out.stdout);
    defer gpa.free(out.stderr);
    try testing.expectEqual(@as(i32, 0), out.exit_code);
}

test "Snapshot: candidate content filters never execute on the controller" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const repo = try testRepo(&tmp, &buf);
    var state_tmp = testing.tmpDir(.{});
    defer state_tmp.cleanup();
    var state_buf: [std.fs.max_path_bytes]u8 = undefined;
    const state_root = state_buf[0..try state_tmp.dir.realPath(testing.io, &state_buf)];
    try testWrite(repo, ".gitattributes", "*.dat filter=candidate\n");
    try testWrite(repo, "filter.sh", "printf called > filter-ran\ncat\n");
    try testWrite(repo, "data.dat", "candidate bytes\n");
    for ([_][]const []const u8{
        &.{ "config", "filter.candidate.clean", "/bin/sh ./filter.sh" },
        &.{ "config", "filter.candidate.smudge", "/bin/sh ./filter.sh" },
        &.{ "config", "filter.candidate.required", "true" },
    }) |args| gpa.free(try testGit(repo, args));
    var snap = try Snapshot.create(gpa, state_root, repo, null, .{}, null);
    defer snap.deinit();
    try testing.expect(!try testExists(repo, "filter-ran"));
    try testing.expect(!try testExists(snap.path, "filter-ran"));
    const data = try testGit(snap.path, &.{ "show", "candidate:data.dat" });
    defer gpa.free(data);
    try testing.expectEqualStrings("candidate bytes", data);
    try testing.expect(snap.workspaceUnchanged(null));
    try testWrite(repo, "data.dat", "changed bytes\n");
    try testing.expect(!snap.workspaceUnchanged(null));
    try testing.expect(!try testExists(repo, "filter-ran"));
}

test "Snapshot: working tree in, ignored out, actor index/HEAD/refs/stash untouched, always deleted" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // /usr/bin/env git
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const repo = try testRepo(&tmp, &buf);
    var state_tmp = testing.tmpDir(.{});
    defer state_tmp.cleanup();
    var state_buf: [std.fs.max_path_bytes]u8 = undefined;
    const state_root = state_buf[0..try state_tmp.dir.realPath(testing.io, &state_buf)];

    const before_status = try testGit(repo, &.{ "status", "--porcelain" });
    defer a.free(before_status);
    const before_refs = try testGit(repo, &.{ "for-each-ref", "--format=%(refname) %(objectname)" });
    defer a.free(before_refs);
    const before_stash = try testGit(repo, &.{ "stash", "list" });
    defer a.free(before_stash);
    const before_head = try testGit(repo, &.{ "rev-parse", "HEAD" });
    defer a.free(before_head);

    var snap = try Snapshot.create(a, state_root, repo, null, .{}, null);
    defer snap.deinit();
    try testing.expect(try testExists(snap.path, "new.txt"));
    try testing.expect(!try testExists(snap.path, "debug.log"));
    const lib = try testGit(snap.path, &.{ "show", "candidate:lib.txt" });
    defer a.free(lib);
    try testing.expectEqualStrings("v2", lib);
    // Two host commits and no actor history.
    const log_out = try testGit(snap.path, &.{ "log", "--format=%s", "candidate" });
    defer a.free(log_out);
    try testing.expect(std.mem.indexOf(u8, log_out, "actor history message") == null);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, log_out, "\n"));
    const diff = try testGit(snap.path, &.{ "diff", "--name-only", "base", "candidate" });
    defer a.free(diff);
    try testing.expect(std.mem.indexOf(u8, diff, "lib.txt") != null);
    try testing.expect(std.mem.indexOf(u8, diff, "new.txt") != null);

    // A git stash in the snapshot never reaches the actor's stash.
    try testWrite(snap.path, "probe.txt", "probe\n");
    try testWrite(snap.path, "lib.txt", "probe edit\n");
    a.free(try testGit(snap.path, &.{ "stash", "-q" }));
    try testing.expect(snap.workspaceUnchanged(null));

    const after_status = try testGit(repo, &.{ "status", "--porcelain" });
    defer a.free(after_status);
    const after_refs = try testGit(repo, &.{ "for-each-ref", "--format=%(refname) %(objectname)" });
    defer a.free(after_refs);
    const after_stash = try testGit(repo, &.{ "stash", "list" });
    defer a.free(after_stash);
    const after_head = try testGit(repo, &.{ "rev-parse", "HEAD" });
    defer a.free(after_head);
    try testing.expectEqualStrings(before_status, after_status);
    try testing.expectEqualStrings(before_refs, after_refs);
    try testing.expectEqualStrings(before_stash, after_stash);
    try testing.expectEqualStrings(before_head, after_head);

    // T' != T after a write to the actor's tree.
    try testWrite(repo, "new.txt", "changed\n");
    try testing.expect(!snap.workspaceUnchanged(null));

    const root_copy = try a.dupe(u8, snap.root);
    defer a.free(root_copy);
    try testing.expect(snap.finalize());
    const root_z = try a.dupeZ(u8, root_copy);
    defer a.free(root_z);
    try testing.expect(!pfs.exists(root_z.ptr));
}
