//! Where the fixed region's top is once the terminal has been resized.
//!
//! Every frame climbs from the cursor back to the region's top with a relative
//! cursor-up: an absolute DECSC row does not follow a scroll, and Warp ignores
//! DECRC. The climb counts rows, and most terminals re-wrap their lines when
//! the window narrows, so a rule drawn across 100 columns is two rows at 80.
//! Climbing the rows the frame was drawn with then stops inside the old frame:
//! each resize left the first half of the old rule above the box and the old
//! footer below it. An `Anchor` keeps what the climb needs to count the rows
//! the terminal holds now: the width of every row above the cursor, and the
//! cursor's column.

const std = @import("std");
const term = @import("term.zig");

/// Rows right above the cursor whose width an anchor keeps. A climb stops at
/// the top of the screen, so rows further up than any screen is tall change
/// nothing; they count one row each.
pub const tracked_rows = 256;

pub const Anchor = struct {
    /// The cursor's row, counted from the region's top.
    rows_above: u16 = 0,
    /// The cursor's column on that row (0-based), and the row's width.
    cursor_col: u16 = 0,
    cursor_row_width: u16 = 0,
    /// Terminal width when the frame was drawn (0: unknown, the rows above
    /// count one row each in a terminal that clips).
    drawn_cols: u16 = 0,
    /// Display widths of the `known` rows right above the cursor, top first.
    widths: [tracked_rows]u16 = undefined,
    known: u16 = 0,
    below: [tracked_rows]u16 = undefined,
    below_known: u16 = 0,
    lowered: u16 = 0,
    awaiting: ?Awaiting = null,

    pub const Awaiting = struct { due_ms: i64, rows: u16, cols: u16 };

    /// The anchor of a frame drawn `drawn_cols` wide whose rows start at
    /// `rows`: one row per `\n`, escapes take no columns, `\r` returns to
    /// column 0.
    pub fn measure(rows: []const u8, rows_above: u16, cursor_col: u16, drawn_cols: u16) Anchor {
        var anchor: Anchor = .{ .rows_above = rows_above, .cursor_col = cursor_col, .drawn_cols = drawn_cols };
        anchor.known = @min(rows_above, tracked_rows);
        @memset(anchor.widths[0..anchor.known], 0);
        const first_kept = rows_above - anchor.known;
        var row: u16 = 0;
        var at: usize = 0;
        while (at < rows.len and row < rows_above) : (row += 1) {
            const scanned = scanRow(rows, at);
            if (row >= first_kept) anchor.widths[row - first_kept] = clampWidth(scanned.width);
            at = scanned.next;
        }
        if (row < rows_above or at >= rows.len) return anchor;
        const cursor_row = scanRow(rows, at);
        anchor.cursor_row_width = clampWidth(cursor_row.width);
        at = cursor_row.next;
        while (at < rows.len and anchor.below_known < tracked_rows) : (anchor.below_known += 1) {
            const scanned = scanRow(rows, at);
            anchor.below[anchor.below_known] = clampWidth(scanned.width);
            at = scanned.next;
        }
        while (anchor.below_known > 0 and anchor.below[anchor.below_known - 1] == 0) anchor.below_known -= 1;
        return anchor;
    }

    /// The anchor of a frame the cursor rests at the end of (a dialog that
    /// writes its frame and waits for a key).
    pub fn atEnd(frame: []const u8, drawn_cols: u16) Anchor {
        const rows_above = std.mem.count(u8, frame, "\n");
        const last_row = if (std.mem.lastIndexOfScalar(u8, frame, '\n')) |nl| nl + 1 else 0;
        const cursor_col = scanRow(frame, last_row).col;
        return measure(frame, clampWidth(rows_above), clampWidth(cursor_col), drawn_cols);
    }

    /// Rows from the cursor up to the region's top while the terminal is
    /// `cols` wide. A terminal that re-wraps spreads each row over
    /// ceil(width / cols) rows, the cursor's own line included; one that
    /// clips keeps the rows the frame took when it was drawn.
    pub fn climb(self: *const Anchor, cols: u16, reflows: bool) u16 {
        const at = if (reflows) cols else self.drawn_cols;
        if (at == 0) return self.rows_above +| self.lowered;
        var rows: u32 = self.rows_above - self.known;
        for (self.widths[0..self.known]) |width| rows += rowsAt(width, at);
        rows += self.cursorRow(at);
        rows += self.lowered;
        return @intCast(@min(rows, std.math.maxInt(u16)));
    }

    pub fn rowsBelow(self: *const Anchor, cols: u16, reflows: bool) u16 {
        const at = if (reflows) cols else self.drawn_cols;
        if (at == 0) return self.below_known;
        var rows: u32 = (rowsAt(self.cursor_row_width, at) - 1) -| self.cursorRow(at);
        for (self.below[0..self.below_known]) |width| rows += rowsAt(width, at);
        return @intCast(@min(rows, std.math.maxInt(u16)));
    }

    pub fn lowering(self: *const Anchor, cols: u16, reflows: bool, screen_rows: u16, reported_row: u16) u16 {
        if (reported_row == 0 or reported_row > screen_rows) return 0;
        return self.rowsBelow(cols, reflows) -| (screen_rows - reported_row);
    }

    /// The row of its line the cursor is on at `cols`. A cursor that printed
    /// to the end of a full row waits on it (DEC pending wrap) rather than
    /// on the next row.
    fn cursorRow(self: *const Anchor, cols: u16) u32 {
        const col = self.cursor_col;
        if (col > 0 and col == self.cursor_row_width and col % cols == 0) return col / cols - 1;
        return col / cols;
    }
};

