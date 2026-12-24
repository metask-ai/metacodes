const std = @import("std");
const pfs = @import("platform").fs;
const common = @import("metacodes-guard").tools.common;
const path_mod = @import("metacodes-base").util.path;
const ToolContext = @import("context.zig").ToolContext;
const util_json = @import("metacodes-base").util.json;
const controller_git = @import("metacodes-base").util.controller_git;
const filesystem = @import("../sandbox/filesystem.zig");
const git_confinement = @import("../sandbox/git_confinement.zig");
const sandbox_exec = @import("metacodes-guard").sandbox.exec;

const FILTERS_NOTE = "This repository's Git attributes send some files through a filter. Filters do not run while the sandbox is on, so those files may hold a pointer or their stored form. If it uses Git LFS, run `git lfs pull` in the worktree.";

fn hasCheckoutFilters(ctx: *const ToolContext, worktree: []const u8) bool {
    const a = ctx.allocator;
    const committed = runGit(ctx, worktree, &.{}, &.{ "grep", "--cached", "-l", "-e", "filter=", "--", ":(top,glob)**/.gitattributes" }) catch return false;
    defer a.free(committed.stdout);
    defer a.free(committed.stderr);
    if (committed.exit_code == 0) return true;
    const git_dir = sandbox_exec.repositoryGitDir(a, worktree) orelse return false;
    defer a.free(git_dir);
    const path = std.fs.path.join(a, &.{ git_dir, "info", "attributes" }) catch return false;
    defer a.free(path);
    const fd = filesystem.open(ctx, path, .{ .ACCMODE = .RDONLY }, 0, false) catch return false;
    defer pfs.close(fd);
    const text = common.readAllFromFdCapped(fd, a, 1 << 20) catch return false;
    defer a.free(text);
    return std.mem.indexOf(u8, text, "filter=") != null;
}

pub const WorktreeEntry = struct {
    worktree_path: []u8,
    original_cwd: []u8,
};

pub fn enterExecute(ctx: *const ToolContext, args: []const u8) anyerror![]u8 {
    const a = ctx.allocator;
    const path_opt = common.extractJsonArg(args, "path");
    const name_opt = common.extractJsonArg(args, "name");

    if (path_opt) |path_raw| {
        // 切到已有 worktree。只归一化 path(name/base 是 worktree 名/git ref,不是文件系统路径)。
        if (path_raw.len == 0) return error.EmptyPath;
        // 归一化(展开 ~、折叠、查 traversal)。chdir/open 不认 ~。
        const path = try path_mod.normalizeChecked(a, path_raw, .{ .home = ctx.home_dir, .base_dir = ctx.cwd_abs });
        defer a.free(path);
        if (!worktreeExists(a, path)) return error.WorktreePathNotFound;
        try requireWorktreeHooks(ctx);
        const old_cwd = try workingCwd(ctx);
        defer a.free(old_cwd);
        const entered = try enter(ctx, path, old_cwd);
        defer a.free(entered);
        var reply: std.Io.Writer.Allocating = .init(a);
        defer reply.deinit();
        try reply.writer.writeAll("{\"worktree\":");
        try util_json.writeJsonString(&reply.writer, entered);
        try reply.writer.writeAll(",\"entered\":true,\"created\":false}");
        return reply.toOwnedSlice();
    }

    // 创建新 worktree
    const name = name_opt orelse blk: {
        // 默认 cczig-tmp-<6 hex>
        var buf: [16]u8 = undefined;
        const ns = @import("metacodes-base").util.time.nowNs();
        const id = try std.fmt.bufPrint(&buf, "cczig-{x}", .{@as(u32, @truncate(@as(u128, @intCast(ns))))});
        break :blk try a.dupe(u8, id);
    };
    defer if (name_opt == null) a.free(name);

    const base = common.extractJsonArg(args, "base") orelse "HEAD";
    try requireWorktreeHooks(ctx);

    // 路径:<cwd>/.metacodes/worktrees/<name>
    const cwd = try workingCwd(ctx);
    defer a.free(cwd);
    const wt_dir = try std.fmt.allocPrint(a, "{s}/.metacodes/worktrees", .{cwd});
    defer a.free(wt_dir);
    if (!filesystem.enabled(ctx)) try mkdirP(wt_dir);
    const wt_path = try std.fmt.allocPrint(a, "{s}/{s}", .{ wt_dir, name });
    defer a.free(wt_path);

    const out = addWorktree(ctx, cwd, name, wt_path, base) catch |err| {
        var reply: std.Io.Writer.Allocating = .init(a);
        defer reply.deinit();
        try reply.writer.writeAll("{\"error\":\"git_failed\",\"message\":");
        try util_json.writeJsonString(&reply.writer, @errorName(err));
        if (err == error.SandboxUnavailable and !@import("metacodes-guard").sandbox.exec.hostSupported()) {
            try reply.writer.writeAll(",\"note\":");
            try util_json.writeJsonString(&reply.writer, @import("metacodes-guard").sandbox.exec.refusalReason());
        } else if (err == error.GitFailed and filesystem.enabled(ctx)) {
            var why_arena = std.heap.ArenaAllocator.init(a);
            defer why_arena.deinit();
            if (try controller_git.whyNone(why_arena.allocator(), cwd)) |why| {
                try reply.writer.writeAll(",\"note\":");
                try util_json.writeJsonString(&reply.writer, why);
            }
        }
        try reply.writer.writeByte('}');
        return reply.toOwnedSlice();
    };
    defer a.free(out.stdout);
    defer a.free(out.stderr);
    if (out.exit_code != 0) {
        var reply: std.Io.Writer.Allocating = .init(a);
        defer reply.deinit();
        try reply.writer.print("{{\"error\":\"git_worktree_add_failed\",\"exit_code\":{d},\"stderr\":", .{out.exit_code});
        try util_json.writeJsonString(&reply.writer, out.stderr);
        if (filesystem.enabled(ctx)) if (git_confinement.refusalNote(a, cwd, out.stderr)) |note| {
            try reply.writer.writeAll(",\"note\":");
            try util_json.writeJsonString(&reply.writer, note);
        };
        try reply.writer.writeByte('}');
        return reply.toOwnedSlice();
    }

    const entered = try enter(ctx, wt_path, cwd);
    defer a.free(entered);

    var reply: std.Io.Writer.Allocating = .init(a);
    defer reply.deinit();
    try reply.writer.writeAll("{\"worktree\":");
    try util_json.writeJsonString(&reply.writer, entered);
    try reply.writer.writeAll(",\"branch\":");
    try util_json.writeJsonString(&reply.writer, name);
    try reply.writer.writeAll(",\"entered\":true,\"created\":true");
    if (filesystem.enabled(ctx) and hasCheckoutFilters(ctx, entered)) {
        try reply.writer.writeAll(",\"note\":");
        try util_json.writeJsonString(&reply.writer, FILTERS_NOTE);
    }
    try reply.writer.writeByte('}');
    return reply.toOwnedSlice();
}

