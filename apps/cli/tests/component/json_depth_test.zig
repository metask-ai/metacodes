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

const EXPECTED_OMITTED_ARGS = "{\"_omitted\":\"Original tool arguments were omitted because they exceeded the maximum JSON nesting depth (100 levels).\"}";
const EXPECTED_ARGS_TOO_DEEP_ERROR = "{\"error\":{\"code\":\"invalid_args\",\"category\":\"user_error\",\"detail\":\"the arguments nest arrays and objects more than 100 levels deep; send the call again with a flatter JSON object\",\"recoverable\":true}}";

const WireProtocol = enum {
    anthropic_messages,
    openai_chat,
    openai_responses,
    gemini_generate_content,
    bedrock_converse,
};

const ALL_WIRE_PROTOCOLS = [_]WireProtocol{
    .anthropic_messages,
    .openai_chat,
    .openai_responses,
    .gemini_generate_content,
    .bedrock_converse,
};

fn originOfMockUrl(url: []const u8) []const u8 {
    return url[0 .. url.len - "/v1/messages".len];
}

fn wireEndpoint(a: std.mem.Allocator, proto: WireProtocol, mock_url: []const u8) ![]u8 {
    const base = originOfMockUrl(mock_url);
    return switch (proto) {
        .anthropic_messages => a.dupe(u8, mock_url),
        .openai_chat => std.fmt.allocPrint(a, "{s}/v1/chat/completions", .{base}),
        .openai_responses => std.fmt.allocPrint(a, "{s}/v1/responses", .{base}),
        .gemini_generate_content, .bedrock_converse => a.dupe(u8, base),
    };
}

fn wireModel(proto: WireProtocol) []const u8 {
    return switch (proto) {
        .anthropic_messages => "claude-sonnet-4-6",
        .openai_chat, .openai_responses => "gpt-5",
        .gemini_generate_content => "gemini-2.5-pro",
        .bedrock_converse => "us.anthropic.claude-sonnet-4-6",
    };
}

fn encodeBedrockEvents(a: std.mem.Allocator, events: []const [2][]const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    for (events) |ev| {
        const frame = try core.api_aws_event_stream.encodeEvent(a, ev[0], ev[1]);
        defer a.free(frame);
        try out.appendSlice(a, frame);
    }
    return out.toOwnedSlice(a);
}

fn wireToolCallResponse(a: std.mem.Allocator, proto: WireProtocol, id: []const u8, name: []const u8, input: []const u8) ![]u8 {
    const quoted = try std.json.Stringify.valueAlloc(a, input, .{});
    defer a.free(quoted);
    return switch (proto) {
        .anthropic_messages => toolUseSse(a, id, name, input),
        .openai_chat => std.mem.concat(a, u8, &.{
            "data: {\"id\":\"chatcmpl_1\",\"object\":\"chat.completion.chunk\",\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"",
            id,
            "\",\"type\":\"function\",\"function\":{\"name\":\"",
            name,
            "\",\"arguments\":",
            quoted,
            "}}]},\"finish_reason\":null}]}\n\n",
            "data: {\"id\":\"chatcmpl_1\",\"object\":\"chat.completion.chunk\",\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"tool_calls\"}]}\n\n",
            "data: [DONE]\n\n",
        }),
        .openai_responses => std.mem.concat(a, u8, &.{
            "event: response.created\n",
            "data: {\"type\":\"response.created\",\"response\":{\"id\":\"resp_1\"}}\n\n",
            "event: response.output_item.added\n",
            "data: {\"type\":\"response.output_item.added\",\"output_index\":0,\"item\":{\"type\":\"function_call\",\"id\":\"fc_1\",\"call_id\":\"",
            id,
            "\",\"name\":\"",
            name,
            "\",\"arguments\":\"\"}}\n\n",
            "event: response.function_call_arguments.delta\n",
            "data: {\"type\":\"response.function_call_arguments.delta\",\"item_id\":\"fc_1\",\"output_index\":0,\"delta\":",
            quoted,
            "}\n\n",
            "event: response.function_call_arguments.done\n",
            "data: {\"type\":\"response.function_call_arguments.done\",\"item_id\":\"fc_1\",\"output_index\":0,\"arguments\":",
            quoted,
            "}\n\n",
            "event: response.completed\n",
            "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"resp_1\",\"status\":\"completed\",\"usage\":{\"input_tokens\":1,\"input_tokens_details\":{\"cached_tokens\":0},\"output_tokens\":1}}}\n\n",
        }),
        .gemini_generate_content => std.mem.concat(a, u8, &.{
            "data: {\"candidates\":[{\"content\":{\"parts\":[{\"functionCall\":{\"name\":\"",
            name,
            "\",\"args\":",
            input,
            "}}]}}]}\n\n",
            "data: {\"candidates\":[{\"finishReason\":\"STOP\"}],\"usageMetadata\":{\"candidatesTokenCount\":1}}\n\n",
        }),
        .bedrock_converse => blk: {
            const start_json = try std.fmt.allocPrint(a, "{{\"contentBlockIndex\":0,\"start\":{{\"toolUse\":{{\"toolUseId\":\"{s}\",\"name\":\"{s}\"}}}}}}", .{ id, name });
            defer a.free(start_json);
            const delta_json = try std.mem.concat(a, u8, &.{ "{\"contentBlockIndex\":0,\"delta\":{\"toolUse\":{\"input\":", quoted, "}}}" });
            defer a.free(delta_json);
            break :blk try encodeBedrockEvents(a, &.{
                .{ "messageStart", "{\"role\":\"assistant\"}" },
                .{ "contentBlockStart", start_json },
                .{ "contentBlockDelta", delta_json },
                .{ "contentBlockStop", "{\"contentBlockIndex\":0}" },
                .{ "messageStop", "{\"stopReason\":\"tool_use\"}" },
                .{ "metadata", "{\"usage\":{\"inputTokens\":1,\"outputTokens\":1}}" },
            });
        },
    };
}

