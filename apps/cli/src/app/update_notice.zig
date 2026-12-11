//! The update notice of an interactive session (doc/UPDATE_DESIGN.md §13).

const std = @import("std");
const builtin = @import("builtin");
const platform = @import("platform");
const install = @import("install.zig");
const release_fetch = @import("release_fetch.zig");
const release_source = @import("release_source.zig");
const update = @import("update.zig");
const files = @import("terminal_setup/files.zig");
const state_root_mod = @import("metacodes-base").util.state_root;
const time = @import("metacodes-base").util.time;

pub const file_name = "update-check.json";
pub const check_interval_s: i64 = 24 * 60 * 60;
pub const opt_out_env = "METACODES_NO_UPDATE_CHECK";

pub const ReleaseInstall = struct {
    prefix: []const u8,
    version: []const u8,
    base: []const u8,
};

pub const Cache = struct {
    checked_at: i64 = 0,
    base: []const u8 = "",
    latest: []const u8 = "",
    skipped: []const u8 = "",
};

pub const Choice = enum { update, skip, skip_version };

pub fn releaseInstall(arena: std.mem.Allocator, io: std.Io) ?ReleaseInstall {
    var exe_buf: [std.fs.max_path_bytes]u8 = undefined;
    const exe = platform.paths.selfExeRealPath(&exe_buf) orelse return null;
    const prefix = state_root_mod.prefixOf(exe) orelse return null;
    return releaseInstallAt(arena, io, arena.dupe(u8, prefix) catch return null);
}

pub fn releaseInstallAt(arena: std.mem.Allocator, io: std.Io, prefix: []const u8) ?ReleaseInstall {
    const record = install.readRecord(arena, io, prefix) catch return null;
    if (record.invalid_update_source or !release_fetch.isStableVersion(record.version)) return null;
    if (record.update_source == .checkout) return null;
    return .{ .prefix = prefix, .version = record.version, .base = release_source.default_release_base };
}

pub fn offered(found: ReleaseInstall, cache: Cache) ?[]const u8 {
    if (!std.mem.eql(u8, cache.base, found.base)) return null;
    if (!install.isOlder(found.version, cache.latest)) return null;
    if (std.mem.eql(u8, cache.latest, cache.skipped)) return null;
    return cache.latest;
}

pub fn due(found: ReleaseInstall, cache: Cache, now: i64) bool {
    if (!std.mem.eql(u8, cache.base, found.base)) return true;
    return now < cache.checked_at or now - cache.checked_at >= check_interval_s;
}

pub fn parseChoice(answer: []const u8) Choice {
    const trimmed = std.mem.trim(u8, answer, " \t");
    if (std.mem.eql(u8, trimmed, "1")) return .update;
    if (std.mem.eql(u8, trimmed, "3")) return .skip_version;
    return .skip;
}

pub fn readCache(arena: std.mem.Allocator, io: std.Io, state_root: []const u8) Cache {
    const path = std.fs.path.join(arena, &.{ state_root, file_name }) catch return .{};
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(4 << 10)) catch return .{};
    return std.json.parseFromSliceLeaky(Cache, arena, bytes, .{ .ignore_unknown_fields = true }) catch .{};
}

pub fn writeCache(arena: std.mem.Allocator, state_root: []const u8, cache: Cache) void {
    const path = std.fs.path.join(arena, &.{ state_root, file_name }) catch return;
    const bytes = std.json.Stringify.valueAlloc(arena, cache, .{}) catch return;
    files.writeAtomic(path, bytes, true) catch {};
}

pub fn startCheck(found: ReleaseInstall, state_root: []const u8, cache: Cache) void {
    const check = Check.create(found, state_root, cache) catch return;
    const thread = platform.thread.spawn(.full, Check.run, .{check}) catch {
        check.destroy();
        return;
    };
    thread.detach();
}

pub fn startCheckOutliving(found: ReleaseInstall, state_root: []const u8, cache: Cache) void {
    if (builtin.os.tag == .windows) return startCheck(found, state_root, cache);
    const first = std.c.fork();
    if (first < 0) return;
    if (first == 0) {
        if (std.c.fork() != 0) std.process.exit(0);
        const check = Check.create(found, state_root, cache) catch std.process.exit(0);
        check.run();
        std.process.exit(0);
    }
    var status: c_int = 0;
    _ = std.c.waitpid(first, &status, 0);
}

