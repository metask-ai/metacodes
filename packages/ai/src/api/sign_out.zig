//! Signing out of Metask (#485, #499 part 2): both of its sign-ins, and the
//! remembered default when that is Metask's.
//!
//! Metask has two sign-ins that reach the same account, and both store the
//! Metask session in `<state root>/oauth/metask.json` with its refresh token
//! (#527): the browser one (`metacodes login`, `/login`) and the device-code
//! one (`metacodes login --provider metask`). `<state root>/auth.json` holds
//! the browser sign-in's model and reasoning level, or a key, or a browser
//! sign-in older than #527. Signing out removes both files, so no Metask
//! credential stays on the machine; the CLI's `metacodes logout` and the
//! TUI's `/logout` share this. They revoke the session at the server first
//! (`metask_oauth.revokeStoredSession`).
//!
//! A stored `/model` default that resolves to Metask is forgotten with them:
//! the next plain start would otherwise try Metask without a sign-in. Keys of
//! other providers (`.env`, `keys/<provider>.json`) are not Metask's and are
//! never touched here.

const std = @import("std");
const pfs = @import("platform").fs;
const platform_paths = @import("platform").paths;
const state_recovery = @import("metacodes-base").app.state_recovery;
const auth = @import("../core/auth.zig");
const stored_sign_in = @import("stored_sign_in.zig");
const provider_oauth = @import("../provider/oauth.zig");
const provider_ids = @import("../provider/ids.zig");
const config_store = @import("../provider/config_store.zig");
const selection_mod = @import("../provider/selection.zig");
const registry_mod = @import("../provider/registry.zig");
const metask_oauth = @import("metask_oauth.zig");
const metask_listing = @import("metask_listing.zig");

/// What was on disk and is gone.
pub const Removed = struct {
    /// `<state root>/auth.json` (or `METACODES_AUTH_FILE`): the browser
    /// sign-in's model choice, a key, or a browser sign-in older than #527.
    browser: bool = false,
    /// `<state root>/oauth/metask.json` (or `METACODES_OAUTH_DIR`): the Metask
    /// session, from the browser or the device code, and its refresh token.
    device: bool = false,

    pub fn any(self: Removed) bool {
        return self.browser or self.device;
    }
};

pub const Error = error{ OutOfMemory, RemoveFailed, UnsafeAuthPath };
pub const CheckError = error{ OutOfMemory, UnsafeAuthPath };

pub fn checkMetaskSignIns(allocator: std.mem.Allocator, state_root: []const u8) CheckError!void {
    const path = auth.authFilePath(allocator, state_root) catch |err| switch (err) {
        error.NoHome => return,
        else => return error.OutOfMemory,
    };
    defer allocator.free(path);
    stored_sign_in.checkAuthRemoval(allocator, path) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.UnsafeAuthPath, error.AuthPathUnreachable => error.UnsafeAuthPath,
    };
}

/// Delete both Metask sign-ins. One that is not there is not an error.
pub fn removeMetaskSignIns(allocator: std.mem.Allocator, state_root: []const u8) Error!Removed {
    var removed: Removed = .{};
    browser: {
        const path = auth.authFilePath(allocator, state_root) catch |err| switch (err) {
            error.NoHome => break :browser,
            else => return error.OutOfMemory,
        };
        defer allocator.free(path);
        const path_z = try allocator.dupeZ(u8, path);
        defer allocator.free(path_z);
        if (pfs.pathKindNoFollow(path_z.ptr) == .missing) break :browser;
        stored_sign_in.removeAuthFile(allocator, path) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.UnsafeAuthPath, error.AuthPathUnreachable => return error.UnsafeAuthPath,
            else => return error.RemoveFailed,
        };
        removed.browser = true;
    }
    forgetSessionList(allocator, state_root);
    removed.device = try provider_oauth.Session.removeStored(allocator, state_root, provider_ids.Slug.lit("metask"));
    markEarlierStateChecked(allocator, state_root);
    return removed;
}

fn markEarlierStateChecked(allocator: std.mem.Allocator, state_root: []const u8) void {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    var threaded = @import("platform").signal.threadedIo(allocator, .{});
    defer threaded.deinit();
    var exe_buf: [std.fs.max_path_bytes]u8 = undefined;
    state_recovery.atSignOut(arena_state.allocator(), threaded.io(), .{
        .exe_path = platform_paths.selfExeRealPath(&exe_buf),
        .home = platform_paths.homeDir(),
        .state_root = state_root,
    });
}

