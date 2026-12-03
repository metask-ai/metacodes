const std = @import("std");
const harness = @import("harness");
const core = @import("test_core");

const ASK_SSE =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_1\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"tu_ask\",\"name\":\"AskUserQuestion\",\"input\":{}}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"questions\\\":[{\\\"question\\\":\\\"Favorite color?\\\",\\\"header\\\":\\\"Color\\\",\\\"options\\\":[{\\\"label\\\":\\\"Red\\\",\\\"description\\\":\\\"r\\\"},{\\\"label\\\":\\\"Blue\\\",\\\"description\\\":\\\"b\\\"}],\\\"multiSelect\\\":false}]}\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"},\"usage\":{\"output_tokens\":1}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

const FINAL_SSE =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_2\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"done\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":1}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

const CancelsQuestions = struct {
    asks: usize = 0,

    fn request(
        raw: *anyopaque,
        _: core.session_id.SessionId,
        _: std.mem.Allocator,
        req: *const core.ui_request.UiRequest,
        _: *core.ui_request.UiResponse,
    ) anyerror!core.ui_request.RequestOutcome {
        const self: *CancelsQuestions = @ptrCast(@alignCast(raw));
        switch (req.*) {
            .ask_question => {
                self.asks += 1;
                return error.UiCancelled;
            },
            else => return error.UnexpectedUiRequest,
        }
    }

    fn requester(self: *CancelsQuestions) core.agent_session.UiRequester {
        return .{ .ctx = self, .requestFn = request };
    }
};

const Sink = struct {
    fn emit(_: *anyopaque, _: core.session_id.SessionId, _: u64, _: core.ui_event.CoreEvent) bool {
        return true;
    }
};

fn newestToolResult(server: *harness.MockServer, index: usize) ![]const u8 {
    const body = (server.requestAt(index) orelse return error.NoRequestCaptured).body();
    const at = std.mem.lastIndexOf(u8, body, "\"tool_result\"") orelse return error.NoToolResult;
    return body[at..];
}

test "L2 a question the user cancels reaches the model as InputAborted, never as one of its options" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buf);
    const root = root_buf[0..root_len];

    const bodies = [_][]const u8{ ASK_SSE, FINAL_SSE };
    var server = try harness.MockServer.startCassette(&bodies, 0);
    defer server.stop();
    const url = try server.urlOwned(a);
    defer a.free(url);

    var ui = CancelsQuestions{};
    const runtime = try core.agent_session.AgentRuntime.create(a, .{ .builtin_tools = &.{"AskUserQuestion"} });
    defer runtime.destroy() catch unreachable;
    const session = try runtime.createSession(.{
        .provider_kind = .anthropic,
        .api_key = "test-key",
        .model = "test-model",
        .base_url = url,
        .permission_mode = .bypass_permissions,
        .workspace = .{ .root = root },
        .allowed_tools = &.{"AskUserQuestion"},
        .ui_requester = ui.requester(),
    });
    defer session.destroy() catch unreachable;

    var sink_state: u8 = 0;
    const result = try session.runText(1, "ask me", 4, .{ .ctx = &sink_state, .emit = Sink.emit });
    try std.testing.expectEqual(core.agent_loop.StopReason.end_turn, result.stop_reason);
    try std.testing.expectEqual(@as(usize, 1), ui.asks);
    try std.testing.expectEqual(@as(usize, 2), server.requestCount());

    const tool_result = try newestToolResult(server, 1);
    try std.testing.expect(std.mem.indexOf(u8, tool_result, "\"is_error\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, tool_result, "InputAborted") != null);
    try std.testing.expect(std.mem.indexOf(u8, tool_result, "Red") == null);
    try std.testing.expect(std.mem.indexOf(u8, tool_result, "Blue") == null);
}
