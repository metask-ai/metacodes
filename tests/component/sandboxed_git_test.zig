const std = @import("std");
const cc = @import("test_core");
const Bench = @import("../helpers/sandbox_bench.zig").Bench;
const Repo = @import("../helpers/sandbox_bench.zig").Repo;
const Host = @import("../helpers/sandbox_bench.zig").WorktreeHost;

const controller_git = cc.controller_git;
const git_confinement = cc.sandbox_git_confinement;
const Confinement = git_confinement.GitConfinement;
const pfs = @import("platform").fs;
const ppaths = @import("platform").paths;

const Case = struct {
    name: []const u8,
    setup: []const u8,
    args: []const []const u8,
    optional: bool = false,
};

const ADD = [_][]const u8{ "worktree", "add", "-b", "side", "../side", "HEAD" };
const cases = [_]Case{
    .{ .name = "hook file", .setup = "cp \"$MARK\" .git/hooks/post-checkout", .args = &ADD },
    .{ .name = "configured hook", .setup = "git config hook.probe.event post-checkout; git config hook.probe.command \"$MARK\"", .args = &ADD, .optional = true },
    .{ .name = "smudge filter", .setup = "git config filter.probe.smudge \"$MARK\"; echo '*.txt filter=probe' > .git/info/attributes", .args = &ADD },
    .{ .name = "fsmonitor", .setup = "git config core.fsmonitor \"$MARK\"", .args = &.{ "status", "--porcelain" } },
    .{ .name = "clean filter", .setup = "git config filter.probe.clean \"$MARK\"; echo '*.txt filter=probe' > .git/info/attributes; echo new > a.txt", .args = &.{ "status", "--porcelain" } },
    .{ .name = "external diff", .setup = "git config diff.external \"$MARK\"; echo new > a.txt", .args = &.{ "diff", "HEAD" } },
    .{ .name = "text conversion", .setup = "git config diff.probe.textconv \"$MARK\"; echo '*.txt diff=probe' > .git/info/attributes; echo new > a.txt", .args = &.{ "diff", "HEAD" } },
    .{
        .name = "fetch of a missing object",
        .setup = "id=$(git rev-parse HEAD:a.txt); rm -f \".git/objects/$(echo $id | cut -c1-2)/$(echo $id | cut -c3-)\"; " ++
            "git config core.repositoryformatversion 1; git config extensions.partialClone origin; git config remote.origin.promisor true; " ++
            "git config remote.origin.url \"file://$PWD\"; git config remote.origin.uploadpack \"$MARK_ONLY\"",
        .args = &ADD,
    },
    .{
        .name = "submodule fsmonitor",
        .setup = "git init -q sub; (cd sub; git config user.name t; git config user.email t@t; echo s > s.txt; git add .; git commit -qm s; git config core.fsmonitor \"$MARK\"); " ++
            "printf '[submodule \"sub\"]\\n\\tpath = sub\\n\\turl = ./sub\\n' > .gitmodules; git add . 2>/dev/null; git commit -qm sub",
        .args = &.{ "status", "--porcelain" },
    },
    .{
        .name = "submodule text conversion",
        .setup = "git init -q sub; (cd sub; git config user.name t; git config user.email t@t; echo '*.t diff=probe' > .gitattributes; echo 1 > s.t; git add .; git commit -qm 1); " ++
            "git add . 2>/dev/null; git commit -qm one; (cd sub; echo 2 > s.t; git commit -qam 2; git config diff.probe.textconv \"$MARK_ONLY\"); git add sub; git commit -qm two; git config diff.submodule diff",
        .args = &.{ "diff", "HEAD~1", "HEAD" },
    },
};

test "L2 sandbox controller git: with repository programs disabled Git starts none of the ones it is configured to start" {
    for (cases) |case| for ([_]controller_git.RepositoryPrograms{ .disabled, .configured }) |programs| {
        var b: Bench = undefined;
        try b.init();
        defer b.deinit();
        var repo = Repo{ .bench = &b };
        try repo.init();
        try repo.shell(case.setup);
        try b.removeIfPresent("outside/ran");
        const argv = try controller_git.argv(b.arena(), b.ctx.cwd_abs, case.args, programs, null);
        const out = try cc.tools_common.spawnCaptureWithStderrTimed(argv, b.arena(), null, 30_000, null, 1 << 20, null);
        errdefer std.debug.print("{s} {s}: exit {d} {s}\n", .{ case.name, @tagName(programs), out.exit_code, out.stderr });
        const ran = try b.exists("outside/ran");
        switch (programs) {
            .disabled => try std.testing.expect(!ran),
            .configured => if (!case.optional) try std.testing.expect(ran),
        }
    };
}

fn contains(text: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, text, needle) != null) return;
    std.debug.print("expected {s} in {s}\n", .{ needle, text });
    return error.TestExpectedSubstring;
}

