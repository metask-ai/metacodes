const std = @import("std");
const harness = @import("harness");
const cc = @import("test_core");

const types = cc.types_mod;
const request = cc.api_request;
const openai = cc.api_openai;
const reasoning_item = cc.api_reasoning_item;
const dialect_mod = cc.api_dialect;
const testing = std.testing;

const CLAUDE = "claude-opus-5-6";

fn has(haystack: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, haystack, needle) != null;
}

fn anthropicBody(a: std.mem.Allocator, req: request.MessagesRequest, vendor: ?dialect_mod.Vendor, prefix: ?*reasoning_item.Digest) ![]u8 {
    var report = request.SerializationReport{};
    defer report.deinit(a);
    const dialect = if (vendor) |v| dialect_mod.dialectForVendor(.anthropic, v, req.model) else dialect_mod.dialectFor(.anthropic, req.model);
    const body = try request.serializeMessagesRequestWithDialectReport(req, a, dialect, &report);
    if (prefix) |out| out.* = report.request_prefix.?;
    return body;
}

const Simulated = struct {
    arena: std.heap.ArenaAllocator,
    messages: std.ArrayList(types.ApiMessage) = .empty,
    system: []const u8 = "sys",
    vendor: ?dialect_mod.Vendor = null,

    fn init() !*Simulated {
        const self = try testing.allocator.create(Simulated);
        self.* = .{ .arena = .init(testing.allocator) };
        try self.say(.user, "start");
        return self;
    }

    fn deinit(self: *Simulated) void {
        self.arena.deinit();
        testing.allocator.destroy(self);
    }

    fn say(self: *Simulated, role: types.MessageRole, text: []const u8) !void {
        const a = self.arena.allocator();
        const content = try a.alloc(types.ApiContent, 1);
        content[0] = .{ .text = text };
        try self.messages.append(a, .{ .role = role, .content = content });
    }

    fn send(self: *Simulated, model: []const u8, prefix: ?*reasoning_item.Digest) ![]u8 {
        return anthropicBody(self.arena.allocator(), .{ .model = model, .messages = self.messages.items, .system = self.system }, self.vendor, prefix);
    }

    fn turn(self: *Simulated, model: []const u8, signature: []const u8) !void {
        const a = self.arena.allocator();
        var prefix: reasoning_item.Digest = undefined;
        _ = try self.send(model, &prefix);
        var recorder = reasoning_item.AnthropicRecorder.init(a);
        try recorder.thinking("", signature);
        const content = try a.alloc(types.ApiContent, 2);
        content[0] = .{ .reasoning_item = .{ .model = model, .json = (try recorder.finish(prefix)).? } };
        content[1] = .{ .text = try std.fmt.allocPrint(a, "answer {s}", .{signature}) };
        try self.messages.append(a, .{ .role = .assistant, .content = content });
        try self.say(.user, "next");
    }

    fn expectSent(self: *Simulated, model: []const u8, sent: []const []const u8, withheld: []const []const u8) !void {
        const body = try self.send(model, null);
        for (sent) |signature| if (!has(body, signature)) {
            std.debug.print("missing {s} in {s}\n", .{ signature, body });
            return error.SignatureMissing;
        };
        for (withheld) |signature| {
            const quoted = try std.fmt.allocPrint(self.arena.allocator(), "\"signature\":\"{s}\"", .{signature});
            if (has(body, quoted)) return error.SignatureLeaked;
        }
    }
};

test "a signed thinking block goes back verbatim, empty text included, ahead of the answer" {
    const sim = try Simulated.init();
    defer sim.deinit();
    try sim.turn(CLAUDE, "SIG-A");
    const body = try sim.send(CLAUDE, null);
    try testing.expect(has(body, "{\"role\":\"assistant\",\"content\":[{\"type\":\"thinking\",\"thinking\":\"\",\"signature\":\"SIG-A\"},{\"type\":\"text\",\"text\":\"answer SIG-A\"}]}"));
}

test "switching models A, B, A: each model gets its own blocks back and the chain stays whole" {
    const sim = try Simulated.init();
    defer sim.deinit();
    try sim.turn(CLAUDE, "SIG-A1");
    try sim.turn("claude-opus-5-5", "SIG-B1");
    try sim.expectSent(CLAUDE, &.{"SIG-A1"}, &.{"SIG-B1"});
    try sim.expectSent("claude-opus-5-5", &.{"SIG-B1"}, &.{"SIG-A1"});
    try sim.turn(CLAUDE, "SIG-A2");
    try sim.expectSent(CLAUDE, &.{ "SIG-A1", "SIG-A2" }, &.{"SIG-B1"});
    try sim.turn("claude-opus-5-5", "SIG-B2");
    try sim.expectSent("claude-opus-5-5", &.{ "SIG-B1", "SIG-B2" }, &.{ "SIG-A1", "SIG-A2" });
}

test "one block that no longer matches takes every block signed after it along, never leaving a hole" {
    const sim = try Simulated.init();
    defer sim.deinit();
    try sim.turn(CLAUDE, "SIG-1");
    try sim.turn(CLAUDE, "SIG-2");
    try sim.turn(CLAUDE, "SIG-3");
    try sim.expectSent(CLAUDE, &.{ "SIG-1", "SIG-2", "SIG-3" }, &.{});
    const edited = try sim.arena.allocator().alloc(types.ApiContent, 1);
    edited[0] = .{ .text = "rewritten" };
    sim.messages.items[2].content = edited;
    try sim.expectSent(CLAUDE, &.{"SIG-1"}, &.{ "SIG-2", "SIG-3" });
    try sim.turn(CLAUDE, "SIG-4");
    try sim.expectSent(CLAUDE, &.{ "SIG-1", "SIG-4" }, &.{ "SIG-2", "SIG-3" });
}

test "after a compaction the kept turns' blocks stay home and the blocks signed since go out" {
    const sim = try Simulated.init();
    defer sim.deinit();
    try sim.turn(CLAUDE, "SIG-1");
    try sim.turn(CLAUDE, "SIG-2");
    const summary = try sim.arena.allocator().alloc(types.ApiContent, 1);
    summary[0] = .{ .text = "summary of the start" };
    sim.messages.items[0].content = summary;
    _ = sim.messages.orderedRemove(1);
    _ = sim.messages.orderedRemove(1);
    try sim.expectSent(CLAUDE, &.{}, &.{ "SIG-1", "SIG-2" });
    try sim.turn(CLAUDE, "SIG-3");
    try sim.turn(CLAUDE, "SIG-4");
    try sim.expectSent(CLAUDE, &.{ "SIG-3", "SIG-4" }, &.{ "SIG-1", "SIG-2" });
}

test "a changed system prompt or tool withholds a block bound to it; request parameters do not count" {
    const a = testing.allocator;
    const sim = try Simulated.init();
    defer sim.deinit();
    try sim.turn(CLAUDE, "SIG-1");
    const tool = [_]request.ToolDefinition{.{ .name = "T", .description = "d", .input_schema = .{} }};
    const base = request.MessagesRequest{ .model = CLAUDE, .messages = sim.messages.items, .system = "sys" };
    var tuned = base;
    tuned.max_tokens = 99;
    tuned.cache_control = null;
    tuned.stream = true;
    tuned.reasoning_effort = .low;
    tuned.tool_choice = .{ .type = "auto" };
    var other_system = base;
    other_system.system = "sys2";
    var other_tools = base;
    other_tools.tools = &tool;
    var measured = other_system;
    measured.signed_thinking = .measured_in_full;
    for ([_]request.MessagesRequest{ base, tuned, other_system, other_tools, measured }, [_]bool{ true, true, false, false, true }) |req, sent| {
        const body = try anthropicBody(a, req, null, null);
        defer a.free(body);
        try testing.expectEqual(sent, has(body, "\"signature\":\"SIG-1\""));
    }
}

test "only a model known not to be Claude skips the prefix check" {
    inline for (.{
        .{ "kimi-k3.1-pro", null, true },
        .{ "k3.1-pro", dialect_mod.Vendor.kimi, true },
        .{ "house-deployment", dialect_mod.Vendor.deepseek, true },
        .{ "house-deployment", null, false },
        .{ CLAUDE, null, false },
        .{ "claude-sonnet-4-5", dialect_mod.Vendor.metask, false },
    }) |case| {
        const sim = try Simulated.init();
        defer sim.deinit();
        sim.vendor = case[1];
        try sim.turn(case[0], "SIG-1");
        try sim.expectSent(case[0], &.{"SIG-1"}, &.{});
        sim.system = "changed";
        if (case[2]) {
            try sim.expectSent(case[0], &.{"SIG-1"}, &.{});
        } else {
            try sim.expectSent(case[0], &.{}, &.{"SIG-1"});
        }
    }
}

