//! Provider catalog fetching (issue #16, delivery slice P1).
//!
//! `provider/host.zig` ingests catalog *documents* and deliberately cannot
//! fetch them: the provider subsystem must not depend on a transport, which is
//! what keeps `zig build test:provider` able to compile it from a root reaching
//! only `std`, `types.zig`, `util/model.zig`, and `platform`.
//!
//! This is the fetching half. It performs plain authenticated GETs and hands
//! the bytes back; the parsing, offer construction, and events are identical to
//! ingesting the same document from disk, so a catalog refreshed over the
//! network and one refreshed by `curl > file` produce the same offers.

const std = @import("std");
const http_status = @import("http_status.zig");
const http_connection = @import("http_connection.zig");
const http_proxy = @import("http_proxy.zig");
const log = @import("metacodes-base").util.log;
const models_pages = @import("models_pages.zig");
const auth_header = @import("auth_header.zig");
const deadline_race = @import("deadline_race.zig");
const util_time = @import("metacodes-base").util.time;
const name_lookup = @import("platform").name_lookup;

pub const FetchError = error{
    OutOfMemory,
    InvalidUrl,
    RequestFailed,
    /// The credential was refused. Distinct from the rest because it is the one
    /// a retry cannot fix and the user has to act on.
    Unauthorized,
    /// Throttled. A retry is the right response, later.
    RateLimited,
    /// Any other non-2xx answer.
    HttpError,
    /// Larger than a catalog has any business being. An unbounded read from a
    /// URL in a config file is a memory-exhaustion vector.
    TooLarge,
    Interrupted,
    TimedOut,
};

pub const DEFAULT_TIMEOUT_MS: u32 = 60_000;

/// `Request.extra_headers` a GET carries at most.
pub const MAX_EXTRA_HEADERS = 2;

/// Documents above this are refused. OpenRouter's full `/models` is a few
/// hundred kilobytes; 8 MB is generous and still bounded.
pub const MAX_DOCUMENT_BYTES: usize = 8 * 1024 * 1024;

pub const Request = struct {
    url: []const u8,
    /// Optional bearer credential. Catalog endpoints are usually public;
    /// per-account pricing needs one. A request that carries one does not
    /// follow redirects (see `fetch`).
    bearer: ?[]const u8 = null,
    /// A credential placed the way its provider takes it (`AuthScheme`):
    /// Gemini's `x-goog-api-key`, a relay's `x-api-key`. The alternative to
    /// `bearer` (set one of the two); like it, it stops redirects.
    credential: ?Credential = null,
    /// Headers the endpoint needs besides the credential: an Anthropic model
    /// listing's `anthropic-version` (`provider/model_listing.zig`).
    extra_headers: []const std.http.Header = &.{},
    progress: ?*std.atomic.Value(u64) = null,
    timeout_ms: u32 = DEFAULT_TIMEOUT_MS,
    deadline_ms: ?u32 = null,

    /// The credential the request carries, whichever field holds it.
    fn carried(self: Request) ?Credential {
        if (self.credential) |value| return value;
        const secret = self.bearer orelse return null;
        return .{ .scheme = .bearer, .secret = secret };
    }
};

/// A secret and where the provider reads it (`provider/credential.zig`).
pub const Credential = struct {
    scheme: auth_header.AuthScheme,
    secret: []const u8,
};

/// The document. The status is not returned: a 2xx is the only success, and
/// every failure is already distinguished by the error itself.
pub const Response = struct {
    /// Owned by the caller.
    body: []u8,
    complete: bool = true,
};

/// What a GET answered, whatever the status: a key check reads why a key was
/// refused from the body (Gemini answers a wrong key with 400 and
/// `API_KEY_INVALID`), which `fetch` reduces to an error.
pub const Answer = struct {
    status: u16,
    /// Owned by the caller.
    body: []u8,
};

/// GET one catalog document.
pub fn fetch(
    allocator: std.mem.Allocator,
    io: std.Io,
    request: Request,
) FetchError!Response {
    const answer = try fetchAnswer(allocator, io, request);
    if (answer.status >= 200 and answer.status < 300) return .{ .body = answer.body };
    allocator.free(answer.body);
    return switch (answer.status) {
        401, 403 => error.Unauthorized,
        429 => error.RateLimited,
        else => error.HttpError,
    };
}

