const std = @import("std");
const wire = @import("metask_agentcore_types");
const auth = @import("auth.zig");
const provider = @import("provider.zig");
const command = @import("metacodes-teamwork").command;
pub const progress = @import("metacodes-teamwork").progress;
const Mutex = @import("platform").sync.Mutex;
const interview = @import("metacodes-teamwork").interview;
const types = @import("metacodes-teamwork").types;
const AgentSession = @import("metacodes-session").core.agent_session.AgentSession;

const allocator = std.heap.c_allocator;
const Failure = auth.Failure;
const Error = auth.Error;
const Writer = auth.Writer;

pub const ProgressQueue = struct {
    const Entry = struct { id: types.RunId, json: []u8 };
    const limit = 1024 * 1024;
    mutex: Mutex = .{},
    items: std.ArrayList(Entry) = .empty,
    bytes: usize = 0,
    failed: ?progress.ObservationSink.Error = null,

    pub fn append(self: *ProgressQueue, id: types.RunId, json: []u8) progress.ObservationSink.Error!void {
        _ = self.mutex.lock();
        defer _ = self.mutex.unlock();
        if (self.failed) |err| return err;
        errdefer |err| self.failed = err;
        if (json.len > limit - self.bytes) return error.ResourceLimit;
        try self.items.append(allocator, .{ .id = id, .json = json });
        self.bytes += json.len;
    }

    pub fn fail(self: *ProgressQueue, err: progress.ObservationSink.Error) void {
        _ = self.mutex.lock();
        defer _ = self.mutex.unlock();
        if (self.failed == null) self.failed = err;
    }

    pub fn take(self: *ProgressQueue) progress.ObservationSink.Error!std.ArrayList(Entry) {
        _ = self.mutex.lock();
        defer _ = self.mutex.unlock();
        if (self.failed) |err| return err;
        self.bytes = 0;
        const items = self.items;
        self.items = .empty;
        return items;
    }

    fn discardStart(self: *ProgressQueue, id: types.RunId) void {
        _ = self.mutex.lock();
        defer _ = self.mutex.unlock();
        for (self.items.items, 0..) |entry, i| {
            if (!std.mem.eql(u8, entry.id.slice(), id.slice())) continue;
            self.bytes -= entry.json.len;
            allocator.free(self.items.orderedRemove(i).json);
            return;
        }
    }

    pub fn release(items: *std.ArrayList(Entry)) void {
        for (items.items) |entry| allocator.free(entry.json);
        items.deinit(allocator);
    }
};

pub const Observers = struct {
    interview: progress.ObservationSink,
    background: progress.ObservationSink,
};

test "teamwork progress queue reports overflow and releases undelivered observations" {
    var queue = ProgressQueue{};
    defer ProgressQueue.release(&queue.items);
    const id = try types.RunId.parse("queue-test");
    const full = try allocator.alloc(u8, ProgressQueue.limit);
    queue.append(id, full) catch |err| {
        allocator.free(full);
        return err;
    };
    var extra = [_]u8{0};
    try std.testing.expectError(error.ResourceLimit, queue.append(id, &extra));
    try std.testing.expectError(error.ResourceLimit, queue.take());
}

pub const State = struct {
    host: ?Host = null,
    proposal: ?*command.Proposal = null,
    runs: std.ArrayList(*command.Background) = .empty,
    abort: types.AbortSignal = types.AbortSignal.init(),
    state_root: []const u8 = "",
    observers: ?Observers = null,
    pending: ProgressQueue = .{},
    observation_status: u32 = wire.STATUS_OK,

    pub fn deinit(self: *State) void {
        self.stopBackground();
        ProgressQueue.release(&self.pending.items);
    }

    pub fn stopBackground(self: *State) void {
        self.abort.abort(.user_ctrl_c);
        if (self.proposal) |proposal| proposal.deps.observer = null;
        self.discardProposal();
        for (self.runs.items) |run| run.stop();
        self.runs.deinit(allocator);
        self.runs = .empty;
        self.abort = types.AbortSignal.init();
    }

    fn checkObservation(self: *State, failure: *Failure) Error!void {
        if (self.observation_status != wire.STATUS_OK)
            return auth.refuse(failure, self.observation_status, "teamwork progress delivery failed");
    }

    pub fn holdsSession(self: *const State) bool {
        if (self.proposal != null) return true;
        for (self.runs.items) |run| {
            if (!run.finished()) return true;
        }
        return false;
    }

    fn discardProposal(self: *State) void {
        const proposal = self.proposal orelse return;
        self.proposal = null;
        proposal.destroy();
    }

    fn pendingProposal(self: *State, run_id: []const u8, failure: *Failure) Error!*command.Proposal {
        const proposal = self.proposal orelse
            return provider.reject(failure, wire.STATUS_INVALID_STATE, "no teamwork proposal is pending on this Session", "no_proposal", &.{});
        if (!std.mem.eql(u8, proposal.id.slice(), run_id))
            return provider.reject(failure, wire.STATUS_INVALID_ARGUMENT, "the pending teamwork proposal has another run id", "run_id_mismatch", &.{.{ .key = "run_id", .value = run_id }});
        return proposal;
    }

    fn keepRun(self: *State, run: *command.Background) error{OutOfMemory}!void {
        var index: usize = 0;
        while (index < self.runs.items.len) {
            if (self.runs.items[index].finished()) {
                self.runs.swapRemove(index).stop();
            } else index += 1;
        }
        try self.runs.append(allocator, run);
    }
};

