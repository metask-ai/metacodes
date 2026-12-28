const std = @import("std");

pub const PEEK_CAP: usize = 32;

pub const Mode = enum {
    sse_or_json,
    bedrock,
};

pub const ContentKind = enum {
    standard,
    html,
    other,
};

pub const InspectError = error{
    UnexpectedHtmlResponse,
    ReadFailed,
};

const SSE_PREFIXES = [_][]const u8{ "data:", "event:", "id:", "retry:" };
const HTML_PREFIXES = [_][]const u8{ "<!doctype", "<html", "<head", "<body", "<meta", "<title", "<script", "<!--" };
const UTF8_BOM = "\xEF\xBB\xBF";

fn mediaType(raw: ?[]const u8) []const u8 {
    const s = raw orelse return "";
    const semi = std.mem.indexOfScalar(u8, s, ';') orelse s.len;
    return std.mem.trim(u8, s[0..semi], " \t");
}

fn isPlusJson(mt: []const u8) bool {
    const prefix = "application/";
    const suffix = "+json";
    if (mt.len <= prefix.len + suffix.len) return false;
    return std.ascii.startsWithIgnoreCase(mt, prefix) and std.ascii.endsWithIgnoreCase(mt, suffix);
}

pub fn classifyContentType(content_type: ?[]const u8, mode: Mode) ContentKind {
    const mt = mediaType(content_type);
    if (mt.len == 0) return .other;
    if (std.ascii.eqlIgnoreCase(mt, "application/json") or isPlusJson(mt)) return .standard;
    switch (mode) {
        .sse_or_json => {
            if (std.ascii.eqlIgnoreCase(mt, "text/event-stream")) return .standard;
        },
        .bedrock => {
            if (std.ascii.eqlIgnoreCase(mt, "application/vnd.amazon.eventstream")) return .standard;
            const amz_prefix = "application/x-amz-json-";
            if (mt.len > amz_prefix.len and std.ascii.startsWithIgnoreCase(mt, amz_prefix)) return .standard;
        },
    }
    if (std.ascii.eqlIgnoreCase(mt, "text/html") or std.ascii.eqlIgnoreCase(mt, "application/xhtml+xml")) {
        return .html;
    }
    return .other;
}

pub fn needsInspect(content_type: ?[]const u8, mode: Mode) bool {
    return classifyContentType(content_type, mode) != .standard;
}

pub const ReplayReader = struct {
    inner: *std.Io.Reader,
    buf: [PEEK_CAP]u8 = undefined,
    stash: [PEEK_CAP]u8 = undefined,
    stash_pos: usize = 0,
    stash_len: usize = 0,
    interface: std.Io.Reader,

    pub fn initInPlace(self: *ReplayReader, inner: *std.Io.Reader, prefix: []const u8) void {
        std.debug.assert(prefix.len <= PEEK_CAP);
        @memcpy(self.buf[0..prefix.len], prefix);
        self.inner = inner;
        self.stash_pos = 0;
        self.stash_len = 0;
        self.interface = .{
            .vtable = &.{ .stream = stream },
            .buffer = &self.buf,
            .seek = 0,
            .end = prefix.len,
        };
    }

    fn stream(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const self: *ReplayReader = @fieldParentPtr("interface", r);
        if (self.stash_pos < self.stash_len) {
            const avail = self.stash[self.stash_pos..self.stash_len];
            const slice = if (limit.toInt()) |lim| avail[0..@min(avail.len, lim)] else avail;
            const n = try w.write(slice);
            self.stash_pos += n;
            return n;
        }
        if (self.inner.buffer.len > 0) {
            const avail = self.inner.peekGreedy(1) catch |err| switch (err) {
                error.EndOfStream => return error.EndOfStream,
                error.ReadFailed => return error.ReadFailed,
            };
            const slice = if (limit.toInt()) |lim| avail[0..@min(avail.len, lim)] else avail;
            const n = try w.write(slice);
            self.inner.toss(n);
            return n;
        }
        var dst: std.Io.Writer = .fixed(&self.stash);
        const got = self.inner.stream(&dst, .limited(PEEK_CAP)) catch |err| switch (err) {
            error.EndOfStream => return error.EndOfStream,
            error.ReadFailed => return error.ReadFailed,
            error.WriteFailed => unreachable,
        };
        if (got == 0) return 0;
        self.stash_pos = 0;
        self.stash_len = got;
        const avail = self.stash[0..got];
        const slice = if (limit.toInt()) |lim| avail[0..@min(avail.len, lim)] else avail;
        const n = try w.write(slice);
        self.stash_pos += n;
        return n;
    }
};

