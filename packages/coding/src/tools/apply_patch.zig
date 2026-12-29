//! ApplyPatch 工具(P1.1):接收 codex 风格的 patch 信封,批量对多文件做新增/删除/修改/重命名。
//!
//! **格式**(codex 自定义信封,非标准 unified diff——无行号,靠 `@@` 上下文 + 前后行模糊定位,对
//! 模型更鲁棒。对齐 OpenAI/codex 模型训练的 apply_patch 格式):
//! ```
//! *** Begin Patch
//! *** Add File: hello.txt
//! +Hello world
//! *** Update File: src/app.py
//! *** Move to: src/main.py
//! @@ def greet():
//! -print("Hi")
//! +print("Hello")
//! *** Delete File: obsolete.txt
//! *** End Patch
//! ```
//! 四种操作:Add File(每行 `+`)/ Delete File / Update File(`@@` 上下文 + `-`/`+`/` ` 行)/
//! Update+Move to(重命名 + 可选修改)。一个 Update 可含多个 `@@` chunk。
//!
//! **定位**:`seek`(4 级降级:精确 → 忽略行尾空白 → 忽略首尾空白 → Unicode 标点/空格归一化)。
//! **应用两阶段**:
//!   - **phase 1(校验,事务性)**:内存里算出所有文件最终内容 + 校验所有 context/old_lines 定位得到、
//!     Add 目标不存在、Delete/Update 目标存在、所有路径过权限门。**任一失败 → 整批零落盘**。这是相对
//!     codex(非事务)的真价值:解析/定位/权限错误绝不留半成品。
//!
//! **已知差距(未实现,登记非沉默)**:① codex `*** Environment ID:` 行(远程执行用)——遇到会报
//! InvalidHunkHeader;② heredoc lenient 包裹(`apply_patch <<'EOF'`)——invocation 层特性,JSON `patch`
//! 字段场景 N/A;③ 与 codex 的**故意语义分歧**:codex Add File 撞已存在文件会覆盖、失败后留部分改动,
//! 本实现 Add 撞已存在→报错、phase-1 失败→零落盘(更安全)。见 doc/E2E gap matrix。
//!
//! **复用**:path 归一化 / read_state 刷新 / patch.zig 的 gitDiff 生成。

const std = @import("std");
const pfs = @import("platform").fs;
const filesystem = @import("../sandbox/filesystem.zig");
const common = @import("metacodes-guard").tools.common;
const path_mod = @import("metacodes-base").util.path;
const util_json = @import("metacodes-base").util.json;
const read_state = @import("../core/read_state.zig");
const ToolContext = @import("context.zig").ToolContext;

const MAX_PATCH_FILE_SIZE: u64 = 1 << 30; // 1 GiB,与 Edit 一致

// ── 格式常量 ────────────────────────────────────────────────────────────────
const BEGIN_MARKER = "*** Begin Patch";
const END_MARKER = "*** End Patch";
const ADD_MARKER = "*** Add File: ";
const DELETE_MARKER = "*** Delete File: ";
const UPDATE_MARKER = "*** Update File: ";
const MOVE_MARKER = "*** Move to: ";
const EOF_MARKER = "*** End of File";
const CTX_MARKER = "@@ ";
const CTX_MARKER_EMPTY = "@@";

// ── 数据结构 ────────────────────────────────────────────────────────────────
const Chunk = struct {
    change_context: ?[]const u8 = null,
    old_lines: std.ArrayList([]const u8) = .empty,
    new_lines: std.ArrayList([]const u8) = .empty,
    new_line_old_index: std.ArrayList(?usize) = .empty,
    is_end_of_file: bool = false,

    fn appendContext(self: *Chunk, arena: std.mem.Allocator, line: []const u8) !void {
        try self.new_line_old_index.append(arena, self.old_lines.items.len);
        try self.old_lines.append(arena, line);
        try self.new_lines.append(arena, line);
    }

    fn appendAdded(self: *Chunk, arena: std.mem.Allocator, line: []const u8) !void {
        try self.new_line_old_index.append(arena, null);
        try self.new_lines.append(arena, line);
    }
};

const Hunk = union(enum) {
    add_file: struct { path: []const u8, contents: []const u8 },
    delete_file: struct { path: []const u8 },
    update_file: struct { path: []const u8, move_path: ?[]const u8, chunks: std.ArrayList(Chunk) },
};

pub const ParseError = error{
    MissingBeginMarker,
    MissingEndMarker,
    InvalidHunkHeader,
    EmptyUpdateHunk,
    UnexpectedLineInUpdateHunk,
    EmptyPatch,
    OutOfMemory,
};

// ============================================================================
// Parser:逐行状态机(全量输入版,非流式;结果等价 codex streaming_parser)
// ============================================================================

const ParseState = enum { not_started, started, add_file, delete_file, update_file, ended };

const Parser = struct {
    arena: std.mem.Allocator,
    hunks: std.ArrayList(Hunk) = .empty,
    state: ParseState = .not_started,

    fn parse(arena: std.mem.Allocator, patch_text: []const u8) ParseError!std.ArrayList(Hunk) {
        var p = Parser{ .arena = arena };
        // 剥首尾空白后按行切(每行去掉尾随 \r)。
        const trimmed = std.mem.trim(u8, patch_text, " \t\r\n");
        var lines = std.ArrayList([]const u8).empty;
        {
            var it = std.mem.splitScalar(u8, trimmed, '\n');
            while (it.next()) |ln| try lines.append(arena, std.mem.trimEnd(u8, ln, "\r"));
        }
        if (lines.items.len == 0) return error.EmptyPatch;

        for (lines.items) |line| {
            try p.processLine(line);
            if (p.state == .ended) break;
        }
        if (p.state == .not_started) return error.MissingBeginMarker;
        if (p.state != .ended) {
            // 允许无显式 End Patch 结尾(lenient):只要开过 patch 且末尾 hunk 合法即可。
            try p.finishOpenUpdate();
            if (p.state == .started) return error.EmptyPatch;
        }
        return p.hunks;
    }

    fn curUpdate(self: *Parser) *Hunk {
        return &self.hunks.items[self.hunks.items.len - 1];
    }

    /// Update hunk 收尾校验:非空 + 至少一个有效 chunk。
    fn finishOpenUpdate(self: *Parser) ParseError!void {
        if (self.state != .update_file) return;
        const h = self.curUpdate();
        if (h.update_file.chunks.items.len == 0) return error.EmptyUpdateHunk;
        for (h.update_file.chunks.items) |c| {
            if (c.old_lines.items.len == 0 and c.new_lines.items.len == 0) return error.EmptyUpdateHunk;
        }
    }

    fn processLine(self: *Parser, line: []const u8) ParseError!void {
        const trimmed = std.mem.trim(u8, line, " \t");
        switch (self.state) {
            .not_started => {
                if (std.mem.eql(u8, trimmed, BEGIN_MARKER)) {
                    self.state = .started;
                } else return error.MissingBeginMarker;
            },
            .started, .add_file, .delete_file, .update_file => {
                // 先看是否是新 hunk 头 / End Patch(会切换状态)。
                if (std.mem.eql(u8, trimmed, END_MARKER)) {
                    try self.finishOpenUpdate();
                    self.state = .ended;
                    return;
                }
                if (try self.tryHunkHeader(trimmed)) return;
                // 非头行:按当前状态消费内容行。
                switch (self.state) {
                    .add_file => try self.consumeAddLine(line),
                    .update_file => try self.consumeUpdateLine(line),
                    .delete_file => return error.UnexpectedLineInUpdateHunk, // delete 后不该有内容
                    .started => return error.InvalidHunkHeader, // Begin 后必须先来 hunk 头
                    else => unreachable,
                }
            },
            .ended => {}, // End Patch 之后忽略
        }
    }

    /// 尝试把 trimmed 当作 hunk 头解析。是 → 建新 hunk 并切状态,返 true;否则 false。
    fn tryHunkHeader(self: *Parser, trimmed: []const u8) ParseError!bool {
        if (std.mem.startsWith(u8, trimmed, ADD_MARKER)) {
            try self.finishOpenUpdate();
            const path = std.mem.trim(u8, trimmed[ADD_MARKER.len..], " \t");
            try self.hunks.append(self.arena, .{ .add_file = .{ .path = path, .contents = "" } });
            self.state = .add_file;
            return true;
        }
        if (std.mem.startsWith(u8, trimmed, DELETE_MARKER)) {
            try self.finishOpenUpdate();
            const path = std.mem.trim(u8, trimmed[DELETE_MARKER.len..], " \t");
            try self.hunks.append(self.arena, .{ .delete_file = .{ .path = path } });
            self.state = .delete_file;
            return true;
        }
        if (std.mem.startsWith(u8, trimmed, UPDATE_MARKER)) {
            try self.finishOpenUpdate();
            const path = std.mem.trim(u8, trimmed[UPDATE_MARKER.len..], " \t");
            try self.hunks.append(self.arena, .{ .update_file = .{ .path = path, .move_path = null, .chunks = .empty } });
            self.state = .update_file;
            return true;
        }
        return false;
    }

    fn consumeAddLine(self: *Parser, line: []const u8) ParseError!void {
        const h = self.curUpdate();
        if (line.len == 0 or line[0] != '+') return error.UnexpectedLineInUpdateHunk;
        // 追加 line[1..] + '\n' 到 contents(累积到 arena buffer)。
        const prev = h.add_file.contents;
        const add = line[1..];
        const buf = try self.arena.alloc(u8, prev.len + add.len + 1);
        @memcpy(buf[0..prev.len], prev);
        @memcpy(buf[prev.len .. prev.len + add.len], add);
        buf[buf.len - 1] = '\n';
        h.add_file.contents = buf;
    }

    fn consumeUpdateLine(self: *Parser, line: []const u8) ParseError!void {
        const h = self.curUpdate();
        const uf = &h.update_file;
        const trimmed_end = std.mem.trimEnd(u8, line, " \t");

        // Move to:(必须在任何 chunk 之前)。
        if (uf.chunks.items.len == 0 and uf.move_path == null and std.mem.startsWith(u8, std.mem.trim(u8, line, " \t"), MOVE_MARKER)) {
            const t = std.mem.trim(u8, line, " \t");
            uf.move_path = std.mem.trim(u8, t[MOVE_MARKER.len..], " \t");
            return;
        }
        // @@ 上下文头 → 新 chunk。
        if (std.mem.eql(u8, trimmed_end, CTX_MARKER_EMPTY)) {
            try uf.chunks.append(self.arena, .{});
            return;
        }
        if (std.mem.startsWith(u8, trimmed_end, CTX_MARKER)) {
            try uf.chunks.append(self.arena, .{ .change_context = std.mem.trim(u8, trimmed_end[CTX_MARKER.len..], " \t") });
            return;
        }
        // *** End of File 标记。
        if (std.mem.eql(u8, std.mem.trim(u8, line, " \t"), EOF_MARKER)) {
            if (uf.chunks.items.len > 0) uf.chunks.items[uf.chunks.items.len - 1].is_end_of_file = true;
            return;
        }
        // 内容行:` `(context)/`+`(add)/`-`(del)/空行(空 context)。无当前 chunk 则隐式建一个。
        if (uf.chunks.items.len == 0) try uf.chunks.append(self.arena, .{});
        const chunk = &uf.chunks.items[uf.chunks.items.len - 1];
        if (line.len == 0) {
            try chunk.appendContext(self.arena, "");
            return;
        }
        switch (line[0]) {
            ' ' => try chunk.appendContext(self.arena, line[1..]),
            '+' => try chunk.appendAdded(self.arena, line[1..]),
            '-' => try chunk.old_lines.append(self.arena, line[1..]),
            else => return error.UnexpectedLineInUpdateHunk,
        }
    }
};

// ============================================================================
// Seek:context/old_lines 在文件行数组里的模糊定位(4 级降级,移植 seek_sequence.rs)
// ============================================================================

/// 从 start 起在 lines 里找 pattern 序列首次出现的下标。eof=true 时从末尾对齐开始搜。
/// 4 级降级:精确 → 忽略行尾空白 → 忽略首尾空白 → Unicode 标点/空格归一化后 trim。找不到 null。
fn seek(arena: std.mem.Allocator, lines: []const []const u8, pattern: []const []const u8, start: usize, eof: bool) ?usize {
    if (pattern.len == 0) return start;
    if (pattern.len > lines.len) return null;
    const begin = if (eof and lines.len >= pattern.len) lines.len - pattern.len else start;

    // Level 1: 精确。
    if (seekWith(lines, pattern, begin, eqExact, arena)) |i| return i;
    // Level 2: 忽略行尾空白。
    if (seekWith(lines, pattern, begin, eqRstrip, arena)) |i| return i;
    // Level 3: 忽略首尾空白。
    if (seekWith(lines, pattern, begin, eqTrim, arena)) |i| return i;
    // Level 4: Unicode 归一化 + trim。
    if (seekWith(lines, pattern, begin, eqUnicode, arena)) |i| return i;
    return null;
}

const EqFn = *const fn (a: []const u8, b: []const u8, arena: std.mem.Allocator) bool;

fn seekWith(lines: []const []const u8, pattern: []const []const u8, begin: usize, eqf: EqFn, arena: std.mem.Allocator) ?usize {
    if (pattern.len > lines.len) return null;
    var i = begin;
    const last = lines.len - pattern.len;
    while (i <= last) : (i += 1) {
        var all = true;
        for (pattern, 0..) |pl, j| {
            if (!eqf(lines[i + j], pl, arena)) {
                all = false;
                break;
            }
        }
        if (all) return i;
    }
    return null;
}

fn eqExact(a: []const u8, b: []const u8, _: std.mem.Allocator) bool {
    return std.mem.eql(u8, a, b);
}
fn eqRstrip(a: []const u8, b: []const u8, _: std.mem.Allocator) bool {
    return std.mem.eql(u8, std.mem.trimEnd(u8, a, " \t"), std.mem.trimEnd(u8, b, " \t"));
}
fn eqTrim(a: []const u8, b: []const u8, _: std.mem.Allocator) bool {
    return std.mem.eql(u8, std.mem.trim(u8, a, " \t"), std.mem.trim(u8, b, " \t"));
}
fn eqUnicode(a: []const u8, b: []const u8, arena: std.mem.Allocator) bool {
    const na = normalizeUnicode(arena, a) catch return false;
    const nb = normalizeUnicode(arena, b) catch return false;
    return std.mem.eql(u8, std.mem.trim(u8, na, " \t"), std.mem.trim(u8, nb, " \t"));
}

/// Unicode 标点/空格归一化:各种破折号→`-`、花引号→`'`/`"`、奇异空格→普通空格。让 ASCII patch
/// 匹配含排版字符的源码(移植 seek_sequence.rs 的归一化表)。返回 arena owned。
fn normalizeUnicode(arena: std.mem.Allocator, s: []const u8) ![]u8 {
    var out = std.ArrayList(u8).empty;
    const view = std.unicode.Utf8View.init(s) catch {
        // 非法 UTF-8:原样返回(不归一化)。
        return arena.dupe(u8, s);
    };
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| {
        const repl: ?u8 = switch (cp) {
            0x2010, 0x2011, 0x2012, 0x2013, 0x2014, 0x2015, 0x2212 => '-', // 各类破折号/减号
            0x2018, 0x2019, 0x201B, 0x2032 => '\'', // 花单引号/prime
            0x201C, 0x201D, 0x201F, 0x2033 => '"', // 花双引号
            0x00A0, 0x2007, 0x202F, 0x2005, 0x2009, 0x200A, 0x2002, 0x2003 => ' ', // 各类空格
            else => null,
        };
        if (repl) |r| {
            try out.append(arena, r);
        } else {
            var buf: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(cp, &buf) catch 0;
            try out.appendSlice(arena, buf[0..n]);
        }
    }
    return out.toOwnedSlice(arena);
}

// ============================================================================
// Applier:算出每个 Update 文件的新内容(纯内存,不落盘)
// ============================================================================

const ApplyError = error{
    ContextNotFound,
    OldLinesNotFound,
    OutOfMemory,
};

const UTF8_BOM = "\xEF\xBB\xBF";

const Line = struct {
    text: []const u8,
    ending: []const u8,
};

fn splitLines(arena: std.mem.Allocator, body: []const u8) error{OutOfMemory}!std.ArrayList(Line) {
    var lines = std.ArrayList(Line).empty;
    var pos: usize = 0;
    while (pos < body.len) {
        const nl = std.mem.indexOfScalarPos(u8, body, pos, '\n') orelse {
            try lines.append(arena, .{ .text = body[pos..], .ending = "" });
            break;
        };
        if (nl > pos and body[nl - 1] == '\r') {
            try lines.append(arena, .{ .text = body[pos .. nl - 1], .ending = "\r\n" });
        } else {
            try lines.append(arena, .{ .text = body[pos..nl], .ending = "\n" });
        }
        pos = nl + 1;
    }
    return lines;
}

fn detectFileEnding(lines: []const Line) []const u8 {
    var crlf_count: usize = 0;
    var lf_count: usize = 0;
    var first: ?[]const u8 = null;
    for (lines) |ln| {
        if (ln.ending.len == 0) continue;
        if (first == null) first = ln.ending;
        if (std.mem.eql(u8, ln.ending, "\r\n")) {
            crlf_count += 1;
        } else {
            lf_count += 1;
        }
    }
    if (crlf_count > lf_count) return "\r\n";
    if (lf_count > crlf_count) return "\n";
    return first orelse "\n";
}

fn chunkAddedEnding(
    lines: []const Line,
    idx: usize,
    pattern_len: usize,
    new_old_indices: []const ?usize,
    file_ending: []const u8,
) []const u8 {
    for (0..pattern_len) |k| {
        const line_ending = lines[idx + k].ending;
        if (line_ending.len == 0) continue;
        var kept = false;
        for (new_old_indices) |oi| {
            if (oi != null and oi.? == k) {
                kept = true;
                break;
            }
        }
        if (!kept) return line_ending;
    }
    for (0..pattern_len) |k| {
        if (lines[idx + k].ending.len > 0) return lines[idx + k].ending;
    }
    if (idx > 0 and lines[idx - 1].ending.len > 0) return lines[idx - 1].ending;
    if (idx + pattern_len < lines.len and lines[idx + pattern_len].ending.len > 0) return lines[idx + pattern_len].ending;
    return file_ending;
}

fn seekWithOptionalBom(
    arena: std.mem.Allocator,
    line_texts: []const []const u8,
    pattern: []const []const u8,
    start: usize,
    eof: bool,
    has_bom: bool,
) error{OutOfMemory}!?usize {
    if (seek(arena, line_texts, pattern, start, eof)) |idx| return idx;
    if (has_bom and start == 0 and pattern.len > 0 and std.mem.startsWith(u8, pattern[0], UTF8_BOM)) {
        const stripped = try arena.dupe([]const u8, pattern);
        stripped[0] = pattern[0][UTF8_BOM.len..];
        if (seek(arena, line_texts, stripped, 0, eof)) |idx| {
            if (idx == 0) return idx;
        }
    }
    return null;
}

fn deriveNewContents(arena: std.mem.Allocator, original: []const u8, chunks: []const Chunk, path: []const u8, detail: *?[]const u8) ApplyError![]u8 {
    const has_bom = std.mem.startsWith(u8, original, UTF8_BOM);
    const body = if (has_bom) original[UTF8_BOM.len..] else original;
    const lines = try splitLines(arena, body);
    const had_trailing_nl = lines.items.len > 0 and lines.items[lines.items.len - 1].ending.len > 0;
    const preserve_no_trailing_nl = lines.items.len > 0 and !had_trailing_nl;
    const file_ending = detectFileEnding(lines.items);

    const line_texts = try arena.alloc([]const u8, lines.items.len);
    for (lines.items, line_texts) |ln, *text| text.* = ln.text;

    const Replacement = struct { start: usize, old_len: usize, new_lines: []const Line, order: usize };
    var repls = std.ArrayList(Replacement).empty;
    var order_ctr: usize = 0;

    var line_index: usize = 0;
    for (chunks) |chunk| {
        // change_context 先定位并前移 index(仅影响 old_lines 匹配起点;纯新增仍 append 到 EOF)。
        if (chunk.change_context) |ctx_str| {
            const pat = [_][]const u8{ctx_str};
            const idx = (try seekWithOptionalBom(arena, line_texts, &pat, line_index, false, has_bom)) orelse {
                detail.* = std.fmt.allocPrint(arena, "Failed to find context '{s}' in {s}", .{ ctx_str, path }) catch null;
                return error.ContextNotFound;
            };
            line_index = idx + 1;
        }
        if (chunk.old_lines.items.len == 0) {
            const added_ending = if (lines.items.len > 0 and lines.items[lines.items.len - 1].ending.len > 0)
                lines.items[lines.items.len - 1].ending
            else
                file_ending;
            const added = try arena.alloc(Line, chunk.new_lines.items.len);
            for (chunk.new_lines.items, added) |patch_line, *line| {
                line.* = .{ .text = patch_line, .ending = added_ending };
            }
            try repls.append(arena, .{ .start = lines.items.len, .old_len = 0, .new_lines = added, .order = order_ctr });
            order_ctr += 1;
            continue;
        }
        var pattern = chunk.old_lines.items;
        var new_slice = chunk.new_lines.items;
        var found = try seekWithOptionalBom(arena, line_texts, pattern, line_index, chunk.is_end_of_file, has_bom);
        if (found == null and pattern.len > 0 and pattern[pattern.len - 1].len == 0) {
            pattern = pattern[0 .. pattern.len - 1];
            if (new_slice.len > 0 and new_slice[new_slice.len - 1].len == 0) new_slice = new_slice[0 .. new_slice.len - 1];
            found = try seekWithOptionalBom(arena, line_texts, pattern, line_index, chunk.is_end_of_file, has_bom);
        }
        const idx = found orelse {
            detail.* = std.fmt.allocPrint(arena, "Failed to find expected lines in {s}", .{path}) catch null;
            return error.OldLinesNotFound;
        };
        const old_indices = chunk.new_line_old_index.items[0..new_slice.len];
        const added_ending = chunkAddedEnding(lines.items, idx, pattern.len, old_indices, file_ending);
        const kept = try arena.alloc(Line, new_slice.len);
        for (new_slice, old_indices, kept, 0..) |patch_line, old_index, *line, j| {
            if (old_index) |k| {
                if (k < pattern.len) {
                    line.* = lines.items[idx + k];
                    continue;
                }
            }
            const text = if (has_bom and idx == 0 and j == 0 and std.mem.startsWith(u8, patch_line, UTF8_BOM))
                patch_line[UTF8_BOM.len..]
            else
                patch_line;
            line.* = .{ .text = text, .ending = added_ending };
        }
        try repls.append(arena, .{ .start = idx, .old_len = pattern.len, .new_lines = kept, .order = order_ctr });
        order_ctr += 1;
        line_index = idx + pattern.len;
    }

    // 按 (start 升, order 升) 排序,再**逆序**应用 replaceRange。
    // - 不同 start:逆序(高 start 先应用)保证前面的编辑不移位后面未应用的索引。
    // - 相同 start(多个 EOF 纯新增):order 升序 + 逆序遍历 → 在同一位置依次前插,最终恢复
    //   原始 order 顺序(o2 先插、o1 插其前、o0 插最前 → [o0,o1,o2]),不颠倒。
    std.mem.sort(Replacement, repls.items, {}, struct {
        fn lt(_: void, a: Replacement, b: Replacement) bool {
            if (a.start != b.start) return a.start < b.start;
            return a.order < b.order;
        }
    }.lt);
    var result = std.ArrayList(Line).empty;
    try result.appendSlice(arena, lines.items);
    var k: usize = repls.items.len;
    while (k > 0) : (k -= 1) {
        const r = repls.items[k - 1];
        result.replaceRange(arena, r.start, r.old_len, r.new_lines) catch return error.OutOfMemory;
    }

    if (result.items.len == 0) return arena.dupe(u8, "");

    var buf = std.ArrayList(u8).empty;
    if (has_bom) try buf.appendSlice(arena, UTF8_BOM);
    for (result.items, 0..) |ln, i| {
        try buf.appendSlice(arena, ln.text);
        const is_last = i + 1 == result.items.len;
        if (is_last and preserve_no_trailing_nl) continue;
        try buf.appendSlice(arena, if (ln.ending.len > 0) ln.ending else file_ending);
    }
    return buf.toOwnedSlice(arena);
}

// ============================================================================
// execute:解析 → 事务性校验 → 落盘 → 结果 JSON
// ============================================================================

const PlannedWrite = struct {
    path: []const u8, // 归一化后的路径(arena owned;相对输入归一化后仍相对,靠 openat(AT.FDCWD) 兜底)
    old_content: []const u8, // 空 = 新建
    new_content: []const u8,
    kind: enum { add, update, delete, move, rename },
    move_from: ?[]const u8 = null, // move:原文件绝对路径(需删除)
    alias: ?[]const u8 = null,
    mode: ?u32 = null,
    replaces_unread: bool = false,
    /// phase 2 落盘时算出的本文件 gitDiff(arena owned)。同时喂稳定文件修改契约与结果 JSON,
    /// 避免同一份 LCS 算两遍。delete 无 diff。
    diff: ?[]const u8 = null,
    written: bool = false,
};

const PreRead = enum {
    unread,
    stale,
    partial,
    whole,
};

const Original = struct {
    path: []const u8,
    contents: ?[]const u8,
    mode: ?u32,
    link: bool,
    link_identity: ?pfs.PathStat = null,
    authorized_physical: ?[]const u8 = null,
    backup: ?[]const u8 = null,
    recovery_temp: ?[]const u8 = null,
    stashed: bool = false,
    landed: ?Landed = null,
    original_identity: ?pfs.FileIdentity = null,
    read_identity: ?pfs.FileIdentity = null,
    original_sha256: ?Digest = null,
    on_disk_name: ?[]const u8 = null,
    pre_read: PreRead = .unread,
};

const Sha256 = std.crypto.hash.sha2.Sha256;
const Digest = [Sha256.digest_length]u8;

const Landed = struct {
    identity: pfs.FileIdentity,
    size: u64,
    modified_ns: i128,
    sha256: Digest,

    fn matches(a: Landed, b: Landed) bool {
        return sameIdentity(a.identity, b.identity) and a.size == b.size and std.mem.eql(u8, &a.sha256, &b.sha256);
    }
};

const FailureNote = struct {
    path: []const u8,
    reason: []const u8,
    backup_path: ?[]const u8 = null,
    backup_failed: bool = false,
};

fn hashBytes(bytes: []const u8) Digest {
    var digest: Digest = undefined;
    Sha256.hash(bytes, &digest, .{});
    return digest;
}

fn hashFd(fd: pfs.Fd) ?Digest {
    if (pfs.lseek(fd, 0, .set) < 0) return null;
    var hasher = Sha256.init(.{});
    var buf: [65536]u8 = undefined;
    while (true) {
        const n = pfs.read(fd, &buf);
        if (n < 0) {
            if (comptime @import("builtin").os.tag != .windows) {
                if (pfs.lastErrnoIs(.INTR)) continue;
            }
            return null;
        }
        if (n == 0) break;
        hasher.update(buf[0..@intCast(n)]);
    }
    var digest: Digest = undefined;
    hasher.final(&digest);
    return digest;
}

fn sameIdentity(a: pfs.FileIdentity, b: pfs.FileIdentity) bool {
    return a.volume == b.volume and std.mem.eql(u8, &a.id, &b.id);
}

var fail_landing_index_for_test: ?usize = null;
var fail_recovery_index_for_test: ?usize = null;
var replace_created_for_test: ?struct { from: [:0]const u8, to: [:0]const u8 } = null;
var replacement_done_for_test = false;
var landing_failure_hook_for_test: ?*const fn () void = null;
var before_stash_hook_for_test: ?*const fn () void = null;
var fail_backup_cleanup_after_for_test: ?usize = null;
var parent_swap_for_test: ?struct { link_from: [:0]const u8, link_to: [:0]const u8, parent_from: [:0]const u8, parent_to: [:0]const u8 } = null;

fn testReplaceCreated() void {
    const replacement = replace_created_for_test orelse return;
    replacement_done_for_test = pfs.renameReplace(replacement.from.ptr, replacement.to.ptr) == 0;
}

fn testSwapLinkParent() void {
    const swap = parent_swap_for_test orelse return;
    replacement_done_for_test = pfs.renameReplace(swap.link_from.ptr, swap.link_to.ptr) == 0 and pfs.renameReplace(swap.parent_from.ptr, swap.parent_to.ptr) == 0;
}

fn setDetail(ctx: *const ToolContext, allocator: std.mem.Allocator, comptime fmt: []const u8, args: anytype) void {
    if (ctx.error_detail) |slot| {
        slot.* = std.fmt.allocPrint(allocator, fmt, args) catch null;
    }
}