/// GET `request.url` and return the status with the body, a refusal's
/// included. Errors are the ones no status explains: the URL, the transport,
/// the size, the credential's placement.
pub fn fetchAnswer(
    allocator: std.mem.Allocator,
    io: std.Io,
    request: Request,
) FetchError!Answer {
    const answer = deadline_race.run(io, request.timeout_ms, exchange, .{ allocator, io, request }, discardLate) catch |err| return switch (err) {
        error.TimedOut => error.TimedOut,
        error.Unavailable => error.RequestFailed,
    };
    return answer;
}

fn discardLate(args: deadline_race.Args(exchange), late: deadline_race.Answer(exchange)) void {
    const answer = late catch return;
    args[0].free(answer.body);
}

fn exchange(
    allocator: std.mem.Allocator,
    io: std.Io,
    request: Request,
) FetchError!Answer {
    const uri = std.Uri.parse(request.url) catch return error.InvalidUrl;

    var client = std.http.Client{ .allocator = allocator, .io = name_lookup.cancelable(io) };
    defer client.deinit();

    const credential = request.carried();
    var authorization: ?auth_header.Header = null;
    defer if (authorization) |header| {
        std.crypto.secureZero(u8, header.value);
        allocator.free(header.value);
    };
    if (request.extra_headers.len > MAX_EXTRA_HEADERS) return error.RequestFailed;
    var headers: [2 + MAX_EXTRA_HEADERS]std.http.Header = undefined;
    var header_count: usize = 0;
    headers[header_count] = .{ .name = "accept", .value = "application/json" };
    header_count += 1;
    for (request.extra_headers) |header| {
        headers[header_count] = header;
        header_count += 1;
    }
    if (credential) |value| {
        authorization = auth_header.build(allocator, value.scheme, value.secret) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // A placement this GET cannot make (a signed request) or nothing
            // to place: it is not sent without the credential instead.
            error.SignedAdapterRequired, error.EmptyCredentialMaterial => return error.RequestFailed,
        };
        headers[header_count] = .{ .name = authorization.?.name, .value = authorization.?.value };
        header_count += 1;
    }

    const manager = http_connection.managerClient(&client, uri, if (authorization) |header| header.value else "") catch return error.RequestFailed;
    defer http_connection.releaseManagerClient(manager);
    var proxy_diag: http_proxy.Diagnostic = .{};
    const proxied = if (manager == null) http_proxy.openClient(&client, uri, &proxy_diag) catch |err| {
        log.warn("catalog", "proxy setup failed ({s}): {s}", .{ proxy_diag.variable, @errorName(err) });
        return error.RequestFailed;
    } else null;
    defer http_proxy.releaseClient(proxied);
    const transport = manager orelse if (proxied) |p| &p.client else &client;
    var http_request = transport.request(.GET, uri, .{
        .extra_headers = headers[0..header_count],
        // std's client re-sends `extra_headers` on every redirect hop,
        // whatever host it points at, and in 0.16 never sends
        // `privileged_headers` at all. A credential therefore never follows a
        // redirect: the 3xx is answered as the non-2xx it is (`HttpError`).
        // That also keeps a key check honest — a host that never saw the key
        // has nothing to say about it.
        .redirect_behavior = if (credential == null) @enumFromInt(3) else .unhandled,
    }) catch |err| {
        if (proxied) |p| log.warn("catalog", "proxy request failed ({s}): {s}", .{ p.variable, @errorName(err) });
        return error.RequestFailed;
    };
    defer http_request.deinit();

    http_connection.sendBodiless(&http_request) catch return error.RequestFailed;
    var redirect_buffer: [4096]u8 = undefined;
    const response = http_connection.receiveHead(&http_request, &redirect_buffer) catch return error.RequestFailed;
    const status = http_status.ResponseStatus.capture(&response);
    const announced = response.head.content_length;

    var transfer_buffer: [16384]u8 = undefined;
    const reader = http_connection.bodyReader(&response, &transfer_buffer);
    var count_buffer: [4096]u8 = undefined;
    var counting: CountingReader = undefined;
    const source = if (request.progress) |counter| blk: {
        counting = .init(reader, counter, &count_buffer);
        break :blk &counting.interface;
    } else reader;
    const body = source.allocRemaining(allocator, std.Io.Limit.limited(MAX_DOCUMENT_BYTES)) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.StreamTooLong => error.TooLarge,
        error.ReadFailed => error.Interrupted,
    };
    if (status.code >= 200 and status.code < 300) if (announced) |length| if (body.len < length) {
        allocator.free(body);
        return error.Interrupted;
    };
    return .{ .status = status.code, .body = body };
}

