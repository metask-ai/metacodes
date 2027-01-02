const std = @import("std");
const builtin = @import("builtin");
const platform = @import("platform");
const pfs = platform.fs;
const state_root = @import("../util/state_root.zig");

const is_windows = builtin.os.tag == .windows;
const Dir = std.Io.Dir;
const Permissions = std.Io.File.Permissions;

pub const marker_name = ".metacodes-recovery-checked";
pub const recovered_name = ".metacodes-recovered";
pub const legacy_dir_name = "state";
pub const notice_env = "METACODES_RECOVERED_STATE";

pub fn handOverNotice(text: [:0]const u8) void {
    platform.paths.setEnvUtf8(notice_env, text) catch platform.paths.setEnv(notice_env, text.ptr);
}

pub const What = enum { sign_in, settings, sessions, history, knowledge_graph, ledger, memory, other };

const Entry = struct {
    parent: ?[]const u8 = null,
    name: []const u8,
    what: What,
    fill_depth: u2 = 0,
    kept_when_both: bool = false,
    left_in_place: bool = false,
    replaces_bundled: bool = false,
    skipped: []const []const u8 = &.{},
};

const kg_runtime = [_][]const u8{ "daemon.json", "kgd.log", "kgd.autostart.lock" };

const entries = [_]Entry{
    .{ .name = "auth.json", .what = .sign_in, .left_in_place = true },
    .{ .name = "oauth", .what = .sign_in, .left_in_place = true },
    .{ .name = "mcp-oauth", .what = .sign_in, .left_in_place = true },
    .{ .name = "sealed-credentials.json", .what = .sign_in, .left_in_place = true },
    .{ .name = "config.json", .what = .settings },
    .{ .name = ".env", .what = .settings, .left_in_place = true },
    .{ .name = "context_caps.json", .what = .settings },
    .{ .name = "models.toml", .what = .settings, .replaces_bundled = true },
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

const credentials = [_][]const u8{ "auth.json", "oauth", "mcp-oauth", "sealed-credentials.json", "keys", ".env" };

const recovered_lead = "recovered ";
const failed_lead = "could not recover ";
const left_lead = "the earlier sign-in and keys stay in ";
const left_pending = "left-sign-in";

pub fn isReportLine(line: []const u8) bool {
    return std.mem.startsWith(u8, line, recovered_lead) or std.mem.startsWith(u8, line, failed_lead) or std.mem.startsWith(u8, line, left_lead);
}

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
    left: std.ArrayList([]const u8) = .empty,
    failure: ?Failure = null,

    pub fn recovered(self: *const Report) bool {
        return self.copied.items.len > 0;
    }

    pub fn worthSaying(self: *const Report) bool {
        return self.recovered() or self.failure != null or self.left.items.len > 0;
    }

    pub fn writeLine(self: *const Report, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (self.recovered()) {
            try w.writeAll(recovered_lead);
            try self.writeFound(w);
            try w.print(" from {s} (left in place)", .{self.legacy});
            if (self.failure) |failure| try w.print("; {s} could not be copied ({s}), the rest is tried again next time", .{ failure.path, @errorName(failure.err) });
        } else if (self.failure) |failure| {
            try w.print(failed_lead ++ "your sign-in, settings and sessions from {s}: {s} ({s}); it is tried again next time", .{ self.legacy, failure.path, @errorName(failure.err) });
        } else if (self.left.items.len > 0) {
            return self.writeLeft(w);
        } else return;
        if (self.kept.contains(.knowledge_graph)) try w.print("; the earlier knowledge graph stays in {s}{c}kg", .{ self.legacy, std.fs.path.sep });
        if (self.kept.contains(.ledger)) try w.print("; the earlier ledger stays in {s}{c}ledger", .{ self.legacy, std.fs.path.sep });
        if (self.left.items.len > 0) {
            try w.writeAll("; ");
            try self.writeLeft(w);
        }
    }

    fn writeLeft(self: *const Report, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print(left_lead ++ "{s} (", .{self.legacy});
        for (self.left.items, 0..) |name, index| {
            if (index > 0) try w.writeAll(", ");
            try w.writeAll(name);
        }
        try w.print("): sign in again, or copy them into {s} if you need them", .{self.shared});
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

pub fn holdsUserData(io: std.Io, arena: std.mem.Allocator, legacy: []const u8) !bool {
    if (try probe(io, legacy) != .directory) return false;
    for (user_data) |name| {
        if (try probe(io, try std.fs.path.join(arena, &.{ legacy, name })) != .missing) return true;
    }
    return false;
}

pub const ModelsPhase = enum { before_recheck, after_recheck };

pub const Options = struct {
    bundled_models: ?[]const u8 = null,
    known_bundled_models: []const []const u8 = &.{},
    before_place: ?*const fn ([]const u8) void = null,
    models_hook: ?*const fn (ModelsPhase, []const u8) void = null,
    rename_no_replace: *const fn ([*:0]const u8, [*:0]const u8) pfs.RenameNoReplaceError!void = pfs.renameNoReplace,
};

pub fn recover(arena: std.mem.Allocator, io: std.Io, legacy: []const u8, shared: []const u8, options: Options) Report {
    var report: Report = .{ .legacy = legacy, .shared = shared };
    const holds = holdsUserData(io, arena, legacy) catch |err| {
        report.fail(legacy, err);
        return report;
    };
    if (!holds) return report;
    Dir.cwd().createDirPath(io, shared) catch |err| {
        report.fail(shared, err);
        return report;
    };
    var nonce: [8]u8 = undefined;
    if (!platform.rng.randomBytes(&nonce)) {
        report.fail(shared, error.RandomUnavailable);
        return report;
    }
    const staging_name = std.fmt.allocPrint(arena, ".metacodes-recovering-{d}-{x}", .{ platform.process.currentPid(), nonce }) catch |err| {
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
        .options = options,
    };
    for (entries) |entry| copier.entry(entry, legacy, shared) catch |err| report.fail(shared, err);
    if (copier.staged > 0 and !copier.keep_staging) Dir.cwd().deleteTree(io, staging_root) catch {};
    return report;
}

pub const StartupInputs = struct {
    exe_path: ?[]const u8,
    home: ?[]const u8,
    state_root: []const u8,
    bundled_models: ?[]const u8 = null,
    known_bundled_models: []const []const u8 = &.{},
};

pub fn atStartup(arena: std.mem.Allocator, io: std.Io, inputs: StartupInputs) ?Report {
    const shared = sharedRootOf(arena, inputs) orelse return null;
    switch (checkedState(arena, io, shared)) {
        .checked => return leftSincePendingInstall(arena, io, shared),
        .unchecked => {},
        .unreadable => |failure| return failedReport(legacyRootOf(arena, inputs.exe_path, shared) orelse return null, shared, failure),
    }
    const legacy = legacyRootOf(arena, inputs.exe_path, shared) orelse return null;
    return recoverAndMark(arena, io, legacy, shared, .{
        .bundled_models = inputs.bundled_models,
        .known_bundled_models = inputs.known_bundled_models,
    }, .said);
}

pub fn atInstall(arena: std.mem.Allocator, io: std.Io, legacy: []const u8, shared: []const u8, options: Options) ?Report {
    switch (checkedState(arena, io, shared)) {
        .checked => return null,
        .unchecked => {},
        .unreadable => |failure| return failedReport(legacy, shared, failure),
    }
    return recoverAndMark(arena, io, legacy, shared, options, .say_again_at_start);
}

fn leftSincePendingInstall(arena: std.mem.Allocator, io: std.Io, shared: []const u8) ?Report {
    const marker = std.fs.path.join(arena, &.{ shared, marker_name }) catch return null;
    const bytes = Dir.cwd().readFileAlloc(io, marker, arena, .limited(64 << 10)) catch return null;
    var lines = std.mem.tokenizeAny(u8, bytes, "\r\n");
    const legacy = lines.next() orelse return null;
    const pending = lines.next() orelse return null;
    if (!std.mem.eql(u8, pending, left_pending)) return null;
    markChecked(arena, io, shared, legacy);
    var report: Report = .{ .legacy = legacy, .shared = shared };
    for (entries) |item| {
        if (!item.left_in_place) continue;
        const from = std.fs.path.join(arena, &.{ legacy, item.name }) catch return null;
        const to = std.fs.path.join(arena, &.{ shared, item.name }) catch return null;
        if ((probe(io, from) catch continue) == .missing) continue;
        if ((probe(io, to) catch continue) != .missing) continue;
        report.left.append(arena, item.name) catch return null;
    }
    return if (report.left.items.len > 0) report else null;
}

pub fn atSignOut(arena: std.mem.Allocator, io: std.Io, inputs: StartupInputs) void {
    const shared = sharedRootOf(arena, inputs) orelse return;
    if (checkedState(arena, io, shared) != .unchecked) return;
    const legacy = legacyRootOf(arena, inputs.exe_path, shared) orelse return;
    markChecked(arena, io, shared, legacy);
}

pub const LeftCredentials = struct {
    legacy: []const u8,
    names: []const []const u8,
};

pub fn leftCredentials(arena: std.mem.Allocator, io: std.Io, inputs: StartupInputs) ?LeftCredentials {
    const shared = sharedRootOf(arena, inputs) orelse return null;
    const legacy = legacyRootOf(arena, inputs.exe_path, shared) orelse return null;
    var names: std.ArrayList([]const u8) = .empty;
    for (credentials) |name| {
        const path = std.fs.path.join(arena, &.{ legacy, name }) catch return null;
        if ((probe(io, path) catch continue) == .missing) continue;
        names.append(arena, name) catch return null;
    }
    if (names.items.len == 0) return null;
    return .{ .legacy = legacy, .names = names.items };
}

const Checked = union(enum) { checked, unchecked, unreadable: Failure };

fn checkedState(arena: std.mem.Allocator, io: std.Io, shared: []const u8) Checked {
    const marker = std.fs.path.join(arena, &.{ shared, marker_name }) catch |err| return .{ .unreadable = .{ .path = shared, .err = err } };
    const found = probe(io, marker) catch |err| return .{ .unreadable = .{ .path = marker, .err = err } };
    return if (found == .missing) .unchecked else .checked;
}

fn sharedRootOf(arena: std.mem.Allocator, inputs: StartupInputs) ?[]const u8 {
    const home = inputs.home orelse return null;
    if (home.len == 0 or inputs.state_root.len == 0) return null;
    const shared = state_root.legacyDefault(arena, home) catch return null;
    return if (samePath(shared, inputs.state_root)) shared else null;
}

fn failedReport(legacy: []const u8, shared: []const u8, failure: Failure) Report {
    var report: Report = .{ .legacy = legacy, .shared = shared };
    report.fail(failure.path, failure.err);
    return report;
}

const LeftNotice = enum { said, say_again_at_start };

fn recoverAndMark(arena: std.mem.Allocator, io: std.Io, legacy: []const u8, shared: []const u8, options: Options, notice: LeftNotice) Report {
    const report = recover(arena, io, legacy, shared, options);
    if (report.failure != null) return report;
    if (notice == .say_again_at_start and report.left.items.len > 0) {
        writeMarker(arena, io, shared, legacy, left_pending ++ "\n");
    } else {
        markChecked(arena, io, shared, legacy);
    }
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
    writeMarker(arena, io, shared, legacy, "");
}

fn writeMarker(arena: std.mem.Allocator, io: std.Io, shared: []const u8, legacy: []const u8, then: []const u8) void {
    const marker = std.fs.path.join(arena, &.{ shared, marker_name }) catch return;
    const data = std.fmt.allocPrint(arena, "{s}\n{s}", .{ legacy, then }) catch return;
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

const Found = enum { missing, file, directory, other };

fn probe(io: std.Io, path: []const u8) !Found {
    const stat = Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return .missing,
        else => return err,
    };
    return switch (stat.kind) {
        .file => .file,
        .directory => .directory,
        else => .other,
    };
}

fn copyable(found: Found) ?Kind {
    return switch (found) {
        .file => .file,
        .directory => .directory,
        .missing, .other => null,
    };
}

const Copier = struct {
    arena: std.mem.Allocator,
    io: std.Io,
    report: *Report,
    staging_root: []const u8,
    staged: usize = 0,
    shared: []const u8,
    earlier: []const []const u8,
    options: Options,
    keep_staging: bool = false,

    fn entry(self: *Copier, item: Entry, legacy: []const u8, shared: []const u8) !void {
        const rel = if (item.parent) |parent| try std.fs.path.join(self.arena, &.{ parent, item.name }) else item.name;
        const from_parent = if (item.parent) |parent| try std.fs.path.join(self.arena, &.{ legacy, parent }) else legacy;
        if (item.parent != null) {
            const found = probe(self.io, from_parent) catch |err| return self.report.fail(rel, err);
            if (found != .directory) return;
        }
        const from = try std.fs.path.join(self.arena, &.{ from_parent, item.name });
        const kind = copyable(probe(self.io, from) catch |err| return self.report.fail(rel, err)) orelse return;
        if (item.replaces_bundled and kind == .file and (self.isBundled(from) catch |err| return self.report.fail(rel, err))) return;
        const to_parent = if (item.parent) |parent| try std.fs.path.join(self.arena, &.{ shared, parent }) else shared;
        const to = try std.fs.path.join(self.arena, &.{ to_parent, item.name });
        const depth: ?u8 = if (item.what == .sessions) sessions_depth else null;
        const existing = probe(self.io, to) catch |err| return self.report.fail(rel, err);
        if (item.left_in_place) {
            if (existing == .missing) try self.report.left.append(self.arena, rel);
            return;
        }
        if (existing == .missing) {
            if (item.parent != null) Dir.cwd().createDirPath(self.io, to_parent) catch |err| return self.report.fail(rel, err);
            return self.publish(item, from, to, rel, kind, depth, item.skipped);
        }
        if (item.kept_when_both) {
            for (self.earlier) |name| if (std.mem.eql(u8, name, rel)) return;
            self.report.kept.insert(item.what);
            return;
        }
        if (item.replaces_bundled and kind == .file and existing == .file) {
            const bundled = self.isBundled(to) catch |err| return self.report.fail(rel, err);
            if (bundled) return self.replaceBundled(item, from, to, rel);
            return;
        }
        if (item.fill_depth > 0 and kind == .directory and existing == .directory)
            try self.fill(item, from, to, rel, item.fill_depth, depth);
    }

    fn isBundled(self: *Copier, path: []const u8) !bool {
        var max_len: usize = 0;
        var has_any = false;
        if (self.options.bundled_models) |bundled| {
            max_len = @max(max_len, bundled.len);
            has_any = true;
        }
        for (self.options.known_bundled_models) |rev| {
            max_len = @max(max_len, rev.len);
            has_any = true;
        }
        if (!has_any) return false;
        const bytes = Dir.cwd().readFileAlloc(self.io, path, self.arena, .limited(max_len + 1)) catch |err| switch (err) {
            error.StreamTooLong => return false,
            else => return err,
        };
        if (self.options.bundled_models) |bundled| {
            if (std.mem.eql(u8, bytes, bundled)) return true;
        }
        for (self.options.known_bundled_models) |rev| {
            if (std.mem.eql(u8, bytes, rev)) return true;
        }
        return false;
    }

    fn replaceBundled(self: *Copier, item: Entry, from: []const u8, to: []const u8, rel: []const u8) !void {
        const staged = try self.stagingFor();
        Dir.cwd().copyFile(from, Dir.cwd(), staged, self.io, .{ .permissions = file_permissions }) catch |err| {
            Dir.cwd().deleteFile(self.io, staged) catch {};
            return self.report.fail(rel, err);
        };
        defer Dir.cwd().deleteFile(self.io, staged) catch {};
        const aside = try self.stagingFor();
        self.options.rename_no_replace(try self.arena.dupeZ(u8, to), try self.arena.dupeZ(u8, aside)) catch |err| return self.report.fail(rel, err);
        if (self.options.models_hook) |hook| hook(.before_recheck, aside);
        const still_bundled = self.isBundled(aside) catch |err| {
            self.restoreAside(aside, to);
            return self.report.fail(rel, err);
        };
        if (self.options.models_hook) |hook| hook(.after_recheck, aside);
        if (!still_bundled) return self.restoreAside(aside, to);
        const placed = self.place(staged, to, .file) catch |err| {
            self.restoreAside(aside, to);
            return self.report.fail(rel, err);
        };
        Dir.cwd().deleteFile(self.io, aside) catch {};
        if (!placed) return self.settleTaken(rel, to);
        try self.report.add(self.arena, item.what, rel, 0);
    }

    fn settleTaken(self: *Copier, rel: []const u8, to: []const u8) void {
        const bundled = self.isBundled(to) catch |err| return self.report.fail(rel, err);
        if (bundled) self.report.fail(rel, error.BundledDefaultWrittenMeanwhile);
    }

    fn restoreAside(self: *Copier, aside: []const u8, to: []const u8) void {
        const aside_z = self.arena.dupeZ(u8, aside) catch return self.holdStaging(aside, error.OutOfMemory);
        const to_z = self.arena.dupeZ(u8, to) catch return self.holdStaging(aside, error.OutOfMemory);
        self.options.rename_no_replace(aside_z, to_z) catch |err| {
            const kept = std.fmt.allocPrintSentinel(self.arena, "{s}.kept-{s}", .{ to, std.fs.path.basename(self.staging_root) }, 0) catch return self.holdStaging(aside, err);
            self.options.rename_no_replace(aside_z, kept) catch return self.holdStaging(aside, err);
            self.report.fail(kept, err);
        };
    }

    fn holdStaging(self: *Copier, aside: []const u8, err: anyerror) void {
        self.keep_staging = true;
        self.report.fail(aside, err);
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
            const existing = probe(self.io, child_to) catch |err| {
                self.report.fail(child_rel, err);
                continue;
            };
            if (existing == .missing) {
                try self.publish(item, child_from, child_to, child_rel, kind, child_depth, &.{});
            } else if (levels > 1 and kind == .directory and existing == .directory) {
                try self.fill(item, child_from, child_to, child_rel, levels - 1, child_depth);
            }
        }
    }

    fn publish(self: *Copier, item: Entry, from: []const u8, to: []const u8, rel: []const u8, kind: Kind, depth: ?u8, skipped: []const []const u8) !void {
        const sessions = switch (kind) {
            .file => self.publishFile(from, to) catch |err| return self.report.fail(rel, err),
            .directory => self.publishDir(from, to, depth, skipped) catch |err| return self.report.fail(rel, err),
        } orelse {
            if (item.replaces_bundled and kind == .file) return self.settleTaken(rel, to);
            if (item.kept_when_both and std.mem.eql(u8, rel, item.name)) self.report.kept.insert(item.what);
            return;
        };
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
        return if (try self.place(staging, to, .file)) 0 else null;
    }

    fn publishDir(self: *Copier, from: []const u8, to: []const u8, depth: ?u8, skipped: []const []const u8) !?usize {
        const staging = try self.stagingFor();
        const sessions = self.copyTree(from, staging, depth, skipped) catch |err| {
            Dir.cwd().deleteTree(self.io, staging) catch {};
            return err;
        };
        return if (try self.place(staging, to, .directory)) sessions else null;
    }

    fn stagingFor(self: *Copier) ![]const u8 {
        if (self.staged == 0) try Dir.cwd().createDir(self.io, self.staging_root, dir_permissions);
        self.staged += 1;
        return std.fmt.allocPrint(self.arena, "{s}{c}{d}", .{ self.staging_root, std.fs.path.sep, self.staged });
    }

    fn place(self: *Copier, staging: []const u8, to: []const u8, kind: Kind) anyerror!bool {
        if (self.options.before_place) |hook| hook(to);
        const staging_z = try self.arena.dupeZ(u8, staging);
        const to_z = try self.arena.dupeZ(u8, to);
        self.options.rename_no_replace(staging_z, to_z) catch |err| switch (err) {
            error.PathAlreadyExists => {
                Dir.cwd().deleteTree(self.io, staging) catch {};
                return false;
            },
            error.Unsupported => return self.placeByParts(staging, to, kind),
            else => {
                Dir.cwd().deleteTree(self.io, staging) catch {};
                return err;
            },
        };
        return true;
    }

    fn placeByParts(self: *Copier, staging: []const u8, to: []const u8, kind: Kind) anyerror!bool {
        const staging_z = try self.arena.dupeZ(u8, staging);
        const to_z = try self.arena.dupeZ(u8, to);
        errdefer Dir.cwd().deleteTree(self.io, staging) catch {};
        switch (kind) {
            .file => switch (try pfs.installNoReplace(staging_z, to_z)) {
                .moved => return true,
                .linked => {
                    pfs.unlinkPath(staging_z) catch {};
                    return true;
                },
                .already_exists => {
                    Dir.cwd().deleteFile(self.io, staging) catch {};
                    return false;
                },
            },
            .directory => {
                if (pfs.mkdir(to_z, 0o700) != 0) {
                    if (!pfs.lastErrnoIs(.EXIST)) return error.PlaceFailed;
                    Dir.cwd().deleteTree(self.io, staging) catch {};
                    return false;
                }
                errdefer _ = pfs.rmdir(to_z);
                var dir = try Dir.cwd().openDir(self.io, staging, .{ .iterate = true, .follow_symlinks = false });
                defer dir.close(self.io);
                var iterator = dir.iterate();
                while (try iterator.next(self.io)) |child| {
                    const child_kind: Kind = switch (child.kind) {
                        .file => .file,
                        .directory => .directory,
                        else => continue,
                    };
                    const child_staging = try std.fs.path.join(self.arena, &.{ staging, child.name });
                    const child_to = try std.fs.path.join(self.arena, &.{ to, child.name });
                    _ = try self.place(child_staging, child_to, child_kind);
                }
                Dir.cwd().deleteTree(self.io, staging) catch {};
                return true;
            },
        }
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
        try testing.expectEqual(Found.missing, try probe(testing.io, path));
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
    const report = recover(fx.arena(), testing.io, fx.legacy, fx.shared, .{});
    try testing.expect(report.failure == null);
    const want = try std.fmt.allocPrint(fx.arena(), "recovered settings, 3 sessions, history, the knowledge graph and the ledger from {s} (left in place); the earlier sign-in and keys stay in {s} (auth.json, oauth): sign in again, or copy them into {s} if you need them", .{ fx.legacy, fx.legacy, fx.shared });
    try testing.expectEqualStrings(want, try fx.line(&report));
    try fx.absent(fx.shared, "auth.json");
    try fx.absent(fx.shared, "oauth");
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
    const report = recover(fx.arena(), testing.io, fx.legacy, fx.shared, .{});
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

test "a second run finds nothing missing to copy and names only the sign-in left in place" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.legacyData();
    const first = recover(fx.arena(), testing.io, fx.legacy, fx.shared, .{});
    try testing.expect(first.recovered());
    const second = recover(fx.arena(), testing.io, fx.legacy, fx.shared, .{});
    try testing.expect(!second.recovered());
    try testing.expectEqualStrings(try std.fmt.allocPrint(fx.arena(), "the earlier sign-in and keys stay in {s} (auth.json, oauth): sign in again, or copy them into {s} if you need them", .{ fx.legacy, fx.shared }), try fx.line(&second));
}

test "a legacy root without sign-in, settings, sessions or history is not recovered from" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.put(fx.legacy, "kg/store.kg.v2/data", "old-kg");
    try fx.put(fx.legacy, ".env.example", "template");
    const report = recover(fx.arena(), testing.io, fx.legacy, fx.shared, .{});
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
    const report = recover(fx.arena(), testing.io, fx.legacy, fx.shared, .{});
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
    const history = try std.fs.path.join(fx.arena(), &.{ fx.legacy, "history" });
    const history_z = try fx.arena().dupeZ(u8, history);
    try testing.expectEqual(@as(c_int, 0), platform.fs.chmod(history_z.ptr, 0));
    defer _ = platform.fs.chmod(history_z.ptr, 0o600);
    const first = recover(fx.arena(), testing.io, fx.legacy, fx.shared, .{});
    try testing.expect(first.failure != null);
    const text = try fx.line(&first);
    try testing.expect(std.mem.startsWith(u8, text, "recovered settings, 3 sessions"));
    try testing.expect(std.mem.indexOf(u8, text, "history could not be copied (AccessDenied), the rest is tried again next time") != null);
    try fx.absent(fx.shared, "history");
    try testing.expect(std.mem.indexOf(u8, try fx.get(fx.root, "home/.metacodes/config.json"), "old-config") != null);
    _ = platform.fs.chmod(history_z.ptr, 0o600);
    const second = recover(fx.arena(), testing.io, fx.legacy, fx.shared, .{});
    try testing.expect(second.failure == null);
    const want = try std.fmt.allocPrint(fx.arena(), "recovered history from {s} (left in place); the earlier sign-in and keys stay in {s} (auth.json, oauth): sign in again, or copy them into {s} if you need them", .{ fx.legacy, fx.legacy, fx.shared });
    try testing.expectEqualStrings(want, try fx.line(&second));
    try testing.expectEqualStrings("old-history", try fx.get(fx.shared, "history"));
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
    try Dir.cwd().deleteFile(testing.io, try std.fs.path.join(fx.arena(), &.{ fx.shared, "config.json" }));
    try testing.expect(atStartup(fx.arena(), testing.io, inputs) == null);
    try fx.absent(fx.shared, "config.json");
    try fx.absent(fx.shared, "auth.json");
}

test "an install that leaves the sign-in in place has the next start name it once" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.legacyData();
    try fx.put(fx.legacy, ".env", "FAKE_PROVIDER_API_KEY=FAKE-not-a-real-key\n");
    const exe = try writeRecord(&fx, fx.shared);
    const home = std.fs.path.dirname(fx.shared).?;
    const installed = atInstall(fx.arena(), testing.io, fx.legacy, fx.shared, .{}) orelse return error.TestExpectedRecovery;
    try testing.expect(installed.recovered());
    try testing.expectEqualStrings(try std.fmt.allocPrint(fx.arena(), "{s}\nleft-sign-in\n", .{fx.legacy}), try fx.get(fx.shared, marker_name));
    try fx.absent(fx.shared, "auth.json");
    try fx.absent(fx.shared, "oauth");
    try fx.absent(fx.shared, ".env");
    const inputs: StartupInputs = .{ .exe_path = exe, .home = home, .state_root = fx.shared };
    const start = atStartup(fx.arena(), testing.io, inputs) orelse return error.TestExpectedRecovery;
    try testing.expect(!start.recovered());
    try testing.expectEqualStrings(try std.fmt.allocPrint(fx.arena(), "the earlier sign-in and keys stay in {s} (auth.json, oauth, .env): sign in again, or copy them into {s} if you need them", .{ fx.legacy, fx.shared }), try fx.line(&start));
    try testing.expectEqualStrings(try std.fmt.allocPrint(fx.arena(), "{s}\n", .{fx.legacy}), try fx.get(fx.shared, marker_name));
    try testing.expect(atStartup(fx.arena(), testing.io, inputs) == null);
    try testing.expect(atInstall(fx.arena(), testing.io, fx.legacy, fx.shared, .{}) == null);
    try fx.absent(fx.shared, "auth.json");
}

