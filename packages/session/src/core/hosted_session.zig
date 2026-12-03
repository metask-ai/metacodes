const std = @import("std");
const sync = @import("platform").sync;
const provider_mod = @import("metacodes-ai").api.provider;
const Conversation = @import("metacodes-kernel").conversation.Conversation;
const permission = @import("metacodes-guard").permission_root;
const AbortSignal = @import("metacodes-base").util.abort.AbortSignal;
const ui_backend = @import("metacodes-guard").core.protocol.ui_backend;
const agent_loop = @import("metacodes-coding").core.agent_loop;
const agent_session = @import("agent_session.zig");

const CoreEvent = ui_backend.CoreEvent;
const UiEvent = ui_backend.UiEvent;
const SessionId = ui_backend.SessionId;
pub const EventSink = agent_session.EventSink;

fn Field(comptime name: []const u8) type {
    return @FieldType(agent_loop.Options, name);
}

const loop_defaults: agent_loop.Options = .{};

pub const HostInput = struct {
    ctx: *anyopaque,
    poll: *const fn (ctx: *anyopaque, session: SessionId) ?UiEvent,
};

pub const Workspace = struct {
    project_dir: []const u8,
    cwd_abs: []const u8,
    additional_dirs: []const []const u8,
    home_dir: []const u8,
    state_root: []const u8,
    artifact_root: []const u8,
    sandbox: Field("sandbox"),
};

pub const Prompt = struct {
    preview: Field("preview"),
    system_prompt: ?[]const u8,
    tool_defs: Field("tool_defs"),
    parent_model: []const u8,
    model_tiers: Field("model_tiers"),
    model_switch_compact: Field("model_switch_compact"),
    synthetic_user_input: ?[]const u8,
    inject_user_context: ?[]const u8,
    hide_deferred_tools: bool,
    harnessmm: bool,
    rsi: bool,
    rsi_policy: Field("rsi_policy"),
    metask_ledger_protocol: ?[]const u8,
    verbose: bool,
};

pub const HostObjects = struct {
    read_state: Field("read_state"),
    jobs: Field("jobs"),
    job_notifications: Field("job_notifications"),
    agent_jobs: Field("agent_jobs"),
    swarm: Field("swarm"),
    tasks: Field("tasks"),
    cron_registry: Field("cron_registry"),
    goal_meter: Field("goal_meter"),
    lsp: Field("lsp"),
    kg: Field("kg"),
    jev: Field("jev"),
    kg_projects_dir: []const u8,
    memdir_abs: []const u8,
    api_client: Field("api_client"),
    time_announcer: Field("time_announcer"),
    dyn_registry: Field("dyn_registry"),
    host_services: Field("host_services"),
    agents: Field("agents"),
    skills_set: Field("skills_set"),
    mcp_sessions: Field("mcp_sessions"),
    mcp_unavailable: Field("mcp_unavailable"),
    tool_result_metrics: Field("tool_result_metrics"),
    file_change_journal: Field("file_change_journal"),
    telemetry: Field("telemetry"),
};

pub const Signals = struct {
    mcp_late: Field("mcp_late") = loop_defaults.mcp_late,
    tool_changes: Field("tool_changes") = loop_defaults.tool_changes,
    pending_input: Field("pending_input") = loop_defaults.pending_input,
    background_request: Field("background_request") = loop_defaults.background_request,
    spawn_tick_fn: Field("spawn_tick_fn") = loop_defaults.spawn_tick_fn,
};

pub const RunControl = struct {
    max_turns: u32 = loop_defaults.max_turns,
    cost_budget_usd: ?f64 = loop_defaults.cost_budget_usd,
    request_gate: Field("request_gate") = loop_defaults.request_gate,
    execution_policy: Field("execution_policy") = loop_defaults.execution_policy,
    execution_boundary: Field("execution_boundary") = loop_defaults.execution_boundary,
    tool_observer: Field("tool_observer") = loop_defaults.tool_observer,
    project_rule_gate: Field("project_rule_gate") = loop_defaults.project_rule_gate,
};

