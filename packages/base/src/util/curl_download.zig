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
    SpawnFailed,
    PipeFailed,
    ReadError,
    RenameFailed,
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

pub const ProgressFn = *const fn (ctx: ?*anyopaque, received_bytes: u64, total_bytes: u64) void;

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
    progress_ctx: ?*anyopaque = null,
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

pub fn mapCaptureError(err: platform.process.CaptureError) Error {
    return switch (err) {
        error.Aborted => error.Aborted,
        error.Timeout => error.Timeout,
        error.OutOfMemory => error.OutOfMemory,
        error.SpawnFailed, error.ChildExecFailed, error.ChildChdirFailed => error.SpawnFailed,
        error.PipeFailed => error.PipeFailed,
        error.ReadError => error.ReadError,
    };
}

pub fn curlProtocols(url: []const u8, is_loopback: bool) []const u8 {
    if (!is_loopback) return "=https";
    const uri = std.Uri.parse(url) catch return "=https";
    if (std.ascii.eqlIgnoreCase(uri.scheme, "http")) return "=http,https";
    return "=https";
}

pub fn validateInitialUrl(url: []const u8) Error!bool {
    _ = release_source.checkRequestUrl(url, false) catch |err| return mapBaseError(err);
    return release_source.isLoopbackUrl(url) catch error.InvalidUrl;
}

pub fn validateRedirectTarget(initial_is_loopback: bool, allowed_prefix: []const u8, target: []const u8) Error!bool {
    if (target.len == 0 or allowed_prefix.len == 0) return error.RedirectDisallowed;
    _ = release_source.checkRequestUrl(target, true) catch |err| return mapBaseError(err);
    if (hasParentTraversal(target)) return error.RedirectDisallowed;
    const target_is_loopback = release_source.isLoopbackUrl(target) catch return error.InvalidUrl;
    if (!initial_is_loopback and target_is_loopback) return error.RedirectDisallowed;
    if (!std.mem.startsWith(u8, target, allowed_prefix)) return error.RedirectDisallowed;
    if (!url_util.sameOrigin(allowed_prefix, target)) return error.RedirectDisallowed;
    return target_is_loopback;
}

fn hasParentTraversal(url: []const u8) bool {
    const uri = std.Uri.parse(url) catch return true;
    const raw_path = switch (uri.path) {
        .raw => |p| p,
        .percent_encoded => |p| p,
    };
    var it = std.mem.splitScalar(u8, raw_path, '/');
    while (it.next()) |seg| {
        if (std.mem.eql(u8, seg, "..")) return true;
        if (std.ascii.eqlIgnoreCase(seg, "%2e%2e") or
            std.ascii.eqlIgnoreCase(seg, ".%2e") or
            std.ascii.eqlIgnoreCase(seg, "%2e.")) return true;
    }
    return false;
}

pub fn buildCurlArgv(
    arena: std.mem.Allocator,
    curl_path: []const u8,
    url: []const u8,
    is_loopback: bool,
    dest: []const u8,
    rem_ms: i64,
    opts: Options,
) error{OutOfMemory}![]const []const u8 {
    const ceil_s: u32 = @intCast(@min(@as(i64, std.math.maxInt(u32)), @divTrunc(rem_ms + 999, 1000)));
    const max_time_s: u32 = @max(@as(u32, 1), @min(opts.max_time_s, ceil_s));
    const connect_timeout_s: u32 = @max(@as(u32, 1), @min(opts.connect_timeout_s, max_time_s));
    const protocols = curlProtocols(url, is_loopback);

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
        "-g",
        "-o",
        dest,
        "-w",
        "%{http_code}\n%{redirect_url}",
        "--",
        url,
    });
    return argv.toOwnedSlice(arena);
}

