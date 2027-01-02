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
const builtin = @import("builtin");
const sync = @import("platform").sync;
const version = @import("metacodes-base").version;
const util_time = @import("metacodes-base").util.time;
const AbortSignal = @import("metacodes-base").util.abort.AbortSignal;
const http_status = @import("http_status.zig");

const Request = std.http.Client.Request;
const Response = std.http.Client.Response;

pub const TlsIoOp = enum { none, read, write };

pub const TlsAttemptObs = struct {
    active: bool = false,
    saw_reset_or_timeout: ?std.http.Client.RequestError = null,
    saw_windows_socket_unexpected: bool = false,
    saw_io_error: bool = false,
    saw_eof: bool = false,
    bytes_read: usize = 0,
    bytes_written: usize = 0,
    first_byte: ?u8 = null,
    last_io_op: TlsIoOp = .none,
};

threadlocal var tls_attempt_obs: TlsAttemptObs = .{};
threadlocal var caller_last_tls_disconnect: bool = false;
var last_tls_attempt_obs_mutex: sync.Mutex = .{};
var last_tls_attempt_obs: TlsAttemptObs = .{};

fn recordLastTlsAttemptObs(obs: TlsAttemptObs) void {
    if (!builtin.is_test) return;
    last_tls_attempt_obs_mutex.lock();
    defer last_tls_attempt_obs_mutex.unlock();
    last_tls_attempt_obs = obs;
}

pub fn lastTlsAttemptObsForTest() TlsAttemptObs {
    last_tls_attempt_obs_mutex.lock();
    defer last_tls_attempt_obs_mutex.unlock();
    return last_tls_attempt_obs;
}

pub fn clearLastTlsAttemptObsForTest() void {
    last_tls_attempt_obs_mutex.lock();
    defer last_tls_attempt_obs_mutex.unlock();
    last_tls_attempt_obs = .{};
}

pub fn printTlsObsDiagnostic(expected: anyerror, actual: ?anyerror) void {
    const obs = lastTlsAttemptObsForTest();
    const first_byte_val: i32 = if (obs.first_byte) |b| @as(i32, b) else -1;
    const reset_name: []const u8 = if (obs.saw_reset_or_timeout) |e| @errorName(e) else "none";
    const eof_name: []const u8 = if (obs.saw_eof) "true" else "false";
    const win_unexp_name: []const u8 = if (obs.saw_windows_socket_unexpected) "true" else "false";
    const actual_name: []const u8 = if (actual) |err| @errorName(err) else "ok";
    std.debug.print(
        "TLS obs mismatch: expected {s}, found {s} (last_io_op={s}, bytes_written={d}, bytes_read={d}, first_byte={d}, saw_eof={s}, saw_reset_or_timeout={s}, saw_windows_socket_unexpected={s})\n",
        .{
            @errorName(expected),
            actual_name,
            @tagName(obs.last_io_op),
            obs.bytes_written,
            obs.bytes_read,
            first_byte_val,
            eof_name,
            reset_name,
            win_unexp_name,
        },
    );
}

pub fn drainTlsClientHelloForTest(conn: @import("platform").net.Socket) bool {
    const net = @import("platform").net;
    const deadline_ms = util_time.nowMs() + 2_000;
    var hdr: [5]u8 = undefined;
    var got_hdr: usize = 0;
    while (got_hdr < hdr.len) {
        const now_ms = util_time.nowMs();
        if (now_ms >= deadline_ms) return false;
        const wait_ms: u32 = @intCast(@min(deadline_ms - now_ms, @as(i64, 2_000)));
        if (!net.pollReadable(conn, wait_ms)) return false;
        const n = net.recv(conn, hdr[got_hdr..]);
        if (n <= 0) return false;
        got_hdr += @intCast(n);
    }
    if (hdr[0] != 0x16) return false;
    var remaining: usize = std.mem.readInt(u16, hdr[3..5], .big);
    var discard: [2048]u8 = undefined;
    while (remaining > 0) {
        const now_ms = util_time.nowMs();
        if (now_ms >= deadline_ms) return false;
        const wait_ms: u32 = @intCast(@min(deadline_ms - now_ms, @as(i64, 2_000)));
        if (!net.pollReadable(conn, wait_ms)) return false;
        const want = @min(remaining, discard.len);
        const n = net.recv(conn, discard[0..want]);
        if (n <= 0) return false;
        remaining -= @intCast(n);
    }
    return true;
}

pub fn setSocketLingerZeroForTest(sock: @import("platform").net.Socket) bool {
    if (comptime builtin.os.tag == .windows) {
        const ws2 = std.os.windows.ws2_32;
        const win_sys = struct {
            extern "ws2_32" fn setsockopt(
                s: usize,
                level: i32,
                optname: i32,
                optval: [*]const u8,
                optlen: i32,
            ) callconv(.winapi) i32;
        };
        const linger: ws2.linger = .{ .onoff = 1, .linger = 0 };
        return win_sys.setsockopt(
            sock,
            ws2.SOL.SOCKET,
            ws2.SO.LINGER,
            @ptrCast(&linger),
            @sizeOf(ws2.linger),
        ) == 0;
    } else {
        const linger: std.c.linger = .{ .onoff = 1, .linger = 0 };
        return std.c.setsockopt(
            sock,
            std.c.SOL.SOCKET,
            std.c.SO.LINGER,
            &linger,
            @sizeOf(std.c.linger),
        ) == 0;
    }
}