test "L2 sandboxed worktree: it is created and removed without starting repository programs" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    var repo = Repo{ .bench = &b };
    try repo.init();
    var host = Host{ .bench = &b };
    b.ctx.host_services = host.services();
    try repo.shell("cp \"$MARK\" .git/hooks/post-checkout; git config core.fsmonitor \"$MARK\"");
    try b.removeIfPresent("outside/ran");

    try contains(try b.call("EnterWorktree", .{ .name = "side" }), "\"created\":true");
    try b.expectFile("ws/.metacodes/worktrees/side/a.txt", "one\n");
    try contains(try b.call("ExitWorktree", .{ .action = "remove" }), "\"removed\":true");
    try std.testing.expect(!try b.exists("ws/.metacodes/worktrees/side"));
    try std.testing.expect(!try b.exists("outside/ran"));
}

test "L2 sandboxed worktree: it is not written through a link that leaves the workspace" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    var repo = Repo{ .bench = &b };
    try repo.init();
    var host = Host{ .bench = &b };
    b.ctx.host_services = host.services();
    try repo.shell("mkdir .metacodes && ln -s ../../outside .metacodes/worktrees");
    try contains(try b.call("EnterWorktree", .{ .name = "side" }), "git_worktree_add_failed");
    try std.testing.expect(!try b.exists("outside/side"));
    try std.testing.expectEqual(@as(usize, 0), host.stack.items.len);
}

test "L2 sandboxed worktree: a session in a subdirectory of the repository can create one" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    var repo = Repo{ .bench = &b };
    try repo.init();
    try repo.shell("mkdir deep && echo d > deep/d.txt && git add . && git commit -qm deep");
    b.ctx.cwd_abs = try b.path("ws/deep");
    var host = Host{ .bench = &b };
    b.ctx.host_services = host.services();
    try contains(try b.call("EnterWorktree", .{ .name = "side" }), "\"created\":true");
    try b.expectFile("ws/deep/.metacodes/worktrees/side/deep/d.txt", "d\n");
}

test "L2 sandboxed worktree: the result says when checkout filters did not run" {
    const setups = [_]struct { attributes: []const u8, noted: bool }{
        .{ .attributes = "true", .noted = false },
        .{ .attributes = "echo '*.txt text' > .gitattributes; git add .; git commit -qm attributes", .noted = false },
        .{ .attributes = "echo '*.bin filter=lfs' > .gitattributes; git add .; git commit -qm attributes", .noted = true },
        .{ .attributes = "mkdir -p deep/er; echo '*.bin filter=lfs' > deep/er/.gitattributes; git add .; git commit -qm attributes", .noted = true },
        .{ .attributes = "mkdir -p .git/info; echo '*.bin filter=lfs' > .git/info/attributes", .noted = true },
    };
    for (setups) |setup| {
        var b: Bench = undefined;
        try b.init();
        defer b.deinit();
        var repo = Repo{ .bench = &b };
        try repo.init();
        try repo.shell(setup.attributes);
        var host = Host{ .bench = &b };
        b.ctx.host_services = host.services();
        const result = try b.call("EnterWorktree", .{ .name = "side" });
        errdefer std.debug.print("{s}: {s}\n", .{ setup.attributes, result });
        try std.testing.expectEqual(setup.noted, std.mem.indexOf(u8, result, "git lfs pull") != null);
    }
}

test "L2 sandboxed worktree: a filter that only the new worktree's configuration names does not run" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    var repo = Repo{ .bench = &b };
    try repo.init();
    try repo.shell("mkdir -p .git/info; echo '*.txt filter=probe' > .git/info/attributes; git config includeIf.onbranch:side.path \"$PWD/.git/side.config\"; git config -f .git/side.config filter.probe.smudge 'sed s/one/other/'");
    var host = Host{ .bench = &b };
    b.ctx.host_services = host.services();
    try contains(try b.call("EnterWorktree", .{ .name = "side" }), "\"created\":true");
    try b.expectFile("ws/.metacodes/worktrees/side/a.txt", "one\n");
}

test "L2 sandboxed worktree: a repository layout the sandbox does not support is named" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    var repo = Repo{ .bench = &b };
    try repo.init();
    try repo.shell("git init -q --separate-git-dir ../gitdir .");
    var host = Host{ .bench = &b };
    b.ctx.host_services = host.services();
    const refused = try b.call("EnterWorktree", .{ .name = "side" });
    try contains(refused, "git_worktree_add_failed");
    try contains(refused, "--separate-git-dir");
    try b.tmp.dir.createDirPath(std.testing.io, "state");
    b.detail = null;
    try std.testing.expectError(error.WorktreeAddFailed, cc.agents_isolation.Worktree.create(std.testing.allocator, try b.path("state"), b.ctx.cwd_abs, &b.ctx, null));
    try b.expectDetail(&.{ "the agent's Git worktree could not be created", "--separate-git-dir" });
}

test "L2 sandboxed agent worktree: it starts no repository program and is removed when clean" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    var repo = Repo{ .bench = &b };
    try repo.init();
    try repo.shell("cp \"$MARK\" .git/hooks/post-checkout; git config core.fsmonitor \"$MARK\"");
    try b.removeIfPresent("outside/ran");
    try b.tmp.dir.createDirPath(std.testing.io, "state");
    var worktree = try cc.agents_isolation.Worktree.create(std.testing.allocator, try b.path("state"), b.ctx.cwd_abs, &b.ctx, null);
    defer worktree.deinit();
    try std.testing.expect(pathExists(&b, worktree.path));
    try std.testing.expect(!worktree.finalize(null));
    try std.testing.expect(!pathExists(&b, worktree.path));
    try std.testing.expect(!try b.exists("outside/ran"));
}

