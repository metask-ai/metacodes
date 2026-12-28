const std = @import("std");
const json_depth = @import("metacodes-base").util.json_depth;
const auth = @import("../core/auth.zig");
const oauth = @import("../provider/oauth.zig");
const ids = @import("../provider/ids.zig");
const config = @import("../provider/config_store.zig");
const login = @import("provider_login.zig");
const metask = @import("metask_oauth.zig");
const types = @import("../types.zig");
const pfs = @import("platform").fs;
const fs_util = @import("metacodes-base").util.fs;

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
    fresh: bool,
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
        failure.step = .auth_file_read;
        try checkAuthFile(allocator, root);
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
        return .{ .allocator = allocator, .root = root, .session = session, .choice = choice, .fresh = session.contents == null };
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
        const replaced = metask.revokeReplaced(self.allocator, self.session.contents, token_json, metask.siteUrl(), REVOKE_WAIT_MS);
        if (self.choice != null) return .{ .replaced = replaced, .default = forgetDefault(self.allocator, self.root) };
        try dropSignInCredentials(self.allocator, self.root, self.fresh);
        return .{ .replaced = replaced, .default = if (self.fresh) forgetDefault(self.allocator, self.root) else .none };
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

const Resolved = union(enum) {
    absent,
    file: []u8,
    dangling,
};

fn resolveAuth(allocator: std.mem.Allocator, path: []const u8) (error{ UnsafeAuthPath, AuthPathUnreachable } || std.mem.Allocator.Error)!Resolved {
    const path_z = try allocator.dupeZ(u8, path);
    defer allocator.free(path_z);
    var resolved_buffer: [std.fs.max_path_bytes]u8 = undefined;
    if (pfs.finalPath(path_z, &resolved_buffer)) |resolved| {
        if (pfs.pathKindNoFollow(resolved) != .regular) return error.UnsafeAuthPath;
        return .{ .file = try allocator.dupe(u8, std.mem.span(resolved)) };
    }
    return switch (pfs.pathKindNoFollow(path_z)) {
        .missing => .absent,
        .regular, .unavailable => error.AuthPathUnreachable,
        .other => if (pfs.isSymlink(path_z)) resolveDanglingCheck(allocator, path, path_z) else error.UnsafeAuthPath,
    };
}

fn resolveDanglingCheck(allocator: std.mem.Allocator, path: []const u8, path_z: [*:0]const u8) (error{ UnsafeAuthPath, AuthPathUnreachable } || std.mem.Allocator.Error)!Resolved {
    var link_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const link = pfs.readLink(path_z, &link_buffer) orelse return error.AuthPathUnreachable;
    const target = if (std.fs.path.isAbsolute(link))
        try allocator.dupe(u8, link)
    else
        try std.fs.path.join(allocator, &.{ std.fs.path.dirname(path) orelse ".", link });
    defer allocator.free(target);
    const target_z = try allocator.dupeZ(u8, target);
    defer allocator.free(target_z);
    return switch (pfs.pathKindNoFollow(target_z)) {
        .missing => .dangling,
        .regular, .unavailable => error.AuthPathUnreachable,
        .other => error.UnsafeAuthPath,
    };
}

pub const AuthPathError = error{ DanglingAuthLink, UnsafeAuthPath, AuthPathUnreachable } || std.mem.Allocator.Error;

fn resolveAuthPath(allocator: std.mem.Allocator, path: []const u8) AuthPathError![]u8 {
    return switch (try resolveAuth(allocator, path)) {
        .absent => allocator.dupe(u8, path),
        .file => |file| file,
        .dangling => error.DanglingAuthLink,
    };
}

