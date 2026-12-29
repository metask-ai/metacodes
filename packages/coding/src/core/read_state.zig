//! 全局 readFileState 表：记录"模型已读过哪些文件"，为 Write/Edit 的 must-read-first
//! 校验提供依据。对齐 TS 原版 readFileState 语义。
//!
//! 设计要点：
//! - **单线程**：当前 Zig agent 是单线程跑 REPL + tool，hashmap 不加锁；未来如加并发需重审。
//! - **key = realpath**：避免同一文件 `./foo` / `foo` / 绝对路径 的条目重复。
//!   一期简化：不做 realpath，直接 dupe 原始传入的 path。Write/Edit 也用原始 path 查询，
//!   所以相对/绝对混用会漏命中——约定工具层总传绝对路径（main.zig 已有 cwd 解析）。
//! - **数据字段**：{mtime_ns, byte_size, read_at_ns}。
//!   staleness 校验 = 当前磁盘 mtime_ns != 记录中 mtime_ns。
//! - **生命周期**：挂在 App 上；session 退出时整体 deinit。
//!
//! API：
//!   var rs = ReadState.init(allocator);
//!   defer rs.deinit();
//!   try rs.record(path, file_fd_or_stat);  // Read 成功后调用
//!   const meta = rs.get(path);             // Write/Edit 查询

const std = @import("std");
const tt = @import("metacodes-base").tools.test_tmp; // 测试 fixture 唯一路径(并发隔离)
const pfs = @import("platform").fs;
const sync = @import("platform").sync;
const builtin = @import("builtin");
const util_time = @import("metacodes-base").util.time;

pub const Entry = struct {
    mtime_ns: i128,
    byte_size: u64,
    read_at_ns: i128,
    /// 读取时的内容哈希(Wyhash)。staleness 双判用:mtime 变但 content_hash 不变 → 不算 stale
    /// (对齐 cc FileEdit:云同步/杀软改 mtime 但内容没变时放行)。0 = 未记录(向后兼容)。
    content_hash: u64 = 0,
    /// 本 session 是否已对该文件展示过 CodeMap/FindSymbol 提示(Read 弱提示去重频控用)。
    /// record 覆盖时保留(不因再次 Read 重置),确保同一文件一个 session 只提一次。
    hinted: bool = false,
    seen: Seen = .whole,
    identity: ?[24]u8 = null,

    fn sameContent(self: Entry, mtime_ns: i128, byte_size: u64, content_hash: u64) bool {
        if (self.byte_size != byte_size) return false;
        if (content_hash != 0 and self.content_hash != 0) return self.content_hash == content_hash;
        return content_hash == self.content_hash and self.mtime_ns == mtime_ns;
    }
};

pub const LineSpan = struct {
    first: u64,
    end: u64,
};

pub const Seen = union(enum) {
    whole,
    lines: LineSet,
};

pub const LineSet = struct {
    pub const capacity = 8;

    total: ?u64,
    spans: [capacity]LineSpan = undefined,
    len: u8 = 0,

    pub fn items(self: *const LineSet) []const LineSpan {
        return self.spans[0..self.len];
    }

    fn add(self: *LineSet, span: LineSpan) void {
        if (span.end <= span.first) return;
        var merged = span;
        var kept: [capacity + 1]LineSpan = undefined;
        var count: usize = 0;
        for (self.items()) |existing| {
            if (existing.end < merged.first or merged.end < existing.first) {
                kept[count] = existing;
                count += 1;
            } else {
                merged = .{ .first = @min(existing.first, merged.first), .end = @max(existing.end, merged.end) };
            }
        }
        kept[count] = merged;
        count += 1;
        std.mem.sort(LineSpan, kept[0..count], {}, struct {
            fn lt(_: void, a: LineSpan, b: LineSpan) bool {
                return a.first < b.first;
            }
        }.lt);
        if (count > capacity) {
            var smallest: usize = 0;
            for (kept[0..count], 0..) |candidate, i| {
                if (candidate.end - candidate.first < kept[smallest].end - kept[smallest].first) smallest = i;
            }
            std.mem.copyForwards(LineSpan, kept[smallest .. count - 1], kept[smallest + 1 .. count]);
            count -= 1;
        }
        @memcpy(self.spans[0..count], kept[0..count]);
        self.len = @intCast(count);
    }

    fn coversAll(self: *const LineSet) bool {
        const total = self.total orelse return false;
        if (total == 0) return true;
        return self.len == 1 and self.spans[0].first <= 1 and self.spans[0].end > total;
    }

    pub fn firstUnread(self: *const LineSet) u64 {
        if (self.len == 0 or self.spans[0].first > 1) return 1;
        return self.spans[0].end;
    }

    pub fn writeUnread(self: *const LineSet, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        var next: u64 = 1;
        var listed: usize = 0;
        for (self.items()) |span| {
            if (span.first > next) {
                try writeGap(writer, &listed, next, span.first - 1);
            }
            next = @max(next, span.end);
        }
        if (self.total) |total| {
            if (next <= total) try writeGap(writer, &listed, next, total);
        } else {
            if (listed > 0) try writer.writeAll(", ");
            try writer.print("lines {d} and after", .{next});
        }
    }

    fn writeGap(writer: *std.Io.Writer, listed: *usize, first: u64, last: u64) std.Io.Writer.Error!void {
        if (listed.* > 0) try writer.writeAll(", ");
        if (first == last) try writer.print("line {d}", .{first}) else try writer.print("lines {d}-{d}", .{ first, last });
        listed.* += 1;
    }
};

