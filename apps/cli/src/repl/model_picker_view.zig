//! Rendering for the cross-UI model picker (issue #16; one screen since the
//! follow-up to #527).
//!
//! Split from the state machine so the drawing can be asserted on without a
//! terminal: every line the user sees is produced here into a plain writer,
//! and covered by tests that read the rendered bytes. The default screen
//! shows what choosing needs — the model, its window, how many routes serve
//! it, which one is in use, who bills it — and keeps protocol names and
//! accounts for the routes listed under the model the cursor is on.

const std = @import("std");
const ansi = @import("tui/ansi.zig");
const theme_mod = @import("tui/theme.zig");
const term = @import("tui/term.zig");
const picker_mod = @import("picker_catalog.zig").model;
const Scope = picker_mod.Scope;
const Quote = @FieldType(picker_mod.OfferSummary, "quote");

pub const Theme = theme_mod.Theme;
pub const Picker = picker_mod.Picker;
pub const Row = picker_mod.Row;

/// Draw the picker. Returns the number of terminal rows written so the caller
/// can account for them in its fixed-region height. No row reaches the last
/// column, so an autowrapping terminal never adds a row the region does not
/// count.
pub fn render(picker: *const Picker, w: *std.Io.Writer, th: Theme, cols: usize) u16 {
    var rows: u16 = 0;
    rows += header(picker, w, th, cols);

    if (picker.stage == .setup) return rows + setupBody(picker, w, th, cols);

    var buffer = Picker.RowBuffer.init(picker.allocator);
    defer buffer.deinit();
    // Rows that cannot be built draw as an empty list, never as a crash.
    const visible = picker.rows(&buffer) catch &.{};
    if (visible.len == 0) {
        var text_buf: [picker_mod.MAX_LOCAL_CONFIG_PATH + 128]u8 = undefined;
        rows += writeWrapped(w, th.dim, th.reset, emptyText(picker, &text_buf), cols);
        return rows + footer(picker, w, th, !noneConfigured(picker), cols);
    }

    const window = @max(picker.page_rows, 1);
    const top = @min(picker.window_top, visible.len -| 1);
    const end = @min(top + window, visible.len);
    const sticky = if (picker.cursor == top) null else stickyHeading(visible, top);
    const first = if (sticky != null) top + 1 else top;
    const layout = Layout.of(picker, visible[first..end], cols);
    if (sticky) |heading| rows += drawSticky(picker, w, th, layout, heading, visible[top..end]);
    for (visible[first..end], first..) |row, index| {
        rows += drawRow(picker, w, th, layout, row, index == picker.cursor);
    }
    if (end < visible.len or top > 0) {
        // Only a list longer than its window gets this line: a long list
        // that does not say where the cursor is reads as the whole list. It
        // counts the rows the cursor can stop on; headings are not choices.
        var position: usize = 0;
        var total: usize = 0;
        for (visible, 0..) |row, index| {
            if (!row.focusable()) continue;
            total += 1;
            if (index <= picker.cursor) position = total;
        }
        line(w);
        w.print("  {s}[{d}/{d}]{s}{s}", .{
            th.dim,
            position,
            total,
            if (picker.stage == .list and picker.filter_len == 0) " · type to filter" else "",
            th.reset,
        }) catch {};
        newline(w);
        rows += 1;
    }
    if (picker.stage == .list) rows += controls(picker, w, th, cols);
    return rows + footer(picker, w, th, true, cols);
}

fn drawSticky(picker: *const Picker, w: *std.Io.Writer, th: Theme, layout: Layout, heading: Row, window: []const Row) u16 {
    const covered = window[0];
    if (covered != .model or window.len < 2 or window[1] != .route) return drawRow(picker, w, th, layout, heading, false);
    line(w);
    const offer = &picker.offers.items[heading.heading.offer_index];
    const name = if (picker.noteFor(offer.provider_id)) |note| note.name() else offer.provider_id.slice();
    const room = layout.cols -| 3;
    const shown = clip(name, room);
    const model = picker.offers.items[covered.model.offer_index].display_name;
    w.print("  {s}{s}{s}{s} · {s}{s}", .{ th.accent, shown, th.reset, th.dim, th.reset, clip(model, room -| textWidth(shown) -| 3) }) catch {};
    newline(w);
    return 1;
}

fn stickyHeading(visible: []const Row, top: usize) ?Row {
    if (top >= visible.len or visible[top] == .heading) return null;
    var index = top;
    while (index > 0) {
        index -= 1;
        if (visible[index] == .heading) return visible[index];
    }
    return null;
}

/// What an empty list says instead of rows, written into `buf` when it
/// names this install's `.env`.
fn emptyText(picker: *const Picker, buf: []u8) []const u8 {
    return switch (picker.status) {
        .loading => "loading models…",
        .failed => "model catalog unavailable — Esc to close",
        .empty => "no models configured",
        .ready, .stale => if (picker.filter_len > 0)
            (if (stillDownloading(picker)) |name|
                std.fmt.bufPrint(buf, "nothing matches yet — {s}'s models are still downloading", .{name}) catch
                    "nothing matches yet — models are still downloading"
            else
                "nothing matches this filter — Esc clears it")
        else
            // No provider has a credential (#488): where one comes from, as
            // the banner of a start with nothing configured says it, with
            // this install's `.env` by its path.
            std.fmt.bufPrint(buf, "no providers configured — /login, or configure {s}", .{
                if (picker.local_config_path_len > 0) picker.localConfigPath() else ".env",
            }) catch "no providers configured — /login, or configure .env",
    };
}

fn stillDownloading(picker: *const Picker) ?[]const u8 {
    const note = picker.shownListNote() orelse return null;
    return if (note.state == .downloading) note.name() else null;
}

/// The list is empty because no provider has a credential, not because of a
/// filter or the catalog's state (#488).
fn noneConfigured(picker: *const Picker) bool {
    switch (picker.status) {
        .ready, .stale => {},
        .loading, .empty, .failed => return false,
    }
    for (0..picker.offers.items.len) |index| {
        if (picker.isReady(index)) return false;
    }
    return true;
}

const list_title = "Model";
const filter_prefix = "  /";

pub const FilterCaret = struct { row: u16, col: u16 };

pub fn filterCaret(picker: *const Picker, cols: usize) ?FilterCaret {
    if (picker.stage != .list) return null;
    const col = 2 + list_title.len + filter_prefix.len + shownFilter(picker, cols).width();
    return .{ .row = 0, .col = @intCast(@min(col, cols -| 1)) };
}

const ShownFilter = struct {
    cut: bool,
    text: []const u8,

    fn width(self: ShownFilter) usize {
        return @intFromBool(self.cut) + textWidth(self.text);
    }
};

fn shownFilter(picker: *const Picker, cols: usize) ShownFilter {
    const before = 2 + list_title.len + filter_prefix.len + textWidth(statusText(picker));
    const room = (cols -| 1) -| before;
    const filter = picker.filter();
    if (textWidth(filter) <= room) return .{ .cut = false, .text = filter };
    if (room == 0) return .{ .cut = false, .text = "" };
    return .{ .cut = true, .text = clipStart(filter, room - 1) };
}

fn statusText(picker: *const Picker) []const u8 {
    return switch (picker.status) {
        // A stale or failed list must say so on the line the user is reading,
        // not only in a log: committing to a route that no longer exists is
        // the failure this warning prevents.
        .stale => " (stale — refreshing)",
        .failed => " (catalog unavailable)",
        .loading => " (loading)",
        else => "",
    };
}

fn header(picker: *const Picker, w: *std.Io.Writer, th: Theme, cols: usize) u16 {
    line(w);
    const title = switch (picker.stage) {
        .list => list_title,
        // By pointer: the slug's bytes are inline, and a copy captured by
        // value would be gone before `title` is printed.
        .setup => if (picker.setup) |*setup| setup.provider.slice() else "Provider",
    };
    w.print("  {s}{s}{s}", .{ th.accent, title, th.reset }) catch {};
    var used: usize = 2 + title.len;
    if (picker.stage == .setup) if (picker.setup) |setup| {
        const state = if (setup.sign_in) "not signed in" else "not configured";
        w.print(" {s}{s}{s}", .{ th.dim, state, th.reset }) catch {};
        used += 1 + state.len;
    };
    if (picker.filter_len > 0 and picker.stage != .setup) {
        const shown = shownFilter(picker, cols);
        w.print("{s}{s}{s}{s}{s}{s}", .{ filter_prefix[0..2], th.dim, filter_prefix[2..], if (shown.cut) "…" else "", shown.text, th.reset }) catch {};
        used += filter_prefix.len + shown.width();
    }
    const status = clip(statusText(picker), (cols -| 1) -| used);
    if (status.len > 0) {
        const color = switch (picker.status) {
            .stale => th.warn,
            .failed => th.danger,
            else => th.dim,
        };
        w.print("{s}{s}{s}", .{ color, status, th.reset }) catch {};
        used += status.len;
    }
    if (picker.stage == .list) writeScopes(w, th, picker.scope, cols, used);
    newline(w);
    var count: u16 = 1;
    if (picker.stage == .list) count += listNote(picker, w, th, cols);
    if (picker.notice_len > 0) count += writeWrapped(w, th.warn, th.reset, picker.notice(), cols);
    return count;
}

fn listNote(picker: *const Picker, w: *std.Io.Writer, th: Theme, cols: usize) u16 {
    const note = picker.shownListNote() orelse return 0;
    var text_buf: [256]u8 = undefined;
    return switch (note.state) {
        .downloading => writeWrapped(w, th.dim, th.reset, downloadingText(note, &text_buf), cols),
        .failed => writeWrapped(w, th.warn, th.reset, failedText(note, &text_buf), cols),
    };
}

fn downloadingText(note: *const picker_mod.ListNote, buf: []u8) []const u8 {
    var out: std.Io.Writer = .fixed(buf);
    out.print("Downloading the models your {s} account can use…", .{note.name()}) catch {};
    writeSize(&out, note.state.downloading);
    return out.buffered();
}

fn failedText(note: *const picker_mod.ListNote, buf: []u8) []const u8 {
    var out: std.Io.Writer = .fixed(buf);
    const failure = note.state.failed;
    if (failure == .refused) {
        out.print("{s} refused the key · /login {s}", .{ note.name(), note.provider.slice() }) catch {};
        return out.buffered();
    }
    out.print("{s}'s model list did not download ({s}) · ctrl+r retries", .{ note.name(), failureText(failure) }) catch {};
    return out.buffered();
}

fn failureText(failure: picker_mod.ListNote.Failure) []const u8 {
    return switch (failure) {
        .connection => "no connection",
        .interrupted => "answer cut off",
        .refused => "key refused",
        .busy => "rate limited",
        .server_error => "server error",
        .not_a_list => "not a model list",
        .too_large => "list too large",
        .stalled => "no data for 60 s",
        .other => "unexpected error",
    };
}

fn writeSize(w: *std.Io.Writer, bytes: u64) void {
    if (bytes == 0) return;
    const mib: u64 = 1024 * 1024;
    if (bytes < mib) {
        w.print(" {d} KB", .{@max(bytes / 1024, 1)}) catch {};
        return;
    }
    const tenths = bytes * 10 / mib;
    w.print(" {d}.{d} MB", .{ tenths / 10, tenths % 10 }) catch {};
}