test "a start after signing in again names nothing left, and clears the pending notice" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.legacyData();
    const exe = try writeRecord(&fx, fx.shared);
    const home = std.fs.path.dirname(fx.shared).?;
    _ = atInstall(fx.arena(), testing.io, fx.legacy, fx.shared, .{}) orelse return error.TestExpectedRecovery;
    try fx.put(fx.shared, "auth.json", "new-auth");
    try fx.put(fx.shared, "oauth/metask.json", "new-oauth");
    try testing.expect(atStartup(fx.arena(), testing.io, .{ .exe_path = exe, .home = home, .state_root = fx.shared }) == null);
    try testing.expectEqualStrings(try std.fmt.allocPrint(fx.arena(), "{s}\n", .{fx.legacy}), try fx.get(fx.shared, marker_name));
    try testing.expectEqualStrings("new-auth", try fx.get(fx.shared, "auth.json"));
}

test "signing out marks an unchecked shared root and the sign-in and keys left in place are named" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.legacyData();
    try fx.put(fx.legacy, "keys/metask.json", "FAKE-not-a-real-key");
    try fx.put(fx.legacy, ".env", "FAKE_PROVIDER_API_KEY=FAKE-not-a-real-key\n");
    const home = std.fs.path.dirname(fx.shared).?;
    const own = try writeRecord(&fx, legacy_dir_name);
    atSignOut(fx.arena(), testing.io, .{ .exe_path = own, .home = home, .state_root = fx.legacy });
    try testing.expect(leftCredentials(fx.arena(), testing.io, .{ .exe_path = own, .home = home, .state_root = fx.legacy }) == null);
    try fx.absent(fx.shared, marker_name);
    const exe = try writeRecord(&fx, fx.shared);
    try Dir.cwd().createDirPath(testing.io, fx.shared);
    const inputs: StartupInputs = .{ .exe_path = exe, .home = home, .state_root = fx.shared };
    atSignOut(fx.arena(), testing.io, inputs);
    try testing.expectEqualStrings(try std.fmt.allocPrint(fx.arena(), "{s}\n", .{fx.legacy}), try fx.get(fx.shared, marker_name));
    const left = leftCredentials(fx.arena(), testing.io, inputs) orelse return error.TestExpectedLeftCredentials;
    try testing.expectEqualStrings(fx.legacy, left.legacy);
    try testing.expectEqualStrings("auth.json, oauth, keys, .env", try std.mem.join(fx.arena(), ", ", left.names));
    try testing.expect(atStartup(fx.arena(), testing.io, inputs) == null);
    try fx.absent(fx.shared, "config.json");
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

