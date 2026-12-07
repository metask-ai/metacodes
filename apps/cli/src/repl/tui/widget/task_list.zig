const std = @import("std");
const ansi = @import("../ansi.zig");
const term = @import("../term.zig");
const Theme = @import("../theme.zig").Theme;

pub fn draw(w: *std.Io.Writer, tasks: anytype, now: i64, max_lines: u16, cols: usize, th: Theme, unicode: bool) u16 {
    if (max_lines == 0) return 0;
    var visible: usize = 0;
    for (tasks) |t| {
        if (rowVisible(t, now)) visible += 1;
    }
    if (visible == 0) return 0;

    const cap = if (visible <= max_lines) visible else if (max_lines >= 2) max_lines - 1 else 1;
    var pick_buf: [16]usize = undefined;
    const rows = pickRows(tasks, now, cap, &pick_buf);
    const max_w = if (cols > 6) cols - 6 else 8;
    for (rows) |index| {
        const t = tasks[index];
        const icon: []const u8 = switch (t.status) {
            .in_progress => if (unicode) "◼" else "[*]",
            .pending => if (unicode) "◻" else "[ ]",
            .completed => if (unicode) "✓" else "[x]",
            .deleted => "",
        };
        const color = switch (t.status) {
            .in_progress => th.warn,
            .pending, .deleted => th.dim,
            .completed => th.success,
        };
        const label = t.active_form orelse t.subject;
        const end = truncateToWidth(label, max_w);
        w.writeAll(ansi.clear.line) catch {};
        w.print("  {s}{s}{s} {s}", .{ color, icon, th.reset, label[0..end] }) catch {};
        if (end < label.len) w.writeAll("…") catch {};
        w.writeAll("\r\n") catch {};
    }
    var n: u16 = @intCast(rows.len);
    if (visible > rows.len and n < max_lines) {
        w.writeAll(ansi.clear.line) catch {};
        w.print("  {s}… +{d} more{s}\r\n", .{ th.dim, visible - rows.len, th.reset }) catch {};
        n += 1;
    }
    return n;
}

pub fn completedWithinTtl(completed_ms: i64, now: i64) bool {
    return completed_ms != 0 and now >= completed_ms and now - completed_ms <= 30_000;
}

fn rowVisible(t: anytype, now: i64) bool {
    return switch (t.status) {
        .pending, .in_progress => true,
        .completed => completedWithinTtl(t.completed_ms, now),
        .deleted => false,
    };
}

pub fn pickRows(tasks: anytype, now: i64, cap: usize, out: []usize) []usize {
    const limit = @min(cap, out.len);
    var n: usize = 0;
    while (n < limit) : (n += 1) {
        var best: ?usize = null;
        for (tasks, 0..) |t, i| {
            if (t.status != .in_progress or isPicked(out[0..n], i)) continue;
            if (best) |b| {
                const previous = tasks[b];
                if (t.claim_seq < previous.claim_seq or (t.claim_seq == previous.claim_seq and i <= b)) continue;
            }
            best = i;
        }
        out[n] = best orelse break;
    }
    for (tasks, 0..) |t, i| {
        if (n == limit) break;
        if (t.status != .pending) continue;
        out[n] = i;
        n += 1;
    }
    while (n < limit) : (n += 1) {
        var best: ?usize = null;
        for (tasks, 0..) |t, i| {
            if (t.status != .completed or !completedWithinTtl(t.completed_ms, now) or isPicked(out[0..n], i)) continue;
            if (best) |b| {
                if (t.completed_ms <= tasks[b].completed_ms) continue;
            }
            best = i;
        }
        out[n] = best orelse break;
    }
    std.mem.sort(usize, out[0..n], {}, std.sort.asc(usize));
    return out[0..n];
}

fn isPicked(picked: []const usize, index: usize) bool {
    return std.mem.indexOfScalar(usize, picked, index) != null;
}

pub fn truncateToWidth(text: []const u8, max_w: usize) usize {
    if (term.displayWidth(text) <= max_w) return text.len;
    var cur: usize = 0;
    var i: usize = 0;
    var end: usize = 0;
    while (i < text.len) {
        const b = text[i];
        const n: usize = if (b < 0x80) 1 else if (b >= 0xF0) 4 else if (b >= 0xE0) 3 else if (b >= 0xC0) 2 else 1;
        const nb = if (n <= text.len - i) n else 1;
        const cw = term.displayWidth(text[i .. i + nb]);
        if (cur + cw > max_w - 1) break;
        cur += cw;
        i += nb;
        end = i;
    }
    return end;
}
