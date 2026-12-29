const std = @import("std");
const Preview = @import("metacodes-base").app.startup.Preview;
const sdk = @import("agentcore-sdk");
const process = @import("platform").process;

comptime {
    if (@import("builtin").is_test) _ = @import("agentcore-abi");
}

pub const Input = struct {
    state_dir: []const u8 = "",
    sessions_dir: []const u8 = "",
    release_layout: bool,
    verbose: bool = false,
    quiet_stderr: bool = false,
    preview_bits: u64 = 0,
    builtin_tools: []const []const u8 = &.{},
    enable_teams: bool = false,
    progress_updates: bool = false,
    telemetry_on: bool = false,
    kg_service_executable: []const u8 = "",
    writer_product: []const u8 = "metacodes",
    model_prices: []const sdk.types.ModelPriceV1 = &.{},
};

pub const StartError = error{ UnsupportedAbi, RuntimeRefused };

pub fn ownServiceExecutable(buf: []u8) []const u8 {
    const own = @import("platform").paths.selfExeRealPath(buf) orelse return "";
    if (@import("metacodes-base").app.invocation.isKgServiceCapable() or @import("metacodes-base").util.product_executable.isProductExecutable(own)) return own;
    return "";
}

const max_builtin_tools = 128;

var g_api: ?sdk.Api = null;
var g_runtime: ?*sdk.types.RuntimeHandle = null;
var g_spawn_lock: process.SpawnLock = undefined;
var g_stop_at_exit = false;

extern "c" fn atexit(callback: *const fn () callconv(.c) void) c_int;

pub fn start(input: Input) StartError!void {
    std.debug.assert(g_runtime == null);
    const api = try sdk.Api.discover();
    g_spawn_lock = .{ .lock = api.runtime().lockProcessSpawn(), .unlock = api.runtime().unlockProcessSpawn() };
    process.shareSpawnLock(&g_spawn_lock);
    var modules_buf: [512]u8 = undefined;
    var log_buf: [512]u8 = undefined;
    const log_spec = switch (@import("platform").paths.envRaw("METACODES_LOG", &log_buf)) {
        .value => |spec| spec,
        else => "",
    };
    const log_levels = logLevels(input.verbose, log_spec, &modules_buf);
    const settings: sdk.types.RuntimeSettingsV1 = .{
        .struct_size = @sizeOf(sdk.types.RuntimeSettingsV1),
        .log_level_code = log_levels.code,
        .log_modules = view(log_levels.modules),
        .log_file = view(""),
        .state_dir = view(input.state_dir),
        .model_prices = if (input.model_prices.len == 0) null else input.model_prices.ptr,
        .model_price_count = input.model_prices.len,
        .log_stderr_code = if (input.quiet_stderr) sdk.types.LOG_STDERR_SUPPRESSED else sdk.types.LOG_STDERR_ALLOWED,
        .install_layout_code = if (input.release_layout) sdk.types.INSTALL_LAYOUT_RELEASE else sdk.types.INSTALL_LAYOUT_DEVELOPMENT,
        .signal_policy_code = sdk.types.SIGNAL_POLICY_SIGPIPE_IGNORED,
        .telemetry_code = if (input.telemetry_on) sdk.types.TELEMETRY_ON else sdk.types.TELEMETRY_OFF,
        .kg_service_executable = view(input.kg_service_executable),
        .writer_product = view(input.writer_product),
        .sessions_dir = view(input.sessions_dir),
    };
    var tool_views: [max_builtin_tools]sdk.types.BytesViewV1 = undefined;
    if (input.builtin_tools.len > tool_views.len) return error.RuntimeRefused;
    for (input.builtin_tools, tool_views[0..input.builtin_tools.len]) |name, *slot| slot.* = view(name);
    const config: sdk.types.RuntimeConfigV1 = .{
        .struct_size = @sizeOf(sdk.types.RuntimeConfigV1),
        .reserved0 = 0,
        .builtin_tools = if (input.builtin_tools.len == 0) null else &tool_views,
        .builtin_tool_count = input.builtin_tools.len,
        .host_tools = null,
        .host_tool_count = 0,
        .mcp_servers = null,
        .mcp_server_count = 0,
        .mcp_catalog_limits = null,
        .enable_teams = @intFromBool(input.enable_teams),
        .preview = input.preview_bits,
        .progress_updates = @intFromBool(input.progress_updates),
        .settings = &settings,
    };
    var diagnostic: sdk.types.OwnedBytesV1 = .{ .ptr = null, .len = 0 };
    var runtime: ?*sdk.types.RuntimeHandle = null;
    const status = api.runtime().create()(&config, null, &runtime, &diagnostic);
    defer if (diagnostic.ptr != null) api.bufferRelease()(&diagnostic);
    if (status != sdk.types.STATUS_OK) {
        const text = if (diagnostic.ptr) |ptr| ptr[0..@intCast(diagnostic.len)] else "";
        std.debug.print("error: the agent kernel refused the runtime settings: {s}\n", .{text});
        return error.RuntimeRefused;
    }
    g_api = api;
    g_runtime = runtime;
    if (!g_stop_at_exit) g_stop_at_exit = atexit(stopAtExit) == 0;
}

fn stopAtExit() callconv(.c) void {
    stop();
}

pub const Started = struct { api: sdk.Api, runtime: *sdk.types.RuntimeHandle };

pub fn started() ?Started {
    return .{ .api = g_api orelse return null, .runtime = g_runtime orelse return null };
}

