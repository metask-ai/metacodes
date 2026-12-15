//! Host side of the cross-UI model picker (issue #16, delivery slice P1).
//!
//! The state machine in `model_picker.zig` decides *what* the user asked for;
//! this module performs it against the session — refresh a snapshot, commit
//! through the kernel, rebind the live route. Both phases share it: the input
//! loop and the streaming watcher call the same two entry points, so a picker
//! opened mid-reply behaves exactly like one opened at the prompt.
//!
//! Threads: the picker has one writer, the thread running the phase's key loop
//! (the input loop, or a reply's keyboard watcher). Frames other threads draw
//! (a reply's agent thread, the merge window's timer, #328) only read it. So
//! every write to `ui.picker` and to `picker_open` happens under the
//! caller's `Guard`, the region lock: held for an in-memory update, never
//! across IO and never with another lock taken inside it. The writer's own
//! reads need no lock. Committing a route and listing the catalog (with the
//! file reads that judge which routes have a credential) run outside it.
//!
//! The picker starts no sign-in and takes no key (#488): `/login <provider>`
//! is where that happens. A provider with no credential is not listed; a
//! commit whose credential went away after the list was drawn says where it
//! goes.

const std = @import("std");
const routes = @import("metacodes-base").app.model_routes;
const ui_state = @import("tui/ui_state.zig");
const offers = @import("metacodes-base").app.model_offers;
const picker_mod = @import("picker_catalog.zig").model;
const view_mod = @import("model_picker_view.zig");
const util_time = @import("metacodes-base").util.time;
const RenderRegion = @import("tui/render_region.zig").RenderRegion;

pub const Key = @import("model_picker.zig").Key;

/// The lock a picker write takes so that no frame drawn on another thread
/// reads the picker halfway through it (see the module header).
pub const Guard = struct {
    region: ?*RenderRegion = null,

    /// No other thread draws the picker (component tests driving it alone).
    pub const unguarded: Guard = .{};

    pub fn of(region: *RenderRegion) Guard {
        return .{ .region = region };
    }

    fn lock(guard: Guard) void {
        if (guard.region) |region| region.lockUi();
    }

    fn unlock(guard: Guard) void {
        if (guard.region) |region| region.unlockUi();
    }
};

/// Rows the list may occupy. Kept well inside the fixed region so the picker
/// never pushes the input box off a short terminal.
fn pageRowsFor(rows: u16) usize {
    if (rows <= 12) return 3;
    const third = rows / 3;
    return @min(@as(usize, @intCast(third)), 12);
}

pub fn open(session: routes.Session, ui: *ui_state.UiState, guard: Guard) void {
    openPicker(session, ui, guard, null);
}

pub fn openAfterLogin(session: routes.Session, ui: *ui_state.UiState, guard: Guard, free: bool) void {
    openPicker(session, ui, guard, if (free) ":free" else "");
}

fn openPicker(session: routes.Session, ui: *ui_state.UiState, guard: Guard, login_filter: ?[]const u8) void {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&path_buf);
    const guide = session.guide(session.ctx, fixed.allocator());
    const snapshot = session.snapshot(ui.picker.allocator) catch null;
    const current = session.current(session.ctx);
    const note = session.listNote(util_time.nowMs(), .current);
    guard.lock();
    defer guard.unlock();
    ui.picker.publish(snapshot orelse .{}, true);
    if (snapshot == null) ui.picker.markFailed();
    // Where a credential goes: for a commit that finds none, and for a list
    // no provider is configured for (#488).
    ui.picker.setLocalConfig(guide.path, guide.url);
    // The level the session runs with starts selected on any route that
    // offers it, so applying a route does not quietly drop it. `none` and
    // `minimal` too: a level chosen to keep thinking off is a choice, and a
    // route's declared default (DeepSeek's `high`) must not replace it.
    if (current.effort) |effort| ui.picker.presetControl("reasoning_effort", effort.name());
    ui.picker.page_rows = pageRowsFor(ui.rows);
    // A sign-in that goes on to choosing a model (`/login openrouter`) said
    // how; the user's own `/model` and Ctrl+O open as they always have.
    if (login_filter) |filter| {
        ui.picker.presetScope(.global);
        if (filter.len > 0) ui.picker.presetFilter(filter);
    }
    _ = ui.picker.setListNote(note);
    setOpen(ui, true);
}

pub fn keep(session: routes.Session, ui: *ui_state.UiState, guard: Guard) void {
    const snapshot = session.snapshot(ui.picker.allocator) catch null;
    const note = session.listNote(util_time.nowMs(), .current);
    guard.lock();
    defer guard.unlock();
    if (snapshot) |fresh| ui.picker.publish(fresh, false) else ui.picker.markFailed();
    ui.picker.page_rows = pageRowsFor(ui.rows);
    _ = ui.picker.setListNote(note);
    setOpen(ui, true);
}