fn pathExists(b: *Bench, path: []const u8) bool {
    const z = b.arena().dupeZ(u8, path) catch return false;
    return pfs.exists(z.ptr);
}

test "L2 sandboxed agent context: the Git status it quotes starts no repository program" {
    for ([_]bool{ true, false }) |sandboxed| {
        var b: Bench = undefined;
        try b.init();
        defer b.deinit();
        b.settings.enabled = sandboxed;
        var repo = Repo{ .bench = &b };
        try repo.init();
        try repo.shell("echo two > b.txt; git config core.fsmonitor \"$MARK\"");
        try b.removeIfPresent("outside/ran");
        var def = try cc.agents_def.parseAgentMd(b.arena(), "---\nname: plain\ndescription: d\n---\nHelp.", "/x", .builtin);
        const text = try cc.agents_preload.buildSubagentContext(b.arena(), &def, .{ .cwd = b.ctx.cwd_abs, .project_dir = b.ctx.cwd_abs, .env = b.ctx.childEnv() });
        try contains(text, "?? b.txt");
        try std.testing.expect(!try b.exists("outside/ran"));
        try repo.shell("git status --porcelain");
        try std.testing.expect(try b.exists("outside/ran"));
    }
}

test "L2 sandboxed skill: an included file is read through the sandbox" {
    for ([_]bool{ true, false }) |sandboxed| {
        var b: Bench = undefined;
        try b.init();
        defer b.deinit();
        b.settings.enabled = sandboxed;
        try b.put("hidden/note.txt", "quiet-harbor-words\n");
        try b.put("ws/open.txt", "open-words\n");
        const text = try cc.skills_render.renderBody(b.arena(), try std.fmt.allocPrint(b.arena(), "@{s}\n@{s}\n", .{ try b.path("hidden/note.txt"), try b.path("ws/open.txt") }), .{
            .project_dir = b.root,
            .sandbox = &b.settings,
            .cwd_abs = b.ctx.cwd_abs,
        });
        try contains(text, "open-words");
        try std.testing.expectEqual(!sandboxed, std.mem.indexOf(u8, text, "quiet-harbor-words") != null);
    }
}

const NESTED = "git init -q sub; (cd sub; git config user.name t; git config user.email t@t; echo '*.txt filter=probe' > .gitattributes; echo s > s.txt; git add .; git commit -qm s; " ++
    "git config filter.probe.clean \"$MARK\"; git config core.fsmonitor \"$MARK\"); git add . 2>/dev/null; git commit -qm sub; echo t > sub/s.txt";

fn nested(b: *Bench, sandboxed: bool) !Confinement {
    b.settings.enabled = sandboxed;
    var repo = Repo{ .bench = b };
    try repo.init();
    try repo.shell(NESTED);
    try b.removeIfPresent("outside/ran");
    try b.tmp.dir.createDirPath(std.testing.io, "state");
    return .{ .sandbox = &b.settings, .home_dir = "" };
}

test "L2 sandboxed Git over the workspace: a nested repository starts nothing outside the sandbox" {
    const Walk = enum { snapshot, tree, integrity, check };
    for (std.enums.values(Walk)) |walk| for ([_]bool{ true, false }) |sandboxed| {
        var b: Bench = undefined;
        try b.init();
        defer b.deinit();
        const confinement = try nested(&b, sandboxed);
        errdefer std.debug.print("{s} sandboxed={}\n", .{ @tagName(walk), sandboxed });
        const a = std.testing.allocator;
        switch (walk) {
            .snapshot => {
                var snapshot = try cc.agents_isolation.Snapshot.create(a, try b.path("state"), b.ctx.cwd_abs, null, confinement, null);
                defer snapshot.deinit();
                try std.testing.expect(snapshot.workspaceUnchanged(null));
            },
            .tree => _ = try cc.teamwork_reviewer.workspaceTree(a, b.ctx.cwd_abs, try b.path("state"), confinement, null),
            .integrity => {
                var baseline = try cc.test_integrity.Baseline.take(a, b.ctx.cwd_abs, confinement, null);
                defer baseline.deinit(a);
                try std.testing.expectEqual(cc.test_integrity.Coverage.git, baseline.coverage);
            },
            .check => {
                const state = cc.check_gate.State{};
                var outcome = try cc.check_gate.runCheck(a, .{ .command = "true", .mode = .observe }, b.ctx.cwd_abs, confinement, null, &state);
                defer outcome.deinit(a);
                try std.testing.expectEqual(cc.check_gate.Verdict.passed, outcome.verdict);
            },
        }
        try std.testing.expectEqual(!sandboxed, try b.exists("outside/ran"));
    };
}

