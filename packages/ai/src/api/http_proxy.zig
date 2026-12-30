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
    target_host: ?[]u8 = null,
    tunnel: ?TunnelIo = null,
};

const MAX_PROXY_CREDENTIAL_BYTES: usize = 4096;
const MAX_CONNECT_RESPONSE_BYTES: usize = 16 * 1024;

const HTTP_PROXY_VARS = [_][]const u8{ "http_proxy", "HTTP_PROXY", "all_proxy", "ALL_PROXY" };
const HTTPS_PROXY_VARS = [_][]const u8{ "https_proxy", "HTTPS_PROXY", "all_proxy", "ALL_PROXY" };
const NO_PROXY_VARS = [_][]const u8{ "no_proxy", "NO_PROXY" };

const TunnelIo = struct {
    inner_io: std.Io,
    proxy_host: std.Io.net.HostName,
    proxy_port: u16,
    target_host: []const u8,
    target_port: u16,
    authorization: ?[]const u8,

    fn io(self: *TunnelIo) std.Io {
        return .{
            .userdata = self,
            .vtable = &tunnel_vtable,
        };
    }

    fn fromUserdata(userdata: ?*anyopaque) *TunnelIo {
        return @ptrCast(@alignCast(userdata.?));
    }

    fn netLookup(
        userdata: ?*anyopaque,
        _: std.Io.net.HostName,
        resolved: *std.Io.Queue(std.Io.net.HostName.LookupResult),
        _: std.Io.net.HostName.LookupOptions,
    ) std.Io.net.HostName.LookupError!void {
        const self = fromUserdata(userdata);
        defer resolved.close(self.inner_io);
        resolved.putOne(self.inner_io, .{
            .address = .{ .ip4 = std.Io.net.Ip4Address.loopback(1) },
        }) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            error.Closed => {},
        };
    }

    fn netConnectIp(
        userdata: ?*anyopaque,
        _: *const std.Io.net.IpAddress,
        options: std.Io.net.IpAddress.ConnectOptions,
    ) std.Io.net.IpAddress.ConnectError!std.Io.net.Socket {
        const self = fromUserdata(userdata);
        var stream = self.proxy_host.connect(self.inner_io, self.proxy_port, options) catch |err| {
            return switch (err) {
                error.Canceled => error.Canceled,
                error.SystemResources => error.SystemResources,
                else => error.ConnectionRefused,
            };
        };
        errdefer stream.close(self.inner_io);

        sendConnectRequest(self.inner_io, &stream, self.target_host, self.target_port, self.authorization) catch {
            return error.ConnectionRefused;
        };
        readConnectResponse(self.inner_io, &stream) catch {
            return error.ConnectionRefused;
        };
        return stream.socket;
    }
};

fn sendConnectRequest(
    io: std.Io,
    stream: *std.Io.net.Stream,
    target_host: []const u8,
    target_port: u16,
    authorization: ?[]const u8,
) !void {
    var wbuf: [1024]u8 = undefined;
    var w = stream.writer(io, &wbuf);
    const bracket = std.mem.indexOfScalar(u8, target_host, ':') != null and
        !(target_host.len >= 2 and target_host[0] == '[' and target_host[target_host.len - 1] == ']');
    if (bracket) {
        try w.interface.print("CONNECT [{s}]:{d} HTTP/1.1\r\nHost: [{s}]:{d}\r\n", .{ target_host, target_port, target_host, target_port });
    } else {
        try w.interface.print("CONNECT {s}:{d} HTTP/1.1\r\nHost: {s}:{d}\r\n", .{ target_host, target_port, target_host, target_port });
    }
    if (authorization) |auth| {
        try w.interface.print("Proxy-Authorization: {s}\r\n", .{auth});
    }
    try w.interface.writeAll("\r\n");
    try w.interface.flush();
}

