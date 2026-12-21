const std = @import("std");
const builtin = @import("builtin");
const is_windows = builtin.os.tag == .windows;
const platform = @import("platform");
const abort_util = @import("abort.zig");
const file_digest = @import("file_digest.zig");
const release_source = @import("release_source.zig");
const time = @import("time.zig");
const url_util = @import("url.zig");

pub const default_progress_interval_ms: u64 = 200;
const default_control_bytes: usize = 64 * 1024;
const default_user_agent = "metacodes";

pub const Error = error{
    CurlUnavailable,
    InvalidUrl,
    InsecureUrl,
    UrlHasCredentials,
    RedirectDisallowed,
    HttpStatus,
    MissingOnMirror,
    TooLarge,
    DigestMismatch,
    ConnectFailed,
    TransferFailed,
    Timeout,
    Aborted,
    OutOfMemory,
};

pub const ProgressFn = *const fn (ctx: ?*const anyopaque, received_bytes: u64, total_bytes: u64) void;

pub const Options = struct {
    curl: ?[]const u8 = null,
    user_agent: []const u8 = default_user_agent,
    max_bytes: u64,
    expected_sha256: ?[]const u8 = null,
    allowed_redirect_prefix: ?[]const u8 = null,
    timeout_ms: u64 = 60_000,
    deadline_ms: ?i64 = null,
    connect_timeout_s: u32 = 10,
    max_time_s: u32 = 60,
    retries: u32 = 0,
    retry_delay_s: u32 = 1,
    abort: ?*const abort_util.AbortSignal = null,
    progress_ctx: ?*const anyopaque = null,
    progress_cb: ?ProgressFn = null,
    progress_interval_ms: u64 = default_progress_interval_ms,
};

pub const Report = struct {
    url: []const u8 = "",
    redirect_url: []const u8 = "",
    http_status: u16 = 0,
    curl_exit: i32 = 0,
    hops: u8 = 0,
};

pub const Result = struct {
    bytes: u64,
    hops: u8,
};

pub fn looksLikePage(bytes: []const u8) bool {
    const start = std.mem.trimStart(u8, bytes, " \t\r\n\xef\xbb\xbf");
    return start.len > 0 and start[0] == '<';
}

pub fn curlExitToError(code: i32) Error {
    return switch (code) {
        22 => error.HttpStatus,
        63 => error.TooLarge,
        1, 3 => error.InvalidUrl,
        28 => error.Timeout,
        5, 6, 7, 35, 51, 53, 54, 58, 59, 60, 77, 83, 90, 91, 97 => error.ConnectFailed,
        else => error.TransferFailed,
    };
}

pub fn validateInitialUrl(url: []const u8) Error!bool {
    _ = release_source.checkRequestUrl(url, false) catch |err| return mapBaseError(err);
    return release_source.isLoopbackUrl(url) catch error.InvalidUrl;
}

pub fn validateRedirectTarget(initial_is_loopback: bool, allowed_prefix: []const u8, target: []const u8) Error!bool {
    if (target.len == 0 or allowed_prefix.len == 0) return error.RedirectDisallowed;
    _ = release_source.checkRequestUrl(target, true) catch |err| return mapBaseError(err);
    const target_is_loopback = release_source.isLoopbackUrl(target) catch return error.InvalidUrl;
    if (!initial_is_loopback and target_is_loopback) return error.RedirectDisallowed;
    if (!std.mem.startsWith(u8, target, allowed_prefix)) return error.RedirectDisallowed;
    if (!url_util.sameOrigin(allowed_prefix, target)) return error.RedirectDisallowed;
    return target_is_loopback;
}