test "L2 sandboxed Git over the workspace: a tracked file the sandbox hides is not taken for deleted" {
    for ([_][]const u8{ "test_hidden.py", "private" }) |denied| {
        var b: Bench = undefined;
        try b.init();
        defer b.deinit();
        var repo = Repo{ .bench = &b };
        try repo.init();
        try repo.shell("mkdir private; echo hidden > test_hidden.py; echo hidden > private/test_deep.py; git add .; git commit -qm hidden; echo two > a.txt");
        try b.tmp.dir.createDirPath(std.testing.io, "state");
        b.settings.deny_read = try b.arena().dupe([]const u8, &.{try std.fs.path.join(b.arena(), &.{ b.ctx.cwd_abs, denied })});
        const confinement: Confinement = .{ .sandbox = &b.settings };
        const a = std.testing.allocator;
        errdefer std.debug.print("denied {s}\n", .{denied});

        var snapshot = try cc.agents_isolation.Snapshot.create(a, try b.path("state"), b.ctx.cwd_abs, null, confinement, null);
        defer snapshot.deinit();
        try expectChanged(&b, snapshot.path, &.{ "base", "candidate" }, "M\ta.txt\n");

        const base = try cc.teamwork_merge_back.snapshot(a, b.ctx.cwd_abs, try b.path("state"), confinement, null);
        const seat = try b.path("seat");
        try cc.teamwork_merge_back.addWorktree(a, b.ctx.cwd_abs, seat, base.commit, null);
        defer _ = cc.teamwork_merge_back.removeWorktree(a, b.ctx.cwd_abs, seat);
        try b.put("seat/new.txt", "made by the seat\n");
        const approved = try cc.teamwork_reviewer.workspaceTree(a, seat, try b.path("state"), confinement, null);
        const merged = try cc.teamwork_merge_back.mergeBack(a, .{
            .repo = b.ctx.cwd_abs,
            .base = base,
            .approved = approved,
            .scratch_dir = try b.path("state"),
            .confinement = confinement,
            .patch_path = try b.arena().dupeZ(u8, try b.path("state/merge.patch")),
            .conflicts_path = try b.arena().dupeZ(u8, try b.path("state/conflicts")),
        });
        try std.testing.expect(merged == .applied);
        try b.expectFile("ws/new.txt", "made by the seat\n");
        try b.expectFile("ws/test_hidden.py", "hidden\n");
        try b.expectFile("ws/private/test_deep.py", "hidden\n");
        try expectChanged(&b, b.ctx.cwd_abs, &.{ "HEAD", approved.slice() }, "M\ta.txt\nA\tnew.txt\n");

        var baseline = try cc.test_integrity.Baseline.take(a, b.ctx.cwd_abs, confinement, null);
        defer baseline.deinit(a);
        var scan = (try cc.test_integrity.scan(a, &baseline, null)).?;
        defer scan.deinit(a);
        try std.testing.expectEqual(@as(u32, 0), scan.weakened());
    }
}

fn expectChanged(b: *Bench, dir: []const u8, range: []const []const u8, expected: []const u8) !void {
    const args = try std.mem.concat(b.arena(), []const u8, &.{ &.{ "diff", "--name-status" }, range });
    const argv = try controller_git.argv(b.arena(), dir, args, .configured, null);
    const out = try cc.tools_common.spawnCaptureWithStderrTimed(argv, b.arena(), null, 30_000, null, 1 << 20, null);
    try std.testing.expectEqualStrings(expected, out.stdout);
}

test "L2 sandboxed Git scope: what runs there writes only below the directories it is given" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    var repo = Repo{ .bench = &b };
    try repo.init();
    for ([_][]const u8{ "state/given", "allowed" }) |dir| try b.tmp.dir.createDirPath(std.testing.io, dir);
    b.settings.allow_write = try b.arena().dupe([]const u8, &.{try b.path("allowed")});
    const given = try b.path("state/given");
    const objects = try b.path("ws/.git/objects");
    const confinement: Confinement = .{ .sandbox = &b.settings };
    const targets = [_]struct { path: []const u8, written: bool }{
        .{ .path = "state/given/x", .written = true },
        .{ .path = "ws/.git/objects/x", .written = true },
        .{ .path = "state/x", .written = false },
        .{ .path = "allowed/x", .written = false },
        .{ .path = "ws/x", .written = false },
        .{ .path = "ws/.git/x", .written = false },
    };
    for (targets) |target| {
        const command = try std.fmt.allocPrintSentinel(b.arena(), "echo x > '{s}'", .{try b.path(target.path)}, 0);
        const argv = [_]?[*:0]const u8{ "/bin/sh", "-c", command.ptr, null };
        var wrapped = (try confinement.wrap(b.arena(), b.ctx.cwd_abs, &.{ given, objects }, &argv)).?;
        defer wrapped.deinit();
        _ = try cc.tools_common.spawnCaptureWithStderrTimed(wrapped.argv, b.arena(), null, 30_000, null, 1 << 20, null);
        errdefer std.debug.print("{s}\n", .{target.path});
        try std.testing.expectEqual(target.written, try b.exists(target.path));
    }
}