pub fn setSessionChoice(allocator: std.mem.Allocator, path: []const u8, model: []const u8, effort: ?types.ReasoningEffort) !void {
    const target = try resolveAuthPath(allocator, path);
    defer allocator.free(target);
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var object = readAuthObject(arena, target) catch |err| switch (err) {
        error.NotFound => std.json.ObjectMap.empty,
        else => return err,
    };
    try object.put(arena, "selected_model", .{ .string = model });
    if (effort) |value| {
        try object.put(arena, "reasoning_effort", .{ .string = value.name() });
    } else {
        _ = object.swapRemove("reasoning_effort");
    }
    try writeAuthObject(allocator, target, object);
}

pub fn dropKeys(allocator: std.mem.Allocator, path: []const u8, names: []const []const u8) !void {
    const target = try resolveAuthPath(allocator, path);
    defer allocator.free(target);
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var object = readAuthObject(arena, target) catch |err| switch (err) {
        error.NotFound => return,
        else => return err,
    };
    for (names) |name| _ = object.swapRemove(name);
    try writeAuthObject(allocator, target, object);
}

fn readAuthObject(arena: std.mem.Allocator, path: []const u8) !std.json.ObjectMap {
    const path_z = try arena.dupeZ(u8, path);
    const fd = fs_util.openPrivateRead(path_z.ptr);
    if (fd < 0) {
        if (pfs.lastErrnoIs(.NOENT)) return error.NotFound;
        return error.OpenFailed;
    }
    defer _ = pfs.close(fd);
    var content = std.ArrayList(u8).empty;
    var buf: [4096]u8 = undefined;
    while (true) {
        const n = pfs.read(fd, buf[0..]);
        if (n < 0) return error.ReadFailed;
        if (n == 0) break;
        try content.appendSlice(arena, buf[0..@intCast(n)]);
    }
    const value = try json_depth.parseFromSliceLeaky(std.json.Value, arena, content.items, .{});
    return switch (value) {
        .object => |object| object,
        else => error.InvalidCredentials,
    };
}

fn checkAuthFile(allocator: std.mem.Allocator, root: []const u8) !void {
    const path = auth.authFilePath(allocator, root) catch |err| switch (err) {
        error.NoHome => return,
        else => return err,
    };
    defer allocator.free(path);
    const target = try resolveAuthPath(allocator, path);
    defer allocator.free(target);
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    _ = readAuthObject(arena_state.allocator(), target) catch |err| switch (err) {
        error.NotFound => return,
        else => return err,
    };
}

fn authRemoval(allocator: std.mem.Allocator, path: []const u8) (error{ UnsafeAuthPath, AuthPathUnreachable } || std.mem.Allocator.Error)!?[]u8 {
    return switch (try resolveAuth(allocator, path)) {
        .absent, .dangling => null,
        .file => |file| file,
    };
}

pub fn checkAuthRemoval(allocator: std.mem.Allocator, path: []const u8) (error{ UnsafeAuthPath, AuthPathUnreachable } || std.mem.Allocator.Error)!void {
    if (try authRemoval(allocator, path)) |target| allocator.free(target);
}

pub fn removeAuthFile(allocator: std.mem.Allocator, path: []const u8) (error{ UnsafeAuthPath, AuthPathUnreachable, UnlinkFailed } || std.mem.Allocator.Error)!void {
    const target = try authRemoval(allocator, path);
    defer if (target) |owned| allocator.free(owned);
    if (target) |owned| {
        const target_z = try allocator.dupeZ(u8, owned);
        defer allocator.free(target_z);
        try unlinkAuthFile(target_z);
    }
    const path_z = try allocator.dupeZ(u8, path);
    defer allocator.free(path_z);
    try unlinkAuthFile(path_z);
}

fn unlinkAuthFile(path_z: [*:0]const u8) error{UnlinkFailed}!void {
    pfs.unlinkPath(path_z) catch |err| switch (err) {
        error.NotFound => return,
        error.UnlinkFailed => return error.UnlinkFailed,
    };
}

fn writeAuthObject(allocator: std.mem.Allocator, path: []const u8, object: std.json.ObjectMap) !void {
    const bytes = try json_depth.writeAlloc(allocator, std.json.Value{ .object = object }, .{ .whitespace = .indent_2 });
    defer allocator.free(bytes);
    try fs_util.writeAtomicPrivate(allocator, path, bytes);
}

