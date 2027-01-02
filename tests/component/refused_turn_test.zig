const std = @import("std");
const harness = @import("harness");
const core = @import("test_core");

const Conversation = core.conversation.Conversation;
const StopReason = core.agent_loop.StopReason;

fn textSseAlloc(
    allocator: std.mem.Allocator,
    id: []const u8,
    text: []const u8,
    stop_reason: []const u8,
) ![]u8 {
    var escaped: std.Io.Writer.Allocating = .init(allocator);
    defer escaped.deinit();
    try std.json.Stringify.encodeJsonString(text, .{}, &escaped.writer);
    const encoded = try escaped.toOwnedSlice();
    defer allocator.free(encoded);
    return std.fmt.allocPrint(
        allocator,
        "data: {{\"type\":\"message_start\",\"message\":{{\"id\":\"{s}\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{{\"input_tokens\":1,\"output_tokens\":1}}}}}}\n\n" ++
            "data: {{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{{\"type\":\"text\",\"text\":\"\"}}}}\n\n" ++
            "data: {{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{{\"type\":\"text_delta\",\"text\":{s}}}}}\n\n" ++
            "data: {{\"type\":\"content_block_stop\",\"index\":0}}\n\n" ++
            "data: {{\"type\":\"message_delta\",\"delta\":{{\"stop_reason\":\"{s}\"}},\"usage\":{{\"output_tokens\":1}}}}\n\n" ++
            "data: {{\"type\":\"message_stop\"}}\n\n",
        .{ id, encoded, stop_reason },
    );
}

fn toolSseAlloc(
    allocator: std.mem.Allocator,
    id: []const u8,
    tool_id: []const u8,
    tool_name: []const u8,
    tool_input: []const u8,
) ![]u8 {
    var input_escaped: std.Io.Writer.Allocating = .init(allocator);
    defer input_escaped.deinit();
    try std.json.Stringify.encodeJsonString(tool_input, .{}, &input_escaped.writer);
    const input_encoded = try input_escaped.toOwnedSlice();
    defer allocator.free(input_encoded);
    return std.fmt.allocPrint(
        allocator,
        "data: {{\"type\":\"message_start\",\"message\":{{\"id\":\"{s}\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{{\"input_tokens\":1,\"output_tokens\":1}}}}}}\n\n" ++
            "data: {{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{{\"type\":\"tool_use\",\"id\":\"{s}\",\"name\":\"{s}\",\"input\":{{}}}}}}\n\n" ++
            "data: {{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{{\"type\":\"input_json_delta\",\"partial_json\":{s}}}}}\n\n" ++
            "data: {{\"type\":\"content_block_stop\",\"index\":0}}\n\n" ++
            "data: {{\"type\":\"message_delta\",\"delta\":{{\"stop_reason\":\"tool_use\"}},\"usage\":{{\"output_tokens\":1}}}}\n\n" ++
            "data: {{\"type\":\"message_stop\"}}\n\n",
        .{ id, tool_id, tool_name, input_encoded },
    );
}

const Sink = struct {
    fn emit(_: *anyopaque, _: core.session_id.SessionId, _: core.ui_event.CoreEvent) void {}
    fn poll(_: *anyopaque, _: core.session_id.SessionId) ?core.ui_event.UiEvent {
        return null;
    }
    fn backend(self: *Sink) core.ui_backend.UiBackend {
        return .{ .ctx = @ptrCast(self), .emit = emit, .poll = poll, .supports_async_wait_notice = false };
    }
};

fn tmpRoot(dir: *std.testing.TmpDir, buf: *[std.fs.max_path_bytes]u8) ![]const u8 {
    return harness.normalizeSlashes(buf[0..try dir.dir.realPath(std.testing.io, buf)]);
}

fn runPrompt(
    allocator: std.mem.Allocator,
    conversation: *Conversation,
    client: *core.client_mod.Client,
    defs: []const core.json_mod.ToolDefinition,
    root: []const u8,
    prompt: []const u8,
) !core.agent_loop.RunResult {
    try conversation.appendText(.user, prompt);
    return rerunConversation(allocator, conversation, client, defs, root);
}