pub fn exitExecute(ctx: *const ToolContext, args: []const u8) anyerror![]u8 {
    const a = ctx.allocator;
    const action = common.extractJsonArg(args, "action") orelse return error.MissingAction;
    if (!std.mem.eql(u8, action, "keep") and !std.mem.eql(u8, action, "remove")) {
        return error.InvalidAction;
    }
    const discard = blk: {
        const v = common.extractJsonArg(args, "discard_changes") orelse break :blk false;
        break :blk std.mem.eql(u8, v, "true");
    };

    try requireWorktreeHooks(ctx);
    // The host has already made the original directory the working root again;
    // if the process cannot follow, the entry (and that root) go back.
    const entry = try popWorktree(ctx) orelse return error.NotInWorktree;
    defer {
        a.free(entry.worktree_path);
        a.free(entry.original_cwd);
    }
    if (ctx.host_services.?.worktree_scope == .process) {
        chdir(entry.original_cwd) catch |err| {
            pushWorktree(ctx, entry.worktree_path, entry.original_cwd) catch {};
            return err;
        };
    }

    var removed = false;
    if (std.mem.eql(u8, action, "remove")) {
        const git_args: []const []const u8 = if (discard)
            &.{ "worktree", "remove", "--force", entry.worktree_path }
        else
            &.{ "worktree", "remove", entry.worktree_path };
        const out = runGit(ctx, entry.original_cwd, &.{std.fs.path.dirname(entry.worktree_path) orelse entry.worktree_path}, git_args) catch null;
        if (out) |o| {
            defer a.free(o.stdout);
            defer a.free(o.stderr);
            if (o.exit_code == 0) removed = true;
        }
    }

    var reply: std.Io.Writer.Allocating = .init(a);
    defer reply.deinit();
    try reply.writer.writeAll("{\"left\":");
    try util_json.writeJsonString(&reply.writer, entry.worktree_path);
    try reply.writer.print(",\"removed\":{},\"original_cwd\":", .{removed});
    try util_json.writeJsonString(&reply.writer, entry.original_cwd);
    try reply.writer.writeByte('}');
    return reply.toOwnedSlice();
}

