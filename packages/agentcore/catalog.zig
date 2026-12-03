const std = @import("std");
const auth = @import("auth.zig");
const platform = @import("platform");
const time = @import("metacodes-base").util.time;
const ai = @import("metacodes-ai");
const provider_host = ai.provider.host;
const provider_oauth = ai.provider.oauth;
const Slug = ai.provider.ids.Slug;
const openrouter_catalog = ai.api.openrouter_catalog;
const catalog_fetch = ai.api.catalog_fetch;
const metask_oauth = ai.api.metask_oauth;
const oauth_exchange = ai.api.oauth_exchange;
const models_cache = ai.api.models_cache;

const allocator = std.heap.c_allocator;
const Failure = auth.Failure;
const Error = auth.Error;

pub const Refresh = union(enum) {
    not_asked,
    listed,
    not_signed_in,
    failed: []const u8,
};

const Listing = struct {
    root: []u8,
    gateway: []u8,
    body: []u8,

    fn free(self: Listing) void {
        allocator.free(self.root);
        allocator.free(self.gateway);
        allocator.free(self.body);
    }
};

var metask_mutex: platform.sync.Mutex = .{};
var metask_listing: ?Listing = null;

pub fn rememberMetask(root: []const u8, gateway: []const u8, body: []const u8) void {
    const owned_root = allocator.dupe(u8, root) catch return;
    const owned_gateway = allocator.dupe(u8, gateway) catch {
        allocator.free(owned_root);
        return;
    };
    const owned_body = allocator.dupe(u8, body) catch {
        allocator.free(owned_root);
        allocator.free(owned_gateway);
        return;
    };
    _ = metask_mutex.lock();
    defer _ = metask_mutex.unlock();
    if (metask_listing) |old| old.free();
    metask_listing = .{ .root = owned_root, .gateway = owned_gateway, .body = owned_body };
}

pub fn forgetMetask() void {
    _ = metask_mutex.lock();
    defer _ = metask_mutex.unlock();
    if (metask_listing) |old| old.free();
    metask_listing = null;
}

fn adoptMetask(host: *provider_host.Host, root: []const u8) void {
    _ = metask_mutex.lock();
    defer _ = metask_mutex.unlock();
    const listing = metask_listing orelse return;
    if (!std.mem.eql(u8, listing.root, root)) return;
    host.ingestMetask(listing.gateway, listing.body, .messages_and_chat) catch {};
}

pub const Built = struct {
    host: *provider_host.Host,
    refresh: Refresh = .not_asked,
};

pub fn build(failure: *Failure, root: []const u8, refresh: bool) Error!Built {
    const host = try auth.createHost(failure, root);
    _ = openrouter_catalog.adoptKept(host, allocator, root);
    const outcome: Refresh = if (refresh) refreshMetask(root) else .not_asked;
    adoptMetask(host, root);
    return .{ .host = host, .refresh = outcome };
}

fn refreshMetask(root: []const u8) Refresh {
    var session = provider_oauth.Session.initHome(allocator, root, Slug.lit("metask")) catch return .not_signed_in;
    defer session.deinit();
    const loaded = session.load() catch return .not_signed_in;
    if (!loaded or session.tokens == null) return .not_signed_in;
    const io = auth.processIo();
    const bearer = oauth_exchange.metaskAccessToken(&session, io, time.nowUnix(), oauth_exchange.EXCHANGE_TIMEOUT_MS) catch return .{ .failed = "the Metask sign-in could not be renewed" };
    defer provider_oauth.secureFree(allocator, bearer);
    const stored = (metask_oauth.modelGateway(session.tokens.?.gateway_url) catch null) orelse return .{ .failed = "the Metask session names no model gateway" };
    const gateway = allocator.dupe(u8, stored) catch return .{ .failed = "out of memory" };
    defer allocator.free(gateway);
    const url = std.fmt.allocPrint(allocator, "{s}/v1/models", .{gateway}) catch return .{ .failed = "out of memory" };
    defer allocator.free(url);
    const fetched = catalog_fetch.fetchModelPages(allocator, io, .{
        .url = url,
        .bearer = bearer,
        .timeout_ms = models_cache.STARTUP_WAIT_MS,
    }) catch |err| return .{ .failed = switch (err) {
        error.Unauthorized => "the Metask sign-in was refused",
        error.RateLimited => "rate limited",
        error.TimedOut => "no answer in time",
        error.TooLarge => "the list is too large",
        else => "no connection",
    } };
    defer allocator.free(fetched.body);
    const probe = provider_host.Host.create(allocator) catch return .{ .failed = "out of memory" };
    defer probe.destroy();
    probe.ingestMetask(gateway, fetched.body, .messages_and_chat) catch return .{ .failed = "the answer was not a model list" };
    rememberMetask(root, gateway, fetched.body);
    return .listed;
}
