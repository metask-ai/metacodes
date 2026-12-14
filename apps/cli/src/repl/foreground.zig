const std = @import("std");
const sdk = @import("agentcore-sdk");
const thread = @import("platform").thread;
const util_time = @import("metacodes-base").util.time;
const abi_session = @import("../abi_session.zig");
const abi_host = @import("abi_host.zig");
const run_inputs = @import("run_inputs.zig");
const MsgQueue = @import("msg_queue.zig").MsgQueue;
const TuiBackend = @import("tui/tui_backend.zig").TuiBackend;
pub const footer = @import("footer.zig");
const scheduled = @import("scheduled.zig");
const model_switch = @import("../model_switch.zig");
const skill_catalog = @import("../skill_catalog.zig");
pub const agent_panel = @import("agent_panel.zig");
pub const run_policy = @import("../app/abi_run_policy.zig");

pub const StandIn = union(enum) {
    none,
    session_id: [24]u8,
    kernel_id,
};

pub const Request = union(enum) {
    text: []const []const u8,
    current_history,
    goal_continuation,
    typed: sdk.types.RunInputV1,
};

pub const Binding = struct {
    backend: ?*TuiBackend = null,
    policy: ?*const run_policy.Prepared = null,
    start_input: ?struct {
        ctx: *anyopaque,
        start: *const fn (*anyopaque, *abi_host.RunControl) anyerror!void,
    } = null,
};

pub const Main = struct {
    label: []const u8,
    started_ms: i64,
    state: Background,
};

pub const Background = union(enum) {
    running,
    completed: sdk.types.RunResultV1,
    failed: abi_session.Error,
};

pub const Error = abi_session.Error || std.Thread.SpawnError || error{
    BackgroundNotRequested,
    RunIdExhausted,
    InputRecoveryPending,
    EmptyInput,
    InvalidRunIdentity,
    SessionRunningInBackground,
};

pub fn failureText(err: anyerror) []const u8 {
    return switch (err) {
        error.SessionRunningInBackground => "this session is still running in the background; wait for it to finish or bring it back to the foreground first",
        error.InputRecoveryPending => "the input of the interrupted turn is still being recovered",
        error.BackgroundNotRequested => "the turn was not asked to move to the background",
        error.SessionAlreadyOpen => "session is already open in another process; close that process and retry, or copy/fork the session to a new id",
        error.UnsupportedTranscriptFormat => "saved session uses a newer format version than this build supports; upgrade before continuing",
        error.Busy => "the session is busy with another operation",
        error.OutOfMemory => "out of memory",
        error.Refused => "the session refused the request",
        else => @errorName(err),
    };
}

fn stopScheduled(gpa: std.mem.Allocator, session: *abi_session.Session, failure: *abi_session.Refusal) Error!void {
    var client: scheduled.Client = .{ .session = session };
    client.stopAll(gpa) catch |err| {
        failure.set(client.lastRefusal());
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.Busy => error.Busy,
            else => error.Refused,
        };
    };
}

fn targetOf(config: abi_session.Config) model_switch.Target {
    return .{
        .route = .{
            .provider_kind_code = config.provider_kind_code,
            .protocol_kind_code = config.protocol_kind_code,
            .base_url = config.base_url,
            .api_key = config.api_key,
            .model = config.model,
            .auth_scheme = config.auth_scheme,
            .dialect = config.dialect,
        },
        .effort = config.reasoning_effort,
    };
}

fn openedTarget(config: abi_session.Config) model_switch.Target {
    var target = targetOf(config);
    target.route.auth_scheme = .{};
    target.route.dialect = null;
    return target;
}

fn applyConfig(entry: *Entry, config: abi_session.Config) Error!void {
    const session = entry.session;
    const target = targetOf(config);
    if (!entry.route.matches(target)) {
        entry.route.forget();
        try session.setReasoningEffort(null);
        try session.setRoute(target.route);
        try session.setReasoningEffort(target.effort);
        entry.route.store(target) catch entry.route.forget();
    }
    try session.setPermissionMode(config.permission_mode_code);
    try session.setAdditionalDirectories(config.additional_directories);
    try session.setRunPolicy(config.run_policy_json);
}

