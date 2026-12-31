const std = @import("std");
const auth = @import("auth.zig");
const platform = @import("platform");
const time = @import("metacodes-base").util.time;
const AbortSignal = @import("metacodes-base").util.abort.AbortSignal;
const ai = @import("metacodes-ai");
const provider_host = ai.provider.host;
const provider_oauth = ai.provider.oauth;
const Slug = ai.provider.ids.Slug;
const openrouter_catalog = ai.api.openrouter_catalog;
const metask_oauth = ai.api.metask_oauth;
const metask_listing_mod = ai.api.metask_listing;
const ai_catalog = ai.api.catalog;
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

pub const KeyListing = struct {
    api_key: []const u8,
    messages_url: []const u8,
    refresh: bool,
};

pub const Listing = union(enum) {
    remembered: bool,
    session: bool,
    key: KeyListing,
};

const ListingRoute = union(enum) {
    session,
    key: models_cache.Key,

    fn eql(self: ListingRoute, other: ListingRoute) bool {
        return switch (self) {
            .session => other == .session,
            .key => |key| switch (other) {
                .session => false,
                .key => |other_key| key.eql(other_key),
            },
        };
    }

    fn wires(self: ListingRoute) provider_host.Host.MetaskWires {
        return switch (self) {
            .session, .key => .messages_and_chat,
        };
    }
};

const Remembered = struct {
    root: []u8,
    route: ListingRoute,
    gateway: []u8,
    body: []u8,

    fn free(self: Remembered) void {
        allocator.free(self.root);
        allocator.free(self.gateway);
        allocator.free(self.body);
    }
};

var metask_mutex: platform.sync.Mutex = .{};
var metask_listing: ?Remembered = null;
var metask_generation: u64 = 0;

pub fn metaskGeneration() u64 {
    _ = metask_mutex.lock();
    defer _ = metask_mutex.unlock();
    return metask_generation +% metask_listing_mod.generation();
}

pub fn loadCatalogForRoute(a: std.mem.Allocator, root: []const u8, base_url: ?[]const u8, api_key: []const u8) ?ai_catalog.Catalog {
    var gw_buf: [512]u8 = undefined;
    var msg_buf: [512]u8 = undefined;
    const gateway, const messages_url = if (base_url) |url| blk: {
        const gw = metask_listing_mod.requestGateway(&gw_buf, url) orelse return null;
        const msg = std.fmt.bufPrint(&msg_buf, "{s}/v1/messages", .{gw}) catch return null;
        break :blk .{ gw, msg };
    } else blk: {
        const msg = metask_listing_mod.keyMessagesUrl(&msg_buf, null) catch return null;
        const gw = metask_listing_mod.gatewayOrigin(msg) orelse return null;
        break :blk .{ gw, msg };
    };
    const key_route: metask_listing_mod.Route = .{ .key = .{ .messages_url = messages_url, .api_key = api_key } };
    const session_route: metask_listing_mod.Route = .{ .session = .{ .gateway = gateway, .bearer = "" } };

    const shared_body: ?[]u8 = blk: {
        if (api_key.len > 0) {
            if (metask_listing_mod.rememberedCopy(a, root, key_route)) |found| break :blk found;
        }
        if (metask_listing_mod.rememberedCopy(a, root, session_route)) |found| break :blk found;
        break :blk null;
    };
    const remembered_body: ?[]u8 = shared_body orelse blk: {
        _ = metask_mutex.lock();
        defer _ = metask_mutex.unlock();
        const listing = metask_listing orelse break :blk null;
        if (!std.mem.eql(u8, listing.root, root) or !std.mem.eql(u8, listing.gateway, gateway)) break :blk null;
        const matched = switch (listing.route) {
            .session => true,
            .key => |key| api_key.len > 0 and key.eql(metask_listing_mod.keptKey(key_route)),
        };
        if (!matched) break :blk null;
        break :blk a.dupe(u8, listing.body) catch null;
    };
    const body = remembered_body orelse blk: {
        if (root.len == 0) return null;
        if (api_key.len > 0) {
            if (metask_listing_mod.kept(a, root, key_route)) |kept| break :blk kept;
        }
        break :blk metask_listing_mod.kept(a, root, session_route) orelse return null;
    };
    defer a.free(body);

    var catalog = ai_catalog.Catalog.init(a);
    errdefer catalog.deinit();
    catalog.loadFromModelsListJson(body) catch return null;
    return catalog;
}