fn addWorktree(ctx: *const ToolContext, cwd: []const u8, name: []const u8, path: []const u8, base: []const u8) !common.SpawnOut {
    if (!filesystem.enabled(ctx)) return runGit(ctx, cwd, &.{}, &.{ "worktree", "add", "-b", name, path, base });
    const added = try runGit(ctx, cwd, &.{}, &.{ "worktree", "add", "--no-checkout", "-b", name, path, base });
    if (added.exit_code != 0) return added;
    ctx.allocator.free(added.stdout);
    ctx.allocator.free(added.stderr);
    const filled = runGit(ctx, path, &.{}, &.{ "read-tree", "-u", "--reset", "HEAD" });
    if (filled) |out| {
        if (out.exit_code == 0) return out;
    } else |_| {}
    for ([_][]const []const u8{ &.{ "worktree", "remove", "--force", path }, &.{ "branch", "-D", name } }) |args| {
        const undone = runGit(ctx, cwd, &.{}, args) catch continue;
        ctx.allocator.free(undone.stdout);
        ctx.allocator.free(undone.stderr);
    }
    return filled;
}

fn runGit(ctx: *const ToolContext, cwd: []const u8, writable: []const []const u8, args: []const []const u8) !common.SpawnOut {
    var arena_state = std.heap.ArenaAllocator.init(ctx.allocator);
    defer arena_state.deinit();
    const argv = try controller_git.argv(arena_state.allocator(), cwd, args, try filesystem.repositoryPrograms(ctx), ctx.abort);
    var confined = try filesystem.wrapGit(ctx, cwd, writable, argv);
    defer if (confined) |*command| command.deinit();
    var out = try common.spawnCaptureWithStderrTimed(if (confined) |command| command.argv else argv, ctx.allocator, ctx.abort, 30_000, ctx.spawn_tick_fn, common.MAX_SPAWN_CAPTURE_BYTES, cwd);
    if (confined) |command| out.exit_code = command.wrapped.childExitCode(out.exit_code);
    return out;
}

// ============================================================================
// Worktree 栈管理 — 通过 ToolContext 上的 callback 回到 App
// ============================================================================

/// Checked after the arguments, before git or chdir: a host without the hooks
/// (a subagent, a backgrounded session) must not end up in a worktree it does
/// not know about.
fn requireWorktreeHooks(ctx: *const ToolContext) !void {
    const hs = ctx.host_services orelse return error.WorktreeStateUnavailable;
    if (!hs.canSwitchWorktree()) return error.WorktreeStateUnavailable;
}

/// chdir into `target` and register it with the host as the working root, by
/// its physical path (the one getcwd and every later tool call see). Any
/// failure puts the process back in `from`. Returns that path (caller frees).
fn enter(ctx: *const ToolContext, target: []const u8, from: []const u8) ![]u8 {
    if (ctx.host_services.?.worktree_scope == .session) {
        const path_z = try ctx.allocator.dupeZ(u8, target);
        defer ctx.allocator.free(path_z);
        var buffer: [std.fs.max_path_bytes + 1]u8 = undefined;
        const resolved = pfs.realpath(path_z.ptr, &buffer) orelse return error.ChdirFailed;
        const physical = try ctx.allocator.dupe(u8, std.mem.span(resolved));
        errdefer ctx.allocator.free(physical);
        try pushWorktree(ctx, physical, from);
        return physical;
    }
    try chdir(target);
    errdefer chdir(from) catch {};
    const physical = try getCwd(ctx.allocator);
    errdefer ctx.allocator.free(physical);
    try pushWorktree(ctx, physical, from);
    return physical;
}

fn workingCwd(ctx: *const ToolContext) ![]u8 {
    if (ctx.host_services) |host| {
        if (host.worktree_scope == .session)
            return ctx.allocator.dupe(u8, host.workingRoot() orelse ctx.cwd_abs);
    }
    return getCwd(ctx.allocator);
}

fn pushWorktree(ctx: *const ToolContext, wt_path: []const u8, cwd: []const u8) !void {
    const hs = ctx.host_services orelse return error.WorktreeStateUnavailable;
    // 单一失败点:能力缺失映射成 WorktreeStateUnavailable;真实 push 错误(如 OOM)照常上抛。
    hs.worktreePush(wt_path, cwd) catch |e| switch (e) {
        error.HostCapabilityUnavailable => return error.WorktreeStateUnavailable,
        else => return e,
    };
}

fn popWorktree(ctx: *const ToolContext) !?WorktreeEntry {
    const hs = ctx.host_services orelse return error.WorktreeStateUnavailable;
    return hs.worktreePop(ctx.allocator) catch |e| switch (e) {
        error.HostCapabilityUnavailable => return error.WorktreeStateUnavailable,
        else => return e,
    };
}

// ============================================================================
// 工具调用
// ============================================================================

fn chdir(path: []const u8) !void {
    const path_z = try std.heap.page_allocator.dupeZ(u8, path);
    defer std.heap.page_allocator.free(path_z);
    if (pfs.chdir(path_z) != 0) return error.ChdirFailed; // 宽字符(#121):CJK worktree 路径
}