/// The three scopes, the one Enter applies to bracketed: a commit that
/// silently outlived the session would be a surprise the user cannot undo
/// from here, so the choice is on screen, not only under a key. Right-aligned
/// when the row is wide enough; just the one in use when it is not.
fn writeScopes(w: *std.Io.Writer, th: Theme, scope: Scope, cols: usize, used: usize) void {
    const order = [_]Scope{ .session, .global, .once };
    var full: usize = "apply to".len + "   tab".len + 2;
    for (order) |candidate| full += 2 + scopeLabel(candidate).len;
    const room = cols -| 1;
    if (used + 2 + full <= room) {
        writeSpaces(w, room - used - full);
        w.print("{s}apply to{s}", .{ th.dim, th.reset }) catch {};
        for (order) |candidate| {
            if (candidate == scope) {
                w.print("  {s}[{s}]{s}", .{ th.accent, scopeLabel(candidate), th.reset }) catch {};
            } else {
                w.print("  {s}{s}{s}", .{ th.dim, scopeLabel(candidate), th.reset }) catch {};
            }
        }
        w.print("{s}   tab{s}", .{ th.dim, th.reset }) catch {};
        return;
    }
    const short = 2 + scopeLabel(scope).len + " · tab".len;
    if (used + 2 + short > room) return;
    writeSpaces(w, room - used - short);
    w.print("{s}[{s}]{s}{s} · tab{s}", .{ th.accent, scopeLabel(scope), th.reset, th.dim, th.reset }) catch {};
}

fn scopeLabel(scope: Scope) []const u8 {
    return switch (scope) {
        .session => "this session",
        .global => "from now on",
        .once => "this turn",
    };
}

/// Column widths for the rows in view.
const Layout = struct {
    cols: usize,
    name_width: usize,
    /// Some model in view has a price and the row has room for it.
    priced: bool,
    /// The channel column of the route rows: the longest channel in view and
    /// two spaces, so `global-anthropic` does not run into its protocol.
    channel_width: usize,

    fn of(picker: *const Picker, rows: []const Row, cols: usize) Layout {
        var longest: usize = 12;
        var priced = false;
        var channel: usize = 0;
        for (rows) |row| switch (row) {
            .model => |group| {
                const offer = picker.offers.items[group.offer_index];
                longest = @max(longest, textWidth(offer.display_name));
                if (offer.quote.priced() != null) priced = true;
            },
            .route => |route| channel = @max(channel, textWidth(picker.offers.items[route.offer_index].channel_id.slice())),
            else => {},
        };
        const shows_price = priced and cols >= 100;
        var after: usize = 0;
        for (rows) |row| if (row == .model) {
            after = @max(after, afterName(picker, row.model, shows_price));
        };
        const room = (cols -| 1) -| (5 + after);
        return .{
            .cols = cols,
            .name_width = @min(longest + 2, room),
            .priced = shows_price,
            .channel_width = @min(channel, 24) + 2,
        };
    }
};

fn afterName(picker: *const Picker, group: picker_mod.Group, priced: bool) usize {
    var width: usize = 6;
    if (priced) {
        var price_buf: [96]u8 = undefined;
        var price: std.Io.Writer = .fixed(&price_buf);
        writePrice(&price, picker.offers.items[group.offer_index].quote);
        width += textWidth(price.buffered());
    }
    if (group.offer_count > 1) width += std.fmt.count("   {d} routes", .{group.offer_count});
    return width;
}

const marker_width = 5;
const route_indent = marker_width + 4;

fn drawRow(picker: *const Picker, w: *std.Io.Writer, th: Theme, layout: Layout, row: Row, selected: bool) u16 {
    line(w);
    switch (row) {
        .heading => |heading| {
            const offer = &picker.offers.items[heading.offer_index];
            const note = picker.noteFor(offer.provider_id);
            const name = if (note) |found| found.name() else offer.provider_id.slice();
            const room = layout.cols -| 3;
            const shown = clip(name, room);
            w.print("  {s}{s}{s}", .{ th.accent, shown, th.reset }) catch {};
            // Who bills it, and where its key comes from: switching between
            // groups moves the bill (target state section ten, point 2).
            var tail_buf: [256]u8 = undefined;
            var tail: std.Io.Writer = .fixed(&tail_buf);
            if (note) |found| if (picker_mod.originText(found.*)) |origin| tail.print(" · {s}", .{origin}) catch {};
            tail.print(" · billed to your {s} account", .{name}) catch {};
            w.print("{s}{s}{s}", .{ th.dim, clip(tail.buffered(), room -| textWidth(shown)), th.reset }) catch {};
        },
        .model => |group| {
            const offer = picker.offers.items[group.offer_index];
            paint(w, th, selected, group.is_current);
            writePadded(w, clip(offer.display_name, layout.name_width -| 1), layout.name_width);
            w.print("{s}{s}", .{ th.reset, th.dim }) catch {};
            writeWindow(w, offer.limits);
            if (layout.priced) writePrice(w, offer.quote);
            if (group.offer_count > 1) w.print("   {d} routes", .{group.offer_count}) catch {};
            w.print("{s}", .{th.reset}) catch {};
        },
        .route => |route| {
            const offer = picker.offers.items[route.offer_index];
            paint(w, th, selected, route.is_current);
            w.print("{s}{s}  {s} ", .{ th.reset, th.dim, if (route.last) "└" else "├" }) catch {};
            const room = (layout.cols -| 1) -| route_indent;
            const channel_width = @min(layout.channel_width, room);
            var channel_buf: [64]u8 = undefined;
            writePadded(w, clipMarked(&channel_buf, offer.channel_id.slice(), channel_width -| 2), channel_width);
            var tail_buf: [512]u8 = undefined;
            w.print("{s}{s}", .{ routeTail(&tail_buf, offer, route.preferred, room -| channel_width), th.reset }) catch {};
        },
        .more => |more| {
            paint(w, th, selected, false);
            var tail_buf: [64]u8 = undefined;
            const tail = std.fmt.bufPrint(&tail_buf, " · {d} more · enter to {s}", .{ more.hidden, if (more.open) "hide" else "show" }) catch "";
            const room = (layout.cols -| 1) -| marker_width;
            const label = clip("All models", room);
            w.print("{s}{s}{s}{s}{s}", .{ label, th.reset, th.dim, clip(tail, room -| textWidth(label)), th.reset }) catch {};
        },
        .vendor => |vendor| {
            const name = vendorName(picker.offers.items[vendor.offer_index]);
            w.print("    {s}{s}{s}", .{ th.dim, clip(name, layout.cols -| 5), th.reset }) catch {};
        },
    }
    newline(w);
    return 1;
}

const RouteDetail = struct { protocol: bool, region: bool, plan: bool };

fn routeTail(buf: []u8, offer: picker_mod.OfferSummary, preferred: bool, width: usize) []const u8 {
    const details = [_]RouteDetail{
        .{ .protocol = true, .region = true, .plan = true },
        .{ .protocol = true, .region = true, .plan = false },
        .{ .protocol = true, .region = false, .plan = false },
        .{ .protocol = false, .region = false, .plan = false },
    };
    const half = buf.len / 2;
    var text: []const u8 = "";
    for (details) |detail| {
        if (!detail.protocol and offer.credential_ref == null) break;
        text = writeRouteTail(buf[0..half], offer, preferred, detail);
        if (textWidth(text) <= width) return text;
    }
    return clipMarked(buf[half..], text, width);
}

fn writeRouteTail(buf: []u8, offer: picker_mod.OfferSummary, preferred: bool, detail: RouteDetail) []const u8 {
    var out: std.Io.Writer = .fixed(buf);
    var gap: []const u8 = "";
    if (detail.protocol) {
        out.writeAll(protocolName(offer.protocol)) catch {};
        gap = " · ";
    }
    if (detail.region) if (offer.region) |region| {
        out.print("{s}{s}", .{ gap, region }) catch {};
        gap = " · ";
    };
    if (detail.plan) if (offer.plan) |plan| {
        out.print("{s}{s}", .{ gap, plan }) catch {};
        gap = " · ";
    };
    // The credential is part of the route identity, so two accounts on
    // one endpoint are two rows and the row has to say which is which.
    if (offer.credential_ref) |ref| out.print("{s}account {s}", .{ gap, ref.slice() }) catch {};
    if (preferred) out.writeAll("   preferred") catch {};
    return out.buffered();
}

fn vendorName(offer: picker_mod.OfferSummary) []const u8 {
    if (std.mem.indexOf(u8, offer.display_name, ": ")) |at| return offer.display_name[0..at];
    const vendor = picker_mod.vendorOf(picker_mod.canonicalKey(offer));
    return if (vendor.len > 0) vendor else "Other";
}

/// The controls of the focused route, a line each: the vocabulary after
/// "default" (unset, the provider's own; not drawn for a control that
/// declares its default, which is then one of the values), the value it
/// would commit bracketed, and the value wanted when this route shows the
/// nearest one it has instead. ←/→ change the first.
fn controls(picker: *const Picker, w: *std.Io.Writer, th: Theme, cols: usize) u16 {
    const offer = picker.focusedOffer() orelse return 0;
    if (offer.controls.len == 0) {
        const no_level = "Reasoning effort   — this model takes no level to choose";
        if (2 + textWidth(no_level) >= cols) return writeWrapped(w, th.dim, th.reset, no_level, cols);
        line(w);
        w.print("  {s}{s}{s}", .{ th.dim, no_level, th.reset }) catch {};
        newline(w);
        return 1;
    }
    const first = picker_mod.firstEnumeration(offer.controls);
    var count: u16 = 0;
    for (offer.controls) |spec| {
        line(w);
        w.print("  {s}{s}{s} ", .{ th.primary, spec.label, th.reset }) catch {};
        if (spec.kind != .enumeration or spec.allowed_values.len == 0) {
            w.print("  {s}(not settable here){s}", .{ th.dim, th.reset }) catch {};
            newline(w);
            count += 1;
            continue;
        }
        // The choices, and what is said of them, go on under the first
        // choice where the terminal is too narrow for one row (seven levels
        // and a note do not fit 80 columns). The rows are counted: a row the
        // terminal wrapped on its own would move everything drawn below it.
        const indent = 3 + textWidth(spec.label);
        var row: ChoiceRow = .{ .w = w, .limit = cols -| 1, .indent = indent, .at = indent };
        const shown = picker.effectiveValue(spec);
        if (picker_mod.showsDefaultOption(offer.*, spec)) row.choice(th, "default", shown == null);
        for (spec.allowed_values) |candidate| {
            row.choice(th, candidate, if (shown) |value| std.mem.eql(u8, value, candidate) else false);
        }
        if (picker.wantedInstead(spec)) |wanted| row.note(th, "(nearest to ", wanted, ")");
        if (first) |walked| if (std.mem.eql(u8, walked.id, spec.id)) row.note(th, "←/→", "", "");
        if (spec.cost_latency_warning) |note| row.note(th, note, "", "");
        newline(w);
        count += 1 + row.more;
    }
    return count;
}

