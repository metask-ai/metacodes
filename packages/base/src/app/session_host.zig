const std = @import("std");
const reports = @import("config_reports.zig");
const inputs = @import("session_inputs.zig");
const wire = @import("../wire_v1.zig");
const SessionId = @import("../util/session_id.zig").SessionId;

pub const PermissionReport = struct {
    pub const Rule = struct {
        decision: []const u8,
        tool: []const u8,
        command_prefix: ?[]const u8,
        path_glob: ?[]const u8,
    };

    pub const Layer = struct {
        source: []const u8,
        allow: []const []const u8,
        ask: []const []const u8,
        deny: []const []const u8,
        additional_directories: []const []const u8,
    };

    rules: ?[]const Rule = null,
    layers: []const Layer = &.{},
    bypass_disabled: bool = false,
    auto_disabled: bool = false,
};

pub const ResumeOptions = struct {
    available: bool,
    state_dir: ?[]const u8,
    sessions_dir: ?[]const u8,
};

pub const ResumedConversation = struct {
    messages: usize,
    route: RouteRestore,
};

pub const RouteRestore = union(enum) {
    kept,
    restored: []const u8,
    unavailable: anyerror,
};

pub const DirectoryAction = enum { follow, restore };

pub const MemorySlot = enum { user, project, local, auto };
pub const MemoryPathError = error{ HomeNotSet, NoWorkingDirectory, AutoMemoryDisabled, NoSpaceLeft };

pub const LocalTools = struct {
    ctx: *anyopaque,
    pending: *const fn (*anyopaque) bool,
    prepare: *const fn (*anyopaque) anyerror!void,
    list: *const fn (*anyopaque, Visit) void,

    pub const Visit = *const fn (Event) void;
    pub const Entry = struct { name: []const u8, description: []const u8 };
    pub const Event = union(enum) {
        registration_failed: anyerror,
        builtin: Entry,
        dynamic: Entry,
    };
};

pub const Terminal = struct {
    session: Session,
    interaction: Interaction,
    commands: @import("session_commands.zig").Commands,
    updates: inputs.Updates,
    graph: @import("kg_commands.zig").Session,
    io: std.Io,
    startup_alert: ?[]const u8,
    startup_notice: ?[]const u8,
};

pub const Interaction = struct {
    ctx: *anyopaque,
    local_tools: LocalTools,
    routes: @import("model_routes.zig").Session,
    providers: @import("provider_commands.zig").Session,
    auth: @import("session_auth.zig").Session,
    accounts: @import("account_catalog.zig").Menu,
    skills: @import("skill_commands.zig").Session,
    terminate_requested: *const fn () bool,
    settings: *const fn (*anyopaque) Settings,
    model_labels: *const fn (*anyopaque) ModelLabels,
    next_step: *const fn (*anyopaque, std.mem.Allocator, @import("../next_step.zig").Advice) anyerror!?[]u8,
    answer_side_query: *const fn (*anyopaque, std.mem.Allocator, []const u8) anyerror![]u8,
    memory_path: *const fn (*anyopaque, MemorySlot, []u8) MemoryPathError![]const u8,
    turn: *const fn (*anyopaque, @import("../util/permission_mode.zig").PermissionMode) inputs.Turn,
    config_report: *const fn (*anyopaque, std.mem.Allocator, reports.Section) error{OutOfMemory}!reports.Report,
    doctor_report: *const fn (*anyopaque) reports.Doctor,
    status: *const fn (*anyopaque) reports.Status,
    write_notice: *const fn (*anyopaque, Notice, *std.Io.Writer) anyerror!void,
    permission_report: *const fn (*anyopaque, std.mem.Allocator) error{OutOfMemory}!PermissionReport,
    cancel: *const fn (*anyopaque) void,
    background: *const fn (*anyopaque) void,
    resume_options: ResumeOptions,
    select_directory: *const fn (*anyopaque, []const u8, DirectoryAction) RouteRestore,
    banner: *const fn (*anyopaque, []u8) reports.Banner,

    pub const Notice = enum { first_start, unbound };

    pub const ModelLabels = struct {
        model: []const u8,
        provider: ?[]const u8,
    };

    pub const Settings = struct {
        cwd: ?[]const u8,
        state_root: []const u8,
        verbose: bool,
        persists: bool,
    };
};

pub const Driver = struct {
    commands: @import("session_commands.zig").Commands,
    updates: inputs.Updates,
    route: inputs.Route,
    abort: *@import("../util/abort.zig").AbortSignal,
    plugin_inventory_json: []u8,
};

pub const Session = struct {
    ctx: *anyopaque,
    id: *const SessionId,
    restore: bool,
    abort: *@import("../util/abort.zig").AbortSignal,
    usage: *@import("../util/usage.zig").UsageTotals,
    format_error: ?[]const u8,
    launch: *const fn (*anyopaque) inputs.Launch,
    release_writer: *const fn (*anyopaque) void,
    remember: *const fn (*anyopaque, []const u8, wire.PermissionChoice) void,
    driver: *const fn (*anyopaque, std.mem.Allocator) anyerror!Driver,
    subscribe: *const fn (*anyopaque, ?wire.ConfigEventSink) void,
    stop: *const fn (*anyopaque) void,
    release: *const fn (*anyopaque) void,
};

pub const History = struct {
    dir: []const u8,
    diagnostic: *const fn ([]const u8, std.mem.Allocator) ?[]u8,
};

pub const PreflightError = error{
    CreateFailed,
    RestoreFailed,
    TranscriptNotFound,
    TranscriptExists,
    UnsupportedTranscriptFormat,
};

pub const Pool = struct {
    ctx: *anyopaque,
    take_first: *const fn (*anyopaque) ?Session,
    preflight: *const fn (*anyopaque, std.mem.Allocator, SessionId, bool, *?[]u8) PreflightError!?History,
    open: *const fn (*anyopaque, std.Io, *const SessionId, bool) anyerror!Session,
    release: *const fn (*anyopaque) void,
};