fn rerunConversation(
    allocator: std.mem.Allocator,
    conversation: *Conversation,
    client: *core.client_mod.Client,
    defs: []const core.json_mod.ToolDefinition,
    root: []const u8,
) !core.agent_loop.RunResult {
    var permission = core.permission.createContext(.bypass_permissions, allocator);
    permission.no_interactive_prompt = true;
    var sink = Sink{};
    const backend = sink.backend();
    return core.agent_loop.run(
        conversation,
        client.provider(),
        defs,
        &permission,
        .{
            .max_turns = 8,
            .cwd_abs = root,
            .home_dir = root,
            .auto_compact_threshold = std.math.maxInt(usize),
            .colorize = false,
            .stream_retry_backoff_ms = 0,
        },
        &backend,
        allocator,
    );
}

fn bodyHas(server: *harness.MockServer, index: usize, needle: []const u8) bool {
    const req = server.requestAt(index) orelse return false;
    return std.mem.indexOf(u8, req.body(), needle) != null;
}

test "L2 #1746: a refused prompt is omitted from the next request while prior history and local transcript stay intact" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmpRoot(&tmp, &root_buf);

    const prior_reply = try textSseAlloc(a, "m1", "PRIOR-ANSWER", "end_turn");
    defer a.free(prior_reply);
    const refusal_reply = try textSseAlloc(a, "m2", "REFUSED-PARTIAL", "refusal");
    defer a.free(refusal_reply);
    const unrelated_reply = try textSseAlloc(a, "m3", "UNRELATED-ANSWER", "end_turn");
    defer a.free(unrelated_reply);

    var server = try harness.MockServer.startCassette(&.{ prior_reply, refusal_reply, unrelated_reply }, 0);
    defer server.stop();
    const url = try server.urlOwned(a);
    defer a.free(url);

    var io_runtime = @import("platform").signal.threadedIo(a, .{});
    defer io_runtime.deinit();
    var client = core.client_mod.Client.initWithBaseUrl(a, io_runtime.io(), "key", "model", url);
    defer client.deinit();

    var conversation = Conversation.init(a);
    defer conversation.deinit();
    const defs = try core.tools.toToolDefinitions(a);
    defer a.free(defs);

    const r1 = try runPrompt(a, &conversation, &client, defs, root, "PRIOR-QUESTION");
    try std.testing.expectEqual(StopReason.end_turn, r1.stop_reason);

    const r2 = try runPrompt(a, &conversation, &client, defs, root, "REFUSED-QUESTION");
    try std.testing.expectEqual(StopReason.api_error, r2.stop_reason);
    try std.testing.expectEqual(@as(usize, 3), conversation.len());

    const r3 = try runPrompt(a, &conversation, &client, defs, root, "UNRELATED-QUESTION");
    try std.testing.expectEqual(StopReason.end_turn, r3.stop_reason);

    try std.testing.expectEqual(@as(usize, 3), server.requestCount());
    try std.testing.expect(bodyHas(server, 1, "REFUSED-QUESTION"));
    try std.testing.expect(bodyHas(server, 2, "PRIOR-QUESTION"));
    try std.testing.expect(bodyHas(server, 2, "PRIOR-ANSWER"));
    try std.testing.expect(bodyHas(server, 2, "UNRELATED-QUESTION"));
    try std.testing.expect(!bodyHas(server, 2, "REFUSED-QUESTION"));
    try std.testing.expect(!bodyHas(server, 2, "REFUSED-PARTIAL"));
    try std.testing.expectEqualStrings("REFUSED-QUESTION", conversation.messages.items[2].blocks[0].text);
}

