const std = @import("std");
const builtin = @import("builtin");
const cc = @import("cc");
const platform = @import("platform");

const http_connection = cc.api_http_connection;
const model_error = cc.api_model_error;

const MOCK = "tests/_harness/mock_tls_gateway.py";
const FIRST_TOKEN_HEX = "a" ** 64;
const REFRESHED_TOKEN_HEX = "b" ** 64;
const MESSAGE_BYTES: usize = 256 * 1024;
const TLS_RECORD_PLAINTEXT_BYTES: usize = 16 * 1024;

const Gateway = struct {
    child: platform.process.PipeChild,
    port: u16,
    certificate: []u8,
    line_buffer: [2048]u8 = undefined,

    fn start(allocator: std.mem.Allocator) !?Gateway {
        if (builtin.os.tag == .windows) return null;
        const argv = [_]?[*:0]const u8{ MOCK, null };
        var gateway: Gateway = .{
            .child = platform.process.spawnPipes(&argv, true, null) catch return null,
            .port = 0,
            .certificate = &.{},
        };
        errdefer gateway.stop();
        var first_line: [4096]u8 = undefined;
        const line = gateway.readLineInto(&first_line) orelse {
            gateway.stop();
            return null;
        };
        var fields = std.mem.tokenizeScalar(u8, line, ' ');
        gateway.port = std.fmt.parseInt(u16, fields.next() orelse "", 10) catch return error.TestGatewayGarbled;
        const certificate = fields.next() orelse return error.TestGatewayGarbled;
        if (fields.next() != null) return error.TestGatewayGarbled;
        gateway.certificate = try allocator.dupe(u8, certificate);
        return gateway;
    }

    fn stop(self: *Gateway) void {
        self.child.closeStdin();
        self.child.closeStdout();
        self.child.terminate();
    }

    fn token(self: *const Gateway, allocator: std.mem.Allocator, hex: []const u8) ![]u8 {
        return std.fmt.allocPrint(allocator, "mcpeer-{s}.{s}", .{ hex, self.certificate });
    }

    fn url(self: *const Gateway, allocator: std.mem.Allocator, path: []const u8) ![]u8 {
        return std.fmt.allocPrint(allocator, "https://127.0.0.1:{d}{s}", .{ self.port, path });
    }

    fn readLineInto(self: *Gateway, buffer: []u8) ?[]const u8 {
        var length: usize = 0;
        while (length < buffer.len) {
            var byte: [1]u8 = undefined;
            if (!self.child.pollReadable(30_000) or self.child.read(&byte) != 1) return null;
            if (byte[0] == '\n') return buffer[0..length];
            buffer[length] = byte[0];
            length += 1;
        }
        return null;
    }

    fn nextRequest(self: *Gateway) !Seen {
        const line = self.readLineInto(&self.line_buffer) orelse return error.TestGatewaySilent;
        var fields = std.mem.tokenizeScalar(u8, line, ' ');
        if (!std.mem.eql(u8, fields.next() orelse "", "REQUEST")) return error.TestGatewaySilent;
        var seen: Seen = .{};
        const path = fields.next() orelse return error.TestGatewaySilent;
        seen.path_len = @min(path.len, seen.path.len);
        @memcpy(seen.path[0..seen.path_len], path[0..seen.path_len]);
        seen.length = try std.fmt.parseInt(usize, fields.next() orelse "", 10);
        const digest = fields.next() orelse return error.TestGatewaySilent;
        if (digest.len != seen.sha256.len) return error.TestGatewaySilent;
        @memcpy(&seen.sha256, digest);
        seen.json = std.mem.eql(u8, fields.next() orelse "", "json");
        const credential = fields.next() orelse return error.TestGatewaySilent;
        seen.credential_len = @min(credential.len, seen.credential.len);
        @memcpy(seen.credential[0..seen.credential_len], credential[0..seen.credential_len]);
        return seen;
    }
};

const Seen = struct {
    path: [64]u8 = undefined,
    path_len: usize = 0,
    length: usize = 0,
    sha256: [64]u8 = undefined,
    json: bool = false,
    credential: [16]u8 = undefined,
    credential_len: usize = 0,

    fn pathText(self: *const Seen) []const u8 {
        return self.path[0..self.path_len];
    }

    fn credentialText(self: *const Seen) []const u8 {
        return self.credential[0..self.credential_len];
    }
};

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

fn expectRecordedAsArrived(send: model_error.Send, kind: model_error.SendKind, arrived: Seen) !void {
    try std.testing.expectEqual(kind, send.kind);
    try std.testing.expectEqual(arrived.length, send.body_bytes);
    try std.testing.expectEqualStrings(&arrived.sha256, &std.fmt.bytesToHex(send.body_sha256, .lower));
}

fn expectResentUnchanged(gateway: *Gateway, path: []const u8) !void {
    const refused = try gateway.nextRequest();
    const resent = try gateway.nextRequest();
    const sent = model_error.sends() orelse return error.TestExpectedCapture;
    try std.testing.expectEqual(@as(usize, 2), sent.items.len);
    try expectRecordedAsArrived(sent.items[0], .first, refused);
    try std.testing.expectEqual(@as(?u16, 401), sent.items[0].http_status);
    try std.testing.expectEqualStrings("token_expired", sent.items[0].errorCode() orelse "");
    try expectRecordedAsArrived(sent.items[1], .token_replay, resent);
    try std.testing.expectEqual(@as(?u16, 200), sent.items[1].http_status);
    try std.testing.expectEqualStrings(path, refused.pathText());
    try std.testing.expectEqualStrings(path, resent.pathText());
    try std.testing.expect(refused.length > 4 * TLS_RECORD_PLAINTEXT_BYTES);
    try std.testing.expect(refused.json);
    try std.testing.expectEqualStrings("mcpeer-aaaaaaaa", refused.credentialText());
    try std.testing.expectEqualStrings("mcpeer-bbbbbbbb", resent.credentialText());
    try std.testing.expectEqual(refused.length, resent.length);
    try std.testing.expectEqualStrings(&refused.sha256, &resent.sha256);
    try std.testing.expect(resent.json);
}

