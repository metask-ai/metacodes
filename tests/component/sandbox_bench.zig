const std = @import("std");
const cc = @import("test_core");
const platform = @import("platform");
const pfs = platform.fs;

const io = std.testing.io;
const Settings = cc.sandbox_config.SandboxSettings;
const Status = cc.file_change.Status;

pub const Bench = struct {
    tmp: std.testing.TmpDir,
    arena_state: std.heap.ArenaAllocator,
    root: []const u8,
    settings: Settings,
    detail: ?[]const u8,
    ctx: cc.tool_context.ToolContext,
    changes: cc.tool_exec.Collector,

    pub fn init(self: *Bench) !void {
        if (!cc.sandbox_exec.hostSupported()) return if (required()) error.SandboxRequiredByTests else error.SkipZigTest;
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        self.arena_state = .init(std.testing.allocator);
        errdefer self.arena_state.deinit();
        for ([_][]const u8{ "ws", "outside", "hidden" }) |dir| try self.tmp.dir.createDirPath(io, dir);
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        self.root = try self.arena().dupe(u8, buf[0..try self.tmp.dir.realPath(io, &buf)]);
        const deny_write = try self.arena().dupe([]const u8, &.{try self.path("outside")});
        const deny_read = try self.arena().dupe([]const u8, &.{try self.path("hidden")});
        self.settings = .{ .enabled = true, .deny_write = deny_write, .deny_read = deny_read };
        self.detail = null;
        self.ctx = .simple(self.arena());
        self.ctx.cwd_abs = try self.path("ws");
        self.ctx.resolve_relative_paths = true;
        self.ctx.sandbox = &self.settings;
        self.ctx.error_detail = &self.detail;
        self.changes = .{ .allocator = self.arena(), .ctx = &self.ctx, .tool = "ApplyPatch", .tool_use_id = "tu_0", .agent_depth = 0 };
        self.ctx.file_change_sink = self.changes.sink();
    }

    fn required() bool {
        if (@import("builtin").os.tag == .macos) return true;
        const set = platform.paths.envOwned(std.testing.allocator, "METACODES_TEST_REQUIRE_SANDBOX") catch return true;
        const value = set orelse return false;
        defer std.testing.allocator.free(value);
        return std.mem.eql(u8, value, "1");
    }

    pub fn deinit(self: *Bench) void {
        self.arena_state.deinit();
        self.tmp.cleanup();
    }

    pub fn arena(self: *Bench) std.mem.Allocator {
        return self.arena_state.allocator();
    }

    pub fn path(self: *Bench, rel: []const u8) ![]const u8 {
        return std.fs.path.join(self.arena(), &.{ self.root, rel });
    }

    pub fn put(self: *Bench, rel: []const u8, bytes: []const u8) !void {
        try self.tmp.dir.writeFile(io, .{ .sub_path = rel, .data = bytes });
    }

    pub fn expectFile(self: *Bench, rel: []const u8, bytes: []const u8) !void {
        try std.testing.expectEqualStrings(bytes, try self.tmp.dir.readFileAlloc(io, rel, self.arena(), .limited(1 << 20)));
    }

    pub fn exists(self: *Bench, rel: []const u8) !bool {
        const z = try self.arena().dupeZ(u8, try self.path(rel));
        return pfs.pathKindNoFollow(z.ptr) != .missing;
    }

    pub fn expectNames(self: *Bench, rel: []const u8, expected: []const []const u8) !void {
        var dir = try self.tmp.dir.openDir(io, rel, .{ .iterate = true });
        defer dir.close(io);
        var found: usize = 0;
        var entries = dir.iterate();
        while (try entries.next(io)) |entry| : (found += 1) {
            for (expected) |name| {
                if (std.mem.eql(u8, entry.name, name)) break;
            } else return error.TestUnexpectedFile;
        }
        try std.testing.expectEqual(expected.len, found);
    }

    pub fn removeIfPresent(self: *Bench, rel: []const u8) !void {
        self.tmp.dir.deleteFile(io, rel) catch |err| if (err != error.FileNotFound) return err;
    }

    pub fn call(self: *Bench, tool: []const u8, args: anytype) ![]const u8 {
        self.detail = null;
        self.changes.items.clearRetainingCapacity();
        var outcome = try cc.tools.dispatch(&self.ctx, tool, try std.json.Stringify.valueAlloc(self.arena(), args, .{}));
        return (try outcome.ok.takeModelBytes(self.arena())).bytes;
    }

    pub fn patch(self: *Bench, body: []const u8) ![]const u8 {
        return self.call("ApplyPatch", .{ .patch = try std.fmt.allocPrint(self.arena(), "*** Begin Patch\n{s}\n*** End Patch\n", .{body}) });
    }

    pub fn expectStatuses(self: *Bench, expected: []const Status) !void {
        try std.testing.expectEqual(expected.len, self.changes.items.items.len);
        for (expected, self.changes.items.items) |want, got| try std.testing.expectEqual(want, got.status);
    }

    pub fn expectDetail(self: *Bench, needles: []const []const u8) !void {
        const text = self.detail orelse return error.MissingErrorDetail;
        for (needles) |needle| if (std.mem.indexOf(u8, text, needle) == null) {
            std.debug.print("expected {s} in {s}\n", .{ needle, text });
            return error.TestExpectedSubstring;
        };
    }
};