fn interleavedMessages(item: []const u8, text: []const u8, tool_input: []const u8, out: *[4]types.ApiContent) [3]types.ApiMessage {
    out.* = .{
        .{ .reasoning_item = .{ .model = CLAUDE, .json = item } },
        .{ .thinking = "one two" },
        .{ .text = text },
        .{ .tool_use = .{ .id = "tu_1", .name = "Read", .input = tool_input } },
    };
    return .{
        .{ .role = .user, .content = &[_]types.ApiContent{.{ .text = "go" }} },
        .{ .role = .assistant, .content = out },
        .{ .role = .user, .content = &[_]types.ApiContent{.{ .tool_result = .{ .tool_use_id = "tu_1", .content = "ok" } }} },
    };
}

test "interleaved blocks are rebuilt at their places, and withheld whole once the text or the call between them changed" {
    const a = testing.allocator;
    const go = [_]types.ApiMessage{.{ .role = .user, .content = &[_]types.ApiContent{.{ .text = "go" }} }};
    var prefix: reasoning_item.Digest = undefined;
    a.free(try anthropicBody(a, .{ .model = CLAUDE, .messages = &go }, null, &prefix));
    var recorder = reasoning_item.AnthropicRecorder.init(a);
    defer recorder.deinit();
    try recorder.thinking("one", "S1");
    try recorder.text("before ");
    try recorder.toolUse("tu_1", "Read", "{}");
    try recorder.thinking(" two", "S2");
    try recorder.text("after");
    const item = (try recorder.finish(prefix)).?;
    defer a.free(item);

    const plain = "{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"";
    var content: [4]types.ApiContent = undefined;
    {
        const msgs = interleavedMessages(item, "before after", "{}", &content);
        const body = try anthropicBody(a, .{ .model = CLAUDE, .messages = &msgs }, null, null);
        defer a.free(body);
        try testing.expect(has(body, "{\"role\":\"assistant\",\"content\":[" ++
            "{\"type\":\"thinking\",\"thinking\":\"one\",\"signature\":\"S1\"},{\"type\":\"text\",\"text\":\"before \"}," ++
            "{\"type\":\"tool_use\",\"id\":\"tu_1\",\"name\":\"Read\",\"input\":{}}," ++
            "{\"type\":\"thinking\",\"thinking\":\" two\",\"signature\":\"S2\"},{\"type\":\"text\",\"text\":\"after\"}]}"));
    }
    inline for (.{ .{ "befOre after", "{}" }, .{ "bef", "{}" }, .{ "before after", "{\"repaired\":1}" } }) |changed| {
        const msgs = interleavedMessages(item, changed[0], changed[1], &content);
        const body = try anthropicBody(a, .{ .model = CLAUDE, .messages = &msgs }, null, null);
        defer a.free(body);
        try testing.expect(has(body, plain ++ changed[0] ++ "\"},{\"type\":\"tool_use\",\"id\":\"tu_1\",\"name\":\"Read\",\"input\":" ++ changed[1] ++ "}]}"));
        try testing.expect(!has(body, "signature"));
        try testing.expect(!has(body, "one"));
    }
}

test "history repair joins two assistant messages without moving a signed block past its own answer" {
    const a = testing.allocator;
    inline for (.{ .{ "kimi-k3", true }, .{ CLAUDE, false } }) |case| {
        const sim = try Simulated.init();
        defer sim.deinit();
        const arena = sim.arena.allocator();
        try sim.turn(case[0], "SIG-1");
        try sim.turn(case[0], "SIG-2");
        var list: std.ArrayList(types.ApiMessage) = .empty;
        for ([_]usize{ 0, 1, 3 }) |i| try list.append(arena, .{
            .role = sim.messages.items[i].role,
            .content = try arena.dupe(types.ApiContent, sim.messages.items[i].content),
        });
        try cc.message_repair.normalizeApiMessages(arena, &list);
        try testing.expectEqual(@as(usize, 2), list.items.len);
        const body = try anthropicBody(a, .{ .model = case[0], .messages = list.items, .system = "sys" }, null, null);
        defer a.free(body);
        const first = "{\"role\":\"assistant\",\"content\":[{\"type\":\"thinking\",\"thinking\":\"\",\"signature\":\"SIG-1\"},{\"type\":\"text\",\"text\":\"answer SIG-1\"},";
        const signed = "{\"type\":\"thinking\",\"thinking\":\"\",\"signature\":\"SIG-2\"},";
        const second = "{\"type\":\"text\",\"text\":\"answer SIG-2\"}]}";
        try testing.expect(has(body, first ++ (if (case[1]) signed else "") ++ second));
    }
}

const FOREIGN = "OPAQUE";
const ANTHROPIC_ITEM = "{\"anthropic_messages\":{\"prefix\":\"" ++ "0" ** 32 ++ "\",\"content\":[{\"type\":\"thinking\",\"thinking\":\"\",\"signature\":\"OPAQUE-anthropic\"}]}}";
const OPENROUTER_ITEM = "{\"openrouter_chat\":{\"prefix\":\"" ++ "0" ** 32 ++ "\",\"reasoning_details\":[{\"type\":\"reasoning.encrypted\",\"data\":\"OPAQUE-openrouter\"}]}}";
const BEDROCK_ITEM = "{\"reasoningContent\":{\"redactedContent\":\"OPAQUE-bedrock\"}}";
const RESPONSES_ITEM = "{\"id\":\"rs_1\",\"type\":\"reasoning\",\"summary\":[],\"encrypted_content\":\"OPAQUE-responses\"}";
const FUTURE_ITEM = "{\"future_wire\":{\"blob\":\"OPAQUE-future\"}}";

const Conversation = enum { with_items, without_items };

fn everyWireConversation(comptime which: Conversation, comptime model: []const u8) []const types.ApiMessage {
    const answer = [_]types.ApiContent{ .{ .text = "checking" }, .{ .tool_use = .{ .id = "tu_1", .name = "Read", .input = "{}" } } };
    const items = [_]types.ApiContent{
        .{ .reasoning_item = .{ .model = model, .json = ANTHROPIC_ITEM } },
        .{ .reasoning_item = .{ .model = model, .json = OPENROUTER_ITEM } },
        .{ .reasoning_item = .{ .model = model, .json = BEDROCK_ITEM } },
        .{ .reasoning_item = .{ .model = model, .json = RESPONSES_ITEM } },
        .{ .reasoning_item = .{ .model = model, .json = FUTURE_ITEM } },
    };
    return comptime &[_]types.ApiMessage{
        .{ .role = .user, .content = &.{.{ .text = "go" }} },
        .{ .role = .assistant, .content = if (which == .with_items) &(items ++ answer) else &answer },
        .{ .role = .user, .content = &.{.{ .tool_result = .{ .tool_use_id = "tu_1", .content = "ok" } }} },
    };
}

const WireUnderTest = enum { anthropic, anthropic_bound, bedrock, openai_chat, openrouter, openrouter_bound, responses, gemini };

fn bodyOn(a: std.mem.Allocator, wire: WireUnderTest, model: []const u8, msgs: []const types.ApiMessage) ![]u8 {
    return switch (wire) {
        .anthropic, .anthropic_bound => anthropicBody(a, .{ .model = model, .messages = msgs, .system = "sys" }, null, null),
        .bedrock => blk: {
            var report = request.SerializationReport{};
            defer report.deinit(a);
            break :blk cc.api_bedrock.serializeConverseRequest(a, .{
                .model = model,
                .messages = msgs,
                .system = "sys",
                .tools = null,
                .max_tokens = 100,
                .overrides = .{},
                .dialect = dialect_mod.dialectFor(.bedrock, model),
            }, &report);
        },
        .openai_chat => openai.serializeOpenAIRequestWithOverridesAndDialect(a, model, msgs, "sys", null, .{}, dialect_mod.dialectForVendor(.openai, .deepseek, model)),
        .openrouter, .openrouter_bound => openai.serializeOpenAIRequestWithOverridesAndDialect(a, model, msgs, "sys", null, .{}, dialect_mod.dialectForVendor(.openai, .openrouter, model)),
        .responses => openai.serializeOpenAIResponsesRequest(a, model, msgs, "sys", null, .{}, dialect_mod.dialectFor(.openai, model)),
        .gemini => cc.api_gemini.serializeGeminiRequest(a, msgs, "sys", null, null, model, null, null),
    };
}