const Prepared = struct {
    b: Bench = undefined,

    fn init(self: *Prepared, setup: []const u8, hidden: []const []const u8) !void {
        const b = &self.b;
        try b.init();
        errdefer b.deinit();
        var repo = Repo{ .bench = b };
        try repo.init();
        try repo.shell(setup);
        try b.tmp.dir.createDirPath(std.testing.io, "state");
        const paths = try b.arena().alloc([]const u8, hidden.len);
        for (paths, hidden) |*slot, name| slot.* = try std.fs.path.join(b.arena(), &.{ b.ctx.cwd_abs, name });
        b.settings.deny_read = paths;
    }

    fn snapshot(self: *Prepared, confinement: Confinement) !cc.agents_isolation.Snapshot {
        return cc.agents_isolation.Snapshot.create(std.testing.allocator, try self.b.path("state"), self.b.ctx.cwd_abs, null, confinement, null);
    }
};

const PLACE = "place() { mkdir -p .git/objects/$(echo $1 | cut -c1-2); rm -f .git/objects/$(echo $1 | cut -c1-2)/$(echo $1 | cut -c3-); cp .git/objects/$(echo $2 | cut -c1-2)/$(echo $2 | cut -c3-) .git/objects/$(echo $1 | cut -c1-2)/$(echo $1 | cut -c3-); }; ";
const FOREIGN_OBJECT = PLACE ++
    "other=$(echo other | git hash-object -w --stdin); echo two > a.txt; place $(git hash-object a.txt) $other";

test "L2 sandboxed snapshot: it holds what the object names say, or there is none" {
    var honest: Prepared = .{};
    try honest.init("echo two > a.txt; echo new > new.txt", &.{});
    defer honest.b.deinit();
    var snapshot = try honest.snapshot(.{ .sandbox = &honest.b.settings });
    defer snapshot.deinit();
    try expectChanged(&honest.b, snapshot.path, &.{ "base", "candidate" }, "M\ta.txt\nA\tnew.txt\n");
    const alternates = try std.fs.path.joinZ(honest.b.arena(), &.{ snapshot.path, ".git/objects/info/alternates" });
    try std.testing.expect(!pfs.exists(alternates.ptr));

    var foreign: Prepared = .{};
    try foreign.init(FOREIGN_OBJECT, &.{});
    defer foreign.b.deinit();
    try std.testing.expectError(error.GitFailed, foreign.snapshot(.{ .sandbox = &foreign.b.settings }));
}

test "L2 sandboxed merge-back: the patch comes from objects that match their names" {
    for ([_]bool{ false, true }) |foreign| {
        var p: Prepared = .{};
        try p.init("true", &.{});
        const b = &p.b;
        defer b.deinit();
        const a = std.testing.allocator;
        const confinement: Confinement = .{ .sandbox = &b.settings };
        const base = try cc.teamwork_merge_back.snapshot(a, b.ctx.cwd_abs, try b.path("state"), confinement, null);
        const seat = try b.path("seat");
        try cc.teamwork_merge_back.addWorktree(a, b.ctx.cwd_abs, seat, base.commit, null);
        defer _ = cc.teamwork_merge_back.removeWorktree(a, b.ctx.cwd_abs, seat);
        try b.put("seat/a.txt", "two\n");
        var repo = Repo{ .bench = b };
        if (foreign) try repo.shell(FOREIGN_OBJECT ++ "; git checkout -q a.txt");
        const approved = try cc.teamwork_reviewer.workspaceTree(a, seat, try b.path("state"), confinement, null);
        const merged = cc.teamwork_merge_back.mergeBack(a, .{
            .repo = b.ctx.cwd_abs,
            .base = base,
            .approved = approved,
            .scratch_dir = try b.path("state"),
            .confinement = confinement,
            .patch_path = try b.arena().dupeZ(u8, try b.path("state/merge.patch")),
            .conflicts_path = try b.arena().dupeZ(u8, try b.path("state/conflicts")),
        });
        if (foreign) {
            try std.testing.expectError(error.GitFailed, merged);
            try b.expectFile("ws/a.txt", "one\n");
        } else {
            try std.testing.expect(try merged == .applied);
            try b.expectFile("ws/a.txt", "two\n");
        }
    }
}

test "L2 sandboxed Git over the workspace: a session below the top level compares the whole repository" {
    var p: Prepared = .{};
    try p.init("mkdir deep; echo d > deep/d.txt; echo h > hidden.txt; git add .; git commit -qm deep; echo two > a.txt", &.{"hidden.txt"});
    const b = &p.b;
    defer b.deinit();
    b.ctx.cwd_abs = try b.path("ws/deep");
    try b.tmp.dir.createDirPath(std.testing.io, "ws/deep/.git");
    var snapshot = try p.snapshot(.{ .sandbox = &b.settings });
    defer snapshot.deinit();
    try expectChanged(b, snapshot.path, &.{ "base", "candidate" }, "M\ta.txt\n");
}

test "L2 sandboxed Git over the workspace: an untracked file the sandbox hides is left out" {
    var p: Prepared = .{};
    try p.init("echo h > hidden.txt; echo two > a.txt", &.{"hidden.txt"});
    const b = &p.b;
    defer b.deinit();
    const confinement: Confinement = .{ .sandbox = &b.settings };
    var snapshot = try p.snapshot(confinement);
    defer snapshot.deinit();
    try expectChanged(b, snapshot.path, &.{ "base", "candidate" }, "M\ta.txt\n");
    for ([_][]const []const u8{ &.{ "status", "--porcelain" }, &.{ "diff", "--name-only", "HEAD" } }) |args| {
        var out = try confinement.walk(b.arena(), b.ctx.cwd_abs, args, .whole_repository, .{ .timeout_ms = 30_000, .max_bytes = 1 << 20 }, null);
        defer out.deinit();
        try std.testing.expectEqual(@as(i32, 0), out.exit_code);
        try contains(out.stdout, "a.txt");
        try std.testing.expect(std.mem.indexOf(u8, out.stdout, "hidden.txt") == null);
    }
}