pub const ReadState = struct {
    allocator: std.mem.Allocator,
    // path (owned, heap) → Entry
    map: std.StringHashMap(Entry),
    identities: std.AutoHashMap([24]u8, []const u8),
    /// 并发工具执行(批1)下,Read 在其它线程也会 record。record/get 持锁。
    mutex: sync.Mutex = .{},

    pub fn init(allocator: std.mem.Allocator) ReadState {
        return .{
            .allocator = allocator,
            .map = std.StringHashMap(Entry).init(allocator),
            .identities = std.AutoHashMap([24]u8, []const u8).init(allocator),
            .mutex = .{},
        };
    }

    pub fn deinit(self: *ReadState) void {
        self.identities.deinit();
        var it = self.map.keyIterator();
        while (it.next()) |k| self.allocator.free(k.*);
        self.map.deinit();
    }

    fn lock(self: *ReadState) void {
        _ = self.mutex.lock();
    }
    fn unlock(self: *ReadState) void {
        _ = self.mutex.unlock();
    }

    /// Read 成功后调用:记录 mtime/size/content_hash/read_at。path 会被 dupe 到内部存储。
    /// content_hash 传 0 表示不记(向后兼容旧调用)。重复调用同 path 覆盖旧条目。线程安全。
    pub fn record(self: *ReadState, path: []const u8, mtime_ns: i128, byte_size: u64) !void {
        return self.recordHashed(path, mtime_ns, byte_size, 0);
    }

    pub fn recordHashed(self: *ReadState, path: []const u8, mtime_ns: i128, byte_size: u64, content_hash: u64) !void {
        const identity = fileIdentityKey(path);
        self.lock();
        defer self.unlock();
        var key_buf: KeyBuf = .{};
        defer key_buf.deinit(self.allocator);
        const norm_path = key_buf.normalize(self.allocator, path, builtin.os.tag == .windows);
        const key = self.lookupKeyLocked(norm_path, identity) orelse norm_path;
        try self.put(key, mtime_ns, byte_size, content_hash, .whole, identity);
    }

    pub fn recordLines(self: *ReadState, path: []const u8, mtime_ns: i128, byte_size: u64, content_hash: u64, span: LineSpan, total: ?u64) !void {
        const identity = fileIdentityKey(path);
        self.lock();
        defer self.unlock();
        var key_buf: KeyBuf = .{};
        defer key_buf.deinit(self.allocator);
        const norm_path = key_buf.normalize(self.allocator, path, builtin.os.tag == .windows);
        const key = self.lookupKeyLocked(norm_path, identity) orelse norm_path;
        const previous = self.map.get(key);
        var set: LineSet = .{ .total = total };
        if (previous) |prev| if (prev.sameContent(mtime_ns, byte_size, content_hash)) switch (prev.seen) {
            .whole => return self.put(key, mtime_ns, byte_size, content_hash, .whole, identity),
            .lines => |lines| {
                set = lines;
                if (total != null) set.total = total;
            },
        };
        set.add(span);
        try self.put(key, mtime_ns, byte_size, content_hash, if (set.coversAll()) .whole else .{ .lines = set }, identity);
    }

    pub fn recordEdited(self: *ReadState, path: []const u8, mtime_ns: i128, byte_size: u64, content_hash: u64) !void {
        const identity = fileIdentityKey(path);
        self.lock();
        defer self.unlock();
        var key_buf: KeyBuf = .{};
        defer key_buf.deinit(self.allocator);
        const norm_path = key_buf.normalize(self.allocator, path, builtin.os.tag == .windows);
        const key = self.lookupKeyLocked(norm_path, identity) orelse norm_path;
        const partly = if (self.map.get(key)) |prev| prev.seen == .lines else false;
        try self.put(key, mtime_ns, byte_size, content_hash, if (partly) .{ .lines = .{ .total = null } } else .whole, identity);
    }

    fn unbindIdentityLocked(self: *ReadState, maybe_id: ?[24]u8, restored_key: ?[24]u8, owned_key: []const u8) void {
        const old_id = maybe_id orelse return;
        const changed = if (restored_key) |rk| !std.mem.eql(u8, &old_id, &rk) else true;
        if (!changed) return;
        if (self.identities.get(old_id)) |mapped| {
            if (std.mem.eql(u8, mapped, owned_key)) {
                _ = self.identities.remove(old_id);
            }
        }
    }

    pub fn restoreAfterRollback(
        self: *ReadState,
        path: []const u8,
        before_identity: ?pfs.FileIdentity,
        mtime_ns: i128,
        byte_size: u64,
        content_hash: u64,
        restored_identity: ?pfs.FileIdentity,
    ) !void {
        const before_key: ?[24]u8 = if (before_identity) |id| encodeIdentity(id) else null;
        const restored_key: ?[24]u8 = if (restored_identity) |id| encodeIdentity(id) else null;
        self.lock();
        defer self.unlock();
        var key_buf: KeyBuf = .{};
        defer key_buf.deinit(self.allocator);
        const norm_path = key_buf.normalize(self.allocator, path, builtin.os.tag == .windows);
        const existing_key = self.lookupKeyLocked(norm_path, before_key) orelse
            (if (before_key == null) if (restored_key) |rk| self.identities.get(rk) else null else null) orelse
            return;
        const map_entry = self.map.getEntry(existing_key) orelse return;
        const owned_key = map_entry.key_ptr.*;
        const entry = map_entry.value_ptr;
        if (restored_key) |new_id| {
            try self.identities.put(new_id, owned_key);
        }
        self.unbindIdentityLocked(entry.identity, restored_key, owned_key);
        self.unbindIdentityLocked(before_key, restored_key, owned_key);
        entry.mtime_ns = mtime_ns;
        entry.byte_size = byte_size;
        entry.content_hash = content_hash;
        entry.identity = restored_key;
    }

    fn put(self: *ReadState, path: []const u8, mtime_ns: i128, byte_size: u64, content_hash: u64, seen: Seen, identity: ?[24]u8) !void {
        const gop = try self.map.getOrPut(path);
        const prev_hinted = if (gop.found_existing) gop.value_ptr.hinted else false;
        const prev_identity = if (gop.found_existing) gop.value_ptr.identity else null;
        if (!gop.found_existing) {
            const owned = self.allocator.dupe(u8, path) catch |err| {
                self.map.removeByPtr(gop.key_ptr);
                return err;
            };
            gop.key_ptr.* = owned;
        }
        if (prev_identity) |old_id| {
            const changed = identity == null or !std.mem.eql(u8, &old_id, &identity.?);
            if (changed) {
                if (self.identities.get(old_id)) |mapped| {
                    if (std.mem.eql(u8, mapped, gop.key_ptr.*)) {
                        _ = self.identities.remove(old_id);
                    }
                }
            }
        }
        gop.value_ptr.* = .{
            .mtime_ns = mtime_ns,
            .byte_size = byte_size,
            .read_at_ns = util_time.nowNs(),
            .content_hash = content_hash,
            .hinted = prev_hinted,
            .seen = seen,
            .identity = identity,
        };
        if (identity) |new_id| {
            try self.identities.put(new_id, gop.key_ptr.*);
        }
    }

    fn lookupKeyLocked(self: *const ReadState, path: []const u8, identity: ?[24]u8) ?[]const u8 {
        if (identity) |id| {
            if (self.identities.get(id)) |key| return key;
        }
        return self.map.getKey(path);
    }

    /// 标记该文件本 session 已展示过提示。文件必须已 record(Read 成功后才提示)。
    /// 未找到条目时静默忽略(理论不会发生:提示总在 record 之后)。线程安全。
    pub fn markHinted(self: *ReadState, path: []const u8) void {
        const identity = fileIdentityKey(path);
        self.lock();
        defer self.unlock();
        var key_buf: KeyBuf = .{};
        defer key_buf.deinit(self.allocator);
        const norm_path = key_buf.normalize(self.allocator, path, builtin.os.tag == .windows);
        const key = self.lookupKeyLocked(norm_path, identity) orelse return;
        if (self.map.getPtr(key)) |e| e.hinted = true;
    }

    /// 该文件本 session 是否已展示过提示。未读过 → false。线程安全。
    pub fn wasHinted(self: *ReadState, path: []const u8) bool {
        const identity = fileIdentityKey(path);
        self.lock();
        defer self.unlock();
        var key_buf: KeyBuf = .{};
        defer key_buf.deinit(self.allocator);
        const norm_path = key_buf.normalize(self.allocator, path, builtin.os.tag == .windows);
        const key = self.lookupKeyLocked(norm_path, identity) orelse return false;
        if (self.map.get(key)) |e| return e.hinted;
        return false;
    }

    /// 查询记录;返回 null 表示未读过。线程安全。
    pub fn get(self: *ReadState, path: []const u8) ?Entry {
        const identity = fileIdentityKey(path);
        self.lock();
        defer self.unlock();
        var key_buf: KeyBuf = .{};
        defer key_buf.deinit(self.allocator);
        const norm_path = key_buf.normalize(self.allocator, path, builtin.os.tag == .windows);
        const key = self.lookupKeyLocked(norm_path, identity) orelse return null;
        return self.map.get(key);
    }

    /// 清空（测试或 session 重置用）。
    pub fn clearAll(self: *ReadState) void {
        self.lock();
        defer self.unlock();
        self.identities.clearRetainingCapacity();
        var it = self.map.keyIterator();
        while (it.next()) |k| self.allocator.free(k.*);
        self.map.clearRetainingCapacity();
    }
};

