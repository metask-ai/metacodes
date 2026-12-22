//! L2 evidence: a route's declared vendor dialect (`ProtocolRoute.dialect`,
//! `ModelEntry.dialect`, `custom_providers.*.dialect`) — not the model name —
//! decides what the request body says, on every path a route reaches a
//! transport: the startup route through the client factory, a `/model` switch
//! inside a running App, and the child-agent and teammate registries. A model
//! entry's declaration covers that model only: a child or teammate on another
//! model of the same route is written in that model's own dialect.
//!
//! Also: the DeepSeek dialect's reasoning passback reaches the wire as
//! `reasoning_content` on assistant history, and a dialect that does not
//! declare passback keeps the request bytes free of thinking.
//!
//! Mock transport only: no provider-backed calls.

const std = @import("std");
const harness = @import("harness");
const model_select = @import("../helpers/model_select.zig");
const cli_args = @import("cli_arguments.zig");
const core = @import("test_core");
const ppaths = @import("platform").paths;

const App = @import("metacodes-runner").app_root.App;
const Vendor = core.api_dialect.Vendor;

const OPENAI_END_TURN_SSE =
    "data: {\"id\":\"c1\",\"object\":\"chat.completion.chunk\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"ok\"},\"finish_reason\":null}]}\n\n" ++
    "data: {\"id\":\"c1\",\"object\":\"chat.completion.chunk\",\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":1,\"completion_tokens\":1}}\n\n" ++
    "data: [DONE]\n\n";
const ANTHROPIC_END_TURN_SSE =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"m\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"ok\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":1}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

const RELAY_ENV = "VENDOR_DIALECT_RELAY_KEY";
const RELAY_KEY = "relay-secret";

/// `http://127.0.0.1:<port>`, the origin `urlOwned` puts `/v1/messages` behind.
fn originOf(allocator: std.mem.Allocator, server: *harness.MockServer) ![]u8 {
    const url = try server.urlOwned(allocator);
    return url[0 .. url.len - "/v1/messages".len];
}

fn drain(allocator: std.mem.Allocator, provider: core.api_provider.Provider, messages: []const core.types_mod.ApiMessage) !void {
    return drainAs(allocator, provider, messages, null, null);
}

/// One request with a system prompt and a per-call model, the way a child
/// agent whose definition names another model sends it. `allocator` is the
/// provider's own: registry-built providers allocate events with
/// `std.heap.c_allocator`.
fn drainAs(allocator: std.mem.Allocator, provider: core.api_provider.Provider, messages: []const core.types_mod.ApiMessage, system: ?[]const u8, model_override: ?[]const u8) !void {
    var handle = try provider.sendStream(messages, system, null, null, model_override, null, "");
    defer handle.deinit();
    while (try handle.next()) |event| switch (event) {
        .text, .thinking => |bytes| allocator.free(bytes),
        else => {},
    };
}

const HI = [_]core.types_mod.ApiMessage{
    .{ .role = .user, .content = &[_]core.types_mod.ApiContent{.{ .text = "hi" }} },
};

const EnvGuard = struct {
    allocator: std.mem.Allocator,
    name: [*:0]const u8,
    previous: ?[:0]u8,

    fn set(allocator: std.mem.Allocator, name: [*:0]const u8, value: ?[*:0]const u8) !EnvGuard {
        const previous = if (std.c.getenv(name)) |raw| try allocator.dupeZ(u8, std.mem.span(raw)) else null;
        if (value) |v| ppaths.setEnv(name, v) else ppaths.unsetEnv(name);
        return .{ .allocator = allocator, .name = name, .previous = previous };
    }

    fn restore(self: *EnvGuard) void {
        if (self.previous) |previous| {
            ppaths.setEnv(self.name, previous.ptr);
            self.allocator.free(previous);
        } else ppaths.unsetEnv(self.name);
        self.* = undefined;
    }
};

const cleared_variables = [_][*:0]const u8{
    "METASK_API_KEY",
    "METASK_GATEWAY_URL",
    "METACODES_PROVIDER",
    "METACODES_CONFIG_FILE",
    "DEEPSEEK_API_KEY",
};

