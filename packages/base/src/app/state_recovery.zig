const std = @import("std");
const builtin = @import("builtin");
const platform = @import("platform");
const state_root = @import("../util/state_root.zig");

const is_windows = builtin.os.tag == .windows;
const Dir = std.Io.Dir;
const Permissions = std.Io.File.Permissions;

pub const marker_name = ".metacodes-recovery-checked";
pub const recovered_name = ".metacodes-recovered";
pub const legacy_dir_name = "state";
pub const notice_env = "METACODES_RECOVERED_STATE";

pub const What = enum { sign_in, settings, sessions, history, knowledge_graph, ledger, memory, other };

const Entry = struct {
    parent: ?[]const u8 = null,
    name: []const u8,
    what: What,
    fill_depth: u2 = 0,
    kept_when_both: bool = false,
    skipped: []const []const u8 = &.{},
};

const kg_runtime = [_][]const u8{ "daemon.json", "kgd.log", "kgd.autostart.lock" };

const entries = [_]Entry{
    .{ .name = "auth.json", .what = .sign_in },
    .{ .name = "oauth", .what = .sign_in },
    .{ .name = "mcp-oauth", .what = .sign_in },
    .{ .name = "sealed-credentials.json", .what = .sign_in },
    .{ .name = "config.json", .what = .settings },
    .{ .name = ".env", .what = .settings },
    .{ .name = "context_caps.json", .what = .settings },
    .{ .name = "CLAUDE.md", .what = .settings },
    .{ .name = "AGENTS.md", .what = .settings },
    .{ .name = "skills", .what = .settings },
    .{ .name = "sealed-skills", .what = .settings },
    .{ .name = "agents", .what = .settings },
    .{ .name = "projects", .what = .sessions, .fill_depth = 2 },
    .{ .parent = "agentcore", .name = "sessions", .what = .other, .fill_depth = 1 },
    .{ .name = "history", .what = .history },
    .{ .name = "pastes", .what = .history, .fill_depth = 1 },
    .{ .name = "kg", .what = .knowledge_graph, .kept_when_both = true, .skipped = &kg_runtime },
    .{ .name = "ledger", .what = .ledger, .kept_when_both = true },
    .{ .name = "agent-memory", .what = .memory },
    .{ .name = "memory.md", .what = .memory },
    .{ .name = "plans", .what = .other },
    .{ .name = "teams", .what = .other },
    .{ .name = "research", .what = .other },
};

const user_data = [_][]const u8{ "auth.json", "config.json", "oauth", "projects", "history" };

const sessions_depth: u8 = 2;

pub const Failure = struct {
    path: []const u8,
    err: anyerror,
};