pub fn pollCatalogs(session: routes.Session, ui: *ui_state.UiState, guard: Guard) bool {
    const changed = session.poll(session.ctx, util_time.nowMs());
    const interaction = ui.interactionConst() orelse return false;
    if (!interaction.picker_open) return changed.account;
    if (changed.offers) {
        relist(session, ui, guard);
        return true;
    }
    return renote(session, ui, guard) or changed.account;
}

pub fn relist(session: routes.Session, ui: *ui_state.UiState, guard: Guard) void {
    refresh(session, ui, guard);
    _ = renote(session, ui, guard);
}

pub fn renote(session: routes.Session, ui: *ui_state.UiState, guard: Guard) bool {
    const now = util_time.nowMs();
    const note = session.listNote(now, .update);
    guard.lock();
    defer guard.unlock();
    return ui.picker.setListNote(note);
}

fn retryList(session: routes.Session, ui: *ui_state.UiState, provider: picker_mod.Slug, guard: Guard) Result {
    const started = session.retry(session.ctx, provider) catch |err| {
        guard.lock();
        defer guard.unlock();
        ui.picker.setNotice("the download did not start ({s})", .{@errorName(err)});
        return .redraw;
    };
    if (!started) return .ignored;
    _ = renote(session, ui, guard);
    return .redraw;
}

pub fn close(ui: *ui_state.UiState, guard: Guard) void {
    guard.lock();
    defer guard.unlock();
    setOpen(ui, false);
    ui.picker.clearNotice();
}

/// The overlay is owned by the interactive phase it is shown in. Outside one
/// (idle) there is no region to show it in, so there is nothing to set.
fn setOpen(ui: *ui_state.UiState, open_now: bool) void {
    const ix = ui.interaction() orelse return;
    ix.picker_open = open_now;
}

/// Rebuild the snapshot from the kernel: the listing (which may first build
/// the provider host) outside the guard, the snapshot swap under it.
fn refresh(session: routes.Session, ui: *ui_state.UiState, guard: Guard) void {
    publish(ui, session.snapshot(ui.picker.allocator) catch null, guard);
}

pub fn publish(ui: *ui_state.UiState, snapshot: ?offers.Snapshot, guard: Guard) void {
    guard.lock();
    defer guard.unlock();
    if (snapshot) |fresh| ui.picker.publish(fresh, false) else ui.picker.markFailed();
}

/// What the last commit did, a line or two. Stable until the picker is
/// reopened, so the caller can put it into the transcript after the overlay
/// is gone.
pub fn lastNotice(ui: *const ui_state.UiState) []const u8 {
    return ui.picker.notice();
}

pub const Result = enum {
    /// The key changed nothing; the caller may skip the redraw.
    ignored,
    /// State changed; redraw.
    redraw,
    /// A commit landed and the picker closed. `ui.picker.notice()` holds
    /// the line the caller should put into the transcript — a picker that
    /// vanishes without saying which of several same-named routes it chose
    /// leaves the user unable to tell — and a second one naming who bills
    /// the session from now on when that changed (#488).
    committed,
    /// The picker was closed without a commit (Esc, q). The notice says so
    /// and names the model the session stays on, for the transcript: "kept
    /// glm-5.3 · reasoning high".
    cancelled,
};

/// Feed one key.
pub fn onKey(session: routes.Session, ui: *ui_state.UiState, key: Key, guard: Guard) Result {
    const outcome = step: {
        guard.lock();
        defer guard.unlock();
        // The window can have changed since the picker opened; recompute before
        // the key moves the cursor so scrolling uses the current geometry.
        ui.picker.page_rows = pageRowsFor(ui.rows);
        break :step ui.picker.onKey(key);
    };
    switch (outcome) {
        .ignored => return .ignored,
        .redraw => return .redraw,
        .closed => {
            const current = session.current(session.ctx);
            guard.lock();
            defer guard.unlock();
            setOpen(ui, false);
            if (current.model) |model| {
                var level_buf: [48]u8 = undefined;
                ui.picker.setNotice("kept {s}{s}", .{ model, levelNote(current.effort, &level_buf) });
            } else {
                ui.picker.setNotice("no model set", .{});
            }
            return .cancelled;
        },
        .commit => |commit| return apply(session, ui, commit, guard),
        .retry_list => |provider| return retryList(session, ui, provider, guard),
    }
}

pub fn onPaste(ui: *ui_state.UiState, text: []const u8, guard: Guard) void {
    guard.lock();
    defer guard.unlock();
    ui.picker.page_rows = pageRowsFor(ui.rows);
    ui.picker.onPaste(text);
}