pub fn expectTlsEofErrorForTest(expected: anyerror, actual: anyerror) !void {
    const obs = lastTlsAttemptObsForTest();
    const obs_ok = obs.saw_eof and obs.saw_reset_or_timeout == null and !obs.saw_windows_socket_unexpected;
    if (!obs_ok or actual != expected) {
        printTlsObsDiagnostic(expected, actual);
        if (!obs_ok) return error.TestUnexpectedResult;
        return error.TestUnexpectedError;
    }
}

pub fn expectTlsRstErrorForTest(expected: anyerror, actual: anyerror) !void {
    const obs = lastTlsAttemptObsForTest();
    const obs_ok = !obs.saw_eof and (obs.saw_reset_or_timeout != null or obs.saw_windows_socket_unexpected);
    if (!obs_ok or actual != expected) {
        printTlsObsDiagnostic(expected, actual);
        if (!obs_ok) return error.TestUnexpectedResult;
        return error.TestUnexpectedError;
    }
}

pub const ObservedIo = struct {
    base: std.Io,
    bound_self: std.atomic.Value(usize) = .init(0),
    saw_tls_disconnect: std.atomic.Value(bool) = .init(false),
    bind_mutex: sync.Mutex = .{},

    pub fn init(base: std.Io) ObservedIo {
        return .{ .base = @import("platform").name_lookup.cancelable(unwrap(base)) };
    }

    pub fn unwrap(io_val: std.Io) std.Io {
        if (io_val.vtable == &vtable) {
            return fromUserdata(io_val.userdata).base;
        }
        return io_val;
    }

    fn fromIoMut(io_val: std.Io) ?*ObservedIo {
        if (io_val.vtable == &vtable) {
            return @ptrCast(@alignCast(io_val.userdata orelse return null));
        }
        return null;
    }

    pub fn io(self: *ObservedIo) std.Io {
        return .{ .userdata = @ptrCast(self), .vtable = &vtable };
    }

    pub fn bind(self: *ObservedIo, http_client: *std.http.Client) void {
        const self_addr = @intFromPtr(self);
        if (self.bound_self.load(.acquire) == self_addr) return;
        self.bind_mutex.lock();
        defer self.bind_mutex.unlock();
        const prev = self.bound_self.load(.monotonic);
        if (prev == self_addr) return;
        if (prev == 0) {
            self.base = @import("platform").name_lookup.cancelable(unwrap(http_client.io));
        }
        http_client.io = self.io();
        self.bound_self.store(self_addr, .release);
    }

    pub fn unbind(self: *ObservedIo, http_client: *std.http.Client) void {
        if (http_client.io.vtable == &vtable) {
            http_client.io = self.base;
        }
        self.bound_self.store(0, .release);
    }

    fn fromUserdata(userdata: ?*anyopaque) *const ObservedIo {
        return @ptrCast(@alignCast(userdata orelse unreachable));
    }

    fn paramType(comptime params: []const std.builtin.Type.Fn.Param, comptime idx: usize) type {
        return params[idx].type orelse @compileError("missing param");
    }

    fn forward(comptime field_name: []const u8) @FieldType(std.Io.VTable, field_name) {
        const Ptr = @FieldType(std.Io.VTable, field_name);
        const Fn = @typeInfo(Ptr).pointer.child;
        const info = @typeInfo(Fn).@"fn";
        const Ret = info.return_type orelse @compileError("missing return type");
        const P = info.params;
        return switch (P.len) {
            1 => &struct {
                fn call(userdata: ?*anyopaque) Ret {
                    const ctx = fromUserdata(userdata);
                    return @field(ctx.base.vtable, field_name)(ctx.base.userdata);
                }
            }.call,
            2 => &struct {
                fn call(userdata: ?*anyopaque, a1: paramType(P, 1)) Ret {
                    const ctx = fromUserdata(userdata);
                    return @field(ctx.base.vtable, field_name)(ctx.base.userdata, a1);
                }
            }.call,
            3 => &struct {
                fn call(userdata: ?*anyopaque, a1: paramType(P, 1), a2: paramType(P, 2)) Ret {
                    const ctx = fromUserdata(userdata);
                    return @field(ctx.base.vtable, field_name)(ctx.base.userdata, a1, a2);
                }
            }.call,
            4 => &struct {
                fn call(userdata: ?*anyopaque, a1: paramType(P, 1), a2: paramType(P, 2), a3: paramType(P, 3)) Ret {
                    const ctx = fromUserdata(userdata);
                    return @field(ctx.base.vtable, field_name)(ctx.base.userdata, a1, a2, a3);
                }
            }.call,
            5 => &struct {
                fn call(userdata: ?*anyopaque, a1: paramType(P, 1), a2: paramType(P, 2), a3: paramType(P, 3), a4: paramType(P, 4)) Ret {
                    const ctx = fromUserdata(userdata);
                    return @field(ctx.base.vtable, field_name)(ctx.base.userdata, a1, a2, a3, a4);
                }
            }.call,
            6 => &struct {
                fn call(userdata: ?*anyopaque, a1: paramType(P, 1), a2: paramType(P, 2), a3: paramType(P, 3), a4: paramType(P, 4), a5: paramType(P, 5)) Ret {
                    const ctx = fromUserdata(userdata);
                    return @field(ctx.base.vtable, field_name)(ctx.base.userdata, a1, a2, a3, a4, a5);
                }
            }.call,
            7 => &struct {
                fn call(userdata: ?*anyopaque, a1: paramType(P, 1), a2: paramType(P, 2), a3: paramType(P, 3), a4: paramType(P, 4), a5: paramType(P, 5), a6: paramType(P, 6)) Ret {
                    const ctx = fromUserdata(userdata);
                    return @field(ctx.base.vtable, field_name)(ctx.base.userdata, a1, a2, a3, a4, a5, a6);
                }
            }.call,
            else => @compileError("unsupported Io.VTable arity"),
        };
    }

    fn observedNetRead(
        userdata: ?*anyopaque,
        src: std.Io.net.Socket.Handle,
        data: [][]u8,
    ) std.Io.net.Stream.Reader.Error!usize {
        const ctx = fromUserdata(userdata);
        const n = ctx.base.vtable.netRead(ctx.base.userdata, src, data) catch |err| {
            if (tls_attempt_obs.active) {
                tls_attempt_obs.last_io_op = .read;
                tls_attempt_obs.saw_io_error = true;
                if (tls_attempt_obs.saw_reset_or_timeout == null) {
                    tls_attempt_obs.saw_reset_or_timeout = mapReadError(err);
                }
                if (builtin.os.tag == .windows and err == error.Unexpected) {
                    tls_attempt_obs.saw_windows_socket_unexpected = true;
                }
            }
            return err;
        };
        if (tls_attempt_obs.active) {
            tls_attempt_obs.last_io_op = .read;
            if (n == 0) {
                tls_attempt_obs.saw_eof = true;
            } else {
                if (tls_attempt_obs.first_byte == null) {
                    tls_attempt_obs.first_byte = firstNonEmptyByte(data);
                }
                tls_attempt_obs.bytes_read +|= n;
            }
        }
        return n;
    }

    fn observedNetWrite(
        userdata: ?*anyopaque,
        dest: std.Io.net.Socket.Handle,
        header: []const u8,
        data: []const []const u8,
        splat: usize,
    ) std.Io.net.Stream.Writer.Error!usize {
        const ctx = fromUserdata(userdata);
        const n = ctx.base.vtable.netWrite(ctx.base.userdata, dest, header, data, splat) catch |err| {
            if (tls_attempt_obs.active) {
                tls_attempt_obs.last_io_op = .write;
                tls_attempt_obs.saw_io_error = true;
                if (tls_attempt_obs.saw_reset_or_timeout == null) {
                    tls_attempt_obs.saw_reset_or_timeout = mapWriteError(err);
                }
                if (builtin.os.tag == .windows and err == error.Unexpected) {
                    tls_attempt_obs.saw_windows_socket_unexpected = true;
                }
            }
            return err;
        };
        if (tls_attempt_obs.active) {
            tls_attempt_obs.last_io_op = .write;
            tls_attempt_obs.bytes_written +|= n;
        }
        return n;
    }

    const vtable: std.Io.VTable = init_vtable: {
        var table: std.Io.VTable = undefined;
        for (@typeInfo(std.Io.VTable).@"struct".fields) |field| {
            if (std.mem.eql(u8, field.name, "netRead")) {
                @field(table, field.name) = observedNetRead;
            } else if (std.mem.eql(u8, field.name, "netWrite")) {
                @field(table, field.name) = observedNetWrite;
            } else {
                @field(table, field.name) = forward(field.name);
            }
        }
        break :init_vtable table;
    };
};