fn forgetSessionList(allocator: std.mem.Allocator, state_root: []const u8) void {
    var session = provider_oauth.Session.initHome(allocator, state_root, provider_ids.Slug.lit("metask")) catch return;
    defer session.deinit();
    if (!(session.load() catch false)) return;
    const tokens = session.tokens orelse return;
    const gateway = (metask_oauth.modelGateway(tokens.gateway_url) catch null) orelse return;
    metask_listing.forgetKept(allocator, state_root, gateway);
}

/// Whether `selection` resolves, in `catalog`, to a Metask route. One that
/// does not resolve is not known to be Metask's.
pub fn isMetaskSelection(catalog: *const registry_mod.OfferCatalog, selection: selection_mod.RuntimeSelection) bool {
    const resolution = selection_mod.resolve(catalog, selection) catch return false;
    return resolution.primary().provider_id.eqlText("metask");
}

/// Forget `config.json`'s global selection when it is Metask's (resolved in
/// `catalog`). Returns the configuration revision that leaves, for a kernel
/// to adopt (`Kernel.adoptConfigRevision`), or null when none was forgotten.
pub fn clearMetaskDefault(allocator: std.mem.Allocator, state_root: []const u8, catalog: *const registry_mod.OfferCatalog) config_store.StoreError!?config_store.ConfigRevision {
    var store = config_store.Store.initHome(allocator, state_root) catch |err| switch (err) {
        error.NoHome => return null,
        else => return err,
    };
    defer store.deinit();
    var document = store.load() catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // A config.json that cannot be read holds no default to forget here;
        // the start that reads it reports it.
        else => return null,
    };
    defer document.deinit();
    const selection = document.global_selection orelse return null;
    if (!isMetaskSelection(catalog, selection)) return null;
    const outcome = try config_store.clearGlobalSelection(&store, null);
    return if (outcome.cleared) outcome.result.config_revision else null;
}

// ── tests ───────────────────────────────────────────────────────────────────

const testing = std.testing;

test "signing out removes both Metask sign-ins and says which were there" {
    // Either variable would point the removal at the developer's own files.
    if (std.c.getenv(auth.AUTH_FILE_ENV) != null or std.c.getenv("METACODES_OAUTH_DIR") != null) return error.SkipZigTest;
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];

    // Nothing stored: nothing removed, no error.
    try testing.expect(!(try removeMetaskSignIns(a, root)).any());

    try tmp.dir.writeFile(testing.io, .{ .sub_path = "auth.json", .data = "{\"api_key\":\"k\"}" });
    try tmp.dir.createDirPath(testing.io, "oauth");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "oauth/metask.json", .data = "{}" });
    // Another provider's login is not Metask's.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "oauth/openai.json", .data = "{}" });
    const removed = try removeMetaskSignIns(a, root);
    try testing.expect(removed.browser and removed.device);
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, "auth.json", .{}));
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, "oauth/metask.json", .{}));
    try tmp.dir.access(testing.io, "oauth/openai.json", .{});

    // Only the device sign-in.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "oauth/metask.json", .data = "{}" });
    const device_only = try removeMetaskSignIns(a, root);
    try testing.expect(!device_only.browser and device_only.device);
}

test "signing out deletes the copy of the session's model list kept on this machine" {
    if (std.c.getenv(auth.AUTH_FILE_ENV) != null or std.c.getenv("METACODES_OAUTH_DIR") != null or std.c.getenv("METASK_GATEWAY_URL") != null) return error.SkipZigTest;
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    const gateway = "http://127.0.0.1:9";
    {
        var session = try provider_oauth.Session.initHome(a, root, provider_ids.Slug.lit("metask"));
        defer session.deinit();
        try session.importOutcome(.{
            .access_token = "at-sign-out",
            .refresh_token = "rt-sign-out",
            .expires_in_seconds = 3600,
            .gateway_url = gateway,
        }, @import("metacodes-base").util.time.nowUnix());
    }
    const route: metask_listing.Route = .{ .session = .{ .gateway = gateway, .bearer = "at-sign-out" } };
    metask_listing.keep(a, root, route, "{\"data\":[{\"id\":\"glm-5\"}]}");
    const before = metask_listing.kept(a, root, route) orelse return error.NotKept;
    a.free(before);

    const removed = try removeMetaskSignIns(a, root);
    try testing.expect(removed.device);
    try testing.expect(metask_listing.kept(a, root, route) == null);
}

