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
    /// 并发工具执行(批1)下,Read 在其它线程也会 record。record/get 持锁。
    mutex: sync.Mutex = .{},

    pub fn init(allocator: std.mem.Allocator) ReadState {
        return .{
            .allocator = allocator,
            .map = std.StringHashMap(Entry).init(allocator),
            .mutex = .{},
        };
    }

    pub fn deinit(self: *ReadState) void {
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
        self.lock();
        defer self.unlock();
        const gop = try self.map.getOrPut(path);
        // 保留已有的 hinted(再次 Read 同文件不应重置"提示过"标记)。
        const prev_hinted = if (gop.found_existing) gop.value_ptr.hinted else false;
        if (!gop.found_existing) {
            // 分配一份 owned key；getOrPut 的 key_ptr 此时还指向传入的临时 slice
            const owned = try self.allocator.dupe(u8, path);
            gop.key_ptr.* = owned;
        }
        gop.value_ptr.* = .{
            .mtime_ns = mtime_ns,
            .byte_size = byte_size,
            .read_at_ns = util_time.nowNs(),
            .content_hash = content_hash,
            .hinted = prev_hinted,
        };
    }

    pub fn recordLines(self: *ReadState, path: []const u8, mtime_ns: i128, byte_size: u64, content_hash: u64, span: LineSpan, total: ?u64) !void {
        self.lock();
        defer self.unlock();
        const previous = self.map.get(path);
        var set: LineSet = .{ .total = total };
        if (previous) |prev| if (prev.sameContent(mtime_ns, byte_size, content_hash)) switch (prev.seen) {
            .whole => return self.put(path, mtime_ns, byte_size, content_hash, .whole),
            .lines => |lines| {
                set = lines;
                if (total != null) set.total = total;
            },
        };
        set.add(span);
        try self.put(path, mtime_ns, byte_size, content_hash, if (set.coversAll()) .whole else .{ .lines = set });
    }

    pub fn recordEdited(self: *ReadState, path: []const u8, mtime_ns: i128, byte_size: u64, content_hash: u64) !void {
        self.lock();
        defer self.unlock();
        const partly = if (self.map.get(path)) |prev| prev.seen == .lines else false;
        try self.put(path, mtime_ns, byte_size, content_hash, if (partly) .{ .lines = .{ .total = null } } else .whole);
    }

    fn put(self: *ReadState, path: []const u8, mtime_ns: i128, byte_size: u64, content_hash: u64, seen: Seen) !void {
        const gop = try self.map.getOrPut(path);
        const prev_hinted = if (gop.found_existing) gop.value_ptr.hinted else false;
        if (!gop.found_existing) {
            const owned = self.allocator.dupe(u8, path) catch |err| {
                self.map.removeByPtr(gop.key_ptr);
                return err;
            };
            gop.key_ptr.* = owned;
        }
        gop.value_ptr.* = .{
            .mtime_ns = mtime_ns,
            .byte_size = byte_size,
            .read_at_ns = util_time.nowNs(),
            .content_hash = content_hash,
            .hinted = prev_hinted,
            .seen = seen,
        };
    }

    /// 标记该文件本 session 已展示过提示。文件必须已 record(Read 成功后才提示)。
    /// 未找到条目时静默忽略(理论不会发生:提示总在 record 之后)。线程安全。
    pub fn markHinted(self: *ReadState, path: []const u8) void {
        self.lock();
        defer self.unlock();
        if (self.map.getPtr(path)) |e| e.hinted = true;
    }

    /// 该文件本 session 是否已展示过提示。未读过 → false。线程安全。
    pub fn wasHinted(self: *ReadState, path: []const u8) bool {
        self.lock();
        defer self.unlock();
        if (self.map.get(path)) |e| return e.hinted;
        return false;
    }

    /// 查询记录;返回 null 表示未读过。线程安全。
    pub fn get(self: *ReadState, path: []const u8) ?Entry {
        self.lock();
        defer self.unlock();
        return self.map.get(path);
    }

    /// 清空（测试或 session 重置用）。
    pub fn clearAll(self: *ReadState) void {
        self.lock();
        defer self.unlock();
        var it = self.map.keyIterator();
        while (it.next()) |k| self.allocator.free(k.*);
        self.map.clearRetainingCapacity();
    }
};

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
