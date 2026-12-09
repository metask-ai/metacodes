const std = @import("std");
const wire = @import("metask_agentcore_types");
const auth = @import("auth.zig");
const provider = @import("provider.zig");
const host_path = @import("host_path.zig");
const kg_client = @import("metacodes-coding").kg.client;
const kg_startup = @import("metacodes-coding").kg.startup;
const kg_inject = @import("metacodes-coding").kg.inject;
const plan_view = @import("metacodes-coding").kg.plan_view;
const autosync = @import("metacodes-coding").kg.autosync;
const memdir = @import("metacodes-guard").core.memory.memdir;
const find_repo_root = @import("metacodes-base").util.path.findRepoRoot;

const allocator = std.heap.c_allocator;
const Failure = auth.Failure;
const Error = auth.Error;
const Writer = auth.Writer;
const KgClient = kg_client.KgClient;

const StatusRequest = struct {
    cwd: []const u8,
};

const PlanRequest = struct {
    cwd: []const u8,
    root_id: ?u64 = null,
};

const Project = struct {
    root: []const u8,
    anchor: []const u8,
    opened: kg_startup.Opened,
    domain: []const u8,
    projects_dir: []const u8,

    fn deinit(self: *Project) void {
        self.opened.deinit(allocator);
    }
};

pub fn status(request_json: []const u8, failure: *Failure) Error![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var request = try provider.parse(StatusRequest, arena, request_json, failure);
    request.cwd = try host_path.fromJson(arena, failure, "cwd", request.cwd);
    var project = try open(arena, request.cwd, failure);
    defer project.deinit();
    _ = project.opened.client.retryReadyNow();
    var out = Writer.init();
    defer out.deinit();
    writeStatus(&out, &project) catch return auth.outOfMemory(failure);
    return out.finish() catch auth.outOfMemory(failure);
}

pub fn planView(request_json: []const u8, failure: *Failure) Error![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var request = try provider.parse(PlanRequest, arena, request_json, failure);
    request.cwd = try host_path.fromJson(arena, failure, "cwd", request.cwd);
    var project = try open(arena, request.cwd, failure);
    defer project.deinit();
    const root_id = request.root_id orelse kg_inject.readIdPointer(arena, project.projects_dir, "kg_root") orelse
        return provider.reject(failure, wire.STATUS_INVALID_STATE, "this project has no plan in the knowledge graph", "no_plan", &.{.{ .key = "domain", .value = project.domain }});
    try requireReady(&project, failure);
    const markdown = plan_view.render(arena, &project.opened.client, root_id) catch |err| return switch (err) {
        error.OutOfMemory => auth.outOfMemory(failure),
        else => provider.reject(failure, wire.STATUS_CORE_ERROR, "the plan cannot be read from the knowledge graph", "plan_unreadable", &.{ .{ .key = "domain", .value = project.domain }, .{ .key = "cause", .value = @errorName(err) } }),
    };
    var out = Writer.init();
    defer out.deinit();
    writePlan(&out, root_id, markdown) catch return auth.outOfMemory(failure);
    return out.finish() catch auth.outOfMemory(failure);
}

pub fn sync(request_json: []const u8, failure: *Failure) Error![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var request = try provider.parse(StatusRequest, arena, request_json, failure);
    request.cwd = try host_path.fromJson(arena, failure, "cwd", request.cwd);
    var project = try open(arena, request.cwd, failure);
    defer project.deinit();
    if (!memdir.isEnabled()) return provider.reject(failure, wire.STATUS_INVALID_STATE, "auto memory is turned off", "memory_disabled", &.{});
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const memory_dir = memdir.memdirPath(project.root, request.cwd, &buf);
    if (memory_dir.len == 0) return provider.reject(failure, wire.STATUS_INVALID_STATE, "auto memory is turned off", "memory_disabled", &.{});
    try requireReady(&project, failure);
    const stats = autosync.syncAll(arena, &project.opened.client, memory_dir);
    var out = Writer.init();
    defer out.deinit();
    writeSync(&out, memory_dir, stats) catch return auth.outOfMemory(failure);
    return out.finish() catch auth.outOfMemory(failure);
}

fn open(arena: std.mem.Allocator, cwd: []const u8, failure: *Failure) Error!Project {
    if (cwd.len == 0 or !std.fs.path.isAbsolute(cwd))
        return provider.invalid(failure, "invalid_cwd", &.{.{ .key = "cwd", .value = cwd }});
    const root = try auth.resolvedRoot(failure);
    const anchor = find_repo_root(arena, cwd) catch cwd;
    const opened = kg_startup.open(allocator, .{ .state_root = root, .anchor = anchor, .io = auth.processIo() }) catch |err| return switch (err) {
        error.OutOfMemory => auth.outOfMemory(failure),
        error.InvalidKgDomainOverride => provider.reject(failure, wire.STATUS_INVALID_STATE, "METACODES_KG_DOMAIN is not a short ASCII identifier", "invalid_domain_override", &.{}),
        else => provider.reject(failure, wire.STATUS_CORE_ERROR, "the knowledge graph client cannot be set up", "kg_setup_failed", &.{.{ .key = "cause", .value = @errorName(err) }}),
    };
    return .{ .root = root, .anchor = anchor, .opened = opened, .domain = opened.domain, .projects_dir = opened.projects_dir };
}

fn requireReady(project: *Project, failure: *Failure) Error!void {
    if (project.opened.client.retryReadyNow()) return;
    const kind = project.opened.client.degradedKind() orelse .unconfigured;
    return provider.reject(failure, wire.STATUS_INVALID_STATE, "the knowledge graph is not available", "kg_unavailable", &.{
        .{ .key = "kind", .value = @tagName(kind) },
        .{ .key = "message", .value = project.opened.client.degradedMessage() },
        .{ .key = "hint", .value = KgClient.hintFor(kind) },
    });
}

fn writeStatus(out: *Writer, project: *Project) !void {
    try out.raw("{\"domain\":");
    try out.string(project.domain);
    try out.raw(",\"project_root\":");
    try out.string(project.anchor);
    try out.raw(",\"transport\":");
    try out.string(project.opened.client.transportName());
    try out.raw(",\"ready\":");
    try out.boolean(project.opened.client.ready);
    try out.raw(",\"plan_root_id\":");
    try out.optionalNumber(kg_inject.readIdPointer(allocator, project.projects_dir, "kg_root"));
    try out.raw(",\"degraded\":");
    if (project.opened.client.ready) {
        try out.raw("null");
    } else {
        const kind = project.opened.client.degradedKind() orelse .unconfigured;
        try out.raw("{\"kind\":");
        try out.string(@tagName(kind));
        try out.raw(",\"message\":");
        try out.string(project.opened.client.degradedMessage());
        try out.raw(",\"hint\":");
        try out.string(KgClient.hintFor(kind));
        try out.raw("}");
    }
    try out.raw("}");
}

fn writePlan(out: *Writer, root_id: u64, markdown: []const u8) !void {
    try out.raw("{\"root_id\":");
    try out.number(root_id);
    try out.raw(",\"markdown\":");
    try out.string(markdown);
    try out.raw("}");
}

fn writeSync(out: *Writer, memory_dir: []const u8, stats: autosync.SyncStats) !void {
    try out.raw("{\"memory_dir\":");
    try out.string(memory_dir);
    try out.raw(",\"synced\":");
    try out.number(stats.synced);
    try out.raw(",\"failed\":");
    try out.number(stats.failed);
    try out.raw(",\"skipped\":");
    try out.number(stats.skipped);
    try out.raw("}");
}