fn readConnectResponse(io: std.Io, stream: *std.Io.net.Stream) !void {
    var rbuf: [1]u8 = undefined;
    var r = stream.reader(io, &rbuf);
    var head: [MAX_CONNECT_RESPONSE_BYTES]u8 = undefined;
    var len: usize = 0;
    while (len < head.len) {
        const byte = try r.interface.takeByte();
        head[len] = byte;
        len += 1;
        if (len >= 4 and std.mem.eql(u8, head[len - 4 .. len], "\r\n\r\n")) {
            const line_end = std.mem.indexOf(u8, head[0..len], "\r\n") orelse return error.InvalidResponse;
            const status_line = head[0..line_end];
            if (!isConnectOkStatus(status_line)) return error.TunnelRejected;
            return;
        }
    }
    return error.HeadersTooLarge;
}

fn isConnectOkStatus(status_line: []const u8) bool {
    const ok_11 = std.mem.startsWith(u8, status_line, "HTTP/1.1 200");
    const ok_10 = std.mem.startsWith(u8, status_line, "HTTP/1.0 200");
    if (!ok_11 and !ok_10) return false;
    if (status_line.len == 12) return true;
    return status_line[12] == ' ';
}

fn buildForwardFn(comptime name: []const u8, comptime Fn: type) Fn {
    const info = @typeInfo(Fn).@"fn";
    return switch (info.params.len) {
        1 => struct {
            fn call(userdata: ?*anyopaque) info.return_type.? {
                const self = TunnelIo.fromUserdata(userdata);
                return @field(self.inner_io.vtable, name)(self.inner_io.userdata);
            }
        }.call,
        2 => struct {
            fn call(userdata: ?*anyopaque, a1: info.params[1].type.?) info.return_type.? {
                const self = TunnelIo.fromUserdata(userdata);
                return @field(self.inner_io.vtable, name)(self.inner_io.userdata, a1);
            }
        }.call,
        3 => struct {
            fn call(userdata: ?*anyopaque, a1: info.params[1].type.?, a2: info.params[2].type.?) info.return_type.? {
                const self = TunnelIo.fromUserdata(userdata);
                return @field(self.inner_io.vtable, name)(self.inner_io.userdata, a1, a2);
            }
        }.call,
        4 => struct {
            fn call(userdata: ?*anyopaque, a1: info.params[1].type.?, a2: info.params[2].type.?, a3: info.params[3].type.?) info.return_type.? {
                const self = TunnelIo.fromUserdata(userdata);
                return @field(self.inner_io.vtable, name)(self.inner_io.userdata, a1, a2, a3);
            }
        }.call,
        5 => struct {
            fn call(userdata: ?*anyopaque, a1: info.params[1].type.?, a2: info.params[2].type.?, a3: info.params[3].type.?, a4: info.params[4].type.?) info.return_type.? {
                const self = TunnelIo.fromUserdata(userdata);
                return @field(self.inner_io.vtable, name)(self.inner_io.userdata, a1, a2, a3, a4);
            }
        }.call,
        6 => struct {
            fn call(userdata: ?*anyopaque, a1: info.params[1].type.?, a2: info.params[2].type.?, a3: info.params[3].type.?, a4: info.params[4].type.?, a5: info.params[5].type.?) info.return_type.? {
                const self = TunnelIo.fromUserdata(userdata);
                return @field(self.inner_io.vtable, name)(self.inner_io.userdata, a1, a2, a3, a4, a5);
            }
        }.call,
        7 => struct {
            fn call(userdata: ?*anyopaque, a1: info.params[1].type.?, a2: info.params[2].type.?, a3: info.params[3].type.?, a4: info.params[4].type.?, a5: info.params[5].type.?, a6: info.params[6].type.?) info.return_type.? {
                const self = TunnelIo.fromUserdata(userdata);
                return @field(self.inner_io.vtable, name)(self.inner_io.userdata, a1, a2, a3, a4, a5, a6);
            }
        }.call,
        else => @compileError("unexpected std.Io.VTable arity"),
    };
}