test "every wire sends its own item only, and nothing at all when it has none" {
    const a = testing.allocator;
    inline for (.{
        .{ WireUnderTest.anthropic, "kimi-k3", "OPAQUE-anthropic" },
        .{ WireUnderTest.anthropic_bound, CLAUDE, null },
        .{ WireUnderTest.bedrock, "us.anthropic.claude-sonnet-4-6", "OPAQUE-bedrock" },
        .{ WireUnderTest.openai_chat, "deepseek-v4-pro", null },
        .{ WireUnderTest.openrouter, "google/gemini-3.8-flash", "OPAQUE-openrouter" },
        .{ WireUnderTest.openrouter_bound, "anthropic/claude-opus-5.6", null },
        .{ WireUnderTest.responses, "gpt-5.2", "OPAQUE-responses" },
        .{ WireUnderTest.gemini, "gemini-3.1-pro", null },
    }) |case| {
        const body = try bodyOn(a, case[0], case[1], everyWireConversation(.with_items, case[1]));
        defer a.free(body);
        const own: ?[]const u8 = case[2];
        try testing.expectEqual(@as(usize, if (own == null) 0 else 1), std.mem.count(u8, body, FOREIGN));
        if (own) |marker| {
            try testing.expect(has(body, marker));
        } else {
            const without = try bodyOn(a, case[0], case[1], everyWireConversation(.without_items, case[1]));
            defer a.free(without);
            try testing.expectEqualStrings(without, body);
        }
        var parsed = try std.json.parseFromSlice(std.json.Value, a, body, .{});
        parsed.deinit();

        const switched = try bodyOn(a, case[0], case[1], everyWireConversation(.with_items, "some-other-model"));
        defer a.free(switched);
        try testing.expect(!has(switched, FOREIGN));
    }
}

test "OpenRouter gets reasoning_details in place of reasoning_content, and the plain text back when they are withheld" {
    const a = testing.allocator;
    const dialect = dialect_mod.dialectForVendor(.openai, .openrouter, "anthropic/claude-opus-5.6");
    const go = [_]types.ApiMessage{.{ .role = .user, .content = &[_]types.ApiContent{.{ .text = "go" }} }};
    var report = request.SerializationReport{};
    defer report.deinit(a);
    a.free(try openai.serializeOpenAIRequestWithOverridesAndDialectReport(a, "anthropic/claude-opus-5.6", &go, "sys", null, .{}, dialect, &report));
    const details = "[{\"type\":\"reasoning.text\",\"text\":\"hm\",\"signature\":\"SIG\",\"index\":0}]";
    const item = try reasoning_item.wrapReasoningDetails(a, report.request_prefix.?, details);
    defer a.free(item);
    const msgs = [_]types.ApiMessage{
        go[0],
        .{ .role = .assistant, .content = &[_]types.ApiContent{
            .{ .reasoning_item = .{ .model = "anthropic/claude-opus-5.6", .json = item } },
            .{ .thinking = "hm" },
            .{ .tool_use = .{ .id = "c1", .name = "Read", .input = "{}" } },
        } },
        .{ .role = .user, .content = &[_]types.ApiContent{.{ .tool_result = .{ .tool_use_id = "c1", .content = "ok" } }} },
    };
    const same = try openai.serializeOpenAIRequestWithOverridesAndDialect(a, "anthropic/claude-opus-5.6", &msgs, "sys", null, .{}, dialect);
    defer a.free(same);
    try testing.expect(has(same, "{\"role\":\"assistant\",\"content\":\"\",\"reasoning_details\":" ++ details ++ ",\"tool_calls\":["));
    try testing.expect(!has(same, "reasoning_content"));
    const changed = try openai.serializeOpenAIRequestWithOverridesAndDialect(a, "anthropic/claude-opus-5.6", &msgs, "sys2", null, .{}, dialect);
    defer a.free(changed);
    try testing.expect(!has(changed, "reasoning_details"));
    try testing.expect(has(changed, "\"reasoning_content\":\"hm\""));
}

fn anthropicStream(comptime blocks: []const []const u8, comptime stop_reason: []const u8) []const u8 {
    return comptime blk: {
        var out: []const u8 = "data: {\"type\":\"message_start\",\"message\":{\"id\":\"m\",\"role\":\"assistant\",\"usage\":{\"input_tokens\":5,\"output_tokens\":0}}}\n\n";
        for (blocks) |line| out = out ++ "data: " ++ line ++ "\n\n";
        break :blk out ++ "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"" ++ stop_reason ++ "\"},\"usage\":{\"output_tokens\":3}}\n\ndata: {\"type\":\"message_stop\"}\n\n";
    };
}

const STOP = "{\"type\":\"content_block_stop\",\"index\":0}";
const ANTHROPIC_TOOL_TURN = anthropicStream(&.{
    "{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"thinking\",\"thinking\":\"\",\"signature\":\"\"}}",
    "{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"thinking_delta\",\"thinking\":\"plan \\uD83D\"}}",
    "{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"thinking_delta\",\"thinking\":\"\\uDE00\",\"estimated_tokens\":9}}",
    "{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"signature_delta\",\"signature\":\"SIG-1/+=\"}}",
    STOP,
    "{\"type\":\"content_block_start\",\"index\":1,\"content_block\":{\"type\":\"redacted_thinking\",\"data\":\"REDACTED-1\"}}",
    STOP,
    "{\"type\":\"content_block_start\",\"index\":2,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}",
    "{\"type\":\"content_block_delta\",\"index\":2,\"delta\":{\"type\":\"text_delta\",\"text\":\"Check\\u6b63\"}}",
    STOP,
    "{\"type\":\"content_block_start\",\"index\":3,\"content_block\":{\"type\":\"thinking\",\"thinking\":\"\",\"signature\":\"\"}}",
    "{\"type\":\"content_block_delta\",\"index\":3,\"delta\":{\"type\":\"signature_delta\",\"signature\":\"SIG-2\"}}",
    STOP,
    "{\"type\":\"content_block_start\",\"index\":4,\"content_block\":{\"type\":\"tool_use\",\"id\":\"tu_1\",\"name\":\"get_time\",\"input\":{}}}",
    "{\"type\":\"content_block_delta\",\"index\":4,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{}\"}}",
    STOP,
}, "tool_use");
const ANTHROPIC_TOOL_MESSAGE = "{\"role\":\"assistant\",\"content\":[" ++
    "{\"type\":\"thinking\",\"thinking\":\"plan \u{1F600}\",\"signature\":\"SIG-1/+=\"}," ++
    "{\"type\":\"redacted_thinking\",\"data\":\"REDACTED-1\"}," ++
    "{\"type\":\"text\",\"text\":\"Check\u{6b63}\"}," ++
    "{\"type\":\"thinking\",\"thinking\":\"\",\"signature\":\"SIG-2\"}," ++
    "{\"type\":\"tool_use\",\"id\":\"tu_1\",\"name\":\"get_time\",\"input\":{}}]}";
const ANTHROPIC_FINAL_TURN = anthropicStream(&.{
    "{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"thinking\",\"thinking\":\"\",\"signature\":\"\"}}",
    "{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"signature_delta\",\"signature\":\"SIG-3\"}}",
    STOP,
    "{\"type\":\"content_block_start\",\"index\":1,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}",
    "{\"type\":\"content_block_delta\",\"index\":1,\"delta\":{\"type\":\"text_delta\",\"text\":\"it is 42\"}}",
    STOP,
}, "end_turn");

const OPENROUTER_TOOL_TURN =
    "data: {\"choices\":[{\"delta\":{\"role\":\"assistant\",\"content\":\"\",\"reasoning\":\"plan \",\"reasoning_details\":[{\"type\":\"reasoning.text\",\"text\":\"plan \",\"signature\":null,\"index\":0}]}}]}\n\n" ++
    "data: {\"choices\":[{\"delta\":{\"reasoning\":\"it\",\"reasoning_details\":[{\"type\":\"reasoning.text\",\"text\":\"it\",\"index\":0}]}}]}\n\n" ++
    "data: {\"choices\":[{\"delta\":{\"reasoning_details\":[{\"type\":\"reasoning.text\",\"signature\":\"SIG-1\",\"index\":0},{\"type\":\"reasoning.encrypted\",\"data\":\"REDACTED-1\",\"index\":1}]}}]}\n\n" ++
    "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_1\",\"type\":\"function\",\"function\":{\"name\":\"get_time\",\"arguments\":\"{}\"}}]}}]}\n\n" ++
    "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"tool_calls\"}]}\n\n" ++
    "data: [DONE]\n\n";