/// A scratch HOME holding a `config.json` with three relays on the same mock
/// server: `declared` says its route speaks DeepSeek, `plain` says nothing,
/// and `gateway` declares Kimi on one of its two models only. Their model ids
/// carry no vendor name, so only the declarations can matter.
const Case = struct {
    arena: std.heap.ArenaAllocator,
    tmp: std.testing.TmpDir,
    root_buf: [std.fs.max_path_bytes]u8,
    root: []const u8,
    guards: [cleared_variables.len + 4]EnvGuard,
    guard_count: usize,

    fn init(self: *Case, origin: []const u8) !void {
        self.arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        self.tmp = std.testing.tmpDir(.{});
        self.guard_count = 0;
        self.root = self.root_buf[0..try self.tmp.dir.realPath(std.testing.io, &self.root_buf)];
        const allocator = self.arena.allocator();
        for (cleared_variables) |name| try self.guard(name, null);
        try self.guard("HOME", (try allocator.dupeZ(u8, self.root)).ptr);
        try self.guard("METACODES_NO_PROBE", "1");
        try self.guard("METACODES_KG_AUTOSTART", "0");
        try self.guard(RELAY_ENV, RELAY_KEY);
        const definition = try std.fmt.allocPrint(allocator,
            \\{{"custom_providers": {{
            \\  "declared": {{
            \\    "env_aliases": [{{"name": "{s}", "kind": "api_key", "canonical": true}}],
            \\    "channels": [{{"id": "c", "base_url": "{s}/declared/v1", "protocol": "openai_chat", "dialect": "deepseek"}}],
            \\    "models": [{{"request_model_id": "house-model-a"}}]}},
            \\  "plain": {{
            \\    "env_aliases": [{{"name": "{s}", "kind": "api_key", "canonical": true}}],
            \\    "channels": [{{"id": "c", "base_url": "{s}/plain/v1", "protocol": "openai_chat"}}],
            \\    "models": [{{"request_model_id": "house-model-b"}}]}},
            \\  "gateway": {{
            \\    "env_aliases": [{{"name": "{s}", "kind": "api_key", "canonical": true}}],
            \\    "channels": [{{"id": "c", "base_url": "{s}/gateway/v1", "protocol": "openai_chat"}}],
            \\    "models": [{{"request_model_id": "house-model-c", "dialect": "kimi"}}, {{"request_model_id": "house-model-d"}}]}}}}}}
        , .{ RELAY_ENV, origin, RELAY_ENV, origin, RELAY_ENV, origin });
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "config.json", .data = definition });
    }

    fn guard(self: *Case, name: [*:0]const u8, value: ?[*:0]const u8) !void {
        self.guards[self.guard_count] = try EnvGuard.set(self.arena.allocator(), name, value);
        self.guard_count += 1;
    }

    fn deinit(self: *Case) void {
        var index = self.guard_count;
        while (index > 0) {
            index -= 1;
            self.guards[index].restore();
        }
        self.tmp.cleanup();
        self.arena.deinit();
    }

    fn config(self: *Case, argv: []const [*:0]const u8) !core.types_mod.Config {
        var parsed = cli_args.parse(argv, self.arena.allocator());
        try std.testing.expect(parsed.parse_error == null);
        parsed.state_root = self.root;
        return parsed;
    }
};

