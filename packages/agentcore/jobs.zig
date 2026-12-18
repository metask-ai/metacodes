const std = @import("std");
const wire = @import("metask_agentcore_types");
const auth = @import("auth.zig");
const provider = @import("provider.zig");
const agent_session = @import("metacodes-session").core.agent_session;
const AgentSession = agent_session.AgentSession;
const job_registry = @import("metacodes-coding").core.job_registry;
const cron_registry = @import("metacodes-coding").core.cron_registry;
const pfs = @import("platform").fs;

const allocator = std.heap.c_allocator;
const Failure = auth.Failure;
const Error = auth.Error;
const Writer = auth.Writer;
const BackgroundView = job_registry.JobRegistry.BackgroundView;
const AgentSnapshot = @import("metacodes-coding").core.agent_job_registry.AgentJobRegistry.JobSnapshot;

const DEFAULT_OUTPUT_BYTES: usize = 16 * 1024;
const MAX_OUTPUT_BYTES: usize = 1024 * 1024;

pub const Kind = enum { shell, scheduled, agent };

const ListRequest = struct {
    if_changed_from: ?u64 = null,
};

const JobRequest = struct {
    kind: Kind,
    id: []const u8,
    max_output_bytes: ?usize = null,
};

pub fn list(session: *AgentSession, teamwork: *@import("teamwork_session.zig").State, request_json: []const u8, failure: *Failure) Error![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const request = try provider.parse(ListRequest, arena, request_json, failure);

    const shell = session.backgroundJobs(arena) catch return auth.outOfMemory(failure);
    const agents = session.agentJobs(arena) catch return auth.outOfMemory(failure);
    const scheduled: ?[]cron_registry.JobView = session.cronJobs(arena) catch |err| switch (err) {
        error.OutOfMemory => return auth.outOfMemory(failure),
        error.SessionBusy => null,
        error.InvalidSessionState => return auth.refuse(failure, wire.STATUS_INVALID_STATE, "the session can no longer be used"),
    };

    var body = Writer.init();
    defer body.deinit();
    writeJobs(&body, shell, scheduled, agents) catch return auth.outOfMemory(failure);
    body.raw(",\"teamwork\":") catch return auth.outOfMemory(failure);
    teamwork.writeActivity(&body) catch return auth.outOfMemory(failure);
    const jobs_json = body.buf.written();
    const revision = std.hash.Wyhash.hash(0, jobs_json) >> 11;

    var out = Writer.init();
    defer out.deinit();
    writeList(&out, revision, if (request.if_changed_from == revision) null else jobs_json) catch return auth.outOfMemory(failure);
    return out.finish() catch auth.outOfMemory(failure);
}

pub fn describe(session: *AgentSession, request_json: []const u8, failure: *Failure) Error![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const request = try provider.parse(JobRequest, arena, request_json, failure);
    var out = Writer.init();
    defer out.deinit();
    switch (request.kind) {
        .shell => {
            const job = session.backgroundJob(request.id) orelse return notFound(failure, request);
            const max = request.max_output_bytes orelse DEFAULT_OUTPUT_BYTES;
            if (max > MAX_OUTPUT_BYTES) return provider.invalid(failure, "invalid_max_output_bytes", &.{});
            writeShellDetail(&out, arena, job, max) catch return auth.outOfMemory(failure);
        },
        .scheduled => {
            const view = try findScheduled(session, arena, request, failure);
            out.raw("{\"job\":") catch return auth.outOfMemory(failure);
            writeScheduled(&out, view) catch return auth.outOfMemory(failure);
            out.raw("}") catch return auth.outOfMemory(failure);
        },
        .agent => {
            const job = try findAgent(session, arena, request, failure);
            const max = request.max_output_bytes orelse DEFAULT_OUTPUT_BYTES;
            if (max > MAX_OUTPUT_BYTES) return provider.invalid(failure, "invalid_max_output_bytes", &.{});
            const output = session.agentJobOutput(arena, request.id) catch return auth.outOfMemory(failure);
            writeAgentDetail(&out, job, output, max) catch return auth.outOfMemory(failure);
        },
    }
    return out.finish() catch auth.outOfMemory(failure);
}

pub fn cancel(session: *AgentSession, request_json: []const u8, failure: *Failure) Error![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const request = try provider.parse(JobRequest, arena, request_json, failure);
    var out = Writer.init();
    defer out.deinit();
    switch (request.kind) {
        .shell => {
            const before = session.backgroundJob(request.id) orelse return notFound(failure, request);
            if (before.status != .running) return finished(failure, request, @tagName(before.status));
            const after = session.stopBackgroundJob(request.id) catch return notFound(failure, request);
            out.raw("{\"job\":") catch return auth.outOfMemory(failure);
            writeShell(&out, after) catch return auth.outOfMemory(failure);
            out.raw("}") catch return auth.outOfMemory(failure);
        },
        .scheduled => {
            const view = try findScheduled(session, arena, request, failure);
            out.raw("{\"job\":") catch return auth.outOfMemory(failure);
            writeScheduled(&out, view) catch return auth.outOfMemory(failure);
            out.raw("}") catch return auth.outOfMemory(failure);
            const encoded = out.finish() catch return auth.outOfMemory(failure);
            errdefer allocator.free(encoded);
            const removed = session.cancelCronJob(view.id) catch |err| return cronFailed(failure, err);
            if (!removed) return notFound(failure, request);
            return encoded;
        },
        .agent => {
            const before = try findAgent(session, arena, request, failure);
            if (before.status != .running) return finished(failure, request, @tagName(before.status));
            session.stopAgentJob(request.id) catch return notFound(failure, request);
            const after = try findAgent(session, arena, request, failure);
            out.raw("{\"job\":") catch return auth.outOfMemory(failure);
            writeAgent(&out, after) catch return auth.outOfMemory(failure);
            out.raw("}") catch return auth.outOfMemory(failure);
        },
    }
    return out.finish() catch auth.outOfMemory(failure);
}

