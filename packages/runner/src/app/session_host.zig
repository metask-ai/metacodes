const std = @import("std");
const reports = @import("metacodes-base").app.config_reports;
const host = @import("metacodes-base").app.session_host;
const root = @import("../app.zig");
const App = root.App;
const Id = @import("metacodes-base").util.session_id.SessionId;

pub fn bind(app: *App) host.Session {
    return .{
        .ctx = app,
        .id = &app.session_id,
        .restore = app.config.resume_session != null,
        .abort = &app.abort,
        .usage = &app.usage,
        .format_error = app.transcript_format_unsupported,
        .launch = launch,
        .release_writer = releaseWriter,
        .remember = root.PermissionPolicy.remember,
        .driver = driver,
        .subscribe = subscribe,
        .stop = stop,
        .release = release,
    };
}

fn session(ctx: *anyopaque) *App {
    return @ptrCast(@alignCast(ctx));
}

pub fn interaction(app: *App) host.Interaction {
    return .{
        .ctx = app,
        .local_tools = .{
            .ctx = app,
            .pending = localToolsPending,
            .prepare = prepareLocalTools,
            .list = listLocalTools,
        },
        .routes = app.modelRoutes(),
        .providers = @import("provider_commands.zig").bind(app),
        .auth = @import("session_auth.zig").bind(app),
        .accounts = @import("account_catalog.zig").menu(app),
        .skills = app.skillCommands(),
        .terminate_requested = root.terminateRequested,
        .settings = settings,
        .model_labels = modelLabels,
        .next_step = nextStep,
        .answer_side_query = answerSideQuery,
        .memory_path = memoryPath,
        .turn = turn,
        .config_report = configReport,
        .doctor_report = doctorReport,
        .status = status,
        .write_notice = writeNotice,
        .permission_report = root.PermissionPolicy.reportPermissions,
        .cancel = cancel,
        .background = background,
        .resume_options = .{
            .available = app.sessionsRoot().len != 0,
            .state_dir = if (app.config.state_dir != null) app.stateRoot() else null,
            .sessions_dir = if (app.config.sessions_dir != null) app.sessionsRoot() else null,
        },
        .select_directory = selectDirectory,
        .banner = banner,
    };
}

fn localToolsPending(ctx: *anyopaque) bool {
    const app = session(ctx);
    return !app.toolSurfaceReady() and !app.startupSettled();
}

fn prepareLocalTools(ctx: *anyopaque) !void {
    const app = session(ctx);
    if (!app.toolSurfaceReady()) try app.publishMcpServers();
}

fn listLocalTools(ctx: *anyopaque, visit: host.LocalTools.Visit) void {
    const app = session(ctx);
    if (app.startupSettled()) app.publishMcpServers() catch |err| {
        visit(.{ .registration_failed = err });
    };
    var builtins = app.builtinTools();
    while (builtins.next()) |entry| {
        visit(.{ .builtin = .{ .name = entry.name, .description = entry.description } });
    }
    for (app.dyn_registry.entries.items) |entry| {
        visit(.{ .dynamic = .{ .name = entry.name, .description = entry.description } });
    }
}

fn configReport(ctx: *anyopaque, arena: std.mem.Allocator, section: reports.Section) error{OutOfMemory}!reports.Report {
    return session(ctx).configReport(arena, section);
}

fn doctorReport(ctx: *anyopaque) reports.Doctor {
    return session(ctx).doctorReport();
}

fn status(ctx: *anyopaque) reports.Status {
    return session(ctx).statusReport();
}

fn writeNotice(ctx: *anyopaque, notice: host.Interaction.Notice, w: *std.Io.Writer) !void {
    const app = session(ctx);
    switch (notice) {
        .first_start => if (app.startsUnconfigured()) try app.writeFirstStartNotice(w),
        .unbound => try app.writeUnboundReminder(w),
    }
}

fn settings(ctx: *anyopaque) host.Interaction.Settings {
    const app = session(ctx);
    const permission = &app.permission_ctx;
    const Permissions = @import("metacodes-base").app.session_inputs.Permissions;
    return .{
        .cwd = app.cwd_abs,
        .state_root = app.stateRoot(),
        .verbose = app.config.verbose,
        .persists = Permissions.alwaysComesBack(permission.always_allow == .settings_file, permission.match_ctx.home, permission.match_ctx.project_root, app.project_dir),
    };
}

fn modelLabels(ctx: *anyopaque) host.Interaction.ModelLabels {
    const app = session(ctx);
    return .{ .model = app.displayModel(), .provider = app.providerLabel() };
}

fn nextStep(ctx: *anyopaque, arena: std.mem.Allocator, advice: @import("metacodes-base").next_step.Advice) !?[]u8 {
    return session(ctx).nextStepFor(arena, advice, .interactive);
}

fn answerSideQuery(ctx: *anyopaque, allocator: std.mem.Allocator, prompt: []const u8) ![]u8 {
    return session(ctx).answerSideQuery(allocator, prompt);
}