const Verdict = enum {
    need_more,
    allow,
    reject_html,
};

fn isIncompleteBom(data: []const u8) bool {
    return data.len > 0 and data.len < UTF8_BOM.len and std.mem.startsWith(u8, UTF8_BOM, data);
}

fn trimBomAndWhitespace(data: []const u8) []const u8 {
    var rest = data;
    if (rest.len >= UTF8_BOM.len and std.mem.startsWith(u8, rest, UTF8_BOM)) {
        rest = rest[UTF8_BOM.len..];
    }
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        switch (rest[i]) {
            ' ', '\t', '\r', '\n' => {},
            else => break,
        }
    }
    return rest[i..];
}

fn matchesHtmlPrefix(rest: []const u8) bool {
    for (HTML_PREFIXES) |prefix| {
        if (rest.len >= prefix.len and std.ascii.eqlIgnoreCase(rest[0..prefix.len], prefix)) {
            return true;
        }
    }
    return false;
}

fn isStrictHtmlPrefix(rest: []const u8) bool {
    if (rest.len == 0) return false;
    for (HTML_PREFIXES) |prefix| {
        if (rest.len < prefix.len and std.ascii.eqlIgnoreCase(prefix[0..rest.len], rest)) {
            return true;
        }
    }
    return false;
}

fn decideSseOrJson(data: []const u8, eof: bool, is_html: bool) Verdict {
    const can_read_more = !eof and data.len < PEEK_CAP;
    if (isIncompleteBom(data)) {
        if (can_read_more) return .need_more;
        return if (is_html) .reject_html else .allow;
    }
    const rest = trimBomAndWhitespace(data);
    if (rest.len == 0) {
        if (can_read_more) return .need_more;
        return if (is_html) .reject_html else .allow;
    }
    if (rest[0] == ':' or rest[0] == '{' or rest[0] == '[') return .allow;

    var strict_sse_prefix = false;
    for (SSE_PREFIXES) |prefix| {
        if (rest.len >= prefix.len and std.mem.startsWith(u8, rest, prefix)) return .allow;
        if (rest.len < prefix.len and std.mem.startsWith(u8, prefix, rest)) strict_sse_prefix = true;
    }
    if (strict_sse_prefix and can_read_more) return .need_more;

    if (is_html) return .reject_html;
    if (matchesHtmlPrefix(rest)) return .reject_html;
    if (isStrictHtmlPrefix(rest) and can_read_more) return .need_more;
    return .allow;
}

fn hasValidBedrockPreludeCrc(data: []const u8) bool {
    if (data.len < 12) return false;
    const expected = std.mem.readInt(u32, data[8..12], .big);
    return std.hash.Crc32.hash(data[0..8]) == expected;
}

fn decideBedrock(data: []const u8, eof: bool, is_html: bool) Verdict {
    const can_read_more = !eof and data.len < PEEK_CAP;
    const rest = trimBomAndWhitespace(data);
    if (rest.len > 0 and rest[0] == '{') return .allow;

    if (data.len < 12) {
        if (!eof) return .need_more;
        if (is_html or matchesHtmlPrefix(rest)) return .reject_html;
        return .allow;
    }

    if (hasValidBedrockPreludeCrc(data)) return .allow;
    if (is_html) return .reject_html;
    if (rest.len == 0) return if (can_read_more) .need_more else .allow;
    if (matchesHtmlPrefix(rest)) return .reject_html;
    if (isStrictHtmlPrefix(rest) and can_read_more) return .need_more;
    return .allow;
}

