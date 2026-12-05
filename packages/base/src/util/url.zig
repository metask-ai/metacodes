const std = @import("std");

pub fn sameOrigin(a: []const u8, b: []const u8) bool {
    if (hasBackslashInAuthority(a) or hasBackslashInAuthority(b)) return false;
    const left = std.Uri.parse(a) catch return false;
    const right = std.Uri.parse(b) catch return false;
    const left_port = defaultPort(left.scheme) orelse return false;
    const right_port = defaultPort(right.scheme) orelse return false;
    if (!std.ascii.eqlIgnoreCase(left.scheme, right.scheme)) return false;
    var left_buf: [std.Io.net.HostName.max_len]u8 = undefined;
    var right_buf: [std.Io.net.HostName.max_len]u8 = undefined;
    const left_host = left.getHost(&left_buf) catch return false;
    const right_host = right.getHost(&right_buf) catch return false;
    if (left_host.bytes.len == 0 or !std.ascii.eqlIgnoreCase(left_host.bytes, right_host.bytes)) return false;
    return (left.port orelse left_port) == (right.port orelse right_port);
}

fn hasBackslashInAuthority(url: []const u8) bool {
    const start = (std.mem.indexOf(u8, url, "://") orelse return false) + 3;
    const end = std.mem.indexOfAnyPos(u8, url, start, "/?#") orelse url.len;
    return std.mem.indexOfScalar(u8, url[start..end], '\\') != null;
}

fn defaultPort(scheme: []const u8) ?u16 {
    if (std.ascii.eqlIgnoreCase(scheme, "https")) return 443;
    if (std.ascii.eqlIgnoreCase(scheme, "http")) return 80;
    return null;
}

test "same origin: scheme and host in any case, the default port written or not, path and user info ignored" {
    try std.testing.expect(sameOrigin("https://www.metask-ai.com", "https://www.metask-ai.com/"));
    try std.testing.expect(sameOrigin("https://WWW.Metask-AI.com", "https://www.metask-ai.com:443"));
    try std.testing.expect(sameOrigin("HTTPS://h.example/x", "https://h.example:443/y?q#f"));
    try std.testing.expect(sameOrigin("http://h.example", "http://h.example:80/x"));
    try std.testing.expect(sameOrigin("http://127.0.0.1:3000", "http://127.0.0.1:3000/prefix"));
    try std.testing.expect(sameOrigin("https://u@h.example", "https://h.example"));
    try std.testing.expect(sameOrigin("https://u:p@h.example:443/x", "https://h.example/y"));
    try std.testing.expect(sameOrigin("http://[::1]:8080/x", "http://[::1]:8080/y"));
}

test "different origin: scheme, host or port differ, or not an http(s) URL" {
    try std.testing.expect(!sameOrigin("http://127.0.0.1:3000", "http://127.0.0.1:9000"));
    try std.testing.expect(!sameOrigin("http://www.metask-ai.com", "https://www.metask-ai.com"));
    try std.testing.expect(!sameOrigin("https://h.example", "https://h.example:80"));
    try std.testing.expect(!sameOrigin("http://h.example:443", "https://h.example"));
    try std.testing.expect(!sameOrigin("https://napi.metask-ai.com", "https://www.metask-ai.com"));
    try std.testing.expect(!sameOrigin("https://h.example.evil", "https://h.example"));
    try std.testing.expect(!sameOrigin("not a url", "https://www.metask-ai.com"));
    try std.testing.expect(!sameOrigin("ftp://h.example", "ftp://h.example"));
    try std.testing.expect(!sameOrigin("file:///etc/passwd", "file:///etc/passwd"));
    try std.testing.expect(!sameOrigin("https:///x", "https:///x"));
    try std.testing.expect(!sameOrigin("https://victim.example\\@a.example/mcp", "https://a.example/mcp"));
    try std.testing.expect(!sameOrigin("https://a.example\\x", "https://a.example"));
}