fn memoryPath(ctx: *anyopaque, slot: host.MemorySlot, buffer: []u8) host.MemoryPathError![]const u8 {
    const app = session(ctx);
    return switch (slot) {
        .user => memoryFile(buffer, app.homeDir(), ".claude/CLAUDE.md", error.HomeNotSet),
        .project => memoryFile(buffer, app.cwdAbs(), "CLAUDE.md", error.NoWorkingDirectory),
        .local => memoryFile(buffer, app.cwdAbs(), "CLAUDE.local.md", error.NoWorkingDirectory),
        .auto => memoryFile(buffer, app.memdir_abs, "MEMORY.md", error.AutoMemoryDisabled),
    };
}

fn memoryFile(buffer: []u8, dir: []const u8, name: []const u8, missing: host.MemoryPathError) host.MemoryPathError![]const u8 {
    if (dir.len == 0) return missing;
    return std.fmt.bufPrint(buffer, "{s}/{s}", .{ dir, name });
}

fn turn(ctx: *anyopaque, mode: @import("metacodes-base").util.permission_mode.PermissionMode) @import("metacodes-base").app.session_inputs.Turn {
    const app = session(ctx);
    const provider = app.provider();
    return .{
        .model = .{
            .provider = @tagName(app.config.provider_kind),
            .model = app.activeModel(),
            .permission_mode = @tagName(mode),
            .max_input_tokens = provider.maxInputTokens(),
            .max_output_tokens = provider.maxTokens(),
        },
        .policy = root.turnPolicy(&app.config),
    };
}

fn cancel(ctx: *anyopaque) void {
    const app = session(ctx);
    app.cancelInFlightRequest(&app.abort);
}

fn background(ctx: *anyopaque) void {
    session(ctx).background_request.store(true, .release);
}

fn selectDirectory(ctx: *anyopaque, dir: []const u8, action: host.DirectoryAction) host.RouteRestore {
    const app = session(ctx);
    app.setSessionSelectionDir(dir) catch |err| return .{ .unavailable = err };
    return switch (action) {
        .follow => .kept,
        .restore => app.restoreSessionRoute(),
    };
}

fn banner(ctx: *anyopaque, buffer: []u8) reports.Banner {
    return session(ctx).banner(buffer);
}

fn launch(ctx: *anyopaque) @import("metacodes-base").app.session_inputs.Launch {
    return session(ctx).sessionLaunch();
}

fn releaseWriter(ctx: *anyopaque) void {
    session(ctx).releaseTranscriptWriterForAbi();
}

fn driver(ctx: *anyopaque, gpa: std.mem.Allocator) !host.Driver {
    const app = session(ctx);
    return .{
        .commands = app.sessionCommands(),
        .updates = app.sessionUpdates(),
        .route = app.sessionRoute(),
        .abort = &app.abort,
        .plugin_inventory_json = try app.describePlugins(gpa),
    };
}

fn subscribe(ctx: *anyopaque, sink: ?@import("metacodes-base").wire_v1.ConfigEventSink) void {
    session(ctx).subscribeConfigEvents(sink);
}

fn stop(ctx: *anyopaque) void {
    session(ctx).stopBackgroundWork();
}

fn release(ctx: *anyopaque) void {
    session(ctx).deinit();
}

const Pool = struct {
    gpa: std.mem.Allocator,
    factory: root.SessionFactory,

    fn of(ctx: *anyopaque) *Pool {
        return @ptrCast(@alignCast(ctx));
    }

    fn takeFirst(ctx: *anyopaque) ?host.Session {
        return bind(of(ctx).factory.takeFirst() orelse return null);
    }

    fn preflight(ctx: *anyopaque, gpa: std.mem.Allocator, id: Id, restore: bool, diagnostic: *?[]u8) host.PreflightError!?host.History {
        const files = try of(ctx).factory.preflight(gpa, id, restore, diagnostic) orelse return null;
        gpa.free(files.cwd);
        return .{ .dir = files.dir, .diagnostic = root.SessionFiles.diagnosticAt };
    }

    fn open(ctx: *anyopaque, io: std.Io, id: *const Id, restore: bool) !host.Session {
        const self = of(ctx);
        return bind(try self.factory.open(self.gpa, io, id, restore));
    }

    fn deinit(ctx: *anyopaque) void {
        const self = of(ctx);
        self.factory.deinit(self.gpa);
        self.gpa.destroy(self);
    }
};

pub fn takePool(gpa: std.mem.Allocator, factory: root.SessionFactory) !host.Pool {
    errdefer factory.deinit(gpa);
    const pool = try gpa.create(Pool);
    pool.* = .{ .gpa = gpa, .factory = factory };
    return .{ .ctx = pool, .take_first = Pool.takeFirst, .preflight = Pool.preflight, .open = Pool.open, .release = Pool.deinit };
}