pub fn buildCaptureOpts(
    cap_ms: u64,
    opts: Options,
    progress_bridge: *const ProgressBridge,
) platform.process.CaptureOpts {
    return .{
        .tree_stop = .required,
        .timeout_ms = cap_ms,
        .max_bytes = default_control_bytes,
        .want_stderr = true,
        .inherit_env = true,
        .abort_ctx = if (opts.abort) |sig| @ptrCast(sig) else null,
        .abort_poll = if (opts.abort != null) AbortBridge.poll else null,
        .tick_ctx = if (opts.progress_cb != null) @ptrCast(progress_bridge) else null,
        .tick_cb = if (opts.progress_cb != null) ProgressBridge.tick else null,
        .tick_interval_ms = opts.progress_interval_ms,
    };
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
    const partial_path = try std.fmt.allocPrint(arena, "{s}.partial", .{dest});

    var current_url = url;
    var current_loopback = initial_loopback;
    var hop: u8 = 0;

    errdefer std.Io.Dir.cwd().deleteFile(io, partial_path) catch {};

    while (true) {
        hop += 1;
        report.url = current_url;
        report.hops = hop;

        if (opts.abort) |sig| if (sig.isAborted()) return error.Aborted;
        const rem_ms = deadline_ms - time.nowMs();
        if (rem_ms <= 0) return error.Timeout;

        const out = try runHop(arena, io, curl_path, current_url, current_loopback, partial_path, rem_ms, opts, report);
        report.http_status = out.http_status;

        if (out.http_status >= 300 and out.http_status < 400) {
            std.Io.Dir.cwd().deleteFile(io, partial_path) catch {};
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

    const size = (try std.Io.Dir.cwd().statFile(io, partial_path, .{})).size;
    if (size > opts.max_bytes) return error.TooLarge;

    if (opts.expected_sha256) |expected_hex| {
        const actual = try file_digest.fileSha256(io, partial_path);
        if (!std.mem.eql(u8, &actual, expected_hex)) {
            var head_buf: [512]u8 = undefined;
            const head = std.Io.Dir.cwd().readFile(io, partial_path, &head_buf) catch return error.DigestMismatch;
            return if (looksLikePage(head)) error.MissingOnMirror else error.DigestMismatch;
        }
    }

    const partial_z = try arena.dupeZ(u8, partial_path);
    const dest_z = try arena.dupeZ(u8, dest);
    if (platform.fs.renameReplace(partial_z.ptr, dest_z.ptr) != 0) return error.RenameFailed;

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
    partial_path: []const u8,
    rem_ms: i64,
    opts: Options,
    report: *Report,
) Error!WriteOut {
    const cap_ms: u64 = @intCast(rem_ms);
    const argv = try buildCurlArgv(arena, curl_path, url, is_loopback, partial_path, rem_ms, opts);
    const zargv = try zArgv(arena, argv);
    var progress_bridge: ProgressBridge = .{
        .io = io,
        .dest = partial_path,
        .max_bytes = opts.max_bytes,
        .user_ctx = opts.progress_ctx,
        .cb = opts.progress_cb,
    };

    const captured = platform.process.capture(
        zargv,
        arena,
        buildCaptureOpts(cap_ms, opts, &progress_bridge),
    ) catch |err| return mapCaptureError(err);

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

pub const ProgressBridge = struct {
    io: std.Io,
    dest: []const u8,
    max_bytes: u64,
    user_ctx: ?*anyopaque,
    cb: ?ProgressFn,

    fn tick(ctx: ?*const anyopaque, _: u64, _: []const u8) void {
        const self: *const ProgressBridge = @ptrCast(@alignCast(ctx.?));
        const cb = self.cb orelse return;
        const size: u64 = if (std.Io.Dir.cwd().statFile(self.io, self.dest, .{})) |st|
            st.size
        else |err| switch (err) {
            error.FileNotFound => 0,
            else => return,
        };
        cb(self.user_ctx, size, self.max_bytes);
    }
};

const testing = std.testing;
const net = platform.net;

test "validateInitialUrl and validateRedirectTarget enforce https, origin, and traversal rules" {
    try testing.expect(!(try validateInitialUrl("https://downloads.metask-ai.com/metacodes/v1/a.tar.xz")));
    try testing.expect(try validateInitialUrl("http://127.0.0.1:8080/a.tar.xz"));
    try testing.expectError(error.InvalidUrl, validateInitialUrl("-http://example.com/a"));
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
    try testing.expectError(
        error.RedirectDisallowed,
        validateRedirectTarget(false, "https://release-assets.githubusercontent.com/sub/", "https://release-assets.githubusercontent.com/sub/../other"),
    );
    try testing.expectError(
        error.RedirectDisallowed,
        validateRedirectTarget(false, "https://release-assets.githubusercontent.com/sub/", "https://release-assets.githubusercontent.com/sub/%2e%2e/other"),
    );
    try testing.expectError(
        error.RedirectDisallowed,
        validateRedirectTarget(false, "https://release-assets.githubusercontent.com/sub/", "https://release-assets.githubusercontent.com/sub/.%2e/other"),
    );
    try testing.expect(try validateRedirectTarget(true, "http://127.0.0.1:1234/", "http://127.0.0.1:1234/asset?tok=1"));
}

test "curlProtocols keeps https loopback restricted to https" {
    try testing.expectEqualStrings("=https", curlProtocols("https://downloads.metask-ai.com/a", false));
    try testing.expectEqualStrings("=https", curlProtocols("https://127.0.0.1:8080/a", true));
    try testing.expectEqualStrings("=https", curlProtocols("https://localhost:8080/a", true));
    try testing.expectEqualStrings("=http,https", curlProtocols("http://127.0.0.1:8080/a", true));
    try testing.expectEqualStrings("=https", curlProtocols("http://example.com/a", false));
}

test "buildCurlArgv passes -g and -- before url and enforces required tree_stop" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const target_url = "https://127.0.0.1:8443/path/[1]/{2}";
    const argv = try buildCurlArgv(arena, "curl", target_url, true, "out.partial", 5000, .{
        .max_bytes = 1024,
    });
    try testing.expect(argv.len >= 4);
    try testing.expectEqualStrings("-q", argv[1]);
    try testing.expectEqualStrings("--", argv[argv.len - 2]);
    try testing.expectEqualStrings(target_url, argv[argv.len - 1]);

    var has_globoff = false;
    var proto_value: ?[]const u8 = null;
    for (argv, 0..) |arg, i| {
        if (std.mem.eql(u8, arg, "-g")) has_globoff = true;
        if (std.mem.eql(u8, arg, "--proto") and i + 1 < argv.len) proto_value = argv[i + 1];
    }
    try testing.expect(has_globoff);
    try testing.expectEqualStrings("=https", proto_value orelse return error.TestUnexpectedResult);

    const bridge: ProgressBridge = .{
        .io = testing.io,
        .dest = "out.partial",
        .max_bytes = 1024,
        .user_ctx = null,
        .cb = null,
    };
    const cap_opts = buildCaptureOpts(5000, .{ .max_bytes = 1024 }, &bridge);
    try testing.expectEqual(platform.process.TreeStop.required, cap_opts.tree_stop);
    try testing.expect(cap_opts.inherit_env);
}

test "mapCaptureError distinguishes every capture error from CurlUnavailable" {
    try testing.expectEqual(Error.Aborted, mapCaptureError(error.Aborted));
    try testing.expectEqual(Error.Timeout, mapCaptureError(error.Timeout));
    try testing.expectEqual(Error.OutOfMemory, mapCaptureError(error.OutOfMemory));
    try testing.expectEqual(Error.SpawnFailed, mapCaptureError(error.SpawnFailed));
    try testing.expectEqual(Error.SpawnFailed, mapCaptureError(error.ChildExecFailed));
    try testing.expectEqual(Error.SpawnFailed, mapCaptureError(error.ChildChdirFailed));
    try testing.expectEqual(Error.PipeFailed, mapCaptureError(error.PipeFailed));
    try testing.expectEqual(Error.ReadError, mapCaptureError(error.ReadError));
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

const progress_first_chunk = "p" ** (64 * 1024);
const progress_flush_chunk = "f" ** (64 * 1024);
const progress_tail_chunk = "0123456789abcdef";

const TestServer = struct {
    listener: net.Listener,
    stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    thread: ?std.Thread = null,
    requests: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    redirect_location: []const u8 = "",
    payload: []const u8 = "hello-curl-download",
    progress_mu: platform.sync.Mutex = .{},
    progress_cond: platform.sync.Condition = .{},
    progress_seen: bool = false,

    fn start(self: *TestServer) !void {
        self.listener = try net.listenLoopback(0, 16);
        self.thread = try platform.thread.spawn(.waiter, serve, .{self});
    }

    fn markProgressSeen(self: *TestServer) void {
        self.progress_mu.lock();
        self.progress_seen = true;
        self.progress_cond.broadcast();
        self.progress_mu.unlock();
    }

    fn resetProgressGate(self: *TestServer) void {
        self.progress_mu.lock();
        self.progress_seen = false;
        self.progress_mu.unlock();
    }

    fn deinit(self: *TestServer) void {
        self.stop.store(true, .release);
        self.markProgressSeen();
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
            } else if (std.mem.eql(u8, path, "/chunked-progress")) {
                const total = progress_first_chunk.len + progress_flush_chunk.len + progress_tail_chunk.len;
                const hdr = std.fmt.bufPrint(&hdr_buf, "HTTP/1.1 200 OK\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{total}) catch return;
                sendAll(conn, hdr);
                sendAll(conn, progress_first_chunk);
                sendAll(conn, progress_flush_chunk);
                self.progress_mu.lock();
                while (!self.progress_seen and !self.stop.load(.acquire)) {
                    if (!self.progress_cond.timedWait(&self.progress_mu, 30 * std.time.ns_per_s)) break;
                }
                self.progress_mu.unlock();
                sendAll(conn, progress_tail_chunk);
            } else if (std.mem.eql(u8, path, "/html")) {
                const body = "<!DOCTYPE html><html><body>not found</body></html>";
                const hdr = std.fmt.bufPrint(&hdr_buf, "HTTP/1.1 200 OK\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{body.len}) catch return;
                sendAll(conn, hdr);
                sendAll(conn, body);
            } else if (std.mem.eql(u8, path, "/redir-ok")) {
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

fn requireCurl() !void {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    if (platform.exe_lookup.lookup(if (is_windows) "curl.exe" else "curl", &path_buf) == null) return error.SkipZigTest;
}

test "downloadToFile handles digest, html fallback, redirects, limits, brackets, spawn error, and abort" {
    try requireCurl();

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

    {
        var report: Report = .{};
        const dest = try std.fs.path.join(arena, &.{ root, "ok.bin" });
        const partial = try std.fmt.allocPrint(arena, "{s}.partial", .{dest});
        const url = try std.fmt.allocPrint(arena, "{s}ok", .{origin});
        const res = try downloadToFile(arena, testing.io, url, dest, .{
            .max_bytes = 1024,
            .expected_sha256 = &expected_hex,
        }, &report);
        try testing.expectEqual(@as(u64, srv.payload.len), res.bytes);
        try testing.expectEqual(@as(u8, 1), res.hops);
        try testing.expectEqual(@as(u16, 200), report.http_status);
        try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(testing.io, partial, .{}));
        try testing.expectEqualStrings(srv.payload, try std.Io.Dir.cwd().readFileAlloc(testing.io, dest, arena, .limited(1024)));
    }

    {
        var report: Report = .{};
        const dest = try std.fs.path.join(arena, &.{ root, "brackets.bin" });
        const url = try std.fmt.allocPrint(arena, "{s}ok/[1]", .{origin});
        const res = try downloadToFile(arena, testing.io, url, dest, .{
            .max_bytes = 1024,
            .expected_sha256 = &expected_hex,
        }, &report);
        try testing.expectEqual(@as(u64, srv.payload.len), res.bytes);
    }

    {
        var report: Report = .{};
        const dest = try std.fs.path.join(arena, &.{ root, "missing-curl.bin" });
        const partial = try std.fmt.allocPrint(arena, "{s}.partial", .{dest});
        const url = try std.fmt.allocPrint(arena, "{s}ok", .{origin});
        const missing_curl = try std.fs.path.join(arena, &.{ root, "no-such-curl" });
        try testing.expectError(error.SpawnFailed, downloadToFile(arena, testing.io, url, dest, .{
            .curl = missing_curl,
            .max_bytes = 1024,
        }, &report));
        try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(testing.io, dest, .{}));
        try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(testing.io, partial, .{}));
    }

    {
        var report: Report = .{};
        const dest = try std.fs.path.join(arena, &.{ root, "bad-sum.bin" });
        const partial = try std.fmt.allocPrint(arena, "{s}.partial", .{dest});
        const url = try std.fmt.allocPrint(arena, "{s}ok", .{origin});
        try testing.expectError(error.DigestMismatch, downloadToFile(arena, testing.io, url, dest, .{
            .max_bytes = 1024,
            .expected_sha256 = "0" ** 64,
        }, &report));
        try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(testing.io, dest, .{}));
        try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(testing.io, partial, .{}));
    }

    {
        var report: Report = .{};
        const dest = try std.fs.path.join(arena, &.{ root, "existing.bin" });
        const partial = try std.fmt.allocPrint(arena, "{s}.partial", .{dest});
        try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = dest, .data = "previous-good" });
        const url = try std.fmt.allocPrint(arena, "{s}ok", .{origin});
        try testing.expectError(error.DigestMismatch, downloadToFile(arena, testing.io, url, dest, .{
            .max_bytes = 1024,
            .expected_sha256 = "0" ** 64,
        }, &report));
        try testing.expectEqualStrings("previous-good", try std.Io.Dir.cwd().readFileAlloc(testing.io, dest, arena, .limited(64)));
        try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(testing.io, partial, .{}));
    }

    {
        var report: Report = .{};
        const dest = try std.fs.path.join(arena, &.{ root, "html.bin" });
        const partial = try std.fmt.allocPrint(arena, "{s}.partial", .{dest});
        const url = try std.fmt.allocPrint(arena, "{s}html", .{origin});
        try testing.expectError(error.MissingOnMirror, downloadToFile(arena, testing.io, url, dest, .{
            .max_bytes = 1024,
            .expected_sha256 = &expected_hex,
        }, &report));
        try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(testing.io, dest, .{}));
        try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(testing.io, partial, .{}));
    }

    {
        var report: Report = .{};
        const dest = try std.fs.path.join(arena, &.{ root, "too-large.bin" });
        const partial = try std.fmt.allocPrint(arena, "{s}.partial", .{dest});
        const url = try std.fmt.allocPrint(arena, "{s}ok", .{origin});
        try testing.expectError(error.TooLarge, downloadToFile(arena, testing.io, url, dest, .{
            .max_bytes = 4,
        }, &report));
        try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(testing.io, dest, .{}));
        try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(testing.io, partial, .{}));
    }

    {
        var report: Report = .{};
        const dest = try std.fs.path.join(arena, &.{ root, "missing.bin" });
        const partial = try std.fmt.allocPrint(arena, "{s}.partial", .{dest});
        const url = try std.fmt.allocPrint(arena, "{s}missing", .{origin});
        try testing.expectError(error.HttpStatus, downloadToFile(arena, testing.io, url, dest, .{
            .max_bytes = 1024,
        }, &report));
        try testing.expectEqual(@as(u16, 404), report.http_status);
        try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(testing.io, dest, .{}));
        try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(testing.io, partial, .{}));
    }

    {
        var report: Report = .{};
        const dest = try std.fs.path.join(arena, &.{ root, "redir-denied.bin" });
        const partial = try std.fmt.allocPrint(arena, "{s}.partial", .{dest});
        const url = try std.fmt.allocPrint(arena, "{s}redir-ok", .{origin});
        try testing.expectError(error.RedirectDisallowed, downloadToFile(arena, testing.io, url, dest, .{
            .max_bytes = 1024,
        }, &report));
        try testing.expectEqual(@as(u16, 302), report.http_status);
        try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(testing.io, dest, .{}));
        try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(testing.io, partial, .{}));
    }

    {
        var report: Report = .{};
        const dest = try std.fs.path.join(arena, &.{ root, "redir-ok.bin" });
        const partial = try std.fmt.allocPrint(arena, "{s}.partial", .{dest});
        const url = try std.fmt.allocPrint(arena, "{s}redir-ok", .{origin});
        const res = try downloadToFile(arena, testing.io, url, dest, .{
            .max_bytes = 1024,
            .expected_sha256 = &expected_hex,
            .allowed_redirect_prefix = origin,
        }, &report);
        try testing.expectEqual(@as(u64, srv.payload.len), res.bytes);
        try testing.expectEqual(@as(u8, 2), res.hops);
        try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(testing.io, partial, .{}));
    }

    {
        var report: Report = .{};
        const dest = try std.fs.path.join(arena, &.{ root, "redir-loop.bin" });
        const partial = try std.fmt.allocPrint(arena, "{s}.partial", .{dest});
        const url = try std.fmt.allocPrint(arena, "{s}redir-loop", .{origin});
        try testing.expectError(error.RedirectDisallowed, downloadToFile(arena, testing.io, url, dest, .{
            .max_bytes = 1024,
            .allowed_redirect_prefix = origin,
        }, &report));
        try testing.expectEqual(@as(u8, 2), report.hops);
        try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(testing.io, dest, .{}));
        try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(testing.io, partial, .{}));
    }

    {
        srv.redirect_location = "https://other.example/file";
        var report: Report = .{};
        const dest = try std.fs.path.join(arena, &.{ root, "redir-other.bin" });
        const partial = try std.fmt.allocPrint(arena, "{s}.partial", .{dest});
        const url = try std.fmt.allocPrint(arena, "{s}redir-custom", .{origin});
        try testing.expectError(error.RedirectDisallowed, downloadToFile(arena, testing.io, url, dest, .{
            .max_bytes = 1024,
            .allowed_redirect_prefix = origin,
        }, &report));
        try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(testing.io, dest, .{}));
        try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(testing.io, partial, .{}));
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
        const partial = try std.fmt.allocPrint(arena, "{s}.partial", .{dest});
        const url = try std.fmt.allocPrint(arena, "{s}slow", .{origin});
        const started = time.nowMs();
        try testing.expectError(error.Aborted, downloadToFile(arena, testing.io, url, dest, .{
            .max_bytes = 2048,
            .timeout_ms = 5_000,
            .abort = &sig,
        }, &report));
        try testing.expect(time.nowMs() - started < 3_000);
        try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(testing.io, dest, .{}));
        try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(testing.io, partial, .{}));
    }
}