fn dropSignInCredentials(allocator: std.mem.Allocator, root: []const u8, fresh: bool) !void {
    const path = auth.authFilePath(allocator, root) catch |err| switch (err) {
        error.NoHome => return,
        else => return err,
    };
    defer allocator.free(path);
    const names: []const []const u8 = if (fresh)
        &.{ "api_key", "oauth", "selected_model", "reasoning_effort" }
    else
        &.{ "api_key", "oauth" };
    try dropKeys(allocator, path, names);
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

test "a sign-in is refused before anything is stored when auth.json cannot be read" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    if (std.c.getenv(auth.AUTH_FILE_ENV) != null or std.c.getenv("METACODES_OAUTH_DIR") != null) return error.SkipZigTest;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    const session = "{\"schema_version\":1,\"access_token\":\"at-old\"}";
    try tmp.dir.createDirPath(std.testing.io, "oauth");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "oauth/metask.json", .data = session });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "auth.json", .data = "{\"api_key\":\"sk-kept\"}" });
    const auth_path = try auth.authFilePath(a, root);
    defer a.free(auth_path);
    const auth_z = try a.dupeZ(u8, auth_path);
    defer a.free(auth_z);
    _ = pfs.chmod(auth_z.ptr, 0o000);
    defer _ = pfs.chmod(auth_z.ptr, 0o600);

    var failure: Failure = .{};
    try std.testing.expectError(error.OpenFailed, StoredSignIn.prepare(a, root, null, null, &failure));
    try std.testing.expect(failure.step == .auth_file_read);

    _ = pfs.chmod(auth_z.ptr, 0o600);
    const after = try tmp.dir.readFileAlloc(std.testing.io, "oauth/metask.json", a, .limited(1 << 16));
    defer a.free(after);
    try std.testing.expectEqualStrings(session, after);
}

test "a sign-in is refused with the dangling-link reason when auth.json links to a file that does not exist" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    if (std.c.getenv(auth.AUTH_FILE_ENV) != null or std.c.getenv("METACODES_OAUTH_DIR") != null) return error.SkipZigTest;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    try @import("platform").test_support.symlinkOrSkip(tmp.dir, std.testing.io, "missing.json", "auth.json", .{});
    var failure: Failure = .{};
    try std.testing.expectError(error.DanglingAuthLink, StoredSignIn.prepare(a, root, null, null, &failure));
}

test "a sign-in is refused as not a regular file when auth.json is a directory" {
    if (std.c.getenv(auth.AUTH_FILE_ENV) != null or std.c.getenv("METACODES_OAUTH_DIR") != null) return error.SkipZigTest;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    try tmp.dir.createDirPath(std.testing.io, "auth.json");
    var failure: Failure = .{};
    try std.testing.expectError(error.UnsafeAuthPath, StoredSignIn.prepare(a, root, null, null, &failure));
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

test "setSessionChoice keeps every other field of auth.json and changes only the choice" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    const path = try std.fs.path.join(a, &.{ root, "auth.json" });
    defer a.free(path);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "auth.json", .data = "{\"api_key\":\"sk-kept\",\"unknown\":true,\"selected_model\":\"old\",\"reasoning_effort\":\"high\"}" });

    try setSessionChoice(a, path, "glm-5", null);

    const after = try tmp.dir.readFileAlloc(std.testing.io, "auth.json", a, .limited(1 << 16));
    defer a.free(after);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, after, .{});
    defer parsed.deinit();
    const object = parsed.value.object;
    try std.testing.expectEqualStrings("sk-kept", object.get("api_key").?.string);
    try std.testing.expect(object.get("unknown").?.bool);
    try std.testing.expectEqualStrings("glm-5", object.get("selected_model").?.string);
    try std.testing.expect(object.get("reasoning_effort") == null);
}