test "L2 #1746: a refusal after tool calls omits the entire refused turn without orphan tool messages" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmpRoot(&tmp, &root_buf);

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "refused-fixture.txt", .data = "REFUSED-TOOL-PAYLOAD" });
    const read_input = try std.fmt.allocPrint(a, "{{\"file_path\":\"{s}/refused-fixture.txt\"}}", .{root});
    defer a.free(read_input);

    const prior_reply = try textSseAlloc(a, "m1", "PRIOR-ANSWER", "end_turn");
    defer a.free(prior_reply);
    const tool_turn = try toolSseAlloc(a, "m2", "tu_refused_1", "Read", read_input);
    defer a.free(tool_turn);
    const refusal_reply = try textSseAlloc(a, "m3", "REFUSED-AFTER-TOOL", "refusal");
    defer a.free(refusal_reply);
    const unrelated_reply = try textSseAlloc(a, "m4", "CLEAN-ANSWER", "end_turn");
    defer a.free(unrelated_reply);

    var server = try harness.MockServer.startCassette(&.{ prior_reply, tool_turn, refusal_reply, unrelated_reply }, 0);
    defer server.stop();
    const url = try server.urlOwned(a);
    defer a.free(url);

    var io_runtime = @import("platform").signal.threadedIo(a, .{});
    defer io_runtime.deinit();
    var client = core.client_mod.Client.initWithBaseUrl(a, io_runtime.io(), "key", "model", url);
    defer client.deinit();

    var conversation = Conversation.init(a);
    defer conversation.deinit();
    const defs = try core.tools.toToolDefinitions(a);
    defer a.free(defs);

    const r1 = try runPrompt(a, &conversation, &client, defs, root, "PRIOR-QUESTION");
    try std.testing.expectEqual(StopReason.end_turn, r1.stop_reason);

    const r2 = try runPrompt(a, &conversation, &client, defs, root, "REFUSED-TOOL-QUESTION");
    try std.testing.expectEqual(StopReason.api_error, r2.stop_reason);
    try std.testing.expectEqual(@as(usize, 5), conversation.len());

    const r3 = try runPrompt(a, &conversation, &client, defs, root, "UNRELATED-QUESTION");
    try std.testing.expectEqual(StopReason.end_turn, r3.stop_reason);

    try std.testing.expectEqual(@as(usize, 4), server.requestCount());
    try std.testing.expect(bodyHas(server, 2, "REFUSED-TOOL-PAYLOAD"));
    try std.testing.expect(bodyHas(server, 3, "PRIOR-QUESTION"));
    try std.testing.expect(bodyHas(server, 3, "PRIOR-ANSWER"));
    try std.testing.expect(bodyHas(server, 3, "UNRELATED-QUESTION"));
    try std.testing.expect(!bodyHas(server, 3, "REFUSED-TOOL-QUESTION"));
    try std.testing.expect(!bodyHas(server, 3, "tu_refused_1"));
    try std.testing.expect(!bodyHas(server, 3, "REFUSED-TOOL-PAYLOAD"));
    try std.testing.expect(!bodyHas(server, 3, "REFUSED-AFTER-TOOL"));
}