test "downloadToFile reports progress deterministically from partial file ticks" {
    try requireCurl();

    var srv: TestServer = .{ .listener = undefined };
    try srv.start();
    defer srv.deinit();
    srv.resetProgressGate();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(testing.io, &root_buf);
    const root = root_buf[0..root_len];

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const full_payload = progress_first_chunk ++ progress_flush_chunk ++ progress_tail_chunk;
    const expected_hex = sha256Hex(full_payload);
    const origin = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}/", .{srv.listener.port});

    const ProgressState = struct {
        srv: *TestServer,
        calls: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
        mid_bytes: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
        fn onProgress(ctx: ?*anyopaque, received: u64, _: u64) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            _ = self.calls.fetchAdd(1, .monotonic);
            if (received >= progress_first_chunk.len) {
                self.mid_bytes.store(received, .monotonic);
                self.srv.markProgressSeen();
            }
        }
    };

    var ps: ProgressState = .{ .srv = &srv };
    var report: Report = .{};
    const dest = try std.fs.path.join(arena, &.{ root, "chunked.bin" });
    const partial = try std.fmt.allocPrint(arena, "{s}.partial", .{dest});
    const url = try std.fmt.allocPrint(arena, "{s}chunked-progress", .{origin});

    const res = try downloadToFile(arena, testing.io, url, dest, .{
        .max_bytes = full_payload.len,
        .expected_sha256 = &expected_hex,
        .timeout_ms = 5_000,
        .progress_ctx = @ptrCast(&ps),
        .progress_cb = ProgressState.onProgress,
    }, &report);

    try testing.expectEqual(@as(u64, full_payload.len), res.bytes);
    try testing.expect(ps.calls.load(.monotonic) >= 1);
    try testing.expect(ps.mid_bytes.load(.monotonic) >= progress_first_chunk.len);
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(testing.io, partial, .{}));
}