test "a legacy root whose entries cannot be read is a failure, not an empty root, and the next run recovers it" {
    if (is_windows) return error.SkipZigTest;
    if (std.c.geteuid() == 0) return error.SkipZigTest;
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.legacyData();
    const exe = try writeRecord(&fx, fx.shared);
    const home = std.fs.path.dirname(fx.shared).?;
    const legacy_z = try fx.arena().dupeZ(u8, fx.legacy);
    try testing.expectEqual(@as(c_int, 0), platform.fs.chmod(legacy_z.ptr, 0o600));
    defer _ = platform.fs.chmod(legacy_z.ptr, 0o700);
    const inputs: StartupInputs = .{ .exe_path = exe, .home = home, .state_root = fx.shared };
    const first = atStartup(fx.arena(), testing.io, inputs) orelse return error.TestExpectedRecovery;
    const failure = first.failure orelse return error.TestExpectedFailure;
    try testing.expectEqual(error.AccessDenied, failure.err);
    const text = try fx.line(&first);
    try testing.expect(std.mem.startsWith(u8, text, "could not recover your sign-in, settings and sessions from "));
    try fx.absent(fx.shared, marker_name);
    _ = platform.fs.chmod(legacy_z.ptr, 0o700);
    const second = atStartup(fx.arena(), testing.io, inputs) orelse return error.TestExpectedRecovery;
    try testing.expect(second.failure == null);
    try testing.expectEqualStrings("old-config", try fx.get(fx.shared, "config.json"));
    try fx.absent(fx.shared, "auth.json");
    _ = try fx.get(fx.shared, marker_name);
}

