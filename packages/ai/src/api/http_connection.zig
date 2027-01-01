//! Sending a std.http request without handing a broken connection back to the
//! client's pool, and without accepting a body its caller cannot read.
//!
//! `Request.deinit` (Zig 0.16) returns the connection to the pool unless it is
//! marked `closing`, and it counts a request that never received a response
//! head (`reader.state == .ready`) as reusable. `receiveHead` marks the
//! connection when its read fails; a failed send marks nothing. A connection
//! the peer reset in the middle of a request body therefore goes back to the
//! pool, the next request to that host takes it again, its first write fails
//! at once, and so does every retry after it: the client never opens another
//! connection for the rest of the process. `keep_alive = false` does not
//! prevent it, because std applies that option only once a head arrives.
//!
//! Seen 2026-10-29: a 2.5 MB Messages request cut off 71 s into its upload
//! left a TUI failing every later request in 4 ms, ten retries a message, with
//! no new TCP connection, while a fresh process on the same network worked.
//!
//! Content coding (#467). A std.http request accepts `gzip` and `deflate`
//! answers by default: it advertises them in `accept-encoding`, and
//! `receiveHead` takes an answer in either. Nothing in `src/` decodes one.
//! Every body is read as sent, through `Response.reader` or
//! `Reader.bodyReader`, which return the bytes as they are on the wire.
//! DeepSeek honoured the default: the SSE line reader got gzip, found no
//! event in it, and every stream ended as `StreamIncomplete`. Error bodies
//! were just as unreadable, so an overflow was not seen as one. The model
//! clients now omit the header (#468), but that alone leaves the set
//! `receiveHead` checks the answer against at gzip and deflate. Both functions
//! below make a request accept the identity coding only, so a server that
//! compresses anyway fails there, with `error.HttpContentEncodingUnsupported`,
//! before any parser sees the body.
//!
//! Identity. A request whose caller names no `user-agent` says it is
//! metacodes (`metacodes/<semver>`), not std's `zig/<version> (std.http)`.
//! Vendors tell coding tools apart by this header, some of them refuse a
//! client they do not recognise, and their terms forbid a forged one (Kimi
//! Code's community guidelines, for one); an honest name is the only one a
//! vendor can be asked to admit. A caller's own `.override` or `.omit` stays
//! as it is (the OTLP exporter names itself `metacodes-otlp`).
//!
//! Every request in `src/` sends through these two functions instead of the
//! `Request` methods of the same names; a source guard in
//! tests/component/http_send_failure_test.zig keeps it that way.
//!
//! Connection (#573). The model clients ask the server to keep the
//! connection open, and close it themselves. They set `keep_alive = false`,
//! so std closes the socket in `Request.deinit` and never pools it (a stale
//! pooled connection is what that option avoids). At `.default`, though, std
//! also writes `connection: close`, and a server told so closes right after
//! the last byte. Behind a transparent proxy that close can overtake bytes the
//! proxy has not forwarded yet: on 2026-11-18 it cut the end off 3% to 23% of
//! real Responses streams, and the end was the terminal event, so the whole
//! turn was sent again and charged again. `keepServerOpen` makes those
//! requests say `connection: keep-alive` instead: the server leaves the
//! connection open, the client reads what it needs (a stream's terminal event,
//! or the end of a framed body) and closes it.

const std = @import("std");
const version = @import("metacodes-base").version;
const util_time = @import("metacodes-base").util.time;
const AbortSignal = @import("metacodes-base").util.abort.AbortSignal;
const http_status = @import("http_status.zig");

const Request = std.http.Client.Request;
const Response = std.http.Client.Response;

pub const DEFAULT_CONNECT_TIMEOUT_MS: u64 = 30_000;

pub const OpenRequestError = std.http.Client.RequestError || error{Aborted};
pub const OpenRequestTimeoutError = OpenRequestError || error{ConnectionTimedOut};

const ABORT_POLL_MS: i64 = 20;

const WaitOutcome = enum { aborted, timed_out };