test "L2 TLS resend: std's sendBodyComplete writes into the body it sends over TLS; http_connection's leaves it as it was" {
    const a = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var gateway = (try Gateway.start(arena)) orelse return error.SkipZigTest;
    defer gateway.stop();

    var io_runtime = platform.signal.threadedIo(a, .{});
    defer io_runtime.deinit();
    var normal: std.http.Client = .{ .allocator = a, .io = io_runtime.io() };
    defer normal.deinit();
    const body = try varyingText(arena, MESSAGE_BYTES);
    const original = try arena.dupe(u8, body);

    const raw_uri = try std.Uri.parse(try gateway.url(arena, "/raw"));
    const paired_raw = (try http_connection.managerClient(&normal, raw_uri, try gateway.token(arena, FIRST_TOKEN_HEX))) orelse
        return error.TestExpectedManagerClient;
    defer http_connection.releaseManagerClient(paired_raw);
    {
        var request = try paired_raw.request(.POST, raw_uri, .{ .keep_alive = false });
        defer request.deinit();
        try request.sendBodyComplete(body);
        var redirect: [1024]u8 = undefined;
        _ = try http_connection.receiveHead(&request, &redirect);
    }
    _ = try gateway.nextRequest();
    try std.testing.expect(!std.mem.eql(u8, original, body));

    @memcpy(body, original);
    const wrapped_uri = try std.Uri.parse(try gateway.url(arena, "/wrapped"));
    const paired_wrapped = (try http_connection.managerClient(&normal, wrapped_uri, try gateway.token(arena, FIRST_TOKEN_HEX))) orelse
        return error.TestExpectedManagerClient;
    defer http_connection.releaseManagerClient(paired_wrapped);
    {
        var request = try paired_wrapped.request(.POST, wrapped_uri, .{ .keep_alive = false });
        defer request.deinit();
        try http_connection.sendBodyComplete(&request, body);
        var redirect: [1024]u8 = undefined;
        _ = try http_connection.receiveHead(&request, &redirect);
    }
    _ = try gateway.nextRequest();
    try std.testing.expectEqualStrings(original, body);
}

test "L2 TLS resend: the Messages client resends the same bytes after a 401 token_expired" {
    const a = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var gateway = (try Gateway.start(arena)) orelse return error.SkipZigTest;
    defer gateway.stop();

    var io_runtime = platform.signal.threadedIo(a, .{});
    defer io_runtime.deinit();
    const text = try varyingText(arena, MESSAGE_BYTES);
    const messages = [_]cc.types_mod.ApiMessage{
        .{ .role = .user, .content = &[_]cc.types_mod.ApiContent{.{ .text = text }} },
    };

    var client = cc.client_mod.Client.initWithBaseUrl(
        a,
        io_runtime.io(),
        try gateway.token(arena, FIRST_TOKEN_HEX),
        "claude-sonnet-4-20250514",
        try gateway.url(arena, "/v1/messages"),
    );
    defer client.deinit();
    var refresh: Refresh = .{ .allocator = a, .token = try gateway.token(arena, REFRESHED_TOKEN_HEX) };
    client.setRefreshCallback(&refresh, Refresh.issue);
    var capture: model_error.Capture = .{};
    const scope = model_error.Scope.enter(&capture);
    defer scope.exit();

    var response = try client.sendMessageStream(&messages, null, null);
    response.deinit();
    try std.testing.expectEqual(@as(usize, 1), refresh.calls);
    try expectResentUnchanged(&gateway, "/v1/messages");
}

test "L2 TLS resend: the Chat Completions client resends the same bytes after a 401 token_expired" {
    const a = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var gateway = (try Gateway.start(arena)) orelse return error.SkipZigTest;
    defer gateway.stop();

    var io_runtime = platform.signal.threadedIo(a, .{});
    defer io_runtime.deinit();
    const text = try varyingText(arena, MESSAGE_BYTES);
    const messages = [_]cc.types_mod.ApiMessage{
        .{ .role = .user, .content = &[_]cc.types_mod.ApiContent{.{ .text = text }} },
    };

    var client = cc.api_openai.OpenAIClient.init(
        a,
        io_runtime.io(),
        try gateway.token(arena, FIRST_TOKEN_HEX),
        "gpt-4o",
        try gateway.url(arena, "/v1/chat/completions"),
    );
    defer client.deinit();
    var refresh: Refresh = .{ .allocator = a, .token = try gateway.token(arena, REFRESHED_TOKEN_HEX) };
    client.setRefreshCallback(&refresh, Refresh.issue);
    var capture: model_error.Capture = .{};
    const scope = model_error.Scope.enter(&capture);
    defer scope.exit();

    var handle = try client.provider().sendStream(&messages, null, null, null, null, null, "");
    handle.deinit();
    try std.testing.expectEqual(@as(usize, 1), refresh.calls);
    try expectResentUnchanged(&gateway, "/v1/chat/completions");
}