pub fn hasRememberedSession(root: []const u8, gateway: []const u8) bool {
    if (hasRememberedFor(root, .session, gateway)) return true;
    return metask_listing_mod.hasRemembered(root, .{ .session = .{ .gateway = gateway, .bearer = "" } });
}

fn hasRememberedFor(root: []const u8, route: ListingRoute, gateway: []const u8) bool {
    _ = metask_mutex.lock();
    defer _ = metask_mutex.unlock();
    const listing = metask_listing orelse return false;
    return std.mem.eql(u8, listing.root, root) and
        std.mem.eql(u8, listing.gateway, gateway) and
        listing.route.eql(route);
}

pub fn rememberMetask(root: []const u8, gateway: []const u8, body: []const u8) void {
    metask_listing_mod.rememberInMemory(root, .{ .session = .{ .gateway = gateway, .bearer = "" } }, body);
    remember(root, .session, gateway, body);
}

pub fn keepAndRememberSession(root: []const u8, gateway: []const u8, body: []const u8) void {
    metask_listing_mod.keep(allocator, root, .{ .session = .{ .gateway = gateway, .bearer = "" } }, body);
    remember(root, .session, gateway, body);
}

fn remember(root: []const u8, route: ListingRoute, gateway: []const u8, body: []const u8) void {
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
    metask_listing = .{ .root = owned_root, .route = route, .gateway = owned_gateway, .body = owned_body };
    metask_generation +%= 1;
}

pub fn keepSessionListing(root: []const u8, gateway: []const u8, body: []const u8) void {
    metask_listing_mod.keep(allocator, root, .{ .session = .{ .gateway = gateway, .bearer = "" } }, body);
}

pub fn forgetMetask() void {
    metask_listing_mod.forgetAllInMemory();
    _ = metask_mutex.lock();
    defer _ = metask_mutex.unlock();
    if (metask_listing) |old| old.free();
    metask_listing = null;
    metask_generation +%= 1;
}

fn adoptRemembered(host: *provider_host.Host, root: []const u8, wanted: ?ListingRoute, gateway: ?[]const u8) bool {
    _ = metask_mutex.lock();
    defer _ = metask_mutex.unlock();
    const listing = metask_listing orelse return false;
    if (!std.mem.eql(u8, listing.root, root)) return false;
    if (gateway) |expected| if (!std.mem.eql(u8, listing.gateway, expected)) return false;
    if (wanted) |route| if (!route.eql(listing.route)) {
        listing.free();
        metask_listing = null;
        metask_generation +%= 1;
        return false;
    };
    host.ingestMetask(listing.gateway, listing.body, listing.route.wires()) catch return false;
    return true;
}

fn adoptKeptSession(host: *provider_host.Host, root: []const u8) bool {
    const gateway = sessionGateway(root) orelse return false;
    defer allocator.free(gateway);
    const kept = metask_listing_mod.kept(allocator, root, .{ .session = .{ .gateway = gateway, .bearer = "" } }) orelse return false;
    defer allocator.free(kept);
    return adoptListed(host, root, .session, gateway, kept);
}

fn adoptListed(host: *provider_host.Host, root: []const u8, route: ListingRoute, gateway: []const u8, body: []const u8) bool {
    host.ingestMetask(gateway, body, route.wires()) catch return false;
    remember(root, route, gateway, body);
    return true;
}