fn firstNonEmptyByte(data: []const []u8) ?u8 {
    for (data) |slice| {
        if (slice.len > 0) return slice[0];
    }
    return null;
}

fn mapReadError(err: std.Io.net.Stream.Reader.Error) ?std.http.Client.RequestError {
    return switch (err) {
        error.ConnectionResetByPeer => error.ConnectionResetByPeer,
        error.Timeout,
        error.NetworkDown,
        error.SocketUnconnected,
        => error.ConnectionResetByPeer,
        else => null,
    };
}

fn mapWriteError(err: std.Io.net.Stream.Writer.Error) ?std.http.Client.RequestError {
    return switch (err) {
        error.ConnectionResetByPeer => error.ConnectionResetByPeer,
        error.NetworkUnreachable => error.NetworkUnreachable,
        error.HostUnreachable => error.HostUnreachable,
        error.NetworkDown,
        error.SocketUnconnected,
        error.ConnectionRefused,
        => error.ConnectionResetByPeer,
        else => null,
    };
}

fn isTlsHandshakeDrop(obs: TlsAttemptObs) bool {
    if (obs.bytes_read > 0 and obs.first_byte != 0x16) return false;
    if (obs.saw_reset_or_timeout != null or obs.saw_windows_socket_unexpected or obs.saw_io_error) return true;
    if (obs.saw_eof and (obs.bytes_read == 0 or obs.first_byte == 0x16)) return true;
    return false;
}

pub fn takeCallerTlsDisconnect() bool {
    const saw = caller_last_tls_disconnect;
    caller_last_tls_disconnect = false;
    return saw;
}

fn syncCallerTlsDisconnect(transport: *const std.http.Client) void {
    if (ObservedIo.fromIoMut(transport.io)) |obs_io| {
        caller_last_tls_disconnect = obs_io.saw_tls_disconnect.swap(false, .acq_rel);
    }
}

fn classifyTlsInitFailure(obs: TlsAttemptObs) std.http.Client.RequestError {
    if (obs.bytes_read > 0 and obs.first_byte != 0x16) {
        return error.TlsInitializationFailed;
    }
    if (obs.saw_reset_or_timeout) |disconnect_err| return disconnect_err;
    if (obs.saw_windows_socket_unexpected) return error.ConnectionResetByPeer;
    if (obs.saw_eof and (obs.bytes_read == 0 or obs.first_byte == 0x16)) {
        return error.ConnectionResetByPeer;
    }
    return error.TlsInitializationFailed;
}

