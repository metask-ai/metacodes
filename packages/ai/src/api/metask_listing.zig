const std = @import("std");
const pfs = @import("platform").fs;
const time = @import("metacodes-base").util.time;
const log = @import("metacodes-base").util.log;
const catalog_fetch = @import("catalog_fetch.zig");
const models_cache = @import("models_cache.zig");
const profile_mod = @import("../provider/profile.zig");
const metask_profile = @import("../provider/profiles/metask.zig");

pub const Route = union(enum) {
    session: struct { gateway: []const u8, bearer: []const u8 },
    key: struct { messages_url: []const u8, api_key: []const u8 },
};

pub const Fetched = union(enum) { body: []u8, refused, failed: []const u8 };

pub const LISTING_DEADLINE_MS: u32 = models_cache.STARTUP_WAIT_MS;

const MESSAGES_PATH = "/v1/messages";
const MODELS_PATH = "/v1/models";
const SESSION_LIST_NAME = "metask-session-list";
const kept_at_any_age: i64 = std.math.maxInt(i32);

pub fn modelsUrl(gpa: std.mem.Allocator, gateway: []const u8) ![]u8 {
    return std.fmt.allocPrint(gpa, "{s}" ++ MODELS_PATH, .{std.mem.trimEnd(u8, gateway, "/")});
}

pub fn gatewayOrigin(messages_url: []const u8) ?[]const u8 {
    if (!std.mem.endsWith(u8, messages_url, MESSAGES_PATH)) return null;
    return messages_url[0 .. messages_url.len - MESSAGES_PATH.len];
}

pub fn requestGateway(buffer: []u8, base_url: []const u8) ?[]const u8 {
    var base = std.mem.trimEnd(u8, base_url, "/");
    for ([_][]const u8{ MESSAGES_PATH, "/v1/chat/completions" }) |path| {
        if (std.mem.endsWith(u8, base, path)) base = base[0 .. base.len - path.len];
    }
    return gatewayOrigin(keyMessagesUrl(buffer, base) catch return null);
}

pub fn keyMessagesUrl(buffer: []u8, base_url: ?[]const u8) profile_mod.EndpointError![]const u8 {
    return metask_profile.PROFILE.channels[0].endpointFor(metask_profile.PROFILE.endpoint_policy, .anthropic_messages, base_url, buffer);
}

pub fn keptKey(route: Route) models_cache.Key {
    return switch (route) {
        .session => |session| models_cache.Key.ofParts(&.{ std.mem.trimEnd(u8, session.gateway, "/"), MODELS_PATH }, SESSION_LIST_NAME, &.{}),
        .key => |key| models_cache.Key.ofParts(&.{key.messages_url}, "authorization", &.{ "Bearer ", key.api_key }),
    };
}

fn keptUrl(gpa: std.mem.Allocator, route: Route) ![]u8 {
    return switch (route) {
        .session => |session| modelsUrl(gpa, session.gateway),
        .key => |key| gpa.dupe(u8, key.messages_url),
    };
}

pub fn keep(gpa: std.mem.Allocator, state_root: []const u8, route: Route, body: []const u8) void {
    const url = keptUrl(gpa, route) catch return;
    defer gpa.free(url);
    models_cache.store(gpa, state_root, keptKey(route), url, body, time.nowUnix()) catch |err| {
        log.debug("catalog", "Metask's model list was not kept: {s}", .{@errorName(err)});
    };
}

pub fn kept(gpa: std.mem.Allocator, state_root: []const u8, route: Route) ?[]u8 {
    const url = keptUrl(gpa, route) catch return null;
    defer gpa.free(url);
    return models_cache.load(gpa, state_root, keptKey(route), url, time.nowUnix(), kept_at_any_age);
}

pub fn fetch(gpa: std.mem.Allocator, io: std.Io, route: Route, deadline_ms: u32) Fetched {
    const gateway, const secret = switch (route) {
        .session => |session| .{ session.gateway, session.bearer },
        .key => |key| .{ gatewayOrigin(key.messages_url) orelse return .{ .failed = "the Metask address is not a Messages endpoint" }, key.api_key },
    };
    const url = modelsUrl(gpa, gateway) catch return .{ .failed = "out of memory" };
    defer gpa.free(url);
    const answer = catalog_fetch.fetchModelPages(gpa, io, .{
        .url = url,
        .bearer = secret,
        .timeout_ms = deadline_ms,
        .deadline_ms = deadline_ms,
    }) catch |err| return switch (err) {
        error.Unauthorized => .refused,
        error.RateLimited => .{ .failed = "rate limited" },
        error.TimedOut => .{ .failed = "no answer in time" },
        error.HttpError => .{ .failed = "server error" },
        error.TooLarge => .{ .failed = "the list is too large" },
        error.OutOfMemory => .{ .failed = "out of memory" },
        else => .{ .failed = "no connection" },
    };
    return .{ .body = answer.body };
}

pub fn forgetKept(gpa: std.mem.Allocator, state_root: []const u8, gateway: []const u8) void {
    if (state_root.len == 0) return;
    const path = models_cache.pathFor(gpa, state_root, keptKey(.{ .session = .{ .gateway = gateway, .bearer = "" } })) catch return;
    defer gpa.free(path);
    const path_z = gpa.dupeZ(u8, path) catch return;
    defer gpa.free(path_z);
    pfs.unlinkPath(path_z) catch |err| switch (err) {
        error.NotFound => {},
        error.UnlinkFailed => log.debug("catalog", "the kept Metask model list was not deleted", .{}),
    };
}