const Check = struct {
    arena: std.heap.ArenaAllocator,
    base: []const u8,
    state_root: []const u8,
    cache: Cache,

    fn create(found: ReleaseInstall, state_root: []const u8, cache: Cache) !*Check {
        const self = try std.heap.page_allocator.create(Check);
        self.arena = .init(std.heap.page_allocator);
        errdefer self.destroy();
        const a = self.arena.allocator();
        self.base = try a.dupe(u8, found.base);
        self.state_root = try a.dupe(u8, state_root);
        self.cache = .{
            .checked_at = cache.checked_at,
            .base = try a.dupe(u8, cache.base),
            .latest = try a.dupe(u8, cache.latest),
            .skipped = try a.dupe(u8, cache.skipped),
        };
        return self;
    }

    fn destroy(self: *Check) void {
        self.arena.deinit();
        std.heap.page_allocator.destroy(self);
    }

    fn run(self: *Check) void {
        defer self.destroy();
        self.record(fetchLatest(self.arena.allocator(), self.base));
    }

    fn record(self: *Check, fetched: ?[]const u8) void {
        const a = self.arena.allocator();
        const current = cacheOnDisk(a, self.state_root) orelse self.cache;
        const latest = fetched orelse
            if (std.mem.eql(u8, current.base, self.base)) current.latest else "";
        writeCache(a, self.state_root, .{
            .checked_at = time.nowUnix(),
            .base = self.base,
            .latest = latest,
            .skipped = current.skipped,
        });
    }
};

fn cacheOnDisk(arena: std.mem.Allocator, state_root: []const u8) ?Cache {
    const path = std.fs.path.join(arena, &.{ state_root, file_name }) catch return null;
    const bytes = files.read(arena, path) catch return null;
    return std.json.parseFromSliceLeaky(Cache, arena, bytes, .{ .ignore_unknown_fields = true }) catch null;
}

fn fetchLatest(arena: std.mem.Allocator, base: []const u8) ?[]const u8 {
    var fetcher = release_fetch.Fetcher.init(arena, base, update.user_agent, null) catch return null;
    fetcher.echo_errors = false;
    var report: release_fetch.Report = .{};
    const latest = fetcher.latest(arena, base, &report) catch return null;
    return latest.tag;
}

const testing = std.testing;

const install_at: ReleaseInstall = .{ .prefix = "/opt/metacodes", .version = "0.13.0", .base = "https://example.test/releases" };

test "offered: a newer release from the same base that was not skipped" {
    const base = install_at.base;
    try testing.expectEqualStrings("0.14.0", offered(install_at, .{ .base = base, .latest = "0.14.0" }).?);
    try testing.expectEqualStrings("0.14.0", offered(install_at, .{ .base = base, .latest = "0.14.0", .skipped = "0.13.5" }).?);
    try testing.expect(offered(install_at, .{ .base = base, .latest = "0.14.0", .skipped = "0.14.0" }) == null);
    try testing.expect(offered(install_at, .{ .base = base, .latest = "0.13.0" }) == null);
    try testing.expect(offered(install_at, .{ .base = base, .latest = "0.12.9" }) == null);
    try testing.expect(offered(install_at, .{ .base = base, .latest = "" }) == null);
    try testing.expect(offered(install_at, .{ .base = "https://mirror.test/r", .latest = "0.14.0" }) == null);
}

test "due: once a day, at once for another base or a clock that went back" {
    const base = install_at.base;
    try testing.expect(due(install_at, .{}, 1000));
    try testing.expect(!due(install_at, .{ .base = base, .checked_at = 1000 }, 1000 + check_interval_s - 1));
    try testing.expect(due(install_at, .{ .base = base, .checked_at = 1000 }, 1000 + check_interval_s));
    try testing.expect(due(install_at, .{ .base = base, .checked_at = 1000 }, 999));
    try testing.expect(due(install_at, .{ .base = "https://mirror.test/r", .checked_at = 1000 }, 1000));
}

