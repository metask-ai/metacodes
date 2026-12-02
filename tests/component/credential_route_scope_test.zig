//! L2 evidence: a credential is sent only to the provider it belongs to, on
//! the route the session is actually on.
//!
//! The other providers are configured relays in the state root's
//! `config.json`, so every request reaches a MockServer on loopback. Every
//! secret here is a made-up string. Mock transport only: no provider-backed
//! calls.
//!
//! Each section covers a place that handed one provider's credential to
//! another:
//!
//!   * The configured credential pool (`providers.<id>.credentials[]`) was one
//!     list for every provider, so a provider with no key of its own took
//!     another provider's member whenever its profile accepted the kind, and
//!     a route that names an account fell back to another one when that
//!     account's variable was unset.
//!   * A `/model` switch that could not bind left the kernel's selection and
//!     the process's OAuth session on the new provider, and the next turn's
//!     token refresh installed that provider's token on the route the
//!     clients were still on.
//!   * The turn's token refresh followed the kernel's effective selection,
//!     not the route the clients were bound to, so after a pick in the
//!     global or once scope it put the previous route's OAuth token on the
//!     new one, and replaced a key or a pool account a route was bound with.
//!   * The Metask refresh callback stayed on the clients after the session
//!     left the Metask sign-in's route, so another endpoint's 401
//!     `token_expired` was retried with the Metask token, and it answered
//!     with whatever OAuth session the process held.
//!   * A transport's own refresh on a 401 `token_expired` installed and
//!     replayed the refreshed token on whatever route the client had been
//!     moved to while the refresh ran.
//!   * The `/models` key list was fetched with the Metask sign-in from
//!     whatever route the session was on.
//!   * A key picked in that list was installed on whatever route the session
//!     was on.

const std = @import("std");
const harness = @import("harness");
const core = @import("test_core");
const SESSION_KEY = "fake-session-key-0001";
const ANTHROPIC_END_TURN_SSE =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_1\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":1}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";
const TOKEN_EXPIRED_BODY = "{\"error\":{\"code\":\"token_expired\",\"message\":\"expired\"}}";

/// `http://127.0.0.1:<port>`, the origin `urlOwned` puts `/v1/messages` behind.
fn originOf(allocator: std.mem.Allocator, server: *harness.MockServer) ![]u8 {
    const url = try server.urlOwned(allocator);
    return url[0 .. url.len - "/v1/messages".len];
}

fn requestLine(captured: harness.CapturedRequest) []const u8 {
    const end = std.mem.indexOf(u8, captured.raw, "\r\n") orelse captured.raw.len;
    return captured.raw[0..end];
}

fn headerValue(captured: harness.CapturedRequest, name: []const u8) ?[]const u8 {
    var lines = std.mem.splitSequence(u8, captured.raw, "\r\n");
    while (lines.next()) |line| {
        if (line.len == 0) break;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, line[0..colon], " "), name)) continue;
        return std.mem.trim(u8, line[colon + 1 ..], " ");
    }
    return null;
}

/// No request `server` received carries `secret` anywhere. A failure names
/// the request, never the secret.
fn expectNeverSent(server: *harness.MockServer, secret: []const u8) !void {
    for (0..server.requestCount()) |index| {
        const captured = server.requestAt(index) orelse continue;
        if (std.mem.indexOf(u8, captured.raw, secret) != null) {
            std.debug.print("a credential reached the wrong endpoint: {s}\n", .{requestLine(captured)});
            return error.CredentialCrossedProviders;
        }
    }
}

/// Whether `server`'s request `index` carries `secret` as its bearer.
fn sentBearer(server: *harness.MockServer, index: usize, secret: []const u8) bool {
    const captured = server.requestAt(index) orelse return false;
    const value = headerValue(captured, "authorization") orelse return false;
    return std.mem.startsWith(u8, value, "Bearer ") and std.mem.eql(u8, value["Bearer ".len..], secret);
}

/// A refresh callback that moves the client's route before answering, as a
/// `/model` commit from the reply's key thread does mid-refresh.
fn RouteMover(comptime ClientT: type) type {
    return struct {
        client: *ClientT,
        to: []const u8,
        move: bool,

        fn refresh(ctx: *anyopaque, allocator: std.mem.Allocator, stale: []const u8) anyerror![]u8 {
            _ = stale;
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.move) self.client.base_url = self.to;
            return allocator.dupe(u8, "fake-refreshed-token");
        }
    };
}