fn forgetOtherRoute(root: []const u8, route: ListingRoute) void {
    _ = metask_mutex.lock();
    defer _ = metask_mutex.unlock();
    const listing = metask_listing orelse return;
    if (!std.mem.eql(u8, listing.root, root) or listing.route.eql(route)) return;
    listing.free();
    metask_listing = null;
    metask_generation +%= 1;
}

pub const Built = struct {
    host: *provider_host.Host,
    refresh: Refresh = .not_asked,
};

pub fn build(failure: *Failure, root: []const u8, listing: Listing) Error!Built {
    const host = try auth.createHost(failure, root);
    _ = openrouter_catalog.adoptKept(host, allocator, root);
    const outcome: Refresh = switch (listing) {
        .remembered => |refresh| remembered: {
            if (refresh) break :remembered refreshSession(host, root);
            _ = adoptRemembered(host, root, null, null) or adoptKeptSession(host, root);
            break :remembered .not_asked;
        },
        .session => |refresh| listSession(host, root, refresh),
        .key => |key| listKey(host, root, key),
    };
    return .{ .host = host, .refresh = outcome };
}

pub const SessionFetch = union(enum) {
    listed: struct { gateway: []u8, body: []u8, complete: bool = true },
    not_signed_in,
    cancelled,
    failed: struct { err: anyerror, reason: []const u8 },
};

const SessionListed = union(enum) {
    listed: struct { gateway: []u8, body: []u8, complete: bool = true },
    outcome: Refresh,
};

const incomplete_listing_reason = "the model list was incomplete";

fn adoptTruncated(
    host: *provider_host.Host,
    root: []const u8,
    listing_route: ListingRoute,
    route: metask_listing_mod.Route,
    gateway: []const u8,
    truncated_body: []const u8,
) Refresh {
    if (adoptRemembered(host, root, listing_route, gateway)) {
        return .{ .failed = incomplete_listing_reason };
    }
    if (metask_listing_mod.rememberedCopy(allocator, root, route)) |prev| {
        defer allocator.free(prev);
        if (adoptListed(host, root, listing_route, gateway, prev)) {
            return .{ .failed = incomplete_listing_reason };
        }
    }
    if (metask_listing_mod.kept(allocator, root, route)) |prev| {
        defer allocator.free(prev);
        if (adoptListed(host, root, listing_route, gateway, prev)) {
            return .{ .failed = incomplete_listing_reason };
        }
    }
    if (host.ingestMetask(gateway, truncated_body, listing_route.wires())) |_| {
        return .{ .failed = incomplete_listing_reason };
    } else |_| {
        return .{ .failed = "the answer was not a model list" };
    }
}

fn refreshSession(host: *provider_host.Host, root: []const u8) Refresh {
    return switch (fetchSession(root)) {
        .listed => |listed| {
            defer allocator.free(listed.gateway);
            defer allocator.free(listed.body);
            if (listed.complete) {
                if (adoptListed(host, root, .session, listed.gateway, listed.body)) return .listed;
                _ = adoptRemembered(host, root, null, null) or adoptKeptSession(host, root);
                return .{ .failed = "the answer was not a model list" };
            }
            return adoptTruncated(host, root, .session, .{ .session = .{ .gateway = listed.gateway, .bearer = "" } }, listed.gateway, listed.body);
        },
        .outcome => |outcome| {
            _ = adoptRemembered(host, root, null, null) or adoptKeptSession(host, root);
            return outcome;
        },
    };
}

fn listingError(reason: []const u8) anyerror {
    if (std.mem.eql(u8, reason, "rate limited")) return error.RateLimited;
    if (std.mem.eql(u8, reason, "no answer in time")) return error.TimedOut;
    if (std.mem.eql(u8, reason, "server error")) return error.HttpError;
    if (std.mem.eql(u8, reason, "the list is too large")) return error.TooLarge;
    if (std.mem.eql(u8, reason, "out of memory")) return error.OutOfMemory;
    return error.ConnectionFailed;
}