pub const Gates = struct {
    check_gate: Field("check_gate") = loop_defaults.check_gate,
    isolated_verifier: Field("isolated_verifier") = loop_defaults.isolated_verifier,
    learning_turn: Field("learning_turn") = loop_defaults.learning_turn,
    test_integrity: Field("test_integrity") = loop_defaults.test_integrity,
    stall_gate: Field("stall_gate") = loop_defaults.stall_gate,
    delivery_cadence: bool = loop_defaults.delivery_cadence,
    delivery_cadence_observe: bool = loop_defaults.delivery_cadence_observe,
    delivery_cadence_thresholds: Field("delivery_cadence_thresholds") = loop_defaults.delivery_cadence_thresholds,
    progress_updates: bool = loop_defaults.progress_updates,
    progress_updates_observe: bool = loop_defaults.progress_updates_observe,
};

pub const RunOptions = struct {
    workspace: Workspace,
    prompt: Prompt,
    objects: HostObjects,
    signals: Signals = .{},
    control: RunControl = .{},
    gates: Gates = .{},
    ui_requester: Field("ui_requester") = null,
    model_error_out: Field("model_error_out") = null,
};

pub const HostedRun = struct {
    session: SessionId,
    conversation: *Conversation,
    provider: provider_mod.Provider,
    permission_ctx: *permission.PermissionContext,
    abort: *AbortSignal,
    allocator: std.mem.Allocator,
    events: EventSink,
    input: ?HostInput = null,
    options: RunOptions,
};

pub const BackendBridge = struct {
    backend: *const ui_backend.UiBackend,

    pub fn sink(self: *BackendBridge) EventSink {
        return .{ .ctx = @ptrCast(self), .emit = emitThunk };
    }

    pub fn input(self: *BackendBridge) HostInput {
        return .{ .ctx = @ptrCast(self), .poll = pollThunk };
    }

    fn emitThunk(ctx: *anyopaque, session: SessionId, _: u64, event: CoreEvent) bool {
        const self: *BackendBridge = @ptrCast(@alignCast(ctx));
        self.backend.emitEvent(session, event);
        return true;
    }

    fn pollThunk(ctx: *anyopaque, session: SessionId) ?UiEvent {
        const self: *BackendBridge = @ptrCast(@alignCast(ctx));
        return self.backend.poll(self.backend.ctx, session);
    }
};

pub const RunError = error{SessionBusy};

pub const HostedSession = struct {
    mutex: sync.Mutex = .{},
    active: ?Active = null,
    last_run_id: u64 = 0,

    const Active = struct {
        run_id: u64,
        events: EventSink,
        input: ?HostInput,
    };

    pub fn activeRunId(self: *HostedSession) ?u64 {
        self.mutex.lock();
        defer self.mutex.unlock();
        return if (self.active) |active| active.run_id else null;
    }

    pub fn run(self: *HostedSession, hosted: HostedRun) anyerror!agent_loop.RunResult {
        try self.begin(hosted);
        defer self.finish();
        const backend = ui_backend.UiBackend{ .ctx = @ptrCast(self), .emit = emitThunk, .poll = pollThunk };
        const options = loopOptions(hosted.session, hosted.abort, hosted.options);
        return agent_loop.run(
            hosted.conversation,
            hosted.provider,
            options.tool_defs orelse &.{},
            hosted.permission_ctx,
            options,
            &backend,
            hosted.allocator,
        );
    }

    fn begin(self: *HostedSession, hosted: HostedRun) RunError!void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.active != null) return error.SessionBusy;
        self.last_run_id += 1;
        self.active = .{ .run_id = self.last_run_id, .events = hosted.events, .input = hosted.input };
    }

    fn finish(self: *HostedSession) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.active = null;
    }

    fn current(self: *HostedSession) ?Active {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.active;
    }

    fn emitThunk(ctx: *anyopaque, session: SessionId, event: CoreEvent) void {
        const self: *HostedSession = @ptrCast(@alignCast(ctx));
        const active = self.current() orelse return;
        _ = active.events.emit(active.events.ctx, session, active.run_id, event);
    }

    fn pollThunk(ctx: *anyopaque, session: SessionId) ?UiEvent {
        const self: *HostedSession = @ptrCast(@alignCast(ctx));
        const active = self.current() orelse return null;
        const input = active.input orelse return null;
        return input.poll(input.ctx, session);
    }
};

