const std = @import("std");
const platform_paths = @import("platform").paths;
const platform_signal = @import("platform").signal;
const sync = @import("platform").sync;
const thread = @import("platform").thread;
const net = @import("platform").net;
const abort_util = @import("metacodes-base").util.abort;
const curl_download = @import("metacodes-base").util.curl_download;
const state_root_util = @import("metacodes-base").util.state_root;
const time = @import("metacodes-base").util.time;
const base_version = @import("metacodes-base").version;
const archive_fixture = @import("metacodes-base").util.archive_fixture;
const formal_runtime = @import("metacodes-guard").formal.runtime;
const project_runtime = @import("metacodes-guard").formal.project_harness_runtime;
const kernel_fixtures = @import("metacodes-guard").formal.kernel_test_fixtures;
const build_options = @import("project_harness_build_options");
const bundle = @import("../core/project_rule_bundle.zig");
const lean_config = @import("lean_config.zig");
const lean_installer = @import("lean_installer.zig");

pub const default_budget_ms: u64 = lean_installer.default_total_budget_ms;
pub const default_primary_budget_ms: u64 = lean_installer.default_primary_budget_ms;

pub const Error = error{
    AutoDownloadDisabled,
    ConfigInvalid,
    KernelEnvInvalid,
    KernelStale,
    OutOfMemory,
} || lean_installer.Error;

pub const LoadState = enum {
    missing,
    invalid,
    env,
    adjacent,
};

pub const EnsureResult = enum {
    not_needed,
    ready,
    installed,
};

pub const EnsureOptions = struct {
    prefix_dir: ?[]const u8 = null,
    state_root: []const u8,
    pin_override: ?lean_installer.Pin = null,
    binary_sha256_override: ?[]const u8 = null,
    version_override: ?[]const u8 = null,
    primary_base_override: ?[]const u8 = null,
    fallback_base_override: ?[]const u8 = null,
    use_env_overrides: bool = true,
    total_budget_ms: u64 = default_budget_ms,
    primary_budget_ms: u64 = default_primary_budget_ms,
    abort: ?*const abort_util.AbortSignal = null,
    progress_ctx: ?*const anyopaque = null,
    progress_cb: ?curl_download.ProgressFn = null,
    progress_interval_ms: u64 = curl_download.default_progress_interval_ms,
    inject_fallback_path: bool = true,
    load_override: ?LoadState = null,
};

pub const KernelKind = enum {
    formal,
    project,
};

pub fn detectPrefixDir(buf: *[std.fs.max_path_bytes]u8) ?[]const u8 {
    const exe = platform_paths.selfExeRealPath(buf) orelse return null;
    return state_root_util.prefixOf(exe);
}

pub fn isRefusalError(err: anyerror) bool {
    if (err == error.OutOfMemory) return false;
    inline for (@typeInfo(Error).error_set.?) |field| {
        if (err == @field(Error, field.name)) return true;
    }
    return false;
}

pub fn formatFailure(buf: []u8, err: Error) []const u8 {
    var prefix_buf: [std.fs.max_path_bytes]u8 = undefined;
    return formatFailureIn(buf, err, base_version.semver, detectPrefixDir(&prefix_buf));
}

pub fn formatFailureIn(buf: []u8, err: Error, version: []const u8, prefix_dir: ?[]const u8) []const u8 {
    if (lean_installer.isArchiveUnavailable(err) and lean_installer.isDevelopmentVersion(version)) {
        if (prefix_dir) |prefix| {
            var scratch: [16 * 1024]u8 = undefined;
            var fixed = std.heap.FixedBufferAllocator.init(&scratch);
            if (lean_installer.devInstallCommand(fixed.allocator(), prefix)) |command| {
                if (std.fmt.bufPrint(buf, "{s}{s}", .{ lean_installer.dev_archive_missing_hint, command })) |message| {
                    for (message) |*byte| if (byte.* < 0x20 or byte.* == 0x7f) {
                        byte.* = '?';
                    };
                    return message;
                } else |_| {}
            }
        }
    }
    return switch (err) {
        error.AutoDownloadDisabled => std.fmt.bufPrint(
            buf,
            "Lean component is not installed and auto_download is disabled; run {s}",
            .{lean_installer.install_from_hint},
        ) catch "Lean component is not installed; run metacodes lean install --from <path>",
        error.ConfigInvalid => std.fmt.bufPrint(
            buf,
            "lean_kernel configuration in config.json is invalid; fix it or run {s}",
            .{lean_installer.install_from_hint},
        ) catch "lean_kernel configuration in config.json is invalid; run metacodes lean install --from <path>",
        error.KernelEnvInvalid => "METACODES_LEAN_KERNEL_PATH/SHA256/TIMEOUT_MS is invalid; fix the environment override or run metacodes lean install",
        error.KernelStale => "this metacodes process is older than the install it runs from; restart it to use the installed Lean component",
        error.Timeout => "Lean component download timed out; retry or run metacodes lean install",
        error.Aborted => "Lean component download was cancelled; retry or run metacodes lean install",
        else => lean_installer.errorHint(@errorCast(err)),
    };
}

pub fn formatProgressLine(buf: []u8, received_bytes: u64, total_bytes: u64) []const u8 {
    if (total_bytes > 0) {
        const rec_tenths = tenthsOfMb(received_bytes);
        const tot_tenths = tenthsOfMb(total_bytes);
        return std.fmt.bufPrint(
            buf,
            "Preparing the Lean component ({d}.{d} / {d}.{d} MB)…",
            .{ rec_tenths / 10, rec_tenths % 10, tot_tenths / 10, tot_tenths % 10 },
        ) catch "Preparing the Lean component…";
    }
    return "Preparing the Lean component…";
}

fn tenthsOfMb(bytes: u64) u64 {
    const unit: u64 = 100 * 1024;
    if (bytes == 0) return 0;
    const rounded = (bytes + unit / 2) / unit;
    return if (rounded == 0) 1 else rounded;
}

pub const StderrProgress = struct {
    write_fn: *const fn (ctx: ?*anyopaque, line: []const u8) void = defaultWrite,
    ctx: ?*anyopaque = null,
    announced: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    finished: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    last_emit_ms: std.atomic.Value(i64) = std.atomic.Value(i64).init(0),
    last_bytes: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    min_interval_ms: i64 = 1_000,
    now_ms_fn: *const fn () i64 = time.nowMs,

    fn defaultWrite(_: ?*anyopaque, line: []const u8) void {
        std.debug.print("{s}\n", .{line});
    }

    pub fn callback(raw: ?*const anyopaque, received_bytes: u64, total_bytes: u64) void {
        const self: *StderrProgress = @ptrCast(@alignCast(@constCast(raw orelse return)));
        const now = self.now_ms_fn();
        const is_complete = total_bytes > 0 and received_bytes >= total_bytes;
        if (!self.announced.swap(true, .acq_rel)) {
            self.last_emit_ms.store(now, .release);
            self.last_bytes.store(received_bytes, .release);
            if (is_complete) self.finished.store(true, .release);
        } else if (is_complete) {
            if (self.finished.swap(true, .acq_rel)) return;
            self.last_emit_ms.store(now, .release);
            self.last_bytes.store(received_bytes, .release);
        } else {
            const prev_ms = self.last_emit_ms.load(.acquire);
            if (now - prev_ms < self.min_interval_ms) return;
            const prev_bytes = self.last_bytes.load(.acquire);
            if (received_bytes <= prev_bytes) return;
            self.last_emit_ms.store(now, .release);
            self.last_bytes.store(received_bytes, .release);
        }
        var buf: [160]u8 = undefined;
        const line = formatProgressLine(&buf, received_bytes, total_bytes);
        self.write_fn(self.ctx, line);
    }
};