const OPENROUTER_FINAL_TURN =
    "data: {\"choices\":[{\"delta\":{\"content\":\"it is 42\"}}]}\n\n" ++
    "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" ++
    "data: [DONE]\n\n";
const OPENROUTER_DETAILS = "\"reasoning_details\":[{\"type\":\"reasoning.text\",\"text\":\"plan it\",\"signature\":\"SIG-1\",\"index\":0},{\"type\":\"reasoning.encrypted\",\"data\":\"REDACTED-1\",\"index\":1}]";

const BOUND_ELSEWHERE = "messages.1.content.0: Invalid `signature` in `thinking` block. The block is bound to a different conversation. Remove the block, or set `thinking.block_binding.prefix_mismatch_behavior` to \\\"drop_block\\\".";

fn getTime(ctx: *const cc.tool_context.ToolContext, _: []const u8, _: ?*anyopaque) anyerror![]u8 {
    return ctx.allocator.dupe(u8, "{\"t\":42}");
}

const Session = struct {
    a: std.mem.Allocator,
    dyn: cc.tools_dynamic.DynRegistry,
    conversation: cc.conversation.Conversation,
    failure: ?cc.api_model_error.Detail = null,
    abort_after_refusal: ?*cc.abort.AbortSignal = null,

    fn init(a: std.mem.Allocator) !Session {
        var self = Session{ .a = a, .dyn = .init(a), .conversation = .init(a) };
        errdefer self.deinit();
        try self.dyn.register("get_time", "Get current time", &.{}, getTime, null, false);
        return self;
    }

    fn deinit(self: *Session) void {
        self.conversation.deinit();
        self.dyn.deinit();
    }

    fn run(self: *Session, provider: cc.api_provider.Provider, prompt: []const u8, system: ?[]const u8) !cc.agent_loop.StopReason {
        try self.conversation.appendText(.user, prompt);
        const defs = try cc.tools.toToolDefinitionsFull(self.a, &self.dyn, null);
        defer self.a.free(defs);
        const perm = cc.permission.createContext(.bypass_permissions, self.a);
        var render = cc.writer_backend.WriterBackend.initNull();
        const be = if (self.abort_after_refusal != null)
            cc.ui_backend.UiBackend{ .ctx = @ptrCast(self), .emit = abortOnRefusal, .poll = noUiEvent, .supports_async_wait_notice = false }
        else
            render.backend();
        const result = try cc.agent_loop.run(&self.conversation, provider, defs, &perm, .{
            .model_error_out = &self.failure,
            .abort = self.abort_after_refusal,
            .max_turns = 4,
            .dyn_registry = &self.dyn,
            .system_prompt = system,
            .auto_compact_threshold = std.math.maxInt(usize),
        }, &be, self.a);
        return result.stop_reason;
    }

    fn abortOnRefusal(ctx: *anyopaque, _: cc.session_id.SessionId, event: cc.ui_backend.CoreEvent) void {
        const self: *Session = @ptrCast(@alignCast(ctx));
        if (event == .diag_model_request and std.mem.eql(u8, event.diag_model_request.outcome, "api_error")) self.abort_after_refusal.?.abort(.user_interrupt);
    }

    fn noUiEvent(_: *anyopaque, _: cc.session_id.SessionId) ?cc.ui_event.UiEvent {
        return null;
    }

    fn signedItems(self: *Session) usize {
        var n: usize = 0;
        for (self.conversation.messages.items) |m| for (m.blocks) |b| {
            if (b == .reasoning_item and reasoning_item.wireOf(b.reasoning_item.json).carriesClaudeSignature()) n += 1;
        };
        return n;
    }
};

fn anthropicProvider(a: std.mem.Allocator, model: []const u8, url: []const u8, vendor: ?dialect_mod.Vendor) !cc.api_provider_factory.OwnedProvider {
    return cc.api_provider_factory.makeProviderWithOptions(a, .anthropic, .{ .fixed = "test-key" }, model, url, .chat_completions, .builtin(), .{
        .dialect = if (vendor) |v| .{ .route = v } else .{},
    });
}

fn openRouterProvider(a: std.mem.Allocator, model: []const u8, url: []const u8) !cc.api_provider_factory.OwnedProvider {
    return cc.api_provider_factory.makeProviderWithOptions(a, .openai, .{ .fixed = "test-key" }, model, url, .chat_completions, .builtin(), .{
        .dialect = .{ .route = .openrouter },
    });
}

test "L2 Anthropic: a tool turn's signed, empty and redacted blocks return in their places with the tool result" {
    const a = testing.allocator;
    inline for (.{ .{ CLAUDE, null }, .{ "kimi-k3.1-pro", dialect_mod.Vendor.kimi } }) |case| {
        var server = try harness.MockServer.startCassette(&.{ ANTHROPIC_TOOL_TURN, ANTHROPIC_FINAL_TURN, ANTHROPIC_FINAL_TURN }, 0);
        defer server.stop();
        const url = try server.urlOwned(a);
        defer a.free(url);
        var owned = try anthropicProvider(a, case[0], url, case[1]);
        defer owned.deinit();
        var session = try Session.init(a);
        defer session.deinit();
        try testing.expectEqual(cc.agent_loop.StopReason.end_turn, try session.run(owned.provider(), "what time is it", "sys"));
        try testing.expect(has(server.requestAt(1).?.body(), ANTHROPIC_TOOL_MESSAGE));

        _ = try session.run(owned.provider(), "again", "sys");
        const later = server.requestAt(2).?.body();
        try testing.expect(has(later, ANTHROPIC_TOOL_MESSAGE));
        try testing.expect(has(later, "{\"type\":\"thinking\",\"thinking\":\"\",\"signature\":\"SIG-3\"},{\"type\":\"text\",\"text\":\"it is 42\"}"));
    }
}

fn signedBlock(comptime signature: []const u8) [2][]const u8 {
    return .{ "{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"thinking\",\"thinking\":\"\",\"signature\":\"" ++ signature ++ "\"}}", STOP };
}

fn textBlock(comptime text: []const u8) [3][]const u8 {
    return .{
        "{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}",
        "{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"" ++ text ++ "\"}}",
        STOP,
    };
}

test "L2 Anthropic: a turn with only whitespace between two signed blocks goes back unsigned, its text whole" {
    const a = testing.allocator;
    const first = comptime anthropicStream(&(signedBlock("SIG-1") ++ textBlock("\\n\\n") ++ signedBlock("SIG-2") ++ textBlock("it is 42")), "end_turn");
    var server = try harness.MockServer.startCassette(&.{ first, ANTHROPIC_FINAL_TURN }, 0);
    defer server.stop();
    const url = try server.urlOwned(a);
    defer a.free(url);
    var owned = try anthropicProvider(a, CLAUDE, url, null);
    defer owned.deinit();
    var session = try Session.init(a);
    defer session.deinit();
    for (0..2) |_| try testing.expectEqual(cc.agent_loop.StopReason.end_turn, try session.run(owned.provider(), "what time is it", "sys"));
    const body = server.requestAt(1).?.body();
    try testing.expect(has(body, "{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"\\n\\nit is 42\"}]}"));
    try testing.expect(!has(body, "\"signature\""));
}

test "L2 Anthropic: a changed system prompt keeps Claude's blocks home, and Kimi's still go back" {
    const a = testing.allocator;
    inline for (.{ .{ CLAUDE, null, false }, .{ "kimi-k3.1-pro", dialect_mod.Vendor.kimi, true } }) |case| {
        var server = try harness.MockServer.startCassette(&.{ ANTHROPIC_TOOL_TURN, ANTHROPIC_FINAL_TURN, ANTHROPIC_FINAL_TURN }, 0);
        defer server.stop();
        const url = try server.urlOwned(a);
        defer a.free(url);
        var owned = try anthropicProvider(a, case[0], url, case[1]);
        defer owned.deinit();
        var session = try Session.init(a);
        defer session.deinit();
        _ = try session.run(owned.provider(), "what time is it", "sys");
        _ = try session.run(owned.provider(), "again", "another system prompt");
        const later = server.requestAt(2).?.body();
        try testing.expectEqual(case[2], has(later, "SIG-1/+="));
        try testing.expectEqual(case[2], has(later, "SIG-3"));
        try testing.expectEqual(case[2], has(later, "REDACTED-1"));
        try testing.expect(has(later, "\"id\":\"tu_1\""));
    }
}