pub fn stop() void {
    const api = g_api orelse return;
    if (!@import("abi_session.zig").retryDeferredCloses()) return;
    var diagnostic: sdk.types.OwnedBytesV1 = .{ .ptr = null, .len = 0 };
    const status = api.runtime().destroy()(g_runtime, &diagnostic);
    defer api.bufferRelease()(&diagnostic);
    if (status != sdk.types.STATUS_OK) {
        const message = if (diagnostic.ptr) |ptr| ptr[0..@intCast(diagnostic.len)] else "";
        std.debug.print("error: the kernel refused Runtime destroy; retaining it: {s}\n", .{message});
        return;
    }
    g_api = null;
    g_runtime = null;
}

pub fn previewBits(features: Preview) u64 {
    var bits: u64 = 0;
    inline for (@typeInfo(Preview).@"struct".fields) |field| {
        if (@field(features, field.name)) bits |= @field(sdk.types, previewConstant(field.name));
    }
    return bits;
}

fn previewConstant(comptime name: []const u8) []const u8 {
    comptime {
        var upper: [name.len]u8 = undefined;
        for (name, 0..) |c, i| upper[i] = std.ascii.toUpper(c);
        const final = upper;
        return "PREVIEW_" ++ &final;
    }
}

const LogLevels = struct { code: u32, modules: []const u8 };

const Level = enum(u32) {
    debug = sdk.types.LOG_LEVEL_DEBUG,
    info = sdk.types.LOG_LEVEL_INFO,
    warn = sdk.types.LOG_LEVEL_WARN,
    @"error" = sdk.types.LOG_LEVEL_ERROR,
};

fn logLevels(verbose: bool, spec: []const u8, modules_buf: []u8) LogLevels {
    const environment: LogLevels = .{ .code = sdk.types.LOG_LEVEL_FROM_ENVIRONMENT, .modules = "" };
    if (!verbose) return environment;
    var default: Level = .@"error";
    var it = std.mem.splitScalar(u8, spec, ',');
    while (it.next()) |entry| {
        const trimmed = std.mem.trim(u8, entry, " \t");
        const colon = std.mem.indexOfScalar(u8, trimmed, ':') orelse {
            if (std.meta.stringToEnum(Level, trimmed)) |bare| default = bare;
            continue;
        };
        if (std.mem.eql(u8, trimmed[0..colon], "*")) {
            if (std.meta.stringToEnum(Level, trimmed[colon + 1 ..])) |level| default = level;
        }
    }
    if (@intFromEnum(default) <= @intFromEnum(Level.info)) return environment;
    var modules: std.Io.Writer = .fixed(modules_buf);
    var filters: usize = 0;
    it.reset();
    while (it.next()) |entry| {
        if (filters == 16) break;
        const trimmed = std.mem.trim(u8, entry, " \t");
        const colon = std.mem.indexOfScalar(u8, trimmed, ':') orelse continue;
        const name = trimmed[0..colon];
        if (name.len == 0 or std.mem.eql(u8, name, "*")) continue;
        if (std.meta.stringToEnum(Level, trimmed[colon + 1 ..]) == null) continue;
        modules.print("{s}{s}", .{ if (filters == 0) "" else ",", trimmed }) catch return environment;
        filters += 1;
    }
    return .{ .code = sdk.types.LOG_LEVEL_INFO, .modules = modules.buffered() };
}

fn view(bytes: []const u8) sdk.types.BytesViewV1 {
    return .{ .ptr = if (bytes.len == 0) null else bytes.ptr, .len = bytes.len };
}

test "verbose raises the kernel's level to info and keeps METACODES_LOG's module filters" {
    var buf: [512]u8 = undefined;
    try std.testing.expectEqual(sdk.types.LOG_LEVEL_FROM_ENVIRONMENT, logLevels(false, "api:debug", &buf).code);
    try std.testing.expectEqual(sdk.types.LOG_LEVEL_FROM_ENVIRONMENT, logLevels(true, "debug,api:warn", &buf).code);
    try std.testing.expectEqual(sdk.types.LOG_LEVEL_FROM_ENVIRONMENT, logLevels(true, "*:info", &buf).code);
    const raised = logLevels(true, "warn, api:debug,bogus,x:loud,*:error,stream:warn", &buf);
    try std.testing.expectEqual(sdk.types.LOG_LEVEL_INFO, raised.code);
    try std.testing.expectEqualStrings("api:debug,stream:warn", raised.modules);
    try std.testing.expectEqualStrings("", logLevels(true, "", &buf).modules);
}

test "each preview feature maps to the ABI bit of the same name" {
    try std.testing.expectEqual(@as(u64, 0), previewBits(.{}));
    try std.testing.expectEqual(sdk.types.PREVIEW_TEAMWORK, previewBits(.{ .teamwork = true }));
    try std.testing.expectEqual(sdk.types.PREVIEW_EXECUTE_CODE | sdk.types.PREVIEW_MONITOR_EVENTS, previewBits(.{ .execute_code = true, .monitor_events = true }));
    try std.testing.expectEqual(sdk.types.PREVIEW_COMMENT_GUARD, previewBits(.{ .comment_guard = true }));
    try std.testing.expectEqual(sdk.types.PREVIEW_BACKGROUND_WATCHDOG, previewBits(.{ .background_watchdog = true }));
    try std.testing.expectEqual(sdk.types.PREVIEW_TASK_EVIDENCE, previewBits(.{ .task_evidence = true }));
    try std.testing.expectEqual(sdk.types.PREVIEW_TASK_VERIFICATION, previewBits(.{ .task_verification = true }));
}
