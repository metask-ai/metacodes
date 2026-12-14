const std = @import("std");
const openrouter_catalog = @import("metacodes-internal").api.openrouter_catalog;
const provider_api_key_store = @import("metacodes-internal").provider.api_key_store;
const Slug = @import("metacodes-internal").provider.ids.Slug;

pub fn keepOpenRouterListing(allocator: std.mem.Allocator, io: std.Io, state_dir: []const u8, provider_id: []const u8) void {
    const id = Slug.parse(provider_id) catch return;
    var stored = (provider_api_key_store.load(allocator, state_dir, id) catch return) orelse return;
    defer stored.deinit();
    const count = openrouter_catalog.refresh(allocator, io, state_dir, stored.secret, null) catch |err| {
        std.debug.print("warning: OpenRouter's model list could not be fetched ({s}); `/providers refresh` fetches it again\n", .{@errorName(err)});
        return;
    };
    std.debug.print("{d} OpenRouter models take tools; /model lists them.\n", .{count});
}
