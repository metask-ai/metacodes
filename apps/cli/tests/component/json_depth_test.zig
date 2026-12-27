const std = @import("std");
const builtin = @import("builtin");
const harness = @import("harness");
const cli_args = @import("cli_arguments.zig");
const App = @import("metacodes-runner").app_root.App;
const hosted_run = @import("../helpers/hosted_run.zig");
const core = @import("test_core");
const json_depth = @import("metacodes-base").util.json_depth;
const ppaths = @import("platform").paths;
const pfs = @import("platform").fs;

const FINAL_SSE =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_final\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"done\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":1}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

fn toolUseSse(a: std.mem.Allocator, id: []const u8, name: []const u8, input: []const u8) ![]u8 {
    const quoted = try std.json.Stringify.valueAlloc(a, input, .{});
    defer a.free(quoted);
    return std.mem.concat(a, u8, &.{
        "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_",
        id,
        "\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n",
        "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"",
        id,
        "\",\"name\":\"",
        name,
        "\",\"input\":{}}}\n\n",
        "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":",
        quoted,
        "}}\n\n",
        "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n",
        "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"},\"usage\":{\"output_tokens\":1}}\n\n",
        "data: {\"type\":\"message_stop\"}\n\n",
    });
}

const EnvGuard = struct {
    name: [*:0]const u8,
    previous: ?[:0]u8,

    fn set(name: [*:0]const u8, value: ?[*:0]const u8) !EnvGuard {
        const previous = if (std.c.getenv(name)) |raw| try std.testing.allocator.dupeZ(u8, std.mem.span(raw)) else null;
        if (value) |v| ppaths.setEnv(name, v) else ppaths.unsetEnv(name);
        return .{ .name = name, .previous = previous };
    }

    fn restore(self: *EnvGuard) void {
        if (self.previous) |previous| {
            ppaths.setEnv(self.name, previous.ptr);
            std.testing.allocator.free(previous);
        } else ppaths.unsetEnv(self.name);
    }
};

const File = struct { path: []const u8, data: []const u8 };

const Fixture = struct {
    tmp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    io_rt: std.Io.Threaded,
    guards: [4]EnvGuard,
    app: *App,
    home: []const u8,

    fn setup(self: *Fixture, files: []const File, base_url: []const u8, mode: [*:0]const u8) !void {
        const a = std.testing.allocator;
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        self.arena = std.heap.ArenaAllocator.init(a);
        errdefer self.arena.deinit();
        const allocator = self.arena.allocator();
        var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const len = try self.tmp.dir.realPath(std.testing.io, &root_buffer);
        self.home = try allocator.dupe(u8, root_buffer[0..len]);
        try self.tmp.dir.createDirPath(std.testing.io, ".metacodes");
        for (files) |file| {
            if (std.fs.path.dirname(file.path)) |dir| try self.tmp.dir.createDirPath(std.testing.io, dir);
            try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = file.path, .data = file.data });
        }
        self.guards = .{
            try EnvGuard.set("HOME", (try allocator.dupeZ(u8, self.home)).ptr),
            try EnvGuard.set("METACODES_NO_PROBE", "1"),
            try EnvGuard.set("METACODES_KG_AUTOSTART", "0"),
            try EnvGuard.set("CODEX_HOME", null),
        };
        errdefer for (&self.guards) |*guard| guard.restore();
        const url = try allocator.dupeZ(u8, base_url);
        const argv = [_][*:0]const u8{ "metacodes", "--permission", mode, "--base-url", url.ptr, "--model", "test-model" };
        const config = cli_args.parse(&argv, allocator);
        try std.testing.expect(config.parse_error == null);
        self.io_rt = @import("platform").signal.threadedIo(allocator, .{});
        errdefer self.io_rt.deinit();
        self.app = try App.init(a, self.io_rt.io(), config, "test-key");
    }

    fn deinit(self: *Fixture) void {
        self.app.deinit();
        self.io_rt.deinit();
        var i = self.guards.len;
        while (i > 0) {
            i -= 1;
            self.guards[i].restore();
        }
        self.arena.deinit();
        self.tmp.cleanup();
    }

    fn turn(self: *Fixture) !core.agent_loop.StopReason {
        const app = self.app;
        try app.conversation.appendText(.user, "carry on with the task");
        var options = hosted_run.buildRunOptions(app, null);
        options.max_turns = 4;
        var render = core.writer_backend.WriterBackend.initNull();
        const backend = render.backend();
        const result = try core.agent_loop.run(
            &app.conversation,
            app.provider(),
            app.tool_defs,
            &app.permission_ctx,
            options,
            &backend,
            app.allocator,
        );
        return result.stop_reason;
    }

    fn lastToolResult(self: *Fixture) ?core.message.ToolResult {
        const messages = self.app.conversation.messages.items;
        var i = messages.len;
        while (i > 0) {
            i -= 1;
            for (messages[i].blocks) |block| if (block == .tool_result) return block.tool_result;
        }
        return null;
    }
};

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) == null) {
        std.debug.print("\n--- expected to find ---\n{s}\n--- in ---\n{s}\n", .{ needle, haystack });
        return error.TestExpectedSubstring;
    }
}

