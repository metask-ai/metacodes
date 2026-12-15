const std = @import("std");
const App = @import("../app.zig").App;
const catalog = @import("metacodes-base").app.account_catalog;

pub fn bind(app: *App) catalog.Source {
    return .{ .ctx = app, .status = status, .key = key, .model = model, .reasoning = reasoning };
}

pub fn menu(app: *App) catalog.Menu {
    return .{ .source = bind(app), .available = available, .ensure_keys = ensureKeys, .select_key = selectKey };
}

fn available(ctx: *anyopaque) bool {
    const app: *const App = @ptrCast(@alignCast(ctx));
    return app.hasAccountKeyList();
}

fn ensureKeys(ctx: *anyopaque) void {
    const app: *App = @ptrCast(@alignCast(ctx));
    app.ensureApiKeyCatalog();
}

fn selectKey(ctx: *anyopaque, index: usize) !void {
    const app: *App = @ptrCast(@alignCast(ctx));
    try app.selectApiKeyForModels(index);
}

fn status(ctx: *anyopaque, kind: catalog.Kind) catalog.Status {
    const app: *const App = @ptrCast(@alignCast(ctx));
    return switch (kind) {
        .keys => .{ .count = app.api_key_catalog.entries.items.len, .loading = app.apiKeyCatalogLoading() },
        .models => .{ .count = app.api_client.catalog.entries.items.len, .loading = app.modelsRefreshRunning() },
    };
}

fn key(ctx: *anyopaque, index: usize) catalog.Key {
    const app: *const App = @ptrCast(@alignCast(ctx));
    const entry = &app.api_key_catalog.entries.items[index];
    return .{ .label = entry.label, .group = entry.group, .suffix = entry.suffix };
}

fn model(ctx: *anyopaque, index: usize) catalog.Model {
    const app: *App = @ptrCast(@alignCast(ctx));
    const entry = &app.api_client.catalog.entries.items[index];
    return .{
        .model_id = entry.model_id,
        .current = std.mem.eql(u8, entry.model_id, app.activeModel()),
        .max_input_tokens = entry.max_input_tokens,
        .max_tokens = entry.max_tokens,
        .capabilities = capabilities(app, entry.model_id),
    };
}

fn capabilities(app: *App, id: []const u8) std.EnumSet(catalog.Capability) {
    const provider = app.provider();
    var result: std.EnumSet(catalog.Capability) = .empty;
    inline for (comptime std.meta.tags(catalog.Capability)) |cap| {
        const native = @field(@import("metacodes-internal").api.provider.Capability, @tagName(cap));
        if (provider.supportsForModel(native, id)) result.insert(cap);
    }
    return result;
}

fn reasoning(ctx: *anyopaque, index: usize) catalog.Reasoning {
    const app: *const App = @ptrCast(@alignCast(ctx));
    const entries = app.api_client.catalog.entries.items;
    if (index >= entries.len) return .{};
    const choices = entries[index].menuReasoningChoices();
    var result = catalog.Reasoning{ .model_id = entries[index].model_id, .len = choices.len };
    comptime std.debug.assert(choices.buffer.len <= result.choices.len);
    for (choices.slice(), 0..) |choice, i| result.choices[i] = .{ .label = choice.label, .effort = choice.effort };
    return result;
}
