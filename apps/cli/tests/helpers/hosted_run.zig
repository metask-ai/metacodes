const std = @import("std");
const app_mod = @import("metacodes-runner").app_root;
const agent_loop = @import("metacodes-internal").core.agent_loop;
const hosted_session = @import("metacodes-internal").core.hosted_session;
const telemetry = @import("metacodes-internal").telemetry.telemetry;
const log = @import("metacodes-internal").util.log;

pub fn buildHostedOptions(app: *app_mod.App, synthetic_user_input: ?[]const u8) hosted_session.RunOptions {
    if (!app.toolSurfaceReady()) {
        log.warn("mcp", "a run was assembled before the MCP join; joining now", .{});
        app.publishMcpServers() catch |err| {
            log.err("mcp", "tool surface unavailable: {s}", .{@errorName(err)});
        };
    }
    _ = app.refreshWorkspaceRoot();
    return .{
        .workspace = .{
            .project_dir = app.project_dir_or_empty(),
            .cwd_abs = app.cwdAbs(),
            .additional_dirs = app.additionalDirs(),
            .home_dir = app.homeDir(),
            .state_root = app.stateRoot(),
            .artifact_root = app.sessionDir() orelse "",
            .sandbox = app.sandboxPtr(),
        },
        .prompt = .{
            .preview = app.config.preview.features(),
            .system_prompt = app.system_prompt,
            .tool_defs = app.tool_defs,
            .parent_model = app.activeModel(),
            .model_tiers = app.activeModelTiers(),
            .model_switch_compact = app.pendingModelSwitchCompact(),
            .synthetic_user_input = synthetic_user_input,
            .inject_user_context = app.user_context,
            .hide_deferred_tools = true,
            .harnessmm = app.config.harnessmm,
            .rsi = app.config.rsi,
            .rsi_policy = if (app.rsi_policy) |*policy| &policy.parsed.value else null,
            .metask_ledger_protocol = if (std.ascii.eqlIgnoreCase(app.config.provider_profile orelse "", "metask"))
                if (app.config.provider_kind == .openai) "openai_chat" else "anthropic_messages"
            else
                null,
        },
        .objects = .{
            .read_state = &app.read_state,
            .jobs = if (app.jobs) |*j| j else null,
            .job_notifications = if (app.jobs) |*j| j else null,
            .agent_jobs = if (app.agent_jobs) |*aj| aj else null,
            .swarm = &app.swarm,
            .tasks = &app.tasks,
            .cron_registry = &app.cron_registry,
            .goal_meter = if (app.goal_meter) |*meter| meter else null,
            .lsp = app.lsp_service,
            .kg = if (app.kg) |*k| k else null,
            .jev = app.jevAdvisor(),
            .kg_projects_dir = app.kg_projects_dir,
            .memdir_abs = app.memdir_abs,
            .api_client = app.anthropicClientOrNull(),
            .time_announcer = if (app.time_announcer) |*announcer| announcer else null,
            .dyn_registry = &app.dyn_registry,
            .host_services = app.hostServices(),
            .agents = &app.agents,
            .skills_set = app.currentSkills(),
            .mcp_sessions = &app.mcp_sessions.items,
            .mcp_unavailable = app.mcp_unavailable,
            .tool_result_metrics = &app.tool_result_metrics,
            .file_change_journal = &app.file_change_journal,
            .telemetry = telemetry.forSession(app.sessionDir()),
        },
        .signals = .{
            .mcp_late = app.mcpLateProbe(),
            .tool_changes = app.toolChangesHook(),
        },
    };
}

pub fn buildRunOptions(app: *app_mod.App, synthetic_user_input: ?[]const u8) agent_loop.Options {
    return hosted_session.loopOptions(app.session_id, &app.abort, buildHostedOptions(app, synthetic_user_input));
}

pub fn runHosted(
    app: *app_mod.App,
    options: hosted_session.RunOptions,
    events: hosted_session.EventSink,
    input: ?hosted_session.HostInput,
    allocator: std.mem.Allocator,
) anyerror!agent_loop.RunResult {
    return app.hosted.run(.{
        .session = app.session_id,
        .conversation = &app.conversation,
        .provider = app.provider(),
        .permission_ctx = &app.permission_ctx,
        .abort = &app.abort,
        .allocator = allocator,
        .events = events,
        .input = input,
        .options = options,
    });
}
