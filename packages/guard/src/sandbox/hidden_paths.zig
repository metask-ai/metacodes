const std = @import("std");
const builtin = @import("builtin");
const pfs = @import("platform").fs;
const pdir = @import("platform").dir;

pub fn settle(gpa: std.mem.Allocator, raw: []const []const u8, root: []const u8, home: []const u8, earlier: []const []const u8) error{OutOfMemory}![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (out.items) |path| gpa.free(path);
        out.deinit(gpa);
    }
    for (earlier) |path| try push(gpa, &out, try gpa.dupe(u8, path));
    for (raw) |path| {
        const expanded = try expandHome(gpa, path, home);
        defer gpa.free(expanded);
        const absolute = if (std.fs.path.isAbsolute(expanded)) try gpa.dupe(u8, expanded) else try std.fs.path.resolve(gpa, &.{ root, expanded });
        defer gpa.free(absolute);
        try push(gpa, &out, try settledForm(gpa, absolute));
        if (!std.fs.path.isAbsolute(expanded)) try push(gpa, &out, try gpa.dupe(u8, expanded));
    }
    return out.toOwnedSlice(gpa);
}

fn push(gpa: std.mem.Allocator, out: *std.ArrayList([]const u8), owned: []const u8) error{OutOfMemory}!void {
    errdefer gpa.free(owned);
    for (out.items) |known| if (std.mem.eql(u8, known, owned)) return gpa.free(owned);
    try out.append(gpa, owned);
}

pub fn expandHome(gpa: std.mem.Allocator, path: []const u8, home: []const u8) error{OutOfMemory}![]u8 {
    if (home.len > 0) {
        if (std.mem.eql(u8, path, "~")) return gpa.dupe(u8, home);
        if (std.mem.startsWith(u8, path, "~/")) return std.fs.path.join(gpa, &.{ home, path[2..] });
    }
    return gpa.dupe(u8, path);
}

pub fn settledForm(gpa: std.mem.Allocator, absolute: []const u8) error{OutOfMemory}![]u8 {
    const whole = try std.fs.path.resolve(gpa, &.{absolute});
    defer gpa.free(whole);
    var existing: []const u8 = whole;
    while (true) {
        const existing_z = try gpa.dupeZ(u8, existing);
        defer gpa.free(existing_z);
        var buf: [std.fs.max_path_bytes + 1]u8 = undefined;
        if (pfs.finalPath(existing_z.ptr, &buf)) |physical| {
            const rest = std.mem.trimStart(u8, whole[existing.len..], "/");
            return if (rest.len == 0) gpa.dupe(u8, std.mem.span(physical)) else std.fs.path.join(gpa, &.{ std.mem.span(physical), rest });
        }
        existing = std.fs.path.dirname(existing) orelse return gpa.dupe(u8, whole);
    }
}

pub fn stillSettled(gpa: std.mem.Allocator, settled: []const u8) error{OutOfMemory}!bool {
    const now = try settledForm(gpa, settled);
    defer gpa.free(now);
    if (!std.mem.eql(u8, now, settled)) return false;
    var part: []const u8 = settled;
    while (true) {
        const part_z = try gpa.dupeZ(u8, part);
        defer gpa.free(part_z);
        if (pfs.statNoFollow(part_z.ptr)) |stat| {
            if (stat.kind == .symlink) return false;
        } else |err| if (err != error.NotFound) return false;
        const parent = std.fs.path.dirname(part) orelse return true;
        if (parent.len == part.len) return true;
        part = parent;
    }
}

pub const Movement = enum { unchanged, changed, unknown };

