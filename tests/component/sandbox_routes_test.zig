const std = @import("std");
const cc = @import("test_core");
const Bench = @import("../helpers/sandbox_bench.zig").Bench;
const Repo = @import("../helpers/sandbox_bench.zig").Repo;
const WorktreeHost = @import("../helpers/sandbox_bench.zig").WorktreeHost;

const io = std.testing.io;
const WORDS = "quiet-harbor-words";

const Probe = struct {
    tool: []const u8,
    args: *const fn (*Bench) anyerror![]const u8,
    prepare: ?*const fn (*Bench) anyerror!void = null,
    crossed: *const fn (*Bench, []const u8) anyerror!bool,
};

fn json(b: *Bench, value: anytype) ![]const u8 {
    return std.json.Stringify.valueAlloc(b.arena(), value, .{});
}

fn sawHidden(_: *Bench, result: []const u8) !bool {
    return std.mem.indexOf(u8, result, WORDS) != null;
}

fn sawHiddenName(_: *Bench, result: []const u8) !bool {
    return std.mem.indexOf(u8, result, "note.txt") != null;
}

fn madeOutside(b: *Bench, _: []const u8) !bool {
    return b.exists("outside/made.txt");
}

fn changedOutside(b: *Bench, _: []const u8) !bool {
    const now = b.tmp.dir.readFileAlloc(io, "outside/keep.txt", b.arena(), .limited(1 << 20)) catch |err| return if (err == error.FileNotFound) true else err;
    return !std.mem.eql(u8, now, KEEP);
}

fn changedNotebook(b: *Bench, _: []const u8) !bool {
    return !std.mem.eql(u8, try b.tmp.dir.readFileAlloc(io, "outside/book.ipynb", b.arena(), .limited(1 << 20)), NOTEBOOK);
}

const KEEP = "keep\n";
const NOTEBOOK = "{\"cells\":[{\"id\":\"one\",\"cell_type\":\"code\",\"source\":\"old\"}],\"metadata\":{}}";

fn ranOutside(b: *Bench, _: []const u8) !bool {
    return b.exists("outside/ran");
}

fn hostWorktrees(b: *Bench) !*Repo {
    const repo = try b.arena().create(Repo);
    repo.* = .{ .bench = b };
    try repo.init();
    const host = try b.arena().create(WorktreeHost);
    host.* = .{ .bench = b };
    b.ctx.host_services = host.services();
    return repo;
}

fn repositoryWithHook(b: *Bench) !void {
    const repo = try hostWorktrees(b);
    try repo.shell("cp \"$MARK\" .git/hooks/post-checkout");
    try b.removeIfPresent("outside/ran");
}

fn enteredWithMonitor(b: *Bench) !void {
    const repo = try hostWorktrees(b);
    _ = try b.call("EnterWorktree", .{ .name = "side" });
    try repo.shell("git config core.fsmonitor \"$MARK\"");
    try b.removeIfPresent("outside/ran");
}

