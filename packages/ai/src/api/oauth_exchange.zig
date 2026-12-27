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
const platform_signal = @import("platform").signal;
const log = @import("metacodes-base").util.log;
const util_time = @import("metacodes-base").util.time;
const AbortSignal = @import("metacodes-base").util.abort.AbortSignal;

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
    abort: ?*const AbortSignal = null,

    const OwnedCtx = struct {
        allocator: std.mem.Allocator,
        token_url: []u8,
        client_id: []u8,
        timeout_ms: u32,
    };

    pub fn exchange(self: *HttpExchange) oauth.Exchange {
        return .{
            .ctx = @ptrCast(self),
            .run = run,
            .run_controlled = runControlled,
            .clone_ctx = cloneCtx,
            .destroy_ctx = destroyCtx,
        };
    }

    fn cloneCtx(ctx: *anyopaque, allocator: std.mem.Allocator) oauth.OAuthError!*anyopaque {
        const self: *HttpExchange = @ptrCast(@alignCast(ctx));
        const owned = allocator.create(OwnedCtx) catch return error.OutOfMemory;
        errdefer allocator.destroy(owned);
        const token_url = allocator.dupe(u8, self.endpoint.token_url) catch return error.OutOfMemory;
        errdefer allocator.free(token_url);
        const client_id = allocator.dupe(u8, self.endpoint.client_id) catch return error.OutOfMemory;
        owned.* = .{
            .allocator = allocator,
            .token_url = token_url,
            .client_id = client_id,
            .timeout_ms = self.timeout_ms,
        };
        return @ptrCast(owned);
    }

    fn destroyCtx(ctx: *anyopaque, allocator: std.mem.Allocator) void {
        const owned: *OwnedCtx = @ptrCast(@alignCast(ctx));
        allocator.free(owned.token_url);
        allocator.free(owned.client_id);
        allocator.destroy(owned);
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
        const answer = try post(self.allocator, self.io, self.timeout_ms, self.abort, .{
            .url = self.endpoint.token_url,
            .content_type = "application/x-www-form-urlencoded",
            .body = body,
        }, arena);

        if (answer.status < 200 or answer.status >= 300) return oauth.classifyTokenError(answer.status, answer.payload);
        return oauth.parseTokenResponse(arena, answer.payload);
    }

    fn runControlled(
        ctx: *anyopaque,
        _: Slug,
        refresh_token: []const u8,
        arena: std.mem.Allocator,
        control: *oauth.RefreshControl,
    ) oauth.OAuthError!oauth.RefreshOutcome {
        const owned: *OwnedCtx = @ptrCast(@alignCast(ctx));
        const body = buildFormBody(arena, owned.client_id, refresh_token) catch
            return error.OutOfMemory;
        const answer = try postControlled(owned.allocator, owned.timeout_ms, control, .{
            .url = owned.token_url,
            .content_type = "application/x-www-form-urlencoded",
            .body = body,
        }, arena);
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
    abort: ?*const AbortSignal = null,

    const OwnedCtx = struct {
        allocator: std.mem.Allocator,
        token_url: []u8,
        timeout_ms: u32,
    };

    pub fn exchange(self: *MetaskHttpExchange) oauth.Exchange {
        return .{
            .ctx = @ptrCast(self),
            .run = run,
            .run_controlled = runControlled,
            .clone_ctx = cloneCtx,
            .destroy_ctx = destroyCtx,
        };
    }

    fn cloneCtx(ctx: *anyopaque, allocator: std.mem.Allocator) oauth.OAuthError!*anyopaque {
        const self: *MetaskHttpExchange = @ptrCast(@alignCast(ctx));
        const owned = allocator.create(OwnedCtx) catch return error.OutOfMemory;
        errdefer allocator.destroy(owned);
        const token_url = allocator.dupe(u8, self.token_url) catch return error.OutOfMemory;
        owned.* = .{
            .allocator = allocator,
            .token_url = token_url,
            .timeout_ms = self.timeout_ms,
        };
        return @ptrCast(owned);
    }

    fn destroyCtx(ctx: *anyopaque, allocator: std.mem.Allocator) void {
        const owned: *OwnedCtx = @ptrCast(@alignCast(ctx));
        allocator.free(owned.token_url);
        allocator.destroy(owned);
    }

    fn run(ctx: *anyopaque, _: Slug, refresh_token: []const u8, arena: std.mem.Allocator) oauth.OAuthError!oauth.RefreshOutcome {
        const self: *MetaskHttpExchange = @ptrCast(@alignCast(ctx));
        const body = metask_oauth.refreshRequestBody(arena, refresh_token) catch
            return error.OutOfMemory;
        const answer = try post(self.allocator, self.io, self.timeout_ms, self.abort, .{
            .url = self.token_url,
            .content_type = "application/json",
            .body = body,
        }, arena);
        if (answer.status < 200 or answer.status >= 300) return oauth.classifyTokenError(answer.status, answer.payload);
        const outcome = try oauth.parseTokenResponse(arena, answer.payload);
        if (outcome.refresh_token == null) return error.MalformedTokenResponse;
        return outcome;
    }

    fn runControlled(
        ctx: *anyopaque,
        _: Slug,
        refresh_token: []const u8,
        arena: std.mem.Allocator,
        control: *oauth.RefreshControl,
    ) oauth.OAuthError!oauth.RefreshOutcome {
        const owned: *OwnedCtx = @ptrCast(@alignCast(ctx));
        const body = metask_oauth.refreshRequestBody(arena, refresh_token) catch
            return error.OutOfMemory;
        const answer = try postControlled(owned.allocator, owned.timeout_ms, control, .{
            .url = owned.token_url,
            .content_type = "application/json",
            .body = body,
        }, arena);
        if (answer.status < 200 or answer.status >= 300) return oauth.classifyTokenError(answer.status, answer.payload);
        const outcome = try oauth.parseTokenResponse(arena, answer.payload);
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
    abort: ?*const AbortSignal,
    grant: Grant,
    arena: std.mem.Allocator,
) oauth.OAuthError!Answer {
    const answer = deadline_race.runAbortable(io, timeout_ms, abort, postOnce, .{ allocator, io, grant, arena }, discardLate) catch |err| switch (err) {
        error.Aborted => return error.Aborted,
        error.TimedOut => {
            log.warn("oauth", "token endpoint gave no answer within {d}ms; the exchange gave up", .{timeout_ms});
            return error.RefreshFailed;
        },
        error.Unavailable => return error.RefreshFailed,
    };
    return answer;
}

fn discardLate(_: deadline_race.Args(postOnce), _: deadline_race.Answer(postOnce)) void {}

fn deadlineCancel(check: oauth.CancelCheck) deadline_race.CancelCheck {
    return .{ .ctx = check.ctx, .isCanceledFn = check.isCanceledFn };
}

fn remainingMs(deadline_ns: i128) u32 {
    const rem_ns = deadline_ns - util_time.awakeNowNs();
    if (rem_ns <= 0) return 0;
    const ms = @divTrunc(rem_ns + std.time.ns_per_ms - 1, std.time.ns_per_ms);
    return @intCast(@min(ms, @as(i128, std.math.maxInt(u32))));
}

fn openRequestOnce(
    client: *std.http.Client,
    uri: std.Uri,
    headers: []const std.http.Header,
) oauth.OAuthError!std.http.Client.Request {
    return client.request(.POST, uri, .{
        .redirect_behavior = http_status.no_redirects,
        .extra_headers = headers,
    }) catch return error.RefreshFailed;
}

fn discardOpenRequest(_: deadline_race.Args(openRequestOnce), answer: deadline_race.Answer(openRequestOnce)) void {
    if (answer) |req| {
        var late = req;
        if (late.connection) |conn| conn.closing = true;
        late.deinit();
    } else |_| {}
}

fn sendAndReceiveOnce(
    request: *std.http.Client.Request,
    body: []const u8,
    arena: std.mem.Allocator,
) oauth.OAuthError!Answer {
    http_connection.sendBodyComplete(request, body) catch return error.RefreshFailed;
    var redirect_buffer: [4096]u8 = undefined;
    const response = http_connection.receiveHead(request, &redirect_buffer) catch return error.RefreshFailed;
    const status = http_status.ResponseStatus.capture(&response);

    var transfer_buffer: [8192]u8 = undefined;
    const reader = http_connection.bodyReader(&response, &transfer_buffer);
    const payload = reader.allocRemaining(arena, std.Io.Limit.limited(256 * 1024)) catch
        return error.RefreshFailed;
    return .{ .status = status.code, .payload = payload };
}

fn discardSentAnswer(_: deadline_race.Args(sendAndReceiveOnce), _: deadline_race.Answer(sendAndReceiveOnce)) void {}

fn postControlled(
    allocator: std.mem.Allocator,
    timeout_ms: u32,
    control: *oauth.RefreshControl,
    grant: Grant,
    arena: std.mem.Allocator,
) oauth.OAuthError!Answer {
    if (control.isPreSendCanceled()) return error.Aborted;
    const deadline_ns = util_time.awakeNowNs() + @as(i128, timeout_ms) * std.time.ns_per_ms;
    const uri = std.Uri.parse(grant.url) catch return error.RefreshFailed;

    var io_rt = platform_signal.threadedIo(allocator, .{});
    defer io_rt.deinit();
    const io = io_rt.io();

    var client = std.http.Client{ .allocator = allocator, .io = name_lookup.cancelable(io) };
    defer client.deinit();

    const headers = [_]std.http.Header{
        .{ .name = "content-type", .value = grant.content_type },
        .{ .name = "accept", .value = "application/json" },
    };

    const phase1_ms = remainingMs(deadline_ns);
    if (phase1_ms == 0) {
        log.warn("oauth", "token endpoint gave no answer within {d}ms; the exchange gave up", .{timeout_ms});
        return error.RefreshFailed;
    }

    const open_res = deadline_race.runCancelable(
        io,
        phase1_ms,
        deadlineCancel(control.preSendCancelCheck()),
        openRequestOnce,
        .{ &client, uri, &headers },
        discardOpenRequest,
    ) catch |err| switch (err) {
        error.Aborted => return error.Aborted,
        error.TimedOut => {
            log.warn("oauth", "token endpoint gave no answer within {d}ms; the exchange gave up", .{timeout_ms});
            return error.RefreshFailed;
        },
        error.Unavailable => return error.RefreshFailed,
    };
    var request = try open_res;
    defer request.deinit();
    errdefer if (request.connection) |conn| {
        conn.closing = true;
    };

    if (!control.markRequestSending()) {
        if (request.connection) |conn| conn.closing = true;
        return error.Aborted;
    }

    const phase2_ms = remainingMs(deadline_ns);
    if (phase2_ms == 0) {
        if (request.connection) |conn| conn.closing = true;
        log.warn("oauth", "token endpoint gave no answer within {d}ms; the exchange gave up", .{timeout_ms});
        return error.RefreshFailed;
    }

    const answer = deadline_race.runCancelablePreferSuccess(
        io,
        phase2_ms,
        deadlineCancel(control.shutdownCancelCheck()),
        sendAndReceiveOnce,
        .{ &request, grant.body, arena },
        discardSentAnswer,
    ) catch |err| switch (err) {
        error.Aborted => {
            if (request.connection) |conn| conn.closing = true;
            return error.Aborted;
        },
        error.TimedOut => {
            if (request.connection) |conn| conn.closing = true;
            log.warn("oauth", "token endpoint gave no answer within {d}ms; the exchange gave up", .{timeout_ms});
            return error.RefreshFailed;
        },
        error.Unavailable => {
            if (request.connection) |conn| conn.closing = true;
            return error.RefreshFailed;
        },
    };
    return answer;
}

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

test "background HTTP exchange survives 0xaa poisoning and destruction of caller exchange, strings, arena, and io after Esc" {
    const net = @import("platform").net;
    const psync = @import("platform").sync;
    const a = std.testing.allocator;

    const GatedServer = struct {
        listener: net.Listener,
        received: std.atomic.Value(usize) = .init(0),
        release: std.atomic.Value(bool) = .init(false),
        stop_flag: std.atomic.Value(bool) = .init(false),
        thread: ?std.Thread = null,

        fn start(self: *@This()) !void {
            self.* = .{ .listener = try net.listenLoopback(0, 4) };
            errdefer net.closeSocket(self.listener.sock);
            self.thread = try std.Thread.spawn(.{}, serve, .{self});
        }

        fn stop(self: *@This()) void {
            self.release.store(true, .release);
            self.stop_flag.store(true, .release);
            if (self.thread) |t| {
                self.thread = null;
                t.join();
            }
            net.closeSocket(self.listener.sock);
        }

        fn serve(self: *@This()) void {
            while (!self.stop_flag.load(.acquire)) {
                if (!net.pollReadable(self.listener.sock, 20)) continue;
                const conn = net.acceptConn(self.listener.sock) orelse continue;
                defer net.closeSocket(conn);
                net.setRecvTimeoutMs(conn, 1_000);
                var buf: [4096]u8 = undefined;
                _ = net.recv(conn, &buf);
                _ = self.received.fetchAdd(1, .acq_rel);
                while (!self.release.load(.acquire) and !self.stop_flag.load(.acquire)) psync.sleepMs(10);
                if (self.stop_flag.load(.acquire)) return;
                const body = "{\"access_token\":\"poison-survive-at\",\"refresh_token\":\"poison-survive-rt\",\"token_type\":\"Bearer\",\"expires_in\":3600}";
                var resp_buf: [512]u8 = undefined;
                const resp = std.fmt.bufPrint(
                    &resp_buf,
                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
                    .{ body.len, body },
                ) catch return;
                var off: usize = 0;
                while (off < resp.len) {
                    const n = net.send(conn, resp[off..]);
                    if (n <= 0) break;
                    off += @intCast(n);
                }
            }
        }
    };

    inline for ([_]bool{ false, true }) |use_metask| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var root_buf: [std.fs.max_path_bytes]u8 = undefined;
        const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
        var store_path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const store_path = try std.fmt.bufPrint(&store_path_buf, "{s}/oauth.json", .{root});

        var srv: GatedServer = undefined;
        try srv.start();
        defer srv.stop();

        var session = try oauth.Session.init(a, Slug.lit(if (use_metask) "metask" else "openai"), store_path);
        defer session.deinit();
        try session.importOutcome(.{
            .access_token = "old-at",
            .refresh_token = "old-rt",
            .expires_in_seconds = 60,
        }, 1_000);

        const CancelFlag = struct {
            flag: std.atomic.Value(bool) = .init(false),
            fn check(self: *const @This()) oauth.CancelCheck {
                return .{ .ctx = @ptrCast(self), .isCanceledFn = isCanceled };
            }
            fn isCanceled(ctx: *const anyopaque) bool {
                const self: *const @This() = @ptrCast(@alignCast(ctx));
                return self.flag.load(.acquire);
            }
        };
        var cancel: CancelFlag = .{};

        const Caller = struct {
            session: *oauth.Session,
            port: u16,
            cancel: oauth.CancelCheck,
            err: ?oauth.OAuthError = null,

            fn run(self: *@This()) void {
                var caller_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
                var caller_io = platform_signal.threadedIo(std.testing.allocator, .{});
                const url = std.fmt.allocPrint(std.testing.allocator, "http://127.0.0.1:{d}/token", .{self.port}) catch {
                    caller_io.deinit();
                    caller_arena.deinit();
                    self.err = error.OutOfMemory;
                    return;
                };
                if (use_metask) {
                    const ex_ptr = std.testing.allocator.create(MetaskHttpExchange) catch {
                        std.testing.allocator.free(url);
                        caller_io.deinit();
                        caller_arena.deinit();
                        self.err = error.OutOfMemory;
                        return;
                    };
                    ex_ptr.* = .{
                        .allocator = caller_arena.allocator(),
                        .io = caller_io.io(),
                        .token_url = url,
                        .timeout_ms = 5_000,
                    };
                    const tok = self.session.accessTokenAbortable(1_000, ex_ptr.exchange(), self.cancel) catch |e| blk: {
                        self.err = e;
                        break :blk null;
                    };
                    if (tok) |bytes| oauth.secureFree(std.testing.allocator, bytes);
                    @memset(std.mem.asBytes(ex_ptr), 0xaa);
                    std.testing.allocator.destroy(ex_ptr);
                } else {
                    const cid = std.testing.allocator.dupe(u8, "poison-client") catch {
                        std.testing.allocator.free(url);
                        caller_io.deinit();
                        caller_arena.deinit();
                        self.err = error.OutOfMemory;
                        return;
                    };
                    const ex_ptr = std.testing.allocator.create(HttpExchange) catch {
                        std.testing.allocator.free(cid);
                        std.testing.allocator.free(url);
                        caller_io.deinit();
                        caller_arena.deinit();
                        self.err = error.OutOfMemory;
                        return;
                    };
                    ex_ptr.* = .{
                        .allocator = caller_arena.allocator(),
                        .io = caller_io.io(),
                        .endpoint = .{ .token_url = url, .client_id = cid },
                        .timeout_ms = 5_000,
                    };
                    const tok = self.session.accessTokenAbortable(1_000, ex_ptr.exchange(), self.cancel) catch |e| blk: {
                        self.err = e;
                        break :blk null;
                    };
                    if (tok) |bytes| oauth.secureFree(std.testing.allocator, bytes);
                    @memset(std.mem.asBytes(ex_ptr), 0xaa);
                    std.testing.allocator.destroy(ex_ptr);
                    @memset(cid, 0xaa);
                    std.testing.allocator.free(cid);
                }
                @memset(url, 0xaa);
                std.testing.allocator.free(url);
                caller_io.deinit();
                caller_arena.deinit();
            }
        };

        var caller = Caller{ .session = &session, .port = srv.listener.port, .cancel = cancel.check() };
        var thread: ?std.Thread = try std.Thread.spawn(.{}, Caller.run, .{&caller});
        defer if (thread) |t| {
            thread = null;
            cancel.flag.store(true, .release);
            srv.release.store(true, .release);
            t.join();
        };

        const wait_rx = util_time.nowMs();
        while (srv.received.load(.acquire) < 1 and util_time.nowMs() - wait_rx < 5_000) psync.sleepMs(10);
        try std.testing.expectEqual(@as(usize, 1), srv.received.load(.acquire));

        const abort_ms = util_time.nowMs();
        cancel.flag.store(true, .release);
        if (thread) |t| {
            thread = null;
            t.join();
        }
        try std.testing.expect(util_time.nowMs() - abort_ms < 300);
        try std.testing.expectEqual(@as(?oauth.OAuthError, error.Aborted), caller.err);

        srv.release.store(true, .release);

        const wait_done = util_time.nowMs();
        while (util_time.nowMs() - wait_done < 5_000) {
            session.mutex.lock();
            const refreshing = session.refreshing;
            session.mutex.unlock();
            if (!refreshing) break;
            psync.sleepMs(10);
        }

        var reloaded = try oauth.Session.init(a, Slug.lit(if (use_metask) "metask" else "openai"), store_path);
        defer reloaded.deinit();
        try std.testing.expect(try reloaded.load());
        const stored = reloaded.tokens orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings("poison-survive-at", stored.access_token);
        try std.testing.expectEqualStrings("poison-survive-rt", stored.refresh_token);
        try std.testing.expectEqual(@as(usize, 1), srv.received.load(.acquire));
    }
}
