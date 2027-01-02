const std = @import("std");
const platform = @import("platform");
const platform_paths = platform.paths;
const log = @import("metacodes-base").util.log;
const http_connection = @import("http_connection.zig");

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
    variable: []const u8 = "",
};

pub const Diagnostic = struct {
    variable: []const u8 = "",
};

var unsupported_notice_claimed = std.atomic.Value(bool).init(false);
var stderr_notice_enabled = std.atomic.Value(bool).init(false);

pub fn setStderrNoticeEnabled(enabled: bool) void {
    stderr_notice_enabled.store(enabled, .release);
}

pub fn resetUnsupportedNoticeForTest() void {
    unsupported_notice_claimed.store(false, .release);
}

pub fn claimUnsupportedNotice() bool {
    return unsupported_notice_claimed.cmpxchgStrong(false, true, .acq_rel, .acquire) == null;
}

const MAX_SAFE_SCHEME_BYTES: usize = 32;

pub fn extractSafeUnsupportedScheme(raw: []const u8, out: *[MAX_SAFE_SCHEME_BYTES]u8) ?[]const u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    const scheme_end = std.mem.indexOf(u8, trimmed, "://") orelse return null;
    const prefix = trimmed[0..scheme_end];
    if (prefix.len == 0 or prefix.len > out.len) return null;
    if (!std.ascii.isAlphabetic(prefix[0])) return null;
    for (prefix[1..]) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '+' and c != '-' and c != '.') return null;
    }
    if (std.ascii.eqlIgnoreCase(prefix, "http")) return null;
    for (prefix, 0..) |c, i| {
        out[i] = std.ascii.toLower(c);
    }
    return out[0..prefix.len];
}

pub fn formatUnsupportedStderrNotice(scheme: ?[]const u8, buf: []u8) []const u8 {
    const generic = "warning: Unsupported proxy configuration; connecting directly for this session.\n";
    const s = scheme orelse return generic;
    return std.fmt.bufPrint(
        buf,
        "warning: Unsupported {s} proxy; connecting directly for this session.\n",
        .{s},
    ) catch generic;
}

fn noteUnsupportedProxy(name: []const u8, scheme: ?[]const u8) void {
    if (claimUnsupportedNotice()) {
        log.warn("proxy", "{s} names a proxy type that is not supported (only http:// is); this request connects directly", .{name});
        if (stderr_notice_enabled.load(.acquire)) {
            var buf: [160]u8 = undefined;
            const line = formatUnsupportedStderrNotice(scheme, &buf);
            std.debug.print("{s}", .{line});
        }
    }
}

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
    rejected_status: ?u16 = null,
    established: bool = false,
    tls_disconnected: bool = false,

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
        const status = readConnectResponse(self.inner_io, &stream) catch return error.ConnectionRefused;
        if (status != 200) {
            if (status >= 400 and status < 500 and status != 408 and status != 429) self.rejected_status = status;
            return error.ConnectionRefused;
        }
        self.established = true;
        return stream.socket;
    }

    fn netRead(
        userdata: ?*anyopaque,
        src: std.Io.net.Socket.Handle,
        data: [][]u8,
    ) std.Io.net.Stream.Reader.Error!usize {
        const self = fromUserdata(userdata);
        const n = self.inner_io.vtable.netRead(self.inner_io.userdata, src, data) catch |err| {
            if (self.established) self.tls_disconnected = true;
            return err;
        };
        if (self.established and n == 0) self.tls_disconnected = true;
        return n;
    }

    fn netWrite(
        userdata: ?*anyopaque,
        dest: std.Io.net.Socket.Handle,
        header: []const u8,
        data: []const []const u8,
        splat: usize,
    ) std.Io.net.Stream.Writer.Error!usize {
        const self = fromUserdata(userdata);
        return self.inner_io.vtable.netWrite(self.inner_io.userdata, dest, header, data, splat) catch |err| {
            if (self.established) self.tls_disconnected = true;
            return err;
        };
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

fn readConnectResponse(io: std.Io, stream: *std.Io.net.Stream) !u16 {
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
            if (status_line.len < 12 or (status_line.len > 12 and status_line[12] != ' ')) return error.InvalidResponse;
            if (!std.mem.startsWith(u8, status_line, "HTTP/1.1 ") and !std.mem.startsWith(u8, status_line, "HTTP/1.0 ")) return error.InvalidResponse;
            const digits = status_line[9..12];
            for (digits) |digit| if (!std.ascii.isDigit(digit)) return error.InvalidResponse;
            return std.fmt.parseUnsigned(u16, digits, 10);
        }
    }
    return error.HeadersTooLarge;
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
        } else if (std.mem.eql(u8, field.name, "netRead")) {
            @field(table, field.name) = TunnelIo.netRead;
        } else if (std.mem.eql(u8, field.name, "netWrite")) {
            @field(table, field.name) = TunnelIo.netWrite;
        } else {
            const Fn = @typeInfo(field.type).pointer.child;
            @field(table, field.name) = buildForwardFn(field.name, Fn);
        }
    }
    break :blk table;
};

pub fn isTunnelIo(io_val: std.Io) bool {
    return io_val.vtable == &tunnel_vtable;
}

pub const UnsupportedNotice = struct {
    variable: []const u8,
    scheme_buf: [MAX_SAFE_SCHEME_BYTES]u8 = undefined,
    scheme_len: ?usize = null,

    pub fn scheme(self: *const UnsupportedNotice) ?[]const u8 {
        return if (self.scheme_len) |n| self.scheme_buf[0..n] else null;
    }
};

pub const SelectedProxy = struct {
    scheme_protocol: std.http.Client.Protocol,
    target_host: []u8,
    target_port: u16,
    variable: []const u8,
    parsed: ParsedProxy,

    pub fn deinit(self: *SelectedProxy, allocator: std.mem.Allocator) void {
        allocator.free(self.target_host);
        self.parsed.deinit(allocator);
        self.* = undefined;
    }
};

pub const RouteDecision = union(enum) {
    direct,
    direct_with_notice: UnsupportedNotice,
    invalid_proxy: []const u8,
    proxy: SelectedProxy,
};

pub const EnvLookupFn = *const fn (
    allocator: std.mem.Allocator,
    ctx: ?*const anyopaque,
    name: []const u8,
) error{OutOfMemory}!?[]u8;

fn processEnvLookup(allocator: std.mem.Allocator, _: ?*const anyopaque, name: []const u8) error{OutOfMemory}!?[]u8 {
    return envValueOwned(allocator, name);
}

