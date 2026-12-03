const net = @import("metacodes-internal").platform.net;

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
