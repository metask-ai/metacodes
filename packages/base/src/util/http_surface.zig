const std = @import("std");
const net = @import("platform").net;

/// Longest bearer token accepted (#252). A token travels in a header and, on
/// a GET, in the query; 4 KiB leaves room for a JWT.
pub const MAX_TOKEN_LEN: usize = 4096;

pub const TokenError = error{ EmptyToken, TokenTooLong, TokenCharset };

/// A token is 1..MAX_TOKEN_LEN visible ASCII bytes (0x21-0x7e): it has to
/// cross an HTTP header unchanged, and a space or control byte would not.
pub fn validateToken(token: []const u8) TokenError!void {
    if (token.len == 0) return error.EmptyToken;
    if (token.len > MAX_TOKEN_LEN) return error.TokenTooLong;
    for (token) |byte| if (byte < 0x21 or byte > 0x7e) return error.TokenCharset;
}

/// How the process exposes this surface, resolved by main from flags and
/// environment (#251-#253) and handed to every host unchanged. Borrowed for
/// the server's lifetime.
pub const Surface = struct {
    /// IP literal to bind; its port is the requested one (0 = kernel-assigned).
    address: net.IpAddress = net.loopback(0),
    /// Bearer token every route but `GET /health` requires; null = none, which
    /// `start` accepts only on a loopback address unless `allow_unauth`.
    token: ?[]const u8 = null,
    /// `--web-allow-unauth`: the operator accepts a non-loopback address
    /// without a token.
    allow_unauth: bool = false,
    /// What `metacodes --version` prints (semver, plus `+commit` on dev
    /// builds), reported by `GET /health` so an orchestrator can check the
    /// running release.
    version: []const u8,
};

pub const ExposureError = error{UnauthenticatedNonLoopback};

/// #253: a non-loopback bind hands the session (shell, files, permission
/// answers) to whoever reaches the port, so it needs a token, or the
/// operator's explicit `--web-allow-unauth`.
pub fn checkExposure(address: net.IpAddress, token: ?[]const u8, allow_unauth: bool) ExposureError!void {
    if (net.isLoopbackAddress(address) or token != null or allow_unauth) return;
    return error.UnauthenticatedNonLoopback;
}

/// `--max-sessions` when not given. Each live session holds a driver thread,
/// an io runtime with its own worker threads, its App (MCP servers, language
/// servers, the TinyKG client) and a bounded journal; the HTTP server serves
/// at most `server.MAX_CONNS` (64) connections, so 32 sessions with one SSE
/// stream each leave half of them for requests.
pub const DEFAULT_MAX_SESSIONS: usize = 32;

pub const Env = struct {
    /// METACODES_WEB_BIND.
    bind: ?[]const u8 = null,
    /// METACODES_WEB_TOKEN.
    token: ?[]const u8 = null,
};
pub fn bindHint(err: net.AddressError) []const u8 {
    return switch (err) {
        error.InvalidAddress => "expected an IPv4 or IPv6 literal such as 127.0.0.1, 0.0.0.0, ::1 or :: (host names are not resolved)",
        error.ScopedAddress => "IPv6 zone ids (%interface) are not supported",
        error.Ipv4Mapped => "write the IPv4 address itself, not ::ffff:a.b.c.d",
    };
}

pub fn tokenHint(err: TokenError) []const u8 {
    return switch (err) {
        error.EmptyToken => "the token is empty",
        error.TokenTooLong => std.fmt.comptimePrint("the token is longer than {d} bytes", .{MAX_TOKEN_LEN}),
        error.TokenCharset => "the token may only contain visible ASCII characters (no spaces or control bytes)",
    };
}

pub fn resolve(config: anytype, env: Env, allocator: std.mem.Allocator) ?[]const u8 {
    if (config.web_port == null and config.serve_port == null) return null;
    if (config.web_bind == null) {
        if (env.bind) |text| {
            config.web_bind = net.parseIpLiteral(text, 0) catch |err|
                return std.fmt.allocPrint(allocator, "invalid METACODES_WEB_BIND '{s}': {s}", .{ text, bindHint(err) }) catch "invalid METACODES_WEB_BIND";
        }
    }
    if (config.web_token == null) {
        if (env.token) |token| {
            validateToken(token) catch |err|
                return std.fmt.allocPrint(allocator, "invalid METACODES_WEB_TOKEN: {s}", .{tokenHint(err)}) catch "invalid METACODES_WEB_TOKEN";
            config.web_token = token;
        }
    }
    const address = config.web_bind orelse net.loopback(0);
    checkExposure(address, config.web_token, config.web_allow_unauth) catch {
        // `{f}` prints host:port; the port is not chosen yet, so drop it.
        var buffer: [64]u8 = undefined;
        const host_port = std.fmt.bufPrint(&buffer, "{f}", .{address}) catch "the requested address";
        const host = host_port[0 .. std.mem.lastIndexOfScalar(u8, host_port, ':') orelse host_port.len];
        return std.fmt.allocPrint(allocator, "refusing to serve on {s} without authentication: set METACODES_WEB_TOKEN " ++
            "(preferred; a --web-token value is visible in ps) or pass --web-token, or pass --web-allow-unauth " ++
            "to let anyone who can reach the port use this session", .{host}) catch "refusing to serve on a non-loopback address without authentication";
    };
    return null;
}

pub fn fromConfig(config: anytype, port: u16, version: []const u8) Surface {
    var address = config.web_bind orelse net.loopback(port);
    address.setPort(port);
    return .{
        .address = address,
        .token = config.web_token,
        .allow_unauth = config.web_allow_unauth,
        .version = version,
    };
}

pub fn sessionCap(config: anytype) usize {
    return config.serve_max_sessions orelse DEFAULT_MAX_SESSIONS;
}