test "L2 Anthropic: clearing an old tool result keeps the block before it and withholds the block after it" {
    const a = testing.allocator;
    var server = try harness.MockServer.startCassette(&.{ ANTHROPIC_TOOL_TURN, ANTHROPIC_FINAL_TURN, ANTHROPIC_FINAL_TURN }, 0);
    defer server.stop();
    const url = try server.urlOwned(a);
    defer a.free(url);
    var owned = try anthropicProvider(a, CLAUDE, url, null);
    defer owned.deinit();
    var session = try Session.init(a);
    defer session.deinit();
    _ = try session.run(owned.provider(), "what time is it", "sys");
    session.conversation.lockSnapshot();
    session.conversation.replaceToolResultContentLocked(2, 0, try a.dupe(u8, "[cleared]"));
    session.conversation.unlockSnapshot();
    _ = try session.run(owned.provider(), "again", "sys");
    const later = server.requestAt(2).?.body();
    try testing.expect(has(later, ANTHROPIC_TOOL_MESSAGE));
    try testing.expect(has(later, "[cleared]"));
    try testing.expect(!has(later, "SIG-3"));
}

test "L2 Anthropic: a refused turn hands no signed block on" {
    const a = testing.allocator;
    const refused = comptime anthropicStream(&.{
        "{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"thinking\",\"thinking\":\"\",\"signature\":\"\"}}",
        "{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"signature_delta\",\"signature\":\"SIG-X\"}}",
        STOP,
    }, "refusal");
    var server = try harness.MockServer.startCassette(&.{refused}, 0);
    defer server.stop();
    const url = try server.urlOwned(a);
    defer a.free(url);
    var owned = try anthropicProvider(a, CLAUDE, url, null);
    defer owned.deinit();
    var handle = try owned.provider().sendStream(&[_]types.ApiMessage{.{ .role = .user, .content = &[_]types.ApiContent{.{ .text = "go" }} }}, null, null, null, null, null, "");
    defer handle.deinit();
    while (try handle.next()) |event| if (event == .reasoning_item) {
        a.free(event.reasoning_item);
        return error.RefusedThinkingHandedOn;
    };
    try testing.expectEqual(cc.api_stream.StopReason.refusal, handle.stopReason());
}

test "L2 OpenRouter: streamed reasoning_details return merged and in order with the tool result" {
    const a = testing.allocator;
    inline for (.{ "anthropic/claude-opus-5.6", "google/gemini-3.8-flash" }) |model| {
        var server = try harness.MockServer.startCassette(&.{ OPENROUTER_TOOL_TURN, OPENROUTER_FINAL_TURN }, 0);
        defer server.stop();
        const url = try server.urlOwned(a);
        defer a.free(url);
        var owned = try openRouterProvider(a, model, url);
        defer owned.deinit();
        var session = try Session.init(a);
        defer session.deinit();
        try testing.expectEqual(cc.agent_loop.StopReason.end_turn, try session.run(owned.provider(), "what time is it", "sys"));
        const followup = server.requestAt(1).?.body();
        try testing.expect(has(followup, "{\"role\":\"assistant\",\"content\":\"\"," ++ OPENROUTER_DETAILS ++ ",\"tool_calls\":[{\"id\":\"call_1\""));
        try testing.expect(!has(followup, "reasoning_content"));
        try testing.expectEqualStrings("plan it", session.conversation.messages.items[1].blocks[1].thinking);
    }
}

fn expectRecovered(server: *harness.MockServer, session: *Session, provider: cc.api_provider.Provider, marker: []const u8) !void {
    const epoch = session.conversation.shrink_epoch;
    try testing.expectEqual(cc.agent_loop.StopReason.end_turn, try session.run(provider, "what time is it", "sys"));
    try testing.expectEqual(@as(usize, 3), server.requestCount());
    try testing.expect(has(server.requestAt(1).?.body(), marker));
    const retried = server.requestAt(2).?.body();
    try testing.expect(!has(retried, marker));
    try testing.expect(has(retried, "get_time"));
    try testing.expect(session.conversation.shrink_epoch != epoch);
    for (session.conversation.messages.items[1].blocks) |b| try testing.expect(b != .reasoning_item);
    try testing.expectEqual(cc.agent_loop.StopReason.end_turn, try session.run(provider, "again", "sys"));
    try testing.expectEqual(@as(usize, 4), server.requestCount());
    try testing.expect(!has(server.requestAt(3).?.body(), marker));
}

test "L2 a refused signature is removed from the session and the request sent once more: Anthropic" {
    const a = testing.allocator;
    var server = try harness.MockServer.startCassetteRejecting(&.{ ANTHROPIC_TOOL_TURN, ANTHROPIC_FINAL_TURN, ANTHROPIC_FINAL_TURN }, .{
        .needle = "SIG-1/+=",
        .status_line = "HTTP/1.1 400 Bad Request",
        .body = "{\"type\":\"error\",\"error\":{\"type\":\"invalid_request_error\",\"message\":\"" ++ BOUND_ELSEWHERE ++ "\"}}",
    });
    defer server.stop();
    const url = try server.urlOwned(a);
    defer a.free(url);
    var owned = try anthropicProvider(a, CLAUDE, url, null);
    defer owned.deinit();
    var session = try Session.init(a);
    defer session.deinit();
    try expectRecovered(server, &session, owned.provider(), "SIG-1/+=");
}

test "L2 a refused signature is removed from the session and the request sent once more: OpenRouter, as a status or inside the stream" {
    const a = testing.allocator;
    inline for (.{
        .{ "HTTP/1.1 400 Bad Request", "{\"error\":{\"message\":\"Provider returned error\",\"code\":400,\"metadata\":{\"raw\":\"" ++ BOUND_ELSEWHERE ++ "\",\"provider_name\":\"Anthropic\"}}}" },
        .{ "HTTP/1.1 200 OK", "data: {\"error\":{\"message\":\"" ++ BOUND_ELSEWHERE ++ "\",\"code\":400},\"choices\":[{\"delta\":{\"content\":\"\"},\"finish_reason\":\"error\"}]}\n\n" },
    }) |refusal| {
        var server = try harness.MockServer.startCassetteRejecting(&.{ OPENROUTER_TOOL_TURN, OPENROUTER_FINAL_TURN, OPENROUTER_FINAL_TURN }, .{
            .needle = "SIG-1",
            .status_line = refusal[0],
            .body = refusal[1],
        });
        defer server.stop();
        const url = try server.urlOwned(a);
        defer a.free(url);
        var owned = try openRouterProvider(a, "anthropic/claude-opus-5.6", url);
        defer owned.deinit();
        var session = try Session.init(a);
        defer session.deinit();
        try expectRecovered(server, &session, owned.provider(), "SIG-1");
    }
}

const REFUSED_SIGNATURE = harness.MockServer.RejectRule{
    .needle = "\"signature\":\"SIG-",
    .status_line = "HTTP/1.1 400 Bad Request",
    .body = "{\"type\":\"error\",\"error\":{\"type\":\"invalid_request_error\",\"message\":\"" ++ BOUND_ELSEWHERE ++ "\"}}",
};

fn expectRuns(server: *harness.MockServer, session: *Session, provider: cc.api_provider.Provider, counts: []const usize) !void {
    for (counts) |count| {
        try testing.expectEqual(cc.agent_loop.StopReason.end_turn, try session.run(provider, "what time is it", "sys"));
        try testing.expectEqual(count, server.requestCount());
    }
}

fn carriesSignature(server: *harness.MockServer, index: usize) bool {
    return has(server.requestAt(index).?.body(), REFUSED_SIGNATURE.needle);
}

