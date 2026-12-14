const std = @import("std");
const kg = @import("metacodes-internal").kg;
const pfs = @import("metacodes-internal").platform.fs;
const Commands = @This();
const Allocator = std.mem.Allocator;

client: *kg.client.KgClient,
cwd: []const u8,
projects_dir: []const u8,
memory_dir: []const u8,

pub const Access = union(enum) {
    starting,
    unconfigured: []const u8,
    unavailable: struct { kind: []const u8, message: []const u8, hint: []const u8 },
    ready: Commands,
};

pub fn open(client: ?*kg.client.KgClient, cwd: []const u8, projects_dir: []const u8, memory_dir: []const u8) Access {
    const graph = client orelse return .{ .unconfigured = kg.client.KgClient.hintFor(.unconfigured) };
    if (!graph.retryReadyNow()) return .{ .unavailable = .{
        .kind = @tagName(graph.degradedKind() orelse .unconfigured),
        .message = graph.degradedMessage(),
        .hint = graph.degradedHint(),
    } };
    return .{ .ready = .{ .client = graph, .cwd = cwd, .projects_dir = projects_dir, .memory_dir = memory_dir } };
}

pub fn detail(self: Commands) []const u8 {
    return self.client.detail();
}

pub const Status = struct {
    store: []const u8,
    domain: []const u8,
    autosync_ok: u32,
    autosync_fail: u32,
    autosync_last_err: ?[]const u8,
};

pub fn status(self: Commands) Status {
    return .{
        .store = self.client.store.argvSlot(),
        .domain = self.client.domain,
        .autosync_ok = self.client.autosync_ok,
        .autosync_fail = self.client.autosync_fail,
        .autosync_last_err = self.client.autosync_last_err,
    };
}

pub const Roots = union(enum) {
    none,
    tasks: u64,
    legacy: struct { plan: ?u64, inbox: ?u64 },
};

pub fn roots(self: Commands, allocator: Allocator) Roots {
    if (self.projects_dir.len == 0) return .none;
    if (kg.inject.readIdPointer(allocator, self.projects_dir, "kg_task_anchor")) |id| return .{ .tasks = id };
    return .{ .legacy = .{
        .plan = self.planRoot(allocator),
        .inbox = kg.inject.readIdPointer(allocator, self.projects_dir, "kg_inbox"),
    } };
}

pub fn planRoot(self: Commands, allocator: Allocator) ?u64 {
    if (self.projects_dir.len == 0) return null;
    return kg.inject.readIdPointer(allocator, self.projects_dir, "kg_root");
}

pub const Task = struct {
    id: u64,
    state: enum { failed, branch, ready, blocked, missing_dependencies },
    branch: bool,
    depth: usize,
    claimed_by: ?[]const u8,
    text: []const u8,
};

pub fn tasks(self: Commands, arena: Allocator, root: u64, limit: usize) ![]const Task {
    const rows = try self.client.frontier(root, limit);
    defer kg.startup.freeRows(self.client, rows);
    const result = try arena.alloc(Task, rows.len);
    for (rows, result) |row, *task| {
        task.* = .{
            .id = row.task_id,
            .state = if (row.status == .failed) .failed else if (row.role == .branch) .branch else switch (row.readiness) {
                .ready => .ready,
                .blocked => .blocked,
                .missing_dependencies => .missing_dependencies,
            },
            .branch = row.role == .branch,
            .depth = row.depth,
            .claimed_by = if (row.claimed_by) |name| try arena.dupe(u8, name) else null,
            .text = try arena.dupe(u8, row.text),
        };
    }
    return result;
}

pub const Memory = struct { node_id: u64, kind: []const u8, label: ?[]const u8, text: []const u8 };

pub const Sync = struct { synced: u32, failed: u32, skipped: u32 };

pub fn sync(self: Commands, allocator: Allocator) Sync {
    const stats = kg.autosync.syncAll(allocator, self.client, self.memory_dir);
    return .{ .synced = stats.synced, .failed = stats.failed, .skipped = stats.skipped };
}