const tunnel_vtable: std.Io.VTable = blk: {
    @setEvalBranchQuota(100_000);
    var table: std.Io.VTable = undefined;
    for (@typeInfo(std.Io.VTable).@"struct".fields) |field| {
        if (std.mem.eql(u8, field.name, "netLookup")) {
            @field(table, field.name) = TunnelIo.netLookup;
        } else if (std.mem.eql(u8, field.name, "netConnectIp")) {
            @field(table, field.name) = TunnelIo.netConnectIp;
        } else {
            const Fn = @typeInfo(field.type).pointer.child;
            @field(table, field.name) = buildForwardFn(field.name, Fn);
        }
    }
    break :blk table;
};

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

    switch (scheme_protocol) {
        .plain => {
            proxied.* = .{
                .client = .{ .allocator = normal.allocator, .io = normal.io },
                .proxy = .{
                    .protocol = parsed.protocol,
                    .host = parsed.host,
                    .authorization = parsed.authorization,
                    .port = parsed.port,
                    .supports_connect = false,
                },
                .host_bytes = @constCast(parsed.host.bytes),
                .authorization = parsed.authorization,
            };
            proxied.client.http_proxy = &proxied.proxy;
        },
        .tls => {
            const owned_target = try normal.allocator.dupe(u8, target_host.bytes);
            errdefer normal.allocator.free(owned_target);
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
                .target_host = owned_target,
                .tunnel = .{
                    .inner_io = normal.io,
                    .proxy_host = parsed.host,
                    .proxy_port = parsed.port,
                    .target_host = owned_target,
                    .target_port = target_port,
                    .authorization = parsed.authorization,
                },
            };
            proxied.client.io = proxied.tunnel.?.io();
        },
    }
    return proxied;
}

pub fn releaseClient(proxied: ?*ProxiedClient) void {
    const p = proxied orelse return;
    const allocator = p.client.allocator;
    p.client.deinit();
    if (p.target_host) |target| allocator.free(target);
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
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "http")) return error.UnsupportedProxyScheme;
    const protocol = std.http.Client.Protocol.fromUri(uri) orelse return error.UnsupportedProxyScheme;
    if (protocol != .plain) return error.UnsupportedProxyScheme;
    var host_buf: [std.Io.net.HostName.max_len]u8 = undefined;
    const raw_host = uri.getHost(&host_buf) catch return error.InvalidProxyUrl;
    if (raw_host.bytes.len == 0) return error.InvalidProxyUrl;
    const host_bytes = try allocator.dupe(u8, raw_host.bytes);
    errdefer allocator.free(host_bytes);
    const host: std.Io.net.HostName = .{ .bytes = host_bytes };

    const authorization: ?[]u8 = if (uri.user != null or uri.password != null)
        try encodeBasicAuthorization(allocator, uri)
    else
        null;

    return .{
        .protocol = protocol,
        .host = host,
        .port = uri.port orelse defaultPort(protocol),
        .authorization = authorization,
    };
}

fn encodeBasicAuthorization(allocator: std.mem.Allocator, uri: std.Uri) Error![]u8 {
    const user = try decodeUriComponent(allocator, uri.user);
    defer allocator.free(user);
    const password = try decodeUriComponent(allocator, uri.password);
    defer allocator.free(password);

    if (std.mem.indexOfAny(u8, user, ":\r\n") != null) return error.InvalidProxyUrl;
    if (std.mem.indexOfAny(u8, password, "\r\n") != null) return error.InvalidProxyUrl;

    if (user.len > MAX_PROXY_CREDENTIAL_BYTES or password.len > MAX_PROXY_CREDENTIAL_BYTES) {
        return error.InvalidProxyUrl;
    }
    const combined_len = user.len + 1 + password.len;
    if (combined_len > MAX_PROXY_CREDENTIAL_BYTES) return error.InvalidProxyUrl;

    const combined = try allocator.alloc(u8, combined_len);
    defer {
        @memset(combined, 0);
        allocator.free(combined);
    }
    @memcpy(combined[0..user.len], user);
    combined[user.len] = ':';
    @memcpy(combined[user.len + 1 ..], password);

    const b64_len = std.base64.standard.Encoder.calcSize(combined.len);
    const out = try allocator.alloc(u8, "Basic ".len + b64_len);
    errdefer allocator.free(out);
    @memcpy(out[0.."Basic ".len], "Basic ");
    _ = std.base64.standard.Encoder.encode(out["Basic ".len..], combined);
    return out;
}

