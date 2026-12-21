const std = @import("std");
const base_release_source = @import("metacodes-base").util.release_source;

pub const github_release_base = "https://github.com/metask-ai/metacodes/releases";

pub const cloudbase_release_base = "https://metacode.metask-ai.com/metacodes";

pub const default_release_base = cloudbase_release_base;

/// What an install record says about its source. A record without the
/// member means `.default_release`.
pub const UpdateSource = union(enum) {
    /// Published releases at `default_release_base`.
    default_release,
    /// Published releases at a mirror: a validated, normalized base that is
    /// never the default.
    mirror: []const u8,
    /// A development install built from this checkout (an absolute path).
    checkout: []const u8,

    pub fn eql(a: UpdateSource, b: UpdateSource) bool {
        return switch (a) {
            .default_release => b == .default_release,
            .mirror => |base| b == .mirror and std.mem.eql(u8, base, b.mirror),
            .checkout => |path| b == .checkout and std.mem.eql(u8, path, b.checkout),
        };
    }
};

pub const BaseError = base_release_source.BaseError;

/// `url` as a release source: the default base becomes `.default_release`,
/// anything else a `.mirror` with trailing `/` dropped. `arena` owns the
/// mirror string.
pub fn parseBase(arena: std.mem.Allocator, url: []const u8) (BaseError || error{OutOfMemory})!UpdateSource {
    const trimmed = try checkBase(url);
    if (std.mem.eql(u8, trimmed, default_release_base)) return .default_release;
    return .{ .mirror = try arena.dupe(u8, trimmed) };
}

pub const checkBase = base_release_source.checkBase;
pub const isLoopbackHost = base_release_source.isLoopbackHost;

/// The checkout of a development install: an absolute path, stored as given.
pub fn parseCheckout(arena: std.mem.Allocator, path: []const u8) error{ CheckoutNotAbsolute, OutOfMemory }!UpdateSource {
    if (path.len == 0 or !std.fs.path.isAbsolute(path)) return error.CheckoutNotAbsolute;
    return .{ .checkout = try arena.dupe(u8, path) };
}

/// The `update_source` member as JSON: `{"kind":"release","base":…}` or
/// `{"kind":"checkout","path":…}`. The default is no member at all.
pub const Json = struct {
    kind: []const u8,
    base: ?[]const u8 = null,
    path: ?[]const u8 = null,

    pub fn from(source: UpdateSource) ?Json {
        return switch (source) {
            .default_release => null,
            .mirror => |base| .{ .kind = "release", .base = base },
            .checkout => |path| .{ .kind = "checkout", .path = path },
        };
    }

    /// The source a record names, validated as the installer would write it;
    /// null for a member that is not one (unknown kind, missing or invalid
    /// value, or both values).
    pub fn toSource(self: Json, arena: std.mem.Allocator) error{OutOfMemory}!?UpdateSource {
        if (std.mem.eql(u8, self.kind, "release")) {
            if (self.path != null) return null;
            const base = self.base orelse return null;
            return parseBase(arena, base) catch |err| switch (err) {
                error.OutOfMemory => |e| return e,
                else => null,
            };
        }
        if (std.mem.eql(u8, self.kind, "checkout")) {
            if (self.base != null) return null;
            const path = self.path orelse return null;
            return parseCheckout(arena, path) catch |err| switch (err) {
                error.OutOfMemory => |e| return e,
                else => null,
            };
        }
        return null;
    }
};

const testing = std.testing;

test "parseBase: the default, mirrors, and what is refused" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expect((try parseBase(arena, default_release_base)) == .default_release);
    try testing.expect((try parseBase(arena, default_release_base ++ "/")) == .default_release);
    try testing.expectEqualStrings(github_release_base, (try parseBase(arena, github_release_base ++ "/")).mirror);
    const mirror = try parseBase(arena, "https://mirror.example/metacodes/releases//");
    try testing.expectEqualStrings("https://mirror.example/metacodes/releases", mirror.mirror);
    try testing.expectEqualStrings("http://127.0.0.1:8123/r", (try parseBase(arena, "http://127.0.0.1:8123/r")).mirror);
    try testing.expectEqualStrings("http://localhost:1/r", (try parseBase(arena, "http://localhost:1/r")).mirror);
    try testing.expectEqualStrings("http://[::1]:9/r", (try parseBase(arena, "http://[::1]:9/r")).mirror);

    try testing.expectError(error.InsecureReleaseBase, parseBase(arena, "http://mirror.example/releases"));
    try testing.expectError(error.InsecureReleaseBase, parseBase(arena, "http://128.0.0.1/releases"));
    try testing.expectError(error.ReleaseBaseHasCredentials, parseBase(arena, "https://user:pw@mirror.example/r"));
    try testing.expectError(error.ReleaseBaseHasCredentials, parseBase(arena, "https://token@mirror.example/r"));
    try testing.expectError(error.ReleaseBaseHasCredentials, parseBase(arena, "https://mirror.example/r?token=x"));
    try testing.expectError(error.ReleaseBaseHasCredentials, parseBase(arena, "https://mirror.example/r#x"));
    try testing.expectError(error.InvalidReleaseBase, parseBase(arena, "ftp://mirror.example/r"));
    try testing.expectError(error.InvalidReleaseBase, parseBase(arena, "file:///srv/releases"));
    try testing.expectError(error.InvalidReleaseBase, parseBase(arena, "mirror.example/releases"));
    try testing.expectError(error.InvalidReleaseBase, parseBase(arena, ""));
}

test "Json round-trips every source and rejects a malformed member" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expect(Json.from(.default_release) == null);
    const mirror: UpdateSource = .{ .mirror = "https://mirror.example/r" };
    try testing.expect((try Json.from(mirror).?.toSource(arena)).?.eql(mirror));
    const checkout: UpdateSource = .{ .checkout = "/home/me/src/metacodes" };
    try testing.expect((try Json.from(checkout).?.toSource(arena)).?.eql(checkout));

    // A recorded default base is the default, however it was spelled.
    try testing.expect((try (Json{ .kind = "release", .base = default_release_base ++ "/" }).toSource(arena)).? == .default_release);
    try testing.expect((try (Json{ .kind = "release", .base = github_release_base }).toSource(arena)).?.eql(.{ .mirror = github_release_base }));
    try testing.expect((try (Json{ .kind = "release" }).toSource(arena)) == null);
    try testing.expect((try (Json{ .kind = "release", .base = "http://mirror.example/r" }).toSource(arena)) == null);
    try testing.expect((try (Json{ .kind = "release", .base = "https://m.example/r", .path = "/x" }).toSource(arena)) == null);
    try testing.expect((try (Json{ .kind = "checkout", .path = "relative/dir" }).toSource(arena)) == null);
    try testing.expect((try (Json{ .kind = "checkout", .path = "/x", .base = "https://m.example/r" }).toSource(arena)) == null);
    try testing.expect((try (Json{ .kind = "tarball", .path = "/x" }).toSource(arena)) == null);
}