const OpenRace = union(enum) {
    request: std.http.Client.RequestError!Request,
    stopped: std.Io.Cancelable!WaitOutcome,
};

/// Open an HTTP request, racing `transport.request` against `abort` when an
/// `AbortSignal` is supplied.
///
/// With `abort == null`, delegates directly to `transport.request` with zero
/// extra overhead. With `abort != null`, a stalled DNS lookup (when
/// `transport.io` wraps `platform.name_lookup.cancelable`) or other
/// `std.Io`-cancelable request setup step is canceled promptly via
/// `std.Io.Select`, returning `error.Aborted` only after the request task has
/// fully unwound and any late `Request` has been closed and deinitialized.
pub fn openRequest(
    transport: *std.http.Client,
    method: std.http.Method,
    uri: std.Uri,
    options: std.http.Client.RequestOptions,
    abort: ?*const AbortSignal,
) OpenRequestError!Request {
    return openRequestWithTimeout(transport, method, uri, options, abort, 0) catch |err| switch (err) {
        error.ConnectionTimedOut => unreachable,
        else => |e| return e,
    };
}

pub fn openRequestWithTimeout(
    transport: *std.http.Client,
    method: std.http.Method,
    uri: std.Uri,
    options: std.http.Client.RequestOptions,
    abort: ?*const AbortSignal,
    timeout_ms: u64,
) OpenRequestTimeoutError!Request {
    if (abort) |signal| try signal.throwIfAborted();
    if (abort == null and timeout_ms == 0) return transport.request(method, uri, options);

    var results: [2]OpenRace = undefined;
    var race = std.Io.Select(OpenRace).init(transport.io, &results);
    race.concurrent(.stopped, waitForAbortOrTimeout, .{ transport.io, abort, timeout_ms }) catch {
        return openRequestDirect(transport, method, uri, options, abort);
    };
    race.concurrent(.request, openRequestTask, .{ transport, method, uri, options }) catch {
        race.cancelDiscard();
        return openRequestDirect(transport, method, uri, options, abort);
    };

    const first = race.await() catch |err| {
        drainOpenRace(&race);
        if (abort) |signal| if (signal.isAborted()) return error.Aborted;
        return err;
    };
    switch (first) {
        .stopped => |stopped_res| {
            drainOpenRace(&race);
            if (abort) |signal| if (signal.isAborted()) return error.Aborted;
            const outcome = stopped_res catch |err| return err;
            return switch (outcome) {
                .aborted => error.Aborted,
                .timed_out => error.ConnectionTimedOut,
            };
        },
        .request => |req_res| {
            race.cancelDiscard();
            if (req_res) |req| {
                if (abort) |signal| if (signal.isAborted()) {
                    closeDiscardedRequest(req);
                    return error.Aborted;
                };
                return req;
            } else |err| {
                if (abort) |signal| if (signal.isAborted()) return error.Aborted;
                return err;
            }
        },
    }
}

fn openRequestTask(
    transport: *std.http.Client,
    method: std.http.Method,
    uri: std.Uri,
    options: std.http.Client.RequestOptions,
) std.http.Client.RequestError!Request {
    return transport.request(method, uri, options);
}

fn openRequestDirect(
    transport: *std.http.Client,
    method: std.http.Method,
    uri: std.Uri,
    options: std.http.Client.RequestOptions,
    abort: ?*const AbortSignal,
) OpenRequestError!Request {
    if (abort) |signal| try signal.throwIfAborted();
    const req = transport.request(method, uri, options) catch |err| {
        if (abort) |signal| if (signal.isAborted()) return error.Aborted;
        return err;
    };
    if (abort) |signal| if (signal.isAborted()) {
        closeDiscardedRequest(req);
        return error.Aborted;
    };
    return req;
}