fn loadState(kind: KernelKind, opts: EnsureOptions) LoadState {
    if (opts.load_override) |state| return state;
    return switch (kind) {
        .formal => switch (formal_runtime.loadConfig()) {
            .missing => .missing,
            .invalid => .invalid,
            .configured => |config| if (config.source == .env) .env else .adjacent,
        },
        .project => switch (project_runtime.loadConfig()) {
            .missing => .missing,
            .invalid => .invalid,
            .configured => |config| if (config.source == .env) .env else .adjacent,
        },
    };
}

fn expectedBinarySha(opts: EnsureOptions) ?[64]u8 {
    if (opts.pin_override) |pin| return pin.binary_sha256;
    const raw = opts.binary_sha256_override orelse build_options.lean_kernel_expected_sha256 orelse return null;
    if (!lean_installer.isLowerHex64(raw)) return null;
    return raw[0..64].*;
}

fn needsRepair(allocator: std.mem.Allocator, io: std.Io, opts: EnsureOptions) error{OutOfMemory}!bool {
    const expected = expectedBinarySha(opts) orelse return false;
    var status = try lean_installer.inspectStatus(allocator, io, .{
        .prefix_dir = opts.prefix_dir,
        .state_root = opts.state_root,
        .expected_sha256 = expected,
    });
    defer status.deinit(allocator);
    return switch (status.kind) {
        .corrupt, .digest_mismatch => true,
        .installed_ok, .not_installed, .env_override => false,
    };
}

fn alreadyInstalled(allocator: std.mem.Allocator, io: std.Io, opts: EnsureOptions) Error!bool {
    const expected = expectedBinarySha(opts) orelse return false;
    var pin: lean_installer.Pin = .{ .version = "", .binary_sha256 = expected };
    if (opts.pin_override) |override| pin.binary_bytes = override.binary_bytes;
    var found = (try lean_installer.locateInstalled(allocator, io, opts.prefix_dir, opts.state_root, pin, opts.inject_fallback_path)) orelse return false;
    found.deinit(allocator);
    return true;
}

const InstalledManifest = struct {
    components: []const struct {
        name: []const u8 = "",
        sha256: []const u8 = "",
    } = &.{},
};

fn installedManifestPin(arena: std.mem.Allocator, io: std.Io, prefix_dir: []const u8) ?[64]u8 {
    const path = std.fs.path.join(arena, &.{ prefix_dir, "manifest.json" }) catch return null;
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1 << 20)) catch return null;
    const manifest = std.json.parseFromSliceLeaky(InstalledManifest, arena, bytes, .{ .ignore_unknown_fields = true }) catch return null;
    for (manifest.components) |component| {
        if (std.mem.eql(u8, component.name, "lean_kernel") and lean_installer.isLowerHex64(component.sha256)) return component.sha256[0..64].*;
    }
    return null;
}

fn refuseStale(arena: std.mem.Allocator, io: std.Io, prefix_dir: ?[]const u8, pin: lean_installer.Pin) Error!void {
    const prefix = prefix_dir orelse return;
    if (prefix.len == 0) return;
    const installed = installedManifestPin(arena, io, prefix) orelse return;
    if (!std.mem.eql(u8, &installed, &pin.binary_sha256)) return error.KernelStale;
}

fn resolvePinFromValues(
    version: []const u8,
    binary_sha_opt: ?[]const u8,
    archive_name_opt: ?[]const u8,
    archive_sha_opt: ?[]const u8,
    archive_bytes_opt: ?u64,
) Error!lean_installer.Pin {
    const sha_raw = binary_sha_opt orelse return error.ArchivePinMissing;
    if (!lean_installer.isLowerHex64(sha_raw)) return error.InvalidArchivePin;
    const archive_name = archive_name_opt orelse return error.ArchivePinMissing;
    const archive_sha_raw = archive_sha_opt orelse return error.ArchivePinMissing;
    const archive_bytes = archive_bytes_opt orelse return error.ArchivePinMissing;
    if (!lean_installer.isLowerHex64(archive_sha_raw) or archive_bytes == 0) return error.InvalidArchivePin;
    const pin = lean_installer.Pin{
        .version = version,
        .binary_sha256 = sha_raw[0..64].*,
        .archive = .{
            .name = archive_name,
            .sha256 = archive_sha_raw[0..64].*,
            .bytes = archive_bytes,
        },
    };
    _ = try lean_installer.validatePin(pin);
    return pin;
}

fn resolvePin(opts: EnsureOptions) Error!lean_installer.Pin {
    if (opts.pin_override) |pin| {
        if (pin.archive == null and pin.alt_archive == null) return error.ArchivePinMissing;
        _ = try lean_installer.validatePin(pin);
        return pin;
    }
    return resolvePinFromValues(
        opts.version_override orelse base_version.semver,
        opts.binary_sha256_override orelse build_options.lean_kernel_expected_sha256,
        build_options.lean_kernel_archive_name,
        build_options.lean_kernel_archive_sha256,
        build_options.lean_kernel_archive_bytes,
    );
}

fn checkPolicyAndPin(arena: std.mem.Allocator, opts: EnsureOptions) Error!lean_installer.Pin {
    const resolved = lean_config.resolve(arena, opts.state_root) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.ConfigInvalid,
    };
    if (!resolved.auto_download) return error.AutoDownloadDisabled;
    return resolvePin(opts);
}