test "L2 dialect: a /model switch writes the request in the route's declared dialect, not the model name's" {
    var anthropic = try harness.MockServer.startCassette(&.{ANTHROPIC_END_TURN_SSE}, 0);
    defer anthropic.stop();
    var relay = try harness.MockServer.startCassette(&.{ OPENAI_END_TURN_SSE, OPENAI_END_TURN_SSE, OPENAI_END_TURN_SSE, OPENAI_END_TURN_SSE }, 0);
    defer relay.stop();

    var case: Case = undefined;
    var setup = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer setup.deinit();
    try case.init(try originOf(setup.allocator(), relay));
    defer case.deinit();
    const allocator = case.arena.allocator();
    const start_url = try allocator.dupeZ(u8, try anthropic.urlOwned(allocator));

    const argv = [_][*:0]const u8{ "metacodes", "--api-key", "metask-key", "--base-url", start_url.ptr, "--model", "claude-sonnet-4-6" };
    const config = try case.config(&argv);
    var io_runtime = @import("platform").signal.threadedIo(allocator, .{});
    defer io_runtime.deinit();
    const app = try App.init(std.testing.allocator, io_runtime.io(), config, "metask-key");
    defer app.deinit();

    // The declared relay: DeepSeek's thinking switch and effort words.
    try std.testing.expect(model_select.select(app.modelRoutes(), "house-model-a") == .switched);
    try app.provider().setReasoningEffort(.high);
    try drain(app.allocator, app.provider(), &HI);
    const declared = relay.lastRequest() orelse return error.NoRequestCaptured;
    try std.testing.expect(std.mem.indexOf(u8, declared.raw, "POST /declared/v1/chat/completions ") != null);
    try std.testing.expect(std.mem.indexOf(u8, declared.body(), "\"thinking\":{\"type\":\"enabled\"},\"reasoning_effort\":\"high\"") != null);
    // A child agent spawned now inherits the declaration with the route, and
    // the route's covers every model, including a child's own.
    try std.testing.expectEqual(Vendor.deepseek, app.agent_jobs.?.dialect.route.?);
    try std.testing.expectEqual(Vendor.deepseek, app.swarm.dialect.route.?);
    {
        var child = try app.agent_jobs.?.makeProvider();
        defer child.deinit();
        try drainAs(std.heap.c_allocator, child.provider(), &HI, null, "house-model-z");
        const sent = relay.lastRequest() orelse return error.NoRequestCaptured;
        try std.testing.expect(std.mem.indexOf(u8, sent.raw, "POST /declared/v1/chat/completions ") != null);
        try std.testing.expect(std.mem.indexOf(u8, sent.body(), "\"model\":\"house-model-z\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, sent.body(), "\"thinking\":{\"type\":\"enabled\"}") != null);
    }

    // The plain relay: no declaration, an unrecognisable name — OpenAI native.
    try std.testing.expect(model_select.select(app.modelRoutes(), "house-model-b") == .switched);
    try app.provider().setReasoningEffort(.high);
    try drain(app.allocator, app.provider(), &HI);
    const plain = relay.lastRequest() orelse return error.NoRequestCaptured;
    try std.testing.expect(std.mem.indexOf(u8, plain.raw, "POST /plain/v1/chat/completions ") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain.body(), "\"reasoning_effort\":\"high\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain.body(), "\"thinking\"") == null);
    try std.testing.expect(app.agent_jobs.?.dialect.bound() == null);
    {
        var child = try app.agent_jobs.?.makeProvider();
        defer child.deinit();
        try drainAs(std.heap.c_allocator, child.provider(), &HI, null, null);
        const sent = relay.lastRequest() orelse return error.NoRequestCaptured;
        try std.testing.expect(std.mem.indexOf(u8, sent.raw, "POST /plain/v1/chat/completions ") != null);
        try std.testing.expect(std.mem.indexOf(u8, sent.body(), "\"thinking\"") == null);
    }
}

test "L2 dialect: a model entry's declaration writes that model's requests; its child on another model is not written in it" {
    var anthropic = try harness.MockServer.startCassette(&.{ANTHROPIC_END_TURN_SSE}, 0);
    defer anthropic.stop();
    var relay = try harness.MockServer.startCassette(&.{ OPENAI_END_TURN_SSE, OPENAI_END_TURN_SSE, OPENAI_END_TURN_SSE }, 0);
    defer relay.stop();

    var case: Case = undefined;
    var setup = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer setup.deinit();
    try case.init(try originOf(setup.allocator(), relay));
    defer case.deinit();
    const allocator = case.arena.allocator();
    const start_url = try allocator.dupeZ(u8, try anthropic.urlOwned(allocator));

    const argv = [_][*:0]const u8{ "metacodes", "--api-key", "metask-key", "--base-url", start_url.ptr, "--model", "claude-sonnet-4-6" };
    const config = try case.config(&argv);
    var io_runtime = @import("platform").signal.threadedIo(allocator, .{});
    defer io_runtime.deinit();
    const app = try App.init(std.testing.allocator, io_runtime.io(), config, "metask-key");
    defer app.deinit();

    // house-model-c declares Kimi on its entry: Kimi's always-on thinking
    // object, never the OpenAI-native top-level effort.
    try std.testing.expect(model_select.select(app.modelRoutes(), "house-model-c") == .switched);
    try app.provider().setReasoningEffort(.high);
    try drain(app.allocator, app.provider(), &HI);
    const declared = relay.lastRequest() orelse return error.NoRequestCaptured;
    try std.testing.expect(std.mem.indexOf(u8, declared.raw, "POST /gateway/v1/chat/completions ") != null);
    try std.testing.expect(std.mem.indexOf(u8, declared.body(), "\"thinking\":{\"type\":\"enabled\",\"keep\":\"all\"}") != null);
    try std.testing.expect(std.mem.indexOf(u8, declared.body(), "\"reasoning_effort\"") == null);
    try std.testing.expectEqual(Vendor.kimi, app.agent_jobs.?.dialect.model.?);
    try std.testing.expect(app.agent_jobs.?.dialect.route == null);

    var child = try app.agent_jobs.?.makeProvider();
    defer child.deinit();
    // A child on the parent's model keeps the entry's declaration.
    try drainAs(std.heap.c_allocator, child.provider(), &HI, null, null);
    const same = relay.lastRequest() orelse return error.NoRequestCaptured;
    try std.testing.expect(std.mem.indexOf(u8, same.body(), "\"model\":\"house-model-c\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, same.body(), "\"thinking\":{\"type\":\"enabled\",\"keep\":\"all\"}") != null);
    // A child naming the gateway's other model is not written in Kimi's
    // dialect: the route declares nothing, so its name decides (OpenAI native).
    try drainAs(std.heap.c_allocator, child.provider(), &HI, null, "house-model-d");
    const other = relay.lastRequest() orelse return error.NoRequestCaptured;
    try std.testing.expect(std.mem.indexOf(u8, other.body(), "\"model\":\"house-model-d\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, other.body(), "\"thinking\"") == null);
}