test "an entry of the shared root that cannot be looked at is a failure, never taken as present" {
    if (is_windows) return error.SkipZigTest;
    if (std.c.geteuid() == 0) return error.SkipZigTest;
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.legacyData();
    const exe = try writeRecord(&fx, fx.shared);
    const home = std.fs.path.dirname(fx.shared).?;
    try fx.put(fx.shared, "projects/p1/s9/transcript.jsonl", "s9");
    const projects_z = try fx.arena().dupeZ(u8, try std.fs.path.join(fx.arena(), &.{ fx.shared, "projects" }));
    try testing.expectEqual(@as(c_int, 0), platform.fs.chmod(projects_z.ptr, 0o600));
    defer _ = platform.fs.chmod(projects_z.ptr, 0o700);
    const inputs: StartupInputs = .{ .exe_path = exe, .home = home, .state_root = fx.shared };
    const first = atStartup(fx.arena(), testing.io, inputs) orelse return error.TestExpectedRecovery;
    const failure = first.failure orelse return error.TestExpectedFailure;
    try testing.expectEqual(error.AccessDenied, failure.err);
    try fx.absent(fx.shared, marker_name);
    _ = platform.fs.chmod(projects_z.ptr, 0o700);
    const second = atStartup(fx.arena(), testing.io, inputs) orelse return error.TestExpectedRecovery;
    try testing.expect(second.failure == null);
    try testing.expectEqualStrings("s2", try fx.get(fx.shared, "projects/p1/s2/transcript.jsonl"));
    try testing.expectEqualStrings("s3", try fx.get(fx.shared, "projects/p2/s3/transcript.jsonl"));
    try testing.expectEqualStrings("s9", try fx.get(fx.shared, "projects/p1/s9/transcript.jsonl"));
}