fn classifyTlsTransportError(
    err: std.http.Client.RequestError,
    obs: TlsAttemptObs,
    os_tag: std.Target.Os.Tag,
) std.http.Client.RequestError {
    if (err == error.TlsInitializationFailed) {
        return classifyTlsInitFailure(obs);
    }
    if (os_tag == .windows and err == error.Unexpected and obs.saw_windows_socket_unexpected) {
        return classifyTlsInitFailure(obs);
    }
    return err;
}

var tunnel_io_vtable: std.atomic.Value(?*const std.Io.VTable) = .init(null);

pub fn noteTunnelVtable(vt: *const std.Io.VTable) void {
    tunnel_io_vtable.store(vt, .release);
}

fn isRegisteredTunnelIo(io_val: std.Io) bool {
    const vt = tunnel_io_vtable.load(.acquire) orelse return false;
    return io_val.vtable == vt;
}

pub fn shouldObserveTlsMode(transport: *const std.http.Client, uri: std.Uri, is_proxied: bool) bool {
    return !is_proxied and
        std.ascii.eqlIgnoreCase(uri.scheme, "https") and
        transport.http_proxy == null and
        transport.https_proxy == null and
        !isRegisteredTunnelIo(transport.io) and
        !isRegisteredTunnelIo(ObservedIo.unwrap(transport.io));
}

fn shouldObserveTls(transport: *const std.http.Client, uri: std.Uri) bool {
    return shouldObserveTlsMode(transport, uri, false);
}

pub fn callTransportRequest(
    transport: *std.http.Client,
    method: std.http.Method,
    uri: std.Uri,
    options: std.http.Client.RequestOptions,
) std.http.Client.RequestError!Request {
    return callTransportRequestMode(transport, method, uri, options, false);
}

pub fn callTransportRequestMode(
    transport: *std.http.Client,
    method: std.http.Method,
    uri: std.Uri,
    options: std.http.Client.RequestOptions,
    is_proxied: bool,
) std.http.Client.RequestError!Request {
    caller_last_tls_disconnect = false;
    if (ObservedIo.fromIoMut(transport.io)) |obs_io| {
        obs_io.saw_tls_disconnect.store(false, .release);
    }
    if (!shouldObserveTlsMode(transport, uri, is_proxied)) return transport.request(method, uri, options);

    tls_attempt_obs = .{ .active = true };
    defer {
        recordLastTlsAttemptObs(tls_attempt_obs);
        tls_attempt_obs = .{};
    }

    return transport.request(method, uri, options) catch |err| {
        const dropped = isTlsHandshakeDrop(tls_attempt_obs);
        caller_last_tls_disconnect = dropped;
        if (ObservedIo.fromIoMut(transport.io)) |obs_io| {
            obs_io.saw_tls_disconnect.store(dropped, .release);
        }
        return classifyTlsTransportError(err, tls_attempt_obs, builtin.os.tag);
    };
}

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
    return openTransportRequestWithTimeout(transport, method, uri, options, abort, timeout_ms, false);
}