const testing = std.testing;

const GATEWAY = "http://127.0.0.1:9";
const LIST =
    \\{"object":"list","data":[{"id":"glm-5.3-flash","display_name":"GLM 5.3 Flash","max_tokens":8192}]}
;

fn tmpRoot(tmp: *testing.TmpDir, buf: []u8) ![]const u8 {
    const n = try tmp.dir.realPath(testing.io, buf);
    return buf[0..n];
}

test "requestGateway is the origin of a Messages endpoint, a chat endpoint or a bare origin" {
    var buffer: [256]u8 = undefined;
    for ([_][]const u8{ "http://127.0.0.1:9000", "http://127.0.0.1:9000/", "http://127.0.0.1:9000/v1/messages", "http://127.0.0.1:9000/v1/chat/completions" }) |base_url| {
        try std.testing.expectEqualStrings("http://127.0.0.1:9000", requestGateway(&buffer, base_url).?);
    }
}

test "the kept Metask sign-in list answers whatever its age, and only for its own gateway" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmpRoot(&tmp, &root_buf);
    const url = try modelsUrl(testing.allocator, GATEWAY ++ "/");
    defer testing.allocator.free(url);
    try testing.expectEqualStrings(GATEWAY ++ "/v1/models", url);
    const session: Route = .{ .session = .{ .gateway = GATEWAY, .bearer = "at-one" } };
    try testing.expect(keptKey(session).eql(models_cache.Key.of(url, .{ .name = SESSION_LIST_NAME, .value = "" })));

    try models_cache.store(testing.allocator, root, keptKey(session), url, LIST, time.nowUnix() - 30 * std.time.s_per_day);
    const old = kept(testing.allocator, root, session) orelse return error.NotKept;
    defer testing.allocator.free(old);
    try testing.expectEqualStrings(LIST, old);

    try testing.expect(kept(testing.allocator, root, .{ .session = .{ .gateway = "http://127.0.0.1:10", .bearer = "at-one" } }) == null);

    const newer = "{\"object\":\"list\",\"data\":[{\"id\":\"glm-6\"}]}";
    keep(testing.allocator, root, .{ .session = .{ .gateway = GATEWAY ++ "/", .bearer = "at-two" } }, newer);
    const replaced = kept(testing.allocator, root, session) orelse return error.NotKept;
    defer testing.allocator.free(replaced);
    try testing.expectEqualStrings(newer, replaced);

    forgetKept(testing.allocator, root, GATEWAY);
    try testing.expect(kept(testing.allocator, root, session) == null);
    forgetKept(testing.allocator, root, GATEWAY);
}

test "a key route's kept list is the one the route's model catalog keeps, never another key's, and the file holds no key" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmpRoot(&tmp, &root_buf);
    const messages = GATEWAY ++ "/v1/messages";
    const route: Route = .{ .key = .{ .messages_url = messages, .api_key = "sk-unit-one" } };
    try testing.expect(keptKey(route).eql(models_cache.Key.of(messages, .{ .name = "authorization", .value = "Bearer sk-unit-one" })));
    try testing.expectEqualStrings(GATEWAY, gatewayOrigin(messages).?);
    try testing.expect(gatewayOrigin(GATEWAY ++ "/v1/chat/completions") == null);

    keep(testing.allocator, root, route, LIST);
    const found = kept(testing.allocator, root, route) orelse return error.NotKept;
    defer testing.allocator.free(found);
    try testing.expectEqualStrings(LIST, found);
    try testing.expect(kept(testing.allocator, root, .{ .key = .{ .messages_url = messages, .api_key = "sk-unit-two" } }) == null);
    try testing.expect(kept(testing.allocator, root, .{ .session = .{ .gateway = GATEWAY, .bearer = "sk-unit-one" } }) == null);

    const path = try models_cache.pathFor(testing.allocator, root, keptKey(route));
    defer testing.allocator.free(path);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(testing.io, path, testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(bytes);
    try testing.expect(std.mem.indexOf(u8, bytes, "sk-unit-one") == null);
}

test "a key route lists the Metask gateway, or the address --base-url would route to" {
    var buffer: [256]u8 = undefined;
    try testing.expectEqualStrings(metask_profile.BASE_URL ++ "/v1/messages", try keyMessagesUrl(&buffer, null));
    try testing.expectEqualStrings("http://127.0.0.1:9/v1/messages", try keyMessagesUrl(&buffer, "http://127.0.0.1:9/"));
    try testing.expectError(error.InsecureEndpoint, keyMessagesUrl(&buffer, "http://gateway.example.com"));
}

test "a listing request to a gateway that refuses the connection fails at once" {
    var threaded = @import("platform").signal.threadedIo(testing.allocator, .{});
    defer threaded.deinit();
    const started = time.nowMs();
    const fetched = fetch(testing.allocator, threaded.io(), .{ .key = .{ .messages_url = "http://127.0.0.1:9/v1/messages", .api_key = "sk-unit" } }, LISTING_DEADLINE_MS);
    try testing.expect(fetched == .failed);
    try testing.expect(time.nowMs() - started < LISTING_DEADLINE_MS);
}