fn waitForAbortOrTimeout(
    io: std.Io,
    abort: ?*const AbortSignal,
    timeout_ms: u64,
) std.Io.Cancelable!WaitOutcome {
    if (abort) |signal| {
        if (signal.isAborted()) return .aborted;
        if (timeout_ms == 0) {
            while (!signal.isAborted()) {
                try util_time.sleepAtLeast(io, .{ .raw = .fromMilliseconds(ABORT_POLL_MS), .clock = .awake });
            }
            return .aborted;
        }
        const deadline_ns = util_time.nowNs() + @as(i128, timeout_ms) * std.time.ns_per_ms;
        while (!signal.isAborted()) {
            const remaining_ns = deadline_ns - util_time.nowNs();
            if (remaining_ns <= 0) return .timed_out;
            const remaining_ms: i64 = @intCast(@min(
                @as(i128, ABORT_POLL_MS),
                @divTrunc(remaining_ns + std.time.ns_per_ms - 1, std.time.ns_per_ms),
            ));
            try util_time.sleepAtLeast(io, .{ .raw = .fromMilliseconds(remaining_ms), .clock = .awake });
        }
        return .aborted;
    }
    const sleep_ms: i64 = @intCast(@min(timeout_ms, @as(u64, std.math.maxInt(i64))));
    try util_time.sleepAtLeast(io, .{ .raw = .fromMilliseconds(sleep_ms), .clock = .awake });
    return .timed_out;
}

fn drainOpenRace(race: *std.Io.Select(OpenRace)) void {
    while (race.cancel()) |late| switch (late) {
        .request => |req_res| if (req_res) |req| closeDiscardedRequest(req) else |_| {},
        .stopped => {},
    };
}

fn closeDiscardedRequest(req: Request) void {
    var late = req;
    if (late.connection) |connection| connection.closing = true;
    late.deinit();
}

pub fn managerClient(normal: *std.http.Client, uri: std.Uri, auth: []const u8) !?*std.http.Client {
    const value = if (std.mem.startsWith(u8, auth, "Bearer ")) auth["Bearer ".len..] else auth;
    if (!std.mem.startsWith(u8, value, "mcpeer-")) return null;
    var host_buffer: [std.Io.net.HostName.max_len]u8 = undefined;
    const host = uri.getHost(&host_buffer) catch return error.InvalidManagerEndpoint;
    if (!std.mem.eql(u8, uri.scheme, "https") or !std.mem.eql(u8, host.bytes, "127.0.0.1"))
        return error.InvalidManagerEndpoint;
    const split = "mcpeer-".len + 64;
    if (value.len <= split + 1 or value[split] != '.') return error.InvalidManagerCertificate;
    const encoded = value[split + 1 ..];
    const decoder = std.base64.url_safe_no_pad.Decoder;
    const size = decoder.calcSizeForSlice(encoded) catch return error.InvalidManagerCertificate;
    if (size > 3072) return error.InvalidManagerCertificate;
    const paired = try normal.allocator.create(std.http.Client);
    paired.* = .{ .allocator = normal.allocator, .io = normal.io };
    errdefer releaseManagerClient(paired);
    const der = try paired.ca_bundle.bytes.addManyAsSlice(normal.allocator, size);
    decoder.decode(der, encoded) catch return error.InvalidManagerCertificate;
    const now = std.Io.Clock.real.now(paired.io);
    paired.ca_bundle.parseCert(paired.allocator, 0, now.toSeconds()) catch return error.InvalidManagerCertificate;
    if (paired.ca_bundle.map.count() != 1) return error.InvalidManagerCertificate;
    paired.now = now;
    return paired;
}

pub fn releaseManagerClient(client: ?*std.http.Client) void {
    if (client) |paired| {
        const allocator = paired.allocator;
        paired.deinit();
        allocator.destroy(paired);
    }
}

/// What a request says it is when its caller names nothing else.
pub const user_agent = "metacodes/" ++ version.semver;

/// The codings a request accepts: identity only (see the module comment).
const identity_only = blk: {
    var codings: @TypeOf(Request.default_accept_encoding) = @splat(false);
    codings[@intFromEnum(std.http.ContentEncoding.identity)] = true;
    break :blk codings;
};

