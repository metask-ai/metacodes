const std = @import("std");
const builtin = @import("builtin");
const harness = @import("harness");
const abi = @import("agentcore-abi");
const sdk = @import("agentcore-sdk");
const cc = @import("cc");
const state_root = @import("metacodes-base").util.state_root;
const model_switch = cc.repl_loop.model_switch;
const event_stream = @import("test_core").api_aws_event_stream;
const wire = sdk.types;
const a = std.testing.allocator;

fn reply(comptime text: []const u8) []const u8 {
    return "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_1\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":7,\"output_tokens\":1}}}\n\n" ++
        "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"" ++ text ++ "\"}}\n\n" ++
        "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
        "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":3}}\n\n" ++
        "data: {\"type\":\"message_stop\"}\n\n";
}

fn toolSse(id: []const u8, name: []const u8, args: anytype) ![]u8 {
    const encoded = try std.json.Stringify.valueAlloc(a, args, .{});
    defer a.free(encoded);
    const quoted = try std.json.Stringify.valueAlloc(a, encoded, .{});
    defer a.free(quoted);
    return std.fmt.allocPrint(a, "data: {{\"type\":\"message_start\",\"message\":{{\"id\":\"tool\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{{\"input_tokens\":1,\"output_tokens\":1}}}}}}\n\n" ++
        "data: {{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{{\"type\":\"tool_use\",\"id\":\"{s}\",\"name\":\"{s}\",\"input\":{{}}}}}}\n\n" ++
        "data: {{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{{\"type\":\"input_json_delta\",\"partial_json\":{s}}}}}\n\n" ++
        "data: {{\"type\":\"content_block_stop\",\"index\":0}}\n\n" ++
        "data: {{\"type\":\"message_delta\",\"delta\":{{\"stop_reason\":\"tool_use\"}},\"usage\":{{\"output_tokens\":1}}}}\n\n" ++
        "data: {{\"type\":\"message_stop\"}}\n\n", .{ id, name, quoted });
}

const Fixture = struct {
    tmp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    root: []const u8,
    api: sdk.Api,
    runtime: *wire.RuntimeHandle,

    fn init(self: *Fixture) !void {
        state_root.resetForTest();
        abi.runtime_settings.resetForTest();
        self.* = .{
            .tmp = std.testing.tmpDir(.{}),
            .arena = std.heap.ArenaAllocator.init(a),
            .root = undefined,
            .api = undefined,
            .runtime = undefined,
        };
        errdefer self.tmp.cleanup();
        errdefer self.arena.deinit();
        const scratch = self.arena.allocator();
        var path: [std.fs.max_path_bytes]u8 = undefined;
        self.root = try scratch.dupe(u8, path[0..try self.tmp.dir.realPath(std.testing.io, &path)]);
        self.api = try sdk.Api.discover();
        var settings = std.mem.zeroes(wire.RuntimeSettingsV1);
        settings.struct_size = @sizeOf(wire.RuntimeSettingsV1);
        settings.state_dir = sdk.bytesView(try std.fs.path.join(scratch, &.{ self.root, "state" }));
        var runtime_config = std.mem.zeroes(wire.RuntimeConfigV1);
        runtime_config.struct_size = @sizeOf(wire.RuntimeConfigV1);
        runtime_config.settings = &settings;
        const tools = [_]wire.BytesViewV1{sdk.bytesView("TaskCreate")};
        runtime_config.builtin_tools = &tools;
        runtime_config.builtin_tool_count = tools.len;
        var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
        defer self.api.bufferRelease()(&diagnostic);
        var runtime: ?*wire.RuntimeHandle = null;
        try std.testing.expectEqual(wire.STATUS_OK, self.api.runtime().create()(&runtime_config, null, &runtime, &diagnostic));
        self.runtime = runtime.?;
    }

    fn deinit(self: *Fixture) void {
        std.debug.assert(cc.abi_session.retryDeferredCloses());
        var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
        std.debug.assert(self.api.runtime().destroy()(self.runtime, &diagnostic) == wire.STATUS_OK);
        self.api.bufferRelease()(&diagnostic);
        self.arena.deinit();
        self.tmp.cleanup();
        abi.runtime_settings.resetForTest();
        state_root.resetForTest();
    }

    fn open(self: *Fixture, server: *harness.MockServer, model: []const u8) !cc.repl_foreground.Frontend {
        return cc.repl_foreground.Frontend.open(a, self.api, self.runtime, .{
            .provider_kind_code = wire.PROVIDER_ANTHROPIC,
            .permission_mode_code = wire.PERMISSION_FULL_ACCESS,
            .api_key = "key-first",
            .base_url = try server.urlOwned(self.arena.allocator()),
            .workspace_root = self.root,
            .workspace_home = self.root,
            .model = model,
            .allowed_tools = &.{"TaskCreate"},
            .new_session_id = "00112233445566778899aabb",
            .reload_hooks = false,
        }, .{ .ctx = self, .send = ignoreNotice });
    }

    fn ignoreNotice(_: *anyopaque, _: []const u8) void {}
};