pub fn resolveUriRouteWithEnv(
    allocator: std.mem.Allocator,
    uri: std.Uri,
    env_ctx: ?*const anyopaque,
    lookup: EnvLookupFn,
) error{OutOfMemory}!RouteDecision {
    const scheme_protocol = std.http.Client.Protocol.fromUri(uri) orelse return .direct;
    var host_buf: [std.Io.net.HostName.max_len]u8 = undefined;
    const target_host = uri.getHost(&host_buf) catch return .direct;
    const target_port = uri.port orelse defaultPort(scheme_protocol);

    if (isDirectHost(target_host.bytes)) return .direct;
    if (try envMatchesNoProxyWith(allocator, target_host.bytes, target_port, env_ctx, lookup)) return .direct;

    const env_names = switch (scheme_protocol) {
        .plain => &HTTP_PROXY_VARS,
        .tls => &HTTPS_PROXY_VARS,
    };
    var selected: ?struct { name: []const u8, parsed: ParsedProxy } = null;
    var first_invalid: ?[]const u8 = null;
    var first_unsupported_name: ?[]const u8 = null;
    var first_unsupported_scheme_buf: [MAX_SAFE_SCHEME_BYTES]u8 = undefined;
    var first_unsupported_scheme_len: ?usize = null;
    for (env_names) |name| {
        const raw = (try lookup(allocator, env_ctx, name)) orelse continue;
        defer allocator.free(raw);
        const parsed = parseProxySpec(allocator, raw) catch |err| switch (err) {
            error.UnsupportedProxyScheme => {
                if (first_unsupported_name == null) {
                    first_unsupported_name = name;
                    if (extractSafeUnsupportedScheme(raw, &first_unsupported_scheme_buf)) |safe| {
                        first_unsupported_scheme_len = safe.len;
                    }
                }
                continue;
            },
            error.InvalidProxyUrl => {
                if (first_invalid == null) first_invalid = name;
                continue;
            },
            error.OutOfMemory => return error.OutOfMemory,
        };
        selected = .{ .name = name, .parsed = parsed };
        break;
    }
    if (selected) |chosen| {
        var parsed = chosen.parsed;
        errdefer parsed.deinit(allocator);
        const owned_target = try allocator.dupe(u8, target_host.bytes);
        return .{
            .proxy = .{
                .scheme_protocol = scheme_protocol,
                .target_host = owned_target,
                .target_port = target_port,
                .variable = chosen.name,
                .parsed = parsed,
            },
        };
    }
    if (first_invalid) |name| return .{ .invalid_proxy = name };
    if (first_unsupported_name) |name| {
        return .{
            .direct_with_notice = .{
                .variable = name,
                .scheme_buf = first_unsupported_scheme_buf,
                .scheme_len = first_unsupported_scheme_len,
            },
        };
    }
    return .direct;
}

pub fn openClient(normal: *std.http.Client, uri: std.Uri, diag: *Diagnostic) Error!?*ProxiedClient {
    switch (try resolveUriRouteWithEnv(normal.allocator, uri, null, processEnvLookup)) {
        .direct => return null,
        .direct_with_notice => |notice| {
            noteUnsupportedProxy(notice.variable, notice.scheme());
            return null;
        },
        .invalid_proxy => |name| {
            diag.variable = name;
            return error.InvalidProxyUrl;
        },
        .proxy => |chosen_val| {
            var chosen = chosen_val;
            errdefer chosen.deinit(normal.allocator);

            const proxied = try normal.allocator.create(ProxiedClient);
            errdefer normal.allocator.destroy(proxied);
            const base_io = platform.name_lookup.cancelable(normal.io);

            switch (chosen.scheme_protocol) {
                .plain => {
                    normal.allocator.free(chosen.target_host);
                    proxied.* = .{
                        .client = .{ .allocator = normal.allocator, .io = base_io },
                        .proxy = .{
                            .protocol = chosen.parsed.protocol,
                            .host = chosen.parsed.host,
                            .authorization = chosen.parsed.authorization,
                            .port = chosen.parsed.port,
                            .supports_connect = false,
                        },
                        .host_bytes = @constCast(chosen.parsed.host.bytes),
                        .authorization = chosen.parsed.authorization,
                        .variable = chosen.variable,
                    };
                    proxied.client.http_proxy = &proxied.proxy;
                },
                .tls => {
                    proxied.* = .{
                        .client = .{ .allocator = normal.allocator, .io = base_io },
                        .proxy = .{
                            .protocol = chosen.parsed.protocol,
                            .host = chosen.parsed.host,
                            .authorization = chosen.parsed.authorization,
                            .port = chosen.parsed.port,
                            .supports_connect = true,
                        },
                        .host_bytes = @constCast(chosen.parsed.host.bytes),
                        .authorization = chosen.parsed.authorization,
                        .target_host = chosen.target_host,
                        .tunnel = .{
                            .inner_io = base_io,
                            .proxy_host = chosen.parsed.host,
                            .proxy_port = chosen.parsed.port,
                            .target_host = chosen.target_host,
                            .target_port = chosen.target_port,
                            .authorization = chosen.parsed.authorization,
                        },
                        .variable = chosen.variable,
                    };
                    http_connection.noteTunnelVtable(&tunnel_vtable);
                    proxied.client.io = proxied.tunnel.?.io();
                },
            }
            return proxied;
        },
    }
}

const IpLiteral = union(enum) {
    v4: [4]u8,
    v6: [16]u8,
};

fn normalizeHost(raw: []const u8) []const u8 {
    var host = std.mem.trim(u8, raw, " \t\r\n");
    host = stripIpv6Brackets(host);
    if (host.len > 0 and host[host.len - 1] == '.') host = host[0 .. host.len - 1];
    return host;
}

fn parseIpLiteral(text: []const u8) ?IpLiteral {
    if (std.Io.net.Ip4Address.parse(text, 0)) |ip4| {
        return .{ .v4 = ip4.bytes };
    } else |_| {}
    if (std.Io.net.Ip6Address.parse(text, 0)) |ip6| {
        return normalizeIp(.{ .v6 = ip6.bytes });
    } else |_| {}
    return null;
}

fn normalizeIp(ip: IpLiteral) IpLiteral {
    return switch (ip) {
        .v4 => ip,
        .v6 => |b| if (isMappedV4(b)) .{ .v4 = b[12..16].* } else ip,
    };
}

fn isMappedV4(b: [16]u8) bool {
    return std.mem.allEqual(u8, b[0..10], 0) and b[10] == 0xff and b[11] == 0xff;
}

fn isDirectAddress(ip: IpLiteral) bool {
    return switch (normalizeIp(ip)) {
        .v4 => |b| isDirectV4(b),
        .v6 => |b| std.mem.allEqual(u8, &b, 0) or
            (std.mem.allEqual(u8, b[0..15], 0) and b[15] == 1) or
            (b[0] & 0xfe) == 0xfc or
            (b[0] == 0xfe and (b[1] & 0xc0) == 0x80),
    };
}

fn isDirectV4(b: [4]u8) bool {
    return b[0] == 127 or
        b[0] == 10 or
        (b[0] == 172 and b[1] >= 16 and b[1] <= 31) or
        (b[0] == 192 and b[1] == 168) or
        (b[0] == 169 and b[1] == 254) or
        std.mem.allEqual(u8, &b, 0);
}