pub fn fetchLoadedSession(session: *provider_oauth.Session, abort_signal: ?*const AbortSignal) SessionFetch {
    if (abort_signal) |sig| if (sig.isAborted()) return .cancelled;
    if (session.tokens == null) return .not_signed_in;
    const io = auth.processIo();
    const bearer = oauth_exchange.metaskAccessToken(session, io, time.nowUnix(), oauth_exchange.EXCHANGE_TIMEOUT_MS) catch |err| {
        if (abort_signal) |sig| if (sig.isAborted()) return .cancelled;
        return .{ .failed = .{ .err = err, .reason = "the Metask sign-in could not be renewed" } };
    };
    defer provider_oauth.secureFree(allocator, bearer);
    if (abort_signal) |sig| if (sig.isAborted()) return .cancelled;
    const stored = (metask_oauth.modelGateway(session.tokens.?.gateway_url) catch null) orelse
        return .{ .failed = .{ .err = error.MetaskGatewayMissing, .reason = "the Metask session names no model gateway" } };
    const gateway = allocator.dupe(u8, stored) catch
        return .{ .failed = .{ .err = error.OutOfMemory, .reason = "out of memory" } };
    const route: metask_listing_mod.Route = .{ .session = .{ .gateway = gateway, .bearer = bearer } };
    const body, const complete = switch (metask_listing_mod.fetch(allocator, io, route, metask_listing_mod.LISTING_DEADLINE_MS)) {
        .body => |body| .{ body, true },
        .truncated => |body| .{ body, false },
        .refused => {
            allocator.free(gateway);
            if (abort_signal) |sig| if (sig.isAborted()) return .cancelled;
            return .{ .failed = .{ .err = error.Unauthorized, .reason = "the Metask sign-in was refused" } };
        },
        .failed => |reason| {
            allocator.free(gateway);
            if (abort_signal) |sig| if (sig.isAborted()) return .cancelled;
            return .{ .failed = .{ .err = listingError(reason), .reason = reason } };
        },
    };
    if (abort_signal) |sig| if (sig.isAborted()) {
        allocator.free(gateway);
        allocator.free(body);
        return .cancelled;
    };
    if (!ingests(gateway, body, .messages_and_chat)) {
        allocator.free(gateway);
        allocator.free(body);
        return .{ .failed = .{ .err = error.InvalidModelList, .reason = "the answer was not a model list" } };
    }
    if (abort_signal) |sig| if (sig.isAborted()) {
        allocator.free(gateway);
        allocator.free(body);
        return .cancelled;
    };
    return .{ .listed = .{ .gateway = gateway, .body = body, .complete = complete } };
}

fn fetchSession(root: []const u8) SessionListed {
    var session = provider_oauth.Session.initHome(allocator, root, Slug.lit("metask")) catch
        return .{ .outcome = .{ .failed = "the stored Metask sign-in could not be read" } };
    defer session.deinit();
    const loaded = session.load() catch
        return .{ .outcome = .{ .failed = "the stored Metask sign-in could not be read" } };
    if (!loaded or session.tokens == null) return .{ .outcome = .not_signed_in };
    return switch (fetchLoadedSession(&session, null)) {
        .listed => |listed| blk: {
            if (listed.complete) {
                metask_listing_mod.keep(allocator, root, .{ .session = .{ .gateway = listed.gateway, .bearer = "" } }, listed.body);
            }
            break :blk .{ .listed = .{ .gateway = listed.gateway, .body = listed.body, .complete = listed.complete } };
        },
        .not_signed_in => .{ .outcome = .not_signed_in },
        .cancelled => .{ .outcome = .{ .failed = "the model list request was cancelled" } },
        .failed => |failure| .{ .outcome = .{ .failed = failure.reason } },
    };
}

