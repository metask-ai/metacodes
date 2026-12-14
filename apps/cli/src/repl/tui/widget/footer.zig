const std = @import("std");
const term = @import("../term.zig");
const Theme = @import("../theme.zig").Theme;
const PermissionMode = @import("agentcore-sdk").protocol.PermissionMode;

pub const Agents = struct { running: usize, total: usize };
pub const Notice = struct { text: []const u8, tone: enum { progress, warning, failure } };
const McpProgress = @import("../../../mcp_status.zig").Progress;

pub fn mcpNotice(current: ?McpProgress, viewed: ?McpProgress, buf: []u8) ?Notice {
    const s = current orelse return null;
    if (s.total == 0) return null;
    if (s.connecting()) {
        const text = std.fmt.bufPrint(buf, "connecting to MCP servers ({d}/{d})", .{ s.settled, s.total }) catch return null;
        return .{ .text = text, .tone = .progress };
    }
    if (s.failed == 0 or std.meta.eql(current, viewed)) return null;
    const auth = @min(s.needs_auth, s.failed);
    const other = s.failed - auth;
    var w: std.Io.Writer = .fixed(buf);
    if (other != 0) w.print("{d} MCP {s} failed", .{ other, if (other == 1) "server" else "servers" }) catch return null;
    if (auth != 0) w.print("{s}{d} MCP {s} auth", .{
        if (other != 0) ", " else "",
        auth,
        if (auth == 1) "server needs" else "servers need",
    }) catch return null;
    w.writeAll(" · /mcp") catch return null;
    return .{ .text = w.buffered(), .tone = if (other != 0) .failure else .warning };
}

pub const View = struct {
    mode: PermissionMode,
    generating: bool,
    editor: []const u8,
    exit_hint: ?[]const u8,
    agents: Agents,
    newline_hint: []const u8,
    notice: ?Notice,
    pending_mode: ?PermissionMode = null,
};

pub fn draw(w: *std.Io.Writer, cols: usize, th: Theme, view: View) void {
    var room: usize = if (cols > 1) cols - 1 else 0;
    if (view.exit_hint) |text| {
        w.writeAll(th.dim) catch {};
        if (room > 0) {
            w.writeAll(" ") catch {};
            _ = writeClippedWidth(w, text, room - 1);
        }
        w.writeAll(th.reset) catch {};
        return;
    }
    const title = modeTitle(view.mode);
    const paste_placeholder = !view.generating and std.mem.indexOf(u8, view.editor, "[Pasted text #") != null;
    const show_mode = (title.len != 0 or view.pending_mode != null) and !paste_placeholder;
    var mode_buf: [128]u8 = undefined;
    const mode_plain = if (!show_mode)
        ""
    else if (view.pending_mode) |pending|
        (std.fmt.bufPrint(&mode_buf, " {s} {s} → {s} once this turn ends", .{ modeSymbol(view.mode), if (title.len != 0) title else "default", pendingTitle(pending) }) catch "")
    else
        (std.fmt.bufPrint(&mode_buf, " {s} {s} on (shift+tab to cycle)", .{ modeSymbol(view.mode), title }) catch "");
    var hint_buf: [96]u8 = undefined;
    const hint: []const u8 = blk: {
        if (view.generating) {
            const base = if (show_mode) " · esc to interrupt" else " esc to interrupt";
            if (view.agents.running > 0) break :blk std.fmt.bufPrint(&hint_buf, "{s} · ↓ to manage", .{base}) catch base;
            break :blk base;
        }
        if (paste_placeholder) break :blk " paste again to expand";
        if (std.mem.indexOfScalar(u8, view.editor, '\n') != null) {
            break :blk std.fmt.bufPrint(&hint_buf, "  {s}", .{view.newline_hint}) catch " ? for shortcuts";
        }
        if (view.editor.len != 0) break :blk "";
        const base = if (show_mode) "" else " ? for shortcuts";
        if (view.agents.total > 0) break :blk std.fmt.bufPrint(&hint_buf, "{s} · ← for agents", .{base}) catch base;
        break :blk base;
    };
    if (show_mode) {
        w.writeAll(modeColor(th, view.mode)) catch {};
        room -= writeClippedWidth(w, mode_plain, room);
        w.writeAll(th.reset) catch {};
    }
    w.writeAll(th.dim) catch {};
    room -= writeClippedWidth(w, hint, room);
    w.writeAll(th.reset) catch {};
    if (view.notice) |n| {
        const lead: []const u8 = if (mode_plain.len == 0 and hint.len == 0) " " else " · ";
        const used = term.displayWidth(mode_plain) + term.displayWidth(hint);
        const need = term.displayWidth(lead) + term.displayWidth(n.text);
        if (used + need < cols) {
            w.writeAll(th.dim) catch {};
            w.writeAll(lead) catch {};
            w.writeAll(switch (n.tone) {
                .progress => th.dim,
                .warning => th.warn,
                .failure => th.danger,
            }) catch {};
            w.writeAll(n.text) catch {};
            w.writeAll(th.reset) catch {};
        }
    }
}

pub fn nativeMode(m: anytype) PermissionMode {
    return switch (m) {
        .default, .prompt => .default,
        .accept_edits => .accept_edits,
        .auto => .auto,
        .dont_ask => .dont_ask,
        .bypass_permissions, .bypass => .full_access,
    };
}

fn pendingTitle(m: PermissionMode) []const u8 {
    const title = modeTitle(m);
    return if (title.len != 0) title else "default";
}

pub fn modeTitle(m: PermissionMode) []const u8 {
    return switch (m) {
        .default => "",
        .accept_edits => "accept edits",
        .full_access => "bypass permissions",
        .dont_ask => "don't ask",
        .auto => "auto mode",
    };
}

pub fn modeSymbol(m: PermissionMode) []const u8 {
    return if (m == .default) "" else "\u{23f5}\u{23f5}";
}

pub fn modeColor(th: Theme, m: PermissionMode) []const u8 {
    return switch (m) {
        .default => th.dim,
        .accept_edits => th.mode_accept,
        .full_access, .dont_ask => th.danger,
        .auto => th.warn,
    };
}

pub fn writeClippedWidth(w: *std.Io.Writer, s: []const u8, max_w: usize) usize {
    if (max_w == 0) return 0;
    const width = term.displayWidth(s);
    if (width <= max_w) {
        w.writeAll(s) catch {};
        return width;
    }
    var vis: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const b = s[i];
        const n: usize = if (b < 0x80) 1 else if (b >= 0xF0) 4 else if (b >= 0xE0) 3 else if (b >= 0xC0) 2 else 1;
        const nb = if (n <= s.len - i) n else 1;
        const end = @min(i + nb, s.len);
        const cw = term.displayWidth(s[i..end]);
        if (vis + cw > max_w - 1) break;
        w.writeAll(s[i..end]) catch {};
        vis += cw;
        i = end;
    }
    w.writeAll("…") catch {};
    return vis + 1;
}
