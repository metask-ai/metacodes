const std = @import("std");
const harness = @import("harness");
const cc = @import("cc");
const platform = @import("platform");

const http_connection = cc.api_http_connection;
const model_error = cc.api_model_error;

const FIRST_TOKEN_HEX = "a" ** 64;
const REFRESHED_TOKEN_HEX = "b" ** 64;
const MESSAGE_BYTES: usize = 256 * 1024;
const TLS_RECORD_PLAINTEXT_BYTES: usize = 16 * 1024;

const TOKEN_EXPIRED = "{\"error\":{\"code\":\"token_expired\",\"message\":\"token expired\",\"type\":\"token_expired\"}}";

const ANTHROPIC_SSE =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_1\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":0,\"output_tokens\":0}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"ok\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":0}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

const OPENAI_SSE =
    "data: {\"choices\":[{\"delta\":{\"role\":\"assistant\",\"content\":\"ok\"}}]}\n\n" ++
    "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" ++
    "data: [DONE]\n\n";

const Refresh = struct {
    allocator: std.mem.Allocator,
    token: []const u8,
    calls: usize = 0,

    fn issue(ctx: *anyopaque, stale: []const u8) anyerror![]u8 {
        const self: *Refresh = @ptrCast(@alignCast(ctx));
        try std.testing.expect(std.mem.startsWith(u8, stale, "mcpeer-" ++ FIRST_TOKEN_HEX));
        self.calls += 1;
        return self.allocator.dupe(u8, self.token);
    }
};

fn varyingText(allocator: std.mem.Allocator, bytes: usize) ![]u8 {
    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(allocator);
    var line: usize = 0;
    while (text.items.len < bytes) : (line += 1) try text.print(allocator, "line {d}; ", .{line});
    return text.toOwnedSlice(allocator);
}

fn head(captured: harness.CapturedRequest) []const u8 {
    return captured.raw[0 .. captured.raw.len - captured.body().len];
}

fn expectJsonWithModel(body: []const u8) !void {
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, body, .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value == .object);
    const model = parsed.value.object.get("model") orelse return error.TestExpectedModel;
    try std.testing.expect(model == .string and model.string.len > 0);
}

fn expectRecordedAsArrived(send: model_error.Send, kind: model_error.SendKind, arrived: harness.CapturedRequest) !void {
    try std.testing.expectEqual(kind, send.kind);
    try std.testing.expectEqual(@as(u64, arrived.body().len), send.body_bytes);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(arrived.body(), &digest, .{});
    try std.testing.expectEqualSlices(u8, &digest, &send.body_sha256);
}

fn expectResentUnchanged(srv: *harness.MockServer) !void {
    try std.testing.expect(!srv.captureOverflowed());
    try std.testing.expectEqual(@as(usize, 2), srv.requestCount());
    const refused = srv.requestAt(0).?;
    const resent = srv.requestAt(1).?;
    const sent = model_error.sends() orelse return error.TestExpectedCapture;
    try std.testing.expectEqual(@as(usize, 2), sent.items.len);
    try expectRecordedAsArrived(sent.items[0], .first, refused);
    try std.testing.expectEqual(@as(?u16, 401), sent.items[0].http_status);
    try std.testing.expectEqualStrings("token_expired", sent.items[0].errorCode() orelse "");
    try expectRecordedAsArrived(sent.items[1], .token_replay, resent);
    try std.testing.expectEqual(@as(?u16, 200), sent.items[1].http_status);
    try std.testing.expect(refused.body().len > 4 * TLS_RECORD_PLAINTEXT_BYTES);
    try std.testing.expect(std.mem.indexOf(u8, head(refused), "mcpeer-" ++ FIRST_TOKEN_HEX) != null);
    try std.testing.expect(std.mem.indexOf(u8, head(resent), "mcpeer-" ++ REFRESHED_TOKEN_HEX) != null);
    try expectJsonWithModel(refused.body());
    try expectJsonWithModel(resent.body());
    try std.testing.expectEqualStrings(refused.body(), resent.body());
}

const REFUSED_THEN_ANSWERED = [_][]const u8{ "HTTP/1.1 401 Unauthorized", "HTTP/1.1 200 OK" };
const MESSAGES_CASSETTE = [_][]const u8{ TOKEN_EXPIRED, ANTHROPIC_SSE };
const CHAT_COMPLETIONS_CASSETTE = [_][]const u8{ TOKEN_EXPIRED, OPENAI_SSE };

fn startRefusingFirst(comptime cassette: []const []const u8) !*harness.MockServer {
    return harness.MockServer.startHttpCassette(cassette, &REFUSED_THEN_ANSWERED);
}

fn startFront(srv: *harness.MockServer) !*harness.TlsFront {
    return harness.TlsFront.start(srv.port, .{});
}

