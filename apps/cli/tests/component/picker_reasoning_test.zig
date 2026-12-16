//! L2 evidence: a reasoning level chosen in the `/model` picker is the level
//! the next request carries.
//!
//! Before: the options step of the picker had no key that applied a route
//! (Enter cycled a value), and a level committed through the kernel stayed in
//! the selection without reaching the client, so the request went out with
//! whatever level the session had before.
//!
//! The route is a configured relay on the OpenAI wire whose model declares a
//! `reasoning_effort` control, served by a MockServer; the session starts on
//! the historical Metask path and switches to the relay through the picker.
//!
//! DeepSeek's own route declares the level its API uses when a request names
//! none (`high`): a pick in the picker sends it by name, where the route
//! bound without a level names none; and a level the session runs with,
//! `none` included, still starts selected rather than that default. Those
//! cases bind DeepSeek's real route with a placeholder key and point the
//! bound client at a MockServer, so the body is the one DeepSeek would get
//! and nothing leaves the machine.

const std = @import("std");
const harness = @import("harness");
const cc = @import("cc");
const cli_args = @import("cli_arguments.zig");
const core = @import("test_core");
const ppaths = @import("platform").paths;

const App = @import("metacodes-runner").app_root.App;
const picker_host = cc.repl_picker_host;

const RELAY_KEY = "relay-secret";
const RELAY_ENV = "HOUSE_RELAY_TOKEN";

const OPENAI_END_TURN_SSE =
    "data: {\"id\":\"chatcmpl-1\",\"object\":\"chat.completion.chunk\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"ok\"},\"finish_reason\":null}]}\n\n" ++
    "data: {\"id\":\"chatcmpl-1\",\"object\":\"chat.completion.chunk\",\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":1,\"completion_tokens\":1}}\n\n" ++
    "data: [DONE]\n\n";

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
        } else {
            ppaths.unsetEnv(self.name);
        }
        self.* = undefined;
    }
};

const cleared_variables = [_][*:0]const u8{
    "METASK_API_KEY",
    "METASK_GATEWAY_URL",
    "METACODES_PROVIDER",
    "METACODES_CONFIG_FILE",
};

/// A scratch state root as HOME holding a relay whose model declares a
/// reasoning control; the relay key in its own variable; no probe, no KG.
const Case = struct {
    arena: std.heap.ArenaAllocator,
    tmp: std.testing.TmpDir,
    root_buf: [std.fs.max_path_bytes]u8,
    root: []const u8,
    guards: [cleared_variables.len + 5]EnvGuard,
    guard_count: usize,

    fn init(self: *Case, relay_origin: []const u8) !void {
        self.arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        self.tmp = std.testing.tmpDir(.{});
        self.guard_count = 0;
        self.root = self.root_buf[0..try self.tmp.dir.realPath(std.testing.io, &self.root_buf)];
        const allocator = self.arena.allocator();
        for (cleared_variables) |name| try self.setEnv(name, null);
        try self.setEnv("HOME", (try allocator.dupeZ(u8, self.root)).ptr);
        try self.setEnv("METACODES_NO_PROBE", "1");
        try self.setEnv("METACODES_KG_AUTOSTART", "0");
        try self.setEnv(RELAY_ENV, RELAY_KEY);

        const definition = try std.fmt.allocPrint(allocator,
            \\{{"custom_providers": {{"house-relay": {{
            \\  "display_name": "House relay",
            \\  "credential_kinds": ["api_key"],
            \\  "env_aliases": [{{"name": "{s}", "kind": "api_key", "canonical": true}}],
            \\  "channels": [{{"id": "primary", "base_url": "{s}/relay/v1", "protocol": "openai_chat"}}],
            \\  "models": [{{"request_model_id": "relay-reasoner", "display_name": "Relay reasoner",
            \\    "controls": [{{"id": "reasoning_effort", "label": "Reasoning effort", "kind": "enumeration",
            \\                  "values": ["low", "high", "max"]}}]}}]}}}}}}
        , .{ RELAY_ENV, relay_origin });
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "config.json", .data = definition });
    }

    fn setEnv(self: *Case, name: [*:0]const u8, value: ?[*:0]const u8) !void {
        for (self.guards[0..self.guard_count]) |*guard| {
            if (std.mem.orderZ(u8, guard.name, name) == .eq) {
                if (value) |v| ppaths.setEnv(name, v) else ppaths.unsetEnv(name);
                return;
            }
        }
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

    fn config(self: *Case) !core.types_mod.Config {
        const argv = [_][*:0]const u8{"metacodes"};
        var parsed = cli_args.parse(&argv, self.arena.allocator());
        try std.testing.expect(parsed.parse_error == null);
        parsed.state_root = self.root;
        return parsed;
    }
};

