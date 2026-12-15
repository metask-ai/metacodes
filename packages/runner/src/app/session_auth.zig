const App = @import("../app.zig").App;
const auth = @import("metacodes-base").app.session_auth;

pub fn bind(app: *App) auth.Session {
    return .{
        .ctx = app,
        .state_root = app.stateRoot(),
        .on_metask_sign_in = onMetaskSignIn,
        .stored_sign_in = storedSignIn,
        .metask_signed_out = metaskSignedOut,
        .provider_signed_out = providerSignedOut,
    };
}

fn session(ctx: *anyopaque) *App {
    return @ptrCast(@alignCast(ctx));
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