test "L2 credential scope: a token refreshed while the route moved is not sent on the new route" {
    var first = try harness.MockServer.startHttpCassette(
        &.{ TOKEN_EXPIRED_BODY, ANTHROPIC_END_TURN_SSE },
        &.{ "HTTP/1.1 401 Unauthorized", "HTTP/1.1 200 OK" },
    );
    defer first.stop();
    var moved = try harness.MockServer.startCassette(&.{ANTHROPIC_END_TURN_SSE}, 0);
    defer moved.stop();
    const a = std.testing.allocator;
    const first_url = try first.urlOwned(a);
    defer a.free(first_url);
    const moved_url = try moved.urlOwned(a);
    defer a.free(moved_url);

    var io_runtime = @import("platform").signal.threadedIo(a, .{});
    defer io_runtime.deinit();
    var client = core.client_mod.Client.initWithBaseUrl(a, io_runtime.io(), SESSION_KEY, "claude-sonnet-4-6", first_url);
    defer client.deinit();
    var mover = RouteMover(core.client_mod.Client){ .client = &client, .to = moved_url, .move = true };
    client.setRefreshCallback(@ptrCast(&mover), RouteMover(core.client_mod.Client).refresh);

    const empty: []const core.types_mod.ApiMessage = &.{};
    if (client.sendMessageStream(empty, null, null)) |sent| {
        var response = sent;
        response.deinit();
        try expectNeverSent(moved, "fake-refreshed-token");
        return error.ReplayedOnTheNewRoute;
    } else |err| try std.testing.expectEqual(error.Unauthorized, err);
    try expectNeverSent(moved, "fake-refreshed-token");
    try std.testing.expectEqual(@as(usize, 0), moved.requestCount());
    try std.testing.expectEqualStrings(SESSION_KEY, client.credential.lendable().?);

    // Where the route stayed, the refreshed token is replayed as before.
    var again = try harness.MockServer.startHttpCassette(
        &.{ TOKEN_EXPIRED_BODY, ANTHROPIC_END_TURN_SSE },
        &.{ "HTTP/1.1 401 Unauthorized", "HTTP/1.1 200 OK" },
    );
    defer again.stop();
    const again_url = try again.urlOwned(a);
    defer a.free(again_url);
    client.base_url = again_url;
    mover.move = false;
    var response = try client.sendMessageStream(empty, null, null);
    while (true) {
        const maybe = response.next() catch break;
        const event = maybe orelse break;
        switch (event) {
            .text => |text| a.free(text),
            else => {},
        }
        if (response.done) break;
    }
    response.deinit();
    try std.testing.expect(sentBearer(again, 1, "fake-refreshed-token"));
}

test "L2 credential scope: an OpenAI-wire token refreshed while the route moved is not sent on the new route" {
    const OPENAI_SSE =
        "data: {\"id\":\"chatcmpl-1\",\"object\":\"chat.completion.chunk\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"ok\"},\"finish_reason\":null}]}\n\n" ++
        "data: {\"id\":\"chatcmpl-1\",\"object\":\"chat.completion.chunk\",\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":1,\"completion_tokens\":1}}\n\n" ++
        "data: [DONE]\n\n";
    var first = try harness.MockServer.startHttpCassette(
        &.{ TOKEN_EXPIRED_BODY, OPENAI_SSE },
        &.{ "HTTP/1.1 401 Unauthorized", "HTTP/1.1 200 OK" },
    );
    defer first.stop();
    var moved = try harness.MockServer.startCassette(&.{OPENAI_SSE}, 0);
    defer moved.stop();
    var urls = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer urls.deinit();
    const first_url = try std.fmt.allocPrint(urls.allocator(), "{s}/v1/chat/completions", .{try originOf(urls.allocator(), first)});
    const moved_url = try std.fmt.allocPrint(urls.allocator(), "{s}/v1/chat/completions", .{try originOf(urls.allocator(), moved)});
    const a = std.testing.allocator;

    var io_runtime = @import("platform").signal.threadedIo(a, .{});
    defer io_runtime.deinit();
    var client = core.api_openai.OpenAIClient.init(a, io_runtime.io(), SESSION_KEY, "relay-model", first_url);
    defer client.deinit();
    var mover = RouteMover(core.api_openai.OpenAIClient){ .client = &client, .to = moved_url, .move = true };
    client.setRefreshCallback(@ptrCast(&mover), RouteMover(core.api_openai.OpenAIClient).refresh);

    const messages = [_]core.types_mod.ApiMessage{
        .{ .role = .user, .content = &[_]core.types_mod.ApiContent{.{ .text = "hi" }} },
    };
    if (client.provider().sendStream(&messages, null, null, null, null, null, "")) |sent| {
        var handle = sent;
        handle.deinit();
        try expectNeverSent(moved, "fake-refreshed-token");
        return error.ReplayedOnTheNewRoute;
    } else |err| try std.testing.expectEqual(error.Unauthorized, err);
    try expectNeverSent(moved, "fake-refreshed-token");
    try std.testing.expectEqual(@as(usize, 0), moved.requestCount());
    try std.testing.expectEqualStrings(SESSION_KEY, client.credential.lendable().?);
}

// ── the Metask account's key list ────────────────────────────────────────────