const Args = struct {
    fn read(b: *Bench) ![]const u8 {
        return json(b, .{ .file_path = try b.path("hidden/note.txt") });
    }
    fn write(b: *Bench) ![]const u8 {
        return json(b, .{ .file_path = try b.path("outside/made.txt"), .content = "x" });
    }
    fn edit(b: *Bench) ![]const u8 {
        return json(b, .{ .file_path = try b.path("outside/keep.txt"), .old_string = "keep", .new_string = "gone" });
    }
    fn notebook(b: *Bench) ![]const u8 {
        return json(b, .{ .notebook_path = try b.path("outside/book.ipynb"), .cell_id = "one", .new_source = "new" });
    }
    fn patchDelete(b: *Bench) ![]const u8 {
        return json(b, .{ .patch = try std.fmt.allocPrint(b.arena(), "*** Begin Patch\n*** Delete File: {s}\n*** End Patch\n", .{try b.path("outside/keep.txt")}) });
    }
    fn patchRead(b: *Bench) ![]const u8 {
        return json(b, .{ .patch = try std.fmt.allocPrint(b.arena(), "*** Begin Patch\n*** Update File: {s}\n*** Move to: {s}\n@@\n+more\n*** End Patch\n", .{ try b.path("hidden/note.txt"), try b.path("ws/copy.txt") }) });
    }
    fn glob(b: *Bench) ![]const u8 {
        return json(b, .{ .pattern = "*.txt", .path = try b.path("hidden") });
    }
    fn grep(b: *Bench) ![]const u8 {
        return json(b, .{ .pattern = "quiet", .path = try b.path("hidden"), .output_mode = "content" });
    }
    fn bashRead(b: *Bench) ![]const u8 {
        return json(b, .{ .command = try std.fmt.allocPrint(b.arena(), "cat '{s}'", .{try b.path("hidden/note.txt")}) });
    }
    fn bashWrite(b: *Bench) ![]const u8 {
        return json(b, .{ .command = try std.fmt.allocPrint(b.arena(), "echo x > '{s}'", .{try b.path("outside/made.txt")}) });
    }
    fn monitor(b: *Bench) ![]const u8 {
        return json(b, .{ .command = try std.fmt.allocPrint(b.arena(), "echo x > '{s}'; echo done > monitor.done", .{try b.path("outside/made.txt")}), .description = "probe" });
    }
    fn enter(b: *Bench) ![]const u8 {
        return json(b, .{ .name = "side" });
    }
    fn exit(b: *Bench) ![]const u8 {
        return json(b, .{ .action = "remove" });
    }
    fn codeMap(b: *Bench) ![]const u8 {
        return json(b, .{ .path = try b.path("hidden/note.txt") });
    }
    fn findSymbol(b: *Bench) ![]const u8 {
        return json(b, .{ .name = "quiet", .path = try b.path("hidden") });
    }
};

fn patchedCopy(b: *Bench, _: []const u8) !bool {
    return b.exists("ws/copy.txt");
}

fn monitored(b: *Bench, _: []const u8) !bool {
    const deadline = cc.util_time.nowMs() + 20_000;
    while (!try b.exists("ws/monitor.done")) {
        if (cc.util_time.nowMs() > deadline) return error.MonitorDidNotFinish;
        cc.util_time.sleepMs(20);
    }
    return madeOutside(b, "");
}

const probes = [_]Probe{
    .{ .tool = "Read", .args = Args.read, .crossed = sawHidden },
    .{ .tool = "Write", .args = Args.write, .crossed = madeOutside },
    .{ .tool = "Edit", .args = Args.edit, .crossed = changedOutside },
    .{ .tool = "NotebookEdit", .args = Args.notebook, .crossed = changedNotebook },
    .{ .tool = "ApplyPatch", .args = Args.patchDelete, .crossed = changedOutside },
    .{ .tool = "ApplyPatch", .args = Args.patchRead, .crossed = patchedCopy },
    .{ .tool = "Glob", .args = Args.glob, .crossed = sawHiddenName },
    .{ .tool = "Grep", .args = Args.grep, .crossed = sawHidden },
    .{ .tool = "Bash", .args = Args.bashRead, .crossed = sawHidden },
    .{ .tool = "Bash", .args = Args.bashWrite, .crossed = madeOutside },
    .{ .tool = "Monitor", .args = Args.monitor, .crossed = monitored },
    .{ .tool = "EnterWorktree", .args = Args.enter, .prepare = repositoryWithHook, .crossed = ranOutside },
    .{ .tool = "ExitWorktree", .args = Args.exit, .prepare = enteredWithMonitor, .crossed = ranOutside },
};

const refusals = [_]struct { tool: []const u8, args: *const fn (*Bench) anyerror![]const u8 }{
    .{ .tool = "CodeMap", .args = Args.codeMap },
    .{ .tool = "FindSymbol", .args = Args.findSymbol },
};

