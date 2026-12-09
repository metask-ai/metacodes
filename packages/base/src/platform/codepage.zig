const std = @import("std");
const builtin = @import("builtin");

const is_windows = builtin.os.tag == .windows;

pub const CodePage = enum(u32) {
    utf8 = 65001,
    _,

    pub fn number(self: CodePage) u32 {
        return @intFromEnum(self);
    }
};

pub const Convert = *const fn (allocator: std.mem.Allocator, code_page: CodePage, bytes: []const u8) error{OutOfMemory}!?[]u8;

pub const Decoded = struct {
    text: []u8,
    code_page: CodePage,
};

pub const Tail = enum { complete, open };

pub const max_pending_bytes = 3;

pub const Prefix = struct {
    text: []u8,
    code_page: CodePage,
    source_len: usize,
};

pub const Decoder = struct {
    candidates: [2]?CodePage,
    convert: Convert,

    pub const none: Decoder = .{ .candidates = .{ null, null }, .convert = unavailable };

    pub fn hasCandidates(self: Decoder) bool {
        return self.candidates[0] != null or self.candidates[1] != null;
    }

    pub fn decode(self: Decoder, allocator: std.mem.Allocator, bytes: []const u8) error{OutOfMemory}!?Decoded {
        const prefix = try self.decodePrefix(allocator, bytes, .complete) orelse return null;
        return .{ .text = prefix.text, .code_page = prefix.code_page };
    }

    pub fn decodePrefix(self: Decoder, allocator: std.mem.Allocator, bytes: []const u8, tail: Tail) error{OutOfMemory}!?Prefix {
        if (isUtf8(bytes, tail)) return null;
        const pending: usize = if (tail == .open) max_pending_bytes else 0;
        for (self.candidates, 0..) |candidate, index| {
            const code_page = candidate orelse continue;
            if (code_page == .utf8) continue;
            if (index > 0 and self.candidates[0] == code_page) continue;
            if (try self.prefixEndingBy(allocator, code_page, bytes, bytes.len, pending)) |prefix| return prefix;
        }
        return null;
    }

    pub fn shrinkPrefix(self: Decoder, allocator: std.mem.Allocator, prefix: Prefix, bytes: []const u8, limit: anytype) error{OutOfMemory}!Prefix {
        if (limit.fits(prefix.text, prefix.source_len)) return prefix;
        var best: Prefix = .{ .text = try allocator.alloc(u8, 0), .code_page = prefix.code_page, .source_len = 0 };
        errdefer allocator.free(best.text);
        var low: usize = 0;
        var high = prefix.source_len;
        while (high - low > 1) {
            const middle = low + (high - low) / 2;
            const candidate = try self.prefixEndingBy(allocator, prefix.code_page, bytes, middle, max_pending_bytes) orelse {
                high = middle;
                continue;
            };
            if (!limit.fits(candidate.text, candidate.source_len)) {
                allocator.free(candidate.text);
                high = middle;
                continue;
            }
            low = middle;
            if (candidate.source_len > best.source_len) {
                allocator.free(best.text);
                best = candidate;
            } else {
                allocator.free(candidate.text);
            }
        }
        if (best.source_len == 0) {
            if (try self.firstCharacter(allocator, prefix.code_page, bytes[0..prefix.source_len])) |first| {
                allocator.free(best.text);
                best = first;
            }
        }
        allocator.free(prefix.text);
        return best;
    }

    fn firstCharacter(self: Decoder, allocator: std.mem.Allocator, code_page: CodePage, bytes: []const u8) error{OutOfMemory}!?Prefix {
        var source_len: usize = 1;
        while (source_len <= @min(bytes.len, max_pending_bytes + 1)) : (source_len += 1) {
            const text = try self.convert(allocator, code_page, bytes[0..source_len]) orelse continue;
            if (text.len > 0 and isPlainText(text)) return .{ .text = text, .code_page = code_page, .source_len = source_len };
            allocator.free(text);
        }
        return null;
    }

    fn prefixEndingBy(self: Decoder, allocator: std.mem.Allocator, code_page: CodePage, bytes: []const u8, end: usize, pending: usize) error{OutOfMemory}!?Prefix {
        var dropped: usize = 0;
        while (dropped <= pending and dropped <= end) : (dropped += 1) {
            const source_len = end - dropped;
            const text = try self.convert(allocator, code_page, bytes[0..source_len]) orelse continue;
            if (isPlainText(text)) return .{ .text = text, .code_page = code_page, .source_len = source_len };
            allocator.free(text);
        }
        return null;
    }
};