pub const Report = struct {
    legacy: []const u8,
    shared: []const u8,
    found: std.EnumSet(What) = .initEmpty(),
    kept: std.EnumSet(What) = .initEmpty(),
    sessions: usize = 0,
    copied: std.ArrayList([]const u8) = .empty,
    failure: ?Failure = null,

    pub fn recovered(self: *const Report) bool {
        return self.copied.items.len > 0;
    }

    pub fn worthSaying(self: *const Report) bool {
        return self.recovered() or self.failure != null;
    }

    pub fn writeLine(self: *const Report, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (self.recovered()) {
            try w.writeAll("recovered ");
            try self.writeFound(w);
            try w.print(" from {s} (left in place)", .{self.legacy});
            if (self.failure) |failure| try w.print("; {s} could not be copied ({s}), the rest is tried again next time", .{ failure.path, @errorName(failure.err) });
        } else if (self.failure) |failure| {
            try w.print("could not recover your sign-in, settings and sessions from {s}: {s} ({s}); it is tried again next time", .{ self.legacy, failure.path, @errorName(failure.err) });
        } else return;
        if (self.kept.contains(.knowledge_graph)) try w.print("; the earlier knowledge graph stays in {s}{c}kg", .{ self.legacy, std.fs.path.sep });
        if (self.kept.contains(.ledger)) try w.print("; the earlier ledger stays in {s}{c}ledger", .{ self.legacy, std.fs.path.sep });
    }

    pub fn writeDetails(self: *const Report, w: *std.Io.Writer) std.Io.Writer.Error!void {
        for (self.copied.items) |rel| try w.print("  recovered {s}\n", .{rel});
    }

    pub fn line(self: *const Report, arena: std.mem.Allocator) error{OutOfMemory}![]const u8 {
        var out: std.Io.Writer.Allocating = .init(arena);
        self.writeLine(&out.writer) catch return error.OutOfMemory;
        return out.written();
    }

    fn writeFound(self: *const Report, w: *std.Io.Writer) std.Io.Writer.Error!void {
        var labels: [@typeInfo(What).@"enum".fields.len][]const u8 = undefined;
        var count: usize = 0;
        var sessions_buf: [32]u8 = undefined;
        inline for (@typeInfo(What).@"enum".fields) |field| {
            const what: What = @enumFromInt(field.value);
            if (self.found.contains(what)) {
                if (labelOf(what, self.sessions, &sessions_buf)) |label| {
                    labels[count] = label;
                    count += 1;
                }
            }
        }
        if (count == 0) return w.writeAll("saved data");
        for (labels[0..count], 0..) |label, index| {
            if (index > 0) try w.writeAll(if (index + 1 == count) " and " else ", ");
            try w.writeAll(label);
        }
    }

    fn add(self: *Report, arena: std.mem.Allocator, what: What, rel: []const u8, sessions: usize) error{OutOfMemory}!void {
        try self.copied.append(arena, rel);
        self.found.insert(what);
        self.sessions += sessions;
    }

    fn fail(self: *Report, path: []const u8, err: anyerror) void {
        if (self.failure == null) self.failure = .{ .path = path, .err = err };
    }
};

fn labelOf(what: What, sessions: usize, buf: []u8) ?[]const u8 {
    return switch (what) {
        .sign_in => "sign-in",
        .settings => "settings",
        .sessions => if (sessions == 0) null else std.fmt.bufPrint(buf, "{d} session{s}", .{ sessions, if (sessions == 1) "" else "s" }) catch null,
        .history => "history",
        .knowledge_graph => "the knowledge graph",
        .ledger => "the ledger",
        .memory => "memory",
        .other => "plans and other saved data",
    };
}

pub fn holdsUserData(io: std.Io, arena: std.mem.Allocator, legacy: []const u8) bool {
    if (kindOf(io, legacy) != .directory) return false;
    for (user_data) |name| {
        const path = std.fs.path.join(arena, &.{ legacy, name }) catch return false;
        if (kindOf(io, path) != null) return true;
    }
    return false;
}

pub fn recover(arena: std.mem.Allocator, io: std.Io, legacy: []const u8, shared: []const u8) Report {
    var report: Report = .{ .legacy = legacy, .shared = shared };
    if (!holdsUserData(io, arena, legacy)) return report;
    Dir.cwd().createDirPath(io, shared) catch |err| {
        report.fail(shared, err);
        return report;
    };
    const staging_name = std.fmt.allocPrint(arena, ".metacodes-recovering-{d}", .{platform.process.currentPid()}) catch |err| {
        report.fail(shared, err);
        return report;
    };
    const staging_root = std.fs.path.join(arena, &.{ shared, staging_name }) catch |err| {
        report.fail(shared, err);
        return report;
    };
    var copier: Copier = .{
        .arena = arena,
        .io = io,
        .report = &report,
        .staging_root = staging_root,
        .shared = shared,
        .earlier = earlierCopies(arena, io, shared),
    };
    defer Dir.cwd().deleteTree(io, staging_root) catch {};
    for (entries) |entry| copier.entry(entry, legacy, shared) catch |err| report.fail(shared, err);
    return report;
}

pub const StartupInputs = struct {
    exe_path: ?[]const u8,
    home: ?[]const u8,
    state_root: []const u8,
};

pub fn atStartup(arena: std.mem.Allocator, io: std.Io, inputs: StartupInputs) ?Report {
    const home = inputs.home orelse return null;
    if (home.len == 0 or inputs.state_root.len == 0) return null;
    const shared = state_root.legacyDefault(arena, home) catch return null;
    if (!samePath(shared, inputs.state_root)) return null;
    const marker = std.fs.path.join(arena, &.{ shared, marker_name }) catch return null;
    if (kindOf(io, marker) != null) return null;
    const legacy = legacyRootOf(arena, inputs.exe_path, shared) orelse return null;
    const report = recover(arena, io, legacy, shared);
    if (report.failure == null) markChecked(arena, io, shared, legacy);
    return report;
}

