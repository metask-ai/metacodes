const std = @import("std");
const table = @import("path_fold_table.zig");

const hangul_first: u21 = 0xAC00;
const hangul_last: u21 = 0xD7A3;
const hangul_l: u21 = 0x1100;
const hangul_v: u21 = 0x1161;
const hangul_t: u21 = 0x11A7;
const hangul_v_count: u21 = 21;
const hangul_t_count: u21 = 28;

const decompositions: [table.decompositions.len]u64 = blk: {
    @setEvalBranchQuota(100_000);
    var packed_rows: [table.decompositions.len]u64 = undefined;
    for (table.decompositions, 0..) |row, i| {
        if (i > 0 and row[0] <= table.decompositions[i - 1][0]) @compileError("path_fold decompositions must be sorted");
        packed_rows[i] = (@as(u64, row[0]) << 42) | (@as(u64, row[1]) << 21) | row[2];
    }
    break :blk packed_rows;
};

const fold_runs: [table.fold_runs.len]u64 = blk: {
    @setEvalBranchQuota(100_000);
    var packed_rows: [table.fold_runs.len]u64 = undefined;
    for (table.fold_runs, 0..) |run, i| {
        if (i > 0 and run.start <= table.fold_runs[i - 1].start) @compileError("path_fold fold runs must be sorted");
        const delta: u64 = @as(u18, @bitCast(@as(i18, @intCast(run.delta))));
        packed_rows[i] = (@as(u64, run.start) << 43) | (@as(u64, run.count) << 33) | (@as(u64, run.stride) << 31) | delta;
    }
    break :blk packed_rows;
};

fn decomposition(cp: u21) ?[2]u21 {
    var lo: usize = 0;
    var hi: usize = decompositions.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const at: u21 = @intCast(decompositions[mid] >> 42);
        if (at == cp) return .{ @intCast((decompositions[mid] >> 21) & 0x1FFFFF), @intCast(decompositions[mid] & 0x1FFFFF) };
        if (at < cp) lo = mid + 1 else hi = mid;
    }
    return null;
}

fn inRanges(ranges: []const [2]u21, cp: u21) bool {
    var lo: usize = 0;
    var hi: usize = ranges.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (cp < ranges[mid][0]) {
            hi = mid;
        } else if (cp > ranges[mid][1]) {
            lo = mid + 1;
        } else return true;
    }
    return false;
}

fn isMark(cp: u21) bool {
    return cp >= 0x300 and inRanges(&table.marks, cp);
}

fn ignored(cp: u21) bool {
    return cp >= 0xAD and inRanges(&table.ignorable, cp);
}

const Folded = struct { cps: [3]u21, len: u2 };

fn caseFold(cp: u21) Folded {
    for (table.fold_multi) |entry| {
        if (entry.cp == cp) {
            const len: u2 = if (entry.to[2] != 0) 3 else 2;
            return .{ .cps = entry.to, .len = len };
        }
    }
    var lo: usize = 0;
    var hi: usize = fold_runs.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const start: u21 = @intCast(fold_runs[mid] >> 43);
        if (start > cp) {
            hi = mid;
            continue;
        }
        const count: u21 = @intCast((fold_runs[mid] >> 33) & 0x3FF);
        const stride: u21 = @intCast((fold_runs[mid] >> 31) & 0x3);
        const offset = cp - start;
        if (offset >= count * stride) {
            lo = mid + 1;
            continue;
        }
        if (offset % stride != 0) break;
        const delta: i32 = @as(i18, @bitCast(@as(u18, @intCast(fold_runs[mid] & 0x3FFFF))));
        return .{ .cps = .{ @intCast(@as(i32, cp) + delta), 0, 0 }, .len = 1 };
    }
    return .{ .cps = .{ cp, 0, 0 }, .len = 1 };
}

fn decompose(out: *std.ArrayList(u21), gpa: std.mem.Allocator, cp: u21) error{OutOfMemory}!void {
    if (cp >= hangul_first and cp <= hangul_last) {
        const index = cp - hangul_first;
        try out.append(gpa, hangul_l + index / (hangul_v_count * hangul_t_count));
        try out.append(gpa, hangul_v + (index % (hangul_v_count * hangul_t_count)) / hangul_t_count);
        if (index % hangul_t_count != 0) try out.append(gpa, hangul_t + index % hangul_t_count);
        return;
    }
    const mapping = decomposition(cp) orelse {
        if (!ignored(cp)) try out.append(gpa, cp);
        return;
    };
    try decompose(out, gpa, mapping[0]);
    if (mapping[1] != 0) try decompose(out, gpa, mapping[1]);
}