pub const Repo = struct {
    bench: *Bench,

    pub fn init(self: *Repo) !void {
        const b = self.bench;
        try b.put("mark.sh", try std.fmt.allocPrint(b.arena(), "#!/bin/sh\necho ran >> '{s}'\ncat 2>/dev/null\n", .{try b.path("outside/ran")}));
        try b.put("mark-only.sh", try std.fmt.allocPrint(b.arena(), "#!/bin/sh\necho ran >> '{s}'\n", .{try b.path("outside/ran")}));
        for ([_][]const u8{ "mark.sh", "mark-only.sh" }) |script| {
            const mark = try b.arena().dupeZ(u8, try b.path(script));
            if (pfs.chmod(mark.ptr, 0o755) != 0) return error.ChmodFailed;
        }
        try self.shell("git init -q . && git config user.name t && git config user.email t@t && echo one > a.txt && git add a.txt && git commit -qm seed");
    }

    pub fn shell(self: *Repo, script: []const u8) !void {
        const b = self.bench;
        const command = try std.fmt.allocPrintSentinel(b.arena(), "export PATH=/usr/bin:/bin HOME='{s}' GIT_CONFIG_NOSYSTEM=1 MARK='{s}' MARK_ONLY='{s}'; cd '{s}' && {{ {s}; }}", .{ b.root, try b.path("mark.sh"), try b.path("mark-only.sh"), try b.path("ws"), script }, 0);
        const argv = [_]?[*:0]const u8{ "/bin/sh", "-c", command.ptr, null };
        const out = try cc.tools_common.spawnCaptureWithStderrTimed(&argv, b.arena(), null, 30_000, null, 1 << 20, null);
        if (out.exit_code == 0) return;
        std.debug.print("setup exited {d}: {s}\n", .{ out.exit_code, out.stderr });
        return error.RepositorySetupFailed;
    }
};

pub const WorktreeHost = struct {
    bench: *Bench,
    stack: std.ArrayList(cc.tools_worktree.WorktreeEntry) = .empty,

    fn push(raw: *anyopaque, path: []const u8, original: []const u8) anyerror!void {
        const self: *WorktreeHost = @ptrCast(@alignCast(raw));
        const a = self.bench.arena();
        try self.stack.append(a, .{ .worktree_path = try a.dupe(u8, path), .original_cwd = try a.dupe(u8, original) });
        self.bench.ctx.cwd_abs = self.stack.items[self.stack.items.len - 1].worktree_path;
    }

    fn pop(raw: *anyopaque, a: std.mem.Allocator) anyerror!?cc.tools_worktree.WorktreeEntry {
        const self: *WorktreeHost = @ptrCast(@alignCast(raw));
        const top = self.stack.pop() orelse return null;
        self.bench.ctx.cwd_abs = top.original_cwd;
        return .{ .worktree_path = try a.dupe(u8, top.worktree_path), .original_cwd = try a.dupe(u8, top.original_cwd) };
    }

    pub fn services(self: *WorktreeHost) cc.tool_context.HostServices {
        return .{ .ctx = self, .worktree_scope = .session, .worktreePushFn = push, .worktreePopFn = pop };
    }
};