const CountingReader = struct {
    inner: *std.Io.Reader,
    counter: *std.atomic.Value(u64),
    interface: std.Io.Reader,

    fn init(inner: *std.Io.Reader, counter: *std.atomic.Value(u64), buffer: []u8) CountingReader {
        return .{
            .inner = inner,
            .counter = counter,
            .interface = .{
                .vtable = &.{ .stream = stream },
                .buffer = buffer,
                .seek = 0,
                .end = 0,
            },
        };
    }

    fn stream(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const self: *CountingReader = @fieldParentPtr("interface", r);
        const n = try self.inner.stream(w, limit);
        _ = self.counter.fetchAdd(n, .monotonic);
        return n;
    }
};

/// GET a `/v1/models` list and every page after it (`has_more` + `last_id`,
/// see `models_pages.zig`), as one document. A single-page list comes back
/// byte for byte; a continuation that fails keeps the pages already read
/// rather than discarding the whole list.
pub fn fetchModelPages(
    allocator: std.mem.Allocator,
    io: std.Io,
    request: Request,
) FetchError!Response {
    const started_ms = util_time.nowMs();
    const first = try fetch(allocator, io, pageRequest(request, request.url, started_ms) orelse return error.TimedOut);
    var pages: std.ArrayList([]u8) = .empty;
    defer {
        for (pages.items) |page| allocator.free(page);
        pages.deinit(allocator);
    }
    pages.append(allocator, first.body) catch {
        allocator.free(first.body);
        return error.OutOfMemory;
    };
    var complete = true;
    while (true) {
        const cursor = switch (try models_pages.inspectPage(allocator, pages.items[pages.items.len - 1])) {
            .done => break,
            .next => |c| c,
            .incomplete => {
                complete = false;
                if (pages.items.len > 1) {
                    if (pages.pop()) |bytes| allocator.free(bytes);
                }
                break;
            },
        };
        defer allocator.free(cursor);
        if (pages.items.len >= models_pages.MAX_PAGES) {
            complete = false;
            break;
        }
        const url = try models_pages.continuationUrl(allocator, request.url, cursor);
        defer allocator.free(url);
        const page = pageRequest(request, url, started_ms) orelse {
            complete = false;
            break;
        };
        const next = fetch(allocator, io, .{ .url = page.url, .bearer = page.bearer, .credential = page.credential, .extra_headers = page.extra_headers, .timeout_ms = page.timeout_ms }) catch {
            complete = false;
            break;
        };
        pages.append(allocator, next.body) catch {
            allocator.free(next.body);
            return error.OutOfMemory;
        };
    }
    if (pages.items.len == 1) {
        const only = pages.items[0];
        pages.clearRetainingCapacity();
        return .{ .body = only, .complete = complete };
    }
    return .{ .body = try models_pages.merge(allocator, pages.items), .complete = complete };
}

fn pageRequest(request: Request, url: []const u8, started_ms: i64) ?Request {
    var page = request;
    page.url = url;
    const budget = request.deadline_ms orelse return page;
    const elapsed = util_time.nowMs() - started_ms;
    if (elapsed >= budget) return null;
    page.timeout_ms = @intCast(@as(i64, budget) - elapsed);
    return page;
}