const DEFAULT_DUE_PROMPTS: usize = 16;
const MAX_DUE_PROMPTS: usize = 256;

const TakeDueRequest = struct {
    limit: ?usize = null,
};

pub fn takeDue(session: *AgentSession, request_json: []const u8, failure: *Failure) Error![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const request = try provider.parse(TakeDueRequest, arena, request_json, failure);
    const limit = request.limit orelse DEFAULT_DUE_PROMPTS;
    if (limit == 0 or limit > MAX_DUE_PROMPTS) return provider.invalid(failure, "invalid_limit", &.{});
    const Prepared = struct {
        encoded: ?[]u8 = null,

        fn prepare(raw: *anyopaque, prompts: []const []const u8) error{OutOfMemory}!void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            var out = Writer.init();
            defer out.deinit();
            writeDue(&out, prompts) catch return error.OutOfMemory;
            self.encoded = out.finish() catch return error.OutOfMemory;
        }
    };
    var prepared = Prepared{};
    _ = session.takeDueCronPromptsPrepared(arena, limit, .{ .ctx = &prepared, .prepare_fn = Prepared.prepare }) catch |err| return cronFailed(failure, err);
    return prepared.encoded.?;
}

fn writeDue(out: *Writer, prompts: []const []const u8) !void {
    try out.raw("{\"prompts\":[");
    for (prompts, 0..) |prompt, index| {
        if (index > 0) try out.raw(",");
        try out.string(prompt);
    }
    try out.raw("]}");
}

fn findScheduled(session: *AgentSession, arena: std.mem.Allocator, request: JobRequest, failure: *Failure) Error!cron_registry.JobView {
    const id = cron_registry.JobId.parse(request.id) catch return notFound(failure, request);
    const views = session.cronJobs(arena) catch |err| return cronFailed(failure, err);
    for (views) |view| if (view.id.eql(id)) return view;
    return notFound(failure, request);
}

fn findAgent(session: *AgentSession, arena: std.mem.Allocator, request: JobRequest, failure: *Failure) Error!AgentSnapshot {
    const jobs = session.agentJobs(arena) catch return auth.outOfMemory(failure);
    for (jobs) |job| if (std.mem.eql(u8, job.id, request.id)) return job;
    return notFound(failure, request);
}

fn cronFailed(failure: *Failure, err: agent_session.CronAccessError) Error {
    return switch (err) {
        error.OutOfMemory => auth.outOfMemory(failure),
        error.SessionBusy => auth.refuse(failure, wire.STATUS_BUSY, "scheduled jobs can be read and cancelled only while the session is idle"),
        error.InvalidSessionState => auth.refuse(failure, wire.STATUS_INVALID_STATE, "the session can no longer be used"),
    };
}

fn notFound(failure: *Failure, request: JobRequest) Error {
    return provider.reject(failure, wire.STATUS_INVALID_ARGUMENT, "no such job in this session", "job_not_found", &.{
        .{ .key = "kind", .value = @tagName(request.kind) },
        .{ .key = "id", .value = request.id },
    });
}

fn finished(failure: *Failure, request: JobRequest, status: []const u8) Error {
    return provider.reject(failure, wire.STATUS_INVALID_STATE, "the job has already ended", "job_finished", &.{
        .{ .key = "kind", .value = @tagName(request.kind) },
        .{ .key = "id", .value = request.id },
        .{ .key = "status", .value = status },
    });
}

fn writeList(out: *Writer, revision: u64, jobs_json: ?[]const u8) !void {
    try out.raw("{\"revision\":");
    try out.number(revision);
    try out.raw(",\"changed\":");
    try out.boolean(jobs_json != null);
    if (jobs_json) |json| {
        try out.raw(",");
        try out.raw(json);
    }
    try out.raw("}");
}

fn writeJobs(out: *Writer, shell: []const BackgroundView, scheduled: ?[]const cron_registry.JobView, agents: []const AgentSnapshot) !void {
    try out.raw("\"shell\":[");
    for (shell, 0..) |job, index| {
        if (index > 0) try out.raw(",");
        try writeShell(out, job);
    }
    try out.raw("],\"scheduled\":");
    if (scheduled) |views| {
        try out.raw("[");
        for (views, 0..) |view, index| {
            if (index > 0) try out.raw(",");
            try writeScheduled(out, view);
        }
        try out.raw("]");
    } else try out.raw("null");
    try out.raw(",\"agent\":[");
    for (agents, 0..) |job, index| {
        if (index > 0) try out.raw(",");
        try writeAgent(out, job);
    }
    try out.raw("]");
}

