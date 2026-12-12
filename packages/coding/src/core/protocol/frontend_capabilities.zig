//! What a cross-process frontend can render, as its capability frame declared
//! it (doc/WIRE_PROTOCOL.md §2), and the routing that follows from it: a UI
//! request the declaration excludes is answered `unavailable` at once instead
//! of being announced to a frontend that would fail it.
//!
//! wire.zig reads and writes the frame; this module holds the decoded value,
//! the custom-kind grammar and the routing rule. A Host keeps one `Slot` per
//! Session. An empty Slot (nothing declared) routes every request, which is
//! how every frontend was routed before the exchange existed; in-process
//! backends never fill one.

const std = @import("std");
const sync = @import("platform").sync;
const shared = @import("metacodes-base").wire_v1.frontend_capabilities;
const ui_event = @import("metacodes-guard").core.protocol.ui_event;
const ui_request = @import("metacodes-guard").core.protocol.ui_request;

const UiRequest = ui_request.UiRequest;

pub const NamedKind = shared.NamedKind;
pub const EventTag = std.meta.Tag(ui_event.CoreEvent);
pub const MAX_FRAME_BYTES = shared.MAX_FRAME_BYTES;
pub const MAX_UI_REQUESTS = shared.MAX_UI_REQUESTS;
pub const MAX_CUSTOM_KINDS = shared.MAX_CUSTOM_KINDS;
pub const MAX_EVENTS = shared.MAX_EVENTS;
pub const MAX_NAME_BYTES = shared.MAX_NAME_BYTES;
pub const MAX_CUSTOM_NAME_BYTES = shared.MAX_CUSTOM_NAME_BYTES;
pub const Capabilities = shared.Capabilities;
pub const Declaration = shared.Declaration;
pub const Unavailable = shared.Unavailable;
pub const Route = shared.Route;
pub const route = shared.route;
pub const isVersionedKind = shared.isVersionedKind;

/// The declaration in force for one Session, shared between the thread that
/// installs a frame and the threads that route requests.
pub const Slot = struct {
    mutex: sync.Mutex = .{},
    /// Null until the first accepted frame.
    current: ?*Installed = null,

    const Installed = struct {
        declaration: Declaration,
        /// The `capabilities_accepted` line, reported by `acceptedLine`.
        accepted_line: []u8,
    };

    pub fn deinit(self: *Slot, gpa: std.mem.Allocator) void {
        if (self.current) |installed| destroy(gpa, installed);
        self.current = null;
    }

    /// Replaces the declaration in force. Takes `declaration` and
    /// `accepted_line` (owned by `gpa`) on success; on error the caller
    /// still owns both.
    pub fn install(self: *Slot, gpa: std.mem.Allocator, declaration: Declaration, accepted_line: []u8) error{OutOfMemory}!void {
        const installed = try gpa.create(Installed);
        installed.* = .{ .declaration = declaration, .accepted_line = accepted_line };
        self.mutex.lock();
        const previous = self.current;
        self.current = installed;
        self.mutex.unlock();
        if (previous) |old| destroy(gpa, old);
    }

    pub fn route(self: *Slot, request: *const UiRequest) Route {
        self.mutex.lock();
        defer self.mutex.unlock();
        const installed = self.current orelse return .deliver;
        return routeDeclared(&installed.declaration.capabilities, request);
    }

    /// A copy of the `capabilities_accepted` line in force, owned by
    /// `allocator`, or null while nothing was declared.
    pub fn acceptedLine(self: *Slot, allocator: std.mem.Allocator) error{OutOfMemory}!?[]u8 {
        self.mutex.lock();
        defer self.mutex.unlock();
        const installed = self.current orelse return null;
        return try allocator.dupe(u8, installed.accepted_line);
    }

    fn destroy(gpa: std.mem.Allocator, installed: *Installed) void {
        installed.declaration.deinit();
        gpa.free(installed.accepted_line);
        gpa.destroy(installed);
    }
};

/// The module's `route`, which `Slot.route` shadows inside `Slot`.
const routeDeclared = route;

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;