fn ensureKernel(
    allocator: std.mem.Allocator,
    io: std.Io,
    kind: KernelKind,
    opts: EnsureOptions,
) Error!EnsureResult {
    switch (loadState(kind, opts)) {
        .env => return .ready,
        .invalid => return error.KernelEnvInvalid,
        .adjacent => if (!try needsRepair(allocator, io, opts)) return .ready,
        .missing => if (try alreadyInstalled(allocator, io, opts)) return .ready,
    }

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const pin = try checkPolicyAndPin(arena_state.allocator(), opts);
    try refuseStale(arena_state.allocator(), io, opts.prefix_dir, pin);

    var outcome = try lean_installer.ensureInstalled(allocator, io, .{
        .prefix_dir = opts.prefix_dir,
        .state_root = opts.state_root,
        .pin = pin,
        .primary_base_override = opts.primary_base_override,
        .fallback_base_override = opts.fallback_base_override,
        .use_env_overrides = opts.use_env_overrides,
        .total_budget_ms = opts.total_budget_ms,
        .primary_budget_ms = opts.primary_budget_ms,
        .abort = opts.abort,
        .progress_ctx = opts.progress_ctx,
        .progress_cb = opts.progress_cb,
        .progress_interval_ms = opts.progress_interval_ms,
        .inject_fallback_path = opts.inject_fallback_path,
    });
    defer outcome.deinit(allocator);

    return switch (loadState(kind, opts)) {
        .env, .adjacent => if (outcome.status == .installed) .installed else .ready,
        .invalid => error.KernelEnvInvalid,
        .missing => error.BinaryMissingInArchive,
    };
}

pub fn ensureProjectKernel(
    allocator: std.mem.Allocator,
    io: std.Io,
    opts: EnsureOptions,
) Error!EnsureResult {
    return ensureKernel(allocator, io, .project, opts);
}

pub fn ensureFormalKernel(
    allocator: std.mem.Allocator,
    io: std.Io,
    opts: EnsureOptions,
) Error!EnsureResult {
    return ensureKernel(allocator, io, .formal, opts);
}

pub fn ensureForResolvedRules(
    allocator: std.mem.Allocator,
    io: std.Io,
    rules_dir: []const u8,
    opts: EnsureOptions,
) Error!EnsureResult {
    if (!bundle.hasActive(rules_dir)) return .not_needed;
    return ensureKernel(allocator, io, .project, opts);
}

const PrefetchJob = struct {
    prefix_dir: ?[]u8,
    state_root: []u8,
    version: []u8,
    binary_sha256: [64]u8,
    binary_bytes: ?u64,
    archive_name: ?[]u8,
    archive_sha256: ?[64]u8,
    archive_bytes: u64,
    alt_archive_name: ?[]u8,
    alt_archive_sha256: ?[64]u8,
    alt_archive_bytes: u64,
    primary_base_override: ?[]u8,
    fallback_base_override: ?[]u8,
    use_env_overrides: bool,
    total_budget_ms: u64,
    primary_budget_ms: u64,
    inject_fallback_path: bool,
    abort: *const abort_util.AbortSignal,
    running: *std.atomic.Value(bool),

    fn deinit(self: *PrefetchJob, allocator: std.mem.Allocator) void {
        if (self.prefix_dir) |p| allocator.free(p);
        allocator.free(self.state_root);
        allocator.free(self.version);
        if (self.archive_name) |n| allocator.free(n);
        if (self.alt_archive_name) |n| allocator.free(n);
        if (self.primary_base_override) |p| allocator.free(p);
        if (self.fallback_base_override) |p| allocator.free(p);
        allocator.destroy(self);
    }

    fn toPin(self: *const PrefetchJob) lean_installer.Pin {
        return .{
            .version = self.version,
            .binary_sha256 = self.binary_sha256,
            .binary_bytes = self.binary_bytes,
            .archive = if (self.archive_name) |name| .{
                .name = name,
                .sha256 = self.archive_sha256.?,
                .bytes = self.archive_bytes,
            } else null,
            .alt_archive = if (self.alt_archive_name) |name| .{
                .name = name,
                .sha256 = self.alt_archive_sha256.?,
                .bytes = self.alt_archive_bytes,
            } else null,
        };
    }
};

fn dupOpt(allocator: std.mem.Allocator, value: ?[]const u8) error{OutOfMemory}!?[]u8 {
    return if (value) |v| try allocator.dupe(u8, v) else null;
}

fn runPrefetch(job: *PrefetchJob) void {
    const allocator = std.heap.page_allocator;
    defer {
        job.running.store(false, .release);
        job.deinit(allocator);
    }
    var threaded = platform_signal.threadedIo(allocator, .{});
    defer threaded.deinit();
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    refuseStale(arena_state.allocator(), threaded.io(), job.prefix_dir, job.toPin()) catch return;
    var outcome = lean_installer.ensureInstalled(allocator, threaded.io(), .{
        .prefix_dir = job.prefix_dir,
        .state_root = job.state_root,
        .pin = job.toPin(),
        .primary_base_override = job.primary_base_override,
        .fallback_base_override = job.fallback_base_override,
        .use_env_overrides = job.use_env_overrides,
        .total_budget_ms = job.total_budget_ms,
        .primary_budget_ms = job.primary_budget_ms,
        .abort = job.abort,
        .inject_fallback_path = job.inject_fallback_path,
    }) catch return;
    outcome.deinit(allocator);
}

pub const Prefetcher = struct {
    mutex: sync.Mutex = .{},
    handle: ?std.Thread = null,
    abort: abort_util.AbortSignal = abort_util.AbortSignal.init(),
    running: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    pub fn isRunning(self: *const Prefetcher) bool {
        return self.running.load(.acquire);
    }

    pub fn startForResolvedRules(self: *Prefetcher, rules_dir: []const u8, opts: EnsureOptions) bool {
        var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena_state.deinit();
        if (!bundle.hasActive(rules_dir)) return false;
        switch (loadState(.project, opts)) {
            .missing, .adjacent => {},
            .env, .invalid => return false,
        }
        const pin = checkPolicyAndPin(arena_state.allocator(), opts) catch return false;

        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.handle != null) {
            if (!self.running.load(.acquire)) {
                const finished = self.handle.?;
                self.handle = null;
                finished.join();
            } else {
                return false;
            }
        }

        const allocator = std.heap.page_allocator;
        const job = allocator.create(PrefetchJob) catch return false;
        job.* = .{
            .prefix_dir = dupOpt(allocator, opts.prefix_dir) catch {
                allocator.destroy(job);
                return false;
            },
            .state_root = allocator.dupe(u8, opts.state_root) catch {
                if (job.prefix_dir) |p| allocator.free(p);
                allocator.destroy(job);
                return false;
            },
            .version = allocator.dupe(u8, pin.version) catch {
                if (job.prefix_dir) |p| allocator.free(p);
                allocator.free(job.state_root);
                allocator.destroy(job);
                return false;
            },
            .binary_sha256 = pin.binary_sha256,
            .binary_bytes = pin.binary_bytes,
            .archive_name = null,
            .archive_sha256 = null,
            .archive_bytes = 0,
            .alt_archive_name = null,
            .alt_archive_sha256 = null,
            .alt_archive_bytes = 0,
            .primary_base_override = null,
            .fallback_base_override = null,
            .use_env_overrides = opts.use_env_overrides,
            .total_budget_ms = opts.total_budget_ms,
            .primary_budget_ms = opts.primary_budget_ms,
            .inject_fallback_path = opts.inject_fallback_path,
            .abort = &self.abort,
            .running = &self.running,
        };
        if (pin.archive) |arch| {
            job.archive_name = allocator.dupe(u8, arch.name) catch {
                job.deinit(allocator);
                return false;
            };
            job.archive_sha256 = arch.sha256;
            job.archive_bytes = arch.bytes;
        }
        if (pin.alt_archive) |arch| {
            job.alt_archive_name = allocator.dupe(u8, arch.name) catch {
                job.deinit(allocator);
                return false;
            };
            job.alt_archive_sha256 = arch.sha256;
            job.alt_archive_bytes = arch.bytes;
        }
        job.primary_base_override = dupOpt(allocator, opts.primary_base_override) catch {
            job.deinit(allocator);
            return false;
        };
        job.fallback_base_override = dupOpt(allocator, opts.fallback_base_override) catch {
            job.deinit(allocator);
            return false;
        };

        self.abort.reset();
        self.running.store(true, .release);
        const handle = thread.spawn(.io_worker, runPrefetch, .{job}) catch {
            self.running.store(false, .release);
            job.deinit(allocator);
            return false;
        };
        self.handle = handle;
        return true;
    }

    pub fn join(self: *Prefetcher) void {
        self.mutex.lock();
        const handle = self.handle;
        self.handle = null;
        self.mutex.unlock();
        if (handle) |h| h.join();
    }

    pub fn deinit(self: *Prefetcher) void {
        self.abort.abort(.user_interrupt);
        self.join();
    }
};