/// One control's choices on as many rows as the width needs, every row past
/// the first indented under the first choice. `limit` is the widest a row
/// may be (the width less one: a row that reaches the last column is wrapped
/// by some terminals).
const ChoiceRow = struct {
    w: *std.Io.Writer,
    limit: usize,
    indent: usize,
    /// Columns written on the current row.
    at: usize,
    /// Nothing written on the current row yet.
    fresh: bool = true,
    /// Rows written after the first.
    more: u16 = 0,

    /// Room for `width` more columns: a new row when this one would
    /// overflow, indented under the first choice, or at the margin when
    /// that leaves too little room. A row that holds nothing yet takes the
    /// item even when it is too wide (it would only leave empty rows).
    fn room(self: *ChoiceRow, width: usize) bool {
        defer self.fresh = false;
        if (self.at + width <= self.limit or self.fresh) return false;
        newline(self.w);
        line(self.w);
        const margin: usize = if (self.indent + width <= self.limit) self.indent else 2;
        writeSpaces(self.w, margin);
        self.at = margin;
        self.more += 1;
        return true;
    }

    fn choice(self: *ChoiceRow, th: Theme, text: []const u8, chosen: bool) void {
        // " [x]" and "  x " are both three columns more than the word.
        const width = textWidth(text) + 3;
        _ = self.room(width);
        writeChoice(self.w, th, text, chosen);
        self.at += width;
    }

    fn note(self: *ChoiceRow, th: Theme, before: []const u8, text: []const u8, after: []const u8) void {
        var whole_buf: [256]u8 = undefined;
        const whole = std.fmt.bufPrint(&whole_buf, "{s}{s}{s}", .{ before, text, after }) catch text;
        var words = std.mem.tokenizeScalar(u8, whole, ' ');
        var first = true;
        while (words.next()) |word| {
            const wrapped = self.room(2 + textWidth(word));
            const gap: usize = if (first or wrapped) 2 else 1;
            const shown = clip(word, self.limit -| (self.at + gap));
            writeSpaces(self.w, gap);
            self.w.print("{s}{s}{s}", .{ th.dim, shown, th.reset }) catch {};
            self.at += gap + textWidth(shown);
            first = false;
        }
    }
};

fn writeChoice(w: *std.Io.Writer, th: Theme, text: []const u8, chosen: bool) void {
    if (chosen) {
        w.print(" {s}[{s}]{s}", .{ th.accent, text, th.reset }) catch {};
    } else {
        w.print("  {s}{s}{s} ", .{ th.dim, text, th.reset }) catch {};
    }
}

/// The keys, then the next-turn rule. A list no provider is configured for
/// has nothing to apply, and names only the ways out (#488).
fn footer(picker: *const Picker, w: *std.Io.Writer, th: Theme, applies: bool, cols: usize) u16 {
    var keys_buf: [5][]const u8 = undefined;
    var keys: usize = 0;
    if (applies) {
        const reasoning = if (picker.focusedOffer()) |offer| picker_mod.firstEnumeration(offer.controls) != null else false;
        const shown = [_]struct { []const u8, bool }{
            .{ "enter apply", true },
            .{ "←/→ reasoning", reasoning },
            .{ "tab scope", true },
            .{ "type to filter", picker.filter_len == 0 },
        };
        for (shown) |key| if (key[1]) {
            keys_buf[keys] = key[0];
            keys += 1;
        };
    }
    keys_buf[keys] = if (picker.filter_len > 0) "esc clear filter" else "esc cancel";
    keys += 1;
    const rows = writeKeys(w, th, keys_buf[0..keys], cols);
    return rows + writeWrapped(w, th.dim, th.reset, "a change during a reply takes effect on the next turn", cols);
}

fn writeKeys(w: *std.Io.Writer, th: Theme, keys: []const []const u8, cols: usize) u16 {
    const limit = cols -| 1;
    line(w);
    w.print("  {s}", .{th.dim}) catch {};
    var at: usize = 2;
    var rows: u16 = 1;
    for (keys, 0..) |key, index| {
        const width = textWidth(key);
        if (index > 0 and at + 3 + width <= limit) {
            w.writeAll(" · ") catch {};
            at += 3;
        } else if (index > 0) {
            w.print("{s}", .{th.reset}) catch {};
            newline(w);
            line(w);
            w.print("  {s}· ", .{th.dim}) catch {};
            at = 4;
            rows += 1;
        }
        w.writeAll(key) catch {};
        at += width;
    }
    w.print("{s}", .{th.reset}) catch {};
    newline(w);
    return rows;
}

/// The command that signs in to `setup`'s provider: `/login` alone for
/// Metask, whose sign-in it is; `/login <id>` for a provider that signs in
/// on its own site (OpenRouter).
fn writeSignIn(w: *std.Io.Writer, setup: *const picker_mod.Setup) void {
    if (setup.provider.eqlText("metask")) {
        w.writeAll("/login") catch {};
    } else {
        w.print("/login {s}", .{setup.provider.slice()}) catch {};
    }
}

/// Where the provider of a route a commit found no credential for gets one,
/// in place of the list (#483, #488): the variable, this install's `.env`
/// and the guide; for a provider one signs in to (Metask, OpenRouter), its
/// `/login` first. Nothing to choose and nothing to type, so the only keys
/// named are the ones that leave.
fn setupBody(picker: *const Picker, w: *std.Io.Writer, th: Theme, cols: usize) u16 {
    var rows: u16 = 0;
    if (picker.setup) |setup| {
        const path = if (picker.local_config_path_len > 0) picker.localConfigPath() else ".env";
        var text_buf: [picker_mod.MAX_LOCAL_CONFIG_PATH + 512]u8 = undefined;
        var text: std.Io.Writer = .fixed(&text_buf);
        if (setup.sign_in) {
            text.writeAll("Sign in: ") catch {};
            writeSignIn(&text, &setup);
            text.writeAll("\n") catch {};
        }
        if (setup.variable) |variable| {
            text.print("{s}et {s} in {s}, then restart\n", .{ if (setup.sign_in) "Or s" else "S", variable, path }) catch {};
        }
        if (picker.guide_url.len > 0) text.print("How to: {s}\n", .{picker.guide_url}) catch {};
        const body = std.mem.trimEnd(u8, text.buffered(), "\n");
        if (body.len > 0) rows += writeWrapped(w, th.primary, th.reset, body, cols);
    }
    line(w);
    w.print("  {s}esc back · q close{s}", .{ th.dim, th.reset }) catch {};
    newline(w);
    return rows + 1;
}

/// `text` in `color`, indented two columns: a row per line, each line broken
/// at spaces to fit `cols`, and a word longer than a row (a path, a URL)
/// broken where the row ends. Returns the rows written. No row reaches the
/// last column, so an autowrapping terminal never adds a row the region does
/// not count (a notice naming a variable, a path and a link is longer than
/// any terminal is wide, #483).
fn writeWrapped(w: *std.Io.Writer, color: []const u8, reset: []const u8, text: []const u8, cols: usize) u16 {
    const width = @max(cols -| 3, 8);
    var rows: u16 = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |text_line| {
        line(w);
        w.print("  {s}", .{color}) catch {};
        var used: usize = 0;
        var words = std.mem.tokenizeScalar(u8, text_line, ' ');
        while (words.next()) |whole| {
            var word = whole;
            if (used > 0 and used + 1 + word.len > width) {
                w.print("{s}", .{reset}) catch {};
                newline(w);
                rows += 1;
                line(w);
                w.print("  {s}", .{color}) catch {};
                used = 0;
            }
            if (used > 0) {
                w.writeAll(" ") catch {};
                used += 1;
            }
            while (used + word.len > width) {
                const take = utf8Prefix(word, width - used);
                w.writeAll(word[0..take]) catch {};
                word = word[take..];
                w.print("{s}", .{reset}) catch {};
                newline(w);
                rows += 1;
                line(w);
                w.print("  {s}", .{color}) catch {};
                used = 0;
            }
            w.writeAll(word) catch {};
            used += word.len;
        }
        w.print("{s}", .{reset}) catch {};
        newline(w);
        rows += 1;
    }
    return rows;
}

/// The longest prefix of `bytes` of at most `limit` bytes that ends on a
/// character boundary, and never empty: a row too narrow for the first
/// character still takes it rather than looping.
fn utf8Prefix(bytes: []const u8, limit: usize) usize {
    var end = @min(limit, bytes.len);
    while (end > 0 and end < bytes.len and bytes[end] & 0xC0 == 0x80) end -= 1;
    if (end > 0) return end;
    const first = std.unicode.utf8ByteSequenceLength(bytes[0]) catch 1;
    return @min(@as(usize, first), bytes.len);
}

/// `text` cut to at most `width` terminal columns, at a character boundary.
fn clip(text: []const u8, width: usize) []const u8 {
    var columns: usize = 0;
    var index: usize = 0;
    while (index < text.len) {
        const step = std.unicode.utf8ByteSequenceLength(text[index]) catch 1;
        const next = @min(index + step, text.len);
        const cell = term.displayWidth(text[index..next]);
        if (columns + cell > width) return text[0..index];
        columns += cell;
        index = next;
    }
    return text;
}

fn clipMarked(buf: []u8, text: []const u8, width: usize) []const u8 {
    if (textWidth(text) <= width) return text;
    if (width == 0) return "";
    const head = clip(text, width - 1);
    return std.fmt.bufPrint(buf, "{s}…", .{head}) catch head;
}

fn clipStart(text: []const u8, width: usize) []const u8 {
    var start = text.len;
    var columns: usize = 0;
    while (start > 0) {
        var previous = start - 1;
        while (previous > 0 and text[previous] & 0xC0 == 0x80) previous -= 1;
        const cell = term.displayWidth(text[previous..start]);
        if (columns + cell > width) break;
        columns += cell;
        start = previous;
    }
    return text[start..];
}

fn textWidth(text: []const u8) usize {
    return term.displayWidth(text);
}

fn writePadded(w: *std.Io.Writer, text: []const u8, width: usize) void {
    w.writeAll(text) catch {};
    writeSpaces(w, width -| textWidth(text));
}

fn writeSpaces(w: *std.Io.Writer, count: usize) void {
    for (0..count) |_| w.writeByte(' ') catch {};
}

fn paint(w: *std.Io.Writer, th: Theme, selected: bool, current: bool) void {
    const color = if (selected) th.accent else if (current) th.success else th.primary;
    w.print("  {s}{s}{s} ", .{
        color,
        if (selected) ">" else " ",
        if (current) "*" else " ",
    }) catch {};
}

/// The context window, right-aligned in six columns: `200K`, `1M`. Unknown
/// is printed, not omitted: a blank reads as "no limit", and admission
/// actually fails closed here.
fn writeWindow(w: *std.Io.Writer, limits: @FieldType(picker_mod.OfferSummary, "limits")) void {
    var text_buf: [16]u8 = undefined;
    const text = if (limits.context_window) |window| compactTokens(&text_buf, window) else "?";
    writeSpaces(w, 6 -| text.len);
    w.writeAll(text) catch {};
}

/// Tokens as a window is read: `200K`, `1M` (1,048,576 too), `1.1M`.
fn compactTokens(buf: []u8, tokens: u64) []const u8 {
    if (tokens >= 1_000_000) {
        const tenths = (tokens + 50_000) / 100_000;
        if (tenths % 10 == 0) return std.fmt.bufPrint(buf, "{d}M", .{tenths / 10}) catch "?";
        return std.fmt.bufPrint(buf, "{d}.{d}M", .{ tenths / 10, tenths % 10 }) catch "?";
    }
    if (tokens >= 1_000) return std.fmt.bufPrint(buf, "{d}K", .{(tokens + 500) / 1_000}) catch "?";
    return std.fmt.bufPrint(buf, "{d}", .{tokens}) catch "?";
}