test "downloadToFile enforces wall-clock timeout and removes partial" {
    try requireCurl();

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

    const origin = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}/", .{srv.listener.port});
    var report: Report = .{};
    const dest = try std.fs.path.join(arena, &.{ root, "timeout.bin" });
    const partial = try std.fmt.allocPrint(arena, "{s}.partial", .{dest});
    const url = try std.fmt.allocPrint(arena, "{s}slow", .{origin});
    const started = time.nowMs();
    try testing.expectError(error.Timeout, downloadToFile(arena, testing.io, url, dest, .{
        .max_bytes = 2048,
        .timeout_ms = 600,
    }, &report));
    try testing.expect(time.nowMs() - started < 4_000);
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(testing.io, dest, .{}));
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(testing.io, partial, .{}));
}

test "ProgressBridge.tick reports zero bytes before partial file exists" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(testing.io, &root_buf);
    const root = root_buf[0..root_len];

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const missing = try std.fs.path.join(arena_state.allocator(), &.{ root, "missing.partial" });

    const State = struct {
        calls: usize = 0,
        received: u64 = 999,
        total: u64 = 0,

        fn onProgress(ctx: ?*anyopaque, received: u64, total: u64) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.calls += 1;
            self.received = received;
            self.total = total;
        }
    };

    var state: State = .{};
    const bridge: ProgressBridge = .{
        .io = testing.io,
        .dest = missing,
        .max_bytes = 4096,
        .user_ctx = @ptrCast(&state),
        .cb = State.onProgress,
    };
    ProgressBridge.tick(@ptrCast(&bridge), 0, "");
    try testing.expectEqual(@as(usize, 1), state.calls);
    try testing.expectEqual(@as(u64, 0), state.received);
    try testing.expectEqual(@as(u64, 4096), state.total);
}