test "L2 output limit: --max-tokens is sent on a declared relay after a /model switch, by the App and by its child agents, and not on an undeclared one" {
    var anthropic = try harness.MockServer.startCassette(&.{ANTHROPIC_END_TURN_SSE}, 0);
    defer anthropic.stop();
    var relay = try harness.MockServer.startCassette(&.{ OPENAI_END_TURN_SSE, OPENAI_END_TURN_SSE, OPENAI_END_TURN_SSE }, 0);
    defer relay.stop();

    var case: Case = undefined;
    var setup = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer setup.deinit();
    try case.init(try originOf(setup.allocator(), relay));
    defer case.deinit();
    const allocator = case.arena.allocator();
    const start_url = try allocator.dupeZ(u8, try anthropic.urlOwned(allocator));

    const argv = [_][*:0]const u8{ "metacodes", "--api-key", "metask-key", "--base-url", start_url.ptr, "--model", "claude-sonnet-4-6", "--max-tokens", "1234" };
    const config = try case.config(&argv);
    var io_runtime = @import("platform").signal.threadedIo(allocator, .{});
    defer io_runtime.deinit();
    const app = try App.init(std.testing.allocator, io_runtime.io(), config, "metask-key");
    defer app.deinit();

    try std.testing.expect(model_select.select(app.modelRoutes(), "house-model-a") == .switched);
    try std.testing.expectEqual(@as(u32, 1234), app.provider().maxTokens());
    try drain(app.allocator, app.provider(), &HI);
    const declared = relay.lastRequest() orelse return error.NoRequestCaptured;
    try std.testing.expectEqualStrings("1234", declared.jsonField("max_tokens") orelse "");
    {
        var child = try app.agent_jobs.?.makeProvider();
        defer child.deinit();
        try std.testing.expectEqual(@as(u32, 1234), child.provider().maxTokens());
        try drainAs(std.heap.c_allocator, child.provider(), &HI, null, null);
        const sent = relay.lastRequest() orelse return error.NoRequestCaptured;
        try std.testing.expectEqualStrings("1234", sent.jsonField("max_tokens") orelse "");
    }

    try std.testing.expect(model_select.select(app.modelRoutes(), "house-model-b") == .switched);
    try std.testing.expectEqual(@as(u32, 4096), app.provider().maxTokens());
    try drain(app.allocator, app.provider(), &HI);
    const plain = relay.lastRequest() orelse return error.NoRequestCaptured;
    try std.testing.expect(std.mem.indexOf(u8, plain.raw, "POST /plain/v1/chat/completions ") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain.body(), "max_tokens") == null);
}

test "L2 output limit: --max-tokens is the budget of an App that starts on a declared OpenAI-wire or Gemini route" {
    var case: Case = undefined;
    try case.init("http://127.0.0.1:9");
    defer case.deinit();
    const allocator = case.arena.allocator();
    const argv = [_][*:0]const u8{ "metacodes", "--api-key", "key", "--model", "house-model", "--max-tokens", "1234" };
    inline for (.{ .{ core.types_mod.ProviderKind.openai, Vendor.deepseek }, .{ core.types_mod.ProviderKind.gemini, Vendor.gemini } }) |start| {
        var config = try case.config(&argv);
        config.provider_kind = start[0];
        config.dialect = .{ .route = start[1] };
        config.base_url = "http://127.0.0.1:9/v1";
        var io_runtime = @import("platform").signal.threadedIo(allocator, .{});
        defer io_runtime.deinit();
        const app = try App.init(std.testing.allocator, io_runtime.io(), config, "key");
        defer app.deinit();
        try std.testing.expectEqual(@as(u32, 1234), app.provider().maxTokens());
    }
}