test "L2 #1746: explicit retry resends the refused prompt while retrying a later prompt keeps it omitted" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmpRoot(&tmp, &root_buf);

    const refusal_reply = try textSseAlloc(a, "m1", "NOPE", "refusal");
    defer a.free(refusal_reply);
    const retry_reply = try textSseAlloc(a, "m2", "RETRY-OK", "end_turn");
    defer a.free(retry_reply);
    const refusal_reply_2 = try textSseAlloc(a, "m3", "NOPE-2", "refusal");
    defer a.free(refusal_reply_2);
    const unrelated_reply = try textSseAlloc(a, "m4", "UNRELATED-OK", "end_turn");
    defer a.free(unrelated_reply);
    const unrelated_retry_reply = try textSseAlloc(a, "m5", "UNRELATED-RETRY-OK", "end_turn");
    defer a.free(unrelated_retry_reply);

    var server = try harness.MockServer.startCassette(&.{ refusal_reply, retry_reply, refusal_reply_2, unrelated_reply, unrelated_retry_reply }, 0);
    defer server.stop();
    const url = try server.urlOwned(a);
    defer a.free(url);

    var io_runtime = @import("platform").signal.threadedIo(a, .{});
    defer io_runtime.deinit();
    var client = core.client_mod.Client.initWithBaseUrl(a, io_runtime.io(), "key", "model", url);
    defer client.deinit();

    var conversation = Conversation.init(a);
    defer conversation.deinit();
    const defs = try core.tools.toToolDefinitions(a);
    defer a.free(defs);

    const r1 = try runPrompt(a, &conversation, &client, defs, root, "REFUSED-RETRY-Q");
    try std.testing.expectEqual(StopReason.api_error, r1.stop_reason);

    try conversation.rollbackToLastUser();
    const r2 = try rerunConversation(a, &conversation, &client, defs, root);
    try std.testing.expectEqual(StopReason.end_turn, r2.stop_reason);
    try std.testing.expect(bodyHas(server, 1, "REFUSED-RETRY-Q"));

    const r3 = try runPrompt(a, &conversation, &client, defs, root, "REFUSED-STAY-OUT");
    try std.testing.expectEqual(StopReason.api_error, r3.stop_reason);

    const r4 = try runPrompt(a, &conversation, &client, defs, root, "UNRELATED-Q");
    try std.testing.expectEqual(StopReason.end_turn, r4.stop_reason);
    try std.testing.expect(bodyHas(server, 3, "REFUSED-RETRY-Q"));
    try std.testing.expect(bodyHas(server, 3, "UNRELATED-Q"));
    try std.testing.expect(!bodyHas(server, 3, "REFUSED-STAY-OUT"));

    try conversation.rollbackToLastUser();
    const r5 = try rerunConversation(a, &conversation, &client, defs, root);
    try std.testing.expectEqual(StopReason.end_turn, r5.stop_reason);
    try std.testing.expect(bodyHas(server, 4, "REFUSED-RETRY-Q"));
    try std.testing.expect(bodyHas(server, 4, "UNRELATED-Q"));
    try std.testing.expect(!bodyHas(server, 4, "REFUSED-STAY-OUT"));
}

test "L2 #1746: non-refusal abnormal stops keep the user prompt in subsequent requests" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmpRoot(&tmp, &root_buf);

    const paused = try textSseAlloc(a, "m1", "PAUSED-PARTIAL", "pause_turn");
    defer a.free(paused);
    const next_reply = try textSseAlloc(a, "m2", "DONE", "end_turn");
    defer a.free(next_reply);

    var server = try harness.MockServer.startCassette(&.{ paused, next_reply }, 0);
    defer server.stop();
    const url = try server.urlOwned(a);
    defer a.free(url);

    var io_runtime = @import("platform").signal.threadedIo(a, .{});
    defer io_runtime.deinit();
    var client = core.client_mod.Client.initWithBaseUrl(a, io_runtime.io(), "key", "model", url);
    defer client.deinit();

    var conversation = Conversation.init(a);
    defer conversation.deinit();
    const defs = try core.tools.toToolDefinitions(a);
    defer a.free(defs);

    const r1 = try runPrompt(a, &conversation, &client, defs, root, "PAUSED-QUESTION");
    try std.testing.expectEqual(StopReason.api_error, r1.stop_reason);

    const r2 = try runPrompt(a, &conversation, &client, defs, root, "FOLLOWUP-QUESTION");
    try std.testing.expectEqual(StopReason.end_turn, r2.stop_reason);
    try std.testing.expect(bodyHas(server, 1, "PAUSED-QUESTION"));
    try std.testing.expect(bodyHas(server, 1, "FOLLOWUP-QUESTION"));
}