pub fn execute(ctx: *const ToolContext, args: []const u8) anyerror![]u8 {
    const allocator = ctx.allocator;
    // patch 文本:支持 `patch` 或 `input` 字段(codex freeform 用整块;此处 JSON 包一层)。
    const patch_raw = common.extractJsonArg(args, "patch") orelse common.extractJsonArg(args, "input") orelse return error.MissingPatch;
    const patch_text = try util_json.unescapeString(patch_raw, allocator);
    defer allocator.free(patch_text);

    var arena_inst = std.heap.ArenaAllocator.init(allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    const hunks = Parser.parse(arena, patch_text) catch |err| {
        setDetail(ctx, allocator, "apply_patch parse error: {s}", .{@errorName(err)});
        return err;
    };
    if (hunks.items.len == 0) return error.EmptyPatch;

    // ── 事务 phase 1:算出所有计划写入 + 校验(全在内存,任一失败即整批放弃)──
    var plans = std.ArrayList(PlannedWrite).empty;
    var known: filesystem.Known = .{ .arena = arena };
    // phase 1 任一失败 = 整批零落盘。已经建好计划的那些文件确实"被拒了",消费者该看到,
    // 否则一次被权限挡下的 ApplyPatch 在文件修改契约上完全静默。
    // **已知边界**:触发失败的那个文件本身还没进 plans(解析/定位/存在性校验在 append 之前),
    // 它只出现在工具错误的 detail 里,不在这批 rejected 中——登记而非假装完整。
    var phase2_started = false;
    errdefer if (!phase2_started) {
        for (plans.items) |*pl| publishPlanChange(ctx, arena, pl, .rejected);
    };
    for (hunks.items) |h| {
        switch (h) {
            .add_file => |af| {
                const abs = try path_mod.normalizeChecked(arena, af.path, .{ .home = ctx.home_dir, .base_dir = ctx.cwd_abs, .resolve_relative = ctx.resolve_relative_paths });
                if (try livePlan(ctx, &known, plans.items, abs) != null or try isGone(ctx, &known, plans.items, abs)) return conflict(ctx, allocator, af.path);
                // Add File 撞已存在文件 → 报错(不静默 TRUNC 覆盖,那会把 diff 画成"新建"却毁掉旧文件)。
                if (targetExists(ctx, abs) catch |err| return refuseTarget(ctx, "add", af.path, err)) {
                    setDetail(ctx, allocator, "apply_patch: cannot add '{s}' (already exists)", .{af.path});
                    return error.AddFileExists;
                }
                try plans.append(arena, .{ .path = abs, .old_content = "", .new_content = af.contents, .kind = .add });
            },
            .delete_file => |df| {
                const abs = try path_mod.normalizeChecked(arena, df.path, .{ .home = ctx.home_dir, .base_dir = ctx.cwd_abs, .resolve_relative = ctx.resolve_relative_paths });
                if (try isGone(ctx, &known, plans.items, abs)) return conflict(ctx, allocator, df.path);
                const old = readFileArena(ctx, arena, abs) catch |err| return refuseTarget(ctx, "delete", df.path, err);
                try plans.append(arena, .{ .path = abs, .old_content = old, .new_content = "", .kind = .delete });
            },
            .update_file => |uf| {
                const abs = try path_mod.normalizeChecked(arena, uf.path, .{ .home = ctx.home_dir, .base_dir = ctx.cwd_abs, .resolve_relative = ctx.resolve_relative_paths });
                if (try isGone(ctx, &known, plans.items, abs)) return conflict(ctx, allocator, uf.path);
                const earlier = try livePlan(ctx, &known, plans.items, abs);
                if (earlier != null and uf.move_path != null) return conflict(ctx, allocator, uf.path);
                const original = if (earlier) |pl| pl.new_content else readFileArena(ctx, arena, abs) catch |err| return refuseTarget(ctx, "update", uf.path, err);
                var detail: ?[]const u8 = null;
                const new_content = deriveNewContents(arena, original, uf.chunks.items, uf.path, &detail) catch |err| {
                    if (detail) |d| setDetail(ctx, allocator, "{s}", .{d});
                    return err;
                };
                if (earlier) |pl| {
                    pl.new_content = new_content;
                } else if (uf.move_path) |mp| {
                    const dst = try path_mod.normalizeChecked(arena, mp, .{ .home = ctx.home_dir, .base_dir = ctx.cwd_abs, .resolve_relative = ctx.resolve_relative_paths });
                    if (try livePlan(ctx, &known, plans.items, dst) != null) return conflict(ctx, allocator, mp);
                    const relation = filesystem.moveRelation(ctx, &known, abs, dst) catch |err| {
                        if (filesystem.enabled(ctx)) return refuseTarget(ctx, "move onto", mp, err);
                        if (err != error.NotRegularFile) setDetail(ctx, allocator, "apply_patch: cannot tell whether '{s}' and '{s}' are the same file", .{ uf.path, mp });
                        return err;
                    };
                    switch (relation) {
                        .distinct, .other_name => try plans.append(arena, .{ .path = dst, .old_content = original, .new_content = new_content, .kind = .move, .move_from = abs, .mode = filesystem.permissionBits(ctx, abs), .replaces_unread = relation == .distinct and !try replaceable(ctx, dst) }),
                        .same_entry => try plans.append(arena, .{ .path = dst, .old_content = original, .new_content = new_content, .kind = .update, .alias = abs }),
                        .rename => try plans.append(arena, .{ .path = dst, .old_content = original, .new_content = new_content, .kind = .rename, .move_from = abs }),
                        .link_to_source => {
                            setDetail(ctx, allocator, "apply_patch: cannot move '{s}' to '{s}': the destination is a symbolic link to the source file, so the move would delete the file it points to. Nothing was changed.", .{ uf.path, mp });
                            return error.MoveTargetIsSource;
                        },
                    }
                } else {
                    try plans.append(arena, .{ .path = abs, .old_content = original, .new_content = new_content, .kind = .update });
                }
            },
        }
    }

    // ── 权限门:ApplyPatch 的 arg 是不透明 `patch`,path 级 deny 规则 / protected paths 用
    //    tool_name 或 file_path 都匹配不到 → 会绕过整套细粒度权限。补救:phase 2 前把每个计划
    //    路径当 Write 语义逐个喂回权限引擎,任一 deny 或 protected → 整批拒(对齐 Linus 要求)。
    //    批量的单次 tool 审批不覆盖 explicit deny/protected。
    const targets = (try plannedTargets(arena, ctx, args)) orelse return error.EmptyPatch;
    if (ctx.write_binding == .paths and !try filesystem.bindingCovers(ctx, ctx.write_binding, targets)) {
        @import("metacodes-base").util.log.warn("permission", "apply_patch binding does not cover every planned path", .{});
        setDetail(ctx, allocator, "apply_patch denied: a planned path is not among the paths checked for this call.", .{});
        return error.PermissionDenied;
    }
    const binding = if (ctx.write_binding == .paths) ctx.write_binding else try filesystem.bindTargets(ctx, targets, arena);
    var bound_ctx = ctx.*;
    bound_ctx.write_binding = binding;
    if (ctx.permission_ctx) |pctx| {
        const decision_mod = @import("metacodes-guard").permission.decision;
        const rule_spec = @import("metacodes-guard").permission.rule_spec;
        const saved = rule_spec.bound_paths;
        rule_spec.bound_paths = binding.boundPaths();
        defer rule_spec.bound_paths = saved;
        for (plans.items) |pl| {
            for ([_]?[]const u8{ pl.move_from, pl.alias, pl.path }) |touched| {
                const path = touched orelse continue;
                const roots: decision_mod.SessionRoots = .{ .sessions = pctx.sessions_root_abs, .state = pctx.state_root_abs };
                if (roots.protects(arena, path)) {
                    setDetail(ctx, allocator, "apply_patch denied: '{s}' is protected session metadata.", .{path});
                    return error.PermissionDenied;
                }
                switch (decision_mod.pathProtection(arena, path)) {
                    .unprotected => {},
                    .protected => {
                        setDetail(ctx, allocator, "apply_patch denied: '{s}' is a protected path — edit it individually with Edit/Write so it can be approved.", .{path});
                        return error.PermissionDenied;
                    },
                    .dangling_link => {
                        setDetail(ctx, allocator, "apply_patch denied: '{s}' is a symbolic link whose target does not exist.", .{path});
                        return error.PermissionDenied;
                    },
                }
            }
            for ([_]?[]const u8{ pl.move_from, pl.alias, pl.path }) |touched| {
                const path = touched orelse continue;
                const fp_args = try std.json.Stringify.valueAlloc(arena, .{ .file_path = path }, .{});
                if (@import("metacodes-guard").permission_root.checkPermission(pctx, "Write", fp_args) == .deny) {
                    setDetail(ctx, allocator, "apply_patch denied: writing '{s}' is blocked by a permission deny rule.", .{path});
                    return error.PermissionDenied;
                }
            }
        }
    }

    var fresh = try filesystem.bindTargets(ctx, targets, arena);
    defer fresh.deinit(arena);
    if (!binding.eql(fresh)) {
        setDetail(ctx, allocator, "apply_patch denied: a planned path changed after its permissions were checked.", .{});
        return error.PermissionDenied;
    }
    for (plans.items) |pl| if (pl.replaces_unread) {
        setDetail(ctx, allocator, "apply_patch: cannot move '{s}' to '{s}': the destination already exists and has not been read in full, so the move would replace lines you have not seen. Read all of it first if it should be replaced, or move to another name. Nothing was changed.", .{ pl.move_from.?, pl.path });
        return error.MoveTargetExists;
    };

    for (plans.items) |pl| try @import("comment_check.zig").checkFile(ctx, pl.path, pl.old_content, pl.new_content);
    const originals = try arena.alloc([2]?Original, plans.items.len);
    for (plans.items, 0..) |pl, i| {
        var target: Original = if (pl.kind == .add) .{ .path = pl.path, .contents = null, .mode = null, .link = false } else try captureOriginal(ctx, arena, pl.path, pl.kind == .rename);
        if (pl.kind != .add) target.pre_read = capturePreRead(ctx, pl.path, pl.alias, target);
        if (pl.kind == .delete and target.link) {
            target.backup = try linkBackupPath(arena, pl.path);
            if (binding == .paths) {
                const absolute = try filesystem.absolutePath(ctx, arena, pl.path);
                target.authorized_physical = (binding.find(absolute, false) orelse return error.PermissionDenied).physical orelse return error.PermissionDenied;
            }
        }
        if (target.contents == null and pl.kind != .delete) target.recovery_temp = try linkBackupPath(arena, pl.path);
        const source: ?Original = if (pl.move_from) |from| blk: {
            var captured = try captureOriginal(ctx, arena, from, pl.kind == .rename);
            captured.pre_read = capturePreRead(ctx, from, if (pl.kind == .rename) pl.path else null, captured);
            break :blk captured;
        } else null;
        originals[i] = .{ target, source };
    }
    const restored = try arena.alloc(bool, plans.items.len);
    var notes: std.ArrayList(FailureNote) = .empty;
    var recovery_ctx = ctx.*;
    recovery_ctx.write_binding = .none;
    recovery_ctx.error_detail = null;
    phase2_started = true;
    for (plans.items, 0..) |*pl, plan_index| {
        const landed: anyerror!void = if (@import("builtin").is_test and fail_landing_index_for_test == plan_index) blk: {
            if (landing_failure_hook_for_test) |hook| hook();
            break :blk error.WriteError;
        } else if (originals[plan_index][0].?.backup) |backup| blk: {
            _ = backup;
            break :blk stashLink(&bound_ctx, arena, &originals[plan_index][0].?);
        } else applyOnePlan(&bound_ctx, pl, if (pl.kind != .delete) &originals[plan_index][0].?.landed else null);
        if (landed) |_| {
            continue;
        } else |err| {
            for (0..plan_index + 1) |offset| {
                const index = plan_index - offset;
                restored[index] = restorePlan(&recovery_ctx, arena, plans.items[index], originals[index], index, &notes) catch false;
            }
            for (plans.items[0 .. plan_index + 1], 0..) |*attempted, i| {
                publishPlanChange(ctx, arena, attempted, if (restored[i]) .no_change else .partial);
            }
            for (plans.items[plan_index + 1 ..]) |*rest| publishPlanChange(ctx, arena, rest, .rejected);
            const failed_path = if (pl.written and pl.move_from != null) pl.move_from.? else pl.path;
            describeStop(ctx, arena, plans.items, plan_index, failed_path, err, restored, notes.items);
            return err;
        }
    }

    var cleaned_backups: usize = 0;
    for (originals) |pair| {
        const target = pair[0] orelse continue;
        if (!target.stashed) continue;
        const cleaned: anyerror!void = if (@import("builtin").is_test and fail_backup_cleanup_after_for_test == cleaned_backups)
            error.WriteError
        else if (sameLink(ctx, target, target.backup.?))
            deleteFile(&recovery_ctx, target.backup.?)
        else
            error.WriteError;
        if (cleaned) |_| {} else |err| {
            for (0..plans.items.len) |offset| {
                const index = plans.items.len - 1 - offset;
                restored[index] = restorePlan(&recovery_ctx, arena, plans.items[index], originals[index], index, &notes) catch false;
            }
            for (plans.items, 0..) |*attempted, i| publishPlanChange(ctx, arena, attempted, if (restored[i]) .no_change else .partial);
            describeStop(ctx, arena, plans.items, plans.items.len - 1, target.backup.?, err, restored, notes.items);
            return err;
        }
        cleaned_backups += 1;
    }

    for (plans.items, originals) |pl, pair| commitPlanReadState(&bound_ctx, pl, pair);

    for (plans.items) |*pl| publishPlanChange(ctx, arena, pl, .applied);

    return try buildResult(allocator, arena, plans.items);
}

/// 列出这次调用**打算**改哪些文件,并全部报成 `rejected`。
///
/// 用于 ApplyPatch 在 dispatch **之前**就被权限拒掉的情况:那时工具体从没跑过,而 patch 目标
/// 藏在不透明的信封里,host 看不见。与其让 agent_loop 去解析工具私有格式(正是本契约要消灭的
/// 事),不如由拥有该格式的工具自己交代目标——只读、不落盘、不校验存在性。
///
/// 解析失败 → 什么都不报:一个连解析都过不去的 patch 没有可信的目标清单,编一份比沉默更糟。
pub fn publishRejectedTargets(ctx: *const ToolContext, args: []const u8) void {
    const allocator = ctx.allocator;
    const patch_raw = common.extractJsonArg(args, "patch") orelse
        common.extractJsonArg(args, "input") orelse return;
    const patch_text = util_json.unescapeString(patch_raw, allocator) catch return;
    defer allocator.free(patch_text);

    var arena_inst = std.heap.ArenaAllocator.init(allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    const hunks = Parser.parse(arena, patch_text) catch return;
    for (hunks.items) |h| {
        switch (h) {
            .add_file => |af| {
                const abs = normalizeForReport(arena, ctx, af.path) orelse continue;
                ctx.reportFileChange(.{ .path = abs, .kind = .created, .status = .rejected });
            },
            .delete_file => |df| {
                const abs = normalizeForReport(arena, ctx, df.path) orelse continue;
                ctx.reportFileChange(.{ .path = abs, .kind = .deleted, .status = .rejected });
            },
            .update_file => |uf| {
                const abs = normalizeForReport(arena, ctx, uf.path) orelse continue;
                if (uf.move_path) |mp| {
                    const dst = normalizeForReport(arena, ctx, mp) orelse continue;
                    ctx.reportFileChange(.{ .path = dst, .from_path = abs, .kind = .moved, .status = .rejected });
                } else {
                    ctx.reportFileChange(.{ .path = abs, .kind = .modified, .status = .rejected });
                }
            },
        }
    }
}

pub fn firstUnsupportedPath(arena: std.mem.Allocator, args: []const u8, windows: bool) error{OutOfMemory}!?[]const u8 {
    const patch_raw = common.extractJsonArg(args, "patch") orelse
        common.extractJsonArg(args, "input") orelse return null;
    const patch_text = util_json.unescapeString(patch_raw, arena) catch return error.OutOfMemory;
    const hunks = Parser.parse(arena, patch_text) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    for (hunks.items) |h| {
        const paths: [2]?[]const u8 = switch (h) {
            .add_file => |af| .{ af.path, null },
            .delete_file => |df| .{ df.path, null },
            .update_file => |uf| .{ uf.path, uf.move_path },
        };
        for (paths) |maybe| {
            const raw = maybe orelse continue;
            if (path_mod.toolPathForm(raw, windows) == .network_or_device) return raw;
        }
    }
    return null;
}

pub fn plannedTargets(gpa: std.mem.Allocator, ctx: *const ToolContext, args: []const u8) error{OutOfMemory}!?[]filesystem.Target {
    const patch_raw = common.extractJsonArg(args, "patch") orelse
        common.extractJsonArg(args, "input") orelse return null;
    const patch_text = util_json.unescapeString(patch_raw, gpa) catch return error.OutOfMemory;
    defer gpa.free(patch_text);
    var arena_inst = std.heap.ArenaAllocator.init(gpa);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();
    const hunks = Parser.parse(arena, patch_text) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    var targets: std.ArrayList(filesystem.Target) = .empty;
    errdefer {
        for (targets.items) |target| gpa.free(target.path);
        targets.deinit(gpa);
    }
    for (hunks.items) |h| {
        switch (h) {
            .add_file => |af| try appendTarget(gpa, &targets, ctx, af.path, true),
            .delete_file => |df| try appendTarget(gpa, &targets, ctx, df.path, false),
            .update_file => |uf| {
                if (uf.move_path) |mp| {
                    try appendTarget(gpa, &targets, ctx, mp, true);
                    try appendTarget(gpa, &targets, ctx, uf.path, false);
                } else {
                    try appendTarget(gpa, &targets, ctx, uf.path, true);
                }
            },
        }
    }
    return try targets.toOwnedSlice(gpa);
}

fn appendTarget(gpa: std.mem.Allocator, targets: *std.ArrayList(filesystem.Target), ctx: *const ToolContext, raw: []const u8, follow_final_link: bool) error{OutOfMemory}!void {
    const normalized = path_mod.normalizeChecked(gpa, raw, .{ .home = ctx.home_dir, .base_dir = ctx.cwd_abs, .resolve_relative = ctx.resolve_relative_paths }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return,
    };
    errdefer gpa.free(normalized);
    try targets.append(gpa, .{ .path = normalized, .follow_final_link = follow_final_link });
}

/// 归一化一条**只用于上报**的路径。归一化失败 → 跳过该条:一条连路径都解析不出来的目标,
/// 报出去只会让消费者看到垃圾。
fn normalizeForReport(arena: std.mem.Allocator, ctx: *const ToolContext, raw: []const u8) ?[]const u8 {
    return path_mod.normalizeChecked(arena, raw, .{ .home = ctx.home_dir, .base_dir = ctx.cwd_abs, .resolve_relative = ctx.resolve_relative_paths }) catch null;
}

/// 落一个计划(写/删/移),并把本文件的 gitDiff 算进 plan(供上报与结果 JSON 共用)。
fn applyOnePlan(ctx: *const ToolContext, pl: *PlannedWrite, landed_slot: ?*?Landed) !void {
    switch (pl.kind) {
        .delete => try deleteFile(ctx, pl.path),
        .add, .update, .move, .rename => {
            try writeFileMkParents(ctx, pl.new_content, pl.path, pl.mode, landed_slot);
            pl.written = true;
            // Move = 写新 + 删旧。删旧失败**不吞**——否则源和目标同时存在(内容重复)却报成功。
            if (pl.kind == .move) if (pl.move_from) |from| {
                try expectMovedCopy(ctx, from, pl.path, pl.new_content.len);
                try deleteFile(ctx, from);
            };
            if (pl.kind == .rename) if (pl.move_from) |from| filesystem.renameBound(ctx, from, pl.path) catch |err| switch (err) {
                error.PermissionDenied, error.IsADirectory, error.NameTooLong, error.PathTooLong => return err,
                else => return error.WriteError,
            };
        },
    }
}

fn capturePreRead(ctx: *const ToolContext, path: []const u8, alias: ?[]const u8, original: Original) PreRead {
    const rs = ctx.read_state orelse return .unread;
    const bytes = original.contents orelse return .unread;
    const rec = rs.get(path) orelse (if (alias) |other| rs.get(other) else null) orelse return .unread;
    const st = filesystem.statPath(ctx, path) catch return .stale;
    if (rec.byte_size != st.size) return .stale;
    const cur_hash = std.hash.Wyhash.hash(0, bytes);
    if (rec.content_hash != 0 and cur_hash != rec.content_hash) return .stale;
    if (rec.mtime_ns != st.mtime_ns and rec.content_hash == 0) return .stale;
    return switch (rec.seen) {
        .whole => .whole,
        .lines => .partial,
    };
}

fn recordPatchedPartial(rs: *read_state.ReadState, path: []const u8, st: read_state.StatInfo, new_hash: u64) void {
    if (rs.get(path)) |prev| {
        if (prev.seen == .whole) {
            const flip_size: u64 = if (prev.byte_size == 0) 1 else 0;
            rs.recordLines(path, st.mtime_ns, flip_size, 0, .{ .first = 1, .end = 1 }, null) catch return;
        }
        rs.recordEdited(path, st.mtime_ns, st.size, new_hash) catch {};
    } else {
        rs.recordLines(path, st.mtime_ns, st.size, new_hash, .{ .first = 1, .end = 1 }, null) catch {};
    }
}

fn invalidateDeletedEntry(rs: *read_state.ReadState, path: []const u8, original: ?Original) void {
    const delete_identity: ?pfs.FileIdentity = if (original) |orig|
        if (orig.link) null else orig.read_identity
    else
        null;
    rs.restoreAfterRollback(path, delete_identity, std.math.minInt(i128), 1, 0, null) catch {};
    if (rs.get(path) != null) {
        rs.recordLines(path, std.math.minInt(i128), 0, 0, .{ .first = 1, .end = 1 }, null) catch {};
    }
}

fn commitPlanReadState(ctx: *const ToolContext, pl: PlannedWrite, originals: [2]?Original) void {
    const rs = ctx.read_state orelse return;
    if (pl.kind == .delete) {
        invalidateDeletedEntry(rs, pl.path, originals[0]);
        return;
    }
    const st = filesystem.statPath(ctx, pl.path) catch return;
    const new_hash = std.hash.Wyhash.hash(0, pl.new_content);
    switch (pl.kind) {
        .delete => unreachable,
        .add => rs.recordHashed(pl.path, st.mtime_ns, st.size, new_hash) catch {},
        .update => {
            const pre = if (originals[0]) |target| target.pre_read else .unread;
            const target_path = if (rs.get(pl.path) != null)
                pl.path
            else if (pl.alias) |alias|
                (if (rs.get(alias) != null) alias else pl.path)
            else
                pl.path;
            if (pre == .whole) {
                rs.recordEdited(target_path, st.mtime_ns, st.size, new_hash) catch {};
            } else {
                recordPatchedPartial(rs, target_path, st, new_hash);
            }
        },
        .rename => {
            const pre = if (originals[1]) |source| source.pre_read else .unread;
            const from_path = pl.move_from orelse pl.path;
            const target_path = if (rs.get(pl.path) != null)
                pl.path
            else if (rs.get(from_path) != null)
                from_path
            else
                pl.path;
            if (pre == .whole) {
                rs.recordEdited(target_path, st.mtime_ns, st.size, new_hash) catch {};
            } else {
                recordPatchedPartial(rs, target_path, st, new_hash);
            }
        },
        .move => {
            const src_pre = if (originals[1]) |source| source.pre_read else .unread;
            if (pl.move_from) |from_path| {
                invalidateDeletedEntry(rs, from_path, originals[1]);
            }
            const dst_original = originals[0];
            switch (src_pre) {
                .whole => rs.recordHashed(pl.path, st.mtime_ns, st.size, new_hash) catch {},
                .partial => recordPatchedPartial(rs, pl.path, st, new_hash),
                .unread, .stale => {
                    const same_as_read_dst = if (dst_original) |dst|
                        if (dst.contents) |old_dst|
                            dst.pre_read == .whole and std.mem.eql(u8, old_dst, pl.new_content)
                        else
                            false
                    else
                        false;
                    if (same_as_read_dst) {
                        rs.recordHashed(pl.path, st.mtime_ns, st.size, new_hash) catch {};
                    } else {
                        recordPatchedPartial(rs, pl.path, st, new_hash);
                    }
                },
            }
        },
    }
}

fn restoreReadState(ctx: *const ToolContext, original: Original) void {
    const rs = ctx.read_state orelse return;
    if (original.stashed) return;
    if (original.pre_read == .unread or original.pre_read == .stale) return;
    const bytes = original.contents orelse return;
    const st = filesystem.statPath(ctx, original.path) catch return;
    const restored_identity = observeReadIdentity(ctx, original.path);
    rs.restoreAfterRollback(
        original.path,
        original.read_identity,
        st.mtime_ns,
        st.size,
        std.hash.Wyhash.hash(0, bytes),
        restored_identity,
    ) catch {};
}

fn planDiff(arena: std.mem.Allocator, pl: *PlannedWrite) ?[]const u8 {
    if (pl.kind == .delete) return null;
    if (pl.diff) |d| return d;
    const patch_mod = @import("../core/patch.zig");
    const patch = patch_mod.compute(arena, pl.old_content, pl.new_content) catch return null;
    pl.diff = patch_mod.toGitDiff(arena, pl.path, patch.hunks) catch null;
    return pl.diff;
}

fn publishPlanChange(
    ctx: *const ToolContext,
    arena: std.mem.Allocator,
    pl: *PlannedWrite,
    status: @import("metacodes-guard").core.file_change.Status,
) void {
    const kind: @import("metacodes-guard").core.file_change.Kind = switch (pl.kind) {
        .add => .created,
        .update => .modified,
        .delete => .deleted,
        .move, .rename => .moved,
    };
    // 没落盘的条目不谈"改了什么":diff 只在真写下去时才有意义。
    const diff = if (status == .applied) planDiff(arena, pl) else null;
    ctx.reportFileChange(.{
        .path = pl.path,
        .from_path = pl.move_from,
        .kind = kind,
        .status = if (status == .applied and pl.kind == .update and
            std.mem.eql(u8, pl.old_content, pl.new_content))
            .no_change
        else
            status,
        .before_bytes = pl.old_content.len,
        .after_bytes = if (status == .no_change) pl.old_content.len else if (pl.kind == .delete) 0 else pl.new_content.len,
        .unified_diff = diff,
        .diff_complete = status != .partial and (pl.kind == .delete or !status.changedDisk() or diff != null),
    });
}

/// 结果 JSON:含 summary(A/M/D 计数)+ 合并 gitDiff(逐文件拼接,供工具卡渲染)。
fn buildResult(allocator: std.mem.Allocator, arena: std.mem.Allocator, plans: []PlannedWrite) ![]u8 {
    var git_all = std.ArrayList(u8).empty;
    var n_add: usize = 0;
    var n_mod: usize = 0;
    var n_del: usize = 0;
    for (plans) |*pl| {
        switch (pl.kind) {
            .add => n_add += 1,
            .update, .move, .rename => n_mod += 1,
            .delete => n_del += 1,
        }
        // phase 2 已算过就直接复用,避免同一份 LCS 跑两遍。
        if (planDiff(arena, pl)) |gd| try git_all.appendSlice(arena, gd);
    }
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try out.writer.print("{{\"success\":true,\"added\":{d},\"modified\":{d},\"deleted\":{d},\"gitDiff\":", .{ n_add, n_mod, n_del });
    try util_json.writeJsonString(&out.writer, git_all.items);
    try out.writer.writeByte('}');
    return try out.toOwnedSlice();
}

// ── 文件 IO helpers ──────────────────────────────────────────────────────────
fn targetExists(ctx: *const ToolContext, abs: []const u8) !bool {
    _ = filesystem.statPath(ctx, abs) catch |err| return if (!filesystem.enabled(ctx) or err == error.FileNotFound) false else err;
    return true;
}

fn refuseTarget(ctx: *const ToolContext, comptime verb: []const u8, path: []const u8, err: anyerror) anyerror {
    if (err == error.NotRegularFile or err == error.IsADirectory or err == error.PathTooLong or err == error.NameTooLong) return err;
    if (filesystem.enabled(ctx) and err != error.FileNotFound) {
        const has_detail = if (ctx.error_detail) |slot| slot.* != null else false;
        if (!has_detail) setDetail(ctx, ctx.allocator, "apply_patch: cannot " ++ verb ++ " '{s}' in the sandbox ({s}): the sandbox does not let this session read it, or it is not a regular file. No file was changed.", .{ path, @errorName(err) });
        return err;
    }
    setDetail(ctx, ctx.allocator, "apply_patch: cannot " ++ verb ++ " '{s}' (not found)", .{path});
    return error.FileNotFound;
}

fn captureOriginal(ctx: *const ToolContext, arena: std.mem.Allocator, path: []const u8, record_name: bool) !Original {
    const contents = readFileArena(ctx, arena, path) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    const path_z = try absolutePathZ(ctx, arena, path);
    const link = pfs.isSymlink(path_z.ptr);
    return .{
        .path = path,
        .contents = contents,
        .mode = if (contents != null) filesystem.permissionBits(ctx, path) else null,
        .link = link,
        .link_identity = if (link) try pfs.statNoFollowByHandle(path_z.ptr) else null,
        .original_identity = if (link) null else observeIdentity(ctx, path),
        .read_identity = if (contents != null) observeReadIdentity(ctx, path) else null,
        .original_sha256 = if (!link) if (contents) |bytes| hashBytes(bytes) else null else null,
        .on_disk_name = if (record_name and !link and contents != null) actualBasename(ctx, arena, path) else null,
    };
}

fn observeIdentity(ctx: *const ToolContext, path: []const u8) ?pfs.FileIdentity {
    const fd = filesystem.open(ctx, path, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true }, 0, false) catch return null;
    defer pfs.close(fd);
    return pfs.regularFileIdentity(fd) catch null;
}

fn observeReadIdentity(ctx: *const ToolContext, path: []const u8) ?pfs.FileIdentity {
    const fd = filesystem.openRead(ctx, path) catch return null;
    defer pfs.close(fd);
    return pfs.regularFileIdentity(fd) catch null;
}

fn actualBasename(ctx: *const ToolContext, arena: std.mem.Allocator, path: []const u8) ?[]const u8 {
    const fd = filesystem.open(ctx, path, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true }, 0, false) catch return null;
    defer pfs.close(fd);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const final = pfs.fdFinalPath(fd, &buf) orelse return null;
    return arena.dupe(u8, std.fs.path.basename(final)) catch null;
}