fn sendOneTurn(app: *App) !void {
    const messages = [_]core.types_mod.ApiMessage{
        .{ .role = .user, .content = &[_]core.types_mod.ApiContent{.{ .text = "hi" }} },
    };
    var handle = try app.provider().sendStream(&messages, null, null, null, null, null, "");
    defer handle.deinit();
    while (try handle.next()) |event| switch (event) {
        .text => |text| app.allocator.free(text),
        else => {},
    };
}

/// Open the picker as `/model` does and put the cursor on the relay's model.
fn openRelayOptions(app: *App, ui: *cc.tui_ui_state.UiState) !void {
    picker_host.open(app.modelRoutes(), ui, .unguarded);
    // The whole id: the filter is a subsequence match, and "house" alone
    // also matches Metask's `anthropic/claude-sonnet-4-6`.
    for ("house-relay") |byte| _ = picker_host.onKey(app.modelRoutes(), ui, .{ .char = byte }, .unguarded);
    // The relay's one model, the cursor on it; it declares a control, shown
    // on the line under the list.
    try std.testing.expectEqual(cc.repl_model_picker.Stage.list, ui.picker.stage);
    const offer = ui.picker.focusedOffer() orelse return error.NoFocusedRoute;
    try std.testing.expect(cc.repl_model_picker.firstEnumeration(offer.controls) != null);
}

/// The reasoning level the focused route shows (and Enter would commit).
fn shownLevel(ui: *const cc.tui_ui_state.UiState) ?[]const u8 {
    const offer = ui.picker.focusedOffer() orelse return null;
    const spec = cc.repl_model_picker.firstEnumeration(offer.controls) orelse return null;
    return ui.picker.effectiveValue(spec);
}

/// What `/model use` commits for DeepSeek's chat route of `model` (the
/// `default` channel, the OpenAI wire): the route, and no level.
fn deepseekRoute(app: *App, model: []const u8) !App.ModelCommit {
    const host = try app.providerHost();
    for (host.kernel.catalogSnapshot().items()) |*candidate| {
        if (!candidate.provider_id.eqlText("deepseek") or !candidate.channel_id.eqlText("default")) continue;
        if (!std.mem.eql(u8, candidate.request_model_id, model)) continue;
        return .{
            .offer_id = candidate.offer_id,
            .offer_revision = candidate.offer_revision,
            .controls = .{},
            .scope = .session,
        };
    }
    return error.OfferMissing;
}

/// Point the client a DeepSeek commit bound at `endpoint`, a MockServer: the
/// key, wire and dialect stay DeepSeek's, so the body is the one DeepSeek
/// would get. A commit binds DeepSeek's endpoint again, so this follows
/// every commit.
fn sendToMock(app: *App, endpoint: []const u8) !void {
    try std.testing.expectEqual(core.types_mod.ProviderKind.openai, app.config.provider_kind);
    if (app.openai_client) |*client| {
        try std.testing.expectEqualStrings("https://api.deepseek.com/chat/completions", client.base_url orelse "");
        client.base_url = endpoint;
    } else return error.NoOpenAiClient;
}