test "RefusedTurns tracks refused user turns, merges overlaps, respects retries and truncations, and excludes tokens" {
    const a = std.testing.allocator;
    const msg = core.message;
    const MessagePosition = core.conversation.MessagePosition;
    var conv = Conversation.init(a);
    defer conv.deinit();

    try std.testing.expect(!try conv.markLastTurnRefused());
    try conv.appendHostText("host only");
    try std.testing.expect(!try conv.markLastTurnRefused());

    try conv.appendText(.user, "prior question");
    try conv.appendText(.assistant, "prior answer");
    const tokens_before_refusal = conv.totalTokens();

    try conv.appendText(.user, "refused question with many words");
    const blocks = try a.alloc(msg.Block, 1);
    blocks[0] = .{ .tool_use = .{
        .id = try a.dupe(u8, "t1"),
        .name = try a.dupe(u8, "Read"),
        .input = try a.dupe(u8, "{}"),
    } };
    try conv.append(.{ .role = .assistant, .blocks = blocks });
    const res_blocks = try a.alloc(msg.Block, 1);
    res_blocks[0] = .{ .tool_result = .{
        .tool_use_id = try a.dupe(u8, "t1"),
        .content = try a.dupe(u8, "tool output"),
    } };
    try conv.append(.{ .role = .user, .blocks = res_blocks });

    conv.setUsageAnchor(100);
    try std.testing.expect(try conv.markLastTurnRefused());
    try std.testing.expect(conv.usageAnchor() == null);
    try std.testing.expect(!conv.isRefused(0));
    try std.testing.expect(!conv.isRefused(1));
    try std.testing.expect(!conv.isRefused(2));
    try std.testing.expect(conv.isRefused(3));
    try std.testing.expect(conv.isRefused(4));
    try std.testing.expect(conv.isRefused(5));
    try std.testing.expectEqual(tokens_before_refusal, conv.totalTokens());

    var cloned = try conv.cloneInto(a);
    defer cloned.deinit();
    try std.testing.expect(cloned.isRefused(3));
    try std.testing.expect(cloned.isRefused(5));

    try conv.appendHostText("host after refusal");
    try std.testing.expect(try conv.markLastTurnRefused());
    try std.testing.expect(conv.isRefused(6));
    try std.testing.expectEqual(@as(usize, 1), conv.refused_turns.ranges.items.len);

    try conv.appendText(.user, "unrelated question");
    try conv.appendText(.assistant, "unrelated answer");
    conv.rollbackForRetry(7);
    try std.testing.expect(conv.isRefused(3));
    try std.testing.expect(conv.isRefused(6));
    try std.testing.expect(!conv.isRefused(7));

    try cloned.rollbackToLastUser();
    try std.testing.expect(!cloned.isRefused(3));
    try std.testing.expect(!cloned.isRefused(4));
    try std.testing.expect(!cloned.isRefused(5));

    try conv.replaceUserMessage(try MessagePosition.fromOrdinal(4), &.{.{ .text = "edited" }});
    try std.testing.expect(!conv.isRefused(3));
}

