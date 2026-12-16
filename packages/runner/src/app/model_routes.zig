const std = @import("std");
const App = @import("../app.zig").App;
const offers = @import("metacodes-base").app.model_offers;
const routes = @import("metacodes-base").app.model_routes;

pub fn bind(app: *App) routes.Session {
    return .{
        .ctx = app,
        .list = list,
        .guide = guide,
        .current = current,
        .resolve = resolve,
        .finish_selection = finishSelection,
        .reasoning = reasoning,
        .adopt = adopt,
        .poll = poll,
        .progress = progress,
        .retry = retry,
        .commit = commitRoute,
        .select = select,
        .alias = @import("aliases.zig").run,
    };
}

fn session(ctx: *anyopaque) *App {
    return @ptrCast(@alignCast(ctx));
}

fn guide(ctx: *anyopaque, arena: std.mem.Allocator) routes.Guide {
    const result = session(ctx).credentialGuide(arena) catch App.CredentialGuide{};
    return .{ .path = result.path, .url = result.url };
}

fn current(ctx: *anyopaque) routes.Current {
    const app = session(ctx);
    return .{ .model = if (app.unbound() == null) app.activeModel() else null, .effort = app.config.reasoning_effort };
}

fn resolve(ctx: *anyopaque, requested: []const u8) routes.Target {
    const app = session(ctx);
    return .{
        .model = @import("metacodes-base").app.session_models.resolveTier(app.activeModelTiers(), requested),
        .provider = @tagName(app.config.provider_kind),
    };
}

fn finishSelection(ctx: *anyopaque, pending: routes.PickerEffort) !routes.Selected {
    const app = session(ctx);
    switch (pending) {
        .none => {},
        .clear => app.clearReasoningEffort(),
        .set => |effort| try app.setReasoningEffort(effort),
    }
    if (pending != .none) app.persistLoginSelection();
    return .{
        .model = app.activeModel(),
        .effort_label = app.activeEffortLabel(),
        .max_output = app.provider().maxTokens(),
    };
}

fn reasoning(ctx: *anyopaque) routes.Reasoning {
    const app = session(ctx);
    const levels = app.routeReasoningLevels();
    return .{ .current = app.provider().reasoningEffort(), .levels = levels };
}

fn adopt(ctx: *anyopaque) void {
    session(ctx).adoptModelCatalogRefresh();
}

fn poll(ctx: *anyopaque, now: i64) routes.Changes {
    return session(ctx).pollCatalogs(now);
}

fn retry(ctx: *anyopaque, provider: offers.Slug) !bool {
    if (!provider.eqlText("openrouter")) return false;
    try session(ctx).startOpenRouterRefresh(true);
    return true;
}

fn named(comptime Target: type, value: anytype) Target {
    return switch (value) {
        inline else => |tag| @field(Target, @tagName(tag)),
    };
}

fn optionalText(arena: std.mem.Allocator, text: ?[]const u8) !?[]const u8 {
    return if (text) |bytes| try arena.dupe(u8, bytes) else null;
}