/// A MockServer answering two turns on the OpenAI wire, and the chat
/// completions endpoint on it.
fn deepseekMock(case: *Case) !struct { *harness.MockServer, []const u8 } {
    const server = try harness.MockServer.startCassette(&.{ OPENAI_END_TURN_SSE, OPENAI_END_TURN_SSE }, 0);
    errdefer server.stop();
    const url = try server.urlOwned(case.arena.allocator());
    const origin = url[0 .. url.len - "/v1/messages".len];
    return .{ server, try std.fmt.allocPrint(case.arena.allocator(), "{s}/chat/completions", .{origin}) };
}

test "L2 picker: a reasoning level chosen on the line under the list is the one the request carries" {
    var gateway = try harness.MockServer.start(OPENAI_END_TURN_SSE, 0);
    defer gateway.stop();
    const messages_url = try gateway.urlOwned(std.testing.allocator);
    defer std.testing.allocator.free(messages_url);
    var case: Case = undefined;
    try case.init(messages_url[0 .. messages_url.len - "/v1/messages".len]);
    defer case.deinit();
    const allocator = case.arena.allocator();

    var io_runtime = @import("platform").signal.threadedIo(allocator, .{});
    defer io_runtime.deinit();
    const app = try App.init(std.testing.allocator, io_runtime.io(), try case.config(), "metask-key");
    defer app.deinit();

    var ui: cc.tui_ui_state.UiState = .{ .picker = .init(std.testing.allocator) };
    defer ui.picker.deinit();
    try openRelayOptions(app, &ui);
    // → walks the vocabulary: low, then high.
    _ = picker_host.onKey(app.modelRoutes(), &ui, .right, .unguarded);
    _ = picker_host.onKey(app.modelRoutes(), &ui, .right, .unguarded);
    try std.testing.expectEqualStrings("high", shownLevel(&ui).?);
    // Enter applies the route with the value shown.
    try std.testing.expectEqual(picker_host.Result.committed, picker_host.onKey(app.modelRoutes(), &ui, .enter, .unguarded));
    try std.testing.expectEqualStrings("relay-reasoner", app.activeModel());
    try std.testing.expectEqual(@as(?core.types_mod.ReasoningEffort, .high), app.config.reasoning_effort);

    try sendOneTurn(app);
    const captured = gateway.lastRequest() orelse return error.NoRequestCaptured;
    try std.testing.expectEqualStrings("\"relay-reasoner\"", captured.jsonField("model").?);
    try std.testing.expectEqualStrings("\"high\"", captured.jsonField("reasoning_effort").?);
}

test "L2 picker: the level the session runs with starts selected and survives the switch" {
    var gateway = try harness.MockServer.start(OPENAI_END_TURN_SSE, 0);
    defer gateway.stop();
    const messages_url = try gateway.urlOwned(std.testing.allocator);
    defer std.testing.allocator.free(messages_url);
    var case: Case = undefined;
    try case.init(messages_url[0 .. messages_url.len - "/v1/messages".len]);
    defer case.deinit();
    const allocator = case.arena.allocator();

    var io_runtime = @import("platform").signal.threadedIo(allocator, .{});
    defer io_runtime.deinit();
    const app = try App.init(std.testing.allocator, io_runtime.io(), try case.config(), "metask-key");
    defer app.deinit();
    try app.setReasoningEffort(.max);

    var ui: cc.tui_ui_state.UiState = .{ .picker = .init(std.testing.allocator) };
    defer ui.picker.deinit();
    try openRelayOptions(app, &ui);
    // The relay offers `max`, so it is already the selected value.
    try std.testing.expectEqualStrings("max", shownLevel(&ui).?);
    try std.testing.expectEqual(picker_host.Result.committed, picker_host.onKey(app.modelRoutes(), &ui, .enter, .unguarded));
    try std.testing.expectEqual(@as(?core.types_mod.ReasoningEffort, .max), app.config.reasoning_effort);

    try sendOneTurn(app);
    const captured = gateway.lastRequest() orelse return error.NoRequestCaptured;
    try std.testing.expectEqualStrings("\"max\"", captured.jsonField("reasoning_effort").?);
}

