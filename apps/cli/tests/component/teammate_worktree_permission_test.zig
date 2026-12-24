const std = @import("std");
const builtin = @import("builtin");
const cli_args = @import("cli_arguments.zig");
const App = @import("metacodes-runner").app_root.App;
const startup = @import("metacodes-runner").startup;
const core = @import("test_core");
const harness = @import("harness");
const ppaths = @import("platform").paths;
const pfs = @import("platform").fs;

const EnvGuard = struct {
    allocator: std.mem.Allocator,
    name: [*:0]const u8,
    previous: ?[:0]u8,

    fn set(allocator: std.mem.Allocator, name: [*:0]const u8, value: [*:0]const u8) !EnvGuard {
        const previous = if (std.c.getenv(name)) |raw| try allocator.dupeZ(u8, std.mem.span(raw)) else null;
        ppaths.setEnv(name, value);
        return .{ .allocator = allocator, .name = name, .previous = previous };
    }

    fn restore(self: *EnvGuard) void {
        if (self.previous) |previous| {
            ppaths.setEnv(self.name, previous.ptr);
            self.allocator.free(previous);
        } else {
            ppaths.unsetEnv(self.name);
        }
        self.* = undefined;
    }
};

const FINAL_SSE =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_final\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"done\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":1}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

const USER_SETTINGS = "{\"permissions\":{\"deny\":[\"Write(/secret/**)\"]}}";

fn writeArgs(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    var input: std.Io.Writer.Allocating = .init(allocator);
    defer input.deinit();
    try input.writer.writeAll("{\"file_path\":");
    try std.json.Stringify.encodeJsonString(path, .{}, &input.writer);
    try input.writer.writeAll(",\"content\":\"teammate\\n\"}");
    return input.toOwnedSlice();
}

fn writesSse(allocator: std.mem.Allocator, paths: []const []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    const w = &out.writer;
    try w.writeAll("data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_w\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n");
    for (paths, 0..) |path, i| {
        const args = try writeArgs(allocator, path);
        defer allocator.free(args);
        try w.print("data: {{\"type\":\"content_block_start\",\"index\":{d},\"content_block\":{{\"type\":\"tool_use\",\"id\":\"tu_{d}\",\"name\":\"Write\",\"input\":{{}}}}}}\n\n", .{ i, i });
        try w.print("data: {{\"type\":\"content_block_delta\",\"index\":{d},\"delta\":{{\"type\":\"input_json_delta\",\"partial_json\":{f}}}}}\n\n", .{ i, std.json.fmt(args, .{}) });
        try w.print("data: {{\"type\":\"content_block_stop\",\"index\":{d}}}\n\n", .{i});
    }
    try w.writeAll("data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"},\"usage\":{\"output_tokens\":1}}\n\n");
    try w.writeAll("data: {\"type\":\"message_stop\"}\n\n");
    return out.toOwnedSlice();
}

fn chdirTo(path: []const u8) !void {
    var buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const z = try std.fmt.bufPrintZ(&buf, "{s}", .{path});
    if (pfs.chdir(z.ptr) != 0) return error.ChdirFailed;
}

fn existsAt(path: []const u8) bool {
    var buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const z = std.fmt.bufPrintZ(&buf, "{s}", .{path}) catch return false;
    return pfs.exists(z.ptr);
}