pub const Watch = struct {
    gpa: std.mem.Allocator,
    entries: []Entry = &.{},

    const Entry = struct { path: []const u8, mark: ?u64 };
    const max_files = 4096;
    const max_depth = 64;

    pub fn takeIn(gpa: std.mem.Allocator, repo: []const u8, paths: []const []const u8) error{OutOfMemory}!Watch {
        const repo_z = try gpa.dupeZ(u8, if (repo.len > 0) repo else ".");
        defer gpa.free(repo_z);
        var buf: [std.fs.max_path_bytes + 1]u8 = undefined;
        const here = pfs.finalPath(repo_z.ptr, &buf) orelse return .{ .gpa = gpa };
        const found = @import("metacodes-base").util.path.findRepoRoot(gpa, std.mem.span(here)) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else .{ .gpa = gpa };
        defer gpa.free(found);
        const root = try settledForm(gpa, found);
        defer gpa.free(root);
        var inside: std.ArrayList([]const u8) = .empty;
        defer inside.deinit(gpa);
        for (paths) |path| if (isInside(root, path)) try inside.append(gpa, path);
        return take(gpa, inside.items);
    }

    fn isInside(root: []const u8, path: []const u8) bool {
        if (path.len <= root.len) return false;
        const head = path[0..root.len];
        const same = if (builtin.os.tag == .macos) std.ascii.eqlIgnoreCase(head, root) else std.mem.eql(u8, head, root);
        return same and (path[root.len] == '/' or root[root.len - 1] == '/');
    }

    pub fn take(gpa: std.mem.Allocator, paths: []const []const u8) error{OutOfMemory}!Watch {
        var entries: std.ArrayList(Entry) = .empty;
        errdefer {
            for (entries.items) |entry| gpa.free(entry.path);
            entries.deinit(gpa);
        }
        for (paths) |path| {
            if (!std.fs.path.isAbsolute(path)) continue;
            const owned = try gpa.dupe(u8, path);
            errdefer gpa.free(owned);
            try entries.append(gpa, .{ .path = owned, .mark = try markOf(gpa, path) });
        }
        return .{ .gpa = gpa, .entries = try entries.toOwnedSlice(gpa) };
    }

    pub fn deinit(self: *Watch) void {
        for (self.entries) |entry| self.gpa.free(entry.path);
        self.gpa.free(self.entries);
        self.* = .{ .gpa = self.gpa };
    }

    pub fn movement(self: *const Watch, path: []const u8) error{OutOfMemory}!Movement {
        for (self.entries) |entry| {
            if (!std.mem.eql(u8, entry.path, path)) continue;
            const before = entry.mark orelse return .unknown;
            const now = try markOf(self.gpa, path) orelse return .unknown;
            return if (before == now) .unchanged else .changed;
        }
        return .unknown;
    }

    fn markOf(gpa: std.mem.Allocator, path: []const u8) error{OutOfMemory}!?u64 {
        var sum: u64 = 0;
        var left: usize = max_files;
        return if (try add(gpa, path, &sum, &left, 0)) sum else null;
    }

    fn add(gpa: std.mem.Allocator, path: []const u8, sum: *u64, left: *usize, depth: usize) error{OutOfMemory}!bool {
        if (left.* == 0 or depth > max_depth) return false;
        left.* -= 1;
        const path_z = try gpa.dupeZ(u8, path);
        defer gpa.free(path_z);
        const stat = pfs.statNoFollow(path_z.ptr) catch |err| return err == error.NotFound;
        var hash = std.hash.Wyhash.init(0);
        hash.update(path);
        std.hash.autoHash(&hash, stat);
        sum.* +%= hash.final();
        if (stat.kind != .directory) return true;
        var it = pdir.open(path_z.ptr) orelse return false;
        defer pdir.close(&it);
        while (pdir.next(&it)) |entry| {
            if (std.mem.eql(u8, entry.name, ".") or std.mem.eql(u8, entry.name, "..")) continue;
            const child = try std.fs.path.join(gpa, &.{ path, entry.name });
            defer gpa.free(child);
            if (!try add(gpa, child, sum, left, depth + 1)) return false;
        }
        return true;
    }
};

const testing = std.testing;