pub fn legacyRootOf(arena: std.mem.Allocator, exe_path: ?[]const u8, shared: []const u8) ?[]const u8 {
    const exe = exe_path orelse return null;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const resolved = state_root.resolveFrom(.{ .exe_path = exe }, &buf) catch return null;
    if (resolved.source != .install or !samePath(resolved.path, shared)) return null;
    const prefix = state_root.prefixOf(exe) orelse return null;
    return std.fs.path.join(arena, &.{ prefix, legacy_dir_name }) catch null;
}

pub fn markChecked(arena: std.mem.Allocator, io: std.Io, shared: []const u8, legacy: []const u8) void {
    const marker = std.fs.path.join(arena, &.{ shared, marker_name }) catch return;
    const data = std.fmt.allocPrint(arena, "{s}\n", .{legacy}) catch return;
    Dir.cwd().writeFile(io, .{ .sub_path = marker, .data = data, .flags = .{ .permissions = file_permissions } }) catch {};
}

fn earlierCopies(arena: std.mem.Allocator, io: std.Io, shared: []const u8) []const []const u8 {
    const path = std.fs.path.join(arena, &.{ shared, recovered_name }) catch return &.{};
    const bytes = Dir.cwd().readFileAlloc(io, path, arena, .limited(64 << 10)) catch return &.{};
    var names: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.tokenizeAny(u8, bytes, "\r\n");
    while (lines.next()) |name| names.append(arena, name) catch return names.items;
    return names.items;
}

fn samePath(a: []const u8, b: []const u8) bool {
    return if (is_windows) std.ascii.eqlIgnoreCase(a, b) else std.mem.eql(u8, a, b);
}

const file_permissions: Permissions = if (is_windows) .default_file else .fromMode(0o600);
const dir_permissions: Permissions = if (is_windows) .default_dir else .fromMode(0o700);

const Kind = enum { file, directory };

fn kindOf(io: std.Io, path: []const u8) ?Kind {
    const stat = Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch return null;
    return switch (stat.kind) {
        .file => .file,
        .directory => .directory,
        else => null,
    };
}

fn present(io: std.Io, path: []const u8) bool {
    _ = Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch |err| return err != error.FileNotFound;
    return true;
}