fn saveOriginalBackup(ctx: *const ToolContext, arena: std.mem.Allocator, original: Original) ![]const u8 {
    const bytes = original.contents orelse return error.NoOriginalContents;
    var random: [16]u8 = undefined;
    if (!@import("platform").rng.randomBytes(&random)) return error.BackupFailed;
    const sibling = try std.fmt.allocPrint(arena, "{s}.metacodes-rollback-{x}", .{ original.path, random[0..] });
    if (writeNewBackupFile(ctx, sibling, bytes)) {
        return sibling;
    } else |_| {}
    const temp_dir = @import("platform").paths.tempDir();
    const base = std.fs.path.basename(original.path);
    const file_name = try std.fmt.allocPrint(arena, "metacodes-rollback-{s}-{x}", .{ base, random[0..] });
    const fallback = try std.fs.path.join(arena, &.{ temp_dir, file_name });
    try writeNewBackupFile(ctx, fallback, bytes);
    return fallback;
}

fn writeNewBackupFile(ctx: *const ToolContext, path: []const u8, bytes: []const u8) !void {
    const fd = filesystem.open(ctx, path, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true }, @as(c_uint, 0o600), false) catch return error.BackupFailed;
    var keep = false;
    defer {
        pfs.close(fd);
        if (!keep) filesystem.deleteBound(ctx, path) catch {};
    }
    if (!pfs.writeAll(fd, bytes)) return error.BackupFailed;
    pfs.fsync(fd);
    keep = true;
}

fn recordRecoveryFailure(
    ctx: *const ToolContext,
    arena: std.mem.Allocator,
    notes: *std.ArrayList(FailureNote),
    original: Original,
    err: anyerror,
) error{OutOfMemory}!void {
    const reason = switch (err) {
        error.ExternallyModified => if (original.contents == null)
            "externally modified after patch created it, not deleted"
        else
            "externally modified after patch landed, not overwritten",
        else => @errorName(err),
    };
    var note: FailureNote = .{
        .path = original.path,
        .reason = reason,
    };
    if (original.link and original.stashed) {
        note.backup_path = original.backup;
    } else if (!original.link and original.contents != null) {
        if (saveOriginalBackup(ctx, arena, original)) |bp| {
            note.backup_path = bp;
        } else |_| {
            note.backup_failed = true;
        }
    }
    try notes.append(arena, note);
}

fn linkBackupPath(arena: std.mem.Allocator, path: []const u8) ![]const u8 {
    var random: [16]u8 = undefined;
    if (!@import("platform").rng.randomBytes(&random)) return error.WriteError;
    return std.fmt.allocPrint(arena, "{s}.metacodes-rollback-{x}", .{ path, random[0..] });
}

fn stashLink(ctx: *const ToolContext, arena: std.mem.Allocator, original: *Original) !void {
    const backup = original.backup.?;
    if (@import("builtin").is_test) if (before_stash_hook_for_test) |hook| hook();
    if (!sameLink(ctx, original.*, original.path)) return error.WriteError;
    const targets = [_]filesystem.Target{
        .{ .path = original.path, .follow_final_link = false },
        .{ .path = backup, .follow_final_link = true },
    };
    var binding = try filesystem.bindTargets(ctx, &targets, arena);
    defer binding.deinit(arena);
    if (binding == .paths) {
        const absolute = try filesystem.absolutePath(ctx, arena, original.path);
        const refreshed = binding.find(absolute, false) orelse return error.PermissionDenied;
        if (!samePhysical(original.authorized_physical, refreshed.physical)) return error.PermissionDenied;
    }
    if (ctx.permission_ctx) |pctx| {
        const decision = @import("metacodes-guard").permission.decision;
        const roots: decision.SessionRoots = .{ .sessions = pctx.sessions_root_abs, .state = pctx.state_root_abs };
        if (binding == .none) {
            for ([_][]const u8{ original.path, backup }) |path| {
                const absolute = try filesystem.absolutePath(ctx, arena, path);
                if (roots.protects(arena, absolute) or decision.pathProtection(arena, absolute) != .unprotected) return error.PermissionDenied;
                const fp_args = try std.json.Stringify.valueAlloc(arena, .{ .file_path = absolute }, .{});
                if (@import("metacodes-guard").permission_root.checkPermission(pctx, "Write", fp_args) == .deny) return error.PermissionDenied;
            }
        }
        for (binding.boundPaths()) |entry| {
            const physical = entry.physical orelse return error.PermissionDenied;
            if (roots.protects(arena, physical) or decision.pathProtection(arena, physical) != .unprotected) return error.PermissionDenied;
            const fp_args = try std.json.Stringify.valueAlloc(arena, .{ .file_path = physical }, .{});
            if (@import("metacodes-guard").permission_root.checkPermission(pctx, "Write", fp_args) == .deny) return error.PermissionDenied;
        }
    }
    var stash_ctx = ctx.*;
    stash_ctx.write_binding = binding;
    stash_ctx.error_detail = null;
    if (!sameLink(ctx, original.*, original.path)) return error.WriteError;
    try filesystem.renameFreshBound(&stash_ctx, original.path, backup);
    if (!sameLink(ctx, original.*, backup)) {
        var recovery_ctx = ctx.*;
        recovery_ctx.write_binding = .none;
        recovery_ctx.error_detail = null;
        filesystem.renameNoOverwriteBound(&recovery_ctx, backup, original.path) catch {};
        return error.WriteError;
    }
    original.stashed = true;
}

fn samePhysical(a: ?[]const u8, b: ?[]const u8) bool {
    const left = a orelse return false;
    const right = b orelse return false;
    return std.mem.eql(u8, left, right);
}

fn observeLanded(ctx: *const ToolContext, path: []const u8) ?Landed {
    const fd = filesystem.open(ctx, path, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true }, 0, false) catch return null;
    defer _ = pfs.close(fd);
    return observeLandedFd(fd);
}

fn observeLandedFd(fd: pfs.Fd) ?Landed {
    const info = pfs.fileInfo(fd) catch return null;
    const identity = (pfs.regularFileIdentity(fd) catch return null) orelse return null;
    const sha256 = hashFd(fd) orelse return null;
    return .{ .identity = identity, .size = info.size, .modified_ns = info.modified_wall_ns, .sha256 = sha256 };
}

fn matchesOriginalState(original: Original, current: Landed) bool {
    const id = original.original_identity orelse return false;
    const digest = original.original_sha256 orelse return false;
    return sameIdentity(id, current.identity) and std.mem.eql(u8, &digest, &current.sha256);
}

fn restorePlan(
    ctx: *const ToolContext,
    arena: std.mem.Allocator,
    plan: PlannedWrite,
    originals: [2]?Original,
    index: usize,
    notes: *std.ArrayList(FailureNote),
) !bool {
    var restored = true;
    if (plan.kind == .rename) {
        const target = originals[0].?;
        const source = originals[1].?;
        if (@import("builtin").is_test and fail_recovery_index_for_test == index) {
            restored = false;
            try recordRecoveryFailure(ctx, arena, notes, target, error.WriteError);
            return restored;
        }
        restoreRename(ctx, arena, target, source) catch |err| {
            if (!matchesRenameOriginal(ctx, arena, source)) {
                restored = false;
                try recordRecoveryFailure(ctx, arena, notes, source, err);
            }
        };
        return restored;
    }
    if (originals[1]) |source| restoreOne(ctx, source) catch |err| {
        if (!matchesOriginal(ctx, source)) {
            restored = false;
            try recordRecoveryFailure(ctx, arena, notes, source, err);
        }
    };
    if (originals[0]) |target| {
        if (@import("builtin").is_test and fail_recovery_index_for_test == index) {
            restored = false;
            try recordRecoveryFailure(ctx, arena, notes, target, error.WriteError);
        } else restoreOne(ctx, target) catch |err| {
            if (!matchesOriginal(ctx, target)) {
                restored = false;
                try recordRecoveryFailure(ctx, arena, notes, target, err);
            }
        };
    }
    return restored;
}

fn matchesRenameOriginal(ctx: *const ToolContext, arena: std.mem.Allocator, source: Original) bool {
    if (!matchesOriginal(ctx, source)) return false;
    if (source.on_disk_name) |want_name| {
        const now_name = actualBasename(ctx, arena, source.path) orelse return false;
        if (!std.mem.eql(u8, want_name, now_name)) return false;
    }
    return true;
}

fn restoreRename(ctx: *const ToolContext, arena: std.mem.Allocator, target: Original, source: Original) !void {
    if (matchesRenameOriginal(ctx, arena, source)) {
        restoreReadState(ctx, source);
        return;
    }
    const current = observeLanded(ctx, target.path) orelse return error.ExternallyModified;
    const ok_to_restore = if (target.landed) |landed|
        landed.matches(current) or matchesOriginalState(target, current)
    else
        matchesOriginalState(target, current);
    if (!ok_to_restore) return error.ExternallyModified;
    const orig_bytes = source.contents orelse return error.WriteError;
    if (!matchesOriginal(ctx, source)) {
        try writeFileMkParents(ctx, orig_bytes, target.path, source.mode, null);
    }
    const want_name = source.on_disk_name orelse std.fs.path.basename(source.path);
    const now_name = actualBasename(ctx, arena, target.path) orelse return error.WriteError;
    if (!std.mem.eql(u8, want_name, now_name)) {
        const source_base_len = std.fs.path.basename(source.path).len;
        const prefix = source.path[0 .. source.path.len - source_base_len];
        const want_path = try std.fmt.allocPrint(arena, "{s}{s}", .{ prefix, want_name });
        filesystem.renameBound(ctx, target.path, want_path) catch return error.WriteError;
    }
    if (!matchesRenameOriginal(ctx, arena, source)) return error.WriteError;
    restoreReadState(ctx, source);
}

fn restoreOne(ctx: *const ToolContext, original: Original) !void {
    if (matchesOriginal(ctx, original)) {
        if (!original.stashed) restoreReadState(ctx, original);
        return;
    }
    if (original.stashed) {
        const path_z = try absolutePathZ(ctx, ctx.allocator, original.path);
        defer ctx.allocator.free(path_z);
        if (pfs.pathKindNoFollow(path_z.ptr) != .missing) return error.ExternallyModified;
        if (!sameLink(ctx, original, original.backup.?)) return error.WriteError;
        try filesystem.renameNoOverwriteBound(ctx, original.backup.?, original.path);
        if (!matchesOriginal(ctx, original)) return error.WriteError;
        return;
    }
    if (original.contents) |bytes| {
        if (original.link) {
            const path_z = try absolutePathZ(ctx, ctx.allocator, original.path);
            defer ctx.allocator.free(path_z);
            if (!pfs.isSymlink(path_z.ptr) or !sameLink(ctx, original, original.path)) return error.ExternallyModified;
        } else if (observeLanded(ctx, original.path)) |current| {
            const allowed = if (original.landed) |landed|
                landed.matches(current) or matchesOriginalState(original, current)
            else
                matchesOriginalState(original, current);
            if (!allowed) return error.ExternallyModified;
        } else {
            const path_z = try absolutePathZ(ctx, ctx.allocator, original.path);
            defer ctx.allocator.free(path_z);
            if (pfs.pathKindNoFollow(path_z.ptr) != .missing) return error.ExternallyModified;
        }
        try writeFileMkParents(ctx, bytes, original.path, original.mode, null);
    } else {
        const landed = original.landed orelse {
            if (targetExists(ctx, original.path) catch return error.WriteError) return error.ExternallyModified;
            return;
        };
        const parked = original.recovery_temp orelse return error.WriteError;
        try filesystem.renameFreshBound(ctx, original.path, parked);
        const current = observeLanded(ctx, parked) orelse {
            const parked_z = absolutePathZ(ctx, ctx.allocator, parked) catch null;
            defer if (parked_z) |z| ctx.allocator.free(z);
            const replaced = if (parked_z) |z| pfs.pathKindNoFollow(z.ptr) == .other else false;
            filesystem.renameNoOverwriteBound(ctx, parked, original.path) catch {};
            return if (replaced) error.ExternallyModified else error.WriteError;
        };
        if (!landed.matches(current)) {
            filesystem.renameNoOverwriteBound(ctx, parked, original.path) catch {};
            return error.ExternallyModified;
        }
        try deleteFile(ctx, parked);
    }
    if (!matchesOriginal(ctx, original)) return error.WriteError;
    restoreReadState(ctx, original);
}

fn matchesOriginal(ctx: *const ToolContext, original: Original) bool {
    const path_z = absolutePathZ(ctx, ctx.allocator, original.path) catch return false;
    defer ctx.allocator.free(path_z);
    if (original.stashed) {
        const backup_z = absolutePathZ(ctx, ctx.allocator, original.backup.?) catch return false;
        defer ctx.allocator.free(backup_z);
        if (pfs.pathKindNoFollow(backup_z.ptr) != .missing) return false;
    }
    if (original.link != pfs.isSymlink(path_z.ptr)) return false;
    if (original.link) {
        if (original.authorized_physical) |authorized| {
            const target = [_]filesystem.Target{.{ .path = original.path, .follow_final_link = false }};
            var current = filesystem.bindTargets(ctx, &target, ctx.allocator) catch return false;
            defer current.deinit(ctx.allocator);
            const absolute = filesystem.absolutePath(ctx, ctx.allocator, original.path) catch return false;
            defer ctx.allocator.free(absolute);
            if (!samePhysical(authorized, (current.find(absolute, false) orelse return false).physical)) return false;
        }
        if (!sameLink(ctx, original, original.path)) return false;
        if (original.stashed or original.backup != null or original.contents == null) return true;
    }
    if (original.contents) |bytes| {
        const current = readFileArena(ctx, ctx.allocator, original.path) catch return false;
        defer ctx.allocator.free(current);
        if (!std.mem.eql(u8, bytes, current)) return false;
        if (original.mode) |bits| return filesystem.permissionBits(ctx, original.path) == bits;
        return true;
    }
    if (original.recovery_temp) |parked| {
        const parked_z = absolutePathZ(ctx, ctx.allocator, parked) catch return false;
        defer ctx.allocator.free(parked_z);
        if (pfs.pathKindNoFollow(parked_z.ptr) != .missing) return false;
    }
    return !(targetExists(ctx, original.path) catch return false);
}

fn sameLink(ctx: *const ToolContext, original: Original, path: []const u8) bool {
    const before = original.link_identity orelse return false;
    const path_z = absolutePathZ(ctx, ctx.allocator, path) catch return false;
    defer ctx.allocator.free(path_z);
    const now = pfs.statNoFollowByHandle(path_z.ptr) catch return false;
    return now.kind == .symlink and before.device == now.device and before.inode == now.inode and before.created_ns == now.created_ns;
}

fn absolutePathZ(ctx: *const ToolContext, allocator: std.mem.Allocator, path: []const u8) ![:0]u8 {
    const absolute = try filesystem.absolutePath(ctx, allocator, path);
    defer allocator.free(absolute);
    return allocator.dupeZ(u8, absolute);
}

fn describeStop(
    ctx: *const ToolContext,
    arena: std.mem.Allocator,
    plans: []const PlannedWrite,
    stopped: usize,
    failed_path: []const u8,
    err: anyerror,
    restored: []const bool,
    notes: []const FailureNote,
) void {
    const slot = ctx.error_detail orelse return;
    var out: std.Io.Writer.Allocating = .init(arena);
    writeStop(&out.writer, plans, stopped, failed_path, err, restored, notes) catch return;
    const previous = slot.*;
    const detail = if (previous) |old|
        std.fmt.allocPrint(ctx.allocator, "{s} {s}", .{ old, out.written() }) catch return
    else
        ctx.allocator.dupe(u8, out.written()) catch return;
    if (previous) |old| ctx.allocator.free(old);
    slot.* = detail;
}

fn writeStop(
    w: *std.Io.Writer,
    plans: []const PlannedWrite,
    stopped: usize,
    failed_path: []const u8,
    err: anyerror,
    restored: []const bool,
    notes: []const FailureNote,
) std.Io.Writer.Error!void {
    try w.print("apply_patch stopped ({s}) at '{s}'.", .{ @errorName(err), failed_path });
    try w.writeAll(" Restored original bytes and available permission bits:");
    var any_restored = false;
    for (plans[0 .. stopped + 1], 0..) |pl, i| {
        if (!restored[i]) continue;
        try w.print("{s} '{s}'", .{ if (any_restored) "," else "", pl.path });
        any_restored = true;
    }
    if (!any_restored) try w.writeAll(" none");
    try w.writeByte('.');
    if (notes.len > 0) {
        try w.writeAll(" Recovery failed; these paths may have changed:");
        for (notes, 0..) |note, i| {
            try w.print("{s} '{s}' ({s}", .{ if (i == 0) "" else ",", note.path, note.reason });
            if (note.backup_path) |bp| {
                try w.print("; original saved at '{s}'", .{bp});
            } else if (note.backup_failed) {
                try w.writeAll("; original backup could not be saved");
            }
            try w.writeByte(')');
        }
        try w.writeByte('.');
    }
    try writePaths(w, " Not attempted:", plans[stopped + 1 ..]);
}

fn writePaths(w: *std.Io.Writer, comptime label: []const u8, plans: []const PlannedWrite) std.Io.Writer.Error!void {
    if (plans.len == 0) return;
    try w.writeAll(label);
    for (plans, 0..) |pl, i| try w.print("{s} '{s}'", .{ if (i == 0) "" else ",", pl.path });
    try w.writeByte('.');
}

fn livePlan(ctx: *const ToolContext, known: *filesystem.Known, plans: []PlannedWrite, path: []const u8) !?*PlannedWrite {
    var found: ?*PlannedWrite = null;
    for (plans) |*pl| {
        if (pl.kind != .delete and try filesystem.sameTarget(ctx, known, pl.path, path)) found = pl;
    }
    return found;
}

fn isGone(ctx: *const ToolContext, known: *filesystem.Known, plans: []const PlannedWrite, path: []const u8) !bool {
    for (plans) |pl| {
        if (pl.kind == .delete and try filesystem.sameDeletionEntry(ctx, known, pl.path, path)) return true;
        if (pl.move_from) |from| if (try filesystem.sameTarget(ctx, known, from, path)) return true;
    }
    return false;
}

fn conflict(ctx: *const ToolContext, allocator: std.mem.Allocator, raw: []const u8) error{PatchSectionsConflict} {
    setDetail(ctx, allocator, "apply_patch: '{s}' is named by more than one section of this patch in a way that cannot be applied in order (a file deleted or moved away and then used again, a file added twice, two moves onto one name, or a move of a file another section already changes). Nothing was changed; put all changes to one file in one section.", .{raw});
    return error.PatchSectionsConflict;
}

fn expectMovedCopy(ctx: *const ToolContext, from: []const u8, to: []const u8, size: usize) !void {
    var arena_state = std.heap.ArenaAllocator.init(ctx.allocator);
    defer arena_state.deinit();
    var known: filesystem.Known = .{ .arena = arena_state.allocator() };
    switch (try filesystem.moveRelation(ctx, &known, from, to)) {
        .distinct, .other_name => {},
        .same_entry, .rename, .link_to_source => {
            setDetail(ctx, ctx.allocator, "apply_patch: '{s}' was kept: after writing '{s}', the two names lead to the same file, so deleting the source would delete the result.", .{ from, to });
            return error.MoveTargetIsSource;
        },
    }
    const written = filesystem.statPath(ctx, to) catch return error.WriteError;
    if (written.size != size) return error.WriteError;
}

fn readFileArena(ctx: *const ToolContext, arena: std.mem.Allocator, abs: []const u8) ![]u8 {
    try filesystem.checkPathLength(ctx, abs);
    try filesystem.expectRegularOrMissing(ctx, abs);
    const fd = filesystem.openReadForWrite(ctx, abs) catch |err| {
        if (err == error.IsADirectory and filesystem.enabled(ctx)) return error.SandboxAccessDenied;
        if (err == error.NotRegularFile or err == error.IsADirectory or err == error.PathTooLong or err == error.NameTooLong or filesystem.enabled(ctx)) return err;
        if (pfs.lastErrnoIs(.NAMETOOLONG)) return filesystem.refuseNameTooLong(ctx, abs);
        if (pfs.lastErrnoIs(.ISDIR)) return filesystem.refuseDirectory(ctx, abs, false);
        return error.FileNotFound;
    };
    defer _ = pfs.close(fd);
    if (read_state.statFd(fd) catch null) |s| {
        if (s.size > MAX_PATCH_FILE_SIZE) return error.FileTooLarge;
    }
    return common.readAllFromFd(fd, arena);
}

fn writeFileMkParents(ctx: *const ToolContext, content: []const u8, abs: []const u8, mode: ?u32, landed_slot: ?*?Landed) !void {
    try filesystem.checkPathLength(ctx, abs);
    const fd = filesystem.openForReplace(ctx, "Write", abs, .{ .ACCMODE = .RDWR, .CREAT = true }, 0o644, true) catch |err| switch (err) {
        error.PermissionDenied, error.IsADirectory, error.PathTooLong, error.NameTooLong => return err,
        error.MkdirFailed => {
            const errno_raw = pfs.lastErrno();
            if (pfs.lastErrnoIs(.NAMETOOLONG)) return filesystem.refuseNameTooLong(ctx, abs);
            if (!filesystem.formatWriteErrnoDetail(ctx, abs, errno_raw))
                setDetail(ctx, ctx.allocator, "cannot create the parent directories of '{s}' (errno {d}, {s}).", .{ abs, errno_raw, pfs.errnoName(errno_raw) });
            return error.WriteError;
        },
        else => {
            if (filesystem.enabled(ctx)) return err;
            const errno_raw = pfs.lastErrno();
            if (pfs.lastErrnoIs(.NAMETOOLONG)) return filesystem.refuseNameTooLong(ctx, abs);
            if (pfs.lastErrnoIs(.ISDIR)) return filesystem.refuseDirectory(ctx, abs, false);
            _ = filesystem.formatWriteErrnoDetail(ctx, abs, errno_raw);
            return error.WriteError;
        },
    };
    defer _ = pfs.close(fd);
    defer {
        if (landed_slot) |slot| slot.* = observeLandedFd(fd);
    }
    try filesystem.replaceContents(ctx, abs, fd, content);
    if (comptime @import("builtin").os.tag != .windows) {
        if (mode) |bits| try keepMode(fd, bits);
    }
}

pub var fchmod_errno_for_test: ?std.c.E = null;

fn keepMode(fd: pfs.Fd, bits: u32) !void {
    if (pfs.fileInfo(fd)) |info| {
        if (info.mode & 0o7777 == bits) return;
    } else |_| {}
    const failed: c_int = if (@import("builtin").is_test and fchmod_errno_for_test != null)
        @intFromEnum(fchmod_errno_for_test.?)
    else blk: {
        if (std.c.fchmod(fd, @intCast(bits)) == 0) return;
        break :blk pfs.lastErrno();
    };
    const tag = pfs.errnoTag(failed) orelse return error.WriteError;
    const unsupported = tag == .PERM or tag == .INVAL or tag == .NOSYS or tag == .OPNOTSUPP or
        (comptime @hasField(std.c.E, "NOTSUP")) and tag == @field(std.c.E, "NOTSUP");
    if (!unsupported) return error.WriteError;
}

fn replaceable(ctx: *const ToolContext, path: []const u8) !bool {
    const now = filesystem.statPath(ctx, path) catch |err|
        return if (!filesystem.enabled(ctx) or err == error.FileNotFound) true else err;
    const rs = ctx.read_state orelse return false;
    const rec = rs.get(path) orelse return false;
    return rec.seen == .whole and rec.mtime_ns == now.mtime_ns and rec.byte_size == now.size;
}

/// 删除文件走 `pfs.unlinkPath`(Windows DeleteFileW):窄字符 `unlink` 按 ANSI 代码页解码路径,删掉
/// 的可能是中文路径的乱码对偶而不是 patch 指名的文件(#121)。
fn deleteFile(ctx: *const ToolContext, abs: []const u8) !void {
    filesystem.deleteBound(ctx, abs) catch |err| switch (err) {
        error.PermissionDenied => return err,
        else => return if (filesystem.enabled(ctx)) err else error.WriteError,
    };
}

// ============================================================================
// Tests
// ============================================================================
const testing = std.testing;

fn parseOnly(arena: std.mem.Allocator, text: []const u8) !std.ArrayList(Hunk) {
    return Parser.parse(arena, text);
}

test "comment preview rejects the entire patch before the first file lands" {
    const a = testing.allocator;
    var buf1: [512]u8 = undefined;
    var buf2: [512]u8 = undefined;
    const first = tt.path(&buf1, "preview-first.py");
    const second = tt.path(&buf2, "preview-second.py");
    defer pfs.unlinkPath(first.ptr) catch {};
    defer pfs.unlinkPath(second.ptr) catch {};
    const patch = try std.fmt.allocPrint(a, "*** Begin Patch\n*** Add File: {s}\n+x = 1\n*** Add File: {s}\n+# note\n*** End Patch", .{ first, second });
    defer a.free(patch);
    const args = try std.json.Stringify.valueAlloc(a, .{ .patch = patch }, .{});
    defer a.free(args);
    try testing.expectError(error.AddedCodeComment, execute(&.{ .allocator = a, .preview = .all }, args));
    try testing.expect(!pfs.exists(first.ptr));
    try testing.expect(!pfs.exists(second.ptr));
}

test "parse: add file" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const patch =
        "*** Begin Patch\n*** Add File: hello.txt\n+Hello\n+World\n*** End Patch\n";
    const hunks = try parseOnly(arena.allocator(), patch);
    try testing.expectEqual(@as(usize, 1), hunks.items.len);
    try testing.expect(hunks.items[0] == .add_file);
    try testing.expectEqualStrings("hello.txt", hunks.items[0].add_file.path);
    try testing.expectEqualStrings("Hello\nWorld\n", hunks.items[0].add_file.contents);
}

test "parse: delete file" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const hunks = try parseOnly(arena.allocator(), "*** Begin Patch\n*** Delete File: gone.txt\n*** End Patch\n");
    try testing.expect(hunks.items[0] == .delete_file);
    try testing.expectEqualStrings("gone.txt", hunks.items[0].delete_file.path);
}

test "parse: update with move + chunk" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const patch =
        "*** Begin Patch\n*** Update File: a.py\n*** Move to: b.py\n@@ def f():\n-old\n+new\n*** End Patch\n";
    const hunks = try parseOnly(arena.allocator(), patch);
    try testing.expect(hunks.items[0] == .update_file);
    const uf = hunks.items[0].update_file;
    try testing.expectEqualStrings("a.py", uf.path);
    try testing.expectEqualStrings("b.py", uf.move_path.?);
    try testing.expectEqual(@as(usize, 1), uf.chunks.items.len);
    try testing.expectEqualStrings("def f():", uf.chunks.items[0].change_context.?);
    try testing.expectEqualStrings("old", uf.chunks.items[0].old_lines.items[0]);
    try testing.expectEqualStrings("new", uf.chunks.items[0].new_lines.items[0]);
}

test "parse: missing begin marker" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectError(error.MissingBeginMarker, parseOnly(arena.allocator(), "*** Add File: x\n+y\n"));
}

test "parse: empty update hunk rejected" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectError(error.EmptyUpdateHunk, parseOnly(arena.allocator(), "*** Begin Patch\n*** Update File: a\n*** End Patch\n"));
}

test "deriveNewContents: simple replace" {
    var arena_inst = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();
    const patch = "*** Begin Patch\n*** Update File: f.txt\n@@\n foo\n-bar\n+baz\n*** End Patch\n";
    const hunks = try parseOnly(arena, patch);
    var detail: ?[]const u8 = null;
    const out = try deriveNewContents(arena, "foo\nbar\n", hunks.items[0].update_file.chunks.items, "f.txt", &detail);
    try testing.expectEqualStrings("foo\nbaz\n", out);
}

test "deriveNewContents: context not found errors" {
    var arena_inst = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();
    const patch = "*** Begin Patch\n*** Update File: f.txt\n@@ nonexistent context\n-a\n+b\n*** End Patch\n";
    const hunks = try parseOnly(arena, patch);
    var detail: ?[]const u8 = null;
    try testing.expectError(error.ContextNotFound, deriveNewContents(arena, "x\ny\n", hunks.items[0].update_file.chunks.items, "f.txt", &detail));
    try testing.expect(detail != null);
}

test "deriveNewContents: pure addition 追加到 EOF(强断言完整输出/顺序,对齐 codex fixture 016)" {
    var arena_inst = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();
    // fixture 016:line1\nline2 + 纯新增 → line1\nline2\nadded1\nadded2(**追加到末尾**,非顶部)。
    const patch = "*** Begin Patch\n*** Update File: f.txt\n@@\n+added1\n+added2\n*** End Patch\n";
    const hunks = try parseOnly(arena, patch);
    var detail: ?[]const u8 = null;
    const out = try deriveNewContents(arena, "line1\nline2\n", hunks.items[0].update_file.chunks.items, "f.txt", &detail);
    try testing.expectEqualStrings("line1\nline2\nadded1\nadded2\n", out);
}

test "seek: 4-level degradation (rstrip)" {
    var arena_inst = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();
    const lines = [_][]const u8{ "hello  ", "world" };
    const pat = [_][]const u8{"hello"}; // 精确不中,rstrip 中(文件行有尾空格)
    try testing.expectEqual(@as(?usize, 0), seek(arena, &lines, &pat, 0, false));
}

