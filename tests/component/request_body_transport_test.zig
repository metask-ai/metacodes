const std = @import("std");
const harness = @import("harness");
const cc = @import("test_core");

const Wire = enum { anthropic, openai_chat, openai_responses, gemini, bedrock };
const ALL_WIRES = [_]Wire{ .anthropic, .openai_chat, .openai_responses, .gemini, .bedrock };
const REFRESHABLE_WIRES = [_]Wire{ .anthropic, .openai_chat, .openai_responses };

const MODEL = "request-body-model";
const FIRST_KEY = "request-body-key-first";
const REFRESHED_KEY = "request-body-key-refreshed";
const MESSAGE_BYTES: usize = 384 * 1024;
const TLS_RECORD_PLAINTEXT_BYTES: usize = 16 * 1024;

const REFUSED_THEN_ANSWERED = [_][]const u8{ "HTTP/1.1 401 Unauthorized", "HTTP/1.1 200 OK" };
const TOKEN_EXPIRED = "{\"error\":{\"code\":\"token_expired\",\"message\":\"token expired\",\"type\":\"token_expired\"}}";

const ANTHROPIC_SSE =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_1\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":0,\"output_tokens\":0}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"ok\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":1}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

const OPENAI_CHAT_SSE =
    "data: {\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"content\":\"ok\"},\"finish_reason\":null}]}\n\n" ++
    "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" ++
    "data: [DONE]\n\n";

const OPENAI_RESPONSES_SSE =
    "event: response.output_text.delta\n" ++
    "data: {\"type\":\"response.output_text.delta\",\"item_id\":\"msg_1\",\"output_index\":0,\"delta\":\"ok\"}\n\n" ++
    "event: response.completed\n" ++
    "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"resp_1\",\"status\":\"completed\",\"usage\":{\"input_tokens\":1,\"input_tokens_details\":{\"cached_tokens\":0},\"output_tokens\":1}}}\n\n";

const GEMINI_SSE =
    "data: {\"candidates\":[{\"content\":{\"role\":\"model\",\"parts\":[{\"text\":\"ok\"}]},\"finishReason\":\"STOP\"}],\"usageMetadata\":{\"promptTokenCount\":1,\"candidatesTokenCount\":1}}\n\n";

const BEDROCK_STREAM = awsEvent("messageStart", "{\"role\":\"assistant\"}").* ++
    awsEvent("contentBlockDelta", "{\"contentBlockIndex\":0,\"delta\":{\"text\":\"ok\"}}").* ++
    awsEvent("contentBlockStop", "{\"contentBlockIndex\":0}").* ++
    awsEvent("messageStop", "{\"stopReason\":\"end_turn\"}").* ++
    awsEvent("metadata", "{\"usage\":{\"inputTokens\":1,\"outputTokens\":1}}").*;

fn answer(wire: Wire) []const u8 {
    return switch (wire) {
        .anthropic => ANTHROPIC_SSE,
        .openai_chat => OPENAI_CHAT_SSE,
        .openai_responses => OPENAI_RESPONSES_SSE,
        .gemini => GEMINI_SSE,
        .bedrock => &BEDROCK_STREAM,
    };
}

fn awsEvent(comptime event_type: []const u8, comptime json: []const u8) *const [awsEventLen(event_type, json)]u8 {
    const frame = comptime blk: {
        @setEvalBranchQuota(200_000);
        const headers = awsHeader(":event-type", event_type) ++ awsHeader(":content-type", "application/json") ++ awsHeader(":message-type", "event");
        const total = awsEventLen(event_type, json);
        const lengths = be32(total) ++ be32(headers.len);
        const head = lengths ++ be32(std.hash.Crc32.hash(&lengths)) ++ headers ++ json[0..json.len].*;
        break :blk head ++ be32(std.hash.Crc32.hash(&head));
    };
    return &frame;
}

fn awsEventLen(comptime event_type: []const u8, comptime json: []const u8) usize {
    return 16 + awsHeader(":event-type", event_type).len + awsHeader(":content-type", "application/json").len + awsHeader(":message-type", "event").len + json.len;
}