pub const Advance = struct {
    rows: u32 = 0,
    col: u16 = 0,

    pub fn through(self: Advance, bytes: []const u8, cols: u16) Advance {
        const width: usize = @max(cols, 1);
        var rows = self.rows;
        var col: usize = self.col;
        var i: usize = 0;
        while (i < bytes.len) {
            switch (bytes[i]) {
                0x1b => {
                    i += @max(escapeLen(bytes[i..]), 1);
                    continue;
                },
                '\r' => col = 0,
                '\n' => {
                    rows +|= 1;
                    col = 0;
                },
                0x0b, 0x0c => rows +|= 1,
                0x08 => col -|= 1,
                '\t' => col = @max(col, @min((col / 8 + 1) * 8, width - 1)),
                else => |b| if (b >= 0x20) {
                    const len = @min(std.unicode.utf8ByteSequenceLength(b) catch 1, bytes.len - i);
                    const glyph = term.displayWidth(bytes[i .. i + len]);
                    if (glyph > 0 and col + glyph > width) {
                        rows +|= 1;
                        col = 0;
                    }
                    col += glyph;
                    i += len;
                    continue;
                },
            }
            i += 1;
        }
        return .{ .rows = rows, .col = clampWidth(col) };
    }
};

const Row = struct {
    /// Widest column the row reached.
    width: usize,
    /// Column the row ended on.
    col: usize,
    /// Index after the row's `\n` (or the end of the bytes).
    next: usize,
};

/// Scan one row from `start`: escapes take no columns, `\r` returns to
/// column 0, a `\n` ends the row.
fn scanRow(bytes: []const u8, start: usize) Row {
    var col: usize = 0;
    var width: usize = 0;
    var i = start;
    while (i < bytes.len) {
        switch (bytes[i]) {
            0x1b => {
                i += escapeLen(bytes[i..]);
                continue;
            },
            '\r' => col = 0,
            '\n' => return .{ .width = width, .col = col, .next = i + 1 },
            else => |b| if (b >= 0x20) {
                const len = @min(std.unicode.utf8ByteSequenceLength(b) catch 1, bytes.len - i);
                col += term.displayWidth(bytes[i .. i + len]);
                width = @max(width, col);
                i += len;
                continue;
            },
        }
        i += 1;
    }
    return .{ .width = width, .col = col, .next = bytes.len };
}

fn rowsAt(width: u16, cols: u16) u32 {
    if (width <= cols) return 1;
    return (@as(u32, width) + cols - 1) / cols;
}

fn clampWidth(width: usize) u16 {
    return @intCast(@min(width, std.math.maxInt(u16)));
}