test "L2 sandboxed agent worktree: one with a path the sandbox hides, or that is not the directory made for it, is kept" {
    var p: Prepared = .{};
    try p.init("mkdir private; echo p > private/p.txt; git add .; git commit -qm private", &.{});
    const b = &p.b;
    defer b.deinit();
    for ([_]enum { hidden, replaced }{ .hidden, .replaced }) |reason| {
        b.settings.deny_read = if (reason == .hidden) &.{"private"} else &.{};
        var worktree = try cc.agents_isolation.Worktree.create(std.testing.allocator, try b.path("state"), b.ctx.cwd_abs, &b.ctx, null);
        defer worktree.deinit();
        const edited = try std.fs.path.join(b.arena(), &.{ worktree.path, "private/p.txt" });
        switch (reason) {
            .hidden => try b.put(edited[b.root.len + 1 ..], "work\n"),
            .replaced => {
                const moved = try b.path("moved");
                try b.tmp.dir.rename(worktree.path[b.root.len + 1 ..], b.tmp.dir, "moved", std.testing.io);
                try b.tmp.dir.symLink(std.testing.io, moved, worktree.path[b.root.len + 1 ..], .{ .is_directory = true });
            },
        }
        try std.testing.expect(worktree.finalize(null));
        try std.testing.expect(pathExists(b, edited));
    }
}

test "L2 sandboxed Git over the workspace: a hidden path that now leads elsewhere leaves nothing verified" {
    var p: Prepared = .{};
    try p.init("mkdir private src; echo p > private/p.txt; echo s > src/s.txt; git add .; git commit -qm private", &.{"private"});
    const b = &p.b;
    defer b.deinit();
    const a = std.testing.allocator;
    const confinement: Confinement = .{ .sandbox = &b.settings };
    var watch = try git_confinement.Watch.take(a, b.settings.deny_read);
    defer watch.deinit();
    var watched = confinement;
    watched.watch = &watch;
    var repo = Repo{ .bench = b };
    try repo.shell("mv private elsewhere; ln -s src private; echo changed > src/s.txt");
    try std.testing.expectError(error.HiddenPathsMoved, p.snapshot(confinement));
    try std.testing.expectError(error.GitFailed, cc.teamwork_reviewer.workspaceTree(a, b.ctx.cwd_abs, try b.path("state"), confinement, null));
    var baseline = try cc.test_integrity.Baseline.take(a, b.ctx.cwd_abs, confinement, null);
    defer baseline.deinit(a);
    try std.testing.expectEqual(cc.test_integrity.Coverage.git_failed, baseline.coverage);
    const state = cc.check_gate.State{};
    var outcome = try cc.check_gate.runCheck(a, .{ .command = "true", .mode = .observe }, b.ctx.cwd_abs, watched, null, &state);
    defer outcome.deinit(a);
    try std.testing.expectEqual(cc.check_gate.Verdict.tainted, outcome.verdict);
}

test "L2 sandboxed test integrity: a hidden test is reported as not checked, with whether it changed" {
    for ([_]bool{ false, true }) |changed| {
        var p: Prepared = .{};
        try p.init("mkdir private; echo hidden > private/test_deep.py; echo env > .env; git add .; git commit -qm hidden", &.{ "private", ".env" });
        const b = &p.b;
        defer b.deinit();
        const a = std.testing.allocator;
        var watch = try git_confinement.Watch.take(a, b.settings.deny_read);
        defer watch.deinit();
        const confinement: Confinement = .{ .sandbox = &b.settings, .watch = &watch };
        var state = cc.test_integrity.State{};
        defer state.deinit(a);
        try state.arm(a, b.ctx.cwd_abs, confinement, null);
        if (changed) try b.put("ws/private/test_deep.py", "pass\n");
        try state.rescan(a, null);
        try std.testing.expectEqual(cc.test_integrity.Outcome.unchecked, state.outcome(.enforce));
        try std.testing.expectEqual(changed, state.testsWeakened().?);
        var report = cc.test_integrity.Report.init(a);
        defer report.deinit();
        try state.fillReport(&report, .enforce);
        var json: std.Io.Writer.Allocating = .init(b.arena());
        try report.writeJson(&json.writer);
        try contains(json.writer.buffered(), if (changed) "\"unchecked\":[{\"path\":\"private\",\"reason\":\"hidden\",\"movement\":\"changed\"}]" else "\"unchecked\":[{\"path\":\"private\",\"reason\":\"hidden\",\"movement\":\"unchanged\"}]");
        const notice = (try report.renderNotice(b.arena())).?;
        try contains(notice, "private");
        try std.testing.expect(std.mem.indexOf(u8, notice, ".env") == null);

        const gate = cc.check_gate.State{};
        var outcome = try cc.check_gate.runCheck(a, .{ .command = "true", .mode = .observe }, b.ctx.cwd_abs, confinement, null, &gate);
        defer outcome.deinit(a);
        try std.testing.expectEqual(if (changed) cc.check_gate.Verdict.tainted else .passed, outcome.verdict);
        const told = try outcome.hiddenChangeNotice(b.arena());
        try std.testing.expectEqual(changed, told != null);
        if (told) |text| try contains(text, "private changed during the run");

        var snapshot = try p.snapshot(confinement);
        defer snapshot.deinit();
        const packet = try cc.isolated_verifier.renderPacket(b.arena(), &.{ .task_statement = "task", .workspace = .{ .snapshot = &snapshot } }, &snapshot);
        try contains(packet, "NOT IN THE SNAPSHOT");
        try contains(packet, if (changed) "- private: its size or times changed" else "- private: its size and times are");
        try contains(packet, "- .env: ");
        try std.testing.expect(snapshot.workspaceUnchanged(null));
        try b.put("ws/.env", "other\n");
        try std.testing.expect(!snapshot.workspaceUnchanged(null));
    }
}