const Fixture = struct {
    tmp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    io_rt: std.Io.Threaded,
    home_guard: EnvGuard,
    codex_guard: EnvGuard,
    probe_guard: EnvGuard,
    autostart_guard: EnvGuard,
    server: *harness.MockServer,
    previous_cwd: []u8,
    repo: []const u8,
    worktree: []const u8,
    responses: [2][]const u8,
    app: *App,
    host: startup.TeammateHost,

    const Script = enum { idle, writes };

    fn setup(self: *Fixture, script: Script) !void {
        const a = std.testing.allocator;
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const len = try self.tmp.dir.realPath(std.testing.io, &root_buffer);

        self.arena = std.heap.ArenaAllocator.init(a);
        errdefer self.arena.deinit();
        const allocator = self.arena.allocator();
        const root = try allocator.dupe(u8, root_buffer[0..len]);
        const home = try std.fs.path.join(allocator, &.{ root, "home" });
        self.repo = try std.fs.path.join(allocator, &.{ root, "repo" });
        self.worktree = try std.fs.path.join(allocator, &.{ root, "wt" });
        try self.tmp.dir.createDirPath(std.testing.io, "repo/.git");
        try self.tmp.dir.createDirPath(std.testing.io, "wt/.git");
        try self.tmp.dir.createDirPath(std.testing.io, "wt/secret");
        try self.tmp.dir.createDirPath(std.testing.io, "home/.claude");
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "home/.claude/settings.json", .data = USER_SETTINGS });

        self.home_guard = try EnvGuard.set(a, "HOME", (try allocator.dupeZ(u8, home)).ptr);
        errdefer self.home_guard.restore();
        self.codex_guard = try EnvGuard.set(a, "CODEX_HOME", (try std.fs.path.joinZ(allocator, &.{ home, ".codex" })).ptr);
        errdefer self.codex_guard.restore();
        self.probe_guard = try EnvGuard.set(a, "METACODES_NO_PROBE", "1");
        errdefer self.probe_guard.restore();
        self.autostart_guard = try EnvGuard.set(a, "METACODES_KG_AUTOSTART", "0");
        errdefer self.autostart_guard.restore();

        self.responses = switch (script) {
            .idle => .{ FINAL_SSE, FINAL_SSE },
            .writes => .{ try writesSse(allocator, &.{
                try std.fs.path.join(allocator, &.{ self.worktree, "inside.txt" }),
                "relative.txt",
                try std.fs.path.join(allocator, &.{ self.worktree, "secret", "k.txt" }),
                try std.fs.path.join(allocator, &.{ self.repo, "lead.txt" }),
            }), FINAL_SSE },
        };
        self.server = try harness.MockServer.startCassette(&self.responses, 0);
        errdefer self.server.stop();
        const url_z = try allocator.dupeZ(u8, try self.server.urlOwned(allocator));
        const argv = [_][*:0]const u8{ "metacodes", "-p", "hi", "--base-url", url_z.ptr, "--model", "test-model", "--permission", "acceptEdits" };
        const config = cli_args.parse(&argv, allocator);
        try std.testing.expect(config.parse_error == null);

        self.previous_cwd = try core.util_fs.getCwd(a);
        errdefer a.free(self.previous_cwd);
        try chdirTo(self.repo);
        errdefer chdirTo(self.previous_cwd) catch {};

        self.io_rt = @import("platform").signal.threadedIo(allocator, .{});
        errdefer self.io_rt.deinit();
        self.app = try App.init(a, self.io_rt.io(), config, "test-key");
        errdefer self.app.deinit();
        try std.testing.expectEqualStrings(self.repo, self.app.permission_ctx.match_ctx.cwd);
        self.host = .init(self.app, a);
    }

    fn deinit(self: *Fixture) void {
        self.app.deinit();
        self.io_rt.deinit();
        chdirTo(self.previous_cwd) catch {};
        std.testing.allocator.free(self.previous_cwd);
        self.server.stop();
        self.autostart_guard.restore();
        self.probe_guard.restore();
        self.codex_guard.restore();
        self.home_guard.restore();
        self.arena.deinit();
        self.tmp.cleanup();
    }

    fn enterWorktree(self: *Fixture) !void {
        const a = std.testing.allocator;
        const new_cwd = try a.dupe(u8, self.worktree);
        const new_root = a.dupe(u8, self.worktree) catch |err| {
            a.free(new_cwd);
            return err;
        };
        try chdirTo(self.worktree);
        const host = self.host.host();
        host.vtable.enterWorktree(host.ctx, new_cwd, new_root);
    }

    fn check(self: *Fixture, path: []const u8) !core.permission.PermissionResult {
        const args = try writeArgs(std.testing.allocator, path);
        defer std.testing.allocator.free(args);
        return core.permission.checkPermission(&self.app.permission_ctx, "Write", args);
    }

    fn pathOf(self: *Fixture, parts: []const []const u8) ![]const u8 {
        return std.fs.path.join(self.arena.allocator(), parts);
    }
};

test "L2 teammate worktree: entering the worktree moves the permission working directory" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fx: Fixture = undefined;
    try fx.setup(.idle);
    defer fx.deinit();

    try fx.enterWorktree();

    try std.testing.expectEqual(core.permission.PermissionResult.allow, try fx.check(try fx.pathOf(&.{ fx.worktree, "a.txt" })));
    try std.testing.expectEqual(core.permission.PermissionResult.allow, try fx.check("relative.txt"));
    try std.testing.expectEqual(core.permission.PermissionResult.deny, try fx.check(try fx.pathOf(&.{ fx.worktree, "secret", "k.txt" })));
    try std.testing.expectEqual(core.permission.PermissionResult.ask, try fx.check(try fx.pathOf(&.{ fx.repo, "lead.txt" })));
    try std.testing.expectEqualStrings(fx.worktree, fx.app.permission_ctx.match_ctx.cwd);
    try std.testing.expectEqualStrings(fx.worktree, fx.app.permission_ctx.match_ctx.project_root);
}

test "L2 teammate worktree: entering the worktree names it in the system prompt" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fx: Fixture = undefined;
    try fx.setup(.idle);
    defer fx.deinit();
    try std.testing.expect(std.mem.indexOf(u8, fx.app.system_prompt.?, fx.repo) != null);

    try fx.enterWorktree();

    try std.testing.expect(std.mem.indexOf(u8, fx.app.system_prompt.?, fx.worktree) != null);
    try std.testing.expect(std.mem.indexOf(u8, fx.app.system_prompt.?, fx.repo) == null);
}

test "L2 teammate worktree: a turn under acceptEdits writes in the worktree and the deny rule still holds" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var fx: Fixture = undefined;
    try fx.setup(.writes);
    defer fx.deinit();

    try fx.enterWorktree();
    try fx.app.conversation.appendText(.user, "write the files");
    const session = core.session_id.gen();
    var sw = core.swarm_context.SwarmContext{ .allocator = a, .session = session, .state_root = fx.app.stateRoot(), .self_name = "worker", .team_sanitized = try a.dupe(u8, "proj") };
    defer sw.deinit();
    const host = fx.host.host();
    const stop = try host.vtable.runTurn(host.ctx, .{ .swarm = &sw, .session = session, .agent_ident = core.session_id.gen(), .agent_id = "worker@proj" });
    try std.testing.expectEqual(core.agent_loop.StopReason.end_turn, stop);

    try std.testing.expectEqual(@as(usize, 2), fx.server.requestCount());
    try std.testing.expect(existsAt(try fx.pathOf(&.{ fx.worktree, "inside.txt" })));
    try std.testing.expect(existsAt(try fx.pathOf(&.{ fx.worktree, "relative.txt" })));
    try std.testing.expect(!existsAt(try fx.pathOf(&.{ fx.repo, "relative.txt" })));
    try std.testing.expect(!existsAt(try fx.pathOf(&.{ fx.worktree, "secret", "k.txt" })));
    try std.testing.expect(!existsAt(try fx.pathOf(&.{ fx.repo, "lead.txt" })));
}