test "setSessionChoice whose write fails leaves auth.json whole" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    const path = try std.fs.path.join(a, &.{ root, "auth.json" });
    defer a.free(path);
    const before = "{\"api_key\":\"sk-kept\",\"selected_model\":\"old\"}";
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "auth.json", .data = before });
    try tmp.dir.createDirPath(std.testing.io, "auth.json.tmp");

    try std.testing.expectError(error.PersistFailed, setSessionChoice(a, path, "glm-5", null));

    const after = try tmp.dir.readFileAlloc(std.testing.io, "auth.json", a, .limited(1 << 16));
    defer a.free(after);
    try std.testing.expectEqualStrings(before, after);
}

test "setSessionChoice creates auth.json with the choice when there is none" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    const path = try std.fs.path.join(a, &.{ root, "auth.json" });
    defer a.free(path);

    try setSessionChoice(a, path, "glm-5", .low);

    const after = try tmp.dir.readFileAlloc(std.testing.io, "auth.json", a, .limited(1 << 16));
    defer a.free(after);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, after, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("glm-5", parsed.value.object.get("selected_model").?.string);
    try std.testing.expectEqualStrings("low", parsed.value.object.get("reasoning_effort").?.string);
}

test "setSessionChoice refuses an unreadable auth.json and leaves its bytes whole" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    const path = try std.fs.path.join(a, &.{ root, "auth.json" });
    defer a.free(path);
    const before = "{\"api_key\":\"sk-kept\",\"selected_model\":\"old\"}";
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "auth.json", .data = before });
    const path_z = try a.dupeZ(u8, path);
    defer a.free(path_z);
    _ = pfs.chmod(path_z.ptr, 0o000);
    defer _ = pfs.chmod(path_z.ptr, 0o600);

    try std.testing.expect(std.meta.isError(setSessionChoice(a, path, "glm-5", null)));

    _ = pfs.chmod(path_z.ptr, 0o600);
    const after = try tmp.dir.readFileAlloc(std.testing.io, "auth.json", a, .limited(1 << 16));
    defer a.free(after);
    try std.testing.expectEqualStrings(before, after);
}

test "setSessionChoice through a symlink keeps the link and writes the choice into its target" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    const link = try std.fs.path.join(a, &.{ root, "auth.json" });
    defer a.free(link);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "target.json", .data = "{\"api_key\":\"sk-kept\",\"unknown\":true,\"selected_model\":\"old\"}" });
    const link_z = try a.dupeZ(u8, link);
    defer a.free(link_z);
    try @import("platform").test_support.symlinkOrSkip(tmp.dir, std.testing.io, "target.json", "auth.json", .{});

    try setSessionChoice(a, link, "glm-5", null);

    try std.testing.expect(pfs.pathKindNoFollow(link_z.ptr) == .other);
    const after = try tmp.dir.readFileAlloc(std.testing.io, "target.json", a, .limited(1 << 16));
    defer a.free(after);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, after, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("sk-kept", parsed.value.object.get("api_key").?.string);
    try std.testing.expect(parsed.value.object.get("unknown").?.bool);
    try std.testing.expectEqualStrings("glm-5", parsed.value.object.get("selected_model").?.string);
}

test "setSessionChoice refuses an auth.json nested 300 levels deep and leaves its bytes whole" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    const path = try std.fs.path.join(a, &.{ root, "auth.json" });
    defer a.free(path);
    const deep = try json_depth.nested(a, "{\"api_key\":\"sk-kept\",\"x\":", 300, "}");
    defer a.free(deep);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "auth.json", .data = deep });

    try std.testing.expect(std.meta.isError(setSessionChoice(a, path, "glm-5", null)));

    const after = try tmp.dir.readFileAlloc(std.testing.io, "auth.json", a, .limited(1 << 16));
    defer a.free(after);
    try std.testing.expectEqualStrings(deep, after);
}
