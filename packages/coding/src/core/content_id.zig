const std = @import("std");

const Sha256 = std.crypto.hash.sha2.Sha256;
const Digest = [Sha256.digest_length]u8;

pub const MAX_TEXT_BYTES: usize = 20 + 1 + 2 * Sha256.digest_length + 1 + 2 * Sha256.digest_length;

pub const ENCODED_BYTES: usize = 1 + 8 + 2 * Sha256.digest_length;

pub const Version = struct {
    transcript_bytes: u64,
    transcript: Digest,
    compaction: Digest,
};

pub const ContentId = union(enum) {
    none,
    version: Version,

    pub fn eql(a: ContentId, b: ContentId) bool {
        return switch (a) {
            .none => b == .none,
            .version => |left| switch (b) {
                .none => false,
                .version => |right| left.transcript_bytes == right.transcript_bytes and
                    std.mem.eql(u8, &left.transcript, &right.transcript) and
                    std.mem.eql(u8, &left.compaction, &right.compaction),
            },
        };
    }

    pub fn write(self: ContentId, buf: *[MAX_TEXT_BYTES]u8) []const u8 {
        return switch (self) {
            .none => "none",
            .version => |version| std.fmt.bufPrint(buf, "{d}:{x}:{x}", .{ version.transcript_bytes, &version.transcript, &version.compaction }) catch unreachable,
        };
    }

    pub fn parse(text: []const u8) ?ContentId {
        if (std.mem.eql(u8, text, "none")) return .none;
        var parts = std.mem.splitScalar(u8, text, ':');
        const count = parts.next() orelse return null;
        const transcript = parts.next() orelse return null;
        const compaction = parts.next() orelse return null;
        if (parts.next() != null or count.len == 0 or (count.len > 1 and count[0] == '0')) return null;
        for (count) |c| if (!std.ascii.isDigit(c)) return null;
        return .{ .version = .{
            .transcript_bytes = std.fmt.parseInt(u64, count, 10) catch return null,
            .transcript = parseDigest(transcript) orelse return null,
            .compaction = parseDigest(compaction) orelse return null,
        } };
    }

    pub fn encode(self: ContentId) [ENCODED_BYTES]u8 {
        var out: [ENCODED_BYTES]u8 = @splat(0);
        switch (self) {
            .none => {},
            .version => |version| {
                out[0] = 1;
                std.mem.writeInt(u64, out[1..9], version.transcript_bytes, .little);
                out[9..][0..Sha256.digest_length].* = version.transcript;
                out[9 + Sha256.digest_length ..][0..Sha256.digest_length].* = version.compaction;
            },
        }
        return out;
    }

    pub fn decode(bytes: *const [ENCODED_BYTES]u8) ?ContentId {
        return switch (bytes[0]) {
            0 => if (std.mem.allEqual(u8, bytes, 0)) .none else null,
            1 => .{ .version = .{
                .transcript_bytes = std.mem.readInt(u64, bytes[1..9], .little),
                .transcript = bytes[9..][0..Sha256.digest_length].*,
                .compaction = bytes[9 + Sha256.digest_length ..][0..Sha256.digest_length].*,
            } },
            else => null,
        };
    }
};

fn parseDigest(text: []const u8) ?Digest {
    if (text.len != 2 * Sha256.digest_length) return null;
    for (text) |c| switch (c) {
        '0'...'9', 'a'...'f' => {},
        else => return null,
    };
    var digest: Digest = undefined;
    _ = std.fmt.hexToBytes(&digest, text) catch return null;
    return digest;
}

pub const Transcript = struct {
    hasher: Sha256 = .init(.{}),
    bytes: u64 = 0,

    pub fn of(complete_lines: []const u8) Transcript {
        var transcript: Transcript = .{};
        transcript.append(complete_lines);
        return transcript;
    }

    pub fn append(self: *Transcript, complete_lines: []const u8) void {
        self.hasher.update(complete_lines);
        self.bytes += complete_lines.len;
    }

    pub fn with(self: *const Transcript, compact_boundary: usize, compact_summary: ?[]const u8) ContentId {
        return .{ .version = .{
            .transcript_bytes = self.bytes,
            .transcript = self.hasher.peek(),
            .compaction = compactionDigest(compact_boundary, compact_summary),
        } };
    }
};

pub fn compactionDigest(boundary: usize, summary: ?[]const u8) Digest {
    var hasher: Sha256 = .init(.{});
    var buf: [20]u8 = undefined;
    hasher.update(std.fmt.bufPrint(&buf, "{d}", .{boundary}) catch unreachable);
    hasher.update(&.{0});
    if (summary) |bytes| hasher.update(bytes);
    return hasher.finalResult();
}

pub fn transcriptDigest(complete_lines: []const u8) Digest {
    var digest: Digest = undefined;
    Sha256.hash(complete_lines, &digest, .{});
    return digest;
}

test "a content id is the same however the bytes arrived, and changes with the lines, the boundary and the summary" {
    const whole = Transcript.of("one\ntwo\n").with(1, "summary");
    var grown: Transcript = .{};
    grown.append("one\n");
    try std.testing.expect(!grown.with(1, "summary").eql(whole));
    grown.append("two\n");
    try std.testing.expect(grown.with(1, "summary").eql(whole));
    try std.testing.expect(grown.with(1, "summary").eql(whole));
    try std.testing.expect(!grown.with(0, "summary").eql(whole));
    try std.testing.expect(!grown.with(1, "other").eql(whole));
    try std.testing.expect(!grown.with(1, null).eql(whole));
    try std.testing.expect(!whole.eql(.none));
}

test "a content id survives its text form, and nothing else parses" {
    var buf: [MAX_TEXT_BYTES]u8 = undefined;
    for ([_]ContentId{ .none, Transcript.of("").with(0, null), .{ .version = .{ .transcript_bytes = std.math.maxInt(u64), .transcript = @splat(0xff), .compaction = @splat(1) } } }) |id| {
        try std.testing.expect(ContentId.parse(id.write(&buf)).?.eql(id));
    }
    const hex = "0" ** 64;
    for ([_][]const u8{ "", "None", "1", "1:" ++ hex, "01:" ++ hex ++ ":" ++ hex, "+1:" ++ hex ++ ":" ++ hex, "1:" ++ hex ++ ":" ++ hex ++ ":", "1:" ++ hex ++ ":" ++ "G" ** 64 }) |text| {
        try std.testing.expect(ContentId.parse(text) == null);
    }
}

test "a content id survives its binary form, and a malformed one is refused" {
    const version = Transcript.of("{}\n").with(3, "summary");
    try std.testing.expect(ContentId.decode(&version.encode()).?.eql(version));
    try std.testing.expect(ContentId.decode(&(ContentId{ .none = {} }).encode()).?.eql(.none));
    var unknown = version.encode();
    unknown[0] = 2;
    try std.testing.expectEqual(@as(?ContentId, null), ContentId.decode(&unknown));
    unknown[0] = 0;
    try std.testing.expectEqual(@as(?ContentId, null), ContentId.decode(&unknown));
}