fn getCwd(allocator: std.mem.Allocator) ![]u8 {
    return @import("metacodes-base").util.fs.getCwd(allocator);
}

fn mkdirP(path: []const u8) !void {
    // 唯一的 mkdir -p 走查器在 util/fs.zig(Windows 两种分隔符 + 盘符前缀都在那里处理)。
    return @import("metacodes-base").util.fs.mkdirBestEffort(path, 0o755);
}

fn worktreeExists(allocator: std.mem.Allocator, path: []const u8) bool {
    // 目录存在即认为是 worktree(更严格的方法是 git worktree list 然后匹配)。按目录打开:
    // 以文件方式 open 一个目录在 Windows 上总是失败(EnterWorktree path= 在那里从来进不去),
    // 而一个普通文件也不是 worktree。
    const path_z = allocator.dupeZ(u8, path) catch return false;
    defer allocator.free(path_z);
    const pdir = @import("platform").dir;
    var iterator = pdir.open(path_z.ptr) orelse return false;
    pdir.close(&iterator);
    return true;
}

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;

test "EnterWorktree: empty path errors" {
    const ctx = ToolContext.simple(testing.allocator);
    try testing.expectError(error.EmptyPath, enterExecute(&ctx, "{\"path\":\"\"}"));
}

test "EnterWorktree: nonexistent path errors" {
    const ctx = ToolContext.simple(testing.allocator);
    try testing.expectError(error.WorktreePathNotFound, enterExecute(&ctx, "{\"path\":\"/tmp/nonexistent-wt-99999\"}"));
}

test "ExitWorktree: missing action errors" {
    const ctx = ToolContext.simple(testing.allocator);
    try testing.expectError(error.MissingAction, exitExecute(&ctx, "{}"));
}

test "ExitWorktree: invalid action errors" {
    const ctx = ToolContext.simple(testing.allocator);
    try testing.expectError(error.InvalidAction, exitExecute(&ctx, "{\"action\":\"bogus\"}"));
}

test "ExitWorktree: not in worktree errors" {
    var state: std.ArrayList(WorktreeEntry) = .empty;
    defer state.deinit(testing.allocator);
    var ctx = ToolContext.simple(testing.allocator);
    const Hook = struct {
        fn push(s: *anyopaque, wt: []const u8, cwd: []const u8) anyerror!void {
            _ = s;
            _ = wt;
            _ = cwd;
        }
        fn pop(s: *anyopaque, a: std.mem.Allocator) anyerror!?WorktreeEntry {
            const stack: *std.ArrayList(WorktreeEntry) = @ptrCast(@alignCast(s));
            _ = a;
            if (stack.items.len == 0) return null;
            return stack.pop();
        }
    };
    ctx.host_services = .{ .ctx = @ptrCast(&state), .worktreePushFn = &Hook.push, .worktreePopFn = &Hook.pop };
    try testing.expectError(error.NotInWorktree, exitExecute(&ctx, "{\"action\":\"keep\"}"));
}

test "EnterWorktree: a host without the hooks is refused before the process moves" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(testing.io, &buf);
    const before = try getCwd(testing.allocator);
    defer testing.allocator.free(before);
    var ctx = ToolContext.simple(testing.allocator);
    const args = try std.fmt.allocPrint(testing.allocator, "{f}", .{std.json.fmt(.{ .path = buf[0..len] }, .{})});
    defer testing.allocator.free(args);
    // No host at all, and a host that can activate skills but not switch worktrees.
    try testing.expectError(error.WorktreeStateUnavailable, enterExecute(&ctx, args));
    const Skill = struct {
        fn activate(_: *anyopaque, _: []const u8, _: []const []const u8, _: []const []const u8) anyerror!void {}
    };
    var unused: u8 = 0;
    ctx.host_services = (@import("context.zig").HostServices{ .ctx = @ptrCast(&unused), .activateSkillFn = &Skill.activate }).skillOnly();
    try testing.expectError(error.WorktreeStateUnavailable, enterExecute(&ctx, args));
    const after = try getCwd(testing.allocator);
    defer testing.allocator.free(after);
    try testing.expectEqualStrings(before, after);
}

test "EnterWorktree: an existing directory is found on every platform, a file is not a worktree" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(testing.io, &buf);
    try testing.expect(worktreeExists(testing.allocator, buf[0..len]));
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "plain.txt", .data = "x" });
    const file = try std.fs.path.join(testing.allocator, &.{ buf[0..len], "plain.txt" });
    defer testing.allocator.free(file);
    try testing.expect(!worktreeExists(testing.allocator, file));
}
