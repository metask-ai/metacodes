const std = @import("std");
const builtin = @import("builtin");
const harness = @import("harness");
const abi = @import("agentcore-abi");
const sdk = @import("agentcore-sdk");
const cc = @import("cc");
const state_root = @import("metacodes-base").util.state_root;
const model_switch = cc.repl_loop.model_switch;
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

const Routes = struct {
    route: ?cc.abi_session.Route,
    asked: usize = 0,
    asked_provider: [64]u8 = undefined,
    asked_len: usize = 0,

    fn source(self: *Routes) model_switch.RouteSource {
        return .{ .ctx = self, .route = resolve };
    }

    fn resolve(ctx: *anyopaque, offer: model_switch.Offer) ?cc.abi_session.Route {
        const self: *Routes = @ptrCast(@alignCast(ctx));
        self.asked += 1;
        self.asked_len = @min(offer.provider.len, self.asked_provider.len);
        @memcpy(self.asked_provider[0..self.asked_len], offer.provider[0..self.asked_len]);
        return self.route;
    }
};

const first_route: model_switch.Route = .{ .provider = "first-provider", .protocol = "anthropic_messages", .endpoint = "first-endpoint" };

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

    var client = try model_switch.Client.init(a, frontend.session(), first_route);
    defer client.deinit();
    var routes: Routes = .{ .route = null };
    const offer: model_switch.Offer = .{ .provider = "second-provider", .model = "model-second", .protocol = "", .endpoint = "" };
    try std.testing.expectError(error.NoRoute, client.commit(.{ .offer = offer }, routes.source()));
    try std.testing.expectEqualStrings("model-first", frontend.session().model);
    try std.testing.expectEqualStrings("first-provider", client.route().provider);

    routes.route = .{
        .provider_kind_code = wire.PROVIDER_ANTHROPIC,
        .base_url = try second.urlOwned(fixture.arena.allocator()),
        .api_key = "key-second",
        .model = "model-second",
    };
    try client.commit(.{ .offer = offer }, routes.source());
    try std.testing.expectEqual(@as(usize, 2), routes.asked);
    try std.testing.expectEqualStrings("second-provider", routes.asked_provider[0..routes.asked_len]);
    try std.testing.expectEqualStrings("second-provider", client.route().provider);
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
    try std.testing.expect(std.mem.indexOf(u8, moved.body(), "after the switch") != null);
}

test "L2 REPL /model within the current provider changes only the model and never asks for a route" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var server = try harness.MockServer.startCassette(&.{reply("answer")}, 0);
    defer server.stop();
    var frontend = try fixture.open(server, "model-first");
    defer frontend.close() catch unreachable;
    var client = try model_switch.Client.init(a, frontend.session(), first_route);
    defer client.deinit();
    var routes: Routes = .{ .route = null };
    try client.commit(.{ .offer = .{ .provider = first_route.provider, .model = "model-other", .protocol = first_route.protocol, .endpoint = first_route.endpoint } }, routes.source());
    try std.testing.expectEqual(@as(usize, 0), routes.asked);
    try std.testing.expectEqualStrings("model-other", frontend.session().model);
    _ = try runText(&frontend, "hello");
    const sent = server.requestAt(0) orelse return error.MissingRequest;
    try std.testing.expectEqualStrings("\"model-other\"", sent.jsonField("model") orelse return error.MissingModel);
    try std.testing.expect(std.mem.indexOf(u8, sent.raw, "key-first") != null);
}

test "L2 REPL /effort sets the effort later requests carry and refuses an unknown level without changing it" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var server = try harness.MockServer.startCassette(&.{ reply("plain"), reply("thought") }, 0);
    defer server.stop();
    var frontend = try fixture.open(server, "claude-opus-4-6");
    defer frontend.close() catch unreachable;
    var client = try model_switch.Client.init(a, frontend.session(), first_route);
    defer client.deinit();
    _ = try runText(&frontend, "first");
    try std.testing.expectError(error.Refused, client.setEffort("loudest"));
    try std.testing.expect(client.lastRefusal().len > 0);
    try client.setEffort("high");
    _ = try runText(&frontend, "second");
    const plain = server.requestAt(0) orelse return error.MissingRequest;
    const thought = server.requestAt(1) orelse return error.MissingRequest;
    try std.testing.expect(std.mem.indexOf(u8, plain.body(), "\"output_config\":{\"effort\":") == null);
    try std.testing.expect(std.mem.indexOf(u8, thought.body(), "\"output_config\":{\"effort\":\"high\"}") != null);
}