const testing = std.testing;

fn sha256Hex(bytes: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

const TestBundle = struct {
    archive_name: []const u8,
    archive_bytes: []u8,
    pin: lean_installer.Pin,
};

fn buildTestBundle(arena: std.mem.Allocator, version: []const u8, binary_data: []const u8) !TestBundle {
    const bin_sha = sha256Hex(binary_data);
    const root = try std.fmt.allocPrint(arena, "metacodes-lean-kernel-{s}-test", .{version});
    const archive_name = try std.fmt.allocPrint(arena, "{s}.tar.gz", .{root});
    const root_dir = try std.fmt.allocPrint(arena, "{s}/", .{root});
    const libexec_dir = try std.fmt.allocPrint(arena, "{s}/libexec/", .{root});
    const mc_dir = try std.fmt.allocPrint(arena, "{s}/libexec/metacodes/", .{root});
    const bin_member = try std.fmt.allocPrint(arena, "{s}/libexec/metacodes/{s}", .{ root, lean_installer.kernel_binary_name });
    const manifest = try kernel_fixtures.leanKernelManifest(arena, &bin_sha, binary_data.len);
    const receipt = try kernel_fixtures.leanKernelBuildReceipt(arena, manifest, &bin_sha);

    const members = [_]archive_fixture.Member{
        .{ .name = root_dir, .kind = .directory },
        .{ .name = libexec_dir, .kind = .directory },
        .{ .name = mc_dir, .kind = .directory },
        .{ .name = bin_member, .kind = .executable, .data = binary_data },
        .{ .name = try std.fmt.allocPrint(arena, "{s}.provenance.json", .{bin_member}), .data = manifest },
        .{ .name = try std.fmt.allocPrint(arena, "{s}.build-receipt.json", .{bin_member}), .data = receipt },
    };
    const archive_bytes = try archive_fixture.tarGz(arena, &members);
    return .{
        .archive_name = archive_name,
        .archive_bytes = archive_bytes,
        .pin = .{
            .version = version,
            .binary_sha256 = bin_sha,
            .binary_bytes = binary_data.len,
            .archive = .{
                .name = archive_name,
                .sha256 = sha256Hex(archive_bytes),
                .bytes = archive_bytes.len,
            },
        },
    };
}

const ServerMode = enum { ok, fail_500, slow, tampered };

const TriggerTestServer = struct {
    listener: net.Listener,
    stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    requests: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    hit_mu: sync.Mutex = .{},
    hit_cond: sync.Condition = .{},
    slow_hits: u32 = 0,
    thread_handle: ?std.Thread = null,
    mode: ServerMode,
    bytes: []const u8,

    fn start(self: *TriggerTestServer) !void {
        self.listener = try net.listenLoopback(0, 16);
        self.thread_handle = try thread.spawn(.waiter, serve, .{self});
    }

    fn deinit(self: *TriggerTestServer) void {
        self.stop.store(true, .release);
        self.hit_mu.lock();
        self.hit_cond.broadcast();
        self.hit_mu.unlock();
        if (net.connectLoopback(self.listener.port)) |s| net.closeSocket(s) else |_| {}
        if (self.thread_handle) |t| t.join();
        net.closeSocket(self.listener.sock);
    }

    fn waitForSlowHit(self: *TriggerTestServer, timeout_ns: u64) bool {
        self.hit_mu.lock();
        defer self.hit_mu.unlock();
        while (self.slow_hits == 0 and !self.stop.load(.acquire)) {
            if (!self.hit_cond.timedWait(&self.hit_mu, timeout_ns)) break;
        }
        return self.slow_hits > 0;
    }

    fn serve(self: *TriggerTestServer) void {
        while (!self.stop.load(.acquire)) {
            const conn = net.acceptConn(self.listener.sock) orelse continue;
            defer net.closeSocket(conn);
            if (self.stop.load(.acquire)) return;
            net.setRecvTimeoutMs(conn, 2000);
            var req_buf: [2048]u8 = undefined;
            const n = net.recv(conn, &req_buf);
            if (n <= 0) continue;
            _ = self.requests.fetchAdd(1, .monotonic);
            var hdr_buf: [256]u8 = undefined;
            switch (self.mode) {
                .ok => {
                    const hdr = std.fmt.bufPrint(&hdr_buf, "HTTP/1.1 200 OK\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{self.bytes.len}) catch return;
                    sendAll(conn, hdr);
                    sendAll(conn, self.bytes);
                },
                .fail_500 => {
                    sendAll(conn, "HTTP/1.1 500 Internal Server Error\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
                },
                .tampered => {
                    const hdr = std.fmt.bufPrint(&hdr_buf, "HTTP/1.1 200 OK\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{self.bytes.len}) catch return;
                    sendAll(conn, hdr);
                    if (self.bytes.len > 0) {
                        var copy_buf: [1]u8 = .{self.bytes[0] ^ 0xff};
                        sendAll(conn, &copy_buf);
                        if (self.bytes.len > 1) sendAll(conn, self.bytes[1..]);
                    }
                },
                .slow => {
                    self.hit_mu.lock();
                    self.slow_hits += 1;
                    self.hit_cond.broadcast();
                    self.hit_mu.unlock();
                    sendAll(conn, "HTTP/1.1 200 OK\r\nContent-Length: 64\r\nConnection: close\r\n\r\npart");
                    var waited: u32 = 0;
                    while (waited < 10_000 and !self.stop.load(.acquire)) : (waited += 50) {
                        if (net.pollReadable(conn, 50)) {
                            var drain: [64]u8 = undefined;
                            if (net.recv(conn, &drain) <= 0) break;
                        }
                    }
                },
            }
        }
    }

    fn sendAll(conn: net.Socket, data: []const u8) void {
        var off: usize = 0;
        while (off < data.len) {
            const n = net.send(conn, data[off..]);
            if (n <= 0) return;
            off += @intCast(n);
        }
    }
};

fn clearKernelEnv() void {
    platform_paths.setEnvUtf8("METACODES_LEAN_KERNEL_PATH", null) catch {};
    platform_paths.setEnvUtf8("METACODES_LEAN_KERNEL_SHA256", null) catch {};
    platform_paths.setEnvUtf8("METACODES_LEAN_KERNEL_TIMEOUT_MS", null) catch {};
    platform_paths.setEnvUtf8(lean_config.env_auto_download, null) catch {};
    platform_paths.setEnvUtf8(lean_installer.env_primary_base, null) catch {};
    platform_paths.setEnvUtf8(lean_installer.env_fallback_base, null) catch {};
}

fn ensureForStateRootRulesForTest(allocator: std.mem.Allocator, io: std.Io, opts: EnsureOptions) Error!EnsureResult {
    const rules_dir = std.fs.path.join(allocator, &.{ opts.state_root, "project-rules" }) catch return error.OutOfMemory;
    defer allocator.free(rules_dir);
    return ensureForResolvedRules(allocator, io, rules_dir, opts);
}

fn startForStateRootRulesForTest(prefetcher: *Prefetcher, opts: EnsureOptions) bool {
    if (opts.state_root.len == 0) return false;
    const rules_dir = std.fs.path.join(testing.allocator, &.{ opts.state_root, "project-rules" }) catch return false;
    defer testing.allocator.free(rules_dir);
    return prefetcher.startForResolvedRules(rules_dir, opts);
}

fn writeActivePointer(io: std.Io, tmp: *testing.TmpDir) !void {
    try tmp.dir.createDirPath(io, "project-rules");
    try tmp.dir.writeFile(io, .{ .sub_path = "project-rules/active.json", .data = "{}" });
}

test "no active project rules performs zero requests and spawns no prefetch" {
    clearKernelEnv();
    defer clearKernelEnv();

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    const test_bundle = try buildTestBundle(arena, base_version.semver, "lean-trigger-no-rules");

    var server = TriggerTestServer{ .listener = undefined, .mode = .ok, .bytes = test_bundle.archive_bytes };
    try server.start();
    defer server.deinit();
    const base = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}", .{server.listener.port});

    const opts = EnsureOptions{
        .prefix_dir = root,
        .state_root = root,
        .pin_override = test_bundle.pin,
        .primary_base_override = base,
        .fallback_base_override = base,
        .use_env_overrides = false,
        .inject_fallback_path = false,
    };

    try testing.expectEqual(EnsureResult.not_needed, try ensureForStateRootRulesForTest(testing.allocator, testing.io, opts));
    var prefetcher = Prefetcher{};
    defer prefetcher.deinit();
    try testing.expect(!startForStateRootRulesForTest(&prefetcher, opts));
    try testing.expectEqual(@as(u32, 0), server.requests.load(.acquire));
}

test "active rules trigger silent prefetch and blocking wait downloads cleanly" {
    clearKernelEnv();
    defer clearKernelEnv();

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeActivePointer(testing.io, &tmp);
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    const prefix = try std.fs.path.join(arena, &.{ root, "prefix" });
    const state = try std.fs.path.join(arena, &.{ root, "state" });
    try std.Io.Dir.cwd().createDirPath(testing.io, prefix);
    try std.Io.Dir.cwd().createDirPath(testing.io, state);
    const rules_dir = try std.fs.path.join(arena, &.{ state, "project-rules" });
    try std.Io.Dir.cwd().createDirPath(testing.io, rules_dir);
    const active_file = try std.fs.path.join(arena, &.{ rules_dir, "active.json" });
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = active_file, .data = "{}" });

    const test_bundle = try buildTestBundle(arena, base_version.semver, "lean-trigger-prefetch");
    var server = TriggerTestServer{ .listener = undefined, .mode = .ok, .bytes = test_bundle.archive_bytes };
    try server.start();
    defer server.deinit();
    const base = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}", .{server.listener.port});

    var prefetcher = Prefetcher{};
    const started = startForStateRootRulesForTest(&prefetcher, .{
        .prefix_dir = prefix,
        .state_root = state,
        .pin_override = test_bundle.pin,
        .primary_base_override = base,
        .fallback_base_override = base,
        .use_env_overrides = false,
        .inject_fallback_path = false,
    });
    try testing.expect(started);
    prefetcher.join();
    prefetcher.deinit();

    const expected_bin = try std.fs.path.join(arena, &.{ prefix, "libexec", "metacodes", lean_installer.kernel_binary_name });
    _ = try std.Io.Dir.cwd().statFile(testing.io, expected_bin, .{});
    try testing.expect(server.requests.load(.acquire) >= 1);
}