fn listSession(host: *provider_host.Host, root: []const u8, refresh: bool) Refresh {
    var outcome: Refresh = .not_asked;
    if (refresh) switch (fetchSession(root)) {
        .listed => |listed| {
            defer allocator.free(listed.gateway);
            defer allocator.free(listed.body);
            if (listed.complete) {
                if (adoptListed(host, root, .session, listed.gateway, listed.body)) return .listed;
                outcome = .{ .failed = "the answer was not a model list" };
            } else {
                return adoptTruncated(host, root, .session, .{ .session = .{ .gateway = listed.gateway, .bearer = "" } }, listed.gateway, listed.body);
            }
        },
        .outcome => |failed| {
            if (failed == .not_signed_in) {
                forgetOtherRoute(root, .session);
                return failed;
            }
            outcome = failed;
        },
    };
    const gateway = sessionGateway(root) orelse {
        forgetOtherRoute(root, .session);
        return if (refresh) .not_signed_in else outcome;
    };
    defer allocator.free(gateway);
    if (adoptRemembered(host, root, .session, gateway)) return outcome;
    const kept = metask_listing_mod.kept(allocator, root, .{ .session = .{ .gateway = gateway, .bearer = "" } }) orelse return outcome;
    defer allocator.free(kept);
    _ = adoptListed(host, root, .session, gateway, kept);
    return outcome;
}

fn sessionGateway(root: []const u8) ?[]u8 {
    var session = provider_oauth.Session.initHome(allocator, root, Slug.lit("metask")) catch return null;
    defer session.deinit();
    if (!(session.load() catch false)) return null;
    const tokens = session.tokens orelse return null;
    const stored = (metask_oauth.modelGateway(tokens.gateway_url) catch null) orelse return null;
    return allocator.dupe(u8, stored) catch null;
}

fn listKey(host: *provider_host.Host, root: []const u8, key: KeyListing) Refresh {
    const route: metask_listing_mod.Route = .{ .key = .{ .messages_url = key.messages_url, .api_key = key.api_key } };
    const remembered_route: ListingRoute = .{ .key = metask_listing_mod.keptKey(route) };
    const gateway = metask_listing_mod.gatewayOrigin(key.messages_url) orelse return .{ .failed = "the Metask address is not a Messages endpoint" };
    var outcome: Refresh = .not_asked;
    if (key.refresh) switch (metask_listing_mod.fetch(allocator, auth.processIo(), route, metask_listing_mod.LISTING_DEADLINE_MS)) {
        .body => |body| {
            defer allocator.free(body);
            if (adoptListed(host, root, remembered_route, gateway, body)) {
                metask_listing_mod.keep(allocator, root, route, body);
                return .listed;
            }
            outcome = .{ .failed = "the answer was not a model list" };
        },
        .truncated => |body| {
            defer allocator.free(body);
            return adoptTruncated(host, root, remembered_route, route, gateway, body);
        },
        .refused => outcome = .{ .failed = "the Metask key was refused" },
        .failed => |reason| outcome = .{ .failed = reason },
    };
    if (adoptRemembered(host, root, remembered_route, gateway)) return outcome;
    const kept = metask_listing_mod.kept(allocator, root, route) orelse {
        forgetOtherRoute(root, remembered_route);
        return outcome;
    };
    defer allocator.free(kept);
    _ = adoptListed(host, root, remembered_route, gateway, kept);
    return outcome;
}

fn ingests(gateway: []const u8, body: []const u8, wires: provider_host.Host.MetaskWires) bool {
    const probe = provider_host.Host.create(allocator) catch return false;
    defer probe.destroy();
    probe.ingestMetask(gateway, body, wires) catch return false;
    return true;
}