const Copier = struct {
    arena: std.mem.Allocator,
    io: std.Io,
    report: *Report,
    staging_root: []const u8,
    staged: usize = 0,
    shared: []const u8,
    earlier: []const []const u8,

    fn entry(self: *Copier, item: Entry, legacy: []const u8, shared: []const u8) !void {
        const from_parent = if (item.parent) |parent| try std.fs.path.join(self.arena, &.{ legacy, parent }) else legacy;
        if (item.parent != null and kindOf(self.io, from_parent) != .directory) return;
        const from = try std.fs.path.join(self.arena, &.{ from_parent, item.name });
        const kind = kindOf(self.io, from) orelse return;
        const to_parent = if (item.parent) |parent| try std.fs.path.join(self.arena, &.{ shared, parent }) else shared;
        const to = try std.fs.path.join(self.arena, &.{ to_parent, item.name });
        const rel = if (item.parent) |parent| try std.fs.path.join(self.arena, &.{ parent, item.name }) else item.name;
        const depth: ?u8 = if (item.what == .sessions) sessions_depth else null;
        if (!present(self.io, to)) {
            if (item.parent != null) Dir.cwd().createDirPath(self.io, to_parent) catch |err| return self.report.fail(to_parent, err);
            return self.publish(item, from, to, rel, kind, depth, item.skipped);
        }
        if (item.kept_when_both) {
            for (self.earlier) |name| if (std.mem.eql(u8, name, rel)) return;
            self.report.kept.insert(item.what);
            return;
        }
        if (item.fill_depth > 0 and kind == .directory and kindOf(self.io, to) == .directory)
            try self.fill(item, from, to, rel, item.fill_depth, depth);
    }

    fn fill(self: *Copier, item: Entry, from: []const u8, to: []const u8, rel: []const u8, levels: u2, depth: ?u8) !void {
        var dir = Dir.cwd().openDir(self.io, from, .{ .iterate = true, .follow_symlinks = false }) catch |err| return self.report.fail(from, err);
        defer dir.close(self.io);
        var iterator = dir.iterate();
        while (iterator.next(self.io) catch |err| return self.report.fail(from, err)) |child| {
            const kind: Kind = switch (child.kind) {
                .file => .file,
                .directory => .directory,
                else => continue,
            };
            const child_from = try std.fs.path.join(self.arena, &.{ from, child.name });
            const child_to = try std.fs.path.join(self.arena, &.{ to, child.name });
            const child_rel = try std.fs.path.join(self.arena, &.{ rel, child.name });
            const child_depth = below(depth);
            if (!present(self.io, child_to)) {
                try self.publish(item, child_from, child_to, child_rel, kind, child_depth, &.{});
            } else if (levels > 1 and kind == .directory and kindOf(self.io, child_to) == .directory) {
                try self.fill(item, child_from, child_to, child_rel, levels - 1, child_depth);
            }
        }
    }

    fn publish(self: *Copier, item: Entry, from: []const u8, to: []const u8, rel: []const u8, kind: Kind, depth: ?u8, skipped: []const []const u8) !void {
        const sessions = switch (kind) {
            .file => self.publishFile(from, to) catch |err| return self.report.fail(rel, err),
            .directory => self.publishDir(from, to, depth, skipped) catch |err| return self.report.fail(rel, err),
        } orelse return;
        try self.report.add(self.arena, item.what, rel, sessions);
        if (item.kept_when_both) self.remember(rel);
    }

    fn remember(self: *Copier, rel: []const u8) void {
        const path = std.fs.path.join(self.arena, &.{ self.shared, recovered_name }) catch return;
        var file = Dir.cwd().createFile(self.io, path, .{ .read = true, .truncate = false, .permissions = file_permissions }) catch return;
        defer file.close(self.io);
        const end = (file.stat(self.io) catch return).size;
        const line = std.fmt.allocPrint(self.arena, "{s}\n", .{rel}) catch return;
        file.writePositionalAll(self.io, line, end) catch {};
    }

    fn publishFile(self: *Copier, from: []const u8, to: []const u8) !?usize {
        const staging = try self.stagingFor();
        Dir.cwd().copyFile(from, Dir.cwd(), staging, self.io, .{ .permissions = file_permissions }) catch |err| {
            Dir.cwd().deleteFile(self.io, staging) catch {};
            return err;
        };
        return if (try self.place(staging, to)) 0 else null;
    }

    fn publishDir(self: *Copier, from: []const u8, to: []const u8, depth: ?u8, skipped: []const []const u8) !?usize {
        const staging = try self.stagingFor();
        const sessions = self.copyTree(from, staging, depth, skipped) catch |err| {
            Dir.cwd().deleteTree(self.io, staging) catch {};
            return err;
        };
        return if (try self.place(staging, to)) sessions else null;
    }

    fn stagingFor(self: *Copier) ![]const u8 {
        if (self.staged == 0) {
            Dir.cwd().deleteTree(self.io, self.staging_root) catch {};
            try Dir.cwd().createDir(self.io, self.staging_root, dir_permissions);
        }
        self.staged += 1;
        return std.fmt.allocPrint(self.arena, "{s}{c}{d}", .{ self.staging_root, std.fs.path.sep, self.staged });
    }

    fn place(self: *Copier, staging: []const u8, to: []const u8) !bool {
        const cwd = Dir.cwd();
        errdefer cwd.deleteTree(self.io, staging) catch {};
        if (builtin.os.tag == .linux or is_windows) {
            if (cwd.renamePreserve(staging, cwd, to, self.io)) |_| {
                return true;
            } else |err| switch (err) {
                error.PathAlreadyExists => {
                    cwd.deleteTree(self.io, staging) catch {};
                    return false;
                },
                error.OperationUnsupported => {},
                else => return err,
            }
        }
        if (present(self.io, to)) {
            cwd.deleteTree(self.io, staging) catch {};
            return false;
        }
        try cwd.rename(staging, cwd, to, self.io);
        return true;
    }

    fn copyTree(self: *Copier, from: []const u8, to: []const u8, depth: ?u8, skipped: []const []const u8) !usize {
        const cwd = Dir.cwd();
        try cwd.createDir(self.io, to, dir_permissions);
        var dir = try cwd.openDir(self.io, from, .{ .iterate = true, .follow_symlinks = false });
        defer dir.close(self.io);
        var sessions: usize = if (depth == 0) 1 else 0;
        var iterator = dir.iterate();
        entries: while (try iterator.next(self.io)) |child| {
            for (skipped) |name| if (std.mem.eql(u8, child.name, name)) continue :entries;
            const child_from = try std.fs.path.join(self.arena, &.{ from, child.name });
            const child_to = try std.fs.path.join(self.arena, &.{ to, child.name });
            switch (child.kind) {
                .directory => sessions += try self.copyTree(child_from, child_to, below(depth), &.{}),
                .file => try cwd.copyFile(child_from, cwd, child_to, self.io, .{ .permissions = file_permissions }),
                else => {},
            }
        }
        return sessions;
    }
};