const Host = struct {
    session: *AgentSession,
    state: *State,

    fn appHost(self: *Host) command.AppHost {
        return .{ .ctx = self, .vtable = &vtable };
    }

    const vtable: command.AppHost.VTable = .{
        .view = view,
        .publishMcpServers = publishMcpServers,
        .makeBackgroundProvider = makeBackgroundProvider,
        .rememberObservation = rememberObservation,
    };

    fn of(ctx: *anyopaque) *Host {
        return @ptrCast(@alignCast(ctx));
    }

    fn view(ctx: *anyopaque) command.AppHost.View {
        const self = of(ctx);
        const session = self.session;
        return .{
            .allocator = allocator,
            .active_model = session.model,
            .abort = &self.state.abort,
            .seat = .{
                .preview = session.runtime.preview,
                .provider = session.provider.provider(),
                .anthropic_client = session.provider.anthropicClient(),
                .tool_defs = session.tools.definitions,
                .permission_ctx = &session.permission_ctx,
                .host_sandbox = session.workspace.sandbox(),
                .home_dir = session.workspace.home,
                .state_root = self.state.state_root,
                .artifact_root = session.artifact_root,
                .session = session.session_id,
            },
        };
    }

    fn publishMcpServers(_: *anyopaque) anyerror!void {}

    fn makeBackgroundProvider(ctx: *anyopaque) anyerror!command.AppHost.OwnedProvider {
        return of(ctx).session.makeDetachedProvider();
    }

    fn rememberObservation(ctx: *anyopaque, text: []const u8, schema_type: []const u8) bool {
        const host = of(ctx);
        const kg = host.session.kg orelse return false;
        const abort = &host.state.abort;
        var client = kg.cloneForWorker(abort) orelse return false;
        defer client.deinit();
        client.setAbort(abort);
        client.ensureReady();
        _ = client.remember(.observation, text, schema_type, false) catch return false;
        return true;
    }
};

const PrepareRequest = struct {
    request: []const u8,
};

const RunRequest = struct {
    run_id: []const u8,
};

const Decision = enum { approve, reject };

const StartRequest = struct {
    run_id: []const u8,
    decision: Decision,
    text: ?[]const u8 = null,
};

pub fn prepare(session: *AgentSession, state: *State, request_json: []const u8, failure: *Failure) Error![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const request = try provider.parse(PrepareRequest, arena_state.allocator(), request_json, failure);
    if (std.mem.trim(u8, request.request, " \t\r\n").len == 0) return provider.invalid(failure, "empty_request", &.{});
    state.state_root = try auth.resolvedRoot(failure);
    state.discardProposal();
    try state.checkObservation(failure);
    if (state.host == null) state.host = .{ .session = session, .state = state };
    const observer = if (state.observers) |*observers| observers.interview.changes() else null;
    const proposal = command.Proposal.create(state.host.?.appHost(), session.workspace.root, request.request, observer) catch |err|
        return refused(failure, err);
    state.proposal = proposal;
    var out = Writer.init();
    defer out.deinit();
    writeProposal(&out, proposal) catch return auth.outOfMemory(failure);
    return out.finish() catch auth.outOfMemory(failure);
}

pub fn interviewProposal(state: *State, request_json: []const u8, failure: *Failure) Error![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const request = try provider.parse(RunRequest, arena_state.allocator(), request_json, failure);
    const proposal = try state.pendingProposal(request.run_id, failure);
    const drafted = proposal.runInterview(&state.abort) catch |err| {
        state.discardProposal();
        try state.checkObservation(failure);
        return refused(failure, err);
    };
    try state.checkObservation(failure);
    var out = Writer.init();
    defer out.deinit();
    writeDrafted(&out, proposal.id, drafted) catch return auth.outOfMemory(failure);
    if (drafted != .text) state.discardProposal();
    try state.checkObservation(failure);
    return out.finish() catch auth.outOfMemory(failure);
}

