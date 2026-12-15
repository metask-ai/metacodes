const std = @import("std");
const App = @import("../app.zig").App;
const config_store = @import("metacodes-internal").provider.config_store;
const config_doc = @import("metacodes-internal").provider.config_doc;
const alias_mod = @import("metacodes-internal").provider.alias;
const selection_mod = @import("metacodes-internal").provider.selection;
const Slug = @import("metacodes-internal").provider.ids.Slug;

pub const Ambiguity = selection_mod.Ambiguity;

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
    document: config_doc.Document,
    entries: []const Listed,
    arena: std.heap.ArenaAllocator,

    pub fn deinit(self: *Listing) void {
        self.arena.deinit();
        self.document.deinit();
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
        save_failure: ?@import("metacodes-base").app.model_routes.SaveFailure,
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

pub const Store = struct {
    inner: config_store.Store,

    pub fn open(app: *App) !Store {
        return .{ .inner = try config_store.Store.initHome(app.allocator, app.stateRoot()) };
    }

    pub fn deinit(self: *Store) void {
        self.inner.deinit();
    }

    pub fn list(self: *const Store, app: *App) !Listing {
        var document = try self.inner.load();
        errdefer document.deinit();
        var arena = std.heap.ArenaAllocator.init(app.allocator);
        errdefer arena.deinit();
        const entries = try arena.allocator().alloc(Listed, document.aliases.items.len);
        const host = app.providerHost() catch null;
        for (document.aliases.items, entries) |*entry, *listed| {
            listed.* = .{
                .name = entry.name.slice(),
                .policy = @tagName(entry.policy),
                .selector = if (entry.selector) |*selector| selector.slice() else null,
            };
            const value = host orelse continue;
            if (alias_mod.resolve(value.kernel.catalogSnapshot(), entry.*)) |resolution| {
                if (value.kernel.modelDescribe(resolution.offer_id)) |offer| listed.route = .{
                    .provider_id = offer.provider_id,
                    .channel_id = offer.channel_id,
                    .model = offer.request_model_id,
                };
            } else |err| {
                listed.unresolved = err;
            }
        }
        return .{ .document = document, .entries = entries, .arena = arena };
    }

    pub fn pin(self: *const Store, app: *App, name: []const u8) Pinned {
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
        return .{ .pinned = .{
            .provider_id = summary.provider_id,
            .channel_id = summary.channel_id,
            .model = summary.request_model_id,
        } };
    }

    pub fn float(self: *const Store, name: []const u8, selector: []const u8) Floated {
        const alias_name = config_doc.AliasName.parse(name) catch return .name_too_long;
        const parsed_selector = selection_mod.Selector.parse(selector) catch return .selector_too_long;
        _ = config_store.setAlias(&self.inner, .{
            .name = alias_name,
            .policy = .floating,
            .selector = parsed_selector,
        }, null, null) catch |err| return .{ .not_saved = err };
        return .floated;
    }

    pub fn remove(self: *const Store, name: []const u8) !void {
        _ = try config_store.removeAlias(&self.inner, name, null);
    }

    pub fn use(self: *const Store, app: *App, name: []const u8) !Use {
        var document = try self.inner.load();
        defer document.deinit();
        const entry = document.alias(name) orelse return .missing;

        const host = try app.providerHost();
        const catalog = host.kernel.catalogSnapshot();
        const resolution = alias_mod.resolve(catalog, entry) catch |err| switch (err) {
            error.AmbiguousSelector => return .{ .ambiguous = alias_mod.candidatesFor(catalog, entry) },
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
