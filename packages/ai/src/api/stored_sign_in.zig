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
    state: enum { prepared, committed, finished, rolled_back } = .prepared,

    const Choice = struct {
        credentials: auth.StoredCredentials,
        snapshot: oauth.StoredSnapshot,

        fn deinit(self: *Choice, allocator: std.mem.Allocator) void {
            self.credentials.deinit(allocator);
            self.snapshot.deinit();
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
            var snapshot = try captureAuth(allocator, root);
            errdefer snapshot.deinit();
            failure.step = .auth_file_write;
            try credentials.recordSessionChoice(allocator, selected, effort);
            choice = .{ .credentials = credentials, .snapshot = snapshot };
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
        if (self.choice) |stored| auth.saveDefault(self.allocator, self.root, stored.credentials) catch |err| {
            failure.step = .auth_file_write;
            failure.rollback_error = self.rollback();
            return err;
        };
        self.state = .committed;
    }

    pub fn rollback(self: *StoredSignIn) ?anyerror {
        std.debug.assert(self.state == .prepared or self.state == .committed);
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

    pub fn finish(self: *StoredSignIn, token_json: []const u8) Completion {
        std.debug.assert(self.state == .committed);
        self.state = .finished;
        return .{
            .replaced = metask.revokeReplaced(self.allocator, self.session.contents, token_json, metask.siteUrl(), REVOKE_WAIT_MS),
            .default = if (self.choice != null) forgetDefault(self.allocator, self.root) else .none,
        };
    }
};

fn captureAuth(allocator: std.mem.Allocator, root: []const u8) !oauth.StoredSnapshot {
    const path = try auth.authFilePath(allocator, root);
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
