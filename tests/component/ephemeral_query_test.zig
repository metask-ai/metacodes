const std = @import("std");
const harness = @import("harness");
const cc = @import("test_core");

const FINAL_SSE =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_1\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"done\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":1}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

test "L2 ephemeral query: side questions and recaps keep the previous CLI provider bytes" {
    const a = std.testing.allocator;
    var server = try harness.MockServer.startCassette(&.{ FINAL_SSE, FINAL_SSE, FINAL_SSE, FINAL_SSE }, 0);
    defer server.stop();
    const url = try server.urlOwned(a);
    defer a.free(url);
    var io_runtime = @import("platform").signal.threadedIo(a, .{});
    defer io_runtime.deinit();
    var client = cc.client_mod.Client.initWithBaseUrl(a, io_runtime.io(), "test-key", "test-model", url);
    defer client.deinit();
    var permission = cc.permission.createContext(.bypass_permissions, a);
    var conversation = cc.conversation.Conversation.init(a);
    defer conversation.deinit();
    try conversation.appendText(.user, "hello");
    try conversation.appendHostText("injected");
    try conversation.appendText(.assistant, "done");
    const definitions = [_]cc.json_mod.ToolDefinition{.{ .name = "Read", .description = "Read a file", .input_schema = .{} }};
    const execution: cc.ephemeral_query.Execution = .{
        .provider = client.provider(),
        .anthropic_client = &client,
        .tool_defs = &definitions,
        .permission_ctx = &permission,
        .abort = null,
        .session_id = .single,
        .preview = .none,
    };
    const cases = [_]struct { query: cc.ephemeral_query.Query, prompt: []const u8 }{
        .{
            .query = .{ .side_question = "why?" },
            .prompt = "Here is the current conversation so far:\n\nUser: hello\nHost: injected\nAssistant: done\n\n\nSide question (answer concisely from context only, do not use tools): why?",
        },
        .{
            .query = .recap,
            .prompt = "Summarize this session in ONE concise line (what was worked on, current state):\n\nUser: hello\nHost: injected\nAssistant: done\n",
        },
    };
    for (cases, 0..) |case, index| {
        const old_result = try cc.core_subagent.spawnAgent(a, client.provider(), &client, &definitions, &permission, null, case.prompt, .{
            .max_turns = 1,
            .agent_depth = 1,
            .session = .single,
            .preview = .none,
        });
        defer old_result.deinit();
        const prompt = try cc.ephemeral_query.buildPrompt(a, &conversation, case.query);
        defer a.free(prompt);
        const answer = try cc.ephemeral_query.run(a, prompt, execution);
        defer a.free(answer);
        try std.testing.expectEqualStrings("done", answer);
        try std.testing.expectEqualStrings(old_result.final_text, answer);
        const old_request = server.requestAt(index * 2) orelse return error.NoRequestCaptured;
        const new_request = server.requestAt(index * 2 + 1) orelse return error.NoRequestCaptured;
        try std.testing.expectEqualStrings(old_request.body(), new_request.body());
        try std.testing.expectEqual(@as(usize, 3), conversation.len());
    }
}