test "seek: Level-4 Unicode 归一化(ASCII patch 匹配含花引号/破折号的源码)" {
    var arena_inst = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();
    // 文件行含 U+2018/U+2019 花引号 + U+2014 em-dash;patch 用 ASCII ' 和 -。
    const lines = [_][]const u8{ "x", "print(\u{2018}hi\u{2019})\u{2014}end" };
    const pat = [_][]const u8{"print('hi')-end"}; // ASCII 版
    // 精确/rstrip/trim 全不中,Level-4 归一化(花引号→' em-dash→-)才中。
    try testing.expectEqual(@as(?usize, 1), seek(arena, &lines, &pat, 0, false));
}

test "deriveNewContents: multi-chunk" {
    var arena_inst = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();
    const patch = "*** Begin Patch\n*** Update File: f.txt\n@@\n-a\n+A\n@@\n-c\n+C\n*** End Patch\n";
    const hunks = try parseOnly(arena, patch);
    var detail: ?[]const u8 = null;
    const out = try deriveNewContents(arena, "a\nb\nc\n", hunks.items[0].update_file.chunks.items, "f.txt", &detail);
    try testing.expectEqualStrings("A\nb\nC\n", out);
}

test "deriveNewContents: context lines keep the file's own bytes, only changed lines take the patch's" {
    var arena_inst = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();
    var detail: ?[]const u8 = null;

    const makefile_patch = "*** Begin Patch\n*** Update File: Makefile\n@@\n all:\n     gcc -o a a.c\n-    echo old\n+    echo new\n*** End Patch\n";
    const makefile = try parseOnly(arena, makefile_patch);
    const makefile_out = try deriveNewContents(arena, "all:\n\tgcc -o a a.c\n\techo old\n", makefile.items[0].update_file.chunks.items, "Makefile", &detail);
    try testing.expectEqualStrings("all:\n\tgcc -o a a.c\n    echo new\n", makefile_out);

    const ws_patch = "*** Begin Patch\n*** Update File: ws.txt\n@@\n keep\n indented\n-change me\n+changed\n two-space\n end\n*** End Patch\n";
    const ws = try parseOnly(arena, ws_patch);
    const ws_out = try deriveNewContents(arena, "keep  \n\tindented\nchange me\n  two-space\nend\n", ws.items[0].update_file.chunks.items, "ws.txt", &detail);
    try testing.expectEqualStrings("keep  \n\tindented\nchanged\n  two-space\nend\n", ws_out);

    const quote_patch = "*** Begin Patch\n*** Update File: q.txt\n@@\n say('hi')\n-x = 1\n+x = 2\n*** End Patch\n";
    const quote = try parseOnly(arena, quote_patch);
    const quote_out = try deriveNewContents(arena, "say(\u{2018}hi\u{2019})\nx = 1\n", quote.items[0].update_file.chunks.items, "q.txt", &detail);
    try testing.expectEqualStrings("say(\u{2018}hi\u{2019})\nx = 2\n", quote_out);
}

// ── codex fixture 移植(scenarios/*):input + patch → expected,逐字对齐 codex 黄金基准 ──
// Update 类场景走 deriveNewContents(纯内存);Add/Delete/Move 走下面的 execute FS 测试。
test "codex fixtures: Update 场景逐字对齐(016/021/022/003)" {
    const Case = struct { name: []const u8, input: []const u8, patch: []const u8, expected: []const u8 };
    const cases = [_]Case{
        // 016 pure_addition:追加到 EOF。
        .{ .name = "016", .input = "line1\nline2\n", .expected = "line1\nline2\nadded line 1\nadded line 2\n", .patch = "*** Begin Patch\n*** Update File: input.txt\n@@\n+added line 1\n+added line 2\n*** End Patch\n" },
        // 021 deletion_only:删中间行。
        .{ .name = "021", .input = "line1\nline2\nline3\n", .expected = "line1\nline3\n", .patch = "*** Begin Patch\n*** Update File: lines.txt\n@@\n line1\n-line2\n line3\n*** End Patch\n" },
        // 022 end_of_file_marker:*** End of File 标记 + 末尾行替换。
        .{ .name = "022", .input = "first\nsecond\n", .expected = "first\nsecond updated\n", .patch = "*** Begin Patch\n*** Update File: tail.txt\n@@\n first\n-second\n+second updated\n*** End of File\n*** End Patch\n" },
        // 003 multiple_chunks:两个 @@ 段分别改。
        .{ .name = "003", .input = "line1\nline2\nline3\nline4\n", .expected = "line1\nchanged2\nline3\nchanged4\n", .patch = "*** Begin Patch\n*** Update File: multi.txt\n@@\n-line2\n+changed2\n@@\n-line4\n+changed4\n*** End Patch\n" },
        // 017 whitespace_padded_hunk_header:`  *** Update File:` 头带前导空白(parser trim 后仍识别)。
        .{ .name = "017", .input = "old\n", .expected = "new\n", .patch = "*** Begin Patch\n  *** Update File: foo.txt\n@@\n-old\n+new\n*** End Patch\n" },
        // 019 unicode_simple:UTF-8 内容逐字节保真(naïve café + emoji)。
        .{ .name = "019", .input = "line1\nnaïve café\nline3\n", .expected = "line1\nnaïve café ✅\nline3\n", .patch = "*** Begin Patch\n*** Update File: foo.txt\n@@\n line1\n-naïve café\n+naïve café ✅\n*** End Patch\n" },
    };
    for (cases) |c| {
        var arena_inst = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_inst.deinit();
        const arena = arena_inst.allocator();
        const hunks = try parseOnly(arena, c.patch);
        var detail: ?[]const u8 = null;
        const out = deriveNewContents(arena, c.input, hunks.items[0].update_file.chunks.items, "f", &detail) catch |e| {
            std.debug.print("fixture {s} failed: {s} detail={?s}\n", .{ c.name, @errorName(e), detail });
            return e;
        };
        testing.expectEqualStrings(c.expected, out) catch |e| {
            std.debug.print("fixture {s} mismatch\n", .{c.name});
            return e;
        };
    }
}

// ── 端到端 execute():真 FS 写盘(temp 目录隔离),证明 parse→apply→write→result 全链 ──
const tt = @import("metacodes-base").tools.test_tmp;
const SandboxSettings = @import("metacodes-guard").sandbox.config.SandboxSettings;

fn readWhole(a: std.mem.Allocator, abs: [:0]const u8) ![]u8 {
    const fd = pfs.open(abs.ptr, .{ .ACCMODE = .RDONLY }, @as(std.c.mode_t, 0));
    if (fd < 0) return error.FileNotFound;
    defer _ = pfs.close(fd);
    return common.readAllFromFd(fd, a);
}

test "execute e2e: Update File 真写盘" {
    const a = testing.allocator;
    var pb: [256]u8 = undefined;
    const fpath = tt.path(&pb, "ap_update.txt");
    // 建初始文件。
    {
        const fd = pfs.open(fpath.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o644));
        try testing.expect(fd >= 0);
        _ = pfs.write(fd, "foo\nbar\n");
        _ = pfs.close(fd);
    }
    defer pfs.unlinkPath(fpath.ptr) catch {};

    var ctx = ToolContext.simple(a);
    ctx.cwd_abs = "/"; // fpath 已是绝对路径
    // patch 文本(JSON 里 patch 字段值,已转义换行)。
    const patch_body = try std.fmt.allocPrint(a, "*** Begin Patch\\n*** Update File: {s}\\n@@\\n foo\\n-bar\\n+baz\\n*** End Patch\\n", .{fpath});
    defer a.free(patch_body);
    const args = try std.fmt.allocPrint(a, "{{\"patch\":\"{s}\"}}", .{patch_body});
    defer a.free(args);

    const res = try execute(&ctx, args);
    defer a.free(res);
    try testing.expect(std.mem.indexOf(u8, res, "\"success\":true") != null);
    try testing.expect(std.mem.indexOf(u8, res, "\"modified\":1") != null);

    const after = try readWhole(a, fpath);
    defer a.free(after);
    try testing.expectEqualStrings("foo\nbaz\n", after);
}

test "execute e2e: Add + Delete 事务性(context 失败则整批不落盘)" {
    const a = testing.allocator;
    var pb1: [256]u8 = undefined;
    var pb2: [256]u8 = undefined;
    const existing = tt.path(&pb1, "ap_tx_existing.txt");
    const to_add = tt.path(&pb2, "ap_tx_added.txt");
    {
        const fd = pfs.open(existing.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o644));
        try testing.expect(fd >= 0);
        _ = pfs.write(fd, "keep\n");
        _ = pfs.close(fd);
    }
    defer pfs.unlinkPath(existing.ptr) catch {};
    defer pfs.unlinkPath(to_add.ptr) catch {};

    var ctx = ToolContext.simple(a);
    ctx.cwd_abs = "/";
    // Add 一个新文件 + Update existing 但 context 对不上(NONEXISTENT)→ 整批应回滚:
    // Add 的文件**不该**存在,existing **不该**被改。
    const patch_body = try std.fmt.allocPrint(a, "*** Begin Patch\\n*** Add File: {s}\\n+new content\\n*** Update File: {s}\\n@@\\n-NONEXISTENT_LINE\\n+x\\n*** End Patch\\n", .{ to_add, existing });
    defer a.free(patch_body);
    const args = try std.fmt.allocPrint(a, "{{\"patch\":\"{s}\"}}", .{patch_body});
    defer a.free(args);

    const res = execute(&ctx, args);
    try testing.expectError(error.OldLinesNotFound, res);

    // 事务性:Add 的文件不存在(phase 1 校验失败,phase 2 从未执行)。
    try testing.expectError(error.FileNotFound, readWhole(a, to_add));
    // existing 未被改动。
    const kept = try readWhole(a, existing);
    defer a.free(kept);
    try testing.expectEqualStrings("keep\n", kept);
}

test "execute e2e: Move(重命名到新目录)写新 + 删旧(codex fixture 004)" {
    const a = testing.allocator;
    var pb1: [256]u8 = undefined;
    var pb2: [256]u8 = undefined;
    const src = tt.path(&pb1, "ap_move_src.txt");
    const dst = tt.path(&pb2, "ap_move_dst.txt");
    {
        const fd = pfs.open(src.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o644));
        try testing.expect(fd >= 0);
        _ = pfs.write(fd, "old content\n");
        _ = pfs.close(fd);
    }
    defer pfs.unlinkPath(src.ptr) catch {};
    defer pfs.unlinkPath(dst.ptr) catch {};

    var ctx = ToolContext.simple(a);
    ctx.cwd_abs = "/";
    const patch_body = try std.fmt.allocPrint(a, "*** Begin Patch\\n*** Update File: {s}\\n*** Move to: {s}\\n@@\\n-old content\\n+new content\\n*** End Patch\\n", .{ src, dst });
    defer a.free(patch_body);
    const args = try std.fmt.allocPrint(a, "{{\"patch\":\"{s}\"}}", .{patch_body});
    defer a.free(args);

    const res = try execute(&ctx, args);
    defer a.free(res);
    // gitDiff 字段非空(展示层证据,消除"声明没测")。
    try testing.expect(std.mem.indexOf(u8, res, "\"gitDiff\":\"") != null);
    try testing.expect(std.mem.indexOf(u8, res, "new content") != null);

    // 新文件存在且内容对;旧文件已删。
    const moved = try readWhole(a, dst);
    defer a.free(moved);
    try testing.expectEqualStrings("new content\n", moved);
    try testing.expectError(error.FileNotFound, readWhole(a, src));
}

test "execute e2e: Add File says why a missing parent directory could not be created" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    if (std.c.geteuid() == 0) return error.SkipZigTest;
    const a = testing.allocator;
    var db: [256]u8 = undefined;
    const dir = tt.path(&db, "ap-ro-parent-3e9c");
    try testing.expect(pfs.mkdir(dir.ptr, 0o500) == 0);
    defer {
        _ = pfs.chmod(dir.ptr, 0o700);
        _ = pfs.rmdir(dir.ptr);
    }
    var pb: [256]u8 = undefined;
    const fpath = tt.path(&pb, "ap-ro-parent-3e9c/sub/new.txt");
    var detail: ?[]const u8 = null;
    defer if (detail) |d| a.free(d);
    var ctx = ToolContext.simple(a);
    ctx.cwd_abs = "/";
    ctx.error_detail = &detail;
    const patch_body = try std.fmt.allocPrint(a, "*** Begin Patch\\n*** Add File: {s}\\n+new\\n*** End Patch\\n", .{fpath});
    defer a.free(patch_body);
    const args = try std.fmt.allocPrint(a, "{{\"patch\":\"{s}\"}}", .{patch_body});
    defer a.free(args);

    try testing.expectError(error.WriteError, execute(&ctx, args));
    try testing.expect(detail != null);
    try testing.expect(std.mem.indexOf(u8, detail.?, "cannot create the parent directories") != null);
    try testing.expect(std.mem.indexOf(u8, detail.?, "ACCES") != null);
    try testing.expect(std.mem.indexOf(u8, detail.?, fpath) != null);
}

test "execute e2e: Add File 撞已存在文件 → 报错不覆盖(比 codex 更安全)" {
    const a = testing.allocator;
    var pb: [256]u8 = undefined;
    const fpath = tt.path(&pb, "ap_add_exists.txt");
    {
        const fd = pfs.open(fpath.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o644));
        try testing.expect(fd >= 0);
        _ = pfs.write(fd, "PRECIOUS\n");
        _ = pfs.close(fd);
    }
    defer pfs.unlinkPath(fpath.ptr) catch {};

    var ctx = ToolContext.simple(a);
    ctx.cwd_abs = "/";
    const patch_body = try std.fmt.allocPrint(a, "*** Begin Patch\\n*** Add File: {s}\\n+overwrite\\n*** End Patch\\n", .{fpath});
    defer a.free(patch_body);
    const args = try std.fmt.allocPrint(a, "{{\"patch\":\"{s}\"}}", .{patch_body});
    defer a.free(args);

    try testing.expectError(error.AddFileExists, execute(&ctx, args));
    // 原文件未被 TRUNC。
    const kept = try readWhole(a, fpath);
    defer a.free(kept);
    try testing.expectEqualStrings("PRECIOUS\n", kept);
}

test "execute: protected path(.env)拦住 ApplyPatch(不再绕过细粒度权限)" {
    const a = testing.allocator;
    var pb: [256]u8 = undefined;
    // 名为 .env 的 protected 文件(isProtectedPath 命中)。旧版 ApplyPatch 会绕过 protected 直接改。
    const fpath = tt.path(&pb, ".env");
    {
        const fd = pfs.open(fpath.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o644));
        try testing.expect(fd >= 0);
        _ = pfs.write(fd, "SECRET=1\n");
        _ = pfs.close(fd);
    }
    defer pfs.unlinkPath(fpath.ptr) catch {};

    const permission = @import("metacodes-guard").permission_root;
    var pctx = permission.createContext(.default, a); // 非 bypass → 权限门生效
    var ctx = ToolContext.simple(a);
    ctx.cwd_abs = "/";
    ctx.permission_ctx = &pctx;
    const patch_body = try std.fmt.allocPrint(a, "*** Begin Patch\\n*** Update File: {s}\\n@@\\n-SECRET=1\\n+SECRET=2\\n*** End Patch\\n", .{fpath});
    defer a.free(patch_body);
    const args = try std.fmt.allocPrint(a, "{{\"patch\":\"{s}\"}}", .{patch_body});
    defer a.free(args);

    try testing.expectError(error.PermissionDenied, execute(&ctx, args));
    // 文件未被改(protected 在 phase 2 前拦下)。
    const kept = try readWhole(a, fpath);
    defer a.free(kept);
    try testing.expectEqualStrings("SECRET=1\n", kept);
}

fn expectPatchDenied(a: std.mem.Allocator, root: []const u8, patch: []const u8) !void {
    const permission = @import("metacodes-guard").permission_root;
    var pctx = permission.createContext(.accept_edits, a);
    var ctx = ToolContext.simple(a);
    ctx.cwd_abs = root;
    ctx.resolve_relative_paths = true;
    ctx.permission_ctx = &pctx;
    const args = try std.json.Stringify.valueAlloc(a, .{ .patch = patch }, .{});
    defer a.free(args);
    const applied = execute(&ctx, args) catch |err| {
        if (err == error.PermissionDenied) return;
        std.debug.print("patch failed with {s} instead of a denial:\n{s}\n", .{ @errorName(err), patch });
        return err;
    };
    a.free(applied);
    std.debug.print("patch was applied:\n{s}\n", .{patch});
    return error.TestExpectedPermissionDenied;
}

fn expectFileHolds(dir: std.Io.Dir, sub_path: []const u8, expected: []const u8) !void {
    var buf: [256]u8 = undefined;
    const got = try dir.readFile(testing.io, sub_path, &buf);
    try testing.expectEqualStrings(expected, got);
}

fn expectLandingFailureRestores(comptime first_patch: []const u8, first_path: []const u8, expected: ?[]const u8) !void {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    if (expected) |bytes| try tmp.dir.writeFile(testing.io, .{ .sub_path = first_path, .data = bytes });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "later.txt", .data = "later\n" });
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    var detail: ?[]const u8 = null;
    defer if (detail) |value| a.free(value);
    var ctx = ToolContext.simple(a);
    ctx.cwd_abs = root;
    ctx.resolve_relative_paths = true;
    ctx.error_detail = &detail;
    const patch = first_patch ++ "*** Update File: later.txt\n@@\n-later\n+changed\n*** End Patch\n";
    const args = try std.json.Stringify.valueAlloc(a, .{ .patch = patch }, .{});
    defer a.free(args);
    fail_landing_index_for_test = 1;
    defer fail_landing_index_for_test = null;
    try testing.expectError(error.WriteError, execute(&ctx, args));
    if (expected) |bytes| {
        try expectFileHolds(tmp.dir, first_path, bytes);
    } else {
        try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, first_path, .{}));
    }
    try expectFileHolds(tmp.dir, "later.txt", "later\n");
    try testing.expect(detail != null);
}

test "landing failure restores an earlier modified file" {
    try expectLandingFailureRestores("*** Begin Patch\n*** Update File: first.txt\n@@\n-original\n+changed\n", "first.txt", "original\n");
}

test "landing failure restores an earlier deleted file" {
    try expectLandingFailureRestores("*** Begin Patch\n*** Delete File: first.txt\n", "first.txt", "original\n");
}

test "landing failure removes an earlier created file" {
    try expectLandingFailureRestores("*** Begin Patch\n*** Add File: first.txt\n+created\n", "first.txt", null);
}

test "landing failure removes a partially written new file" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    filesystem.write_faults_for_test = .initOne(.extend);
    defer filesystem.write_faults_for_test = .initEmpty();
    try testing.expectError(error.WriteError, applyIn(a, root, null, "*** Begin Patch\n*** Add File: partial.txt\n+created\n*** End Patch\n"));
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, "partial.txt", .{}));
}

test "landing failure removes a new move target after a later move step fails" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "source.sh", .data = "echo old\n" });
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    const source = try std.fs.path.joinZ(a, &.{ root, "source.sh" });
    defer a.free(source);
    try testing.expectEqual(@as(c_int, 0), pfs.chmod(source.ptr, 0o750));
    fchmod_errno_for_test = .IO;
    defer fchmod_errno_for_test = null;
    try testing.expectError(error.WriteError, applyIn(a, root, null, "*** Begin Patch\n*** Update File: source.sh\n*** Move to: target.sh\n@@\n-echo old\n+echo new\n*** End Patch\n"));
    try expectFileHolds(tmp.dir, "source.sh", "echo old\n");
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, "target.sh", .{}));
}

test "landing failure restores an earlier deleted symlink" {
    try testLandingDeletedLink(null, true);
}

test "landing failure restores an earlier deleted symlink with relative unsandboxed paths" {
    try testLandingDeletedLink(null, false);
}

test "landing failure restores an earlier deleted symlink in the sandbox" {
    const guard = @import("metacodes-guard").sandbox;
    if (comptime !guard.filesystem_helper.supported) return error.SkipZigTest;
    if (!guard.exec.hostSupported()) return error.SkipZigTest;
    const sandbox: SandboxSettings = .{ .enabled = true, .fail_if_unavailable = true };
    try testLandingDeletedLink(&sandbox, true);
}

fn testLandingDeletedLink(sandbox: ?*const SandboxSettings, resolve_relative_paths: bool) !void {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "target.txt", .data = "target\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "later.txt", .data = "later\n" });
    try tmp.dir.symLink(testing.io, "target.txt", "link.txt", .{});
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    var ctx = ToolContext.simple(a);
    ctx.cwd_abs = root;
    ctx.resolve_relative_paths = resolve_relative_paths;
    ctx.sandbox = sandbox;
    const args = try std.json.Stringify.valueAlloc(a, .{ .patch = "*** Begin Patch\n*** Delete File: link.txt\n*** Update File: later.txt\n@@\n-later\n+changed\n*** End Patch\n" }, .{});
    defer a.free(args);
    fail_landing_index_for_test = 1;
    defer fail_landing_index_for_test = null;
    try testing.expectError(error.WriteError, execute(&ctx, args));
    var link_buf: [256]u8 = undefined;
    try testing.expectEqualStrings("target.txt", link_buf[0..try tmp.dir.readLink(testing.io, "link.txt", &link_buf)]);
    try expectFileHolds(tmp.dir, "target.txt", "target\n");
    try expectFileHolds(tmp.dir, "later.txt", "later\n");
    const names = try entryNames(a, tmp.dir);
    defer a.free(names);
    try testing.expectEqualStrings("later.txt link.txt target.txt", names);
}

test "landing failure fixture permits an ordinary sandboxed symlink delete" {
    const guard = @import("metacodes-guard").sandbox;
    if (comptime !guard.filesystem_helper.supported) return error.SkipZigTest;
    if (!guard.exec.hostSupported()) return error.SkipZigTest;
    const sandbox: SandboxSettings = .{ .enabled = true, .fail_if_unavailable = true };
    try testOrdinaryDeletedLink(&sandbox, true);
}

test "landing failure fixture permits an ordinary relative unsandboxed symlink delete" {
    try testOrdinaryDeletedLink(null, false);
}

fn testOrdinaryDeletedLink(sandbox: ?*const SandboxSettings, resolve_relative_paths: bool) !void {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "target.txt", .data = "target\n" });
    try tmp.dir.symLink(testing.io, "target.txt", "link.txt", .{});
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    var ctx = ToolContext.simple(a);
    ctx.cwd_abs = root;
    ctx.resolve_relative_paths = resolve_relative_paths;
    ctx.sandbox = sandbox;
    const args = try std.json.Stringify.valueAlloc(a, .{ .patch = "*** Begin Patch\n*** Delete File: link.txt\n*** End Patch\n" }, .{});
    defer a.free(args);
    const result = try execute(&ctx, args);
    defer a.free(result);
    try testing.expect(std.mem.indexOf(u8, result, "\"success\":true") != null);
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, "link.txt", .{}));
    try expectFileHolds(tmp.dir, "target.txt", "target\n");
    const names = try entryNames(a, tmp.dir);
    defer a.free(names);
    try testing.expectEqualStrings("target.txt", names);
}

test "landing failure during backup cleanup reports a link that cannot be recovered" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "target.txt", .data = "target\n" });
    try tmp.dir.symLink(testing.io, "target.txt", "first.txt", .{});
    try tmp.dir.symLink(testing.io, "target.txt", "second.txt", .{});
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    var detail: ?[]const u8 = null;
    defer if (detail) |value| a.free(value);
    var ctx = ToolContext.simple(a);
    ctx.cwd_abs = root;
    ctx.resolve_relative_paths = true;
    ctx.error_detail = &detail;
    const args = try std.json.Stringify.valueAlloc(a, .{ .patch = "*** Begin Patch\n*** Delete File: first.txt\n*** Delete File: second.txt\n*** End Patch\n" }, .{});
    defer a.free(args);
    fail_backup_cleanup_after_for_test = 1;
    defer fail_backup_cleanup_after_for_test = null;
    try testing.expectError(error.WriteError, execute(&ctx, args));
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, "first.txt", .{}));
    var link_buf: [256]u8 = undefined;
    try testing.expectEqualStrings("target.txt", link_buf[0..try tmp.dir.readLink(testing.io, "second.txt", &link_buf)]);
    try testing.expect(detail != null);
    try testing.expect(std.mem.indexOf(u8, detail.?, "Recovery failed") != null);
    try testing.expect(std.mem.indexOf(u8, detail.?, "first.txt") != null);
    try testing.expect(std.mem.indexOf(u8, detail.?, "metacodes-rollback") != null);
}

test "landing failure keeps a concurrent replacement of an earlier creation" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "prior.txt", .data = "before\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "replacement.txt", .data = "actor\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "later.txt", .data = "later\n" });
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    const replacement = try std.fs.path.joinZ(a, &.{ root, "replacement.txt" });
    defer a.free(replacement);
    const created = try std.fs.path.joinZ(a, &.{ root, "created.txt" });
    defer a.free(created);
    var detail: ?[]const u8 = null;
    defer if (detail) |value| a.free(value);
    var ctx = ToolContext.simple(a);
    ctx.cwd_abs = root;
    ctx.resolve_relative_paths = true;
    ctx.error_detail = &detail;
    const patch = "*** Begin Patch\n*** Update File: prior.txt\n@@\n-before\n+after\n*** Add File: created.txt\n+patch\n*** Update File: later.txt\n@@\n-later\n+changed\n*** End Patch\n";
    const args = try std.json.Stringify.valueAlloc(a, .{ .patch = patch }, .{});
    defer a.free(args);
    fail_landing_index_for_test = 2;
    defer fail_landing_index_for_test = null;
    replace_created_for_test = .{ .from = replacement, .to = created };
    defer replace_created_for_test = null;
    landing_failure_hook_for_test = testReplaceCreated;
    defer landing_failure_hook_for_test = null;
    replacement_done_for_test = false;
    try testing.expectError(error.WriteError, execute(&ctx, args));
    try testing.expect(replacement_done_for_test);
    try expectFileHolds(tmp.dir, "prior.txt", "before\n");
    try expectFileHolds(tmp.dir, "created.txt", "actor\n");
    try expectFileHolds(tmp.dir, "later.txt", "later\n");
    try testing.expect(detail != null);
    try testing.expect(std.mem.indexOf(u8, detail.?, "Recovery failed") != null);
    try testing.expect(std.mem.indexOf(u8, detail.?, "created.txt") != null);
}

test "landing failure refuses a swapped symlink before stashing it" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "target.txt", .data = "target\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "replacement.txt", .data = "actor\n" });
    try tmp.dir.symLink(testing.io, "target.txt", "link.txt", .{});
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    const replacement = try std.fs.path.joinZ(a, &.{ root, "replacement.txt" });
    defer a.free(replacement);
    const link = try std.fs.path.joinZ(a, &.{ root, "link.txt" });
    defer a.free(link);
    var detail: ?[]const u8 = null;
    defer if (detail) |value| a.free(value);
    var ctx = ToolContext.simple(a);
    ctx.cwd_abs = root;
    ctx.resolve_relative_paths = true;
    ctx.error_detail = &detail;
    const args = try std.json.Stringify.valueAlloc(a, .{ .patch = "*** Begin Patch\n*** Delete File: link.txt\n*** End Patch\n" }, .{});
    defer a.free(args);
    replace_created_for_test = .{ .from = replacement, .to = link };
    defer replace_created_for_test = null;
    replacement_done_for_test = false;
    before_stash_hook_for_test = testReplaceCreated;
    defer before_stash_hook_for_test = null;
    try testing.expectError(error.WriteError, execute(&ctx, args));
    try testing.expect(replacement_done_for_test);
    try expectFileHolds(tmp.dir, "link.txt", "actor\n");
    try expectFileHolds(tmp.dir, "target.txt", "target\n");
    const names = try entryNames(a, tmp.dir);
    defer a.free(names);
    try testing.expectEqualStrings("link.txt target.txt", names);
    try testing.expect(detail != null);
    try testing.expect(std.mem.indexOf(u8, detail.?, "Recovery failed") != null);
}

test "landing failure refuses a symlink whose parent moved to a protected path" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "safe");
    try tmp.dir.createDirPath(testing.io, ".git");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "target.txt", .data = "target\n" });
    try tmp.dir.symLink(testing.io, "../target.txt", "safe/link.txt", .{});
    try tmp.dir.symLink(testing.io, "safe", "entry", .{ .is_directory = true });
    try tmp.dir.symLink(testing.io, ".git", "alternate", .{ .is_directory = true });
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    const link_from = try std.fs.path.joinZ(a, &.{ root, "safe/link.txt" });
    defer a.free(link_from);
    const link_to = try std.fs.path.joinZ(a, &.{ root, ".git/link.txt" });
    defer a.free(link_to);
    const parent_from = try std.fs.path.joinZ(a, &.{ root, "alternate" });
    defer a.free(parent_from);
    const parent_to = try std.fs.path.joinZ(a, &.{ root, "entry" });
    defer a.free(parent_to);
    var detail: ?[]const u8 = null;
    defer if (detail) |value| a.free(value);
    var ctx = ToolContext.simple(a);
    ctx.cwd_abs = root;
    ctx.resolve_relative_paths = true;
    ctx.error_detail = &detail;
    const args = try std.json.Stringify.valueAlloc(a, .{ .patch = "*** Begin Patch\n*** Delete File: entry/link.txt\n*** End Patch\n" }, .{});
    defer a.free(args);
    parent_swap_for_test = .{ .link_from = link_from, .link_to = link_to, .parent_from = parent_from, .parent_to = parent_to };
    defer parent_swap_for_test = null;
    replacement_done_for_test = false;
    before_stash_hook_for_test = testSwapLinkParent;
    defer before_stash_hook_for_test = null;
    try testing.expectError(error.PermissionDenied, execute(&ctx, args));
    try testing.expect(replacement_done_for_test);
    var link_buf: [256]u8 = undefined;
    try testing.expectEqualStrings("../target.txt", link_buf[0..try tmp.dir.readLink(testing.io, ".git/link.txt", &link_buf)]);
    try expectFileHolds(tmp.dir, "entry/link.txt", "target\n");
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, "safe/link.txt", .{}));
    const names = try entryNames(a, tmp.dir);
    defer a.free(names);
    try testing.expectEqualStrings(".git entry safe target.txt", names);
    try testing.expect(detail != null);
    try testing.expect(std.mem.indexOf(u8, detail.?, "Recovery failed") != null);
}

