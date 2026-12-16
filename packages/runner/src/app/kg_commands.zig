const std = @import("std");
const kg = @import("metacodes-internal").kg;
const pfs = @import("metacodes-internal").platform.fs;
const App = @import("../app.zig").App;
const commands = @import("metacodes-base").app.kg_commands;
const Result = commands.Result;
const Commands = @This();
const Allocator = std.mem.Allocator;

client: *kg.client.KgClient,
cwd: []const u8,
projects_dir: []const u8,
memory_dir: []const u8,

pub fn bind(app: *App) commands.Session {
    return .{ .ctx = app, .run = run };
}

fn run(ctx: *anyopaque, arena: Allocator, rest: []const u8) Result {
    const app: *App = @ptrCast(@alignCast(ctx));
    if (!app.kgStartupSettled()) return .starting;
    app.joinKgStartup();
    const graph = if (app.kg) |*client| client else return .{ .unconfigured = kg.client.KgClient.hintFor(.unconfigured) };
    if (!graph.retryReadyNow()) return .{ .unavailable = .{
        .kind = @tagName(graph.degradedKind() orelse .unconfigured),
        .message = graph.degradedMessage(),
        .hint = graph.degradedHint(),
    } };
    const active: Commands = .{
        .client = graph,
        .cwd = app.kg_cwd,
        .projects_dir = app.kg_projects_dir,
        .memory_dir = app.memdir_abs,
    };
    return active.dispatch(arena, std.mem.trim(u8, rest, " \t"));
}

fn failed(self: Commands, operation: commands.Failure.Operation, cause: anyerror) Result {
    return .{ .failed = .{ .operation = operation, .cause = cause, .detail = self.client.detail() } };
}

fn dispatch(self: Commands, arena: Allocator, arg: []const u8) Result {
    if (arg.len == 0) return .{ .status = self.status(arena) };
    if (std.mem.eql(u8, arg, "mem")) return .{
        .memories = self.memories(arena, 15) catch |err| return self.failed(.memories, err),
    };
    if (std.mem.eql(u8, arg, "plan")) return .{
        .plan = if (self.planRoot(arena)) |root| .{ .cwd = self.cwd, .root = root } else null,
    };
    if (std.mem.eql(u8, arg, "sync")) {
        const stats = kg.autosync.syncAll(arena, self.client, self.memory_dir);
        return .{ .sync = .{ .synced = stats.synced, .failed = stats.failed, .skipped = stats.skipped } };
    }
    if (std.mem.eql(u8, arg, "projects")) return .{
        .projects = self.client.listProjects(arena) catch |err| return self.failed(.projects, err),
    };
    const apply = std.mem.eql(u8, arg, "gc!");
    if (apply or std.mem.eql(u8, arg, "gc")) {
        const count = self.orphanCount(apply) catch |err| return self.failed(.gc, err);
        return .{ .gc = .{ .applied = apply, .count = count } };
    }
    if (std.mem.startsWith(u8, arg, "merge ")) {
        var ids = std.mem.tokenizeAny(u8, arg["merge ".len..], " \t");
        const from = std.fmt.parseInt(u64, ids.next() orelse "", 10) catch 0;
        const to = std.fmt.parseInt(u64, ids.next() orelse "", 10) catch 0;
        if (from == 0 or to == 0) return .{ .usage = .merge };
        const summary = self.merge(arena, from, to) catch |err| return self.failed(.merge, err);
        return .{ .merged = .{ .from = from, .summary = summary } };
    }
    if (std.mem.startsWith(u8, arg, "forget ") or std.mem.startsWith(u8, arg, "forget! ")) {
        const force = std.mem.startsWith(u8, arg, "forget! ");
        const raw = if (force) arg["forget! ".len..] else arg["forget ".len..];
        const id = std.fmt.parseInt(u64, std.mem.trim(u8, raw, " \t"), 10) catch return .{ .usage = .forget };
        const outcome = self.forget(arena, id, force) catch |err| return self.failed(.forget, err);
        return .{ .forget = .{ .id = id, .outcome = outcome } };
    }
    if (std.mem.eql(u8, arg, "refs")) return .{ .pending = self.client.pendingRefTasks(arena) };
    if (std.mem.startsWith(u8, arg, "refs ")) {
        var raw = std.mem.trim(u8, arg["refs ".len..], " \t");
        if (std.mem.startsWith(u8, raw, "kg-")) raw = raw["kg-".len..];
        const task = std.fmt.parseInt(u64, raw, 10) catch return .{ .usage = .refs };
        const items = self.classifications(arena, task) catch |err| return self.failed(.refs, err);
        return .{ .refs = .{ .task = task, .items = items } };
    }
    if (std.mem.startsWith(u8, arg, "confirm ")) {
        var it = std.mem.tokenizeScalar(u8, arg["confirm ".len..], ' ');
        const ref = reference(&it) orelse return .{ .usage = .confirm };
        self.client.confirmClassification(ref.task, @tagName(ref.relation), ref.concept) catch |err| return self.failed(.confirm, err);
        return .{ .confirmed = ref };
    }
    if (std.mem.startsWith(u8, arg, "correct ")) {
        var it = std.mem.tokenizeScalar(u8, arg["correct ".len..], ' ');
        const ref = reference(&it) orelse return .{ .usage = .correct };
        const name = std.mem.trim(u8, it.rest(), " \t");
        if (name.len == 0) return .{ .usage = .correct };
        self.client.correctClassification(ref.task, @tagName(ref.relation), ref.concept, name) catch |err| return self.failed(.correct, err);
        return .{ .corrected = .{ .previous = ref, .name = name } };
    }
    return .{ .usage = .general };
}