fn decodeUriComponent(allocator: std.mem.Allocator, component: ?std.Uri.Component) Error![]u8 {
    const comp = component orelse return try allocator.alloc(u8, 0);
    return switch (comp) {
        .raw => |raw| try allocator.dupe(u8, raw),
        .percent_encoded => |encoded| blk: {
            var out = try std.ArrayList(u8).initCapacity(allocator, encoded.len);
            errdefer out.deinit(allocator);
            var i: usize = 0;
            while (i < encoded.len) {
                if (encoded[i] == '%') {
                    if (i + 2 >= encoded.len) return error.InvalidProxyUrl;
                    const byte = std.fmt.parseInt(u8, encoded[i + 1 .. i + 3], 16) catch return error.InvalidProxyUrl;
                    try out.append(allocator, byte);
                    i += 3;
                } else {
                    try out.append(allocator, encoded[i]);
                    i += 1;
                }
            }
            break :blk try out.toOwnedSlice(allocator);
        },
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

test "parseProxySpec handles http, schemeless, percent-encoded auth, large creds, and rejects unsupported schemes" {
    var p1 = try parseProxySpec(std.testing.allocator, "http://127.0.0.1:8888");
    defer p1.deinit(std.testing.allocator);
    try std.testing.expectEqual(std.http.Client.Protocol.plain, p1.protocol);
    try std.testing.expectEqualStrings("127.0.0.1", p1.host.bytes);
    try std.testing.expectEqual(@as(u16, 8888), p1.port);
    try std.testing.expect(p1.authorization == null);

    var p2 = try parseProxySpec(std.testing.allocator, "http://user%40corp:p%3Ass%201@127.0.0.1:8080");
    defer p2.deinit(std.testing.allocator);
    try std.testing.expectEqual(std.http.Client.Protocol.plain, p2.protocol);
    try std.testing.expectEqualStrings("Basic dXNlckBjb3JwOnA6c3MgMQ==", p2.authorization.?);

    var p3 = try parseProxySpec(std.testing.allocator, "proxy.local:3128");
    defer p3.deinit(std.testing.allocator);
    try std.testing.expectEqual(std.http.Client.Protocol.plain, p3.protocol);
    try std.testing.expectEqualStrings("proxy.local", p3.host.bytes);
    try std.testing.expectEqual(@as(u16, 3128), p3.port);

    const long_pass = "a" ** 600;
    const long_url = try std.fmt.allocPrint(std.testing.allocator, "http://alice:{s}@127.0.0.1:8080", .{long_pass});
    defer std.testing.allocator.free(long_url);
    var p4 = try parseProxySpec(std.testing.allocator, long_url);
    defer p4.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.startsWith(u8, p4.authorization.?, "Basic "));

    const huge_pass = "b" ** (MAX_PROXY_CREDENTIAL_BYTES + 1);
    const huge_url = try std.fmt.allocPrint(std.testing.allocator, "http://alice:{s}@127.0.0.1:8080", .{huge_pass});
    defer std.testing.allocator.free(huge_url);
    try std.testing.expectError(error.InvalidProxyUrl, parseProxySpec(std.testing.allocator, huge_url));

    try std.testing.expectError(error.UnsupportedProxyScheme, parseProxySpec(std.testing.allocator, "https://proxy.internal:8443"));
    try std.testing.expectError(error.UnsupportedProxyScheme, parseProxySpec(std.testing.allocator, "ws://proxy.internal:8080"));
    try std.testing.expectError(error.UnsupportedProxyScheme, parseProxySpec(std.testing.allocator, "socks5://127.0.0.1:1080"));
    try std.testing.expectError(error.InvalidProxyUrl, parseProxySpec(std.testing.allocator, "   "));
    try std.testing.expectError(error.InvalidProxyUrl, parseProxySpec(std.testing.allocator, "http://"));
    try std.testing.expectError(error.InvalidProxyUrl, parseProxySpec(std.testing.allocator, "http://u%ZZ:p@127.0.0.1:8080"));
}