test "a window reads as people say it" {
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("1M", compactTokens(&buf, 1_048_576));
    try testing.expectEqualStrings("1.1M", compactTokens(&buf, 1_050_000));
    try testing.expectEqualStrings("200K", compactTokens(&buf, 200_000));
    try testing.expectEqualStrings("128K", compactTokens(&buf, 128_000));
    try testing.expectEqualStrings("512", compactTokens(&buf, 512));
}

/// The price per million (or per the billing unit), when the catalog says;
/// nothing when it does not.
fn writePrice(w: *std.Io.Writer, quote: Quote) void {
    const priced = quote.priced() orelse return;
    const input = priced.input_price_micros orelse return;
    const output = priced.output_price_micros orelse return;
    w.print("   {s} {d}.{d:0>2}/{d}.{d:0>2} per {s}", .{
        priced.currency.slice(),
        input / 1_000_000,
        (input % 1_000_000) / 10_000,
        output / 1_000_000,
        (output % 1_000_000) / 10_000,
        unitText(priced.billing_unit),
    }) catch {};
    if (priced.estimated) w.writeAll(" est") catch {};
}

fn unitText(unit: @FieldType(@FieldType(Quote, "known"), "billing_unit")) []const u8 {
    return switch (unit) {
        .per_million_tokens => "1M",
        .per_thousand_tokens => "1K",
        .per_token => "token",
        .per_request => "request",
        .provider_defined => "unit",
    };
}

/// The wire a route speaks, in words.
fn protocolName(protocol: []const u8) []const u8 {
    if (std.mem.eql(u8, protocol, "anthropic_messages")) return "Anthropic Messages API";
    if (std.mem.eql(u8, protocol, "openai_chat")) return "OpenAI Chat API";
    if (std.mem.eql(u8, protocol, "openai_responses")) return "OpenAI Responses API";
    if (std.mem.eql(u8, protocol, "gemini_generate")) return "Gemini API";
    return protocol;
}

fn line(w: *std.Io.Writer) void {
    w.writeAll(ansi.clear.line) catch {};
}

fn newline(w: *std.Io.Writer) void {
    w.writeAll("\r\n") catch {};
}

/// How the host's line after a commit says the scope: "switched to glm-5.3
/// for this session".
pub fn scopePhrase(scope: Scope) []const u8 {
    return switch (scope) {
        .session => "for this session",
        .global => "from now on",
        .once => "for this turn",
    };
}

// ── tests ────────────────────────────────────────────────────────────────────

const testing = std.testing;
const ControlSpec = std.meta.Child(@FieldType(picker_mod.OfferSummary, "controls"));
const ControlText = @FieldType(@typeInfo(@FieldType(ControlSpec, "default_value")).optional.child, "text");
const Currency = @FieldType(@FieldType(Quote, "known"), "currency");

fn offerOf(provider: []const u8, channel: []const u8, model: []const u8, protocol: []const u8) picker_mod.OfferSummary {
    const provider_id = picker_mod.Slug.parse(provider) catch unreachable;
    const channel_id = picker_mod.Slug.parse(channel) catch unreachable;
    return .{
        .offer_id = picker_mod.OfferId.derive(.{
            .provider_id = provider_id,
            .channel_id = channel_id,
            .protocol = protocol,
            .endpoint_url = "https://example.invalid",
            .request_model_id = model,
        }),
        .provider_id = provider_id,
        .channel_id = channel_id,
        .display_name = model,
        .request_model_id = model,
        .canonical_model_id = null,
        .upstream_model_id = null,
        .protocol = protocol,
        .endpoint_ref = "https://example.invalid",
        .credential_ref = null,
        .region = null,
        .plan = null,
        .limits = .{ .context_window = 200_000 },
        .capabilities = .{},
        .quote = .unknown,
        .health = .{},
        .availability = .available,
        .controls = &.{},
        .offer_revision = 1,
    };
}

fn seed(picker: *Picker, offers: []const picker_mod.OfferSummary, current: ?picker_mod.OfferId) !void {
    try picker.adopt(.{
        .meta = .{ .config_revision = .initial, .catalog_revision = .initial },
        .offers = offers,
        .total = offers.len,
        .truncated = false,
    }, current);
    picker.restart();
}

fn drawAt(picker: *const Picker, buffer: []u8, cols: usize) []const u8 {
    var writer = std.Io.Writer.fixed(buffer);
    _ = render(picker, &writer, theme_mod.dark, cols);
    return writer.buffered();
}

/// The rendered rows with the escape sequences taken out.
fn visibleRows(arena: std.mem.Allocator, text: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var rows = std.mem.splitSequence(u8, text, "\r\n");
    while (rows.next()) |raw| {
        var plain: std.ArrayList(u8) = .empty;
        var index: usize = 0;
        while (index < raw.len) {
            if (raw[index] == 0x1b and index + 1 < raw.len and raw[index + 1] == '[') {
                index += 2;
                while (index < raw.len and (raw[index] < 0x40 or raw[index] > 0x7e)) index += 1;
                index += 1;
                continue;
            }
            try plain.append(arena, raw[index]);
            index += 1;
        }
        try out.append(arena, plain.items);
    }
    // The last "\r\n" ends the last row; nothing follows it.
    if (out.items.len > 0 and out.items[out.items.len - 1].len == 0) _ = out.pop();
    return out.items;
}

fn screen(arena: std.mem.Allocator, picker: *const Picker, cols: usize) ![]const u8 {
    const buffer = try arena.alloc(u8, 32 * 1024);
    const rows = try visibleRows(arena, drawAt(picker, buffer, cols));
    return std.mem.join(arena, "\n", rows);
}

const REASONING = [_]ControlSpec{.{
    .id = "reasoning_effort",
    .label = "Reasoning effort",
    .kind = .enumeration,
    .allowed_values = &.{ "low", "medium", "high", "max" },
}};

/// Every level a reasoning control may name.
const ALL_LEVELS = [_]ControlSpec{.{
    .id = "reasoning_effort",
    .label = "Reasoning effort",
    .kind = .enumeration,
    .allowed_values = &.{ "none", "minimal", "low", "medium", "high", "xhigh", "max" },
}};

const NOTED_LEVELS = [_]ControlSpec{.{
    .id = "reasoning_effort",
    .label = "Reasoning effort",
    .kind = .enumeration,
    .allowed_values = &.{ "low", "medium", "high", "xhigh" },
    .cost_latency_warning = "xhigh uses more of the plan and answers slower",
}};

const NOTED_SEVEN_LEVELS = [_]ControlSpec{.{
    .id = "reasoning_effort",
    .label = "Reasoning effort",
    .kind = .enumeration,
    .allowed_values = &.{ "none", "minimal", "low", "medium", "high", "xhigh", "max" },
    .cost_latency_warning = "xhigh and max cost more and answer slower",
}};

test "a heading per provider says where its key comes from and who bills it; a row per model shows its window and routes" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var picker = Picker.init(testing.allocator);
    defer picker.deinit();
    var big = offerOf("deepseek", "default", "DeepSeek V4 Pro", "openai_chat");
    big.limits = .{ .context_window = 1_048_576 };
    var other = offerOf("deepseek", "anthropic", "DeepSeek V4 Pro", "anthropic_messages");
    other.limits = big.limits;
    const offers = [_]picker_mod.OfferSummary{ offerOf("metask", "default", "glm-5.3-flash", "anthropic_messages"), big, other };
    try seed(&picker, &offers, offers[0].offer_id);
    const notes = [_]picker_mod.ProviderNote{
        picker_mod.ProviderNote.init(picker_mod.Slug.lit("metask"), "Metask", .signed_in),
        picker_mod.ProviderNote.init(picker_mod.Slug.lit("deepseek"), "DeepSeek", .local_config),
    };
    try picker.setReadiness(&.{ true, true, true }, &notes);
    const text = try screen(arena, &picker, 120);
    try testing.expect(std.mem.indexOf(u8, text, "Metask · signed in · billed to your Metask account") != null);
    try testing.expect(std.mem.indexOf(u8, text, "DeepSeek · key from .env · billed to your DeepSeek account") != null);
    try testing.expect(std.mem.indexOf(u8, text, ">* glm-5.3-flash") != null);
    try testing.expect(std.mem.indexOf(u8, text, "200K") != null);
    try testing.expect(std.mem.indexOf(u8, text, "DeepSeek V4 Pro") != null);
    try testing.expect(std.mem.indexOf(u8, text, "1M   2 routes") != null);
    // No protocol names or unknowns on the default screen.
    try testing.expect(std.mem.indexOf(u8, text, "openai_chat") == null);
    try testing.expect(std.mem.indexOf(u8, text, "price=?") == null);
    try testing.expect(std.mem.indexOf(u8, text, "health=?") == null);
}

test "a channel longer than the column does not run into its protocol" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var picker = Picker.init(testing.allocator);
    defer picker.deinit();
    const offers = [_]picker_mod.OfferSummary{
        offerOf("kimi", "cn-openai", "kimi-k3.1-pro", "openai_chat"),
        offerOf("kimi", "global-anthropic", "kimi-k3.1-pro", "anthropic_messages"),
    };
    try seed(&picker, &offers, null);
    const text = try screen(arena, &picker, 120);
    try testing.expect(std.mem.indexOf(u8, text, "└ global-anthropic  Anthropic Messages API") != null);
    try testing.expect(std.mem.indexOf(u8, text, "├ cn-openai         OpenAI Chat API") != null);
}

test "the routes of the model under the cursor are listed under it, in words, the preferred one marked" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var picker = Picker.init(testing.allocator);
    defer picker.deinit();
    const offers = [_]picker_mod.OfferSummary{
        offerOf("deepseek", "default", "deepseek-v4-pro", "openai_chat"),
        offerOf("deepseek", "anthropic", "deepseek-v4-pro", "anthropic_messages"),
    };
    try seed(&picker, &offers, null);
    const text = try screen(arena, &picker, 120);
    // The channel column is as wide as the longest channel in view, and two.
    try testing.expect(std.mem.indexOf(u8, text, "├ default    OpenAI Chat API   preferred") != null);
    try testing.expect(std.mem.indexOf(u8, text, "└ anthropic  Anthropic Messages API") != null);
}

test "unknown limits render as unknown, never as absent" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var picker = Picker.init(testing.allocator);
    defer picker.deinit();
    var offer = offerOf("metask", "default", "mystery", "anthropic_messages");
    offer.limits = .{};
    const offers = [_]picker_mod.OfferSummary{offer};
    try seed(&picker, &offers, null);
    const text = try screen(arena, &picker, 120);
    try testing.expect(std.mem.indexOf(u8, text, "mystery") != null);
    try testing.expect(std.mem.indexOf(u8, text, "     ?") != null);
}

test "the header names the three scopes, the one Enter applies to bracketed; the footer the keys and the next-turn rule" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var picker = Picker.init(testing.allocator);
    defer picker.deinit();
    var offer = offerOf("metask", "default", "glm-5.3", "anthropic_messages");
    offer.controls = &REASONING;
    const offers = [_]picker_mod.OfferSummary{offer};
    try seed(&picker, &offers, null);
    var text = try screen(arena, &picker, 120);
    try testing.expect(std.mem.indexOf(u8, text, "apply to  [this session]  from now on  this turn   tab") != null);
    try testing.expect(std.mem.indexOf(u8, text, "enter apply · ←/→ reasoning · tab scope · type to filter · esc cancel") != null);
    try testing.expect(std.mem.indexOf(u8, text, "a change during a reply takes effect on the next turn") != null);
    _ = picker.onKey(.cycle_scope);
    text = try screen(arena, &picker, 120);
    try testing.expect(std.mem.indexOf(u8, text, "this session  [from now on]  this turn") != null);
}

