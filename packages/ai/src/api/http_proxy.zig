const std = @import("std");
const platform_paths = @import("platform").paths;

pub const Error = error{
    OutOfMemory,
    InvalidProxyUrl,
    UnsupportedProxyScheme,
};

pub const ParsedProxy = struct {
    protocol: std.http.Client.Protocol,
    host: std.Io.net.HostName,
    port: u16,
    authorization: ?[]u8,

    pub fn deinit(self: *ParsedProxy, allocator: std.mem.Allocator) void {
        allocator.free(self.host.bytes);
        if (self.authorization) |auth| allocator.free(auth);
        self.* = undefined;
    }
};

pub const ProxiedClient = struct {
    client: std.http.Client,
    proxy: std.http.Client.Proxy,
    host_bytes: []u8,
    authorization: ?[]u8,
};

const HTTP_PROXY_VARS = [_][]const u8{ "http_proxy", "HTTP_PROXY", "all_proxy", "ALL_PROXY" };
const HTTPS_PROXY_VARS = [_][]const u8{ "https_proxy", "HTTPS_PROXY", "all_proxy", "ALL_PROXY" };
const NO_PROXY_VARS = [_][]const u8{ "no_proxy", "NO_PROXY" };

pub fn openClient(normal: *std.http.Client, uri: std.Uri) Error!?*ProxiedClient {
    const scheme_protocol = std.http.Client.Protocol.fromUri(uri) orelse return null;
    var host_buf: [std.Io.net.HostName.max_len]u8 = undefined;
    const target_host = uri.getHost(&host_buf) catch return null;
    const target_port = uri.port orelse defaultPort(scheme_protocol);

    if (try envMatchesNoProxy(normal.allocator, target_host.bytes, target_port)) return null;

    const env_names = switch (scheme_protocol) {
        .plain => &HTTP_PROXY_VARS,
        .tls => &HTTPS_PROXY_VARS,
    };
    const raw = (try firstEnvOwned(normal.allocator, env_names)) orelse return null;
    defer normal.allocator.free(raw);

    var parsed = try parseProxySpec(normal.allocator, raw);
    errdefer parsed.deinit(normal.allocator);

    const proxied = try normal.allocator.create(ProxiedClient);
    errdefer normal.allocator.destroy(proxied);

    proxied.* = .{
        .client = .{ .allocator = normal.allocator, .io = normal.io },
        .proxy = .{
            .protocol = parsed.protocol,
            .host = parsed.host,
            .authorization = parsed.authorization,
            .port = parsed.port,
            .supports_connect = true,
        },
        .host_bytes = @constCast(parsed.host.bytes),
        .authorization = parsed.authorization,
    };
    switch (scheme_protocol) {
        .plain => proxied.client.http_proxy = &proxied.proxy,
        .tls => proxied.client.https_proxy = &proxied.proxy,
    }
    return proxied;
}

pub fn releaseClient(proxied: ?*ProxiedClient) void {
    const p = proxied orelse return;
    const allocator = p.client.allocator;
    p.client.deinit();
    allocator.free(p.host_bytes);
    if (p.authorization) |auth| allocator.free(auth);
    allocator.destroy(p);
}