fn below(depth: ?u8) ?u8 {
    const value = depth orelse return null;
    return if (value == 0) null else value - 1;
}

const testing = std.testing;

const Fixture = struct {
    tmp: testing.TmpDir,
    arena_state: std.heap.ArenaAllocator,
    root: []const u8,
    legacy: []const u8,
    shared: []const u8,

    fn init(self: *Fixture) !void {
        self.tmp = testing.tmpDir(.{});
        self.arena_state = .init(testing.allocator);
        const a = self.arena_state.allocator();
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        self.root = try a.dupe(u8, buf[0..try self.tmp.dir.realPath(testing.io, &buf)]);
        self.legacy = try std.fs.path.join(a, &.{ self.root, "opt", "mc", legacy_dir_name });
        self.shared = try std.fs.path.join(a, &.{ self.root, "home", ".metacodes" });
        try Dir.cwd().createDirPath(testing.io, self.legacy);
    }

    fn deinit(self: *Fixture) void {
        self.arena_state.deinit();
        self.tmp.cleanup();
    }

    fn arena(self: *Fixture) std.mem.Allocator {
        return self.arena_state.allocator();
    }

    fn put(self: *Fixture, base: []const u8, rel: []const u8, data: []const u8) !void {
        const path = try std.fs.path.join(self.arena(), &.{ base, rel });
        try Dir.cwd().createDirPath(testing.io, std.fs.path.dirname(path).?);
        try Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = data });
    }

    fn get(self: *Fixture, base: []const u8, rel: []const u8) ![]const u8 {
        const path = try std.fs.path.join(self.arena(), &.{ base, rel });
        return Dir.cwd().readFileAlloc(testing.io, path, self.arena(), .limited(1 << 16));
    }

    fn absent(self: *Fixture, base: []const u8, rel: []const u8) !void {
        const path = try std.fs.path.join(self.arena(), &.{ base, rel });
        try testing.expect(!present(testing.io, path));
    }

    fn line(self: *Fixture, report: *const Report) ![]const u8 {
        return report.line(self.arena());
    }

    fn legacyData(self: *Fixture) !void {
        try self.put(self.legacy, "auth.json", "old-auth");
        try self.put(self.legacy, "config.json", "old-config");
        try self.put(self.legacy, "oauth/metask.json", "old-oauth");
        try self.put(self.legacy, "history", "old-history");
        try self.put(self.legacy, "projects/p1/s1/transcript.jsonl", "s1");
        try self.put(self.legacy, "projects/p1/s2/transcript.jsonl", "s2");
        try self.put(self.legacy, "projects/p2/s3/transcript.jsonl", "s3");
        try self.put(self.legacy, "kg/store.kg.v2/data", "old-kg");
        try self.put(self.legacy, "kg/daemon.json", "old-daemon");
        try self.put(self.legacy, "kg/kgd.log", "old-log");
        try self.put(self.legacy, "ledger/entries.jsonl", "old-ledger");
        try self.put(self.legacy, "cache/models/x.json", "cache");
        try self.put(self.legacy, ".env.example", "template");
    }
};

