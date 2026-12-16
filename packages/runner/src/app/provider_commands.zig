const std = @import("std");
const App = @import("../app.zig").App;
const commands = @import("metacodes-base").app.provider_commands;

pub fn bind(app: *App) commands.Session {
    return .{
        .ctx = app,
        .valid_id = App.validProviderId,
        .list = list,
        .set_enabled = setEnabled,
        .remove = remove,
        .refresh = refresh,
    };
}

fn session(ctx: *anyopaque) *App {
    return @ptrCast(@alignCast(ctx));
}

fn list(ctx: *anyopaque, visit: commands.Visit) !commands.Summary {
    var routes = try session(ctx).liveModelRoutes(null);
    var total: usize = 0;
    while (routes.next()) |route| {
        visit(.{
            .provider = route.provider,
            .channel = route.channel,
            .protocol = route.protocol,
            .model = route.model,
            .account = route.account,
            .context_window = route.context_window,
            .priced = route.priced,
            .is_current = route.is_current,
        });
        total += 1;
    }
    return .{ .total = total, .revision = routes.revision };
}

fn setEnabled(ctx: *anyopaque, id: []const u8, enabled: bool) !bool {
    const settings = try session(ctx).providerSettings(id);
    try settings.change(if (enabled) .enable else .disable);
    return settings.in_use;
}

fn remove(ctx: *anyopaque, id: []const u8, removeDefinition: commands.RemoveDefinition) !commands.Removal {
    const app = session(ctx);
    const settings = try app.providerSettings(id);
    var arena = std.heap.ArenaAllocator.init(app.allocator);
    defer arena.deinit();
    var removed = try removeDefinition(arena.allocator(), id) orelse {
        try settings.change(.remove);
        return .{ .settings = true, .in_use = settings.in_use };
    };
    try settings.applyRemoval(removed.config_revision, removed.default_forgotten);
    removed.in_use = settings.in_use;
    return removed;
}

fn refresh(ctx: *anyopaque, notice: ?commands.DownloadNotice) !commands.Refresh {
    return session(ctx).refreshProviderCatalogs(notice);
}