test "L2 an endpoint that refuses every signature costs two extra requests in all, and another model or endpoint still gets its own" {
    const a = testing.allocator;
    const other = "claude-opus-5-5";
    const answers = [_][]const u8{ANTHROPIC_TOOL_TURN} ++ [_][]const u8{ANTHROPIC_FINAL_TURN} ** 7;
    var server = try harness.MockServer.startCassetteRejecting(&answers, REFUSED_SIGNATURE);
    defer server.stop();
    const url = try server.urlOwned(a);
    defer a.free(url);
    var owned = try anthropicProvider(a, CLAUDE, url, null);
    defer owned.deinit();
    var session = try Session.init(a);
    defer session.deinit();
    try expectRuns(server, &session, owned.provider(), &.{ 3, 5, 6, 7 });
    for ([_]bool{ false, true, false, true, false, false, false }, 0..) |sent, i| try testing.expectEqual(sent, carriesSignature(server, i));
    try testing.expect(session.signedItems() > 0);

    var switched = try anthropicProvider(a, other, url, null);
    defer switched.deinit();
    try expectRuns(server, &session, switched.provider(), &.{ 8, 10 });
    try testing.expect(!carriesSignature(server, 7));
    try testing.expect(carriesSignature(server, 8));
    try testing.expect(!carriesSignature(server, 9));

    try expectRuns(server, &session, owned.provider(), &.{11});
    try testing.expect(!carriesSignature(server, 10));

    var elsewhere = try harness.MockServer.startCassette(&.{ANTHROPIC_FINAL_TURN}, 0);
    defer elsewhere.stop();
    const elsewhere_url = try elsewhere.urlOwned(a);
    defer a.free(elsewhere_url);
    var moved = try anthropicProvider(a, CLAUDE, elsewhere_url, null);
    defer moved.deinit();
    try expectRuns(elsewhere, &session, moved.provider(), &.{1});
    try testing.expect(carriesSignature(elsewhere, 0));
}

test "L2 one refusal does not stop the signatures made after it" {
    const a = testing.allocator;
    var rule = REFUSED_SIGNATURE;
    rule.needle = "SIG-1/+=";
    var server = try harness.MockServer.startCassetteRejecting(&.{ ANTHROPIC_TOOL_TURN, ANTHROPIC_FINAL_TURN, ANTHROPIC_FINAL_TURN, ANTHROPIC_TOOL_TURN, ANTHROPIC_FINAL_TURN, ANTHROPIC_FINAL_TURN }, rule);
    defer server.stop();
    const url = try server.urlOwned(a);
    defer a.free(url);
    var owned = try anthropicProvider(a, CLAUDE, url, null);
    defer owned.deinit();
    var session = try Session.init(a);
    defer session.deinit();
    try expectRuns(server, &session, owned.provider(), &.{ 3, 4, 7, 8 });
    for ([_]usize{ 3, 4, 7 }) |i| try testing.expect(has(server.requestAt(i).?.body(), "\"signature\":\"SIG-3\""));
}

test "L2 OpenRouter: signatures refused inside an accepted stream stop after two as well" {
    const a = testing.allocator;
    const answers = [_][]const u8{ OPENROUTER_TOOL_TURN, OPENROUTER_FINAL_TURN } ** 3;
    var server = try harness.MockServer.startCassetteRejecting(&answers, .{
        .needle = REFUSED_SIGNATURE.needle,
        .status_line = "HTTP/1.1 200 OK",
        .body = "data: {\"error\":{\"message\":\"" ++ BOUND_ELSEWHERE ++ "\",\"code\":400},\"choices\":[{\"delta\":{\"content\":\"\"},\"finish_reason\":\"error\"}]}\n\n",
    });
    defer server.stop();
    const url = try server.urlOwned(a);
    defer a.free(url);
    var owned = try openRouterProvider(a, "anthropic/claude-opus-5.6", url);
    defer owned.deinit();
    var session = try Session.init(a);
    defer session.deinit();
    try expectRuns(server, &session, owned.provider(), &.{ 3, 6, 8 });
    const last = server.requestAt(7).?.body();
    try testing.expect(!has(last, "reasoning_details"));
    try testing.expect(has(last, "\"reasoning_content\":\"plan it\""));
}

test "L2 a refusal that comes back without any signed block ends the run instead of looping" {
    const a = testing.allocator;
    var server = try harness.MockServer.startCassetteRejecting(&.{ ANTHROPIC_TOOL_TURN, ANTHROPIC_FINAL_TURN }, .{
        .needle = "tool_result",
        .status_line = "HTTP/1.1 400 Bad Request",
        .body = "{\"type\":\"error\",\"error\":{\"type\":\"invalid_request_error\",\"message\":\"" ++ BOUND_ELSEWHERE ++ "\"}}",
    });
    defer server.stop();
    const url = try server.urlOwned(a);
    defer a.free(url);
    var owned = try anthropicProvider(a, CLAUDE, url, null);
    defer owned.deinit();
    var session = try Session.init(a);
    defer session.deinit();
    try testing.expectEqual(cc.agent_loop.StopReason.api_error, try session.run(owned.provider(), "what time is it", "sys"));
    try testing.expectEqual(@as(usize, 3), server.requestCount());
    try testing.expectEqual(@as(usize, 0), session.signedItems());
}

test "L2 a signed block survives the transcript byte for byte and is sent by the resumed session" {
    const a = testing.allocator;
    var home_buf: [512]u8 = undefined;
    const home = cc.util_fs.testing.perPidDir(&home_buf, "cc-zig-signed-thinking");
    _ = @import("platform").fs.mkdir(home.ptr, 0o755);
    defer cc.util_fs.testing.rmrfBestEffort(home);
    var server = try harness.MockServer.startCassette(&.{ ANTHROPIC_TOOL_TURN, ANTHROPIC_FINAL_TURN, ANTHROPIC_FINAL_TURN }, 0);
    defer server.stop();
    const url = try server.urlOwned(a);
    defer a.free(url);
    var owned = try anthropicProvider(a, CLAUDE, url, null);
    defer owned.deinit();
    var session = try Session.init(a);
    defer session.deinit();
    _ = try session.run(owned.provider(), "what time is it", "sys");

    var writer = try cc.transcript.Writer.init(a, "/some/cwd", .{ .path = home }, CLAUDE, cc.transcript.genSessionId());
    const dir = try a.dupe(u8, writer.dir);
    defer a.free(dir);
    writer.flush(&session.conversation);
    writer.deinit();

    var resumed = try Session.init(a);
    defer resumed.deinit();
    try cc.transcript.loadTranscript(&resumed.conversation, dir, a);
    try testing.expectEqual(@as(usize, 2), resumed.signedItems());
    _ = try resumed.run(owned.provider(), "again", "sys");
    const body = server.requestAt(2).?.body();
    try testing.expect(has(body, ANTHROPIC_TOOL_MESSAGE));
    try testing.expect(has(body, "SIG-3"));
}

const STRANGE_REFUSAL = "{\"error\":{\"type\":\"invalid_request_error\",\"message\":\"reasoning replay verification failed\"}}";
const STRANGE_RULE = harness.MockServer.RejectRule{
    .needle = REFUSED_SIGNATURE.needle,
    .status_line = "HTTP/1.1 400 Bad Request",
    .body = STRANGE_REFUSAL,
};
const OK_LINE = "HTTP/1.1 200 OK";
const BAD_REQUEST_LINE = "HTTP/1.1 400 Bad Request";

fn expectFirstFailure(session: *Session) !void {
    const view = session.failure.?.view();
    try testing.expectEqualStrings("reasoning replay verification failed", view.message);
    try testing.expectEqual(@as(?u16, 400), view.http_status);
    try testing.expectEqualStrings("invalid_request", @tagName(view.category));
    var summary: [cc.api_last_error.SUMMARY_BUF_LEN]u8 = undefined;
    try testing.expect(has(cc.api_last_error.take(&summary).?, "reasoning replay verification failed"));
}

test "L2 a refusal in words nobody listed: one request without signatures, and the session keeps none once it is accepted" {
    const a = testing.allocator;
    inline for (.{
        .{ CLAUDE, null },
        .{ "kimi-k3.1-pro", dialect_mod.Vendor.kimi },
        .{ "claude-sonnet-4-6", dialect_mod.Vendor.metask },
        .{ "DeepSeek-V4.1-Flash-1017", dialect_mod.Vendor.metask },
        .{ "GLM-5.3-Flash-Nice", dialect_mod.Vendor.metask },
        .{ "kimi-k3.1-pro", dialect_mod.Vendor.metask },
    }) |case| {
        const answers = [_][]const u8{ANTHROPIC_TOOL_TURN} ++ [_][]const u8{ANTHROPIC_FINAL_TURN} ** 4;
        var server = try harness.MockServer.startCassetteRejecting(&answers, STRANGE_RULE);
        defer server.stop();
        const url = try server.urlOwned(a);
        defer a.free(url);
        var owned = try anthropicProvider(a, case[0], url, case[1]);
        defer owned.deinit();
        var session = try Session.init(a);
        defer session.deinit();
        const epoch = session.conversation.shrink_epoch;
        try expectRuns(server, &session, owned.provider(), &.{3});
        try testing.expect(session.conversation.shrink_epoch != epoch);
        for (session.conversation.messages.items[1].blocks) |b| try testing.expect(b != .reasoning_item);
        try testing.expectEqual(@as(usize, 1), session.signedItems());
        try expectRuns(server, &session, owned.provider(), &.{ 5, 6, 7 });
        for ([_]bool{ false, true, false, true, false, false, false }, 0..) |sent, i| try testing.expectEqual(sent, carriesSignature(server, i));
        try testing.expect(session.failure == null);
    }
}