test "parseChoice: 1 updates, 3 skips the version, anything else skips" {
    try testing.expectEqual(Choice.update, parseChoice("1"));
    try testing.expectEqual(Choice.update, parseChoice(" 1 "));
    try testing.expectEqual(Choice.skip_version, parseChoice("3"));
    try testing.expectEqual(Choice.skip, parseChoice(""));
    try testing.expectEqual(Choice.skip, parseChoice("2"));
    try testing.expectEqual(Choice.skip, parseChoice("yes"));
}

test "readCache and writeCache round-trip; a missing or broken file reads as empty" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];

    try testing.expectEqual(@as(i64, 0), readCache(arena, testing.io, root).checked_at);
    const state = try std.fs.path.join(arena, &.{ root, "state" });
    writeCache(arena, state, .{ .checked_at = 42, .base = "https://b.test/r", .latest = "1.2.3", .skipped = "1.2.2" });
    const back = readCache(arena, testing.io, state);
    try testing.expectEqual(@as(i64, 42), back.checked_at);
    try testing.expectEqualStrings("https://b.test/r", back.base);
    try testing.expectEqualStrings("1.2.3", back.latest);
    try testing.expectEqualStrings("1.2.2", back.skipped);

    try tmp.dir.writeFile(testing.io, .{ .sub_path = "state/" ++ file_name, .data = "not json" });
    try testing.expectEqualStrings("", readCache(arena, testing.io, state).latest);
}

test "a version skipped in another terminal while this one checks stays skipped" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    const base = install_at.base;

    writeCache(arena, root, .{ .checked_at = 1, .base = base, .latest = "0.14.0" });
    const check = try Check.create(install_at, root, readCache(arena, testing.io, root));
    defer check.destroy();
    writeCache(arena, root, .{ .checked_at = 1, .base = base, .latest = "0.14.0", .skipped = "0.14.0" });
    check.record("0.14.0");

    const after = readCache(arena, testing.io, root);
    try testing.expectEqualStrings("0.14.0", after.skipped);
    try testing.expect(offered(install_at, after) == null);
    try testing.expect(after.checked_at > 1);
}

test "a check that cannot reach the releases keeps what another terminal found and skipped since" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    const base = install_at.base;

    writeCache(arena, root, .{ .checked_at = 1, .base = base, .latest = "0.14.0" });
    const check = try Check.create(install_at, root, readCache(arena, testing.io, root));
    defer check.destroy();
    writeCache(arena, root, .{ .checked_at = 2, .base = base, .latest = "0.15.0", .skipped = "0.15.0" });
    check.record(null);

    const after = readCache(arena, testing.io, root);
    try testing.expectEqualStrings("0.15.0", after.latest);
    try testing.expectEqualStrings("0.15.0", after.skipped);
    try testing.expect(offered(install_at, after) == null);
}

test "releaseInstallAt: a release install checks CloudBase whatever its record names; a checkout and a -dev install are not offered" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    const cases = [_]struct { version: []const u8, source: []const u8, base: ?[]const u8 }{
        .{ .version = "1.2.3", .source = "", .base = release_source.cloudbase_release_base },
        .{ .version = "1.2.3", .source = ",\"update_source\":{\"kind\":\"release\",\"base\":\"https://github.com/metask-ai/metacodes/releases\"}", .base = release_source.cloudbase_release_base },
        .{ .version = "1.2.3", .source = ",\"update_source\":{\"kind\":\"checkout\",\"path\":\"/src/metacodes\"}", .base = null },
        .{ .version = "1.2.4-dev+abc", .source = "", .base = null },
    };
    for (cases, 0..) |case, i| {
        const prefix = try std.fmt.allocPrint(arena, "{s}/p{d}", .{ root, i });
        try tmp.dir.createDirPath(testing.io, try std.fmt.allocPrint(arena, "p{d}/etc/metacodes", .{i}));
        const record = try std.fmt.allocPrint(arena, "{{\"schema_version\":\"{s}\",\"version\":\"{s}\",\"state_root\":\"state\"{s}}}\n", .{ state_root_mod.manifest_schema, case.version, case.source });
        try tmp.dir.writeFile(testing.io, .{ .sub_path = try std.fmt.allocPrint(arena, "p{d}/etc/metacodes/install.json", .{i}), .data = record });
        const found = releaseInstallAt(arena, testing.io, prefix);
        if (case.base) |base| {
            try testing.expectEqualStrings(base, found.?.base);
        } else {
            try testing.expect(found == null);
        }
    }
}