test "L2 #1746: retrying a second consecutive refusal never resends the earlier refused prompt" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmpRoot(&tmp, &root_buf);

    const r1_sse = try textSseAlloc(a, "m1", "NOPE-A", "refusal");
    defer a.free(r1_sse);
    const r2_sse = try textSseAlloc(a, "m2", "NOPE-B", "refusal");
    defer a.free(r2_sse);
    const r3_sse = try textSseAlloc(a, "m3", "RETRY-B-OK", "end_turn");
    defer a.free(r3_sse);

    var server = try harness.MockServer.startCassette(&.{ r1_sse, r2_sse, r3_sse }, 0);
    defer server.stop();
    const url = try server.urlOwned(a);
    defer a.free(url);

    var io_runtime = @import("platform").signal.threadedIo(a, .{});
    defer io_runtime.deinit();
    var client = core.client_mod.Client.initWithBaseUrl(a, io_runtime.io(), "key", "model", url);
    defer client.deinit();

    var conversation = Conversation.init(a);
    defer conversation.deinit();
    const defs = try core.tools.toToolDefinitions(a);
    defer a.free(defs);

    const r1 = try runPrompt(a, &conversation, &client, defs, root, "REFUSED-A");
    try std.testing.expectEqual(StopReason.api_error, r1.stop_reason);

    const r2 = try runPrompt(a, &conversation, &client, defs, root, "REFUSED-B");
    try std.testing.expectEqual(StopReason.api_error, r2.stop_reason);

    try conversation.rollbackToLastUser();
    const r3 = try rerunConversation(a, &conversation, &client, defs, root);
    try std.testing.expectEqual(StopReason.end_turn, r3.stop_reason);

    try std.testing.expectEqual(@as(usize, 3), server.requestCount());
    try std.testing.expect(bodyHas(server, 0, "REFUSED-A"));
    try std.testing.expect(!bodyHas(server, 1, "REFUSED-A"));
    try std.testing.expect(bodyHas(server, 1, "REFUSED-B"));
    try std.testing.expect(!bodyHas(server, 2, "REFUSED-A"));
    try std.testing.expect(bodyHas(server, 2, "REFUSED-B"));
}

test "L2 #1746: refusal after mid-turn compaction hides the remaining active tool tail and summary" {
    const a = std.testing.allocator;
    const msg = core.message;
    var conv = Conversation.init(a);
    defer conv.deinit();

    try conv.appendText(.user, "prior");
    try conv.appendText(.assistant, "prior reply");
    try conv.appendText(.user, "refused prompt behind boundary");
    const call_blocks = try a.alloc(msg.Block, 1);
    call_blocks[0] = .{ .tool_use = .{
        .id = try a.dupe(u8, "tc1"),
        .name = try a.dupe(u8, "Read"),
        .input = try a.dupe(u8, "{}"),
    } };
    try conv.append(.{ .role = .assistant, .blocks = call_blocks });
    const res_blocks = try a.alloc(msg.Block, 1);
    res_blocks[0] = .{ .tool_result = .{
        .tool_use_id = try a.dupe(u8, "tc1"),
        .content = try a.dupe(u8, "tool tail"),
    } };
    try conv.append(.{ .role = .user, .blocks = res_blocks });

    try conv.restoreCompactState(3, "REFUSED-SUMMARY-SECRET");

    try std.testing.expect(try conv.markLastTurnRefused());
    try std.testing.expect(conv.compact_summary == null);
    try std.testing.expect(conv.isRefused(2));
    try std.testing.expect(conv.isRefused(3));
    try std.testing.expect(conv.isRefused(4));

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmpRoot(&tmp, &root_buf);

    const followup_sse = try textSseAlloc(a, "m_after", "AFTER-COMPACT-OK", "end_turn");
    defer a.free(followup_sse);
    var server = try harness.MockServer.startCassette(&.{followup_sse}, 0);
    defer server.stop();
    const url = try server.urlOwned(a);
    defer a.free(url);

    var io_runtime = @import("platform").signal.threadedIo(a, .{});
    defer io_runtime.deinit();
    var client = core.client_mod.Client.initWithBaseUrl(a, io_runtime.io(), "key", "model", url);
    defer client.deinit();

    const defs = try core.tools.toToolDefinitions(a);
    defer a.free(defs);
    const res = try runPrompt(a, &conv, &client, defs, root, "UNRELATED-AFTER-COMPACT");
    try std.testing.expectEqual(StopReason.end_turn, res.stop_reason);
    try std.testing.expectEqual(@as(usize, 1), server.requestCount());
    try std.testing.expect(bodyHas(server, 0, "UNRELATED-AFTER-COMPACT"));
    try std.testing.expect(!bodyHas(server, 0, "refused prompt behind boundary"));
    try std.testing.expect(!bodyHas(server, 0, "tc1"));
    try std.testing.expect(!bodyHas(server, 0, "tool tail"));
    try std.testing.expect(!bodyHas(server, 0, "REFUSED-SUMMARY-SECRET"));
}