fn racerTakesTheName(to: []const u8) void {
    const name = std.fs.path.basename(to);
    if (std.mem.eql(u8, name, "config.json")) Dir.cwd().writeFile(testing.io, .{ .sub_path = to, .data = "racer" }) catch {};
    if (std.mem.eql(u8, name, "s2")) Dir.cwd().createDir(testing.io, to, .default_dir) catch {};
}

test "a file or directory created at the name just before it is published is never replaced" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.legacyData();
    try fx.put(fx.shared, "projects/p1/s1/transcript.jsonl", "new-s1");
    const report = recover(fx.arena(), testing.io, fx.legacy, fx.shared, .{ .before_place = racerTakesTheName });
    try testing.expectEqualStrings("racer", try fx.get(fx.shared, "config.json"));
    try fx.absent(fx.shared, "projects/p1/s2/transcript.jsonl");
    for (report.copied.items) |rel| {
        try testing.expect(!std.mem.eql(u8, rel, "config.json"));
    }
    try testing.expectEqualStrings("old-history", try fx.get(fx.shared, "history"));
    try testing.expectEqualStrings("s3", try fx.get(fx.shared, "projects/p2/s3/transcript.jsonl"));
}

test "models.toml comes back when the shared root has none or only the bundled default, and an edited one is kept" {
    const bundled = "bundled-models";
    const Case = struct { legacy: []const u8 = "edited-models", shared: ?[]const u8, want: []const u8, recovered: bool };
    const cases = [_]Case{
        .{ .shared = null, .want = "edited-models", .recovered = true },
        .{ .shared = bundled, .want = "edited-models", .recovered = true },
        .{ .shared = "mine", .want = "mine", .recovered = false },
        .{ .legacy = bundled, .shared = bundled, .want = bundled, .recovered = false },
        .{ .legacy = bundled, .shared = null, .want = "", .recovered = false },
    };
    for (cases) |case| {
        var fx: Fixture = undefined;
        try fx.init();
        defer fx.deinit();
        try fx.put(fx.legacy, "auth.json", "old-auth");
        try fx.put(fx.legacy, "models.toml", case.legacy);
        if (case.shared) |text| try fx.put(fx.shared, "models.toml", text);
        const report = recover(fx.arena(), testing.io, fx.legacy, fx.shared, .{ .bundled_models = bundled });
        try testing.expect(report.failure == null);
        if (case.want.len == 0) try fx.absent(fx.shared, "models.toml") else try testing.expectEqualStrings(case.want, try fx.get(fx.shared, "models.toml"));
        var listed = false;
        for (report.copied.items) |rel| listed = listed or std.mem.eql(u8, rel, "models.toml");
        try testing.expectEqual(case.recovered, listed);
        try testing.expectEqualStrings(case.legacy, try fx.get(fx.legacy, "models.toml"));
    }
}

