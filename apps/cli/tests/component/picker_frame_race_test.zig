//! L2: the model picker is written by one thread while frames drawn on other
//! threads read it (#328 review). During a reply the keyboard watcher is the
//! picker's writer; the agent thread's text frames and the merge window's
//! timer draw the open picker under the region lock. picker_host takes that
//! lock (its `Guard`) for every in-memory write and for nothing else.
//!
//! Contracts:
//!   - a catalog refresh racing frames that draw the open picker never shows
//!     a frame half a snapshot old: before the guard, `adopt` cleared and
//!     refilled the offer list while the view indexed it by the previous
//!     list's rows (an out-of-bounds panic in a safe build);
//!   - a picker write waits for a frame being drawn (the region lock is held)
//!     and lands after it.

const std = @import("std");
const cc = @import("cc");
const app_mod = @import("metacodes-runner").app_root;
const harness = @import("region_harness.zig");

const testing = std.testing;
const gpa = testing.allocator;
const picker_host = cc.repl_picker_host;
const App = app_mod.App;

/// The kernel's listing, and the same listing cut to its first offer: adopting
/// them in turn shrinks and grows the picker's offer list.
const Listings = struct {
    full: App.ModelListing,
    one: App.ModelListing,

    fn init(app: *App) !Listings {
        var full = try app.listModelOffers();
        errdefer full.deinit(app.allocator);
        const page = full.listed orelse return error.CatalogNotListed;
        if (page.offers.len < 2) return error.CatalogTooSmall;
        var cut = page;
        cut.offers = page.offers[0..1];
        // `one` borrows `full`'s buffer: only `full` owns it.
        return .{ .full = full, .one = .{ .listed = cut, .current = full.current } };
    }

    fn deinit(self: *Listings, allocator: std.mem.Allocator) void {
        self.full.deinit(allocator);
    }
};

test "picker: a catalog refresh racing frames that draw the open picker" {
    const fx = try harness.AppFixture.create(gpa);
    defer fx.destroy();
    const t = try harness.Term.create(gpa, .{ .rows = 30, .cols = 100 });
    defer t.destroy();
    const r = &t.region;
    const guard = picker_host.Guard.of(r);

    r.enterGenerating(null);
    picker_host.open(fx.app.modelRoutes(), &r.ui, guard);
    try testing.expect(r.pickerOpen());
    var listings = try Listings.init(fx.app);
    defer listings.deinit(fx.app.allocator);

    const Writer = struct {
        fn run(ui: *cc.tui_ui_state.UiState, l: *Listings, g: picker_host.Guard, done: *std.atomic.Value(bool)) void {
            var i: usize = 0;
            while (!done.load(.acquire)) : (i += 1) {
                picker_host.publish(ui, app_mod.ModelRoutes.snapshotOf(gpa, if (i % 2 == 0) &l.one else &l.full) catch null, g);
            }
        }
    };
    var done = std.atomic.Value(bool).init(false);
    const writer = try std.Thread.spawn(.{}, Writer.run, .{ &r.ui, &listings, guard, &done });
    // The frames a reply draws while the watcher refreshes the catalog.
    for (0..400) |_| r.tickSpinner();
    done.store(true, .release);
    writer.join();

    // Settle on the full list: the last frame shows it, with nothing torn.
    picker_host.publish(&r.ui, app_mod.ModelRoutes.snapshotOf(gpa, &listings.full) catch null, guard);
    r.tickSpinner();
    try t.sync();
    try testing.expect(r.pickerOpen());
    try testing.expectEqual(listings.full.listed.?.offers.len, r.ui.picker.snapshot.offers.len);
    r.leaveGenerating();
}