fn encodeIdentity(id: pfs.FileIdentity) [24]u8 {
    var key: [24]u8 = undefined;
    std.mem.writeInt(u64, key[0..8], id.volume, .little);
    @memcpy(key[8..24], &id.id);
    return key;
}

const KeyBuf = struct {
    stack: [512]u8 = undefined,
    heap: ?[]u8 = null,

    fn deinit(self: *KeyBuf, allocator: std.mem.Allocator) void {
        if (self.heap) |buf| allocator.free(buf);
    }

    fn normalize(self: *KeyBuf, allocator: std.mem.Allocator, path: []const u8, win: bool) []const u8 {
        const stripped = stripVerbatimDrive(path, win);
        if (!needsKeyNorm(stripped, win)) return stripped;
        const dst: []u8 = if (stripped.len <= self.stack.len)
            self.stack[0..stripped.len]
        else blk: {
            const buf = allocator.alloc(u8, stripped.len) catch return stripped;
            self.heap = buf;
            break :blk buf;
        };
        return writeNormalizedKey(dst, stripped, win);
    }
};

fn isWinSep(c: u8) bool {
    return c == '\\' or c == '/';
}

fn stripVerbatimDrive(path: []const u8, win: bool) []const u8 {
    if (!win) return path;
    if (path.len >= 6 and isWinSep(path[0]) and isWinSep(path[1]) and path[2] == '?' and isWinSep(path[3])) {
        const rest = path[4..];
        if (rest.len >= 2 and std.ascii.isAlphabetic(rest[0]) and rest[1] == ':' and (rest.len == 2 or isWinSep(rest[2]))) {
            return rest;
        }
    }
    return path;
}