/// Bytes of the escape sequence at `s[0] == ESC`: CSI up to its final byte;
/// OSC up to BEL or ST; DCS, SOS, PM and APC up to ST; an escape with
/// intermediate bytes (`ESC ( B`) up to its final byte, or up to the byte
/// that cannot end it; anything else two bytes.
fn escapeLen(s: []const u8) usize {
    if (s.len < 2) return s.len;
    switch (s[1]) {
        '[' => {
            var j: usize = 2;
            while (j < s.len) : (j += 1) {
                if (s[j] >= 0x40 and s[j] <= 0x7e) return j + 1;
            }
            return s.len;
        },
        ']', 'P', 'X', '^', '_' => {
            var j: usize = 2;
            while (j < s.len) : (j += 1) {
                if (s[1] == ']' and s[j] == 0x07) return j + 1;
                if (s[j] == 0x1b and j + 1 < s.len and s[j + 1] == '\\') return j + 2;
            }
            return s.len;
        },
        0x20...0x2f => {
            var j: usize = 2;
            while (j < s.len and s[j] >= 0x20 and s[j] <= 0x2f) : (j += 1) {}
            return if (j < s.len and s[j] >= 0x30 and s[j] <= 0x7e) j + 1 else j;
        },
        else => return 2,
    }
}

const testing = std.testing;

test "measure reads the visible width of each row above the cursor, and of the cursor's" {
    const frame = "\x1b[2K\x1b[36m" ++ "─" ** 99 ++ "\x1b[0m\r\n" ++
        "\x1b[2K\x1b[36m❯ \x1b[0m你好\r\n" ++
        "\x1b[2K" ++ "─" ** 99 ++ "\r\n";
    const anchor = Anchor.measure(frame, 1, 2, 100);
    try testing.expectEqual(@as(u16, 1), anchor.known);
    try testing.expectEqual(@as(u16, 99), anchor.widths[0]);
    try testing.expectEqual(@as(u16, 6), anchor.cursor_row_width);
}

test "measure skips OSC strings and counts a carriage return as a new column 0" {
    const frame = "\x1b]8;;https://example.com\x07link\x1b]8;;\x1b\\\r\n" ++ "abcdef\rxy\r\n";
    const anchor = Anchor.measure(frame, 2, 0, 80);
    try testing.expectEqual(@as(u16, 4), anchor.widths[0]);
    try testing.expectEqual(@as(u16, 6), anchor.widths[1]);
}

test "a narrower terminal re-wraps every wide row above the cursor" {
    // Rule (99), content row with the cursor at column 2: the frame's own
    // count is 1, but at 60 columns the rule is two rows.
    const anchor = Anchor.measure("─" ** 99 ++ "\r\n❯ hi", 1, 2, 100);
    try testing.expectEqual(@as(u16, 1), anchor.climb(100, true));
    try testing.expectEqual(@as(u16, 2), anchor.climb(60, true));
    try testing.expectEqual(@as(u16, 3), anchor.climb(40, true));
    // A rule exactly as wide as the terminal still fits on one row.
    try testing.expectEqual(@as(u16, 1), anchor.climb(99, true));
}

test "a terminal that clips keeps the rows the frame took when it was drawn" {
    const anchor = Anchor.measure("─" ** 99 ++ "\r\n", 1, 70, 100);
    try testing.expectEqual(@as(u16, 1), anchor.climb(60, false));
    // A row wider than the terminal it was drawn on wrapped right then.
    const wrapped = Anchor.measure("─" ** 64 ++ "\r\n", 1, 0, 60);
    try testing.expectEqual(@as(u16, 2), wrapped.climb(60, false));
}

test "the cursor's own line wraps under it" {
    // Cursor at column 70 of its row: at 60 columns it sits on the row
    // after the one its line starts on.
    const anchor = Anchor.measure("─" ** 50 ++ "\r\n" ++ "x" ** 80, 1, 70, 100);
    try testing.expectEqual(@as(u16, 2), anchor.climb(60, true));
    try testing.expectEqual(@as(u16, 1), anchor.climb(80, true));
}

test "rows beyond the tracked window count one row each" {
    var frame: std.ArrayList(u8) = .empty;
    defer frame.deinit(testing.allocator);
    const total = tracked_rows + 4;
    for (0..total) |_| try frame.appendSlice(testing.allocator, "─" ** 30 ++ "\r\n");
    const anchor = Anchor.measure(frame.items, total, 0, 80);
    try testing.expectEqual(@as(u16, tracked_rows), anchor.known);
    // Tracked rows are two rows each at 20 columns; the four oldest count one.
    try testing.expectEqual(@as(u16, 4 + 2 * tracked_rows), anchor.climb(20, true));
}

test "a default anchor climbs nothing and a bare row count climbs that many rows" {
    const none: Anchor = .{};
    try testing.expectEqual(@as(u16, 0), none.climb(40, true));
    const bare: Anchor = .{ .rows_above = 3 };
    try testing.expectEqual(@as(u16, 3), bare.climb(40, true));
    try testing.expectEqual(@as(u16, 3), bare.climb(40, false));
}

