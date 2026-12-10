//! HTTP token exchange for provider-scoped OAuth (issue #16, delivery slice P1).
//!
//! `provider/oauth.zig` owns the lifecycle — expiry margin, single flight,
//! rotated-refresh persistence — and deliberately performs no I/O, so it stays
//! inside the provider subsystem's dependency boundary. This is the other half:
//! the RFC 6749 `refresh_token` grant over real HTTP, supplied to that module
//! as a function pointer.
//!
//! Keeping the split means every lifecycle test drives a fake exchange and no
//! test needs a network, while the production path is one small, auditable
//! function.

const std = @import("std");
const oauth = @import("../provider/oauth.zig");
const ids = @import("../provider/ids.zig");
const http_status = @import("http_status.zig");
const http_connection = @import("http_connection.zig");
const metask_oauth = @import("metask_oauth.zig");
const deadline_race = @import("deadline_race.zig");
const name_lookup = @import("platform").name_lookup;
const log = @import("metacodes-base").util.log;

pub const Slug = ids.Slug;

pub const EXCHANGE_TIMEOUT_MS: u32 = 30_000;

/// Where to exchange, and as whom. Borrowed for the duration of the call.
pub const Endpoint = struct {
    token_url: []const u8,
    client_id: []const u8,
};

pub const HttpExchange = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    endpoint: Endpoint,
    timeout_ms: u32 = EXCHANGE_TIMEOUT_MS,

    pub fn exchange(self: *HttpExchange) oauth.Exchange {
        return .{ .ctx = @ptrCast(self), .run = run };
    }

    fn run(
        ctx: *anyopaque,
        _: Slug,
        refresh_token: []const u8,
        arena: std.mem.Allocator,
    ) oauth.OAuthError!oauth.RefreshOutcome {
        const self: *HttpExchange = @ptrCast(@alignCast(ctx));

        const body = buildFormBody(arena, self.endpoint.client_id, refresh_token) catch
            return error.OutOfMemory;
        const answer = try post(self.allocator, self.io, self.timeout_ms, .{
            .url = self.endpoint.token_url,
            .content_type = "application/x-www-form-urlencoded",
            .body = body,
        }, arena);

        // A non-2xx answer is classified by the provider's own rule: an
        // `invalid_grant` is terminal (the user must log in again) and must not
        // be retried as though the network hiccuped.
        // Any 2xx is a successful grant. `isOk()` is 200-only, and a token
        // endpoint answering 201 is unusual but not a failure.
        if (answer.status < 200 or answer.status >= 300) return oauth.classifyTokenError(answer.status, answer.payload);
        return oauth.parseTokenResponse(arena, answer.payload);
    }
};

/// Metask's JSON refresh exchange: `{grant_type,refresh_token,client_id}`,
/// as JSON rather than an RFC 6749 form (#527).
pub const MetaskHttpExchange = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    token_url: []const u8,
    timeout_ms: u32 = EXCHANGE_TIMEOUT_MS,

    pub fn exchange(self: *MetaskHttpExchange) oauth.Exchange {
        return .{ .ctx = @ptrCast(self), .run = run };
    }

    fn run(ctx: *anyopaque, _: Slug, refresh_token: []const u8, arena: std.mem.Allocator) oauth.OAuthError!oauth.RefreshOutcome {
        const self: *MetaskHttpExchange = @ptrCast(@alignCast(ctx));
        const body = metask_oauth.refreshRequestBody(arena, refresh_token) catch
            return error.OutOfMemory;
        const answer = try post(self.allocator, self.io, self.timeout_ms, .{
            .url = self.token_url,
            .content_type = "application/json",
            .body = body,
        }, arena);
        if (answer.status < 200 or answer.status >= 300) return oauth.classifyTokenError(answer.status, answer.payload);
        const outcome = try oauth.parseTokenResponse(arena, answer.payload);
        // Metask invalidates the presented refresh token and returns a new one
        // on every successful refresh. Treating an omitted field as "keep the
        // old token" (the generic RFC-6749 behavior) would persist a dead
        // token and turn the next refresh into an avoidable re-login.
        if (outcome.refresh_token == null) return error.MalformedTokenResponse;
        return outcome;
    }
};

const Grant = struct {
    url: []const u8,
    content_type: []const u8,
    body: []const u8,
};

const Answer = struct {
    status: u16,
    payload: []u8,
};