pub fn memories(self: Commands, arena: Allocator, limit: usize) ![]const Memory {
    const hits = try self.client.listRecentMemories(limit);
    defer {
        for (hits) |*hit| hit.deinit(self.client.allocator);
        self.client.allocator.free(hits);
    }
    const result = try arena.alloc(Memory, hits.len);
    for (hits, result) |hit, *item| {
        const label = if (std.mem.eql(u8, hit.kind, "document")) self.client.nodeMemorySource(hit.node_id).label else null;
        defer if (label) |name| self.client.allocator.free(name);
        item.* = .{
            .node_id = hit.node_id,
            .kind = try arena.dupe(u8, hit.kind),
            .label = if (label) |name| try arena.dupe(u8, name) else null,
            .text = try arena.dupe(u8, hit.text),
        };
    }
    return result;
}

pub const Forget = union(enum) { deleted, source: []const u8, derived };

pub fn forget(self: Commands, arena: Allocator, id: u64, force: bool) !Forget {
    if (!force) {
        const source = self.client.nodeMemorySource(id);
        defer if (source.label) |label| self.client.allocator.free(label);
        if (source.md_derived) {
            const label = source.label orelse return .derived;
            if (self.memory_dir.len != 0) {
                const path = try std.fmt.allocPrintSentinel(arena, "{s}/{s}", .{ self.memory_dir, label }, 0);
                if (pfs.exists(path.ptr)) return .{ .source = path };
            }
        }
    }
    try self.client.forget(id);
    return .deleted;
}

pub fn orphanCount(self: Commands, apply: bool) !usize {
    const summary = try self.client.gcMdOrphans(apply);
    defer self.client.allocator.free(summary);
    const key: []const u8 = if (apply) "deleted=" else "candidates=";
    const pos = std.mem.indexOf(u8, summary, key) orelse return 0;
    const rest = summary[pos + key.len ..];
    const end = std.mem.indexOfAny(u8, rest, " \n\t") orelse rest.len;
    return std.fmt.parseInt(usize, rest[0..end], 10) catch 0;
}

pub fn projects(self: Commands, arena: Allocator) ![]const u8 {
    return self.client.listProjects(arena);
}

pub fn duplicateProjects(self: Commands, arena: Allocator) ?[]const u8 {
    return self.client.duplicateProjectHint(arena);
}

pub fn merge(self: Commands, arena: Allocator, from: u64, to: u64) ![]const u8 {
    const summary = try self.client.reparentContain(from, to);
    defer self.client.allocator.free(summary);
    return arena.dupe(u8, summary);
}

pub fn pending(self: Commands, arena: Allocator) []const u64 {
    return self.client.pendingRefTasks(arena);
}

pub const Relation = enum { acts_on, uses, produces, about };
pub const Classification = struct { relation: Relation, concept: u64, state: []const u8, text: []const u8 };

pub fn classifications(self: Commands, arena: Allocator, task: u64) ![]const Classification {
    const bytes = try self.client.neighborsJson(task, 200);
    defer self.client.allocator.free(bytes);
    const Edge = struct { rel: []const u8, dst: u64, props: struct { state: ?[]const u8 = null } = .{} };
    const doc = std.json.parseFromSliceLeaky(struct { edges: []const Edge }, arena, bytes, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch return error.InvalidNeighbors;
    var result: std.ArrayList(Classification) = .empty;
    for (doc.edges) |edge| {
        const relation = std.meta.stringToEnum(Relation, edge.rel) orelse continue;
        const text = self.client.fetchNodeText(edge.dst) catch null;
        defer if (text) |value| self.client.allocator.free(value);
        try result.append(arena, .{
            .relation = relation,
            .concept = edge.dst,
            .state = edge.props.state orelse "tentative",
            .text = if (text) |value| try arena.dupe(u8, value) else "",
        });
    }
    return result.items;
}

pub fn confirm(self: Commands, task: u64, relation: Relation, concept: u64) !void {
    try self.client.confirmClassification(task, @tagName(relation), concept);
}

pub fn correct(self: Commands, task: u64, relation: Relation, old: u64, name: []const u8) !void {
    try self.client.correctClassification(task, @tagName(relation), old, name);
}