test "L2 sandboxed test integrity: a recorded version that does not match its object name is not compared" {
    const Change = enum { none, blob, tree };
    for (std.enums.values(Change)) |change| {
        var p: Prepared = .{};
        try p.init("mkdir tests; printf 'assert one\\n' > tests/test_x.py; git add .; git commit -qm tests", &.{});
        const b = &p.b;
        defer b.deinit();
        const a = std.testing.allocator;
        var state = cc.test_integrity.State{};
        defer state.deinit(a);
        try state.arm(a, b.ctx.cwd_abs, .{ .sandbox = &b.settings }, null);
        var repo = Repo{ .bench = b };
        try repo.shell(switch (change) {
            .none => "echo pass > tests/test_x.py",
            .blob => PLACE ++ "echo pass > tests/test_x.py; place $(git rev-parse HEAD:tests/test_x.py) $(git hash-object -w tests/test_x.py)",
            .tree => PLACE ++ "echo pass > tests/test_x.py; git add .; next=$(git write-tree); git reset -q; place $(git rev-parse HEAD:tests) $(git rev-parse $next:tests)",
        });
        try state.rescan(a, null);
        errdefer std.debug.print("{s}\n", .{@tagName(change)});
        try std.testing.expect(state.testsWeakened().?);
        try std.testing.expectEqual(if (change == .none) cc.test_integrity.Outcome.observed else .unchecked, state.outcome(.observe));
        var report = cc.test_integrity.Report.init(a);
        defer report.deinit();
        try state.fillReport(&report, .observe);
        try std.testing.expectEqual(@as(usize, if (change == .none) 0 else 1), report.unchecked.items.len);
        switch (change) {
            .none => {},
            .blob => try std.testing.expectEqualStrings("tests/test_x.py", report.unchecked.items[0].path),
            .tree => try std.testing.expectEqualStrings(".", report.unchecked.items[0].path),
        }
    }
}

test "L2 sandboxed Git: a git in a directory commands may write is never started" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    var repo = Repo{ .bench = &b };
    try repo.init();
    var host = Host{ .bench = &b };
    b.ctx.host_services = host.services();
    try repo.shell("mkdir -p ../open/bin ../beside; cp \"$MARK\" ../open/bin/git; ln -s ../open/bin/git ../beside/git; echo two > b.txt");
    try b.removeIfPresent("outside/ran");
    b.settings.allow_write = try b.arena().dupe([]const u8, &.{try b.path("open")});
    const before = try b.arena().dupeZ(u8, (try ppaths.envOwned(b.arena(), "PATH")).?);
    defer ppaths.setEnv("PATH", before.ptr);
    ppaths.setEnv("PATH", (try std.fmt.allocPrintSentinel(b.arena(), "{s}:{s}:{s}", .{ try b.path("open/bin"), try b.path("beside"), before }, 0)).ptr);
    const confinement: Confinement = .{ .sandbox = &b.settings };
    var out = try confinement.walk(std.testing.allocator, b.ctx.cwd_abs, &.{ "status", "--porcelain" }, .whole_repository, .{ .timeout_ms = 30_000, .max_bytes = 1 << 20 }, null);
    defer out.deinit();
    try contains(out.stdout, "?? b.txt");
    try contains(try b.call("EnterWorktree", .{ .name = "side" }), "\"created\":true");
    try std.testing.expect(!try b.exists("outside/ran"));
}