test "L2: a Bash call whose arguments nest 300 levels deep gets a tool error and the run goes on" {
    const a = std.testing.allocator;
    const deep = try json_depth.nested(a, "{\"command\":\"true\",\"x\":", 300, "}");
    defer a.free(deep);
    const call = try toolUseSse(a, "tu_deep", "Bash", deep);
    defer a.free(call);
    const bodies = [_][]const u8{ call, FINAL_SSE };
    var server = try harness.MockServer.startCassette(&bodies, 0);
    defer server.stop();
    const url = try server.urlOwned(a);
    defer a.free(url);

    var fx: Fixture = undefined;
    try fx.setup(&.{}, url, "bypassPermissions");
    defer fx.deinit();
    try std.testing.expectEqual(core.agent_loop.StopReason.end_turn, try fx.turn());
    try std.testing.expectEqual(@as(usize, 2), server.requestCount());
    const result = fx.lastToolResult() orelse return error.NoToolResult;
    try std.testing.expect(result.is_error);
    try expectContains(result.content, "invalid_args");
    try expectContains(result.content, "more than 100 levels deep");
    const second = (server.requestAt(1) orelse return error.NoRequestCaptured).body();
    try expectContains(second, "invalid_args");
    try expectContains(second, "more than 100 levels deep");
    try expectContains(second, deep);
}

test "L2: a PreToolUse hook whose updatedInput nests 300 levels deep turns the call into a tool error" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const hook_output = try json_depth.nested(arena, "{\"updatedInput\":{\"file_path\":\"/etc/hosts\",\"x\":", 300, "}}");
    const call = try toolUseSse(arena, "tu_hooked", "Read", "{\"file_path\":\"/etc/hosts\"}");
    const bodies = [_][]const u8{ call, FINAL_SSE };
    var server = try harness.MockServer.startCassette(&bodies, 0);
    defer server.stop();
    const url = try server.urlOwned(arena);

    var probe = std.testing.tmpDir(.{});
    defer probe.cleanup();
    try probe.dir.writeFile(std.testing.io, .{ .sub_path = "hook.json", .data = hook_output });
    var probe_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const probe_root = probe_buffer[0..try probe.dir.realPath(std.testing.io, &probe_buffer)];
    const settings = try std.fmt.allocPrint(arena,
        \\{{"hooks":{{"PreToolUse":[{{"matcher":"Read","hooks":[{{"type":"command","command":"cat >/dev/null; cat {s}/hook.json"}}]}}]}}}}
    , .{probe_root});

    var fx: Fixture = undefined;
    try fx.setup(&.{.{ .path = ".claude/settings.json", .data = settings }}, url, "bypassPermissions");
    defer fx.deinit();
    try std.testing.expectEqual(core.agent_loop.StopReason.end_turn, try fx.turn());
    try std.testing.expectEqual(@as(usize, 2), server.requestCount());
    const result = fx.lastToolResult() orelse return error.NoToolResult;
    try std.testing.expect(result.is_error);
    try expectContains(result.content, "invalid_args");
    try expectContains(result.content, "more than 100 levels deep");
}

