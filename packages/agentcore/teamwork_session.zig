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
const PermissionContext = @FieldType(AgentSession, "permission_ctx");
const PermissionDecisionOverride = @import("metacodes-guard").permission_root.PermissionDecisionOverride;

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
    proposal: ?Pending = null,
    mutex: Mutex = .{},
    active_interview: ?*command.Background = null,
    interviewed: std.ArrayList(types.RunId) = .empty,
    observer_abort: types.AbortSignal = types.AbortSignal.init(),
    runs: std.ArrayList(Run) = .empty,

    abort: types.AbortSignal = types.AbortSignal.init(),
    state_root: []const u8 = "",
    observers: ?Observers = null,
    pending: ProgressQueue = .{},
    observation_status: u32 = wire.STATUS_OK,

    const Pending = struct { proposal: *command.Proposal, host: *Host };
    const Worker = struct { job: *command.Background, host: *Host };
    const Run = struct { id: types.RunId, worker: ?Worker };

    pub fn deinit(self: *State) void {
        self.stopBackground();
        self.interviewed.deinit(allocator);
        self.runs.deinit(allocator);
        ProgressQueue.release(&self.pending.items);
        self.* = .{};
    }

    pub fn stopBackground(self: *State) void {
        self.abort.abort(.user_ctrl_c);
        if (self.proposal) |pending| pending.proposal.deps.observer = null;
        self.discardProposal();
        for (self.runs.items) |*record| {
            const worker = record.worker orelse continue;
            worker.job.stopWorker();
            self.releaseFinished(record);
        }
        self.abort = types.AbortSignal.init();
    }

    fn checkObservation(self: *State, failure: *Failure) Error!void {
        if (self.observation_status != wire.STATUS_OK)
            return auth.refuse(failure, self.observation_status, "teamwork progress delivery failed");
    }

    pub fn holdsSession(self: *const State) bool {
        if (self.proposal != null) return true;
        for (self.runs.items) |record| {
            if (record.worker) |worker| if (!worker.job.finished()) return true;
        }
        return false;
    }

    pub fn hasRunningWorker(self: *State) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.runs.items) |record| {
            if (record.worker) |worker| if (!worker.job.finished()) return true;
        }
        return false;
    }

    fn discardProposal(self: *State) void {
        const pending = self.proposal orelse return;
        self.mutex.lock();
        self.proposal = null;
        self.mutex.unlock();
        pending.proposal.destroy();
        pending.host.destroy();
    }

    fn pendingProposal(self: *State, run_id: []const u8, failure: *Failure) Error!Pending {
        const pending = self.proposal orelse
            return provider.reject(failure, wire.STATUS_INVALID_STATE, "no teamwork proposal is pending on this Session", "no_proposal", &.{});
        if (!std.mem.eql(u8, pending.proposal.id.slice(), run_id))
            return provider.reject(failure, wire.STATUS_INVALID_ARGUMENT, "the pending teamwork proposal has another run id", "run_id_mismatch", &.{.{ .key = "run_id", .value = run_id }});
        return pending;
    }

    fn releaseFinished(self: *State, record: *Run) void {
        const worker = record.worker.?;
        std.debug.assert(worker.job.finished());
        self.mutex.lock();
        record.worker = null;
        self.mutex.unlock();
        worker.job.stop();
        worker.host.destroy();
    }

    fn reserveRun(self: *State) !void {
        for (self.runs.items) |*record| {
            if (record.worker) |worker| if (worker.job.finished()) self.releaseFinished(record);
        }
        self.mutex.lock();
        defer self.mutex.unlock();
        try self.runs.ensureUnusedCapacity(allocator, 1);
    }

    pub fn writeActivity(self: *State, out: *Writer) !void {
        self.mutex.lock();
        defer self.mutex.unlock();
        try out.raw("{\"pending_run_id\":");
        try out.optionalString(if (self.proposal) |pending| pending.proposal.id.slice() else null);
        try out.raw(",\"runs\":[");
        for (self.runs.items, 0..) |record, i| {
            if (i > 0) try out.raw(",");
            try out.raw("{\"run_id\":");
            try out.string(record.id.slice());
            try out.raw(",\"running\":");
            try out.boolean(if (record.worker) |worker| !worker.job.finished() else false);
            try out.raw("}");
        }
        try out.raw("]}");
    }

    fn runInterview(self: *State, proposal: *command.Proposal) !command.Proposal.Drafted {
        if (proposal.draft) |text| return .{ .text = text };
        const job = proposal.job.?;
        {
            self.mutex.lock();
            defer self.mutex.unlock();
            try self.interviewed.append(allocator, proposal.id);
            self.active_interview = job;
        }
        const result = proposal.runInterview(&self.observer_abort);
        self.mutex.lock();
        defer self.mutex.unlock();
        self.active_interview = null;
        if (job.interview_abort.isAborted()) return .aborted;
        return result;
    }

    fn cancelInterview(self: *State, id: types.RunId) u32 {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.active_interview) |active| if (active.id.eql(id)) {
            active.interview_abort.abort(.user_ctrl_c);
            return wire.STATUS_OK;
        };
        for (self.interviewed.items) |seen| {
            if (seen.eql(id)) return wire.STATUS_TOO_LATE;
        }
        return wire.STATUS_INVALID_STATE;
    }
};