test "L2 TLS resend: std's sendBodyComplete writes into the body it sends over TLS; http_connection's leaves it as it was" {
    const a = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var srv = try harness.MockServer.startCassette(&.{ANTHROPIC_SSE}, 0);
    defer srv.stop();
    const front = try startFront(srv);
    defer front.stop();

    var io_runtime = platform.signal.threadedIo(a, .{});
    defer io_runtime.deinit();
    var normal: std.http.Client = .{ .allocator = a, .io = io_runtime.io() };
    defer normal.deinit();
    const uri = try std.Uri.parse(try front.urlOwned(arena));
    const token = try front.pinnedToken(arena, FIRST_TOKEN_HEX);
    const body = try varyingText(arena, MESSAGE_BYTES);
    const original = try arena.dupe(u8, body);

    {
        const paired = (try http_connection.managerClient(&normal, uri, token)) orelse return error.TestExpectedManagerClient;
        defer http_connection.releaseManagerClient(paired);
        var request = try paired.request(.POST, uri, .{ .keep_alive = false });
        defer request.deinit();
        try request.sendBodyComplete(body);
        var redirect: [1024]u8 = undefined;
        _ = try http_connection.receiveHead(&request, &redirect);
    }
    try std.testing.expectEqualStrings(original, srv.requestAt(0).?.body());
    try std.testing.expect(!std.mem.eql(u8, original, body));

    @memcpy(body, original);
    {
        const paired = (try http_connection.managerClient(&normal, uri, token)) orelse return error.TestExpectedManagerClient;
        defer http_connection.releaseManagerClient(paired);
        var request = try paired.request(.POST, uri, .{ .keep_alive = false });
        defer request.deinit();
        try http_connection.sendBodyComplete(&request, body);
        var redirect: [1024]u8 = undefined;
        _ = try http_connection.receiveHead(&request, &redirect);
    }
    try std.testing.expectEqualStrings(original, srv.requestAt(1).?.body());
    try std.testing.expectEqualStrings(original, body);
}

test "L2 TLS resend: the Messages client resends the same bytes after a 401 token_expired" {
    const a = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var srv = try startRefusingFirst(&MESSAGES_CASSETTE);
    defer srv.stop();
    const front = try startFront(srv);
    defer front.stop();

    var io_runtime = platform.signal.threadedIo(a, .{});
    defer io_runtime.deinit();
    const text = try varyingText(arena, MESSAGE_BYTES);
    const messages = [_]cc.types_mod.ApiMessage{
        .{ .role = .user, .content = &[_]cc.types_mod.ApiContent{.{ .text = text }} },
    };

    var client = cc.client_mod.Client.initWithBaseUrl(
        a,
        io_runtime.io(),
        try front.pinnedToken(arena, FIRST_TOKEN_HEX),
        "claude-sonnet-4-20250514",
        try front.urlOwned(arena),
    );
    defer client.deinit();
    var refresh: Refresh = .{ .allocator = a, .token = try front.pinnedToken(arena, REFRESHED_TOKEN_HEX) };
    client.setRefreshCallback(&refresh, Refresh.issue);
    var capture: model_error.Capture = .{};
    const scope = model_error.Scope.enter(&capture);
    defer scope.exit();

    var response = try client.sendMessageStream(&messages, null, null);
    response.deinit();
    try std.testing.expectEqual(@as(usize, 1), refresh.calls);
    try expectResentUnchanged(srv);
}

test "L2 TLS resend: the Chat Completions client resends the same bytes after a 401 token_expired" {
    const a = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var srv = try startRefusingFirst(&CHAT_COMPLETIONS_CASSETTE);
    defer srv.stop();
    const front = try startFront(srv);
    defer front.stop();

    var io_runtime = platform.signal.threadedIo(a, .{});
    defer io_runtime.deinit();
    const text = try varyingText(arena, MESSAGE_BYTES);
    const messages = [_]cc.types_mod.ApiMessage{
        .{ .role = .user, .content = &[_]cc.types_mod.ApiContent{.{ .text = text }} },
    };

    const url = try front.urlOwned(arena);
    var client = cc.api_openai.OpenAIClient.init(
        a,
        io_runtime.io(),
        try front.pinnedToken(arena, FIRST_TOKEN_HEX),
        "gpt-4o",
        try std.fmt.allocPrint(arena, "{s}/chat/completions", .{url[0 .. url.len - "/messages".len]}),
    );
    defer client.deinit();
    var refresh: Refresh = .{ .allocator = a, .token = try front.pinnedToken(arena, REFRESHED_TOKEN_HEX) };
    client.setRefreshCallback(&refresh, Refresh.issue);
    var capture: model_error.Capture = .{};
    const scope = model_error.Scope.enter(&capture);
    defer scope.exit();

    var handle = try client.provider().sendStream(&messages, null, null, null, null, null, "");
    handle.deinit();
    try std.testing.expectEqual(@as(usize, 1), refresh.calls);
    try expectResentUnchanged(srv);
}