fn decide(data: []const u8, eof: bool, is_html: bool, mode: Mode) Verdict {
    return switch (mode) {
        .sse_or_json => decideSseOrJson(data, eof, is_html),
        .bedrock => decideBedrock(data, eof, is_html),
    };
}

pub fn inspect(
    replay: *ReplayReader,
    inner: *std.Io.Reader,
    content_type: ?[]const u8,
    mode: Mode,
) InspectError!*std.Io.Reader {
    return inspectClassified(replay, inner, classifyContentType(content_type, mode), mode);
}

pub fn inspectClassified(
    replay: *ReplayReader,
    inner: *std.Io.Reader,
    kind: ContentKind,
    mode: Mode,
) InspectError!*std.Io.Reader {
    if (kind == .standard) return inner;
    const is_html = kind == .html;

    var buf: [PEEK_CAP]u8 = undefined;
    var filled: usize = 0;
    var eof = false;

    while (true) {
        if (filled > 0 or eof) {
            switch (decide(buf[0..filled], eof, is_html, mode)) {
                .allow => {
                    replay.initInPlace(inner, buf[0..filled]);
                    return &replay.interface;
                },
                .reject_html => return error.UnexpectedHtmlResponse,
                .need_more => {},
            }
        }
        if (eof or filled >= PEEK_CAP) {
            switch (decide(buf[0..filled], true, is_html, mode)) {
                .allow => {
                    replay.initInPlace(inner, buf[0..filled]);
                    return &replay.interface;
                },
                .reject_html => return error.UnexpectedHtmlResponse,
                .need_more => {
                    replay.initInPlace(inner, buf[0..filled]);
                    return &replay.interface;
                },
            }
        }
        var dst: std.Io.Writer = .fixed(buf[filled..PEEK_CAP]);
        const n = inner.stream(&dst, .limited(PEEK_CAP - filled)) catch |err| switch (err) {
            error.EndOfStream => {
                eof = true;
                continue;
            },
            error.ReadFailed => return error.ReadFailed,
            error.WriteFailed => unreachable,
        };
        filled += n;
    }
}

const testing = std.testing;

const CountingChunkReader = struct {
    chunks: []const []const u8,
    index: usize = 0,
    offset: usize = 0,
    reads: usize = 0,
    max_limit_seen: usize = 0,
    interface: std.Io.Reader,

    fn init(chunks: []const []const u8) CountingChunkReader {
        return .{
            .chunks = chunks,
            .interface = .{
                .vtable = &.{ .stream = stream },
                .buffer = &.{},
                .seek = 0,
                .end = 0,
            },
        };
    }

    fn stream(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const self: *CountingChunkReader = @fieldParentPtr("interface", r);
        self.reads += 1;
        if (limit.toInt()) |n| {
            if (n > self.max_limit_seen) self.max_limit_seen = n;
        }
        while (self.index < self.chunks.len and self.offset >= self.chunks[self.index].len) {
            self.index += 1;
            self.offset = 0;
        }
        if (self.index >= self.chunks.len) return error.EndOfStream;
        const avail = self.chunks[self.index][self.offset..];
        const take = if (limit.toInt()) |lim| avail[0..@min(avail.len, lim)] else avail;
        const written = try w.write(take);
        self.offset += written;
        return written;
    }
};

fn buildValidBedrockFrame(payload: []const u8) [64]u8 {
    var out: [64]u8 = .{0} ** 64;
    const total: u32 = @intCast(16 + payload.len);
    std.mem.writeInt(u32, out[0..4], total, .big);
    std.mem.writeInt(u32, out[4..8], 0, .big);
    std.mem.writeInt(u32, out[8..12], std.hash.Crc32.hash(out[0..8]), .big);
    @memcpy(out[12 .. 12 + payload.len], payload);
    std.mem.writeInt(u32, out[12 + payload.len ..][0..4], std.hash.Crc32.hash(out[0 .. 12 + payload.len]), .big);
    return out;
}