const abi_session_route = cc.abi_session.Route;

const chat_reply =
    "data: {\"id\":\"chatcmpl-1\",\"object\":\"chat.completion.chunk\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"chat answer\"},\"finish_reason\":null}]}\n\n" ++
    "data: {\"id\":\"chatcmpl-1\",\"object\":\"chat.completion.chunk\",\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":1,\"completion_tokens\":1}}\n\n" ++
    "data: [DONE]\n\n";

fn options() wire.RunOptionsV1 {
    var value = std.mem.zeroes(wire.RunOptionsV1);
    value.struct_size = @sizeOf(wire.RunOptionsV1);
    value.max_turns = 2;
    return value;
}

fn runText(frontend: *cc.repl_foreground.Frontend, text: []const u8) !wire.RunResultV1 {
    var queue = cc.repl_msg_queue.MsgQueue.init(a);
    defer queue.deinit();
    var region = cc.tui_render_region.RenderRegion.init(a, -1, cc.tui_theme.monochrome, .none);
    defer region.deinit();
    var output: std.Io.Writer.Allocating = .init(a);
    defer output.deinit();
    region.sink = &output.writer;
    region.cols = 80;
    var backend = cc.tui_backend.TuiBackend.init(&region);
    defer backend.deinit();
    return frontend.run(.{ .text = &.{text} }, options(), &queue, .{ .backend = &backend });
}

test "L2 REPL /model across providers moves the same Session to the new route: same id, history and task ledger, new endpoint, key and model, old key gone" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const create_task = try toolSse("c1", "TaskCreate", .{ .subject = "kept across the switch", .description = "ledger entry" });
    defer a.free(create_task);
    var first = try harness.MockServer.startCassette(&.{ create_task, reply("first answer") }, 0);
    defer first.stop();
    var second = try harness.MockServer.startCassette(&.{reply("second answer")}, 0);
    defer second.stop();
    var frontend = try fixture.open(first, "model-first");
    defer frontend.close() catch unreachable;
    try std.testing.expectEqual(wire.STOP_END_TURN, (try runText(&frontend, "before the switch")).stop_reason_code);

    try model_switch.apply(frontend.session(), .{ .route = .{
        .provider_kind_code = wire.PROVIDER_ANTHROPIC,
        .base_url = try second.urlOwned(fixture.arena.allocator()),
        .api_key = "key-second",
        .model = "model-second",
    }, .effort = null });
    try std.testing.expectEqualStrings("model-second", frontend.session().model);
    try std.testing.expectEqualStrings("00112233445566778899aabb", frontend.session().session_id);

    try std.testing.expectEqual(wire.STOP_END_TURN, (try runText(&frontend, "after the switch")).stop_reason_code);
    try std.testing.expectEqual(@as(usize, 2), first.requestCount());
    try std.testing.expectEqual(@as(usize, 1), second.requestCount());
    const tasks = try frontend.session().readTasks(a);
    defer a.free(tasks);
    try std.testing.expect(std.mem.indexOf(u8, tasks, "kept across the switch") != null);
    const moved = second.requestAt(0) orelse return error.MissingRequest;
    try std.testing.expectEqualStrings("\"model-second\"", moved.jsonField("model") orelse return error.MissingModel);
    try std.testing.expect(std.mem.indexOf(u8, moved.raw, "key-second") != null);
    try std.testing.expect(std.mem.indexOf(u8, moved.raw, "key-first") == null);
    try std.testing.expect(std.mem.indexOf(u8, moved.body(), "before the switch") != null);
    try std.testing.expect(std.mem.indexOf(u8, moved.body(), "first answer") != null);
}