test "L2 picker: DeepSeek starts at the level it documents as its default, high, and a pick sends it by name" {
    var case: Case = undefined;
    try case.init("http://127.0.0.1:9");
    defer case.deinit();
    try case.setEnv("DEEPSEEK_API_KEY", "deepseek-placeholder-key");
    const deepseek, const endpoint = try deepseekMock(&case);
    defer deepseek.stop();

    var io_runtime = @import("platform").signal.threadedIo(case.arena.allocator(), .{});
    defer io_runtime.deinit();
    const app = try App.init(std.testing.allocator, io_runtime.io(), try case.config(), "metask-key");
    defer app.deinit();

    // DeepSeek's chat route bound with no level, as `/model use` binds it:
    // the request names none, and DeepSeek thinks at its own default.
    try std.testing.expect(try app.commitModelSelection(try deepseekRoute(app, "deepseek-v4-pro")) == .committed);
    try std.testing.expectEqual(@as(?core.types_mod.ReasoningEffort, null), app.config.reasoning_effort);
    try sendToMock(app, endpoint);
    try sendOneTurn(app);
    const unnamed = deepseek.lastRequest() orelse return error.NoRequestCaptured;
    try std.testing.expectEqualStrings("{\"type\":\"enabled\"}", unnamed.jsonField("thinking").?);
    try std.testing.expect(unnamed.jsonField("reasoning_effort") == null);

    // `/model` on that route: the level starts at the default DeepSeek
    // declares, and Enter applies the route with it, by name.
    var ui: cc.tui_ui_state.UiState = .{ .picker = .init(std.testing.allocator) };
    defer ui.picker.deinit();
    picker_host.open(app.modelRoutes(), &ui, .unguarded);
    try std.testing.expectEqualStrings("deepseek-v4-pro", ui.picker.focusedOffer().?.request_model_id);
    try std.testing.expectEqualStrings("high", shownLevel(&ui).?);
    try std.testing.expectEqual(picker_host.Result.committed, picker_host.onKey(app.modelRoutes(), &ui, .enter, .unguarded));
    try std.testing.expectEqual(@as(?core.types_mod.ReasoningEffort, .high), app.config.reasoning_effort);
    try std.testing.expect(std.mem.indexOf(u8, ui.picker.notice(), "for this session · reasoning high") != null);

    try sendToMock(app, endpoint);
    try sendOneTurn(app);
    const named = deepseek.lastRequest() orelse return error.NoRequestCaptured;
    try std.testing.expectEqual(@as(usize, 2), deepseek.requestCount());
    try std.testing.expectEqualStrings("\"deepseek-v4-pro\"", named.jsonField("model").?);
    try std.testing.expectEqualStrings("{\"type\":\"enabled\"}", named.jsonField("thinking").?);
    try std.testing.expectEqualStrings("\"high\"", named.jsonField("reasoning_effort").?);
}