test "strict no-overwrite rename refuses an existing destination even without renameNoReplace and succeeds when free" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "source.txt", .data = "patch\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "destination.txt", .data = "actor\n" });
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    const source = try std.fs.path.joinZ(a, &.{ root, "source.txt" });
    defer a.free(source);
    const destination = try std.fs.path.joinZ(a, &.{ root, "destination.txt" });
    defer a.free(destination);
    const free_dest = try std.fs.path.joinZ(a, &.{ root, "free.txt" });
    defer a.free(free_dest);
    try testing.expect(!pfs.renameNoOverwrite(source.ptr, destination.ptr));
    try expectFileHolds(tmp.dir, "source.txt", "patch\n");
    try expectFileHolds(tmp.dir, "destination.txt", "actor\n");
    pfs.rename_no_replace_unsupported_for_test = true;
    defer pfs.rename_no_replace_unsupported_for_test = false;
    try testing.expect(!pfs.renameNoOverwrite(source.ptr, destination.ptr));
    try expectFileHolds(tmp.dir, "source.txt", "patch\n");
    try expectFileHolds(tmp.dir, "destination.txt", "actor\n");
    try testing.expect(pfs.renameNoOverwrite(source.ptr, free_dest.ptr));
    try expectFileHolds(tmp.dir, "free.txt", "patch\n");
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, "source.txt", .{}));
    try testing.expect(pfs.renameFresh(free_dest.ptr, destination.ptr));
    try expectFileHolds(tmp.dir, "destination.txt", "patch\n");
}

test "deleting a symlink succeeds when renameNoReplace is unsupported" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "target.txt", .data = "target\n" });
    try tmp.dir.symLink(testing.io, "target.txt", "link.txt", .{});
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    pfs.rename_no_replace_unsupported_for_test = true;
    defer pfs.rename_no_replace_unsupported_for_test = false;
    const res = try applyIn(a, root, null, "*** Begin Patch\n*** Delete File: link.txt\n*** End Patch\n");
    defer a.free(res);
    try testing.expect(std.mem.indexOf(u8, res, "\"success\":true") != null);
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, "link.txt", .{}));
    try expectFileHolds(tmp.dir, "target.txt", "target\n");
    const names = try entryNames(a, tmp.dir);
    defer a.free(names);
    try testing.expectEqualStrings("target.txt", names);
}

test "multi-file rollback restores modified, deleted, moved, and symlink files when renameNoReplace is unsupported" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "modified.txt", .data = "before\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "deleted.txt", .data = "keep\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "move_src.txt", .data = "old\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "target.txt", .data = "target\n" });
    try tmp.dir.symLink(testing.io, "target.txt", "link.txt", .{});
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "later.txt", .data = "later\n" });
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    const patch = "*** Begin Patch\n*** Update File: modified.txt\n@@\n-before\n+after\n*** Delete File: deleted.txt\n*** Update File: move_src.txt\n*** Move to: move_dst.txt\n@@\n-old\n+new\n*** Delete File: link.txt\n*** Update File: later.txt\n@@\n-later\n+changed\n*** End Patch\n";
    pfs.rename_no_replace_unsupported_for_test = true;
    defer pfs.rename_no_replace_unsupported_for_test = false;
    fail_landing_index_for_test = 4;
    defer fail_landing_index_for_test = null;
    try testing.expectError(error.WriteError, applyIn(a, root, null, patch));
    try expectFileHolds(tmp.dir, "modified.txt", "before\n");
    try expectFileHolds(tmp.dir, "deleted.txt", "keep\n");
    try expectFileHolds(tmp.dir, "move_src.txt", "old\n");
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, "move_dst.txt", .{}));
    var link_buf: [256]u8 = undefined;
    try testing.expectEqualStrings("target.txt", link_buf[0..try tmp.dir.readLink(testing.io, "link.txt", &link_buf)]);
    try expectFileHolds(tmp.dir, "target.txt", "target\n");
    try expectFileHolds(tmp.dir, "later.txt", "later\n");
    const names = try entryNames(a, tmp.dir);
    defer a.free(names);
    try testing.expectEqualStrings("deleted.txt later.txt link.txt modified.txt move_src.txt target.txt", names);
}

test "rollback refuses to overwrite a file created at a stashed symlink path when renameNoReplace is unsupported" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "target.txt", .data = "target\n" });
    try tmp.dir.symLink(testing.io, "target.txt", "link.txt", .{});
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "later.txt", .data = "later\n" });
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    const link_z = try std.fs.path.joinZ(a, &.{ root, "link.txt" });
    defer a.free(link_z);
    var detail: ?[]const u8 = null;
    defer if (detail) |value| a.free(value);
    var ctx = ToolContext.simple(a);
    ctx.cwd_abs = root;
    ctx.resolve_relative_paths = true;
    ctx.error_detail = &detail;
    const args = try std.json.Stringify.valueAlloc(a, .{ .patch = "*** Begin Patch\n*** Delete File: link.txt\n*** Update File: later.txt\n@@\n-later\n+changed\n*** End Patch\n" }, .{});
    defer a.free(args);
    pfs.rename_no_replace_unsupported_for_test = true;
    defer pfs.rename_no_replace_unsupported_for_test = false;
    fail_landing_index_for_test = 1;
    defer fail_landing_index_for_test = null;
    modify_path_for_test = link_z;
    modify_bytes_for_test = "external\n";
    modify_create_for_test = true;
    modify_done_for_test = false;
    defer modify_path_for_test = null;
    defer modify_bytes_for_test = null;
    defer modify_create_for_test = false;
    landing_failure_hook_for_test = testModifyInPlace;
    defer landing_failure_hook_for_test = null;
    try testing.expectError(error.WriteError, execute(&ctx, args));
    try testing.expect(modify_done_for_test);
    try expectFileHolds(tmp.dir, "link.txt", "external\n");
    try expectFileHolds(tmp.dir, "target.txt", "target\n");
    try expectFileHolds(tmp.dir, "later.txt", "later\n");
    try testing.expect(detail != null);
    try testing.expect(std.mem.indexOf(u8, detail.?, "Recovery failed") != null);
    try testing.expect(std.mem.indexOf(u8, detail.?, "link.txt") != null);
    try testing.expect(std.mem.indexOf(u8, detail.?, "metacodes-rollback") != null);
    const backup = extractSavedBackupPath(detail.?) orelse return error.TestUnexpectedResult;
    var link_buf: [256]u8 = undefined;
    try testing.expectEqualStrings("target.txt", link_buf[0..try tmp.dir.readLink(testing.io, std.fs.path.basename(backup), &link_buf)]);
}

test "landing failure restores modified and deleted files and removes a creation" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "modified.txt", .data = "before\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "deleted.txt", .data = "keep\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "later.txt", .data = "later\n" });
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    const patch = "*** Begin Patch\n*** Update File: modified.txt\n@@\n-before\n+after\n*** Delete File: deleted.txt\n*** Add File: created.txt\n+new\n*** Update File: later.txt\n@@\n-later\n+changed\n*** End Patch\n";
    const deleted_z = try std.fs.path.joinZ(a, &.{ root, "deleted.txt" });
    defer a.free(deleted_z);
    if (comptime @import("builtin").os.tag != .windows) try testing.expectEqual(@as(c_int, 0), pfs.chmod(deleted_z.ptr, 0o750));
    const args = try std.json.Stringify.valueAlloc(a, .{ .patch = patch }, .{});
    defer a.free(args);
    fail_landing_index_for_test = 3;
    defer fail_landing_index_for_test = null;
    var ctx = ToolContext.simple(a);
    ctx.cwd_abs = root;
    ctx.resolve_relative_paths = true;
    try testing.expectError(error.WriteError, execute(&ctx, args));
    try expectFileHolds(tmp.dir, "modified.txt", "before\n");
    try expectFileHolds(tmp.dir, "deleted.txt", "keep\n");
    if (comptime @import("builtin").os.tag != .windows) try testing.expectEqual(@as(?u32, 0o750), pfs.statMode(deleted_z.ptr, true).? & 0o7777);
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, "created.txt", .{}));
    try expectFileHolds(tmp.dir, "later.txt", "later\n");
}

var modify_path_for_test: ?[:0]const u8 = null;
var modify_bytes_for_test: ?[]const u8 = null;
var modify_create_for_test = false;
var modify_done_for_test = false;
var chmod_dir_for_test: ?[:0]const u8 = null;
var chmod_dir_mode_for_test: c_uint = 0;

fn testModifyInPlace() void {
    const path = modify_path_for_test orelse return;
    const bytes = modify_bytes_for_test orelse return;
    const flags: pfs.O = if (modify_create_for_test)
        .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }
    else
        .{ .ACCMODE = .WRONLY, .TRUNC = true };
    const fd = pfs.open(path.ptr, flags, @as(c_uint, 0o644));
    if (fd < 0) return;
    defer pfs.close(fd);
    modify_done_for_test = pfs.writeAll(fd, bytes);
}

fn testChmodDir() void {
    const dir = chmod_dir_for_test orelse return;
    modify_done_for_test = pfs.chmod(dir.ptr, chmod_dir_mode_for_test) == 0;
}

fn extractSavedBackupPath(detail: []const u8) ?[]const u8 {
    const marker = "original saved at '";
    const start = (std.mem.indexOf(u8, detail, marker) orelse return null) + marker.len;
    const end = std.mem.indexOfScalarPos(u8, detail, start, '\'') orelse return null;
    return detail[start..end];
}

test "landing failure refuses to overwrite an updated file modified externally in place and backs up original bytes" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "first.txt", .data = "original\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "later.txt", .data = "later\n" });
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    const first_z = try std.fs.path.joinZ(a, &.{ root, "first.txt" });
    defer a.free(first_z);
    var detail: ?[]const u8 = null;
    defer if (detail) |value| a.free(value);
    var ctx = ToolContext.simple(a);
    ctx.cwd_abs = root;
    ctx.resolve_relative_paths = true;
    ctx.error_detail = &detail;
    const args = try std.json.Stringify.valueAlloc(a, .{ .patch = "*** Begin Patch\n*** Update File: first.txt\n@@\n-original\n+changed!\n*** Update File: later.txt\n@@\n-later\n+changed\n*** End Patch\n" }, .{});
    defer a.free(args);
    fail_landing_index_for_test = 1;
    defer fail_landing_index_for_test = null;
    modify_path_for_test = first_z;
    modify_bytes_for_test = "EXTERNAL\n";
    modify_create_for_test = false;
    modify_done_for_test = false;
    defer modify_path_for_test = null;
    defer modify_bytes_for_test = null;
    landing_failure_hook_for_test = testModifyInPlace;
    defer landing_failure_hook_for_test = null;
    try testing.expectError(error.WriteError, execute(&ctx, args));
    try testing.expect(modify_done_for_test);
    try expectFileHolds(tmp.dir, "first.txt", "EXTERNAL\n");
    try expectFileHolds(tmp.dir, "later.txt", "later\n");
    try testing.expect(detail != null);
    try testing.expect(std.mem.indexOf(u8, detail.?, "first.txt") != null);
    try testing.expect(std.mem.indexOf(u8, detail.?, "externally modified") != null);
    const backup = extractSavedBackupPath(detail.?) orelse return error.TestUnexpectedResult;
    const backup_z = try a.dupeZ(u8, backup);
    defer a.free(backup_z);
    const saved = try readWhole(a, backup_z);
    defer a.free(saved);
    try testing.expectEqualStrings("original\n", saved);
    if (comptime @import("builtin").os.tag != .windows) {
        try testing.expectEqual(@as(?u32, 0o600), if (pfs.statMode(backup_z.ptr, false)) |m| m & 0o7777 else null);
    }
}

test "landing failure refuses to overwrite a path recreated externally after deletion and backs up original bytes" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "deleted.txt", .data = "original\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "later.txt", .data = "later\n" });
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    const deleted_z = try std.fs.path.joinZ(a, &.{ root, "deleted.txt" });
    defer a.free(deleted_z);
    var detail: ?[]const u8 = null;
    defer if (detail) |value| a.free(value);
    var ctx = ToolContext.simple(a);
    ctx.cwd_abs = root;
    ctx.resolve_relative_paths = true;
    ctx.error_detail = &detail;
    const args = try std.json.Stringify.valueAlloc(a, .{ .patch = "*** Begin Patch\n*** Delete File: deleted.txt\n*** Update File: later.txt\n@@\n-later\n+changed\n*** End Patch\n" }, .{});
    defer a.free(args);
    fail_landing_index_for_test = 1;
    defer fail_landing_index_for_test = null;
    modify_path_for_test = deleted_z;
    modify_bytes_for_test = "recreated\n";
    modify_create_for_test = true;
    modify_done_for_test = false;
    defer modify_path_for_test = null;
    defer modify_bytes_for_test = null;
    defer modify_create_for_test = false;
    landing_failure_hook_for_test = testModifyInPlace;
    defer landing_failure_hook_for_test = null;
    try testing.expectError(error.WriteError, execute(&ctx, args));
    try testing.expect(modify_done_for_test);
    try expectFileHolds(tmp.dir, "deleted.txt", "recreated\n");
    try expectFileHolds(tmp.dir, "later.txt", "later\n");
    try testing.expect(detail != null);
    try testing.expect(std.mem.indexOf(u8, detail.?, "deleted.txt") != null);
    try testing.expect(std.mem.indexOf(u8, detail.?, "externally modified") != null);
    const backup = extractSavedBackupPath(detail.?) orelse return error.TestUnexpectedResult;
    const backup_z = try a.dupeZ(u8, backup);
    defer a.free(backup_z);
    const saved = try readWhole(a, backup_z);
    defer a.free(saved);
    try testing.expectEqualStrings("original\n", saved);
}

test "landing failure refuses to delete a newly created file modified externally in place" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "later.txt", .data = "later\n" });
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    const created_z = try std.fs.path.joinZ(a, &.{ root, "created.txt" });
    defer a.free(created_z);
    var detail: ?[]const u8 = null;
    defer if (detail) |value| a.free(value);
    var ctx = ToolContext.simple(a);
    ctx.cwd_abs = root;
    ctx.resolve_relative_paths = true;
    ctx.error_detail = &detail;
    const args = try std.json.Stringify.valueAlloc(a, .{ .patch = "*** Begin Patch\n*** Add File: created.txt\n+patch\n*** Update File: later.txt\n@@\n-later\n+changed\n*** End Patch\n" }, .{});
    defer a.free(args);
    fail_landing_index_for_test = 1;
    defer fail_landing_index_for_test = null;
    modify_path_for_test = created_z;
    modify_bytes_for_test = "other\n";
    modify_create_for_test = false;
    modify_done_for_test = false;
    defer modify_path_for_test = null;
    defer modify_bytes_for_test = null;
    landing_failure_hook_for_test = testModifyInPlace;
    defer landing_failure_hook_for_test = null;
    try testing.expectError(error.WriteError, execute(&ctx, args));
    try testing.expect(modify_done_for_test);
    try expectFileHolds(tmp.dir, "created.txt", "other\n");
    try expectFileHolds(tmp.dir, "later.txt", "later\n");
    try testing.expect(detail != null);
    try testing.expect(std.mem.indexOf(u8, detail.?, "created.txt") != null);
    try testing.expect(std.mem.indexOf(u8, detail.?, "externally modified") != null);
}

test "landing failure saves original bytes to a fallback backup when the target directory is unwritable" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    if (std.c.geteuid() == 0) return error.SkipZigTest;
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "sub");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "sub/deleted.txt", .data = "original\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "later.txt", .data = "later\n" });
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    const sub_z = try std.fs.path.joinZ(a, &.{ root, "sub" });
    defer a.free(sub_z);
    defer _ = pfs.chmod(sub_z.ptr, 0o700);
    var detail: ?[]const u8 = null;
    defer if (detail) |value| a.free(value);
    var ctx = ToolContext.simple(a);
    ctx.cwd_abs = root;
    ctx.resolve_relative_paths = true;
    ctx.error_detail = &detail;
    const args = try std.json.Stringify.valueAlloc(a, .{ .patch = "*** Begin Patch\n*** Delete File: sub/deleted.txt\n*** Update File: later.txt\n@@\n-later\n+changed\n*** End Patch\n" }, .{});
    defer a.free(args);
    fail_landing_index_for_test = 1;
    defer fail_landing_index_for_test = null;
    chmod_dir_for_test = sub_z;
    chmod_dir_mode_for_test = 0o500;
    modify_done_for_test = false;
    defer chmod_dir_for_test = null;
    landing_failure_hook_for_test = testChmodDir;
    defer landing_failure_hook_for_test = null;
    try testing.expectError(error.WriteError, execute(&ctx, args));
    try testing.expect(modify_done_for_test);
    try testing.expect(detail != null);
    try testing.expect(std.mem.indexOf(u8, detail.?, "Recovery failed") != null);
    try testing.expect(std.mem.indexOf(u8, detail.?, "sub/deleted.txt") != null);
    const backup = extractSavedBackupPath(detail.?) orelse return error.TestUnexpectedResult;
    const backup_z = try a.dupeZ(u8, backup);
    defer a.free(backup_z);
    defer pfs.unlinkPath(backup_z.ptr) catch {};
    const saved = try readWhole(a, backup_z);
    defer a.free(saved);
    try testing.expectEqualStrings("original\n", saved);
    try testing.expectEqual(@as(?u32, 0o600), if (pfs.statMode(backup_z.ptr, false)) |m| m & 0o7777 else null);
}

test "landing failure restores the original letter case and bytes of a case-only rename" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    if (!try foldsCase(tmp.dir)) return error.SkipZigTest;
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "readme.md", .data = "title\nbody\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "later.txt", .data = "later\n" });
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    var detail: ?[]const u8 = null;
    defer if (detail) |value| a.free(value);
    var ctx = ToolContext.simple(a);
    ctx.cwd_abs = root;
    ctx.resolve_relative_paths = true;
    ctx.error_detail = &detail;
    const args = try std.json.Stringify.valueAlloc(a, .{ .patch = "*** Begin Patch\n*** Update File: readme.md\n*** Move to: README.md\n@@\n-title\n+Title\n*** Update File: later.txt\n@@\n-later\n+changed\n*** End Patch\n" }, .{});
    defer a.free(args);
    fail_landing_index_for_test = 1;
    defer fail_landing_index_for_test = null;
    try testing.expectError(error.WriteError, execute(&ctx, args));
    const names = try entryNames(a, tmp.dir);
    defer a.free(names);
    try testing.expectEqualStrings("later.txt readme.md", names);
    try expectFileHolds(tmp.dir, "readme.md", "title\nbody\n");
    try expectFileHolds(tmp.dir, "later.txt", "later\n");
}

test "landing failure restores the exact on-disk letter case when the patch spelled a case-only rename source differently" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    if (!try foldsCase(tmp.dir)) return error.SkipZigTest;
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "Readme.md", .data = "title\nbody\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "later.txt", .data = "later\n" });
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    var detail: ?[]const u8 = null;
    defer if (detail) |value| a.free(value);
    var ctx = ToolContext.simple(a);
    ctx.cwd_abs = root;
    ctx.resolve_relative_paths = true;
    ctx.error_detail = &detail;
    const args = try std.json.Stringify.valueAlloc(a, .{ .patch = "*** Begin Patch\n*** Update File: readme.md\n*** Move to: README.md\n@@\n-title\n+Title\n*** Update File: later.txt\n@@\n-later\n+changed\n*** End Patch\n" }, .{});
    defer a.free(args);
    fail_landing_index_for_test = 1;
    defer fail_landing_index_for_test = null;
    try testing.expectError(error.WriteError, execute(&ctx, args));
    const names = try entryNames(a, tmp.dir);
    defer a.free(names);
    try testing.expectEqualStrings("Readme.md later.txt", names);
    try expectFileHolds(tmp.dir, "Readme.md", "title\nbody\n");
    try expectFileHolds(tmp.dir, "later.txt", "later\n");
    try testing.expect(detail != null);
    try testing.expect(std.mem.indexOf(u8, detail.?, "Recovery failed") == null);
}

test "failed recovery names every path that may remain changed" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "first.txt", .data = "original\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "later.txt", .data = "later\n" });
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    const patch = "*** Begin Patch\n*** Update File: first.txt\n@@\n-original\n+changed\n*** Update File: later.txt\n@@\n-later\n+changed\n*** Add File: untouched.txt\n+new\n*** End Patch\n";
    const args = try std.json.Stringify.valueAlloc(a, .{ .patch = patch }, .{});
    defer a.free(args);
    var detail: ?[]const u8 = null;
    defer if (detail) |value| a.free(value);
    var ctx = ToolContext.simple(a);
    ctx.cwd_abs = root;
    ctx.resolve_relative_paths = true;
    ctx.error_detail = &detail;
    fail_landing_index_for_test = 1;
    defer fail_landing_index_for_test = null;
    fail_recovery_index_for_test = 0;
    defer fail_recovery_index_for_test = null;
    try testing.expectError(error.WriteError, execute(&ctx, args));
    try expectFileHolds(tmp.dir, "first.txt", "changed\n");
    try expectFileHolds(tmp.dir, "later.txt", "later\n");
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, "untouched.txt", .{}));
    try testing.expect(detail != null);
    try testing.expect(std.mem.indexOf(u8, detail.?, "Recovery failed") != null);
    try testing.expect(std.mem.indexOf(u8, detail.?, "first.txt") != null);
    try testing.expect(std.mem.indexOf(u8, detail.?, "Not attempted:") != null);
    try testing.expect(std.mem.indexOf(u8, detail.?, "untouched.txt") != null);
    try testing.expect(std.mem.indexOf(u8, detail.?, "success") == null);
}

test "execute: ApplyPatch refuses a protected file reached through a link, a folded spelling or a move" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, ".kube");
    try tmp.dir.createDirPath(testing.io, ".ssh");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = ".env", .data = "SECRET=keep\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = ".kube/config", .data = "apiVersion: v1\n" });
    try tmp.dir.symLink(testing.io, ".env", "notes.txt", .{});
    try tmp.dir.symLink(testing.io, ".ssh/authorized_keys", "ghost.txt", .{});
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];

    var patches: std.ArrayList([]const u8) = .empty;
    defer patches.deinit(a);
    try patches.appendSlice(a, &.{
        "*** Begin Patch\n*** Update File: notes.txt\n@@\n-SECRET=keep\n+SECRET=pwned\n*** End Patch\n",
        "*** Begin Patch\n*** Add File: ghost.txt\n+ssh-ed25519 AAAA pwned\n*** End Patch\n",
        "*** Begin Patch\n*** Add File: .zpro\u{FB01}le\n+pwned\n*** End Patch\n",
        "*** Begin Patch\n*** Add File: .\u{DF}h/id_rsa\n+pwned\n*** End Patch\n",
        "*** Begin Patch\n*** Update File: .env\n*** Move to: moved.txt\n@@\n-SECRET=keep\n+SECRET=keep\n*** End Patch\n",
    });
    if (tmp.dir.access(testing.io, ".ENV", .{})) |_| {
        try patches.append(a, "*** Begin Patch\n*** Update File: .ENV\n@@\n-SECRET=keep\n+SECRET=pwned\n*** End Patch\n");
    } else |_| {}
    if (tmp.dir.access(testing.io, ".kube/con\u{FB01}g", .{})) |_| {
        try patches.append(a, "*** Begin Patch\n*** Update File: .kube/con\u{FB01}g\n@@\n-apiVersion: v1\n+apiVersion: pwned\n*** End Patch\n");
    } else |_| {}
    var failures: usize = 0;
    for (patches.items) |patch| expectPatchDenied(a, root, patch) catch {
        failures += 1;
    };
    try testing.expectEqual(@as(usize, 0), failures);

    try expectFileHolds(tmp.dir, ".env", "SECRET=keep\n");
    try expectFileHolds(tmp.dir, ".kube/config", "apiVersion: v1\n");
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, ".ssh/authorized_keys", .{}));
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, ".\u{DF}h/id_rsa", .{}));
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, ".zpro\u{FB01}le", .{}));
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, "moved.txt", .{}));
}

test "execute: a deny rule on Write blocks ApplyPatch on a path no protected-path rule names" {
    const a = testing.allocator;
    const permission = @import("metacodes-guard").permission_root;
    const settings_mod = @import("metacodes-guard").permission.settings;
    var deny_write = try settings_mod.buildRuleSet(a, .{ .deny = &.{"Write"} }, .{});
    defer deny_write.deinit();

    var pb: [256]u8 = undefined;
    const fpath = tt.path(&pb, "notes.txt");
    defer pfs.unlinkPath(fpath.ptr) catch {};
    {
        const fd = pfs.open(fpath.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o644));
        try testing.expect(fd >= 0);
        _ = pfs.write(fd, "ORIGINAL\n");
        _ = pfs.close(fd);
    }
    const patch_body = try std.fmt.allocPrint(a, "*** Begin Patch\\n*** Update File: {s}\\n@@\\n-ORIGINAL\\n+CHANGED\\n*** End Patch\\n", .{fpath});
    defer a.free(patch_body);
    const args = try std.fmt.allocPrint(a, "{{\"patch\":\"{s}\"}}", .{patch_body});
    defer a.free(args);

    var pctx = permission.createContext(.default, a);
    pctx.settings = &deny_write;
    var ctx = ToolContext.simple(a);
    ctx.cwd_abs = "/";
    ctx.permission_ctx = &pctx;
    try testing.expectError(error.PermissionDenied, execute(&ctx, args));
    const now = try readWhole(a, fpath);
    defer a.free(now);
    try testing.expectEqualStrings("ORIGINAL\n", now);
}

fn writeFixture(path: [:0]const u8, content: []const u8) !void {
    const fd = pfs.open(path.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o644));
    try testing.expect(fd >= 0);
    defer _ = pfs.close(fd);
    try testing.expect(pfs.writeAll(fd, content));
}

fn patchArgs(a: std.mem.Allocator, patch_body: []const u8) ![]u8 {
    return std.json.Stringify.valueAlloc(a, .{ .patch = patch_body }, .{});
}

test "execute: a deny rule judges each planned path with its exact name, quotes and separators included" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = testing.allocator;
    const permission = @import("metacodes-guard").permission_root;
    const settings_mod = @import("metacodes-guard").permission.settings;
    var deny_locks = try settings_mod.buildRuleSet(a, .{ .deny = &.{"Write(**/*.lock)"} }, .{});
    defer deny_locks.deinit();

    var qb: [256]u8 = undefined;
    const quoted = tt.path(&qb, "q\"x.lock");
    defer pfs.unlinkPath(quoted.ptr) catch {};
    try writeFixture(quoted, "ORIGINAL\n");
    var bb: [256]u8 = undefined;
    const backslashed = tt.path(&bb, "b\\x.lock");
    defer pfs.unlinkPath(backslashed.ptr) catch {};
    try writeFixture(backslashed, "ORIGINAL\n");

    var pctx = permission.createContext(.default, a);
    pctx.settings = &deny_locks;
    var ctx = ToolContext.simple(a);
    ctx.cwd_abs = "/";
    ctx.permission_ctx = &pctx;
    for ([_][:0]const u8{ quoted, backslashed }) |target| {
        const body = try std.fmt.allocPrint(a, "*** Begin Patch\n*** Update File: {s}\n@@\n-ORIGINAL\n+CHANGED\n*** End Patch\n", .{target});
        defer a.free(body);
        const args = try patchArgs(a, body);
        defer a.free(args);
        try testing.expectError(error.PermissionDenied, execute(&ctx, args));
        const now = try readWhole(a, target);
        defer a.free(now);
        try testing.expectEqualStrings("ORIGINAL\n", now);
    }
}

test "execute: a deny rule on the source of a move blocks ApplyPatch" {
    const a = testing.allocator;
    const permission = @import("metacodes-guard").permission_root;
    const settings_mod = @import("metacodes-guard").permission.settings;
    var deny_locks = try settings_mod.buildRuleSet(a, .{ .deny = &.{"Write(**/*.lock)"} }, .{});
    defer deny_locks.deinit();

    var sb: [256]u8 = undefined;
    const source = tt.path(&sb, "moved-source.lock");
    defer pfs.unlinkPath(source.ptr) catch {};
    try writeFixture(source, "ORIGINAL\n");
    var db: [256]u8 = undefined;
    const dest = tt.path(&db, "moved-dest.txt");
    defer pfs.unlinkPath(dest.ptr) catch {};

    const workdir = std.fs.path.dirname(source).?;
    var pctx = permission.createContext(.default, a);
    pctx.settings = &deny_locks;
    pctx.match_ctx = .{ .cwd = workdir, .project_root = workdir, .alloc = a };
    var ctx = ToolContext.simple(a);
    ctx.cwd_abs = workdir;
    ctx.permission_ctx = &pctx;
    const body = try std.fmt.allocPrint(a, "*** Begin Patch\n*** Update File: {s}\n*** Move to: {s}\n@@\n-ORIGINAL\n+CHANGED\n*** End Patch\n", .{ source, dest });
    defer a.free(body);
    const args = try patchArgs(a, body);
    defer a.free(args);
    try testing.expectError(error.PermissionDenied, execute(&ctx, args));
    const now = try readWhole(a, source);
    defer a.free(now);
    try testing.expectEqualStrings("ORIGINAL\n", now);
    try testing.expect(!pfs.exists(dest.ptr));
}