fn wireFinalResponse(a: std.mem.Allocator, proto: WireProtocol) ![]u8 {
    return switch (proto) {
        .anthropic_messages => a.dupe(u8, FINAL_SSE),
        .openai_chat => a.dupe(
            u8,
            "data: {\"id\":\"chatcmpl_2\",\"object\":\"chat.completion.chunk\",\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"content\":\"done\"},\"finish_reason\":null}]}\n\n" ++
                "data: {\"id\":\"chatcmpl_2\",\"object\":\"chat.completion.chunk\",\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" ++
                "data: [DONE]\n\n",
        ),
        .openai_responses => a.dupe(
            u8,
            "event: response.created\n" ++
                "data: {\"type\":\"response.created\",\"response\":{\"id\":\"resp_2\"}}\n\n" ++
                "event: response.output_text.delta\n" ++
                "data: {\"type\":\"response.output_text.delta\",\"item_id\":\"msg_2\",\"output_index\":0,\"delta\":\"done\"}\n\n" ++
                "event: response.completed\n" ++
                "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"resp_2\",\"status\":\"completed\",\"usage\":{\"input_tokens\":1,\"input_tokens_details\":{\"cached_tokens\":0},\"output_tokens\":1}}}\n\n",
        ),
        .gemini_generate_content => a.dupe(
            u8,
            "data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"done\"}]},\"finishReason\":\"STOP\"}],\"usageMetadata\":{\"candidatesTokenCount\":1}}\n\n",
        ),
        .bedrock_converse => encodeBedrockEvents(a, &.{
            .{ "messageStart", "{\"role\":\"assistant\"}" },
            .{ "contentBlockDelta", "{\"contentBlockIndex\":0,\"delta\":{\"text\":\"done\"}}" },
            .{ "contentBlockStop", "{\"contentBlockIndex\":0}" },
            .{ "messageStop", "{\"stopReason\":\"end_turn\"}" },
            .{ "metadata", "{\"usage\":{\"inputTokens\":1,\"outputTokens\":1}}" },
        }),
    };
}

fn setupFixtureForProtocol(fx: *Fixture, files: []const File, proto: WireProtocol, mock_url: []const u8, mode: [*:0]const u8) !void {
    const a = std.testing.allocator;
    fx.tmp = std.testing.tmpDir(.{});
    errdefer fx.tmp.cleanup();
    fx.arena = std.heap.ArenaAllocator.init(a);
    errdefer fx.arena.deinit();
    const allocator = fx.arena.allocator();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const len = try fx.tmp.dir.realPath(std.testing.io, &root_buffer);
    fx.home = try allocator.dupe(u8, root_buffer[0..len]);
    try fx.tmp.dir.createDirPath(std.testing.io, ".metacodes");
    for (files) |file| {
        if (std.fs.path.dirname(file.path)) |dir| try fx.tmp.dir.createDirPath(std.testing.io, dir);
        try fx.tmp.dir.writeFile(std.testing.io, .{ .sub_path = file.path, .data = file.data });
    }
    fx.guards = .{
        try EnvGuard.set("HOME", (try allocator.dupeZ(u8, fx.home)).ptr),
        try EnvGuard.set("METACODES_NO_PROBE", "1"),
        try EnvGuard.set("METACODES_KG_AUTOSTART", "0"),
        try EnvGuard.set("CODEX_HOME", null),
    };
    errdefer for (&fx.guards) |*guard| guard.restore();
    const endpoint = try wireEndpoint(allocator, proto, mock_url);
    const argv = [_][*:0]const u8{ "metacodes", "--permission", mode };
    var config = cli_args.parse(&argv, allocator);
    try std.testing.expect(config.parse_error == null);
    config.provider_kind = switch (proto) {
        .anthropic_messages => .anthropic,
        .openai_chat, .openai_responses => .openai,
        .gemini_generate_content => .gemini,
        .bedrock_converse => .bedrock,
    };
    if (proto == .openai_responses) config.openai_protocol = .responses;
    if (proto == .openai_chat) config.openai_protocol = .chat_completions;
    config.base_url = endpoint;
    config.model = wireModel(proto);
    config.model_explicit = true;
    fx.io_rt = @import("platform").signal.threadedIo(allocator, .{});
    errdefer fx.io_rt.deinit();
    fx.app = try App.init(a, fx.io_rt.io(), config, "test-key");
}