pub fn downloadToFile(
    arena: std.mem.Allocator,
    io: std.Io,
    url: []const u8,
    dest: []const u8,
    opts: Options,
    report: *Report,
) !Result {
    report.* = .{ .url = url };
    if (opts.abort) |sig| if (sig.isAborted()) return error.Aborted;

    const initial_loopback = try validateInitialUrl(url);
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const found = opts.curl orelse (platform.exe_lookup.lookup(if (is_windows) "curl.exe" else "curl", &path_buf) orelse return error.CurlUnavailable);
    const curl_path = try arena.dupe(u8, found);

    const deadline_ms = opts.deadline_ms orelse (time.nowMs() + @as(i64, @intCast(@min(opts.timeout_ms, @as(u64, std.math.maxInt(i64))))));

    var current_url = url;
    var current_loopback = initial_loopback;
    var hop: u8 = 0;

    errdefer std.Io.Dir.cwd().deleteFile(io, dest) catch {};

    while (true) {
        hop += 1;
        report.url = current_url;
        report.hops = hop;

        if (opts.abort) |sig| if (sig.isAborted()) return error.Aborted;
        const rem_ms = deadline_ms - time.nowMs();
        if (rem_ms <= 0) return error.Timeout;

        const out = try runHop(arena, io, curl_path, current_url, current_loopback, dest, rem_ms, opts, report);
        report.http_status = out.http_status;

        if (out.http_status >= 300 and out.http_status < 400) {
            std.Io.Dir.cwd().deleteFile(io, dest) catch {};
            report.redirect_url = out.redirect_url;
            if (hop >= 2) return error.RedirectDisallowed;
            const prefix = opts.allowed_redirect_prefix orelse return error.RedirectDisallowed;
            const next_loopback = try validateRedirectTarget(initial_loopback, prefix, out.redirect_url);
            current_url = out.redirect_url;
            current_loopback = next_loopback;
            continue;
        }
        if (out.http_status < 200 or out.http_status >= 300) return error.HttpStatus;
        break;
    }

    const size = (try std.Io.Dir.cwd().statFile(io, dest, .{})).size;
    if (size > opts.max_bytes) return error.TooLarge;

    if (opts.expected_sha256) |expected_hex| {
        const actual = try file_digest.fileSha256(io, dest);
        if (!std.mem.eql(u8, &actual, expected_hex)) {
            var head_buf: [512]u8 = undefined;
            const head = std.Io.Dir.cwd().readFile(io, dest, &head_buf) catch return error.DigestMismatch;
            return if (looksLikePage(head)) error.MissingOnMirror else error.DigestMismatch;
        }
    }

    if (opts.progress_cb) |cb| cb(opts.progress_ctx, size, opts.max_bytes);
    return .{ .bytes = size, .hops = hop };
}

const WriteOut = struct {
    http_status: u16,
    redirect_url: []const u8,
};

fn runHop(
    arena: std.mem.Allocator,
    io: std.Io,
    curl_path: []const u8,
    url: []const u8,
    is_loopback: bool,
    dest: []const u8,
    rem_ms: i64,
    opts: Options,
    report: *Report,
) Error!WriteOut {
    const cap_ms: u64 = @intCast(rem_ms);
    const ceil_s: u32 = @intCast(@min(@as(i64, std.math.maxInt(u32)), @divTrunc(rem_ms + 999, 1000)));
    const max_time_s: u32 = @max(@as(u32, 1), @min(opts.max_time_s, ceil_s));
    const connect_timeout_s: u32 = @max(@as(u32, 1), @min(opts.connect_timeout_s, max_time_s));
    const protocols = if (is_loopback) "=http,https" else "=https";

    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{
        curl_path,
        "-q",
        "-f",
        "-sS",
        "--max-redirs",
        "0",
        "--retry",
        try std.fmt.allocPrint(arena, "{d}", .{opts.retries}),
    });
    if (opts.retries > 0) {
        try argv.appendSlice(arena, &.{
            "--retry-delay",
            try std.fmt.allocPrint(arena, "{d}", .{opts.retry_delay_s}),
        });
    }
    try argv.appendSlice(arena, &.{
        "--connect-timeout",
        try std.fmt.allocPrint(arena, "{d}", .{connect_timeout_s}),
        "--max-time",
        try std.fmt.allocPrint(arena, "{d}", .{max_time_s}),
        "--max-filesize",
        try std.fmt.allocPrint(arena, "{d}", .{opts.max_bytes}),
        "--proto",
        protocols,
        "--proto-redir",
        protocols,
        "-A",
        opts.user_agent,
    });
    if (is_loopback) try argv.appendSlice(arena, &.{ "--noproxy", "*" });
    try argv.appendSlice(arena, &.{
        "-o",
        dest,
        "-w",
        "%{http_code}\n%{redirect_url}",
        url,
    });

    const zargv = try zArgv(arena, argv.items);
    var progress_bridge: ProgressBridge = .{
        .io = io,
        .dest = dest,
        .max_bytes = opts.max_bytes,
        .user_ctx = opts.progress_ctx,
        .cb = opts.progress_cb,
    };

    const captured = platform.process.capture(zargv, arena, .{
        .timeout_ms = cap_ms,
        .max_bytes = default_control_bytes,
        .want_stderr = true,
        .inherit_env = true,
        .abort_ctx = if (opts.abort) |sig| @ptrCast(sig) else null,
        .abort_poll = if (opts.abort != null) AbortBridge.poll else null,
        .tick_ctx = if (opts.progress_cb != null) @ptrCast(&progress_bridge) else null,
        .tick_cb = if (opts.progress_cb != null) ProgressBridge.tick else null,
        .tick_interval_ms = opts.progress_interval_ms,
    }) catch |err| return switch (err) {
        error.Aborted => error.Aborted,
        error.Timeout => error.Timeout,
        error.OutOfMemory => error.OutOfMemory,
        else => error.CurlUnavailable,
    };

    if (captured.exit_code != 0) {
        report.curl_exit = captured.exit_code;
        if (parseWriteOut(captured.stdout)) |partial| {
            report.http_status = partial.http_status;
        } else |_| {}
        return curlExitToError(captured.exit_code);
    }
    return parseWriteOut(captured.stdout);
}

