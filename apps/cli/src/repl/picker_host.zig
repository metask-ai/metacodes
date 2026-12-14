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
const account = @import("tui/account_menu.zig");
const model_command = @import("model_command.zig");
const app_mod = @import("metacodes-runner").app_root;
const ui_state = @import("tui/ui_state.zig");
const picker_catalog = @import("picker_catalog.zig");
const picker_mod = picker_catalog.model;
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

fn named(comptime Target: type, value: anytype) Target {
    return switch (value) {
        inline else => |tag| @field(Target, @tagName(tag)),
    };
}

fn optionalText(arena: std.mem.Allocator, text: ?[]const u8) !?[]const u8 {
    return if (text) |bytes| try arena.dupe(u8, bytes) else null;
}

pub fn snapshotOf(gpa: std.mem.Allocator, listing: *const app_mod.App.ModelListing) !picker_catalog.Snapshot {
    const page = listing.listed orelse return error.CatalogUnavailable;
    var storage = std.heap.ArenaAllocator.init(gpa);
    errdefer storage.deinit();
    const arena = storage.allocator();
    const offers = try arena.alloc(picker_mod.OfferSummary, page.offers.len);
    for (page.offers, offers) |*source, *offer| {
        const controls = try arena.alloc(picker_catalog.ControlSpec, source.controls.len);
        for (source.controls, controls) |*spec, *control| {
            const values = try arena.alloc([]const u8, spec.allowed_values.len);
            for (spec.allowed_values, values) |value, *target| target.* = try arena.dupe(u8, value);
            control.* = .{
                .id = try arena.dupe(u8, spec.id),
                .label = try arena.dupe(u8, spec.label),
                .kind = named(@FieldType(picker_catalog.ControlSpec, "kind"), spec.kind),
                .allowed_values = values,
                .default_value = if (spec.default_value) |*v| switch (v.*) {
                    .text => |*text| try arena.dupe(u8, text.slice()),
                    else => null,
                } else null,
                .cost_latency_warning = try optionalText(arena, spec.cost_latency_warning),
            };
        }
        offer.* = .{
            .offer_id = .{ .bytes = source.offer_id.render() },
            .offer_revision = source.offer_revision,
            .provider_id = try .parse(source.provider_id.slice()),
            .channel_id = try .parse(source.channel_id.slice()),
            .display_name = try arena.dupe(u8, source.display_name),
            .request_model_id = try arena.dupe(u8, source.request_model_id),
            .canonical_model_id = try optionalText(arena, source.canonical_model_id),
            .protocol = try arena.dupe(u8, source.protocol),
            .credential_ref = if (source.credential_ref) |*ref| try picker_mod.Slug.parse(ref.slice()) else null,
            .region = try optionalText(arena, source.region),
            .plan = try optionalText(arena, source.plan),
            .limits = .{ .context_window = source.limits.context_window },
            .price = if (source.quote.priced()) |price| .{
                .currency = try .parse(price.currency.slice()),
                .billing_unit = named(@FieldType(picker_catalog.Price, "billing_unit"), price.billing_unit),
                .input_price_micros = price.input_price_micros,
                .output_price_micros = price.output_price_micros,
                .estimated = price.estimated,
            } else null,
            .controls = controls,
        };
    }
    const notes = try arena.alloc(picker_mod.ProviderNote, listing.notes.items.len);
    for (listing.notes.items, notes) |*source, *note| {
        note.* = .init(try .parse(source.provider.slice()), source.name(), named(picker_mod.ProviderNote.Origin, source.origin));
    }
    const ready = try arena.dupe(bool, listing.ready.items);
    return .{
        .arena = storage,
        .offers = offers,
        .notes = notes,
        .ready = ready,
        .current = if (listing.current) |id| .{ .bytes = id.render() } else null,
    };
}

