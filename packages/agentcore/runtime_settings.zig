const std = @import("std");
const wire = @import("metask_agentcore_types");
const base = @import("metacodes-base");
const platform = @import("platform");
const context_caps = @import("metacodes-coding").core.context_caps;
const host_path = @import("host_path.zig");

const log = base.util.log;
const state_root = base.util.state_root;
const pricing = base.util.pricing;
const toolchain = base.util.toolchain;
const pfs = platform.fs;
const sync = platform.sync;

pub const Error = error{
    InvalidSettings,
    VerbatimLogFile,
    VerbatimStateDir,
    VerbatimSessionsDir,
    VerbatimKgServiceExecutable,
    InvalidLogModules,
    InvalidModelPrice,
    InvalidWriterProduct,
    LogFileUnavailable,
    StateRootAlreadyResolved,
    SessionsRootAlreadyResolved,
    SignalPolicyTooLate,
    InstallLayoutAlreadyResolved,
    SettingsAlreadyApplied,
    OutOfMemory,
};

pub fn message(err: Error) []const u8 {
    return switch (err) {
        error.InvalidSettings => "invalid RuntimeSettingsV1",
        error.VerbatimLogFile => host_path.refusal("RuntimeSettingsV1.log_file"),
        error.VerbatimStateDir => host_path.refusal("RuntimeSettingsV1.state_dir"),
        error.VerbatimSessionsDir => host_path.refusal("RuntimeSettingsV1.sessions_dir"),
        error.VerbatimKgServiceExecutable => host_path.refusal("RuntimeSettingsV1.kg_service_executable"),
        error.InvalidLogModules => "RuntimeSettingsV1.log_modules must be comma-separated module:level entries (debug, info, warn, error) and needs a log_level_code",
        error.InvalidModelPrice => "invalid ModelPriceV1: model must be non-empty UTF-8 within the limit and prices finite and non-negative",
        error.InvalidWriterProduct => "RuntimeSettingsV1.writer_product must be valid UTF-8 within the limit and contain no control characters",
        error.LogFileUnavailable => "RuntimeSettingsV1.log_file cannot be opened for appending",
        error.StateRootAlreadyResolved => "RuntimeSettingsV1.state_dir differs from the state root this process already resolved",
        error.SessionsRootAlreadyResolved => "RuntimeSettingsV1.sessions_dir differs from the sessions root this process already resolved",
        error.SignalPolicyTooLate => "RuntimeSettingsV1.signal_policy_code SIGPIPE_IGNORED must reach the library before it creates any I/O; pass it on the first runtime->create",
        error.InstallLayoutAlreadyResolved => "RuntimeSettingsV1.install_layout_code differs from the layout this process already resolved",
        error.SettingsAlreadyApplied => "runtime settings are process-wide and were already applied with different values",
        error.OutOfMemory => "out of memory",
    };
}

const Settings = struct {
    level: ?log.Level,
    modules: []const log.ModuleFilter,
    log_file: []const u8,
    state_dir: []const u8,
    sessions_dir: []const u8,
    kg_service_executable: []const u8,
    writer_product: []const u8,
    prices: []const pricing.ModelPrice,
    stderr_enabled: bool,
    layout: toolchain.Layout,
    sigpipe_ignored: bool,
    telemetry: bool,

    fn eql(a: Settings, b: Settings) bool {
        if (a.level != b.level or a.stderr_enabled != b.stderr_enabled or a.layout != b.layout or
            a.sigpipe_ignored != b.sigpipe_ignored or a.telemetry != b.telemetry) return false;
        if (!std.mem.eql(u8, a.log_file, b.log_file) or !std.mem.eql(u8, a.state_dir, b.state_dir) or
            !std.mem.eql(u8, a.sessions_dir, b.sessions_dir) or
            !std.mem.eql(u8, a.kg_service_executable, b.kg_service_executable) or
            !std.mem.eql(u8, a.writer_product, b.writer_product)) return false;
        if (a.modules.len != b.modules.len or a.prices.len != b.prices.len) return false;
        for (a.modules, b.modules) |x, y| {
            if (x.level != y.level or !std.mem.eql(u8, x.name, y.name)) return false;
        }
        for (a.prices, b.prices) |x, y| {
            if (!std.mem.eql(u8, x.model, y.model) or !std.meta.eql(x.rates, y.rates)) return false;
        }
        return true;
    }
};

var g_mutex: sync.Mutex = .{};
var g_applied: ?Settings = null;
var g_arena_state: std.heap.ArenaAllocator = .init(std.heap.c_allocator);