/// Sends `body` as the whole request body without writing to it, so the caller
/// can send the same bytes again. A connection the send failed on is closed
/// by `Request.deinit` instead of being pooled. The request accepts an
/// uncompressed answer only, and says it is metacodes unless its caller named
/// itself.
pub fn sendBodyComplete(request: *Request, body: []const u8) std.Io.Writer.Error!void {
    acceptIdentityOnly(request);
    identify(request);
    sendBodyUnbuffered(request, body) catch |err| return dropConnection(request, err);
}

fn sendBodyUnbuffered(request: *Request, body: []const u8) std.Io.Writer.Error!void {
    request.transfer_encoding = .{ .content_length = body.len };
    var body_writer = try request.sendBodyUnflushed(&.{});
    try body_writer.writer.writeAll(body);
    try body_writer.end();
    try request.connection.?.flush();
}

/// `request.sendBodiless()`, with the same rules as `sendBodyComplete`.
pub fn sendBodiless(request: *Request) std.Io.Writer.Error!void {
    acceptIdentityOnly(request);
    identify(request);
    request.sendBodiless() catch |err| return dropConnection(request, err);
}

pub fn receiveHead(request: *Request, redirect_buffer: []u8) Request.ReceiveHeadError!Response {
    const response = try request.receiveHead(redirect_buffer);
    if (!http_status.answerHasBody(&response.head)) {
        if (request.connection) |connection| connection.closing = true;
    }
    return response;
}

pub fn bodyReader(response: *const Response, transfer_buffer: []u8) *std.Io.Reader {
    const request = response.request;
    const head = &response.head;
    if (!request.method.responseHasBody() or !http_status.answerHasBody(head))
        return request.reader.bodyReader(transfer_buffer, .none, 0);
    return request.reader.bodyReader(transfer_buffer, head.transfer_encoding, head.content_length);
}

/// Make a request say `connection: keep-alive` while its `keep_alive = false`
/// still closes the connection after one answer (see the module comment,
/// #573). A caller's own `.omit` or `.override` stays as it is, and so does a
/// `connection` line among its `extra_headers`: that line is then the only one.
pub fn keepServerOpen(request: *Request) void {
    request.headers.connection = connectionHeader(request.headers.connection, request.extra_headers);
}

fn connectionHeader(current: Request.Headers.Value, extra_headers: []const std.http.Header) Request.Headers.Value {
    if (current != .default) return current;
    for (extra_headers) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "connection")) return .omit;
    }
    return .{ .override = "keep-alive" };
}

/// At `.default`, std writes `zig/<version> (std.http)`; name metacodes
/// instead. A caller's `.omit` or `.override` stays as it is.
fn identify(request: *Request) void {
    if (request.headers.user_agent == .default)
        request.headers.user_agent = .{ .override = user_agent };
}

fn acceptIdentityOnly(request: *Request) void {
    request.accept_encoding = identity_only;
    // At `.default`, Zig 0.16.0 writes an identity-only set as a bare
    // `accept-encoding` line with no colon and no value; name the coding
    // instead. A caller's `.omit` or `.override` stays as it is.
    if (request.headers.accept_encoding == .default)
        request.headers.accept_encoding = .{ .override = "identity" };
}

fn dropConnection(request: *Request, err: std.Io.Writer.Error) std.Io.Writer.Error {
    if (request.connection) |connection| connection.closing = true;
    return err;
}

test "keepServerOpen: a request whose caller names no connection says keep-alive" {
    try std.testing.expectEqualStrings("keep-alive", connectionHeader(.default, &.{}).override);
    const others = [_]std.http.Header{.{ .name = "content-type", .value = "application/json" }};
    try std.testing.expectEqualStrings("keep-alive", connectionHeader(.default, &others).override);
}

test "keepServerOpen: a caller's own connection header stays the only one" {
    try std.testing.expect(connectionHeader(.omit, &.{}) == .omit);
    try std.testing.expectEqualStrings("close", connectionHeader(.{ .override = "close" }, &.{}).override);
    const own = [_]std.http.Header{.{ .name = "Connection", .value = "close" }};
    try std.testing.expect(connectionHeader(.default, &own) == .omit);
}