test "picker: a write waits for the frame being drawn" {
    const fx = try harness.AppFixture.create(gpa);
    defer fx.destroy();
    const t = try harness.Term.create(gpa, .{ .rows = 30, .cols = 100 });
    defer t.destroy();
    const r = &t.region;
    const guard = picker_host.Guard.of(r);

    r.enterGenerating(null);
    picker_host.open(fx.app.modelRoutes(), &r.ui, guard);
    const cursor_before = r.ui.picker.cursor;

    const Key = struct {
        fn run(app: *App, region: *harness.RenderRegion, g: picker_host.Guard, landed: *std.atomic.Value(bool)) void {
            _ = picker_host.onKey(app.modelRoutes(), &region.ui, .down, g);
            landed.store(true, .release);
        }
    };
    var landed = std.atomic.Value(bool).init(false);
    // Another thread is mid-frame: it holds the region lock.
    r.lockUi();
    const key = std.Thread.spawn(.{}, Key.run, .{ fx.app, r, guard, &landed }) catch |err| {
        r.unlockUi();
        return err;
    };
    @import("platform").sync.sleepMs(50);
    const early = landed.load(.acquire);
    const cursor_during = r.ui.picker.cursor;
    r.unlockUi();
    key.join();

    try testing.expect(!early); // the key did not land while the frame held the lock
    try testing.expectEqual(cursor_before, cursor_during);
    try testing.expect(landed.load(.acquire));
    try testing.expect(r.ui.picker.cursor != cursor_before); // and moved the cursor after it
    r.leaveGenerating();
}

test "picker: a second terminal cannot reset a browse handed to the next phase" {
    const fx = try harness.AppFixture.create(gpa);
    defer fx.destroy();
    var first: cc.tui_ui_state.UiState = .{ .picker = .init(gpa) };
    defer first.picker.deinit();
    var second: cc.tui_ui_state.UiState = .{ .picker = .init(gpa) };
    defer second.picker.deinit();
    first.enter(.{ .input = .{ .slash_catalog = .builtin } });
    picker_host.open(fx.app.modelRoutes(), &first, .unguarded);
    picker_host.onPaste(&first, "glm", .unguarded);
    _ = picker_host.onKey(fx.app.modelRoutes(), &first, .cycle_scope, .unguarded);
    first.enter(.idle);
    picker_host.open(fx.app.modelRoutes(), &second, .unguarded);
    try testing.expectEqualStrings("", second.picker.filter());
    first.enter(.{ .generating = .{ .verb = "working", .start_ms = 0 } });
    picker_host.keep(fx.app.modelRoutes(), &first, .unguarded);
    try testing.expect(first.interaction().?.picker_open);
    try testing.expectEqualStrings("glm", first.picker.filter());
    try testing.expectEqual(.global, first.picker.scope);
}

test "picker: refreshing the source cannot rewrite the displayed account, control or selection" {
    const fx = try harness.AppFixture.create(gpa);
    defer fx.destroy();
    var listing = try fx.app.listModelOffers();
    defer listing.deinit(fx.app.allocator);
    const source = &listing.page.items[0];
    var model = "relay-model".*;
    var level = "high".*;
    source.request_model_id = &model;
    source.credential_ref = try @typeInfo(@TypeOf(source.credential_ref)).optional.child.parse("personal");
    source.controls = &.{.{ .id = "reasoning_effort", .label = "Reasoning", .kind = .enumeration, .allowed_values = &.{&level} }};
    source.offer_revision = 17;
    listing.current = source.offer_id;
    listing.ready.items[0] = true;
    var page = listing.listed.?;
    page.offers = page.offers[0..1];
    listing.listed = page;

    var ui: cc.tui_ui_state.UiState = .{ .picker = .init(gpa) };
    defer ui.picker.deinit();
    picker_host.publish(&ui, app_mod.ModelRoutes.snapshotOf(gpa, &listing) catch null, .unguarded);
    @memset(&model, 'x');
    @memset(&level, 'x');
    source.credential_ref = null;
    source.offer_revision += 1;
    listing.ready.items[0] = false;

    const displayed = ui.picker.focusedOffer() orelse return error.NoFocusedRoute;
    try testing.expectEqualStrings("relay-model", displayed.request_model_id);
    try testing.expectEqualStrings("personal", displayed.credential_ref.?.slice());
    ui.picker.presetControl("reasoning_effort", "high");
    ui.picker.presetScope(.once);
    const request = try app_mod.ModelRoutes.selection(ui.picker.onKey(.enter).commit);
    try testing.expect(request.offer_id.eql(source.offer_id));
    try testing.expectEqual(17, request.offer_revision);
    try testing.expectEqual(.once, request.scope);
    try testing.expectEqualStrings("high", request.controls.get("reasoning_effort").?.text.slice());
}