const LEAKED_CALL_TURN = anthropicStream(&.{
    "{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"thinking\",\"thinking\":\"\",\"signature\":\"\"}}",
    "{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"thinking_delta\",\"thinking\":\"Check the time.</think>\\n\\n<｜DSML｜ calls>\\n<｜DSML｜ invoke name=\\\"get_time\\\">\\n</｜DSML｜ invoke>\\n</｜DSML｜ calls>\"}}",
    "{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"signature_delta\",\"signature\":\"SIG-LEAK\"}}",
    STOP,
}, "end_turn");

test "L2 a tool call recovered from the reasoning stays in the session when a later refusal in words nobody listed removes the signatures" {
    const a = testing.allocator;
    var server = try harness.MockServer.startCassetteRejecting(&.{ LEAKED_CALL_TURN, ANTHROPIC_FINAL_TURN, ANTHROPIC_FINAL_TURN, ANTHROPIC_FINAL_TURN }, STRANGE_RULE);
    defer server.stop();
    const url = try server.urlOwned(a);
    defer a.free(url);
    var owned = try anthropicProvider(a, "DeepSeek-V4.1-Flash-1017", url, dialect_mod.Vendor.metask);
    defer owned.deinit();
    var session = try Session.init(a);
    defer session.deinit();

    try expectRuns(server, &session, owned.provider(), &.{2});
    const recovered = session.conversation.messages.items[1].blocks;
    var call_id: ?[]const u8 = null;
    for (recovered) |b| {
        try testing.expect(b != .reasoning_item);
        if (b == .tool_use) {
            try testing.expectEqualStrings("get_time", b.tool_use.name);
            call_id = b.tool_use.id;
        }
    }
    const id = call_id orelse return error.TestExpectedRecoveredCall;
    const use_marker = try std.fmt.allocPrint(a, "\"type\":\"tool_use\",\"id\":\"{s}\"", .{id});
    defer a.free(use_marker);
    const result_marker = try std.fmt.allocPrint(a, "\"tool_use_id\":\"{s}\"", .{id});
    defer a.free(result_marker);
    const after_tool = server.requestAt(1).?.body();
    try testing.expect(!carriesSignature(server, 1));
    try testing.expect(!has(after_tool, "DSML"));
    try testing.expect(has(after_tool, use_marker));
    try testing.expect(has(after_tool, result_marker));

    try expectRuns(server, &session, owned.provider(), &.{4});
    try testing.expect(carriesSignature(server, 2));
    try testing.expect(!carriesSignature(server, 3));
    const resent = server.requestAt(3).?.body();
    try testing.expect(has(resent, use_marker));
    try testing.expect(has(resent, result_marker));
    var still_there = false;
    for (session.conversation.messages.items[1].blocks) |b| {
        if (b == .tool_use and std.mem.eql(u8, b.tool_use.id, id)) still_there = true;
    }
    try testing.expect(still_there);
    try testing.expect(session.failure == null);
}

test "L2 a 400 that is not about signatures: they stay, the first failure is reported, and the next message asks once more only" {
    const a = testing.allocator;
    const cut = "data: {\"type\":\"message_start\",\"message\":{\"id\":\"m\",\"role\":\"assistant\",\"usage\":{\"input_tokens\":5,\"output_tokens\":0}}}\n\n";
    inline for (.{
        .{ BAD_REQUEST_LINE, "{\"error\":{\"type\":\"invalid_request_error\",\"message\":\"the assistant message must start with a thinking block\"}}" },
        .{ BAD_REQUEST_LINE, "{\"error\":{\"type\":\"invalid_request_error\",\"message\":\"" ++ BOUND_ELSEWHERE ++ "\"}}" },
        .{ BAD_REQUEST_LINE, "{\"error\":{\"type\":\"invalid_request_error\",\"message\":\"prompt is too long: 250000 tokens > 200000 maximum\"}}" },
        .{ "HTTP/1.1 429 Too Many Requests", "{\"error\":{\"type\":\"rate_limit_error\",\"message\":\"slow down\"}}" },
        .{ "HTTP/1.1 503 Service Unavailable", "{\"error\":{\"type\":\"overloaded_error\",\"message\":\"busy\"}}" },
        .{ OK_LINE, "data: {\"type\":\"error\",\"error\":{\"type\":\"overloaded_error\",\"message\":\"busy\"}}\n\n" },
        .{ OK_LINE, cut },
    }) |second| {
        var server = try harness.MockServer.startHttpCassette(
            &.{ ANTHROPIC_TOOL_TURN, STRANGE_REFUSAL, second[1], STRANGE_REFUSAL, second[1], ANTHROPIC_FINAL_TURN },
            &.{ OK_LINE, BAD_REQUEST_LINE, second[0], BAD_REQUEST_LINE, second[0], OK_LINE },
        );
        defer server.stop();
        const url = try server.urlOwned(a);
        defer a.free(url);
        var owned = try anthropicProvider(a, CLAUDE, url, null);
        defer owned.deinit();
        var session = try Session.init(a);
        defer session.deinit();
        const epoch = session.conversation.shrink_epoch;
        for ([_]usize{ 3, 5 }) |count| {
            try testing.expectEqual(cc.agent_loop.StopReason.api_error, try session.run(owned.provider(), "what time is it", "sys"));
            try testing.expectEqual(count, server.requestCount());
            try testing.expect(carriesSignature(server, count - 2));
            try testing.expect(!carriesSignature(server, count - 1));
            try testing.expectEqual(@as(usize, 1), session.signedItems());
            try expectFirstFailure(&session);
        }
        try testing.expectEqual(epoch, session.conversation.shrink_epoch);
        try testing.expectEqual(cc.agent_loop.StopReason.end_turn, try session.run(owned.provider(), "again", "sys"));
        try testing.expectEqual(@as(usize, 6), server.requestCount());
        try testing.expect(carriesSignature(server, 5));
    }
}

test "L2 a 400 with a cause of its own, or to a request that carried no signature, is not sent again" {
    const a = testing.allocator;
    inline for (.{
        "{\"error\":{\"type\":\"invalid_request_error\",\"message\":\"max_tokens: 999999 > 128000, which is the maximum\"}}",
        "{\"error\":{\"type\":\"invalid_request_error\",\"message\":\"Your credit balance is too low\"}}",
        "{\"error\":{\"type\":\"authentication_error\",\"message\":\"no\"}}",
        "{\"error\":{\"code\":\"model_not_found\",\"message\":\"no\"}}",
    }) |known| {
        var server = try harness.MockServer.startHttpCassette(&.{ ANTHROPIC_TOOL_TURN, known }, &.{ OK_LINE, BAD_REQUEST_LINE });
        defer server.stop();
        const url = try server.urlOwned(a);
        defer a.free(url);
        var owned = try anthropicProvider(a, CLAUDE, url, null);
        defer owned.deinit();
        var session = try Session.init(a);
        defer session.deinit();
        try testing.expectEqual(cc.agent_loop.StopReason.api_error, try session.run(owned.provider(), "what time is it", "sys"));
        try testing.expectEqual(@as(usize, 2), server.requestCount());
        try testing.expectEqual(@as(usize, 1), session.signedItems());
    }
    var server = try harness.MockServer.startWithStatus(STRANGE_REFUSAL, 0, BAD_REQUEST_LINE);
    defer server.stop();
    const url = try server.urlOwned(a);
    defer a.free(url);
    var owned = try anthropicProvider(a, CLAUDE, url, null);
    defer owned.deinit();
    var session = try Session.init(a);
    defer session.deinit();
    try testing.expectEqual(cc.agent_loop.StopReason.api_error, try session.run(owned.provider(), "what time is it", "sys"));
    try testing.expectEqual(@as(usize, 1), server.requestCount());
}