fn isDirectHost(host_raw: []const u8) bool {
    const host = normalizeHost(host_raw);
    if (host.len == 0) return false;
    if (std.ascii.eqlIgnoreCase(host, "localhost")) return true;
    if (std.ascii.endsWithIgnoreCase(host, ".localhost")) return true;
    const ip = parseIpLiteral(host) orelse return false;
    return isDirectAddress(ip);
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
    if (std.mem.indexOf(u8, trimmed, "://")) |scheme_end| {
        if (scheme_end > 0 and !std.ascii.eqlIgnoreCase(trimmed[0..scheme_end], "http")) return error.UnsupportedProxyScheme;
    }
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
    const host = normalizeHost(host_raw);
    if (host.len == 0) return false;
    const host_ip: ?IpLiteral = if (parseIpLiteral(host)) |ip| normalizeIp(ip) else null;
    var iter = std.mem.splitScalar(u8, no_proxy, ',');
    while (iter.next()) |item_raw| {
        const item = std.mem.trim(u8, item_raw, " \t\r\n");
        if (item.len == 0) continue;
        if (std.mem.eql(u8, item, "*")) return true;

        if (std.mem.indexOfScalar(u8, item, '/')) |slash| {
            const net = parseCidr(item[0..slash], item[slash + 1 ..]) orelse continue;
            if (host_ip) |ip| if (cidrContains(net, ip)) return true;
            continue;
        }

        const split = splitHostPort(item) orelse continue;
        if (split.port) |entry_port| {
            if (entry_port != port) continue;
        }
        const entry = normalizeHost(split.host);
        if (entry.len == 0) continue;
        if (parseIpLiteral(entry)) |entry_ip| {
            if (host_ip) |ip| if (ipEqual(normalizeIp(entry_ip), ip)) return true;
            continue;
        }
        var pattern = entry;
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

const Cidr = struct {
    network: IpLiteral,
    bits: u8,
};

fn parseCidr(addr_text: []const u8, bits_text: []const u8) ?Cidr {
    const network = parseIpLiteral(normalizeHost(addr_text)) orelse return null;
    const max_bits: u8 = switch (network) {
        .v4 => 32,
        .v6 => 128,
    };
    if (bits_text.len == 0 or bits_text.len > 3) return null;
    const bits = std.fmt.parseInt(u8, bits_text, 10) catch return null;
    if (bits > max_bits) return null;
    return .{ .network = network, .bits = bits };
}

fn ipEqual(a: IpLiteral, b: IpLiteral) bool {
    return switch (a) {
        .v4 => |x| switch (b) {
            .v4 => |y| std.mem.eql(u8, &x, &y),
            .v6 => false,
        },
        .v6 => |x| switch (b) {
            .v4 => false,
            .v6 => |y| std.mem.eql(u8, &x, &y),
        },
    };
}

fn cidrContains(net: Cidr, ip: IpLiteral) bool {
    const ip_bytes: []const u8 = switch (ip) {
        .v4 => |*b| b,
        .v6 => |*b| b,
    };
    const net_bytes: []const u8 = switch (net.network) {
        .v4 => |*b| b,
        .v6 => |*b| b,
    };
    if (ip_bytes.len != net_bytes.len) return false;
    var remaining: usize = net.bits;
    for (net_bytes, ip_bytes) |n, i| {
        if (remaining == 0) return true;
        const take: u8 = @intCast(@min(remaining, 8));
        const mask: u8 = @truncate(@as(u16, 0xff) << @intCast(8 - take));
        if ((n & mask) != (i & mask)) return false;
        remaining -= take;
    }
    return true;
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

fn envMatchesNoProxyWith(
    allocator: std.mem.Allocator,
    host: []const u8,
    port: u16,
    env_ctx: ?*const anyopaque,
    lookup: EnvLookupFn,
) error{OutOfMemory}!bool {
    for (NO_PROXY_VARS) |name| {
        const raw = (try lookup(allocator, env_ctx, name)) orelse continue;
        defer allocator.free(raw);
        if (shouldBypassNoProxy(host, port, raw)) return true;
    }
    return false;
}

fn envValueOwned(allocator: std.mem.Allocator, name: []const u8) error{OutOfMemory}!?[]u8 {
    const value = (try platform_paths.envOwned(allocator, name)) orelse return null;
    if (std.mem.trim(u8, value, " \t\r\n").len == 0) {
        allocator.free(value);
        return null;
    }
    return value;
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

const PROXY_ENV_NAMES = [_][*:0]const u8{
    "http_proxy", "HTTP_PROXY", "https_proxy", "HTTPS_PROXY",
    "all_proxy",  "ALL_PROXY",  "no_proxy",    "NO_PROXY",
};

fn clearProxyEnv() void {
    for (PROXY_ENV_NAMES) |name| platform_paths.unsetEnv(name);
}

const ENV_NAMES_IGNORE_CASE = @import("builtin").os.tag == .windows;

fn expectVariable(expected: []const u8, actual: []const u8) !void {
    if (ENV_NAMES_IGNORE_CASE and std.ascii.eqlIgnoreCase(expected, actual)) return;
    try std.testing.expectEqualStrings(expected, actual);
}

fn openFor(client: *std.http.Client, target: []const u8, diag: *Diagnostic) Error!?*ProxiedClient {
    return openClient(client, std.Uri.parse(target) catch unreachable, diag);
}

test "openClient goes direct when the only proxy variable is an unsupported type" {
    clearProxyEnv();
    defer clearProxyEnv();
    platform_paths.setEnv("ALL_PROXY", "socks5://alice:hunter2@127.0.0.1:1080");
    var io_runtime = platform.signal.threadedIo(std.testing.allocator, .{});
    defer io_runtime.deinit();
    var client: std.http.Client = .{ .allocator = std.testing.allocator, .io = io_runtime.io() };
    defer client.deinit();
    var diag: Diagnostic = .{};
    try std.testing.expect((try openFor(&client, "http://api.example.test/v1/messages", &diag)) == null);
    try std.testing.expect((try openFor(&client, "https://api.example.test/v1/messages", &diag)) == null);
}

test "extractSafeUnsupportedScheme normalizes RFC 3986 schemes and drops credential-tainted or malformed prefixes" {
    var out: [MAX_SAFE_SCHEME_BYTES]u8 = undefined;
    try std.testing.expectEqualStrings(
        "socks5",
        extractSafeUnsupportedScheme("  SOCKS5://proxyuser:proxysecret@proxy.example.com:1080 ", &out).?,
    );
    try std.testing.expectEqualStrings(
        "socks5h",
        extractSafeUnsupportedScheme("Socks5h://proxy.example.com:1080", &out).?,
    );
    try std.testing.expectEqualStrings(
        "socks4a+tls-1.2",
        extractSafeUnsupportedScheme("SOCKS4A+TLS-1.2://proxy.example.com:1080", &out).?,
    );
    try std.testing.expect(extractSafeUnsupportedScheme("proxyuser:proxysecret@proxy.example.com://1080", &out) == null);
    try std.testing.expect(extractSafeUnsupportedScheme("http://proxyuser:proxysecret@proxy.example.com:1080", &out) == null);
    try std.testing.expect(extractSafeUnsupportedScheme("://proxy.example.com:1080", &out) == null);
    try std.testing.expect(extractSafeUnsupportedScheme("1socks://proxy.example.com:1080", &out) == null);
    try std.testing.expect(extractSafeUnsupportedScheme("socks_5://proxy.example.com:1080", &out) == null);
    try std.testing.expect(extractSafeUnsupportedScheme(("a" ** 33) ++ "://proxy.example.com:1080", &out) == null);

    var line_buf: [160]u8 = undefined;
    const named_line = formatUnsupportedStderrNotice("socks5", &line_buf);
    try std.testing.expectEqualStrings(
        "warning: Unsupported socks5 proxy; connecting directly for this session.\n",
        named_line,
    );
    const generic_line = formatUnsupportedStderrNotice(null, &line_buf);
    try std.testing.expectEqualStrings(
        "warning: Unsupported proxy configuration; connecting directly for this session.\n",
        generic_line,
    );

    clearProxyEnv();
    defer clearProxyEnv();
    defer resetUnsupportedNoticeForTest();
    var io_runtime = platform.signal.threadedIo(std.testing.allocator, .{});
    defer io_runtime.deinit();
    var client: std.http.Client = .{ .allocator = std.testing.allocator, .io = io_runtime.io() };
    defer client.deinit();
    var diag: Diagnostic = .{};

    resetUnsupportedNoticeForTest();
    platform_paths.setEnv("HTTP_PROXY", "socks5://proxyuser:proxysecret@proxy.example.com:1080");
    platform_paths.setEnv("NO_PROXY", "api.example.test");
    try std.testing.expect((try openFor(&client, "http://api.example.test/v1/messages", &diag)) == null);
    try std.testing.expect(!unsupported_notice_claimed.load(.acquire));

    platform_paths.unsetEnv("NO_PROXY");
    try std.testing.expect((try openFor(&client, "https://api.example.test/v1/messages", &diag)) == null);
    try std.testing.expect(!unsupported_notice_claimed.load(.acquire));
    try std.testing.expect((try openFor(&client, "http://127.0.0.1:8080/v1/messages", &diag)) == null);
    try std.testing.expect(!unsupported_notice_claimed.load(.acquire));

    try std.testing.expect((try openFor(&client, "http://api.example.test/v1/messages", &diag)) == null);
    try std.testing.expect(unsupported_notice_claimed.load(.acquire));
    try std.testing.expect(!claimUnsupportedNotice());
}

test "an https target uses HTTPS_PROXY while plain http goes direct when ALL_PROXY is socks5" {
    clearProxyEnv();
    defer clearProxyEnv();
    platform_paths.setEnv("HTTPS_PROXY", "http://127.0.0.1:8443");
    platform_paths.setEnv("ALL_PROXY", "socks5://127.0.0.1:1080");
    var io_runtime = platform.signal.threadedIo(std.testing.allocator, .{});
    defer io_runtime.deinit();
    var client: std.http.Client = .{ .allocator = std.testing.allocator, .io = io_runtime.io() };
    defer client.deinit();
    var diag: Diagnostic = .{};
    const tls = (try openFor(&client, "https://api.example.test/v1/messages", &diag)).?;
    defer releaseClient(tls);
    try std.testing.expectEqual(@as(u16, 8443), tls.proxy.port);
    try expectVariable("HTTPS_PROXY", tls.variable);
    try std.testing.expect((try openFor(&client, "http://api.example.test/v1/messages", &diag)) == null);
}

test "the first unsupported proxy variable is skipped for a usable later one" {
    clearProxyEnv();
    defer clearProxyEnv();
    platform_paths.setEnv("HTTP_PROXY", "socks5://127.0.0.1:1080");
    platform_paths.setEnv("ALL_PROXY", "http://127.0.0.1:9000");
    var io_runtime = platform.signal.threadedIo(std.testing.allocator, .{});
    defer io_runtime.deinit();
    var client: std.http.Client = .{ .allocator = std.testing.allocator, .io = io_runtime.io() };
    defer client.deinit();
    var diag: Diagnostic = .{};
    const plain = (try openFor(&client, "http://api.example.test/v1/messages", &diag)).?;
    defer releaseClient(plain);
    try std.testing.expectEqual(@as(u16, 9000), plain.proxy.port);
    try expectVariable("ALL_PROXY", plain.variable);
}

test "loopback targets go direct even when a proxy is set" {
    clearProxyEnv();
    defer clearProxyEnv();
    platform_paths.setEnv("HTTP_PROXY", "http://127.0.0.1:9");
    platform_paths.setEnv("HTTPS_PROXY", "http://127.0.0.1:9");
    var io_runtime = platform.signal.threadedIo(std.testing.allocator, .{});
    defer io_runtime.deinit();
    var client: std.http.Client = .{ .allocator = std.testing.allocator, .io = io_runtime.io() };
    defer client.deinit();
    const targets = [_][]const u8{
        "http://localhost:8080/x",
        "http://LOCALHOST/x",
        "https://Localhost./x",
        "http://127.0.0.1:8080/x",
        "http://127.200.0.9/x",
        "http://[::1]:8080/x",
        "https://[::1]/x",
    };
    for (targets) |target| {
        var diag: Diagnostic = .{};
        try std.testing.expect((try openFor(&client, target, &diag)) == null);
    }
}

test "an http proxy named by HTTP_PROXY is used and reported by its variable" {
    clearProxyEnv();
    defer clearProxyEnv();
    platform_paths.setEnv("HTTP_PROXY", "http://127.0.0.1:8888");
    var io_runtime = platform.signal.threadedIo(std.testing.allocator, .{});
    defer io_runtime.deinit();
    var client: std.http.Client = .{ .allocator = std.testing.allocator, .io = io_runtime.io() };
    defer client.deinit();
    var diag: Diagnostic = .{};
    const proxied = (try openFor(&client, "http://api.example.test/v1/messages", &diag)).?;
    defer releaseClient(proxied);
    try std.testing.expectEqual(@as(u16, 8888), proxied.proxy.port);
    try expectVariable("HTTP_PROXY", proxied.variable);
}

test "lowercase proxy variable names are read" {
    clearProxyEnv();
    defer clearProxyEnv();
    platform_paths.setEnv("http_proxy", "http://127.0.0.1:8889");
    var io_runtime = platform.signal.threadedIo(std.testing.allocator, .{});
    defer io_runtime.deinit();
    var client: std.http.Client = .{ .allocator = std.testing.allocator, .io = io_runtime.io() };
    defer client.deinit();
    var diag: Diagnostic = .{};
    const proxied = (try openFor(&client, "http://api.example.test/v1/messages", &diag)).?;
    defer releaseClient(proxied);
    try std.testing.expectEqual(@as(u16, 8889), proxied.proxy.port);
    try expectVariable("http_proxy", proxied.variable);
}

test "an invalid proxy address is an error naming its variable, not a direct connection" {
    clearProxyEnv();
    defer clearProxyEnv();
    platform_paths.setEnv("HTTP_PROXY", "http://alice:u%ZZ@127.0.0.1:8080");
    var io_runtime = platform.signal.threadedIo(std.testing.allocator, .{});
    defer io_runtime.deinit();
    var client: std.http.Client = .{ .allocator = std.testing.allocator, .io = io_runtime.io() };
    defer client.deinit();
    var diag: Diagnostic = .{};
    try std.testing.expectError(error.InvalidProxyUrl, openFor(&client, "http://api.example.test/v1/messages", &diag));
    try expectVariable("HTTP_PROXY", diag.variable);
}

test "parseProxySpec judges the type before reading the address" {
    try std.testing.expectError(error.UnsupportedProxyScheme, parseProxySpec(std.testing.allocator, "socks5h://[::1"));
    try std.testing.expectError(error.UnsupportedProxyScheme, parseProxySpec(std.testing.allocator, "SOCKS5://127.0.0.1:1080"));
    try std.testing.expectError(error.UnsupportedProxyScheme, parseProxySpec(std.testing.allocator, "socks4://127.0.0.1:1080"));
}

test "the unsupported-type notice is claimed once per process" {
    unsupported_notice_claimed.store(false, .release);
    try std.testing.expect(claimUnsupportedNotice());
    try std.testing.expect(!claimUnsupportedNotice());
}

fn claimWorker(wins: *std.atomic.Value(u32)) void {
    if (claimUnsupportedNotice()) _ = wins.fetchAdd(1, .acq_rel);
}

test "concurrent claims of the unsupported-type notice yield one winner" {
    unsupported_notice_claimed.store(false, .release);
    var wins = std.atomic.Value(u32).init(0);
    var threads: [8]std.Thread = undefined;
    for (&threads) |*thread| thread.* = try std.Thread.spawn(.{}, claimWorker, .{&wins});
    for (threads) |thread| thread.join();
    try std.testing.expectEqual(@as(u32, 1), wins.load(.acquire));
}

fn expectDirectWithProxyPresent(client: *std.http.Client, targets: []const []const u8) !void {
    for (targets) |target| {
        var diag: Diagnostic = .{};
        if ((try openFor(client, target, &diag)) != null) {
            std.debug.print("expected direct, got proxied: {s}\n", .{target});
            return error.ExpectedDirect;
        }
    }
}

fn expectProxiedWithProxyPresent(client: *std.http.Client, targets: []const []const u8) !void {
    for (targets) |target| {
        var diag: Diagnostic = .{};
        const proxied = (try openFor(client, target, &diag)) orelse {
            std.debug.print("expected proxied, got direct: {s}\n", .{target});
            return error.ExpectedProxied;
        };
        releaseClient(proxied);
    }
}

test "literal private, link-local, unspecified and mapped addresses connect directly" {
    clearProxyEnv();
    defer clearProxyEnv();
    platform_paths.setEnv("HTTP_PROXY", "http://127.0.0.1:9");
    platform_paths.setEnv("HTTPS_PROXY", "http://127.0.0.1:9");
    var io_runtime = platform.signal.threadedIo(std.testing.allocator, .{});
    defer io_runtime.deinit();
    var client: std.http.Client = .{ .allocator = std.testing.allocator, .io = io_runtime.io() };
    defer client.deinit();
    try expectDirectWithProxyPresent(&client, &.{
        "http://10.1.2.3/x",
        "http://172.16.0.1/x",
        "http://172.31.255.255/x",
        "http://192.168.1.50:11434/x",
        "http://169.254.1.1/x",
        "http://0.0.0.0:8080/x",
        "http://ollama.localhost:11434/x",
        "http://OLLAMA.LOCALHOST./x",
        "https://[fc00::1]/x",
        "https://[fd12:3456::1]/x",
        "https://[fe80::1]/x",
        "https://[febf::1]/x",
        "https://[::]/x",
        "https://[::ffff:10.0.0.1]/x",
        "https://[::ffff:192.168.1.1]/x",
        "https://[::ffff:127.0.0.1]/x",
        "https://[::ffff:0.0.0.0]/x",
    });
}

test "public look-alike hosts and boundary addresses still go through the proxy" {
    clearProxyEnv();
    defer clearProxyEnv();
    platform_paths.setEnv("HTTP_PROXY", "http://127.0.0.1:9");
    platform_paths.setEnv("HTTPS_PROXY", "http://127.0.0.1:9");
    var io_runtime = platform.signal.threadedIo(std.testing.allocator, .{});
    defer io_runtime.deinit();
    var client: std.http.Client = .{ .allocator = std.testing.allocator, .io = io_runtime.io() };
    defer client.deinit();
    try expectProxiedWithProxyPresent(&client, &.{
        "http://8.8.8.8/x",
        "http://172.15.0.1/x",
        "http://172.32.0.1/x",
        "http://192.169.0.1/x",
        "http://169.253.0.1/x",
        "http://11.0.0.1/x",
        "http://evil-localhost/x",
        "http://localhost.evil.com/x",
        "http://ollama.localhost.evil.com/x",
        "https://[fec0::1]/x",
        "https://[fe7f::1]/x",
        "https://[2001:db8::1]/x",
        "https://[::ffff:8.8.8.8]/x",
    });
}

test "NO_PROXY CIDR entries bypass the proxy for IPv4 and IPv6 literals" {
    clearProxyEnv();
    defer clearProxyEnv();
    platform_paths.setEnv("HTTP_PROXY", "http://127.0.0.1:9");
    platform_paths.setEnv("NO_PROXY", "203.0.113.0/24, 2001:db8::/32");
    var io_runtime = platform.signal.threadedIo(std.testing.allocator, .{});
    defer io_runtime.deinit();
    var client: std.http.Client = .{ .allocator = std.testing.allocator, .io = io_runtime.io() };
    defer client.deinit();
    try expectDirectWithProxyPresent(&client, &.{ "http://203.0.113.9/x", "http://[2001:db8::1]/x" });
    try expectProxiedWithProxyPresent(&client, &.{ "http://203.0.114.1/x", "http://[2001:db9::1]/x" });
}

test "CIDR boundary entries and bracketed IPv6 with a port" {
    try std.testing.expect(shouldBypassNoProxy("198.51.100.7", 443, "0.0.0.0/0"));
    try std.testing.expect(shouldBypassNoProxy("2001:db8::5", 443, "::/0"));
    try std.testing.expect(shouldBypassNoProxy("203.0.113.9", 443, "203.0.113.9/32"));
    try std.testing.expect(!shouldBypassNoProxy("203.0.113.10", 443, "203.0.113.9/32"));
    try std.testing.expect(shouldBypassNoProxy("2001:db8::1", 443, "2001:db8::1/128"));
    try std.testing.expect(!shouldBypassNoProxy("2001:db8::2", 443, "2001:db8::1/128"));
    try std.testing.expect(shouldBypassNoProxy("2001:db8::1", 443, "[2001:db8::1]:443"));
    try std.testing.expect(!shouldBypassNoProxy("2001:db8::1", 8443, "[2001:db8::1]:443"));
}

test "a malformed CIDR entry is skipped and does not bypass other hosts" {
    try std.testing.expect(!shouldBypassNoProxy("198.51.100.7", 443, "203.0.113.0/33"));
    try std.testing.expect(!shouldBypassNoProxy("198.51.100.7", 443, "203.0.113.0/x"));
    try std.testing.expect(!shouldBypassNoProxy("198.51.100.7", 443, "2001:db8::/129"));
    try std.testing.expect(shouldBypassNoProxy("198.51.100.7", 443, "203.0.113.0/33, 198.51.100.0/24"));
    try std.testing.expect(shouldBypassNoProxy("203.0.113.9", 443, "bad/entry, 203.0.113.0/24"));
}

test "trailing dots and IPv6 spellings match NO_PROXY entries" {
    try std.testing.expect(shouldBypassNoProxy("api.example.com.", 443, "example.com"));
    try std.testing.expect(shouldBypassNoProxy("api.example.com", 443, "example.com."));
    try std.testing.expect(shouldBypassNoProxy("2001:0db8::0001", 443, "[2001:db8::1]"));
    try std.testing.expect(shouldBypassNoProxy("[2001:DB8:0:0::1]", 443, "2001:db8::1"));
}

test "no_proxy and NO_PROXY are both read and either one bypasses" {
    if (ENV_NAMES_IGNORE_CASE) return error.SkipZigTest;
    clearProxyEnv();
    defer clearProxyEnv();
    platform_paths.setEnv("HTTPS_PROXY", "http://127.0.0.1:9");
    platform_paths.setEnv("no_proxy", "localhost");
    platform_paths.setEnv("NO_PROXY", ".corp.internal");
    var io_runtime = platform.signal.threadedIo(std.testing.allocator, .{});
    defer io_runtime.deinit();
    var client: std.http.Client = .{ .allocator = std.testing.allocator, .io = io_runtime.io() };
    defer client.deinit();
    try expectDirectWithProxyPresent(&client, &.{ "https://api.corp.internal/x", "https://localhost./x" });
    try expectProxiedWithProxyPresent(&client, &.{"https://llm.corp.com/x"});
}

test "a malformed lowercase proxy is skipped for a usable uppercase one" {
    if (ENV_NAMES_IGNORE_CASE) return error.SkipZigTest;
    clearProxyEnv();
    defer clearProxyEnv();
    platform_paths.setEnv("http_proxy", "http://alice:u%ZZ@127.0.0.1:1");
    platform_paths.setEnv("HTTP_PROXY", "http://127.0.0.1:8888");
    var io_runtime = platform.signal.threadedIo(std.testing.allocator, .{});
    defer io_runtime.deinit();
    var client: std.http.Client = .{ .allocator = std.testing.allocator, .io = io_runtime.io() };
    defer client.deinit();
    var diag: Diagnostic = .{};
    const proxied = (try openFor(&client, "http://api.example.test/v1/messages", &diag)).?;
    defer releaseClient(proxied);
    try std.testing.expectEqual(@as(u16, 8888), proxied.proxy.port);
    try expectVariable("HTTP_PROXY", proxied.variable);
}

test "when every usable variable is malformed the first malformed name is reported" {
    if (ENV_NAMES_IGNORE_CASE) return error.SkipZigTest;
    clearProxyEnv();
    defer clearProxyEnv();
    platform_paths.setEnv("http_proxy", "socks5://127.0.0.1:1080");
    platform_paths.setEnv("HTTP_PROXY", "http://alice:u%ZZ@127.0.0.1:8080");
    platform_paths.setEnv("ALL_PROXY", "http://bob:x%ZZ@127.0.0.1:8080");
    var io_runtime = platform.signal.threadedIo(std.testing.allocator, .{});
    defer io_runtime.deinit();
    var client: std.http.Client = .{ .allocator = std.testing.allocator, .io = io_runtime.io() };
    defer client.deinit();
    var diag: Diagnostic = .{};
    try std.testing.expectError(error.InvalidProxyUrl, openFor(&client, "http://api.example.test/v1/messages", &diag));
    try expectVariable("HTTP_PROXY", diag.variable);
}

test "a malformed HTTPS_PROXY falls through to a usable ALL_PROXY for https" {
    clearProxyEnv();
    defer clearProxyEnv();
    platform_paths.setEnv("HTTPS_PROXY", "http://alice:u%ZZ@127.0.0.1:8080");
    platform_paths.setEnv("ALL_PROXY", "http://127.0.0.1:9100");
    var io_runtime = platform.signal.threadedIo(std.testing.allocator, .{});
    defer io_runtime.deinit();
    var client: std.http.Client = .{ .allocator = std.testing.allocator, .io = io_runtime.io() };
    defer client.deinit();
    var diag: Diagnostic = .{};
    const proxied = (try openFor(&client, "https://api.example.test/v1/messages", &diag)).?;
    defer releaseClient(proxied);
    try std.testing.expectEqual(@as(u16, 9100), proxied.proxy.port);
    try expectVariable("ALL_PROXY", proxied.variable);
}

test "a skipped unsupported variable does not use up the notice when a later one is used" {
    clearProxyEnv();
    defer clearProxyEnv();
    unsupported_notice_claimed.store(false, .release);
    platform_paths.setEnv("HTTP_PROXY", "socks5://127.0.0.1:1080");
    platform_paths.setEnv("ALL_PROXY", "http://127.0.0.1:9000");
    var io_runtime = platform.signal.threadedIo(std.testing.allocator, .{});
    defer io_runtime.deinit();
    var client: std.http.Client = .{ .allocator = std.testing.allocator, .io = io_runtime.io() };
    defer client.deinit();
    var diag: Diagnostic = .{};
    const proxied = (try openFor(&client, "http://api.example.test/v1/messages", &diag)).?;
    defer releaseClient(proxied);
    try std.testing.expect(claimUnsupportedNotice());
}

test "the notice is claimed when the request really connects directly" {
    clearProxyEnv();
    defer clearProxyEnv();
    unsupported_notice_claimed.store(false, .release);
    platform_paths.setEnv("HTTP_PROXY", "socks5://127.0.0.1:1080");
    var io_runtime = platform.signal.threadedIo(std.testing.allocator, .{});
    defer io_runtime.deinit();
    var client: std.http.Client = .{ .allocator = std.testing.allocator, .io = io_runtime.io() };
    defer client.deinit();
    var diag: Diagnostic = .{};
    try std.testing.expect((try openFor(&client, "http://api.example.test/v1/messages", &diag)) == null);
    try std.testing.expect(!claimUnsupportedNotice());
}

test "ObservedIo: HTTPS CONNECT tunnel via http_proxy disables direct TLS observation across fast, concurrent, fallback, and GET paths while NO_PROXY bypass keeps it enabled" {
    const pnet = platform.net;

    const ProxyEnv = struct {
        saved: [PROXY_ENV_NAMES.len]?[:0]u8 = .{null} ** PROXY_ENV_NAMES.len,

        fn capture() !@This() {
            var guard: @This() = .{};
            errdefer guard.restore();
            for (PROXY_ENV_NAMES, 0..) |name, idx| {
                guard.saved[idx] = try platform_paths.envUtf8(std.testing.allocator, std.mem.span(name));
                platform_paths.unsetEnv(name);
            }
            return guard;
        }

        fn restore(self: *@This()) void {
            for (PROXY_ENV_NAMES, 0..) |name, idx| {
                if (self.saved[idx]) |val| {
                    platform_paths.setEnv(name, val.ptr);
                    std.testing.allocator.free(val);
                    self.saved[idx] = null;
                } else {
                    platform_paths.unsetEnv(name);
                }
            }
        }
    };

    const ConnectThenEofProxy = struct {
        listener: pnet.Listener,
        stop_flag: std.atomic.Value(bool) = .init(false),
        connects: std.atomic.Value(u32) = .init(0),
        thread: std.Thread = undefined,

        fn run(self: *@This()) void {
            while (!self.stop_flag.load(.acquire)) {
                if (!pnet.pollReadable(self.listener.sock, 10)) continue;
                if (self.stop_flag.load(.acquire)) break;
                const conn = pnet.acceptConn(self.listener.sock) orelse continue;
                var req_buf: [2048]u8 = undefined;
                var got: usize = 0;
                while (got < req_buf.len) {
                    if (!pnet.pollReadable(conn, 2_000)) break;
                    const n = pnet.recv(conn, req_buf[got..]);
                    if (n <= 0) break;
                    got += @intCast(n);
                    if (std.mem.indexOf(u8, req_buf[0..got], "\r\n\r\n") != null) break;
                }
                if (std.mem.startsWith(u8, req_buf[0..got], "CONNECT api.example.test:")) {
                    _ = self.connects.fetchAdd(1, .acq_rel);
                    const ok_head = "HTTP/1.1 200 Connection Established\r\n\r\n";
                    var sent: usize = 0;
                    while (sent < ok_head.len) {
                        const w = pnet.send(conn, ok_head[sent..]);
                        if (w <= 0) break;
                        sent += @intCast(w);
                    }
                    _ = http_connection.drainTlsClientHelloForTest(conn);
                }
                pnet.shutdownSocket(conn);
                pnet.closeSocket(conn);
            }
        }
    };

    const DirectEofServer = struct {
        listener: pnet.Listener,
        stop_flag: std.atomic.Value(bool) = .init(false),
        drained: std.atomic.Value(u32) = .init(0),
        thread: std.Thread = undefined,

        fn run(self: *@This()) void {
            while (!self.stop_flag.load(.acquire)) {
                if (!pnet.pollReadable(self.listener.sock, 10)) continue;
                if (self.stop_flag.load(.acquire)) break;
                const conn = pnet.acceptConn(self.listener.sock) orelse continue;
                if (http_connection.drainTlsClientHelloForTest(conn)) {
                    _ = self.drained.fetchAdd(1, .acq_rel);
                }
                pnet.shutdownSocket(conn);
                pnet.closeSocket(conn);
            }
        }
    };

    var proxy_env = try ProxyEnv.capture();
    defer proxy_env.restore();

    var connect_srv = ConnectThenEofProxy{ .listener = try pnet.listenLoopback(0, 16) };
    var connect_started = false;
    defer {
        if (connect_started) {
            connect_srv.stop_flag.store(true, .release);
            pnet.shutdownSocket(connect_srv.listener.sock);
            connect_srv.thread.join();
        }
        pnet.closeSocket(connect_srv.listener.sock);
    }
    connect_srv.thread = try std.Thread.spawn(.{}, ConnectThenEofProxy.run, .{&connect_srv});
    connect_started = true;

    var direct_srv = DirectEofServer{ .listener = try pnet.listenLoopback(0, 8) };
    var direct_started = false;
    defer {
        if (direct_started) {
            direct_srv.stop_flag.store(true, .release);
            pnet.shutdownSocket(direct_srv.listener.sock);
            direct_srv.thread.join();
        }
        pnet.closeSocket(direct_srv.listener.sock);
    }
    direct_srv.thread = try std.Thread.spawn(.{}, DirectEofServer.run, .{&direct_srv});
    direct_started = true;

    const dead_probe = try pnet.listenLoopback(0, 1);
    const dead_port = dead_probe.port;
    pnet.closeSocket(dead_probe.sock);

    var io_rt = platform.signal.threadedIo(std.testing.allocator, .{});
    defer io_rt.deinit();

    const base_io = platform.name_lookup.cancelable(io_rt.io());
    var obs = http_connection.ObservedIo.init(base_io);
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

    const https_uri = try std.Uri.parse("https://api.example.test/v1/messages");
    const models_uri = try std.Uri.parse("https://api.example.test/v1/models");

    {
        var proxy_url_buf: [64:0]u8 = undefined;
        const proxy_url = try std.fmt.bufPrintZ(&proxy_url_buf, "http://127.0.0.1:{d}", .{connect_srv.listener.port});
        platform_paths.setEnv("HTTPS_PROXY", proxy_url.ptr);

        var diag: Diagnostic = .{};
        const proxied = (try openClient(&client, https_uri, &diag)) orelse return error.TestExpectedProxiedClient;
        defer releaseClient(proxied);
        proxied.client.now = std.Io.Clock.real.now(io_rt.io());

        try std.testing.expect(isTunnelIo(proxied.client.io));
        try std.testing.expect(!http_connection.shouldObserveTlsMode(&proxied.client, https_uri, true));
        try std.testing.expect(!http_connection.shouldObserveTlsMode(&proxied.client, https_uri, false));

        http_connection.clearLastTlsAttemptObsForTest();
        try std.testing.expectError(
            error.TlsInitializationFailed,
            http_connection.openTransportRequestWithTimeout(&proxied.client, .POST, https_uri, .{}, null, 0, true),
        );
        try std.testing.expect(!http_connection.lastTlsAttemptObsForTest().active);

        http_connection.clearLastTlsAttemptObsForTest();
        try std.testing.expectError(
            error.TlsInitializationFailed,
            http_connection.openTransportRequestWithTimeout(&proxied.client, .POST, https_uri, .{}, null, http_connection.DEFAULT_CONNECT_TIMEOUT_MS, true),
        );
        try std.testing.expect(!http_connection.lastTlsAttemptObsForTest().active);

        http_connection.clearLastTlsAttemptObsForTest();
        try std.testing.expectError(
            error.TlsInitializationFailed,
            http_connection.callTransportRequestMode(&proxied.client, .GET, models_uri, .{}, true),
        );
        try std.testing.expect(!http_connection.lastTlsAttemptObsForTest().active);

        const NoConcurrentIo = struct {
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

            fn wrap(inner: std.Io) std.Io {
                const S = struct {
                    var table: std.Io.VTable = undefined;
                };
                S.table = inner.vtable.*;
                S.table.concurrent = failConcurrent;
                return .{ .userdata = inner.userdata, .vtable = &S.table };
            }
        };

        var fallback_obs = http_connection.ObservedIo.init(NoConcurrentIo.wrap(base_io));
        var fallback_client: std.http.Client = .{
            .allocator = std.testing.allocator,
            .io = fallback_obs.io(),
            .now = std.Io.Clock.real.now(io_rt.io()),
        };
        defer fallback_client.deinit();
        var fallback_diag: Diagnostic = .{};
        const fallback_proxied = (try openClient(&fallback_client, https_uri, &fallback_diag)) orelse return error.TestExpectedProxiedClient;
        defer releaseClient(fallback_proxied);
        fallback_proxied.client.now = std.Io.Clock.real.now(io_rt.io());

        http_connection.clearLastTlsAttemptObsForTest();
        try std.testing.expectError(
            error.TlsInitializationFailed,
            http_connection.openTransportRequestWithTimeout(&fallback_proxied.client, .POST, https_uri, .{}, null, http_connection.DEFAULT_CONNECT_TIMEOUT_MS, true),
        );
        try std.testing.expect(!http_connection.lastTlsAttemptObsForTest().active);
        try std.testing.expectEqual(@as(u32, 4), connect_srv.connects.load(.acquire));
    }

    {
        var dead_url_buf: [64:0]u8 = undefined;
        const dead_url = try std.fmt.bufPrintZ(&dead_url_buf, "http://127.0.0.1:{d}", .{dead_port});
        platform_paths.setEnv("HTTPS_PROXY", dead_url.ptr);

        var diag: Diagnostic = .{};
        const dead_proxied = (try openClient(&client, https_uri, &diag)) orelse return error.TestExpectedProxiedClient;
        defer releaseClient(dead_proxied);

        http_connection.clearLastTlsAttemptObsForTest();
        try std.testing.expectError(
            error.ConnectionRefused,
            http_connection.openTransportRequestWithTimeout(&dead_proxied.client, .POST, https_uri, .{}, null, http_connection.DEFAULT_CONNECT_TIMEOUT_MS, true),
        );
        try std.testing.expect(!http_connection.lastTlsAttemptObsForTest().active);

        platform_paths.setEnv("NO_PROXY", "api.example.test");
        var bypass_url_buf: [80]u8 = undefined;
        const bypass_url = try std.fmt.bufPrint(&bypass_url_buf, "https://api.example.test:{d}/v1/messages", .{direct_srv.listener.port});
        const bypass_uri = try std.Uri.parse(bypass_url);
        var bypass_diag: Diagnostic = .{};
        try std.testing.expect((try openClient(&client, bypass_uri, &bypass_diag)) == null);
        try std.testing.expect(http_connection.shouldObserveTlsMode(&client, bypass_uri, false));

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

        http_connection.clearLastTlsAttemptObsForTest();
        if (http_connection.openTransportRequestWithTimeout(&client, .POST, bypass_uri, .{}, null, http_connection.DEFAULT_CONNECT_TIMEOUT_MS, false)) |req| {
            var opened = req;
            opened.deinit();
            return error.TestExpectedError;
        } else |actual| {
            try http_connection.expectTlsEofErrorForTest(error.ConnectionResetByPeer, actual);
        }
        try std.testing.expect(http_connection.lastTlsAttemptObsForTest().active);
        try std.testing.expectEqual(@as(u32, 1), direct_srv.drained.load(.acquire));

        var waited_ms: u32 = 0;
        while (platform.name_lookup.inFlight() != 0) : (waited_ms += 5) {
            if (waited_ms >= 10_000) return error.TestUnexpectedResult;
            try io_rt.io().sleep(.fromMilliseconds(5), .awake);
        }
    }
}

test "http_proxy shared fixture vectors match kernel route resolution and openClient" {
    const a = std.testing.allocator;
    const bytes = try std.Io.Dir.cwd().readFileAlloc(
        std.testing.io,
        "tests/fixtures/http_proxy_vectors.json",
        a,
        .limited(512 * 1024),
    );
    defer a.free(bytes);

    var parsed_json = try std.json.parseFromSlice(std.json.Value, a, bytes, .{});
    defer parsed_json.deinit();
    const root = parsed_json.value.object;
    try std.testing.expectEqualStrings("metacodes-http-proxy-vectors-v1", (root.get("schema") orelse return error.InvalidFixture).string);
    const vectors = (root.get("vectors") orelse return error.InvalidFixture).array.items;
    try std.testing.expect(vectors.len >= 70);

    const EnvPair = struct {
        key: []const u8,
        val: []const u8,
    };
    const SliceEnv = struct {
        pairs: []const EnvPair,

        fn lookup(allocator: std.mem.Allocator, ctx: ?*const anyopaque, name: []const u8) error{OutOfMemory}!?[]u8 {
            const self: *const @This() = @ptrCast(@alignCast(ctx.?));
            for (self.pairs) |pair| {
                if (std.mem.eql(u8, pair.key, name)) {
                    if (std.mem.trim(u8, pair.val, " \t\r\n").len == 0) return null;
                    return try allocator.dupe(u8, pair.val);
                }
            }
            return null;
        }
    };

    clearProxyEnv();
    defer clearProxyEnv();
    defer resetUnsupportedNoticeForTest();
    var io_rt = platform.signal.threadedIo(a, .{});
    defer io_rt.deinit();
    var client: std.http.Client = .{ .allocator = a, .io = io_rt.io() };
    defer client.deinit();

    for (vectors) |item| {
        const obj = item.object;
        const case_name = (obj.get("name") orelse return error.InvalidFixture).string;
        errdefer std.debug.print("failed shared http_proxy vector: {s}\n", .{case_name});
        const url = (obj.get("url") orelse return error.InvalidFixture).string;
        const env_obj = (obj.get("env") orelse return error.InvalidFixture).object;
        const expected = (obj.get("expected") orelse return error.InvalidFixture).object;
        const expected_outcome = (expected.get("outcome") orelse return error.InvalidFixture).string;

        var pairs_buf: [8]EnvPair = undefined;
        var pair_count: usize = 0;
        for (PROXY_ENV_NAMES) |zname| {
            const key = std.mem.span(zname);
            const val_node = env_obj.get(key) orelse return error.InvalidFixture;
            switch (val_node) {
                .null => {},
                .string => |s| {
                    pairs_buf[pair_count] = .{ .key = key, .val = s };
                    pair_count += 1;
                },
                else => return error.InvalidFixture,
            }
        }
        const slice_env = SliceEnv{ .pairs = pairs_buf[0..pair_count] };
        const uri = try std.Uri.parse(url);
        var decision = try resolveUriRouteWithEnv(a, uri, &slice_env, SliceEnv.lookup);
        defer switch (decision) {
            .proxy => |*sel| sel.deinit(a),
            else => {},
        };

        if (std.mem.eql(u8, expected_outcome, "proxy")) {
            const sel = switch (decision) {
                .proxy => |p| p,
                else => return error.TestUnexpectedResult,
            };
            try std.testing.expectEqualStrings((expected.get("selected_var") orelse return error.InvalidFixture).string, sel.variable);
            try std.testing.expectEqualStrings((expected.get("proxy_host") orelse return error.InvalidFixture).string, sel.parsed.host.bytes);
            try std.testing.expectEqual(@as(u16, @intCast((expected.get("proxy_port") orelse return error.InvalidFixture).integer)), sel.parsed.port);
            try std.testing.expectEqual((expected.get("has_auth") orelse return error.InvalidFixture).bool, sel.parsed.authorization != null);
        } else if (std.mem.eql(u8, expected_outcome, "direct")) {
            switch (decision) {
                .direct => {},
                else => return error.TestUnexpectedResult,
            }
        } else if (std.mem.eql(u8, expected_outcome, "direct_with_notice")) {
            const notice = switch (decision) {
                .direct_with_notice => |n| n,
                else => return error.TestUnexpectedResult,
            };
            try std.testing.expectEqualStrings((expected.get("selected_var") orelse return error.InvalidFixture).string, notice.variable);
            const exp_scheme_node = expected.get("notice_scheme") orelse return error.InvalidFixture;
            switch (exp_scheme_node) {
                .null => try std.testing.expect(notice.scheme() == null),
                .string => |want_s| try std.testing.expectEqualStrings(want_s, notice.scheme() orelse return error.TestUnexpectedResult),
                else => return error.InvalidFixture,
            }
            var line_buf: [160]u8 = undefined;
            const formatted = formatUnsupportedStderrNotice(notice.scheme(), &line_buf);
            try std.testing.expect(std.mem.indexOf(u8, formatted, "proxyuser") == null);
            try std.testing.expect(std.mem.indexOf(u8, formatted, "proxysecret") == null);
            try std.testing.expect(std.mem.indexOf(u8, formatted, "proxy.example.com") == null);
            try std.testing.expect(std.mem.indexOf(u8, formatted, "1080") == null);
        } else if (std.mem.eql(u8, expected_outcome, "invalid_proxy")) {
            const bad_var = switch (decision) {
                .invalid_proxy => |v| v,
                else => return error.TestUnexpectedResult,
            };
            try std.testing.expectEqualStrings((expected.get("selected_var") orelse return error.InvalidFixture).string, bad_var);
        } else {
            return error.InvalidFixture;
        }

        var process_env_differs = false;
        if (ENV_NAMES_IGNORE_CASE) {
            for (pairs_buf[0..pair_count]) |pair| {
                for (pair.val) |byte| {
                    if (!std.ascii.isAscii(byte)) process_env_differs = true;
                }
            }
            for (pairs_buf[0..pair_count], 0..) |p1, idx| {
                for (pairs_buf[idx + 1 .. pair_count]) |p2| {
                    if (std.ascii.eqlIgnoreCase(p1.key, p2.key)) process_env_differs = true;
                }
            }
        }
        if (!process_env_differs) {
            clearProxyEnv();
            resetUnsupportedNoticeForTest();
            for (PROXY_ENV_NAMES) |zname| {
                const key = std.mem.span(zname);
                if (env_obj.get(key)) |val_node| {
                    if (val_node == .string) {
                        const val_z = try a.dupeZ(u8, val_node.string);
                        defer a.free(val_z);
                        platform_paths.setEnv(zname, val_z.ptr);
                    }
                }
            }
            var diag: Diagnostic = .{};
            if (std.mem.eql(u8, expected_outcome, "invalid_proxy")) {
                try std.testing.expectError(error.InvalidProxyUrl, openClient(&client, uri, &diag));
                try expectVariable((expected.get("selected_var") orelse return error.InvalidFixture).string, diag.variable);
                try std.testing.expect(!unsupported_notice_claimed.load(.acquire));
            } else if (std.mem.eql(u8, expected_outcome, "proxy")) {
                const proxied = (try openClient(&client, uri, &diag)) orelse return error.TestExpectedProxiedClient;
                defer releaseClient(proxied);
                try expectVariable((expected.get("selected_var") orelse return error.InvalidFixture).string, proxied.variable);
                try std.testing.expectEqualStrings((expected.get("proxy_host") orelse return error.InvalidFixture).string, proxied.proxy.host.bytes);
                try std.testing.expectEqual(@as(u16, @intCast((expected.get("proxy_port") orelse return error.InvalidFixture).integer)), proxied.proxy.port);
                try std.testing.expectEqual((expected.get("has_auth") orelse return error.InvalidFixture).bool, proxied.authorization != null);
                try std.testing.expect(!unsupported_notice_claimed.load(.acquire));
            } else if (std.mem.eql(u8, expected_outcome, "direct")) {
                try std.testing.expect((try openClient(&client, uri, &diag)) == null);
                try std.testing.expect(!unsupported_notice_claimed.load(.acquire));
            } else {
                try std.testing.expect((try openClient(&client, uri, &diag)) == null);
                try std.testing.expect(unsupported_notice_claimed.load(.acquire));
            }
        }
    }
}