pub fn apply(raw: *const wire.RuntimeSettingsV1) Error!void {
    var scratch = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer scratch.deinit();
    const candidate = try decode(scratch.allocator(), raw);
    _ = g_mutex.lock();
    defer _ = g_mutex.unlock();
    if (g_applied) |applied| {
        if (applied.eql(candidate)) return;
        return error.SettingsAlreadyApplied;
    }
    if (candidate.sigpipe_ignored and !platform.signal.keepsBrokenPipeIgnored() and platform.signal.ioRestoresBrokenPipe())
        return error.SignalPolicyTooLate;
    const settings = try persist(g_arena_state.allocator(), candidate);
    const log_fd: ?pfs.Fd = if (settings.log_file.len == 0) null else try openLogFile(settings.log_file);
    errdefer if (log_fd) |fd| pfs.close(fd);
    const previous_layout = toolchain.currentLayout();
    toolchain.adoptLayout(settings.layout) catch return error.InstallLayoutAlreadyResolved;
    errdefer toolchain.adoptLayout(previous_layout) catch {};
    if (settings.state_dir.len != 0 or settings.sessions_dir.len != 0)
        state_root.adoptFlagOverrides(settings.state_dir, settings.sessions_dir) catch |err| return switch (err) {
            error.SessionsRootAlreadyResolved => error.SessionsRootAlreadyResolved,
            else => error.StateRootAlreadyResolved,
        };
    log.configure(.{
        .levels = if (settings.level) |level| .{ .default = level, .modules = settings.modules } else null,
        .file_fd = log_fd,
        .stderr_enabled = settings.stderr_enabled,
    });
    if (settings.sigpipe_ignored) platform.signal.ignoreBrokenPipe();
    if (settings.state_dir.len != 0) context_caps.configureStateRoot(settings.state_dir);
    pricing.installConfigured(settings.prices);
    g_applied = settings;
    log.info("agentcore", "runtime settings applied", .{});
}

pub fn telemetryEnabled() bool {
    _ = g_mutex.lock();
    defer _ = g_mutex.unlock();
    const applied = g_applied orelse return false;
    return applied.telemetry;
}

pub fn kgServiceExecutable() []const u8 {
    _ = g_mutex.lock();
    defer _ = g_mutex.unlock();
    const applied = g_applied orelse return "";
    return applied.kg_service_executable;
}

pub const DEFAULT_WRITER_PRODUCT = "metacodes-agentcore";

pub fn stateDirectoryOverride() []const u8 {
    _ = g_mutex.lock();
    defer _ = g_mutex.unlock();
    const applied = g_applied orelse return "";
    return applied.state_dir;
}

pub fn sessionsDirectoryOverride() []const u8 {
    _ = g_mutex.lock();
    defer _ = g_mutex.unlock();
    const applied = g_applied orelse return "";
    return applied.sessions_dir;
}

pub fn writerProduct() []const u8 {
    _ = g_mutex.lock();
    defer _ = g_mutex.unlock();
    const applied = g_applied orelse return DEFAULT_WRITER_PRODUCT;
    return if (applied.writer_product.len > 0) applied.writer_product else DEFAULT_WRITER_PRODUCT;
}

pub fn resetForTest() void {
    _ = g_mutex.lock();
    defer _ = g_mutex.unlock();
    g_applied = null;
}

fn openLogFile(path: []const u8) Error!pfs.Fd {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    if (path.len >= buf.len) return error.LogFileUnavailable;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    const fd = pfs.open(buf[0..path.len :0], .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true }, @as(std.c.mode_t, 0o644));
    if (fd < 0) return error.LogFileUnavailable;
    return fd;
}

fn decode(arena: std.mem.Allocator, raw: *const wire.RuntimeSettingsV1) Error!Settings {
    if (raw.struct_size != @sizeOf(wire.RuntimeSettingsV1)) return error.InvalidSettings;
    const level: ?log.Level = switch (raw.log_level_code) {
        wire.LOG_LEVEL_FROM_ENVIRONMENT => null,
        wire.LOG_LEVEL_DEBUG => .debug,
        wire.LOG_LEVEL_INFO => .info,
        wire.LOG_LEVEL_WARN => .warn,
        wire.LOG_LEVEL_ERROR => .err,
        else => return error.InvalidSettings,
    };
    const modules_spec = try bytes(raw.log_modules);
    if (modules_spec.len > wire.MAX_LOG_MODULES_BYTES_V1) return error.InvalidLogModules;
    if (modules_spec.len != 0 and level == null) return error.InvalidLogModules;
    const modules = log.parseModuleFilters(arena, modules_spec) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidLogModules => return error.InvalidLogModules,
    };
    const log_file = try absolutePath(arena, raw.log_file, error.VerbatimLogFile);
    const state_dir = try absolutePath(arena, raw.state_dir, error.VerbatimStateDir);
    const sessions_dir = try absolutePath(arena, raw.sessions_dir, error.VerbatimSessionsDir);
    const kg_service_executable = try absolutePath(arena, raw.kg_service_executable, error.VerbatimKgServiceExecutable);
    const writer_product = try decodeWriterProduct(raw.writer_product);
    const stderr_enabled = switch (raw.log_stderr_code) {
        wire.LOG_STDERR_ALLOWED => true,
        wire.LOG_STDERR_SUPPRESSED => false,
        else => return error.InvalidSettings,
    };
    const layout: toolchain.Layout = switch (raw.install_layout_code) {
        wire.INSTALL_LAYOUT_DEVELOPMENT => .development,
        wire.INSTALL_LAYOUT_RELEASE => .release,
        else => return error.InvalidSettings,
    };
    const sigpipe_ignored = switch (raw.signal_policy_code) {
        wire.SIGNAL_POLICY_DEFAULT => false,
        wire.SIGNAL_POLICY_SIGPIPE_IGNORED => true,
        else => return error.InvalidSettings,
    };
    const telemetry_enabled = switch (raw.telemetry_code) {
        wire.TELEMETRY_OFF => false,
        wire.TELEMETRY_ON => true,
        else => return error.InvalidSettings,
    };
    return .{
        .level = level,
        .modules = modules,
        .log_file = log_file,
        .state_dir = state_dir,
        .sessions_dir = sessions_dir,
        .kg_service_executable = kg_service_executable,
        .writer_product = writer_product,
        .prices = try decodePrices(arena, raw),
        .stderr_enabled = stderr_enabled,
        .layout = layout,
        .sigpipe_ignored = sigpipe_ignored,
        .telemetry = telemetry_enabled,
    };
}