pub fn isPlainText(text: []const u8) bool {
    for (text) |byte| {
        if (byte < 0x20 and byte != '\n' and byte != '\r' and byte != '\t') return false;
    }
    return true;
}

fn isUtf8(bytes: []const u8, tail: Tail) bool {
    if (std.unicode.utf8ValidateSlice(bytes)) return true;
    return tail == .open and utf8PendingStart(bytes) != null;
}

pub fn utf8PendingStart(bytes: []const u8) ?usize {
    const start = incompleteUtf8Tail(bytes) orelse return null;
    if (!std.unicode.utf8ValidateSlice(bytes[0..start])) return null;
    return start;
}

fn incompleteUtf8Tail(bytes: []const u8) ?usize {
    if (bytes.len == 0) return null;
    var start = bytes.len - 1;
    while (start > 0 and bytes.len - start < 4 and bytes[start] & 0xc0 == 0x80) : (start -= 1) {}
    const length = std.unicode.utf8ByteSequenceLength(bytes[start]) catch return null;
    if (length <= bytes.len - start) return null;
    for (bytes[start + 1 ..]) |byte| if (byte & 0xc0 != 0x80) return null;
    return start;
}

pub var test_system_output: if (builtin.is_test) ?Decoder else void = if (builtin.is_test) null else {};

pub fn systemOutput() Decoder {
    if (builtin.is_test) {
        if (test_system_output) |forced| return forced;
    }
    if (!is_windows) return .none;
    return .{
        .candidates = .{ @enumFromInt(win.GetACP()), @enumFromInt(win.GetOEMCP()) },
        .convert = multiByteToUtf8,
    };
}

pub fn multiByteToUtf8(allocator: std.mem.Allocator, code_page: CodePage, bytes: []const u8) error{OutOfMemory}!?[]u8 {
    if (!is_windows) return null;
    if (bytes.len == 0) return try allocator.alloc(u8, 0);
    const byte_count = std.math.cast(c_int, bytes.len) orelse return null;
    const wide_count = win.MultiByteToWideChar(code_page.number(), win.MB_ERR_INVALID_CHARS, bytes.ptr, byte_count, null, 0);
    if (wide_count <= 0) return null;
    const wide = try allocator.alloc(u16, @intCast(wide_count));
    defer allocator.free(wide);
    if (win.MultiByteToWideChar(code_page.number(), win.MB_ERR_INVALID_CHARS, bytes.ptr, byte_count, wide.ptr, wide_count) != wide_count) return null;
    return std.unicode.utf16LeToUtf8Alloc(allocator, wide) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
}

fn unavailable(_: std.mem.Allocator, _: CodePage, _: []const u8) error{OutOfMemory}!?[]u8 {
    return null;
}

const win = struct {
    const MB_ERR_INVALID_CHARS: u32 = 0x8;
    extern "kernel32" fn GetACP() callconv(.winapi) u32;
    extern "kernel32" fn GetOEMCP() callconv(.winapi) u32;
    extern "kernel32" fn IsValidCodePage(code_page: u32) callconv(.winapi) c_int;
    extern "kernel32" fn MultiByteToWideChar(code_page: u32, flags: u32, bytes: [*]const u8, byte_count: c_int, wide: ?[*]u16, wide_count: c_int) callconv(.winapi) c_int;
};

pub const testing = struct {
    pub const beijing_gbk = "\xb1\xb1\xbe\xa9";
    pub const zhong_gbk = "\xd6\xd0";
    pub const cp936: CodePage = @enumFromInt(936);
    pub const cp437: CodePage = @enumFromInt(437);

    pub fn gbkSubset(allocator: std.mem.Allocator, code_page: CodePage, bytes: []const u8) error{OutOfMemory}!?[]u8 {
        if (code_page != cp936) return null;
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        var index: usize = 0;
        while (index < bytes.len) {
            if (bytes[index] < 0x80) {
                try out.append(allocator, bytes[index]);
                index += 1;
                continue;
            }
            if (index + 1 >= bytes.len) {
                out.deinit(allocator);
                return null;
            }
            const pair = bytes[index .. index + 2];
            const glyph: []const u8 = if (std.mem.eql(u8, pair, "\xb1\xb1")) "北" else if (std.mem.eql(u8, pair, "\xbe\xa9")) "京" else if (std.mem.eql(u8, pair, "\xd6\xd0")) "中" else {
                out.deinit(allocator);
                return null;
            };
            try out.appendSlice(allocator, glyph);
            index += 2;
        }
        return try out.toOwnedSlice(allocator);
    }
};