test "auto_download false and missing archive pin fail closed with zero requests" {
    clearKernelEnv();
    defer clearKernelEnv();

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeActivePointer(testing.io, &tmp);
    try tmp.dir.writeFile(ioOrDefault(), .{ .sub_path = "config.json", .data = "{\"lean_kernel\":{\"auto_download\":false}}" });
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    const test_bundle = try buildTestBundle(arena, base_version.semver, "lean-trigger-disabled");

    var server = TriggerTestServer{ .listener = undefined, .mode = .ok, .bytes = test_bundle.archive_bytes };
    try server.start();
    defer server.deinit();
    const base = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}", .{server.listener.port});

    const disabled_opts = EnsureOptions{
        .prefix_dir = root,
        .state_root = root,
        .pin_override = test_bundle.pin,
        .primary_base_override = base,
        .fallback_base_override = base,
        .use_env_overrides = false,
        .inject_fallback_path = false,
    };
    try testing.expectError(error.AutoDownloadDisabled, ensureForStateRootRulesForTest(testing.allocator, testing.io, disabled_opts));
    var msg_buf: [256]u8 = undefined;
    try testing.expect(std.mem.indexOf(u8, formatFailure(&msg_buf, error.AutoDownloadDisabled), "lean install --from") != null);

    try platform_paths.setEnvUtf8(lean_config.env_auto_download, "0");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "config.json", .data = "{\"lean_kernel\":{\"auto_download\":true}}" });
    try testing.expectError(error.AutoDownloadDisabled, ensureProjectKernel(testing.allocator, testing.io, disabled_opts));

    try platform_paths.setEnvUtf8(lean_config.env_auto_download, "1");
    try testing.expectError(error.ArchivePinMissing, ensureProjectKernel(testing.allocator, testing.io, .{
        .prefix_dir = root,
        .state_root = root,
        .pin_override = null,
        .binary_sha256_override = test_bundle.pin.binary_sha256[0..],
        .primary_base_override = base,
        .fallback_base_override = base,
        .use_env_overrides = false,
        .inject_fallback_path = false,
    }));
    try testing.expect(std.mem.indexOf(u8, formatFailure(&msg_buf, error.ArchivePinMissing), "lean install --from") != null);
    try testing.expectEqual(@as(u32, 0), server.requests.load(.acquire));
}

