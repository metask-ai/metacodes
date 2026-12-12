//! The REPL's command dialogs — `/help`, `/skills`, `/login` — drawn as
//! Claude Code's bottom pane (`tui/dialog/pane.zig`).
//!
//! Each dialog is a small state machine: `draw` projects it onto a `Pane`,
//! `key` and `tick` move it and say whether to redraw or close. None of them
//! touches the terminal; `pane.run` owns that. When a dialog closes it leaves
//! an `outcome` for the command to print under its echo (`⎿  Login
//! interrupted`), the way Claude Code reports a dismissed dialog.

const std = @import("std");
const input = @import("input.zig");
const complete = @import("complete.zig");
const pane_mod = @import("tui/dialog/pane.zig");
const ui = @import("tui/ui.zig");
const term = @import("tui/term.zig");
const ansi = @import("tui/ansi.zig");
const Theme = @import("tui/theme.zig").Theme;
const kernel_auth = @import("../kernel_auth.zig");
const sign_in = @import("sign_in.zig");
const terminal_prompt = @import("../app/terminal_prompt.zig");

const Pane = pane_mod.Pane;
const Step = pane_mod.Step;

/// Rows a scrolling list may take, leaving the pane's chrome on screen.
pub fn listRows(term_rows: usize, chrome: usize) usize {
    return @max(3, term_rows -| chrome);
}

fn emphasis(th: Theme) []const u8 {
    return if (th.reset.len != 0) ansi.sgr.bold else "";
}

// ── /help ───────────────────────────────────────────────────────────────────

pub const HelpDialog = struct {
    pub const Tab = enum { general, commands, custom };

    catalog: complete.SlashCatalog,
    term_rows: usize,
    tab: Tab = .general,
    /// First visible entry of the current list.
    top: usize = 0,

    pub fn draw(self: *HelpDialog, p: *Pane) !void {
        try p.rule();
        try self.drawTabs(p);
        try p.blank();
        switch (self.tab) {
            .general => {
                try p.paragraph("", "metacodes understands your codebase, makes edits with your permission, and runs commands, right from your terminal.");
                try p.blank();
                try p.title("Shortcuts");
                var lines: std.ArrayList(u8) = .empty;
                defer lines.deinit(p.allocator);
                var sink: CrlfSink = .{ .out = &lines, .allocator = p.allocator };
                // The pane keeps the last column free; lay the grid out for that.
                _ = try ui.renderHelpLines(&sink, @import("tui/theme.zig").monochrome, @intCast(@min(p.cols -| 1, std.math.maxInt(u16))));
                var it = std.mem.splitSequence(u8, lines.items, "\r\n");
                while (it.next()) |line| {
                    if (line.len == 0) continue;
                    // renderHelpLines indents by two; the pane indents again.
                    try p.text(std.mem.trimStart(u8, line, " "));
                }
            },
            .commands => try self.drawList(p, .builtin, "Browse default commands", ""),
            .custom => try self.drawList(p, .skill, "Browse custom commands", "No custom commands. Add a Skill at .claude/skills/<name>/SKILL.md."),
        }
        try p.blank();
        try p.footer("←/→ or tab to switch · ↑/↓ to scroll · Esc to close");
    }

    fn drawTabs(self: *const HelpDialog, p: *Pane) !void {
        const th = p.th;
        const styled = th.reset.len != 0;
        const active = if (styled) ansi.sgr.reverse else "";
        const names = [_][]const u8{ "General", "Commands", "Custom commands" };
        var parts: [8]Pane.Span = undefined;
        var n: usize = 0;
        parts[n] = .{ .style = emphasis(th), .text = "Help" };
        n += 1;
        for (names, 0..) |name, i| {
            const on = @intFromEnum(self.tab) == i;
            parts[n] = .{ .text = "  " };
            n += 1;
            parts[n] = .{
                .style = if (on) active else th.dim,
                .text = if (on and !styled) bracketed(name) else name,
            };
            n += 1;
        }
        try p.spans(parts[0..n]);
    }

    fn bracketed(name: []const u8) []const u8 {
        if (std.mem.eql(u8, name, "General")) return "[General]";
        if (std.mem.eql(u8, name, "Commands")) return "[Commands]";
        return "[Custom commands]";
    }

    fn count(self: *const HelpDialog, kind: complete.SlashKind) usize {
        var n: usize = 0;
        for (self.catalog.entries) |cmd| n += @intFromBool(listed(cmd, kind));
        return n;
    }

    /// A command of `kind` as help lists it: once, by its own name, not again
    /// for each argument the `/` menu spells out (`/login openrouter`), and
    /// not at all when the menu hides it.
    fn listed(cmd: complete.SlashCmd, kind: complete.SlashKind) bool {
        return cmd.kind == kind and cmd.arg_of.len == 0 and !cmd.hidden;
    }

    /// Each entry takes two rows (name, description).
    fn visibleEntries(self: *const HelpDialog) usize {
        return @max(2, listRows(self.term_rows, 12) / 2);
    }

    fn drawList(self: *HelpDialog, p: *Pane, kind: complete.SlashKind, heading: []const u8, empty: []const u8) !void {
        const total = self.count(kind);
        if (total == 0) {
            try p.dim(empty);
            return;
        }
        try p.text(heading);
        try p.blank();
        const visible = self.visibleEntries();
        self.top = @min(self.top, total -| visible);
        var index: usize = 0;
        var shown: usize = 0;
        for (self.catalog.entries) |cmd| {
            if (!listed(cmd, kind)) continue;
            defer index += 1;
            if (index < self.top or shown >= visible) continue;
            shown += 1;
            const more_below = shown == visible and self.top + visible < total;
            const more_above = shown == 1 and self.top > 0;
            const marker = if (more_below) "↓ " else if (more_above) "↑ " else "  ";
            var name_buf: [96]u8 = undefined;
            const name = std.fmt.bufPrint(&name_buf, "{s}{s}{s}{s}", .{
                marker,
                cmd.name,
                if (cmd.hint.len != 0) " " else "",
                cmd.hint,
            }) catch cmd.name;
            try p.text(name);
            var desc_buf: [256]u8 = undefined;
            const desc = if (cmd.source.len != 0)
                std.fmt.bufPrint(&desc_buf, "    {s} ({s})", .{ cmd.desc, cmd.source }) catch cmd.desc
            else
                std.fmt.bufPrint(&desc_buf, "    {s}", .{cmd.desc}) catch cmd.desc;
            try p.dim(desc);
        }
    }

    pub fn key(self: *HelpDialog, k: input.Key) Step {
        switch (k) {
            .esc, .ctrl_c => return .done,
            .tab, .right => {
                self.tab = switch (self.tab) {
                    .general => .commands,
                    .commands => .custom,
                    .custom => .general,
                };
                self.top = 0;
                return .redraw;
            },
            .shift_tab, .left => {
                self.tab = switch (self.tab) {
                    .general => .custom,
                    .commands => .general,
                    .custom => .commands,
                };
                self.top = 0;
                return .redraw;
            },
            .down => {
                const kind: complete.SlashKind = switch (self.tab) {
                    .general => return .none,
                    .commands => .builtin,
                    .custom => .skill,
                };
                const total = self.count(kind);
                if (self.top + self.visibleEntries() >= total) return .none;
                self.top += 1;
                return .redraw;
            },
            .up => {
                if (self.tab == .general or self.top == 0) return .none;
                self.top -= 1;
                return .redraw;
            },
            else => return .none,
        }
    }

    pub fn tick(_: *HelpDialog) Step {
        return .none;
    }
};

/// Collects `ui.renderHelpLines` output.
const CrlfSink = struct {
    out: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    pub fn writeAll(self: *CrlfSink, bytes: []const u8) !void {
        try self.out.appendSlice(self.allocator, bytes);
    }
};

// ── /skills ─────────────────────────────────────────────────────────────────

/// Claude Code's `/skills`: every Skill with its `skillOverrides` state.
/// Enter or Space cycles the selected one through on → name-only →
/// user-invocable-only → off; typing (or `/`) searches. Closing reports the
/// Skills whose state changed (`changes`), which the command saves.
pub const SkillsDialog = struct {
    pub const State = enum {
        on,
        name_only,
        user_invocable_only,
        off,

        fn next(self: State) State {
            return switch (self) {
                .on => .name_only,
                .name_only => .user_invocable_only,
                .user_invocable_only => .off,
                .off => .on,
            };
        }
    };

    pub const Skill = struct {
        name: []const u8,
        description: []const u8,
        when_to_use: []const u8 = "",
        scope: []const u8,
        author_locked: bool = false,
    };

    pub const Change = struct { name: []const u8, state: State };

    pub const Catalog = struct {
        skills: []const Skill,
        states: []const State,
        issue_count: usize = 0,
    };

    /// A Skill whose state the dialog cannot change.
    pub const Lock = enum {
        none,
        /// `disable-model-invocation: true`: the model never sees it.
        author,
    };

    pub const Mode = enum { list, search };

    allocator: std.mem.Allocator,
    catalog: ?Catalog,
    term_rows: usize,
    /// State per snapshot record when the dialog opened, and now.
    initial: []State = &.{},
    current: []State = &.{},
    mode: Mode = .list,
    query: [64]u8 = undefined,
    query_len: usize = 0,
    sel: usize = 0,
    top: usize = 0,

    pub fn init(allocator: std.mem.Allocator, catalog: ?Catalog, term_rows: usize) !SkillsDialog {
        const states: []const State = if (catalog) |listed| listed.states else &.{};
        std.debug.assert(states.len == (if (catalog) |listed| listed.skills.len else 0));
        var self = SkillsDialog{ .allocator = allocator, .catalog = catalog, .term_rows = term_rows };
        self.initial = try allocator.dupe(State, states);
        errdefer allocator.free(self.initial);
        self.current = try allocator.dupe(State, states);
        return self;
    }

    pub fn deinit(self: *SkillsDialog) void {
        self.allocator.free(self.initial);
        self.allocator.free(self.current);
        self.* = undefined;
    }

    /// The Skills whose state the user changed (names borrowed from the
    /// snapshot), in catalog order.
    pub fn changes(self: *const SkillsDialog, allocator: std.mem.Allocator) ![]Change {
        var out: std.ArrayList(Change) = .empty;
        errdefer out.deinit(allocator);
        for (self.records(), self.initial, self.current) |record, before, after| {
            if (before != after) try out.append(allocator, .{ .name = record.name, .state = after });
        }
        return out.toOwnedSlice(allocator);
    }

    pub fn lockOf(record: *const Skill) Lock {
        return if (record.author_locked) .author else .none;
    }

    fn queryText(self: *const SkillsDialog) []const u8 {
        return self.query[0..self.query_len];
    }

    fn records(self: *const SkillsDialog) []const Skill {
        return if (self.catalog) |listed| listed.skills else &.{};
    }

    fn matches(self: *const SkillsDialog, record: *const Skill) bool {
        const q = self.queryText();
        if (q.len == 0) return true;
        return containsFold(record.name, q) or containsFold(record.description, q);
    }

    fn matchCount(self: *const SkillsDialog) usize {
        var n: usize = 0;
        for (self.records()) |*record| n += @intFromBool(self.matches(record));
        return n;
    }

    /// Index in the snapshot of the `nth` Skill that matches the query.
    fn nthMatch(self: *const SkillsDialog, nth: usize) ?usize {
        var n: usize = 0;
        for (self.records(), 0..) |*record, index| {
            if (!self.matches(record)) continue;
            if (n == nth) return index;
            n += 1;
        }
        return null;
    }

    fn visibleRows(self: *const SkillsDialog) usize {
        return listRows(self.term_rows, 12);
    }

    pub fn draw(self: *SkillsDialog, p: *Pane) !void {
        const th = p.th;
        try p.rule();
        try p.title("Skills");
        const total = self.records().len;
        const matches_n = self.matchCount();
        var count_buf: [48]u8 = undefined;
        const count = (if (self.query_len == 0)
            std.fmt.bufPrint(&count_buf, "{d} skill{s}", .{ total, if (total == 1) "" else "s" })
        else
            std.fmt.bufPrint(&count_buf, "{d}/{d} skills", .{ matches_n, total })) catch "";
        var head_buf: [160]u8 = undefined;
        try p.dim(std.fmt.bufPrint(&head_buf, "{s} · {s}", .{ count, switch (self.mode) {
            .list => "enter/space to cycle, / to search, Esc to close",
            .search => "type to filter · ↓/enter to select · esc to clear",
        } }) catch count);
        try p.blank();
        try p.search(self.queryText(), "Search skills…");
        // The cursor rests in the box only while it has the focus.
        if (self.mode == .list) p.cursor = null;

        if (self.catalog == null) {
            try p.text("The skill catalog did not load; run with METACODES_LOG=warn to see why.");
            return;
        }
        if (total == 0) {
            try p.text("No skills installed. Add one at .claude/skills/<name>/SKILL.md");
            try p.dim("(also read: ~/.claude/skills, .agents/skills, .codex/skills, .metacodes/skills)");
        } else if (matches_n == 0) {
            var none_buf: [96]u8 = undefined;
            try p.dim(std.fmt.bufPrint(&none_buf, "No skills match \"{s}\"", .{self.queryText()}) catch "No skills match");
        } else {
            const visible = self.visibleRows();
            self.sel = @min(self.sel, matches_n - 1);
            if (self.sel < self.top) self.top = self.sel;
            if (self.sel >= self.top + visible) self.top = self.sel + 1 - visible;
            var i = self.top;
            while (i < matches_n and i < self.top + visible) : (i += 1) {
                const index = self.nthMatch(i).?;
                try self.drawRow(p, index, self.mode == .list and i == self.sel);
            }
            if (self.top + visible < matches_n) {
                var more_buf: [32]u8 = undefined;
                try p.dim(std.fmt.bufPrint(&more_buf, "  ↓ {d} more", .{matches_n - self.top - visible}) catch "  ↓ more");
            }
        }
        if (self.catalog.?.issue_count != 0) {
            const issues = self.catalog.?.issue_count;
            try p.blank();
            var issue_buf: [96]u8 = undefined;
            try p.line(th.warn, std.fmt.bufPrint(&issue_buf, "{d} skill{s} did not load · /doctor", .{
                issues,
                if (issues == 1) "" else "s",
            }) catch "Some skills did not load");
        }
    }

    /// `❯ ✔ on         name · user · < 20 tok` (Claude Code's row).
    fn drawRow(self: *const SkillsDialog, p: *Pane, index: usize, selected: bool) !void {
        const th = p.th;
        const record = &self.records()[index];
        const lock = lockOf(record);
        const state: State = switch (lock) {
            .none => self.current[index],
            .author => if (self.current[index] == .off) .off else .user_invocable_only,
        };
        const ascii = std.mem.eql(u8, th.box_h, "-");
        const glyph: []const u8 = if (lock != .none)
            (if (ascii) "#" else "🔒")
        else switch (state) {
            .on => if (ascii) "+" else "✔",
            .name_only => if (ascii) "*" else "●",
            .user_invocable_only => if (ascii) "o" else "◯",
            .off => if (ascii) "x" else "✘",
        };
        const color: []const u8 = if (lock != .none) "" else switch (state) {
            .on => th.success,
            .name_only => "",
            .user_invocable_only => th.warn,
            .off => th.danger,
        };
        var label_buf: [16]u8 = undefined;
        const label = std.fmt.bufPrint(&label_buf, "{s: <11}", .{stateLabel(state)}) catch stateLabel(state);
        var tokens_buf: [24]u8 = undefined;
        var detail_buf: [96]u8 = undefined;
        const detail = std.fmt.bufPrint(&detail_buf, " · {s} · {s}{s}", .{
            record.scope,
            tokenEstimate(record, &tokens_buf),
            if (lock == .author) " · locked by author" else "",
        }) catch "";
        const pointer: []const u8 = if (!selected) "  " else if (ascii) "> " else "❯ ";
        try p.spans(&.{
            .{ .style = if (selected) th.accent else "", .text = pointer },
            .{ .style = color, .text = glyph },
            .{ .text = " " },
            .{ .style = if (selected) emphasis(th) else "", .text = label },
            .{ .style = if (selected) emphasis(th) else "", .text = record.name },
            .{ .style = th.dim, .text = detail },
        });
    }

    pub fn key(self: *SkillsDialog, k: input.Key) Step {
        return switch (self.mode) {
            .list => self.listKey(k),
            .search => self.searchKey(k),
        };
    }

    fn listKey(self: *SkillsDialog, k: input.Key) Step {
        switch (k) {
            .esc, .ctrl_c => return .done,
            .up => {
                if (self.sel == 0) return .none;
                self.sel -= 1;
                return .redraw;
            },
            .down => {
                if (self.sel + 1 >= self.matchCount()) return .none;
                self.sel += 1;
                return .redraw;
            },
            .enter => return self.cycleSelected(),
            .char => |c| {
                if (c == ' ') return self.cycleSelected();
                self.mode = .search;
                if (c == '/') return .redraw;
                return self.typeChar(c);
            },
            .backspace => {
                self.mode = .search;
                _ = self.deleteChar();
                return .redraw;
            },
            else => return .none,
        }
    }

    fn searchKey(self: *SkillsDialog, k: input.Key) Step {
        switch (k) {
            .ctrl_c => return .done,
            .esc => {
                // A query clears first; an empty one leaves the search.
                if (self.query_len != 0) {
                    self.query_len = 0;
                    self.sel = 0;
                    self.top = 0;
                } else {
                    self.mode = .list;
                }
                return .redraw;
            },
            .down, .enter => {
                self.mode = .list;
                return .redraw;
            },
            .backspace => return self.deleteChar(),
            .char => |c| return self.typeChar(c),
            else => return .none,
        }
    }

    fn typeChar(self: *SkillsDialog, c: u8) Step {
        if (c < 0x20 or self.query_len >= self.query.len) return .none;
        self.query[self.query_len] = c;
        self.query_len += 1;
        self.sel = 0;
        self.top = 0;
        return .redraw;
    }

    fn deleteChar(self: *SkillsDialog) Step {
        if (self.query_len == 0) return .none;
        var end = self.query_len - 1;
        while (end > 0 and (self.query[end] & 0xc0) == 0x80) end -= 1;
        self.query_len = end;
        self.sel = 0;
        self.top = 0;
        return .redraw;
    }

    fn cycleSelected(self: *SkillsDialog) Step {
        const index = self.nthMatch(self.sel) orelse return .none;
        if (lockOf(&self.records()[index]) != .none) return .none;
        self.current[index] = self.current[index].next();
        return .redraw;
    }

    pub fn tick(_: *SkillsDialog) Step {
        return .none;
    }
};