test "L2 REPL a route with its own auth header carries the key in that header and no bearer, and its record matches only that shape" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var first = try harness.MockServer.startCassette(&.{reply("first answer")}, 0);
    defer first.stop();
    var second = try harness.MockServer.startCassette(&.{reply("header answer")}, 0);
    defer second.stop();
    var frontend = try fixture.open(first, "model-first");
    defer frontend.close() catch unreachable;
    const target: model_switch.Target = .{ .route = .{
        .provider_kind_code = wire.PROVIDER_ANTHROPIC,
        .base_url = try second.urlOwned(fixture.arena.allocator()),
        .api_key = "key-header",
        .model = "model-header",
        .auth_scheme = try cc.abi_session.AuthScheme.of("header:x-relay-key"),
        .dialect = .{ .route = "claude" },
    }, .effort = null };
    try model_switch.apply(frontend.session(), target);
    try std.testing.expectEqual(wire.STOP_END_TURN, (try runText(&frontend, "through the relay")).stop_reason_code);
    const sent = second.requestAt(0) orelse return error.MissingRequest;
    try std.testing.expect(std.mem.indexOf(u8, sent.raw, "x-relay-key: key-header") != null);
    try std.testing.expect(std.mem.indexOf(u8, sent.raw, "Bearer key-header") == null);

    var record: model_switch.Synced = .{ .gpa = a };
    defer record.deinit();
    try record.store(target);
    try std.testing.expect(record.matches(target));
    var bearer = target;
    bearer.route.auth_scheme = .{};
    try std.testing.expect(!record.matches(bearer));
    var other_dialect = target;
    other_dialect.route.dialect = null;
    try std.testing.expect(!record.matches(other_dialect));
}

test "L2 REPL a Session opened on a route with its own auth header gets it before the first request" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var server = try harness.MockServer.startCassette(&.{reply("header answer")}, 0);
    defer server.stop();
    var frontend = try fixture.open(server, "model-first");
    defer frontend.close() catch unreachable;
    try frontend.syncForeground(.{ .route = .{
        .provider_kind_code = wire.PROVIDER_ANTHROPIC,
        .base_url = try server.urlOwned(fixture.arena.allocator()),
        .api_key = "key-first",
        .model = "model-first",
        .auth_scheme = try cc.abi_session.AuthScheme.of("header:x-relay-key"),
    }, .effort = null });
    try std.testing.expectEqual(wire.STOP_END_TURN, (try runText(&frontend, "first request")).stop_reason_code);
    const sent = server.requestAt(0) orelse return error.MissingRequest;
    try std.testing.expect(std.mem.indexOf(u8, sent.raw, "x-relay-key: key-first") != null);
    try std.testing.expect(std.mem.indexOf(u8, sent.raw, "Bearer key-first") == null);
}

test "L2 REPL /model onto Bedrock moves the Session to the Converse stream with the key as a bearer" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var converse: std.ArrayList(u8) = .empty;
    defer converse.deinit(a);
    for ([_][2][]const u8{
        .{ "messageStart", "{\"role\":\"assistant\"}" },
        .{ "contentBlockDelta", "{\"contentBlockIndex\":0,\"delta\":{\"text\":\"bedrock answer\"}}" },
        .{ "contentBlockStop", "{\"contentBlockIndex\":0}" },
        .{ "messageStop", "{\"stopReason\":\"end_turn\"}" },
        .{ "metadata", "{\"usage\":{\"inputTokens\":3,\"outputTokens\":1}}" },
    }) |event| {
        const frame = try event_stream.encodeEvent(a, event[0], event[1]);
        defer a.free(frame);
        try converse.appendSlice(a, frame);
    }
    var first = try harness.MockServer.startCassette(&.{reply("first answer")}, 0);
    defer first.stop();
    var bedrock = try harness.MockServer.startCassette(&.{converse.items}, 0);
    defer bedrock.stop();
    var frontend = try fixture.open(first, "model-first");
    defer frontend.close() catch unreachable;
    const url = try bedrock.urlOwned(fixture.arena.allocator());
    try model_switch.apply(frontend.session(), .{ .route = .{
        .provider_kind_code = wire.PROVIDER_BEDROCK,
        .base_url = url[0 .. url.len - "/v1/messages".len],
        .api_key = "key-bedrock",
        .model = "us.anthropic.claude-sonnet-4-6",
    }, .effort = null });
    try std.testing.expectEqual(wire.STOP_END_TURN, (try runText(&frontend, "to bedrock")).stop_reason_code);
    const sent = bedrock.requestAt(0) orelse return error.MissingRequest;
    try std.testing.expect(std.mem.startsWith(u8, sent.raw, "POST /model/us.anthropic.claude-sonnet-4-6/converse-stream "));
    try std.testing.expect(std.mem.indexOf(u8, sent.raw, "Bearer key-bedrock") != null);
}