test "the fallback for a filesystem without a non-replacing rename never replaces either" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    var report: Report = .{ .legacy = fx.legacy, .shared = fx.shared };
    var copier: Copier = .{ .arena = fx.arena(), .io = testing.io, .report = &report, .staging_root = try std.fs.path.join(fx.arena(), &.{ fx.root, "staging" }), .shared = fx.shared, .earlier = &.{}, .options = .{} };
    try fx.put(fx.root, "staging/file", "staged");
    try fx.put(fx.root, "staging/tree/session/transcript.jsonl", "staged-tree");
    try fx.put(fx.shared, "taken", "kept");
    try Dir.cwd().createDirPath(testing.io, try std.fs.path.join(fx.arena(), &.{ fx.shared, "taken-dir" }));
    const staging = copier.staging_root;
    const at = struct {
        fn path(a: std.mem.Allocator, base: []const u8, name: []const u8) []const u8 {
            return std.fs.path.join(a, &.{ base, name }) catch unreachable;
        }
    };
    try testing.expect(!try copier.placeByParts(at.path(fx.arena(), staging, "file"), at.path(fx.arena(), fx.shared, "taken"), .file));
    try testing.expectEqualStrings("kept", try fx.get(fx.shared, "taken"));
    try fx.put(fx.root, "staging/file", "staged");
    try testing.expect(try copier.placeByParts(at.path(fx.arena(), staging, "file"), at.path(fx.arena(), fx.shared, "free"), .file));
    try testing.expectEqualStrings("staged", try fx.get(fx.shared, "free"));
    try fx.absent(fx.root, "staging/file");
    try testing.expect(!try copier.placeByParts(at.path(fx.arena(), staging, "tree"), at.path(fx.arena(), fx.shared, "taken-dir"), .directory));
    try fx.absent(fx.shared, "taken-dir/session");
    try fx.put(fx.root, "staging/tree/session/transcript.jsonl", "staged-tree");
    try testing.expect(try copier.placeByParts(at.path(fx.arena(), staging, "tree"), at.path(fx.arena(), fx.shared, "tree"), .directory));
    try testing.expectEqualStrings("staged-tree", try fx.get(fx.shared, "tree/session/transcript.jsonl"));
    try fx.absent(fx.root, "staging/tree");
}

fn userEditsAfterTheCheck(phase: ModelsPhase, path: []const u8) void {
    if (phase != .after_recheck) return;
    const dir = std.fs.path.dirname(path) orelse return;
    const models = std.fs.path.join(testing.allocator, &.{ dir, "models.toml" }) catch return;
    defer testing.allocator.free(models);
    if (!std.mem.endsWith(u8, dir, ".metacodes")) {
        const shared = std.fs.path.dirname(dir) orelse return;
        const target = std.fs.path.join(testing.allocator, &.{ shared, "models.toml" }) catch return;
        defer testing.allocator.free(target);
        Dir.cwd().writeFile(testing.io, .{ .sub_path = target, .data = "user-edit" }) catch {};
        return;
    }
    Dir.cwd().writeFile(testing.io, .{ .sub_path = models, .data = "user-edit" }) catch {};
}

fn secondReadFails(phase: ModelsPhase, path: []const u8) void {
    if (phase != .before_recheck) return;
    const path_z = testing.allocator.dupeZ(u8, path) catch return;
    defer testing.allocator.free(path_z);
    _ = platform.fs.chmod(path_z.ptr, 0);
}

test "an edit to models.toml made after the bundled check is never overwritten" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.put(fx.legacy, "auth.json", "old-auth");
    try fx.put(fx.legacy, "models.toml", "edited-models");
    try fx.put(fx.shared, "models.toml", "bundled-models");
    const report = recover(fx.arena(), testing.io, fx.legacy, fx.shared, .{ .bundled_models = "bundled-models", .models_hook = userEditsAfterTheCheck });
    try testing.expectEqualStrings("user-edit", try fx.get(fx.shared, "models.toml"));
    for (report.copied.items) |rel| try testing.expect(!std.mem.eql(u8, rel, "models.toml"));
}

test "a models.toml that cannot be read the second time is a failure, and the file stays where it was" {
    if (is_windows) return error.SkipZigTest;
    if (std.c.geteuid() == 0) return error.SkipZigTest;
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.put(fx.legacy, "auth.json", "old-auth");
    try fx.put(fx.legacy, "models.toml", "edited-models");
    try fx.put(fx.shared, "models.toml", "bundled-models");
    const models_z = try fx.arena().dupeZ(u8, try std.fs.path.join(fx.arena(), &.{ fx.shared, "models.toml" }));
    defer _ = platform.fs.chmod(models_z.ptr, 0o600);
    const report = recover(fx.arena(), testing.io, fx.legacy, fx.shared, .{ .bundled_models = "bundled-models", .models_hook = secondReadFails });
    const failure = report.failure orelse return error.TestExpectedFailure;
    try testing.expectEqual(error.AccessDenied, failure.err);
    try testing.expectEqualStrings("models.toml", failure.path);
    try testing.expectEqual(@as(c_int, 0), platform.fs.chmod(models_z.ptr, 0o600));
    try testing.expectEqualStrings("bundled-models", try fx.get(fx.shared, "models.toml"));
}