test "a dialog's anchor rests where its frame ends" {
    // A 64-wide box: three rows, the cursor after the bottom edge's last
    // column. At 40 columns each row is two rows, and so is the cursor's.
    const box = "╭" ++ "─" ** 62 ++ "╮\n│" ++ " " ** 62 ++ "│\n╰" ++ "─" ** 62 ++ "╯";
    const anchor = Anchor.atEnd(box, 80);
    try testing.expectEqual(@as(u16, 2), anchor.rows_above);
    try testing.expectEqual(@as(u16, 64), anchor.cursor_col);
    try testing.expectEqual(@as(u16, 2), anchor.climb(80, true));
    try testing.expectEqual(@as(u16, 5), anchor.climb(40, true));
    // A box exactly as wide as the terminal: the cursor waits at the end of
    // the bottom edge (pending wrap), not on the row below it.
    try testing.expectEqual(@as(u16, 2), anchor.climb(64, true));
    try testing.expectEqual(@as(u16, 5), anchor.climb(32, true));
    // A frame ending in a newline leaves the cursor at column 0 of the row after it.
    const ended = Anchor.atEnd("\x1b[2Kone\r\n\x1b[2Ktwo\r\n", 80);
    try testing.expectEqual(@as(u16, 2), ended.rows_above);
    try testing.expectEqual(@as(u16, 0), ended.cursor_col);
}

test "a frame shorter than its cursor row counts the missing rows as empty" {
    const anchor = Anchor.measure("─" ** 90, 3, 0, 100);
    try testing.expectEqual(@as(u16, 90), anchor.widths[0]);
    try testing.expectEqual(@as(u16, 0), anchor.widths[1]);
    try testing.expectEqual(@as(u16, 4), anchor.climb(60, true));
}

const kitty_box = "\x1b[2K\x1b[36m" ++ "─" ** 91 ++ "\x1b[0m\r\n" ++
    "\x1b[2K\x1b[36m❯ \x1b[0mTry probe\r\n" ++
    "\x1b[2K\x1b[36m" ++ "─" ** 91 ++ "\x1b[0m\r\n" ++
    "\x1b[2K ? for shortcuts\x1b[2A\x1b[1G\x1b[2C";

test "measure reads the rows below the cursor, but not the empty rows a frame ends on" {
    const anchor = Anchor.measure(kitty_box, 1, 2, 92);
    try testing.expectEqual(@as(u16, 2), anchor.below_known);
    try testing.expectEqual(@as(u16, 91), anchor.below[0]);
    try testing.expectEqual(@as(u16, 16), anchor.below[1]);
    const help = Anchor.measure("─" ** 10 ++ "\r\n❯ \r\n" ++ "─" ** 10 ++ "\r\n\r\n  help\r\n\x1b[1A", 1, 2, 80);
    try testing.expectEqual(@as(u16, 3), help.below_known);
    try testing.expectEqual(@as(u16, 0), help.below[1]);
    try testing.expectEqual(@as(u16, 6), help.below[2]);
}

test "the rows below the cursor re-wrap at the new width, the rest of the cursor's own line included" {
    const anchor = Anchor.measure(kitty_box, 1, 2, 92);
    try testing.expectEqual(@as(u16, 2), anchor.rowsBelow(92, true));
    try testing.expectEqual(@as(u16, 3), anchor.rowsBelow(88, true));
    try testing.expectEqual(@as(u16, 4), anchor.rowsBelow(40, true));
    try testing.expectEqual(@as(u16, 2), anchor.rowsBelow(60, false));
    const long = Anchor.measure("─" ** 50 ++ "\r\n❯ " ++ "x" ** 100 ++ "\r\n" ++ "─" ** 50, 1, 2, 120);
    try testing.expectEqual(@as(u16, 1), long.rowsBelow(120, true));
    try testing.expectEqual(@as(u16, 2), long.rowsBelow(60, true));
    const further = Anchor.measure("─" ** 50 ++ "\r\n❯ " ++ "x" ** 100 ++ "\r\n" ++ "─" ** 50, 1, 80, 120);
    try testing.expectEqual(@as(u16, 1), further.rowsBelow(60, true));
}