test "execute: bypass gates ApplyPatch under both spellings: a deny rule and a protected path still block" {
    const a = testing.allocator;
    const permission = @import("metacodes-guard").permission_root;
    const settings_mod = @import("metacodes-guard").permission.settings;
    var deny_write = try settings_mod.buildRuleSet(a, .{ .deny = &.{"Write"} }, .{});
    defer deny_write.deinit();

    var pb: [256]u8 = undefined;
    const fpath = tt.path(&pb, ".env");
    defer pfs.unlinkPath(fpath.ptr) catch {};
    const patch_body = try std.fmt.allocPrint(a, "*** Begin Patch\\n*** Update File: {s}\\n@@\\n-SECRET=1\\n+SECRET=2\\n*** End Patch\\n", .{fpath});
    defer a.free(patch_body);
    const args = try std.fmt.allocPrint(a, "{{\"patch\":\"{s}\"}}", .{patch_body});
    defer a.free(args);

    for ([_]struct { mode: @import("metacodes-guard").permission.mode.Mode, deny: bool }{
        .{ .mode = .bypass, .deny = true },
        .{ .mode = .bypass_permissions, .deny = true },
        .{ .mode = .bypass_permissions, .deny = false },
    }) |case| {
        {
            const fd = pfs.open(fpath.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o644));
            try testing.expect(fd >= 0);
            _ = pfs.write(fd, "SECRET=1\n");
            _ = pfs.close(fd);
        }
        var pctx = permission.createContext(case.mode, a);
        if (case.deny) pctx.settings = &deny_write;
        var ctx = ToolContext.simple(a);
        ctx.cwd_abs = "/";
        ctx.permission_ctx = &pctx;
        try testing.expectError(error.PermissionDenied, execute(&ctx, args));
        const now = try readWhole(a, fpath);
        defer a.free(now);
        try testing.expectEqualStrings("SECRET=1\n", now);
    }
}

test "接线: ApplyPatch 在 registry 且 dispatch 路由到它" {
    const tools = @import("../tools.zig");
    try testing.expect(tools.getTool("ApplyPatch") != null);
}

test "接线: ApplyPatch / NotebookEdit 权限类别是 write(不绕过写权限门)" {
    const category = @import("metacodes-guard").permission.category;
    try testing.expect(category.getToolCategory("ApplyPatch") == .write);
    // NotebookEdit 此前落默认 .read(写工具被当只读,plan 模式静默放行)——本轮修进 .write,加断言锁定。
    try testing.expect(category.getToolCategory("NotebookEdit") == .write);
}

test "execute: ApplyPatch denies edits and moves touching session meta.json or session.lock but allows normal project files" {
    const a = testing.allocator;
    const permission = @import("metacodes-guard").permission_root;
    const json_text = @import("metacodes-base").util.json;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "sessions/projects/abcd/0001");
    try tmp.dir.createDirPath(testing.io, "work");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "sessions/projects/abcd/0001/meta.json", .data = "{\"title_guess\":\"keep\"}\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "sessions/projects/abcd/0001/session.lock", .data = "lock\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "work/meta.json", .data = "BEFORE\n" });

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    const sessions = try std.fs.path.join(a, &.{ root, "sessions" });
    defer a.free(sessions);
    const meta = try std.fs.path.join(a, &.{ sessions, "projects", "abcd", "0001", "meta.json" });
    defer a.free(meta);
    const lock = try std.fs.path.join(a, &.{ sessions, "projects", "abcd", "0001", "session.lock" });
    defer a.free(lock);
    const work_meta = try std.fs.path.joinZ(a, &.{ root, "work", "meta.json" });
    defer a.free(work_meta);

    var pctx = permission.createContext(.bypass_permissions, a);
    pctx.sessions_root_abs = sessions;
    var ctx = ToolContext.simple(a);
    ctx.cwd_abs = root;
    ctx.permission_ctx = &pctx;

    const denied_patches = [_][]u8{
        try std.fmt.allocPrint(a, "*** Begin Patch\n*** Update File: {s}\n@@\n-{{\"title_guess\":\"keep\"}}\n+{{\"title_guess\":\"tampered\"}}\n*** End Patch\n", .{meta}),
        try std.fmt.allocPrint(a, "*** Begin Patch\n*** Update File: {s}\n@@\n-lock\n+tampered\n*** End Patch\n", .{lock}),
        try std.fmt.allocPrint(a, "*** Begin Patch\n*** Update File: {s}\n*** Move to: {s}\n@@\n-BEFORE\n+AFTER\n*** End Patch\n", .{ work_meta, meta }),
    };
    defer for (denied_patches) |p| a.free(p);

    for (denied_patches) |patch_text| {
        var json_buf: std.Io.Writer.Allocating = .init(a);
        defer json_buf.deinit();
        try json_buf.writer.writeAll("{\"patch\":");
        try json_text.writeJsonString(&json_buf.writer, patch_text);
        try json_buf.writer.writeByte('}');
        try testing.expectError(error.PermissionDenied, execute(&ctx, json_buf.written()));
    }

    const ok_patch = try std.fmt.allocPrint(a, "*** Begin Patch\n*** Update File: {s}\n@@\n-BEFORE\n+AFTER\n*** End Patch\n", .{work_meta});
    defer a.free(ok_patch);
    var ok_json: std.Io.Writer.Allocating = .init(a);
    defer ok_json.deinit();
    try ok_json.writer.writeAll("{\"patch\":");
    try json_text.writeJsonString(&ok_json.writer, ok_patch);
    try ok_json.writer.writeByte('}');
    const result = try execute(&ctx, ok_json.written());
    defer a.free(result);
    const updated = try readWhole(a, work_meta);
    defer a.free(updated);
    try testing.expectEqualStrings("AFTER\n", updated);
}

fn applyIn(a: std.mem.Allocator, root: []const u8, sandbox: ?*const SandboxSettings, patch: []const u8) ![]u8 {
    var ctx = ToolContext.simple(a);
    ctx.cwd_abs = root;
    ctx.resolve_relative_paths = true;
    ctx.sandbox = sandbox;
    const args = try std.json.Stringify.valueAlloc(a, .{ .patch = patch }, .{});
    defer a.free(args);
    return execute(&ctx, args);
}

fn expectApplied(a: std.mem.Allocator, root: []const u8, sandbox: ?*const SandboxSettings, patch: []const u8) !void {
    const result = try applyIn(a, root, sandbox, patch);
    a.free(result);
}

fn entryNames(a: std.mem.Allocator, dir: std.Io.Dir) ![]u8 {
    var names: std.ArrayList([]const u8) = .empty;
    defer {
        for (names.items) |name| a.free(name);
        names.deinit(a);
    }
    var it = dir.iterate();
    while (try it.next(testing.io)) |entry| try names.append(a, try a.dupe(u8, entry.name));
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.lt);
    return std.mem.join(a, " ", names.items);
}

test "execute: a Move to that names the source again, by the same or an equivalent spelling, edits the file in place" {
    try testMoveOntoItself(null);
}

fn testMoveOntoItself(sandbox: ?*const SandboxSettings) !void {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "same.txt", .data = "alpha\nbeta\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "dot.txt", .data = "alpha\nbeta\n" });
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];

    try expectApplied(a, root, sandbox, "*** Begin Patch\n*** Update File: same.txt\n*** Move to: same.txt\n@@\n-alpha\n+ALPHA\n*** End Patch\n");
    try expectApplied(a, root, sandbox, "*** Begin Patch\n*** Update File: dot.txt\n*** Move to: ./dot.txt\n@@\n-alpha\n+ALPHA\n*** End Patch\n");

    try expectFileHolds(tmp.dir, "same.txt", "ALPHA\nbeta\n");
    try expectFileHolds(tmp.dir, "dot.txt", "ALPHA\nbeta\n");
    const names = try entryNames(a, tmp.dir);
    defer a.free(names);
    try testing.expectEqualStrings("dot.txt same.txt", names);
}

test "execute: a Move to that only changes the letter case of the name renames the file and keeps its contents" {
    try testMoveChangesCase(null);
}

fn testMoveChangesCase(sandbox: ?*const SandboxSettings) !void {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "readme.md", .data = "title\nbody\n" });
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];

    try expectApplied(a, root, sandbox, "*** Begin Patch\n*** Update File: readme.md\n*** Move to: README.md\n@@\n-title\n+Title\n*** End Patch\n");

    const names = try entryNames(a, tmp.dir);
    defer a.free(names);
    try testing.expectEqualStrings("README.md", names);
    try expectFileHolds(tmp.dir, "README.md", "Title\nbody\n");
}

test "execute: a Move to whose directory differs from the source's only in letter case keeps the file" {
    try testMoveDirectoryCase(null);
}

fn testMoveDirectoryCase(sandbox: ?*const SandboxSettings) !void {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "Dir");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "Dir/inner.txt", .data = "alpha\nbeta\n" });
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];

    try expectApplied(a, root, sandbox, "*** Begin Patch\n*** Update File: Dir/inner.txt\n*** Move to: dir/inner.txt\n@@\n-alpha\n+ALPHA\n*** End Patch\n");

    try expectFileHolds(tmp.dir, "dir/inner.txt", "ALPHA\nbeta\n");
}

test "execute: a Move to onto a symbolic link that points back at the source is refused and leaves both untouched" {
    try testMoveOntoLinkToSource(null);
}

fn testMoveOntoLinkToSource(sandbox: ?*const SandboxSettings) !void {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "s_real.txt", .data = "alpha\nbeta\n" });
    tmp.dir.symLink(testing.io, "s_real.txt", "s_link.txt", .{}) catch return error.SkipZigTest;
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];

    var detail: ?[]const u8 = null;
    defer if (detail) |d| a.free(d);
    var ctx = ToolContext.simple(a);
    ctx.cwd_abs = root;
    ctx.resolve_relative_paths = true;
    ctx.sandbox = sandbox;
    ctx.error_detail = &detail;
    const args = try std.json.Stringify.valueAlloc(a, .{ .patch = "*** Begin Patch\n*** Update File: s_real.txt\n*** Move to: s_link.txt\n@@\n-alpha\n+ALPHA\n*** End Patch\n" }, .{});
    defer a.free(args);
    try testing.expectError(error.MoveTargetIsSource, execute(&ctx, args));
    try testing.expect(std.mem.indexOf(u8, detail.?, "symbolic link") != null);

    try expectFileHolds(tmp.dir, "s_real.txt", "alpha\nbeta\n");
    var link_buf: [64]u8 = undefined;
    const link_len = try tmp.dir.readLink(testing.io, "s_link.txt", &link_buf);
    try testing.expectEqualStrings("s_real.txt", link_buf[0..link_len]);
}

test "execute: a Move to onto another hard link of the source leaves the destination with the new contents" {
    try testMoveOntoHardLink(null);
}

fn testMoveOntoHardLink(sandbox: ?*const SandboxSettings) !void {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "h1.txt", .data = "alpha\nbeta\n" });
    tmp.dir.hardLink("h1.txt", tmp.dir, "h2.txt", testing.io, .{}) catch return error.SkipZigTest;
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];

    try expectApplied(a, root, sandbox, "*** Begin Patch\n*** Update File: h1.txt\n*** Move to: h2.txt\n@@\n-alpha\n+ALPHA\n*** End Patch\n");

    const names = try entryNames(a, tmp.dir);
    defer a.free(names);
    try testing.expectEqualStrings("h2.txt", names);
    try expectFileHolds(tmp.dir, "h2.txt", "ALPHA\nbeta\n");
}

test "execute: ApplyPatch on a FIFO returns an error at once, as the file to update and as the file to move onto" {
    try testFifoRefusedAtOnce(null);
}

fn testFifoRefusedAtOnce(sandbox: ?*const SandboxSettings) !void {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "plain.txt", .data = "alpha\n" });
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    const fifo = try std.fs.path.joinZ(a, &.{ root, "pipe.txt" });
    defer a.free(fifo);
    try testing.expectEqual(@as(c_int, 0), pfs.makeFifo(fifo.ptr, 0o600));

    for ([_][]const u8{
        "*** Begin Patch\n*** Update File: pipe.txt\n@@\n-alpha\n+ALPHA\n*** End Patch\n",
        "*** Begin Patch\n*** Update File: plain.txt\n*** Move to: pipe.txt\n@@\n-alpha\n+ALPHA\n*** End Patch\n",
        "*** Begin Patch\n*** Delete File: pipe.txt\n*** End Patch\n",
    }) |patch| {
        try testing.expectError(if (sandbox == null) error.NotRegularFile else error.SandboxAccessDenied, applyIn(a, root, sandbox, patch));
    }
    try expectFileHolds(tmp.dir, "plain.txt", "alpha\n");
    const names = try entryNames(a, tmp.dir);
    defer a.free(names);
    try testing.expectEqualStrings("pipe.txt plain.txt", names);
}

test "execute: two Update File sections for one file apply one after the other" {
    try testSectionsForOneFile(null);
}

fn testSectionsForOneFile(sandbox: ?*const SandboxSettings) !void {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "one\ntwo\nthree\nfour\n" });
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];

    const result = try applyIn(a, root, sandbox, "*** Begin Patch\n*** Update File: a.txt\n@@\n-one\n+ONE\n*** Update File: a.txt\n@@\n-four\n+FOUR\n*** End Patch\n");
    defer a.free(result);
    try testing.expect(std.mem.indexOf(u8, result, "\"modified\":1") != null);
    try expectFileHolds(tmp.dir, "a.txt", "ONE\ntwo\nthree\nFOUR\n");

    const added = try applyIn(a, root, sandbox, "*** Begin Patch\n*** Add File: c.txt\n+first\n*** Update File: c.txt\n@@\n-first\n+FIRST\n+second\n*** End Patch\n");
    defer a.free(added);
    try expectFileHolds(tmp.dir, "c.txt", "FIRST\nsecond\n");
}

test "execute: a section that cannot follow an earlier section for the same file rejects the whole patch" {
    try testSectionsThatConflict(null);
}

fn testSectionsThatConflict(sandbox: ?*const SandboxSettings) !void {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "one\ntwo\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "d.txt", .data = "one\ntwo\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "e1.txt", .data = "one\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "e2.txt", .data = "keep\n" });
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];

    for ([_][]const u8{
        "*** Begin Patch\n*** Update File: a.txt\n@@\n-one\n+ONE\n*** Update File: a.txt\n@@\n-one\n+uno\n*** End Patch\n",
        "*** Begin Patch\n*** Delete File: d.txt\n*** Update File: d.txt\n@@\n-one\n+ONE\n*** End Patch\n",
        "*** Begin Patch\n*** Update File: e1.txt\n*** Move to: new.txt\n@@\n-one\n+ONE\n*** Update File: e2.txt\n*** Move to: new.txt\n@@\n-keep\n+KEEP\n*** End Patch\n",
    }) |patch| {
        if (applyIn(a, root, sandbox, patch)) |result| {
            a.free(result);
            std.debug.print("patch was applied:\n{s}\n", .{patch});
            return error.TestExpectedRejection;
        } else |_| {}
    }
    try expectFileHolds(tmp.dir, "a.txt", "one\ntwo\n");
    try expectFileHolds(tmp.dir, "d.txt", "one\ntwo\n");
    try expectFileHolds(tmp.dir, "e1.txt", "one\n");
    try expectFileHolds(tmp.dir, "e2.txt", "keep\n");
    const names = try entryNames(a, tmp.dir);
    defer a.free(names);
    try testing.expectEqualStrings("a.txt d.txt e1.txt e2.txt", names);
}

test "execute: a case-only Move to that cannot be renamed in one step goes through a temporary name, and a failed second step restores the name" {
    try testRenameInTwoSteps(null);
}

fn testRenameInTwoSteps(sandbox: ?*const SandboxSettings) !void {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "CaseProbe", .data = "" });
    const folds_case = if (tmp.dir.access(testing.io, "caseprobe", .{})) |_| true else |_| false;
    try tmp.dir.deleteFile(testing.io, "CaseProbe");
    if (!folds_case) return error.SkipZigTest;
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];

    filesystem.direct_rename_fails_for_test = true;
    defer filesystem.direct_rename_fails_for_test = false;
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "readme.md", .data = "title\n" });
    try expectApplied(a, root, sandbox, "*** Begin Patch\n*** Update File: readme.md\n*** Move to: README.md\n@@\n-title\n+Title\n*** End Patch\n");
    {
        const names = try entryNames(a, tmp.dir);
        defer a.free(names);
        try testing.expectEqualStrings("README.md", names);
    }
    try expectFileHolds(tmp.dir, "README.md", "Title\n");

    filesystem.second_rename_fails_for_test = true;
    defer filesystem.second_rename_fails_for_test = false;
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "lower.txt", .data = "x\n" });
    try testing.expectError(error.WriteError, applyIn(a, root, sandbox, "*** Begin Patch\n*** Update File: lower.txt\n*** Move to: LOWER.txt\n@@\n-x\n+y\n*** End Patch\n"));
    const names = try entryNames(a, tmp.dir);
    defer a.free(names);
    try testing.expectEqualStrings("README.md lower.txt", names);
    try expectFileHolds(tmp.dir, "lower.txt", "x\n");
}

test "execute: a Move to onto another file that exists and was not read is refused; once read, the move replaces it" {
    try testMoveOntoUnreadFile(null);
}

fn testMoveOntoUnreadFile(sandbox: ?*const SandboxSettings) !void {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "alpha\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "b.txt", .data = "keep\n" });
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    var rs = read_state.ReadState.init(a);
    defer rs.deinit();
    var ctx = ToolContext.simple(a);
    ctx.cwd_abs = root;
    ctx.resolve_relative_paths = true;
    ctx.sandbox = sandbox;
    ctx.read_state = &rs;
    const args = try std.json.Stringify.valueAlloc(a, .{ .patch = "*** Begin Patch\n*** Update File: a.txt\n*** Move to: b.txt\n@@\n-alpha\n+ALPHA\n*** End Patch\n" }, .{});
    defer a.free(args);

    try testing.expectError(error.MoveTargetExists, execute(&ctx, args));
    try expectFileHolds(tmp.dir, "a.txt", "alpha\n");
    try expectFileHolds(tmp.dir, "b.txt", "keep\n");

    a.free(try @import("read.zig").execute(&ctx, "{\"file_path\":\"b.txt\"}"));
    a.free(try execute(&ctx, args));
    const names = try entryNames(a, tmp.dir);
    defer a.free(names);
    try testing.expectEqualStrings("b.txt", names);
    try expectFileHolds(tmp.dir, "b.txt", "ALPHA\n");
}

test "execute: a Move to keeps the permission bits of the file it moves" {
    try testMoveKeepsPermissionBits(null);
}

fn testMoveKeepsPermissionBits(sandbox: ?*const SandboxSettings) !void {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "run.sh", .data = "echo one\n" });
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    const script = try std.fs.path.joinZ(a, &.{ root, "run.sh" });
    defer a.free(script);
    try testing.expectEqual(@as(c_int, 0), pfs.chmod(script.ptr, 0o750));

    try expectApplied(a, root, sandbox, "*** Begin Patch\n*** Update File: run.sh\n*** Move to: bin/start.sh\n@@\n-echo one\n+echo two\n*** End Patch\n");

    const moved = try std.fs.path.joinZ(a, &.{ root, "bin", "start.sh" });
    defer a.free(moved);
    try testing.expectEqual(@as(?u32, 0o750), if (pfs.statMode(moved.ptr, true)) |bits| bits & 0o7777 else null);
    try expectFileHolds(tmp.dir, "bin/start.sh", "echo two\n");
}

test "execute: ApplyPatch leaves every file the engine keeps in a session directory alone, edited, added, deleted or moved over" {
    const a = testing.allocator;
    const permission = @import("metacodes-guard").permission_root;
    const session = "sessions/projects/abcd/0123456789abcdef01234567";
    const engine = [_][]const u8{ "transcript.jsonl", "tool-observations.jsonl", "tool-observations.000001.jsonl", "tool-observations.r.moved.jsonl", "tool-observations.lock", "agentcore.checkpoint", "goal.json", "goal.anchor", "spans.jsonl", "tool-results/sha256/kept.blob" };
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, session ++ "/tool-results/sha256");
    try tmp.dir.createDirPath(testing.io, "work");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "work/mine.txt", .data = "BEFORE\n" });
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    const sessions = try std.fs.path.join(a, &.{ root, "sessions" });
    defer a.free(sessions);
    const mine = try std.fs.path.join(a, &.{ root, "work", "mine.txt" });
    defer a.free(mine);
    var pctx = permission.createContext(.bypass_permissions, a);
    pctx.sessions_root_abs = sessions;
    var ctx = ToolContext.simple(a);
    ctx.cwd_abs = root;
    ctx.permission_ctx = &pctx;

    inline for (engine) |name| {
        const path = try std.fs.path.join(a, &.{ root, session, name });
        defer a.free(path);
        const added = try std.fmt.allocPrint(a, "*** Begin Patch\n*** Add File: {s}\n+tampered\n*** End Patch\n", .{path});
        defer a.free(added);
        try expectSessionPatchDenied(&ctx, added);
        try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, session ++ "/" ++ name, .{}));
        try tmp.dir.writeFile(testing.io, .{ .sub_path = session ++ "/" ++ name, .data = "kept\n" });
        for ([_][]u8{
            try std.fmt.allocPrint(a, "*** Begin Patch\n*** Update File: {s}\n@@\n-kept\n+tampered\n*** End Patch\n", .{path}),
            try std.fmt.allocPrint(a, "*** Begin Patch\n*** Delete File: {s}\n*** End Patch\n", .{path}),
            try std.fmt.allocPrint(a, "*** Begin Patch\n*** Update File: {s}\n*** Move to: {s}\n@@\n-BEFORE\n+AFTER\n*** End Patch\n", .{ mine, path }),
            try std.fmt.allocPrint(a, "*** Begin Patch\n*** Update File: {s}\n*** Move to: {s}.out\n@@\n-kept\n+tampered\n*** End Patch\n", .{ path, mine }),
        }) |patch| {
            defer a.free(patch);
            try expectSessionPatchDenied(&ctx, patch);
        }
        var kept: [16]u8 = undefined;
        try testing.expectEqualStrings("kept\n", try tmp.dir.readFile(testing.io, session ++ "/" ++ name, &kept));
    }
    const near = try std.fmt.allocPrint(a, "*** Begin Patch\n*** Add File: {s}/{s}/tool-observations.txt\n+mine\n*** End Patch\n", .{ root, session });
    defer a.free(near);
    const args = try std.json.Stringify.valueAlloc(a, .{ .patch = near }, .{});
    defer a.free(args);
    a.free(try execute(&ctx, args));
    try tmp.dir.access(testing.io, session ++ "/tool-observations.txt", .{});
}

test "execute: ApplyPatch gives the earlier sessions root the write protection of the shared one" {
    const a = testing.allocator;
    const permission = @import("metacodes-guard").permission_root;
    const earlier = "state/projects/abcd/0123456789abcdef01234567/transcript.jsonl";
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, std.fs.path.dirname(earlier).?);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = earlier, .data = "kept\n" });
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    const sessions = try std.fs.path.join(a, &.{ root, "shared" });
    defer a.free(sessions);
    const state = try std.fs.path.join(a, &.{ root, "state" });
    defer a.free(state);
    var pctx = permission.createContext(.bypass_permissions, a);
    pctx.sessions_root_abs = sessions;
    pctx.state_root_abs = state;
    var ctx = ToolContext.simple(a);
    ctx.cwd_abs = root;
    ctx.permission_ctx = &pctx;
    for ([_][]const u8{
        "*** Begin Patch\n*** Update File: {s}/" ++ earlier ++ "\n@@\n-kept\n+changed\n*** End Patch\n",
        "*** Begin Patch\n*** Add File: {s}/state/.deleted-sessions/0123456789abcdef01234567\n+x\n*** End Patch\n",
    }) |format| {
        const patch = try std.mem.replaceOwned(u8, a, format, "{s}", root);
        defer a.free(patch);
        try expectSessionPatchDenied(&ctx, patch);
    }
    var kept: [16]u8 = undefined;
    try testing.expectEqualStrings("kept\n", try tmp.dir.readFile(testing.io, earlier, &kept));
}

test "execute: a relative path leaves the files the engine keeps in a session directory alone when the tool's directory is not the process one" {
    const a = testing.allocator;
    const permission = @import("metacodes-guard").permission_root;
    const session = "sessions/projects/abcd/0123456789abcdef01234567";
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, session);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = session ++ "/transcript.jsonl", .data = "kept\n" });
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    const sessions = try std.fs.path.join(a, &.{ root, "sessions" });
    defer a.free(sessions);
    const started_in = try std.fs.path.join(a, &.{ root, session });
    defer a.free(started_in);
    var pctx = permission.createContext(.bypass_permissions, a);
    pctx.sessions_root_abs = sessions;
    pctx.match_ctx = .{ .cwd = started_in, .project_root = started_in, .alloc = a };
    var ctx = ToolContext.simple(a);
    ctx.cwd_abs = started_in;
    ctx.resolve_relative_paths = false;
    ctx.permission_ctx = &pctx;

    for ([_][]const u8{
        "*** Begin Patch\n*** Update File: transcript.jsonl\n@@\n-kept\n+changed\n*** End Patch\n",
        "*** Begin Patch\n*** Delete File: transcript.jsonl\n*** End Patch\n",
        "*** Begin Patch\n*** Add File: meta.json\n+{}\n*** End Patch\n",
    }) |patch| try expectSessionPatchDenied(&ctx, patch);
    for ([_][2][]const u8{
        .{ "Write", "{\"file_path\":\"transcript.jsonl\"}" },
        .{ "Edit", "{\"file_path\":\"./transcript.jsonl\"}" },
        .{ "NotebookEdit", "{\"notebook_path\":\"transcript.jsonl\"}" },
    }) |call| {
        errdefer std.debug.print("not denied: {s}\n", .{call[0]});
        try testing.expectEqual(permission.PermissionResult.deny, permission.checkPermission(&pctx, call[0], call[1]));
    }
    try testing.expectEqual(permission.PermissionResult.allow, permission.checkPermission(&pctx, "Write", "{\"file_path\":\"notes.txt\"}"));
    var kept: [16]u8 = undefined;
    try testing.expectEqualStrings("kept\n", try tmp.dir.readFile(testing.io, session ++ "/transcript.jsonl", &kept));
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, session ++ "/meta.json", .{}));
}

fn expectSessionPatchDenied(ctx: *const ToolContext, patch: []const u8) !void {
    errdefer std.debug.print("not denied: {s}\n", .{patch});
    const args = try std.json.Stringify.valueAlloc(testing.allocator, .{ .patch = patch }, .{});
    defer testing.allocator.free(args);
    try testing.expectError(error.PermissionDenied, execute(ctx, args));
}

fn foldsCase(dir: std.Io.Dir) !bool {
    try dir.writeFile(testing.io, .{ .sub_path = "CaseProbe", .data = "" });
    defer dir.deleteFile(testing.io, "CaseProbe") catch {};
    return if (dir.access(testing.io, "caseprobe", .{})) |_| true else |_| false;
}

test "execute: sections naming one file in two letter cases on a case-folding volume are treated as one file" {
    try testSectionsInTwoCases(null);
}

fn testSectionsInTwoCases(sandbox: ?*const SandboxSettings) !void {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    if (!try foldsCase(tmp.dir)) return error.SkipZigTest;
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "e1.txt", .data = "one\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "e2.txt", .data = "two\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "d.txt", .data = "dee\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "first\nsecond\n" });
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];

    for ([_][]const u8{
        "*** Begin Patch\n*** Update File: e1.txt\n*** Move to: out.txt\n@@\n-one\n+ONE\n*** Update File: e2.txt\n*** Move to: OUT.txt\n@@\n-two\n+TWO\n*** End Patch\n",
        "*** Begin Patch\n*** Add File: new.txt\n+first\n*** Add File: NEW.txt\n+second\n*** End Patch\n",
        "*** Begin Patch\n*** Delete File: d.txt\n*** Update File: D.txt\n@@\n-dee\n+DEE\n*** End Patch\n",
    }) |patch| {
        try testing.expectError(error.PatchSectionsConflict, applyIn(a, root, sandbox, patch));
    }
    try expectApplied(a, root, sandbox, "*** Begin Patch\n*** Update File: a.txt\n@@\n-first\n+FIRST\n*** Update File: A.txt\n@@\n-second\n+SECOND\n*** End Patch\n");

    try expectFileHolds(tmp.dir, "a.txt", "FIRST\nSECOND\n");
    try expectFileHolds(tmp.dir, "e1.txt", "one\n");
    try expectFileHolds(tmp.dir, "e2.txt", "two\n");
    try expectFileHolds(tmp.dir, "d.txt", "dee\n");
    const names = try entryNames(a, tmp.dir);
    defer a.free(names);
    try testing.expectEqualStrings("a.txt d.txt e1.txt e2.txt", names);
}

test "execute: two files whose names differ only in letter case on a case-sensitive volume stay two files" {
    try testTwoFilesOnCaseSensitiveVolume(null);
}

fn testTwoFilesOnCaseSensitiveVolume(sandbox: ?*const SandboxSettings) !void {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    if (try foldsCase(tmp.dir)) return error.SkipZigTest;
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "out.txt", .data = "lower\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "OUT.txt", .data = "upper\n" });
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];

    try expectApplied(a, root, sandbox, "*** Begin Patch\n*** Update File: out.txt\n@@\n-lower\n+LOWER\n*** Update File: OUT.txt\n@@\n-upper\n+UPPER\n*** End Patch\n");
    try expectFileHolds(tmp.dir, "out.txt", "LOWER\n");
    try expectFileHolds(tmp.dir, "OUT.txt", "UPPER\n");
}