fn writeAgent(out: *Writer, job: AgentSnapshot) !void {
    try out.raw("{\"kind\":\"agent\",\"id\":");
    try out.string(job.id);
    try out.raw(",\"status\":");
    try out.string(@tagName(job.status));
    try out.raw(",\"description\":");
    try out.string(job.desc);
    try out.raw(",\"agent_type\":");
    try out.string(job.agent_type);
    try out.raw(",\"foreground\":");
    try out.boolean(job.foreground);
    try out.raw(",\"turns\":");
    try out.number(job.turns);
    try out.raw(",\"tool_calls\":");
    try out.number(job.tool_calls);
    try out.raw(",\"tokens\":");
    try out.number(job.tokens);
    try out.raw(",\"started_ms\":");
    try out.number(job.started_ms);
    try out.raw(",\"current_tool\":");
    try out.string(job.current_tool);
    try out.raw(",\"current_tool_input\":");
    try out.string(job.current_tool_input);
    try out.raw("}");
}

fn writeAgentDetail(out: *Writer, job: AgentSnapshot, output: ?[]const u8, max: usize) !void {
    try out.raw("{\"job\":");
    try writeAgent(out, job);
    try out.raw(",\"output\":");
    if (output) |bytes| {
        const start = bytes.len -| max;
        try out.raw("{\"total_bytes\":");
        try out.number(bytes.len);
        try out.raw(",\"tail\":");
        try out.string(bytes[start..]);
        try out.raw("}");
    } else try out.raw("null");
    try out.raw("}");
}

fn writeShell(out: *Writer, job: BackgroundView) !void {
    try out.raw("{\"kind\":\"shell\",\"id\":");
    try out.string(&job.id);
    try out.raw(",\"monitor\":");
    try out.boolean(job.monitor);
    try out.raw(",\"status\":");
    try out.string(@tagName(job.status));
    try out.raw(",\"exit_code\":");
    try out.optionalNumber(job.exit_code);
    try out.raw(",\"started_ms\":");
    try out.number(job.started_ms);
    try out.raw(",\"ended_ms\":");
    try out.optionalNumber(job.ended_ms);
    try out.raw(",\"command\":");
    try out.string(job.command_preview);
    try out.raw("}");
}

fn writeScheduled(out: *Writer, view: cron_registry.JobView) !void {
    try out.raw("{\"kind\":\"scheduled\",\"id\":");
    try out.string(view.id.slice());
    try out.raw(",\"next_fire_unix\":");
    try out.number(view.next_fire_unix);
    try out.raw(",\"recurring\":");
    switch (view.schedule) {
        .once => try out.raw("null"),
        .recurring => |expression| try out.string(expression),
    }
    try out.raw(",\"dynamic_wakeup\":");
    try out.boolean(view.dynamic_wakeup);
    try out.raw("}");
}

fn writeShellDetail(out: *Writer, arena: std.mem.Allocator, job: BackgroundView, max: usize) !void {
    try out.raw("{\"job\":");
    try writeShell(out, job);
    try out.raw(",\"stdout\":");
    try writeTail(out, arena, job.stdout, max);
    try out.raw(",\"stderr\":");
    try writeTail(out, arena, job.stderr, max);
    try out.raw("}");
}

fn writeTail(out: *Writer, arena: std.mem.Allocator, source: ?pfs.FileRef, max: usize) !void {
    const spool = source orelse return out.raw("null");
    const tail = job_registry.readSpoolTailAt(arena, spool, max) catch return out.raw("null");
    try out.raw("{\"total_bytes\":");
    try out.number(tail.total);
    try out.raw(",\"tail\":");
    try out.string(tail.bytes);
    try out.raw("}");
}

test "the shell job detail reads its tail from the original spool after the spool directory is swapped" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var registry = try job_registry.JobRegistry.initIn(a, root);
    defer registry.deinit();
    const job = try registry.spawnBackground("printf 'ORIGINAL OUTPUT'", null);
    var attempts: usize = 0;
    while (attempts < 500) : (attempts += 1) {
        registry.reapExited();
        if ((registry.get(job.idSlice()) orelse return error.JobNotFound).status != .running) break;
        @import("metacodes-base").util.time.sleepMs(10);
    }
    const moved = try job_registry.testSwapSpoolDir(a, registry.base_dir, "DECOY FROM THE REPLACEMENT DIRECTORY");
    defer a.free(moved);
    const view = registry.backgroundJobForOwner(job.idSlice(), job.owner) orelse return error.JobNotFound;

    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    var out = Writer.init();
    defer out.deinit();
    try writeShellDetail(&out, arena_state.allocator(), view, 1024);
    const detail = out.buf.written();
    try std.testing.expect(std.mem.indexOf(u8, detail, "\"tail\":\"ORIGINAL OUTPUT\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, detail, "DECOY") == null);
}