test "a stale or failed catalog says so on screen" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var picker = Picker.init(testing.allocator);
    defer picker.deinit();
    const offers = [_]picker_mod.OfferSummary{offerOf("metask", "default", "m", "anthropic_messages")};
    try seed(&picker, &offers, null);
    picker.markStale();
    try testing.expect(std.mem.indexOf(u8, try screen(arena, &picker, 120), "(stale — refreshing)") != null);
    picker.markFailed();
    try testing.expect(std.mem.indexOf(u8, try screen(arena, &picker, 120), "(catalog unavailable)") != null);
}

test "the reasoning line shows default and the vocabulary, the level shown bracketed, and the one wanted when another is shown" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var picker = Picker.init(testing.allocator);
    defer picker.deinit();
    const short = [_]ControlSpec{.{
        .id = "reasoning_effort",
        .label = "Reasoning effort",
        .kind = .enumeration,
        .allowed_values = &.{ "low", "high" },
    }};
    var wide = offerOf("metask", "default", "glm-5.3", "anthropic_messages");
    wide.controls = &REASONING;
    var narrow = offerOf("metask", "default", "hy4", "anthropic_messages");
    narrow.controls = &short;
    const plain = offerOf("metask", "default", "no-levels", "anthropic_messages");
    const offers = [_]picker_mod.OfferSummary{ wide, narrow, plain };
    try seed(&picker, &offers, null);
    var text = try screen(arena, &picker, 120);
    try testing.expect(std.mem.indexOf(u8, text, "Reasoning effort  [default]  low   medium   high   max   ←/→") != null);
    picker.presetControl("reasoning_effort", "max");
    text = try screen(arena, &picker, 120);
    try testing.expect(std.mem.indexOf(u8, text, "[max]") != null);
    _ = picker.onKey(.down);
    text = try screen(arena, &picker, 120);
    try testing.expect(std.mem.indexOf(u8, text, "[high]  (nearest to max)") != null);
    _ = picker.onKey(.down);
    text = try screen(arena, &picker, 120);
    try testing.expect(std.mem.indexOf(u8, text, "this model takes no level to choose") != null);
    // Without a level to change, the footer does not offer ←/→.
    try testing.expect(std.mem.indexOf(u8, text, "←/→ reasoning") == null);
}

test "a control that declares its default shows it bracketed, with no default slot before the values" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var picker = Picker.init(testing.allocator);
    defer picker.deinit();
    const declared = [_]ControlSpec{.{
        .id = "reasoning_effort",
        .label = "Reasoning effort",
        .kind = .enumeration,
        .allowed_values = &.{ "none", "low", "high", "max" },
        .default_value = .{ .text = ControlText.parse("high") catch unreachable },
    }};
    var offer = offerOf("deepseek", "default", "deepseek-v4-pro", "openai_chat");
    offer.controls = &declared;
    try seed(&picker, &.{offer}, null);
    var text = try screen(arena, &picker, 120);
    try testing.expect(std.mem.indexOf(u8, text, "Reasoning effort   none   low  [high]  max   ←/→") != null);
    try testing.expect(std.mem.indexOf(u8, text, "default") == null);
    // A level the session runs with is bracketed instead.
    picker.presetControl("reasoning_effort", "none");
    text = try screen(arena, &picker, 120);
    try testing.expect(std.mem.indexOf(u8, text, "Reasoning effort  [none]  low   high   max   ←/→") != null);
}

test "the filter caret stands after the typed text, counted in columns, and a wide filter leaves the scopes where a narrow one does" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var picker = Picker.init(testing.allocator);
    defer picker.deinit();
    const offers = [_]picker_mod.OfferSummary{offerOf("metask", "default", "glm-4.6", "anthropic_messages")};
    try seed(&picker, &offers, null);
    try testing.expectEqual(FilterCaret{ .row = 0, .col = 10 }, filterCaret(&picker, 80).?);
    for ("abcd") |byte| _ = picker.onKey(.{ .char = byte });
    try testing.expectEqual(FilterCaret{ .row = 0, .col = 14 }, filterCaret(&picker, 80).?);
    const narrow = (try visibleRows(arena, drawAt(&picker, try arena.alloc(u8, 32 * 1024), 80)))[0];
    for (0..4) |_| _ = picker.onKey(.backspace);
    for ("中文") |byte| _ = picker.onKey(.{ .char = byte });
    try testing.expectEqual(FilterCaret{ .row = 0, .col = 14 }, filterCaret(&picker, 80).?);
    const wide = (try visibleRows(arena, drawAt(&picker, try arena.alloc(u8, 32 * 1024), 80)))[0];
    try testing.expect(std.mem.indexOf(u8, wide, "Model  /中文") != null);
    try testing.expectEqual(term.displayWidth(narrow), term.displayWidth(wide));
    try testing.expectEqual(FilterCaret{ .row = 0, .col = 11 }, filterCaret(&picker, 12).?);
    const tiny = (try visibleRows(arena, drawAt(&picker, try arena.alloc(u8, 32 * 1024), 12)))[0];
    try testing.expectEqualStrings("  Model  /…", tiny);
}

test "a provider with no credential is not drawn, and a filter does not find it (#488)" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var picker = Picker.init(testing.allocator);
    defer picker.deinit();
    const offers = [_]picker_mod.OfferSummary{
        offerOf("deepseek", "default", "deepseek-v4-pro", "openai_chat"),
        offerOf("openai", "default", "gpt-6", "openai_chat"),
        offerOf("gemini", "default", "gemini-3", "gemini_generate"),
    };
    try seed(&picker, &offers, null);
    try picker.setReadiness(&.{ true, false, false }, &.{});
    var text = try screen(arena, &picker, 120);
    try testing.expect(std.mem.indexOf(u8, text, "deepseek-v4-pro") != null);
    try testing.expect(std.mem.indexOf(u8, text, "enter apply") != null);
    for ([_][]const u8{ "gpt-6", "gemini", "openai", "configured", "credential" }) |gone| {
        try testing.expect(std.mem.indexOf(u8, text, gone) == null);
    }
    // Typed, the model of a provider with no credential is not found.
    for ("gpt") |byte| _ = picker.onKey(.{ .char = byte });
    text = try screen(arena, &picker, 120);
    try testing.expect(std.mem.indexOf(u8, text, "nothing matches this filter — Esc clears it") != null);
    try testing.expect(std.mem.indexOf(u8, text, "gpt-6") == null);
}

test "with no provider configured, the list says /login and this install's .env, and the footer only the ways out (#488)" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var picker = Picker.init(testing.allocator);
    defer picker.deinit();
    const offers = [_]picker_mod.OfferSummary{
        offerOf("metask", "default", "m1", "anthropic_messages"),
        offerOf("kimi", "default", "k1", "openai_chat"),
    };
    try seed(&picker, &offers, null);
    picker.setLocalConfig("/home/u/.metacodes/.env", "https://example.invalid/guide");
    try picker.setReadiness(&.{ false, false }, &.{});
    const text = try screen(arena, &picker, 120);
    const hint = "no providers configured — /login, or configure /home/u/.metacodes/.env";
    try testing.expect(std.mem.indexOf(u8, text, hint) != null);
    try testing.expect(std.mem.indexOf(u8, text, "esc cancel") != null);
    for ([_][]const u8{ "enter apply", "m1", "k1", "Not configured", "q close" }) |gone| {
        try testing.expect(std.mem.indexOf(u8, text, gone) == null);
    }
    // A long path wraps inside the width, and the rows drawn are the rows
    // counted.
    picker.setLocalConfig("/home/someone/with/a/rather/long/path/to/the/install/state/root/.env", "");
    for ([_]usize{ 80, 60 }) |cols| {
        const buffer = try arena.alloc(u8, 32 * 1024);
        var writer = std.Io.Writer.fixed(buffer);
        const counted = render(&picker, &writer, theme_mod.dark, cols);
        try testing.expectEqual(@as(usize, counted), std.mem.count(u8, writer.buffered(), "\r\n"));
        for (try visibleRows(arena, writer.buffered())) |row| {
            if (textWidth(row) >= cols) {
                std.debug.print("too wide at {d} ({d}): {s}\n", .{ cols, textWidth(row), row });
                return error.RowTooWide;
            }
        }
    }
}

test "with no provider configured, a filter typed, q first, still names only the ways out (#599)" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var picker = Picker.init(testing.allocator);
    defer picker.deinit();
    const offers = [_]picker_mod.OfferSummary{
        offerOf("metask", "default", "m1", "anthropic_messages"),
        offerOf("qwen", "default", "qwen3", "openai_chat"),
    };
    try seed(&picker, &offers, null);
    try picker.setReadiness(&.{ false, false }, &.{});
    try testing.expect(picker.onKey(.{ .char = 'q' }) == .redraw);
    const text = try screen(arena, &picker, 120);
    try testing.expect(std.mem.indexOf(u8, text, "nothing matches this filter — Esc clears it") != null);
    try testing.expect(std.mem.indexOf(u8, text, "esc clear filter") != null);
    for ([_][]const u8{ "enter apply", "tab scope", "q close", "qwen3" }) |gone| {
        try testing.expect(std.mem.indexOf(u8, text, gone) == null);
    }
}

test "the setup stage shows the variable, this install's .env and the guide, and no way to type a key (#488)" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var picker = Picker.init(testing.allocator);
    defer picker.deinit();
    const offers = [_]picker_mod.OfferSummary{offerOf("kimi", "default", "k3", "openai_chat")};
    try seed(&picker, &offers, null);
    picker.setLocalConfig("/home/u/.local/opt/metacodes/state/.env", "https://example.invalid/guide");
    picker.enterSetup(.{ .provider = picker_mod.Slug.lit("kimi"), .variable = "MOONSHOT_API_KEY" });
    const text = try screen(arena, &picker, 120);
    try testing.expect(std.mem.indexOf(u8, text, "kimi not configured") != null);
    try testing.expect(std.mem.indexOf(u8, text, "Set MOONSHOT_API_KEY in /home/u/.local/opt/metacodes/state/.env, then restart") != null);
    try testing.expect(std.mem.indexOf(u8, text, "How to: https://example.invalid/guide") != null);
    try testing.expect(std.mem.indexOf(u8, text, "esc back · q close") != null);
}

test "the setup stage of a provider that signs in on its own site names /login <id>, then its variable" {
    // /model lists no provider without a credential (#568), so this stage is
    // where an OpenRouter route a commit found no key for is told the way in.
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var picker = Picker.init(testing.allocator);
    defer picker.deinit();
    const offers = [_]picker_mod.OfferSummary{offerOf("openrouter", "auto", "deepseek/deepseek-v4.1-flash", "openai_chat")};
    try seed(&picker, &offers, null);
    picker.setLocalConfig("/home/u/.local/opt/metacodes/state/.env", "");
    picker.enterSetup(.{ .provider = picker_mod.Slug.lit("openrouter"), .variable = "OPENROUTER_API_KEY", .sign_in = true });
    const text = try screen(arena, &picker, 120);
    try testing.expect(std.mem.indexOf(u8, text, "openrouter not signed in") != null);
    try testing.expect(std.mem.indexOf(u8, text, "Sign in: /login openrouter") != null);
    try testing.expect(std.mem.indexOf(u8, text, "Or set OPENROUTER_API_KEY in /home/u/.local/opt/metacodes/state/.env, then restart") != null);
}

