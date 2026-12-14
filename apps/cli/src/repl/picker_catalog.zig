const std = @import("std");

pub const model = @import("model_picker.zig").ModelPicker(@This());

fn Text(comptime capacity: usize) type {
    return struct {
        bytes: [capacity]u8 = undefined,
        len: usize,
        const Self = @This();

        pub fn parse(text: []const u8) error{TextTooLong}!Self {
            if (text.len > capacity) return error.TextTooLong;
            var out = Self{ .len = text.len };
            @memcpy(out.bytes[0..text.len], text);
            return out;
        }

        pub fn clipped(text: []const u8) Self {
            return parse(text[0..@min(text.len, capacity)]) catch unreachable;
        }

        pub fn lit(comptime text: []const u8) Self {
            return comptime parse(text) catch unreachable;
        }

        pub fn slice(self: *const Self) []const u8 {
            return self.bytes[0..self.len];
        }

        pub fn eql(self: *const Self, other: Self) bool {
            return self.eqlText(other.slice());
        }

        pub fn eqlText(self: *const Self, text: []const u8) bool {
            return std.mem.eql(u8, self.slice(), text);
        }
    };
}

pub const Slug = Text(64);
pub const OfferId = struct {
    bytes: [38]u8,

    pub fn slice(self: *const OfferId) []const u8 {
        return &self.bytes;
    }

    pub fn eql(self: *const OfferId, other: OfferId) bool {
        return std.mem.eql(u8, &self.bytes, &other.bytes);
    }
};
pub const Scope = enum { session, global, once };

pub const Setup = struct {
    provider: Slug,
    variable: ?[]const u8 = null,
    sign_in: bool = false,
};

pub const ProviderNote = struct {
    provider: Slug,
    display: Slug,
    origin: Origin,

    pub const Origin = enum { unknown, signed_in, key, local_config, environment, saved_key, flag };

    pub fn init(provider: Slug, display: []const u8, origin: Origin) ProviderNote {
        return .{ .provider = provider, .display = Slug.clipped(display), .origin = origin };
    }

    pub fn name(self: *const ProviderNote) []const u8 {
        return self.display.slice();
    }
};

pub const ListNote = struct {
    provider: Slug,
    display: Slug,
    state: State,

    pub const State = union(enum) { downloading: u64, failed: Failure };
    pub const Failure = enum { connection, interrupted, refused, busy, server_error, not_a_list, too_large, stalled, other };

    pub fn init(provider: Slug, display: []const u8, state: State) ListNote {
        return .{ .provider = provider, .display = Slug.clipped(display), .state = state };
    }

    pub fn name(self: *const ListNote) []const u8 {
        return self.display.slice();
    }

    pub fn retryable(self: ListNote) bool {
        return self.state == .failed and self.state.failed != .refused;
    }

    pub fn eql(self: *const ListNote, other: *const ListNote) bool {
        return self.provider.eql(other.provider) and self.display.eql(other.display) and std.meta.eql(self.state, other.state);
    }
};

pub const ControlSpec = struct {
    id: []const u8,
    label: []const u8,
    kind: enum { enumeration, range, boolean, object },
    allowed_values: []const []const u8 = &.{},
    default_value: ?[]const u8 = null,
    cost_latency_warning: ?[]const u8 = null,
};

pub const ControlValues = struct {
    const Choice = struct { id: Text(48), text: Text(192) };
    choices: [8]?Choice = @splat(null),

    fn index(self: *const ControlValues, id: []const u8) ?usize {
        for (&self.choices, 0..) |*slot, i| {
            if (slot.*) |*choice| if (choice.id.eqlText(id)) return i;
        }
        return null;
    }

    pub fn get(self: *const ControlValues, id: []const u8) ?Choice {
        return self.choices[self.index(id) orelse return null];
    }

    pub fn set(self: *ControlValues, id: []const u8, value: []const u8) !void {
        const choice = Choice{ .id = try .parse(id), .text = try .parse(value) };
        if (self.index(id)) |i| {
            self.choices[i] = choice;
            return;
        }
        for (&self.choices) |*slot| {
            if (slot.* != null) continue;
            slot.* = choice;
            return;
        }
        return error.TooManyControls;
    }

    pub fn remove(self: *ControlValues, id: []const u8) void {
        if (self.index(id)) |i| self.choices[i] = null;
    }
};

pub const Commit = struct {
    offer_id: OfferId,
    offer_revision: u32,
    controls: ControlValues = .{},
    scope: Scope,
};

pub const Price = struct {
    currency: Text(16),
    billing_unit: enum { per_million_tokens, per_thousand_tokens, per_token, per_request, provider_defined },
    input_price_micros: ?u64,
    output_price_micros: ?u64,
    estimated: bool = false,
};

pub const OfferSummary = struct {
    offer_id: OfferId,
    offer_revision: u32,
    provider_id: Slug,
    channel_id: Slug,
    display_name: []const u8,
    request_model_id: []const u8,
    canonical_model_id: ?[]const u8,
    protocol: []const u8,
    credential_ref: ?Slug,
    region: ?[]const u8,
    plan: ?[]const u8,
    limits: struct { context_window: ?u32 = null },
    price: ?Price = null,
    controls: []const ControlSpec,
};

pub const Snapshot = struct {
    arena: ?std.heap.ArenaAllocator = null,
    offers: []const OfferSummary = &.{},
    ready: []const bool = &.{},
    notes: []const ProviderNote = &.{},
    current: ?OfferId = null,

    pub fn deinit(self: *Snapshot) void {
        if (self.arena) |*arena| arena.deinit();
        self.* = .{};
    }
};