fn decodePrices(arena: std.mem.Allocator, raw: *const wire.RuntimeSettingsV1) Error![]const pricing.ModelPrice {
    if (raw.model_price_count == 0) return &.{};
    if (raw.model_price_count > wire.MAX_MODEL_PRICES_V1) return error.InvalidSettings;
    const entries = (raw.model_prices orelse return error.InvalidSettings)[0..@intCast(raw.model_price_count)];
    const prices = try arena.alloc(pricing.ModelPrice, entries.len);
    for (entries, prices) |entry, *price| {
        if (entry.struct_size != @sizeOf(wire.ModelPriceV1) or entry.reserved0 != 0 or entry.reserved[0] != 0 or entry.reserved[1] != 0)
            return error.InvalidModelPrice;
        const model = bytes(entry.model) catch return error.InvalidModelPrice;
        if (model.len == 0 or model.len > wire.MAX_MODEL_PRICE_MODEL_BYTES_V1 or !std.unicode.utf8ValidateSlice(model))
            return error.InvalidModelPrice;
        const rates: pricing.Rates = .{
            .input_per_mtok = entry.input_per_mtok,
            .output_per_mtok = entry.output_per_mtok,
            .cache_read_per_mtok = entry.cache_read_per_mtok,
            .cache_write_per_mtok = entry.cache_write_per_mtok,
        };
        inline for (@typeInfo(pricing.Rates).@"struct".fields) |field| {
            const value = @field(rates, field.name);
            if (!std.math.isFinite(value) or value < 0) return error.InvalidModelPrice;
        }
        price.* = .{ .model = model, .rates = rates };
    }
    return prices;
}

fn persist(gpa: std.mem.Allocator, settings: Settings) Error!Settings {
    var copy = settings;
    const modules = try gpa.alloc(log.ModuleFilter, settings.modules.len);
    for (settings.modules, modules) |filter, *owned| owned.* = .{ .name = try gpa.dupe(u8, filter.name), .level = filter.level };
    copy.modules = modules;
    const prices = try gpa.alloc(pricing.ModelPrice, settings.prices.len);
    for (settings.prices, prices) |price, *owned| owned.* = .{ .model = try gpa.dupe(u8, price.model), .rates = price.rates };
    copy.prices = prices;
    copy.log_file = try gpa.dupe(u8, settings.log_file);
    copy.state_dir = try gpa.dupe(u8, settings.state_dir);
    copy.sessions_dir = try gpa.dupe(u8, settings.sessions_dir);
    copy.kg_service_executable = try gpa.dupe(u8, settings.kg_service_executable);
    copy.writer_product = try gpa.dupe(u8, settings.writer_product);
    return copy;
}

fn decodeWriterProduct(v: wire.BytesViewV1) Error![]const u8 {
    const raw = try bytes(v);
    if (raw.len == 0) return "";
    if (raw.len > wire.MAX_WRITER_PRODUCT_BYTES_V1 or !std.unicode.utf8ValidateSlice(raw))
        return error.InvalidWriterProduct;
    for (raw) |b| {
        if (b < 0x20 or b == 0x7f) return error.InvalidWriterProduct;
    }
    return raw;
}

fn bytes(v: wire.BytesViewV1) Error![]const u8 {
    const len = std.math.cast(usize, v.len) orelse return error.InvalidSettings;
    if (len == 0) return "";
    return (v.ptr orelse return error.InvalidSettings)[0..len];
}

fn absolutePath(arena: std.mem.Allocator, v: wire.BytesViewV1, verbatim: Error) Error![]const u8 {
    const raw = try bytes(v);
    if (raw.len == 0) return raw;
    if (raw.len >= std.fs.max_path_bytes or !std.unicode.utf8ValidateSlice(raw) or
        std.mem.indexOfScalar(u8, raw, 0) != null)
        return error.InvalidSettings;
    const path = host_path.plain(arena, raw) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.UnsupportedVerbatimPath => verbatim,
    };
    if (!std.fs.path.isAbsolute(path)) return error.InvalidSettings;
    return path;
}