fn ioOrDefault() std.Io {
    return testing.io;
}

test "timeout, abort, http failure, and tampered archive all fail closed" {
    clearKernelEnv();
    defer clearKernelEnv();

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeActivePointer(testing.io, &tmp);
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    const test_bundle = try buildTestBundle(arena, base_version.semver, "lean-trigger-fail-closed");

    {
        var server = TriggerTestServer{ .listener = undefined, .mode = .slow, .bytes = test_bundle.archive_bytes };
        try server.start();
        defer server.deinit();
        const base = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}", .{server.listener.port});
        const err = ensureForStateRootRulesForTest(testing.allocator, testing.io, .{
            .prefix_dir = root,
            .state_root = root,
            .pin_override = test_bundle.pin,
            .primary_base_override = base,
            .fallback_base_override = base,
            .use_env_overrides = false,
            .total_budget_ms = 250,
            .primary_budget_ms = 125,
            .inject_fallback_path = false,
        });
        try testing.expectError(error.Timeout, err);
    }

    {
        var server = TriggerTestServer{ .listener = undefined, .mode = .slow, .bytes = test_bundle.archive_bytes };
        try server.start();
        defer server.deinit();
        const base = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}", .{server.listener.port});
        var sig = abort_util.AbortSignal.init();
        const CancelCtx = struct {
            srv: *TriggerTestServer,
            abort_sig: *abort_util.AbortSignal,
            fn run(ctx: *@This()) void {
                if (ctx.srv.waitForSlowHit(5 * std.time.ns_per_s)) {
                    ctx.abort_sig.abort(.user_interrupt);
                }
            }
        };
        var cancel_ctx = CancelCtx{ .srv = &server, .abort_sig = &sig };
        const canceller = try thread.spawn(.waiter, CancelCtx.run, .{&cancel_ctx});
        defer canceller.join();
        const err = ensureForStateRootRulesForTest(testing.allocator, testing.io, .{
            .prefix_dir = root,
            .state_root = root,
            .pin_override = test_bundle.pin,
            .primary_base_override = base,
            .fallback_base_override = base,
            .use_env_overrides = false,
            .total_budget_ms = 5_000,
            .primary_budget_ms = 2_500,
            .abort = &sig,
            .inject_fallback_path = false,
        });
        try testing.expectError(error.Aborted, err);
    }

    {
        var server = TriggerTestServer{ .listener = undefined, .mode = .fail_500, .bytes = test_bundle.archive_bytes };
        try server.start();
        defer server.deinit();
        const base = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}", .{server.listener.port});
        const res = ensureForStateRootRulesForTest(testing.allocator, testing.io, .{
            .prefix_dir = root,
            .state_root = root,
            .pin_override = test_bundle.pin,
            .primary_base_override = base,
            .fallback_base_override = base,
            .use_env_overrides = false,
            .total_budget_ms = 5_000,
            .primary_budget_ms = 2_000,
            .inject_fallback_path = false,
        });
        try testing.expect(std.meta.isError(res));
    }

    {
        var server = TriggerTestServer{ .listener = undefined, .mode = .tampered, .bytes = test_bundle.archive_bytes };
        try server.start();
        defer server.deinit();
        const base = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}", .{server.listener.port});
        const res = ensureForStateRootRulesForTest(testing.allocator, testing.io, .{
            .prefix_dir = root,
            .state_root = root,
            .pin_override = test_bundle.pin,
            .primary_base_override = base,
            .fallback_base_override = base,
            .use_env_overrides = false,
            .total_budget_ms = 5_000,
            .primary_budget_ms = 2_000,
            .inject_fallback_path = false,
        });
        try testing.expectError(error.DigestMismatch, res);
    }
}

test "StderrProgress formats single-line output and throttles updates" {
    const Clock = struct {
        var now_ms: i64 = 10_000;
        fn now() i64 {
            return now_ms;
        }
    };
    const Capture = struct {
        count: usize = 0,
        last: [160]u8 = undefined,
        last_len: usize = 0,
        fn write(ctx: ?*anyopaque, line: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.count += 1;
            const n = @min(line.len, self.last.len);
            @memcpy(self.last[0..n], line[0..n]);
            self.last_len = n;
        }
    };
    Clock.now_ms = 10_000;
    var cap = Capture{};
    var prog = StderrProgress{ .write_fn = Capture.write, .ctx = &cap, .min_interval_ms = 1_000, .now_ms_fn = Clock.now };
    StderrProgress.callback(&prog, 512 * 1024, 2048 * 1024);
    try testing.expectEqual(@as(usize, 1), cap.count);
    Clock.now_ms = 10_500;
    StderrProgress.callback(&prog, 700 * 1024, 2048 * 1024);
    try testing.expectEqual(@as(usize, 1), cap.count);
    Clock.now_ms = 11_000;
    StderrProgress.callback(&prog, 512 * 1024, 2048 * 1024);
    try testing.expectEqual(@as(usize, 1), cap.count);
    StderrProgress.callback(&prog, 1024 * 1024, 2048 * 1024);
    try testing.expectEqual(@as(usize, 2), cap.count);
    Clock.now_ms = 11_200;
    StderrProgress.callback(&prog, 2048 * 1024, 2048 * 1024);
    try testing.expectEqual(@as(usize, 3), cap.count);
    Clock.now_ms = 12_500;
    StderrProgress.callback(&prog, 2048 * 1024, 2048 * 1024);
    try testing.expectEqual(@as(usize, 3), cap.count);
    const line = cap.last[0..cap.last_len];
    try testing.expect(std.mem.indexOfScalar(u8, line, '\n') == null);
    try testing.expectEqualStrings("Preparing the Lean component (2.0 / 2.0 MB)…", line);
}

test "isRefusalError matches Lean refusal errors and excludes OOM and unrelated errors" {
    try testing.expect(isRefusalError(error.AutoDownloadDisabled));
    try testing.expect(isRefusalError(error.ArchivePinMissing));
    try testing.expect(isRefusalError(error.Timeout));
    try testing.expect(isRefusalError(error.Aborted));
    try testing.expect(isRefusalError(error.DigestMismatch));
    try testing.expect(!isRefusalError(error.OutOfMemory));
    try testing.expect(!isRefusalError(error.JournalBusy));
}

