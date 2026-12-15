const std = @import("std");
const auth = @import("../core/auth.zig");
const oauth = @import("../provider/oauth.zig");
const ids = @import("../provider/ids.zig");
const config = @import("../provider/config_store.zig");
const login = @import("provider_login.zig");
const metask = @import("metask_oauth.zig");
const types = @import("../types.zig");
const pfs = @import("platform").fs;

pub const REVOKE_WAIT_MS: u64 = 5_000;
pub const DefaultForgotten = union(enum) { none, forgotten, unreadable: anyerror, failed: anyerror };
pub const Failure = struct {
    step: enum { session, auth_file_read, auth_file_write } = .session,
    rollback_error: ?anyerror = null,
};
pub const Completion = struct {
    replaced: metask.ReplacedOutcome,
    default: DefaultForgotten,
};

pub const StoredSignIn = struct {
    allocator: std.mem.Allocator,
    root: []const u8,
    session: oauth.StoredSnapshot,
    choice: ?Choice,
    state: union(enum) {
        prepared,
        committed: struct { session: Stamp, choice: ?Stamp },
        finished,
        rolled_back,
        conflicted,
    } = .prepared,

    const Choice = struct {
        credentials: auth.StoredCredentials,
        snapshot: oauth.StoredSnapshot,
        source_path: []u8,

        fn deinit(self: *Choice, allocator: std.mem.Allocator) void {
            self.credentials.deinit(allocator);
            self.snapshot.deinit();
            allocator.free(self.source_path);
        }
    };

    pub fn prepare(allocator: std.mem.Allocator, root: []const u8, model: ?[]const u8, effort: ?types.ReasoningEffort, failure: *Failure) !StoredSignIn {
        failure.* = .{};
        var choice: ?Choice = null;
        errdefer if (choice) |*stored| stored.deinit(allocator);
        if (model) |selected| {
            failure.step = .auth_file_read;
            var credentials = auth.loadDefault(allocator, root) catch |err| switch (err) {
                error.NotFound, error.NoHome => auth.StoredCredentials{},
                else => return err,
            };
            errdefer credentials.deinit(allocator);
            const source_path = try auth.authFilePath(allocator, root);
            errdefer allocator.free(source_path);
            var snapshot = try captureAuth(allocator, source_path);
            errdefer snapshot.deinit();
            failure.step = .auth_file_write;
            try credentials.recordSessionChoice(allocator, selected, effort);
            choice = .{ .credentials = credentials, .snapshot = snapshot, .source_path = source_path };
        }
        failure.step = .session;
        const session = try oauth.StoredSnapshot.capture(allocator, root, ids.Slug.lit("metask"));
        return .{ .allocator = allocator, .root = root, .session = session, .choice = choice };
    }

    pub fn deinit(self: *StoredSignIn) void {
        if (self.state == .committed) _ = self.rollback();
        self.session.deinit();
        if (self.choice) |*stored| stored.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn commit(self: *StoredSignIn, token_json: []const u8, diagnostic: ?*login.ImportDiagnostic, failure: *Failure) !void {
        std.debug.assert(self.state == .prepared);
        failure.* = .{};
        login.importTokenResponse(self.allocator, self.root, ids.Slug.lit("metask"), token_json, null, diagnostic) catch |err| {
            failure.rollback_error = self.rollback();
            return err;
        };
        if (self.choice) |stored| auth.saveToPath(self.allocator, stored.snapshot.path, stored.credentials) catch |err| {
            failure.step = .auth_file_write;
            failure.rollback_error = self.rollback();
            return err;
        };
        const owned_session = Stamp.capture(self.session.path) catch |err| {
            failure.rollback_error = self.rollback();
            return err;
        };
        const owned_choice = if (self.choice) |stored| Stamp.capture(stored.snapshot.path) catch |err| {
            failure.rollback_error = self.rollback();
            return err;
        } else null;
        self.state = .{ .committed = .{ .session = owned_session, .choice = owned_choice } };
    }

    pub fn rollback(self: *StoredSignIn) ?anyerror {
        std.debug.assert(self.state == .prepared or self.state == .committed);
        if (self.state == .committed) self.requireOwnership() catch |err| return err;
        var first: ?anyerror = null;
        self.session.restore() catch |err| {
            first = err;
        };
        if (self.choice) |*stored| stored.snapshot.restore() catch |err| {
            if (first == null) first = err;
        };
        self.state = .rolled_back;
        return first;
    }

    pub fn finish(self: *StoredSignIn, token_json: []const u8) !Completion {
        std.debug.assert(self.state == .committed);
        try self.requireOwnership();
        self.state = .finished;
        return .{
            .replaced = metask.revokeReplaced(self.allocator, self.session.contents, token_json, metask.siteUrl(), REVOKE_WAIT_MS),
            .default = if (self.choice != null) forgetDefault(self.allocator, self.root) else .none,
        };
    }

    fn requireOwnership(self: *StoredSignIn) !void {
        errdefer self.state = .conflicted;
        const owned = self.state.committed;
        if (!owned.session.eql(try Stamp.capture(self.session.path))) return error.SignInChanged;
        if (self.choice) |stored| {
            if (!sameTarget(stored.source_path, stored.snapshot.path)) return error.SignInChanged;
            if (!owned.choice.?.eql(try Stamp.capture(stored.snapshot.path))) return error.SignInChanged;
        }
    }
};

const Stamp = struct {
    info: pfs.PathStat,
    identity: pfs.FileIdentity,
    digest: [32]u8,

    fn capture(path: []const u8) !Stamp {
        var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const path_z = try std.fmt.bufPrintZ(&path_buffer, "{s}", .{path});
        const before = pfs.statNoFollow(path_z) catch return error.SignInChanged;
        if (before.kind != .regular) return error.SignInChanged;
        var flags: pfs.O = .{ .ACCMODE = .RDONLY, .NOFOLLOW = true, .CLOEXEC = true };
        if (@hasField(pfs.O, "NONBLOCK")) flags.NONBLOCK = true;
        const fd = try pfs.openZ(path_z, flags, 0);
        defer pfs.close(fd);
        const identity = try pfs.regularFileIdentity(fd) orelse return error.SignInChanged;
        var hash = std.crypto.hash.sha2.Sha256.init(.{});
        var buffer: [4096]u8 = undefined;
        defer std.crypto.secureZero(u8, &buffer);
        while (true) {
            const count = try pfs.readZ(fd, &buffer);
            if (count == 0) break;
            hash.update(buffer[0..count]);
        }
        const after = pfs.statNoFollow(path_z) catch return error.SignInChanged;
        if (!before.eql(after)) return error.SignInChanged;
        return .{ .info = after, .identity = identity, .digest = hash.finalResult() };
    }

    fn eql(left: Stamp, right: Stamp) bool {
        return left.info.eql(right.info) and std.meta.eql(left.identity, right.identity) and std.mem.eql(u8, &left.digest, &right.digest);
    }
};

fn sameTarget(source: []const u8, target: []const u8) bool {
    var source_z: [std.fs.max_path_bytes]u8 = undefined;
    var target_z: [std.fs.max_path_bytes]u8 = undefined;
    var source_buffer: [std.fs.max_path_bytes]u8 = undefined;
    var target_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const source_path = std.fmt.bufPrintZ(&source_z, "{s}", .{source}) catch return false;
    const target_path = std.fmt.bufPrintZ(&target_z, "{s}", .{target}) catch return false;
    const source_final = pfs.finalPath(source_path, &source_buffer) orelse return false;
    const target_final = pfs.finalPath(target_path, &target_buffer) orelse return false;
    return std.mem.eql(u8, std.mem.span(source_final), std.mem.span(target_final));
}

fn captureAuth(allocator: std.mem.Allocator, source: []const u8) !oauth.StoredSnapshot {
    const source_z = try allocator.dupeZ(u8, source);
    defer allocator.free(source_z);
    var resolved_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = if (pfs.finalPath(source_z, &resolved_buffer)) |resolved|
        try allocator.dupe(u8, std.mem.span(resolved))
    else switch (pfs.pathKindNoFollow(source_z)) {
        .missing => try allocator.dupe(u8, source),
        else => return error.UnsafeAuthPath,
    };
    errdefer allocator.free(path);
    const contents = oauth.readFile(allocator, path) catch |err| switch (err) {
        error.OpenFailed => if (pfs.lastErrnoIs(.NOENT)) null else return err,
        else => return err,
    };
    return .{ .allocator = allocator, .path = path, .contents = contents };
}

pub fn forgetDefault(allocator: std.mem.Allocator, root: []const u8) DefaultForgotten {
    var store = config.Store.initHome(allocator, root) catch |err| switch (err) {
        error.NoHome => return .none,
        else => return .{ .failed = err },
    };
    defer store.deinit();
    var document = store.load() catch |err| return .{ .unreadable = err };
    defer document.deinit();
    if (document.global_selection == null) return .none;
    const outcome = config.clearGlobalSelection(&store, null) catch |err| return .{ .failed = err };
    return if (outcome.cleared) .forgotten else .none;
}

test "a route switch rollback restores the original auth bytes and an absent session" {
    if (std.c.getenv(auth.AUTH_FILE_ENV) != null or std.c.getenv("METACODES_OAUTH_DIR") != null) return error.SkipZigTest;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = buffer[0..try tmp.dir.realPath(std.testing.io, &buffer)];
    const original = "{ \"selected_model\": \"old\", \"unknown\": true }\n";
    const auth_path = try auth.authFilePath(a, root);
    defer a.free(auth_path);
    try @import("metacodes-base").util.fs.writeAtomicPrivate(a, auth_path, original);
    var failure: Failure = .{};
    var transaction = try StoredSignIn.prepare(a, root, "new", .low, &failure);
    defer transaction.deinit();
    const token = "{\"access_token\":\"test-access\",\"refresh_token\":\"test-refresh\",\"expires_in\":3600,\"gateway_url\":\"https://example.com\",\"models_url\":\"https://example.com/v1/models\"}";
    try transaction.commit(token, null, &failure);
    try std.testing.expect(transaction.rollback() == null);
    const restored = try oauth.readFile(a, auth_path);
    defer auth.secureFree(a, restored);
    try std.testing.expectEqualStrings(original, restored);
    var snapshot = try oauth.StoredSnapshot.capture(a, root, ids.Slug.lit("metask"));
    defer snapshot.deinit();
    try std.testing.expect(snapshot.contents == null);
}

test "stored sign-in restores an auth symlink target without replacing the link" {
    if (std.c.getenv(auth.AUTH_FILE_ENV) != null or std.c.getenv("METACODES_OAUTH_DIR") != null) return error.SkipZigTest;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    const target = try std.fs.path.join(a, &.{ root, "shared-auth.json" });
    defer a.free(target);
    const original = "{ \"api_key\": \"old-key\" }\n";
    try @import("metacodes-base").util.fs.writeAtomicPrivate(a, target, original);
    try @import("platform").test_support.symlinkOrSkip(tmp.dir, std.testing.io, "shared-auth.json", "auth.json", .{});
    var failure: Failure = .{};
    var transaction = try StoredSignIn.prepare(a, root, "new", .low, &failure);
    defer transaction.deinit();
    try transaction.commit(TEST_TOKEN, null, &failure);
    try std.testing.expect(transaction.rollback() == null);
    const link_path = try std.fs.path.joinZ(a, &.{ root, "auth.json" });
    defer a.free(link_path);
    try std.testing.expect(pfs.isSymlink(link_path));
    const restored = try oauth.readFile(a, target);
    defer auth.secureFree(a, restored);
    try std.testing.expectEqualStrings(original, restored);
    const through_link = try oauth.readFile(a, link_path);
    defer auth.secureFree(a, through_link);
    try std.testing.expectEqualStrings(original, through_link);
}

const TEST_TOKEN = "{\"access_token\":\"test-access\",\"refresh_token\":\"test-refresh\",\"expires_in\":3600,\"gateway_url\":\"https://example.com\",\"models_url\":\"https://example.com/v1/models\"}";

test "stored sign-in rollback preserves later key session deletion and same-byte replacements" {
    if (std.c.getenv(auth.AUTH_FILE_ENV) != null or std.c.getenv("METACODES_OAUTH_DIR") != null) return error.SkipZigTest;
    const a = std.testing.allocator;
    const Change = enum { key, token, logout, same_bytes };
    for (std.enums.values(Change)) |change| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
        try auth.saveDefault(a, root, .{ .api_key = @constCast("old-key") });
        var failure: Failure = .{};
        var transaction = try StoredSignIn.prepare(a, root, "new", .low, &failure);
        defer transaction.deinit();
        try transaction.commit(TEST_TOKEN, null, &failure);
        const auth_path = try auth.authFilePath(a, root);
        defer a.free(auth_path);
        switch (change) {
            .key => try auth.saveDefault(a, root, .{ .api_key = @constCast("later-key") }),
            .token => try login.importTokenResponse(a, root, ids.Slug.lit("metask"), "{\"access_token\":\"later-access\",\"refresh_token\":\"later-refresh\",\"expires_in\":3600,\"gateway_url\":\"https://example.com\",\"models_url\":\"https://example.com/v1/models\"}", null, null),
            .logout => {
                try auth.clearDefault(a, root);
                try tmp.dir.deleteFile(std.testing.io, "oauth/metask.json");
            },
            .same_bytes => {
                const bytes = try oauth.readFile(a, auth_path);
                defer auth.secureFree(a, bytes);
                try @import("metacodes-base").util.fs.writeAtomicPrivate(a, auth_path, bytes);
                const original = transaction.state.committed.choice.?;
                var replacement = try Stamp.capture(auth_path);
                replacement.info = original.info;
                try std.testing.expect(!original.eql(replacement));
            },
        }
        var before_auth = try captureAuth(a, auth_path);
        defer before_auth.deinit();
        var before_session = try oauth.StoredSnapshot.capture(a, root, ids.Slug.lit("metask"));
        defer before_session.deinit();
        try std.testing.expectEqual(error.SignInChanged, transaction.rollback().?);
        var after_auth = try captureAuth(a, auth_path);
        defer after_auth.deinit();
        var after_session = try oauth.StoredSnapshot.capture(a, root, ids.Slug.lit("metask"));
        defer after_session.deinit();
        try std.testing.expectEqualDeep(before_auth.contents, after_auth.contents);
        try std.testing.expectEqualDeep(before_session.contents, after_session.contents);
    }
}