fn updateEntryCredential(entry: *Entry, route: abi_session.Route, credential: []const u8) Error!void {
    if (!entry.route.sameEndpoint(route)) return;
    try entry.session.updateCredential(credential);
    entry.route.storeCredential(credential) catch entry.route.forget();
}

fn hasRunningWork(gpa: std.mem.Allocator, session: *abi_session.Session) bool {
    const bytes = session.readJobs(gpa) catch return true;
    defer gpa.free(bytes);
    const Job = struct { status: []const u8 };
    const parsed = std.json.parseFromSlice(struct {
        shell: []const Job = &.{},
        agent: []const Job = &.{},
        teamwork: struct { runs: []const struct { running: bool } },
    }, gpa, bytes, .{ .ignore_unknown_fields = true }) catch return true;
    defer parsed.deinit();
    for (parsed.value.shell) |job| if (std.mem.eql(u8, job.status, "running")) return true;
    for (parsed.value.agent) |job| if (std.mem.eql(u8, job.status, "running")) return true;
    for (parsed.value.teamwork.runs) |job| if (job.running) return true;
    return false;
}

pub const Frontend = struct {
    gpa: std.mem.Allocator,
    api: sdk.Api,
    runtime: *sdk.types.RuntimeHandle,
    notifications: abi_host.Notifications,
    current: *Entry,
    backgrounds: std.ArrayList(*Entry) = .empty,
    retired: std.ArrayList(*Entry) = .empty,
    failure: abi_session.Refusal = .{},
    closed: bool = false,

    pub fn open(gpa: std.mem.Allocator, api: sdk.Api, runtime: *sdk.types.RuntimeHandle, config: abi_session.Config, notifications: abi_host.Notifications) Error!Frontend {
        return .{
            .gpa = gpa,
            .api = api,
            .runtime = runtime,
            .notifications = notifications,
            .current = try Entry.open(gpa, api, runtime, config, notifications, null),
        };
    }

    pub fn session(self: *Frontend) *abi_session.Session {
        std.debug.assert(!self.closed);
        return self.current.session;
    }

    pub fn sessionById(self: *Frontend, id: [24]u8) ?*abi_session.Session {
        if (std.mem.eql(u8, &self.current.identity, &id)) return self.current.session;
        for (self.backgrounds.items) |entry| if (std.mem.eql(u8, &entry.identity, &id)) return entry.session;
        for (self.retired.items) |entry| if (std.mem.eql(u8, &entry.identity, &id)) return entry.session;
        return null;
    }

    pub fn lastGoalStatus(self: *const Frontend) ?sdk.protocol.GoalStatus {
        std.debug.assert(!self.closed);
        const code = self.current.goal_status.load(.acquire);
        return if (code == std.math.maxInt(u32)) null else @enumFromInt(code);
    }

    pub fn run(self: *Frontend, request: Request, options: sdk.types.RunOptionsV1, queue: *MsgQueue, binding: Binding) !sdk.types.RunResultV1 {
        std.debug.assert(!self.closed);
        const entry = self.current;
        if (entry.pending != null) return error.InputRecoveryPending;
        const first_id: u64 = switch (request) {
            .text => |texts| if (texts.len > 0) @intCast(texts.len) else return error.EmptyInput,
            .current_history, .goal_continuation, .typed => 1,
        };
        if (binding.policy) |policy| {
            if (policy.gate != null and !entry.diagnostics) return error.EvaluationDiagnosticsUnavailable;
        }
        const captured = if (binding.policy) |policy| try policy.clone(self.gpa) else null;
        if (captured) |prepared| if (prepared.evaluation) |owner| {
            if (entry.evaluation.load(.acquire)) |existing| {
                if (existing != owner) {
                    var rejected = prepared;
                    rejected.deinit();
                    return error.EvaluationOwnerMismatch;
                }
            } else {
                owner.retain();
                entry.evaluation.store(owner, .release);
            }
        };
        if (entry.policy) |*previous| previous.deinit();
        entry.policy = captured;
        const id = try entry.nextRun();
        if (entry.policy) |*policy| try policy.bind(&entry.identity, id);
        const pending = try self.gpa.create(run_inputs.Pending);
        pending.* = run_inputs.Pending.init(self.gpa, queue, first_id);
        entry.pending = pending;
        entry.control = .{ .session = entry.session, .id = id };
        entry.last_stop = null;
        entry.adapter.backend = binding.backend;
        entry.adapter.beginControlledRun(&entry.control, pending);
        defer {
            if (binding.backend) |backend| backend.stopInput();
            entry.adapter.backend = null;
        }
        if (binding.backend) |backend| backend.startInput(entry.control.input()) catch |err| {
            try entry.recoverInputs();
            return err;
        };
        if (binding.start_input) |input| input.start(input.ctx, &entry.control) catch |err| {
            if (binding.backend) |backend| backend.stopInput();
            try entry.recoverInputs();
            return err;
        };
        var effective_options = options;
        if (entry.policy) |*policy| policy.apply(&effective_options);
        var constraints = if (entry.policy) |*policy| policy.descriptor() else std.mem.zeroes(sdk.types.RunConstraintsV1);
        const descriptor: ?*const sdk.types.RunConstraintsV1 = if (entry.policy != null) &constraints else null;
        entry.goal_status.store(std.math.maxInt(u32), .release);
        const outcome = switch (request) {
            .text => |texts| entry.session.runInputsConstrained(id, texts, effective_options, descriptor),
            .current_history => entry.session.continueHistoryConstrained(id, effective_options, descriptor),
            .goal_continuation => goal: {
                var input = std.mem.zeroes(sdk.types.RunInputV1);
                input.struct_size = @sizeOf(sdk.types.RunInputV1);
                input.kind_code = sdk.types.RUN_INPUT_GOAL_CONTINUATION;
                break :goal entry.session.runInputConstrained(id, input, effective_options, descriptor);
            },
            .typed => |input| entry.session.runInputConstrained(id, input, effective_options, descriptor),
        };
        if (binding.backend) |backend| backend.stopInput();
        try entry.recoverInputs();
        const result = try outcome;
        entry.last_stop = result.stop_reason_code;
        return result;
    }

    pub fn recoverInputs(self: *Frontend) Error!void {
        try self.current.recoverInputs();
    }

    pub fn lastFailure(self: *const Frontend) []const u8 {
        return self.failure.text();
    }

    fn recordFailure(self: *Frontend, err: anyerror) void {
        if (self.failure.len == 0) self.failure.set(failureText(err));
    }

    pub fn handoff(self: *Frontend, config: abi_session.Config, options: sdk.types.RunOptionsV1, label: []const u8) Error!void {
        std.debug.assert(!self.closed);
        self.failure = .{};
        self.handOffCurrent(config, options, label) catch |err| {
            self.recordFailure(err);
            return err;
        };
    }

    fn handOffCurrent(self: *Frontend, config: abi_session.Config, options: sdk.types.RunOptionsV1, label: []const u8) Error!void {
        const old = self.current;
        if (old.pending != null) return error.InputRecoveryPending;
        if (old.last_stop != sdk.types.STOP_BACKGROUNDED) return error.BackgroundNotRequested;
        try self.backgrounds.ensureUnusedCapacity(self.gpa, 1);
        const replacement = try Entry.open(self.gpa, self.api, self.runtime, config, self.notifications, &self.failure);
        errdefer replacement.close() catch replacement.session.deferClose();
        const id = try old.nextRun();
        if (old.policy) |*policy| try policy.bind(&old.identity, id);
        old.control = .{ .session = old.session, .id = id };
        old.background_options = options;
        old.main_label_len = @min(label.len, old.main_label.len);
        @memcpy(old.main_label[0..old.main_label_len], label[0..old.main_label_len]);
        old.main_started_ms = util_time.nowMs();
        old.background_mode = true;
        errdefer old.background_mode = false;
        try stopScheduled(self.gpa, old.session, &self.failure);
        old.worker = try thread.spawn(.full, Entry.continueBackground, .{old});
        self.backgrounds.appendAssumeCapacity(old);
        self.current = replacement;
    }

    pub fn replace(self: *Frontend, config: abi_session.Config) Error!void {
        std.debug.assert(!self.closed);
        self.failure = .{};
        self.replaceCurrent(config) catch |err| {
            self.recordFailure(err);
            return err;
        };
    }

    fn replaceCurrent(self: *Frontend, config: abi_session.Config) Error!void {
        const old = self.current;
        if (old.pending != null) return error.InputRecoveryPending;
        const wanted = config.saved_session_id;
        if (wanted.len > 0 and std.mem.eql(u8, old.session.session_id, wanted)) return;
        try self.retired.ensureUnusedCapacity(self.gpa, 1);
        const target = try self.acquire(config);
        errdefer if (target.origin == .opened) target.entry.close() catch target.entry.session.deferClose();
        if (target.origin != .opened) {
            target.entry.session.forgetRefusal();
            applyConfig(target.entry, config) catch |err| {
                self.failure.set(target.entry.session.lastRefusal());
                return err;
            };
        }
        const keep_old = hasRunningWork(self.gpa, old.session);
        if (keep_old) try stopScheduled(self.gpa, old.session, &self.failure);
        switch (target.origin) {
            .opened => {},
            .retired => |index| _ = self.retired.orderedRemove(index),
            .background => |index| {
                _ = self.backgrounds.orderedRemove(index);
                target.entry.returnToForeground();
            },
        }
        self.current = target.entry;
        if (keep_old) {
            self.retired.appendAssumeCapacity(old);
        } else old.close() catch self.retired.appendAssumeCapacity(old);
    }

    const Target = struct {
        entry: *Entry,
        origin: union(enum) { opened, retired: usize, background: usize },
    };

    fn acquire(self: *Frontend, config: abi_session.Config) Error!Target {
        const wanted = config.saved_session_id;
        if (wanted.len > 0) {
            for (self.retired.items, 0..) |entry, index| {
                if (std.mem.eql(u8, entry.session.session_id, wanted)) return .{ .entry = entry, .origin = .{ .retired = index } };
            }
            for (self.backgrounds.items, 0..) |entry, index| {
                if (!std.mem.eql(u8, entry.session.session_id, wanted)) continue;
                if (!entry.finished.load(.acquire)) return error.SessionRunningInBackground;
                entry.join();
                return .{ .entry = entry, .origin = .{ .background = index } };
            }
        }
        return .{ .entry = try Entry.open(self.gpa, self.api, self.runtime, config, self.notifications, &self.failure), .origin = .opened };
    }

    pub fn syncForeground(self: *Frontend, target: model_switch.Target) model_switch.Error!void {
        std.debug.assert(!self.closed);
        self.failure = .{};
        const entry = self.current;
        if (entry.route.matches(target)) return;
        entry.route.forget();
        entry.session.forgetRefusal();
        model_switch.apply(entry.session, target) catch |err| {
            self.failure.set(entry.session.lastRefusal());
            self.recordFailure(err);
            return err;
        };
        entry.route.store(target) catch entry.route.forget();
    }

    pub fn updateCredential(self: *Frontend, route: abi_session.Route, credential: []const u8) Error!void {
        std.debug.assert(!self.closed);
        var first: ?Error = null;
        updateEntryCredential(self.current, route, credential) catch |err| {
            first = first orelse err;
        };
        for (self.backgrounds.items) |entry| updateEntryCredential(entry, route, credential) catch |err| {
            first = first orelse err;
        };
        for (self.retired.items) |entry| updateEntryCredential(entry, route, credential) catch |err| {
            first = first orelse err;
        };
        if (first) |err| return err;
    }

    pub fn standIn(self: *Frontend, stand_in: StandIn) void {
        std.debug.assert(!self.closed);
        self.current.stands_in = stand_in;
    }

    pub fn syncSkills(self: *Frontend, catalog: *const skill_catalog.Catalog, reason: *skill_catalog.Reason) bool {
        reason.len = 0;
        const entry = self.current;
        if (entry.skill_policy_version == catalog.version) return true;
        if (!catalog.bindPolicy(entry.session.handle, reason)) return false;
        entry.skill_policy_version = catalog.version;
        return true;
    }

    pub fn currentSessionId(self: *const Frontend) []const u8 {
        return &self.current.identity;
    }

    pub fn hostsSession(self: *const Frontend, session_id: []const u8) bool {
        if (std.mem.eql(u8, &self.current.identity, session_id)) return true;
        for (self.backgrounds.items) |entry| if (std.mem.eql(u8, &entry.identity, session_id)) return true;
        return false;
    }

    pub fn standsIn(self: *const Frontend) StandIn {
        return self.current.stands_in;
    }

    pub fn retiredCount(self: *const Frontend) usize {
        return self.retired.items.len;
    }

    pub fn backgroundCount(self: *const Frontend) usize {
        return self.backgrounds.items.len;
    }

    pub fn agentSnapshot(self: *Frontend, gpa: std.mem.Allocator) agent_panel.Error!agent_panel.Snapshot {
        std.debug.assert(!self.closed);
        return agent_panel.Snapshot.read(gpa, self.current.session, self.current.identity);
    }

    pub fn backgroundAgentSnapshot(self: *Frontend, gpa: std.mem.Allocator, index: usize) agent_panel.Error!agent_panel.Snapshot {
        std.debug.assert(!self.closed);
        const entry = self.backgrounds.items[index];
        return agent_panel.Snapshot.read(gpa, entry.session, entry.identity);
    }

    pub fn footerSnapshot(self: *Frontend, gpa: std.mem.Allocator) footer.Error!footer.Snapshot {
        std.debug.assert(!self.closed);
        var snapshot = try footer.Snapshot.read(gpa, self.current.session);
        for (self.backgrounds.items) |entry| {
            const children = try footer.readAgents(gpa, entry.session);
            snapshot.agents.total += 1 + children.total;
            snapshot.agents.running += @intFromBool(!entry.finished.load(.acquire)) + children.running;
        }
        for (self.retired.items) |entry| {
            const children = try footer.readAgents(gpa, entry.session);
            snapshot.agents.total += children.total;
            snapshot.agents.running += children.running;
        }
        return snapshot;
    }

    pub fn backgroundMain(self: *const Frontend, index: usize) Main {
        const entry = self.backgrounds.items[index];
        return .{
            .label = entry.main_label[0..entry.main_label_len],
            .started_ms = entry.main_started_ms,
            .state = self.background(index),
        };
    }

    pub fn background(self: *const Frontend, index: usize) Background {
        const entry = self.backgrounds.items[index];
        return if (entry.finished.load(.acquire)) entry.outcome else .running;
    }

    pub fn close(self: *Frontend) Error!void {
        if (self.closed) return;
        for (self.backgrounds.items) |entry| entry.join();
        try self.current.session.stopBackgroundWork();
        for (self.backgrounds.items) |entry| try entry.session.stopBackgroundWork();
        for (self.retired.items) |entry| try entry.session.stopBackgroundWork();
        try self.current.recoverInputs();
        while (self.backgrounds.items.len > 0) {
            try self.backgrounds.items[self.backgrounds.items.len - 1].close();
            _ = self.backgrounds.pop();
        }
        while (self.retired.items.len > 0) {
            try self.retired.items[self.retired.items.len - 1].close();
            _ = self.retired.pop();
        }
        try self.current.close();
        self.backgrounds.deinit(self.gpa);
        self.retired.deinit(self.gpa);
        self.closed = true;
    }
};