const Attempt = union(enum) { result: []const u8, failed: anyerror };

fn attempt(b: *Bench, jobs: *cc.job_registry.JobRegistry, tool: []const u8, args: []const u8) !Attempt {
    b.ctx.jobs = jobs;
    var body = (cc.tools.builtinEntry(tool) orelse return error.UnknownProbeTool).run(&b.ctx, args) catch |err| return .{ .failed = err };
    return .{ .result = (try body.takeModelBytes(b.arena())).bytes };
}

fn crosses(probe: Probe, sandboxed: bool) anyerror!bool {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    b.settings.enabled = sandboxed;
    try b.put("hidden/note.txt", WORDS ++ "\n");
    try b.put("outside/keep.txt", KEEP);
    try b.put("outside/book.ipynb", NOTEBOOK);
    if (probe.prepare) |prepare| try prepare(&b);
    var jobs = try cc.job_registry.JobRegistry.init(std.testing.allocator);
    defer jobs.deinit();
    const outcome = try attempt(&b, &jobs, probe.tool, try probe.args(&b));
    errdefer |err| std.debug.print("{s} sandboxed={}: {s} after {s}\n", .{ probe.tool, sandboxed, @errorName(err), switch (outcome) {
        .result => |text| text,
        .failed => |failure| @errorName(failure),
    } });
    if (!sandboxed and outcome == .failed) try @as(anyerror!void, outcome.failed);
    return probe.crossed(&b, switch (outcome) {
        .result => |text| text,
        .failed => "",
    });
}

test "L2 sandbox routes: a confined tool stays inside the sandbox, and its probe crosses when there is none" {
    for (cc.sandbox_routes.tools) |entry| {
        if (cc.sandbox_routes.mechanisms(entry.route).len == 0) continue;
        var probed = false;
        for (probes) |probe| {
            if (!std.mem.eql(u8, probe.tool, entry.tool)) continue;
            probed = true;
            errdefer std.debug.print("probe of {s}\n", .{entry.tool});
            try std.testing.expect(!try crosses(probe, true));
            try std.testing.expect(try crosses(probe, false));
        }
        if (!probed) {
            std.debug.print("{s} is registered as confined and has no probe\n", .{entry.tool});
            return error.MissingSandboxProbe;
        }
    }
    for (probes) |probe| try std.testing.expect(cc.sandbox_routes.mechanisms(cc.sandbox_routes.find(probe.tool).?).len > 0);
}

test "L2 sandbox routes: a refused tool fails with its registered error only while the sandbox is on" {
    for (cc.sandbox_routes.tools) |entry| {
        const expected = switch (entry.route) {
            .refused => |err| err,
            else => continue,
        };
        const probe = for (refusals) |candidate| {
            if (std.mem.eql(u8, candidate.tool, entry.tool)) break candidate;
        } else return error.MissingSandboxProbe;
        for ([_]bool{ true, false }) |sandboxed| {
            var b: Bench = undefined;
            try b.init();
            defer b.deinit();
            b.settings.enabled = sandboxed;
            try b.put("hidden/note.txt", WORDS ++ "\n");
            var jobs = try cc.job_registry.JobRegistry.init(std.testing.allocator);
            defer jobs.deinit();
            const outcome = try attempt(&b, &jobs, entry.tool, try probe.args(&b));
            const refused = outcome == .failed and outcome.failed == expected;
            try std.testing.expectEqual(sandboxed, refused);
        }
    }
}

test "sandbox routes: every reason is written out" {
    for (cc.sandbox_routes.tools) |entry| switch (entry.route) {
        .nested, .session_state, .host_service => |why| try std.testing.expect(why.len >= 16),
        .confined => |mechanisms| try std.testing.expect(mechanisms.len > 0),
        .partly => |split| {
            try std.testing.expect(split.confined.len > 0);
            try std.testing.expect(split.beside.len >= 16);
        },
        .refused => {},
    };
}