fn reference(it: *std.mem.TokenIterator(u8, .scalar)) ?commands.Reference {
    return .{
        .task = std.fmt.parseInt(u64, it.next() orelse return null, 10) catch return null,
        .relation = std.meta.stringToEnum(commands.Relation, it.next() orelse return null) orelse return null,
        .concept = std.fmt.parseInt(u64, it.next() orelse return null, 10) catch return null,
    };
}

fn status(self: Commands, arena: Allocator) commands.Status {
    return .{
        .store = self.client.store.argvSlot(),
        .domain = self.client.domain,
        .autosync_ok = self.client.autosync_ok,
        .autosync_fail = self.client.autosync_fail,
        .autosync_last_err = self.client.autosync_last_err,
        .has_memory_dir = self.memory_dir.len > 0,
        .pending = self.client.pendingRefTasks(arena),
        .duplicates = self.client.duplicateProjectHint(arena),
        .roots = self.roots(arena),
    };
}

fn roots(self: Commands, arena: Allocator) commands.Status.Roots {
    if (self.projects_dir.len == 0) return .none;
    if (kg.inject.readIdPointer(arena, self.projects_dir, "kg_task_anchor")) |id|
        return .{ .tasks = self.frontier(arena, id) };
    const plan = self.planRoot(arena);
    const inbox = kg.inject.readIdPointer(arena, self.projects_dir, "kg_inbox");
    return .{ .legacy = .{
        .plan = if (plan) |id| self.frontier(arena, id) else null,
        .inbox = if (inbox) |id| self.frontier(arena, id) else null,
    } };
}

fn frontier(self: Commands, arena: Allocator, id: u64) commands.Frontier {
    return .{ .root = id, .tasks = self.tasks(arena, id, 30) catch &.{} };
}

fn planRoot(self: Commands, allocator: Allocator) ?u64 {
    if (self.projects_dir.len == 0) return null;
    return kg.inject.readIdPointer(allocator, self.projects_dir, "kg_root");
}

fn tasks(self: Commands, arena: Allocator, root: u64, limit: usize) ![]const commands.Task {
    const rows = try self.client.frontier(root, limit);
    defer kg.startup.freeRows(self.client, rows);
    const result = try arena.alloc(commands.Task, rows.len);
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

fn memories(self: Commands, arena: Allocator, limit: usize) ![]const commands.Memory {
    const hits = try self.client.listRecentMemories(limit);
    defer {
        for (hits) |*hit| hit.deinit(self.client.allocator);
        self.client.allocator.free(hits);
    }
    const result = try arena.alloc(commands.Memory, hits.len);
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

fn forget(self: Commands, arena: Allocator, id: u64, force: bool) !commands.Forget {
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

fn orphanCount(self: Commands, apply: bool) !usize {
    const summary = try self.client.gcMdOrphans(apply);
    defer self.client.allocator.free(summary);
    const key: []const u8 = if (apply) "deleted=" else "candidates=";
    const pos = std.mem.indexOf(u8, summary, key) orelse return 0;
    const rest = summary[pos + key.len ..];
    const end = std.mem.indexOfAny(u8, rest, " \n\t") orelse rest.len;
    return std.fmt.parseInt(usize, rest[0..end], 10) catch 0;
}

fn merge(self: Commands, arena: Allocator, from: u64, to: u64) ![]const u8 {
    const summary = try self.client.reparentContain(from, to);
    defer self.client.allocator.free(summary);
    return arena.dupe(u8, summary);
}

fn classifications(self: Commands, arena: Allocator, task: u64) ![]const commands.Classification {
    const bytes = try self.client.neighborsJson(task, 200);
    defer self.client.allocator.free(bytes);
    const Edge = struct { rel: []const u8, dst: u64, props: struct { state: ?[]const u8 = null } = .{} };
    const doc = std.json.parseFromSliceLeaky(struct { edges: []const Edge }, arena, bytes, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch return error.InvalidNeighbors;
    var result: std.ArrayList(commands.Classification) = .empty;
    for (doc.edges) |edge| {
        const relation = std.meta.stringToEnum(commands.Relation, edge.rel) orelse continue;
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