test "html_portal: standard content-types perform 0-byte preread" {
    const sse_standards = [_][]const u8{
        "text/event-stream",
        "TEXT/EVENT-STREAM; charset=utf-8",
        "application/json",
        "application/json; charset=utf-8",
        "application/problem+json",
    };
    for (sse_standards) |ct| {
        const chunks = [_][]const u8{"<html>should not even be read"};
        var src = CountingChunkReader.init(&chunks);
        var replay: ReplayReader = undefined;
        const out = try inspect(&replay, &src.interface, ct, .sse_or_json);
        try testing.expectEqual(&src.interface, out);
        try testing.expectEqual(@as(usize, 0), src.reads);
    }

    const bedrock_standards = [_][]const u8{
        "application/vnd.amazon.eventstream",
        "application/x-amz-json-1.1",
        "application/json",
    };
    for (bedrock_standards) |ct| {
        const chunks = [_][]const u8{"<html>should not even be read"};
        var src = CountingChunkReader.init(&chunks);
        var replay: ReplayReader = undefined;
        const out = try inspect(&replay, &src.interface, ct, .bedrock);
        try testing.expectEqual(&src.interface, out);
        try testing.expectEqual(@as(usize, 0), src.reads);
    }
}

test "html_portal: single-chunk limit never exceeds 32 bytes" {
    const long_spaces = " " ** 64;
    const chunks = [_][]const u8{long_spaces};
    var src = CountingChunkReader.init(&chunks);
    var replay: ReplayReader = undefined;
    try testing.expectError(error.UnexpectedHtmlResponse, inspect(&replay, &src.interface, "text/html", .sse_or_json));
    try testing.expect(src.max_limit_seen <= PEEK_CAP);
}

test "html_portal: text/html with valid 1-byte SSE chunks passes and replays exact bytes" {
    const chunks = [_][]const u8{ "\xEF", "\xBB", "\xBF", " ", "d", "a", "t", "a", ":", " {\"ok\":true}\n\n" };
    var src = CountingChunkReader.init(&chunks);
    var replay: ReplayReader = undefined;
    const reader = try inspect(&replay, &src.interface, "text/html; charset=utf-8", .sse_or_json);
    const full = try reader.allocRemaining(testing.allocator, .limited(1024));
    defer testing.allocator.free(full);
    try testing.expectEqualStrings("\xEF\xBB\xBF data: {\"ok\":true}\n\n", full);
}

test "html_portal: 1-byte allow for colon, brace, and bracket" {
    for ([_][]const u8{ ":", "{", "[" }) |first| {
        const chunks = [_][]const u8{ first, "rest" };
        var src = CountingChunkReader.init(&chunks);
        var replay: ReplayReader = undefined;
        const reader = try inspect(&replay, &src.interface, "text/html", .sse_or_json);
        try testing.expectEqual(@as(usize, 1), src.reads);
        const full = try reader.allocRemaining(testing.allocator, .limited(64));
        defer testing.allocator.free(full);
        var expected: [8]u8 = undefined;
        const exp_slice = try std.fmt.bufPrint(&expected, "{s}rest", .{first});
        try testing.expectEqualStrings(exp_slice, full);
    }
}

test "html_portal: non-HTML content-type rejects HTML tags and HTML comment lead-in" {
    const html_bodies = [_][]const u8{
        "<!DOCTYPE html><html></html>",
        "  \r\n<html><body>login</body></html>",
        "<head><title>Portal</title></head>",
        "<body>Sign in</body>",
        "<meta http-equiv=\"refresh\">",
        "<title>Wi-Fi</title>",
        "<script>location='/'</script>",
        "<!-- captive portal --><html></html>",
    };
    for (html_bodies) |body| {
        const chunks = [_][]const u8{ body[0..2], body[2..] };
        var src = CountingChunkReader.init(&chunks);
        var replay: ReplayReader = undefined;
        try testing.expectError(error.UnexpectedHtmlResponse, inspect(&replay, &src.interface, "text/plain", .sse_or_json));
    }

    const non_html_chunks = [_][]const u8{ "<xml>", "ok</xml>" };
    var src = CountingChunkReader.init(&non_html_chunks);
    var replay: ReplayReader = undefined;
    const reader = try inspect(&replay, &src.interface, "text/plain", .sse_or_json);
    const full = try reader.allocRemaining(testing.allocator, .limited(64));
    defer testing.allocator.free(full);
    try testing.expectEqualStrings("<xml>ok</xml>", full);
}