pub fn parseProxySpec(allocator: std.mem.Allocator, raw: []const u8) Error!ParsedProxy {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return error.InvalidProxyUrl;
    const has_scheme = std.mem.indexOf(u8, trimmed, "://") != null;
    const with_scheme: ?[]u8 = if (has_scheme) null else try std.fmt.allocPrint(allocator, "http://{s}", .{trimmed});
    defer if (with_scheme) |buf| allocator.free(buf);
    const uri_text = with_scheme orelse trimmed;
    const uri = std.Uri.parse(uri_text) catch return error.InvalidProxyUrl;
    const protocol = std.http.Client.Protocol.fromUri(uri) orelse return error.UnsupportedProxyScheme;
    var host_buf: [std.Io.net.HostName.max_len]u8 = undefined;
    const raw_host = uri.getHost(&host_buf) catch return error.InvalidProxyUrl;
    if (raw_host.bytes.len == 0) return error.InvalidProxyUrl;
    const host_bytes = try allocator.dupe(u8, raw_host.bytes);
    errdefer allocator.free(host_bytes);
    const host: std.Io.net.HostName = .{ .bytes = host_bytes };

    const authorization: ?[]u8 = if (uri.user != null or uri.password != null) blk: {
        const len = std.http.Client.basic_authorization.valueLengthFromUri(uri);
        const buf = try allocator.alloc(u8, len);
        errdefer allocator.free(buf);
        _ = std.http.Client.basic_authorization.value(uri, buf);
        break :blk buf;
    } else null;

    return .{
        .protocol = protocol,
        .host = host,
        .port = uri.port orelse defaultPort(protocol),
        .authorization = authorization,
    };
}

pub fn shouldBypassNoProxy(host_raw: []const u8, port: u16, no_proxy: []const u8) bool {
    const host = stripIpv6Brackets(std.mem.trim(u8, host_raw, " \t"));
    if (host.len == 0) return false;
    var iter = std.mem.splitScalar(u8, no_proxy, ',');
    while (iter.next()) |item_raw| {
        const item = std.mem.trim(u8, item_raw, " \t\r\n");
        if (item.len == 0) continue;
        if (std.mem.eql(u8, item, "*")) return true;

        const split = splitHostPort(item) orelse continue;
        if (split.port) |entry_port| {
            if (entry_port != port) continue;
        }
        var pattern = split.host;
        if (std.mem.startsWith(u8, pattern, "*.")) {
            pattern = pattern[1..];
        }
        if (pattern.len == 0) continue;
        if (pattern[0] == '.') {
            const suffix = pattern[1..];
            if (suffix.len == 0) continue;
            if (std.ascii.eqlIgnoreCase(host, suffix)) return true;
            if (host.len > pattern.len and std.ascii.endsWithIgnoreCase(host, pattern)) return true;
            continue;
        }
        if (std.ascii.eqlIgnoreCase(host, pattern)) return true;
        if (host.len > pattern.len + 1 and
            host[host.len - pattern.len - 1] == '.' and
            std.ascii.endsWithIgnoreCase(host, pattern))
        {
            return true;
        }
    }
    return false;
}

const HostPort = struct {
    host: []const u8,
    port: ?u16,
};

fn splitHostPort(raw: []const u8) ?HostPort {
    if (raw.len == 0) return null;
    if (raw[0] == '[') {
        const close = std.mem.indexOfScalar(u8, raw, ']') orelse return null;
        const host = raw[1..close];
        if (host.len == 0) return null;
        const rest = raw[close + 1 ..];
        if (rest.len == 0) return .{ .host = host, .port = null };
        if (rest[0] != ':') return null;
        const port = std.fmt.parseInt(u16, rest[1..], 10) catch return null;
        return .{ .host = host, .port = port };
    }
    if (std.mem.count(u8, raw, ":") == 1) {
        const colon = std.mem.indexOfScalar(u8, raw, ':').?;
        const host = raw[0..colon];
        if (host.len == 0) return null;
        const port = std.fmt.parseInt(u16, raw[colon + 1 ..], 10) catch return null;
        return .{ .host = host, .port = port };
    }
    return .{ .host = raw, .port = null };
}

fn stripIpv6Brackets(host: []const u8) []const u8 {
    if (host.len >= 2 and host[0] == '[' and host[host.len - 1] == ']') {
        return host[1 .. host.len - 1];
    }
    return host;
}

fn defaultPort(protocol: std.http.Client.Protocol) u16 {
    return switch (protocol) {
        .plain => 80,
        .tls => 443,
    };
}