test "L2 REPL /model resolves what the user typed through the offer catalog and validates the effort before committing" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var server = try harness.MockServer.startCassette(&.{reply("unused")}, 0);
    defer server.stop();
    var frontend = try fixture.open(server, "claude-opus-4-6");
    defer frontend.close() catch unreachable;
    var client = try model_switch.Client.init(a, frontend.session(), first_route);
    defer client.deinit();

    var found = try client.resolve(a, "claude-opus-4-6", null);
    defer found.deinit();
    const selection = found.resolved orelse return error.NotResolved;
    try std.testing.expect(selection.offer.provider.len > 0);
    try std.testing.expectEqualStrings("claude-opus-4-6", selection.offer.model);
    try std.testing.expectEqualStrings("anthropic_messages", selection.offer.protocol);
    try std.testing.expect(found.match_count >= 1);

    var nothing = try client.resolve(a, "no-such-model", null);
    defer nothing.deinit();
    try std.testing.expect(nothing.resolved == null);
    try std.testing.expectEqual(@as(usize, 0), nothing.match_count);

    var accepted = try client.validate(a, .{ .offer = selection.offer });
    defer accepted.deinit();
    try std.testing.expect(accepted.valid);
    try std.testing.expect(accepted.reason == null);
    var refused = try client.validate(a, .{ .offer = selection.offer, .effort = "high" });
    defer refused.deinit();
    try std.testing.expect(!refused.valid);
    const reason = refused.reason orelse return error.MissingReason;
    try std.testing.expect(std.mem.eql(u8, reason, "unsupported_by_offer") or std.mem.eql(u8, reason, "invalid_value"));
    try std.testing.expectEqual(@as(usize, 0), server.requestCount());
}

test "L2 REPL /model within one provider onto an offer with another protocol moves the route: the next request goes to the Chat endpoint in Chat format" {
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

    var client = try model_switch.Client.init(a, frontend.session(), first_route);
    defer client.deinit();
    var routes: Routes = .{ .route = .{
        .provider_kind_code = wire.PROVIDER_OPENAI,
        .protocol_kind_code = wire.PROTOCOL_DEFAULT,
        .base_url = try chat.urlOwned(fixture.arena.allocator()),
        .api_key = "key-first",
        .model = "model-chat",
    } };
    const chat_offer: model_switch.Offer = .{ .provider = first_route.provider, .model = "model-chat", .protocol = "openai_chat", .endpoint = "chat-endpoint" };
    try client.commit(.{ .offer = chat_offer }, routes.source());
    try std.testing.expectEqual(@as(usize, 1), routes.asked);
    try std.testing.expectEqualStrings("openai_chat", client.route().protocol);
    try std.testing.expectEqualStrings("chat-endpoint", client.route().endpoint);

    try std.testing.expectEqual(wire.STOP_END_TURN, (try runText(&frontend, "on chat")).stop_reason_code);
    try std.testing.expectEqual(@as(usize, 1), messages.requestCount());
    try std.testing.expectEqual(@as(usize, 1), chat.requestCount());
    const sent = chat.requestAt(0) orelse return error.MissingRequest;
    try std.testing.expect(std.mem.indexOf(u8, sent.body(), "\"stream_options\":{\"include_usage\":true}") != null);
    try std.testing.expect(std.mem.indexOf(u8, sent.body(), "\"messages\":[{\"role\":\"system\"") != null);
    try std.testing.expectEqualStrings("\"model-chat\"", sent.jsonField("model") orelse return error.MissingModel);
    try std.testing.expect(std.mem.indexOf(u8, sent.body(), "on messages") != null);
}

test "L2 REPL /model global scope stores the default the provider table then reports, and a stale revision is refused" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var server = try harness.MockServer.startCassette(&.{reply("unused")}, 0);
    defer server.stop();
    var frontend = try fixture.open(server, "claude-opus-4-6");
    defer frontend.close() catch unreachable;
    var client = try model_switch.Client.init(a, frontend.session(), first_route);
    defer client.deinit();
    var found = try client.resolve(a, "claude-opus-4-6", null);
    defer found.deinit();
    const selection = found.resolved orelse return error.NotResolved;

    const stored = try client.setDefault(a, selection, null);
    try std.testing.expect(stored.resolved);
    try std.testing.expectError(error.Refused, client.setDefault(a, selection, stored.config_revision -| 1));

    var listed = std.mem.zeroes(wire.OwnedBytesV1);
    defer fixture.api.bufferRelease()(&listed);
    var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
    defer fixture.api.bufferRelease()(&diagnostic);
    try std.testing.expectEqual(wire.STATUS_OK, fixture.api.provider().list()(fixture.runtime, &listed, &diagnostic));
    const parsed = try std.json.parseFromSlice(std.json.Value, a, listed.ptr.?[0..@intCast(listed.len)], .{});
    defer parsed.deinit();
    const default = parsed.value.object.get("default") orelse return error.MissingDefault;
    try std.testing.expectEqualStrings(selection.offer.provider, default.object.get("provider").?.string);
    try std.testing.expectEqualStrings("claude-opus-4-6", default.object.get("model").?.string);
    try std.testing.expectEqual(@as(usize, 0), server.requestCount());
}