pub fn openTransportRequestWithTimeout(
    transport: *std.http.Client,
    method: std.http.Method,
    uri: std.Uri,
    options: std.http.Client.RequestOptions,
    abort: ?*const AbortSignal,
    timeout_ms: u64,
    is_proxied: bool,
) OpenRequestTimeoutError!Request {
    if (abort) |signal| try signal.throwIfAborted();
    caller_last_tls_disconnect = false;
    if (abort == null and timeout_ms == 0) return callTransportRequestMode(transport, method, uri, options, is_proxied);

    var results: [2]OpenRace = undefined;
    var race = std.Io.Select(OpenRace).init(transport.io, &results);
    race.concurrent(.stopped, waitForAbortOrTimeout, .{ transport.io, abort, timeout_ms }) catch {
        return openRequestDirect(transport, method, uri, options, abort, is_proxied);
    };
    race.concurrent(.request, openRequestTask, .{ transport, method, uri, options, is_proxied }) catch {
        race.cancelDiscard();
        return openRequestDirect(transport, method, uri, options, abort, is_proxied);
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
            syncCallerTlsDisconnect(transport);
            if (req_res) |req| {
                caller_last_tls_disconnect = false;
                if (abort) |signal| if (signal.isAborted()) {
                    closeDiscardedRequest(req);
                    return error.Aborted;
                };
                return req;
            } else |err| {
                if (abort) |signal| if (signal.isAborted()) {
                    caller_last_tls_disconnect = false;
                    return error.Aborted;
                };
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
    is_proxied: bool,
) std.http.Client.RequestError!Request {
    return callTransportRequestMode(transport, method, uri, options, is_proxied);
}

fn openRequestDirect(
    transport: *std.http.Client,
    method: std.http.Method,
    uri: std.Uri,
    options: std.http.Client.RequestOptions,
    abort: ?*const AbortSignal,
    is_proxied: bool,
) OpenRequestError!Request {
    if (abort) |signal| try signal.throwIfAborted();
    const req = callTransportRequestMode(transport, method, uri, options, is_proxied) catch |err| {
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
        openRequestWithTimeout(&client, .POST, uri, .{ .keep_alive = false }, null, 1_000),
    );
    const elapsed_ms = util_time.nowMs() - started_ms;
    try std.testing.expect(elapsed_ms >= 900 and elapsed_ms < 10_000);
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

test "ObservedIo: iovec with empty leading slice records first non-empty byte and classifies EOF and errors" {
    const FakeReadIo = struct {
        mode: enum { chunk_0x16_then_eof, chunk_0x15_then_eof, chunk_http_then_eof, read_timeout, write_unreachable },
        calls: u32 = 0,

        fn netRead(userdata: ?*anyopaque, _: std.Io.net.Socket.Handle, data: [][]u8) std.Io.net.Stream.Reader.Error!usize {
            const self: *@This() = @ptrCast(@alignCast(userdata orelse unreachable));
            self.calls += 1;
            switch (self.mode) {
                .read_timeout => return error.Timeout,
                .chunk_0x16_then_eof, .chunk_0x15_then_eof, .chunk_http_then_eof => {
                    if (self.calls > 1) return 0;
                    const byte: u8 = switch (self.mode) {
                        .chunk_0x16_then_eof => 0x16,
                        .chunk_0x15_then_eof => 0x15,
                        .chunk_http_then_eof => 'H',
                        else => unreachable,
                    };
                    for (data) |slice| {
                        if (slice.len > 0) {
                            slice[0] = byte;
                            return 1;
                        }
                    }
                    return 0;
                },
                .write_unreachable => return 0,
            }
        }

        fn netWrite(_: ?*anyopaque, _: std.Io.net.Socket.Handle, _: []const u8, _: []const []const u8, _: usize) std.Io.net.Stream.Writer.Error!usize {
            return error.NetworkUnreachable;
        }

        fn asIo(self: *@This()) std.Io {
            const S = struct {
                const table: std.Io.VTable = blk: {
                    var t = std.Io.Threaded.global_single_threaded.io().vtable.*;
                    t.netRead = netRead;
                    t.netWrite = netWrite;
                    break :blk t;
                };
            };
            return .{ .userdata = @ptrCast(self), .vtable = &S.table };
        }
    };

    {
        var fake = FakeReadIo{ .mode = .chunk_0x16_then_eof };
        var obs = ObservedIo.init(fake.asIo());
        const wrapped = obs.io();
        tls_attempt_obs = .{ .active = true };
        defer tls_attempt_obs = .{};

        var empty_buf: [0]u8 = .{};
        var payload_buf: [8]u8 = undefined;
        var vecs = [_][]u8{ &empty_buf, &payload_buf };
        const n1 = try wrapped.vtable.netRead(wrapped.userdata, undefined, &vecs);
        try std.testing.expectEqual(@as(usize, 1), n1);
        const n2 = try wrapped.vtable.netRead(wrapped.userdata, undefined, &vecs);
        try std.testing.expectEqual(@as(usize, 0), n2);
        try std.testing.expectEqual(@as(?u8, 0x16), tls_attempt_obs.first_byte);
        try std.testing.expect(tls_attempt_obs.saw_eof);
        try std.testing.expectEqual(error.ConnectionResetByPeer, classifyTlsInitFailure(tls_attempt_obs));
    }

    {
        var fake = FakeReadIo{ .mode = .chunk_0x15_then_eof };
        var obs = ObservedIo.init(fake.asIo());
        const wrapped = obs.io();
        tls_attempt_obs = .{ .active = true };
        defer tls_attempt_obs = .{};

        var empty_buf: [0]u8 = .{};
        var payload_buf: [8]u8 = undefined;
        var vecs = [_][]u8{ &empty_buf, &payload_buf };
        _ = try wrapped.vtable.netRead(wrapped.userdata, undefined, &vecs);
        _ = try wrapped.vtable.netRead(wrapped.userdata, undefined, &vecs);
        try std.testing.expectEqual(@as(?u8, 0x15), tls_attempt_obs.first_byte);
        try std.testing.expectEqual(error.TlsInitializationFailed, classifyTlsInitFailure(tls_attempt_obs));
    }

    {
        var fake = FakeReadIo{ .mode = .chunk_http_then_eof };
        var obs = ObservedIo.init(fake.asIo());
        const wrapped = obs.io();
        tls_attempt_obs = .{ .active = true };
        defer tls_attempt_obs = .{};

        var empty_buf: [0]u8 = .{};
        var payload_buf: [8]u8 = undefined;
        var vecs = [_][]u8{ &empty_buf, &payload_buf };
        _ = try wrapped.vtable.netRead(wrapped.userdata, undefined, &vecs);
        _ = try wrapped.vtable.netRead(wrapped.userdata, undefined, &vecs);
        try std.testing.expectEqual(@as(?u8, 'H'), tls_attempt_obs.first_byte);
        try std.testing.expectEqual(error.TlsInitializationFailed, classifyTlsInitFailure(tls_attempt_obs));
    }

    {
        var fake = FakeReadIo{ .mode = .read_timeout };
        var obs = ObservedIo.init(fake.asIo());
        const wrapped = obs.io();
        tls_attempt_obs = .{ .active = true };
        defer tls_attempt_obs = .{};

        var payload_buf: [8]u8 = undefined;
        var vecs = [_][]u8{&payload_buf};
        try std.testing.expectError(error.Timeout, wrapped.vtable.netRead(wrapped.userdata, undefined, &vecs));
        try std.testing.expectEqual(error.ConnectionResetByPeer, classifyTlsInitFailure(tls_attempt_obs));
    }

    {
        var fake = FakeReadIo{ .mode = .write_unreachable };
        var obs = ObservedIo.init(fake.asIo());
        const wrapped = obs.io();
        tls_attempt_obs = .{ .active = true };
        defer tls_attempt_obs = .{};

        try std.testing.expectError(error.NetworkUnreachable, wrapped.vtable.netWrite(wrapped.userdata, undefined, "hi", &.{}, 0));
        try std.testing.expectEqual(error.NetworkUnreachable, classifyTlsInitFailure(tls_attempt_obs));
    }

    {
        const banner_then_rst: TlsAttemptObs = .{
            .active = true,
            .bytes_read = 4,
            .first_byte = 'E',
            .saw_reset_or_timeout = error.ConnectionResetByPeer,
        };
        try std.testing.expectEqual(error.TlsInitializationFailed, classifyTlsInitFailure(banner_then_rst));

        const handshake_then_rst: TlsAttemptObs = .{
            .active = true,
            .bytes_read = 9,
            .first_byte = 0x16,
            .saw_reset_or_timeout = error.ConnectionResetByPeer,
        };
        try std.testing.expectEqual(error.ConnectionResetByPeer, classifyTlsInitFailure(handshake_then_rst));
    }
}

const OpenRequestExpectKind = enum { eof, rst };

fn expectOpenRequestError(expected: anyerror, kind: OpenRequestExpectKind, res: OpenRequestTimeoutError!Request) !void {
    if (res) |req| {
        closeDiscardedRequest(req);
        printTlsObsDiagnostic(expected, null);
        return error.TestExpectedError;
    } else |actual| {
        switch (kind) {
            .eof => try expectTlsEofErrorForTest(expected, actual),
            .rst => try expectTlsRstErrorForTest(expected, actual),
        }
    }
}

test "ObservedIo: netRead and netWrite error.Unexpected set saw_windows_socket_unexpected only on Windows" {
    const FakeUnexpectedIo = struct {
        read_calls: u32 = 0,
        write_calls: u32 = 0,

        fn netRead(
            userdata: ?*anyopaque,
            _: std.Io.net.Socket.Handle,
            _: [][]u8,
        ) std.Io.net.Stream.Reader.Error!usize {
            const self: *@This() = @ptrCast(@alignCast(userdata orelse unreachable));
            self.read_calls += 1;
            return error.Unexpected;
        }

        fn netWrite(
            userdata: ?*anyopaque,
            _: std.Io.net.Socket.Handle,
            _: []const u8,
            _: []const []const u8,
            _: usize,
        ) std.Io.net.Stream.Writer.Error!usize {
            const self: *@This() = @ptrCast(@alignCast(userdata orelse unreachable));
            self.write_calls += 1;
            return error.Unexpected;
        }

        fn asIo(self: *@This()) std.Io {
            const S = struct {
                const table: std.Io.VTable = blk: {
                    var t = std.Io.Threaded.global_single_threaded.io().vtable.*;
                    t.netRead = netRead;
                    t.netWrite = netWrite;
                    break :blk t;
                };
            };
            return .{ .userdata = @ptrCast(self), .vtable = &S.table };
        }
    };

    {
        var fake = FakeUnexpectedIo{};
        var obs = ObservedIo.init(fake.asIo());
        const wrapped = obs.io();
        tls_attempt_obs = .{ .active = true };
        defer tls_attempt_obs = .{};

        var payload_buf: [8]u8 = undefined;
        var vecs = [_][]u8{&payload_buf};
        try std.testing.expectError(error.Unexpected, wrapped.vtable.netRead(wrapped.userdata, undefined, &vecs));
        try std.testing.expectEqual(@as(u32, 1), fake.read_calls);
        try std.testing.expectEqual(TlsIoOp.read, tls_attempt_obs.last_io_op);
        try std.testing.expectEqual(@as(?std.http.Client.RequestError, null), tls_attempt_obs.saw_reset_or_timeout);
        if (builtin.os.tag == .windows) {
            try std.testing.expect(tls_attempt_obs.saw_windows_socket_unexpected);
            try std.testing.expectEqual(
                error.ConnectionResetByPeer,
                classifyTlsTransportError(error.Unexpected, tls_attempt_obs, builtin.os.tag),
            );
        } else {
            try std.testing.expect(!tls_attempt_obs.saw_windows_socket_unexpected);
            try std.testing.expectEqual(
                error.Unexpected,
                classifyTlsTransportError(error.Unexpected, tls_attempt_obs, builtin.os.tag),
            );
        }
    }

    {
        var fake = FakeUnexpectedIo{};
        var obs = ObservedIo.init(fake.asIo());
        const wrapped = obs.io();
        tls_attempt_obs = .{ .active = true };
        defer tls_attempt_obs = .{};

        try std.testing.expectError(error.Unexpected, wrapped.vtable.netWrite(wrapped.userdata, undefined, "hi", &.{}, 0));
        try std.testing.expectEqual(@as(u32, 1), fake.write_calls);
        try std.testing.expectEqual(TlsIoOp.write, tls_attempt_obs.last_io_op);
        try std.testing.expectEqual(@as(?std.http.Client.RequestError, null), tls_attempt_obs.saw_reset_or_timeout);
        if (builtin.os.tag == .windows) {
            try std.testing.expect(tls_attempt_obs.saw_windows_socket_unexpected);
            try std.testing.expectEqual(
                error.ConnectionResetByPeer,
                classifyTlsTransportError(error.Unexpected, tls_attempt_obs, builtin.os.tag),
            );
        } else {
            try std.testing.expect(!tls_attempt_obs.saw_windows_socket_unexpected);
            try std.testing.expectEqual(
                error.Unexpected,
                classifyTlsTransportError(error.Unexpected, tls_attempt_obs, builtin.os.tag),
            );
        }
    }
}

test "classifyTlsTransportError: Windows socket Unexpected maps to ConnectionResetByPeer only for handshake disconnect" {
    try std.testing.expectEqual(
        error.Unexpected,
        classifyTlsTransportError(error.Unexpected, .{
            .active = true,
            .saw_windows_socket_unexpected = false,
        }, .windows),
    );
    try std.testing.expectEqual(
        error.ConnectionResetByPeer,
        classifyTlsTransportError(error.Unexpected, .{
            .active = true,
            .saw_windows_socket_unexpected = true,
            .bytes_read = 0,
            .last_io_op = .read,
        }, .windows),
    );
    try std.testing.expectEqual(
        error.TlsInitializationFailed,
        classifyTlsTransportError(error.Unexpected, .{
            .active = true,
            .saw_windows_socket_unexpected = true,
            .bytes_read = 4,
            .first_byte = 'E',
            .last_io_op = .read,
        }, .windows),
    );
    try std.testing.expectEqual(
        error.TlsInitializationFailed,
        classifyTlsTransportError(error.Unexpected, .{
            .active = true,
            .saw_windows_socket_unexpected = true,
            .bytes_read = 2,
            .first_byte = 0x15,
            .last_io_op = .read,
        }, .windows),
    );
    try std.testing.expectEqual(
        error.Unexpected,
        classifyTlsTransportError(error.Unexpected, .{
            .active = true,
            .saw_windows_socket_unexpected = true,
            .bytes_read = 0,
            .last_io_op = .read,
        }, .linux),
    );
}

test "ObservedIo: openRequestDirect fallback and fast path classify TLS 0-byte EOF as ConnectionResetByPeer and disable obs on return" {
    const platform = @import("platform");
    const pnet = platform.net;

    const EofServer = struct {
        listener: pnet.Listener,
        stop_flag: std.atomic.Value(bool) = .init(false),
        drained_ok: std.atomic.Value(u32) = .init(0),
        thread: std.Thread = undefined,

        fn run(self: *@This()) void {
            while (!self.stop_flag.load(.acquire)) {
                if (!pnet.pollReadable(self.listener.sock, 10)) continue;
                if (self.stop_flag.load(.acquire)) break;
                const conn = pnet.acceptConn(self.listener.sock) orelse continue;
                if (drainTlsClientHelloForTest(conn)) {
                    _ = self.drained_ok.fetchAdd(1, .acq_rel);
                }
                pnet.shutdownSocket(conn);
                pnet.closeSocket(conn);
            }
        }
    };

    const listener = try pnet.listenLoopback(0, 8);
    var srv = EofServer{ .listener = listener };
    var srv_started = false;
    defer {
        if (srv_started) {
            srv.stop_flag.store(true, .release);
            pnet.shutdownSocket(srv.listener.sock);
            srv.thread.join();
        }
        pnet.closeSocket(srv.listener.sock);
    }
    srv.thread = try std.Thread.spawn(.{}, EofServer.run, .{&srv});
    srv_started = true;

    var io_rt = platform.signal.threadedIo(std.testing.allocator, .{});
    defer io_rt.deinit();

    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "https://127.0.0.1:{d}/v1/messages", .{srv.listener.port});
    const uri = try std.Uri.parse(url);

    {
        const NoConcurrentIo = struct {
            base: std.Io,

            fn failConcurrent(
                _: ?*anyopaque,
                _: usize,
                _: std.mem.Alignment,
                _: []const u8,
                _: std.mem.Alignment,
                _: *const fn (*const anyopaque, *anyopaque) void,
            ) std.Io.ConcurrentError!*std.Io.AnyFuture {
                return error.ConcurrencyUnavailable;
            }

            fn wrap(base: std.Io) std.Io {
                const S = struct {
                    var base_vtable: *const std.Io.VTable = undefined;
                    var table: std.Io.VTable = undefined;
                };
                S.base_vtable = base.vtable;
                S.table = base.vtable.*;
                S.table.concurrent = failConcurrent;
                return .{ .userdata = base.userdata, .vtable = &S.table };
            }
        };

        const base = NoConcurrentIo.wrap(platform.name_lookup.cancelable(io_rt.io()));
        var obs = ObservedIo.init(base);
        var client: std.http.Client = .{
            .allocator = std.testing.allocator,
            .io = obs.io(),
            .now = std.Io.Clock.real.now(io_rt.io()),
        };
        defer client.deinit();

        try expectOpenRequestError(
            error.ConnectionResetByPeer,
            .eof,
            openRequestWithTimeout(&client, .POST, uri, .{ .keep_alive = false }, null, DEFAULT_CONNECT_TIMEOUT_MS),
        );
        try std.testing.expect(!tls_attempt_obs.active);
    }

    {
        var obs = ObservedIo.init(platform.name_lookup.cancelable(io_rt.io()));
        var client: std.http.Client = .{
            .allocator = std.testing.allocator,
            .io = platform.name_lookup.cancelable(io_rt.io()),
            .now = std.Io.Clock.real.now(io_rt.io()),
        };
        defer client.deinit();
        obs.bind(&client);

        try expectOpenRequestError(
            error.ConnectionResetByPeer,
            .eof,
            openRequest(&client, .POST, uri, .{ .keep_alive = false }, null),
        );
        try std.testing.expect(!tls_attempt_obs.active);

        const unwrapped = ObservedIo.unwrap(client.io);
        try std.testing.expect(platform.name_lookup.isCancelable(unwrapped));
        const obs2 = ObservedIo.init(client.io);
        try std.testing.expectEqual(unwrapped.vtable, obs2.base.vtable);
        try std.testing.expectEqual(unwrapped.userdata, obs2.base.userdata);

        try std.testing.expect(shouldObserveTls(&client, uri));
        try std.testing.expect(!shouldObserveTls(&client, try std.Uri.parse("http://127.0.0.1:80/v1/messages")));
        var dummy_proxy: std.http.Client.Proxy = .{
            .protocol = .plain,
            .host = .{ .bytes = "127.0.0.1" },
            .authorization = null,
            .port = 8080,
            .supports_connect = true,
        };
        client.https_proxy = &dummy_proxy;
        try std.testing.expect(!shouldObserveTls(&client, uri));
        client.https_proxy = null;
        client.http_proxy = &dummy_proxy;
        try std.testing.expect(!shouldObserveTls(&client, uri));
        client.http_proxy = null;
    }

    {
        const Holder = struct {
            http_client: std.http.Client,
            observe_io: ObservedIo,
        };
        const base_io = platform.name_lookup.cancelable(io_rt.io());
        var old = Holder{
            .http_client = .{
                .allocator = std.testing.allocator,
                .io = base_io,
                .now = std.Io.Clock.real.now(io_rt.io()),
            },
            .observe_io = ObservedIo.init(base_io),
        };
        old.observe_io.bind(&old.http_client);
        try std.testing.expectEqual(@intFromPtr(&old.observe_io), old.observe_io.bound_self.load(.acquire));
        try std.testing.expectEqual(@as(?*anyopaque, @ptrCast(&old.observe_io)), old.http_client.io.userdata);

        var moved = old;
        @memset(@as([*]volatile u8, @ptrCast(&old))[0..@sizeOf(Holder)], 0xaa);
        defer {
            moved.observe_io.unbind(&moved.http_client);
            moved.http_client.deinit();
        }

        moved.observe_io.bind(&moved.http_client);
        try std.testing.expectEqual(@intFromPtr(&moved.observe_io), moved.observe_io.bound_self.load(.acquire));
        try std.testing.expectEqual(@as(?*anyopaque, @ptrCast(&moved.observe_io)), moved.http_client.io.userdata);
        try expectOpenRequestError(
            error.ConnectionResetByPeer,
            .eof,
            openRequest(&moved.http_client, .POST, uri, .{ .keep_alive = false }, null),
        );
        try std.testing.expect(!tls_attempt_obs.active);
    }

    try std.testing.expectEqual(@as(u32, 3), srv.drained_ok.load(.acquire));
}

test "ObservedIo: TLS handshake TCP RST classifies as ConnectionResetByPeer across openRequestWithTimeout and openRequest" {
    const platform = @import("platform");
    const pnet = platform.net;

    const RstServer = struct {
        listener: pnet.Listener,
        stop_flag: std.atomic.Value(bool) = .init(false),
        accepted: std.atomic.Value(u32) = .init(0),
        rst_applied: std.atomic.Value(u32) = .init(0),
        thread: std.Thread = undefined,

        fn run(self: *@This()) void {
            while (!self.stop_flag.load(.acquire)) {
                if (!pnet.pollReadable(self.listener.sock, 10)) continue;
                if (self.stop_flag.load(.acquire)) break;
                const conn = pnet.acceptConn(self.listener.sock) orelse continue;
                _ = self.accepted.fetchAdd(1, .acq_rel);
                _ = drainTlsClientHelloForTest(conn);
                if (setSocketLingerZeroForTest(conn)) {
                    _ = self.rst_applied.fetchAdd(1, .acq_rel);
                }
                pnet.closeSocket(conn);
            }
        }
    };

    const listener = try pnet.listenLoopback(0, 8);
    var srv = RstServer{ .listener = listener };
    var srv_started = false;
    defer {
        if (srv_started) {
            srv.stop_flag.store(true, .release);
            pnet.shutdownSocket(srv.listener.sock);
            srv.thread.join();
        }
        pnet.closeSocket(srv.listener.sock);
    }
    srv.thread = try std.Thread.spawn(.{}, RstServer.run, .{&srv});
    srv_started = true;

    var io_rt = platform.signal.threadedIo(std.testing.allocator, .{});
    defer io_rt.deinit();

    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "https://127.0.0.1:{d}/v1/messages", .{srv.listener.port});
    const uri = try std.Uri.parse(url);

    const base_io = platform.name_lookup.cancelable(io_rt.io());
    var obs = ObservedIo.init(base_io);
    var client: std.http.Client = .{
        .allocator = std.testing.allocator,
        .io = base_io,
        .now = std.Io.Clock.real.now(io_rt.io()),
    };
    defer {
        obs.unbind(&client);
        client.deinit();
    }
    obs.bind(&client);

    try expectOpenRequestError(
        error.ConnectionResetByPeer,
        .rst,
        openRequestWithTimeout(&client, .POST, uri, .{ .keep_alive = false }, null, DEFAULT_CONNECT_TIMEOUT_MS),
    );
    try std.testing.expect(!tls_attempt_obs.active);

    try expectOpenRequestError(
        error.ConnectionResetByPeer,
        .rst,
        openRequest(&client, .POST, uri, .{ .keep_alive = false }, null),
    );
    try std.testing.expect(!tls_attempt_obs.active);
    try std.testing.expectEqual(@as(u32, 2), srv.accepted.load(.acquire));
    try std.testing.expectEqual(@as(u32, 2), srv.rst_applied.load(.acquire));
}