test "execute: sections updating two hard links of one file apply one after the other" {
    try testSectionsForTwoHardLinks(null);
}

fn testSectionsForTwoHardLinks(sandbox: ?*const SandboxSettings) !void {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "h1.txt", .data = "first\nsecond\n" });
    tmp.dir.hardLink("h1.txt", tmp.dir, "h2.txt", testing.io, .{}) catch return error.SkipZigTest;
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];

    try expectApplied(a, root, sandbox, "*** Begin Patch\n*** Update File: h1.txt\n@@\n-first\n+FIRST\n*** Update File: h2.txt\n@@\n-second\n+SECOND\n*** End Patch\n");
    try expectFileHolds(tmp.dir, "h1.txt", "FIRST\nSECOND\n");
    try expectFileHolds(tmp.dir, "h2.txt", "FIRST\nSECOND\n");
}

test "execute: a Move to onto a file that was only partly read is refused" {
    try testMoveOntoPartlyReadFile(null);
}

fn testMoveOntoPartlyReadFile(sandbox: ?*const SandboxSettings) !void {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "alpha\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "b.txt", .data = "one\ntwo\nthree\n" });
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    var rs = read_state.ReadState.init(a);
    defer rs.deinit();
    var ctx = ToolContext.simple(a);
    ctx.cwd_abs = root;
    ctx.resolve_relative_paths = true;
    ctx.sandbox = sandbox;
    ctx.read_state = &rs;

    a.free(try @import("read.zig").execute(&ctx, "{\"file_path\":\"b.txt\",\"offset\":1,\"limit\":1}"));
    const args = try std.json.Stringify.valueAlloc(a, .{ .patch = "*** Begin Patch\n*** Update File: a.txt\n*** Move to: b.txt\n@@\n-alpha\n+ALPHA\n*** End Patch\n" }, .{});
    defer a.free(args);
    try testing.expectError(error.MoveTargetExists, execute(&ctx, args));
    try expectFileHolds(tmp.dir, "a.txt", "alpha\n");
    try expectFileHolds(tmp.dir, "b.txt", "one\ntwo\nthree\n");
}

test "execute: a Move to onto a volume that cannot set permission bits still moves, and another chmod failure keeps the source" {
    try testMoveWithoutPermissionBits(null);
}

fn testMoveWithoutPermissionBits(sandbox: ?*const SandboxSettings) !void {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "run.sh", .data = "echo one\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "keep.sh", .data = "echo keep\n" });
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    for ([_][]const u8{ "run.sh", "keep.sh" }) |name| {
        const path = try std.fs.path.joinZ(a, &.{ root, name });
        defer a.free(path);
        try testing.expectEqual(@as(c_int, 0), pfs.chmod(path.ptr, 0o750));
    }
    defer fchmod_errno_for_test = null;

    fchmod_errno_for_test = .PERM;
    try expectApplied(a, root, sandbox, "*** Begin Patch\n*** Update File: run.sh\n*** Move to: start.sh\n@@\n-echo one\n+echo two\n*** End Patch\n");
    try expectFileHolds(tmp.dir, "start.sh", "echo two\n");

    fchmod_errno_for_test = .IO;
    try testing.expectError(error.WriteError, applyIn(a, root, sandbox, "*** Begin Patch\n*** Update File: keep.sh\n*** Move to: moved.sh\n@@\n-echo keep\n+echo moved\n*** End Patch\n"));
    try expectFileHolds(tmp.dir, "keep.sh", "echo keep\n");
    const names = try entryNames(a, tmp.dir);
    defer a.free(names);
    try testing.expectEqualStrings("keep.sh start.sh", names);
}

test "execute: moves, device files and repeated sections behave the same while the sandbox is on" {
    const guard = @import("metacodes-guard").sandbox;
    if (comptime !guard.filesystem_helper.supported) return error.SkipZigTest;
    if (!guard.exec.hostSupported()) return error.SkipZigTest;
    const sandbox: SandboxSettings = .{ .enabled = true, .fail_if_unavailable = true };
    inline for (.{
        "testMoveOntoItself",
        "testMoveChangesCase",
        "testMoveDirectoryCase",
        "testMoveOntoLinkToSource",
        "testMoveOntoHardLink",
        "testFifoRefusedAtOnce",
        "testSectionsForOneFile",
        "testSectionsThatConflict",
        "testRenameInTwoSteps",
        "testMoveOntoUnreadFile",
        "testMoveKeepsPermissionBits",
        "testSectionsInTwoCases",
        "testTwoFilesOnCaseSensitiveVolume",
        "testSectionsForTwoHardLinks",
        "testMoveOntoPartlyReadFile",
        "testMoveWithoutPermissionBits",
    }) |name| {
        errdefer std.debug.print("{s}\n", .{name});
        @field(@This(), name)(&sandbox) catch |err| if (err != error.SkipZigTest) return err;
    }
}

test "deriveNewContents and execute: CRLF file matches LF patch and keeps CRLF endings" {
    const a = testing.allocator;
    var arena_inst = std.heap.ArenaAllocator.init(a);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();
    const patch = "*** Begin Patch\n*** Update File: crlf.txt\n@@\n alpha\n-beta\n+BETA\n+delta\n gamma\n*** End Patch\n";
    const hunks = try parseOnly(arena, patch);
    var detail: ?[]const u8 = null;
    const out = try deriveNewContents(arena, "alpha\r\nbeta\r\ngamma\r\n", hunks.items[0].update_file.chunks.items, "crlf.txt", &detail);
    try testing.expectEqualStrings("alpha\r\nBETA\r\ndelta\r\ngamma\r\n", out);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "crlf.txt", .data = "alpha\r\nbeta\r\ngamma\r\n" });
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    try expectApplied(a, root, null, patch);
    try expectFileHolds(tmp.dir, "crlf.txt", "alpha\r\nBETA\r\ndelta\r\ngamma\r\n");
}

test "deriveNewContents: files without trailing newline never gain one" {
    var arena_inst = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();
    var detail: ?[]const u8 = null;

    const mid_hunks = try parseOnly(arena, "*** Begin Patch\n*** Update File: f.txt\n@@\n first\n-second\n+SECOND\n third\n*** End Patch\n");
    try testing.expectEqualStrings("first\nSECOND\nthird", try deriveNewContents(arena, "first\nsecond\nthird", mid_hunks.items[0].update_file.chunks.items, "f.txt", &detail));

    const last_hunks = try parseOnly(arena, "*** Begin Patch\n*** Update File: f.txt\n@@\n first\n-last\n+LAST\n*** End Patch\n");
    try testing.expectEqualStrings("first\nLAST", try deriveNewContents(arena, "first\nlast", last_hunks.items[0].update_file.chunks.items, "f.txt", &detail));

    const multi_hunks = try parseOnly(arena, "*** Begin Patch\n*** Update File: f.txt\n@@\n first\n-last\n+new1\n+new2\n*** End Patch\n");
    try testing.expectEqualStrings("first\nnew1\nnew2", try deriveNewContents(arena, "first\nlast", multi_hunks.items[0].update_file.chunks.items, "f.txt", &detail));

    const append_hunks = try parseOnly(arena, "*** Begin Patch\n*** Update File: f.txt\n@@\n first\n last\n+appended\n*** End Patch\n");
    try testing.expectEqualStrings("first\nlast\nappended", try deriveNewContents(arena, "first\nlast", append_hunks.items[0].update_file.chunks.items, "f.txt", &detail));

    try testing.expectEqualStrings("first\r\nLAST", try deriveNewContents(arena, "first\r\nlast", last_hunks.items[0].update_file.chunks.items, "f.txt", &detail));
    try testing.expectEqualStrings("first\r\nlast\r\nappended", try deriveNewContents(arena, "first\r\nlast", append_hunks.items[0].update_file.chunks.items, "f.txt", &detail));
}

test "deriveNewContents and execute: UTF-8 BOM file matches without BOM and preserves BOM" {
    const a = testing.allocator;
    var arena_inst = std.heap.ArenaAllocator.init(a);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();
    var detail: ?[]const u8 = null;

    const first_hunks = try parseOnly(arena, "*** Begin Patch\n*** Update File: bom.txt\n@@\n-first\n+FIRST\n second\n*** End Patch\n");
    try testing.expectEqualStrings("\xEF\xBB\xBFFIRST\nsecond\nthird\n", try deriveNewContents(arena, "\xEF\xBB\xBFfirst\nsecond\nthird\n", first_hunks.items[0].update_file.chunks.items, "bom.txt", &detail));

    const second_hunks = try parseOnly(arena, "*** Begin Patch\n*** Update File: bom.txt\n@@\n first\n-second\n+SECOND\n third\n*** End Patch\n");
    try testing.expectEqualStrings("\xEF\xBB\xBFfirst\nSECOND\nthird\n", try deriveNewContents(arena, "\xEF\xBB\xBFfirst\nsecond\nthird\n", second_hunks.items[0].update_file.chunks.items, "bom.txt", &detail));

    const bom_patch = "*** Begin Patch\n*** Update File: bom.txt\n@@\n-\xEF\xBB\xBFfirst\n+\xEF\xBB\xBFFIRST\n second\n*** End Patch\n";
    const bom_hunks = try parseOnly(arena, bom_patch);
    try testing.expectEqualStrings("\xEF\xBB\xBFFIRST\nsecond\nthird\n", try deriveNewContents(arena, "\xEF\xBB\xBFfirst\nsecond\nthird\n", bom_hunks.items[0].update_file.chunks.items, "bom.txt", &detail));

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "bom.txt", .data = "\xEF\xBB\xBFfirst\nsecond\nthird\n" });
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    try expectApplied(a, root, null, "*** Begin Patch\n*** Update File: bom.txt\n@@\n-first\n+FIRST\n second\n*** End Patch\n");
    try expectFileHolds(tmp.dir, "bom.txt", "\xEF\xBB\xBFFIRST\nsecond\nthird\n");
}

test "deriveNewContents: mixed LF and CRLF file preserves each untouched line ending" {
    var arena_inst = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();
    var detail: ?[]const u8 = null;

    const mixed = "line1\r\nline2\nline3\r\nline4\n";
    const h2 = try parseOnly(arena, "*** Begin Patch\n*** Update File: mixed.txt\n@@\n line1\n-line2\n+LINE2\n line3\n*** End Patch\n");
    try testing.expectEqualStrings("line1\r\nLINE2\nline3\r\nline4\n", try deriveNewContents(arena, mixed, h2.items[0].update_file.chunks.items, "mixed.txt", &detail));

    const h3 = try parseOnly(arena, "*** Begin Patch\n*** Update File: mixed.txt\n@@\n line2\n-line3\n+LINE3\n line4\n*** End Patch\n");
    try testing.expectEqualStrings("line1\r\nline2\nLINE3\r\nline4\n", try deriveNewContents(arena, mixed, h3.items[0].update_file.chunks.items, "mixed.txt", &detail));
}

test "execute and deriveNewContents: empty file create, update, clear, and single blank line" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "empty_update.txt", .data = "" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "clear_me.txt", .data = "only\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "clear_bom_crlf.txt", .data = "\xEF\xBB\xBFonly\r\n" });
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];

    try expectApplied(a, root, null, "*** Begin Patch\n*** Add File: empty_new.txt\n*** Add File: after_empty.txt\n+ok\n*** Update File: empty_update.txt\n@@\n+hello\n+world\n*** Update File: clear_me.txt\n@@\n-only\n*** Update File: clear_bom_crlf.txt\n@@\n-only\n*** End Patch\n");
    try expectFileHolds(tmp.dir, "empty_new.txt", "");
    try expectFileHolds(tmp.dir, "after_empty.txt", "ok\n");
    try expectFileHolds(tmp.dir, "empty_update.txt", "hello\nworld\n");
    try expectFileHolds(tmp.dir, "clear_me.txt", "");
    try expectFileHolds(tmp.dir, "clear_bom_crlf.txt", "");

    var arena_inst = std.heap.ArenaAllocator.init(a);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();
    var detail: ?[]const u8 = null;
    const add_to_blank = try parseOnly(arena, "*** Begin Patch\n*** Update File: blank.txt\n@@\n+second\n*** End Patch\n");
    try testing.expectEqualStrings("\nsecond\n", try deriveNewContents(arena, "\n", add_to_blank.items[0].update_file.chunks.items, "blank.txt", &detail));
    const del_blank = try parseOnly(arena, "*** Begin Patch\n*** Update File: blank.txt\n@@\n-\n*** End Patch\n");
    try testing.expectEqualStrings("", try deriveNewContents(arena, "\n", del_blank.items[0].update_file.chunks.items, "blank.txt", &detail));
}

test "landing failure rollback restores special format files byte-for-byte" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const bom_crlf_orig = "\xEF\xBB\xBFalpha\r\nbeta\r\n";
    const mixed_nonl_orig = "one\r\ntwo\nthree";
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "bom_crlf.txt", .data = bom_crlf_orig });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "mixed_nonl.txt", .data = mixed_nonl_orig });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "empty_existing.txt", .data = "" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "later.txt", .data = "later\n" });
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];

    const patch = "*** Begin Patch\n*** Update File: bom_crlf.txt\n@@\n-alpha\n+ALPHA\n beta\n*** Update File: mixed_nonl.txt\n@@\n one\n-two\n+TWO\n three\n*** Update File: empty_existing.txt\n@@\n+filled\n*** Add File: empty_added.txt\n*** Update File: later.txt\n@@\n-later\n+changed\n*** End Patch\n";
    const args = try std.json.Stringify.valueAlloc(a, .{ .patch = patch }, .{});
    defer a.free(args);
    fail_landing_index_for_test = 4;
    defer fail_landing_index_for_test = null;
    try testing.expectError(error.WriteError, execute(&.{ .allocator = a, .cwd_abs = root, .resolve_relative_paths = true }, args));

    const want_bom_sha = hashBytes(bom_crlf_orig);
    const want_mixed_sha = hashBytes(mixed_nonl_orig);
    const want_empty_sha = hashBytes("");
    for ([_]struct { name: []const u8, bytes: []const u8, sha: Digest }{
        .{ .name = "bom_crlf.txt", .bytes = bom_crlf_orig, .sha = want_bom_sha },
        .{ .name = "mixed_nonl.txt", .bytes = mixed_nonl_orig, .sha = want_mixed_sha },
        .{ .name = "empty_existing.txt", .bytes = "", .sha = want_empty_sha },
    }) |item| {
        const z = try std.fs.path.joinZ(a, &.{ root, item.name });
        defer a.free(z);
        const got = try readWhole(a, z);
        defer a.free(got);
        try testing.expectEqualStrings(item.bytes, got);
        const got_sha = hashBytes(got);
        try testing.expectEqualSlices(u8, &item.sha, &got_sha);
    }
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, "empty_added.txt", .{}));
    try expectFileHolds(tmp.dir, "later.txt", "later\n");
}

test "landing failure refuses to overwrite an externally modified empty file and saves a 0-byte backup" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "empty_ext.txt", .data = "" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "later.txt", .data = "later\n" });
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    const ext_z = try std.fs.path.joinZ(a, &.{ root, "empty_ext.txt" });
    defer a.free(ext_z);
    var detail: ?[]const u8 = null;
    defer if (detail) |value| a.free(value);
    var ctx = ToolContext.simple(a);
    ctx.cwd_abs = root;
    ctx.resolve_relative_paths = true;
    ctx.error_detail = &detail;
    const args = try std.json.Stringify.valueAlloc(a, .{ .patch = "*** Begin Patch\n*** Update File: empty_ext.txt\n@@\n+from-patch\n*** Update File: later.txt\n@@\n-later\n+changed\n*** End Patch\n" }, .{});
    defer a.free(args);
    fail_landing_index_for_test = 1;
    defer fail_landing_index_for_test = null;
    modify_path_for_test = ext_z;
    modify_bytes_for_test = "external\n";
    modify_create_for_test = false;
    modify_done_for_test = false;
    defer modify_path_for_test = null;
    defer modify_bytes_for_test = null;
    landing_failure_hook_for_test = testModifyInPlace;
    defer landing_failure_hook_for_test = null;
    try testing.expectError(error.WriteError, execute(&ctx, args));
    try testing.expect(modify_done_for_test);
    try expectFileHolds(tmp.dir, "empty_ext.txt", "external\n");
    try expectFileHolds(tmp.dir, "later.txt", "later\n");
    try testing.expect(detail != null);
    try testing.expect(std.mem.indexOf(u8, detail.?, "externally modified") != null);
    const backup = extractSavedBackupPath(detail.?) orelse return error.TestUnexpectedResult;
    const backup_z = try a.dupeZ(u8, backup);
    defer a.free(backup_z);
    const saved = try readWhole(a, backup_z);
    defer a.free(saved);
    try testing.expectEqualStrings("", saved);
}

test "deriveNewContents and execute: CRLF-authored patch does not introduce extra CR bytes" {
    const a = testing.allocator;
    var arena_inst = std.heap.ArenaAllocator.init(a);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();
    var detail: ?[]const u8 = null;

    const crlf_patch = "*** Begin Patch\r\n*** Update File: target.txt\r\n@@\r\n alpha\r\n-beta\r\n+BETA\r\n \r\n gamma\r\n*** End Patch\r\n";
    const hunks = try parseOnly(arena, crlf_patch);
    const lf_out = try deriveNewContents(arena, "alpha\nbeta\n\ngamma\n", hunks.items[0].update_file.chunks.items, "target.txt", &detail);
    try testing.expectEqualStrings("alpha\nBETA\n\ngamma\n", lf_out);
    try testing.expect(std.mem.indexOfScalar(u8, lf_out, '\r') == null);

    const crlf_out = try deriveNewContents(arena, "alpha\r\nbeta\r\n\r\ngamma\r\n", hunks.items[0].update_file.chunks.items, "target.txt", &detail);
    try testing.expectEqualStrings("alpha\r\nBETA\r\n\r\ngamma\r\n", crlf_out);
    try testing.expect(std.mem.indexOf(u8, crlf_out, "\r\r\n") == null);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    try expectApplied(a, root, null, "*** Begin Patch\r\n*** Add File: added.txt\r\n+one\r\n+two\r\n*** End Patch\r\n");
    try expectFileHolds(tmp.dir, "added.txt", "one\ntwo\n");
}

test "deriveNewContents: mixed LF and CRLF 1:1 tie uses the first line ending" {
    var arena_inst = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();
    var detail: ?[]const u8 = null;

    const append_hunks = try parseOnly(arena, "*** Begin Patch\n*** Update File: tie.txt\n@@\n+d\n*** End Patch\n");
    try testing.expectEqualStrings("a\r\nb\nc\r\nd", try deriveNewContents(arena, "a\r\nb\nc", append_hunks.items[0].update_file.chunks.items, "tie.txt", &detail));
    try testing.expectEqualStrings("a\nb\r\nc\nd", try deriveNewContents(arena, "a\nb\r\nc", append_hunks.items[0].update_file.chunks.items, "tie.txt", &detail));
}

test "rollback leaves unread files unread across delete, update, add, and move" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "del_unread.txt", .data = "secret-del\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "upd_unread.txt", .data = "secret-upd\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "move_src.txt", .data = "secret-move\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "later.txt", .data = "later\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "donor.txt", .data = "donor\n" });
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];

    var rs = read_state.ReadState.init(a);
    defer rs.deinit();
    var ctx = ToolContext.simple(a);
    ctx.cwd_abs = root;
    ctx.resolve_relative_paths = true;
    ctx.read_state = &rs;

    const patch =
        "*** Begin Patch\n" ++
        "*** Delete File: del_unread.txt\n" ++
        "*** Update File: upd_unread.txt\n@@\n-secret-upd\n+CHANGED\n" ++
        "*** Add File: added_new.txt\n+fresh\n" ++
        "*** Update File: move_src.txt\n*** Move to: moved_dst.txt\n@@\n-secret-move\n+MOVED\n" ++
        "*** Update File: later.txt\n@@\n-later\n+CHANGED\n" ++
        "*** End Patch\n";
    const args = try std.json.Stringify.valueAlloc(a, .{ .patch = patch }, .{});
    defer a.free(args);

    fail_landing_index_for_test = 4;
    defer fail_landing_index_for_test = null;
    try testing.expectError(error.WriteError, execute(&ctx, args));

    try expectFileHolds(tmp.dir, "del_unread.txt", "secret-del\n");
    try expectFileHolds(tmp.dir, "upd_unread.txt", "secret-upd\n");
    try expectFileHolds(tmp.dir, "move_src.txt", "secret-move\n");
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, "added_new.txt", .{}));
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, "moved_dst.txt", .{}));

    try testing.expectEqual(@as(usize, 0), rs.map.count());
    for ([_][]const u8{ "del_unread.txt", "upd_unread.txt", "move_src.txt", "added_new.txt", "moved_dst.txt" }) |name| {
        const full = try std.fs.path.join(a, &.{ root, name });
        defer a.free(full);
        try testing.expect(rs.get(full) == null);
    }

    for ([_][]const u8{ "del_unread.txt", "upd_unread.txt", "move_src.txt" }) |name| {
        const w_args = try std.json.Stringify.valueAlloc(a, .{ .file_path = name, .content = "overwrite\n" }, .{});
        defer a.free(w_args);
        try testing.expectError(error.NotRead, @import("write.zig").execute(&ctx, w_args));

        const e_args = try std.json.Stringify.valueAlloc(a, .{ .file_path = name, .old_string = "secret", .new_string = "other" }, .{});
        defer a.free(e_args);
        try testing.expectError(error.NotRead, @import("edit.zig").execute(&ctx, e_args));

        const move_patch = try std.fmt.allocPrint(a, "*** Begin Patch\n*** Update File: donor.txt\n*** Move to: {s}\n@@\n-donor\n+DONOR\n*** End Patch\n", .{name});
        defer a.free(move_patch);
        const m_args = try std.json.Stringify.valueAlloc(a, .{ .patch = move_patch }, .{});
        defer a.free(m_args);
        try testing.expectError(error.MoveTargetExists, execute(&ctx, m_args));
    }
}

test "rollback after case-alias delete keeps one entry, preserves partial read, and keeps whole read usable" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    if (!try foldsCase(tmp.dir)) return error.SkipZigTest;
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "Notes.txt", .data = "l1\nl2\nl3\nl4\nl5\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "Full.txt", .data = "f1\nf2\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "later.txt", .data = "later\n" });
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];

    var rs_partial = read_state.ReadState.init(a);
    defer rs_partial.deinit();
    var ctx_partial = ToolContext.simple(a);
    ctx_partial.cwd_abs = root;
    ctx_partial.resolve_relative_paths = true;
    ctx_partial.read_state = &rs_partial;

    a.free(try @import("read.zig").execute(&ctx_partial, "{\"file_path\":\"Notes.txt\",\"offset\":1,\"limit\":2}"));
    try testing.expectEqual(@as(usize, 1), rs_partial.map.count());

    const partial_patch =
        "*** Begin Patch\n" ++
        "*** Delete File: NOTES.TXT\n" ++
        "*** Update File: later.txt\n@@\n-later\n+CHANGED\n" ++
        "*** End Patch\n";
    const partial_args = try std.json.Stringify.valueAlloc(a, .{ .patch = partial_patch }, .{});
    defer a.free(partial_args);
    fail_landing_index_for_test = 1;
    defer fail_landing_index_for_test = null;
    try testing.expectError(error.WriteError, execute(&ctx_partial, partial_args));
    fail_landing_index_for_test = null;

    try expectFileHolds(tmp.dir, "Notes.txt", "l1\nl2\nl3\nl4\nl5\n");
    try testing.expectEqual(@as(usize, 1), rs_partial.map.count());
    try testing.expectEqual(@as(usize, 1), rs_partial.identities.count());

    const notes_lower = try std.fs.path.join(a, &.{ root, "Notes.txt" });
    defer a.free(notes_lower);
    const notes_upper = try std.fs.path.join(a, &.{ root, "NOTES.TXT" });
    defer a.free(notes_upper);
    for ([_][]const u8{ notes_lower, notes_upper }) |p| {
        const entry = rs_partial.get(p) orelse return error.TestExpectedEqual;
        switch (entry.seen) {
            .whole => return error.TestExpectedEqual,
            .lines => |lines| {
                try testing.expectEqual(@as(?u64, 5), lines.total);
                try testing.expectEqual(@as(u8, 1), lines.len);
                try testing.expectEqual(@as(u64, 1), lines.items()[0].first);
                try testing.expectEqual(@as(u64, 3), lines.items()[0].end);
            },
        }
    }
    for ([_][]const u8{ "NOTES.TXT", "Notes.txt" }) |name| {
        const w_args = try std.json.Stringify.valueAlloc(a, .{ .file_path = name, .content = "replaced\n" }, .{});
        defer a.free(w_args);
        try testing.expectError(error.PartiallyRead, @import("write.zig").execute(&ctx_partial, w_args));
    }

    var rs_whole = read_state.ReadState.init(a);
    defer rs_whole.deinit();
    var ctx_whole = ToolContext.simple(a);
    ctx_whole.cwd_abs = root;
    ctx_whole.resolve_relative_paths = true;
    ctx_whole.read_state = &rs_whole;

    a.free(try @import("read.zig").execute(&ctx_whole, "{\"file_path\":\"Full.txt\"}"));
    const whole_patch =
        "*** Begin Patch\n" ++
        "*** Delete File: FULL.TXT\n" ++
        "*** Update File: later.txt\n@@\n-later\n+CHANGED\n" ++
        "*** End Patch\n";
    const whole_args = try std.json.Stringify.valueAlloc(a, .{ .patch = whole_patch }, .{});
    defer a.free(whole_args);
    fail_landing_index_for_test = 1;
    try testing.expectError(error.WriteError, execute(&ctx_whole, whole_args));
    fail_landing_index_for_test = null;

    try testing.expectEqual(@as(usize, 1), rs_whole.map.count());
    const full_upper = try std.fs.path.join(a, &.{ root, "FULL.TXT" });
    defer a.free(full_upper);
    const whole_entry = rs_whole.get(full_upper) orelse return error.TestExpectedEqual;
    try testing.expect(whole_entry.seen == .whole);
    const write_full = try std.json.Stringify.valueAlloc(a, .{ .file_path = "FULL.TXT", .content = "updated\n" }, .{});
    defer a.free(write_full);
    a.free(try @import("write.zig").execute(&ctx_whole, write_full));
    try expectFileHolds(tmp.dir, "Full.txt", "updated\n");
}

test "rollback preserves partial read line spans and total across update and delete" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const ten_lines = "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n";
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "upd_partial.txt", .data = ten_lines });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "del_partial.txt", .data = ten_lines });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "later.txt", .data = "later\n" });
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];

    var rs = read_state.ReadState.init(a);
    defer rs.deinit();
    var ctx = ToolContext.simple(a);
    ctx.cwd_abs = root;
    ctx.resolve_relative_paths = true;
    ctx.read_state = &rs;

    a.free(try @import("read.zig").execute(&ctx, "{\"file_path\":\"upd_partial.txt\",\"offset\":1,\"limit\":5}"));
    a.free(try @import("read.zig").execute(&ctx, "{\"file_path\":\"del_partial.txt\",\"offset\":1,\"limit\":5}"));

    const patch =
        "*** Begin Patch\n" ++
        "*** Update File: upd_partial.txt\n@@\n-1\n+ONE\n" ++
        "*** Delete File: del_partial.txt\n" ++
        "*** Update File: later.txt\n@@\n-later\n+CHANGED\n" ++
        "*** End Patch\n";
    const args = try std.json.Stringify.valueAlloc(a, .{ .patch = patch }, .{});
    defer a.free(args);

    fail_landing_index_for_test = 2;
    defer fail_landing_index_for_test = null;
    try testing.expectError(error.WriteError, execute(&ctx, args));

    for ([_][]const u8{ "upd_partial.txt", "del_partial.txt" }) |name| {
        const full = try std.fs.path.join(a, &.{ root, name });
        defer a.free(full);
        const entry = rs.get(full) orelse return error.TestExpectedEqual;
        switch (entry.seen) {
            .whole => return error.TestExpectedEqual,
            .lines => |lines| {
                try testing.expectEqual(@as(?u64, 10), lines.total);
                try testing.expectEqual(@as(u8, 1), lines.len);
                try testing.expectEqual(@as(u64, 1), lines.items()[0].first);
                try testing.expectEqual(@as(u64, 6), lines.items()[0].end);
            },
        }
        const w_args = try std.json.Stringify.valueAlloc(a, .{ .file_path = name, .content = "overwrite\n" }, .{});
        defer a.free(w_args);
        try testing.expectError(error.PartiallyRead, @import("write.zig").execute(&ctx, w_args));
    }
}

