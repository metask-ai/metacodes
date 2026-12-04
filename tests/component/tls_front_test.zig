const std = @import("std");
const builtin = @import("builtin");
const harness = @import("harness");
const platform = @import("platform");
const cc = @import("test_core");

const TlsFront = harness.TlsFront;
const REQUIRE_ENV = "METACODES_TEST_REQUIRE_TLS";

const RequireGuard = struct {
    previous: ?[:0]u8,

    fn set(value: ?[*:0]const u8) !RequireGuard {
        const previous = if (std.c.getenv(REQUIRE_ENV)) |raw| try std.testing.allocator.dupeZ(u8, std.mem.span(raw)) else null;
        if (value) |v| platform.paths.setEnv(REQUIRE_ENV, v) else platform.paths.unsetEnv(REQUIRE_ENV);
        return .{ .previous = previous };
    }

    fn restore(self: *RequireGuard) void {
        if (self.previous) |previous| {
            platform.paths.setEnv(REQUIRE_ENV, previous.ptr);
            std.testing.allocator.free(previous);
        } else {
            platform.paths.unsetEnv(REQUIRE_ENV);
        }
    }
};

fn posixOnly() !void {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
}

const OK_SSE =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_1\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":0,\"output_tokens\":0}}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

test "TLS front: without openssl the TLS variants skip, and fail where METACODES_TEST_REQUIRE_TLS=1" {
    try posixOnly();
    const missing: harness.TlsOptions = .{ .openssl = "metacodes-test-no-such-openssl" };
    {
        var guard = try RequireGuard.set(null);
        defer guard.restore();
        try std.testing.expectError(error.SkipZigTest, TlsFront.start(1, missing));
    }
    {
        var guard = try RequireGuard.set("1");
        defer guard.restore();
        try std.testing.expectError(error.TlsFrontUnavailable, TlsFront.start(1, missing));
    }
}

test "TLS front: an openssl that fails is a failure, never a skip" {
    try posixOnly();
    var python_buf: [std.fs.max_path_bytes]u8 = undefined;
    if (platform.exe_lookup.lookup("python3", &python_buf) == null) return error.SkipZigTest;
    var guard = try RequireGuard.set(null);
    defer guard.restore();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "openssl", .data = "#!/bin/sh\necho broken >&2\nexit 1\n" });
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    var tool_buf: [std.fs.max_path_bytes + 16]u8 = undefined;
    const tool = try std.fmt.bufPrintZ(&tool_buf, "{s}/openssl", .{root});
    try std.testing.expectEqual(@as(c_int, 0), platform.fs.chmod(tool.ptr, 0o755));
    try std.testing.expectError(error.TlsFrontFailed, TlsFront.start(1, .{ .openssl = tool }));
}

test "TLS front: a request crosses the front over TLS and its answer comes back whole" {
    const a = std.testing.allocator;
    var srv = try harness.MockServer.startCassette(&.{OK_SSE}, 0);
    defer srv.stop();
    const endpoint = try harness.Endpoint.open(.tls, srv.port);
    defer endpoint.close();
    const url = try endpoint.urlOwned(a);
    defer a.free(url);
    try std.testing.expect(std.mem.startsWith(u8, url, "https://127.0.0.1:"));

    var io_rt = platform.signal.threadedIo(a, .{});
    defer io_rt.deinit();
    var client: std.http.Client = .{ .allocator = a, .io = io_rt.io() };
    defer client.deinit();
    try endpoint.trust(&client);
    var request = try client.request(.POST, try std.Uri.parse(url), .{ .keep_alive = false });
    defer request.deinit();
    try cc.api_http_connection.sendBodyComplete(&request, "{\"model\":\"x\"}");
    var redirect: [256]u8 = undefined;
    const response = try cc.api_http_connection.receiveHead(&request, &redirect);
    try std.testing.expectEqual(@as(u16, 200), cc.api_http_status.ResponseStatus.capture(&response).code);
    var transfer: [1024]u8 = undefined;
    const body = try cc.api_http_connection.bodyReader(&response, &transfer).allocRemaining(a, .unlimited);
    defer a.free(body);
    try std.testing.expectEqualStrings(OK_SSE, body);
    try std.testing.expectEqual(@as(usize, 1), srv.requestCount());
    try std.testing.expectEqualStrings("{\"model\":\"x\"}", srv.lastRequest().?.body());
}

test "TLS front: a client that does not trust the front's certificate is refused" {
    const a = std.testing.allocator;
    var srv = try harness.MockServer.startCassette(&.{OK_SSE}, 0);
    defer srv.stop();
    const endpoint = try harness.Endpoint.open(.tls, srv.port);
    defer endpoint.close();
    const url = try endpoint.urlOwned(a);
    defer a.free(url);

    var io_rt = platform.signal.threadedIo(a, .{});
    defer io_rt.deinit();
    var client: std.http.Client = .{ .allocator = a, .io = io_rt.io(), .now = std.Io.Clock.real.now(io_rt.io()) };
    defer client.deinit();
    try std.testing.expectError(error.TlsInitializationFailed, client.fetch(.{
        .location = .{ .url = url },
        .method = .POST,
        .payload = "{}",
        .keep_alive = false,
    }));
    try std.testing.expectEqual(@as(usize, 0), srv.requestCount());
}

test "TLS front: the pinned-certificate token reaches the front through http_connection.managerClient" {
    const a = std.testing.allocator;
    var srv = try harness.MockServer.startCassette(&.{OK_SSE}, 0);
    defer srv.stop();
    const front = switch (try harness.Endpoint.open(.tls, srv.port)) {
        .tls => |tls| tls,
        .plain => unreachable,
    };
    defer front.stop();
    const url = try front.urlOwned(a);
    defer a.free(url);
    const token = try front.pinnedToken(a, "c" ** 64);
    defer a.free(token);

    var io_rt = platform.signal.threadedIo(a, .{});
    defer io_rt.deinit();
    var normal: std.http.Client = .{ .allocator = a, .io = io_rt.io() };
    defer normal.deinit();
    const uri = try std.Uri.parse(url);
    const paired = (try cc.api_http_connection.managerClient(&normal, uri, token)) orelse return error.TestExpectedManagerClient;
    defer cc.api_http_connection.releaseManagerClient(paired);
    var request = try paired.request(.POST, uri, .{ .keep_alive = false });
    defer request.deinit();
    try cc.api_http_connection.sendBodyComplete(&request, "{}");
    var redirect: [256]u8 = undefined;
    const response = try cc.api_http_connection.receiveHead(&request, &redirect);
    try std.testing.expectEqual(@as(u16, 200), cc.api_http_status.ResponseStatus.capture(&response).code);
    try std.testing.expectEqual(@as(usize, 1), srv.requestCount());
}