test "a filter keeps the headings, so a match says which route it goes through and who bills it (#600)" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var picker = Picker.init(testing.allocator);
    defer picker.deinit();
    const priced: Quote = .{ .known = .{
        .currency = Currency.lit("USD"),
        .billing_unit = .per_million_tokens,
        .input_price_micros = 35_000,
        .output_price_micros = 150_000,
    } };
    var direct = offerOf("deepseek", "default", "DeepSeek V4.1 Flash", "openai_chat");
    direct.limits = .{ .context_window = 1_048_576 };
    var dated = offerOf("openrouter", "auto", "DeepSeek: DeepSeek V4.1 Flash 1017", "openai_chat");
    dated.quote = priced;
    var plain = offerOf("openrouter", "auto", "DeepSeek: DeepSeek V4.1 Flash", "openai_chat");
    plain.quote = priced;
    const offers = [_]picker_mod.OfferSummary{ direct, offerOf("openrouter", "auto", "Qwen: Qwen4 Max", "openai_chat"), dated, plain };
    try seed(&picker, &offers, offers[0].offer_id);
    const notes = [_]picker_mod.ProviderNote{
        picker_mod.ProviderNote.init(picker_mod.Slug.lit("deepseek"), "DeepSeek", .environment),
        picker_mod.ProviderNote.init(picker_mod.Slug.lit("openrouter"), "OpenRouter", .signed_in),
    };
    try picker.setReadiness(&.{ true, true, true, true }, &notes);
    for ("deepseek") |byte| _ = picker.onKey(.{ .char = byte });
    for ([_]usize{ 80, 120 }) |cols| {
        const buffer = try arena.alloc(u8, 32 * 1024);
        const rows = try visibleRows(arena, drawAt(&picker, buffer, cols));
        try testing.expect(std.mem.startsWith(u8, rows[0], "  Model  /deepseek"));
        try testing.expectEqualStrings("  DeepSeek · key from shell · billed to your DeepSeek account", rows[1]);
        try testing.expect(std.mem.startsWith(u8, rows[2], "  >* DeepSeek V4.1 Flash "));
        try testing.expectEqualStrings("  OpenRouter · signed in · billed to your OpenRouter account", rows[3]);
        try testing.expect(std.mem.startsWith(u8, rows[4], "     DeepSeek: DeepSeek V4.1 Flash 1017 "));
        try testing.expect(std.mem.startsWith(u8, rows[5], "     DeepSeek: DeepSeek V4.1 Flash "));
        try testing.expect(std.mem.endsWith(u8, rows[2], "1M"));
        for (rows[4..6]) |row| {
            try testing.expect(std.mem.endsWith(u8, row, if (cols >= 100) "200K   USD 0.03/0.15 per 1M" else "200K"));
        }
        for (rows) |row| try testing.expect(textWidth(row) < cols);
    }
}

test "a long OpenRouter list opens on its latest models, folds the rest, and names their vendors once shown" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var picker = Picker.init(testing.allocator);
    defer picker.deinit();
    var names: [44][32]u8 = undefined;
    var offers: [46]picker_mod.OfferSummary = undefined;
    offers[0] = offerOf("openrouter", "auto", "~anthropic/claude-sonnet-latest", "openai_chat");
    offers[0].display_name = "Anthropic: Claude Sonnet Latest";
    offers[1] = offerOf("openrouter", "auto", "~z-ai/glm-latest", "openai_chat");
    offers[1].display_name = "Z.ai: GLM Latest";
    for (offers[2..], 0..) |*slot, index| {
        const odd = index % 2 == 1;
        const id = std.fmt.bufPrint(&names[index], "{s}/model-{d:0>2}", .{ if (odd) "anthropic" else "qwen", index }) catch unreachable;
        slot.* = offerOf("openrouter", "auto", id, "openai_chat");
        slot.display_name = try std.fmt.allocPrint(arena, "{s}: Model {d:0>2}", .{ if (odd) "Anthropic" else "Qwen", index });
    }
    try seed(&picker, &offers, null);
    const notes = [_]picker_mod.ProviderNote{picker_mod.ProviderNote.init(picker_mod.Slug.lit("openrouter"), "OpenRouter", .environment)};
    var ready: [46]bool = undefined;
    @memset(&ready, true);
    try picker.setReadiness(&ready, &notes);
    picker.page_rows = 80;

    const folded = try visibleRows(arena, drawAt(&picker, try arena.alloc(u8, 64 * 1024), 100));
    try testing.expectEqualStrings("  OpenRouter · key from shell · billed to your OpenRouter account", folded[1]);
    try testing.expect(std.mem.startsWith(u8, folded[2], "  >  Anthropic: Claude Sonnet Latest"));
    try testing.expect(std.mem.startsWith(u8, folded[3], "     Z.ai: GLM Latest"));
    try testing.expectEqualStrings("     All models · 44 more · enter to show", folded[4]);
    for (folded) |row| try testing.expect(std.mem.indexOf(u8, row, "Model 0") == null);

    _ = picker.onKey(.end);
    _ = picker.onKey(.enter);
    const open = try visibleRows(arena, drawAt(&picker, try arena.alloc(u8, 64 * 1024), 100));
    try testing.expectEqualStrings("  >  All models · 44 more · enter to hide", open[4]);
    try testing.expectEqualStrings("    Anthropic", open[5]);
    try testing.expect(std.mem.startsWith(u8, open[6], "     Anthropic: Model 01"));
    try testing.expectEqualStrings("    Qwen", open[5 + 1 + 22]);
    for (open) |row| try testing.expect(textWidth(row) < 100);
}

test "a window scrolled into a group opens with that group's heading, never over the cursor (#600)" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var picker = Picker.init(testing.allocator);
    defer picker.deinit();
    var names: [20][24]u8 = undefined;
    var offers: [21]picker_mod.OfferSummary = undefined;
    offers[0] = offerOf("deepseek", "default", "DeepSeek V4 Pro", "openai_chat");
    for (offers[1..], 0..) |*slot, index| {
        const name = std.fmt.bufPrint(&names[index], "Vendor: Model {d:0>2}", .{index}) catch unreachable;
        slot.* = offerOf("openrouter", "auto", name, "openai_chat");
    }
    try seed(&picker, &offers, offers[0].offer_id);
    const notes = [_]picker_mod.ProviderNote{
        picker_mod.ProviderNote.init(picker_mod.Slug.lit("deepseek"), "DeepSeek", .environment),
        picker_mod.ProviderNote.init(picker_mod.Slug.lit("openrouter"), "OpenRouter", .environment),
    };
    var ready: [21]bool = undefined;
    @memset(&ready, true);
    try picker.setReadiness(&ready, &notes);
    picker.page_rows = 6;
    for (0..20) |step| {
        _ = picker.onKey(if (step < 10) .down else .up);
        const buffer = try arena.alloc(u8, 32 * 1024);
        const rows = try visibleRows(arena, drawAt(&picker, buffer, 80));
        try testing.expect(std.mem.startsWith(u8, rows[1], "  DeepSeek · ") or std.mem.startsWith(u8, rows[1], "  OpenRouter · "));
        var listed: usize = 0;
        var cursors: usize = 0;
        for (rows[1..]) |row| {
            if (std.mem.startsWith(u8, row, "  [")) break;
            listed += 1;
            if (std.mem.startsWith(u8, row, "  >")) cursors += 1;
        }
        try testing.expectEqual(@as(usize, 6), listed);
        try testing.expectEqual(@as(usize, 1), cursors);
        if (step == 9) {
            try testing.expectEqualStrings("  OpenRouter · key from shell · billed to your OpenRouter account", rows[1]);
            try testing.expect(std.mem.startsWith(u8, rows[6], "  >  Vendor: Model 09"));
        }
    }
    try testing.expectEqualStrings("DeepSeek V4 Pro", picker.focusedOffer().?.display_name);
}

test "a name is cut where its row ends, not at a third of the width (#600)" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var picker = Picker.init(testing.allocator);
    defer picker.deinit();
    const offers = [_]picker_mod.OfferSummary{
        offerOf("openrouter", "auto", "NVIDIA: Nemotron 3.5 Super VL", "openai_chat"),
        offerOf("openrouter", "auto", "NVIDIA: Nemotron 3.5 Super VL (free)", "openai_chat"),
        offerOf("openrouter", "auto", "Google: Nano Banana Pro (Gemini 3 Pro Image)", "openai_chat"),
    };
    try seed(&picker, &offers, null);
    const text = try screen(arena, &picker, 80);
    for (offers) |offer| try testing.expect(std.mem.indexOf(u8, text, offer.display_name) != null);
    const buffer = try arena.alloc(u8, 32 * 1024);
    var models: usize = 0;
    for (try visibleRows(arena, drawAt(&picker, buffer, 50))) |row| {
        if (!std.mem.startsWith(u8, row, "  > ") and !std.mem.startsWith(u8, row, "     ")) continue;
        models += 1;
        try testing.expect(textWidth(row) < 50);
        try testing.expect(std.mem.endsWith(u8, row, "200K"));
    }
    try testing.expectEqual(@as(usize, 3), models);
}

test "consecutive pages show every model between them, down and back up (#600)" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var picker = Picker.init(testing.allocator);
    defer picker.deinit();
    var names: [36][8]u8 = undefined;
    var offers: [36]picker_mod.OfferSummary = undefined;
    for (&offers, 0..) |*slot, index| {
        const name = std.fmt.bufPrint(&names[index], "model-{d:0>2}", .{index}) catch unreachable;
        slot.* = offerOf("openrouter", "auto", name, "openai_chat");
    }
    try seed(&picker, &offers, null);
    picker.page_rows = 8;
    for ([_]@import("model_picker.zig").Key{ .page_down, .page_up }) |key| {
        var seen = [_]bool{false} ** 36;
        for (0..12) |_| {
            const buffer = try arena.alloc(u8, 32 * 1024);
            for (try visibleRows(arena, drawAt(&picker, buffer, 80))) |row| {
                const at = std.mem.indexOf(u8, row, "model-") orelse continue;
                const number = std.fmt.parseInt(usize, row[at + 6 .. at + 8], 10) catch continue;
                seen[number] = true;
            }
            _ = picker.onKey(key);
        }
        for (seen) |shown| try testing.expect(shown);
    }
}

test "a full-width name is measured in terminal columns, so its row stays inside the width (#600)" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var picker = Picker.init(testing.allocator);
    defer picker.deinit();
    const wide = "全角" ** 17 ++ "名";
    const offers = [_]picker_mod.OfferSummary{
        offerOf("openrouter", "auto", wide, "openai_chat"),
        offerOf("openrouter", "auto", "ascii-model", "openai_chat"),
    };
    try seed(&picker, &offers, null);
    for ([_]usize{ 80, 120 }) |cols| {
        const buffer = try arena.alloc(u8, 32 * 1024);
        const rows = try visibleRows(arena, drawAt(&picker, buffer, cols));
        for (rows) |row| try testing.expect(term.displayWidth(row) < cols);
        const named = for (rows) |row| {
            if (std.mem.startsWith(u8, row, "  >  全角")) break row;
        } else return error.NoWideRow;
        try testing.expect(std.mem.endsWith(u8, named, "200K"));
        try testing.expectEqual(cols >= 120, std.mem.indexOf(u8, named, wide) != null);
    }
}