fn hasLowerDrive(path: []const u8) bool {
    return path.len >= 2 and path[0] >= 'a' and path[0] <= 'z' and path[1] == ':';
}

fn needsKeyNorm(path: []const u8, win: bool) bool {
    if (!win) return false;
    if (hasLowerDrive(path)) return true;
    return std.mem.indexOfScalar(u8, path, '\\') != null;
}

fn writeNormalizedKey(dst: []u8, src: []const u8, win: bool) []const u8 {
    for (src, dst) |c, *out| {
        out.* = if (win and c == '\\') '/' else c;
    }
    if (win and hasLowerDrive(dst)) {
        dst[0] = std.ascii.toUpper(dst[0]);
    }
    return dst;
}

fn fileIdentityKey(path: []const u8) ?[24]u8 {
    const fd = switch (pfs.openForReading(path) catch return null) {
        .file => |fd| fd,
        .special => return null,
    };
    defer _ = pfs.close(fd);
    const id = (pfs.regularFileIdentity(fd) catch return null) orelse return null;
    return encodeIdentity(id);
}

/// 计算文件内容的 Wyhash(staleness 双判用)。读失败返回 0。
pub fn hashFileContent(path: []const u8) u64 {
    const fd = switch (pfs.openForReading(path) catch return 0) {
        .file => |fd| fd,
        .special => return 0,
    };
    defer _ = pfs.close(fd);
    var h = std.hash.Wyhash.init(0);
    var buf: [16 * 1024]u8 = undefined;
    while (true) {
        const n = pfs.read(fd, &buf);
        if (n <= 0) break;
        h.update(buf[0..@intCast(n)]);
    }
    return h.final();
}

pub const StatInfo = struct { mtime_ns: i128, size: u64 };

pub fn statFd(fd: pfs.Fd) !StatInfo {
    const st = try pfs.statFd(fd);
    return .{ .mtime_ns = st.mtime_ns, .size = st.size };
}

pub fn statPath(path: []const u8) !StatInfo {
    const st = try pfs.statPath(path);
    return .{ .mtime_ns = st.mtime_ns, .size = st.size };
}

// nowNs 已下沉到 util/time.zig

// ============================================================================
// 测试
// ============================================================================