pub fn snapshotOf(gpa: std.mem.Allocator, listing: *const App.ModelListing) !offers.Snapshot {
    const page = listing.listed orelse return error.CatalogUnavailable;
    var storage = std.heap.ArenaAllocator.init(gpa);
    errdefer storage.deinit();
    const arena = storage.allocator();
    const rows = try arena.alloc(offers.OfferSummary, page.offers.len);
    for (page.offers, rows) |*source, *offer| {
        const controls = try arena.alloc(offers.ControlSpec, source.controls.len);
        for (source.controls, controls) |*spec, *control| {
            const values = try arena.alloc([]const u8, spec.allowed_values.len);
            for (spec.allowed_values, values) |value, *target| target.* = try arena.dupe(u8, value);
            control.* = .{
                .id = try arena.dupe(u8, spec.id),
                .label = try arena.dupe(u8, spec.label),
                .kind = named(@FieldType(offers.ControlSpec, "kind"), spec.kind),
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
            .credential_ref = if (source.credential_ref) |*ref| try offers.Slug.parse(ref.slice()) else null,
            .region = try optionalText(arena, source.region),
            .plan = try optionalText(arena, source.plan),
            .limits = .{ .context_window = source.limits.context_window },
            .price = if (source.quote.priced()) |price| .{
                .currency = try .parse(price.currency.slice()),
                .billing_unit = named(@FieldType(offers.Price, "billing_unit"), price.billing_unit),
                .input_price_micros = price.input_price_micros,
                .output_price_micros = price.output_price_micros,
                .estimated = price.estimated,
            } else null,
            .controls = controls,
        };
    }
    const notes = try arena.alloc(offers.ProviderNote, listing.notes.items.len);
    for (listing.notes.items, notes) |*source, *note| {
        note.* = .init(try .parse(source.provider.slice()), source.name(), named(offers.ProviderNote.Origin, source.origin));
    }
    const ready = try arena.dupe(bool, listing.ready.items);
    return .{
        .arena = storage,
        .offers = rows,
        .notes = notes,
        .ready = ready,
        .current = if (listing.current) |id| .{ .bytes = id.render() } else null,
    };
}

fn progress(ctx: *anyopaque, now: i64, sample: routes.Sample) ?offers.ListNote {
    const app = session(ctx);
    if (sample == .update) app.sampleOpenRouterProgress(now);
    const note = app.openRouterListNote(now) orelse return null;
    return .init(offers.Slug.parse(note.provider.slice()) catch return null, note.name(), switch (note.state) {
        .downloading => |bytes| .{ .downloading = bytes },
        .failed => |failure| .{ .failed = named(offers.ListNote.Failure, failure) },
    });
}

pub fn selection(commit: offers.Commit) !App.ModelCommit {
    var request = try App.ModelCommit.init(commit.offer_id.slice(), commit.offer_revision, named(@FieldType(App.ModelCommit, "scope"), commit.scope));
    for (&commit.controls.choices) |*slot| {
        if (slot.*) |*choice| try request.setControl(choice.id.slice(), choice.text.slice());
    }
    return request;
}

fn list(ctx: *anyopaque, allocator: std.mem.Allocator) !offers.Snapshot {
    const app = session(ctx);
    var listing = try app.listModelOffers();
    defer listing.deinit(app.allocator);
    return snapshotOf(allocator, &listing);
}

pub fn saveFailure(failure: ?App.ModelResult.SaveFailure) ?routes.SaveFailure {
    const why = failure orelse return null;
    return .{ .target = named(@FieldType(routes.SaveFailure, "target"), why.target), .reason = why.reason };
}

fn commitRoute(ctx: *anyopaque, intent: offers.Commit) !routes.Outcome {
    const app = session(ctx);
    const request = try selection(intent);
    const provider = app.selectionProvider(request.offer_id);
    const name = if (provider) |info| info.new_billing_name else null;
    const billing = if (name) |text| offers.Text(160).parse(text) catch null else null;
    const result = app.commitModelSelection(request) catch |err| {
        if (err == error.MissingCredentials) if (provider) |info| {
            return .{ .missing = .{
                .provider = try .parse(info.setup.provider.slice()),
                .variable = info.setup.variable,
                .sign_in = info.setup.sign_in,
            } };
        };
        return err;
    };
    return switch (result) {
        .committed => |accepted| .{ .committed = .{
            .model = app.activeModel(),
            .scope = named(offers.Scope, accepted.scope),
            .billing = billing,
            .save_failure = saveFailure(accepted.save_failure),
        } },
        .rejected => |reason| .{ .rejected = named(routes.Refusal, reason) },
        .conflict => .conflict,
    };
}

fn select(ctx: *anyopaque, selector: []const u8, ids: []@FieldType(offers.OfferId, "bytes")) !routes.Selection {
    return switch (try session(ctx).useModelSelector(selector, ids)) {
        .not_in_catalog => .not_in_catalog,
        .ambiguous => |total| .{ .ambiguous = total },
        .result => |result| switch (result) {
            .committed => |accepted| .{ .switched = saveFailure(accepted.save_failure) },
            .rejected => |reason| .{ .rejected = named(routes.Refusal, reason) },
            .conflict => .conflict,
        },
    };
}