fn switchFailed(ui: *ui_state.UiState, guard: Guard, err: anyerror) Result {
    guard.lock();
    defer guard.unlock();
    ui.picker.setNotice("switch failed ({s}); the previous route is still active", .{@errorName(err)});
    return .redraw;
}

/// Commit through the kernel (IO, outside the guard), then say how it went
/// in the picker (under it).
fn apply(session: routes.Session, ui: *ui_state.UiState, commit: picker_mod.Commit, guard: Guard) Result {
    const outcome = session.commit(session.ctx, commit) catch |err| return switchFailed(ui, guard, err);
    switch (outcome) {
        .missing => |setup| {
            guard.lock();
            defer guard.unlock();
            ui.picker.setNotice("no credential for {s}; the previous route is still active", .{setup.provider.slice()});
            ui.picker.enterSetup(setup);
            return .redraw;
        },
        .committed => |accepted| {
            var billed_buf: [160]u8 = undefined;
            const billed = billingNote(if (accepted.billing) |*name| name.slice() else null, &billed_buf);
            guard.lock();
            defer guard.unlock();
            if (accepted.save_failure) |failure| {
                ui.picker.setNotice("switched to {s}, but {s} ({s}){s}", .{
                    accepted.model,
                    saveFailureText(failure),
                    @errorName(failure.reason),
                    billed,
                });
            } else {
                var level_buf: [48]u8 = undefined;
                ui.picker.setNotice("switched to {s} {s}{s}{s}", .{
                    accepted.model,
                    view_mod.scopePhrase(accepted.scope),
                    levelNote(committedLevel(commit), &level_buf),
                    billed,
                });
            }
            setOpen(ui, false);
            return .committed;
        },
        .rejected => |reason| {
            guard.lock();
            defer guard.unlock();
            ui.picker.setNotice("{s}; the previous route is still active", .{rejectionText(reason)});
            return .redraw;
        },
        .conflict => {
            // Another writer moved the configuration under us. Re-read rather
            // than overwrite: last-writer-wins is exactly what the revision
            // check exists to prevent.
            refresh(session, ui, guard);
            guard.lock();
            defer guard.unlock();
            ui.picker.setNotice("configuration changed elsewhere; the list was reloaded", .{});
            return .redraw;
        },
    }
}

/// " · reasoning high" for a level a route was committed with or the
/// session runs at, "" for none.
const Effort = @import("metacodes-base").util.reasoning_effort.ReasoningEffort;

fn levelNote(level: ?Effort, buf: []u8) []const u8 {
    const effort = level orelse return "";
    if (!effort.active()) return "";
    return std.fmt.bufPrint(buf, " · reasoning {s}", .{effort.name()}) catch "";
}

/// The reasoning level a commit carries, if any.
fn committedLevel(commit: picker_mod.Commit) ?Effort {
    const value = commit.controls.get("reasoning_effort") orelse return null;
    return Effort.parse(value.text.slice());
}

fn billingNote(provider_name: ?[]const u8, buf: []u8) []const u8 {
    const name = provider_name orelse return "";
    return std.fmt.bufPrint(buf, "\nfrom now on billed to your {s} account", .{name}) catch "";
}

pub fn saveFailureText(failure: routes.SaveFailure) []const u8 {
    return switch (failure.target) {
        .session => "the route was not saved for /resume",
        .default => "the new default was not saved",
        .resume_override => "the default was saved and /resume may still use the previous route",
    };
}

fn rejectionText(reason: routes.Refusal) []const u8 {
    return switch (reason) {
        .route_gone => "that route is no longer offered",
        .no_match => "no route matches that selection",
        .policy => "every candidate route was rejected by the route policy",
        .controls => "the selected options are not supported by that route",
    };
}

// ── `/model use <id>` compatibility ──────────────────────────────────────────

pub const MAX_CANDIDATES: usize = 6;

pub const UseOutcome = union(enum) {
    switched: ?routes.SaveFailure,
    ambiguous: struct {
        ids: [MAX_CANDIDATES]@FieldType(picker_mod.OfferId, "bytes"),
        len: usize,
        total: usize,
    },
    not_in_catalog,
    failed: []const u8,
};

pub fn useSelector(session: routes.Session, selector: []const u8) UseOutcome {
    var ids: [MAX_CANDIDATES]@FieldType(picker_mod.OfferId, "bytes") = undefined;
    const outcome = session.select(session.ctx, selector, &ids) catch |err| return .{ .failed = @errorName(err) };
    return switch (outcome) {
        .not_in_catalog => .not_in_catalog,
        .ambiguous => |total| .{ .ambiguous = .{ .ids = ids, .len = @min(total, ids.len), .total = total } },
        .switched => |failure| .{ .switched = failure },
        .rejected => |reason| .{ .failed = rejectionText(reason) },
        .conflict => .{ .failed = "the configuration changed while committing; try again" },
    };
}