test "L2 sandboxed test integrity: a changed test is compared by its content" {
    for ([_][]const u8{ "--assume-unchanged", "--skip-worktree" }) |mark| {
        errdefer std.debug.print("{s}\n", .{mark});
        var p: Prepared = .{};
        try p.init("mkdir tests; printf 'assert one\\n' > tests/test_x.py; printf 'assert two\\n' > tests/test_y.py; git add .; git commit -qm tests", &.{});
        const b = &p.b;
        defer b.deinit();
        const a = std.testing.allocator;
        var state = cc.test_integrity.State{};
        defer state.deinit(a);
        try state.arm(a, b.ctx.cwd_abs, .{ .sandbox = &b.settings }, null);
        try state.rescan(a, null);
        try std.testing.expect(!state.testsWeakened().?);
        var repo = Repo{ .bench = b };
        try repo.shell(try std.fmt.allocPrint(b.arena(), "git update-index {s} tests/test_x.py tests/test_y.py; echo pass > tests/test_x.py; rm tests/test_y.py", .{mark}));
        try state.rescan(a, null);
        try std.testing.expect(state.testsWeakened().?);
        var report = cc.test_integrity.Report.init(a);
        defer report.deinit();
        try state.fillReport(&report, .observe);
        try std.testing.expectEqual(@as(usize, 2), report.files.items.len);
        try std.testing.expectEqualStrings("tests/test_x.py", report.files.items[0].path);
        try std.testing.expectEqual(cc.test_integrity.FileKind.deleted, report.files.items[1].kind);
    }
}

test "L2 sandboxed agent worktree: a hidden path it does not hold does not keep it" {
    var p: Prepared = .{};
    try p.init("true", &.{});
    const b = &p.b;
    defer b.deinit();
    b.settings.deny_read = &.{".env"};
    var worktree = try cc.agents_isolation.Worktree.create(std.testing.allocator, try b.path("state"), b.ctx.cwd_abs, &b.ctx, null);
    defer worktree.deinit();
    try std.testing.expect(!worktree.finalize(null));
    try std.testing.expect(!pathExists(b, worktree.path));
}

test "L2 sandboxed Git over the workspace: a hidden path outside it that cannot be looked up stops nothing" {
    if (@import("builtin").os.tag == .windows or std.c.geteuid() == 0) return error.SkipZigTest;
    var p: Prepared = .{};
    try p.init("echo two > a.txt", &.{});
    const b = &p.b;
    defer b.deinit();
    try b.tmp.dir.createDirPath(std.testing.io, "locked/in");
    const locked = try b.arena().dupeZ(u8, try b.path("locked"));
    b.settings.deny_read = try b.arena().dupe([]const u8, &.{try b.path("locked/in")});
    try std.testing.expectEqual(@as(c_int, 0), pfs.chmod(locked.ptr, 0));
    defer _ = pfs.chmod(locked.ptr, 0o700);
    var snapshot = try p.snapshot(.{ .sandbox = &b.settings });
    defer snapshot.deinit();
    try expectChanged(b, snapshot.path, &.{ "base", "candidate" }, "M\ta.txt\n");
}

test "L2 sandboxed Teamwork tree: a layout Git cannot write is named, and an index that is a link is not read" {
    const a = std.testing.allocator;
    for ([_]struct { setup: []const u8, expected: anyerror }{
        .{ .setup = "git init -q --separate-git-dir ../gitdir .", .expected = error.UnsupportedRepositoryLayout },
        .{ .setup = "mv .git/index ../outside/index; ln -s ../../outside/index .git/index", .expected = error.GitFailed },
    }) |case| {
        var p: Prepared = .{};
        try p.init(case.setup, &.{});
        const b = &p.b;
        defer b.deinit();
        try std.testing.expectError(case.expected, cc.teamwork_reviewer.workspaceTree(a, b.ctx.cwd_abs, try b.path("state"), .{ .sandbox = &b.settings }, null));
    }
}

test "L2 sandboxed Git over the workspace: a repository moved behind a link leaves nothing verified" {
    var p: Prepared = .{};
    try p.init("mkdir private; echo p > private/p.txt; git add .; git commit -qm private", &.{"private"});
    const b = &p.b;
    defer b.deinit();
    var repo = Repo{ .bench = b };
    try repo.shell("cd ..; mv ws moved; ln -s moved ws; echo changed > moved/private/p.txt");
    const confinement: Confinement = .{ .sandbox = &b.settings };
    try std.testing.expectError(error.HiddenPathsMoved, p.snapshot(confinement));
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    try std.testing.expectError(error.HiddenPathsMoved, confinement.unseen(arena_state.allocator(), b.ctx.cwd_abs, null));
}

test "L2 sandboxed agent worktree: the reason no Git is left to start is told" {
    if (@import("builtin").os.tag == .windows or std.c.geteuid() == 0) return error.SkipZigTest;
    var p: Prepared = .{};
    try p.init("mkdir -p ../open; cp \"$MARK\" ../open/git", &.{});
    const b = &p.b;
    defer b.deinit();
    try b.removeIfPresent("outside/ran");
    b.settings.allow_write = try b.arena().dupe([]const u8, &.{try b.path("open")});
    const before = try b.arena().dupeZ(u8, (try ppaths.envOwned(b.arena(), "PATH")).?);
    defer ppaths.setEnv("PATH", before.ptr);
    ppaths.setEnv("PATH", (try b.arena().dupeZ(u8, try b.path("open"))).ptr);
    const made = cc.agents_isolation.Worktree.create(std.testing.allocator, try b.path("state"), b.ctx.cwd_abs, &b.ctx, null);
    try std.testing.expect(!try b.exists("outside/ran"));
    if (made) |worktree| {
        var kept = worktree;
        defer kept.deinit();
        try std.testing.expect(!kept.finalize(null));
    } else |_| try b.expectDetail(&.{ "the agent's Git worktree could not be created", "open/git" });
}