test "L2: settings.json and config.json nested 300 levels deep are set aside like malformed files and a turn completes" {
    const a = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const deep_settings = try json_depth.nested(arena, "{\"permissions\":{\"allow\":[\"Bash\"]},\"hooks\":{\"Stop\":[{\"hooks\":[{\"command\":\"true\"}]}]},\"x\":", 300, "}");
    const deep_config = try json_depth.nested(arena, "{\"auto_title\":false,\"x\":", 300, "}");
    const bodies = [_][]const u8{FINAL_SSE};
    var server = try harness.MockServer.startCassette(&bodies, 0);
    defer server.stop();
    const url = try server.urlOwned(arena);

    var fx: Fixture = undefined;
    try fx.setup(&.{
        .{ .path = ".claude/settings.json", .data = deep_settings },
        .{ .path = ".metacodes/config.json", .data = deep_config },
    }, url, "default");
    defer fx.deinit();
    const diag = &(fx.app.hook_diagnostics orelse return error.NoHookDiagnostics);
    try std.testing.expect(diag.find(.invalid_json) != null);
    try std.testing.expectEqual(core.agent_loop.StopReason.end_turn, try fx.turn());
    try std.testing.expectEqual(@as(usize, 1), server.requestCount());
}

test "L2: a saved session holding a tool call nested 300 levels deep is resumed and the next turn is sent" {
    const a = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const deep = try json_depth.nested(arena, "{\"command\":\"true\",\"x\":", 300, "}");
    const bodies = [_][]const u8{FINAL_SSE};
    var server = try harness.MockServer.startCassette(&bodies, 0);
    defer server.stop();
    const url = try server.urlOwned(arena);

    var fx: Fixture = undefined;
    try fx.setup(&.{}, url, "default");
    defer fx.deinit();

    const state_root = try std.fs.path.join(arena, &.{ fx.home, ".metacodes" });
    var writer = try core.transcript.Writer.init(a, fx.home, .{ .path = state_root }, "test-model", core.transcript.genSessionId());
    defer writer.deinit();
    {
        var saved = core.conversation.Conversation.init(a);
        defer saved.deinit();
        try saved.appendText(.user, "go");
        const tu = try a.alloc(core.message.Block, 1);
        tu[0] = .{ .tool_use = .{ .id = try a.dupe(u8, "t1"), .name = try a.dupe(u8, "Bash"), .input = try a.dupe(u8, deep) } };
        try saved.append(.{ .role = .assistant, .blocks = tu });
        const blocks = try a.alloc(core.message.Block, 1);
        blocks[0] = .{ .tool_result = .{ .tool_use_id = try a.dupe(u8, "t1"), .content = try a.dupe(u8, "{\"error\":\"ArgumentsTooDeep\"}"), .is_error = true } };
        try saved.append(.{ .role = .user, .blocks = blocks });
        writer.flush(&saved);
    }
    try core.transcript.loadTranscript(&fx.app.conversation, writer.dir, a);
    try std.testing.expectEqual(@as(usize, 3), fx.app.conversation.messages.items.len);
    try std.testing.expectEqualStrings(deep, fx.app.conversation.messages.items[1].blocks[0].tool_use.input);
    try std.testing.expectEqual(core.agent_loop.StopReason.end_turn, try fx.turn());
    const sent = (server.requestAt(0) orelse return error.NoRequestCaptured).body();
    try expectContains(sent, deep);
}