test "openRequest: pre-aborted signal returns Aborted without touching resolver" {
    const platform = @import("platform");
    var stalled = platform.test_support.StalledNameLookup.install();
    defer stalled.remove();

    var io_rt = platform.signal.threadedIo(std.testing.allocator, .{});
    defer io_rt.deinit();
    var client: std.http.Client = .{
        .allocator = std.testing.allocator,
        .io = platform.name_lookup.cancelable(io_rt.io()),
    };
    defer client.deinit();

    var abort = AbortSignal.init();
    abort.abort(.user_interrupt);
    const uri = try std.Uri.parse("http://stalled.invalid/v1/messages");
    try std.testing.expectError(error.Aborted, openRequest(&client, .POST, uri, .{ .keep_alive = false }, &abort));
    try std.testing.expectEqual(@as(u32, 0), stalled.asked());
    try std.testing.expectEqual(@as(u32, 0), platform.name_lookup.inFlight());
}

test "openRequest: aborting during stalled DNS resolution returns Aborted promptly and same client recovers" {
    const platform = @import("platform");
    var stalled = platform.test_support.StalledNameLookup.install();
    defer stalled.remove();

    var io_rt = platform.signal.threadedIo(std.testing.allocator, .{});
    defer io_rt.deinit();
    var client: std.http.Client = .{
        .allocator = std.testing.allocator,
        .io = platform.name_lookup.cancelable(io_rt.io()),
    };
    defer client.deinit();

    var abort = AbortSignal.init();
    const Aborter = struct {
        stalled: *const platform.test_support.StalledNameLookup,
        abort: *AbortSignal,
        io: std.Io,
        abort_sent_ms: std.atomic.Value(i64) = .init(0),
        called: std.atomic.Value(bool) = .init(false),

        fn run(ctx: *@This()) void {
            ctx.stalled.awaitAsked(ctx.io, 1) catch return;
            ctx.abort_sent_ms.store(util_time.nowMs(), .release);
            ctx.called.store(true, .release);
            ctx.abort.abort(.user_interrupt);
        }
    };
    var aborter = Aborter{ .stalled = &stalled, .abort = &abort, .io = io_rt.io() };
    const thread = try std.Thread.spawn(.{}, Aborter.run, .{&aborter});

    const uri = try std.Uri.parse("http://stalled.invalid/v1/messages");
    try std.testing.expectError(error.Aborted, openRequest(&client, .POST, uri, .{ .keep_alive = false }, &abort));
    const ended_ms = util_time.nowMs();
    thread.join();
    try std.testing.expect(aborter.called.load(.acquire));
    try std.testing.expect(ended_ms - aborter.abort_sent_ms.load(.acquire) < 500);
    try std.testing.expectEqual(@as(u32, 1), stalled.asked());

    stalled.remove();
    var waited_ms: u32 = 0;
    while (platform.name_lookup.inFlight() != 0) : (waited_ms += 5) {
        if (waited_ms >= 10_000) return error.TestUnexpectedResult;
        try io_rt.io().sleep(.fromMilliseconds(5), .awake);
    }

    // Reuse the exact same http.Client to open a new request against a local
    // loopback listener through the cancelable resolver path.
    const loopback_addr: std.Io.net.IpAddress = .{ .ip4 = std.Io.net.Ip4Address.loopback(0) };
    var server = try loopback_addr.listen(io_rt.io(), .{});
    defer server.deinit(io_rt.io());
    const port = server.socket.address.getPort();

    const LoopbackLookup = struct {
        fn resolve(
            _: std.Io.net.HostName,
            io: std.Io,
            answers: *platform.name_lookup.Answers,
            options: std.Io.net.HostName.LookupOptions,
        ) std.Io.net.HostName.LookupError!void {
            defer answers.close(io);
            answers.putOne(io, .{ .address = .{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = options.port } } }) catch return;
        }
    };
    platform.name_lookup.replaceSystemLookupForTest(LoopbackLookup.resolve);
    defer platform.name_lookup.replaceSystemLookupForTest(null);

    var url_buf: [64]u8 = undefined;
    const ok_url = try std.fmt.bufPrint(&url_buf, "http://stalled.invalid:{d}/v1/messages", .{port});
    const ok_uri = try std.Uri.parse(ok_url);
    var fresh_abort = AbortSignal.init();
    var req = try openRequest(&client, .POST, ok_uri, .{ .keep_alive = false }, &fresh_abort);
    req.deinit();

    waited_ms = 0;
    while (platform.name_lookup.inFlight() != 0) : (waited_ms += 5) {
        if (waited_ms >= 10_000) return error.TestUnexpectedResult;
        try io_rt.io().sleep(.fromMilliseconds(5), .awake);
    }
}