test "a marker that cannot be looked at is a failure naming it, and nothing is written" {
    if (is_windows) return error.SkipZigTest;
    if (std.c.geteuid() == 0) return error.SkipZigTest;
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.legacyData();
    const exe = try writeRecord(&fx, fx.shared);
    const home = std.fs.path.dirname(fx.shared).?;
    try Dir.cwd().createDirPath(testing.io, fx.shared);
    const shared_z = try fx.arena().dupeZ(u8, fx.shared);
    try testing.expectEqual(@as(c_int, 0), platform.fs.chmod(shared_z.ptr, 0o600));
    defer _ = platform.fs.chmod(shared_z.ptr, 0o700);
    const report = atStartup(fx.arena(), testing.io, .{ .exe_path = exe, .home = home, .state_root = fx.shared }) orelse return error.TestExpectedRecovery;
    const failure = report.failure orelse return error.TestExpectedFailure;
    try testing.expectEqual(error.AccessDenied, failure.err);
    try testing.expectEqualStrings(try std.fs.path.join(fx.arena(), &.{ fx.shared, marker_name }), failure.path);
    try testing.expect(!report.recovered());
    _ = platform.fs.chmod(shared_z.ptr, 0o700);
    try fx.absent(fx.shared, marker_name);
    try fx.absent(fx.shared, "auth.json");
}

fn foreignWriterAndConflict(to: []const u8) void {
    if (!std.mem.eql(u8, std.fs.path.basename(to), "a")) return;
    const dir = std.fs.path.dirname(to) orelse return;
    const foreign = std.fs.path.join(testing.allocator, &.{ dir, "foreign" }) catch return;
    defer testing.allocator.free(foreign);
    Dir.cwd().writeFile(testing.io, .{ .sub_path = foreign, .data = "theirs" }) catch {};
    Dir.cwd().writeFile(testing.io, .{ .sub_path = to, .data = "their-a" }) catch {};
}

test "the directory fallback keeps what another process writes into the new directory, and a clashing name stays theirs" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    var report: Report = .{ .legacy = fx.legacy, .shared = fx.shared };
    var copier: Copier = .{ .arena = fx.arena(), .io = testing.io, .report = &report, .staging_root = try std.fs.path.join(fx.arena(), &.{ fx.root, "staging" }), .shared = fx.shared, .earlier = &.{}, .options = .{ .before_place = foreignWriterAndConflict } };
    try fx.put(fx.root, "staging/tree/a", "ours-a");
    try fx.put(fx.root, "staging/tree/b", "ours-b");
    try Dir.cwd().createDirPath(testing.io, fx.shared);
    const staging = try std.fs.path.join(fx.arena(), &.{ copier.staging_root, "tree" });
    _ = copier.placeByParts(staging, try std.fs.path.join(fx.arena(), &.{ fx.shared, "tree" }), .directory) catch {};
    try testing.expectEqualStrings("theirs", try fx.get(fx.shared, "tree/foreign"));
    try testing.expectEqualStrings("their-a", try fx.get(fx.shared, "tree/a"));
    try testing.expectEqualStrings("ours-b", try fx.get(fx.shared, "tree/b"));
}

fn modelsMoveUnsupported(from: [*:0]const u8, to: [*:0]const u8) pfs.RenameNoReplaceError!void {
    if (std.mem.eql(u8, std.fs.path.basename(std.mem.span(from)), "models.toml")) return error.Unsupported;
    return pfs.renameNoReplace(from, to);
}

fn modelsFixture(fx: *Fixture, shared_models: ?[]const u8) !void {
    try fx.init();
    try fx.put(fx.legacy, "auth.json", "old-auth");
    try fx.put(fx.legacy, "models.toml", "edited-models");
    if (shared_models) |text| try fx.put(fx.shared, "models.toml", text);
}

fn expectModelsFailure(report: *const Report) !void {
    const failure = report.failure orelse return error.TestExpectedFailure;
    try testing.expectEqualStrings("models.toml", failure.path);
    for (report.copied.items) |rel| try testing.expect(!std.mem.eql(u8, rel, "models.toml"));
}

test "a filesystem that cannot move models.toml aside without replacing is a failure, and the bundled file stays" {
    var fx: Fixture = undefined;
    try modelsFixture(&fx, "bundled-models");
    defer fx.deinit();
    const report = recover(fx.arena(), testing.io, fx.legacy, fx.shared, .{ .bundled_models = "bundled-models", .rename_no_replace = modelsMoveUnsupported });
    try expectModelsFailure(&report);
    try testing.expectEqualStrings("bundled-models", try fx.get(fx.shared, "models.toml"));
}

fn bundledReappears(phase: ModelsPhase, path: []const u8) void {
    if (phase != .after_recheck) return;
    const shared = std.fs.path.dirname(std.fs.path.dirname(path) orelse return) orelse return;
    const target = std.fs.path.join(testing.allocator, &.{ shared, "models.toml" }) catch return;
    defer testing.allocator.free(target);
    Dir.cwd().writeFile(testing.io, .{ .sub_path = target, .data = "bundled-models" }) catch {};
}

test "a bundled models.toml written again while the edited one goes in is a failure, not a success" {
    var fx: Fixture = undefined;
    try modelsFixture(&fx, "bundled-models");
    defer fx.deinit();
    const report = recover(fx.arena(), testing.io, fx.legacy, fx.shared, .{ .bundled_models = "bundled-models", .models_hook = bundledReappears });
    try expectModelsFailure(&report);
    try testing.expectEqualStrings("bundled-models", try fx.get(fx.shared, "models.toml"));
    try testing.expectEqualStrings("edited-models", try fx.get(fx.legacy, "models.toml"));
}

fn bundledWrittenFirst(to: []const u8) void {
    if (!std.mem.eql(u8, std.fs.path.basename(to), "models.toml")) return;
    Dir.cwd().writeFile(testing.io, .{ .sub_path = to, .data = "bundled-models" }) catch {};
}

test "a bundled models.toml created just before the edited one is published is a failure, not a success" {
    var fx: Fixture = undefined;
    try modelsFixture(&fx, null);
    defer fx.deinit();
    const report = recover(fx.arena(), testing.io, fx.legacy, fx.shared, .{ .bundled_models = "bundled-models", .before_place = bundledWrittenFirst });
    try expectModelsFailure(&report);
    try testing.expectEqualStrings("bundled-models", try fx.get(fx.shared, "models.toml"));
}

fn userEditWrittenFirst(to: []const u8) void {
    if (!std.mem.eql(u8, std.fs.path.basename(to), "models.toml")) return;
    Dir.cwd().writeFile(testing.io, .{ .sub_path = to, .data = "user-edit" }) catch {};
}

test "an edited models.toml created just before the recovered one is published is kept, and that is not a failure" {
    var fx: Fixture = undefined;
    try modelsFixture(&fx, null);
    defer fx.deinit();
    const report = recover(fx.arena(), testing.io, fx.legacy, fx.shared, .{ .bundled_models = "bundled-models", .before_place = userEditWrittenFirst });
    try testing.expect(report.failure == null);
    try testing.expectEqualStrings("user-edit", try fx.get(fx.shared, "models.toml"));
}