test "record and get" {
    const a = std.testing.allocator;
    var rs = ReadState.init(a);
    defer rs.deinit();

    try std.testing.expect(rs.get("/tmp/foo") == null);
    try rs.record("/tmp/foo", 12345, 42);
    const e = rs.get("/tmp/foo").?;
    try std.testing.expect(e.mtime_ns == 12345);
    try std.testing.expect(e.byte_size == 42);
    try std.testing.expect(e.read_at_ns > 0);
}

test "record overwrites" {
    const a = std.testing.allocator;
    var rs = ReadState.init(a);
    defer rs.deinit();

    try rs.record("/tmp/bar", 100, 10);
    try rs.record("/tmp/bar", 200, 20);
    const e = rs.get("/tmp/bar").?;
    try std.testing.expect(e.mtime_ns == 200);
    try std.testing.expect(e.byte_size == 20);
}

test "clearAll" {
    const a = std.testing.allocator;
    var rs = ReadState.init(a);
    defer rs.deinit();

    try rs.record("/tmp/a", 1, 1);
    try rs.record("/tmp/b", 2, 2);
    rs.clearAll();
    try std.testing.expect(rs.get("/tmp/a") == null);
    try std.testing.expect(rs.get("/tmp/b") == null);
}

test "statPath real file" {
    var path_buf: [512]u8 = undefined;
    const path = tt.path(&path_buf, "readstate-stat-test.txt");
    const fd = pfs.open(path.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o644));
    defer pfs.unlinkPath(path.ptr) catch {};
    _ = pfs.write(fd, "hello");
    _ = pfs.close(fd);

    const s = try statPath(path);
    try std.testing.expect(s.size == 5);
    try std.testing.expect(s.mtime_ns > 0);
}

test "hinted 标记:markHinted/wasHinted + record 覆盖时保留" {
    var rs = ReadState.init(std.testing.allocator);
    defer rs.deinit();
    try rs.record("/x/foo.zig", 100, 10);
    try std.testing.expect(!rs.wasHinted("/x/foo.zig"));
    rs.markHinted("/x/foo.zig");
    try std.testing.expect(rs.wasHinted("/x/foo.zig"));
    // 再次 record 同文件(模拟再读)→ hinted 不被重置
    try rs.record("/x/foo.zig", 200, 20);
    try std.testing.expect(rs.wasHinted("/x/foo.zig"));
    // 未读过的文件 → false
    try std.testing.expect(!rs.wasHinted("/x/never.zig"));
}

test "recordLines joins Reads of one content and becomes whole once they cover every line" {
    var rs = ReadState.init(std.testing.allocator);
    defer rs.deinit();
    try rs.recordLines("/w/f.txt", 10, 100, 7, .{ .first = 2001, .end = 3001 }, 3000);
    try rs.recordLines("/w/f.txt", 10, 100, 7, .{ .first = 1, .end = 1001 }, 3000);
    const partial = rs.get("/w/f.txt").?.seen.lines;
    try std.testing.expectEqual(@as(u64, 1001), partial.firstUnread());
    var buf: [128]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try partial.writeUnread(&w);
    try std.testing.expectEqualStrings("lines 1001-2000", w.buffered());
    try rs.recordLines("/w/f.txt", 10, 100, 7, .{ .first = 900, .end = 2100 }, 3000);
    try std.testing.expect(rs.get("/w/f.txt").?.seen == .whole);

    try rs.recordLines("/w/f.txt", 11, 120, 8, .{ .first = 1, .end = 5 }, 3000);
    try std.testing.expect(rs.get("/w/f.txt").?.seen == .lines);
    try rs.recordEdited("/w/f.txt", 12, 130, 9);
    const edited = rs.get("/w/f.txt").?.seen.lines;
    try std.testing.expectEqual(@as(u8, 0), edited.len);
    try rs.recordHashed("/w/f.txt", 13, 130, 10);
    try std.testing.expect(rs.get("/w/f.txt").?.seen == .whole);
    try rs.recordLines("/w/f.txt", 13, 130, 10, .{ .first = 1, .end = 5 }, 3000);
    try std.testing.expect(rs.get("/w/f.txt").?.seen == .whole);
    try rs.recordEdited("/w/g.txt", 1, 1, 1);
    try std.testing.expect(rs.get("/w/g.txt").?.seen == .whole);
}

test "a line set that runs out of room forgets its smallest span, so it never claims a line it did not see" {
    var set: LineSet = .{ .total = 100 };
    var first: u64 = 1;
    while (first < 40) : (first += 4) set.add(.{ .first = first, .end = first + 2 });
    try std.testing.expectEqual(@as(u8, LineSet.capacity), set.len);
    for (set.items()) |span| try std.testing.expectEqual(@as(u64, 2), span.end - span.first);
    set.add(.{ .first = 50, .end = 60 });
    try std.testing.expectEqual(@as(u8, LineSet.capacity), set.len);
    try std.testing.expectEqual(@as(u64, 50), set.items()[set.len - 1].first);
}