pub fn start(state: *State, request_json: []const u8, failure: *Failure) Error![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const request = try provider.parse(StartRequest, arena_state.allocator(), request_json, failure);
    const proposal = try state.pendingProposal(request.run_id, failure);
    const draft = proposal.draft orelse
        return provider.reject(failure, wire.STATUS_INVALID_STATE, "the teamwork proposal has not been interviewed", "not_interviewed", &.{});
    const id = proposal.id;
    proposal.settleInterview() catch |err| {
        state.discardProposal();
        try state.checkObservation(failure);
        return refused(failure, err);
    };
    try state.checkObservation(failure);
    const approved: interview.Approved = switch (request.decision) {
        .reject => {
            state.discardProposal();
            return respond(failure, id, "rejected");
        },
        .approve => if (request.text) |text| edited: {
            if (std.mem.trim(u8, text, " \t\r\n").len == 0) return provider.invalid(failure, "empty_text", &.{});
            break :edited .{ .text = text, .source = .user_edited };
        } else .{ .text = draft, .source = proposal.unchangedSource() },
    };
    state.runs.ensureUnusedCapacity(allocator, 1) catch return auth.outOfMemory(failure);
    if (proposal.cfg.candidates.len != 0) {
        if (state.host.?.session.kg) |kg| kg.prepareWorkerClients();
    }
    const sink = if (state.observers) |*observers| &observers.background else null;
    const job = proposal.startObserved(approved, sink) catch |err| {
        state.pending.discardStart(id);
        state.discardProposal();
        if (err == error.ResourceLimit) return auth.refuse(failure, wire.STATUS_RESOURCE_LIMIT, "teamwork progress queue is full");
        return refused(failure, err);
    };
    state.discardProposal();
    state.keepRun(job) catch {
        job.stop();
        return auth.outOfMemory(failure);
    };
    return respond(failure, id, "started");
}

fn respond(failure: *Failure, id: types.RunId, outcome: []const u8) Error![]u8 {
    var out = Writer.init();
    defer out.deinit();
    writeOutcome(&out, id, outcome) catch return auth.outOfMemory(failure);
    return out.finish() catch auth.outOfMemory(failure);
}

fn writeOutcome(out: *Writer, id: types.RunId, outcome: []const u8) !void {
    try out.raw("{\"run_id\":");
    try out.string(id.slice());
    try out.raw(",\"outcome\":");
    try out.string(outcome);
    try out.raw("}");
}

fn writeProposal(out: *Writer, proposal: *const command.Proposal) !void {
    try out.raw("{\"run_id\":");
    try out.string(proposal.id.slice());
    try out.raw(",\"request\":");
    try out.string(proposal.request);
    try out.raw(",\"skip_interview\":");
    try out.boolean(proposal.skip_interview);
    try out.raw(",\"terms\":");
    try out.string(proposal.terms);
    try out.raw("}");
}

fn writeDrafted(out: *Writer, id: types.RunId, drafted: command.Proposal.Drafted) !void {
    try out.raw("{\"run_id\":");
    try out.string(id.slice());
    try out.raw(",\"outcome\":");
    try out.string(switch (drafted) {
        .text => "drafted",
        .failed => "interview_failed",
        .budget_exhausted => "budget_exhausted",
        .aborted => "aborted",
    });
    try out.raw(",\"proposal\":");
    switch (drafted) {
        .text => |text| try out.string(text),
        else => try out.raw("null"),
    }
    try out.raw("}");
}

fn refused(failure: *Failure, err: anyerror) Error {
    return switch (err) {
        error.OutOfMemory => auth.outOfMemory(failure),
        error.PreviewDisabled => provider.reject(failure, wire.STATUS_INVALID_STATE, "the Runtime does not enable the teamwork preview", "preview_disabled", &.{}),
        error.UnsupportedPlatform, error.SandboxUnavailable => provider.reject(failure, wire.STATUS_INVALID_STATE, "teamwork cannot run on this host", "teamwork_unavailable", &.{.{ .key = "cause", .value = @errorName(err) }}),
        else => provider.reject(failure, wire.STATUS_INVALID_ARGUMENT, "the teamwork request was refused", "teamwork_refused", &.{.{ .key = "cause", .value = @errorName(err) }}),
    };
}
