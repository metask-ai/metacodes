const std = @import("std");

pub const BaseError = error{
    InvalidReleaseBase,
    InsecureReleaseBase,
    ReleaseBaseHasCredentials,
};

pub fn checkBase(url: []const u8) BaseError![]const u8 {
    const trimmed = std.mem.trimEnd(u8, url, "/");
    return checkUrl(trimmed, false);
}

pub fn checkRequestUrl(url: []const u8, allow_query: bool) BaseError![]const u8 {
    return checkUrl(url, allow_query);
}

fn checkUrl(url: []const u8, allow_query: bool) BaseError![]const u8 {
    if (hasBackslashInAuthority(url)) return error.InvalidReleaseBase;
    const uri = std.Uri.parse(url) catch return error.InvalidReleaseBase;
    const host = uri.host orelse return error.InvalidReleaseBase;
    var host_buf: [std.Io.net.HostName.max_len]u8 = undefined;
    const host_name = host.toRaw(&host_buf) catch return error.InvalidReleaseBase;
    if (host_name.len == 0) return error.InvalidReleaseBase;
    if (uri.user != null or uri.password != null or uri.fragment != null)
        return error.ReleaseBaseHasCredentials;
    if (!allow_query and uri.query != null)
        return error.ReleaseBaseHasCredentials;
    if (std.ascii.eqlIgnoreCase(uri.scheme, "http")) {
        if (!isLoopbackHost(host_name)) return error.InsecureReleaseBase;
    } else if (!std.ascii.eqlIgnoreCase(uri.scheme, "https")) {
        return error.InvalidReleaseBase;
    }
    return url;
}

fn hasBackslashInAuthority(url: []const u8) bool {
    const start = (std.mem.indexOf(u8, url, "://") orelse return false) + 3;
    const end = std.mem.indexOfAnyPos(u8, url, start, "/?#") orelse url.len;
    return std.mem.indexOfScalar(u8, url[start..end], '\\') != null;
}

pub fn isLoopbackHost(host: []const u8) bool {
    const bare = if (host.len >= 2 and host[0] == '[' and host[host.len - 1] == ']') host[1 .. host.len - 1] else host;
    if (std.ascii.eqlIgnoreCase(bare, "localhost") or std.mem.eql(u8, bare, "::1")) return true;
    const ip = std.Io.net.Ip4Address.parse(bare, 0) catch return false;
    return ip.bytes[0] == 127;
}

pub fn isLoopbackUrl(url: []const u8) error{InvalidUrl}!bool {
    if (hasBackslashInAuthority(url)) return error.InvalidUrl;
    const uri = std.Uri.parse(url) catch return error.InvalidUrl;
    var host_buf: [std.Io.net.HostName.max_len]u8 = undefined;
    const host = (uri.host orelse return error.InvalidUrl).toRaw(&host_buf) catch return error.InvalidUrl;
    return isLoopbackHost(host);
}

const testing = std.testing;

test "checkBase validates scheme, loopback exception, credentials, and backslash" {
    try testing.expectEqualStrings("https://mirror.example/r", try checkBase("https://mirror.example/r//"));
    try testing.expectEqualStrings("http://127.0.0.1:8123/r", try checkBase("http://127.0.0.1:8123/r"));
    try testing.expectEqualStrings("http://localhost:1/r", try checkBase("http://localhost:1/r"));
    try testing.expectEqualStrings("http://[::1]:9/r", try checkBase("http://[::1]:9/r"));
    try testing.expectError(error.InsecureReleaseBase, checkBase("http://mirror.example/releases"));
    try testing.expectError(error.InsecureReleaseBase, checkBase("http://128.0.0.1/releases"));
    try testing.expectError(error.ReleaseBaseHasCredentials, checkBase("https://user:pw@mirror.example/r"));
    try testing.expectError(error.ReleaseBaseHasCredentials, checkBase("https://mirror.example/r?token=x"));
    try testing.expectError(error.ReleaseBaseHasCredentials, checkBase("https://mirror.example/r#x"));
    try testing.expectError(error.InvalidReleaseBase, checkBase("https://evil.example\\@good.example/r"));
    try testing.expectError(error.InvalidReleaseBase, checkBase("ftp://mirror.example/r"));
    try testing.expectError(error.InvalidReleaseBase, checkBase(""));
}

test "checkRequestUrl allows query only when requested and rejects credentials or fragment" {
    try testing.expectEqualStrings(
        "https://release-assets.githubusercontent.com/file?sig=abc",
        try checkRequestUrl("https://release-assets.githubusercontent.com/file?sig=abc", true),
    );
    try testing.expectError(
        error.ReleaseBaseHasCredentials,
        checkRequestUrl("https://release-assets.githubusercontent.com/file?sig=abc", false),
    );
    try testing.expectError(
        error.ReleaseBaseHasCredentials,
        checkRequestUrl("https://release-assets.githubusercontent.com/file?sig=abc#frag", true),
    );
    try testing.expectError(
        error.InsecureReleaseBase,
        checkRequestUrl("http://example.com/file?sig=abc", true),
    );
}

test "isLoopbackHost and isLoopbackUrl" {
    try testing.expect(isLoopbackHost("localhost"));
    try testing.expect(isLoopbackHost("LOCALHOST"));
    try testing.expect(isLoopbackHost("127.0.0.1"));
    try testing.expect(isLoopbackHost("127.255.0.2"));
    try testing.expect(isLoopbackHost("::1"));
    try testing.expect(isLoopbackHost("[::1]"));
    try testing.expect(!isLoopbackHost("128.0.0.1"));
    try testing.expect(!isLoopbackHost("example.com"));
    try testing.expect(try isLoopbackUrl("http://127.0.0.1:8080/x"));
    try testing.expect(!(try isLoopbackUrl("https://example.com/x")));
    try testing.expectError(error.InvalidUrl, isLoopbackUrl("not-a-url"));
    try testing.expectError(error.InvalidUrl, isLoopbackUrl("https://evil.example\\@127.0.0.1/x"));
}
