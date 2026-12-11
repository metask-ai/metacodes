const std = @import("std");
const UiRequest = @import("types.zig").UiRequest;

/// The named UiRequest kinds, in UiRequest's order. `custom` is not one:
/// custom kinds are declared one by one, with their version.
pub const NamedKind = enum { ask_question, permission };

pub const EventTag = @import("types.zig").EventTag;

comptime {
    var named: usize = 0;
    for (std.meta.fields(UiRequest)) |field| {
        if (std.mem.eql(u8, field.name, "custom")) continue;
        if (named >= std.meta.fields(NamedKind).len or !std.mem.eql(u8, std.meta.fields(NamedKind)[named].name, field.name))
            @compileError("NamedKind is out of step with UiRequest at ." ++ field.name);
        named += 1;
    }
    if (named != std.meta.fields(NamedKind).len) @compileError("NamedKind names a kind UiRequest does not have");
}

/// Bounds of a frame, so a declaration cannot grow the journal without limit.
pub const MAX_FRAME_BYTES: usize = 64 * 1024;
pub const MAX_UI_REQUESTS: usize = 32;
pub const MAX_CUSTOM_KINDS: usize = 64;
pub const MAX_EVENTS: usize = 256;
/// Longest name accepted in `ui_requests` or `events`, known or not.
pub const MAX_NAME_BYTES: usize = 128;
/// Longest `<name>` of a versioned custom kind.
pub const MAX_CUSTOM_NAME_BYTES: usize = 64;

/// A frontend's declaration. Slices belong to the `Declaration` holding it.
pub const Capabilities = struct {
    named: std.EnumSet(NamedKind),
    /// Versioned custom kinds (`isVersionedKind`), distinct, in frame order.
    custom: []const []const u8,
    /// CoreEvent tags the frontend consumes; null when the frame did not say.
    /// Diagnostics only: it never filters the journal or changes routing.
    events: ?std.EnumSet(EventTag),
};

/// A parsed capability frame: the capabilities and the names this core did
/// not know, all owned by `arena`.
pub const Declaration = struct {
    arena: std.heap.ArenaAllocator,
    capabilities: Capabilities,
    ignored_ui_requests: []const []const u8,
    ignored_events: []const []const u8,

    pub fn deinit(self: *Declaration) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

/// Why a request was not announced (`ui_request_unavailable.reason`).
pub const Unavailable = enum {
    /// A named kind the declaration does not list.
    kind_not_declared,
    /// A versioned custom kind the declaration does not list.
    custom_kind_not_declared,
    /// A custom kind without `@<major>`, which no declaration can list.
    custom_kind_unversioned,
};

pub const Route = union(enum) {
    /// Announce the request and wait for the frontend's answer.
    deliver,
    /// Answer `RequestOutcome.unavailable` now; the frontend never sees it.
    unavailable: Unavailable,
};

/// How a request is routed to a frontend that declared `capabilities`, or to
/// one that declared nothing (null), which receives everything.
pub fn route(capabilities: ?*const Capabilities, request: *const UiRequest) Route {
    const declared = capabilities orelse return .deliver;
    switch (request.*) {
        .custom => |custom| {
            if (!isVersionedKind(custom.kind)) return .{ .unavailable = .custom_kind_unversioned };
            for (declared.custom) |kind| {
                if (std.mem.eql(u8, kind, custom.kind)) return .deliver;
            }
            return .{ .unavailable = .custom_kind_not_declared };
        },
        else => {
            // Every non-custom tag is a NamedKind (checked above).
            const kind = std.meta.stringToEnum(NamedKind, @tagName(request.*)).?;
            return if (declared.named.contains(kind)) .deliver else .{ .unavailable = .kind_not_declared };
        },
    }
}

/// `<name>@<major>`: name `[a-z0-9][a-z0-9_.-]*` of at most
/// MAX_CUSTOM_NAME_BYTES, major a decimal u32 >= 1 without a leading zero.
pub fn isVersionedKind(kind: []const u8) bool {
    const at = std.mem.indexOfScalar(u8, kind, '@') orelse return false;
    const name = kind[0..at];
    const major = kind[at + 1 ..];
    if (name.len == 0 or name.len > MAX_CUSTOM_NAME_BYTES) return false;
    if (!isLowerAlnum(name[0])) return false;
    for (name) |c| {
        if (!(isLowerAlnum(c) or c == '_' or c == '.' or c == '-')) return false;
    }
    if (major.len == 0 or major[0] == '0') return false;
    for (major) |c| {
        if (!std.ascii.isDigit(c)) return false;
    }
    _ = std.fmt.parseInt(u32, major, 10) catch return false;
    return true;
}

fn isLowerAlnum(c: u8) bool {
    return std.ascii.isDigit(c) or (c >= 'a' and c <= 'z');
}