/// The state column of `/skills` (Claude Code shortens the third one).
fn stateLabel(state: SkillsDialog.State) []const u8 {
    return switch (state) {
        .on => "on",
        .name_only => "name-only",
        .user_invocable_only => "user-only",
        .off => "off",
    };
}

/// What the Skill's listing line costs the model, roughly (4 bytes a token):
/// `< 20 tok` or `~N tok`.
fn tokenEstimate(record: *const SkillsDialog.Skill, buf: []u8) []const u8 {
    const bytes = record.name.len + 4 + record.description.len + record.when_to_use.len;
    const tokens = (bytes + 3) / 4;
    if (tokens < 20) return "< 20 tok";
    return std.fmt.bufPrint(buf, "~{d} tok", .{tokens}) catch "";
}

pub fn scopeName(scope: anytype) []const u8 {
    return switch (scope) {
        .enterprise => "enterprise",
        .personal => "user",
        .project => "project",
        .plugin => "plugin",
    };
}

fn firstLine(text: []const u8) []const u8 {
    const end = std.mem.indexOfScalar(u8, text, '\n') orelse text.len;
    return text[0..end];
}

fn containsFold(haystack: []const u8, needle: []const u8) bool {
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

// ── /login ──────────────────────────────────────────────────────────────────

/// What to do about a key that was not stored, by the flow's error name.
fn failureAdvice(buffer: []u8, name: []const u8, provider_id: []const u8) []const u8 {
    if (std.mem.startsWith(u8, name, "KeyRefused"))
        return "The provider refused this key. Check that it was copied whole and that it is a key for the plan you chose.";
    if (std.mem.startsWith(u8, name, "KeyCheckFailed"))
        return std.fmt.bufPrint(buffer, "The key could not be checked (network or provider error); nothing was stored. Retry, or store it unchecked with `metacodes login --provider {s} --api-key-stdin --no-check`.", .{provider_id}) catch "The key could not be checked; nothing was stored.";
    return "Nothing was stored.";
}

/// `count` bullets for a secret being typed, at most as many as fit `buffer`
/// (each is three bytes).
fn maskFor(buffer: []u8, count: usize) []const u8 {
    var len: usize = 0;
    for (0..@min(count, 24)) |_| {
        if (len + 3 > buffer.len) break;
        @memcpy(buffer[len..][0..3], "\u{2022}");
        len += 3;
    }
    return buffer[0..len];
}

pub const MetaskSignedInDialog = struct {
    pub const Choice = enum { keep, sign_in_again, sign_out };

    const labels = [_][]const u8{
        "Keep this sign-in",
        "Sign in again (another account, or a fresh sign-in)",
        "Sign out",
    };

    model_and_level: []const u8 = "",
    refused: bool = false,
    sel: usize = 0,
    outcome: Choice = .keep,

    pub fn draw(self: *MetaskSignedInDialog, p: *Pane) !void {
        try p.rule();
        try p.title("Sign in to Metask");
        try p.blank();
        var line_buf: [256]u8 = undefined;
        if (self.refused) {
            try p.line(p.th.warn, "Metask no longer accepts the stored sign-in.");
        } else {
            try p.text(if (self.model_and_level.len == 0)
                "Signed in to Metask"
            else
                std.fmt.bufPrint(&line_buf, "Signed in to Metask · {s}", .{self.model_and_level}) catch "Signed in to Metask");
        }
        try p.blank();
        for (labels, 0..) |label, i| try p.option(i + 1, self.sel == i, label, "");
        try p.blank();
        try p.paragraph(p.th.dim, "Signing in again ends this sign-in at Metask, moves other metacodes windows on this machine to the new one, and forgets the /model default.");
        try p.blank();
        try p.footer("↑/↓ to select · Enter to choose · Esc to keep");
    }

    pub fn key(self: *MetaskSignedInDialog, k: input.Key) Step {
        switch (k) {
            .esc, .ctrl_c => return self.pick(0),
            .up => {
                self.sel = if (self.sel == 0) labels.len - 1 else self.sel - 1;
                return .redraw;
            },
            .down => {
                self.sel = (self.sel + 1) % labels.len;
                return .redraw;
            },
            .enter => return self.pick(self.sel),
            .char => |c| {
                if (c < '1' or c >= '1' + labels.len) return .none;
                return self.pick(c - '1');
            },
            else => return .none,
        }
    }

    pub fn tick(self: *MetaskSignedInDialog) Step {
        _ = self;
        return .none;
    }

    fn pick(self: *MetaskSignedInDialog, index: usize) Step {
        self.outcome = @enumFromInt(index);
        return .done;
    }
};

const TRANSCRIPT_CAPACITY = 4096;

const LoginText = struct {
    buffer: [TRANSCRIPT_CAPACITY]u8 = undefined,
    len: usize = 0,

    fn slice(self: *const LoginText) []const u8 {
        return self.buffer[0..self.len];
    }

    fn set(self: *LoginText, text: []const u8) bool {
        const n = @min(text.len, self.buffer.len);
        if (std.mem.eql(u8, text[0..n], self.slice())) return false;
        @memcpy(self.buffer[0..n], text[0..n]);
        self.len = n;
        return true;
    }

    fn clear(self: *LoginText) void {
        self.len = 0;
    }
};

const LoginPaste = struct {
    allocator: std.mem.Allocator,
    login: kernel_auth.Login,

    fn pasteAddress(self: LoginPaste, address: []const u8) void {
        var answer = self.login.submit(self.allocator, address) catch return;
        answer.deinit();
    }
};

pub const LoginDialog = struct {
    /// Providers the list shows at once; ↑/↓ scroll the rest into view, and
    /// `/login <id>` starts any of them.
    pub const MAX_PROVIDERS = 12;
    /// Providers a dialog holds: the listed ones, and the ones past them that
    /// `/login <id>` starts directly.
    pub const CAPACITY = 64;

    pub const Choice = struct {
        provider: sign_in.Provider,
        method: Method,
    };

    /// How a provider is signed in to: its OAuth sign-in in the browser or
    /// with a device code, a key its site creates, or a key the user creates
    /// on the provider's key page and pastes here.
    pub const Method = enum { browser, device_code, key_grant, api_key };

    /// `how` and `code_entry` are a key grant's (OpenRouter): which way to
    /// sign in, and the code pasted back from another device.
    pub const Stage = enum { choose, how, code_entry, key_page, key_entry, signing_in, failed };

    /// Where a key grant starts: asking which way, or straight on another
    /// device (`/login <provider> --device-code`).
    pub const HowStart = enum { ask, other_device };

    pub const Outcome = union(enum) {
        interrupted,
        signed_in: []const u8,
        /// A pasted key was checked and stored for this provider.
        key_stored: []const u8,
        /// The sign-in could not start (no worker thread, out of memory).
        failed: []const u8,
    };

    /// Longest key accepted from a paste.
    pub const MAX_KEY_LEN = 512;

    allocator: std.mem.Allocator,
    choices: [CAPACITY]Choice = undefined,
    choices_len: usize = 0,
    /// Providers offered past `CAPACITY`: not held, only counted, so the list
    /// still says how many it leaves out.
    dropped: usize = 0,
    sel: usize = 0,
    top: usize = 0,
    stage: Stage = .choose,
    login: ?kernel_auth.Login = null,
    pasted: PastedAddress = .{},
    accepts_paste: bool = false,
    /// A cancelled sign-in whose thread is still in a request; the host
    /// takes it (`takeDetached`) so closing the dialog never waits on it.
    detached: ?kernel_auth.Login = null,
    failure: [96]u8 = undefined,
    failure_len: usize = 0,
    transcript: LoginText = .{},
    verification_uri: LoginText = .{},
    outcome: Outcome = .interrupted,
    /// Whether a key page or a sign-in may be opened in the browser, and the
    /// OAuth client `--client-id` named.
    open_browser: bool = true,
    client_id: ?[]const u8 = null,
    key_page: usize = 0,
    key_buffer: [MAX_KEY_LEN]u8 = undefined,
    key_len: usize = 0,
    /// A key grant: the way chosen on `how`, whether that list starts on the
    /// other device (an SSH session), and where it starts.
    how_sel: usize = 0,
    how_ssh: bool = false,
    how_start: HowStart = .ask,
    /// The key grant's third way was taken: a key the user already has is
    /// pasted, as for a provider without a sign-in (`key_page`, `key_entry`).
    pasting: bool = false,

    /// Offer `choice`; past `CAPACITY` it is only counted (`dropped`).
    pub fn add(self: *LoginDialog, choice: Choice) void {
        if (self.choices_len >= CAPACITY) {
            self.dropped += 1;
            return;
        }
        self.choices[self.choices_len] = choice;
        self.choices_len += 1;
    }

    /// Offer the provider `/login <id>` named, and return its index for
    /// `startAt`. It is held even past `CAPACITY`: it takes the last place,
    /// whose provider is then only counted.
    pub fn addNamed(self: *LoginDialog, choice: Choice) usize {
        if (self.choices_len < CAPACITY) {
            self.add(choice);
            return self.choices_len - 1;
        }
        self.dropped += 1;
        self.choices[CAPACITY - 1] = choice;
        return CAPACITY - 1;
    }

    /// How many the list shows (`MAX_PROVIDERS` at most).
    pub fn listedLen(self: *const LoginDialog) usize {
        return @min(self.choices_len, MAX_PROVIDERS);
    }

    /// How many offered providers the list leaves out.
    pub fn unlistedCount(self: *const LoginDialog) usize {
        return self.dropped;
    }

    fn scrollToSel(self: *LoginDialog) void {
        const window = self.listedLen();
        if (self.sel < self.top) self.top = self.sel;
        if (self.sel >= self.top + window) self.top = self.sel + 1 - window;
    }

    /// The provider the dialog last signed in to or stored a key for.
    pub fn chosenProvider(self: *const LoginDialog) sign_in.Provider {
        return self.current().provider;
    }

    /// Jump straight to signing in (`/login <provider>`), listed or not.
    pub fn startAt(self: *LoginDialog, index: usize) void {
        if (index >= self.choices_len) return;
        self.sel = index;
        self.begin();
    }

    /// Back to the list, on the provider it left.
    fn backToList(self: *LoginDialog) void {
        if (self.sel >= self.choices_len) self.sel = 0;
        self.scrollToSel();
        self.stage = .choose;
    }

    /// `3 more not shown: /login <provider>`: the providers past what the
    /// dialog holds.
    fn unlistedLine(buffer: []u8, count: usize) []const u8 {
        return std.fmt.bufPrint(buffer, "{d} more not shown: /login <provider>", .{count}) catch "More providers: /login <provider>";
    }

    /// Ends any sign-in still owned here, waiting for its thread.
    pub fn deinit(self: *LoginDialog) void {
        self.clearKey();
        if (self.detached) |login| login.release();
        self.detached = null;
        if (self.login) |login| login.release();
        self.login = null;
    }

    /// The cancelled sign-in left running, for the host to reap.
    pub fn takeDetached(self: *LoginDialog) ?kernel_auth.Login {
        defer self.detached = null;
        return self.detached;
    }

    /// Cancel the sign-in. A settled one is released now; one still inside
    /// a request is handed off (`detached`) instead of blocking the dialog.
    fn stopLogin(self: *LoginDialog) void {
        const login = self.login orelse return;
        self.login = null;
        self.accepts_paste = false;
        self.verification_uri.clear();
        login.cancel();
        if (sign_in.settled(login)) return login.release();
        if (self.detached) |older| older.release();
        self.detached = login;
    }

    fn current(self: *const LoginDialog) *const Choice {
        return &self.choices[self.sel];
    }

    fn begin(self: *LoginDialog) void {
        switch (self.current().method) {
            .browser, .device_code => self.startLogin(@tagName(self.current().method), null),
            .key_grant => self.enterHow(),
            .api_key => {
                // The key page for the region the user is most likely on.
                const provider = self.current().provider;
                self.key_page = 0;
                if (provider.key_setup) |setup| if (setup.default_page) |default| {
                    for (setup.pages, 0..) |page, i| {
                        if (std.mem.eql(u8, page.id, default)) self.key_page = i;
                    }
                };
                self.clearKey();
                self.failure_len = 0;
                // A provider the user configured has no page to choose or
                // open: its key comes from whoever runs it.
                self.stage = if (self.pageless()) .key_entry else .key_page;
            },
        }
    }

    fn keyPages(self: *const LoginDialog) []const sign_in.KeyPage {
        return self.current().provider.keyPages();
    }

    /// The key is only pasted: one page, and nowhere to create the key on
    /// (`KeyPage.url`, a configured provider's).
    fn pageless(self: *const LoginDialog) bool {
        const pages = self.keyPages();
        return pages.len == 1 and pages[0].url == null;
    }

    fn clearKey(self: *LoginDialog) void {
        std.crypto.secureZero(u8, self.key_buffer[0..self.key_len]);
        self.key_len = 0;
    }

    fn isKeyGrant(self: *const LoginDialog) bool {
        return self.current().method == .key_grant;
    }

    /// The ways a key grant offers, in the order `how` lists them. A key
    /// grant always has a key setup, so pasting a key is always the last.
    const HowWay = enum { browser, other_device, paste_key };
    const HOW_WAYS = [_]HowWay{ .browser, .other_device, .paste_key };

    fn howLabel(way: HowWay) []const u8 {
        return switch (way) {
            .browser => "Sign in with the browser on this computer",
            .other_device => "Sign in on another device (SSH, no browser here)",
            .paste_key => "Paste an API key you already have",
        };
    }

    /// A key grant's first step: which way, or the other device at once.
    fn enterHow(self: *LoginDialog) void {
        self.stopLogin();
        self.clearKey();
        self.failure_len = 0;
        self.pasting = false;
        if (self.how_start == .other_device) {
            // Only the first start: a retry asks.
            self.how_start = .ask;
            return self.chooseHow(.other_device);
        }
        // In an SSH session the browser that would follow a loopback redirect
        // is on another machine: the other device is the way that works.
        self.how_sel = if (self.how_ssh) 1 else 0;
        self.stage = .how;
    }

    fn chooseHow(self: *LoginDialog, way: HowWay) void {
        switch (way) {
            .browser => self.startLogin("browser", null),
            .other_device => {
                self.clearKey();
                if (!self.beginLogin("device_code", null)) return;
                var polled = sign_in.poll(self.allocator, self.login.?) catch |err| {
                    self.stopLogin();
                    self.setFailure(@errorName(err));
                    return;
                };
                defer polled.deinit();
                if (polled.poll.is("failed")) {
                    const why = polled.poll.failure orelse "the sign-in failed";
                    self.stopLogin();
                    self.setFailure(why);
                    return;
                }
                _ = self.verification_uri.set(polled.poll.verification_uri orelse "");
                self.stage = .code_entry;
            },
            .paste_key => {
                self.pasting = true;
                self.key_page = 0;
                self.clearKey();
                // One page (OpenRouter's keys page): no plan to pick, so
                // straight to the paste, which shows the page.
                self.stage = if (self.keyPages().len > 1) .key_page else .key_entry;
            },
        }
    }

    /// Hand the pasted code to the sign-in, which trades it on its thread;
    /// the field is wiped right after.
    fn submitCode(self: *LoginDialog) void {
        const login = self.login orelse return;
        self.submitInput(login, std.mem.trim(u8, self.key_buffer[0..self.key_len], " \t"));
        self.clearKey();
        self.verification_uri.clear();
    }

    /// Check and store the pasted key on the sign-in's thread. The field is
    /// wiped as soon as it is handed over.
    fn submitKey(self: *LoginDialog) void {
        const pages = self.keyPages();
        if (pages.len == 0) return;
        if (!self.beginLogin("api_key", pages[self.key_page].id)) return;
        self.submitInput(self.login.?, self.key_buffer[0..self.key_len]);
        self.clearKey();
    }

    fn submitInput(self: *LoginDialog, login: kernel_auth.Login, text: []const u8) void {
        var answer = login.submit(self.allocator, text) catch |err| {
            self.stopLogin();
            self.setFailure(@errorName(err));
            return;
        };
        defer answer.deinit();
        if (!answer.ok()) {
            self.stopLogin();
            self.setFailure(answer.diagnostic);
            return;
        }
        self.transcript.clear();
        self.stage = .signing_in;
    }

    fn beginLogin(self: *LoginDialog, method_name: []const u8, key_page: ?[]const u8) bool {
        self.stopLogin();
        self.transcript.clear();
        self.failure_len = 0;
        self.pasted = .{};
        const choice = self.current();
        const begun = kernel_auth.Login.begin(self.allocator, .{
            .provider = choice.provider.id,
            .method = method_name,
            .open_browser = self.open_browser,
            .client_id = if (choice.method == .browser or choice.method == .device_code) self.client_id else null,
            .key_page = key_page,
        }) catch |err| {
            self.setFailure(@errorName(err));
            return false;
        };
        switch (begun) {
            .started => |login| {
                self.login = login;
                return true;
            },
            .refused => |refusal| {
                var answer = refusal;
                defer answer.deinit();
                self.setFailure(answer.diagnostic);
                return false;
            },
        }
    }

    fn startLogin(self: *LoginDialog, method_name: []const u8, key_page: ?[]const u8) void {
        if (!self.beginLogin(method_name, key_page)) return;
        self.stage = .signing_in;
    }

    fn takesPaste(self: *const LoginDialog) bool {
        return self.login != null and self.accepts_paste;
    }

    fn setFailure(self: *LoginDialog, why: []const u8) void {
        const n = @min(why.len, self.failure.len);
        @memcpy(self.failure[0..n], why[0..n]);
        self.failure_len = n;
        self.stage = .failed;
    }

    fn label(choice: *const Choice) []const u8 {
        return choice.provider.label;
    }

    fn method(choice: *const Choice) []const u8 {
        return switch (choice.method) {
            .api_key => "API key",
            .key_grant, .browser => "browser sign-in",
            .device_code => "device code",
        };
    }

    const Form = enum { ids, names, flowing };
    const Columns = struct { form: Form, number: usize, id: usize, name: usize };

    fn columnWidths(self: *const LoginDialog, pane_cols: usize) Columns {
        var widths: Columns = .{ .form = .ids, .number = std.fmt.count("{d}", .{self.choices_len}), .id = 0, .name = 0 };
        var way: usize = 0;
        for (self.choices[0..self.choices_len]) |*choice| {
            widths.id = @max(widths.id, term.displayWidth(choice.provider.id));
            widths.name = @max(widths.name, term.displayWidth(label(choice)));
            var way_buf: [64]u8 = undefined;
            way = @max(way, term.displayWidth(wayOf(choice, &way_buf)));
        }
        const room = pane_cols -| (pane_mod.INDENT.len + 1);
        const lead = 2 + widths.number + 2;
        if (lead + widths.id + 2 + widths.name + 2 + way <= room) return widths;
        widths.form = .names;
        if (lead + widths.name + 2 + way <= room) return widths;
        widths.form = .flowing;
        return widths;
    }

    fn wayOf(choice: *const Choice, buf: []u8) []const u8 {
        if (!choice.provider.unofficial()) return method(choice);
        return std.fmt.bufPrint(buf, "{s} · unofficial", .{method(choice)}) catch method(choice);
    }

    fn drawChoice(p: *Pane, choice: *const Choice, number: usize, selected: bool, widths: Columns) !void {
        const th = p.th;
        const ascii = std.mem.eql(u8, th.box_h, "-");
        const pointer: []const u8 = if (!selected) "  " else if (ascii) "> " else "❯ ";
        var row_buf: [256]u8 = undefined;
        var row: std.Io.Writer = .fixed(&row_buf);
        writePadding(&row, widths.number -| std.fmt.count("{d}", .{number}));
        row.print("{d}. ", .{number}) catch {};
        switch (widths.form) {
            .ids => {
                writeColumn(&row, choice.provider.id, widths.id + 2);
                writeColumn(&row, label(choice), widths.name + 2);
            },
            .names => writeColumn(&row, label(choice), widths.name + 2),
            .flowing => row.writeAll(label(choice)) catch {},
        }
        var way_buf: [64]u8 = undefined;
        var after_buf: [80]u8 = undefined;
        const way = wayOf(choice, &way_buf);
        const after = if (widths.form == .flowing) std.fmt.bufPrint(&after_buf, " · {s}", .{way}) catch way else way;
        const style = if (selected) th.accent else "";
        try p.spans(&.{
            .{ .style = style, .text = pointer },
            .{ .style = style, .text = row.buffered() },
            .{ .style = th.dim, .text = after },
        });
    }

    fn writeColumn(w: *std.Io.Writer, text: []const u8, width: usize) void {
        w.writeAll(text) catch {};
        writePadding(w, width -| term.displayWidth(text));
    }

    fn writePadding(w: *std.Io.Writer, count: usize) void {
        for (0..count) |_| w.writeByte(' ') catch {};
    }

    pub fn draw(self: *LoginDialog, p: *Pane) !void {
        try p.rule();
        try p.title("Login");
        try p.blank();
        switch (self.stage) {
            .choose => {
                if (self.choices_len == 0) {
                    try p.paragraph("", "No configured provider supports signing in here. Providers that use an API key read it from the environment or from <state root>/config.json.");
                    try p.blank();
                    try p.footer("Esc to close");
                    return;
                }
                try p.paragraph("", "Sign in to a provider; the login is stored on this machine and used by new sessions.");
                try p.blank();
                try p.text("Select a provider:");
                try p.blank();
                self.scrollToSel();
                const window = self.listedLen();
                if (self.top > 0) {
                    var above_buf: [32]u8 = undefined;
                    try p.dim(std.fmt.bufPrint(&above_buf, "  ↑ {d} more", .{self.top}) catch "  ↑ more");
                }
                const widths = self.columnWidths(p.cols);
                for (self.choices[self.top .. self.top + window], self.top..) |*choice, i| {
                    try drawChoice(p, choice, i + 1, i == self.sel, widths);
                }
                if (self.top + window < self.choices_len) {
                    var below_buf: [32]u8 = undefined;
                    try p.dim(std.fmt.bufPrint(&below_buf, "  ↓ {d} more", .{self.choices_len - self.top - window}) catch "  ↓ more");
                }
                const unlisted = self.unlistedCount();
                if (unlisted > 0) {
                    var more_buf: [128]u8 = undefined;
                    try p.blank();
                    try p.paragraph(p.th.dim, unlistedLine(&more_buf, unlisted));
                }
                try p.blank();
                try p.footer("↑/↓ to select · Enter to sign in · Esc to cancel");
            },
            .how => {
                const provider = self.current().provider;
                var head_buf: [160]u8 = undefined;
                try p.text(std.fmt.bufPrint(&head_buf, "Sign in to {s}", .{provider.label}) catch "Sign in");
                try p.blank();
                var about_buf: [256]u8 = undefined;
                try p.paragraph("", std.fmt.bufPrint(&about_buf, "{s} creates an API key on your account; what you use is billed to your {s} credits.", .{ provider.label, provider.label }) catch "");
                try p.blank();
                for (HOW_WAYS, 0..) |way, i| {
                    try p.option(i + 1, i == self.how_sel, howLabel(way), "");
                }
                if (self.how_ssh) {
                    try p.blank();
                    try p.paragraph(p.th.dim, "This looks like an SSH session: sign in on another device instead.");
                }
                try p.blank();
                try p.footer("↑/↓ to select · Enter to continue · Esc to go back");
            },
            .code_entry => {
                const provider = self.current().provider;
                var head_buf: [160]u8 = undefined;
                try p.text(std.fmt.bufPrint(&head_buf, "Sign in to {s} on another device", .{provider.label}) catch "Sign in on another device");
                try p.blank();
                try p.text("1. Open this URL on any device:");
                try p.raw(self.verification_uri.slice());
                var approve_buf: [160]u8 = undefined;
                try p.text(std.fmt.bufPrint(&approve_buf, "2. Approve the new API key. {s} then shows a code.", .{provider.label}) catch "2. Approve the new API key.");
                try p.text("3. Paste the code here (it works once, for 10 minutes):");
                try p.blank();
                var mask_buf: [64]u8 = undefined;
                var code_line: [160]u8 = undefined;
                try p.text(if (self.key_len == 0)
                    "Code: (paste it; it is not shown)"
                else
                    std.fmt.bufPrint(&code_line, "Code: {s}  ({d} characters)", .{ maskFor(&mask_buf, self.key_len), self.key_len }) catch "Code: (entered)");
                try p.blank();
                try p.footer("Enter to finish · Esc to go back");
            },
            .key_page => {
                const provider = self.current().provider;
                var head_buf: [160]u8 = undefined;
                try p.text(std.fmt.bufPrint(&head_buf, "Create an API key for {s}", .{provider.label}) catch "Create an API key");
                try p.blank();
                if (provider.key_setup) |setup| if (setup.note) |note| {
                    try p.paragraph(p.th.warn, note);
                    try p.blank();
                };
                try p.text("Which plan is the key for?");
                try p.blank();
                for (self.keyPages(), 0..) |page, i| {
                    try p.option(i + 1, i == self.key_page, page.label, "");
                }
                try p.blank();
                try p.footer(if (self.open_browser)
                    "↑/↓ to select · Enter opens the page · Esc to go back"
                else
                    "↑/↓ to select · Enter to continue · Esc to go back");
            },
            .key_entry => {
                const page = self.keyPages()[self.key_page];
                if (page.url) |url| {
                    try p.text("Create a key on this page, then paste it here:");
                    try p.blank();
                    try p.raw(url);
                } else {
                    var head_buf: [160]u8 = undefined;
                    try p.text(std.fmt.bufPrint(&head_buf, "Paste the API key for {s}:", .{self.current().provider.label}) catch "Paste the API key:");
                }
                try p.blank();
                var mask_buf: [64]u8 = undefined;
                var key_line: [160]u8 = undefined;
                try p.text(if (self.key_len == 0)
                    "Key: (paste it; it is not shown)"
                else
                    std.fmt.bufPrint(&key_line, "Key: {s}  ({d} characters)", .{ maskFor(&mask_buf, self.key_len), self.key_len }) catch "Key: (entered)");
                try p.blank();
                try p.footer("Enter to check and store · Esc to go back");
            },
            .signing_in => {
                var head_buf: [128]u8 = undefined;
                try p.text(std.fmt.bufPrint(&head_buf, "Signing in to {s}…", .{label(self.current())}) catch "Signing in…");
                try p.blank();
                try self.drawTranscript(p);
                try p.blank();
                if (self.takesPaste()) try self.pasted.draw(p);
                try p.footer("Esc to cancel");
            },
            .failed => {
                const th = p.th;
                if (!self.pasting and self.isKeyGrant()) {
                    const provider = self.current().provider;
                    var line_buf: [256]u8 = undefined;
                    var retry_buf: [96]u8 = undefined;
                    const retry = std.fmt.bufPrint(&retry_buf, "/login {s}", .{provider.id}) catch "/login";
                    try p.line(th.danger, sign_in.keyGrantFailureLine(&line_buf, self.failure[0..self.failure_len], provider.label, retry));
                    try p.blank();
                    try p.footer("Enter to retry · Esc to cancel");
                    return;
                }
                var head_buf: [192]u8 = undefined;
                const keyed = self.current().method == .api_key or self.pasting;
                const head_args = .{ label(self.current()), self.failure[0..self.failure_len] };
                try p.line(th.danger, (if (keyed)
                    std.fmt.bufPrint(&head_buf, "The key for {s} was not stored: {s}", head_args)
                else
                    std.fmt.bufPrint(&head_buf, "Sign-in to {s} failed: {s}", head_args)) catch "Sign-in failed");
                if (keyed) {
                    var advice_buf: [256]u8 = undefined;
                    try p.blank();
                    try p.paragraph("", failureAdvice(&advice_buf, self.failure[0..self.failure_len], self.current().provider.id));
                }
                try p.blank();
                try p.footer("Enter to retry · Esc to cancel");
            },
        }
    }

    /// What the flow asked the user to do. URLs are written whole at column
    /// 0 so they can be copied; the rest is indented prose.
    fn drawTranscript(self: *LoginDialog, p: *Pane) !void {
        const text = self.transcript.slice();
        if (std.mem.trim(u8, text, " \r\n").len == 0) {
            try p.dim("Waiting for the provider…");
            return;
        }
        var lines = std.mem.splitScalar(u8, text, '\n');
        var blank_pending = false;
        while (lines.next()) |raw_line| {
            const line = std.mem.trim(u8, raw_line, " \r");
            if (line.len == 0) {
                blank_pending = true;
                continue;
            }
            if (blank_pending) try p.blank();
            blank_pending = false;
            if (std.mem.startsWith(u8, line, "http://") or std.mem.startsWith(u8, line, "https://")) {
                try p.raw(line);
            } else {
                try p.paragraph("", line);
            }
        }
    }

    fn typeSecret(self: *LoginDialog, c: u8) Step {
        if (c <= ' ' or c == 0x7f) return .none;
        if (self.key_len == self.key_buffer.len) return .none;
        self.key_buffer[self.key_len] = c;
        self.key_len += 1;
        return .redraw;
    }

    fn eraseSecret(self: *LoginDialog) Step {
        if (self.key_len == 0) return .none;
        self.key_len -= 1;
        self.key_buffer[self.key_len] = 0;
        return .redraw;
    }

    pub fn key(self: *LoginDialog, k: input.Key) Step {
        switch (self.stage) {
            .choose => switch (k) {
                .esc, .ctrl_c => return .done,
                .up => {
                    const n = self.choices_len;
                    if (n == 0) return .none;
                    self.sel = if (self.sel == 0) n - 1 else self.sel - 1;
                    self.scrollToSel();
                    return .redraw;
                },
                .down => {
                    const n = self.choices_len;
                    if (n == 0) return .none;
                    self.sel = (self.sel + 1) % n;
                    self.scrollToSel();
                    return .redraw;
                },
                .enter => {
                    if (self.choices_len == 0) return .done;
                    self.begin();
                    return .redraw;
                },
                .char => |c| {
                    // Number keys pick a provider, as in Claude Code's selects.
                    if (c < '1' or c > '9') return .none;
                    const index: usize = c - '1';
                    if (index >= self.choices_len) return .none;
                    self.sel = index;
                    self.begin();
                    return .redraw;
                },
                else => return .none,
            },
            .how => switch (k) {
                .esc => {
                    self.backToList();
                    return .redraw;
                },
                .ctrl_c => {
                    self.outcome = .interrupted;
                    return .done;
                },
                .up => {
                    self.how_sel = if (self.how_sel == 0) HOW_WAYS.len - 1 else self.how_sel - 1;
                    return .redraw;
                },
                .down => {
                    self.how_sel = (self.how_sel + 1) % HOW_WAYS.len;
                    return .redraw;
                },
                .enter => {
                    self.chooseHow(HOW_WAYS[self.how_sel]);
                    return .redraw;
                },
                .char => |c| {
                    if (c < '1' or c > '9') return .none;
                    const index: usize = c - '1';
                    if (index >= HOW_WAYS.len) return .none;
                    self.how_sel = index;
                    self.chooseHow(HOW_WAYS[index]);
                    return .redraw;
                },
                else => return .none,
            },
            .code_entry => switch (k) {
                .esc => {
                    self.clearKey();
                    self.stopLogin();
                    self.stage = .how;
                    return .redraw;
                },
                .ctrl_c => {
                    self.clearKey();
                    self.stopLogin();
                    self.outcome = .interrupted;
                    return .done;
                },
                .backspace => return self.eraseSecret(),
                .ctrl_u => {
                    self.clearKey();
                    return .redraw;
                },
                .enter => {
                    if (std.mem.trim(u8, self.key_buffer[0..self.key_len], " \t").len == 0) return .none;
                    self.submitCode();
                    return .redraw;
                },
                .char => |c| return self.typeSecret(c),
                else => return .none,
            },
            .key_page => switch (k) {
                .esc => {
                    if (self.pasting) {
                        self.pasting = false;
                        self.stage = .how;
                    } else {
                        self.backToList();
                    }
                    return .redraw;
                },
                .ctrl_c => {
                    self.outcome = .interrupted;
                    return .done;
                },
                .up => {
                    const n = self.keyPages().len;
                    if (n == 0) return .none;
                    self.key_page = if (self.key_page == 0) n - 1 else self.key_page - 1;
                    return .redraw;
                },
                .down => {
                    const n = self.keyPages().len;
                    if (n == 0) return .none;
                    self.key_page = (self.key_page + 1) % n;
                    return .redraw;
                },
                .enter => {
                    if (self.keyPages().len == 0) return .none;
                    if (self.open_browser) if (self.keyPages()[self.key_page].url) |url| {
                        // Best effort: the page is also printed whole to copy.
                        sign_in.openKeyPage(self.allocator, url) catch {};
                    };
                    self.stage = .key_entry;
                    return .redraw;
                },
                .char => |c| {
                    if (c < '1' or c > '9') return .none;
                    const index: usize = c - '1';
                    if (index >= self.keyPages().len) return .none;
                    self.key_page = index;
                    return .redraw;
                },
                else => return .none,
            },
            .key_entry => switch (k) {
                .esc => {
                    self.clearKey();
                    // Back the way it came: a key grant's ways for a key
                    // pasted from there with no plan to pick, the provider
                    // list for a pasted key with no page, else the page list.
                    if (self.pasting and self.keyPages().len <= 1) {
                        self.pasting = false;
                        self.stage = .how;
                    } else if (self.pageless()) {
                        self.backToList();
                    } else {
                        self.stage = .key_page;
                    }
                    return .redraw;
                },
                .ctrl_c => {
                    self.clearKey();
                    self.outcome = .interrupted;
                    return .done;
                },
                .backspace => return self.eraseSecret(),
                .ctrl_u => {
                    self.clearKey();
                    return .redraw;
                },
                .enter => {
                    if (std.mem.trim(u8, self.key_buffer[0..self.key_len], " \t").len == 0) return .none;
                    self.submitKey();
                    return .redraw;
                },
                // A paste arrives as characters; whitespace and controls a
                // terminal adds around it are not part of a key.
                .char => |c| return self.typeSecret(c),
                else => return .none,
            },
            .signing_in => switch (k) {
                .esc, .ctrl_c => {
                    self.stopLogin();
                    self.outcome = .interrupted;
                    return .done;
                },
                else => {
                    if (!self.takesPaste()) return .none;
                    return self.pasted.key(k, LoginPaste{ .allocator = self.allocator, .login = self.login.? });
                },
            },
            .failed => switch (k) {
                .esc, .ctrl_c => {
                    self.outcome = .interrupted;
                    return .done;
                },
                .enter => {
                    // A key grant asks again which way; a refused key is
                    // re-pasted on the same page.
                    if (self.pasting) {
                        self.clearKey();
                        self.stage = .key_entry;
                    } else if (self.isKeyGrant()) {
                        self.enterHow();
                    } else if (self.current().method == .api_key) {
                        self.clearKey();
                        self.stage = .key_entry;
                    } else {
                        self.begin();
                    }
                    return .redraw;
                },
                else => return .none,
            },
        }
    }

    /// Follow the sign-in: new instructions redraw; a settled one finishes
    /// (success) or shows its failure with a retry.
    pub fn tick(self: *LoginDialog) Step {
        if (self.stage != .signing_in) return .none;
        const login = self.login orelse return .none;
        var polled = sign_in.poll(self.allocator, login) catch return .none;
        defer polled.deinit();
        const state = polled.poll;
        const changed = self.transcript.set(state.transcript);
        self.accepts_paste = state.accepts_pasted_address;
        if (state.is("succeeded")) {
            self.stopLogin();
            self.outcome = if (self.current().method == .api_key or self.pasting)
                .{ .key_stored = label(self.current()) }
            else
                .{ .signed_in = label(self.current()) };
            return .done;
        }
        if (state.is("cancelled")) {
            self.stopLogin();
            self.outcome = .interrupted;
            return .done;
        }
        if (state.is("failed")) {
            var why_buf: [96]u8 = undefined;
            const name = state.failure orelse "failed";
            const why = if (state.failure_cause) |cause|
                std.fmt.bufPrint(&why_buf, "{s} ({s})", .{ name, cause }) catch name
            else
                name;
            self.setFailure(why);
            self.stopLogin();
            return .redraw;
        }
        const refused = self.takesPaste() and self.pasted.follow(state.paste_refusal);
        return if (changed or refused) .redraw else .none;
    }
};

// ── /login: the Metask browser sign-in (#485, #527) ─────────────────────────

const PastedAddress = struct {
    buffer: [4096]u8 = undefined,
    len: usize = 0,
    refusal: [32]u8 = undefined,
    refusal_len: usize = 0,

    fn draw(self: *const PastedAddress, p: *Pane) !void {
        try p.paragraph("", "Browser on another computer? Once you sign in there, it ends on a page that does not load: paste that page's address here and press Enter.");
        var line_buf: [192]u8 = undefined;
        try p.text(if (self.len == 0) "Address: (paste it here)" else self.summary(&line_buf));
        if (self.refusal_len > 0) try p.paragraph(p.th.warn, terminal_prompt.pasteRefusalText(self.refusal[0..self.refusal_len]));
        try p.blank();
    }

    fn summary(self: *const PastedAddress, buffer: []u8) []const u8 {
        const text = self.buffer[0..self.len];
        const head = text[0..@min(std.mem.indexOfScalar(u8, text, '?') orelse text.len, 80)];
        return std.fmt.bufPrint(buffer, "Address: {s}… ({d} {s}) · Enter to use it", .{ head, self.len, if (self.len == 1) "character" else "characters" }) catch "Address: (pasted) · Enter to use it";
    }

    fn key(self: *PastedAddress, k: input.Key, target: anytype) Step {
        switch (k) {
            .backspace => {
                if (self.len == 0) return .none;
                self.len -= 1;
                return .redraw;
            },
            .ctrl_u => {
                self.len = 0;
                return .redraw;
            },
            .enter => {
                if (std.mem.trim(u8, self.buffer[0..self.len], " \t").len == 0) return .none;
                target.pasteAddress(self.buffer[0..self.len]);
                self.len = 0;
                self.refusal_len = 0;
                return .redraw;
            },
            .char => |c| {
                if (c < ' ' or c == 0x7f or self.len == self.buffer.len) return .none;
                self.buffer[self.len] = c;
                self.len += 1;
                return .redraw;
            },
            else => return .none,
        }
    }

    fn follow(self: *PastedAddress, refusal: ?[]const u8) bool {
        const text = refusal orelse "";
        const n = @min(text.len, self.refusal.len);
        if (std.mem.eql(u8, text[0..n], self.refusal[0..self.refusal_len])) return false;
        @memcpy(self.refusal[0..n], text[0..n]);
        self.refusal_len = n;
        return true;
    }
};

/// `/login` with no provider: the Metask browser sign-in, then the model and
/// reasoning level `metacodes login` asks for line by line, as choices in the
/// pane. `/login metask` is the same with the device code (`device_code`).
/// The sign-in is used with its own token at the gateway it names, so there
/// is no API key to choose (#527). The sign-in runs in the kernel (the auth
/// table); this only draws and moves between stages. Esc at any stage closes
/// it with nothing stored: the caller stores the sign-in only after
/// `outcome` is `chosen`.
pub const MetaskSignInDialog = struct {
    pub const Stage = enum {
        choose_way,
        /// Waiting for the browser to come back (or the code to be
        /// confirmed), then listing the models.
        signing_in,
        choose_model,
        choose_effort,
        failed,
    };

    pub const Outcome = enum { cancelled, chosen };

    pub const Ways = struct { open_browser: bool = true, device_code: bool = false };

    allocator: std.mem.Allocator,
    login: ?kernel_auth.Login = null,
    stage: Stage = .signing_in,
    sel: usize = 0,
    term_rows: usize = 24,
    /// `/login metask`: a code confirmed on any device, not the browser
    /// coming back here.
    device_code: bool = false,
    ways: Ways = .{},
    way_sel: usize = 1,
    pasted: PastedAddress = .{},
    accepts_paste: bool = false,
    /// The providers `/login <provider>` signs in to, comma-separated, for
    /// the line that says so (borrowed); empty leaves it out.
    others: []const u8 = "",
    transcript: LoginText = .{},
    failure: [96]u8 = undefined,
    failure_len: usize = 0,
    /// What the sign-in listed once it had its token: the models it can use
    /// on `/v1/messages`, the gateway, its answer and the account, owned.
    listed: std.heap.ArenaAllocator,
    models: []const sign_in.Model = &.{},
    gateway: []const u8 = "",
    models_json: []const u8 = "",
    account: ?[]const u8 = null,
    model_index: usize = 0,
    effort: ?sign_in.Effort = null,
    outcome: Outcome = .cancelled,

    pub fn init(allocator: std.mem.Allocator) MetaskSignInDialog {
        return .{ .allocator = allocator, .listed = std.heap.ArenaAllocator.init(allocator) };
    }

    pub fn offerWays(self: *MetaskSignInDialog, ways: Ways) void {
        self.ways = ways;
        self.way_sel = 1;
        self.stage = .choose_way;
    }

    fn chooseWay(self: *MetaskSignInDialog, index: usize) Step {
        var ways = self.ways;
        ways.device_code = index == 1;
        ways.open_browser = ways.open_browser and !ways.device_code;
        self.start(ways);
        return .redraw;
    }

    /// Start the sign-in. One that cannot start is the dialog's failure.
    pub fn start(self: *MetaskSignInDialog, ways: Ways) void {
        self.ways = ways;
        self.device_code = ways.device_code;
        self.pasted = .{};
        self.transcript.clear();
        const begun = kernel_auth.Login.begin(self.allocator, .{
            .provider = "metask",
            .method = if (ways.device_code) "device_code" else "browser",
            .open_browser = ways.open_browser,
        }) catch |err| {
            self.setFailure(@errorName(err));
            return;
        };
        switch (begun) {
            .started => |login| self.login = login,
            .refused => |refusal| {
                var answer = refusal;
                defer answer.deinit();
                self.setFailure(answer.diagnostic);
                return;
            },
        }
        self.stage = .signing_in;
    }

    /// Lets go of the sign-in.
    pub fn deinit(self: *MetaskSignInDialog) void {
        if (self.login) |login| login.release();
        self.login = null;
        self.listed.deinit();
    }

    pub fn chosenModel(self: *const MetaskSignInDialog) ?[]const u8 {
        if (self.model_index >= self.models.len) return null;
        return self.models[self.model_index].id;
    }

    pub fn chosenVocabulary(self: *const MetaskSignInDialog) sign_in.Vocabulary {
        if (self.model_index >= self.models.len) return .neutral;
        return self.models[self.model_index].effort_vocabulary;
    }

    fn setFailure(self: *MetaskSignInDialog, why: []const u8) void {
        const n = @min(why.len, self.failure.len);
        @memcpy(self.failure[0..n], why[0..n]);
        self.failure_len = n;
        self.stage = .failed;
    }

    fn effortChoices(self: *const MetaskSignInDialog) sign_in.EffortChoices {
        if (self.model_index >= self.models.len) return .{};
        return sign_in.effortChoices(self.models[self.model_index]);
    }

    /// How many choices the current stage lists.
    fn choiceCount(self: *const MetaskSignInDialog) usize {
        return switch (self.stage) {
            .choose_model => self.models.len,
            .choose_effort => self.effortChoices().len,
            else => 0,
        };
    }

    fn chooseModel(self: *MetaskSignInDialog, index: usize) Step {
        self.model_index = index;
        const choices = self.effortChoices();
        if (choices.len <= 1) return self.chooseEffort(0);
        self.stage = .choose_effort;
        self.sel = sign_in.defaultChoiceIndex(choices.slice());
        return .redraw;
    }

    fn chooseEffort(self: *MetaskSignInDialog, index: usize) Step {
        const choices = self.effortChoices();
        const slice = choices.slice();
        self.effort = if (index < slice.len) slice[index].effort else null;
        self.outcome = .chosen;
        return .done;
    }

    fn pick(self: *MetaskSignInDialog, index: usize) Step {
        if (index >= self.choiceCount()) return .none;
        return switch (self.stage) {
            .choose_model => self.chooseModel(index),
            .choose_effort => self.chooseEffort(index),
            else => .none,
        };
    }

    pub fn draw(self: *MetaskSignInDialog, p: *Pane) !void {
        try p.rule();
        try p.title("Sign in to Metask");
        try p.blank();
        switch (self.stage) {
            .choose_way => {
                try p.option(1, self.way_sel == 0, "Sign in with the browser on this computer", "");
                try p.option(2, self.way_sel == 1, "Sign in with a code on another device (SSH, no browser here)", "");
                try p.blank();
                try p.paragraph(p.th.dim, "This looks like an SSH session: sign in on another device instead.");
                try p.blank();
                try p.footer("↑/↓ to select · Enter to continue · Esc to cancel");
            },
            .signing_in => {
                try p.paragraph("", if (self.device_code)
                    "Confirm the code below in a browser on any device; then choose a model and a reasoning level here."
                else
                    "Sign in in your browser; you come back here to choose a model and a reasoning level.");
                try p.blank();
                try self.drawTranscript(p);
                try p.blank();
                // A machine with no browser to come back from (#485): the
                // device-code sign-in needs only a code typed elsewhere.
                if (!self.device_code) {
                    try self.pasted.draw(p);
                    try p.paragraph(p.th.dim, "No browser on this machine? /login metask signs in with a short code instead.");
                    try p.blank();
                }
                if (self.others.len > 0) {
                    var others_buf: [512]u8 = undefined;
                    try p.paragraph(p.th.dim, std.fmt.bufPrint(&others_buf, "Another provider instead: /login <provider> ({s})", .{self.others}) catch "Another provider instead: /login <provider>");
                    try p.blank();
                }
                try p.footer("Esc to cancel");
            },
            .choose_model, .choose_effort => try self.drawChoices(p),
            .failed => {
                var head: [160]u8 = undefined;
                try p.line(p.th.danger, std.fmt.bufPrint(&head, "Sign-in failed: {s}", .{self.failure[0..self.failure_len]}) catch "Sign-in failed");
                try p.blank();
                try p.paragraph("", "Nothing was stored.");
                try p.blank();
                try p.footer("Enter to retry · Esc to close");
            },
        }
    }

    fn drawChoices(self: *MetaskSignInDialog, p: *Pane) !void {
        const count = self.choiceCount();
        try p.text(switch (self.stage) {
            .choose_model => "Select a model:",
            else => "Select a reasoning level:",
        });
        try p.blank();
        // A long list scrolls with the selection.
        const rows = listRows(self.term_rows, 10);
        const first = if (self.sel >= rows) self.sel + 1 - rows else 0;
        const last = @min(count, first + rows);
        if (first > 0) try p.dim("  ↑ more");
        var detail_buf: [96]u8 = undefined;
        for (first..last) |i| {
            switch (self.stage) {
                .choose_model => {
                    const entry = self.models[i];
                    const detail = if (entry.max_input_tokens) |window|
                        std.fmt.bufPrint(&detail_buf, "context {d}", .{window}) catch ""
                    else
                        "";
                    try p.option(i + 1, i == self.sel, entry.id, detail);
                },
                else => {
                    const choices = self.effortChoices();
                    try p.option(i + 1, i == self.sel, choices.slice()[i].label, "");
                },
            }
        }
        if (last < count) try p.dim("  ↓ more");
        try p.blank();
        try p.footer("↑/↓ to select · Enter to choose · Esc to cancel");
    }

    /// What the sign-in asked the user to do (the URL to open), whole lines,
    /// URLs at column 0 so they can be copied.
    fn drawTranscript(self: *MetaskSignInDialog, p: *Pane) !void {
        const text = self.transcript.slice();
        if (std.mem.trim(u8, text, " \r\n").len == 0) {
            try p.dim("Starting the sign-in…");
            return;
        }
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |raw_line| {
            const line = std.mem.trim(u8, raw_line, " \r");
            if (line.len == 0) continue;
            if (std.mem.startsWith(u8, line, "http://") or std.mem.startsWith(u8, line, "https://")) {
                try p.raw(line);
            } else {
                try p.paragraph("", line);
            }
        }
    }

    pub fn key(self: *MetaskSignInDialog, k: input.Key) Step {
        switch (k) {
            .esc, .ctrl_c => {
                self.outcome = .cancelled;
                return .done;
            },
            else => {},
        }
        switch (self.stage) {
            .choose_model, .choose_effort => {
                const count = self.choiceCount();
                if (count == 0) return .none;
                switch (k) {
                    .up => {
                        self.sel = if (self.sel == 0) count - 1 else self.sel - 1;
                        return .redraw;
                    },
                    .down => {
                        self.sel = (self.sel + 1) % count;
                        return .redraw;
                    },
                    .enter => return self.pick(self.sel),
                    .char => |c| {
                        if (c < '1' or c > '9') return .none;
                        return self.pick(c - '1');
                    },
                    else => return .none,
                }
            },
            .failed => {
                if (k != .enter) return .none;
                // Retry the same way.
                if (self.login) |login| login.release();
                self.login = null;
                self.start(self.ways);
                return .redraw;
            },
            .choose_way => switch (k) {
                .up, .down => {
                    self.way_sel = 1 - self.way_sel;
                    return .redraw;
                },
                .enter => return self.chooseWay(self.way_sel),
                .char => |c| {
                    if (c != '1' and c != '2') return .none;
                    return self.chooseWay(c - '1');
                },
                else => return .none,
            },
            .signing_in => {
                if (self.device_code or !self.accepts_paste) return .none;
                const login = self.login orelse return .none;
                return self.pasted.key(k, LoginPaste{ .allocator = self.allocator, .login = login });
            },
        }
    }

    fn keepListing(self: *MetaskSignInDialog, state: sign_in.Poll) !void {
        const arena = self.listed.allocator();
        const listed = state.models orelse &.{};
        const models = try arena.alloc(sign_in.Model, listed.len);
        for (listed, models) |entry, *model| {
            const levels = try arena.dupe(sign_in.Effort, entry.efforts);
            model.* = .{
                .id = try arena.dupe(u8, entry.id),
                .max_input_tokens = entry.max_input_tokens,
                .max_output_tokens = entry.max_output_tokens,
                .efforts = levels,
                .effort_vocabulary = entry.effort_vocabulary,
            };
        }
        self.models = models;
        self.gateway = try arena.dupe(u8, state.gateway orelse "");
        self.models_json = try arena.dupe(u8, state.models_json orelse "");
        self.account = if (state.account) |name| try arena.dupe(u8, name) else null;
    }

    /// Follow the sign-in: a new instruction redraws; a finished step moves on.
    pub fn tick(self: *MetaskSignInDialog) Step {
        if (self.stage != .signing_in) return .none;
        const login = self.login orelse return .none;
        var polled = sign_in.poll(self.allocator, login) catch return .none;
        defer polled.deinit();
        const state = polled.poll;
        const changed = self.transcript.set(state.transcript);
        self.accepts_paste = state.accepts_pasted_address;
        if (state.is("awaiting_completion")) {
            self.keepListing(state) catch |err| {
                self.setFailure(@errorName(err));
                return .redraw;
            };
            if (self.models.len == 0) {
                self.setFailure("no model this account can chat with");
                return .redraw;
            }
            self.sel = 0;
            self.stage = .choose_model;
            return .redraw;
        }
        if (state.is("failed")) {
            self.setFailure(state.failure orelse "failed");
            return .redraw;
        }
        if (state.is("cancelled")) {
            self.outcome = .cancelled;
            return .done;
        }
        const refused = !self.device_code and self.pasted.follow(state.paste_refusal);
        return if (changed or refused) .redraw else .none;
    }
};

// ── tests ───────────────────────────────────────────────────────────────────

const testing = std.testing;
const theme_mod = @import("tui/theme.zig");

fn renderPlain(dialog: anytype, cols: usize) ![]u8 {
    var p = Pane.init(testing.allocator, theme_mod.monochrome, cols);
    defer p.deinit();
    try dialog.draw(&p);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(testing.allocator);
    var i: usize = 0;
    const bytes = p.bytes.items;
    while (i < bytes.len) {
        if (bytes[i] == 0x1b and i + 1 < bytes.len and bytes[i + 1] == '[') {
            var j = i + 2;
            while (j < bytes.len and !(bytes[j] >= 0x40 and bytes[j] <= 0x7e)) j += 1;
            i = j + 1;
            continue;
        }
        if (bytes[i] != '\r') try out.append(testing.allocator, bytes[i]);
        i += 1;
    }
    return out.toOwnedSlice(testing.allocator);
}

test "help: tabs cycle both ways and Esc closes" {
    var help = HelpDialog{ .catalog = .builtin, .term_rows = 40 };
    try testing.expectEqual(Step.redraw, help.key(.tab));
    try testing.expectEqual(HelpDialog.Tab.commands, help.tab);
    try testing.expectEqual(Step.redraw, help.key(.right));
    try testing.expectEqual(HelpDialog.Tab.custom, help.tab);
    try testing.expectEqual(Step.redraw, help.key(.right));
    try testing.expectEqual(HelpDialog.Tab.general, help.tab);
    try testing.expectEqual(Step.redraw, help.key(.left));
    try testing.expectEqual(HelpDialog.Tab.custom, help.tab);
    try testing.expectEqual(Step.done, help.key(.esc));
}

test "help: the general tab shows the shortcuts, the commands tab the table" {
    var help = HelpDialog{ .catalog = .builtin, .term_rows = 60 };
    const general = try renderPlain(&help, 100);
    defer testing.allocator.free(general);
    try testing.expect(std.mem.indexOf(u8, general, "[General]") != null);
    try testing.expect(std.mem.indexOf(u8, general, "! for shell mode") != null);
    try testing.expect(std.mem.indexOf(u8, general, "Esc to close") != null);

    _ = help.key(.tab);
    const commands = try renderPlain(&help, 100);
    defer testing.allocator.free(commands);
    try testing.expect(std.mem.indexOf(u8, commands, "/add-dir <path>") != null);
    try testing.expect(std.mem.indexOf(u8, commands, "Add a working directory") != null);

    _ = help.key(.tab);
    const custom = try renderPlain(&help, 100);
    defer testing.allocator.free(custom);
    try testing.expect(std.mem.indexOf(u8, custom, "No custom commands") != null);
}

test "help: the command list scrolls inside its window and leaves out the hidden commands" {
    var help = HelpDialog{ .catalog = .builtin, .term_rows = 20, .tab = .commands };
    var hidden: usize = 0;
    for (complete.SLASH_COMMAND_TABLE) |cmd| hidden += @intFromBool(cmd.hidden);
    try testing.expect(hidden > 0);
    try testing.expectEqual(complete.SLASH_COMMAND_TABLE.len - hidden, help.count(.builtin));
    const visible = help.visibleEntries();
    try testing.expect(visible < help.count(.builtin));
    try testing.expectEqual(Step.none, help.key(.up));
    var moved: usize = 0;
    while (true) {
        const page = try renderPlain(&help, 100);
        defer testing.allocator.free(page);
        for (complete.SLASH_COMMAND_TABLE) |cmd| {
            if (cmd.hidden) try testing.expect(std.mem.indexOf(u8, page, cmd.name) == null);
        }
        if (help.key(.down) != .redraw) break;
        moved += 1;
    }
    try testing.expectEqual(help.count(.builtin) - visible, moved);
    const tail = try renderPlain(&help, 100);
    defer testing.allocator.free(tail);
    try testing.expect(std.mem.indexOf(u8, tail, "/transcript") != null);
    try testing.expect(std.mem.indexOf(u8, tail, "/add-dir") == null);
}

test "skills: an unloaded catalog says so and Esc closes" {
    var dialog = try SkillsDialog.init(testing.allocator, null, 30);
    defer dialog.deinit();
    const plain = try renderPlain(&dialog, 80);
    defer testing.allocator.free(plain);
    try testing.expect(std.mem.indexOf(u8, plain, "did not load") != null);
    try testing.expectEqual(Step.done, dialog.key(.esc));
    const changes = try dialog.changes(testing.allocator);
    defer testing.allocator.free(changes);
    try testing.expectEqual(@as(usize, 0), changes.len);
}

test "skills: typing searches, backspace removes whole codepoints" {
    var dialog = try SkillsDialog.init(testing.allocator, null, 30);
    defer dialog.deinit();
    for ("ré") |c| _ = dialog.key(.{ .char = c });
    try testing.expectEqual(SkillsDialog.Mode.search, dialog.mode);
    try testing.expectEqualStrings("ré", dialog.queryText());
    try testing.expectEqual(Step.redraw, dialog.key(.backspace));
    try testing.expectEqualStrings("r", dialog.queryText());
    _ = dialog.key(.backspace);
    try testing.expectEqual(Step.none, dialog.key(.backspace));
}

const SkillsFixture = struct {
    skills: [3]SkillsDialog.Skill = .{
        .{ .name = "alpha", .description = "does a thing", .scope = "project" },
        .{ .name = "beta", .description = "does a thing", .scope = "user" },
        .{ .name = "locked", .description = "does a thing", .scope = "project", .author_locked = true },
    },
    states: [3]SkillsDialog.State = .{ .on, .name_only, .on },
};

test "skills: rows show each state, the author lock, the scope and the cost" {
    const fx: SkillsFixture = .{};
    var dialog = try SkillsDialog.init(testing.allocator, .{ .skills = &fx.skills, .states = &fx.states }, 30);
    defer dialog.deinit();
    var p = Pane.init(testing.allocator, theme_mod.no_color, 100);
    defer p.deinit();
    try dialog.draw(&p);
    const out = p.bytes.items;
    try testing.expect(std.mem.indexOf(u8, out, "3 skills · enter/space to cycle, / to search, Esc to close") != null);
    try testing.expect(std.mem.indexOf(u8, out, "❯ ✔ on         alpha · project · < 20 tok") != null);
    try testing.expect(std.mem.indexOf(u8, out, "  ● name-only  beta · user · < 20 tok") != null);
    try testing.expect(std.mem.indexOf(u8, out, "  🔒 user-only  locked · project · < 20 tok · locked by author") != null);
    // The search box has no cursor while the list has the focus.
    try testing.expect(p.cursor == null);
}

test "skills: Enter and Space cycle on, name-only, user-only, off; a lock does not move" {
    const fx: SkillsFixture = .{};
    var dialog = try SkillsDialog.init(testing.allocator, .{ .skills = &fx.skills, .states = &fx.states }, 30);
    defer dialog.deinit();

    try testing.expectEqual(Step.redraw, dialog.key(.enter));
    try testing.expectEqual(SkillsDialog.State.name_only, dialog.current[0]);
    try testing.expectEqual(Step.redraw, dialog.key(.{ .char = ' ' }));
    try testing.expectEqual(SkillsDialog.State.user_invocable_only, dialog.current[0]);
    _ = dialog.key(.enter);
    try testing.expectEqual(SkillsDialog.State.off, dialog.current[0]);
    _ = dialog.key(.enter);
    try testing.expectEqual(SkillsDialog.State.on, dialog.current[0]);
    {
        // Back where it started: nothing to save (Claude Code: `No changes`).
        const changes = try dialog.changes(testing.allocator);
        defer testing.allocator.free(changes);
        try testing.expectEqual(@as(usize, 0), changes.len);
    }

    _ = dialog.key(.down);
    _ = dialog.key(.down);
    try testing.expectEqual(Step.none, dialog.key(.enter));
    try testing.expectEqual(Step.none, dialog.key(.{ .char = ' ' }));
    try testing.expectEqual(SkillsDialog.State.on, dialog.current[2]);

    // beta starts at its inherited name-only; three presses reach on.
    _ = dialog.key(.up);
    for (0..3) |_| _ = dialog.key(.enter);
    _ = dialog.key(.up);
    _ = dialog.key(.enter);
    const changes = try dialog.changes(testing.allocator);
    defer testing.allocator.free(changes);
    try testing.expectEqual(@as(usize, 2), changes.len);
    try testing.expectEqualStrings("alpha", changes[0].name);
    try testing.expectEqual(SkillsDialog.State.name_only, changes[0].state);
    try testing.expectEqualStrings("beta", changes[1].name);
    try testing.expectEqual(SkillsDialog.State.on, changes[1].state);
}

test "skills: search takes Space as text; Esc clears, then leaves, then closes" {
    const fx: SkillsFixture = .{};
    var dialog = try SkillsDialog.init(testing.allocator, .{ .skills = &fx.skills, .states = &fx.states }, 30);
    defer dialog.deinit();

    try testing.expectEqual(Step.redraw, dialog.key(.{ .char = '/' }));
    try testing.expectEqual(SkillsDialog.Mode.search, dialog.mode);
    try testing.expectEqualStrings("", dialog.queryText());
    for ("be") |c| _ = dialog.key(.{ .char = c });
    _ = dialog.key(.{ .char = ' ' });
    try testing.expectEqualStrings("be ", dialog.queryText());
    {
        const plain = try renderPlain(&dialog, 100);
        defer testing.allocator.free(plain);
        try testing.expect(std.mem.indexOf(u8, plain, "0/3 skills · type to filter · ↓/enter to select · esc to clear") != null);
        try testing.expect(std.mem.indexOf(u8, plain, "No skills match \"be \"") != null);
    }
    _ = dialog.key(.backspace);
    // Down hands the focus to the list; the filtered row is the selection.
    try testing.expectEqual(Step.redraw, dialog.key(.down));
    try testing.expectEqual(SkillsDialog.Mode.list, dialog.mode);
    _ = dialog.key(.enter);
    try testing.expectEqual(SkillsDialog.State.user_invocable_only, dialog.current[1]);
    try testing.expectEqual(SkillsDialog.State.on, dialog.current[0]);

    _ = dialog.key(.{ .char = 'x' });
    try testing.expectEqual(SkillsDialog.Mode.search, dialog.mode);
    try testing.expectEqual(Step.redraw, dialog.key(.esc));
    try testing.expectEqualStrings("", dialog.queryText());
    try testing.expectEqual(SkillsDialog.Mode.search, dialog.mode);
    try testing.expectEqual(Step.redraw, dialog.key(.esc));
    try testing.expectEqual(SkillsDialog.Mode.list, dialog.mode);
    try testing.expectEqual(Step.done, dialog.key(.esc));
}

test "metask sign-in: the browser wait names the short-code sign-in for a machine without a browser (#485)" {
    var dialog = MetaskSignInDialog.init(testing.allocator);
    defer dialog.deinit();
    dialog.others = "deepseek, zai-coding-plan";
    const plain = try renderPlain(&dialog, 120);
    defer testing.allocator.free(plain);
    try testing.expect(std.mem.indexOf(u8, plain, "No browser on this machine? /login metask signs in with a short code instead.") != null);
    try testing.expect(std.mem.indexOf(u8, plain, "Another provider instead: /login <provider> (deepseek, zai-coding-plan)") != null);
}

test "metask sign-in: over SSH it asks which way, the code first, as OpenRouter's pane does (#722)" {
    var dialog = MetaskSignInDialog.init(testing.allocator);
    defer dialog.deinit();
    dialog.offerWays(.{ .open_browser = false });
    try testing.expectEqual(MetaskSignInDialog.Stage.choose_way, dialog.stage);
    try testing.expectEqual(@as(usize, 1), dialog.way_sel);
    const first = try renderPlain(&dialog, 120);
    defer testing.allocator.free(first);
    try testing.expect(std.mem.indexOf(u8, first, "2. Sign in with a code on another device (SSH, no browser here)") != null);
    try testing.expect(std.mem.indexOf(u8, first, "1. Sign in with the browser on this computer") != null);
    try testing.expect(std.mem.indexOf(u8, first, "This looks like an SSH session: sign in on another device instead.") != null);
    try testing.expectEqual(Step.redraw, dialog.key(.up));
    try testing.expectEqual(@as(usize, 0), dialog.way_sel);
    try testing.expectEqual(Step.none, dialog.key(.{ .char = '7' }));
    try testing.expectEqual(Step.done, dialog.key(.esc));
    try testing.expectEqual(MetaskSignInDialog.Outcome.cancelled, dialog.outcome);
}

test "a pasted address is typed into the pane, summed up without its code, and handed over on Enter (#722)" {
    const Target = struct {
        got: [256]u8 = undefined,
        len: usize = 0,
        fn pasteAddress(self: *@This(), text: []const u8) void {
            @memcpy(self.got[0..text.len], text);
            self.len = text.len;
        }
    };
    var target = Target{};
    var pasted = PastedAddress{};
    try testing.expectEqual(Step.none, pasted.key(.enter, &target));
    const address = "http://localhost:1455/auth/metask/callback?code=secret-code&state=s";
    for (address) |c| _ = pasted.key(.{ .char = c }, &target);
    var p = Pane.init(testing.allocator, theme_mod.monochrome, 200);
    defer p.deinit();
    try pasted.draw(&p);
    try testing.expect(std.mem.indexOf(u8, p.bytes.items, "Address: http://localhost:1455/auth/metask/callback… (67 characters) · Enter to use it") != null);
    try testing.expect(std.mem.indexOf(u8, p.bytes.items, "secret-code") == null);
    try testing.expectEqual(Step.redraw, pasted.key(.enter, &target));
    try testing.expectEqualStrings(address, target.got[0..target.len]);
    try testing.expectEqual(@as(usize, 0), pasted.len);
    try testing.expect(pasted.follow("other_sign_in"));
    try testing.expect(!pasted.follow("other_sign_in"));
    var q = Pane.init(testing.allocator, theme_mod.monochrome, 200);
    defer q.deinit();
    try pasted.draw(&q);
    try testing.expect(std.mem.indexOf(u8, q.bytes.items, "That address is from another sign-in.") != null);
}

test "login: no provider to sign in to says how keys are configured" {
    var dialog = LoginDialog{ .allocator = testing.allocator };
    defer dialog.deinit();
    const plain = try renderPlain(&dialog, 80);
    defer testing.allocator.free(plain);
    try testing.expect(std.mem.indexOf(u8, plain, "No configured provider supports signing in") != null);
    try testing.expectEqual(Step.done, dialog.key(.enter));
    try testing.expect(dialog.outcome == .interrupted);
}

const dialog_test_provider = sign_in.Provider{ .id = "dialog-test", .label = "Dialog Test", .oauth = true, .methods = &.{"browser"} };

test "login: the list wraps, numbers are shown, Esc interrupts" {
    var dialog = LoginDialog{ .allocator = testing.allocator, .open_browser = false };
    defer dialog.deinit();
    dialog.add(.{ .provider = dialog_test_provider, .method = .browser });
    dialog.add(.{ .provider = dialog_test_provider, .method = .browser });
    const plain = try renderPlain(&dialog, 80);
    defer testing.allocator.free(plain);
    try testing.expect(std.mem.indexOf(u8, plain, "> 1. dialog-test  Dialog Test  browser sign-in") != null);
    try testing.expect(std.mem.indexOf(u8, plain, "    2. dialog-test  Dialog Test") != null);
    try testing.expectEqual(Step.redraw, dialog.key(.up));
    try testing.expectEqual(@as(usize, 1), dialog.sel);
    try testing.expectEqual(Step.redraw, dialog.key(.down));
    try testing.expectEqual(@as(usize, 0), dialog.sel);
    try testing.expectEqual(Step.done, dialog.key(.esc));
    try testing.expect(dialog.outcome == .interrupted);
}

test "login: an unofficial sign-in says so in the list" {
    var unofficial = dialog_test_provider;
    unofficial.oauth_support = "unofficial";
    var dialog = LoginDialog{ .allocator = testing.allocator, .open_browser = false };
    defer dialog.deinit();
    dialog.add(.{ .provider = unofficial, .method = .browser });
    const plain = try renderPlain(&dialog, 80);
    defer testing.allocator.free(plain);
    try testing.expect(std.mem.indexOf(u8, plain, "> 1. dialog-test  Dialog Test  browser sign-in · unofficial") != null);
}

test "login: the list lines up each provider's /login id, name and way of signing in in columns (#1027)" {
    const pair = comptime manyKeyProviders(2);
    var kimi = pair[0];
    kimi.id = "kimi";
    kimi.label = "Moonshot Kimi";
    var kimi_code = pair[1];
    kimi_code.id = "kimi-code";
    kimi_code.label = "Kimi Code";
    var dialog = LoginDialog{ .allocator = testing.allocator, .open_browser = false };
    defer dialog.deinit();
    dialog.add(.{ .provider = kimi, .method = .api_key });
    dialog.add(.{ .provider = kimi_code, .method = .api_key });
    dialog.add(.{ .provider = openrouter_provider, .method = .key_grant });
    const listed = try renderPlain(&dialog, 80);
    defer testing.allocator.free(listed);
    try testing.expect(std.mem.indexOf(u8, listed, "  > 1. kimi        Moonshot Kimi  API key\n") != null);
    try testing.expect(std.mem.indexOf(u8, listed, "    2. kimi-code   Kimi Code      API key\n") != null);
    try testing.expect(std.mem.indexOf(u8, listed, "    3. openrouter  OpenRouter     browser sign-in\n") != null);
}

test "login: at 48, 60 and 80 columns every provider keeps its name and way of signing in, the id column first to go (#1027)" {
    const named = [_]struct { []const u8, []const u8 }{
        .{ "openai", "OpenAI" },
        .{ "gemini", "Google Gemini" },
        .{ "zai-coding-plan", "Z.AI GLM Coding Plan" },
        .{ "deepseek", "DeepSeek" },
        .{ "kimi", "Moonshot Kimi" },
        .{ "kimi-code", "Kimi Code" },
        .{ "qwen", "Alibaba Qwen" },
        .{ "minimax", "MiniMax" },
        .{ "bedrock", "Amazon Bedrock" },
    };
    var keyed = comptime manyKeyProviders(named.len);
    for (named, 0..) |pair, i| {
        keyed[i].id = pair[0];
        keyed[i].label = pair[1];
    }
    const codex = sign_in.Provider{
        .id = "chatgpt-codex",
        .label = "ChatGPT (Codex)",
        .oauth = true,
        .oauth_support = "unofficial",
        .methods = &.{"browser"},
    };
    var dialog = LoginDialog{ .allocator = testing.allocator, .open_browser = false };
    defer dialog.deinit();
    for (keyed) |provider| dialog.add(.{ .provider = provider, .method = .api_key });
    dialog.add(.{ .provider = codex, .method = .browser });
    dialog.add(.{ .provider = openrouter_provider, .method = .key_grant });

    const expected = [_]struct { usize, []const []const u8, []const u8 }{
        .{ 80, &.{
            "     5. kimi             Moonshot Kimi         API key\n",
            "    10. chatgpt-codex    ChatGPT (Codex)       browser sign-in · unofficial\n",
        }, "" },
        .{ 60, &.{
            "     5. Moonshot Kimi         API key\n",
            "    10. ChatGPT (Codex)       browser sign-in · unofficial\n",
        }, "kimi-code" },
        .{ 48, &.{
            "     3. Z.AI GLM Coding Plan · API key\n",
            "    11. OpenRouter · browser sign-in\n",
            "    10. ChatGPT (Codex) · browser sign-in",
        }, "zai-coding-plan" },
    };
    for (expected) |case| {
        const cols, const rows, const hidden = case;
        const listed = try renderPlain(&dialog, cols);
        defer testing.allocator.free(listed);
        for (rows) |row| {
            if (std.mem.indexOf(u8, listed, row) == null) {
                std.debug.print("at {d} columns, no row \"{s}\" in:\n{s}\n", .{ cols, row, listed });
                return error.TestExpectedEqual;
            }
        }
        if (hidden.len > 0) try testing.expect(std.mem.indexOf(u8, listed, hidden) == null);
        var lines = std.mem.splitScalar(u8, listed, '\n');
        while (lines.next()) |line| {
            if (std.mem.trim(u8, line, "-").len == 0) continue;
            try testing.expect(term.displayWidth(line) < cols);
        }
    }

    var long_name = keyed[0];
    long_name.id = "house-relay";
    long_name.label = "A Very Long Custom Provider Display Name";
    var custom = LoginDialog{ .allocator = testing.allocator, .open_browser = false };
    defer custom.deinit();
    custom.add(.{ .provider = long_name, .method = .api_key });
    custom.add(.{ .provider = codex, .method = .browser });
    const custom_listed = try renderPlain(&custom, 80);
    defer testing.allocator.free(custom_listed);
    try testing.expect(std.mem.indexOf(u8, custom_listed, "  > 1. A Very Long Custom Provider Display Name  API key\n") != null);
    try testing.expect(std.mem.indexOf(u8, custom_listed, "browser sign-in · unofficial\n") != null);
}

const zai_pages = [_]sign_in.KeyPage{
    .{ .id = "cn-personal", .label = "China · Personal Coding Plan", .url = "https://bigmodel.cn/coding-plan/personal/overview" },
    .{ .id = "cn-team", .label = "China · Team Coding Plan", .url = "https://bigmodel.cn/coding-plan?z_plan=team" },
    .{ .id = "global-personal", .label = "Global · Personal Coding Plan", .url = "https://z.ai/manage-apikey/apikey-list" },
    .{ .id = "global-team", .label = "Global · Team Coding Plan", .url = "https://z.ai/manage-apikey/coding-plan/team/my-plan" },
};

const zai_provider = sign_in.Provider{
    .id = "zai-coding-plan",
    .label = "Z.AI GLM Coding Plan",
    .key_setup = .{
        .note = "Create the key on your Coding Plan page. A key from the standard API Key page is billed to your balance, not your plan.",
        .default_page = "cn-personal",
        .pages = &zai_pages,
    },
    .methods = &.{"api_key"},
};

const openrouter_pages = [_]sign_in.KeyPage{.{ .id = "keys", .label = "OpenRouter API keys", .url = "https://openrouter.ai/keys" }};

const openrouter_provider = sign_in.Provider{
    .id = "openrouter",
    .label = "OpenRouter",
    .key_grant = .{ .origin = "https://openrouter.ai" },
    .key_setup = .{ .default_page = "keys", .pages = &openrouter_pages },
    .methods = &.{ "browser", "device_code", "api_key" },
};

const many_ids = blk: {
    @setEvalBranchQuota(100_000);
    var ids: [LoginDialog.CAPACITY + 3][]const u8 = undefined;
    for (&ids, 0..) |*id, i| id.* = std.fmt.comptimePrint("p{d}", .{i + 1});
    break :blk ids;
};

/// `count` key providers `p1`…`p<count>` (the GLM Coding Plan's setup).
fn manyKeyProviders(comptime count: usize) [count]sign_in.Provider {
    var list: [count]sign_in.Provider = undefined;
    for (&list, 0..) |*entry, i| {
        entry.* = zai_provider;
        entry.id = many_ids[i];
    }
    return list;
}

test "login: past the rows it shows, the list scrolls, and /login <id> still starts one" {
    const many = manyKeyProviders(14);
    var dialog = LoginDialog{ .allocator = testing.allocator, .open_browser = false };
    defer dialog.deinit();
    for (many[0..13]) |provider| dialog.add(.{ .provider = provider, .method = .api_key });
    const named = dialog.addNamed(.{ .provider = many[13], .method = .api_key });
    try testing.expectEqual(@as(usize, 13), named);
    try testing.expectEqual(@as(usize, LoginDialog.MAX_PROVIDERS), dialog.listedLen());
    try testing.expectEqual(@as(usize, 0), dialog.unlistedCount());

    const top = try renderPlain(&dialog, 160);
    defer testing.allocator.free(top);
    try testing.expect(std.mem.indexOf(u8, top, "  >  1. p1   Z.AI GLM Coding Plan  API key\n") != null);
    try testing.expect(std.mem.indexOf(u8, top, "    12. p12  Z.AI GLM Coding Plan  API key\n") != null);
    try testing.expect(std.mem.indexOf(u8, top, "13. ") == null);
    try testing.expect(std.mem.indexOf(u8, top, "↓ 2 more") != null);
    try testing.expect(std.mem.indexOf(u8, top, "not shown") == null);

    try testing.expectEqual(Step.redraw, dialog.key(.up));
    try testing.expectEqual(@as(usize, 13), dialog.sel);
    const bottom = try renderPlain(&dialog, 160);
    defer testing.allocator.free(bottom);
    try testing.expect(std.mem.indexOf(u8, bottom, "↑ 2 more") != null);
    try testing.expect(std.mem.indexOf(u8, bottom, "> 14. p14  Z.AI GLM Coding Plan") != null);
    try testing.expect(std.mem.indexOf(u8, bottom, " 2. ") == null);
    try testing.expectEqual(Step.redraw, dialog.key(.down));
    try testing.expectEqual(@as(usize, 0), dialog.sel);

    dialog.startAt(named);
    try testing.expectEqual(LoginDialog.Stage.key_page, dialog.stage);
    try testing.expectEqualStrings("p14", dialog.current().provider.id);
    try testing.expectEqual(Step.redraw, dialog.key(.esc));
    try testing.expectEqual(LoginDialog.Stage.choose, dialog.stage);
    try testing.expectEqual(@as(usize, 13), dialog.sel);
}

test "login: past what a dialog holds, the providers are counted and the named one still gets in" {
    const many = manyKeyProviders(LoginDialog.CAPACITY + 3);
    var dialog = LoginDialog{ .allocator = testing.allocator, .open_browser = false };
    defer dialog.deinit();
    for (many[0 .. LoginDialog.CAPACITY + 2]) |provider| dialog.add(.{ .provider = provider, .method = .api_key });
    const named = dialog.addNamed(.{ .provider = many[LoginDialog.CAPACITY + 2], .method = .api_key });
    try testing.expectEqual(@as(usize, LoginDialog.CAPACITY - 1), named);
    try testing.expectEqual(@as(usize, 3), dialog.unlistedCount());
    const listed = try renderPlain(&dialog, 400);
    defer testing.allocator.free(listed);
    try testing.expect(std.mem.indexOf(u8, listed, "3 more not shown: /login <provider>") != null);
    dialog.startAt(named);
    try testing.expectEqualStrings("p67", dialog.current().provider.id);
}

test "login: a key provider goes plan page → paste, and the key is never drawn" {
    var dialog = LoginDialog{ .allocator = testing.allocator, .open_browser = false };
    defer dialog.deinit();
    dialog.add(.{ .provider = zai_provider, .method = .api_key });
    const listed = try renderPlain(&dialog, 200);
    defer testing.allocator.free(listed);
    try testing.expect(std.mem.indexOf(u8, listed, "zai-coding-plan  Z.AI GLM Coding Plan  API key") != null);

    try testing.expectEqual(Step.redraw, dialog.key(.enter));
    try testing.expectEqual(LoginDialog.Stage.key_page, dialog.stage);
    // The default channel is in China, so its personal plan page leads.
    try testing.expectEqualStrings("cn-personal", dialog.keyPages()[dialog.key_page].id);
    const pages = try renderPlain(&dialog, 200);
    defer testing.allocator.free(pages);
    try testing.expect(std.mem.indexOf(u8, pages, "standard API Key page is billed to your balance") != null);
    try testing.expect(std.mem.indexOf(u8, pages, "Global · Team Coding Plan") != null);
    try testing.expectEqual(Step.redraw, dialog.key(.{ .char = '3' }));
    try testing.expectEqualStrings("global-personal", dialog.keyPages()[dialog.key_page].id);
    try testing.expectEqual(Step.redraw, dialog.key(.up));
    try testing.expectEqual(Step.redraw, dialog.key(.down));
    try testing.expectEqual(Step.redraw, dialog.key(.enter));
    try testing.expectEqual(LoginDialog.Stage.key_entry, dialog.stage);

    // Nothing to submit yet; whitespace around a paste is not part of a key.
    try testing.expectEqual(Step.none, dialog.key(.enter));
    for (" sk-secret-42\n") |c| _ = dialog.key(.{ .char = c });
    try testing.expectEqualStrings("sk-secret-42", dialog.key_buffer[0..dialog.key_len]);
    const entry = try renderPlain(&dialog, 200);
    defer testing.allocator.free(entry);
    // The page is printed whole to copy; the key only as a count.
    try testing.expect(std.mem.indexOf(u8, entry, "https://z.ai/manage-apikey/apikey-list") != null);
    try testing.expect(std.mem.indexOf(u8, entry, "(12 characters)") != null);
    try testing.expect(std.mem.indexOf(u8, entry, "sk-secret") == null);
    try testing.expectEqual(Step.redraw, dialog.key(.backspace));
    try testing.expectEqual(@as(usize, 11), dialog.key_len);
    try testing.expectEqual(Step.redraw, dialog.key(.ctrl_u));
    try testing.expectEqual(@as(usize, 0), dialog.key_len);

    // Esc goes back a step and wipes what was typed; Ctrl-C interrupts.
    for ("sk-again") |c| _ = dialog.key(.{ .char = c });
    try testing.expectEqual(Step.redraw, dialog.key(.esc));
    try testing.expectEqual(LoginDialog.Stage.key_page, dialog.stage);
    try testing.expectEqual(@as(usize, 0), dialog.key_len);
    for (dialog.key_buffer[0..8]) |byte| try testing.expectEqual(@as(u8, 0), byte);
    try testing.expectEqual(Step.redraw, dialog.key(.esc));
    try testing.expectEqual(LoginDialog.Stage.choose, dialog.stage);
    try testing.expectEqual(Step.redraw, dialog.key(.enter));
    try testing.expectEqual(Step.done, dialog.key(.ctrl_c));
    try testing.expect(dialog.outcome == .interrupted);
}

test "login: a provider the user configured goes straight to the paste, with no page to open" {
    const pages = [_]sign_in.KeyPage{.{ .id = "key", .label = "House relay" }};
    const provider = sign_in.Provider{
        .id = "house-relay",
        .label = "House relay",
        .key_setup = .{ .default_page = "key", .pages = &pages },
        .methods = &.{"api_key"},
    };
    var dialog = LoginDialog{ .allocator = testing.allocator, .open_browser = false };
    defer dialog.deinit();
    dialog.add(.{ .provider = provider, .method = .api_key });
    try testing.expectEqual(Step.redraw, dialog.key(.enter));
    try testing.expectEqual(LoginDialog.Stage.key_entry, dialog.stage);
    for ("sk-relay-1") |c| _ = dialog.key(.{ .char = c });
    const entry = try renderPlain(&dialog, 200);
    defer testing.allocator.free(entry);
    try testing.expect(std.mem.indexOf(u8, entry, "Paste the API key for House relay:") != null);
    try testing.expect(std.mem.indexOf(u8, entry, "Create a key on this page") == null);
    try testing.expect(std.mem.indexOf(u8, entry, "(10 characters)") != null);
    try testing.expect(std.mem.indexOf(u8, entry, "sk-relay") == null);
    // Esc goes back to the providers, there being no page list to go back to.
    try testing.expectEqual(Step.redraw, dialog.key(.esc));
    try testing.expectEqual(LoginDialog.Stage.choose, dialog.stage);
    try testing.expectEqual(@as(usize, 0), dialog.key_len);
}

test "login: a key grant asks which way; the other device shows its page and takes a pasted code it never draws" {
    var dialog = LoginDialog{ .allocator = testing.allocator, .open_browser = false };
    defer dialog.deinit();
    dialog.add(.{ .provider = openrouter_provider, .method = .key_grant });
    const listed = try renderPlain(&dialog, 200);
    defer testing.allocator.free(listed);
    try testing.expect(std.mem.indexOf(u8, listed, "openrouter  OpenRouter  browser sign-in") != null);

    // Enter asks which way, the browser here first; nothing runs yet.
    try testing.expectEqual(Step.redraw, dialog.key(.enter));
    try testing.expectEqual(LoginDialog.Stage.how, dialog.stage);
    try testing.expectEqual(@as(usize, 0), dialog.how_sel);
    try testing.expect(dialog.login == null);
    const how = try renderPlain(&dialog, 200);
    defer testing.allocator.free(how);
    try testing.expect(std.mem.indexOf(u8, how, "OpenRouter creates an API key on your account; what you use is billed to your OpenRouter credits.") != null);
    try testing.expect(std.mem.indexOf(u8, how, "1. Sign in with the browser on this computer") != null);
    try testing.expect(std.mem.indexOf(u8, how, "2. Sign in on another device (SSH, no browser here)") != null);
    try testing.expect(std.mem.indexOf(u8, how, "SSH session") == null);

    // The other device: the page the sign-in names, and the code typed here.
    const page = "https://openrouter.ai/auth?code_challenge=abc&code_challenge_method=S256";
    _ = dialog.verification_uri.set(page);
    dialog.stage = .code_entry;
    try testing.expectEqual(Step.none, dialog.key(.enter));
    for (" code-123 ") |c| _ = dialog.key(.{ .char = c });
    try testing.expectEqualStrings("code-123", dialog.key_buffer[0..dialog.key_len]);
    const entry = try renderPlain(&dialog, 200);
    defer testing.allocator.free(entry);
    try testing.expect(std.mem.indexOf(u8, entry, page) != null);
    try testing.expect(std.mem.indexOf(u8, entry, "2. Approve the new API key. OpenRouter then shows a code.") != null);
    try testing.expect(std.mem.indexOf(u8, entry, "3. Paste the code here (it works once, for 10 minutes):") != null);
    try testing.expect(std.mem.indexOf(u8, entry, "(8 characters)") != null);
    try testing.expect(std.mem.indexOf(u8, entry, "code-123") == null);

    // Esc goes back to the ways, wiping the code; Esc again goes back to the
    // list.
    try testing.expectEqual(Step.redraw, dialog.key(.esc));
    try testing.expectEqual(LoginDialog.Stage.how, dialog.stage);
    try testing.expect(dialog.login == null);
    try testing.expectEqual(@as(usize, 0), dialog.key_len);
    for (dialog.key_buffer[0..8]) |byte| try testing.expectEqual(@as(u8, 0), byte);
    try testing.expectEqual(Step.redraw, dialog.key(.esc));
    try testing.expectEqual(LoginDialog.Stage.choose, dialog.stage);
}

test "login: a key grant's third way pastes a key the user already has, on OpenRouter's keys page" {
    var dialog = LoginDialog{ .allocator = testing.allocator, .open_browser = false };
    defer dialog.deinit();
    dialog.add(.{ .provider = openrouter_provider, .method = .key_grant });
    _ = dialog.key(.enter);
    const how = try renderPlain(&dialog, 200);
    defer testing.allocator.free(how);
    try testing.expect(std.mem.indexOf(u8, how, "3. Paste an API key you already have") != null);

    // One page: no plan to pick, straight to the paste, which shows it.
    try testing.expectEqual(Step.redraw, dialog.key(.{ .char = '3' }));
    try testing.expectEqual(LoginDialog.Stage.key_entry, dialog.stage);
    try testing.expect(dialog.pasting);
    const entry = try renderPlain(&dialog, 200);
    defer testing.allocator.free(entry);
    try testing.expect(std.mem.indexOf(u8, entry, "https://openrouter.ai/keys") != null);
    for ("sk-or-v1-pasted") |c| _ = dialog.key(.{ .char = c });
    const typed = try renderPlain(&dialog, 200);
    defer testing.allocator.free(typed);
    try testing.expect(std.mem.indexOf(u8, typed, "sk-or-v1") == null);
    try testing.expect(std.mem.indexOf(u8, typed, "(15 characters)") != null);

    // A refused key is pasted again; the failure is a key's, not a sign-in's.
    dialog.setFailure("KeyRefused");
    const failed = try renderPlain(&dialog, 200);
    defer testing.allocator.free(failed);
    try testing.expect(std.mem.indexOf(u8, failed, "The key for OpenRouter was not stored: KeyRefused") != null);
    try testing.expectEqual(Step.redraw, dialog.key(.enter));
    try testing.expectEqual(LoginDialog.Stage.key_entry, dialog.stage);
    try testing.expectEqual(@as(usize, 0), dialog.key_len);

    // Esc goes back to the ways, not to a plan list it never showed.
    try testing.expectEqual(Step.redraw, dialog.key(.esc));
    try testing.expectEqual(LoginDialog.Stage.how, dialog.stage);
    try testing.expect(!dialog.pasting);
}

test "login: over SSH a key grant offers the other device first, and a failed code says how to retry" {
    {
        var dialog = LoginDialog{ .allocator = testing.allocator, .open_browser = false, .how_ssh = true };
        defer dialog.deinit();
        dialog.add(.{ .provider = openrouter_provider, .method = .key_grant });
        _ = dialog.key(.enter);
        try testing.expectEqual(LoginDialog.Stage.how, dialog.stage);
        try testing.expectEqual(@as(usize, 1), dialog.how_sel);
        const how = try renderPlain(&dialog, 200);
        defer testing.allocator.free(how);
        try testing.expect(std.mem.indexOf(u8, how, "This looks like an SSH session: sign in on another device instead.") != null);
    }
    {
        var dialog = LoginDialog{ .allocator = testing.allocator, .open_browser = false };
        defer dialog.deinit();
        _ = dialog.addNamed(.{ .provider = openrouter_provider, .method = .key_grant });
        dialog.setFailure("KeyGrantCodeExpired");
        const failed = try renderPlain(&dialog, 200);
        defer testing.allocator.free(failed);
        try testing.expect(std.mem.indexOf(u8, failed, "That code expired (codes last 10 minutes). Run /login openrouter again.") != null);
        try testing.expectEqual(Step.redraw, dialog.key(.enter));
        try testing.expectEqual(LoginDialog.Stage.how, dialog.stage);
    }
}

test "login: a key that was not stored says why and what to do, by provider" {
    var dialog = LoginDialog{ .allocator = testing.allocator, .open_browser = false };
    defer dialog.deinit();
    dialog.add(.{ .provider = zai_provider, .method = .api_key });
    _ = dialog.key(.enter);
    _ = dialog.key(.enter);
    dialog.setFailure("KeyCheckFailed (HttpError)");
    const failed = try renderPlain(&dialog, 200);
    defer testing.allocator.free(failed);
    try testing.expect(std.mem.indexOf(u8, failed, "The key for Z.AI GLM Coding Plan was not stored: KeyCheckFailed") != null);
    try testing.expect(std.mem.indexOf(u8, failed, "metacodes login --provider zai-coding-plan --api-key-stdin --no-check") != null);
    // Enter re-pastes on the same page rather than starting over.
    try testing.expectEqual(Step.redraw, dialog.key(.enter));
    try testing.expectEqual(LoginDialog.Stage.key_entry, dialog.stage);

    dialog.setFailure("KeyRefused");
    const refused = try renderPlain(&dialog, 200);
    defer testing.allocator.free(refused);
    try testing.expect(std.mem.indexOf(u8, refused, "The provider refused this key") != null);
}

test "metask sign-in: a model the gateway only switches on and off offers off and on, and a model with one choice is not asked" {
    var dialog = MetaskSignInDialog.init(testing.allocator);
    defer dialog.deinit();
    const models = [_]sign_in.Model{
        .{ .id = "hy4", .efforts = &.{ .none, .high }, .effort_vocabulary = .on_off },
        .{ .id = "glm-5-air", .efforts = &.{.none} },
    };
    dialog.models = &models;
    dialog.stage = .choose_model;
    try testing.expectEqual(Step.redraw, dialog.key(.{ .char = '1' }));
    try testing.expectEqual(MetaskSignInDialog.Stage.choose_effort, dialog.stage);
    const plain = try renderPlain(&dialog, 120);
    defer testing.allocator.free(plain);
    try testing.expect(std.mem.indexOf(u8, plain, "1. off") != null);
    try testing.expect(std.mem.indexOf(u8, plain, "2. on") != null);
    try testing.expect(std.mem.indexOf(u8, plain, "none") == null);
    try testing.expectEqual(@as(usize, 1), dialog.sel);
    try testing.expectEqual(Step.done, dialog.key(.enter));
    try testing.expectEqual(MetaskSignInDialog.Outcome.chosen, dialog.outcome);
    try testing.expectEqual(sign_in.Effort.high, dialog.effort.?);

    dialog.stage = .choose_model;
    dialog.outcome = .cancelled;
    dialog.effort = null;
    try testing.expectEqual(Step.done, dialog.key(.{ .char = '2' }));
    try testing.expectEqual(MetaskSignInDialog.Outcome.chosen, dialog.outcome);
    try testing.expectEqualStrings("glm-5-air", dialog.chosenModel().?);
    try testing.expectEqual(sign_in.Effort.none, dialog.effort.?);
}

test "metask sign-in: missing efforts with disable offers default and off without forcing none" {
    var dialog = MetaskSignInDialog.init(testing.allocator);
    defer dialog.deinit();
    const models = [_]sign_in.Model{
        .{ .id = "kimi-k3.1-pro", .efforts = &.{.none}, .effort_vocabulary = .on_off },
    };
    dialog.models = &models;
    dialog.stage = .choose_model;
    try testing.expectEqual(Step.redraw, dialog.key(.{ .char = '1' }));
    try testing.expectEqual(MetaskSignInDialog.Stage.choose_effort, dialog.stage);
    const plain = try renderPlain(&dialog, 120);
    defer testing.allocator.free(plain);
    try testing.expect(std.mem.indexOf(u8, plain, "1. default") != null);
    try testing.expect(std.mem.indexOf(u8, plain, "2. off") != null);
    try testing.expectEqual(@as(usize, 0), dialog.sel);
    try testing.expectEqual(Step.done, dialog.key(.enter));
    try testing.expectEqual(MetaskSignInDialog.Outcome.chosen, dialog.outcome);
    try testing.expect(dialog.effort == null);

    dialog.stage = .choose_model;
    dialog.outcome = .cancelled;
    try testing.expectEqual(Step.redraw, dialog.key(.{ .char = '1' }));
    try testing.expectEqual(Step.done, dialog.key(.{ .char = '2' }));
    try testing.expectEqual(MetaskSignInDialog.Outcome.chosen, dialog.outcome);
    try testing.expectEqual(sign_in.Effort.none, dialog.effort.?);
}

test "metask sign-in: zero-choice model completes without prompting and keeps effort null" {
    var dialog = MetaskSignInDialog.init(testing.allocator);
    defer dialog.deinit();
    const models = [_]sign_in.Model{
        .{ .id = "mimo-v2.6-flash", .efforts = &.{} },
    };
    dialog.models = &models;
    dialog.stage = .choose_model;
    try testing.expectEqual(Step.done, dialog.key(.{ .char = '1' }));
    try testing.expectEqual(MetaskSignInDialog.Outcome.chosen, dialog.outcome);
    try testing.expectEqualStrings("mimo-v2.6-flash", dialog.chosenModel().?);
    try testing.expect(dialog.effort == null);
}

test "metask signed in: the step names the model and level and keeps the sign-in on Enter, Esc and Ctrl+C" {
    var dialog: MetaskSignedInDialog = .{ .model_and_level = "glm-5 · reasoning low" };
    const plain = try renderPlain(&dialog, 160);
    defer testing.allocator.free(plain);
    for ([_][]const u8{ "Sign in to Metask", "Signed in to Metask · glm-5 · reasoning low", "1. Keep this sign-in", "2. Sign in again", "3. Sign out", "ends this sign-in at Metask", "Esc to keep" }) |expected| {
        try testing.expect(std.mem.indexOf(u8, plain, expected) != null);
    }
    try testing.expectEqual(Step.done, dialog.key(.enter));
    try testing.expectEqual(MetaskSignedInDialog.Choice.keep, dialog.outcome);

    for ([_]input.Key{ .esc, .ctrl_c }) |k| {
        var dismissed: MetaskSignedInDialog = .{ .sel = 1, .outcome = .sign_in_again };
        try testing.expectEqual(Step.done, dismissed.key(k));
        try testing.expectEqual(MetaskSignedInDialog.Choice.keep, dismissed.outcome);
    }
}

test "metask signed in: signing in again or out is chosen by number or by moving to it" {
    var by_number: MetaskSignedInDialog = .{};
    try testing.expectEqual(Step.none, by_number.key(.{ .char = '4' }));
    try testing.expectEqual(Step.done, by_number.key(.{ .char = '2' }));
    try testing.expectEqual(MetaskSignedInDialog.Choice.sign_in_again, by_number.outcome);

    var by_moving: MetaskSignedInDialog = .{};
    try testing.expectEqual(Step.redraw, by_moving.key(.up));
    try testing.expectEqual(@as(usize, 2), by_moving.sel);
    try testing.expectEqual(Step.done, by_moving.key(.enter));
    try testing.expectEqual(MetaskSignedInDialog.Choice.sign_out, by_moving.outcome);

    var without_model: MetaskSignedInDialog = .{};
    const plain = try renderPlain(&without_model, 160);
    defer testing.allocator.free(plain);
    try testing.expect(std.mem.indexOf(u8, plain, "Signed in to Metask\n") != null);
}

test "metask signed in: a sign-in Metask refused says so and Enter signs in again" {
    var dialog: MetaskSignedInDialog = .{ .refused = true, .sel = 1 };
    const plain = try renderPlain(&dialog, 160);
    defer testing.allocator.free(plain);
    try testing.expect(std.mem.indexOf(u8, plain, "Metask no longer accepts the stored sign-in.") != null);
    try testing.expect(std.mem.indexOf(u8, plain, "Signed in to Metask") == null);
    try testing.expect(std.mem.indexOf(u8, plain, "> 2. Sign in again") != null);
    try testing.expectEqual(Step.done, dialog.key(.enter));
    try testing.expectEqual(MetaskSignedInDialog.Choice.sign_in_again, dialog.outcome);
}
