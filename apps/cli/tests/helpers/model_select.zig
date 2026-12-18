const std = @import("std");
const routes = @import("metacodes-base").app.model_routes;
const offers = @import("metacodes-base").app.model_offers;

pub const Outcome = union(enum) {
    switched: ?routes.SaveFailure,
    ambiguous: struct { total: usize },
    not_in_catalog,
    rejected: routes.Refusal,
    conflict,
    failed: []const u8,
};

pub fn select(session: routes.Session, selector: []const u8) Outcome {
    var ids: [6]@FieldType(offers.OfferId, "bytes") = undefined;
    const selection = session.select(session.ctx, selector, &ids) catch |err| return .{ .failed = @errorName(err) };
    return switch (selection) {
        .switched => |failure| .{ .switched = failure },
        .ambiguous => |total| .{ .ambiguous = .{ .total = total } },
        .not_in_catalog => .not_in_catalog,
        .rejected => |reason| .{ .rejected = reason },
        .conflict => .conflict,
    };
}

pub fn listed(session: routes.Session, gpa: std.mem.Allocator, provider: ?[]const u8) !bool {
    var snapshot = try session.snapshot(gpa);
    defer snapshot.deinit();
    for (snapshot.offers, snapshot.ready) |offer, ready| {
        if (ready and (provider == null or offer.provider_id.eqlText(provider.?))) return true;
    }
    return false;
}

pub fn commit(session: routes.Session, gpa: std.mem.Allocator, provider: []const u8, model: ?[]const u8, scope: offers.Scope) !routes.Outcome {
    var snapshot = try session.snapshot(gpa);
    defer snapshot.deinit();
    for (snapshot.offers, snapshot.ready) |offer, ready| {
        if (!ready or !offer.provider_id.eqlText(provider)) continue;
        if (model) |name| if (!std.mem.eql(u8, offer.request_model_id, name)) continue;
        return session.commit(session.ctx, .{ .offer_id = offer.offer_id, .offer_revision = offer.offer_revision, .scope = scope });
    }
    return error.OfferMissing;
}