test "resolvePinFromValues reads injected build archive pin and rejects partial or invalid pins" {
    const bin_sha = "a" ** 64;
    const arc_sha = "b" ** 64;
    const pin = try resolvePinFromValues(
        "0.19.0",
        bin_sha,
        "metacodes-lean-kernel-0.19.0-aarch64-macos.tar.xz",
        arc_sha,
        1309828,
    );
    try testing.expectEqualStrings("0.19.0", pin.version);
    try testing.expectEqualStrings(bin_sha, &pin.binary_sha256);
    try testing.expect(pin.archive != null);
    try testing.expectEqualStrings("metacodes-lean-kernel-0.19.0-aarch64-macos.tar.xz", pin.archive.?.name);
    try testing.expectEqualStrings(arc_sha, &pin.archive.?.sha256);
    try testing.expectEqual(@as(u64, 1309828), pin.archive.?.bytes);

    try testing.expectError(error.ArchivePinMissing, resolvePinFromValues("0.19.0", null, "a.tar.xz", arc_sha, 10));
    try testing.expectError(error.ArchivePinMissing, resolvePinFromValues("0.19.0", bin_sha, null, arc_sha, 10));
    try testing.expectError(error.ArchivePinMissing, resolvePinFromValues("0.19.0", bin_sha, "a.tar.xz", null, 10));
    try testing.expectError(error.ArchivePinMissing, resolvePinFromValues("0.19.0", bin_sha, "a.tar.xz", arc_sha, null));
    try testing.expectError(error.InvalidArchivePin, resolvePinFromValues("0.19.0", "bad", "a.tar.xz", arc_sha, 10));
    try testing.expectError(error.InvalidArchivePin, resolvePinFromValues("0.19.0", bin_sha, "../evil.tar.xz", arc_sha, 10));
    try testing.expectError(error.InvalidArchivePin, resolvePinFromValues("0.19.0", bin_sha, "a.tar.xz", "bad", 10));
    try testing.expectError(error.InvalidArchivePin, resolvePinFromValues("0.19.0", bin_sha, "a.tar.xz", arc_sha, 0));
}

fn placeInstalledKernel(arena: std.mem.Allocator, prefix: []const u8, binary_data: []const u8, sidecar_data: []const u8) ![]const u8 {
    const dir = try std.fs.path.join(arena, &.{ prefix, "libexec", "metacodes" });
    try std.Io.Dir.cwd().createDirPath(testing.io, dir);
    const bin = try std.fs.path.join(arena, &.{ dir, lean_installer.kernel_binary_name });
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = bin, .data = binary_data });
    const bin_sha = sha256Hex(sidecar_data);
    const manifest = try kernel_fixtures.leanKernelManifest(arena, &bin_sha, sidecar_data.len);
    const receipt = try kernel_fixtures.leanKernelBuildReceipt(arena, manifest, &bin_sha);
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = try std.fmt.allocPrint(arena, "{s}.provenance.json", .{bin}), .data = manifest });
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = try std.fmt.allocPrint(arena, "{s}.build-receipt.json", .{bin}), .data = receipt });
    return bin;
}

fn prefixStatus(prefix: []const u8, state: []const u8, pin: lean_installer.Pin) !lean_installer.StatusKind {
    var status = try lean_installer.inspectStatus(testing.allocator, testing.io, .{
        .prefix_dir = prefix,
        .state_root = state,
        .expected_sha256 = pin.binary_sha256,
    });
    defer status.deinit(testing.allocator);
    return status.kind;
}

test "an installed Lean kernel that no longer matches the pin is reinstalled by the next ensure, a matching one is reused without a request" {
    clearKernelEnv();
    defer clearKernelEnv();

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    const state = try std.fs.path.join(arena, &.{ root, "state" });
    try std.Io.Dir.cwd().createDirPath(testing.io, try std.fs.path.join(arena, &.{ state, "project-rules" }));
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = try std.fs.path.join(arena, &.{ state, "project-rules", "active.json" }), .data = "{}" });

    const new_kernel = "lean-trigger-new-pin";
    const test_bundle = try buildTestBundle(arena, base_version.semver, new_kernel);
    var server = TriggerTestServer{ .listener = undefined, .mode = .ok, .bytes = test_bundle.archive_bytes };
    try server.start();
    defer server.deinit();
    const base = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}", .{server.listener.port});

    const Case = struct { name: []const u8, binary: []const u8, sidecar: []const u8, before: lean_installer.StatusKind };
    const cases = [_]Case{
        .{ .name = "older-pin", .binary = "lean-trigger-old-pin", .sidecar = "lean-trigger-old-pin", .before = .digest_mismatch },
        .{ .name = "appended", .binary = new_kernel ++ "xx", .sidecar = new_kernel, .before = .corrupt },
    };
    for (cases) |case| {
        const prefix = try std.fs.path.join(arena, &.{ root, case.name });
        const bin = try placeInstalledKernel(arena, prefix, case.binary, case.sidecar);
        try testing.expectEqual(case.before, try prefixStatus(prefix, state, test_bundle.pin));
        const before_requests = server.requests.load(.acquire);
        const opts = EnsureOptions{
            .prefix_dir = prefix,
            .state_root = state,
            .pin_override = test_bundle.pin,
            .primary_base_override = base,
            .fallback_base_override = base,
            .use_env_overrides = false,
            .inject_fallback_path = false,
            .load_override = .adjacent,
        };
        try testing.expectEqual(EnsureResult.installed, try ensureForStateRootRulesForTest(testing.allocator, testing.io, opts));
        try testing.expect(server.requests.load(.acquire) > before_requests);
        try testing.expectEqual(lean_installer.StatusKind.installed_ok, try prefixStatus(prefix, state, test_bundle.pin));
        const bytes = try std.Io.Dir.cwd().readFileAlloc(testing.io, bin, arena, .limited(1024));
        try testing.expectEqualStrings(new_kernel, bytes);

        const after_requests = server.requests.load(.acquire);
        try testing.expectEqual(EnsureResult.ready, try ensureForStateRootRulesForTest(testing.allocator, testing.io, opts));
        try testing.expectEqual(after_requests, server.requests.load(.acquire));
    }
}

test "a process whose pin differs from the pin its install's manifest names does not repair the Lean kernel and fails closed" {
    clearKernelEnv();
    defer clearKernelEnv();

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    const prefix = try std.fs.path.join(arena, &.{ root, "prefix" });
    const state = try std.fs.path.join(arena, &.{ root, "state" });
    try std.Io.Dir.cwd().createDirPath(testing.io, state);

    const old_bundle = try buildTestBundle(arena, base_version.semver, "lean-trigger-running-pin");
    const installed_kernel = "lean-trigger-installed-pin";
    const bin = try placeInstalledKernel(arena, prefix, installed_kernel, installed_kernel);
    const manifest = try std.fmt.allocPrint(arena, "{{\"schema_version\":2,\"components\":[{{\"name\":\"lean_kernel\",\"sha256\":\"{s}\",\"delivery\":\"on_demand\"}}]}}", .{&sha256Hex(installed_kernel)});
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = try std.fs.path.join(arena, &.{ prefix, "manifest.json" }), .data = manifest });

    var server = TriggerTestServer{ .listener = undefined, .mode = .ok, .bytes = old_bundle.archive_bytes };
    try server.start();
    defer server.deinit();
    const base = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}", .{server.listener.port});

    try testing.expectError(error.KernelStale, ensureProjectKernel(testing.allocator, testing.io, .{
        .prefix_dir = prefix,
        .state_root = state,
        .pin_override = old_bundle.pin,
        .primary_base_override = base,
        .fallback_base_override = base,
        .use_env_overrides = false,
        .inject_fallback_path = false,
        .load_override = .adjacent,
    }));
    try testing.expectEqual(@as(u32, 0), server.requests.load(.acquire));
    const bytes = try std.Io.Dir.cwd().readFileAlloc(testing.io, bin, arena, .limited(1024));
    try testing.expectEqualStrings(installed_kernel, bytes);
    var msg_buf: [256]u8 = undefined;
    try testing.expect(std.mem.indexOf(u8, formatFailure(&msg_buf, error.KernelStale), "restart") != null);
}

