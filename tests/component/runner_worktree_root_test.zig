const std = @import("std");
const builtin = @import("builtin");
const harness = @import("harness");
const runner = @import("test_runner");
const core = @import("test_core");
const ppaths = @import("platform").paths;

const FINAL_SSE =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_final\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"done\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":1}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

const EnvGuard = struct {
    name: [*:0]const u8,
    previous: ?[:0]u8,

    fn set(name: [*:0]const u8, value: ?[*:0]const u8) !EnvGuard {
        const previous = if (std.c.getenv(name)) |raw| try std.testing.allocator.dupeZ(u8, std.mem.span(raw)) else null;
        if (value) |v| ppaths.setEnv(name, v) else ppaths.unsetEnv(name);
        return .{ .name = name, .previous = previous };
    }

    fn restore(self: EnvGuard) void {
        if (self.previous) |previous| {
            ppaths.setEnv(self.name, previous.ptr);
            std.testing.allocator.free(previous);
        } else ppaths.unsetEnv(self.name);
    }
};

fn toolUse(a: std.mem.Allocator, id: []const u8, name: []const u8, input: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    errdefer out.deinit();
    const w = &out.writer;
    try w.writeAll("data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_tools\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n");
    try w.print("data: {{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{{\"type\":\"tool_use\",\"id\":\"{s}\",\"name\":\"{s}\",\"input\":{{}}}}}}\n\n", .{ id, name });
    try w.print("data: {{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{{\"type\":\"input_json_delta\",\"partial_json\":{f}}}}}\n\n", .{std.json.fmt(input, .{})});
    try w.writeAll("data: {\"type\":\"content_block_stop\",\"index\":0}\n\n");
    try w.writeAll("data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"},\"usage\":{\"output_tokens\":1}}\n\n");
    try w.writeAll("data: {\"type\":\"message_stop\"}\n\n");
    return out.toOwnedSlice();
}

fn toolResultText(a: std.mem.Allocator, body: []const u8, id: []const u8) ![]const u8 {
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, body, .{});
    const messages = parsed.object.get("messages") orelse return error.MissingMessages;
    for (messages.array.items) |message| {
        const content = message.object.get("content") orelse continue;
        if (content != .array) continue;
        for (content.array.items) |block| {
            if (block != .object) continue;
            const kind = block.object.get("type") orelse continue;
            if (!std.mem.eql(u8, kind.string, "tool_result")) continue;
            const tool_use_id = block.object.get("tool_use_id") orelse continue;
            if (!std.mem.eql(u8, tool_use_id.string, id)) continue;
            return std.json.Stringify.valueAlloc(a, block.object.get("content") orelse .null, .{});
        }
    }
    return error.MissingToolResult;
}

fn runGit(a: std.mem.Allocator, cwd: []const u8, args: []const []const u8) ![]u8 {
    var argv: std.ArrayList(?[*:0]const u8) = .empty;
    for ([_][]const u8{ "/usr/bin/env", "git", "-C", cwd }) |arg| try argv.append(a, (try a.dupeZ(u8, arg)).ptr);
    for (args) |arg| try argv.append(a, (try a.dupeZ(u8, arg)).ptr);
    try argv.append(a, null);
    const out = try core.tools_common.spawnCaptureWithStderrTimed(argv.items, a, null, 30_000, null, core.tools_common.MAX_SPAWN_CAPTURE_BYTES, null);
    if (out.exit_code != 0) {
        std.debug.print("git {s} failed: {s}\n", .{ args[0], out.stderr });
        return error.GitFailed;
    }
    return out.stdout;
}

fn chdirTo(path: []const u8) !void {
    var buffer: [std.fs.max_path_bytes + 1]u8 = undefined;
    const z = try std.fmt.bufPrintZ(&buffer, "{s}", .{path});
    if (std.c.chdir(z.ptr) != 0) return error.ChdirFailed;
}

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) == null) {
        std.debug.print("expected to find\n  {s}\nin\n  {s}\n", .{ needle, haystack });
        return error.TestExpectedSubstring;
    }
}

fn noHelp() void {}

test "L2 EnterWorktree without a path creates a named git worktree and the headless session's root and its next tool call move into it" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    try tmp.dir.createDirPath(std.testing.io, "repo");
    try tmp.dir.createDirPath(std.testing.io, ".metacodes");
    const repo = try std.fs.path.join(arena, &.{ root, "repo" });
    _ = try runGit(arena, repo, &.{ "init", "-q" });
    _ = try runGit(arena, repo, &.{ "-c", "user.email=t@metacodes.local", "-c", "user.name=t", "commit", "-q", "--allow-empty", "-m", "seed" });
    const worktree = try std.fmt.allocPrint(arena, "{s}/.metacodes/worktrees/wt-named", .{repo});

    const home_z = try arena.dupeZ(u8, root);
    const guards = [_]EnvGuard{
        try EnvGuard.set("HOME", home_z.ptr),
        try EnvGuard.set("METACODES_NO_PROBE", "1"),
        try EnvGuard.set("METACODES_KG_AUTOSTART", "0"),
        try EnvGuard.set("CODEX_HOME", null),
    };
    defer for (guards) |guard| guard.restore();

    const enter = try toolUse(arena, "tu_enter", "EnterWorktree", "{\"name\":\"wt-named\"}");
    const pwd = try toolUse(arena, "tu_pwd", "Bash", "{\"command\":\"pwd -P\"}");
    var server = try harness.MockServer.startCassette(&.{ enter, pwd, FINAL_SSE }, 0);
    defer server.stop();
    const url = try arena.dupeZ(u8, try server.urlOwned(arena));
    var config = runner.startup.parseArgsForTest(&.{ "metacodes", "--permission", "bypassPermissions", "--base-url", url.ptr, "--model", "test-model" }, arena, noHelp);
    try std.testing.expect(config.parse_error == null);
    config.state_root = try std.fs.path.join(arena, &.{ root, ".metacodes" });

    const previous_cwd = try core.util_fs.getCwd(arena);
    try chdirTo(repo);
    defer chdirTo(previous_cwd) catch {};

    var io_runtime = @import("platform").signal.threadedIo(arena, .{});
    defer io_runtime.deinit();
    const app = try runner.app_module.App.init(arena, io_runtime.io(), config, "test-key");
    defer app.deinit();
    try std.testing.expectEqualStrings(repo, app.cwdAbs());

    const code = try runner.repl_headless.run(app, arena, "work in a worktree", null, false, null);
    try std.testing.expectEqual(@as(u8, 0), code);
    try std.testing.expectEqual(@as(usize, 3), server.requestCount());

    const entered = try toolResultText(arena, server.requestAt(1).?.body(), "tu_enter");
    try expectContains(entered, "\\\"entered\\\":true");
    try expectContains(entered, worktree);
    const listed = try toolResultText(arena, server.requestAt(2).?.body(), "tu_pwd");
    try expectContains(listed, worktree);

    try std.testing.expectEqualStrings(worktree, app.cwdAbs());
    try std.testing.expectEqualStrings(worktree, app.permission_ctx.match_ctx.cwd);
    const worktrees = try runGit(arena, repo, &.{ "worktree", "list", "--porcelain" });
    try expectContains(worktrees, worktree);
    try expectContains(worktrees, "branch refs/heads/wt-named");
}