fn envMatchesNoProxy(allocator: std.mem.Allocator, host: []const u8, port: u16) error{OutOfMemory}!bool {
    const raw = (try firstEnvOwned(allocator, &NO_PROXY_VARS)) orelse return false;
    defer allocator.free(raw);
    return shouldBypassNoProxy(host, port, raw);
}

fn firstEnvOwned(allocator: std.mem.Allocator, names: []const []const u8) error{OutOfMemory}!?[]u8 {
    for (names) |name| {
        const value = (try platform_paths.envOwned(allocator, name)) orelse continue;
        if (std.mem.trim(u8, value, " \t\r\n").len == 0) {
            allocator.free(value);
            continue;
        }
        return value;
    }
    return null;
}

test "shouldBypassNoProxy matches exact, domain suffix, leading dot, wildcard, port, and IPv6" {
    try std.testing.expect(shouldBypassNoProxy("example.com", 443, "example.com"));
    try std.testing.expect(shouldBypassNoProxy("api.example.com", 443, "example.com"));
    try std.testing.expect(!shouldBypassNoProxy("notexample.com", 443, "example.com"));
    try std.testing.expect(shouldBypassNoProxy("api.example.com", 443, ".example.com"));
    try std.testing.expect(shouldBypassNoProxy("example.com", 443, ".example.com"));
    try std.testing.expect(shouldBypassNoProxy("api.example.com", 443, "*.example.com"));
    try std.testing.expect(shouldBypassNoProxy("anything.invalid", 443, "*"));
    try std.testing.expect(shouldBypassNoProxy("127.0.0.1", 8080, "localhost, 127.0.0.1:8080"));
    try std.testing.expect(!shouldBypassNoProxy("127.0.0.1", 9090, "localhost, 127.0.0.1:8080"));
    try std.testing.expect(shouldBypassNoProxy("::1", 443, "[::1]:443"));
    try std.testing.expect(!shouldBypassNoProxy("::1", 8443, "[::1]:443"));
    try std.testing.expect(shouldBypassNoProxy("API.EXAMPLE.COM", 443, "other.local, example.com"));
}

test "parseProxySpec handles http, https, schemeless, auth, and rejects invalid/unsupported schemes" {
    var p1 = try parseProxySpec(std.testing.allocator, "http://127.0.0.1:8888");
    defer p1.deinit(std.testing.allocator);
    try std.testing.expectEqual(std.http.Client.Protocol.plain, p1.protocol);
    try std.testing.expectEqualStrings("127.0.0.1", p1.host.bytes);
    try std.testing.expectEqual(@as(u16, 8888), p1.port);
    try std.testing.expect(p1.authorization == null);

    var p2 = try parseProxySpec(std.testing.allocator, "https://user:pass@proxy.internal:8443");
    defer p2.deinit(std.testing.allocator);
    try std.testing.expectEqual(std.http.Client.Protocol.tls, p2.protocol);
    try std.testing.expectEqualStrings("proxy.internal", p2.host.bytes);
    try std.testing.expectEqual(@as(u16, 8443), p2.port);
    try std.testing.expectEqualStrings("Basic dXNlcjpwYXNz", p2.authorization.?);

    var p3 = try parseProxySpec(std.testing.allocator, "proxy.local:3128");
    defer p3.deinit(std.testing.allocator);
    try std.testing.expectEqual(std.http.Client.Protocol.plain, p3.protocol);
    try std.testing.expectEqualStrings("proxy.local", p3.host.bytes);
    try std.testing.expectEqual(@as(u16, 3128), p3.port);

    try std.testing.expectError(error.UnsupportedProxyScheme, parseProxySpec(std.testing.allocator, "socks5://127.0.0.1:1080"));
    try std.testing.expectError(error.InvalidProxyUrl, parseProxySpec(std.testing.allocator, "   "));
    try std.testing.expectError(error.InvalidProxyUrl, parseProxySpec(std.testing.allocator, "http://"));
}