test "L2 a cancel before the request without signatures is a cancel, and the signatures stay" {
    const a = testing.allocator;
    var server = try harness.MockServer.startHttpCassette(&.{ ANTHROPIC_TOOL_TURN, STRANGE_REFUSAL, ANTHROPIC_FINAL_TURN }, &.{ OK_LINE, BAD_REQUEST_LINE, OK_LINE });
    defer server.stop();
    const url = try server.urlOwned(a);
    defer a.free(url);
    var owned = try anthropicProvider(a, CLAUDE, url, null);
    defer owned.deinit();
    var session = try Session.init(a);
    defer session.deinit();
    var signal = cc.abort.AbortSignal.init();
    session.abort_after_refusal = &signal;
    try testing.expectEqual(cc.agent_loop.StopReason.aborted, try session.run(owned.provider(), "what time is it", "sys"));
    try testing.expectEqual(@as(usize, 2), server.requestCount());
    try testing.expectEqual(@as(usize, 1), session.signedItems());
}

test "L2 a stream that breaks after the request without signatures was accepted takes the ordinary re-issue, without them" {
    const a = testing.allocator;
    const broken = "data: {\"type\":\"message_start\",\"message\":{\"id\":\"m\",\"role\":\"assistant\",\"usage\":{\"input_tokens\":5,\"output_tokens\":0}}}\n\n" ++
        "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"it \"}}\n\n";
    var server = try harness.MockServer.startHttpCassette(&.{ ANTHROPIC_TOOL_TURN, STRANGE_REFUSAL, broken, ANTHROPIC_FINAL_TURN }, &.{ OK_LINE, BAD_REQUEST_LINE, OK_LINE, OK_LINE });
    defer server.stop();
    const url = try server.urlOwned(a);
    defer a.free(url);
    var owned = try anthropicProvider(a, CLAUDE, url, null);
    defer owned.deinit();
    var session = try Session.init(a);
    defer session.deinit();
    try expectRuns(server, &session, owned.provider(), &.{4});
    try testing.expect(!carriesSignature(server, 3));
    for (session.conversation.messages.items[1].blocks) |b| try testing.expect(b != .reasoning_item);
}

test "L2 a resumed session refused on its first request recovers, and its transcript no longer holds the signatures" {
    const a = testing.allocator;
    var home_buf: [512]u8 = undefined;
    const home = cc.util_fs.testing.perPidDir(&home_buf, "cc-zig-strange-refusal");
    _ = @import("platform").fs.mkdir(home.ptr, 0o755);
    defer cc.util_fs.testing.rmrfBestEffort(home);
    var writer = try cc.transcript.Writer.init(a, "/some/cwd", .{ .path = home }, CLAUDE, cc.transcript.genSessionId());
    const dir = try a.dupe(u8, writer.dir);
    defer a.free(dir);
    {
        defer writer.deinit();
        var server = try harness.MockServer.startCassette(&.{ ANTHROPIC_TOOL_TURN, ANTHROPIC_FINAL_TURN }, 0);
        defer server.stop();
        const url = try server.urlOwned(a);
        defer a.free(url);
        var owned = try anthropicProvider(a, CLAUDE, url, null);
        defer owned.deinit();
        var session = try Session.init(a);
        defer session.deinit();
        try expectRuns(server, &session, owned.provider(), &.{2});
        writer.flush(&session.conversation);
    }
    {
        var resumed = try Session.init(a);
        defer resumed.deinit();
        try cc.transcript.loadTranscript(&resumed.conversation, dir, a);
        try testing.expectEqual(@as(usize, 2), resumed.signedItems());
        var server = try harness.MockServer.startCassetteRejecting(&.{ ANTHROPIC_FINAL_TURN, ANTHROPIC_FINAL_TURN }, STRANGE_RULE);
        defer server.stop();
        const url = try server.urlOwned(a);
        defer a.free(url);
        var owned = try anthropicProvider(a, CLAUDE, url, null);
        defer owned.deinit();
        var again = try cc.transcript.Writer.openExisting(a, try a.dupe(u8, dir), CLAUDE, resumed.conversation.messages.items.len);
        defer again.deinit();
        try expectRuns(server, &resumed, owned.provider(), &.{2});
        try testing.expect(carriesSignature(server, 0));
        try testing.expect(!carriesSignature(server, 1));
        again.flush(&resumed.conversation);
    }
    var reloaded = try Session.init(a);
    defer reloaded.deinit();
    try cc.transcript.loadTranscript(&reloaded.conversation, dir, a);
    try testing.expectEqual(@as(usize, 6), reloaded.conversation.messages.items.len);
    try testing.expectEqual(@as(usize, 1), reloaded.signedItems());
    try testing.expect(reloaded.conversation.messages.items[5].blocks[0] == .reasoning_item);
}

test "L2 OpenRouter: a refusal in words nobody listed is recovered too, as a status or inside the stream" {
    const a = testing.allocator;
    inline for (.{
        .{ BAD_REQUEST_LINE, "{\"error\":{\"message\":\"Provider returned error\",\"code\":400,\"metadata\":{\"raw\":\"reasoning replay verification failed\"}}}" },
        .{ OK_LINE, "data: {\"error\":{\"message\":\"reasoning replay verification failed\",\"code\":400},\"choices\":[{\"delta\":{\"content\":\"\"},\"finish_reason\":\"error\"}]}\n\n" },
    }) |refusal| inline for (.{ "anthropic/claude-opus-5.6", "google/gemini-3.8-flash", "openai/gpt-6-astra" }) |model| {
        var server = try harness.MockServer.startCassetteRejecting(&.{ OPENROUTER_TOOL_TURN, OPENROUTER_FINAL_TURN, OPENROUTER_FINAL_TURN }, .{
            .needle = "SIG-1",
            .status_line = refusal[0],
            .body = refusal[1],
        });
        defer server.stop();
        const url = try server.urlOwned(a);
        defer a.free(url);
        var owned = try openRouterProvider(a, model, url);
        defer owned.deinit();
        var session = try Session.init(a);
        defer session.deinit();
        try expectRecovered(server, &session, owned.provider(), "SIG-1");
    };
}

const RESPONSES_TOOL_TURN =
    "data: {\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"reasoning\",\"id\":\"rs_1\",\"summary\":[],\"encrypted_content\":\"OPAQUE-1\"}}\n\n" ++
    "data: {\"type\":\"response.output_item.added\",\"output_index\":1,\"item\":{\"type\":\"function_call\",\"id\":\"fc_1\",\"call_id\":\"call_1\",\"name\":\"get_time\",\"arguments\":\"\"}}\n\n" ++
    "data: {\"type\":\"response.function_call_arguments.done\",\"item_id\":\"fc_1\",\"output_index\":1,\"arguments\":\"{}\"}\n\n" ++
    "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"r1\",\"status\":\"completed\",\"output\":[],\"usage\":{\"input_tokens\":12,\"output_tokens\":3}}}\n\n";
const RESPONSES_FINAL_TURN =
    "data: {\"type\":\"response.output_text.delta\",\"output_index\":0,\"delta\":\"it is 42\"}\n\n" ++
    "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"r2\",\"status\":\"completed\",\"output\":[],\"usage\":{\"input_tokens\":12,\"output_tokens\":3}}}\n\n";

test "L2 OpenAI Responses: refused encrypted reasoning is recovered the same way, and an endpoint that keeps refusing stops getting it" {
    const a = testing.allocator;
    const answers = [_][]const u8{ RESPONSES_TOOL_TURN, RESPONSES_FINAL_TURN } ** 3;
    var server = try harness.MockServer.startCassetteRejecting(&answers, .{
        .needle = "OPAQUE-1",
        .status_line = BAD_REQUEST_LINE,
        .body = "{\"error\":{\"message\":\"The encrypted content for item rs_1 could not be verified.\",\"type\":\"invalid_request_error\",\"param\":null,\"code\":\"invalid_encrypted_content\"}}",
    });
    defer server.stop();
    const url = try server.urlOwned(a);
    defer a.free(url);
    var owned = try cc.api_provider_factory.makeProviderWithOptions(a, .openai, .{ .fixed = "test-key" }, "gpt-5.2", url, .responses, .builtin(), .{});
    defer owned.deinit();
    var session = try Session.init(a);
    defer session.deinit();
    try expectRuns(server, &session, owned.provider(), &.{ 3, 6, 8 });
    for ([_]bool{ false, true, false, false, true, false, false, false }, 0..) |sent, i|
        try testing.expectEqual(sent, has(server.requestAt(i).?.body(), "OPAQUE-1"));
    try testing.expect(has(server.requestAt(2).?.body(), "\"call_id\":\"call_1\""));
}
