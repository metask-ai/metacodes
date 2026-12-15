const std = @import("std");
const App = @import("../app.zig").App;
const config_store = @import("metacodes-internal").provider.config_store;
const config_doc = @import("metacodes-internal").provider.config_doc;
const alias_mod = @import("metacodes-internal").provider.alias;
const selection_mod = @import("metacodes-internal").provider.selection;
const Slug = @import("metacodes-internal").provider.ids.Slug;
const OfferSummary = @import("metacodes-internal").provider.control_plane.OfferSummary;
const aliases = @import("metacodes-base").app.model_aliases;
const offers = @import("metacodes-base").app.model_offers;

pub fn run(ctx: *anyopaque, rest: []const u8) aliases.Result {
    const app: *App = @ptrCast(@alignCast(ctx));
    if (std.mem.eql(u8, rest, "help") or std.mem.eql(u8, rest, "--help")) return .help;
    var store = Store.open(app) catch |err| return .{ .unavailable = err };
    defer store.deinit();
    if (rest.len == 0) {
        const listing = store.list(app) catch |err| return .{ .list_failed = err };
        return .{ .listing = listing };
    }
    var parts = std.mem.tokenizeScalar(u8, rest, ' ');
    const verb = parts.next() orelse return .help;
    if (std.mem.eql(u8, verb, "pin")) {
        const name = parts.next() orelse return .pin_usage;
        return .{ .pin = .{ .name = name, .result = store.pin(app, name) } };
    }
    if (std.mem.eql(u8, verb, "float")) {
        const name = parts.next() orelse return .float_usage;
        const selector = parts.next() orelse return .float_usage;
        return .{ .float = .{ .name = name, .selector = selector, .result = store.float(name, selector) } };
    }
    if (std.mem.eql(u8, verb, "remove")) {
        const name = parts.next() orelse return .remove_usage;
        store.remove(name) catch |err| return .{ .remove_failed = .{ .name = name, .err = err } };
        return .{ .removed = name };
    }
    if (std.mem.eql(u8, verb, "use")) {
        const name = parts.next() orelse return .use_usage;
        const used = store.use(app, name) catch |err| aliases.Use{ .failed = err };
        return .{ .use = .{ .name = name, .result = used } };
    }
    return .help;
}

fn slug(id: Slug) offers.Slug {
    return .{ .bytes = id.bytes, .len = id.len };
}

fn route(offer: OfferSummary) aliases.Route {
    return .{
        .provider_id = slug(offer.provider_id),
        .channel_id = slug(offer.channel_id),
        .model = offer.request_model_id,
    };
}

fn ambiguity(found: selection_mod.Ambiguity) aliases.Ambiguity {
    var result: aliases.Ambiguity = .{ .match_count = found.match_count };
    for (found.samplesSlice()) |sample| {
        if (result.sample_len == result.samples.len) break;
        result.samples[result.sample_len] = .{
            .offer_id = .{ .bytes = sample.offer_id.render() },
            .provider_id = slug(sample.provider_id),
            .channel_id = slug(sample.channel_id),
            .protocol = sample.protocol,
        };
        result.sample_len += 1;
    }
    return result;
}

const Store = struct {
    inner: config_store.Store,

    fn open(app: *App) !Store {
        return .{ .inner = try config_store.Store.initHome(app.allocator, app.stateRoot()) };
    }

    fn deinit(self: *Store) void {
        self.inner.deinit();
    }

    fn list(self: *const Store, app: *App) !aliases.Listing {
        var document = try self.inner.load();
        defer document.deinit();
        var arena = std.heap.ArenaAllocator.init(app.allocator);
        errdefer arena.deinit();
        const alloc = arena.allocator();
        const entries = try alloc.alloc(aliases.Listed, document.aliases.items.len);
        const host = app.providerHost() catch null;
        for (document.aliases.items, entries) |*entry, *listed| {
            listed.* = .{
                .name = try alloc.dupe(u8, entry.name.slice()),
                .policy = @tagName(entry.policy),
                .selector = if (entry.selector) |*selector| try alloc.dupe(u8, selector.slice()) else null,
            };
            const value = host orelse continue;
            if (alias_mod.resolve(value.kernel.catalogSnapshot(), entry.*)) |resolution| {
                if (value.kernel.modelDescribe(resolution.offer_id)) |offer| {
                    var resolved = route(offer);
                    resolved.model = try alloc.dupe(u8, resolved.model);
                    listed.route = resolved;
                }
            } else |err| {
                listed.unresolved = err;
            }
        }
        return .{ .entries = entries, .arena = arena };
    }

    fn pin(self: *const Store, app: *App, name: []const u8) aliases.Pinned {
        const host = app.providerHost() catch |err| return .{ .control_plane_unavailable = err };
        const current = host.kernel.currentOfferId() orelse return .no_selected_offer;
        const summary = host.kernel.modelDescribe(current) orelse return .undescribed;
        const pinned_name = config_doc.AliasName.parse(name) catch return .name_too_long;
        _ = config_store.setAlias(&self.inner, .{
            .name = pinned_name,
            .policy = .pinned,
            .offer_id = current,
            .offer_revision = summary.offer_revision,
        }, null, null) catch |err| return .{ .not_saved = err };
        return .{ .pinned = route(summary) };
    }

    fn float(self: *const Store, name: []const u8, selector: []const u8) aliases.Floated {
        const alias_name = config_doc.AliasName.parse(name) catch return .name_too_long;
        const parsed_selector = selection_mod.Selector.parse(selector) catch return .selector_too_long;
        _ = config_store.setAlias(&self.inner, .{
            .name = alias_name,
            .policy = .floating,
            .selector = parsed_selector,
        }, null, null) catch |err| return .{ .not_saved = err };
        return .floated;
    }

    fn remove(self: *const Store, name: []const u8) !void {
        _ = try config_store.removeAlias(&self.inner, name, null);
    }

    fn use(self: *const Store, app: *App, name: []const u8) !aliases.Use {
        var document = try self.inner.load();
        defer document.deinit();
        const entry = document.alias(name) orelse return .missing;

        const host = try app.providerHost();
        const catalog = host.kernel.catalogSnapshot();
        const resolution = alias_mod.resolve(catalog, entry) catch |err| switch (err) {
            error.AmbiguousSelector => return .{ .ambiguous = ambiguity(alias_mod.candidatesFor(catalog, entry)) },
            else => return err,
        };

        const outcome = try app.commitModelSelection(.{
            .offer_id = resolution.offer_id,
            .offer_revision = resolution.offer_revision,
            .controls = .{},
            .scope = .session,
        });
        if (outcome != .committed) return error.AliasUnavailable;
        if (resolution.moved) {
            _ = config_store.setAlias(
                &self.inner,
                alias_mod.updated(entry, resolution),
                null,
                null,
            ) catch {};
        }
        return .{ .switched = .{ .model = app.activeModel(), .save_failure = @import("model_routes.zig").saveFailure(outcome.committed.save_failure) } };
    }
};