fn mustNotConvert(_: std.mem.Allocator, _: CodePage, _: []const u8) error{OutOfMemory}!?[]u8 {
    return error.OutOfMemory;
}

test "a GBK channel decodes through the ANSI code page and names it" {
    const allocator = std.testing.allocator;
    const decoder: Decoder = .{ .candidates = .{ testing.cp936, testing.cp437 }, .convert = testing.gbkSubset };
    const decoded = (try decoder.decode(allocator, "city: " ++ testing.beijing_gbk ++ "\n")).?;
    defer allocator.free(decoded.text);
    try std.testing.expectEqualStrings("city: 北京\n", decoded.text);
    try std.testing.expectEqual(testing.cp936, decoded.code_page);
}

test "the OEM code page is tried when the ANSI code page refuses the bytes" {
    const allocator = std.testing.allocator;
    const decoder: Decoder = .{ .candidates = .{ testing.cp437, testing.cp936 }, .convert = testing.gbkSubset };
    const decoded = (try decoder.decode(allocator, testing.beijing_gbk)).?;
    defer allocator.free(decoded.text);
    try std.testing.expectEqualStrings("北京", decoded.text);
    try std.testing.expectEqual(testing.cp936, decoded.code_page);
}

test "valid UTF-8 never reaches a code page conversion" {
    const decoder: Decoder = .{ .candidates = .{ testing.cp936, testing.cp437 }, .convert = mustNotConvert };
    try std.testing.expectEqual(@as(?Decoded, null), try decoder.decode(std.testing.allocator, "北京 plain\n"));
    try std.testing.expectEqual(@as(?Decoded, null), try decoder.decode(std.testing.allocator, ""));
}

test "bytes no candidate code page accepts stay undecoded" {
    const decoder: Decoder = .{ .candidates = .{ testing.cp936, .utf8 }, .convert = testing.gbkSubset };
    try std.testing.expectEqual(@as(?Decoded, null), try decoder.decode(std.testing.allocator, "\xb1"));
    try std.testing.expectEqual(@as(?Decoded, null), try decoder.decode(std.testing.allocator, "\x81\x00"));
    try std.testing.expectEqual(@as(?Decoded, null), try Decoder.none.decode(std.testing.allocator, testing.beijing_gbk));
}

test "text that decodes to control characters is not decoded" {
    const decoder: Decoder = .{ .candidates = .{ testing.cp936, null }, .convert = testing.gbkSubset };
    try std.testing.expectEqual(@as(?Decoded, null), try decoder.decode(std.testing.allocator, testing.beijing_gbk ++ "\x00\x01"));
    const decoded = (try decoder.decode(std.testing.allocator, testing.beijing_gbk ++ "\t\r\n")).?;
    defer std.testing.allocator.free(decoded.text);
    try std.testing.expectEqualStrings("北京\t\r\n", decoded.text);
}

test "an open stream leaves an incomplete trailing sequence for the next read" {
    const allocator = std.testing.allocator;
    const decoder: Decoder = .{ .candidates = .{ testing.cp936, testing.cp437 }, .convert = testing.gbkSubset };
    const split = testing.beijing_gbk[0..3];
    const open = (try decoder.decodePrefix(allocator, split, .open)).?;
    defer allocator.free(open.text);
    try std.testing.expectEqualStrings("北", open.text);
    try std.testing.expectEqual(@as(usize, 2), open.source_len);
    try std.testing.expectEqual(@as(?Prefix, null), try decoder.decodePrefix(allocator, split, .complete));
    const lone = (try decoder.decodePrefix(allocator, split[0..1], .open)).?;
    defer allocator.free(lone.text);
    try std.testing.expectEqualStrings("", lone.text);
    try std.testing.expectEqual(@as(usize, 0), lone.source_len);
}

test "an open stream of UTF-8 cut inside a code point is left to the UTF-8 path" {
    const decoder: Decoder = .{ .candidates = .{ testing.cp936, null }, .convert = mustNotConvert };
    const cut = "北京"[0..4];
    try std.testing.expectEqual(@as(?Prefix, null), try decoder.decodePrefix(std.testing.allocator, cut, .open));
}