test "a heading drawn over the model whose routes are listed names that model too (#600)" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var picker = Picker.init(testing.allocator);
    defer picker.deinit();
    const offers = [_]picker_mod.OfferSummary{
        offerOf("deepseek", "default", "DeepSeek V4 Pro", "openai_chat"),
        offerOf("deepseek", "anthropic", "DeepSeek V4 Pro", "anthropic_messages"),
        offerOf("deepseek", "default", "DeepSeek V4.1 Flash", "openai_chat"),
    };
    try seed(&picker, &offers, null);
    const notes = [_]picker_mod.ProviderNote{
        picker_mod.ProviderNote.init(picker_mod.Slug.lit("deepseek"), "DeepSeek", .environment),
    };
    try picker.setReadiness(&.{ true, true, true }, &notes);
    picker.page_rows = 3;
    _ = picker.onKey(.down);
    _ = picker.onKey(.down);
    var buffer = try arena.alloc(u8, 32 * 1024);
    var rows = try visibleRows(arena, drawAt(&picker, buffer, 80));
    try testing.expectEqualStrings("  DeepSeek · DeepSeek V4 Pro", rows[1]);
    try testing.expect(std.mem.indexOf(u8, rows[2], "default") != null);
    try testing.expect(std.mem.startsWith(u8, rows[3], "  > ") and std.mem.indexOf(u8, rows[3], "anthropic") != null);
    _ = picker.onKey(.down);
    buffer = try arena.alloc(u8, 32 * 1024);
    rows = try visibleRows(arena, drawAt(&picker, buffer, 80));
    try testing.expectEqualStrings("  DeepSeek · key from shell · billed to your DeepSeek account", rows[1]);
    try testing.expect(std.mem.startsWith(u8, rows[3], "  >  DeepSeek V4.1 Flash"));
}

test "a long list scrolls with a position indicator that counts models, not headings" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var picker = Picker.init(testing.allocator);
    defer picker.deinit();
    var names: [30][4]u8 = undefined;
    var offers: [30]picker_mod.OfferSummary = undefined;
    for (&offers, 0..) |*slot, index| {
        const id = std.fmt.bufPrint(&names[index], "m{d:0>2}", .{index}) catch unreachable;
        slot.* = offerOf("metask", "default", id, "anthropic_messages");
    }
    try seed(&picker, &offers, null);
    picker.page_rows = 6;
    _ = picker.onKey(.end);
    const text = try screen(arena, &picker, 120);
    try testing.expect(std.mem.indexOf(u8, text, "[30/30] · type to filter") != null);
    try testing.expect(std.mem.indexOf(u8, text, "m29") != null);
    try testing.expect(std.mem.indexOf(u8, text, "m00") == null);
}

test "every row fits an 80-column terminal" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var picker = Picker.init(testing.allocator);
    defer picker.deinit();
    var long = offerOf("metask", "default", "DeepSeek-V4.1-Flash-1017-with-a-much-longer-name-than-usual", "anthropic_messages");
    long.controls = &REASONING;
    const offers = [_]picker_mod.OfferSummary{
        long,
        offerOf("deepseek", "default", "deepseek-v4-pro", "openai_chat"),
        offerOf("deepseek", "anthropic", "deepseek-v4-pro", "anthropic_messages"),
        offerOf("openai", "default", "gpt-6", "openai_chat"),
        offerOf("gemini", "default", "gemini-3", "gemini_generate"),
        offerOf("zai-coding-plan", "default", "glm-4.6", "anthropic_messages"),
        offerOf("kimi-code", "default", "k3", "openai_chat"),
        offerOf("qwen", "default", "qwen3", "openai_chat"),
    };
    try seed(&picker, &offers, offers[0].offer_id);
    const notes = [_]picker_mod.ProviderNote{
        picker_mod.ProviderNote.init(picker_mod.Slug.lit("metask"), "Metask", .signed_in),
        picker_mod.ProviderNote.init(picker_mod.Slug.lit("deepseek"), "DeepSeek", .environment),
    };
    try picker.setReadiness(&.{ true, true, true, false, false, false, false, false }, &notes);
    picker.presetControl("reasoning_effort", "high");
    const states = [_][]const u8{ "", "g", "glm" };
    for (states) |typed| {
        picker.restart();
        picker.presetControl("reasoning_effort", "high");
        for (typed) |byte| _ = picker.onKey(.{ .char = byte });
        for (0..4) |_| {
            const buffer = try arena.alloc(u8, 32 * 1024);
            for (try visibleRows(arena, drawAt(&picker, buffer, 80))) |row| {
                if (textWidth(row) >= 80) {
                    std.debug.print("too wide ({d}): {s}\n", .{ textWidth(row), row });
                    return error.RowTooWide;
                }
            }
            _ = picker.onKey(.down);
        }
    }
}

test "all seven reasoning levels and a note fit an 80-column terminal, and the rows they take are counted" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var picker = Picker.init(testing.allocator);
    defer picker.deinit();
    var seven = offerOf("openai", "default", "gpt-6", "openai_chat");
    seven.controls = &ALL_LEVELS;
    var four = offerOf("metask", "default", "glm-5.3", "anthropic_messages");
    four.controls = &REASONING;
    const offers = [_]picker_mod.OfferSummary{ seven, four };
    try seed(&picker, &offers, offers[0].offer_id);
    // The whole screen at 80 and 120 columns; the reasoning rows alone at
    // narrower widths. On the seven-level model, then on the four-level one,
    // where the level wanted (minimal) is not offered and a note says so.
    for ([_]usize{ 80, 120, 60, 40 }) |cols| {
        picker.restart();
        picker.presetControl("reasoning_effort", "minimal");
        for (0..2) |_| {
            const buffer = try arena.alloc(u8, 32 * 1024);
            var writer = std.Io.Writer.fixed(buffer);
            const counted = if (cols >= 80)
                render(&picker, &writer, theme_mod.dark, cols)
            else
                controls(&picker, &writer, theme_mod.dark, cols);
            const drawn = writer.buffered();
            // Every row ends with CRLF: the rows counted are the rows drawn.
            try testing.expectEqual(@as(usize, counted), std.mem.count(u8, drawn, "\r\n"));
            const rows = try visibleRows(arena, drawn);
            for (rows) |row| {
                if (textWidth(row) >= cols) {
                    std.debug.print("too wide at {d} ({d}): {s}\n", .{ cols, textWidth(row), row });
                    return error.RowTooWide;
                }
            }
            // Nothing is dropped: every level is on the screen.
            const text = try std.mem.join(arena, "\n", rows);
            const offer = picker.focusedOffer().?;
            for (offer.controls[0].allowed_values) |level| try testing.expect(std.mem.indexOf(u8, text, level) != null);
            _ = picker.onKey(.down);
        }
    }
}

test "on a narrow terminal every row stays inside the width and every row drawn is counted" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var picker = Picker.init(testing.allocator);
    defer picker.deinit();
    var reasoning = offerOf("metask", "default", "glm-5.3", "anthropic_messages");
    reasoning.controls = &REASONING;
    var routed = offerOf("deepseek", "global-anthropic-compatible", "deepseek-v4-pro", "anthropic_messages");
    routed.region = "international";
    routed.plan = "pay-as-you-go";
    routed.credential_ref = picker_mod.Slug.lit("work-account");
    var codex = offerOf("chatgpt-codex", "default", "gpt-6.2-codex", "openai_responses");
    codex.controls = &NOTED_LEVELS;
    var gpt = offerOf("openai", "default", "gpt-6", "openai_chat");
    gpt.controls = &NOTED_SEVEN_LEVELS;
    const offers = [_]picker_mod.OfferSummary{
        reasoning,
        offerOf("metask", "default", "a-model-with-no-levels-to-choose", "anthropic_messages"),
        offerOf("deepseek", "default", "deepseek-v4-pro", "openai_chat"),
        routed,
        codex,
        gpt,
    };
    const notes = [_]picker_mod.ProviderNote{
        picker_mod.ProviderNote.init(picker_mod.Slug.lit("metask"), "Metask", .signed_in),
        picker_mod.ProviderNote.init(picker_mod.Slug.lit("deepseek"), "DeepSeek", .environment),
        picker_mod.ProviderNote.init(picker_mod.Slug.lit("chatgpt-codex"), "ChatGPT (Codex)", .signed_in),
        picker_mod.ProviderNote.init(picker_mod.Slug.lit("openai"), "OpenAI", .environment),
    };
    var fits = true;
    for ([_]bool{ false, true }) |stale| {
        try seed(&picker, &offers, offers[0].offer_id);
        try picker.setReadiness(&.{ true, true, true, true, true, true }, &notes);
        if (stale) picker.markStale();
        for ([_]usize{ 30, 36, 40, 48, 56, 64, 79 }) |cols| {
            for ([_][]const u8{ "", "deep", "deepseek-v4-pro-and-a-much-longer-filter" }) |typed| {
                picker.restart();
                for (typed) |byte| _ = picker.onKey(.{ .char = byte });
                for (0..9) |_| {
                    if (try tooWideRow(arena, &picker, cols)) |row| {
                        std.debug.print("too wide at {d} ({d}): {s}\n", .{ cols, textWidth(row), row });
                        fits = false;
                    }
                    _ = picker.onKey(.down);
                }
            }
        }
    }

    var names: [44][32]u8 = undefined;
    var long: [46]picker_mod.OfferSummary = undefined;
    long[0] = offerOf("openrouter", "auto", "~anthropic/claude-sonnet-latest", "openai_chat");
    long[1] = offerOf("openrouter", "auto", "~z-ai/glm-latest", "openai_chat");
    for (long[2..], 0..) |*slot, index| {
        slot.* = offerOf("openrouter", "auto", std.fmt.bufPrint(&names[index], "qwen/model-{d:0>3}", .{index}) catch unreachable, "openai_chat");
    }
    try seed(&picker, &long, null);
    var ready: [46]bool = undefined;
    @memset(&ready, true);
    try picker.setReadiness(&ready, &.{picker_mod.ProviderNote.init(picker_mod.Slug.lit("openrouter"), "OpenRouter", .environment)});
    picker.page_rows = 40;
    try testing.expect(std.mem.indexOf(u8, try screen(arena, &picker, 100), "All models · 44 more · enter to show") != null);
    for ([_]usize{ 30, 36, 40, 48 }) |cols| {
        if (try tooWideRow(arena, &picker, cols)) |row| {
            std.debug.print("too wide at {d} ({d}): {s}\n", .{ cols, textWidth(row), row });
            fits = false;
        }
    }
    if (!fits) return error.RowTooWide;
}