test "an empty shared root gets everything back, private, and the legacy root is left as it was" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.legacyData();
    const report = recover(fx.arena(), testing.io, fx.legacy, fx.shared);
    try testing.expect(report.failure == null);
    const want = try std.fmt.allocPrint(fx.arena(), "recovered sign-in, settings, 3 sessions, history, the knowledge graph and the ledger from {s} (left in place)", .{fx.legacy});
    try testing.expectEqualStrings(want, try fx.line(&report));
    try testing.expectEqualStrings("old-auth", try fx.get(fx.shared, "auth.json"));
    try testing.expectEqualStrings("old-oauth", try fx.get(fx.shared, "oauth/metask.json"));
    try testing.expectEqualStrings("s3", try fx.get(fx.shared, "projects/p2/s3/transcript.jsonl"));
    try testing.expectEqualStrings("old-kg", try fx.get(fx.shared, "kg/store.kg.v2/data"));
    try fx.absent(fx.shared, "kg/daemon.json");
    try fx.absent(fx.shared, "kg/kgd.log");
    try fx.absent(fx.shared, "cache");
    try fx.absent(fx.shared, ".env.example");
    var shared_dir = try Dir.cwd().openDir(testing.io, fx.shared, .{ .iterate = true });
    defer shared_dir.close(testing.io);
    var names = shared_dir.iterate();
    while (try names.next(testing.io)) |entry| try testing.expect(!std.mem.startsWith(u8, entry.name, ".metacodes-recovering"));
    try testing.expectEqualStrings("old-auth", try fx.get(fx.legacy, "auth.json"));
    try testing.expectEqualStrings("old-daemon", try fx.get(fx.legacy, "kg/daemon.json"));
    if (!is_windows) {
        const file = try Dir.cwd().statFile(testing.io, try std.fs.path.join(fx.arena(), &.{ fx.shared, "projects", "p1", "s1", "transcript.jsonl" }), .{});
        try testing.expectEqual(@as(std.posix.mode_t, 0o600), file.permissions.toMode() & 0o777);
        const dir = try Dir.cwd().statFile(testing.io, try std.fs.path.join(fx.arena(), &.{ fx.shared, "projects", "p1" }), .{});
        try testing.expectEqual(@as(std.posix.mode_t, 0o700), dir.permissions.toMode() & 0o777);
    }
}

test "a shared root signed in again keeps its own sign-in and history and gets only the missing sessions" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.legacyData();
    try fx.put(fx.shared, "auth.json", "new-auth");
    try fx.put(fx.shared, "config.json", "new-config");
    try fx.put(fx.shared, "oauth/metask.json", "new-oauth");
    try fx.put(fx.shared, "history", "new-history");
    try fx.put(fx.shared, "projects/p1/s1/transcript.jsonl", "new-s1");
    try fx.put(fx.shared, "projects/p1/s9/transcript.jsonl", "s9");
    try fx.put(fx.shared, "kg/store.kg.v2/data", "new-kg");
    try fx.put(fx.shared, "ledger/entries.jsonl", "new-ledger");
    const report = recover(fx.arena(), testing.io, fx.legacy, fx.shared);
    try testing.expect(report.failure == null);
    const sep = std.fs.path.sep;
    const want = try std.fmt.allocPrint(fx.arena(), "recovered 2 sessions from {s} (left in place); the earlier knowledge graph stays in {s}{c}kg; the earlier ledger stays in {s}{c}ledger", .{ fx.legacy, fx.legacy, sep, fx.legacy, sep });
    try testing.expectEqualStrings(want, try fx.line(&report));
    try testing.expectEqualStrings("new-auth", try fx.get(fx.shared, "auth.json"));
    try testing.expectEqualStrings("new-oauth", try fx.get(fx.shared, "oauth/metask.json"));
    try testing.expectEqualStrings("new-history", try fx.get(fx.shared, "history"));
    try testing.expectEqualStrings("new-s1", try fx.get(fx.shared, "projects/p1/s1/transcript.jsonl"));
    try testing.expectEqualStrings("s2", try fx.get(fx.shared, "projects/p1/s2/transcript.jsonl"));
    try testing.expectEqualStrings("s3", try fx.get(fx.shared, "projects/p2/s3/transcript.jsonl"));
    try testing.expectEqualStrings("new-kg", try fx.get(fx.shared, "kg/store.kg.v2/data"));
    try testing.expectEqualStrings("new-ledger", try fx.get(fx.shared, "ledger/entries.jsonl"));
}