fn awsHeader(comptime name: []const u8, comptime value: []const u8) [1 + name.len + 3 + value.len]u8 {
    return [_]u8{name.len} ++ name[0..name.len].* ++ [_]u8{7} ++ be16(value.len) ++ value[0..value.len].*;
}

fn be32(comptime value: u32) [4]u8 {
    var out: [4]u8 = undefined;
    std.mem.writeInt(u32, &out, value, .big);
    return out;
}

fn be16(comptime value: u16) [2]u8 {
    var out: [2]u8 = undefined;
    std.mem.writeInt(u16, &out, value, .big);
    return out;
}

fn varyingText(allocator: std.mem.Allocator, bytes: usize) ![]u8 {
    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(allocator);
    var line: usize = 0;
    while (text.items.len < bytes) : (line += 1) try text.print(allocator, "line {d}; ", .{line});
    return text.toOwnedSlice(allocator);
}

const Refresh = struct {
    calls: usize = 0,

    fn issue(ctx: *anyopaque, allocator: std.mem.Allocator, stale: []const u8) anyerror![]u8 {
        const self: *Refresh = @ptrCast(@alignCast(ctx));
        try std.testing.expectEqualStrings(FIRST_KEY, stale);
        self.calls += 1;
        return allocator.dupe(u8, REFRESHED_KEY);
    }
};

const Send = struct {
    text: []const u8,
    refresh: ?*Refresh = null,

    fn run(self: Send, provider: cc.api_provider.Provider) !void {
        const messages = [_]cc.types_mod.ApiMessage{
            .{ .role = .user, .content = &[_]cc.types_mod.ApiContent{.{ .text = self.text }} },
        };
        var handle = try provider.sendStream(&messages, null, null, null, null, null, "");
        defer handle.deinit();
        while (try handle.next()) |event| freeEvent(event);
    }
};

fn freeEvent(event: cc.api_stream.StreamEvent) void {
    const a = std.testing.allocator;
    switch (event) {
        .text, .thinking, .web_search_query, .reasoning_item => |bytes| a.free(bytes),
        .tool_use_start => |tu| {
            a.free(tu.id);
            a.free(tu.name);
            a.free(tu.input_json);
        },
        .web_search_result => |w| {
            a.free(w.ui_text);
            a.free(w.content_json);
        },
        .usage, .done => {},
    }
}

fn withProvider(comptime wire: Wire, endpoint: harness.Endpoint, url: []const u8, send: Send) !void {
    const a = std.testing.allocator;
    var io_rt = @import("platform").signal.threadedIo(a, .{});
    defer io_rt.deinit();
    const io = io_rt.io();
    const origin = url[0 .. url.len - "/v1/messages".len];
    switch (wire) {
        .anthropic => {
            var client = cc.client_mod.Client.initWithBaseUrl(a, io, FIRST_KEY, MODEL, url);
            defer client.deinit();
            try endpoint.trust(&client.http_client);
            if (send.refresh) |refresh| client.setRefreshCallback(refresh, Refresh.issue);
            try send.run(client.provider());
        },
        .openai_chat, .openai_responses => {
            var client = cc.api_openai.OpenAIClient.init(a, io, FIRST_KEY, MODEL, url);
            defer client.deinit();
            if (wire == .openai_responses) client.protocol = .responses;
            try endpoint.trust(&client.http_client);
            if (send.refresh) |refresh| client.setRefreshCallback(refresh, Refresh.issue);
            try send.run(client.provider());
        },
        .gemini => {
            var client = cc.api_gemini.GeminiClient.init(a, io, FIRST_KEY, MODEL, origin);
            defer client.deinit();
            try endpoint.trust(&client.http_client);
            try send.run(client.provider());
        },
        .bedrock => {
            var client = cc.api_bedrock.BedrockClient.init(a, io, FIRST_KEY, MODEL, origin);
            defer client.deinit();
            try endpoint.trust(&client.http_client);
            try send.run(client.provider());
        },
    }
}