test "a cursor on its own row climbs as drawn, one pushed 1 to k rows lower climbs to the top counted from the screen's last row" {
    var anchor = Anchor.measure(kitty_box, 1, 2, 92);
    try testing.expectEqual(@as(u16, 0), anchor.lowering(88, true, 23, 20));
    try testing.expectEqual(@as(u16, 0), anchor.lowering(88, true, 23, 12));
    try testing.expectEqual(@as(u16, 2), anchor.climb(88, true));
    var k: u16 = 1;
    while (k <= 3) : (k += 1) {
        const row = 20 + k;
        anchor.lowered = anchor.lowering(88, true, 23, row);
        try testing.expectEqual(k, anchor.lowered);
        try testing.expectEqual(@as(u16, 18), row - anchor.climb(88, true));
    }
}

test "a report outside the screen lowers nothing" {
    const anchor = Anchor.measure(kitty_box, 1, 2, 92);
    try testing.expectEqual(@as(u16, 0), anchor.lowering(88, true, 23, 0));
    try testing.expectEqual(@as(u16, 0), anchor.lowering(88, true, 23, 24));
}

test "a frame with nothing below its cursor is never lowered" {
    const dialog = Anchor.atEnd("╭" ++ "─" ** 62 ++ "╮\n│" ++ " " ** 62 ++ "│\n╰" ++ "─" ** 62 ++ "╯", 80);
    try testing.expectEqual(@as(u16, 0), dialog.rowsBelow(40, true));
    try testing.expectEqual(@as(u16, 0), dialog.lowering(40, true, 23, 23));
}

test "advance moves down one row per line feed and ends at column 0 after one" {
    const moved = (Advance{}).through("first\nsecond\n", 80);
    try testing.expectEqual(@as(u32, 2), moved.rows);
    try testing.expectEqual(@as(u16, 0), moved.col);
}

test "advance wraps a line wider than the terminal and waits at the last column of a full one" {
    const wrapped = (Advance{}).through("x" ** 100, 80);
    try testing.expectEqual(@as(u32, 1), wrapped.rows);
    try testing.expectEqual(@as(u16, 20), wrapped.col);
    const full = (Advance{}).through("x" ** 80, 80);
    try testing.expectEqual(@as(u32, 0), full.rows);
    try testing.expectEqual(@as(u16, 80), full.col);
    try testing.expectEqual(@as(u32, 1), full.through("\n", 80).rows);
}

test "advance skips escapes, restarts the row at a carriage return and counts wide glyphs twice" {
    const styled = (Advance{}).through("\x1b[31mabc\x1b[0m\x1b]8;;https://x\x07de\rf", 80);
    try testing.expectEqual(@as(u32, 0), styled.rows);
    try testing.expectEqual(@as(u16, 1), styled.col);
    const wide = (Advance{ .col = 78 }).through("中文", 80);
    try testing.expectEqual(@as(u32, 1), wide.rows);
    try testing.expectEqual(@as(u16, 2), wide.col);
}

test "advance continues a half line from its column" {
    const moved = (Advance{ .col = 78 }).through("abcd\n", 80);
    try testing.expectEqual(@as(u32, 2), moved.rows);
    try testing.expectEqual(@as(u16, 0), moved.col);
}

test "advance moves a tab to the next stop and stops it at the last column without wrapping" {
    try testing.expectEqual(@as(u16, 8), (Advance{}).through("ab\t", 80).col);
    const edge = (Advance{ .col = 77 }).through("\t", 80);
    try testing.expectEqual(@as(u32, 0), edge.rows);
    try testing.expectEqual(@as(u16, 79), edge.col);
}

test "advance counts VT and FF as a line down and a backspace as a column back" {
    const down = (Advance{ .col = 5 }).through("\x0b\x0c", 80);
    try testing.expectEqual(@as(u32, 2), down.rows);
    try testing.expectEqual(@as(u16, 5), down.col);
    const back = (Advance{}).through("x" ** 80 ++ "\x08y", 80);
    try testing.expectEqual(@as(u32, 0), back.rows);
    try testing.expectEqual(@as(u16, 80), back.col);
}

test "advance skips charset designations and DCS, SOS, PM and APC strings" {
    const moved = (Advance{}).through("\x1b(Bab\x1bPq#0;2\x07\x1b\\cd\x1b_hid\x07den\x1b\\e\x1b(\x1b[31mfg", 80);
    try testing.expectEqual(@as(u32, 0), moved.rows);
    try testing.expectEqual(@as(u16, 7), moved.col);
}