test "fetchModelPages marks response incomplete when a continuation page fails and complete when all pages succeed" {
    const platform = @import("platform");
    const net = platform.net;
    const PageServer = struct {
        listener: net.Socket,
        port: u16,
        answers: []const []const u8,

        fn serve(self: *@This()) void {
            for (self.answers) |reply| {
                const conn = net.acceptConn(self.listener) orelse return;
                defer net.closeSocket(conn);
                var req_buf: [2048]u8 = undefined;
                var total: usize = 0;
                while (std.mem.indexOf(u8, req_buf[0..total], "\r\n\r\n") == null and total < req_buf.len) {
                    const n = net.recv(conn, req_buf[total..]);
                    if (n < 0 and net.lastSocketFailure() == .interrupted) continue;
                    if (n <= 0) break;
                    total += @intCast(n);
                }
                var sent: usize = 0;
                while (sent < reply.len) {
                    const n = net.send(conn, reply[sent..]);
                    if (n < 0 and net.lastSocketFailure() == .interrupted) continue;
                    if (n <= 0) break;
                    sent += @intCast(n);
                }
            }
        }
    };

    const page_one = "{\"object\":\"list\",\"data\":[{\"id\":\"m1\"}],\"has_more\":true,\"last_id\":\"m1\"}";
    const page_two = "{\"object\":\"list\",\"data\":[{\"id\":\"m2\"}],\"has_more\":false}";
    const bad_json = "not json at all";
    const missing_cursor = "{\"object\":\"list\",\"data\":[{\"id\":\"m2\"}],\"has_more\":true}";
    const ok_one = std.fmt.comptimePrint("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ page_one.len, page_one });
    const ok_two = std.fmt.comptimePrint("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ page_two.len, page_two });
    const ok_bad_json = std.fmt.comptimePrint("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ bad_json.len, bad_json });
    const ok_missing_cursor = std.fmt.comptimePrint("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ missing_cursor.len, missing_cursor });
    const fail_two = "HTTP/1.1 500 Internal Server Error\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";

    var io_runtime = platform.signal.threadedIo(std.testing.allocator, .{});
    defer io_runtime.deinit();

    {
        const bound = try net.listenLoopback(0, 4);
        defer net.closeSocket(bound.sock);
        var server = PageServer{ .listener = bound.sock, .port = bound.port, .answers = &.{ ok_one, fail_two } };
        const thread = try std.Thread.spawn(.{}, PageServer.serve, .{&server});
        defer thread.join();
        var url_buf: [64]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/v1/models", .{bound.port});
        const res = try fetchModelPages(std.testing.allocator, io_runtime.io(), .{ .url = url, .bearer = "sk-test", .timeout_ms = 5_000, .deadline_ms = 5_000 });
        defer std.testing.allocator.free(res.body);
        try std.testing.expect(!res.complete);
        try std.testing.expectEqualStrings(page_one, res.body);
    }

    {
        const bound = try net.listenLoopback(0, 4);
        defer net.closeSocket(bound.sock);
        var server = PageServer{ .listener = bound.sock, .port = bound.port, .answers = &.{ ok_one, ok_bad_json } };
        const thread = try std.Thread.spawn(.{}, PageServer.serve, .{&server});
        defer thread.join();
        var url_buf: [64]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/v1/models", .{bound.port});
        const res = try fetchModelPages(std.testing.allocator, io_runtime.io(), .{ .url = url, .bearer = "sk-test", .timeout_ms = 5_000, .deadline_ms = 5_000 });
        defer std.testing.allocator.free(res.body);
        try std.testing.expect(!res.complete);
        try std.testing.expectEqualStrings(page_one, res.body);
    }

    {
        const bound = try net.listenLoopback(0, 4);
        defer net.closeSocket(bound.sock);
        var server = PageServer{ .listener = bound.sock, .port = bound.port, .answers = &.{ ok_one, ok_missing_cursor } };
        const thread = try std.Thread.spawn(.{}, PageServer.serve, .{&server});
        defer thread.join();
        var url_buf: [64]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/v1/models", .{bound.port});
        const res = try fetchModelPages(std.testing.allocator, io_runtime.io(), .{ .url = url, .bearer = "sk-test", .timeout_ms = 5_000, .deadline_ms = 5_000 });
        defer std.testing.allocator.free(res.body);
        try std.testing.expect(!res.complete);
        try std.testing.expectEqualStrings(page_one, res.body);
    }

    {
        const bound = try net.listenLoopback(0, 4);
        defer net.closeSocket(bound.sock);
        var server = PageServer{ .listener = bound.sock, .port = bound.port, .answers = &.{ ok_one, ok_two } };
        const thread = try std.Thread.spawn(.{}, PageServer.serve, .{&server});
        defer thread.join();
        var url_buf: [64]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/v1/models", .{bound.port});
        const res = try fetchModelPages(std.testing.allocator, io_runtime.io(), .{ .url = url, .bearer = "sk-test", .timeout_ms = 5_000, .deadline_ms = 5_000 });
        defer std.testing.allocator.free(res.body);
        try std.testing.expect(res.complete);
        try std.testing.expect(std.mem.indexOf(u8, res.body, "\"m1\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, res.body, "\"m2\"") != null);
    }
}