test "a second run finds nothing missing and says nothing" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.legacyData();
    const first = recover(fx.arena(), testing.io, fx.legacy, fx.shared);
    try testing.expect(first.recovered());
    const second = recover(fx.arena(), testing.io, fx.legacy, fx.shared);
    try testing.expect(!second.worthSaying());
    try testing.expectEqualStrings("", try fx.line(&second));
}

test "a legacy root without sign-in, settings, sessions or history is not recovered from" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.put(fx.legacy, "kg/store.kg.v2/data", "old-kg");
    try fx.put(fx.legacy, ".env.example", "template");
    const report = recover(fx.arena(), testing.io, fx.legacy, fx.shared);
    try testing.expect(!report.worthSaying());
    try fx.absent(fx.shared, "kg");
}

test "links in the legacy root are never followed or copied" {
    if (is_windows) return error.SkipZigTest;
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.put(fx.root, "outside/secret", "outside");
    try fx.put(fx.legacy, "projects/p1/s1/transcript.jsonl", "s1");
    const outside = try std.fs.path.join(fx.arena(), &.{ fx.root, "outside" });
    try Dir.cwd().symLink(testing.io, try std.fs.path.join(fx.arena(), &.{ outside, "secret" }), try std.fs.path.join(fx.arena(), &.{ fx.legacy, "config.json" }), .{});
    try Dir.cwd().symLink(testing.io, outside, try std.fs.path.join(fx.arena(), &.{ fx.legacy, "projects", "p1", "s2" }), .{ .is_directory = true });
    try Dir.cwd().symLink(testing.io, outside, try std.fs.path.join(fx.arena(), &.{ fx.legacy, "projects", "p1", "s1", "linked" }), .{ .is_directory = true });
    const report = recover(fx.arena(), testing.io, fx.legacy, fx.shared);
    try testing.expect(report.failure == null);
    try testing.expectEqual(@as(usize, 1), report.sessions);
    try fx.absent(fx.shared, "config.json");
    try fx.absent(fx.shared, "projects/p1/s2");
    try fx.absent(fx.shared, "projects/p1/s1/linked");
    try testing.expectEqualStrings("s1", try fx.get(fx.shared, "projects/p1/s1/transcript.jsonl"));
}

test "an unreadable entry is reported in the one line, the rest is recovered, and a later run finishes it" {
    if (is_windows) return error.SkipZigTest;
    if (std.c.geteuid() == 0) return error.SkipZigTest;
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.legacyData();
    const oauth = try std.fs.path.join(fx.arena(), &.{ fx.legacy, "oauth" });
    const oauth_z = try fx.arena().dupeZ(u8, oauth);
    try testing.expectEqual(@as(c_int, 0), platform.fs.chmod(oauth_z.ptr, 0));
    defer _ = platform.fs.chmod(oauth_z.ptr, 0o700);
    const first = recover(fx.arena(), testing.io, fx.legacy, fx.shared);
    try testing.expect(first.failure != null);
    const text = try fx.line(&first);
    try testing.expect(std.mem.startsWith(u8, text, "recovered sign-in, settings, 3 sessions"));
    try testing.expect(std.mem.indexOf(u8, text, "oauth could not be copied (AccessDenied), the rest is tried again next time") != null);
    try fx.absent(fx.shared, "oauth");
    try testing.expect(std.mem.indexOf(u8, try fx.get(fx.root, "home/.metacodes/auth.json"), "old-auth") != null);
    _ = platform.fs.chmod(oauth_z.ptr, 0o700);
    const second = recover(fx.arena(), testing.io, fx.legacy, fx.shared);
    try testing.expect(second.failure == null);
    const want = try std.fmt.allocPrint(fx.arena(), "recovered sign-in from {s} (left in place)", .{fx.legacy});
    try testing.expectEqualStrings(want, try fx.line(&second));
    try testing.expectEqualStrings("old-oauth", try fx.get(fx.shared, "oauth/metask.json"));
}