pub fn isAscii(bytes: []const u8) bool {
    for (bytes) |byte| if (byte >= 0x80) return false;
    return true;
}

const raw_byte_base: u21 = 0x110000;

pub fn keyAlloc(gpa: std.mem.Allocator, bytes: []const u8) error{OutOfMemory}![]u8 {
    var cps: std.ArrayList(u21) = .empty;
    defer cps.deinit(gpa);
    try cps.ensureTotalCapacity(gpa, bytes.len);
    var index: usize = 0;
    while (index < bytes.len) {
        const lead = bytes[index];
        if (lead < 0x80) {
            try cps.append(gpa, lead);
            index += 1;
            continue;
        }
        const len = std.unicode.utf8ByteSequenceLength(lead) catch 0;
        const cp: ?u21 = if (len == 0 or index + len > bytes.len) null else std.unicode.utf8Decode(bytes[index..][0..len]) catch null;
        if (cp) |valid| {
            if (valid < 0x80) try cps.append(gpa, valid) else try decompose(&cps, gpa, valid);
            index += len;
        } else {
            try cps.append(gpa, raw_byte_base + lead);
            index += 1;
        }
    }
    orderMarkRuns(cps.items);
    var folded: std.ArrayList(u21) = .empty;
    defer folded.deinit(gpa);
    try folded.ensureTotalCapacity(gpa, cps.items.len);
    for (cps.items) |cp| {
        if (cp < 0x80 or cp >= raw_byte_base) {
            try folded.append(gpa, cp);
            continue;
        }
        const case_folded = caseFold(cp);
        for (case_folded.cps[0..case_folded.len]) |folded_cp| try decompose(&folded, gpa, folded_cp);
    }
    const kept = sortMarkRuns(folded.items);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.ensureTotalCapacity(gpa, bytes.len);
    for (folded.items[0..kept]) |cp| {
        if (cp >= raw_byte_base) {
            try out.append(gpa, @intCast(cp - raw_byte_base));
            continue;
        }
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &buf) catch unreachable;
        try out.appendSlice(gpa, buf[0..n]);
    }
    return out.toOwnedSlice(gpa);
}

const dot_above: u21 = 0x0307;
const ypogegrammeni: u21 = 0x0345;

fn markOrder(_: void, a: u21, b: u21) bool {
    if (a == ypogegrammeni or b == ypogegrammeni) return b == ypogegrammeni and a != ypogegrammeni;
    return a < b;
}

fn orderMarkRuns(cps: []u21) void {
    var start: usize = 0;
    while (start < cps.len) {
        if (!isMark(cps[start])) {
            start += 1;
            continue;
        }
        var end = start;
        while (end < cps.len and isMark(cps[end])) end += 1;
        std.mem.sort(u21, cps[start..end], {}, markOrder);
        start = end;
    }
}

fn sortMarkRuns(cps: []u21) usize {
    var write: usize = 0;
    var read: usize = 0;
    while (read < cps.len) {
        if (!isMark(cps[read])) {
            cps[write] = cps[read];
            write += 1;
            read += 1;
            continue;
        }
        var end = read;
        while (end < cps.len and isMark(cps[end])) end += 1;
        std.mem.sort(u21, cps[read..end], {}, std.sort.asc(u21));
        const after_i = write > 0 and (cps[write - 1] == 'i' or cps[write - 1] == 'I');
        for (cps[read..end]) |mark| {
            if (after_i and mark == dot_above) continue;
            cps[write] = mark;
            write += 1;
        }
        read = end;
    }
    return write;
}

pub fn namesMayMatch(a: []const u8, b: []const u8) bool {
    var sfa = std.heap.stackFallback(1024, std.heap.page_allocator);
    const gpa = sfa.get();
    const left = keyAlloc(gpa, a) catch return true;
    defer gpa.free(left);
    const right = keyAlloc(gpa, b) catch return true;
    defer gpa.free(right);
    return std.ascii.eqlIgnoreCase(left, right);
}

const testing = std.testing;

fn expectSame(a: []const u8, b: []const u8) !void {
    testing.expect(namesMayMatch(a, b)) catch |err| {
        std.debug.print("expected the same name: {s} / {s}\n", .{ a, b });
        return err;
    };
}