const MaxBytes = struct {
    max: usize,
    fn fits(self: MaxBytes, text: []const u8, _: usize) bool {
        return text.len <= self.max;
    }
};

test "a decoded prefix shrinks to a limit on a character boundary of the source" {
    const allocator = std.testing.allocator;
    const decoder: Decoder = .{ .candidates = .{ testing.cp936, null }, .convert = testing.gbkSubset };
    const bytes = "a" ++ testing.beijing_gbk ** 4;
    const whole = (try decoder.decodePrefix(allocator, bytes, .complete)).?;
    const shrunk = try decoder.shrinkPrefix(allocator, whole, bytes, MaxBytes{ .max = 8 });
    defer allocator.free(shrunk.text);
    try std.testing.expectEqualStrings("a北京", shrunk.text);
    try std.testing.expectEqual(@as(usize, 5), shrunk.source_len);
    const kept = (try decoder.decodePrefix(allocator, bytes, .complete)).?;
    const same = try decoder.shrinkPrefix(allocator, kept, bytes, MaxBytes{ .max = 100 });
    defer allocator.free(same.text);
    try std.testing.expectEqual(bytes.len, same.source_len);
    const nothing_fits = try decoder.shrinkPrefix(allocator, (try decoder.decodePrefix(allocator, bytes, .complete)).?, bytes, MaxBytes{ .max = 0 });
    defer allocator.free(nothing_fits.text);
    try std.testing.expectEqualStrings("a", nothing_fits.text);
    try std.testing.expectEqual(@as(usize, 1), nothing_fits.source_len);
}

test "a prefix too small for one character still keeps its first character" {
    const allocator = std.testing.allocator;
    const decoder: Decoder = .{ .candidates = .{ testing.cp936, null }, .convert = testing.gbkSubset };
    const whole = (try decoder.decodePrefix(allocator, testing.beijing_gbk, .complete)).?;
    const first = try decoder.shrinkPrefix(allocator, whole, testing.beijing_gbk, MaxBytes{ .max = 1 });
    defer allocator.free(first.text);
    try std.testing.expectEqualStrings("北", first.text);
    try std.testing.expectEqual(@as(usize, 2), first.source_len);
}

test "a GBK lead byte that looks like a UTF-8 lead is GBK once its trail byte is there" {
    const allocator = std.testing.allocator;
    const decoder: Decoder = .{ .candidates = .{ testing.cp936, null }, .convert = testing.gbkSubset };
    try std.testing.expectEqual(@as(?usize, 3), utf8PendingStart("abc\xd6"));
    try std.testing.expectEqual(@as(?usize, null), utf8PendingStart(testing.zhong_gbk));
    const open = (try decoder.decodePrefix(allocator, testing.zhong_gbk, .open)).?;
    defer allocator.free(open.text);
    try std.testing.expectEqualStrings("中", open.text);
    try std.testing.expectEqual(@as(?Prefix, null), try decoder.decodePrefix(allocator, "\xe4\xb8\xad", .open));
    try std.testing.expectEqual(@as(?usize, 1), utf8PendingStart("a\xe4\xb8"));
}

test "the system decoder is empty off Windows" {
    if (is_windows) return error.SkipZigTest;
    const decoder = systemOutput();
    try std.testing.expectEqual(@as(?CodePage, null), decoder.candidates[0]);
    try std.testing.expectEqual(@as(?CodePage, null), decoder.candidates[1]);
    try std.testing.expectEqual(@as(?[]u8, null), try multiByteToUtf8(std.testing.allocator, testing.cp936, testing.beijing_gbk));
}

test "MultiByteToWideChar decodes code page 936 and refuses an incomplete lead byte" {
    if (!is_windows) return error.SkipZigTest;
    if (win.IsValidCodePage(936) == 0) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const text = (try multiByteToUtf8(allocator, testing.cp936, "ok " ++ testing.beijing_gbk)).?;
    defer allocator.free(text);
    try std.testing.expectEqualStrings("ok 北京", text);
    try std.testing.expectEqual(@as(?[]u8, null), try multiByteToUtf8(allocator, testing.cp936, "\xb1"));
    const decoder: Decoder = .{ .candidates = .{ testing.cp936, testing.cp936 }, .convert = multiByteToUtf8 };
    const decoded = (try decoder.decode(allocator, testing.beijing_gbk)).?;
    defer allocator.free(decoded.text);
    try std.testing.expectEqualStrings("北京", decoded.text);
}