test "isVersionedKind: name@major, lowercase name, major from 1 without a leading zero" {
    const good = [_][]const u8{ "video_timeline@1", "diff-review.v@42", "a@4294967295", "0x@7" };
    for (good) |kind| try testing.expect(isVersionedKind(kind));
    const bad = [_][]const u8{
        "video_timeline", "video_timeline@", "@1",      "Video@1",  "video@0", "video@01",
        "video@+1",       "video@1.2",       "video@x", "_video@1", "a b@1",   "video@4294967296",
        "a@1@2",
    };
    for (bad) |kind| try testing.expect(!isVersionedKind(kind));
    try testing.expect(isVersionedKind("a" ** MAX_CUSTOM_NAME_BYTES ++ "@1"));
    try testing.expect(!isVersionedKind("a" ** (MAX_CUSTOM_NAME_BYTES + 1) ++ "@1"));
}

test "route: an undeclared frontend receives every request, a declared one only what it lists" {
    const options = [_]ui_request.AskOption{.{ .label = "Yes", .description = "" }};
    const questions = [_]ui_request.AskQuestion{.{ .question = "Q?", .header = "q", .multi = false, .options = &options }};
    const ask = UiRequest{ .ask_question = &questions };
    const permission = UiRequest{ .permission = .{ .tool = "Bash", .args = "{}" } };
    const timeline_v1 = UiRequest{ .custom = .{ .kind = "video_timeline@1", .payload_json = "{}" } };
    const timeline_v2 = UiRequest{ .custom = .{ .kind = "video_timeline@2", .payload_json = "{}" } };
    const unversioned = UiRequest{ .custom = .{ .kind = "video_timeline", .payload_json = "{}" } };

    for ([_]*const UiRequest{ &ask, &permission, &timeline_v1, &timeline_v2, &unversioned }) |request| {
        try testing.expectEqual(Route.deliver, route(null, request));
    }

    var named = std.EnumSet(NamedKind).initEmpty();
    named.insert(.permission);
    const declared = Capabilities{ .named = named, .custom = &.{"video_timeline@1"}, .events = null };
    try testing.expectEqual(Route.deliver, route(&declared, &permission));
    try testing.expectEqual(Route{ .unavailable = .kind_not_declared }, route(&declared, &ask));
    try testing.expectEqual(Route.deliver, route(&declared, &timeline_v1));
    try testing.expectEqual(Route{ .unavailable = .custom_kind_not_declared }, route(&declared, &timeline_v2));
    try testing.expectEqual(Route{ .unavailable = .custom_kind_unversioned }, route(&declared, &unversioned));

    const nothing = Capabilities{ .named = std.EnumSet(NamedKind).initEmpty(), .custom = &.{}, .events = null };
    try testing.expectEqual(Route{ .unavailable = .kind_not_declared }, route(&nothing, &permission));
}

test "Slot: empty routes everything; install replaces the declaration and frees the previous one" {
    const gpa = testing.allocator;
    var slot = Slot{};
    defer slot.deinit(gpa);
    const custom = UiRequest{ .custom = .{ .kind = "form@1", .payload_json = "{}" } };
    try testing.expectEqual(Route.deliver, slot.route(&custom));
    try testing.expectEqual(@as(?[]u8, null), try slot.acceptedLine(gpa));

    for ([_][]const []const u8{ &.{}, &.{"form@1"} }, 0..) |kinds, round| {
        var declaration = Declaration{
            .arena = std.heap.ArenaAllocator.init(gpa),
            .capabilities = undefined,
            .ignored_ui_requests = &.{},
            .ignored_events = &.{},
        };
        const owned = try declaration.arena.allocator().alloc([]const u8, kinds.len);
        for (kinds, owned) |kind, *copy| copy.* = try declaration.arena.allocator().dupe(u8, kind);
        declaration.capabilities = .{ .named = std.EnumSet(NamedKind).initEmpty(), .custom = owned, .events = null };
        const line = try std.fmt.allocPrint(gpa, "accepted {d}", .{round});
        try slot.install(gpa, declaration, line);
    }
    try testing.expectEqual(Route.deliver, slot.route(&custom));
    const line = (try slot.acceptedLine(gpa)).?;
    defer gpa.free(line);
    try testing.expectEqualStrings("accepted 1", line);
}