var held_aside_buf: [std.fs.max_path_bytes]u8 = undefined;
var held_aside: []const u8 = "";

fn editAsideAndLockShared(phase: ModelsPhase, path: []const u8) void {
    if (phase != .before_recheck) return;
    @memcpy(held_aside_buf[0..path.len], path);
    held_aside = held_aside_buf[0..path.len];
    Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = "only-copy" }) catch {};
    const staging = std.fs.path.dirname(path) orelse return;
    const shared = std.fs.path.dirname(staging) orelse return;
    const shared_z = testing.allocator.dupeZ(u8, shared) catch return;
    defer testing.allocator.free(shared_z);
    _ = platform.fs.chmod(shared_z.ptr, 0o500);
}

test "an original models.toml held back in staging survives the next recovery" {
    if (is_windows) return error.SkipZigTest;
    if (std.c.geteuid() == 0) return error.SkipZigTest;
    var fx: Fixture = undefined;
    try modelsFixture(&fx, "bundled-models");
    defer fx.deinit();
    const shared_z = try fx.arena().dupeZ(u8, fx.shared);
    defer _ = platform.fs.chmod(shared_z.ptr, 0o700);
    const first = recover(fx.arena(), testing.io, fx.legacy, fx.shared, .{ .bundled_models = "bundled-models", .models_hook = editAsideAndLockShared });
    try testing.expect(first.failure != null);
    const aside = try fx.arena().dupe(u8, held_aside);
    _ = platform.fs.chmod(shared_z.ptr, 0o700);
    try testing.expectEqualStrings("only-copy", try Dir.cwd().readFileAlloc(testing.io, aside, fx.arena(), .limited(64)));
    _ = recover(fx.arena(), testing.io, fx.legacy, fx.shared, .{ .bundled_models = "bundled-models" });
    try testing.expectEqualStrings("only-copy", try Dir.cwd().readFileAlloc(testing.io, aside, fx.arena(), .limited(64)));
}

fn userEditsTheMovedCopy(phase: ModelsPhase, path: []const u8) void {
    if (phase != .before_recheck) return;
    Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = "user-edit" }) catch {};
}

test "a models.toml edited while it is moved aside goes back where it was, and that is not a failure" {
    var fx: Fixture = undefined;
    try modelsFixture(&fx, "bundled-models");
    defer fx.deinit();
    const report = recover(fx.arena(), testing.io, fx.legacy, fx.shared, .{ .bundled_models = "bundled-models", .models_hook = userEditsTheMovedCopy });
    try testing.expect(report.failure == null);
    try testing.expectEqualStrings("user-edit", try fx.get(fx.shared, "models.toml"));
    for (report.copied.items) |rel| try testing.expect(!std.mem.eql(u8, rel, "models.toml"));
}

fn userEditsTheMovedCopyAndTheNameIsTaken(phase: ModelsPhase, path: []const u8) void {
    if (phase != .before_recheck) return;
    Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = "user-edit" }) catch {};
    const shared = std.fs.path.dirname(std.fs.path.dirname(path) orelse return) orelse return;
    const target = std.fs.path.join(testing.allocator, &.{ shared, "models.toml" }) catch return;
    defer testing.allocator.free(target);
    Dir.cwd().writeFile(testing.io, .{ .sub_path = target, .data = "newer" }) catch {};
}

test "a moved-aside models.toml that cannot go back keeps its own name beside it, as a failure" {
    var fx: Fixture = undefined;
    try modelsFixture(&fx, "bundled-models");
    defer fx.deinit();
    const report = recover(fx.arena(), testing.io, fx.legacy, fx.shared, .{ .bundled_models = "bundled-models", .models_hook = userEditsTheMovedCopyAndTheNameIsTaken });
    const failure = report.failure orelse return error.TestExpectedFailure;
    try testing.expect(std.mem.startsWith(u8, std.fs.path.basename(failure.path), "models.toml.kept-"));
    try testing.expectEqualStrings("user-edit", try Dir.cwd().readFileAlloc(testing.io, failure.path, fx.arena(), .limited(64)));
    try testing.expectEqualStrings("newer", try fx.get(fx.shared, "models.toml"));
}

test "a models.toml that cannot be read on either side is a failure and nothing is replaced" {
    if (is_windows) return error.SkipZigTest;
    if (std.c.geteuid() == 0) return error.SkipZigTest;
    for ([_]bool{ true, false }) |legacy_side| {
        var fx: Fixture = undefined;
        try modelsFixture(&fx, "bundled-models");
        defer fx.deinit();
        const unreadable = try fx.arena().dupeZ(u8, try std.fs.path.join(fx.arena(), &.{ if (legacy_side) fx.legacy else fx.shared, "models.toml" }));
        try testing.expectEqual(@as(c_int, 0), platform.fs.chmod(unreadable.ptr, 0));
        defer _ = platform.fs.chmod(unreadable.ptr, 0o600);
        const report = recover(fx.arena(), testing.io, fx.legacy, fx.shared, .{ .bundled_models = "bundled-models" });
        try expectModelsFailure(&report);
        try testing.expectEqual(error.AccessDenied, report.failure.?.err);
        _ = platform.fs.chmod(unreadable.ptr, 0o600);
        try testing.expectEqualStrings("bundled-models", try fx.get(fx.shared, "models.toml"));
    }
}

test "a recovery notice naming a non-ASCII path reaches the interface's UTF-8 read unchanged" {
    const a = std.testing.allocator;
    defer platform.paths.setEnvUtf8(notice_env, null) catch {};
    const text = if (is_windows)
        "recovered your sign-in from C:\\Users\\张三\\metacodes\\state (left in place)"
    else
        "recovered your sign-in from /home/张三/metacodes/state (left in place)";
    handOverNotice(text);
    const got = (try platform.paths.envOwned(a, notice_env)).?;
    defer a.free(got);
    try std.testing.expectEqualStrings(text, got);
    const long = "x" ** (platform.paths.ENV_VALUE_MAX + 1);
    handOverNotice(long);
    const kept = (try platform.paths.envOwned(a, notice_env)).?;
    defer a.free(kept);
    try std.testing.expectEqualStrings(long, kept);
}

test "older stock models.toml revisions in known_bundled_models are treated as unmodified defaults" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    const old_stock = "[models]\n\"v1\" = 128000\n";
    const cur_stock = "[models]\n\"v3\" = 200000\n";
    const known = [_][]const u8{ old_stock, cur_stock };
    try fx.put(fx.legacy, "auth.json", "a");
    try fx.put(fx.legacy, "models.toml", "# user edited\n");
    try fx.put(fx.shared, "models.toml", old_stock);

    const report = recover(fx.arena(), testing.io, fx.legacy, fx.shared, .{
        .bundled_models = cur_stock,
        .known_bundled_models = &known,
    });
    try testing.expect(report.failure == null);
    try testing.expectEqualStrings("# user edited\n", try fx.get(fx.shared, "models.toml"));
}