fn headerValue(raw: []const u8, name: []const u8) ?[]const u8 {
    const head_end = std.mem.indexOf(u8, raw, "\r\n\r\n") orelse return null;
    var lines = std.mem.splitSequence(u8, raw[0..head_end], "\r\n");
    _ = lines.next();
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, line[0..colon], " \t"), name))
            return std.mem.trim(u8, line[colon + 1 ..], " \t");
    }
    return null;
}

fn expectWholeJsonBody(captured: harness.CapturedRequest, text: []const u8) !void {
    const body = captured.body();
    const declared = try std.fmt.parseInt(usize, headerValue(captured.raw, "content-length") orelse return error.TestExpectedContentLength, 10);
    try std.testing.expectEqual(declared, body.len);
    try std.testing.expect(body.len > text.len);
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, body, .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value == .object);
    try std.testing.expect(std.mem.indexOf(u8, body, text) != null);
}

fn uploadsWhole(transport: harness.Transport, comptime wire: Wire) !void {
    const a = std.testing.allocator;
    const text = try varyingText(a, MESSAGE_BYTES);
    defer a.free(text);
    const cassette = comptime [_][]const u8{answer(wire)};
    var srv = try harness.MockServer.startCassette(&cassette, 0);
    defer srv.stop();
    const endpoint = try harness.Endpoint.open(transport, srv.port);
    defer endpoint.close();
    const url = try endpoint.urlOwned(a);
    defer a.free(url);

    try withProvider(wire, endpoint, url, .{ .text = text });
    try std.testing.expect(!srv.captureOverflowed());
    try std.testing.expectEqual(@as(usize, 1), srv.requestCount());
    try expectWholeJsonBody(srv.requestAt(0).?, text);
}

fn resendsSameBytes(transport: harness.Transport, comptime wire: Wire) !void {
    const a = std.testing.allocator;
    const text = try varyingText(a, MESSAGE_BYTES);
    defer a.free(text);
    const cassette = comptime [_][]const u8{ TOKEN_EXPIRED, answer(wire) };
    var srv = try harness.MockServer.startHttpCassette(&cassette, &REFUSED_THEN_ANSWERED);
    defer srv.stop();
    const endpoint = try harness.Endpoint.open(transport, srv.port);
    defer endpoint.close();
    const url = try endpoint.urlOwned(a);
    defer a.free(url);

    var refresh: Refresh = .{};
    try withProvider(wire, endpoint, url, .{ .text = text, .refresh = &refresh });
    try std.testing.expectEqual(@as(usize, 1), refresh.calls);
    try std.testing.expect(!srv.captureOverflowed());
    try std.testing.expectEqual(@as(usize, 2), srv.requestCount());
    const refused = srv.requestAt(0).?;
    const resent = srv.requestAt(1).?;
    try std.testing.expect(refused.body().len > 4 * TLS_RECORD_PLAINTEXT_BYTES);
    try std.testing.expect(std.mem.indexOf(u8, refused.raw[0 .. refused.raw.len - refused.body().len], FIRST_KEY) != null);
    try std.testing.expect(std.mem.indexOf(u8, resent.raw[0 .. resent.raw.len - resent.body().len], REFRESHED_KEY) != null);
    try expectWholeJsonBody(refused, text);
    try expectWholeJsonBody(resent, text);
    try std.testing.expectEqualStrings(refused.body(), resent.body());
}

fn onEveryWire(comptime wires: []const Wire, transport: harness.Transport, comptime case: anytype) !void {
    inline for (wires) |wire| case(transport, wire) catch |err| {
        std.debug.print("wire {s} failed\n", .{@tagName(wire)});
        return err;
    };
}

test "L2 request body: on every wire a large request arrives whole" {
    try onEveryWire(&ALL_WIRES, .plain, uploadsWhole);
}

test "L2 request body over TLS: on every wire a large request arrives whole" {
    try onEveryWire(&ALL_WIRES, .tls, uploadsWhole);
}

test "L2 request body: a request refused with token_expired is resent with the same bytes and the refreshed credential" {
    try onEveryWire(&REFRESHABLE_WIRES, .plain, resendsSameBytes);
}

test "L2 request body over TLS: a request refused with token_expired is resent with the same bytes and the refreshed credential" {
    try onEveryWire(&REFRESHABLE_WIRES, .tls, resendsSameBytes);
}