pub fn loopOptions(session: SessionId, abort: *const AbortSignal, o: RunOptions) agent_loop.Options {
    return .{
        .session = session,
        .abort = abort,
        .model_error_out = o.model_error_out,
        .ui_requester = o.ui_requester,
        .emit_tool_cards = true,

        .project_dir = o.workspace.project_dir,
        .cwd_abs = o.workspace.cwd_abs,
        .additional_dirs = o.workspace.additional_dirs,
        .home_dir = o.workspace.home_dir,
        .state_root = o.workspace.state_root,
        .artifact_root = o.workspace.artifact_root,
        .sandbox = o.workspace.sandbox,

        .preview = o.prompt.preview,
        .system_prompt = o.prompt.system_prompt,
        .tool_defs = o.prompt.tool_defs,
        .parent_model = o.prompt.parent_model,
        .model_tiers = o.prompt.model_tiers,
        .model_switch_compact = o.prompt.model_switch_compact,
        .synthetic_user_input = o.prompt.synthetic_user_input,
        .inject_user_context = o.prompt.inject_user_context,
        .hide_deferred_tools = o.prompt.hide_deferred_tools,
        .harnessmm = o.prompt.harnessmm,
        .rsi = o.prompt.rsi,
        .rsi_policy = o.prompt.rsi_policy,
        .metask_ledger_protocol = o.prompt.metask_ledger_protocol,
        .verbose = o.prompt.verbose,

        .read_state = o.objects.read_state,
        .jobs = o.objects.jobs,
        .job_notifications = o.objects.job_notifications,
        .agent_jobs = o.objects.agent_jobs,
        .swarm = o.objects.swarm,
        .tasks = o.objects.tasks,
        .cron_registry = o.objects.cron_registry,
        .goal_meter = o.objects.goal_meter,
        .lsp = o.objects.lsp,
        .kg = o.objects.kg,
        .jev = o.objects.jev,
        .kg_projects_dir = o.objects.kg_projects_dir,
        .memdir_abs = o.objects.memdir_abs,
        .api_client = o.objects.api_client,
        .time_announcer = o.objects.time_announcer,
        .dyn_registry = o.objects.dyn_registry,
        .host_services = o.objects.host_services,
        .agents = o.objects.agents,
        .skills_set = o.objects.skills_set,
        .mcp_sessions = o.objects.mcp_sessions,
        .mcp_unavailable = o.objects.mcp_unavailable,
        .tool_result_metrics = o.objects.tool_result_metrics,
        .file_change_journal = o.objects.file_change_journal,
        .telemetry = o.objects.telemetry,

        .mcp_late = o.signals.mcp_late,
        .tool_changes = o.signals.tool_changes,
        .pending_input = o.signals.pending_input,
        .background_request = o.signals.background_request,
        .spawn_tick_fn = o.signals.spawn_tick_fn,

        .max_turns = o.control.max_turns,
        .cost_budget_usd = o.control.cost_budget_usd,
        .request_gate = o.control.request_gate,
        .execution_policy = o.control.execution_policy,
        .execution_boundary = o.control.execution_boundary,
        .tool_observer = o.control.tool_observer,
        .project_rule_gate = o.control.project_rule_gate,

        .check_gate = o.gates.check_gate,
        .isolated_verifier = o.gates.isolated_verifier,
        .learning_turn = o.gates.learning_turn,
        .test_integrity = o.gates.test_integrity,
        .stall_gate = o.gates.stall_gate,
        .delivery_cadence = o.gates.delivery_cadence,
        .delivery_cadence_observe = o.gates.delivery_cadence_observe,
        .delivery_cadence_thresholds = o.gates.delivery_cadence_thresholds,
        .progress_updates = o.gates.progress_updates,
        .progress_updates_observe = o.gates.progress_updates_observe,
    };
}

test {
    std.testing.refAllDecls(@This());
}