test "successful ApplyPatch does not promote unread or partially read files to whole read" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "unread_upd.txt", .data = "a\nb\nc\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "unread_src.txt", .data = "x\ny\nz\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "partial_src.txt", .data = "p1\np2\np3\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "unread_over_src.txt", .data = "u1\nu2\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "read_dst.txt", .data = "old\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "whole_upd.txt", .data = "w1\nw2\n" });
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];

    var rs = read_state.ReadState.init(a);
    defer rs.deinit();
    var ctx = ToolContext.simple(a);
    ctx.cwd_abs = root;
    ctx.resolve_relative_paths = true;
    ctx.read_state = &rs;

    a.free(try @import("read.zig").execute(&ctx, "{\"file_path\":\"partial_src.txt\",\"offset\":1,\"limit\":1}"));
    a.free(try @import("read.zig").execute(&ctx, "{\"file_path\":\"read_dst.txt\"}"));
    a.free(try @import("read.zig").execute(&ctx, "{\"file_path\":\"whole_upd.txt\"}"));

    const patch =
        "*** Begin Patch\n" ++
        "*** Update File: unread_upd.txt\n@@\n-a\n+A\n" ++
        "*** Update File: unread_src.txt\n*** Move to: unread_dst.txt\n@@\n-x\n+X\n" ++
        "*** Update File: partial_src.txt\n*** Move to: partial_dst.txt\n@@\n-p1\n+P1\n" ++
        "*** Update File: unread_over_src.txt\n*** Move to: read_dst.txt\n@@\n-u1\n+U1\n" ++
        "*** Add File: brand_new.txt\n+created\n" ++
        "*** Update File: whole_upd.txt\n@@\n-w1\n+W1\n" ++
        "*** End Patch\n";
    const args = try std.json.Stringify.valueAlloc(a, .{ .patch = patch }, .{});
    defer a.free(args);
    a.free(try execute(&ctx, args));

    for ([_]struct { name: []const u8, old: []const u8, new: []const u8, expected: []const u8 }{
        .{ .name = "unread_upd.txt", .old = "A", .new = "A2", .expected = "A2\nb\nc\n" },
        .{ .name = "unread_dst.txt", .old = "X", .new = "X2", .expected = "X2\ny\nz\n" },
        .{ .name = "partial_dst.txt", .old = "P1", .new = "P2", .expected = "P2\np2\np3\n" },
        .{ .name = "read_dst.txt", .old = "U1", .new = "U2", .expected = "U2\nu2\n" },
    }) |item| {
        const full = try std.fs.path.join(a, &.{ root, item.name });
        defer a.free(full);
        const entry = rs.get(full) orelse return error.TestExpectedEqual;
        try testing.expect(entry.seen == .lines);
        const w_args = try std.json.Stringify.valueAlloc(a, .{ .file_path = item.name, .content = "overwrite\n" }, .{});
        defer a.free(w_args);
        try testing.expectError(error.PartiallyRead, @import("write.zig").execute(&ctx, w_args));
        const e_args = try std.json.Stringify.valueAlloc(a, .{ .file_path = item.name, .old_string = item.old, .new_string = item.new }, .{});
        defer a.free(e_args);
        a.free(try @import("edit.zig").execute(&ctx, e_args));
        try expectFileHolds(tmp.dir, item.name, item.expected);
    }

    for ([_][]const u8{ "brand_new.txt", "whole_upd.txt" }) |name| {
        const w_ok = try std.json.Stringify.valueAlloc(a, .{ .file_path = name, .content = "ok\n" }, .{});
        defer a.free(w_ok);
        a.free(try @import("write.zig").execute(&ctx, w_ok));
    }
}

fn setTestMtimeNs(dir: std.Io.Dir, sub_path: []const u8, mtime_ns: i128) !void {
    if (@import("builtin").os.tag == .windows) return;
    const file = try dir.openFile(testing.io, sub_path, .{ .mode = .read_write });
    defer file.close(testing.io);
    const ts: std.c.timespec = .{
        .sec = @intCast(@divFloor(mtime_ns, std.time.ns_per_s)),
        .nsec = @intCast(@mod(mtime_ns, std.time.ns_per_s)),
    };
    try testing.expectEqual(@as(c_int, 0), std.c.futimens(file.handle, &.{ ts, ts }));
}

test "delete unbinds identity and moving unread file onto deleted path stays partially read at same mtime" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const fixed_ns: i128 = 1_700_000_000 * std.time.ns_per_s;
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "foo.txt", .data = "old-read\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "unread.txt", .data = "secret-1\nsecret-2\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "ext.txt", .data = "ext-read\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "unread2.txt", .data = "hidden-1\nhidden-2\n" });
    try setTestMtimeNs(tmp.dir, "foo.txt", fixed_ns);
    try setTestMtimeNs(tmp.dir, "ext.txt", fixed_ns);
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];

    var rs = read_state.ReadState.init(a);
    defer rs.deinit();
    var ctx = ToolContext.simple(a);
    ctx.cwd_abs = root;
    ctx.resolve_relative_paths = true;
    ctx.read_state = &rs;

    a.free(try @import("read.zig").execute(&ctx, "{\"file_path\":\"foo.txt\"}"));
    try testing.expectEqual(@as(usize, 1), rs.identities.count());

    const del_args = try std.json.Stringify.valueAlloc(a, .{ .patch = "*** Begin Patch\n*** Delete File: foo.txt\n*** End Patch\n" }, .{});
    defer a.free(del_args);
    a.free(try execute(&ctx, del_args));
    try testing.expectEqual(@as(usize, 0), rs.identities.count());
    const foo_full = try std.fs.path.join(a, &.{ root, "foo.txt" });
    defer a.free(foo_full);
    const del_entry = rs.get(foo_full) orelse return error.TestExpectedEqual;
    try testing.expect(del_entry.seen == .lines);

    const move_args = try std.json.Stringify.valueAlloc(a, .{ .patch = "*** Begin Patch\n*** Update File: unread.txt\n*** Move to: foo.txt\n@@\n-secret-1\n+SECRET-1\n*** End Patch\n" }, .{});
    defer a.free(move_args);
    a.free(try execute(&ctx, move_args));
    try setTestMtimeNs(tmp.dir, "foo.txt", fixed_ns);

    const foo_entry = rs.get(foo_full) orelse return error.TestExpectedEqual;
    try testing.expect(foo_entry.seen == .lines);
    const w_foo = try std.json.Stringify.valueAlloc(a, .{ .file_path = "foo.txt", .content = "overwrite\n" }, .{});
    defer a.free(w_foo);
    try testing.expectError(error.PartiallyRead, @import("write.zig").execute(&ctx, w_foo));

    const e_foo = try std.json.Stringify.valueAlloc(a, .{ .file_path = "foo.txt", .old_string = "SECRET-1", .new_string = "EDITED" }, .{});
    defer a.free(e_foo);
    a.free(try @import("edit.zig").execute(&ctx, e_foo));
    try expectFileHolds(tmp.dir, "foo.txt", "EDITED\nsecret-2\n");

    a.free(try @import("read.zig").execute(&ctx, "{\"file_path\":\"ext.txt\"}"));
    try tmp.dir.deleteFile(testing.io, "ext.txt");
    const move_ext = try std.json.Stringify.valueAlloc(a, .{ .patch = "*** Begin Patch\n*** Update File: unread2.txt\n*** Move to: ext.txt\n@@\n-hidden-1\n+HIDDEN-1\n*** End Patch\n" }, .{});
    defer a.free(move_ext);
    a.free(try execute(&ctx, move_ext));
    try setTestMtimeNs(tmp.dir, "ext.txt", fixed_ns);

    const ext_full = try std.fs.path.join(a, &.{ root, "ext.txt" });
    defer a.free(ext_full);
    const ext_entry = rs.get(ext_full) orelse return error.TestExpectedEqual;
    try testing.expect(ext_entry.seen == .lines);
    const w_ext = try std.json.Stringify.valueAlloc(a, .{ .file_path = "ext.txt", .content = "overwrite\n" }, .{});
    defer a.free(w_ext);
    try testing.expectError(error.PartiallyRead, @import("write.zig").execute(&ctx, w_ext));

    const e_ext = try std.json.Stringify.valueAlloc(a, .{ .file_path = "ext.txt", .old_string = "HIDDEN-1", .new_string = "EDITED" }, .{});
    defer a.free(e_ext);
    a.free(try @import("edit.zig").execute(&ctx, e_ext));
    try expectFileHolds(tmp.dir, "ext.txt", "EDITED\nhidden-2\n");
}

test "rollback of symlink Update preserves target identity and refreshes target entry" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const fixed_ns: i128 = 1_700_000_000 * std.time.ns_per_s;
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "real_a.txt", .data = "alpha\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "real_b.txt", .data = "beta\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "later.txt", .data = "later\n" });
    tmp.dir.symLink(testing.io, "real_a.txt", "link_a.txt", .{}) catch return error.SkipZigTest;
    tmp.dir.symLink(testing.io, "real_b.txt", "link_b.txt", .{}) catch return error.SkipZigTest;
    try setTestMtimeNs(tmp.dir, "real_b.txt", fixed_ns);
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];

    var rs_a = read_state.ReadState.init(a);
    defer rs_a.deinit();
    var ctx_a = ToolContext.simple(a);
    ctx_a.cwd_abs = root;
    ctx_a.resolve_relative_paths = true;
    ctx_a.read_state = &rs_a;

    a.free(try @import("read.zig").execute(&ctx_a, "{\"file_path\":\"link_a.txt\"}"));
    try testing.expectEqual(@as(usize, 1), rs_a.identities.count());

    const patch_a =
        "*** Begin Patch\n" ++
        "*** Update File: link_a.txt\n@@\n-alpha\n+ALPHA-LONGER\n" ++
        "*** Update File: later.txt\n@@\n-later\n+CHANGED\n" ++
        "*** End Patch\n";
    const args_a = try std.json.Stringify.valueAlloc(a, .{ .patch = patch_a }, .{});
    defer a.free(args_a);
    fail_landing_index_for_test = 1;
    defer fail_landing_index_for_test = null;
    try testing.expectError(error.WriteError, execute(&ctx_a, args_a));
    fail_landing_index_for_test = null;

    try expectFileHolds(tmp.dir, "real_a.txt", "alpha\n");
    var link_buf_a: [64]u8 = undefined;
    const target_a = link_buf_a[0..try tmp.dir.readLink(testing.io, "link_a.txt", &link_buf_a)];
    try testing.expectEqualStrings("real_a.txt", target_a);
    try testing.expectEqual(@as(usize, 1), rs_a.identities.count());
    const real_a_path = try std.fs.path.join(a, &.{ root, "real_a.txt" });
    defer a.free(real_a_path);
    const entry_a = rs_a.get(real_a_path) orelse return error.TestExpectedEqual;
    try testing.expectEqual(@as(u64, "alpha\n".len), entry_a.byte_size);
    try testing.expectEqual(std.hash.Wyhash.hash(0, "alpha\n"), entry_a.content_hash);
    const w_real_a = try std.json.Stringify.valueAlloc(a, .{ .file_path = "real_a.txt", .content = "from-real\n" }, .{});
    defer a.free(w_real_a);
    a.free(try @import("write.zig").execute(&ctx_a, w_real_a));
    const w_link_a = try std.json.Stringify.valueAlloc(a, .{ .file_path = "link_a.txt", .content = "from-link\n" }, .{});
    defer a.free(w_link_a);
    a.free(try @import("write.zig").execute(&ctx_a, w_link_a));

    var rs_b = read_state.ReadState.init(a);
    defer rs_b.deinit();
    var ctx_b = ToolContext.simple(a);
    ctx_b.cwd_abs = root;
    ctx_b.resolve_relative_paths = true;
    ctx_b.read_state = &rs_b;

    const real_b_path = try std.fs.path.join(a, &.{ root, "real_b.txt" });
    defer a.free(real_b_path);
    const st_b_before = try filesystem.statPath(&ctx_b, real_b_path);
    try rs_b.record(real_b_path, st_b_before.mtime_ns, st_b_before.size);

    const patch_b =
        "*** Begin Patch\n" ++
        "*** Update File: link_b.txt\n@@\n-beta\n+BETA-LONGER\n" ++
        "*** Update File: later.txt\n@@\n-later\n+CHANGED\n" ++
        "*** End Patch\n";
    const args_b = try std.json.Stringify.valueAlloc(a, .{ .patch = patch_b }, .{});
    defer a.free(args_b);
    fail_landing_index_for_test = 1;
    try testing.expectError(error.WriteError, execute(&ctx_b, args_b));
    fail_landing_index_for_test = null;

    try expectFileHolds(tmp.dir, "real_b.txt", "beta\n");
    var link_buf_b: [64]u8 = undefined;
    const target_b = link_buf_b[0..try tmp.dir.readLink(testing.io, "link_b.txt", &link_buf_b)];
    try testing.expectEqualStrings("real_b.txt", target_b);
    const st_b_after = try filesystem.statPath(&ctx_b, real_b_path);
    const entry_b = rs_b.get(real_b_path) orelse return error.TestExpectedEqual;
    try testing.expectEqual(st_b_after.mtime_ns, entry_b.mtime_ns);
    try testing.expectEqual(@as(u64, "beta\n".len), entry_b.byte_size);
    try testing.expectEqual(std.hash.Wyhash.hash(0, "beta\n"), entry_b.content_hash);
    const w_real_b = try std.json.Stringify.valueAlloc(a, .{ .file_path = "real_b.txt", .content = "updated-b\n" }, .{});
    defer a.free(w_real_b);
    a.free(try @import("write.zig").execute(&ctx_b, w_real_b));
}

test "rollback leaves externally modified stale file rejected with StaleFile" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const fixed_ns: i128 = 1_700_000_000 * std.time.ns_per_s;
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "stale.txt", .data = "v1\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "later.txt", .data = "later\n" });
    try setTestMtimeNs(tmp.dir, "stale.txt", fixed_ns);
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];

    var rs = read_state.ReadState.init(a);
    defer rs.deinit();
    var ctx = ToolContext.simple(a);
    ctx.cwd_abs = root;
    ctx.resolve_relative_paths = true;
    ctx.read_state = &rs;

    a.free(try @import("read.zig").execute(&ctx, "{\"file_path\":\"stale.txt\"}"));
    const stale_full = try std.fs.path.join(a, &.{ root, "stale.txt" });
    defer a.free(stale_full);
    const before_entry = rs.get(stale_full) orelse return error.TestExpectedEqual;
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "stale.txt", .data = "v2-external\n" });

    const patch =
        "*** Begin Patch\n" ++
        "*** Update File: stale.txt\n@@\n-v2-external\n+v3-patch\n" ++
        "*** Update File: later.txt\n@@\n-later\n+CHANGED\n" ++
        "*** End Patch\n";
    const args = try std.json.Stringify.valueAlloc(a, .{ .patch = patch }, .{});
    defer a.free(args);
    fail_landing_index_for_test = 1;
    defer fail_landing_index_for_test = null;
    try testing.expectError(error.WriteError, execute(&ctx, args));

    const after_entry = rs.get(stale_full) orelse return error.TestExpectedEqual;
    try testing.expectEqual(before_entry.mtime_ns, after_entry.mtime_ns);
    try testing.expectEqual(@as(u64, "v1\n".len), after_entry.byte_size);
    try testing.expectEqual(std.hash.Wyhash.hash(0, "v1\n"), after_entry.content_hash);

    if (@import("builtin").os.tag != .windows) {
        const w_stale = try std.json.Stringify.valueAlloc(a, .{ .file_path = "stale.txt", .content = "overwrite\n" }, .{});
        defer a.free(w_stale);
        if (@import("write.zig").execute(&ctx, w_stale)) |res| {
            a.free(res);
            return error.TestExpectedError;
        } else |err| {
            try testing.expectEqual(error.StaleFile, err);
        }
    }
}

test "unread file after ApplyPatch allows Edit and rejects Write with PartiallyRead" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "upd.txt", .data = "a\nb\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "src.txt", .data = "m1\nm2\n" });
    const has_case_fold = try foldsCase(tmp.dir);
    if (has_case_fold) {
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "CaseName.txt", .data = "c1\nc2\n" });
    }
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];

    var rs = read_state.ReadState.init(a);
    defer rs.deinit();
    var ctx = ToolContext.simple(a);
    ctx.cwd_abs = root;
    ctx.resolve_relative_paths = true;
    ctx.read_state = &rs;

    const patch = if (has_case_fold)
        "*** Begin Patch\n" ++
            "*** Update File: upd.txt\n@@\n-a\n+A\n" ++
            "*** Update File: src.txt\n*** Move to: dst.txt\n@@\n-m1\n+M1\n" ++
            "*** Update File: CaseName.txt\n*** Move to: CASENAME.TXT\n@@\n-c1\n+C1\n" ++
            "*** End Patch\n"
    else
        "*** Begin Patch\n" ++
            "*** Update File: upd.txt\n@@\n-a\n+A\n" ++
            "*** Update File: src.txt\n*** Move to: dst.txt\n@@\n-m1\n+M1\n" ++
            "*** End Patch\n";
    const args = try std.json.Stringify.valueAlloc(a, .{ .patch = patch }, .{});
    defer a.free(args);
    a.free(try execute(&ctx, args));

    const e_upd = try std.json.Stringify.valueAlloc(a, .{ .file_path = "upd.txt", .old_string = "A", .new_string = "A2" }, .{});
    defer a.free(e_upd);
    a.free(try @import("edit.zig").execute(&ctx, e_upd));
    try expectFileHolds(tmp.dir, "upd.txt", "A2\nb\n");

    const upd_full = try std.fs.path.join(a, &.{ root, "upd.txt" });
    defer a.free(upd_full);
    const upd_entry = rs.get(upd_full) orelse return error.TestExpectedEqual;
    try testing.expect(upd_entry.seen == .lines);
    const w_upd = try std.json.Stringify.valueAlloc(a, .{ .file_path = "upd.txt", .content = "overwrite\n" }, .{});
    defer a.free(w_upd);
    try testing.expectError(error.PartiallyRead, @import("write.zig").execute(&ctx, w_upd));

    const e_dst = try std.json.Stringify.valueAlloc(a, .{ .file_path = "dst.txt", .old_string = "M1", .new_string = "M2" }, .{});
    defer a.free(e_dst);
    a.free(try @import("edit.zig").execute(&ctx, e_dst));
    try expectFileHolds(tmp.dir, "dst.txt", "M2\nm2\n");

    const dst_full = try std.fs.path.join(a, &.{ root, "dst.txt" });
    defer a.free(dst_full);
    const dst_entry = rs.get(dst_full) orelse return error.TestExpectedEqual;
    try testing.expect(dst_entry.seen == .lines);
    const w_dst = try std.json.Stringify.valueAlloc(a, .{ .file_path = "dst.txt", .content = "overwrite\n" }, .{});
    defer a.free(w_dst);
    try testing.expectError(error.PartiallyRead, @import("write.zig").execute(&ctx, w_dst));

    if (has_case_fold) {
        const e_case = try std.json.Stringify.valueAlloc(a, .{ .file_path = "CASENAME.TXT", .old_string = "C1", .new_string = "C2" }, .{});
        defer a.free(e_case);
        a.free(try @import("edit.zig").execute(&ctx, e_case));
        try expectFileHolds(tmp.dir, "CASENAME.TXT", "C2\nc2\n");

        const case_full = try std.fs.path.join(a, &.{ root, "CASENAME.TXT" });
        defer a.free(case_full);
        const case_entry = rs.get(case_full) orelse return error.TestExpectedEqual;
        try testing.expect(case_entry.seen == .lines);
        const w_case = try std.json.Stringify.valueAlloc(a, .{ .file_path = "CASENAME.TXT", .content = "overwrite\n" }, .{});
        defer a.free(w_case);
        try testing.expectError(error.PartiallyRead, @import("write.zig").execute(&ctx, w_case));
    }
}

test "stale file after ApplyPatch becomes partially read, allows Edit, and rejects Write with PartiallyRead" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "stale_upd.txt", .data = "v1\nline2\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "stale_same_hash.txt", .data = "same\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "stale_move_src.txt", .data = "s1\ns2\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "same_dst.txt", .data = "identical\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "same_src.txt", .data = "before\n" });
    const has_case_fold = try foldsCase(tmp.dir);
    if (has_case_fold) {
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "StaleCase.txt", .data = "k1\nk2\n" });
    }
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];

    var rs = read_state.ReadState.init(a);
    defer rs.deinit();
    var ctx = ToolContext.simple(a);
    ctx.cwd_abs = root;
    ctx.resolve_relative_paths = true;
    ctx.read_state = &rs;

    a.free(try @import("read.zig").execute(&ctx, "{\"file_path\":\"stale_upd.txt\"}"));
    a.free(try @import("read.zig").execute(&ctx, "{\"file_path\":\"stale_same_hash.txt\"}"));
    a.free(try @import("read.zig").execute(&ctx, "{\"file_path\":\"stale_move_src.txt\"}"));
    a.free(try @import("read.zig").execute(&ctx, "{\"file_path\":\"same_dst.txt\"}"));

    try tmp.dir.writeFile(testing.io, .{ .sub_path = "stale_upd.txt", .data = "v2-ext\nline2\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "stale_same_hash.txt", .data = "different\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "stale_move_src.txt", .data = "s1-ext\ns2\n" });

    const patch =
        "*** Begin Patch\n" ++
        "*** Update File: stale_upd.txt\n@@\n-v2-ext\n+v3\n" ++
        "*** Update File: stale_same_hash.txt\n@@\n-different\n+same\n" ++
        "*** Update File: stale_move_src.txt\n*** Move to: stale_move_dst.txt\n@@\n-s1-ext\n+s1-moved\n" ++
        "*** Update File: same_src.txt\n*** Move to: same_dst.txt\n@@\n-before\n+identical\n" ++
        "*** End Patch\n";
    const args = try std.json.Stringify.valueAlloc(a, .{ .patch = patch }, .{});
    defer a.free(args);
    a.free(try execute(&ctx, args));

    for ([_]struct { name: []const u8, old: []const u8, new: []const u8, expected: []const u8 }{
        .{ .name = "stale_upd.txt", .old = "v3", .new = "v4", .expected = "v4\nline2\n" },
        .{ .name = "stale_same_hash.txt", .old = "same", .new = "edited", .expected = "edited\n" },
        .{ .name = "stale_move_dst.txt", .old = "s1-moved", .new = "s1-edited", .expected = "s1-edited\ns2\n" },
    }) |item| {
        const full = try std.fs.path.join(a, &.{ root, item.name });
        defer a.free(full);
        const entry = rs.get(full) orelse return error.TestExpectedEqual;
        try testing.expect(entry.seen == .lines);

        const w_args = try std.json.Stringify.valueAlloc(a, .{ .file_path = item.name, .content = "overwrite\n" }, .{});
        defer a.free(w_args);
        try testing.expectError(error.PartiallyRead, @import("write.zig").execute(&ctx, w_args));

        const e_args = try std.json.Stringify.valueAlloc(a, .{ .file_path = item.name, .old_string = item.old, .new_string = item.new }, .{});
        defer a.free(e_args);
        a.free(try @import("edit.zig").execute(&ctx, e_args));
        try expectFileHolds(tmp.dir, item.name, item.expected);

        const w_after = try std.json.Stringify.valueAlloc(a, .{ .file_path = item.name, .content = "overwrite2\n" }, .{});
        defer a.free(w_after);
        try testing.expectError(error.PartiallyRead, @import("write.zig").execute(&ctx, w_after));
    }

    const same_dst_full = try std.fs.path.join(a, &.{ root, "same_dst.txt" });
    defer a.free(same_dst_full);
    const same_dst_entry = rs.get(same_dst_full) orelse return error.TestExpectedEqual;
    try testing.expect(same_dst_entry.seen == .whole);
    const w_same_dst = try std.json.Stringify.valueAlloc(a, .{ .file_path = "same_dst.txt", .content = "allowed\n" }, .{});
    defer a.free(w_same_dst);
    a.free(try @import("write.zig").execute(&ctx, w_same_dst));
    try expectFileHolds(tmp.dir, "same_dst.txt", "allowed\n");

    if (has_case_fold) {
        var rs_case = read_state.ReadState.init(a);
        defer rs_case.deinit();
        var ctx_case = ToolContext.simple(a);
        ctx_case.cwd_abs = root;
        ctx_case.resolve_relative_paths = true;
        ctx_case.read_state = &rs_case;

        a.free(try @import("read.zig").execute(&ctx_case, "{\"file_path\":\"StaleCase.txt\"}"));
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "StaleCase.txt", .data = "k2-ext\nk2\n" });

        const case_patch = "*** Begin Patch\n*** Update File: StaleCase.txt\n*** Move to: STALECASE.TXT\n@@\n-k2-ext\n+k3\n*** End Patch\n";
        const case_args = try std.json.Stringify.valueAlloc(a, .{ .patch = case_patch }, .{});
        defer a.free(case_args);
        a.free(try execute(&ctx_case, case_args));

        try testing.expectEqual(@as(usize, 1), rs_case.map.count());
        const case_full = try std.fs.path.join(a, &.{ root, "STALECASE.TXT" });
        defer a.free(case_full);
        const case_entry = rs_case.get(case_full) orelse return error.TestExpectedEqual;
        try testing.expect(case_entry.seen == .lines);

        const w_case = try std.json.Stringify.valueAlloc(a, .{ .file_path = "STALECASE.TXT", .content = "overwrite\n" }, .{});
        defer a.free(w_case);
        try testing.expectError(error.PartiallyRead, @import("write.zig").execute(&ctx_case, w_case));

        const e_case = try std.json.Stringify.valueAlloc(a, .{ .file_path = "STALECASE.TXT", .old_string = "k3", .new_string = "k4" }, .{});
        defer a.free(e_case);
        a.free(try @import("edit.zig").execute(&ctx_case, e_case));
        try expectFileHolds(tmp.dir, "STALECASE.TXT", "k4\nk2\n");
    }
}

test "alias read before delete and move onto path stays partially read via original alias" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const fixed_ns: i128 = 1_700_000_000 * std.time.ns_per_s;
    const has_case_fold = try foldsCase(tmp.dir);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "foo.txt", .data = "old-read\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "unread.txt", .data = "secret-1\nsecret-2\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "ext.txt", .data = "ext-read\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "unread2.txt", .data = "hidden-1\nhidden-2\n" });
    try setTestMtimeNs(tmp.dir, "foo.txt", fixed_ns);
    try setTestMtimeNs(tmp.dir, "ext.txt", fixed_ns);
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];

    var rs = read_state.ReadState.init(a);
    defer rs.deinit();
    var ctx = ToolContext.simple(a);
    ctx.cwd_abs = root;
    ctx.resolve_relative_paths = true;
    ctx.read_state = &rs;

    if (has_case_fold) {
        a.free(try @import("read.zig").execute(&ctx, "{\"file_path\":\"FOO.TXT\"}"));
        try testing.expectEqual(@as(usize, 1), rs.identities.count());

        const del_args = try std.json.Stringify.valueAlloc(a, .{ .patch = "*** Begin Patch\n*** Delete File: foo.txt\n*** End Patch\n" }, .{});
        defer a.free(del_args);
        a.free(try execute(&ctx, del_args));
        try testing.expectEqual(@as(usize, 0), rs.identities.count());

        const foo_upper_full = try std.fs.path.join(a, &.{ root, "FOO.TXT" });
        defer a.free(foo_upper_full);
        const del_entry = rs.get(foo_upper_full) orelse return error.TestExpectedEqual;
        try testing.expect(del_entry.identity == null);
        try testing.expectEqual(std.math.minInt(i128), del_entry.mtime_ns);

        const move_args = try std.json.Stringify.valueAlloc(a, .{ .patch = "*** Begin Patch\n*** Update File: unread.txt\n*** Move to: foo.txt\n@@\n-secret-1\n+SECRET-1\n*** End Patch\n" }, .{});
        defer a.free(move_args);
        a.free(try execute(&ctx, move_args));
        try setTestMtimeNs(tmp.dir, "foo.txt", fixed_ns);

        const w_foo = try std.json.Stringify.valueAlloc(a, .{ .file_path = "FOO.TXT", .content = "overwrite\n" }, .{});
        defer a.free(w_foo);
        try testing.expectError(error.PartiallyRead, @import("write.zig").execute(&ctx, w_foo));

        const e_foo = try std.json.Stringify.valueAlloc(a, .{ .file_path = "FOO.TXT", .old_string = "SECRET-1", .new_string = "EDITED" }, .{});
        defer a.free(e_foo);
        a.free(try @import("edit.zig").execute(&ctx, e_foo));
        try expectFileHolds(tmp.dir, "foo.txt", "EDITED\nsecret-2\n");
    }

    const ext_alias: []const u8 = if (has_case_fold) "EXT.TXT" else blk: {
        if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
        tmp.dir.symLink(testing.io, "ext.txt", "ext_link.txt", .{}) catch return error.SkipZigTest;
        break :blk "ext_link.txt";
    };
    const r_ext = try std.json.Stringify.valueAlloc(a, .{ .file_path = ext_alias }, .{});
    defer a.free(r_ext);
    a.free(try @import("read.zig").execute(&ctx, r_ext));
    try tmp.dir.deleteFile(testing.io, "ext.txt");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "hold.txt", .data = "hold\n" });

    const move_ext = try std.json.Stringify.valueAlloc(a, .{ .patch = "*** Begin Patch\n*** Update File: unread2.txt\n*** Move to: ext.txt\n@@\n-hidden-1\n+HIDDEN-1\n*** End Patch\n" }, .{});
    defer a.free(move_ext);
    a.free(try execute(&ctx, move_ext));
    try setTestMtimeNs(tmp.dir, "ext.txt", fixed_ns);

    const w_ext = try std.json.Stringify.valueAlloc(a, .{ .file_path = ext_alias, .content = "overwrite\n" }, .{});
    defer a.free(w_ext);
    try testing.expectError(error.PartiallyRead, @import("write.zig").execute(&ctx, w_ext));

    const e_ext = try std.json.Stringify.valueAlloc(a, .{ .file_path = ext_alias, .old_string = "HIDDEN-1", .new_string = "EDITED" }, .{});
    defer a.free(e_ext);
    a.free(try @import("edit.zig").execute(&ctx, e_ext));
    try expectFileHolds(tmp.dir, "ext.txt", "EDITED\nhidden-2\n");
}