fn expectSanitizedWireCall(a: std.mem.Allocator, proto: WireProtocol, body: []const u8, expected_id: ?[]const u8, expected_name: []const u8) !void {
    try std.testing.expect(!json_depth.exceeds(body, json_depth.max_depth));
    try std.testing.expect(std.mem.indexOf(u8, body, "[[[[[") == null);
    const quoted_omitted = try std.json.Stringify.valueAlloc(a, EXPECTED_OMITTED_ARGS, .{});
    defer a.free(quoted_omitted);
    switch (proto) {
        .anthropic_messages => {
            const call = try std.fmt.allocPrint(a, "{{\"type\":\"tool_use\",\"id\":\"{s}\",\"name\":\"{s}\",\"input\":{s}}}", .{ expected_id.?, expected_name, EXPECTED_OMITTED_ARGS });
            defer a.free(call);
            try expectContains(body, call);
            const res = try std.fmt.allocPrint(a, "\"type\":\"tool_result\",\"tool_use_id\":\"{s}\"", .{expected_id.?});
            defer a.free(res);
            try expectContains(body, res);
        },
        .openai_chat => {
            const call = try std.fmt.allocPrint(a, "{{\"id\":\"{s}\",\"type\":\"function\",\"function\":{{\"name\":\"{s}\",\"arguments\":{s}}}}}", .{ expected_id.?, expected_name, quoted_omitted });
            defer a.free(call);
            try expectContains(body, call);
            const res = try std.fmt.allocPrint(a, "\"role\":\"tool\",\"tool_call_id\":\"{s}\"", .{expected_id.?});
            defer a.free(res);
            try expectContains(body, res);
        },
        .openai_responses => {
            const call = try std.fmt.allocPrint(a, "{{\"type\":\"function_call\",\"call_id\":\"{s}\",\"name\":\"{s}\",\"arguments\":{s}}}", .{ expected_id.?, expected_name, quoted_omitted });
            defer a.free(call);
            try expectContains(body, call);
            const res = try std.fmt.allocPrint(a, "\"type\":\"function_call_output\",\"call_id\":\"{s}\"", .{expected_id.?});
            defer a.free(res);
            try expectContains(body, res);
        },
        .gemini_generate_content => {
            const call = try std.fmt.allocPrint(a, "{{\"functionCall\":{{\"name\":\"{s}\",\"args\":{s}}}}}", .{ expected_name, EXPECTED_OMITTED_ARGS });
            defer a.free(call);
            try expectContains(body, call);
            const res = try std.fmt.allocPrint(a, "{{\"functionResponse\":{{\"name\":\"{s}\",\"response\":{{\"result\":", .{expected_name});
            defer a.free(res);
            try expectContains(body, res);
        },
        .bedrock_converse => {
            const call = try std.fmt.allocPrint(a, "{{\"toolUse\":{{\"toolUseId\":\"{s}\",\"name\":\"{s}\",\"input\":{s}}}}}", .{ expected_id.?, expected_name, EXPECTED_OMITTED_ARGS });
            defer a.free(call);
            try expectContains(body, call);
            const res = try std.fmt.allocPrint(a, "{{\"toolResult\":{{\"toolUseId\":\"{s}\"", .{expected_id.?});
            defer a.free(res);
            try expectContains(body, res);
        },
    }
}