test "html_portal: Bedrock allows brace and valid 12-byte CRC frame, rejects short HTML + EOF and bad CRC HTML" {
    {
        const chunks = [_][]const u8{ "{", "\"ok\":1}" };
        var src = CountingChunkReader.init(&chunks);
        var replay: ReplayReader = undefined;
        const reader = try inspect(&replay, &src.interface, "text/html", .bedrock);
        try testing.expectEqual(@as(usize, 1), src.reads);
        const full = try reader.allocRemaining(testing.allocator, .limited(64));
        defer testing.allocator.free(full);
        try testing.expectEqualStrings("{\"ok\":1}", full);
    }
    {
        const payload = "{\"role\":\"assistant\"}";
        const frame = buildValidBedrockFrame(payload);
        const frame_len = 16 + payload.len;
        const chunks = [_][]const u8{ frame[0..3], frame[3..7], frame[7..12], frame[12..frame_len] };
        var src = CountingChunkReader.init(&chunks);
        var replay: ReplayReader = undefined;
        const reader = try inspect(&replay, &src.interface, "text/html", .bedrock);
        const full = try reader.allocRemaining(testing.allocator, .limited(128));
        defer testing.allocator.free(full);
        try testing.expectEqualSlices(u8, frame[0..frame_len], full);
    }
    {
        const chunks = [_][]const u8{"<html>"};
        var src = CountingChunkReader.init(&chunks);
        var replay: ReplayReader = undefined;
        try testing.expectError(error.UnexpectedHtmlResponse, inspect(&replay, &src.interface, "text/plain", .bedrock));
    }
    {
        const chunks = [_][]const u8{"<!-- portal --><html></html>"};
        var src = CountingChunkReader.init(&chunks);
        var replay: ReplayReader = undefined;
        try testing.expectError(error.UnexpectedHtmlResponse, inspect(&replay, &src.interface, "text/plain", .bedrock));
    }
    {
        const chunks = [_][]const u8{"\x00\x00\x00\x10"};
        var src = CountingChunkReader.init(&chunks);
        var replay: ReplayReader = undefined;
        const reader = try inspect(&replay, &src.interface, "application/octet-stream", .bedrock);
        const full = try reader.allocRemaining(testing.allocator, .limited(64));
        defer testing.allocator.free(full);
        try testing.expectEqualSlices(u8, "\x00\x00\x00\x10", full);
    }
}

test "html_portal: ReplayReader preserves bytes when takeDelimiter hits StreamTooLong" {
    const line = "data: {\"type\":\"message_start\",\"message\":{\"id\":\"m\",\"role\":\"assistant\",\"model\":\"x\"}}\n";
    var chunk_buf: [64][]const u8 = undefined;
    var chunk_count: usize = 0;
    var pos: usize = 0;
    while (pos < line.len) : (chunk_count += 1) {
        const end = @min(pos + 2, line.len);
        chunk_buf[chunk_count] = line[pos..end];
        pos = end;
    }
    var src = CountingChunkReader.init(chunk_buf[0..chunk_count]);
    var replay: ReplayReader = undefined;
    const reader = try inspect(&replay, &src.interface, "text/html", .sse_or_json);
    try testing.expectError(error.StreamTooLong, reader.takeDelimiter('\n'));
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    var writer: std.Io.Writer.Allocating = .fromArrayList(testing.allocator, &out);
    const streamed = try reader.streamDelimiterLimit(&writer.writer, '\n', .limited(1024));
    out = writer.toArrayList();
    if (reader.bufferedLen() > 0) reader.toss(1);
    try testing.expectEqual(line.len - 1, streamed);
    try testing.expectEqualStrings(line[0 .. line.len - 1], out.items);
}