fn expectDistinct(a: []const u8, b: []const u8) !void {
    testing.expect(!namesMayMatch(a, b)) catch |err| {
        std.debug.print("expected distinct names: {s} / {s}\n", .{ a, b });
        return err;
    };
}

test "names a case-insensitive, normalization-insensitive volume treats as one compare equal" {
    try expectSame(".pro\u{FB01}le", ".profile");
    try expectSame("\u{212A}it", "kit");
    try expectSame("stra\u{DF}e", "STRASSE");
    try expectSame("caf\u{E9}", "CAFE\u{301}");
    try expectSame("\u{304C}", "\u{304B}\u{3099}");
    try expectSame("\u{AC00}", "\u{1100}\u{1161}");
    try expectSame("\u{D55C}", "\u{1112}\u{1161}\u{11AB}");
    try expectSame("\u{414}\u{43E}\u{43A}\u{443}\u{43C}\u{435}\u{43D}\u{442}", "\u{434}\u{43E}\u{43A}\u{443}\u{43C}\u{435}\u{43D}\u{442}");
    try expectSame("\u{F900}", "\u{8C48}");
    try expectSame("\u{3A3}\u{39F}\u{3A6}\u{399}\u{391}", "\u{3C3}\u{3BF}\u{3C6}\u{3B9}\u{3B1}");
    try expectSame("a\u{323}\u{301}", "a\u{301}\u{323}");
    try expectSame(".e\u{200C}nv", ".env");
    try expectSame("\u{FEFF}.git", ".git");
    try expectSame(".g\u{131}t", ".git");
    try expectSame(".G\u{130}T", ".git");
    try expectSame("\u{1FB3}\u{301}", "\u{1FB4}");
    try expectSame("\u{3B1}\u{345}\u{323}", "\u{3B1}\u{323}\u{345}");
    try expectSame("\u{1FC3}\u{301}", "\u{1FC4}");
    try expectSame("\u{1FF3}\u{342}", "\u{1FF7}");
}

test "names a volume keeps apart compare distinct, character by character" {
    try expectDistinct("\u{673A}\u{5BC6}", "\u{516C}\u{5F00}");
    try expectDistinct("\u{673A}\u{5BC6}", "\u{6587}\u{6863}");
    try expectDistinct("\u{516C}\u{5F00}", "\u{6587}\u{6863}");
    try expectDistinct("\u{434}\u{43E}\u{43A}", "\u{444}\u{430}\u{439}");
    try expectDistinct("\u{3B1}", "\u{3B2}");
    try expectDistinct("\u{304B}", "\u{304C}");
    try expectDistinct("cafe", "caf\u{E9}");
    try expectDistinct(".env", ".env\u{301}");
    try expectDistinct("secret", "s\u{E9}cret");
    try expectDistinct("\u{FF41}", "a");
    try expectDistinct("a\xffb", "a\xfeb");
}

test "the fold tables were generated from one Unicode version" {
    try testing.expectEqualStrings("16.0.0", table.unicode_version);
}

fn tableDigest(text: []const u8, out: *[std.crypto.hash.sha2.Sha256.digest_length * 2]u8) !void {
    const digest_line = "pub const content_sha256 = \"";
    const start = std.mem.indexOf(u8, text, "\n" ++ digest_line) orelse return error.TestUnexpectedResult;
    const end = std.mem.indexOfScalarPos(u8, text, start + 1, '\n') orelse return error.TestUnexpectedResult;
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update(text[0..start]);
    hasher.update(text[end..]);
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    hasher.final(&digest);
    out.* = std.fmt.bytesToHex(digest, .lower);
}

test "the fold table bytes match the SHA-256 its generator recorded" {
    var hex: [std.crypto.hash.sha2.Sha256.digest_length * 2]u8 = undefined;
    try tableDigest(@embedFile("path_fold_table.zig"), &hex);
    try testing.expectEqualStrings(table.content_sha256, &hex);
}

test "a changed byte anywhere in the fold table no longer matches its recorded SHA-256" {
    const original = @embedFile("path_fold_table.zig");
    const copy = try testing.allocator.dupe(u8, original);
    defer testing.allocator.free(copy);
    const decompositions_at = std.mem.indexOf(u8, copy, "0x00C0") orelse return error.TestUnexpectedResult;
    copy[decompositions_at + 5] = '1';
    var hex: [std.crypto.hash.sha2.Sha256.digest_length * 2]u8 = undefined;
    try tableDigest(copy, &hex);
    try testing.expect(!std.mem.eql(u8, table.content_sha256, &hex));
}