test "the background prefetch also reinstalls an installed Lean kernel that no longer matches the pin" {
    clearKernelEnv();
    defer clearKernelEnv();

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    const prefix = try std.fs.path.join(arena, &.{ root, "prefix" });
    const state = try std.fs.path.join(arena, &.{ root, "state" });
    try std.Io.Dir.cwd().createDirPath(testing.io, try std.fs.path.join(arena, &.{ state, "project-rules" }));
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = try std.fs.path.join(arena, &.{ state, "project-rules", "active.json" }), .data = "{}" });

    const new_kernel = "lean-trigger-prefetch-new";
    const test_bundle = try buildTestBundle(arena, base_version.semver, new_kernel);
    _ = try placeInstalledKernel(arena, prefix, "lean-trigger-prefetch-old", "lean-trigger-prefetch-old");
    var server = TriggerTestServer{ .listener = undefined, .mode = .ok, .bytes = test_bundle.archive_bytes };
    try server.start();
    defer server.deinit();
    const base = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}", .{server.listener.port});

    var prefetcher = Prefetcher{};
    try testing.expect(startForStateRootRulesForTest(&prefetcher, .{
        .prefix_dir = prefix,
        .state_root = state,
        .pin_override = test_bundle.pin,
        .primary_base_override = base,
        .fallback_base_override = base,
        .use_env_overrides = false,
        .inject_fallback_path = false,
        .load_override = .adjacent,
    }));
    prefetcher.join();
    prefetcher.deinit();
    try testing.expect(server.requests.load(.acquire) >= 1);
    try testing.expectEqual(lean_installer.StatusKind.installed_ok, try prefixStatus(prefix, state, test_bundle.pin));
}

test "a Lean kernel already installed in the state fallback is used with auto_download false, without a request" {
    clearKernelEnv();
    defer clearKernelEnv();

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    const prefix = try std.fs.path.join(arena, &.{ root, "prefix" });
    const state = try std.fs.path.join(arena, &.{ root, "state" });
    try std.Io.Dir.cwd().createDirPath(testing.io, try std.fs.path.join(arena, &.{ state, "project-rules" }));
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = try std.fs.path.join(arena, &.{ state, "project-rules", "active.json" }), .data = "{}" });

    const test_bundle = try buildTestBundle(arena, base_version.semver, "lean-trigger-fallback-offline");
    var server = TriggerTestServer{ .listener = undefined, .mode = .ok, .bytes = test_bundle.archive_bytes };
    try server.start();
    defer server.deinit();
    const base = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}", .{server.listener.port});

    var placed = try lean_installer.ensureInstalled(testing.allocator, testing.io, .{
        .prefix_dir = null,
        .state_root = state,
        .pin = test_bundle.pin,
        .primary_base_override = base,
        .fallback_base_override = base,
        .use_env_overrides = false,
        .inject_fallback_path = false,
    });
    defer placed.deinit(testing.allocator);
    try testing.expectEqual(lean_installer.InstallLocation.state_fallback, placed.location);
    const requests = server.requests.load(.acquire);

    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = try std.fs.path.join(arena, &.{ state, "config.json" }), .data = "{\"lean_kernel\":{\"auto_download\":false}}" });
    try testing.expectEqual(EnsureResult.ready, try ensureForStateRootRulesForTest(testing.allocator, testing.io, .{
        .prefix_dir = prefix,
        .state_root = state,
        .pin_override = test_bundle.pin,
        .primary_base_override = base,
        .fallback_base_override = base,
        .use_env_overrides = false,
        .inject_fallback_path = false,
        .load_override = .missing,
    }));
    try testing.expectEqual(requests, server.requests.load(.acquire));

    try std.Io.Dir.cwd().deleteTree(testing.io, try lean_installer.fallbackRoot(arena, state));
    try testing.expectError(error.AutoDownloadDisabled, ensureForStateRootRulesForTest(testing.allocator, testing.io, .{
        .prefix_dir = prefix,
        .state_root = state,
        .pin_override = test_bundle.pin,
        .primary_base_override = base,
        .fallback_base_override = base,
        .use_env_overrides = false,
        .inject_fallback_path = false,
        .load_override = .missing,
    }));
}

test "a development build whose Lean archive is not published names the lean install --from command for its checkout" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    const prefix = try std.fs.path.join(arena, &.{ root, "prefix" });
    const checkout = try std.fs.path.join(arena, &.{ root, "checkout" });
    try std.Io.Dir.cwd().createDirPath(testing.io, try std.fs.path.join(arena, &.{ prefix, "etc", "metacodes" }));
    const record = try std.json.Stringify.valueAlloc(arena, .{ .schema_version = "1", .version = "0.18.3-dev+0123456789ab", .state_root = "state", .update_source = .{ .kind = "checkout", .path = checkout } }, .{});
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = try std.fs.path.join(arena, &.{ prefix, "etc", "metacodes", "install.json" }), .data = record });
    const command = try std.fmt.allocPrint(arena, "{s} lean install --from {s}", .{
        try std.fs.path.join(arena, &.{ prefix, "bin", if (@import("builtin").os.tag == .windows) "metacodes.exe" else "metacodes" }),
        try std.fs.path.join(arena, &.{ checkout, "zig-out", "dev-unit-lean" }),
    });

    var buf: [1024]u8 = undefined;
    for ([_]Error{ error.HttpStatus, error.MissingOnMirror, error.ArchivePinMissing }) |err| {
        const message = formatFailureIn(&buf, err, "0.18.3-dev+0123456789ab", prefix);
        try testing.expect(std.mem.indexOf(u8, message, "this development build's Lean archive is not published") != null);
        try testing.expect(std.mem.indexOf(u8, message, command) != null);
    }
    try testing.expect(std.mem.indexOf(u8, formatFailureIn(&buf, error.HttpStatus, "0.18.3", prefix), "development") == null);
    try testing.expect(std.mem.indexOf(u8, formatFailureIn(&buf, error.Timeout, "0.18.3-dev+0123456789ab", prefix), "development") == null);
    try testing.expect(std.mem.indexOf(u8, formatFailureIn(&buf, error.HttpStatus, "0.18.3-dev+0123456789ab", root), "development") == null);
}