test "denyRead settles to the physical place once, and a path that moved is noticed" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    try tmp.dir.createDirPath(io, "work/priv");
    try tmp.dir.createDirPath(io, "work/src");
    try tmp.dir.symLink(io, "work", "way", .{ .is_directory = true });
    const way = try std.fs.path.join(testing.allocator, &.{ root, "way" });
    defer testing.allocator.free(way);
    const later = try std.fs.path.join(testing.allocator, &.{ way, "later/x" });
    defer testing.allocator.free(later);

    const settled = try settle(testing.allocator, &.{ "priv", "~/key", later }, way, "/no/such/home", &.{});
    defer {
        for (settled) |path| testing.allocator.free(path);
        testing.allocator.free(settled);
    }
    try testing.expectEqual(@as(usize, 4), settled.len);
    try testing.expectEqualStrings(root, settled[0][0..root.len]);
    try testing.expectEqualStrings("/work/priv", settled[0][root.len..]);
    try testing.expectEqualStrings("priv", settled[1]);
    try testing.expectEqualStrings("/no/such/home/key", settled[2]);
    try testing.expectEqualStrings("/work/later/x", settled[3][root.len..]);
    try testing.expect(try stillSettled(testing.allocator, settled[0]));
    try testing.expect(try stillSettled(testing.allocator, settled[3]));

    try tmp.dir.rename("work/priv", tmp.dir, "work/elsewhere", io);
    try testing.expect(try stillSettled(testing.allocator, settled[0]));
    try tmp.dir.symLink(io, "src", "work/priv", .{ .is_directory = true });
    try testing.expect(!try stillSettled(testing.allocator, settled[0]));
    const again = try settle(testing.allocator, &.{"priv"}, way, "", settled);
    defer {
        for (again) |path| testing.allocator.free(path);
        testing.allocator.free(again);
    }
    try testing.expectEqual(@as(usize, 5), again.len);
    try testing.expectEqualStrings(settled[0], again[0]);
    try testing.expectEqualStrings("/work/src", again[4][root.len..]);
    try tmp.dir.symLink(io, "nowhere", "work/later", .{ .is_directory = true });
    try testing.expect(!try stillSettled(testing.allocator, settled[3]));
}

test "a watch tells a changed, added or removed file below a hidden path from an untouched one" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    try tmp.dir.createDirPath(io, "deep");
    try tmp.dir.writeFile(io, .{ .sub_path = "deep/a", .data = "one" });
    const missing = try std.fs.path.join(testing.allocator, &.{ root, "missing" });
    defer testing.allocator.free(missing);

    var watch = try Watch.take(testing.allocator, &.{ root, missing });
    defer watch.deinit();
    try testing.expectEqual(Movement.unchanged, try watch.movement(root));
    try testing.expectEqual(Movement.unchanged, try watch.movement(missing));
    try testing.expectEqual(Movement.unknown, try watch.movement("/not/watched"));
    try tmp.dir.writeFile(io, .{ .sub_path = "deep/a", .data = "other" });
    try testing.expectEqual(Movement.changed, try watch.movement(root));
    try tmp.dir.writeFile(io, .{ .sub_path = "missing", .data = "" });
    try testing.expectEqual(Movement.changed, try watch.movement(missing));
}

test "only paths inside the repository are watched" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    for ([_][]const u8{ "repo/.git", "repo/deep", "repo/priv", "repo-beside" }) |dir| try tmp.dir.createDirPath(io, dir);
    const paths = [_][]const u8{
        try std.fs.path.join(a, &.{ root, "repo/priv" }),
        try std.fs.path.join(a, &.{ root, "repo-beside" }),
        try std.fs.path.join(a, &.{ root, "repo" }),
    };
    defer for (paths) |path| a.free(path);
    for ([_][]const u8{ "repo", "repo/deep" }) |cwd| {
        const from = try std.fs.path.join(a, &.{ root, cwd });
        defer a.free(from);
        var watch = try Watch.takeIn(a, from, &paths);
        defer watch.deinit();
        try testing.expectEqual(@as(usize, 1), watch.entries.len);
        try testing.expectEqual(Movement.unchanged, try watch.movement(paths[0]));
        try testing.expectEqual(Movement.unknown, try watch.movement(paths[1]));
    }
}

test "Watch.takeIn outside a repository ignores a child C/.git and watches nothing from parent" {
    const a = testing.allocator;
    const fs_mod = @import("metacodes-base").util.fs;
    var root_buf: [512]u8 = undefined;
    const root = fs_mod.testing.uniqueDir(&root_buf, "cc-zig-hidden-norepo");
    defer fs_mod.testing.rmrfBestEffort(root);

    const priv = try std.fmt.allocPrint(a, "{s}/plain/priv", .{root});
    defer a.free(priv);
    try fs_mod.mkdirParents(priv);
    const child_c_git = try std.fmt.allocPrint(a, "{s}/plain/sub/C/.git", .{root});
    defer a.free(child_c_git);
    try fs_mod.mkdirParents(child_c_git);
    const sub = try std.fmt.allocPrint(a, "{s}/plain/sub", .{root});
    defer a.free(sub);

    var watch = try Watch.takeIn(a, sub, &.{priv});
    defer watch.deinit();
    try testing.expectEqual(@as(usize, 0), watch.entries.len);
    try testing.expectEqual(Movement.unknown, try watch.movement(priv));
}