test "truncated multi-page session refresh reports failed instead of listed and preserves kept cache" {
    const testing = std.testing;
    const net = platform.net;
    const Server = struct {
        listener: net.Socket,
        answers: []const []const u8,

        fn run(self: *@This()) void {
            for (self.answers) |reply| {
                const conn = net.acceptConn(self.listener) orelse return;
                defer net.closeSocket(conn);
                var req_buf: [2048]u8 = undefined;
                var total: usize = 0;
                while (std.mem.indexOf(u8, req_buf[0..total], "\r\n\r\n") == null and total < req_buf.len) {
                    const n = net.recv(conn, req_buf[total..]);
                    if (n < 0 and net.lastSocketFailure() == .interrupted) continue;
                    if (n <= 0) break;
                    total += @intCast(n);
                }
                var sent: usize = 0;
                while (sent < reply.len) {
                    const n = net.send(conn, reply[sent..]);
                    if (n < 0 and net.lastSocketFailure() == .interrupted) continue;
                    if (n <= 0) break;
                    sent += @intCast(n);
                }
            }
        }
    };

    forgetMetask();
    defer forgetMetask();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];

    const bound = try net.listenLoopback(0, 4);
    defer net.closeSocket(bound.sock);
    const page_one = "{\"object\":\"list\",\"data\":[{\"id\":\"glm-5\"}],\"has_more\":true,\"last_id\":\"glm-5\"}";
    const ok_one = std.fmt.comptimePrint("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ page_one.len, page_one });
    const fail_two = "HTTP/1.1 500 Internal Server Error\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
    var server = Server{ .listener = bound.sock, .answers = &.{ ok_one, fail_two } };
    const thread = try std.Thread.spawn(.{}, Server.run, .{&server});
    defer thread.join();

    var gw_buf: [64]u8 = undefined;
    const gw = try std.fmt.bufPrint(&gw_buf, "http://127.0.0.1:{d}", .{bound.port});
    const token_json = try std.fmt.allocPrint(
        testing.allocator,
        "{{\"access_token\":\"at-trunc\",\"refresh_token\":\"rt-trunc\",\"token_type\":\"bearer\",\"expires_in\":3600,\"gateway_url\":\"{s}\",\"models_url\":\"{s}/v1/models\"}}",
        .{ gw, gw },
    );
    defer testing.allocator.free(token_json);
    try ai.api.provider_login.importTokenResponse(testing.allocator, root, Slug.lit("metask"), token_json, null, null);

    const old_kept = "{\"object\":\"list\",\"data\":[{\"id\":\"glm-5\"},{\"id\":\"glm-5-air\"}]}";
    metask_listing_mod.keep(testing.allocator, root, .{ .session = .{ .gateway = gw, .bearer = "" } }, old_kept);
    forgetMetask();

    var failure = Failure{ .status = 0, .message = "" };
    const built = try build(&failure, root, .{ .session = true });
    defer built.host.destroy();
    switch (built.refresh) {
        .failed => |reason| try testing.expectEqualStrings(incomplete_listing_reason, reason),
        else => return error.TestUnexpectedResult,
    }
    const kept_after = metask_listing_mod.kept(testing.allocator, root, .{ .session = .{ .gateway = gw, .bearer = "" } }) orelse return error.TestUnexpectedResult;
    defer testing.allocator.free(kept_after);
    try testing.expectEqualStrings(old_kept, kept_after);
    var adopted_air = false;
    for (built.host.kernel.catalogSnapshot().items()) |*offer| {
        if (offer.provider_id.eqlText("metask") and std.mem.eql(u8, offer.request_model_id, "glm-5-air")) {
            adopted_air = true;
            break;
        }
    }
    try testing.expect(adopted_air);
    const second = try build(&failure, root, .{ .remembered = false });
    defer second.host.destroy();
    var remembered_air = false;
    for (second.host.kernel.catalogSnapshot().items()) |*offer| {
        if (offer.provider_id.eqlText("metask") and std.mem.eql(u8, offer.request_model_id, "glm-5-air")) {
            remembered_air = true;
            break;
        }
    }
    try testing.expect(remembered_air);
}