fn writeTestFile(path: [:0]const u8, bytes: []const u8) !void {
    const fd = pfs.open(path.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o644));
    if (fd < 0) return error.TestUnexpectedResult;
    defer _ = pfs.close(fd);
    const written = pfs.write(fd, bytes);
    if (written != @as(isize, @intCast(bytes.len))) return error.TestUnexpectedResult;
}

fn sameFilePath(a: [:0]const u8, b: [:0]const u8) bool {
    const id_a = fileIdentityKey(a) orelse return false;
    const id_b = fileIdentityKey(b) orelse return false;
    return std.mem.eql(u8, &id_a, &id_b);
}

test "same file with different case matches only when the filesystem says it is the same file" {
    var lower_buf: [512]u8 = undefined;
    var upper_buf: [512]u8 = undefined;
    const lower = tt.path(&lower_buf, "readstate-case-notes.txt");
    const upper = tt.path(&upper_buf, "READSTATE-CASE-NOTES.TXT");
    try writeTestFile(lower, "hello");
    defer pfs.unlinkPath(lower.ptr) catch {};

    var rs = ReadState.init(std.testing.allocator);
    defer rs.deinit();
    const st = try statPath(lower);
    try rs.recordHashed(lower, st.mtime_ns, st.size, 42);

    if (sameFilePath(lower, upper)) {
        const entry = rs.get(upper) orelse return error.TestExpectedEqual;
        try std.testing.expectEqual(st.mtime_ns, entry.mtime_ns);
        try std.testing.expectEqual(@as(u64, 42), entry.content_hash);
    } else {
        try writeTestFile(upper, "other");
        defer pfs.unlinkPath(upper.ptr) catch {};
        try std.testing.expect(rs.get(upper) == null);
    }
}

test "same file with NFC and NFD spelling matches only when the filesystem says it is the same file" {
    var nfc_buf: [512]u8 = undefined;
    var nfd_buf: [512]u8 = undefined;
    const nfc = tt.path(&nfc_buf, "readstate-caf\u{00e9}.txt");
    const nfd = tt.path(&nfd_buf, "readstate-cafe\u{0301}.txt");
    try writeTestFile(nfc, "coffee");
    defer pfs.unlinkPath(nfc.ptr) catch {};

    var rs = ReadState.init(std.testing.allocator);
    defer rs.deinit();
    const st = try statPath(nfc);
    try rs.recordHashed(nfc, st.mtime_ns, st.size, 7);

    if (sameFilePath(nfc, nfd)) {
        const entry = rs.get(nfd) orelse return error.TestExpectedEqual;
        try std.testing.expectEqual(@as(u64, 7), entry.content_hash);
    } else {
        try writeTestFile(nfd, "other");
        defer pfs.unlinkPath(nfd.ptr) catch {};
        try std.testing.expect(rs.get(nfd) == null);
    }
}

test "missing or replaced file does not match an unrelated read entry" {
    var a_buf: [512]u8 = undefined;
    var b_buf: [512]u8 = undefined;
    var missing_buf: [512]u8 = undefined;
    const path_a = tt.path(&a_buf, "readstate-distinct-a.txt");
    const path_b = tt.path(&b_buf, "readstate-distinct-b.txt");
    const missing = tt.path(&missing_buf, "readstate-missing.txt");
    try writeTestFile(path_a, "alpha");
    defer pfs.unlinkPath(path_a.ptr) catch {};
    try writeTestFile(path_b, "beta");
    defer pfs.unlinkPath(path_b.ptr) catch {};

    var rs = ReadState.init(std.testing.allocator);
    defer rs.deinit();
    const st_a = try statPath(path_a);
    try rs.recordHashed(path_a, st_a.mtime_ns, st_a.size, 1);

    try std.testing.expect(rs.get(path_b) == null);
    try std.testing.expect(rs.get(missing) == null);
}