test "on a narrow terminal a level's note wraps whole, a route keeps its account, and a long filter shows its end" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var picker = Picker.init(testing.allocator);
    defer picker.deinit();
    var codex = offerOf("chatgpt-codex", "default", "gpt-6.2-codex", "openai_responses");
    codex.controls = &NOTED_LEVELS;
    var routed = offerOf("deepseek", "global", "deepseek-v4-pro", "anthropic_messages");
    routed.region = "international";
    routed.plan = "pay-as-you-go";
    routed.credential_ref = picker_mod.Slug.lit("work-account");
    var long_channel = offerOf("kimi", "global-anthropic-compatible", "kimi-k3.1-pro", "anthropic_messages");
    long_channel.credential_ref = picker_mod.Slug.lit("team");
    const offers = [_]picker_mod.OfferSummary{
        codex,
        offerOf("deepseek", "default", "deepseek-v4-pro", "openai_chat"),
        routed,
        offerOf("kimi", "cn-openai", "kimi-k3.1-pro", "openai_chat"),
        long_channel,
    };
    try seed(&picker, &offers, null);

    for ("codex") |byte| _ = picker.onKey(.{ .char = byte });
    for ([_]usize{ 48, 60 }) |cols| {
        const rows = try visibleRows(arena, drawAt(&picker, try arena.alloc(u8, 32 * 1024), cols));
        var joined: std.ArrayList(u8) = .empty;
        for (rows) |row| {
            try testing.expect(textWidth(row) < cols);
            try joined.appendSlice(arena, std.mem.trim(u8, row, " "));
            try joined.append(arena, ' ');
        }
        try testing.expect(std.mem.indexOf(u8, joined.items, "xhigh uses more of the plan and answers slower") != null);
    }

    picker.restart();
    for ("deepseek") |byte| _ = picker.onKey(.{ .char = byte });
    const narrow = try screen(arena, &picker, 48);
    try testing.expect(std.mem.indexOf(u8, narrow, "└ global   account work-account") != null);
    try testing.expect(std.mem.indexOf(u8, narrow, "international") == null);
    const middle = try screen(arena, &picker, 64);
    try testing.expect(std.mem.indexOf(u8, middle, "└ global   Anthropic Messages API · account work-account") != null);
    const common = try screen(arena, &picker, 80);
    try testing.expect(std.mem.indexOf(u8, common, "└ global   Anthropic Messages API · international · account work-account") != null);
    const wide = try screen(arena, &picker, 120);
    try testing.expect(std.mem.indexOf(u8, wide, "└ global   Anthropic Messages API · international · pay-as-you-go · account work-account") != null);

    picker.restart();
    for ("kimi") |byte| _ = picker.onKey(.{ .char = byte });
    try testing.expect(std.mem.indexOf(u8, try screen(arena, &picker, 80), "└ global-anthropic-compat…  Anthropic Messages API · account team") != null);

    picker.restart();
    const typed = "deepseek-v4-pro-and-a-much-longer-filter";
    for (typed) |byte| _ = picker.onKey(.{ .char = byte });
    const title = (try visibleRows(arena, drawAt(&picker, try arena.alloc(u8, 32 * 1024), 40)))[0];
    try testing.expect(std.mem.startsWith(u8, title, "  Model  /…"));
    try testing.expect(std.mem.endsWith(u8, title, "longer-filter"));
    try testing.expect(textWidth(title) < 40);
    try testing.expectEqual(FilterCaret{ .row = 0, .col = @intCast(textWidth(title)) }, filterCaret(&picker, 40).?);
}

fn tooWideRow(arena: std.mem.Allocator, picker: *const Picker, cols: usize) !?[]const u8 {
    const buffer = try arena.alloc(u8, 64 * 1024);
    var writer = std.Io.Writer.fixed(buffer);
    const counted = render(picker, &writer, theme_mod.dark, cols);
    const drawn = writer.buffered();
    try testing.expectEqual(@as(usize, counted), std.mem.count(u8, drawn, "\r\n"));
    for (try visibleRows(arena, drawn)) |row| {
        if (textWidth(row) >= cols) return row;
    }
    return null;
}

test "a notice of several lines is drawn a row per line, every row inside the width (#483)" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var picker = Picker.init(testing.allocator);
    defer picker.deinit();
    const offers = [_]picker_mod.OfferSummary{offerOf("metask", "default", "m", "anthropic_messages")};
    try seed(&picker, &offers, null);
    picker.setNotice("no credential for kimi\nSet MOONSHOT_API_KEY in /a/very/long/path/that/keeps/going/and/going/state/.env, then restart\nHow to: https://example.invalid/a/long/guide", .{});
    const buffer = try arena.alloc(u8, 32 * 1024);
    const rows = try visibleRows(arena, drawAt(&picker, buffer, 40));
    var notice_rows: usize = 0;
    for (rows) |row| {
        const in_notice = std.mem.indexOf(u8, row, "kimi") != null or std.mem.indexOf(u8, row, "MOONSHOT") != null or
            std.mem.indexOf(u8, row, "/a/very") != null or std.mem.indexOf(u8, row, "How to") != null;
        if (!in_notice) continue;
        try testing.expect(textWidth(row) < 40);
        notice_rows += 1;
    }
    try testing.expect(notice_rows >= 3);
}

test "a row too narrow for a character breaks after it, never inside it" {
    try testing.expectEqual(@as(usize, 3), utf8Prefix("你好", 1));
    try testing.expectEqual(@as(usize, 3), utf8Prefix("你好", 4));
    try testing.expectEqualStrings("", clip("你好", 1));
    try testing.expectEqualStrings("你", clip("你好", 3));
}

test "an empty result explains itself instead of drawing a blank box" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var picker = Picker.init(testing.allocator);
    defer picker.deinit();
    const offers = [_]picker_mod.OfferSummary{offerOf("metask", "default", "glm-5.3", "anthropic_messages")};
    try seed(&picker, &offers, null);
    for ("zzz") |byte| _ = picker.onKey(.{ .char = byte });
    try testing.expect(std.mem.indexOf(u8, try screen(arena, &picker, 120), "nothing matches this filter — Esc clears it") != null);
}

fn seedWaitingForOpenRouter(picker: *Picker) !void {
    const offers = [_]picker_mod.OfferSummary{
        offerOf("openrouter", "auto", "Auto Router", "openai_chat"),
        offerOf("deepseek", "default", "deepseek-v4-pro", "openai_chat"),
    };
    try seed(picker, &offers, null);
    const notes = [_]picker_mod.ProviderNote{
        picker_mod.ProviderNote.init(picker_mod.Slug.lit("openrouter"), "OpenRouter", .saved_key),
        picker_mod.ProviderNote.init(picker_mod.Slug.lit("deepseek"), "DeepSeek", .local_config),
    };
    try picker.setReadiness(&.{ true, true }, &notes);
}

fn openRouterNote(state: picker_mod.ListNote.State) picker_mod.ListNote {
    return picker_mod.ListNote.init(picker_mod.Slug.lit("openrouter"), "OpenRouter", state);
}

fn expectRowsFit(text: []const u8, cols: usize) !void {
    var rows = std.mem.splitScalar(u8, text, '\n');
    while (rows.next()) |row| try testing.expect(textWidth(row) <= cols - 1);
}

test "a list on its way says how much has come under the title, and a filter that finds nothing yet says so (#572)" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var picker = Picker.init(testing.allocator);
    defer picker.deinit();
    try seedWaitingForOpenRouter(&picker);
    _ = picker.setListNote(openRouterNote(.{ .downloading = 0 }));
    var text = try screen(arena, &picker, 80);
    var rows = std.mem.splitScalar(u8, text, '\n');
    try testing.expect(std.mem.startsWith(u8, rows.next().?, "  Model"));
    try testing.expectEqualStrings("  Downloading the models your OpenRouter account can use…", rows.next().?);
    try testing.expect(std.mem.indexOf(u8, text, "Auto Router") != null);
    try expectRowsFit(text, 80);

    _ = picker.setListNote(openRouterNote(.{ .downloading = 319 * 1024 + 500 }));
    text = try screen(arena, &picker, 80);
    try testing.expect(std.mem.indexOf(u8, text, "Downloading the models your OpenRouter account can use… 319 KB") != null);
    _ = picker.setListNote(openRouterNote(.{ .downloading = 1024 * 1024 + 512 * 1024 }));
    text = try screen(arena, &picker, 80);
    try testing.expect(std.mem.indexOf(u8, text, "can use… 1.5 MB") != null);

    for (":free") |byte| _ = picker.onKey(.{ .char = byte });
    text = try screen(arena, &picker, 80);
    try testing.expect(std.mem.indexOf(u8, text, "nothing matches yet — OpenRouter's models are still downloading") != null);
    try testing.expect(std.mem.indexOf(u8, text, "nothing matches this filter") == null);
    try expectRowsFit(text, 80);
}

test "a list that did not come says why and that ctrl+r retries; a refused key says /login instead (#572)" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var picker = Picker.init(testing.allocator);
    defer picker.deinit();
    try seedWaitingForOpenRouter(&picker);
    _ = picker.setListNote(openRouterNote(.{ .failed = .connection }));
    var text = try screen(arena, &picker, 80);
    try testing.expect(std.mem.indexOf(u8, text, "  OpenRouter's model list did not download (no connection) · ctrl+r retries") != null);
    try expectRowsFit(text, 80);

    _ = picker.setListNote(openRouterNote(.{ .failed = .stalled }));
    text = try screen(arena, &picker, 120);
    try testing.expect(std.mem.indexOf(u8, text, "did not download (no data for 60 s) · ctrl+r retries") != null);
    for ([_]picker_mod.ListNote.Failure{ .connection, .interrupted, .busy, .server_error, .not_a_list, .too_large, .stalled, .other }) |failure| {
        _ = picker.setListNote(openRouterNote(.{ .failed = failure }));
        text = try screen(arena, &picker, 80);
        var line_buf: [128]u8 = undefined;
        const wanted = try std.fmt.bufPrint(&line_buf, "\n  OpenRouter's model list did not download ({s}) · ctrl+r retries\n", .{failureText(failure)});
        try testing.expect(std.mem.indexOf(u8, text, wanted) != null);
    }
    _ = picker.setListNote(openRouterNote(.{ .failed = .interrupted }));
    text = try screen(arena, &picker, 60);
    try testing.expect(std.mem.indexOf(u8, text, "did not download (answer cut off)") != null);
    try expectRowsFit(text, 60);

    _ = picker.setListNote(openRouterNote(.{ .failed = .refused }));
    text = try screen(arena, &picker, 80);
    try testing.expect(std.mem.indexOf(u8, text, "  OpenRouter refused the key · /login openrouter") != null);
    try testing.expect(std.mem.indexOf(u8, text, "ctrl+r") == null);

    _ = picker.setListNote(openRouterNote(.{ .failed = .connection }));
    for (":free") |byte| _ = picker.onKey(.{ .char = byte });
    text = try screen(arena, &picker, 80);
    try testing.expect(std.mem.indexOf(u8, text, "nothing matches this filter — Esc clears it") != null);
    try testing.expect(std.mem.indexOf(u8, text, "nothing matches yet") == null);
}

test "no line about a list the picker does not show: no provider listed, or the setup stage (#572)" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var picker = Picker.init(testing.allocator);
    defer picker.deinit();
    try seedWaitingForOpenRouter(&picker);
    try picker.setReadiness(&.{ false, true }, &.{picker_mod.ProviderNote.init(picker_mod.Slug.lit("deepseek"), "DeepSeek", .local_config)});
    _ = picker.setListNote(openRouterNote(.{ .failed = .connection }));
    var text = try screen(arena, &picker, 80);
    try testing.expect(std.mem.indexOf(u8, text, "OpenRouter") == null);
    try seedWaitingForOpenRouter(&picker);
    picker.enterSetup(.{ .provider = picker_mod.Slug.lit("openrouter"), .sign_in = true });
    text = try screen(arena, &picker, 80);
    try testing.expect(std.mem.indexOf(u8, text, "did not download") == null);
}