fn post(
    allocator: std.mem.Allocator,
    io: std.Io,
    timeout_ms: u32,
    grant: Grant,
    arena: std.mem.Allocator,
) oauth.OAuthError!Answer {
    const answer = deadline_race.run(io, timeout_ms, postOnce, .{ allocator, io, grant, arena }, discardLate) catch |err| switch (err) {
        error.TimedOut => {
            log.warn("oauth", "token endpoint gave no answer within {d}ms; the exchange gave up", .{timeout_ms});
            return error.RefreshFailed;
        },
        error.Unavailable => return error.RefreshFailed,
    };
    return answer;
}

fn discardLate(_: deadline_race.Args(postOnce), _: deadline_race.Answer(postOnce)) void {}

fn postOnce(
    allocator: std.mem.Allocator,
    io: std.Io,
    grant: Grant,
    arena: std.mem.Allocator,
) oauth.OAuthError!Answer {
    const uri = std.Uri.parse(grant.url) catch return error.RefreshFailed;

    var client = std.http.Client{ .allocator = allocator, .io = name_lookup.cancelable(io) };
    defer client.deinit();

    const headers = [_]std.http.Header{
        .{ .name = "content-type", .value = grant.content_type },
        .{ .name = "accept", .value = "application/json" },
    };
    var request = client.request(.POST, uri, .{
        // Only the token endpoint can answer a grant it received.
        .redirect_behavior = http_status.no_redirects,
        .extra_headers = &headers,
    }) catch return error.RefreshFailed;
    defer request.deinit();

    http_connection.sendBodyComplete(&request, grant.body) catch return error.RefreshFailed;
    var redirect_buffer: [4096]u8 = undefined;
    const response = http_connection.receiveHead(&request, &redirect_buffer) catch return error.RefreshFailed;
    // The wire status crosses into process code only through this boundary:
    // `std.http.Status` is non-exhaustive, and an unnamed-but-valid status
    // would panic on `@tagName`.
    const status = http_status.ResponseStatus.capture(&response);

    var transfer_buffer: [8192]u8 = undefined;
    const reader = http_connection.bodyReader(&response, &transfer_buffer);
    const payload = reader.allocRemaining(arena, std.Io.Limit.limited(256 * 1024)) catch
        return error.RefreshFailed;
    return .{ .status = status.code, .payload = payload };
}

pub fn metaskAccessToken(session: *oauth.Session, io: std.Io, now_seconds: i64, timeout_ms: u32) oauth.OAuthError![]u8 {
    var site_buf: [1024]u8 = undefined;
    const token_url = metask_oauth.tokenUrl(metask_oauth.siteUrl(), &site_buf) catch return error.RefreshFailed;
    var exchange = MetaskHttpExchange{ .allocator = session.allocator, .io = io, .token_url = token_url, .timeout_ms = timeout_ms };
    return session.accessToken(now_seconds, exchange.exchange());
}

fn buildFormBody(
    arena: std.mem.Allocator,
    client_id: []const u8,
    refresh_token: []const u8,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, "grant_type=refresh_token&client_id=");
    try appendEncoded(arena, &out, client_id);
    try out.appendSlice(arena, "&refresh_token=");
    try appendEncoded(arena, &out, refresh_token);
    return out.items;
}

fn appendEncoded(arena: std.mem.Allocator, out: *std.ArrayList(u8), text: []const u8) !void {
    for (text) |byte| {
        const unreserved = (byte >= 'a' and byte <= 'z') or
            (byte >= 'A' and byte <= 'Z') or
            (byte >= '0' and byte <= '9') or
            byte == '-' or byte == '.' or byte == '_' or byte == '~';
        if (unreserved) {
            try out.append(arena, byte);
        } else {
            const escaped = try std.fmt.allocPrint(arena, "%{X:0>2}", .{byte});
            try out.appendSlice(arena, escaped);
        }
    }
}

test "the form body encodes a token that contains reserved characters" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const body = try buildFormBody(arena.allocator(), "app/one", "tok+en/with=chars&more");
    // An unencoded `&` would truncate the token and the server would report an
    // invalid grant for a token that is actually fine.
    try std.testing.expectEqualStrings(
        "grant_type=refresh_token&client_id=app%2Fone&refresh_token=tok%2Ben%2Fwith%3Dchars%26more",
        body,
    );
}

test "Metask refresh body is JSON and names the client (#527)" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ex = MetaskHttpExchange{ .allocator = a, .io = undefined, .token_url = "http://localhost/token" };
    _ = ex;
    // Keep this assertion transport-free; the exact helper is also exercised
    // by the production exchange before any socket is opened.
    const body = @import("metask_oauth.zig").refreshRequestBody(arena.allocator(), "mrt-1") catch unreachable;
    try std.testing.expect(std.mem.indexOf(u8, body, "\"client_id\":\"metacodes\"") != null);
}