test "L2 picker: a level turned off on DeepSeek stays off when /model opens again, not replaced by its default" {
    var case: Case = undefined;
    try case.init("http://127.0.0.1:9");
    defer case.deinit();
    try case.setEnv("DEEPSEEK_API_KEY", "deepseek-placeholder-key");
    const deepseek, const endpoint = try deepseekMock(&case);
    defer deepseek.stop();

    var io_runtime = @import("platform").signal.threadedIo(case.arena.allocator(), .{});
    defer io_runtime.deinit();
    const app = try App.init(std.testing.allocator, io_runtime.io(), try case.config(), "metask-key");
    defer app.deinit();
    try std.testing.expect(try app.commitModelSelection(try deepseekRoute(app, "deepseek-v4-pro")) == .committed);
    try app.setReasoningEffort(.none);

    // The session turned thinking off: that, not DeepSeek's `high`, is
    // selected, and Enter keeps it.
    var ui: cc.tui_ui_state.UiState = .{ .picker = .init(std.testing.allocator) };
    defer ui.picker.deinit();
    picker_host.open(app.modelRoutes(), &ui, .unguarded);
    try std.testing.expectEqualStrings("deepseek-v4-pro", ui.picker.focusedOffer().?.request_model_id);
    try std.testing.expectEqualStrings("none", shownLevel(&ui).?);
    try std.testing.expectEqual(picker_host.Result.committed, picker_host.onKey(app.modelRoutes(), &ui, .enter, .unguarded));
    try std.testing.expectEqual(@as(?core.types_mod.ReasoningEffort, .none), app.config.reasoning_effort);

    try sendToMock(app, endpoint);
    try sendOneTurn(app);
    const sent = deepseek.lastRequest() orelse return error.NoRequestCaptured;
    try std.testing.expectEqualStrings("{\"type\":\"disabled\"}", sent.jsonField("thinking").?);
    try std.testing.expect(sent.jsonField("reasoning_effort") == null);
}

const region_harness = @import("region_harness.zig");

const NOTED_RELAY =
    \\{"custom_providers": {"house-relay": {
    \\  "display_name": "House relay",
    \\  "credential_kinds": ["api_key"],
    \\  "env_aliases": [{"name": "HOUSE_RELAY_TOKEN", "kind": "api_key", "canonical": true}],
    \\  "channels": [{"id": "primary", "base_url": "http://127.0.0.1:1/relay/v1", "protocol": "openai_chat"}],
    \\  "models": [{"request_model_id": "relay-reasoner", "display_name": "Relay reasoner",
    \\    "controls": [{"id": "reasoning_effort", "label": "Reasoning effort", "kind": "enumeration",
    \\                  "values": ["low", "medium", "high", "xhigh"],
    \\                  "cost_latency_warning": "xhigh uses more of the plan and answers slower"}]}]}}}
;

fn isPlaceholderRow(text: []const u8) bool {
    return std.mem.indexOf(u8, text, "Try \"fix typecheck errors\"") != null;
}

test "L2 picker: closing it leaves one input box at 48, 60 and 80 columns, with a level's long note on screen (#1078)" {
    for ([_]usize{ 48, 60, 80 }) |cols| {
        var case: Case = undefined;
        try case.init("http://127.0.0.1:1");
        defer case.deinit();
        try case.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "config.json", .data = NOTED_RELAY });
        var io_runtime = @import("platform").signal.threadedIo(case.arena.allocator(), .{});
        defer io_runtime.deinit();
        const app = try App.init(std.testing.allocator, io_runtime.io(), try case.config(), "metask-key");
        defer app.deinit();

        const t = try region_harness.Term.create(std.testing.allocator, .{ .rows = 24, .cols = cols, .autowrap = true });
        defer t.destroy();
        const r = &t.region;
        r.beginInput(.builtin);
        defer r.endInput();
        r.setInput("", 0);
        r.render(app.accountCatalog());
        try openRelayOptions(app, &r.ui);
        r.render(app.accountCatalog());
        try t.sync();
        try std.testing.expect((try t.screen.findRow("slower")) != null);

        picker_host.close(&r.ui, .unguarded);
        r.setInput("hello", 5);
        r.render(app.accountCatalog());
        try t.sync();
        const prompts = try t.screen.countRows(.screen, region_harness.isPromptRow);
        const rules = try t.screen.countRows(.screen, region_harness.isRuleRow);
        const placeholders = try t.screen.countRows(.screen, isPlaceholderRow);
        if (prompts != 1 or rules != 2 or placeholders != 0) {
            std.debug.print("at {d} columns: prompt rows {d}, border rows {d}, placeholder rows {d}\n", .{ cols, prompts, rules, placeholders });
            t.printDump();
            return error.TestExpectedEqual;
        }
    }
}