test "openRequestWithTimeout: stalled DNS with abort == null returns ConnectionTimedOut promptly" {
    const platform = @import("platform");
    var stalled = platform.test_support.StalledNameLookup.install();
    defer stalled.remove();

    var io_rt = platform.signal.threadedIo(std.testing.allocator, .{});
    defer io_rt.deinit();
    var client: std.http.Client = .{
        .allocator = std.testing.allocator,
        .io = platform.name_lookup.cancelable(io_rt.io()),
    };
    defer client.deinit();

    const uri = try std.Uri.parse("http://stalled.invalid/v1/messages");
    const started_ms = util_time.nowMs();
    try std.testing.expectError(
        error.ConnectionTimedOut,
        openRequestWithTimeout(&client, .POST, uri, .{ .keep_alive = false }, null, 60),
    );
    const elapsed_ms = util_time.nowMs() - started_ms;
    try std.testing.expect(elapsed_ms >= 50 and elapsed_ms < 2_000);
    try std.testing.expectEqual(@as(u32, 1), stalled.asked());

    stalled.remove();
    var waited_ms: u32 = 0;
    while (platform.name_lookup.inFlight() != 0) : (waited_ms += 5) {
        if (waited_ms >= 10_000) return error.TestUnexpectedResult;
        try io_rt.io().sleep(.fromMilliseconds(5), .awake);
    }
}

test "openRequestWithTimeout: abort interrupts immediately even when connect timeout is long" {
    const platform = @import("platform");
    var stalled = platform.test_support.StalledNameLookup.install();
    defer stalled.remove();

    var io_rt = platform.signal.threadedIo(std.testing.allocator, .{});
    defer io_rt.deinit();
    var client: std.http.Client = .{
        .allocator = std.testing.allocator,
        .io = platform.name_lookup.cancelable(io_rt.io()),
    };
    defer client.deinit();

    var abort = AbortSignal.init();
    const Aborter = struct {
        stalled: *const platform.test_support.StalledNameLookup,
        abort: *AbortSignal,
        io: std.Io,
        abort_sent_ms: std.atomic.Value(i64) = .init(0),

        fn run(ctx: *@This()) void {
            ctx.stalled.awaitAsked(ctx.io, 1) catch return;
            ctx.abort_sent_ms.store(util_time.nowMs(), .release);
            ctx.abort.abort(.user_interrupt);
        }
    };
    var aborter = Aborter{ .stalled = &stalled, .abort = &abort, .io = io_rt.io() };
    const thread = try std.Thread.spawn(.{}, Aborter.run, .{&aborter});

    const uri = try std.Uri.parse("http://stalled.invalid/v1/messages");
    try std.testing.expectError(
        error.Aborted,
        openRequestWithTimeout(&client, .POST, uri, .{ .keep_alive = false }, &abort, DEFAULT_CONNECT_TIMEOUT_MS),
    );
    const ended_ms = util_time.nowMs();
    thread.join();
    try std.testing.expect(ended_ms - aborter.abort_sent_ms.load(.acquire) < 500);

    stalled.remove();
    var waited_ms: u32 = 0;
    while (platform.name_lookup.inFlight() != 0) : (waited_ms += 5) {
        if (waited_ms >= 10_000) return error.TestUnexpectedResult;
        try io_rt.io().sleep(.fromMilliseconds(5), .awake);
    }
}
