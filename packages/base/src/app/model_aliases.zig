const std = @import("std");
const offers = @import("model_offers.zig");
const Slug = offers.Slug;

pub const Ambiguity = struct {
    match_count: u16,
    samples: [4]Sample = undefined,
    sample_len: usize = 0,

    pub const Sample = struct {
        offer_id: offers.OfferId,
        provider_id: Slug,
        channel_id: Slug,
        protocol: []const u8,
    };

    pub fn samplesSlice(self: *const Ambiguity) []const Sample {
        return self.samples[0..self.sample_len];
    }
};

pub const Route = struct {
    provider_id: Slug,
    channel_id: Slug,
    model: []const u8,

    pub fn provider(self: *const Route) []const u8 {
        return self.provider_id.slice();
    }

    pub fn channel(self: *const Route) []const u8 {
        return self.channel_id.slice();
    }
};

pub const Listed = struct {
    name: []const u8,
    policy: []const u8,
    selector: ?[]const u8,
    route: ?Route = null,
    unresolved: ?anyerror = null,
};

pub const Listing = struct {
    entries: []const Listed,
    arena: std.heap.ArenaAllocator,

    pub fn deinit(self: *Listing) void {
        self.arena.deinit();
    }
};

pub const Pinned = union(enum) {
    control_plane_unavailable: anyerror,
    no_selected_offer,
    undescribed,
    name_too_long,
    not_saved: anyerror,
    pinned: Route,
};

pub const Floated = union(enum) {
    name_too_long,
    selector_too_long,
    not_saved: anyerror,
    floated,
};

pub const Use = union(enum) {
    missing,
    failed: anyerror,
    ambiguous: Ambiguity,
    switched: struct {
        model: []const u8,
        save_failure: ?@import("model_routes.zig").SaveFailure,
    },
};

pub const Result = union(enum) {
    help,
    unavailable: anyerror,
    list_failed: anyerror,
    listing: Listing,
    pin_usage,
    pin: struct { name: []const u8, result: Pinned },
    float_usage,
    float: struct { name: []const u8, selector: []const u8, result: Floated },
    remove_usage,
    remove_failed: struct { name: []const u8, err: anyerror },
    removed: []const u8,
    use_usage,
    use: struct { name: []const u8, result: Use },

    pub fn deinit(self: *Result) void {
        if (self.* == .listing) self.listing.deinit();
    }
};