test "recordHashed and recordEdited reuse one entry across case aliases" {
    var lower_buf: [512]u8 = undefined;
    var upper_buf: [512]u8 = undefined;
    const lower = tt.path(&lower_buf, "readstate-alias-notes.txt");
    const upper = tt.path(&upper_buf, "READSTATE-ALIAS-NOTES.TXT");
    try writeTestFile(lower, "v1");
    defer pfs.unlinkPath(lower.ptr) catch {};
    if (!sameFilePath(lower, upper)) return error.SkipZigTest;

    var rs = ReadState.init(std.testing.allocator);
    defer rs.deinit();
    const st1 = try statPath(lower);
    try rs.recordHashed(lower, st1.mtime_ns, st1.size, 11);
    rs.markHinted(lower);
    try rs.recordHashed(upper, st1.mtime_ns, st1.size, 11);
    try std.testing.expectEqual(@as(usize, 1), rs.map.count());
    try std.testing.expect(rs.wasHinted(lower));
    try std.testing.expect(rs.wasHinted(upper));

    try writeTestFile(upper, "v2-updated");
    const st2 = try statPath(upper);
    try rs.recordEdited(upper, st2.mtime_ns, st2.size, 22);
    try std.testing.expectEqual(@as(usize, 1), rs.map.count());
    try std.testing.expectEqual(@as(u64, 22), rs.get(lower).?.content_hash);
    try std.testing.expectEqual(@as(u64, 22), rs.get(upper).?.content_hash);

    try writeTestFile(lower, "v3-again");
    const st3 = try statPath(lower);
    try rs.recordEdited(lower, st3.mtime_ns, st3.size, 33);
    try std.testing.expectEqual(@as(usize, 1), rs.map.count());
    try std.testing.expectEqual(@as(u64, 33), rs.get(upper).?.content_hash);
    try std.testing.expectEqual(@as(u64, 33), rs.get(lower).?.content_hash);
    try std.testing.expect(rs.wasHinted(lower));
}

fn readFileIdentity(path: [:0]const u8) ?pfs.FileIdentity {
    const fd = switch (pfs.openForReading(path) catch return null) {
        .file => |fd| fd,
        .special => return null,
    };
    defer _ = pfs.close(fd);
    return (pfs.regularFileIdentity(fd) catch return null) orelse return null;
}

test "restoreAfterRollback ignores unread files and preserves partial spans across identity change" {
    var lower_buf: [512]u8 = undefined;
    var upper_buf: [512]u8 = undefined;
    const lower = tt.path(&lower_buf, "readstate-rollback-notes.txt");
    const upper = tt.path(&upper_buf, "READSTATE-ROLLBACK-NOTES.TXT");
    try writeTestFile(lower, "l1\nl2\nl3\nl4\nl5\n");
    defer pfs.unlinkPath(lower.ptr) catch {};

    var rs = ReadState.init(std.testing.allocator);
    defer rs.deinit();

    const id_before = readFileIdentity(lower);
    const st_before = try statPath(lower);
    try rs.restoreAfterRollback(lower, id_before, st_before.mtime_ns, st_before.size, 111, id_before);
    try std.testing.expectEqual(@as(usize, 0), rs.map.count());
    try std.testing.expectEqual(@as(usize, 0), rs.identities.count());

    try rs.recordLines(lower, st_before.mtime_ns, st_before.size, 111, .{ .first = 1, .end = 3 }, 5);
    rs.markHinted(lower);

    try pfs.unlinkPath(lower.ptr);
    try writeTestFile(lower, "l1\nl2\nl3\nl4\nl5\n");
    const id_after = readFileIdentity(lower);
    const st_after = try statPath(lower);
    const restore_path = if (sameFilePath(lower, upper)) upper else lower;
    try rs.restoreAfterRollback(restore_path, id_before, st_after.mtime_ns, st_after.size, 111, id_after);

    try std.testing.expectEqual(@as(usize, 1), rs.map.count());
    if (id_after != null) {
        try std.testing.expectEqual(@as(usize, 1), rs.identities.count());
    }
    const entry = rs.get(restore_path) orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(st_after.mtime_ns, entry.mtime_ns);
    try std.testing.expectEqual(st_after.size, entry.byte_size);
    try std.testing.expectEqual(@as(u64, 111), entry.content_hash);
    try std.testing.expect(entry.hinted);
    switch (entry.seen) {
        .whole => return error.TestExpectedEqual,
        .lines => |lines| {
            try std.testing.expectEqual(@as(?u64, 5), lines.total);
            try std.testing.expectEqual(@as(u8, 1), lines.len);
            try std.testing.expectEqual(@as(u64, 1), lines.items()[0].first);
            try std.testing.expectEqual(@as(u64, 3), lines.items()[0].end);
        },
    }
}