pub fn listNote(app: *const app_mod.App, now: i64) ?picker_mod.ListNote {
    const note = app.openRouterListNote(now) orelse return null;
    return .init(picker_mod.Slug.parse(note.provider.slice()) catch return null, note.name(), switch (note.state) {
        .downloading => |bytes| .{ .downloading = bytes },
        .failed => |failure| .{ .failed = named(picker_mod.ListNote.Failure, failure) },
    });
}

pub fn selection(commit: picker_mod.Commit) !app_mod.App.ModelCommit {
    var request = try app_mod.App.ModelCommit.init(commit.offer_id.slice(), commit.offer_revision, named(@FieldType(app_mod.App.ModelCommit, "scope"), commit.scope));
    for (&commit.controls.choices) |*slot| {
        if (slot.*) |*choice| try request.setControl(choice.id.slice(), choice.text.slice());
    }
    return request;
}

pub fn liveSnapshot(app: *app_mod.App, allocator: std.mem.Allocator) !picker_catalog.Snapshot {
    var listing = try app.listModelOffers();
    defer listing.deinit(app.allocator);
    return snapshotOf(allocator, &listing);
}

pub fn open(app: *app_mod.App, ui: *ui_state.UiState, guard: Guard) void {
    openPicker(app, ui, guard, null);
}

pub fn openAfterLogin(app: *app_mod.App, ui: *ui_state.UiState, guard: Guard, free: bool) void {
    openPicker(app, ui, guard, if (free) ":free" else "");
}

fn openPicker(app: *app_mod.App, ui: *ui_state.UiState, guard: Guard, login_filter: ?[]const u8) void {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&path_buf);
    const guide = app.credentialGuide(fixed.allocator()) catch app_mod.App.CredentialGuide{};
    const snapshot = liveSnapshot(app, ui.picker.allocator) catch null;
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
    if (app.config.reasoning_effort) |effort| ui.picker.presetControl("reasoning_effort", effort.name());
    ui.picker.page_rows = pageRowsFor(ui.rows);
    // A sign-in that goes on to choosing a model (`/login openrouter`) said
    // how; the user's own `/model` and Ctrl+O open as they always have.
    if (login_filter) |filter| {
        ui.picker.presetScope(.global);
        if (filter.len > 0) ui.picker.presetFilter(filter);
    }
    _ = ui.picker.setListNote(listNote(app, util_time.nowMs()));
    setOpen(ui, true);
}

pub fn keep(app: *app_mod.App, ui: *ui_state.UiState, guard: Guard) void {
    const snapshot = liveSnapshot(app, ui.picker.allocator) catch null;
    guard.lock();
    defer guard.unlock();
    if (snapshot) |fresh| ui.picker.publish(fresh, false) else ui.picker.markFailed();
    ui.picker.page_rows = pageRowsFor(ui.rows);
    _ = ui.picker.setListNote(listNote(app, util_time.nowMs()));
    setOpen(ui, true);
}

pub fn pollCatalogs(app: *app_mod.App, ui: *ui_state.UiState, guard: Guard) bool {
    const router = app.takeOpenRouterRefresh(util_time.nowMs());
    const keys = app.takeApiKeyCatalog();
    const models = app.takeModelsRefresh();
    const metask = app.takeMetaskSessionList();
    const interaction = ui.interactionConst() orelse return false;
    if (!interaction.picker_open) return keys or models or metask;
    if (router.listed or models or metask) {
        relist(app, ui, guard);
        return true;
    }
    return renote(app, ui, guard) or keys;
}

pub fn relist(app: *app_mod.App, ui: *ui_state.UiState, guard: Guard) void {
    refresh(app, ui, guard);
    _ = renote(app, ui, guard);
}

pub fn renote(app: *app_mod.App, ui: *ui_state.UiState, guard: Guard) bool {
    const now = util_time.nowMs();
    app.sampleOpenRouterProgress(now);
    const note = listNote(app, now);
    guard.lock();
    defer guard.unlock();
    return ui.picker.setListNote(note);
}