fn parseWriteOut(stdout: []const u8) Error!WriteOut {
    const trimmed = std.mem.trimEnd(u8, stdout, "\r\n");
    const nl = std.mem.indexOfScalar(u8, trimmed, '\n') orelse trimmed.len;
    const code_str = std.mem.trim(u8, trimmed[0..nl], " \r");
    const status = std.fmt.parseInt(u16, code_str, 10) catch return error.TransferFailed;
    const redirect = if (nl < trimmed.len) std.mem.trim(u8, trimmed[nl + 1 ..], " \r") else "";
    return .{ .http_status = status, .redirect_url = redirect };
}

fn mapBaseError(err: release_source.BaseError) Error {
    return switch (err) {
        error.InvalidReleaseBase => error.InvalidUrl,
        error.InsecureReleaseBase => error.InsecureUrl,
        error.ReleaseBaseHasCredentials => error.UrlHasCredentials,
    };
}

fn zArgv(arena: std.mem.Allocator, argv: []const []const u8) error{OutOfMemory}![]const ?[*:0]const u8 {
    const out = try arena.alloc(?[*:0]const u8, argv.len + 1);
    for (argv, 0..) |arg, i| out[i] = (try arena.dupeZ(u8, arg)).ptr;
    out[argv.len] = null;
    return out;
}

const AbortBridge = struct {
    fn poll(ctx: ?*const anyopaque) bool {
        const signal: *const abort_util.AbortSignal = @ptrCast(@alignCast(ctx.?));
        return signal.isAborted();
    }
};

const ProgressBridge = struct {
    io: std.Io,
    dest: []const u8,
    max_bytes: u64,
    user_ctx: ?*const anyopaque,
    cb: ?ProgressFn,

    fn tick(ctx: ?*const anyopaque, _: u64, _: []const u8) void {
        const self: *const ProgressBridge = @ptrCast(@alignCast(ctx.?));
        const cb = self.cb orelse return;
        const st = std.Io.Dir.cwd().statFile(self.io, self.dest, .{}) catch return;
        cb(self.user_ctx, st.size, self.max_bytes);
    }
};

const testing = std.testing;
const net = platform.net;

test "validateInitialUrl and validateRedirectTarget enforce https and origin rules" {
    try testing.expect(!(try validateInitialUrl("https://downloads.metask-ai.com/metacodes/v1/a.tar.xz")));
    try testing.expect(try validateInitialUrl("http://127.0.0.1:8080/a.tar.xz"));
    try testing.expectError(error.InsecureUrl, validateInitialUrl("http://downloads.metask-ai.com/a.tar.xz"));
    try testing.expectError(error.UrlHasCredentials, validateInitialUrl("https://u:p@downloads.metask-ai.com/a"));
    try testing.expectError(error.UrlHasCredentials, validateInitialUrl("https://downloads.metask-ai.com/a?x=1"));
    try testing.expectError(error.UrlHasCredentials, validateInitialUrl("https://downloads.metask-ai.com/a#x"));
    try testing.expectError(error.InvalidUrl, validateInitialUrl("https://evil.example\\@downloads.metask-ai.com/a"));

    try testing.expect(!(try validateRedirectTarget(
        false,
        "https://release-assets.githubusercontent.com/",
        "https://release-assets.githubusercontent.com/asset?sig=abc",
    )));
    try testing.expectError(
        error.RedirectDisallowed,
        validateRedirectTarget(false, "https://release-assets.githubusercontent.com/", "https://evil.example/asset"),
    );
    try testing.expectError(
        error.RedirectDisallowed,
        validateRedirectTarget(false, "http://127.0.0.1:1234/", "http://127.0.0.1:1234/asset"),
    );
    try testing.expectError(
        error.InsecureUrl,
        validateRedirectTarget(false, "https://release-assets.githubusercontent.com/", "http://release-assets.githubusercontent.com/asset"),
    );
    try testing.expectError(
        error.RedirectDisallowed,
        validateRedirectTarget(true, "http://127.0.0.1:123", "http://127.0.0.1:1234/asset"),
    );
    try testing.expect(try validateRedirectTarget(true, "http://127.0.0.1:1234/", "http://127.0.0.1:1234/asset?tok=1"));
}

