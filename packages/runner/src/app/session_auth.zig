const App = @import("../app.zig").App;
const auth = @import("metacodes-base").app.session_auth;

pub fn bind(app: *App) auth.Session {
    return .{
        .ctx = app,
        .state_root = app.stateRoot(),
        .key_overrides = app.keyOverrides(),
        .refresh_listing = refreshListing,
        .signed_in = signedIn,
        .bind_metask = bindMetask,
        .finish_metask = finishMetask,
        .on_metask_sign_in = onMetaskSignIn,
        .stored_sign_in = storedSignIn,
        .metask_signed_out = metaskSignedOut,
        .provider_signed_out = providerSignedOut,
    };
}

fn session(ctx: *anyopaque) *App {
    return @ptrCast(@alignCast(ctx));
}

fn refreshListing(ctx: *anyopaque, listing: auth.Listing) !void {
    const app = session(ctx);
    if (listing.background) {
        if (app.startOpenRouterRefresh(true)) |_| {
            return;
        } else |err| {
            @import("metacodes-base").util.log.debug("catalog", "OpenRouter listing not fetched in the background ({s}); fetching now", .{@errorName(err)});
        }
    }
    listing.downloading(listing.label);
    _ = try app.refreshOpenRouterListing();
}

fn signedIn(ctx: *anyopaque, login: auth.Login) auth.Adoption {
    const app = session(ctx);
    return switch (login) {
        .provider => |id| if (app.adoptProviderLogin(id)) .rebound else .kept,
        .metask => switch (app.adoptMetaskLogin()) {
            .not_on_metask => .kept,
            .adopted => .rebound,
            .other_gateway => .other_gateway,
        },
    };
}

fn bindMetask(ctx: *anyopaque, choice: auth.MetaskChoice) !void {
    try session(ctx).bindMetaskSession(.{
        .gateway = choice.gateway,
        .model = choice.model,
        .effort = choice.effort,
        .models_json = choice.models_json,
    });
}

fn finishMetask(ctx: *anyopaque, default_forgotten: bool) []const u8 {
    const app = session(ctx);
    if (default_forgotten) app.adoptMetaskDefault();
    return app.activeModel();
}

fn onMetaskSignIn(ctx: *anyopaque) bool {
    const app = session(ctx);
    if (!app.config.metask_oauth_selected) return false;
    if (app.live_route) |live| return live.provider.eqlText("metask");
    return true;
}

fn storedSignIn(ctx: *anyopaque) auth.StoredSignIn {
    const app = session(ctx);
    if (app.unbound()) |why| {
        if (why == .missing_credential and why.missing_credential.eqlText("metask")) return .missing_credential;
    }
    if (!onMetaskSignIn(ctx)) return .inactive;
    return .{ .active = .{ .model = app.activeModel(), .effort = app.config.reasoning_effort } };
}

fn metaskSignedOut(ctx: *anyopaque, default_cleared: bool) !auth.MetaskChange {
    const app = session(ctx);
    const after = try app.adoptMetaskSignOut(default_cleared);
    return .{
        .key_in_shell = after.key_in_shell,
        .key_in_local_config = after.key_in_local_config,
        .session = switch (after.session) {
            .kept => .kept,
            .unbound => .unbound,
            .missing_key => |missing| .{ .missing_key = missing },
            .switched => |route| .{ .switched = .{
                .preset = route.preset,
                .name = route.name,
                .origin = route.origin.label(),
                .model = app.activeModel(),
            } },
        },
    };
}

fn providerSignedOut(ctx: *anyopaque, id: []const u8, removed: auth.Removed) !auth.ProviderChange {
    return session(ctx).adoptProviderSignOut(id, removed.key, removed.sign_in);
}