fn retryList(app: *app_mod.App, ui: *ui_state.UiState, provider: picker_mod.Slug, guard: Guard) Result {
    if (!provider.eqlText("openrouter")) return .ignored;
    app.startOpenRouterRefresh(true) catch |err| {
        guard.lock();
        defer guard.unlock();
        ui.picker.setNotice("the download did not start ({s})", .{@errorName(err)});
        return .redraw;
    };
    _ = renote(app, ui, guard);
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
fn refresh(app: *app_mod.App, ui: *ui_state.UiState, guard: Guard) void {
    publish(ui, liveSnapshot(app, ui.picker.allocator) catch null, guard);
}

pub fn publishListing(ui: *ui_state.UiState, listing: *const app_mod.App.ModelListing, guard: Guard) void {
    publish(ui, snapshotOf(ui.picker.allocator, listing) catch null, guard);
}

fn publish(ui: *ui_state.UiState, snapshot: ?picker_catalog.Snapshot, guard: Guard) void {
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
pub fn onKey(app: *app_mod.App, ui: *ui_state.UiState, key: Key, guard: Guard) Result {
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
            close(ui, guard);
            guard.lock();
            defer guard.unlock();
            if (app.unbound() != null) {
                ui.picker.setNotice("no model set", .{});
            } else {
                var level_buf: [48]u8 = undefined;
                ui.picker.setNotice("kept {s}{s}", .{ app.activeModel(), levelNote(app.config.reasoning_effort, &level_buf) });
            }
            return .cancelled;
        },
        .commit => |commit| return apply(app, ui, commit, guard),
        .retry_list => |provider| return retryList(app, ui, provider, guard),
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
fn apply(app: *app_mod.App, ui: *ui_state.UiState, commit: picker_mod.Commit, guard: Guard) Result {
    // Who bills the session before the commit, to say so when it changes.
    const request = selection(commit) catch |err| return switchFailed(ui, guard, err);
    const provider = app.selectionProvider(request.offer_id);
    var billed_buf: [160]u8 = undefined;
    const billed = billingNote(if (provider) |info| info.new_billing_name else null, &billed_buf);
    const outcome = app.commitModelSelection(request) catch |err| {
        // issue #33: the route resolved; what is missing is a credential for
        // its provider. The picker listed it as ready, so the credential went
        // away since it opened: show where it goes (#483, #488). No sign-in
        // starts here.
        if (err == error.MissingCredentials) if (provider) |info| {
            guard.lock();
            defer guard.unlock();
            ui.picker.setNotice("no credential for {s}; the previous route is still active", .{info.setup.provider.slice()});
            ui.picker.enterSetup(.{
                .provider = picker_mod.Slug.parse(info.setup.provider.slice()) catch return .redraw,
                .variable = info.setup.variable,
                .sign_in = info.setup.sign_in,
            });
            return .redraw;
        };
        return switchFailed(ui, guard, err);
    };
    switch (outcome) {
        .committed => |accepted| {
            guard.lock();
            defer guard.unlock();
            if (accepted.save_failure) |failure| {
                ui.picker.setNotice("switched to {s}, but {s} ({s}){s}", .{
                    app.activeModel(),
                    saveFailureText(failure),
                    @errorName(failure.reason),
                    billed,
                });
            } else {
                var level_buf: [48]u8 = undefined;
                ui.picker.setNotice("switched to {s} {s}{s}{s}", .{
                    app.activeModel(),
                    view_mod.scopePhrase(named(picker_mod.Scope, accepted.scope)),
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
            refresh(app, ui, guard);
            guard.lock();
            defer guard.unlock();
            ui.picker.setNotice("configuration changed elsewhere; the list was reloaded", .{});
            return .redraw;
        },
    }
}

/// " · reasoning high" for a level a route was committed with or the
/// session runs at, "" for none.
const Effort = @typeInfo(@FieldType(@FieldType(app_mod.App, "config"), "reasoning_effort")).optional.child;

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

pub fn saveFailureText(failure: app_mod.App.ModelResult.SaveFailure) []const u8 {
    return switch (failure.target) {
        .session => "the route was not saved for /resume",
        .default => "the new default was not saved",
        .resume_override => "the default was saved and /resume may still use the previous route",
    };
}

fn rejectionText(reason: app_mod.App.ModelResult.Refusal) []const u8 {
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
    switched: ?app_mod.App.ModelResult.SaveFailure,
    ambiguous: struct {
        ids: [MAX_CANDIDATES]@FieldType(picker_mod.OfferId, "bytes"),
        len: usize,
        total: usize,
    },
    not_in_catalog,
    failed: []const u8,
};

pub fn useSelector(app: *app_mod.App, selector: []const u8) UseOutcome {
    var ids: [MAX_CANDIDATES]@FieldType(picker_mod.OfferId, "bytes") = undefined;
    const outcome = app.useModelSelector(selector, &ids) catch |err| return .{ .failed = @errorName(err) };
    return switch (outcome) {
        .not_in_catalog => .not_in_catalog,
        .ambiguous => |total| .{ .ambiguous = .{ .ids = ids, .len = @min(total, ids.len), .total = total } },
        .result => |result| switch (result) {
            .committed => |applied| .{ .switched = applied.save_failure },
            .rejected => |reason| .{ .failed = rejectionText(reason) },
            .conflict => .{ .failed = "the configuration changed while committing; try again" },
        },
    };
}

pub const AccountMenu = account.Source;

pub fn accountMenu(app: *const app_mod.App) AccountMenu {
    return .{ .ctx = app, .keys = keyPage, .models = modelPage, .reasoning = reasoningMenu };
}

fn keyPage(ctx: *const anyopaque, selected: usize) account.Page(account.Key) {
    const app: *const app_mod.App = @ptrCast(@alignCast(ctx));
    const entries = app.api_key_catalog.entries.items;
    var page = account.Page(account.Key).init(entries.len, entries.len == 0 and app.apiKeyCatalogLoading(), selected);
    for (entries[page.window.top..page.window.end], 0..) |key, i| {
        page.rows[i] = .{ .label = key.label, .group = key.group, .suffix = key.suffix };
    }
    return page;
}

fn modelPage(ctx: *const anyopaque, selected: usize) account.Page(account.Model) {
    const app: *const app_mod.App = @ptrCast(@alignCast(ctx));
    const entries = app.api_client.catalog.entries.items;
    var page = account.Page(account.Model).init(entries.len, entries.len == 0 and app.modelsRefreshRunning(), selected);
    for (entries[page.window.top..page.window.end], 0..) |entry, i| {
        page.rows[i] = .{
            .model_id = entry.model_id,
            .current = std.mem.eql(u8, entry.model_id, app.activeModel()),
            .max_input_tokens = entry.max_input_tokens,
            .max_tokens = entry.max_tokens,
        };
        inline for (std.meta.tags(model_command.Capability)) |cap| {
            if (model_command.supports(app, entry.model_id, cap)) page.rows[i].capabilities.insert(cap);
        }
    }
    return page;
}

fn reasoningMenu(ctx: *const anyopaque, index: usize) account.Reasoning {
    const app: *const app_mod.App = @ptrCast(@alignCast(ctx));
    const entries = app.api_client.catalog.entries.items;
    if (index >= entries.len) return .{};
    const choices = entries[index].menuReasoningChoices();
    var menu = account.Reasoning{ .model_id = entries[index].model_id, .len = choices.len };
    comptime std.debug.assert(choices.buffer.len <= menu.labels.len);
    for (choices.slice(), 0..) |choice, i| menu.labels[i] = choice.label;
    return menu;
}