test "parseWriteOut parses status and optional redirect url" {
    const ok = try parseWriteOut("200\n");
    try testing.expectEqual(@as(u16, 200), ok.http_status);
    try testing.expectEqualStrings("", ok.redirect_url);

    const redir = try parseWriteOut("302\nhttps://release-assets.githubusercontent.com/x?a=1\r\n");
    try testing.expectEqual(@as(u16, 302), redir.http_status);
    try testing.expectEqualStrings("https://release-assets.githubusercontent.com/x?a=1", redir.redirect_url);

    try testing.expectError(error.TransferFailed, parseWriteOut("not-a-code\n"));
}

test "looksLikePage detects HTML fallback documents" {
    try testing.expect(looksLikePage("<!DOCTYPE html><html><meta name=\"tcb-spa-fallback\"></html>"));
    try testing.expect(looksLikePage("\xef\xbb\xbf  <html>"));
    try testing.expect(!looksLikePage("binary"));
    try testing.expect(!looksLikePage(""));
}

const TestServer = struct {
    listener: net.Listener,
    stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    thread: ?std.Thread = null,
    requests: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    redirect_location: []const u8 = "",
    payload: []const u8 = "hello-curl-download",

    fn start(self: *TestServer) !void {
        self.listener = try net.listenLoopback(0, 16);
        self.thread = try platform.thread.spawn(.waiter, serve, .{self});
    }

    fn deinit(self: *TestServer) void {
        self.stop.store(true, .release);
        if (net.connectLoopback(self.listener.port)) |s| {
            net.closeSocket(s);
        } else |_| {}
        if (self.thread) |t| t.join();
        net.closeSocket(self.listener.sock);
    }

    fn serve(self: *TestServer) void {
        while (!self.stop.load(.acquire)) {
            const conn = net.acceptConn(self.listener.sock) orelse continue;
            defer net.closeSocket(conn);
            if (self.stop.load(.acquire)) return;
            net.setRecvTimeoutMs(conn, 2000);
            var req_buf: [4096]u8 = undefined;
            const n = net.recv(conn, &req_buf);
            if (n <= 0) continue;
            const req = req_buf[0..@intCast(n)];
            const eol = std.mem.indexOf(u8, req, "\r\n") orelse req.len;
            const first = req[0..eol];
            var it = std.mem.splitScalar(u8, first, ' ');
            _ = it.next();
            const path = it.next() orelse "/";
            _ = self.requests.fetchAdd(1, .monotonic);

            var hdr_buf: [1024]u8 = undefined;
            if (std.mem.startsWith(u8, path, "/ok")) {
                const hdr = std.fmt.bufPrint(&hdr_buf, "HTTP/1.1 200 OK\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{self.payload.len}) catch return;
                sendAll(conn, hdr);
                sendAll(conn, self.payload);
            } else if (std.mem.eql(u8, path, "/html")) {
                const body = "<!DOCTYPE html><html><body>not found</body></html>";
                const hdr = std.fmt.bufPrint(&hdr_buf, "HTTP/1.1 200 OK\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{body.len}) catch return;
                sendAll(conn, hdr);
                sendAll(conn, body);
            } else if (std.mem.eql(u8, path, "/redir-ok")) {
                const hdr = std.fmt.bufPrint(&hdr_buf, "HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:{d}/ok?sig=test\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", .{self.listener.port}) catch return;
                sendAll(conn, hdr);
            } else if (std.mem.eql(u8, path, "/redir-bad")) {
                const hdr = std.fmt.bufPrint(&hdr_buf, "HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:{d}/ok?sig=test\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", .{self.listener.port}) catch return;
                sendAll(conn, hdr);
            } else if (std.mem.eql(u8, path, "/redir-loop")) {
                const hdr = std.fmt.bufPrint(&hdr_buf, "HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:{d}/redir-loop\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", .{self.listener.port}) catch return;
                sendAll(conn, hdr);
            } else if (std.mem.eql(u8, path, "/redir-custom")) {
                const hdr = std.fmt.bufPrint(&hdr_buf, "HTTP/1.1 302 Found\r\nLocation: {s}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", .{self.redirect_location}) catch return;
                sendAll(conn, hdr);
            } else if (std.mem.eql(u8, path, "/slow")) {
                const hdr = "HTTP/1.1 200 OK\r\nContent-Length: 1000\r\nConnection: close\r\n\r\n";
                sendAll(conn, hdr);
                sendAll(conn, "part");
                var waited: u32 = 0;
                while (waited < 10_000 and !self.stop.load(.acquire)) : (waited += 50) {
                    if (net.pollReadable(conn, 50)) {
                        var drain: [64]u8 = undefined;
                        if (net.recv(conn, &drain) <= 0) break;
                    }
                }
            } else {
                sendAll(conn, "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
            }
        }
    }

    fn sendAll(conn: net.Socket, data: []const u8) void {
        var off: usize = 0;
        while (off < data.len) {
            const n = net.send(conn, data[off..]);
            if (n <= 0) return;
            off += @intCast(n);
        }
    }
};

fn sha256Hex(bytes: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

test "downloadToFile handles digest, html fallback, redirects, limits, abort, and budget" {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    if (platform.exe_lookup.lookup(if (is_windows) "curl.exe" else "curl", &path_buf) == null) return error.SkipZigTest;

    var srv: TestServer = .{ .listener = undefined };
    try srv.start();
    defer srv.deinit();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(testing.io, &root_buf);
    const root = root_buf[0..root_len];

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const expected_hex = sha256Hex(srv.payload);
    const origin = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}/", .{srv.listener.port});

    const ProgressCounter = struct {
        calls: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
        last_bytes: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
        fn onProgress(ctx: ?*const anyopaque, received: u64, _: u64) void {
            const self: *@This() = @ptrCast(@alignCast(@constCast(ctx.?)));
            _ = self.calls.fetchAdd(1, .monotonic);
            self.last_bytes.store(received, .monotonic);
        }
    };

    {
        var pc: ProgressCounter = .{};
        var report: Report = .{};
        const dest = try std.fs.path.join(arena, &.{ root, "ok.bin" });
        const url = try std.fmt.allocPrint(arena, "{s}ok", .{origin});
        const res = try downloadToFile(arena, testing.io, url, dest, .{
            .max_bytes = 1024,
            .expected_sha256 = &expected_hex,
            .progress_ctx = @ptrCast(&pc),
            .progress_cb = ProgressCounter.onProgress,
        }, &report);
        try testing.expectEqual(@as(u64, srv.payload.len), res.bytes);
        try testing.expectEqual(@as(u8, 1), res.hops);
        try testing.expectEqual(@as(u16, 200), report.http_status);
        try testing.expect(pc.calls.load(.monotonic) >= 1);
        try testing.expectEqual(@as(u64, srv.payload.len), pc.last_bytes.load(.monotonic));
    }

    {
        var report: Report = .{};
        const dest = try std.fs.path.join(arena, &.{ root, "bad-sum.bin" });
        const url = try std.fmt.allocPrint(arena, "{s}ok", .{origin});
        try testing.expectError(error.DigestMismatch, downloadToFile(arena, testing.io, url, dest, .{
            .max_bytes = 1024,
            .expected_sha256 = "0" ** 64,
        }, &report));
        try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(testing.io, dest, .{}));
    }

    {
        var report: Report = .{};
        const dest = try std.fs.path.join(arena, &.{ root, "html.bin" });
        const url = try std.fmt.allocPrint(arena, "{s}html", .{origin});
        try testing.expectError(error.MissingOnMirror, downloadToFile(arena, testing.io, url, dest, .{
            .max_bytes = 1024,
            .expected_sha256 = &expected_hex,
        }, &report));
        try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(testing.io, dest, .{}));
    }

    {
        var report: Report = .{};
        const dest = try std.fs.path.join(arena, &.{ root, "too-large.bin" });
        const url = try std.fmt.allocPrint(arena, "{s}ok", .{origin});
        try testing.expectError(error.TooLarge, downloadToFile(arena, testing.io, url, dest, .{
            .max_bytes = 4,
        }, &report));
        try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(testing.io, dest, .{}));
    }

    {
        var report: Report = .{};
        const dest = try std.fs.path.join(arena, &.{ root, "missing.bin" });
        const url = try std.fmt.allocPrint(arena, "{s}missing", .{origin});
        try testing.expectError(error.HttpStatus, downloadToFile(arena, testing.io, url, dest, .{
            .max_bytes = 1024,
        }, &report));
        try testing.expectEqual(@as(u16, 404), report.http_status);
        try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(testing.io, dest, .{}));
    }

    {
        var report: Report = .{};
        const dest = try std.fs.path.join(arena, &.{ root, "redir-denied.bin" });
        const url = try std.fmt.allocPrint(arena, "{s}redir-ok", .{origin});
        try testing.expectError(error.RedirectDisallowed, downloadToFile(arena, testing.io, url, dest, .{
            .max_bytes = 1024,
        }, &report));
        try testing.expectEqual(@as(u16, 302), report.http_status);
        try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(testing.io, dest, .{}));
    }

    {
        var report: Report = .{};
        const dest = try std.fs.path.join(arena, &.{ root, "redir-ok.bin" });
        const url = try std.fmt.allocPrint(arena, "{s}redir-ok", .{origin});
        const res = try downloadToFile(arena, testing.io, url, dest, .{
            .max_bytes = 1024,
            .expected_sha256 = &expected_hex,
            .allowed_redirect_prefix = origin,
        }, &report);
        try testing.expectEqual(@as(u64, srv.payload.len), res.bytes);
        try testing.expectEqual(@as(u8, 2), res.hops);
    }

    {
        var report: Report = .{};
        const dest = try std.fs.path.join(arena, &.{ root, "redir-loop.bin" });
        const url = try std.fmt.allocPrint(arena, "{s}redir-loop", .{origin});
        try testing.expectError(error.RedirectDisallowed, downloadToFile(arena, testing.io, url, dest, .{
            .max_bytes = 1024,
            .allowed_redirect_prefix = origin,
        }, &report));
        try testing.expectEqual(@as(u8, 2), report.hops);
        try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(testing.io, dest, .{}));
    }

    {
        srv.redirect_location = "https://other.example/file";
        var report: Report = .{};
        const dest = try std.fs.path.join(arena, &.{ root, "redir-other.bin" });
        const url = try std.fmt.allocPrint(arena, "{s}redir-custom", .{origin});
        try testing.expectError(error.RedirectDisallowed, downloadToFile(arena, testing.io, url, dest, .{
            .max_bytes = 1024,
            .allowed_redirect_prefix = origin,
        }, &report));
        try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(testing.io, dest, .{}));
    }

    {
        var sig = abort_util.AbortSignal.init();
        const Trigger = struct {
            sig: *abort_util.AbortSignal,
            fn run(self: *@This()) void {
                platform.sync.sleepMs(250);
                self.sig.abort(.user_ctrl_c);
            }
        };
        var trig: Trigger = .{ .sig = &sig };
        const t = try platform.thread.spawn(.waiter, Trigger.run, .{&trig});
        defer t.join();

        var report: Report = .{};
        const dest = try std.fs.path.join(arena, &.{ root, "aborted.bin" });
        const url = try std.fmt.allocPrint(arena, "{s}slow", .{origin});
        const started = time.nowMs();
        try testing.expectError(error.Aborted, downloadToFile(arena, testing.io, url, dest, .{
            .max_bytes = 2048,
            .timeout_ms = 5_000,
            .abort = &sig,
        }, &report));
        try testing.expect(time.nowMs() - started < 3_000);
        try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(testing.io, dest, .{}));
    }

    {
        var pc: ProgressCounter = .{};
        var report: Report = .{};
        const dest = try std.fs.path.join(arena, &.{ root, "timeout.bin" });
        const url = try std.fmt.allocPrint(arena, "{s}slow", .{origin});
        const started = time.nowMs();
        try testing.expectError(error.Timeout, downloadToFile(arena, testing.io, url, dest, .{
            .max_bytes = 2048,
            .timeout_ms = 600,
            .progress_ctx = @ptrCast(&pc),
            .progress_cb = ProgressCounter.onProgress,
        }, &report));
        try testing.expect(time.nowMs() - started < 4_000);
        try testing.expect(pc.calls.load(.monotonic) >= 1);
        try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(testing.io, dest, .{}));
    }
}