test "signing out through a symlinked auth.json removes the file it points to and the link" {
    if (std.c.getenv(auth.AUTH_FILE_ENV) != null or std.c.getenv("METACODES_OAUTH_DIR") != null) return error.SkipZigTest;
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "target.json", .data = "{\"api_key\":\"sk-logout\"}" });
    try @import("platform").test_support.symlinkOrSkip(tmp.dir, testing.io, "target.json", "auth.json", .{});

    const removed = try removeMetaskSignIns(a, root);
    try testing.expect(removed.browser);
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, "target.json", .{}));
    const link_z = try std.fmt.allocPrintSentinel(a, "{s}/auth.json", .{root}, 0);
    defer a.free(link_z);
    try testing.expect(pfs.pathKindNoFollow(link_z.ptr) == .missing);
}

test "signing out through a dangling symlinked auth.json removes the link without an error" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    if (std.c.getenv(auth.AUTH_FILE_ENV) != null or std.c.getenv("METACODES_OAUTH_DIR") != null) return error.SkipZigTest;
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    try @import("platform").test_support.symlinkOrSkip(tmp.dir, testing.io, "missing.json", "auth.json", .{});

    const removed = try removeMetaskSignIns(a, root);
    try testing.expect(removed.browser);
    const link_z = try std.fmt.allocPrintSentinel(a, "{s}/auth.json", .{root}, 0);
    defer a.free(link_z);
    try testing.expect(pfs.pathKindNoFollow(link_z.ptr) == .missing);
}

test "signing out refuses a symlinked auth.json whose target is not a regular file and removes nothing" {
    if (std.c.getenv(auth.AUTH_FILE_ENV) != null or std.c.getenv("METACODES_OAUTH_DIR") != null) return error.SkipZigTest;
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    try tmp.dir.createDirPath(testing.io, "dir");
    try @import("platform").test_support.symlinkOrSkip(tmp.dir, testing.io, "dir", "auth.json", .{});
    try tmp.dir.createDirPath(testing.io, "oauth");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "oauth/metask.json", .data = "{}" });

    try testing.expectError(error.UnsafeAuthPath, removeMetaskSignIns(a, root));
    const link_z = try std.fmt.allocPrintSentinel(a, "{s}/auth.json", .{root}, 0);
    defer a.free(link_z);
    try testing.expect(pfs.isSymlink(link_z.ptr));
    try tmp.dir.access(testing.io, "dir", .{});
    try tmp.dir.access(testing.io, "oauth/metask.json", .{});
}

test "signing out refuses a symlinked auth.json whose target cannot be reached and removes nothing" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    if (std.c.getenv(auth.AUTH_FILE_ENV) != null or std.c.getenv("METACODES_OAUTH_DIR") != null) return error.SkipZigTest;
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    try tmp.dir.createDirPath(testing.io, "locked");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "locked/target.json", .data = "{\"api_key\":\"sk-keep\"}" });
    try @import("platform").test_support.symlinkOrSkip(tmp.dir, testing.io, "locked/target.json", "auth.json", .{});
    const locked_z = try std.fmt.allocPrintSentinel(a, "{s}/locked", .{root}, 0);
    defer a.free(locked_z);
    _ = pfs.chmod(locked_z.ptr, 0o000);
    defer _ = pfs.chmod(locked_z.ptr, 0o700);

    try testing.expectError(error.UnsafeAuthPath, removeMetaskSignIns(a, root));

    const link_z = try std.fmt.allocPrintSentinel(a, "{s}/auth.json", .{root}, 0);
    defer a.free(link_z);
    try testing.expect(pfs.pathKindNoFollow(link_z.ptr) == .other);
    _ = pfs.chmod(locked_z.ptr, 0o700);
    const kept = try tmp.dir.readFileAlloc(testing.io, "locked/target.json", a, .limited(1 << 16));
    defer a.free(kept);
    try testing.expectEqualStrings("{\"api_key\":\"sk-keep\"}", kept);
}