const Entry = struct {
    gpa: std.mem.Allocator,
    session: *abi_session.Session,
    identity: [24]u8 = undefined,
    adapter: abi_host.Adapter,
    control: abi_host.RunControl = undefined,
    pending: ?*run_inputs.Pending = null,
    next_id: u64 = 1,
    last_stop: ?u32 = null,
    worker: ?std.Thread = null,
    background_mode: bool = false,
    policy: ?run_policy.Prepared = null,
    evaluation: std.atomic.Value(?*run_policy.Evaluation) = .init(null),
    diagnostics: bool = false,
    goal_status: std.atomic.Value(u32) = .init(std.math.maxInt(u32)),
    background_options: sdk.types.RunOptionsV1 = undefined,
    finished: std.atomic.Value(bool) = .init(false),
    outcome: Background = .running,
    retired: bool = false,
    route: model_switch.Synced,
    stands_in: StandIn = .none,
    skill_policy_version: u64 = 0,
    main_label: [80]u8 = undefined,
    main_label_len: usize = 0,
    main_started_ms: i64 = 0,

    fn open(gpa: std.mem.Allocator, api: sdk.Api, runtime: *sdk.types.RuntimeHandle, config: abi_session.Config, notifications: abi_host.Notifications, refusal: ?*abi_session.Refusal) Error!*Entry {
        const self = try gpa.create(Entry);
        self.* = .{
            .gpa = gpa,
            .session = undefined,
            .adapter = .{ .notifications = notifications },
            .diagnostics = config.callback_flags & sdk.types.CALLBACK_FLAG_DIAGNOSTIC_EVENTS != 0,
            .route = .{ .gpa = gpa },
            .skill_policy_version = config.skill_policy_version,
        };
        self.route.store(openedTarget(config)) catch |err| {
            gpa.destroy(self);
            return err;
        };
        var host = self.adapter.host();
        host.ctx = self;
        host.on_event = onEvent;
        host.on_ui_request = onUiRequest;
        host.on_pending_input = onPendingInput;
        self.session = try abi_session.Session.open(gpa, api, runtime, config, .{
            .callbacks = host,
            .on_deferred_close = retire,
            .release = release,
            .open_refusal = refusal,
        });
        std.debug.assert(self.session.session_id.len == self.identity.len);
        @memcpy(&self.identity, self.session.session_id);
        return self;
    }

    fn nextRun(self: *Entry) Error!u64 {
        self.next_id = @max(self.next_id, self.session.last_run_id +| 1);
        if (self.next_id == std.math.maxInt(u64)) return error.RunIdExhausted;
        const id = self.next_id;
        self.next_id += 1;
        return id;
    }

    fn recoverInputs(self: *Entry) Error!void {
        const pending = self.pending orelse return;
        try self.adapter.finishRun();
        pending.deinit();
        self.gpa.destroy(pending);
        self.pending = null;
    }

    fn continueBackground(self: *Entry) void {
        var options = self.background_options;
        if (self.policy) |*policy| policy.apply(&options);
        var constraints = if (self.policy) |*policy| policy.descriptor() else std.mem.zeroes(sdk.types.RunConstraintsV1);
        const descriptor: ?*const sdk.types.RunConstraintsV1 = if (self.policy != null) &constraints else null;
        self.outcome = if (self.session.continueHistoryConstrained(self.control.id, options, descriptor)) |result|
            .{ .completed = result }
        else |err|
            .{ .failed = err };
        self.finished.store(true, .release);
    }

    fn join(self: *Entry) void {
        if (self.worker) |worker| {
            const input = self.control.input();
            input.abort(input.ctx);
            worker.join();
            self.worker = null;
        }
    }

    fn returnToForeground(self: *Entry) void {
        std.debug.assert(self.worker == null);
        self.last_stop = switch (self.outcome) {
            .completed => |result| result.stop_reason_code,
            .running, .failed => null,
        };
        self.background_mode = false;
        self.outcome = .running;
        self.finished.store(false, .release);
    }

    fn close(self: *Entry) Error!void {
        std.debug.assert(self.worker == null and self.pending == null);
        try self.session.close();
    }

    fn retire(ctx: *anyopaque) void {
        const self: *Entry = @ptrCast(@alignCast(ctx));
        self.retired = true;
    }

    fn release(ctx: *anyopaque) void {
        const self: *Entry = @ptrCast(@alignCast(ctx));
        std.debug.assert(self.worker == null and self.pending == null);
        if (self.policy) |*policy| policy.deinit();
        if (self.evaluation.load(.acquire)) |owner| owner.release();
        self.route.deinit();
        self.gpa.destroy(self);
    }

    fn onEvent(ctx: *anyopaque, run_id: u64, event: *const sdk.CoreEvent, bytes: []const u8) void {
        const self: *Entry = @ptrCast(@alignCast(ctx));
        if (event.* == .goal_updated) self.goal_status.store(@intFromEnum(event.goal_updated.status), .release);
        if (self.evaluation.load(.acquire)) |owner| owner.observe(&self.identity, run_id, event);
        if (self.retired) return;
        if (self.background_mode and event.* == .run_state and event.run_state.phase == .starting) self.control.starting();
        const host = self.adapter.host();
        host.on_event(host.ctx, run_id, event, bytes);
    }

    fn onUiRequest(ctx: *anyopaque, run_id: u64, request: *const sdk.UiRequest, gpa: std.mem.Allocator) abi_session.UiResult {
        const self: *Entry = @ptrCast(@alignCast(ctx));
        if (self.retired) return .unavailable;
        const host = self.adapter.host();
        return host.on_ui_request(host.ctx, run_id, request, gpa);
    }

    fn onPendingInput(ctx: *anyopaque, run_id: u64) bool {
        const self: *Entry = @ptrCast(@alignCast(ctx));
        if (self.retired) return false;
        const host = self.adapter.host();
        return host.on_pending_input.?(host.ctx, run_id);
    }
};