test "L2 REPL /model onto an offer with another protocol moves the route: the next request goes to the Chat endpoint in Chat format" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var messages = try harness.MockServer.startCassette(&.{reply("messages answer")}, 0);
    defer messages.stop();
    var chat = try harness.MockServer.startCassette(&.{chat_reply}, 0);
    defer chat.stop();
    var frontend = try fixture.open(messages, "model-messages");
    defer frontend.close() catch unreachable;
    _ = try runText(&frontend, "on messages");
    try model_switch.apply(frontend.session(), .{ .route = .{
        .provider_kind_code = wire.PROVIDER_OPENAI,
        .protocol_kind_code = wire.PROTOCOL_DEFAULT,
        .base_url = try std.fmt.allocPrint(fixture.arena.allocator(), "http://127.0.0.1:{d}/v1/chat/completions", .{chat.port}),
        .api_key = "key-first",
        .model = "model-chat",
    }, .effort = null });
    try std.testing.expectEqual(wire.STOP_END_TURN, (try runText(&frontend, "on chat")).stop_reason_code);
    try std.testing.expectEqual(@as(usize, 1), messages.requestCount());
    const sent = chat.requestAt(0) orelse return error.MissingRequest;
    try std.testing.expect(std.mem.indexOf(u8, sent.body(), "\"stream_options\":{\"include_usage\":true}") != null);
    try std.testing.expectEqualStrings("\"model-chat\"", sent.jsonField("model") orelse return error.MissingModel);
    try std.testing.expect(std.mem.indexOf(u8, sent.body(), "on messages") != null);
}

test "L2 REPL /effort reaches the next request, and a refused change leaves the Session where it was" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var server = try harness.MockServer.startCassette(&.{ reply("plain"), reply("thought") }, 0);
    defer server.stop();
    var frontend = try fixture.open(server, "claude-opus-4-6");
    defer frontend.close() catch unreachable;
    const url = try server.urlOwned(fixture.arena.allocator());
    const same: abi_session_route = .{ .provider_kind_code = wire.PROVIDER_ANTHROPIC, .base_url = url, .api_key = "key-first", .model = "claude-opus-4-6" };
    _ = try runText(&frontend, "first");
    try std.testing.expectError(error.Refused, model_switch.apply(frontend.session(), .{ .route = same, .effort = "loudest" }));
    try model_switch.apply(frontend.session(), .{ .route = same, .effort = "high" });
    _ = try runText(&frontend, "second");
    const plain = server.requestAt(0) orelse return error.MissingRequest;
    const thought = server.requestAt(1) orelse return error.MissingRequest;
    try std.testing.expect(std.mem.indexOf(u8, plain.body(), "\"output_config\":{\"effort\":") == null);
    try std.testing.expect(std.mem.indexOf(u8, thought.body(), "\"output_config\":{\"effort\":\"high\"}") != null);
}

test "REPL route sync: a stored route matches only the same route, effort and credential" {
    var synced: model_switch.Synced = .{ .gpa = a };
    defer synced.deinit();
    const route: abi_session_route = .{ .provider_kind_code = wire.PROVIDER_ANTHROPIC, .base_url = "https://one", .api_key = "k1", .model = "m1" };
    try std.testing.expect(!synced.matches(.{ .route = route, .effort = null }));
    try synced.store(.{ .route = route, .effort = "high" });
    try std.testing.expect(synced.matches(.{ .route = route, .effort = "high" }));
    try std.testing.expect(!synced.matches(.{ .route = route, .effort = null }));
    var other = route;
    other.model = "m2";
    try std.testing.expect(!synced.matches(.{ .route = other, .effort = "high" }));
    other = route;
    other.api_key = "k2";
    try std.testing.expect(!synced.matches(.{ .route = other, .effort = "high" }));
    try synced.storeCredential("k2");
    try std.testing.expect(synced.matches(.{ .route = other, .effort = "high" }));

    synced.forget();
    for ([_]u32{ wire.PROVIDER_ANTHROPIC, wire.PROVIDER_OPENAI, wire.PROVIDER_GEMINI }) |kind| {
        const empty: abi_session_route = .{ .provider_kind_code = kind, .base_url = "", .api_key = "", .model = "" };
        try std.testing.expect(!synced.sameEndpoint(empty));
        try std.testing.expect(!synced.matches(.{ .route = empty, .effort = null }));
    }
}
