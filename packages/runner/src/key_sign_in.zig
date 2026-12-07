const std = @import("std");
const configuration = @import("configuration.zig");
const provider_login = @import("metacodes-internal").api.provider_login;
const openrouter_catalog = @import("metacodes-internal").api.openrouter_catalog;
const provider_credential = @import("metacodes-internal").provider.credential;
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

pub fn warnShadowed(allocator: std.mem.Allocator, state_dir: []const u8, provider_id: []const u8) bool {
    const host = configuration.buildProviderHost(allocator) orelse return false;
    defer host.destroy();
    const profile = host.registry.find(provider_id) orelse return false;
    var local_config = configuration.loadLocalConfig(allocator, allocator, state_dir);
    defer local_config.deinit();
    const shadow = provider_login.keyShadowedBy(profile, provider_credential.EnvLookup.process(), local_config.lookup()) orelse return false;
    var notice_buf: [std.fs.max_path_bytes + 256]u8 = undefined;
    var notice: std.Io.Writer = .fixed(&notice_buf);
    provider_login.writeKeyShadowNotice(&notice, shadow, local_config.path) catch {};
    std.debug.print("warning: {s}\n", .{notice.buffered()});
    return true;
}