test "L2: a Bash call whose arguments nest 300 levels deep gets a tool error and the run goes on across all 5 protocols" {
    const a = std.testing.allocator;
    const deep = try json_depth.nested(a, "{\"command\":\"true\",\"x\":", 300, "}");
    defer a.free(deep);

    for (ALL_WIRE_PROTOCOLS) |proto| {
        const call = try wireToolCallResponse(a, proto, "tu_deep", "Bash", deep);
        defer a.free(call);
        const final = try wireFinalResponse(a, proto);
        defer a.free(final);
        const bodies = [_][]const u8{ call, final };
        var server = try harness.MockServer.startCassette(&bodies, 0);
        defer server.stop();
        const url = try server.urlOwned(a);
        defer a.free(url);

        var fx: Fixture = undefined;
        try setupFixtureForProtocol(&fx, &.{}, proto, url, "bypassPermissions");
        defer fx.deinit();
        try std.testing.expectEqual(core.agent_loop.StopReason.end_turn, try fx.turn());
        try std.testing.expectEqual(@as(usize, 2), server.requestCount());
        const result = fx.lastToolResult() orelse return error.NoToolResult;
        try std.testing.expect(result.is_error);
        try std.testing.expectEqualStrings(EXPECTED_ARGS_TOO_DEEP_ERROR, result.content);
        const second = (server.requestAt(1) orelse return error.NoRequestCaptured).body();
        try expectContains(second, "invalid_args");
        try expectContains(second, "more than 100 levels deep");
        try expectSanitizedWireCall(a, proto, second, if (proto == .gemini_generate_content) null else "tu_deep", "Bash");
    }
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

test "L2: a saved session holding a tool call nested 300 levels deep is resumed without altering transcript.jsonl and sanitizes replay across all 5 protocols" {
    const a = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const deep = try json_depth.nested(arena, "{\"command\":\"true\",\"x\":", 300, "}");

    for (ALL_WIRE_PROTOCOLS) |proto| {
        const final = try wireFinalResponse(arena, proto);
        const bodies = [_][]const u8{final};
        var server = try harness.MockServer.startCassette(&bodies, 0);
        defer server.stop();
        const url = try server.urlOwned(arena);

        var fx: Fixture = undefined;
        try setupFixtureForProtocol(&fx, &.{}, proto, url, "default");
        defer fx.deinit();

        const state_root = try std.fs.path.join(arena, &.{ fx.home, ".metacodes" });
        const saved_dir = blk: {
            var writer = try core.transcript.Writer.init(a, fx.home, .{ .path = state_root }, wireModel(proto), core.transcript.genSessionId());
            defer writer.deinit();
            var saved = core.conversation.Conversation.init(a);
            defer saved.deinit();
            try saved.appendText(.user, "go");
            const tu = try a.alloc(core.message.Block, 1);
            tu[0] = .{ .tool_use = .{ .id = try a.dupe(u8, "t1"), .name = try a.dupe(u8, "Bash"), .input = try a.dupe(u8, deep) } };
            try saved.append(.{ .role = .assistant, .blocks = tu });
            const blocks = try a.alloc(core.message.Block, 1);
            blocks[0] = .{ .tool_result = .{ .tool_use_id = try a.dupe(u8, "t1"), .content = try a.dupe(u8, EXPECTED_ARGS_TOO_DEEP_ERROR), .is_error = true } };
            try saved.append(.{ .role = .user, .blocks = blocks });
            writer.flush(&saved);
            break :blk try arena.dupe(u8, writer.dir);
        };
        const transcript_path = try std.fs.path.join(arena, &.{ saved_dir, "transcript.jsonl" });
        const saved_bytes_before = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, transcript_path, arena, .limited(2 * 1024 * 1024));
        try expectContains(saved_bytes_before, "[[[[[");

        try core.transcript.loadTranscript(&fx.app.conversation, saved_dir, a);
        const saved_bytes_after_load = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, transcript_path, arena, .limited(2 * 1024 * 1024));
        try std.testing.expectEqualStrings(saved_bytes_before, saved_bytes_after_load);
        try std.testing.expectEqual(@as(usize, 3), fx.app.conversation.messages.items.len);
        try std.testing.expectEqualStrings(deep, fx.app.conversation.messages.items[1].blocks[0].tool_use.input);
        try std.testing.expectEqual(core.agent_loop.StopReason.end_turn, try fx.turn());
        const saved_bytes_after_turn = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, transcript_path, arena, .limited(2 * 1024 * 1024));
        try std.testing.expectEqualStrings(saved_bytes_before, saved_bytes_after_turn);
        const sent = (server.requestAt(0) orelse return error.NoRequestCaptured).body();
        try expectSanitizedWireCall(a, proto, sent, if (proto == .gemini_generate_content) null else "t1", "Bash");
    }
}