test "live file identity wins over stale path key after delete and replacement" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "target.txt", .data = "old-1\nold-2\n" });
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    const target = try std.fs.path.joinZ(a, &.{ root, "target.txt" });
    defer a.free(target);
    const upper = try std.fs.path.joinZ(a, &.{ root, "TARGET.TXT" });
    defer a.free(upper);

    var alias_owned: ?[:0]u8 = null;
    defer if (alias_owned) |p| a.free(p);
    const alias: [:0]const u8 = if (sameFilePath(target, upper)) upper else blk: {
        if (builtin.os.tag == .windows) return error.SkipZigTest;
        tmp.dir.symLink(std.testing.io, "target.txt", "alias.txt", .{}) catch return error.SkipZigTest;
        const link = try std.fs.path.joinZ(a, &.{ root, "alias.txt" });
        alias_owned = link;
        break :blk link;
    };

    var rs = ReadState.init(a);
    defer rs.deinit();
    const st1 = try statPath(alias);
    try rs.recordHashed(alias, st1.mtime_ns, st1.size, 11);

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "replacement.txt", .data = "new-1\nnew-2\nnew-3\n" });
    try tmp.dir.deleteFile(std.testing.io, "target.txt");
    try tmp.dir.rename("replacement.txt", tmp.dir, "target.txt", std.testing.io);
    const st2 = try statPath(target);
    try rs.recordLines(target, st2.mtime_ns, st2.size, 22, .{ .first = 1, .end = 2 }, 3);

    const via_alias = rs.get(alias) orelse return error.TestExpectedEqual;
    try std.testing.expect(via_alias.seen == .lines);
    try std.testing.expectEqual(@as(u64, 22), via_alias.content_hash);
    try std.testing.expectEqual(st2.size, via_alias.byte_size);

    try rs.recordEdited(alias, st2.mtime_ns, st2.size, 33);
    const updated_target = rs.get(target) orelse return error.TestExpectedEqual;
    try std.testing.expect(updated_target.seen == .lines);
    try std.testing.expectEqual(@as(u64, 33), updated_target.content_hash);
}

test "windows key normalization folds separators, drive case, and verbatim drive prefix" {
    const a = std.testing.allocator;
    const cases = [_]struct { input: []const u8, expected: []const u8 }{
        .{ .input = "D:\\a\\metacodes\\foo.txt", .expected = "D:/a/metacodes/foo.txt" },
        .{ .input = "d:\\a\\metacodes\\foo.txt", .expected = "D:/a/metacodes/foo.txt" },
        .{ .input = "d:/a/metacodes/foo.txt", .expected = "D:/a/metacodes/foo.txt" },
        .{ .input = "\\\\?\\D:\\a\\metacodes\\foo.txt", .expected = "D:/a/metacodes/foo.txt" },
        .{ .input = "//?/d:/a/metacodes/foo.txt", .expected = "D:/a/metacodes/foo.txt" },
        .{ .input = "D:/a/metacodes/foo.txt", .expected = "D:/a/metacodes/foo.txt" },
        .{ .input = "\\\\?\\UNC\\srv\\share\\a.txt", .expected = "//?/UNC/srv/share/a.txt" },
        .{ .input = "\\\\?\\Volume{0a1b}\\a.txt", .expected = "//?/Volume{0a1b}/a.txt" },
    };
    for (cases) |c| {
        var kb: KeyBuf = .{};
        defer kb.deinit(a);
        try std.testing.expectEqualStrings(c.expected, kb.normalize(a, c.input, true));
    }

    var posix_kb: KeyBuf = .{};
    defer posix_kb.deinit(a);
    try std.testing.expectEqualStrings("\\\\?\\d:\\a\\foo.txt", posix_kb.normalize(a, "\\\\?\\d:\\a\\foo.txt", false));

    const long_win = try std.fmt.allocPrint(a, "\\\\?\\d:\\{s}\\foo.txt", .{"x" ** 600});
    defer a.free(long_win);
    const long_want = try std.fmt.allocPrint(a, "D:/{s}/foo.txt", .{"x" ** 600});
    defer a.free(long_want);
    var long_kb: KeyBuf = .{};
    defer long_kb.deinit(a);
    try std.testing.expectEqualStrings(long_want, long_kb.normalize(a, long_win, true));

    if (builtin.os.tag == .windows) {
        var rs = ReadState.init(a);
        defer rs.deinit();
        try rs.recordHashed("D:/nonexistent/readstate-win-key-test/foo.txt", 100, 10, 77);
        for ([_][]const u8{
            "D:\\nonexistent\\readstate-win-key-test\\foo.txt",
            "d:\\nonexistent\\readstate-win-key-test\\foo.txt",
            "d:/nonexistent/readstate-win-key-test/foo.txt",
            "\\\\?\\D:\\nonexistent\\readstate-win-key-test\\foo.txt",
        }) |variant| {
            const entry = rs.get(variant) orelse return error.TestExpectedEqual;
            try std.testing.expectEqual(@as(u64, 77), entry.content_hash);
        }
        try rs.recordLines("d:\\nonexistent\\readstate-win-key-test\\foo.txt", 200, 20, 88, .{ .first = 1, .end = 2 }, 5);
        try std.testing.expectEqual(@as(usize, 1), rs.map.count());
        const updated = rs.get("D:\\nonexistent\\readstate-win-key-test\\foo.txt") orelse return error.TestExpectedEqual;
        try std.testing.expect(updated.seen == .lines);
        try std.testing.expectEqual(@as(u64, 88), updated.content_hash);
    }
}