fn writeRecord(fx: *Fixture, state: []const u8) ![]const u8 {
    const a = fx.arena();
    const prefix = std.fs.path.dirname(fx.legacy).?;
    const record = try std.json.Stringify.valueAlloc(a, .{ .schema_version = state_root.manifest_schema, .version = "0.17.0", .state_root = state }, .{});
    try fx.put(prefix, state_root.manifest_relative_path, record);
    return std.fs.path.join(a, &.{ prefix, "bin", if (is_windows) "metacodes.exe" else "metacodes" });
}

test "the startup check recovers once and then only looks for its marker" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.legacyData();
    const exe = try writeRecord(&fx, fx.shared);
    const home = std.fs.path.dirname(fx.shared).?;
    const inputs: StartupInputs = .{ .exe_path = exe, .home = home, .state_root = fx.shared };
    const first = atStartup(fx.arena(), testing.io, inputs) orelse return error.TestExpectedRecovery;
    try testing.expect(first.recovered());
    try testing.expectEqualStrings(try std.fmt.allocPrint(fx.arena(), "{s}\n", .{fx.legacy}), try fx.get(fx.shared, marker_name));
    try Dir.cwd().deleteFile(testing.io, try std.fs.path.join(fx.arena(), &.{ fx.shared, "auth.json" }));
    try testing.expect(atStartup(fx.arena(), testing.io, inputs) == null);
    try fx.absent(fx.shared, "auth.json");
}

test "the startup check leaves an install on its own state root, or another root, alone" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.legacyData();
    const home = std.fs.path.dirname(fx.shared).?;
    const own = try writeRecord(&fx, legacy_dir_name);
    try testing.expect(atStartup(fx.arena(), testing.io, .{ .exe_path = own, .home = home, .state_root = fx.legacy }) == null);
    try testing.expect(atStartup(fx.arena(), testing.io, .{ .exe_path = own, .home = home, .state_root = fx.shared }) == null);
    const elsewhere = try std.fs.path.join(fx.arena(), &.{ fx.root, "elsewhere" });
    const other = try writeRecord(&fx, elsewhere);
    try testing.expect(atStartup(fx.arena(), testing.io, .{ .exe_path = other, .home = home, .state_root = elsewhere }) == null);
    try testing.expect(atStartup(fx.arena(), testing.io, .{ .exe_path = null, .home = home, .state_root = fx.shared }) == null);
    try fx.absent(fx.shared, "auth.json");
    try fx.absent(fx.shared, marker_name);
}

test "a failed startup check leaves no marker, so the next start tries again" {
    if (is_windows) return error.SkipZigTest;
    if (std.c.geteuid() == 0) return error.SkipZigTest;
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.legacyData();
    const exe = try writeRecord(&fx, fx.shared);
    const home = std.fs.path.dirname(fx.shared).?;
    const ledger_z = try fx.arena().dupeZ(u8, try std.fs.path.join(fx.arena(), &.{ fx.legacy, "ledger" }));
    try testing.expectEqual(@as(c_int, 0), platform.fs.chmod(ledger_z.ptr, 0));
    defer _ = platform.fs.chmod(ledger_z.ptr, 0o700);
    const inputs: StartupInputs = .{ .exe_path = exe, .home = home, .state_root = fx.shared };
    const first = atStartup(fx.arena(), testing.io, inputs) orelse return error.TestExpectedRecovery;
    try testing.expect(first.failure != null);
    try fx.absent(fx.shared, marker_name);
    _ = platform.fs.chmod(ledger_z.ptr, 0o700);
    const second = atStartup(fx.arena(), testing.io, inputs) orelse return error.TestExpectedRecovery;
    try testing.expect(second.failure == null);
    try testing.expectEqualStrings("old-ledger", try fx.get(fx.shared, "ledger/entries.jsonl"));
    _ = try fx.get(fx.shared, marker_name);
}