pub const Host = struct {
    session: *AgentSession,
    state: *State,
    permission: PermissionContext,

    pub fn create(session: *AgentSession, state: *State, permission_override: ?PermissionDecisionOverride) error{OutOfMemory}!*Host {
        const self = try allocator.create(Host);
        var permission = session.permission_ctx.scopedDerive(null);
        permission.match_ctx = session.permissionMatchContext();
        permission.match_ctx.additional_dirs = &.{};
        permission.isolate_additional_dirs = true;
        permission.ui_requester = null;
        permission.no_interactive_prompt = true;
        permission.session_rules = null;
        if (permission_override) |override| permission.decision_override = override;
        self.* = .{ .session = session, .state = state, .permission = permission };
        return self;
    }

    pub fn destroy(self: *Host) void {
        allocator.destroy(self);
    }

    pub fn appHost(self: *Host) command.AppHost {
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
                .permission_ctx = &self.permission,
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

pub fn prepare(session: *AgentSession, state: *State, request_json: []const u8, permission_override: ?PermissionDecisionOverride, failure: *Failure) Error![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const request = try provider.parse(PrepareRequest, arena_state.allocator(), request_json, failure);
    if (std.mem.trim(u8, request.request, " \t\r\n").len == 0) return provider.invalid(failure, "empty_request", &.{});
    state.state_root = try auth.resolvedRoot(failure);
    state.discardProposal();
    try state.checkObservation(failure);
    const host = Host.create(session, state, permission_override) catch return auth.outOfMemory(failure);
    const observer = if (state.observers) |*observers| observers.interview.changes() else null;
    const proposal = command.Proposal.create(host.appHost(), session.workspace.root, request.request, observer) catch |err| {
        host.destroy();
        return refused(failure, err);
    };
    state.mutex.lock();
    state.proposal = .{ .proposal = proposal, .host = host };
    state.mutex.unlock();
    var out = Writer.init();
    defer out.deinit();
    writeProposal(&out, proposal) catch return auth.outOfMemory(failure);
    return out.finish() catch auth.outOfMemory(failure);
}

pub fn interviewProposal(state: *State, request_json: []const u8, failure: *Failure) Error![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const request = try provider.parse(RunRequest, arena_state.allocator(), request_json, failure);
    const proposal = (try state.pendingProposal(request.run_id, failure)).proposal;
    const drafted = state.runInterview(proposal) catch |err| {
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

pub fn abortInterview(state: *State, request_json: []const u8, failure: *Failure) Error![]u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const request = try provider.parse(RunRequest, arena.allocator(), request_json, failure);
    const id = types.RunId.parse(request.run_id) catch return provider.invalid(failure, "invalid_run_id", &.{});
    const result = allocator.dupe(u8, "{}") catch return auth.outOfMemory(failure);
    errdefer allocator.free(result);
    return switch (state.cancelInterview(id)) {
        wire.STATUS_OK => result,
        wire.STATUS_TOO_LATE => auth.refuse(failure, wire.STATUS_TOO_LATE, "the interview has returned"),
        else => auth.refuse(failure, wire.STATUS_INVALID_STATE, "the interview is not active"),
    };
}

pub fn start(state: *State, request_json: []const u8, failure: *Failure) Error![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const request = try provider.parse(StartRequest, arena_state.allocator(), request_json, failure);
    const pending = try state.pendingProposal(request.run_id, failure);
    const proposal = pending.proposal;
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
    state.reserveRun() catch return auth.outOfMemory(failure);
    if (proposal.cfg.candidates.len != 0) {
        if (pending.host.session.kg) |kg| kg.prepareWorkerClients();
    }
    const sink = if (state.observers) |*observers| &observers.background else null;
    const job = proposal.startObserved(approved, sink) catch |err| {
        state.pending.discardStart(id);
        state.discardProposal();
        if (err == error.ResourceLimit) return auth.refuse(failure, wire.STATUS_RESOURCE_LIMIT, "teamwork progress queue is full");
        return refused(failure, err);
    };
    state.mutex.lock();
    state.runs.appendAssumeCapacity(.{ .id = id, .worker = .{ .job = job, .host = pending.host } });
    state.proposal = null;
    state.mutex.unlock();
    proposal.destroy();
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

test "a teamwork seat decides with the Session's own permission override, not the one a Host Run installs and then frees" {
    const agent_session = @import("metacodes-session").core.agent_session;
    const permission = @import("metacodes-guard").permission_root;
    const seats = @import("metacodes-teamwork").drivers.metacodes;
    const Probe = struct {
        released: bool = false,
        calls: usize = 0,
        calls_after_release: usize = 0,

        fn decide(raw: *anyopaque, _: []const u8, _: []const u8, _: permission.ImportedPermissionDecision) ?permission.PermissionResult {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            if (self.released) self.calls_after_release += 1;
            return .allow;
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    const runtime = try agent_session.AgentRuntime.create(std.testing.allocator, .{ .builtin_tools = &.{"Read"} });
    defer runtime.destroy() catch unreachable;
    const session = try runtime.createSession(.{
        .provider_kind = .anthropic,
        .api_key = "test-key",
        .model = "test-model",
        .workspace = .{ .root = root, .shell = .unrestricted },
        .allowed_tools = &.{"Read"},
    });
    defer session.destroy() catch unreachable;
    var session_decider: Probe = .{};
    var run_decider: Probe = .{};
    const session_override: permission.PermissionDecisionOverride = .{ .ctx = &session_decider, .decideFn = Probe.decide };
    session.permission_ctx.decision_override = session_override;

    var state: State = .{};
    defer state.deinit();
    const host = try Host.create(session, &state, null);
    defer host.destroy();
    const app = host.appHost();

    session.permission_ctx.decision_override = .{ .ctx = &run_decider, .decideFn = Probe.decide };
    const view = app.view();
    const sandbox: @import("metacodes-guard").sandbox.config.SandboxSettings = .{};
    const seat = seats.seatPermission(view.seat.permission_ctx, root, root, &.{}, &sandbox);
    session.permission_ctx.decision_override = session_override;
    run_decider.released = true;

    _ = permission.checkPermission(&seat, "Read", "{\"file_path\":\"a.txt\"}");
    try std.testing.expectEqual(@as(usize, 0), run_decider.calls_after_release);
    try std.testing.expectEqual(@as(usize, 1), session_decider.calls);
    try std.testing.expect(view.seat.permission_ctx != &session.permission_ctx);
}

test "a teamwork Host keeps no Session directory set that set_additional_directories can free after prepare" {
    const agent_session = @import("metacodes-session").core.agent_session;
    const permission = @import("metacodes-guard").permission_root;
    const seats = @import("metacodes-teamwork").drivers.metacodes;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "first");
    try tmp.dir.createDirPath(std.testing.io, "second");
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    const runtime = try agent_session.AgentRuntime.create(std.testing.allocator, .{ .builtin_tools = &.{"Read"} });
    defer runtime.destroy() catch unreachable;
    const session = try runtime.createSession(.{
        .provider_kind = .anthropic,
        .api_key = "test-key",
        .model = "test-model",
        .workspace = .{ .root = root, .shell = .unrestricted },
        .allowed_tools = &.{"Read"},
    });
    defer session.destroy() catch unreachable;
    const first = try std.fs.path.join(std.testing.allocator, &.{ root, "first" });
    defer std.testing.allocator.free(first);
    const second = try std.fs.path.join(std.testing.allocator, &.{ root, "second" });
    defer std.testing.allocator.free(second);
    try session.setAdditionalDirectories(&.{first});
    try std.testing.expectEqual(@as(usize, 1), session.permission_ctx.match_ctx.additional_dirs.len);

    var state: State = .{};
    defer state.deinit();
    const host = try Host.create(session, &state, null);
    defer host.destroy();
    try session.setAdditionalDirectories(&.{second});

    const view = host.appHost().view();
    try std.testing.expectEqual(@as(usize, 0), view.seat.permission_ctx.match_ctx.additional_dirs.len);
    const seat_dirs = [_][]const u8{root};
    const sandbox: @import("metacodes-guard").sandbox.config.SandboxSettings = .{};
    const seat = seats.seatPermission(view.seat.permission_ctx, root, root, &seat_dirs, &sandbox);
    try std.testing.expectEqual(@as(usize, 1), seat.match_ctx.additional_dirs.len);
    try std.testing.expectEqualStrings(root, seat.match_ctx.additional_dirs[0]);
    _ = permission.checkPermission(&seat, "Read", "{\"file_path\":\"a.txt\"}");
}

test "issue #1622: teamwork Host strips interactive UI authority and installs the seat permission override" {
    const agent_session = @import("metacodes-session").core.agent_session;
    const permission = @import("metacodes-guard").permission_root;
    const Probe = struct {
        calls: usize = 0,
        last_cwd_len: usize = 0,

        fn decide(raw: *anyopaque, _: []const u8, _: []const u8, _: permission.ImportedPermissionDecision) ?permission.PermissionResult {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            if (permission.currentDecisionContext()) |dctx| self.last_cwd_len = dctx.match_ctx.cwd.len;
            return .allow;
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    const runtime = try agent_session.AgentRuntime.create(std.testing.allocator, .{ .builtin_tools = &.{"Read"} });
    defer runtime.destroy() catch unreachable;
    const session = try runtime.createSession(.{
        .provider_kind = .anthropic,
        .api_key = "test-key",
        .model = "test-model",
        .workspace = .{ .root = root, .shell = .unrestricted },
        .allowed_tools = &.{"Read"},
    });
    defer session.destroy() catch unreachable;
    var marker: u8 = 0;
    session.permission_ctx.ui_requester = .{
        .ctx = &marker,
        .requestFn = struct {
            fn request(
                _: *anyopaque,
                _: @import("metacodes-kernel").session_id.SessionId,
                _: std.mem.Allocator,
                _: *const @import("metacodes-guard").core.protocol.ui_request.UiRequest,
                _: *@import("metacodes-guard").core.protocol.ui_request.UiResponse,
            ) anyerror!@import("metacodes-guard").core.protocol.ui_request.RequestOutcome {
                return .answered;
            }
        }.request,
    };
    session.permission_ctx.no_interactive_prompt = false;

    var seat_probe: Probe = .{};
    var state: State = .{};
    defer state.deinit();
    const host = try Host.create(session, &state, .{ .ctx = &seat_probe, .decideFn = Probe.decide });
    defer host.destroy();
    const view = host.appHost().view();
    try std.testing.expect(view.seat.permission_ctx.ui_requester == null);
    try std.testing.expect(view.seat.permission_ctx.no_interactive_prompt);
    try std.testing.expectEqual(@as(usize, 0), view.seat.permission_ctx.match_ctx.additional_dirs.len);

    var auditor = view.seat.permission_ctx.scopedDerive(null);
    auditor.match_ctx.cwd = "/auditor/snapshot";
    auditor.match_ctx.project_root = "/auditor/snapshot";
    try std.testing.expectEqual(permission.PermissionResult.allow, permission.checkPermission(&auditor, "Read", "{\"file_path\":\"a.txt\"}"));
    try std.testing.expectEqual(@as(usize, 1), seat_probe.calls);
    try std.testing.expectEqual(@as(usize, "/auditor/snapshot".len), seat_probe.last_cwd_len);
}
