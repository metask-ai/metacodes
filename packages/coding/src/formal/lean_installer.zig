const std = @import("std");
const builtin = @import("builtin");
const is_windows = builtin.os.tag == .windows;
const pfs = @import("platform").fs;
const paths = @import("platform").paths;
const net = @import("platform").net;
const pproc = @import("platform").process;
const rng = @import("platform").rng;
const sync = @import("platform").sync;
const thread = @import("platform").thread;
const abort_util = @import("metacodes-base").util.abort;
const curl_download = @import("metacodes-base").util.curl_download;
const file_digest = @import("metacodes-base").util.file_digest;
const release_source = @import("metacodes-base").util.release_source;
const time = @import("metacodes-base").util.time;
const toolchain = @import("metacodes-base").util.toolchain;
const unit_archive = @import("metacodes-base").util.unit_archive;
const provenance = @import("metacodes-guard").formal.provenance;
const project_provenance = @import("metacodes-guard").formal.project_provenance;
const formal_runtime = @import("metacodes-guard").formal.runtime;

pub const default_primary_base = "https://downloads.metask-ai.com/metacodes";
pub const default_fallback_base = "https://github.com/metask-ai/metacodes/releases/download";
pub const default_github_redirect_prefix = "https://release-assets.githubusercontent.com/";

pub const env_primary_base = "METACODES_LEAN_KERNEL_BASE";
pub const env_fallback_base = "METACODES_LEAN_KERNEL_FALLBACK_BASE";

pub const default_total_budget_ms: u64 = 60_000;
pub const default_primary_budget_ms: u64 = 20_000;
pub const default_primary_connect_timeout_s: u32 = 8;
pub const default_primary_max_time_s: u32 = 20;
pub const default_fallback_connect_timeout_s: u32 = 10;
pub const default_fallback_max_time_s: u32 = 40;

pub const max_archive_members: usize = 64;
pub const max_unpacked_bytes: u64 = 64 * 1024 * 1024;
pub const lock_poll_interval_ms: u64 = 50;
pub const rename_backoff_initial_ms: u64 = 25;
pub const rename_backoff_max_ms: u64 = 1_000;
pub const rename_backoff_budget_ms: u64 = 5_000;
pub const rename_max_attempts: u32 = 16;

pub const kernel_binary_name = if (is_windows) "metacodes-lean-kernel.exe" else "metacodes-lean-kernel";
pub const owner_file_name = "owner.sha256";
pub const current_pointer_name = "current";
pub const lock_file_name = "install.lock";
pub const install_from_hint = "metacodes lean install --from <path>";

const downloads_dir_name = "downloads";
const staging_dir_name = "staging";
const gen_prefix = "gen-";
const retired_prefix = "retired-";
const tmp_prefix = ".tmp-lean-";
const max_owner_file_bytes: usize = 256;
const max_current_file_bytes: usize = 256;
const max_env_url_bytes: usize = 2048;

pub const Error = error{
    ArchivePinMissing,
    InvalidArchivePin,
    InvalidUrl,
    InsecureUrl,
    UrlHasCredentials,
    RedirectDisallowed,
    CurlUnavailable,
    SpawnFailed,
    PipeFailed,
    ReadError,
    HttpStatus,
    MissingOnMirror,
    TooLarge,
    ArchiveSizeMismatch,
    DigestMismatch,
    BinaryMissingInArchive,
    BinarySizeMismatch,
    BinaryDigestMismatch,
    ProvenanceInvalid,
    ArchiveExtractFailed,
    ConnectFailed,
    TransferFailed,
    RenameFailed,
    LockFailed,
    MkdirFailed,
    WriteFailed,
    SourceNotFound,
    UnsupportedArchiveFormat,
    ArchivePinFormatMismatch,
    SymlinkRefused,
    RemoveFailed,
    NoWritableLocation,
    Timeout,
    Aborted,
    OutOfMemory,
};

pub fn errorHint(err: Error) []const u8 {
    return switch (err) {
        error.ArchivePinMissing => "this build has no Lean archive pin; run " ++ install_from_hint ++ " with an unpacked directory or set METACODES_LEAN_KERNEL_PATH and METACODES_LEAN_KERNEL_SHA256",
        error.ArchivePinFormatMismatch => "archive format does not match any archive pin in this build; pass the pinned archive format or an unpacked directory to " ++ install_from_hint,
        error.UnsupportedArchiveFormat => "unsupported source format; pass an unpacked directory or a pinned .tar.xz/.tar.gz/.zip archive to " ++ install_from_hint,
        error.SourceNotFound => "source path does not exist; check --from <path>",
        error.SymlinkRefused => "symlinks are refused for Lean binaries and archives",
        error.RemoveFailed => "failed to remove the Lean component files",
        error.NoWritableLocation => "neither the install's libexec/metacodes nor the state directory's components/lean-kernel can be written; make one of them writable or run " ++ install_from_hint ++ " as a user who can",
        error.CurlUnavailable => "curl is unavailable; install curl or run " ++ install_from_hint,
        error.InvalidArchivePin => "invalid Lean archive pin; check build configuration or run " ++ install_from_hint,
        error.InvalidUrl, error.InsecureUrl, error.UrlHasCredentials => "invalid Lean download base URL; only https:// (or loopback http:// for tests) without credentials is allowed",
        error.Timeout => "Lean download timed out; retry or run " ++ install_from_hint,
        error.Aborted => "Lean download was cancelled",
        error.DigestMismatch, error.ArchiveSizeMismatch, error.BinaryDigestMismatch, error.BinarySizeMismatch, error.ProvenanceInvalid => "downloaded Lean component failed integrity verification and was discarded; retry or run " ++ install_from_hint,
        error.ArchiveExtractFailed, error.BinaryMissingInArchive => "Lean archive extraction failed and temporary files were discarded; retry or run " ++ install_from_hint,
        else => "Lean component installation failed; retry or run " ++ install_from_hint,
    };
}

pub const ArchivePin = struct {
    name: []const u8,
    sha256: [64]u8,
    bytes: u64,
};

pub const Pin = struct {
    version: []const u8,
    binary_sha256: [64]u8,
    binary_bytes: ?u64 = null,
    archive: ?ArchivePin = null,
    alt_archive: ?ArchivePin = null,
};

pub fn matchingArchivePin(pin: Pin, format: unit_archive.Format) ?ArchivePin {
    if (pin.archive) |archive| {
        if (validateArchiveName(archive.name)) |fmt| {
            if (fmt == format) return archive;
        } else |_| {}
    }
    if (pin.alt_archive) |archive| {
        if (validateArchiveName(archive.name)) |fmt| {
            if (fmt == format) return archive;
        } else |_| {}
    }
    return null;
}

pub const FallbackProbe = union(enum) {
    absent,
    found: struct {
        path: []const u8,
        generation: [20]u8,
        owner_sha256: [64]u8,
    },
    corrupt,
};

pub const StatusKind = enum {
    installed_ok,
    not_installed,
    corrupt,
    digest_mismatch,
    env_override,
};

pub const StatusOptions = struct {
    prefix_dir: ?[]const u8 = null,
    state_root: []const u8,
    expected_sha256: ?[64]u8 = null,
    expected_bytes: ?u64 = null,
    has_archive_pin: bool = false,
};

pub const Status = struct {
    kind: StatusKind,
    location: ?InstallLocation = null,
    path: ?[]u8 = null,
    source: ?[]const u8 = null,
    expected_sha256: ?[64]u8 = null,
    actual_sha256: ?[64]u8 = null,
    provenance_valid: ?bool = null,
    generation: ?[20]u8 = null,
    legacy_env: ?[]const u8 = null,
    env_invalid: bool = false,
    has_archive_pin: bool = false,

    pub fn deinit(self: *Status, allocator: std.mem.Allocator) void {
        if (self.path) |p| allocator.free(p);
        self.path = null;
    }
};

pub const LocationFailure = struct {
    prefix_reason: ?[]const u8 = null,
    state_reason: ?[]const u8 = null,
};

pub const LocalOptions = struct {
    prefix_dir: ?[]const u8 = null,
    state_root: []const u8,
    from_path: []const u8,
    pin: Pin,
    total_budget_ms: u64 = default_total_budget_ms,
    abort: ?*const abort_util.AbortSignal = null,
    rename_ops: RenameOps = .{},
    inject_fallback_path: bool = true,
    after_local_verify_ctx: ?*anyopaque = null,
    after_local_verify_hook: ?*const fn (ctx: ?*anyopaque) void = null,
    location_failure: ?*LocationFailure = null,
};

pub const RemoveOptions = struct {
    prefix_dir: ?[]const u8 = null,
    state_root: []const u8,
    total_budget_ms: u64 = default_total_budget_ms,
    abort: ?*const abort_util.AbortSignal = null,
    rename_ops: RenameOps = .{},
};

pub const RemoveOutcome = struct {
    removed_prefix: bool = false,
    removed_fallback: bool = false,
    prefix_read_only: bool = false,
};

pub const Sources = struct {
    primary_base: []const u8,
    primary_is_loopback: bool,
    primary_redirect_prefix: ?[]const u8 = null,
    fallback_base: []const u8,
    fallback_is_loopback: bool,
    fallback_redirect_prefix: ?[]const u8 = null,
};

pub const InstallLocation = enum {
    prefix,
    state_fallback,
};

pub const OutcomeStatus = enum {
    installed,
    already_installed,
};

pub const Outcome = struct {
    path: [:0]u8,
    location: InstallLocation,
    status: OutcomeStatus,
    generation: ?[20]u8 = null,
    used_fallback_source: bool = false,
    hops: u8 = 0,

    pub fn deinit(self: *Outcome, allocator: std.mem.Allocator) void {
        allocator.free(self.path);
        self.* = undefined;
    }
};

pub const RenameOps = struct {
    ctx: ?*anyopaque = null,
    replace: *const fn (ctx: ?*anyopaque, from: [*:0]const u8, to: [*:0]const u8) pfs.ReplaceFileError!void = defaultReplace,
    sleep_ms: *const fn (ctx: ?*anyopaque, ms: u64) void = defaultSleep,
    retry_access_denied: bool = is_windows,
    max_attempts: u32 = rename_max_attempts,
    backoff_initial_ms: u64 = rename_backoff_initial_ms,
    backoff_max_ms: u64 = rename_backoff_max_ms,
    backoff_budget_ms: u64 = rename_backoff_budget_ms,
    allow_rename_aside: bool = is_windows,
};

fn defaultReplace(_: ?*anyopaque, from: [*:0]const u8, to: [*:0]const u8) pfs.ReplaceFileError!void {
    return pfs.replaceFile(from, to);
}

fn defaultSleep(_: ?*anyopaque, ms: u64) void {
    time.sleepMs(ms);
}

pub const Options = struct {
    prefix_dir: ?[]const u8 = null,
    state_root: []const u8,
    pin: Pin,
    primary_base_override: ?[]const u8 = null,
    fallback_base_override: ?[]const u8 = null,
    use_env_overrides: bool = true,
    curl_path: ?[]const u8 = null,
    total_budget_ms: u64 = default_total_budget_ms,
    primary_budget_ms: u64 = default_primary_budget_ms,
    primary_connect_timeout_s: u32 = default_primary_connect_timeout_s,
    primary_max_time_s: u32 = default_primary_max_time_s,
    fallback_connect_timeout_s: u32 = default_fallback_connect_timeout_s,
    fallback_max_time_s: u32 = default_fallback_max_time_s,
    abort: ?*const abort_util.AbortSignal = null,
    progress_ctx: ?*anyopaque = null,
    progress_cb: ?curl_download.ProgressFn = null,
    progress_interval_ms: u64 = curl_download.default_progress_interval_ms,
    rename_ops: RenameOps = .{},
    inject_fallback_path: bool = true,
    location_failure: ?*LocationFailure = null,
};

const SharedOutcome = struct {
    location: InstallLocation,
    generation: ?[20]u8,
    used_fallback_source: bool,
    hops: u8,
    path: []u8,
};

const Flight = struct {
    key: []u8,
    done: bool = false,
    err: ?Error = null,
    outcome: ?SharedOutcome = null,
    refs: usize = 1,
};

const FlightTable = struct {
    mutex: sync.Mutex = .{},
    cond: sync.Condition = .{},
    flights: std.ArrayListUnmanaged(*Flight) = .empty,

    fn findLocked(self: *FlightTable, key: []const u8) ?*Flight {
        for (self.flights.items) |flight| {
            if (!flight.done and std.mem.eql(u8, flight.key, key)) return flight;
        }
        return null;
    }

    fn removeLocked(self: *FlightTable, target: *Flight) void {
        for (self.flights.items, 0..) |flight, idx| {
            if (flight == target) {
                _ = self.flights.swapRemove(idx);
                return;
            }
        }
    }

    fn releaseFlightLocked(self: *FlightTable, allocator: std.mem.Allocator, flight: *Flight) void {
        std.debug.assert(flight.refs > 0);
        flight.refs -= 1;
        if (flight.done and flight.refs == 0) {
            self.removeLocked(flight);
            if (flight.outcome) |o| allocator.free(o.path);
            allocator.free(flight.key);
            allocator.destroy(flight);
        }
    }
};

var flight_table: FlightTable = .{};

pub fn isLowerHex64(raw: []const u8) bool {
    if (raw.len != 64) return false;
    for (raw) |c| {
        if (!std.ascii.isDigit(c) and !(c >= 'a' and c <= 'f')) return false;
    }
    return true;
}

pub fn validateVersion(version: []const u8) Error![]const u8 {
    if (version.len == 0 or version.len > 64) return error.InvalidArchivePin;
    if (version[0] == '-' or std.mem.eql(u8, version, ".") or std.mem.eql(u8, version, "..")) return error.InvalidArchivePin;
    if (std.mem.indexOf(u8, version, "..") != null) return error.InvalidArchivePin;
    for (version) |c| {
        const ok = std.ascii.isAlphanumeric(c) or c == '.' or c == '_' or c == '+' or c == '-';
        if (!ok) return error.InvalidArchivePin;
    }
    return if (version.len > 1 and version[0] == 'v') version[1..] else version;
}

pub fn validateArchiveName(name: []const u8) Error!unit_archive.Format {
    if (name.len == 0 or name.len > 255) return error.InvalidArchivePin;
    if (name[0] == '-' or name[0] == '.') return error.InvalidArchivePin;
    if (std.mem.indexOf(u8, name, "..") != null) return error.InvalidArchivePin;
    for (name) |c| {
        if (c < 0x20 or c == 0x7f or c == '/' or c == '\\' or c == ':' or c == '?' or c == '#') return error.InvalidArchivePin;
    }
    return unit_archive.Format.of(name) orelse error.InvalidArchivePin;
}

pub fn validatePin(pin: Pin) Error!struct { version: []const u8, archive: ArchivePin, format: unit_archive.Format } {
    const clean_ver = try validateVersion(pin.version);
    if (!isLowerHex64(&pin.binary_sha256)) return error.InvalidArchivePin;
    if (pin.binary_bytes) |bytes| if (bytes == 0) return error.InvalidArchivePin;
    const archive = pin.archive orelse pin.alt_archive orelse return error.ArchivePinMissing;
    const format = try validateArchiveName(archive.name);
    if (!isLowerHex64(&archive.sha256) or archive.bytes == 0) return error.InvalidArchivePin;
    return .{ .version = clean_ver, .archive = archive, .format = format };
}

fn mapBaseError(err: release_source.BaseError) Error {
    return switch (err) {
        error.InvalidReleaseBase => error.InvalidUrl,
        error.InsecureReleaseBase => error.InsecureUrl,
        error.ReleaseBaseHasCredentials => error.UrlHasCredentials,
    };
}

fn readOptionalEnvBase(arena: std.mem.Allocator, name: []const u8) Error!?[]const u8 {
    var buf: [max_env_url_bytes]u8 = undefined;
    return switch (paths.envRaw(name, &buf)) {
        .unset, .empty => null,
        .too_long => error.InvalidUrl,
        .value => |v| try arena.dupe(u8, v),
    };
}

fn originPrefix(arena: std.mem.Allocator, url: []const u8) Error![]const u8 {
    const uri = std.Uri.parse(url) catch return error.InvalidUrl;
    const host = uri.host orelse return error.InvalidUrl;
    var host_buf: [std.Io.net.HostName.max_len]u8 = undefined;
    const raw_host = host.toRaw(&host_buf) catch return error.InvalidUrl;
    if (std.mem.indexOfScalar(u8, raw_host, ':') != null and raw_host[0] != '[') {
        if (uri.port) |port| return std.fmt.allocPrint(arena, "{s}://[{s}]:{d}/", .{ uri.scheme, raw_host, port });
        return std.fmt.allocPrint(arena, "{s}://[{s}]/", .{ uri.scheme, raw_host });
    }
    if (uri.port) |port| return std.fmt.allocPrint(arena, "{s}://{s}:{d}/", .{ uri.scheme, raw_host, port });
    return std.fmt.allocPrint(arena, "{s}://{s}/", .{ uri.scheme, raw_host });
}

pub fn resolveSources(
    arena: std.mem.Allocator,
    primary_override: ?[]const u8,
    fallback_override: ?[]const u8,
    use_env_overrides: bool,
) Error!Sources {
    const raw_primary = if (primary_override) |v|
        if (v.len > 0) v else null
    else if (use_env_overrides)
        try readOptionalEnvBase(arena, env_primary_base)
    else
        null;

    const raw_fallback = if (fallback_override) |v|
        if (v.len > 0) v else null
    else if (use_env_overrides)
        try readOptionalEnvBase(arena, env_fallback_base)
    else
        null;

    var sources: Sources = .{
        .primary_base = default_primary_base,
        .primary_is_loopback = false,
        .primary_redirect_prefix = try originPrefix(arena, default_primary_base),
        .fallback_base = default_fallback_base,
        .fallback_is_loopback = false,
        .fallback_redirect_prefix = default_github_redirect_prefix,
    };

    if (raw_primary) |raw| {
        const checked = release_source.checkBase(raw) catch |err| return mapBaseError(err);
        const duped = try arena.dupe(u8, checked);
        const loopback = release_source.isLoopbackUrl(duped) catch return error.InvalidUrl;
        sources.primary_base = duped;
        sources.primary_is_loopback = loopback;
        sources.primary_redirect_prefix = try originPrefix(arena, duped);
    }

    if (raw_fallback) |raw| {
        const checked = release_source.checkBase(raw) catch |err| return mapBaseError(err);
        const duped = try arena.dupe(u8, checked);
        const loopback = release_source.isLoopbackUrl(duped) catch return error.InvalidUrl;
        sources.fallback_base = duped;
        sources.fallback_is_loopback = loopback;
        sources.fallback_redirect_prefix = if (loopback) try originPrefix(arena, duped) else null;
    }

    return sources;
}

pub fn generationName(binary_sha256: [64]u8) [20]u8 {
    var out: [20]u8 = undefined;
    @memcpy(out[0..gen_prefix.len], gen_prefix);
    @memcpy(out[gen_prefix.len..20], binary_sha256[0..16]);
    return out;
}

pub fn fallbackRoot(arena: std.mem.Allocator, state_root: []const u8) error{OutOfMemory}![]const u8 {
    return std.fs.path.join(arena, &.{ state_root, "components", "lean-kernel" });
}

pub fn prefixLibexecDir(arena: std.mem.Allocator, prefix_dir: []const u8) error{OutOfMemory}![]const u8 {
    return std.fs.path.join(arena, &.{ prefix_dir, "libexec", "metacodes" });
}

fn flightKey(arena: std.mem.Allocator, opts: Options) error{OutOfMemory}![]u8 {
    return std.fmt.allocPrint(
        arena,
        "{s}\x00{s}\x00{s}\x00{d}",
        .{ opts.prefix_dir orelse "", opts.state_root, &opts.pin.binary_sha256, @intFromBool(opts.pin.archive != null or opts.pin.alt_archive != null) },
    );
}

pub fn ensureInstalled(allocator: std.mem.Allocator, io: std.Io, opts: Options) Error!Outcome {
    if (opts.abort) |sig| if (sig.isAborted()) return error.Aborted;

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const deadline_ms = time.nowMs() + @as(i64, @intCast(@min(opts.total_budget_ms, @as(u64, std.math.maxInt(i64)))));
    if (opts.state_root.len == 0) return error.InvalidArchivePin;

    const flight_key = try flightKey(arena, opts);
    const shared_gpa = std.heap.page_allocator;

    var attempt: u8 = 0;
    while (true) {
        if (opts.abort) |sig| if (sig.isAborted()) return error.Aborted;
        if (deadline_ms - time.nowMs() <= 0) return error.Timeout;

        flight_table.mutex.lock();
        if (flight_table.findLocked(flight_key)) |existing| {
            existing.refs += 1;
            var should_retry = false;
            var waiter_result: ?Error!Outcome = null;
            {
                defer {
                    flight_table.releaseFlightLocked(shared_gpa, existing);
                    flight_table.mutex.unlock();
                }
                while (!existing.done) {
                    if (opts.abort) |sig| if (sig.isAborted()) {
                        waiter_result = error.Aborted;
                        break;
                    };
                    const rem_ms = deadline_ms - time.nowMs();
                    if (rem_ms <= 0) {
                        waiter_result = error.Timeout;
                        break;
                    }
                    const wait_ms: u64 = @intCast(@min(rem_ms, @as(i64, @intCast(lock_poll_interval_ms))));
                    _ = flight_table.cond.timedWait(&flight_table.mutex, wait_ms * std.time.ns_per_ms);
                }
                if (waiter_result == null) {
                    if (existing.err) |err| {
                        const self_aborted = if (opts.abort) |sig| sig.isAborted() else false;
                        if (err == error.Aborted and !self_aborted and attempt == 0) {
                            should_retry = true;
                        } else {
                            waiter_result = err;
                        }
                    } else if (existing.outcome) |outcome| {
                        waiter_result = if (allocator.dupeZ(u8, outcome.path)) |path_copy|
                            .{
                                .path = path_copy,
                                .location = outcome.location,
                                .status = .already_installed,
                                .generation = outcome.generation,
                                .used_fallback_source = outcome.used_fallback_source,
                                .hops = outcome.hops,
                            }
                        else |_|
                            error.OutOfMemory;
                    } else {
                        waiter_result = error.TransferFailed;
                    }
                }
            }
            if (should_retry) {
                attempt += 1;
                continue;
            }
            var out = try waiter_result.?;
            if (opts.inject_fallback_path and out.location == .state_fallback) {
                toolchain.setLeanKernelFallbackPath(out.path) catch |err| {
                    out.deinit(allocator);
                    return err;
                };
            }
            return out;
        }

        const flight = shared_gpa.create(Flight) catch {
            flight_table.mutex.unlock();
            return error.OutOfMemory;
        };
        const owned_key = shared_gpa.dupe(u8, flight_key) catch {
            shared_gpa.destroy(flight);
            flight_table.mutex.unlock();
            return error.OutOfMemory;
        };
        flight.* = .{ .key = owned_key };
        flight_table.flights.append(shared_gpa, flight) catch {
            shared_gpa.free(owned_key);
            shared_gpa.destroy(flight);
            flight_table.mutex.unlock();
            return error.OutOfMemory;
        };
        flight_table.mutex.unlock();

        const result = installImpl(allocator, arena, io, opts, deadline_ms);

        flight_table.mutex.lock();
        flight.done = true;
        if (result) |outcome| {
            if (shared_gpa.dupe(u8, outcome.path)) |path_copy| {
                flight.outcome = .{
                    .location = outcome.location,
                    .generation = outcome.generation,
                    .used_fallback_source = outcome.used_fallback_source,
                    .hops = outcome.hops,
                    .path = path_copy,
                };
            } else |_| {
                flight.err = error.OutOfMemory;
            }
        } else |err| {
            flight.err = err;
        }
        flight_table.cond.broadcast();
        flight_table.releaseFlightLocked(shared_gpa, flight);
        flight_table.mutex.unlock();

        return result;
    }
}

const TargetLock = struct {
    location: InstallLocation,
    root_dir: []const u8,
    lock_fd: pfs.Fd,

    fn close(self: *TargetLock) void {
        _ = pfs.close(self.lock_fd);
    }
};

fn isReadOnlyErrno() bool {
    return pfs.lastErrnoIs(.ACCES) or pfs.lastErrnoIs(.PERM) or pfs.lastErrnoIs(.ROFS);
}

fn isSep(c: u8, windows: bool) bool {
    return c == '/' or (windows and c == '\\');
}

fn skipSeps(dir_path: []const u8, start: usize) usize {
    var i = start;
    while (i < dir_path.len and isSep(dir_path[i], true)) : (i += 1) {}
    return i;
}

fn pastComponents(dir_path: []const u8, start: usize, count: usize) usize {
    var remaining = count;
    var i = start;
    while (i < dir_path.len) : (i += 1) {
        if (!isSep(dir_path[i], true)) continue;
        remaining -= 1;
        if (remaining == 0) return skipSeps(dir_path, i + 1);
    }
    return dir_path.len;
}

fn dirWalkStart(dir_path: []const u8, windows: bool) usize {
    if (!windows) return 1;
    if (dir_path.len >= 2 and isSep(dir_path[0], true) and isSep(dir_path[1], true)) {
        const device_root = dir_path.len >= 4 and (dir_path[2] == '?' or dir_path[2] == '.') and isSep(dir_path[3], true);
        if (!device_root) return pastComponents(dir_path, 2, 2);
        const unc_marker = dir_path.len >= 8 and std.ascii.eqlIgnoreCase(dir_path[4..7], "UNC") and isSep(dir_path[7], true);
        return if (unc_marker) pastComponents(dir_path, 8, 2) else pastComponents(dir_path, 4, 1);
    }
    if (dir_path.len >= 2 and std.ascii.isAlphabetic(dir_path[0]) and dir_path[1] == ':') {
        if (dir_path.len >= 3 and isSep(dir_path[2], true)) return skipSeps(dir_path, 3);
        return 2;
    }
    return 1;
}

fn ensureDirOrReadOnly(arena: std.mem.Allocator, dir_path: []const u8, mode: c_uint) error{ ReadOnly, MkdirFailed, OutOfMemory }!void {
    if (dir_path.len == 0) return;
    const full_z = try arena.dupeZ(u8, dir_path);
    if (pfs.exists(full_z.ptr)) return;
    var buf = try arena.dupeZ(u8, dir_path);
    var i: usize = dirWalkStart(dir_path, is_windows);
    while (i < dir_path.len) : (i += 1) {
        if (!isSep(dir_path[i], is_windows)) continue;
        buf[i] = 0;
        if (pfs.mkdir(buf.ptr, mode) != 0 and !pfs.lastErrnoIs(.EXIST)) {
            return if (isReadOnlyErrno()) error.ReadOnly else error.MkdirFailed;
        }
        buf[i] = dir_path[i];
    }
    if (pfs.mkdir(buf.ptr, mode) != 0 and !pfs.lastErrnoIs(.EXIST)) {
        return if (isReadOnlyErrno()) error.ReadOnly else error.MkdirFailed;
    }
}

fn tryAcquireLock(
    arena: std.mem.Allocator,
    root_dir: []const u8,
    dir_mode: c_uint,
    abort: ?*const abort_util.AbortSignal,
    deadline_ms: i64,
) error{ ReadOnly, MkdirFailed, LockFailed, Timeout, Aborted, OutOfMemory }!pfs.Fd {
    try ensureDirOrReadOnly(arena, root_dir, dir_mode);

    const lock_path = try std.fs.path.join(arena, &.{ root_dir, lock_file_name });
    const lock_z = try arena.dupeZ(u8, lock_path);
    const fd = pfs.open(
        lock_z.ptr,
        .{ .ACCMODE = .RDWR, .CREAT = true, .NOFOLLOW = true },
        @as(c_uint, 0o600),
    );
    if (fd < 0) return if (isReadOnlyErrno()) error.ReadOnly else error.LockFailed;
    errdefer _ = pfs.close(fd);
    pfs.makeCloseOnExec(fd) catch return error.LockFailed;

    while (true) {
        if (abort) |sig| if (sig.isAborted()) return error.Aborted;
        pfs.tryLockExclusive(fd) catch |err| switch (err) {
            error.WouldBlock => {
                const rem_ms = deadline_ms - time.nowMs();
                if (rem_ms <= 0) return error.Timeout;
                const sleep_ms: u64 = @intCast(@min(rem_ms, @as(i64, @intCast(lock_poll_interval_ms))));
                time.sleepMs(sleep_ms);
                continue;
            },
            error.LockFailed => return error.LockFailed,
        };
        return fd;
    }
}

fn dirWritable(arena: std.mem.Allocator, root_dir: []const u8) bool {
    const name = randomHex32();
    const probe = std.fmt.allocPrintSentinel(arena, "{s}{c}{s}probe-{s}", .{ root_dir, std.fs.path.sep, tmp_prefix, &name }, 0) catch return false;
    const fd = pfs.open(probe.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true }, @as(c_uint, 0o600));
    if (fd < 0) return false;
    _ = pfs.close(fd);
    pfs.unlinkPath(probe.ptr) catch {};
    return true;
}

fn lockFailureReason(err: anyerror) []const u8 {
    return switch (err) {
        error.ReadOnly => "read-only",
        else => "the directory cannot be created",
    };
}

fn acquireWritableLock(
    arena: std.mem.Allocator,
    root_dir: []const u8,
    dir_mode: c_uint,
    abort: ?*const abort_util.AbortSignal,
    deadline_ms: i64,
) error{ LockFailed, Timeout, Aborted, OutOfMemory }!union(enum) { locked: pfs.Fd, failed: []const u8 } {
    const fd = tryAcquireLock(arena, root_dir, dir_mode, abort, deadline_ms) catch |err| switch (err) {
        error.ReadOnly, error.MkdirFailed => return .{ .failed = lockFailureReason(err) },
        error.LockFailed => return error.LockFailed,
        error.Timeout => return error.Timeout,
        error.Aborted => return error.Aborted,
        error.OutOfMemory => return error.OutOfMemory,
    };
    if (dirWritable(arena, root_dir)) return .{ .locked = fd };
    _ = pfs.close(fd);
    return .{ .failed = "the directory cannot be written" };
}

fn acquireTargetLock(arena: std.mem.Allocator, opts: Options, deadline_ms: i64) Error!TargetLock {
    var prefix_reason: ?[]const u8 = null;
    if (opts.prefix_dir) |prefix_dir| if (prefix_dir.len > 0) {
        const prefix_root = try prefixLibexecDir(arena, prefix_dir);
        switch (acquireWritableLock(arena, prefix_root, 0o755, opts.abort, deadline_ms) catch |err| return switch (err) {
            error.LockFailed => error.LockFailed,
            error.Timeout => error.Timeout,
            error.Aborted => error.Aborted,
            error.OutOfMemory => error.OutOfMemory,
        }) {
            .locked => |fd| return .{ .location = .prefix, .root_dir = prefix_root, .lock_fd = fd },
            .failed => |reason| prefix_reason = reason,
        }
    };

    const state_dir = try fallbackRoot(arena, opts.state_root);
    switch (acquireWritableLock(arena, state_dir, 0o700, opts.abort, deadline_ms) catch |err| return switch (err) {
        error.LockFailed => error.LockFailed,
        error.Timeout => error.Timeout,
        error.Aborted => error.Aborted,
        error.OutOfMemory => error.OutOfMemory,
    }) {
        .locked => |fd| return .{ .location = .state_fallback, .root_dir = state_dir, .lock_fd = fd },
        .failed => |reason| {
            if (opts.location_failure) |failure| failure.* = .{ .prefix_reason = prefix_reason, .state_reason = reason };
            return error.NoWritableLocation;
        },
    }
}

pub fn locateInstalled(allocator: std.mem.Allocator, io: std.Io, prefix_dir: ?[]const u8, state_root: []const u8, pin: Pin, inject_fallback_path: bool) Error!?Outcome {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    if (prefix_dir) |prefix| if (prefix.len > 0) {
        const bin_path = try std.fs.path.join(arena, &.{ try prefixLibexecDir(arena, prefix), kernel_binary_name });
        if (verifyInstalledBinary(arena, io, bin_path, pin)) {
            return .{ .path = try allocator.dupeZ(u8, bin_path), .location = .prefix, .status = .already_installed };
        }
    };
    if (state_root.len == 0) return null;
    const found = (try findValidFallbackBinary(arena, io, state_root, pin)) orelse return null;
    if (prefix_dir) |prefix| if (prefix.len > 0) {
        if (try retireInvalidPrefixKernel(arena, io, try prefixLibexecDir(arena, prefix), pin)) |valid_path| {
            return .{ .path = try allocator.dupeZ(u8, valid_path), .location = .prefix, .status = .already_installed };
        }
    };
    if (inject_fallback_path) try toolchain.setLeanKernelFallbackPath(found.path);
    return .{
        .path = try allocator.dupeZ(u8, found.path),
        .location = .state_fallback,
        .status = .already_installed,
        .generation = found.generation,
    };
}

fn retireInvalidPrefixKernel(arena: std.mem.Allocator, io: std.Io, prefix_root: []const u8, pin: Pin) Error!?[]const u8 {
    const bin_path = try std.fs.path.join(arena, &.{ prefix_root, kernel_binary_name });
    const bin_z = try arena.dupeZ(u8, bin_path);
    _ = pfs.statNoFollow(bin_z.ptr) catch return null;
    const deadline_ms = time.nowMs() + @as(i64, @intCast(rename_backoff_budget_ms));
    const fd = tryAcquireLock(arena, prefix_root, 0o755, null, deadline_ms) catch return null;
    defer _ = pfs.close(fd);
    if (verifyInstalledBinary(arena, io, bin_path, pin)) return bin_path;
    _ = removePrefixLeanFiles(arena, io, prefix_root);
    return null;
}

fn installImpl(
    allocator: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    opts: Options,
    deadline_ms: i64,
) Error!Outcome {
    if (try locateInstalled(allocator, io, opts.prefix_dir, opts.state_root, opts.pin, opts.inject_fallback_path)) |found| return found;

    const validated = try validatePin(opts.pin);
    const sources = try resolveSources(
        arena,
        opts.primary_base_override,
        opts.fallback_base_override,
        opts.use_env_overrides,
    );

    var lock = try acquireTargetLock(arena, opts, deadline_ms);
    defer lock.close();

    if (lock.location == .prefix) {
        const bin_path = try std.fs.path.join(arena, &.{ lock.root_dir, kernel_binary_name });
        if (verifyInstalledBinary(arena, io, bin_path, opts.pin)) {
            cleanupLeftoversLocked(arena, io, lock.root_dir, null, false);
            return .{
                .path = try allocator.dupeZ(u8, bin_path),
                .location = .prefix,
                .status = .already_installed,
            };
        }
    } else {
        const gen = generationName(opts.pin.binary_sha256);
        const gen_dir = try std.fs.path.join(arena, &.{ lock.root_dir, &gen });
        const bin_path = try std.fs.path.join(arena, &.{ gen_dir, kernel_binary_name });
        if (verifyGenerationDir(arena, io, gen_dir, opts.pin)) {
            try writeCurrentPointer(arena, io, lock.root_dir, &gen, opts.abort, deadline_ms, opts.rename_ops);
            if (opts.inject_fallback_path) {
                try toolchain.setLeanKernelFallbackPath(bin_path);
            }
            cleanupLeftoversLocked(arena, io, lock.root_dir, &gen, true);
            return .{
                .path = try allocator.dupeZ(u8, bin_path),
                .location = .state_fallback,
                .status = .already_installed,
                .generation = gen,
            };
        }
    }

    cleanupLeftoversLocked(arena, io, lock.root_dir, null, false);

    const downloads_dir = try std.fs.path.join(arena, &.{ lock.root_dir, downloads_dir_name });
    const staging_dir = try std.fs.path.join(arena, &.{ lock.root_dir, staging_dir_name });
    const payload_dir = try std.fs.path.join(arena, &.{ staging_dir, "payload" });

    defer {
        std.Io.Dir.cwd().deleteTree(io, downloads_dir) catch {};
        std.Io.Dir.cwd().deleteTree(io, staging_dir) catch {};
    }

    std.Io.Dir.cwd().createDirPath(io, downloads_dir) catch return error.MkdirFailed;
    std.Io.Dir.cwd().createDirPath(io, payload_dir) catch return error.MkdirFailed;

    const archive_dest = try std.fs.path.join(arena, &.{ downloads_dir, &validated.archive.sha256 });
    const dl = try downloadArchiveDualSource(arena, io, sources, validated.version, validated.archive, archive_dest, opts, deadline_ms);

    const archive_stat = std.Io.Dir.cwd().statFile(io, archive_dest, .{}) catch return error.ReadError;
    if (archive_stat.size != validated.archive.bytes) return error.ArchiveSizeMismatch;
    const archive_digest = file_digest.fileSha256(io, archive_dest) catch return error.ReadError;
    if (!std.mem.eql(u8, &archive_digest, &validated.archive.sha256)) return error.DigestMismatch;

    if (opts.abort) |sig| if (sig.isAborted()) return error.Aborted;

    return extractAndPublishVerified(
        allocator,
        arena,
        io,
        &lock,
        staging_dir,
        payload_dir,
        archive_dest,
        validated.format,
        opts.pin,
        opts.abort,
        deadline_ms,
        opts.rename_ops,
        opts.inject_fallback_path,
        dl.used_fallback,
        dl.hops,
    );
}

fn extractAndPublishVerified(
    allocator: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    lock: *const TargetLock,
    staging_dir: []const u8,
    payload_dir: []const u8,
    archive_path: []const u8,
    format: unit_archive.Format,
    pin: Pin,
    abort: ?*const abort_util.AbortSignal,
    deadline_ms: i64,
    rename_ops: RenameOps,
    inject_fallback_path: bool,
    used_fallback: bool,
    hops: u8,
) Error!Outcome {
    var extract_report: unit_archive.Report = .{};
    const root_name = unit_archive.extract(
        arena,
        io,
        archive_path,
        format,
        payload_dir,
        null,
        .{
            .max_members = max_archive_members,
            .max_bytes = max_unpacked_bytes,
        },
        &extract_report,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.ArchiveExtractFailed,
    };

    const extracted_dir = try std.fs.path.join(arena, &.{ payload_dir, root_name, "libexec", "metacodes" });
    const extracted_bin = try std.fs.path.join(arena, &.{ extracted_dir, kernel_binary_name });
    return publishVerifiedFromFiles(
        allocator,
        arena,
        io,
        lock,
        staging_dir,
        extracted_bin,
        pin,
        abort,
        deadline_ms,
        rename_ops,
        inject_fallback_path,
        used_fallback,
        hops,
    );
}

fn publishVerifiedFromFiles(
    allocator: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    lock: *const TargetLock,
    staging_dir: []const u8,
    extracted_bin: []const u8,
    pin: Pin,
    abort: ?*const abort_util.AbortSignal,
    deadline_ms: i64,
    rename_ops: RenameOps,
    inject_fallback_path: bool,
    used_fallback: bool,
    hops: u8,
) Error!Outcome {
    const extracted_prov = try std.fmt.allocPrint(arena, "{s}.provenance.json", .{extracted_bin});
    const extracted_receipt = try std.fmt.allocPrint(arena, "{s}.build-receipt.json", .{extracted_bin});

    const binary_size = try verifyRegularAndDigest(io, extracted_bin, pin.binary_sha256, pin.binary_bytes);
    verifySidecars(arena, extracted_bin, pin.binary_sha256, binary_size) catch return error.ProvenanceInvalid;
    setExecutableIfPosix(arena, extracted_bin);

    if (lock.location == .prefix) {
        const final_bin = try publishPrefix(
            arena,
            io,
            lock.root_dir,
            staging_dir,
            extracted_bin,
            extracted_prov,
            extracted_receipt,
            abort,
            deadline_ms,
            rename_ops,
        );
        cleanupLeftoversLocked(arena, io, lock.root_dir, null, false);
        return .{
            .path = try allocator.dupeZ(u8, final_bin),
            .location = .prefix,
            .status = .installed,
            .used_fallback_source = used_fallback,
            .hops = hops,
        };
    } else {
        const gen = generationName(pin.binary_sha256);
        const final_bin = try publishFallbackGeneration(
            arena,
            io,
            lock.root_dir,
            staging_dir,
            gen,
            extracted_bin,
            extracted_prov,
            extracted_receipt,
            pin.binary_sha256,
            abort,
            deadline_ms,
            rename_ops,
        );
        if (inject_fallback_path) {
            try toolchain.setLeanKernelFallbackPath(final_bin);
        }
        cleanupLeftoversLocked(arena, io, lock.root_dir, &gen, true);
        return .{
            .path = try allocator.dupeZ(u8, final_bin),
            .location = .state_fallback,
            .status = .installed,
            .generation = gen,
            .used_fallback_source = used_fallback,
            .hops = hops,
        };
    }
}

pub fn installFromLocal(allocator: std.mem.Allocator, io: std.Io, opts: LocalOptions) Error!Outcome {
    if (opts.abort) |sig| if (sig.isAborted()) return error.Aborted;
    if (opts.state_root.len == 0 or opts.from_path.len == 0) return error.InvalidArchivePin;
    if (!isLowerHex64(&opts.pin.binary_sha256)) return error.InvalidArchivePin;
    if (opts.pin.binary_bytes) |bytes| if (bytes == 0) return error.InvalidArchivePin;

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const deadline_ms = time.nowMs() + @as(i64, @intCast(@min(opts.total_budget_ms, @as(u64, std.math.maxInt(i64)))));
    const from_z = try arena.dupeZ(u8, opts.from_path);
    const from_stat = pfs.statNoFollow(from_z.ptr) catch |err| switch (err) {
        error.NotFound => return error.SourceNotFound,
        error.Unavailable => return error.ReadError,
    };
    if (from_stat.kind == .symlink) return error.SymlinkRefused;

    if (from_stat.kind == .directory) {
        const nested = try std.fs.path.join(arena, &.{ opts.from_path, "libexec", "metacodes", kernel_binary_name });
        const direct = try std.fs.path.join(arena, &.{ opts.from_path, kernel_binary_name });
        const nested_z = try arena.dupeZ(u8, nested);
        const src_bin = if (pfs.statNoFollow(nested_z.ptr)) |_|
            nested
        else |_|
            direct;
        const src_prov = try std.fmt.allocPrint(arena, "{s}.provenance.json", .{src_bin});
        const src_receipt = try std.fmt.allocPrint(arena, "{s}.build-receipt.json", .{src_bin});

        const src_size = try verifyRegularAndDigest(io, src_bin, opts.pin.binary_sha256, opts.pin.binary_bytes);
        verifySidecars(arena, src_bin, opts.pin.binary_sha256, src_size) catch return error.ProvenanceInvalid;

        const target_opts: Options = .{
            .prefix_dir = opts.prefix_dir,
            .state_root = opts.state_root,
            .pin = opts.pin,
            .total_budget_ms = opts.total_budget_ms,
            .abort = opts.abort,
            .rename_ops = opts.rename_ops,
            .inject_fallback_path = opts.inject_fallback_path,
            .location_failure = opts.location_failure,
        };
        var lock = try acquireTargetLock(arena, target_opts, deadline_ms);
        defer lock.close();
        cleanupLeftoversLocked(arena, io, lock.root_dir, null, false);

        const staging_dir = try std.fs.path.join(arena, &.{ lock.root_dir, staging_dir_name });
        const payload_dir = try std.fs.path.join(arena, &.{ staging_dir, "payload" });
        defer std.Io.Dir.cwd().deleteTree(io, staging_dir) catch {};
        std.Io.Dir.cwd().createDirPath(io, payload_dir) catch return error.MkdirFailed;

        const staged_bin = try std.fs.path.join(arena, &.{ payload_dir, kernel_binary_name });
        const staged_prov = try std.fmt.allocPrint(arena, "{s}.provenance.json", .{staged_bin});
        const staged_receipt = try std.fmt.allocPrint(arena, "{s}.build-receipt.json", .{staged_bin});

        const cwd = std.Io.Dir.cwd();
        cwd.copyFile(src_bin, cwd, staged_bin, io, .{}) catch return error.WriteFailed;
        cwd.copyFile(src_prov, cwd, staged_prov, io, .{}) catch return error.ProvenanceInvalid;
        cwd.copyFile(src_receipt, cwd, staged_receipt, io, .{}) catch return error.ProvenanceInvalid;

        return publishVerifiedFromFiles(
            allocator,
            arena,
            io,
            &lock,
            staging_dir,
            staged_bin,
            opts.pin,
            opts.abort,
            deadline_ms,
            opts.rename_ops,
            opts.inject_fallback_path,
            false,
            0,
        );
    }

    if (from_stat.kind != .regular) return error.UnsupportedArchiveFormat;
    const format = unit_archive.Format.of(opts.from_path) orelse return error.UnsupportedArchiveFormat;
    if (opts.pin.archive == null and opts.pin.alt_archive == null) return error.ArchivePinMissing;
    const matched = matchingArchivePin(opts.pin, format) orelse return error.ArchivePinFormatMismatch;
    if (!isLowerHex64(&matched.sha256) or matched.bytes == 0) return error.InvalidArchivePin;
    _ = try validateArchiveName(matched.name);

    const target_opts: Options = .{
        .prefix_dir = opts.prefix_dir,
        .state_root = opts.state_root,
        .pin = opts.pin,
        .total_budget_ms = opts.total_budget_ms,
        .abort = opts.abort,
        .rename_ops = opts.rename_ops,
        .inject_fallback_path = opts.inject_fallback_path,
        .location_failure = opts.location_failure,
    };
    var lock = try acquireTargetLock(arena, target_opts, deadline_ms);
    defer lock.close();
    cleanupLeftoversLocked(arena, io, lock.root_dir, null, false);

    const staging_dir = try std.fs.path.join(arena, &.{ lock.root_dir, staging_dir_name });
    const payload_dir = try std.fs.path.join(arena, &.{ staging_dir, "payload" });
    defer std.Io.Dir.cwd().deleteTree(io, staging_dir) catch {};
    std.Io.Dir.cwd().createDirPath(io, payload_dir) catch return error.MkdirFailed;

    const staged_archive = try std.fs.path.join(arena, &.{ staging_dir, "archive.bin" });
    try copyArchiveNoFollow(io, from_z.ptr, staged_archive, matched.bytes);

    const archive_stat = std.Io.Dir.cwd().statFile(io, staged_archive, .{}) catch return error.ReadError;
    if (archive_stat.size != matched.bytes) return error.ArchiveSizeMismatch;
    const archive_digest = file_digest.fileSha256(io, staged_archive) catch return error.ReadError;
    if (!std.mem.eql(u8, &archive_digest, &matched.sha256)) return error.DigestMismatch;

    if (opts.after_local_verify_hook) |hook| hook(opts.after_local_verify_ctx);

    return extractAndPublishVerified(
        allocator,
        arena,
        io,
        &lock,
        staging_dir,
        payload_dir,
        staged_archive,
        format,
        opts.pin,
        opts.abort,
        deadline_ms,
        opts.rename_ops,
        opts.inject_fallback_path,
        false,
        0,
    );
}

fn copyArchiveNoFollow(io: std.Io, src_z: [*:0]const u8, dst_path: []const u8, expected_bytes: u64) Error!void {
    const src_fd = pfs.open(src_z, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true }, @as(c_uint, 0));
    if (src_fd < 0) {
        if (pfs.lastErrnoIs(.LOOP)) return error.SymlinkRefused;
        if (pfs.lastErrnoIs(.NOENT)) return error.SourceNotFound;
        return error.ReadError;
    }
    defer _ = pfs.close(src_fd);
    const info = pfs.fileInfo(src_fd) catch return error.ReadError;
    if (!info.is_regular) return error.UnsupportedArchiveFormat;
    if (info.size < 0 or @as(u64, @intCast(info.size)) != expected_bytes) return error.ArchiveSizeMismatch;

    var dst = std.Io.Dir.cwd().createFile(io, dst_path, .{ .truncate = true }) catch return error.WriteFailed;
    defer dst.close(io);
    var write_buf: [64 * 1024]u8 = undefined;
    var writer = dst.writer(io, &write_buf);
    var read_buf: [64 * 1024]u8 = undefined;
    var total: u64 = 0;
    while (true) {
        const n = pfs.read(src_fd, &read_buf);
        if (n < 0) return error.ReadError;
        if (n == 0) break;
        const count: u64 = @intCast(n);
        if (total + count > expected_bytes) return error.ArchiveSizeMismatch;
        writer.interface.writeAll(read_buf[0..@intCast(n)]) catch return error.WriteFailed;
        total += count;
    }
    writer.interface.flush() catch return error.WriteFailed;
    if (total != expected_bytes) return error.ArchiveSizeMismatch;
}

fn openSmallFile(path: [*:0]const u8) pfs.Fd {
    return pfs.openReadSharedNoFollow(path);
}

fn readSmallFilePfs(arena: std.mem.Allocator, path: []const u8, max_bytes: usize) ?[]u8 {
    const path_z = arena.dupeZ(u8, path) catch return null;
    const fd = openSmallFile(path_z.ptr);
    if (fd < 0) return null;
    defer _ = pfs.close(fd);
    var out: std.ArrayList(u8) = .empty;
    var buf: [256]u8 = undefined;
    while (true) {
        const n = pfs.read(fd, &buf);
        if (n < 0) return null;
        if (n == 0) break;
        const count: usize = @intCast(n);
        if (out.items.len + count > max_bytes) return null;
        out.appendSlice(arena, buf[0..count]) catch return null;
    }
    return out.items;
}

pub const dev_archive_missing_hint = "this development build's Lean archive is not published; run: ";

pub fn isDevelopmentVersion(version: []const u8) bool {
    return std.mem.indexOfScalar(u8, version, '-') != null;
}

pub fn isArchiveUnavailable(err: anyerror) bool {
    return err == error.HttpStatus or err == error.MissingOnMirror or err == error.ArchivePinMissing;
}

const InstallRecordSource = struct {
    update_source: ?struct {
        kind: []const u8 = "",
        path: ?[]const u8 = null,
    } = null,
};

pub fn devInstallCommand(arena: std.mem.Allocator, prefix_dir: []const u8) ?[]const u8 {
    const record_path = std.fs.path.join(arena, &.{ prefix_dir, "etc", "metacodes", "install.json" }) catch return null;
    const bytes = readSmallFilePfs(arena, record_path, 64 << 10) orelse return null;
    const record = std.json.parseFromSliceLeaky(InstallRecordSource, arena, bytes, .{ .ignore_unknown_fields = true }) catch return null;
    const source = record.update_source orelse return null;
    if (!std.mem.eql(u8, source.kind, "checkout")) return null;
    const checkout = source.path orelse return null;
    if (checkout.len == 0) return null;
    const exe = std.fs.path.join(arena, &.{ prefix_dir, "bin", if (is_windows) "metacodes.exe" else "metacodes" }) catch return null;
    const from = std.fs.path.join(arena, &.{ checkout, "zig-out", "dev-unit-lean" }) catch return null;
    return std.fmt.allocPrint(arena, "{s} lean install --from {s}", .{ exe, from }) catch null;
}

pub fn probeFallback(arena: std.mem.Allocator, state_root: []const u8) FallbackProbe {
    if (state_root.len == 0) return .absent;
    const root_dir = fallbackRoot(arena, state_root) catch return .absent;
    const current_path = std.fs.path.join(arena, &.{ root_dir, current_pointer_name }) catch return .absent;
    const current_z = arena.dupeZ(u8, current_path) catch return .absent;
    const current_stat = pfs.statNoFollow(current_z.ptr) catch |err| switch (err) {
        error.NotFound => return .absent,
        error.Unavailable => return .corrupt,
    };
    if (current_stat.kind != .regular) return .corrupt;
    const raw = readSmallFilePfs(arena, current_path, max_current_file_bytes) orelse return .corrupt;
    const gen_name = std.mem.trim(u8, raw, " \t\r\n");
    if (!isValidGenName(gen_name)) return .corrupt;
    const gen_dir = std.fs.path.join(arena, &.{ root_dir, gen_name }) catch return .corrupt;
    const owner_path = std.fs.path.join(arena, &.{ gen_dir, owner_file_name }) catch return .corrupt;
    const owner_z = arena.dupeZ(u8, owner_path) catch return .corrupt;
    const owner_stat = pfs.statNoFollow(owner_z.ptr) catch return .corrupt;
    if (owner_stat.kind != .regular) return .corrupt;
    const owner_raw = readSmallFilePfs(arena, owner_path, max_owner_file_bytes) orelse return .corrupt;
    const owner_trimmed = std.mem.trim(u8, owner_raw, " \t\r\n");
    if (!isLowerHex64(owner_trimmed)) return .corrupt;
    const bin_path = std.fs.path.join(arena, &.{ gen_dir, kernel_binary_name }) catch return .corrupt;
    const bin_z = arena.dupeZ(u8, bin_path) catch return .corrupt;
    const bin_stat = pfs.statNoFollow(bin_z.ptr) catch return .corrupt;
    if (bin_stat.kind != .regular) return .corrupt;
    return .{ .found = .{
        .path = bin_path,
        .generation = gen_name[0..20].*,
        .owner_sha256 = owner_trimmed[0..64].*,
    } };
}

fn isDirDownloading(arena: std.mem.Allocator, root_dir: []const u8) bool {
    const lock_path = std.fs.path.join(arena, &.{ root_dir, lock_file_name }) catch return false;
    const lock_z = arena.dupeZ(u8, lock_path) catch return false;
    const fd = pfs.open(lock_z.ptr, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true }, @as(c_uint, 0));
    if (fd < 0) return false;
    defer _ = pfs.close(fd);
    pfs.tryLockExclusive(fd) catch |err| switch (err) {
        error.WouldBlock => {
            const staging_path = std.fs.path.join(arena, &.{ root_dir, staging_dir_name }) catch return false;
            const downloads_path = std.fs.path.join(arena, &.{ root_dir, downloads_dir_name }) catch return false;
            const staging_z = arena.dupeZ(u8, staging_path) catch return false;
            const downloads_z = arena.dupeZ(u8, downloads_path) catch return false;
            return pfs.exists(staging_z.ptr) or pfs.exists(downloads_z.ptr);
        },
        error.LockFailed => return false,
    };
    return false;
}

pub fn isDownloading(arena: std.mem.Allocator, prefix_dir: ?[]const u8, state_root: []const u8) bool {
    if (prefix_dir) |prefix| if (prefix.len > 0) {
        if (prefixLibexecDir(arena, prefix)) |root_dir| {
            if (isDirDownloading(arena, root_dir)) return true;
        } else |_| {}
    };
    if (state_root.len > 0) {
        if (fallbackRoot(arena, state_root)) |root_dir| {
            if (isDirDownloading(arena, root_dir)) return true;
        } else |_| {}
    }
    return false;
}

pub fn inspectStatus(allocator: std.mem.Allocator, io: std.Io, opts: StatusOptions) error{OutOfMemory}!Status {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const legacy_env = paths.legacyKernelEnvSet();
    const env_present = paths.envIsSet("METACODES_LEAN_KERNEL_PATH") or paths.envIsPresent("METACODES_LEAN_KERNEL_SHA256");
    if (env_present) {
        switch (formal_runtime.loadConfigFromEnv()) {
            .configured => |cfg| {
                const env_path = try allocator.dupe(u8, cfg.checker_path);
                errdefer allocator.free(env_path);
                const actual = verifyRegularAndDigest(io, cfg.checker_path, cfg.expected_sha256, opts.expected_bytes) catch |err| {
                    const actual_sha = hashRegularNoFollow(io, cfg.checker_path);
                    return .{
                        .kind = .env_override,
                        .path = env_path,
                        .source = "env",
                        .expected_sha256 = cfg.expected_sha256,
                        .actual_sha256 = actual_sha,
                        .provenance_valid = if (err == error.BinaryMissingInArchive) null else false,
                        .legacy_env = legacy_env,
                        .env_invalid = false,
                        .has_archive_pin = opts.has_archive_pin,
                    };
                };
                const prov_ok = blk: {
                    verifySidecars(arena, cfg.checker_path, cfg.expected_sha256, actual) catch break :blk false;
                    break :blk true;
                };
                return .{
                    .kind = if (prov_ok) .installed_ok else .env_override,
                    .path = env_path,
                    .source = "env",
                    .expected_sha256 = cfg.expected_sha256,
                    .actual_sha256 = cfg.expected_sha256,
                    .provenance_valid = prov_ok,
                    .legacy_env = legacy_env,
                    .has_archive_pin = opts.has_archive_pin,
                };
            },
            else => return .{
                .kind = .env_override,
                .source = "env",
                .expected_sha256 = opts.expected_sha256,
                .legacy_env = legacy_env,
                .env_invalid = true,
                .has_archive_pin = opts.has_archive_pin,
            },
        }
    }

    if (opts.prefix_dir) |prefix_dir| if (prefix_dir.len > 0) {
        const prefix_root = try prefixLibexecDir(arena, prefix_dir);
        const bin_path = try std.fs.path.join(arena, &.{ prefix_root, kernel_binary_name });
        const bin_z = try arena.dupeZ(u8, bin_path);
        if (pfs.statNoFollow(bin_z.ptr)) |st| {
            return inspectFileStatus(allocator, arena, io, bin_path, .prefix, null, st.kind, opts, legacy_env);
        } else |_| {}
    };

    switch (probeFallback(arena, opts.state_root)) {
        .absent => {},
        .corrupt => return .{
            .kind = .corrupt,
            .location = .state_fallback,
            .source = "state_fallback",
            .expected_sha256 = opts.expected_sha256,
            .provenance_valid = false,
            .legacy_env = legacy_env,
            .has_archive_pin = opts.has_archive_pin,
        },
        .found => |found| {
            const bin_z = try arena.dupeZ(u8, found.path);
            const st = pfs.statNoFollow(bin_z.ptr) catch return .{
                .kind = .corrupt,
                .location = .state_fallback,
                .path = try allocator.dupe(u8, found.path),
                .source = "state_fallback",
                .expected_sha256 = opts.expected_sha256,
                .provenance_valid = false,
                .generation = found.generation,
                .legacy_env = legacy_env,
                .has_archive_pin = opts.has_archive_pin,
            };
            var status = try inspectFileStatus(allocator, arena, io, found.path, .state_fallback, found.generation, st.kind, opts, legacy_env);
            if (status.kind == .installed_ok) {
                if (status.actual_sha256) |actual| {
                    if (!std.mem.eql(u8, &found.owner_sha256, &actual)) {
                        status.kind = .digest_mismatch;
                        return status;
                    }
                }
                if (opts.expected_sha256) |want| {
                    if (!std.mem.eql(u8, &found.owner_sha256, &want)) {
                        status.kind = .digest_mismatch;
                    }
                }
            }
            return status;
        },
    }

    return .{
        .kind = .not_installed,
        .expected_sha256 = opts.expected_sha256,
        .legacy_env = legacy_env,
        .has_archive_pin = opts.has_archive_pin,
    };
}

fn hashRegularNoFollow(io: std.Io, path: []const u8) ?[64]u8 {
    var buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    if (path.len >= buf.len) return null;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    const st = pfs.statNoFollow(buf[0..path.len :0]) catch return null;
    if (st.kind != .regular) return null;
    return file_digest.fileSha256(io, path) catch null;
}

fn inspectFileStatus(
    allocator: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    bin_path: []const u8,
    location: InstallLocation,
    generation: ?[20]u8,
    kind: pfs.PathStat.Kind,
    opts: StatusOptions,
    legacy_env: ?[]const u8,
) error{OutOfMemory}!Status {
    const owned_path = try allocator.dupe(u8, bin_path);
    errdefer allocator.free(owned_path);
    const source: []const u8 = if (location == .prefix) "prefix" else "state_fallback";
    if (kind != .regular) {
        return .{
            .kind = .corrupt,
            .location = location,
            .path = owned_path,
            .source = source,
            .expected_sha256 = opts.expected_sha256,
            .provenance_valid = false,
            .generation = generation,
            .legacy_env = legacy_env,
            .has_archive_pin = opts.has_archive_pin,
        };
    }
    const stat = std.Io.Dir.cwd().statFile(io, bin_path, .{}) catch return .{
        .kind = .corrupt,
        .location = location,
        .path = owned_path,
        .source = source,
        .expected_sha256 = opts.expected_sha256,
        .provenance_valid = false,
        .generation = generation,
        .legacy_env = legacy_env,
        .has_archive_pin = opts.has_archive_pin,
    };
    const actual_sha = file_digest.fileSha256(io, bin_path) catch return .{
        .kind = .corrupt,
        .location = location,
        .path = owned_path,
        .source = source,
        .expected_sha256 = opts.expected_sha256,
        .provenance_valid = false,
        .generation = generation,
        .legacy_env = legacy_env,
        .has_archive_pin = opts.has_archive_pin,
    };
    const prov_ok = blk: {
        verifySidecars(arena, bin_path, actual_sha, stat.size) catch break :blk false;
        break :blk true;
    };
    const expected_ok = if (opts.expected_sha256) |want| std.mem.eql(u8, &actual_sha, &want) else true;
    const status_kind: StatusKind = if (!prov_ok)
        .corrupt
    else if (!expected_ok)
        .digest_mismatch
    else
        .installed_ok;
    return .{
        .kind = status_kind,
        .location = location,
        .path = owned_path,
        .source = source,
        .expected_sha256 = opts.expected_sha256,
        .actual_sha256 = actual_sha,
        .provenance_valid = prov_ok,
        .generation = generation,
        .legacy_env = legacy_env,
        .has_archive_pin = opts.has_archive_pin,
    };
}

pub fn remove(allocator: std.mem.Allocator, io: std.Io, opts: RemoveOptions) Error!RemoveOutcome {
    if (opts.abort) |sig| if (sig.isAborted()) return error.Aborted;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const deadline_ms = time.nowMs() + @as(i64, @intCast(@min(opts.total_budget_ms, @as(u64, std.math.maxInt(i64)))));
    var outcome: RemoveOutcome = .{};

    if (opts.prefix_dir) |prefix_dir| if (prefix_dir.len > 0) {
        const prefix_root = try prefixLibexecDir(arena, prefix_dir);
        const prefix_z = try arena.dupeZ(u8, prefix_root);
        if (pfs.exists(prefix_z.ptr)) {
            const fd = tryAcquireLock(arena, prefix_root, 0o755, opts.abort, deadline_ms) catch |err| switch (err) {
                error.ReadOnly => null,
                error.MkdirFailed => return error.MkdirFailed,
                error.LockFailed => return error.LockFailed,
                error.Timeout => return error.Timeout,
                error.Aborted => return error.Aborted,
                error.OutOfMemory => return error.OutOfMemory,
            };
            if (fd) |lock_fd| {
                defer _ = pfs.close(lock_fd);
                outcome.removed_prefix = removePrefixLeanFiles(arena, io, prefix_root);
                cleanupLeftoversLocked(arena, io, prefix_root, null, false);
            } else {
                outcome.prefix_read_only = true;
            }
        }
    };

    if (opts.state_root.len > 0) {
        const fb_root = try fallbackRoot(arena, opts.state_root);
        const fb_z = try arena.dupeZ(u8, fb_root);
        if (pfs.exists(fb_z.ptr)) {
            const lock_fd = tryAcquireLock(arena, fb_root, 0o700, opts.abort, deadline_ms) catch |err| switch (err) {
                error.ReadOnly, error.MkdirFailed => return error.MkdirFailed,
                error.LockFailed => return error.LockFailed,
                error.Timeout => return error.Timeout,
                error.Aborted => return error.Aborted,
                error.OutOfMemory => return error.OutOfMemory,
            };
            {
                defer _ = pfs.close(lock_fd);
                outcome.removed_fallback = removeFallbackContents(arena, io, fb_root, opts.abort, deadline_ms, opts.rename_ops);
            }
        }
    }

    toolchain.setLeanKernelFallbackPath(null) catch {};
    return outcome;
}

fn removePrefixLeanFiles(arena: std.mem.Allocator, io: std.Io, prefix_root: []const u8) bool {
    var removed = false;
    const names = [_][]const u8{
        kernel_binary_name,
        kernel_binary_name ++ ".provenance.json",
        kernel_binary_name ++ ".build-receipt.json",
    };
    for (names) |name| {
        const path = std.fs.path.join(arena, &.{ prefix_root, name }) catch continue;
        const path_z = arena.dupeZ(u8, path) catch continue;
        if (pfs.statNoFollow(path_z.ptr)) |_| {
            std.Io.Dir.cwd().deleteFile(io, path) catch continue;
            removed = true;
        } else |_| {}
    }
    return removed;
}

fn removeFallbackContents(
    arena: std.mem.Allocator,
    io: std.Io,
    fb_root: []const u8,
    abort: ?*const abort_util.AbortSignal,
    deadline_ms: i64,
    rename_ops: RenameOps,
) bool {
    var removed = false;
    const current_path = std.fs.path.join(arena, &.{ fb_root, current_pointer_name }) catch return false;
    const current_z = arena.dupeZ(u8, current_path) catch return false;
    if (pfs.statNoFollow(current_z.ptr)) |_| {
        std.Io.Dir.cwd().deleteFile(io, current_path) catch {};
        removed = true;
    } else |_| {}

    var dir = std.Io.Dir.cwd().openDir(io, fb_root, .{ .iterate = true }) catch return removed;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        const name = entry.name;
        if (std.mem.eql(u8, name, lock_file_name)) continue;
        const full_path = std.fs.path.join(arena, &.{ fb_root, name }) catch continue;
        const full_z = arena.dupeZ(u8, full_path) catch continue;
        const st = pfs.statNoFollow(full_z.ptr) catch continue;
        if (std.mem.eql(u8, name, downloads_dir_name) or
            std.mem.eql(u8, name, staging_dir_name) or
            std.mem.startsWith(u8, name, retired_prefix))
        {
            switch (st.kind) {
                .symlink, .regular => dir.deleteFile(io, name) catch {},
                .directory => dir.deleteTree(io, name) catch {},
                else => {},
            }
            continue;
        }
        if (std.mem.startsWith(u8, name, tmp_prefix)) {
            switch (st.kind) {
                .symlink, .regular => dir.deleteFile(io, name) catch {},
                .directory => dir.deleteTree(io, name) catch {},
                else => {},
            }
            continue;
        }
        if (st.kind == .directory and isValidGenName(name)) {
            if (readOwnerSha256(io, full_path, arena) == null) continue;
            retirePath(arena, io, fb_root, full_path, abort, deadline_ms, rename_ops);
            removed = true;
        }
    }
    return removed;
}

const DownloadOutcome = struct {
    used_fallback: bool,
    hops: u8,
};

fn downloadArchiveDualSource(
    arena: std.mem.Allocator,
    io: std.Io,
    sources: Sources,
    clean_version: []const u8,
    archive: ArchivePin,
    dest: []const u8,
    opts: Options,
    overall_deadline_ms: i64,
) Error!DownloadOutcome {
    const partial = try std.fmt.allocPrint(arena, "{s}.partial", .{dest});
    const primary_url = try std.fmt.allocPrint(arena, "{s}/v{s}/{s}", .{ sources.primary_base, clean_version, archive.name });
    const fallback_url = try std.fmt.allocPrint(arena, "{s}/{s}/{s}", .{ sources.fallback_base, clean_version, archive.name });

    if (opts.abort) |sig| if (sig.isAborted()) return error.Aborted;
    const now_ms = time.nowMs();
    const total_rem = overall_deadline_ms - now_ms;
    if (total_rem <= 0) return error.Timeout;

    const primary_budget = @min(@as(i64, @intCast(@min(opts.primary_budget_ms, std.math.maxInt(i64)))), total_rem);
    const primary_deadline = now_ms + primary_budget;
    var report: curl_download.Report = .{};

    const primary_res = curl_download.downloadToFile(arena, io, primary_url, dest, .{
        .curl = opts.curl_path,
        .max_bytes = archive.bytes,
        .expected_sha256 = &archive.sha256,
        .allowed_redirect_prefix = sources.primary_redirect_prefix,
        .deadline_ms = primary_deadline,
        .connect_timeout_s = opts.primary_connect_timeout_s,
        .max_time_s = opts.primary_max_time_s,
        .retries = 0,
        .abort = opts.abort,
        .progress_ctx = opts.progress_ctx,
        .progress_cb = opts.progress_cb,
        .progress_interval_ms = opts.progress_interval_ms,
    }, &report);

    if (primary_res) |res| {
        return .{ .used_fallback = false, .hops = res.hops };
    } else |raw_err| {
        std.Io.Dir.cwd().deleteFile(io, partial) catch {};
        std.Io.Dir.cwd().deleteFile(io, dest) catch {};
        const primary_err = mapCurlError(raw_err);
        switch (primary_err) {
            error.Aborted,
            error.CurlUnavailable,
            error.InvalidUrl,
            error.InsecureUrl,
            error.UrlHasCredentials,
            error.OutOfMemory,
            => return primary_err,
            else => {},
        }

        var fb_attempt: u8 = 0;
        while (true) {
            if (opts.abort) |sig| if (sig.isAborted()) return error.Aborted;
            const fb_rem = overall_deadline_ms - time.nowMs();
            if (fb_rem <= 0) return error.Timeout;

            var fb_report: curl_download.Report = .{};
            const fb_res = curl_download.downloadToFile(arena, io, fallback_url, dest, .{
                .curl = opts.curl_path,
                .max_bytes = archive.bytes,
                .expected_sha256 = &archive.sha256,
                .allowed_redirect_prefix = sources.fallback_redirect_prefix,
                .deadline_ms = overall_deadline_ms,
                .connect_timeout_s = opts.fallback_connect_timeout_s,
                .max_time_s = opts.fallback_max_time_s,
                .retries = 0,
                .abort = opts.abort,
                .progress_ctx = opts.progress_ctx,
                .progress_cb = opts.progress_cb,
                .progress_interval_ms = opts.progress_interval_ms,
            }, &fb_report) catch |raw_fb_err| {
                std.Io.Dir.cwd().deleteFile(io, partial) catch {};
                std.Io.Dir.cwd().deleteFile(io, dest) catch {};
                const fb_err = mapCurlError(raw_fb_err);
                const retryable = switch (fb_err) {
                    error.ConnectFailed, error.TransferFailed, error.HttpStatus => true,
                    else => false,
                };
                if (retryable and fb_attempt == 0 and overall_deadline_ms - time.nowMs() > 2_000) {
                    fb_attempt += 1;
                    var waited: u64 = 0;
                    while (waited < 1_000) {
                        if (opts.abort) |sig| if (sig.isAborted()) return error.Aborted;
                        const rem = overall_deadline_ms - time.nowMs();
                        if (rem <= 0) return error.Timeout;
                        const step = @min(@as(u64, 50), @min(1_000 - waited, @as(u64, @intCast(rem))));
                        time.sleepMs(step);
                        waited += step;
                    }
                    continue;
                }
                if (primary_err == error.DigestMismatch and fb_err != error.Aborted and fb_err != error.Timeout) {
                    return error.DigestMismatch;
                }
                return fb_err;
            };
            return .{ .used_fallback = true, .hops = fb_res.hops };
        }
    }
}

fn mapCurlError(err: anyerror) Error {
    return switch (err) {
        error.CurlUnavailable => error.CurlUnavailable,
        error.SpawnFailed => error.SpawnFailed,
        error.PipeFailed => error.PipeFailed,
        error.ReadError => error.ReadError,
        error.RenameFailed => error.RenameFailed,
        error.InvalidUrl => error.InvalidUrl,
        error.InsecureUrl => error.InsecureUrl,
        error.UrlHasCredentials => error.UrlHasCredentials,
        error.RedirectDisallowed => error.RedirectDisallowed,
        error.HttpStatus => error.HttpStatus,
        error.MissingOnMirror => error.MissingOnMirror,
        error.TooLarge => error.TooLarge,
        error.DigestMismatch => error.DigestMismatch,
        error.ConnectFailed => error.ConnectFailed,
        error.TransferFailed => error.TransferFailed,
        error.Timeout => error.Timeout,
        error.Aborted => error.Aborted,
        error.OutOfMemory => error.OutOfMemory,
        else => error.TransferFailed,
    };
}

fn verifyRegularAndDigest(io: std.Io, path: []const u8, expected_sha256: [64]u8, expected_bytes: ?u64) Error!u64 {
    var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    if (path.len >= path_buf.len) return error.BinaryMissingInArchive;
    @memcpy(path_buf[0..path.len], path);
    path_buf[path.len] = 0;
    const st = pfs.statNoFollow(path_buf[0..path.len :0]) catch return error.BinaryMissingInArchive;
    if (st.kind == .symlink) return error.SymlinkRefused;
    if (st.kind != .regular) return error.BinaryMissingInArchive;
    const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch return error.BinaryMissingInArchive;
    if (stat.kind != .file) return error.BinaryMissingInArchive;
    if (expected_bytes) |want| if (stat.size != want) return error.BinarySizeMismatch;
    const digest = file_digest.fileSha256(io, path) catch return error.BinaryMissingInArchive;
    if (!std.mem.eql(u8, &digest, &expected_sha256)) return error.BinaryDigestMismatch;
    return stat.size;
}

fn verifySidecars(arena: std.mem.Allocator, bin_path: []const u8, expected_sha256: [64]u8, binary_bytes: u64) !void {
    var formal = try provenance.loadAdjacent(arena, bin_path, expected_sha256, binary_bytes);
    defer formal.deinit();
    var project = try project_provenance.loadAdjacent(arena, bin_path, expected_sha256, binary_bytes);
    defer project.deinit();
}

fn verifyInstalledBinary(arena: std.mem.Allocator, io: std.Io, bin_path: []const u8, pin: Pin) bool {
    if (!isLowerHex64(&pin.binary_sha256)) return false;
    const size = verifyRegularAndDigest(io, bin_path, pin.binary_sha256, pin.binary_bytes) catch return false;
    verifySidecars(arena, bin_path, pin.binary_sha256, size) catch return false;
    return true;
}

fn readOwnerSha256(io: std.Io, dir_path: []const u8, arena: std.mem.Allocator) ?[64]u8 {
    const owner_path = std.fs.path.join(arena, &.{ dir_path, owner_file_name }) catch return null;
    const raw = std.Io.Dir.cwd().readFileAlloc(io, owner_path, arena, .limited(max_owner_file_bytes)) catch return null;
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (!isLowerHex64(trimmed)) return null;
    return trimmed[0..64].*;
}

fn verifyGenerationDir(arena: std.mem.Allocator, io: std.Io, gen_dir: []const u8, pin: Pin) bool {
    const owner = readOwnerSha256(io, gen_dir, arena) orelse return false;
    if (!std.mem.eql(u8, &owner, &pin.binary_sha256)) return false;
    const bin_path = std.fs.path.join(arena, &.{ gen_dir, kernel_binary_name }) catch return false;
    return verifyInstalledBinary(arena, io, bin_path, pin);
}

fn isValidGenName(name: []const u8) bool {
    if (name.len != 20) return false;
    if (!std.mem.startsWith(u8, name, gen_prefix)) return false;
    for (name[gen_prefix.len..]) |c| {
        if (!std.ascii.isDigit(c) and !(c >= 'a' and c <= 'f')) return false;
    }
    return true;
}

const FoundFallback = struct {
    path: []const u8,
    generation: [20]u8,
};

fn findValidFallbackBinary(arena: std.mem.Allocator, io: std.Io, state_root: []const u8, pin: Pin) Error!?FoundFallback {
    if (!isLowerHex64(&pin.binary_sha256)) return null;
    const root_dir = try fallbackRoot(arena, state_root);
    const current_path = try std.fs.path.join(arena, &.{ root_dir, current_pointer_name });
    const raw = std.Io.Dir.cwd().readFileAlloc(io, current_path, arena, .limited(max_current_file_bytes)) catch return null;
    const gen_name = std.mem.trim(u8, raw, " \t\r\n");
    if (!isValidGenName(gen_name)) return null;
    const expected_gen = generationName(pin.binary_sha256);
    if (!std.mem.eql(u8, gen_name, &expected_gen)) return null;
    const gen_dir = try std.fs.path.join(arena, &.{ root_dir, gen_name });
    if (!verifyGenerationDir(arena, io, gen_dir, pin)) return null;
    const bin_path = try std.fs.path.join(arena, &.{ gen_dir, kernel_binary_name });
    return .{ .path = bin_path, .generation = expected_gen };
}

fn setExecutableIfPosix(arena: std.mem.Allocator, path: []const u8) void {
    if (is_windows) return;
    const z = arena.dupeZ(u8, path) catch return;
    _ = pfs.chmod(z.ptr, 0o755);
}

pub fn renameWithBackoff(
    from: [*:0]const u8,
    to: [*:0]const u8,
    abort: ?*const abort_util.AbortSignal,
    deadline_ms: i64,
    ops: RenameOps,
) Error!void {
    const start_ms = time.nowMs();
    var delay_ms = ops.backoff_initial_ms;
    var attempt: u32 = 0;

    while (true) {
        if (abort) |sig| if (sig.isAborted()) return error.Aborted;
        ops.replace(ops.ctx, from, to) catch |err| {
            const retryable = switch (err) {
                error.InUse => true,
                error.AccessDenied => ops.retry_access_denied,
                error.ReplaceFailed => false,
            };
            attempt += 1;
            if (!retryable or attempt >= ops.max_attempts) return error.RenameFailed;
            const now_ms = time.nowMs();
            const elapsed_ms = now_ms - start_ms;
            if (elapsed_ms >= @as(i64, @intCast(ops.backoff_budget_ms))) return error.RenameFailed;
            const rem_deadline = deadline_ms - now_ms;
            if (rem_deadline <= 0) return error.Timeout;
            const rem_budget = @as(i64, @intCast(ops.backoff_budget_ms)) - elapsed_ms;
            const sleep_ms = @min(delay_ms, @as(u64, @intCast(@min(rem_deadline, rem_budget))));
            if (sleep_ms > 0) ops.sleep_ms(ops.ctx, sleep_ms);
            delay_ms = @min(delay_ms *| 2, ops.backoff_max_ms);
            continue;
        };
        return;
    }
}

fn replaceBinaryWithAside(
    arena: std.mem.Allocator,
    from: [*:0]const u8,
    to: [*:0]const u8,
    abort: ?*const abort_util.AbortSignal,
    deadline_ms: i64,
    ops: RenameOps,
) Error!void {
    renameWithBackoff(from, to, abort, deadline_ms, ops) catch |err| {
        if (err == error.Aborted or err == error.Timeout) return err;
        if (!ops.allow_rename_aside) return err;

        const pid = pproc.currentPid();
        const to_slice = std.mem.span(to);
        var aside_z: ?[:0]u8 = null;
        for (0..65) |n| {
            const candidate = if (n == 0)
                try std.fmt.allocPrintSentinel(arena, "{s}.{d}.old", .{ to_slice, pid }, 0)
            else
                try std.fmt.allocPrintSentinel(arena, "{s}.{d}.{d}.old", .{ to_slice, pid, n }, 0);
            if (pfs.exists(candidate.ptr)) continue;
            ops.replace(ops.ctx, to, candidate.ptr) catch continue;
            aside_z = candidate;
            break;
        }
        const moved_aside = aside_z orelse return err;
        renameWithBackoff(from, to, abort, deadline_ms, ops) catch |place_err| {
            ops.replace(ops.ctx, moved_aside.ptr, to) catch {};
            return place_err;
        };
        return;
    };
}

fn publishPrefix(
    arena: std.mem.Allocator,
    io: std.Io,
    prefix_root: []const u8,
    staging_dir: []const u8,
    extracted_bin: []const u8,
    extracted_prov: []const u8,
    extracted_receipt: []const u8,
    abort: ?*const abort_util.AbortSignal,
    deadline_ms: i64,
    ops: RenameOps,
) Error![]const u8 {
    const final_bin = try std.fs.path.join(arena, &.{ prefix_root, kernel_binary_name });
    const final_prov = try std.fmt.allocPrint(arena, "{s}.provenance.json", .{final_bin});
    const final_receipt = try std.fmt.allocPrint(arena, "{s}.build-receipt.json", .{final_bin});

    const cwd = std.Io.Dir.cwd();
    const backup_dir = try std.fs.path.join(arena, &.{ staging_dir, "backup" });
    var backup_prov: ?[:0]u8 = null;
    var backup_receipt: ?[:0]u8 = null;

    const dst_prov_z = try arena.dupeZ(u8, final_prov);
    const dst_receipt_z = try arena.dupeZ(u8, final_receipt);

    if (pfs.exists(dst_prov_z.ptr) or pfs.exists(dst_receipt_z.ptr)) {
        cwd.createDirPath(io, backup_dir) catch return error.MkdirFailed;
        if (pfs.exists(dst_prov_z.ptr)) {
            const b = try std.fs.path.join(arena, &.{ backup_dir, "provenance.json" });
            cwd.copyFile(final_prov, cwd, b, io, .{}) catch return error.WriteFailed;
            backup_prov = try arena.dupeZ(u8, b);
        }
        if (pfs.exists(dst_receipt_z.ptr)) {
            const b = try std.fs.path.join(arena, &.{ backup_dir, "build-receipt.json" });
            cwd.copyFile(final_receipt, cwd, b, io, .{}) catch return error.WriteFailed;
            backup_receipt = try arena.dupeZ(u8, b);
        }
    }

    const src_prov_z = try arena.dupeZ(u8, extracted_prov);
    const src_receipt_z = try arena.dupeZ(u8, extracted_receipt);
    const src_bin_z = try arena.dupeZ(u8, extracted_bin);
    const dst_bin_z = try arena.dupeZ(u8, final_bin);

    var prov_placed = false;
    var receipt_placed = false;
    errdefer {
        if (receipt_placed) {
            if (backup_receipt) |b| {
                ops.replace(ops.ctx, b.ptr, dst_receipt_z.ptr) catch {};
            } else {
                pfs.unlinkPath(dst_receipt_z.ptr) catch {};
            }
        }
        if (prov_placed) {
            if (backup_prov) |b| {
                ops.replace(ops.ctx, b.ptr, dst_prov_z.ptr) catch {};
            } else {
                pfs.unlinkPath(dst_prov_z.ptr) catch {};
            }
        }
    }

    try renameWithBackoff(src_prov_z.ptr, dst_prov_z.ptr, abort, deadline_ms, ops);
    prov_placed = true;
    try renameWithBackoff(src_receipt_z.ptr, dst_receipt_z.ptr, abort, deadline_ms, ops);
    receipt_placed = true;
    try replaceBinaryWithAside(arena, src_bin_z.ptr, dst_bin_z.ptr, abort, deadline_ms, ops);
    return final_bin;
}

fn writeFileSynced(io: std.Io, path: []const u8, contents: []const u8) Error!void {
    var file = std.Io.Dir.cwd().createFile(io, path, .{ .truncate = true }) catch return error.WriteFailed;
    defer file.close(io);
    var buf: [4096]u8 = undefined;
    var writer = file.writer(io, &buf);
    writer.interface.writeAll(contents) catch return error.WriteFailed;
    writer.interface.flush() catch return error.WriteFailed;
    file.sync(io) catch return error.WriteFailed;
}

fn randomHex32() [32]u8 {
    var raw: [16]u8 = undefined;
    if (!rng.randomBytes(&raw)) {
        const now = time.nowWallNs();
        const pid: u64 = @intCast(@as(u32, @bitCast(pproc.currentPid())));
        std.mem.writeInt(i128, &raw, now ^ @as(i128, pid), .little);
    }
    return std.fmt.bytesToHex(raw, .lower);
}

fn retirePath(arena: std.mem.Allocator, io: std.Io, root_dir: []const u8, target_path: []const u8, abort: ?*const abort_util.AbortSignal, deadline_ms: i64, ops: RenameOps) void {
    const tag = randomHex32();
    const retired_name = std.fmt.allocPrint(arena, "{s}{s}", .{ retired_prefix, &tag }) catch return;
    const retired_path = std.fs.path.join(arena, &.{ root_dir, retired_name }) catch return;
    const src_z = arena.dupeZ(u8, target_path) catch return;
    const dst_z = arena.dupeZ(u8, retired_path) catch return;
    renameWithBackoff(src_z.ptr, dst_z.ptr, abort, deadline_ms, ops) catch return;
    std.Io.Dir.cwd().deleteTree(io, retired_path) catch {};
}

fn writeCurrentPointer(
    arena: std.mem.Allocator,
    io: std.Io,
    root_dir: []const u8,
    gen_name: []const u8,
    abort: ?*const abort_util.AbortSignal,
    deadline_ms: i64,
    ops: RenameOps,
) Error!void {
    const tag = randomHex32();
    const tmp_name = try std.fmt.allocPrint(arena, "{s}current-{s}", .{ tmp_prefix, &tag });
    const tmp_path = try std.fs.path.join(arena, &.{ root_dir, tmp_name });
    const dst_path = try std.fs.path.join(arena, &.{ root_dir, current_pointer_name });
    const content = try std.fmt.allocPrint(arena, "{s}\n", .{gen_name});
    errdefer std.Io.Dir.cwd().deleteFile(io, tmp_path) catch {};
    try writeFileSynced(io, tmp_path, content);
    const tmp_z = try arena.dupeZ(u8, tmp_path);
    const dst_z = try arena.dupeZ(u8, dst_path);
    try renameWithBackoff(tmp_z.ptr, dst_z.ptr, abort, deadline_ms, ops);
}

fn publishFallbackGeneration(
    arena: std.mem.Allocator,
    io: std.Io,
    root_dir: []const u8,
    staging_dir: []const u8,
    gen: [20]u8,
    extracted_bin: []const u8,
    extracted_prov: []const u8,
    extracted_receipt: []const u8,
    binary_sha256: [64]u8,
    abort: ?*const abort_util.AbortSignal,
    deadline_ms: i64,
    ops: RenameOps,
) Error![]const u8 {
    const staged_gen = try std.fs.path.join(arena, &.{ staging_dir, "gen" });
    std.Io.Dir.cwd().createDirPath(io, staged_gen) catch return error.MkdirFailed;

    const staged_bin = try std.fs.path.join(arena, &.{ staged_gen, kernel_binary_name });
    const staged_prov = try std.fmt.allocPrint(arena, "{s}.provenance.json", .{staged_bin});
    const staged_receipt = try std.fmt.allocPrint(arena, "{s}.build-receipt.json", .{staged_bin});
    const staged_owner = try std.fs.path.join(arena, &.{ staged_gen, owner_file_name });

    const src_bin_z = try arena.dupeZ(u8, extracted_bin);
    const dst_bin_z = try arena.dupeZ(u8, staged_bin);
    const src_prov_z = try arena.dupeZ(u8, extracted_prov);
    const dst_prov_z = try arena.dupeZ(u8, staged_prov);
    const src_receipt_z = try arena.dupeZ(u8, extracted_receipt);
    const dst_receipt_z = try arena.dupeZ(u8, staged_receipt);

    try renameWithBackoff(src_prov_z.ptr, dst_prov_z.ptr, abort, deadline_ms, ops);
    try renameWithBackoff(src_receipt_z.ptr, dst_receipt_z.ptr, abort, deadline_ms, ops);
    try renameWithBackoff(src_bin_z.ptr, dst_bin_z.ptr, abort, deadline_ms, ops);
    setExecutableIfPosix(arena, staged_bin);

    const owner_content = try std.fmt.allocPrint(arena, "{s}\n", .{&binary_sha256});
    try writeFileSynced(io, staged_owner, owner_content);

    const final_gen_dir = try std.fs.path.join(arena, &.{ root_dir, &gen });
    const final_gen_z = try arena.dupeZ(u8, final_gen_dir);
    if (pfs.exists(final_gen_z.ptr)) {
        retirePath(arena, io, root_dir, final_gen_dir, abort, deadline_ms, ops);
    }
    const staged_gen_z = try arena.dupeZ(u8, staged_gen);
    try renameWithBackoff(staged_gen_z.ptr, final_gen_z.ptr, abort, deadline_ms, ops);
    try writeCurrentPointer(arena, io, root_dir, &gen, abort, deadline_ms, ops);
    return std.fs.path.join(arena, &.{ final_gen_dir, kernel_binary_name });
}

fn cleanupLeftoversLocked(
    arena: std.mem.Allocator,
    io: std.Io,
    root_dir: []const u8,
    keep_gen_name: ?[]const u8,
    retire_old_generations: bool,
) void {
    var dir = std.Io.Dir.cwd().openDir(io, root_dir, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        const name = entry.name;
        if (std.mem.eql(u8, name, downloads_dir_name) or
            std.mem.eql(u8, name, staging_dir_name) or
            std.mem.startsWith(u8, name, retired_prefix))
        {
            dir.deleteTree(io, name) catch {};
            continue;
        }
        if (std.mem.startsWith(u8, name, tmp_prefix)) {
            if (entry.kind == .directory) {
                dir.deleteTree(io, name) catch {};
            } else {
                dir.deleteFile(io, name) catch {};
            }
            continue;
        }
        if (!retire_old_generations) {
            if (entry.kind != .directory and std.mem.endsWith(u8, name, ".old")) {
                dir.deleteFile(io, name) catch {};
            }
            continue;
        }
        if (entry.kind == .directory and isValidGenName(name)) {
            if (keep_gen_name) |keep| if (std.mem.eql(u8, name, keep)) continue;
            const full_path = std.fs.path.join(arena, &.{ root_dir, name }) catch continue;
            if (readOwnerSha256(io, full_path, arena) == null) continue;
            const tag = randomHex32();
            const retired_name = std.fmt.allocPrint(arena, "{s}{s}", .{ retired_prefix, &tag }) catch continue;
            const src_z = arena.dupeZ(u8, full_path) catch continue;
            const retired_path = std.fs.path.join(arena, &.{ root_dir, retired_name }) catch continue;
            const dst_z = arena.dupeZ(u8, retired_path) catch continue;
            if (pfs.renameReplace(src_z.ptr, dst_z.ptr) == 0) {
                std.Io.Dir.cwd().deleteTree(io, retired_path) catch {};
            }
        }
    }
}

const testing = std.testing;
const archive_fixture = @import("metacodes-base").util.archive_fixture;
const kernel_fixtures = @import("metacodes-guard").formal.kernel_test_fixtures;

fn sha256Hex(bytes: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

fn requireCurl() !void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    if (pproc.currentPid() == 0) return error.SkipZigTest;
    if (@import("platform").exe_lookup.lookup(if (is_windows) "curl.exe" else "curl", &buf) == null) {
        return error.SkipZigTest;
    }
}

const RouteMode = enum {
    serve_bytes,
    status_500,
    status_404,
    html_200,
    redirect,
    slow,
};

const Route = struct {
    prefix: []const u8,
    mode: RouteMode,
    bytes: []const u8 = "",
    location: []const u8 = "",
    delay_ms: u64 = 0,
};

const FakeServer = struct {
    listener: net.Listener,
    stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    thread: ?std.Thread = null,
    requests: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    primary_requests: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    fallback_requests: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    asset_requests: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    routes_mu: sync.Mutex = .{},
    routes: []const Route = &.{},
    hit_mu: sync.Mutex = .{},
    hit_cond: sync.Condition = .{},
    slow_hits: u32 = 0,

    fn setRoutes(self: *FakeServer, next_routes: []const Route) void {
        self.routes_mu.lock();
        self.routes = next_routes;
        self.routes_mu.unlock();
    }

    fn waitForSlowHit(self: *FakeServer, target: u32, timeout_ns: u64) bool {
        self.hit_mu.lock();
        defer self.hit_mu.unlock();
        while (self.slow_hits < target and !self.stop.load(.acquire)) {
            if (!self.hit_cond.timedWait(&self.hit_mu, timeout_ns)) break;
        }
        return self.slow_hits >= target;
    }

    fn markSlowHit(self: *FakeServer) void {
        self.hit_mu.lock();
        self.slow_hits += 1;
        self.hit_cond.broadcast();
        self.hit_mu.unlock();
    }

    fn start(self: *FakeServer) !void {
        self.listener = try net.listenLoopback(0, 32);
        self.thread = try thread.spawn(.waiter, serve, .{self});
    }

    fn deinit(self: *FakeServer) void {
        self.stop.store(true, .release);
        self.hit_mu.lock();
        self.hit_cond.broadcast();
        self.hit_mu.unlock();
        if (net.connectLoopback(self.listener.port)) |s| {
            net.closeSocket(s);
        } else |_| {}
        if (self.thread) |t| t.join();
        net.closeSocket(self.listener.sock);
    }

    fn serve(self: *FakeServer) void {
        while (!self.stop.load(.acquire)) {
            const conn = net.acceptConn(self.listener.sock) orelse continue;
            defer net.closeSocket(conn);
            if (self.stop.load(.acquire)) return;
            net.setRecvTimeoutMs(conn, 2000);
            var req_buf: [4096]u8 = undefined;
            const n = net.recv(conn, &req_buf);
            if (n <= 0) continue;
            const req = req_buf[0..@intCast(n)];
            const eol = std.mem.indexOf(u8, req, "\r\n") orelse req.len;
            var it = std.mem.splitScalar(u8, req[0..eol], ' ');
            _ = it.next();
            const path = it.next() orelse "/";
            _ = self.requests.fetchAdd(1, .monotonic);
            if (std.mem.startsWith(u8, path, "/fb/")) {
                _ = self.fallback_requests.fetchAdd(1, .monotonic);
            } else if (std.mem.startsWith(u8, path, "/asset/")) {
                _ = self.asset_requests.fetchAdd(1, .monotonic);
            } else {
                _ = self.primary_requests.fetchAdd(1, .monotonic);
            }

            var matched: ?Route = null;
            self.routes_mu.lock();
            const active_routes = self.routes;
            self.routes_mu.unlock();
            for (active_routes) |route| {
                if (std.mem.startsWith(u8, path, route.prefix)) {
                    matched = route;
                    break;
                }
            }
            const route = matched orelse Route{ .prefix = "", .mode = .status_404 };
            if (route.delay_ms > 0) {
                var waited: u64 = 0;
                while (waited < route.delay_ms and !self.stop.load(.acquire)) {
                    const step = @min(@as(u64, 25), route.delay_ms - waited);
                    time.sleepMs(step);
                    waited += step;
                }
            }
            var hdr_buf: [1024]u8 = undefined;
            switch (route.mode) {
                .serve_bytes => {
                    const hdr = std.fmt.bufPrint(&hdr_buf, "HTTP/1.1 200 OK\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{route.bytes.len}) catch return;
                    sendAll(conn, hdr);
                    sendAll(conn, route.bytes);
                },
                .status_500 => {
                    sendAll(conn, "HTTP/1.1 500 Internal Server Error\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
                },
                .status_404 => {
                    sendAll(conn, "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
                },
                .html_200 => {
                    const body = "<!DOCTYPE html><html><body>fallback</body></html>";
                    const hdr = std.fmt.bufPrint(&hdr_buf, "HTTP/1.1 200 OK\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{body.len}) catch return;
                    sendAll(conn, hdr);
                    sendAll(conn, body);
                },
                .redirect => {
                    const hdr = std.fmt.bufPrint(&hdr_buf, "HTTP/1.1 302 Found\r\nLocation: {s}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", .{route.location}) catch return;
                    sendAll(conn, hdr);
                },
                .slow => {
                    self.markSlowHit();
                    const hdr = "HTTP/1.1 200 OK\r\nContent-Length: 64\r\nConnection: close\r\n\r\n";
                    sendAll(conn, hdr);
                    sendAll(conn, "part");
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

const TestBundle = struct {
    version: []const u8,
    archive_name: []const u8,
    archive_bytes: []u8,
    binary_bytes: []const u8,
    pin: Pin,
};

fn buildTestBundle(
    arena: std.mem.Allocator,
    version: []const u8,
    binary_data: []const u8,
    include_sidecars: bool,
    manifest_binary_sha_override: ?[64]u8,
) !TestBundle {
    const bin_sha = sha256Hex(binary_data);
    const root = try std.fmt.allocPrint(arena, "metacodes-lean-kernel-{s}-test", .{version});
    const archive_name = try std.fmt.allocPrint(arena, "{s}.tar.gz", .{root});
    const root_dir = try std.fmt.allocPrint(arena, "{s}/", .{root});
    const libexec_dir = try std.fmt.allocPrint(arena, "{s}/libexec/", .{root});
    const mc_dir = try std.fmt.allocPrint(arena, "{s}/libexec/metacodes/", .{root});
    const bin_member = try std.fmt.allocPrint(arena, "{s}/libexec/metacodes/{s}", .{ root, kernel_binary_name });

    var members: std.ArrayList(archive_fixture.Member) = .empty;
    try members.append(arena, .{ .name = root_dir, .kind = .directory });
    try members.append(arena, .{ .name = libexec_dir, .kind = .directory });
    try members.append(arena, .{ .name = mc_dir, .kind = .directory });
    try members.append(arena, .{ .name = bin_member, .kind = .executable, .data = binary_data });

    if (include_sidecars) {
        const claim_sha = manifest_binary_sha_override orelse bin_sha;
        const manifest = try kernel_fixtures.leanKernelManifest(arena, &claim_sha, binary_data.len);
        const receipt = try kernel_fixtures.leanKernelBuildReceipt(arena, manifest, &claim_sha);
        try members.append(arena, .{
            .name = try std.fmt.allocPrint(arena, "{s}.provenance.json", .{bin_member}),
            .data = manifest,
        });
        try members.append(arena, .{
            .name = try std.fmt.allocPrint(arena, "{s}.build-receipt.json", .{bin_member}),
            .data = receipt,
        });
    }

    const archive_bytes = try archive_fixture.tarGz(arena, members.items);
    const archive_sha = sha256Hex(archive_bytes);
    return .{
        .version = version,
        .archive_name = archive_name,
        .archive_bytes = archive_bytes,
        .binary_bytes = binary_data,
        .pin = .{
            .version = version,
            .binary_sha256 = bin_sha,
            .binary_bytes = binary_data.len,
            .archive = .{
                .name = archive_name,
                .sha256 = archive_sha,
                .bytes = archive_bytes.len,
            },
        },
    };
}

fn dirHasPrefix(io: std.Io, dir_path: []const u8, prefix: []const u8) bool {
    var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return false;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (std.mem.startsWith(u8, entry.name, prefix)) return true;
    }
    return false;
}

test "validatePin, validateVersion, and validateArchiveName reject malformed pins" {
    const valid_sha = "a" ** 64;
    try testing.expectError(error.ArchivePinMissing, validatePin(.{
        .version = "0.19.0",
        .binary_sha256 = valid_sha.*,
    }));
    try testing.expectError(error.InvalidArchivePin, validateVersion(""));
    try testing.expectError(error.InvalidArchivePin, validateVersion("../0.19.0"));
    try testing.expectError(error.InvalidArchivePin, validateVersion("-0.19.0"));
    try testing.expectError(error.InvalidArchivePin, validateVersion("0.19.0/evil"));
    try testing.expectEqualStrings("0.19.0", try validateVersion("v0.19.0"));
    try testing.expectError(error.InvalidArchivePin, validateArchiveName("../a.tar.xz"));
    try testing.expectError(error.InvalidArchivePin, validateArchiveName("dir/a.tar.xz"));
    try testing.expectError(error.InvalidArchivePin, validateArchiveName("a.bin"));
    try testing.expectError(error.InvalidArchivePin, validateArchiveName("a\\b.zip"));
    try testing.expectEqual(unit_archive.Format.tar_xz, try validateArchiveName("metacodes-lean-kernel-0.19.0-x.tar.xz"));
    try testing.expectEqual(unit_archive.Format.zip, try validateArchiveName("metacodes-lean-kernel-0.19.0-x.zip"));
    try testing.expectError(error.InvalidArchivePin, validatePin(.{
        .version = "0.19.0",
        .binary_sha256 = ("A" ** 64).*,
        .archive = .{ .name = "k.tar.gz", .sha256 = valid_sha.*, .bytes = 10 },
    }));
    try testing.expectError(error.InvalidArchivePin, validatePin(.{
        .version = "0.19.0",
        .binary_sha256 = valid_sha.*,
        .archive = .{ .name = "k.tar.gz", .sha256 = valid_sha.*, .bytes = 0 },
    }));
}

test "resolveSources validates both primary and fallback bases with checkBase" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const defaults = try resolveSources(arena, null, null, false);
    try testing.expectEqualStrings(default_primary_base, defaults.primary_base);
    try testing.expectEqualStrings(default_fallback_base, defaults.fallback_base);
    try testing.expectEqualStrings(default_github_redirect_prefix, defaults.fallback_redirect_prefix.?);
    try testing.expectEqualStrings("https://downloads.metask-ai.com/", defaults.primary_redirect_prefix.?);

    try testing.expectError(error.InsecureUrl, resolveSources(arena, "http://example.com/lean", null, false));
    try testing.expectError(error.InsecureUrl, resolveSources(arena, null, "http://example.com/fb", false));
    try testing.expectError(error.UrlHasCredentials, resolveSources(arena, "https://user:pw@example.com/lean", null, false));
    try testing.expectError(error.UrlHasCredentials, resolveSources(arena, null, "https://user:pw@example.com/fb", false));
    try testing.expectError(error.UrlHasCredentials, resolveSources(arena, null, "https://example.com/fb?token=1", false));
    try testing.expectError(error.InvalidUrl, resolveSources(arena, "https://evil.example\\@good.example/lean", null, false));

    const custom_https = try resolveSources(arena, "https://mirror.example/lean/", "https://fb.example/releases/", false);
    try testing.expectEqualStrings("https://mirror.example/lean", custom_https.primary_base);
    try testing.expectEqualStrings("https://fb.example/releases", custom_https.fallback_base);
    try testing.expectEqualStrings("https://mirror.example/", custom_https.primary_redirect_prefix.?);
    try testing.expect(custom_https.fallback_redirect_prefix == null);

    const loopback = try resolveSources(arena, "http://127.0.0.1:9001/", "http://127.0.0.1:9001/fb/", false);
    try testing.expect(loopback.primary_is_loopback);
    try testing.expect(loopback.fallback_is_loopback);
    try testing.expectEqualStrings("http://127.0.0.1:9001/", loopback.primary_redirect_prefix.?);
    try testing.expectEqualStrings("http://127.0.0.1:9001/", loopback.fallback_redirect_prefix.?);
}

test "resolveSources checks METACODES_LEAN_KERNEL_BASE and METACODES_LEAN_KERNEL_FALLBACK_BASE env vars" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    paths.unsetEnv(env_primary_base);
    paths.unsetEnv(env_fallback_base);
    defer paths.unsetEnv(env_primary_base);
    defer paths.unsetEnv(env_fallback_base);

    paths.setEnv(env_fallback_base, "http://evil.example/fb");
    try testing.expectError(error.InsecureUrl, resolveSources(arena, null, null, true));

    paths.setEnv(env_primary_base, "http://127.0.0.1:8111");
    paths.setEnv(env_fallback_base, "http://127.0.0.1:8112/fb");
    const ok = try resolveSources(arena, null, null, true);
    try testing.expectEqualStrings("http://127.0.0.1:8111", ok.primary_base);
    try testing.expectEqualStrings("http://127.0.0.1:8112/fb", ok.fallback_base);
    try testing.expectEqualStrings("http://127.0.0.1:8112/", ok.fallback_redirect_prefix.?);
}

test "missing archive pin fails closed with zero requests and hints --from" {
    var srv: FakeServer = .{ .listener = undefined };
    try srv.start();
    defer srv.deinit();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const prefix = try std.fs.path.join(arena, &.{ root, "prefix" });
    const state = try std.fs.path.join(arena, &.{ root, "state" });
    const primary = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}", .{srv.listener.port});
    const fallback = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}/fb", .{srv.listener.port});

    const err = ensureInstalled(testing.allocator, testing.io, .{
        .prefix_dir = prefix,
        .state_root = state,
        .pin = .{
            .version = "0.19.0",
            .binary_sha256 = ("b" ** 64).*,
            .archive = null,
        },
        .primary_base_override = primary,
        .fallback_base_override = fallback,
        .use_env_overrides = false,
        .inject_fallback_path = false,
    });
    try testing.expectError(error.ArchivePinMissing, err);
    try testing.expectEqual(@as(u32, 0), srv.requests.load(.monotonic));
    try testing.expect(std.mem.indexOf(u8, errorHint(error.ArchivePinMissing), "metacodes lean install --from") != null);
}

test "ensureInstalled installs from primary source into prefix and reuses without downloading" {
    try requireCurl();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const bundle = try buildTestBundle(arena, "0.19.0", "fake-lean-kernel-binary-v1", true, null);
    const routes = [_]Route{
        .{ .prefix = "/v0.19.0/", .mode = .serve_bytes, .bytes = bundle.archive_bytes },
    };
    var srv: FakeServer = .{ .listener = undefined, .routes = &routes };
    try srv.start();
    defer srv.deinit();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    const prefix = try std.fs.path.join(arena, &.{ root, "prefix" });
    const state = try std.fs.path.join(arena, &.{ root, "state" });
    const primary = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}", .{srv.listener.port});
    const fallback = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}/fb", .{srv.listener.port});

    var first = try ensureInstalled(testing.allocator, testing.io, .{
        .prefix_dir = prefix,
        .state_root = state,
        .pin = bundle.pin,
        .primary_base_override = primary,
        .fallback_base_override = fallback,
        .use_env_overrides = false,
        .inject_fallback_path = false,
    });
    defer first.deinit(testing.allocator);

    try testing.expectEqual(InstallLocation.prefix, first.location);
    try testing.expectEqual(OutcomeStatus.installed, first.status);
    try testing.expect(!first.used_fallback_source);
    try testing.expectEqual(@as(u8, 1), first.hops);
    try testing.expectEqual(@as(u32, 1), srv.primary_requests.load(.monotonic));
    try testing.expectEqual(@as(u32, 0), srv.fallback_requests.load(.monotonic));

    const libexec = try prefixLibexecDir(arena, prefix);
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(testing.io, try std.fs.path.join(arena, &.{ libexec, downloads_dir_name }), .{}));
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(testing.io, try std.fs.path.join(arena, &.{ libexec, staging_dir_name }), .{}));
    if (!is_windows) {
        const st = try std.Io.Dir.cwd().statFile(testing.io, first.path, .{});
        try testing.expect(st.permissions.toMode() & 0o100 != 0);
    }

    var second = try ensureInstalled(testing.allocator, testing.io, .{
        .prefix_dir = prefix,
        .state_root = state,
        .pin = bundle.pin,
        .primary_base_override = primary,
        .fallback_base_override = fallback,
        .use_env_overrides = false,
        .inject_fallback_path = false,
    });
    defer second.deinit(testing.allocator);
    try testing.expectEqual(OutcomeStatus.already_installed, second.status);
    try testing.expectEqualStrings(first.path, second.path);
    try testing.expectEqual(@as(u32, 1), srv.requests.load(.monotonic));
}

test "ensureInstalled discards archive digest mismatch, size mismatch, binary mismatch, and bad sidecar" {
    try requireCurl();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const good_bundle = try buildTestBundle(arena, "0.19.0", "fake-lean-good", true, null);
    const bad_bin_bundle = try buildTestBundle(arena, "0.19.0", "fake-lean-tampered", true, null);
    const bad_sidecar_bundle = try buildTestBundle(arena, "0.19.0", "fake-lean-sidecar", false, null);
    const routes = [_]Route{
        .{ .prefix = "/v0.19.0/bad-archive", .mode = .serve_bytes, .bytes = "corrupt-bytes" },
        .{ .prefix = "/fb/0.19.0/bad-archive", .mode = .serve_bytes, .bytes = "also-corrupt" },
        .{ .prefix = "/v0.19.0/too-large", .mode = .serve_bytes, .bytes = "0123456789abcdef" },
        .{ .prefix = "/fb/0.19.0/too-large", .mode = .serve_bytes, .bytes = "0123456789abcdef" },
        .{ .prefix = "/v0.19.0/bad-bin", .mode = .serve_bytes, .bytes = bad_bin_bundle.archive_bytes },
        .{ .prefix = "/fb/0.19.0/bad-bin", .mode = .serve_bytes, .bytes = bad_bin_bundle.archive_bytes },
        .{ .prefix = "/v0.19.0/no-sidecar", .mode = .serve_bytes, .bytes = bad_sidecar_bundle.archive_bytes },
        .{ .prefix = "/fb/0.19.0/no-sidecar", .mode = .serve_bytes, .bytes = bad_sidecar_bundle.archive_bytes },
    };
    var srv: FakeServer = .{ .listener = undefined, .routes = &routes };
    try srv.start();
    defer srv.deinit();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    const prefix = try std.fs.path.join(arena, &.{ root, "prefix" });
    const state = try std.fs.path.join(arena, &.{ root, "state" });
    const primary = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}", .{srv.listener.port});
    const fallback = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}/fb", .{srv.listener.port});

    const libexec = try prefixLibexecDir(arena, prefix);
    try std.Io.Dir.cwd().createDirPath(testing.io, libexec);
    const existing_bin = try std.fs.path.join(arena, &.{ libexec, kernel_binary_name });
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = existing_bin, .data = "previous-good" });

    {
        var pin = good_bundle.pin;
        pin.archive = .{
            .name = "bad-archive.tar.gz",
            .sha256 = good_bundle.pin.archive.?.sha256,
            .bytes = good_bundle.pin.archive.?.bytes,
        };
        try testing.expectError(error.DigestMismatch, ensureInstalled(testing.allocator, testing.io, .{
            .prefix_dir = prefix,
            .state_root = state,
            .pin = pin,
            .primary_base_override = primary,
            .fallback_base_override = fallback,
            .use_env_overrides = false,
            .inject_fallback_path = false,
        }));
        try testing.expectEqualStrings("previous-good", try std.Io.Dir.cwd().readFileAlloc(testing.io, existing_bin, arena, .limited(64)));
        try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(testing.io, try std.fs.path.join(arena, &.{ libexec, downloads_dir_name }), .{}));
        try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(testing.io, try std.fs.path.join(arena, &.{ libexec, staging_dir_name }), .{}));
    }

    {
        var pin = good_bundle.pin;
        pin.archive = .{
            .name = "too-large.tar.gz",
            .sha256 = good_bundle.pin.archive.?.sha256,
            .bytes = 4,
        };
        try testing.expectError(error.TooLarge, ensureInstalled(testing.allocator, testing.io, .{
            .prefix_dir = prefix,
            .state_root = state,
            .pin = pin,
            .primary_base_override = primary,
            .fallback_base_override = fallback,
            .use_env_overrides = false,
            .inject_fallback_path = false,
        }));
        try testing.expectEqualStrings("previous-good", try std.Io.Dir.cwd().readFileAlloc(testing.io, existing_bin, arena, .limited(64)));
        try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(testing.io, try std.fs.path.join(arena, &.{ libexec, downloads_dir_name }), .{}));
        try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(testing.io, try std.fs.path.join(arena, &.{ libexec, staging_dir_name }), .{}));
    }

    {
        var pin = bad_bin_bundle.pin;
        pin.binary_bytes = bad_bin_bundle.binary_bytes.len + 1;
        pin.archive = .{
            .name = "bad-bin.tar.gz",
            .sha256 = bad_bin_bundle.pin.archive.?.sha256,
            .bytes = bad_bin_bundle.pin.archive.?.bytes,
        };
        try testing.expectError(error.BinarySizeMismatch, ensureInstalled(testing.allocator, testing.io, .{
            .prefix_dir = prefix,
            .state_root = state,
            .pin = pin,
            .primary_base_override = primary,
            .fallback_base_override = fallback,
            .use_env_overrides = false,
            .inject_fallback_path = false,
        }));
        try testing.expectEqualStrings("previous-good", try std.Io.Dir.cwd().readFileAlloc(testing.io, existing_bin, arena, .limited(64)));
        try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(testing.io, try std.fs.path.join(arena, &.{ libexec, staging_dir_name }), .{}));
    }

    {
        var pin = bad_bin_bundle.pin;
        pin.binary_sha256 = ("c" ** 64).*;
        pin.archive = .{
            .name = "bad-bin.tar.gz",
            .sha256 = bad_bin_bundle.pin.archive.?.sha256,
            .bytes = bad_bin_bundle.pin.archive.?.bytes,
        };
        try testing.expectError(error.BinaryDigestMismatch, ensureInstalled(testing.allocator, testing.io, .{
            .prefix_dir = prefix,
            .state_root = state,
            .pin = pin,
            .primary_base_override = primary,
            .fallback_base_override = fallback,
            .use_env_overrides = false,
            .inject_fallback_path = false,
        }));
        try testing.expectEqualStrings("previous-good", try std.Io.Dir.cwd().readFileAlloc(testing.io, existing_bin, arena, .limited(64)));
        try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(testing.io, try std.fs.path.join(arena, &.{ libexec, staging_dir_name }), .{}));
    }

    {
        var pin = bad_sidecar_bundle.pin;
        pin.archive = .{
            .name = "no-sidecar.tar.gz",
            .sha256 = bad_sidecar_bundle.pin.archive.?.sha256,
            .bytes = bad_sidecar_bundle.pin.archive.?.bytes,
        };
        try testing.expectError(error.ProvenanceInvalid, ensureInstalled(testing.allocator, testing.io, .{
            .prefix_dir = prefix,
            .state_root = state,
            .pin = pin,
            .primary_base_override = primary,
            .fallback_base_override = fallback,
            .use_env_overrides = false,
            .inject_fallback_path = false,
        }));
        try testing.expectEqualStrings("previous-good", try std.Io.Dir.cwd().readFileAlloc(testing.io, existing_bin, arena, .limited(64)));
        try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(testing.io, try std.fs.path.join(arena, &.{ libexec, staging_dir_name }), .{}));
    }
}

test "ensureInstalled switches from failing primary to fallback and enforces redirect allowlist" {
    try requireCurl();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const bundle = try buildTestBundle(arena, "0.19.0", "fake-lean-fallback-v1", true, null);
    var srv: FakeServer = .{ .listener = undefined };
    try srv.start();
    defer srv.deinit();

    const redir_target = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}/asset/ok", .{srv.listener.port});
    const routes = [_]Route{
        .{ .prefix = "/v0.19.0/", .mode = .html_200 },
        .{ .prefix = "/fb/0.19.0/", .mode = .redirect, .location = redir_target },
        .{ .prefix = "/asset/ok", .mode = .serve_bytes, .bytes = bundle.archive_bytes },
    };
    srv.routes = &routes;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    const prefix = try std.fs.path.join(arena, &.{ root, "prefix" });
    const state = try std.fs.path.join(arena, &.{ root, "state" });
    const primary = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}", .{srv.listener.port});
    const fallback = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}/fb", .{srv.listener.port});

    var out = try ensureInstalled(testing.allocator, testing.io, .{
        .prefix_dir = prefix,
        .state_root = state,
        .pin = bundle.pin,
        .primary_base_override = primary,
        .fallback_base_override = fallback,
        .use_env_overrides = false,
        .inject_fallback_path = false,
    });
    defer out.deinit(testing.allocator);
    try testing.expect(out.used_fallback_source);
    try testing.expectEqual(@as(u8, 2), out.hops);
    try testing.expectEqual(@as(u32, 1), srv.primary_requests.load(.monotonic));
    try testing.expectEqual(@as(u32, 1), srv.fallback_requests.load(.monotonic));
    try testing.expectEqual(@as(u32, 1), srv.asset_requests.load(.monotonic));

    const bad_routes = [_]Route{
        .{ .prefix = "/v0.19.0/", .mode = .status_500 },
        .{ .prefix = "/fb/0.19.0/", .mode = .redirect, .location = "https://other.example/evil.tar.gz" },
    };
    srv.routes = &bad_routes;
    const prefix2 = try std.fs.path.join(arena, &.{ root, "prefix2" });
    try testing.expectError(error.RedirectDisallowed, ensureInstalled(testing.allocator, testing.io, .{
        .prefix_dir = prefix2,
        .state_root = state,
        .pin = bundle.pin,
        .primary_base_override = primary,
        .fallback_base_override = fallback,
        .use_env_overrides = false,
        .inject_fallback_path = false,
    }));
}

test "ensureInstalled follows a same-origin redirect on primary and rejects a cross-origin primary redirect" {
    try requireCurl();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const bundle = try buildTestBundle(arena, "0.19.0", "fake-lean-primary-redir-v1", true, null);
    var srv: FakeServer = .{ .listener = undefined };
    try srv.start();
    defer srv.deinit();

    const redir_target = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}/asset/ok", .{srv.listener.port});
    const routes = [_]Route{
        .{ .prefix = "/v0.19.0/", .mode = .redirect, .location = redir_target },
        .{ .prefix = "/asset/ok", .mode = .serve_bytes, .bytes = bundle.archive_bytes },
    };
    srv.routes = &routes;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    const prefix = try std.fs.path.join(arena, &.{ root, "prefix" });
    const state = try std.fs.path.join(arena, &.{ root, "state" });
    const primary = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}", .{srv.listener.port});
    const fallback = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}/fb", .{srv.listener.port});

    var out = try ensureInstalled(testing.allocator, testing.io, .{
        .prefix_dir = prefix,
        .state_root = state,
        .pin = bundle.pin,
        .primary_base_override = primary,
        .fallback_base_override = fallback,
        .use_env_overrides = false,
        .inject_fallback_path = false,
    });
    defer out.deinit(testing.allocator);
    try testing.expect(!out.used_fallback_source);
    try testing.expectEqual(@as(u8, 2), out.hops);
    try testing.expectEqual(@as(u32, 1), srv.primary_requests.load(.monotonic));
    try testing.expectEqual(@as(u32, 0), srv.fallback_requests.load(.monotonic));
    try testing.expectEqual(@as(u32, 1), srv.asset_requests.load(.monotonic));

    const bad_routes = [_]Route{
        .{ .prefix = "/v0.19.0/", .mode = .redirect, .location = "https://other.example/evil.tar.gz" },
        .{ .prefix = "/fb/0.19.0/", .mode = .serve_bytes, .bytes = bundle.archive_bytes },
    };
    srv.routes = &bad_routes;
    const prefix2 = try std.fs.path.join(arena, &.{ root, "prefix2" });
    var fb_out = try ensureInstalled(testing.allocator, testing.io, .{
        .prefix_dir = prefix2,
        .state_root = state,
        .pin = bundle.pin,
        .primary_base_override = primary,
        .fallback_base_override = fallback,
        .use_env_overrides = false,
        .inject_fallback_path = false,
    });
    defer fb_out.deinit(testing.allocator);
    try testing.expect(fb_out.used_fallback_source);
    try testing.expectEqual(@as(u32, 1), srv.fallback_requests.load(.monotonic));
}

test "ensureInstalled enforces total timeout and AbortSignal cancellation" {
    try requireCurl();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const bundle = try buildTestBundle(arena, "0.19.0", "fake-lean-timeout", true, null);
    const routes = [_]Route{
        .{ .prefix = "/v0.19.0/", .mode = .slow },
        .{ .prefix = "/fb/0.19.0/", .mode = .slow },
    };
    var srv: FakeServer = .{ .listener = undefined, .routes = &routes };
    try srv.start();
    defer srv.deinit();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    const state = try std.fs.path.join(arena, &.{ root, "state" });
    const primary = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}", .{srv.listener.port});
    const fallback = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}/fb", .{srv.listener.port});

    {
        const prefix = try std.fs.path.join(arena, &.{ root, "prefix-timeout" });
        const started = time.nowMs();
        try testing.expectError(error.Timeout, ensureInstalled(testing.allocator, testing.io, .{
            .prefix_dir = prefix,
            .state_root = state,
            .pin = bundle.pin,
            .primary_base_override = primary,
            .fallback_base_override = fallback,
            .use_env_overrides = false,
            .total_budget_ms = 600,
            .primary_budget_ms = 300,
            .inject_fallback_path = false,
        }));
        try testing.expect(time.nowMs() - started < 4_000);
        const libexec = try prefixLibexecDir(arena, prefix);
        try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(testing.io, try std.fs.path.join(arena, &.{ libexec, downloads_dir_name }), .{}));
    }

    {
        const prefix = try std.fs.path.join(arena, &.{ root, "prefix-abort" });
        var sig = abort_util.AbortSignal.init();
        const Trigger = struct {
            sig: *abort_util.AbortSignal,
            fn run(self: *@This()) void {
                time.sleepMs(250);
                self.sig.abort(.user_ctrl_c);
            }
        };
        var trig: Trigger = .{ .sig = &sig };
        const t = try thread.spawn(.waiter, Trigger.run, .{&trig});
        defer t.join();

        const started = time.nowMs();
        try testing.expectError(error.Aborted, ensureInstalled(testing.allocator, testing.io, .{
            .prefix_dir = prefix,
            .state_root = state,
            .pin = bundle.pin,
            .primary_base_override = primary,
            .fallback_base_override = fallback,
            .use_env_overrides = false,
            .total_budget_ms = 5_000,
            .primary_budget_ms = 5_000,
            .abort = &sig,
            .inject_fallback_path = false,
        }));
        try testing.expect(time.nowMs() - started < 3_000);
        const libexec = try prefixLibexecDir(arena, prefix);
        try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(testing.io, try std.fs.path.join(arena, &.{ libexec, downloads_dir_name }), .{}));
    }
}

test "ensureInstalled singleflight downloads once across concurrent threads" {
    try requireCurl();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const bundle = try buildTestBundle(arena, "0.19.0", "fake-lean-singleflight", true, null);
    const routes = [_]Route{
        .{ .prefix = "/v0.19.0/", .mode = .serve_bytes, .bytes = bundle.archive_bytes, .delay_ms = 150 },
    };
    var srv: FakeServer = .{ .listener = undefined, .routes = &routes };
    try srv.start();
    defer srv.deinit();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    const prefix = try std.fs.path.join(arena, &.{ root, "prefix" });
    const state = try std.fs.path.join(arena, &.{ root, "state" });
    const primary = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}", .{srv.listener.port});
    const fallback = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}/fb", .{srv.listener.port});

    const Ctx = struct {
        io: std.Io,
        opts: Options,
        ok: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
        err: ?Error = null,
        mu: sync.Mutex = .{},

        fn run(self: *@This()) void {
            var out = ensureInstalled(std.heap.page_allocator, self.io, self.opts) catch |e| {
                self.mu.lock();
                self.err = e;
                self.mu.unlock();
                return;
            };
            out.deinit(std.heap.page_allocator);
            _ = self.ok.fetchAdd(1, .monotonic);
        }
    };

    var ctx: Ctx = .{
        .io = testing.io,
        .opts = .{
            .prefix_dir = prefix,
            .state_root = state,
            .pin = bundle.pin,
            .primary_base_override = primary,
            .fallback_base_override = fallback,
            .use_env_overrides = false,
            .inject_fallback_path = false,
        },
    };
    const t1 = try thread.spawn(.full, Ctx.run, .{&ctx});
    const t2 = try thread.spawn(.full, Ctx.run, .{&ctx});
    t1.join();
    t2.join();

    try testing.expect(ctx.err == null);
    try testing.expectEqual(@as(u32, 2), ctx.ok.load(.monotonic));
    try testing.expectEqual(@as(u32, 1), srv.requests.load(.monotonic));
}

test "ensureInstalled waits for exclusive lock before cleaning leftovers" {
    try requireCurl();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const bundle = try buildTestBundle(arena, "0.19.0", "fake-lean-locked", true, null);
    const routes = [_]Route{
        .{ .prefix = "/v0.19.0/", .mode = .serve_bytes, .bytes = bundle.archive_bytes },
    };
    var srv: FakeServer = .{ .listener = undefined, .routes = &routes };
    try srv.start();
    defer srv.deinit();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    const prefix = try std.fs.path.join(arena, &.{ root, "prefix" });
    const state = try std.fs.path.join(arena, &.{ root, "state" });
    const libexec = try prefixLibexecDir(arena, prefix);
    const staging_marker = try std.fs.path.join(arena, &.{ libexec, staging_dir_name, "active" });
    try std.Io.Dir.cwd().createDirPath(testing.io, try std.fs.path.join(arena, &.{ libexec, staging_dir_name }));
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = staging_marker, .data = "in-flight" });

    const lock_path = try std.fs.path.join(arena, &.{ libexec, lock_file_name });
    const lock_z = try arena.dupeZ(u8, lock_path);
    const fd = pfs.open(lock_z.ptr, .{ .ACCMODE = .RDWR, .CREAT = true, .NOFOLLOW = true }, @as(c_uint, 0o600));
    try testing.expect(fd >= 0);
    try pfs.tryLockExclusive(fd);

    const Holder = struct {
        fd: pfs.Fd,
        io: std.Io,
        marker: []const u8,
        survived: bool = false,
        fn run(self: *@This()) void {
            time.sleepMs(200);
            self.survived = (std.Io.Dir.cwd().statFile(self.io, self.marker, .{}) catch null) != null;
            _ = pfs.close(self.fd);
        }
    };
    var holder: Holder = .{ .fd = fd, .io = testing.io, .marker = staging_marker };
    const t = try thread.spawn(.waiter, Holder.run, .{&holder});

    const primary = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}", .{srv.listener.port});
    const fallback = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}/fb", .{srv.listener.port});
    var out = try ensureInstalled(testing.allocator, testing.io, .{
        .prefix_dir = prefix,
        .state_root = state,
        .pin = bundle.pin,
        .primary_base_override = primary,
        .fallback_base_override = fallback,
        .use_env_overrides = false,
        .total_budget_ms = 5_000,
        .inject_fallback_path = false,
    });
    defer out.deinit(testing.allocator);
    t.join();

    try testing.expect(holder.survived);
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(testing.io, staging_marker, .{}));
}

test "state fallback uses gen-<sha16>, owner.sha256, current pointer, and retires old owned generations" {
    try requireCurl();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const bundle_v1 = try buildTestBundle(arena, "0.19.0", "fake-lean-gen-v1", true, null);
    const bundle_v2 = try buildTestBundle(arena, "0.19.1", "fake-lean-gen-v2", true, null);
    const routes = [_]Route{
        .{ .prefix = "/v0.19.0/", .mode = .serve_bytes, .bytes = bundle_v1.archive_bytes },
        .{ .prefix = "/v0.19.1/", .mode = .serve_bytes, .bytes = bundle_v2.archive_bytes },
    };
    var srv: FakeServer = .{ .listener = undefined, .routes = &routes };
    try srv.start();
    defer srv.deinit();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    const state = try std.fs.path.join(arena, &.{ root, "state" });
    const primary = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}", .{srv.listener.port});
    const fallback = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}/fb", .{srv.listener.port});

    var ro_prefix: ?[]const u8 = null;
    if (!is_windows and pproc.currentPid() > 0) {
        const p = try std.fs.path.join(arena, &.{ root, "ro-prefix" });
        try std.Io.Dir.cwd().createDirPath(testing.io, p);
        const pz = try arena.dupeZ(u8, p);
        _ = pfs.chmod(pz.ptr, 0o555);
        ro_prefix = p;
    }
    defer if (ro_prefix) |p| {
        if (arena.dupeZ(u8, p)) |pz| {
            _ = pfs.chmod(pz.ptr, 0o755);
        } else |_| {}
    };

    const fb_root = try fallbackRoot(arena, state);
    const unowned_gen = try std.fs.path.join(arena, &.{ fb_root, "gen-0000000000000000" });
    try std.Io.Dir.cwd().createDirPath(testing.io, unowned_gen);
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = try std.fs.path.join(arena, &.{ unowned_gen, "keep" }), .data = "keep" });

    defer toolchain.resetLeanKernelCacheForTest();
    var out1 = try ensureInstalled(testing.allocator, testing.io, .{
        .prefix_dir = ro_prefix,
        .state_root = state,
        .pin = bundle_v1.pin,
        .primary_base_override = primary,
        .fallback_base_override = fallback,
        .use_env_overrides = false,
        .inject_fallback_path = true,
    });
    defer out1.deinit(testing.allocator);

    if (out1.location == .prefix) return error.SkipZigTest;
    const gen1 = generationName(bundle_v1.pin.binary_sha256);
    try testing.expectEqual(InstallLocation.state_fallback, out1.location);
    try testing.expectEqualStrings(&gen1, &out1.generation.?);
    try testing.expectEqualStrings(out1.path, toolchain.leanKernelAdjacentPath() orelse return error.TestUnexpectedResult);

    const gen1_dir = try std.fs.path.join(arena, &.{ fb_root, &gen1 });
    try testing.expectEqualStrings(&bundle_v1.pin.binary_sha256, &(readOwnerSha256(testing.io, gen1_dir, arena) orelse return error.TestUnexpectedResult));
    const cur1 = std.mem.trim(u8, try std.Io.Dir.cwd().readFileAlloc(testing.io, try std.fs.path.join(arena, &.{ fb_root, current_pointer_name }), arena, .limited(64)), " \t\r\n");
    try testing.expectEqualStrings(&gen1, cur1);

    var out2 = try ensureInstalled(testing.allocator, testing.io, .{
        .prefix_dir = ro_prefix,
        .state_root = state,
        .pin = bundle_v2.pin,
        .primary_base_override = primary,
        .fallback_base_override = fallback,
        .use_env_overrides = false,
        .inject_fallback_path = true,
    });
    defer out2.deinit(testing.allocator);

    const gen2 = generationName(bundle_v2.pin.binary_sha256);
    try testing.expectEqual(InstallLocation.state_fallback, out2.location);
    try testing.expectEqualStrings(&gen2, &out2.generation.?);
    const cur2 = std.mem.trim(u8, try std.Io.Dir.cwd().readFileAlloc(testing.io, try std.fs.path.join(arena, &.{ fb_root, current_pointer_name }), arena, .limited(64)), " \t\r\n");
    try testing.expectEqualStrings(&gen2, cur2);
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(testing.io, gen1_dir, .{}));
    try testing.expect(!dirHasPrefix(testing.io, fb_root, retired_prefix));
    _ = try std.Io.Dir.cwd().statFile(testing.io, try std.fs.path.join(arena, &.{ unowned_gen, "keep" }), .{});
}

test "renameWithBackoff retries transient errors within finite bound and respects abort" {
    const State = struct {
        calls: u32 = 0,
        sleeps: u32 = 0,
        fail_count: u32 = 0,
        err: pfs.ReplaceFileError = error.InUse,

        fn replace(ctx: ?*anyopaque, _: [*:0]const u8, _: [*:0]const u8) pfs.ReplaceFileError!void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.calls += 1;
            if (self.calls <= self.fail_count) return self.err;
        }

        fn sleep(ctx: ?*anyopaque, _: u64) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.sleeps += 1;
        }
    };

    {
        var st: State = .{ .fail_count = 3, .err = error.InUse };
        try renameWithBackoff("a", "b", null, time.nowMs() + 5_000, .{
            .ctx = &st,
            .replace = State.replace,
            .sleep_ms = State.sleep,
            .retry_access_denied = true,
            .max_attempts = 5,
            .backoff_initial_ms = 1,
            .backoff_max_ms = 4,
            .backoff_budget_ms = 1_000,
        });
        try testing.expectEqual(@as(u32, 4), st.calls);
        try testing.expectEqual(@as(u32, 3), st.sleeps);
    }

    {
        var st: State = .{ .fail_count = 10, .err = error.AccessDenied };
        try testing.expectError(error.RenameFailed, renameWithBackoff("a", "b", null, time.nowMs() + 5_000, .{
            .ctx = &st,
            .replace = State.replace,
            .sleep_ms = State.sleep,
            .retry_access_denied = true,
            .max_attempts = 4,
            .backoff_initial_ms = 1,
            .backoff_max_ms = 4,
            .backoff_budget_ms = 1_000,
        }));
        try testing.expectEqual(@as(u32, 4), st.calls);
    }

    {
        var st: State = .{ .fail_count = 10, .err = error.ReplaceFailed };
        try testing.expectError(error.RenameFailed, renameWithBackoff("a", "b", null, time.nowMs() + 5_000, .{
            .ctx = &st,
            .replace = State.replace,
            .sleep_ms = State.sleep,
            .retry_access_denied = true,
            .max_attempts = 5,
            .backoff_initial_ms = 1,
            .backoff_max_ms = 4,
            .backoff_budget_ms = 1_000,
        }));
        try testing.expectEqual(@as(u32, 1), st.calls);
    }

    {
        var sig = abort_util.AbortSignal.init();
        sig.abort(.user_ctrl_c);
        var st: State = .{ .fail_count = 1, .err = error.InUse };
        try testing.expectError(error.Aborted, renameWithBackoff("a", "b", &sig, time.nowMs() + 5_000, .{
            .ctx = &st,
            .replace = State.replace,
            .sleep_ms = State.sleep,
            .max_attempts = 5,
        }));
        try testing.expectEqual(@as(u32, 0), st.calls);
    }
}

test "replaceBinaryWithAside moves locked target to .old and places replacement" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const staged = try std.fs.path.join(arena, &.{ root, "staged-bin" });
    const target = try std.fs.path.join(arena, &.{ root, kernel_binary_name });
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = staged, .data = "new-bin" });
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = target, .data = "old-bin" });

    const staged_z = try arena.dupeZ(u8, staged);
    const target_z = try arena.dupeZ(u8, target);

    const State = struct {
        target: [*:0]const u8,
        failed_direct: bool = false,
        moved_aside: bool = false,

        fn replace(ctx: ?*anyopaque, from: [*:0]const u8, to: [*:0]const u8) pfs.ReplaceFileError!void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            const target_s = std.mem.span(self.target);
            const from_s = std.mem.span(from);
            const to_s = std.mem.span(to);
            if (!self.moved_aside and std.mem.eql(u8, to_s, target_s)) {
                self.failed_direct = true;
                return error.InUse;
            }
            if (std.mem.eql(u8, from_s, target_s) and std.mem.endsWith(u8, to_s, ".old")) {
                try pfs.replaceFile(from, to);
                self.moved_aside = true;
                return;
            }
            return pfs.replaceFile(from, to);
        }

        fn sleep(_: ?*anyopaque, _: u64) void {}
    };

    var st: State = .{ .target = target_z.ptr };
    try replaceBinaryWithAside(arena, staged_z.ptr, target_z.ptr, null, time.nowMs() + 5_000, .{
        .ctx = &st,
        .replace = State.replace,
        .sleep_ms = State.sleep,
        .max_attempts = 2,
        .backoff_initial_ms = 1,
        .backoff_max_ms = 2,
        .backoff_budget_ms = 100,
        .allow_rename_aside = true,
    });
    try testing.expect(st.failed_direct);
    try testing.expect(st.moved_aside);
    try testing.expectEqualStrings("new-bin", try std.Io.Dir.cwd().readFileAlloc(testing.io, target, arena, .limited(64)));
    try testing.expect(dirHasPrefix(testing.io, root, kernel_binary_name));
    var found_old = false;
    var dir = try std.Io.Dir.cwd().openDir(testing.io, root, .{ .iterate = true });
    defer dir.close(testing.io);
    var it = dir.iterate();
    while (try it.next(testing.io)) |entry| {
        if (std.mem.endsWith(u8, entry.name, ".old")) {
            found_old = true;
            try testing.expectEqualStrings("old-bin", try dir.readFileAlloc(testing.io, entry.name, arena, .limited(64)));
        }
    }
    try testing.expect(found_old);
}

test "cleanupLeftoversLocked drops downloads, staging, tmp, retired, and old files but keeps active generation" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.Io.Dir.cwd().createDirPath(testing.io, try std.fs.path.join(arena, &.{ root, downloads_dir_name }));
    try std.Io.Dir.cwd().createDirPath(testing.io, try std.fs.path.join(arena, &.{ root, staging_dir_name }));
    try std.Io.Dir.cwd().createDirPath(testing.io, try std.fs.path.join(arena, &.{ root, retired_prefix ++ "0123456789abcdef0123456789abcdef" }));
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = try std.fs.path.join(arena, &.{ root, tmp_prefix ++ "abc" }), .data = "tmp" });
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = try std.fs.path.join(arena, &.{ root, current_pointer_name }), .data = "gen-1111111111111111\n" });
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = try std.fs.path.join(arena, &.{ root, lock_file_name }), .data = "" });

    const keep_gen = try std.fs.path.join(arena, &.{ root, "gen-1111111111111111" });
    try std.Io.Dir.cwd().createDirPath(testing.io, keep_gen);
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = try std.fs.path.join(arena, &.{ keep_gen, owner_file_name }), .data = ("1" ** 64) ++ "\n" });

    const old_owned = try std.fs.path.join(arena, &.{ root, "gen-2222222222222222" });
    try std.Io.Dir.cwd().createDirPath(testing.io, old_owned);
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = try std.fs.path.join(arena, &.{ old_owned, owner_file_name }), .data = ("2" ** 64) ++ "\n" });

    const old_unowned = try std.fs.path.join(arena, &.{ root, "gen-3333333333333333" });
    try std.Io.Dir.cwd().createDirPath(testing.io, old_unowned);

    cleanupLeftoversLocked(arena, testing.io, root, "gen-1111111111111111", true);

    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(testing.io, try std.fs.path.join(arena, &.{ root, downloads_dir_name }), .{}));
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(testing.io, try std.fs.path.join(arena, &.{ root, staging_dir_name }), .{}));
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(testing.io, try std.fs.path.join(arena, &.{ root, tmp_prefix ++ "abc" }), .{}));
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(testing.io, old_owned, .{}));
    try testing.expect(!dirHasPrefix(testing.io, root, retired_prefix));
    _ = try std.Io.Dir.cwd().statFile(testing.io, try std.fs.path.join(arena, &.{ root, current_pointer_name }), .{});
    _ = try std.Io.Dir.cwd().statFile(testing.io, try std.fs.path.join(arena, &.{ root, lock_file_name }), .{});
    _ = try std.Io.Dir.cwd().statFile(testing.io, keep_gen, .{});
    _ = try std.Io.Dir.cwd().statFile(testing.io, old_unowned, .{});
}

test "the current pointer is replaced while a reader still holds it open, and that reader keeps the generation it opened" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    const deadline_ms = time.nowMs() + 5_000;

    try writeCurrentPointer(arena, testing.io, root, "gen-1111111111111111", null, deadline_ms, .{ .max_attempts = 1 });
    const current_path = try std.fs.path.join(arena, &.{ root, current_pointer_name });
    const current_z = try arena.dupeZ(u8, current_path);
    const reader = openSmallFile(current_z.ptr);
    try testing.expect(reader >= 0);
    defer pfs.close(reader);
    try writeCurrentPointer(arena, testing.io, root, "gen-2222222222222222", null, deadline_ms, .{ .max_attempts = 1 });

    var held_buf: [64]u8 = undefined;
    const held = pfs.read(reader, &held_buf);
    try testing.expect(held >= 0);
    try testing.expectEqualStrings("gen-1111111111111111\n", held_buf[0..@intCast(held)]);
    try testing.expectEqualStrings("gen-2222222222222222\n", readSmallFilePfs(arena, current_path, max_current_file_bytes) orelse return error.TestUnexpectedResult);
}

test "failed fallback update preserves current pointer and previous generation" {
    try requireCurl();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const bundle_v1 = try buildTestBundle(arena, "0.19.0", "fake-lean-keep-v1", true, null);
    const bundle_v2 = try buildTestBundle(arena, "0.19.1", "fake-lean-fail-v2", true, null);
    const routes = [_]Route{
        .{ .prefix = "/v0.19.0/", .mode = .serve_bytes, .bytes = bundle_v1.archive_bytes },
        .{ .prefix = "/v0.19.1/", .mode = .status_500 },
        .{ .prefix = "/fb/0.19.1/", .mode = .status_500 },
    };
    var srv: FakeServer = .{ .listener = undefined, .routes = &routes };
    try srv.start();
    defer srv.deinit();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    const state = try std.fs.path.join(arena, &.{ root, "state" });
    const primary = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}", .{srv.listener.port});
    const fallback = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}/fb", .{srv.listener.port});

    var out1 = try ensureInstalled(testing.allocator, testing.io, .{
        .prefix_dir = null,
        .state_root = state,
        .pin = bundle_v1.pin,
        .primary_base_override = primary,
        .fallback_base_override = fallback,
        .use_env_overrides = false,
        .inject_fallback_path = false,
    });
    defer out1.deinit(testing.allocator);

    const fb_root = try fallbackRoot(arena, state);
    const gen1 = generationName(bundle_v1.pin.binary_sha256);
    const gen1_dir = try std.fs.path.join(arena, &.{ fb_root, &gen1 });

    try testing.expectError(error.HttpStatus, ensureInstalled(testing.allocator, testing.io, .{
        .prefix_dir = null,
        .state_root = state,
        .pin = bundle_v2.pin,
        .primary_base_override = primary,
        .fallback_base_override = fallback,
        .use_env_overrides = false,
        .inject_fallback_path = false,
    }));

    const cur = std.mem.trim(u8, try std.Io.Dir.cwd().readFileAlloc(testing.io, try std.fs.path.join(arena, &.{ fb_root, current_pointer_name }), arena, .limited(64)), " \t\r\n");
    try testing.expectEqualStrings(&gen1, cur);
    try testing.expectEqualStrings("fake-lean-keep-v1", try std.Io.Dir.cwd().readFileAlloc(testing.io, try std.fs.path.join(arena, &.{ gen1_dir, kernel_binary_name }), arena, .limited(64)));
    try testing.expect(!dirHasPrefix(testing.io, fb_root, retired_prefix));
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(testing.io, try std.fs.path.join(arena, &.{ fb_root, downloads_dir_name }), .{}));
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(testing.io, try std.fs.path.join(arena, &.{ fb_root, staging_dir_name }), .{}));

    const requests_before = srv.requests.load(.monotonic);
    var reused = try ensureInstalled(testing.allocator, testing.io, .{
        .prefix_dir = null,
        .state_root = state,
        .pin = bundle_v1.pin,
        .primary_base_override = primary,
        .fallback_base_override = fallback,
        .use_env_overrides = false,
        .inject_fallback_path = false,
    });
    defer reused.deinit(testing.allocator);
    try testing.expectEqual(OutcomeStatus.already_installed, reused.status);
    try testing.expectEqual(requests_before, srv.requests.load(.monotonic));
}

test "singleflight waiter with archive pin does not inherit missing-pin leader failure" {
    try requireCurl();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const bundle = try buildTestBundle(arena, "0.19.0", "fake-lean-sf-pin", true, null);
    const routes = [_]Route{
        .{ .prefix = "/v0.19.0/", .mode = .serve_bytes, .bytes = bundle.archive_bytes },
    };
    var srv: FakeServer = .{ .listener = undefined, .routes = &routes };
    try srv.start();
    defer srv.deinit();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    const prefix = try std.fs.path.join(arena, &.{ root, "prefix" });
    const state = try std.fs.path.join(arena, &.{ root, "state" });
    const primary = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}", .{srv.listener.port});
    const fallback = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}/fb", .{srv.listener.port});

    var missing_pin = bundle.pin;
    missing_pin.archive = null;
    const missing_opts: Options = .{
        .prefix_dir = prefix,
        .state_root = state,
        .pin = missing_pin,
        .primary_base_override = primary,
        .fallback_base_override = fallback,
        .use_env_overrides = false,
        .inject_fallback_path = false,
    };

    const valid_opts: Options = .{
        .prefix_dir = prefix,
        .state_root = state,
        .pin = bundle.pin,
        .primary_base_override = primary,
        .fallback_base_override = fallback,
        .use_env_overrides = false,
        .total_budget_ms = 5_000,
        .inject_fallback_path = false,
    };

    const shared_gpa = std.heap.page_allocator;
    const missing_key = try flightKey(arena, missing_opts);
    const valid_key = try flightKey(arena, valid_opts);
    try testing.expect(!std.mem.eql(u8, missing_key, valid_key));

    const synth = try shared_gpa.create(Flight);
    const synth_key = try shared_gpa.dupe(u8, missing_key);
    synth.* = .{ .key = synth_key };

    flight_table.mutex.lock();
    try flight_table.flights.append(shared_gpa, synth);
    flight_table.mutex.unlock();
    defer {
        flight_table.mutex.lock();
        synth.done = true;
        synth.err = error.ArchivePinMissing;
        flight_table.cond.broadcast();
        flight_table.releaseFlightLocked(shared_gpa, synth);
        flight_table.mutex.unlock();
    }

    var out = try ensureInstalled(testing.allocator, testing.io, valid_opts);
    defer out.deinit(testing.allocator);
    try testing.expectEqual(OutcomeStatus.installed, out.status);
    try testing.expectEqual(@as(u32, 1), srv.requests.load(.monotonic));
}

test "singleflight uncancelled waiter takes over when leader is aborted" {
    try requireCurl();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const bundle = try buildTestBundle(arena, "0.19.0", "fake-lean-sf-abort", true, null);
    const slow_routes = [_]Route{
        .{ .prefix = "/v0.19.0/", .mode = .slow },
        .{ .prefix = "/fb/0.19.0/", .mode = .slow },
    };
    const ok_routes = [_]Route{
        .{ .prefix = "/v0.19.0/", .mode = .serve_bytes, .bytes = bundle.archive_bytes },
    };
    var srv: FakeServer = .{ .listener = undefined, .routes = &slow_routes };
    try srv.start();
    defer srv.deinit();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    const prefix = try std.fs.path.join(arena, &.{ root, "prefix" });
    const state = try std.fs.path.join(arena, &.{ root, "state" });
    const primary = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}", .{srv.listener.port});
    const fallback = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}/fb", .{srv.listener.port});

    var leader_sig = abort_util.AbortSignal.init();
    var waiter_sig = abort_util.AbortSignal.init();

    const Ctx = struct {
        io: std.Io,
        opts: Options,
        err: ?Error = null,
        status: ?OutcomeStatus = null,

        fn run(self: *@This()) void {
            var out = ensureInstalled(std.heap.page_allocator, self.io, self.opts) catch |e| {
                self.err = e;
                return;
            };
            self.status = out.status;
            out.deinit(std.heap.page_allocator);
        }
    };

    const leader_opts: Options = .{
        .prefix_dir = prefix,
        .state_root = state,
        .pin = bundle.pin,
        .primary_base_override = primary,
        .fallback_base_override = fallback,
        .use_env_overrides = false,
        .total_budget_ms = 5_000,
        .primary_budget_ms = 5_000,
        .abort = &leader_sig,
        .inject_fallback_path = false,
    };
    const waiter_opts: Options = .{
        .prefix_dir = prefix,
        .state_root = state,
        .pin = bundle.pin,
        .primary_base_override = primary,
        .fallback_base_override = fallback,
        .use_env_overrides = false,
        .total_budget_ms = 5_000,
        .primary_budget_ms = 5_000,
        .abort = &waiter_sig,
        .inject_fallback_path = false,
    };

    var leader: Ctx = .{ .io = testing.io, .opts = leader_opts };
    var waiter: Ctx = .{ .io = testing.io, .opts = waiter_opts };
    const t_leader = try thread.spawn(.full, Ctx.run, .{&leader});
    try testing.expect(srv.waitForSlowHit(1, 5 * std.time.ns_per_s));

    const key = try flightKey(arena, leader_opts);
    const t_waiter = try thread.spawn(.full, Ctx.run, .{&waiter});

    const wait_deadline = time.nowMs() + 5_000;
    var waiter_joined = false;
    while (time.nowMs() < wait_deadline) {
        flight_table.mutex.lock();
        if (flight_table.findLocked(key)) |f| {
            if (f.refs >= 2) {
                waiter_joined = true;
                flight_table.mutex.unlock();
                break;
            }
        }
        flight_table.mutex.unlock();
        std.Thread.yield() catch {};
    }
    try testing.expect(waiter_joined);

    srv.setRoutes(&ok_routes);
    leader_sig.abort(.user_ctrl_c);

    t_leader.join();
    t_waiter.join();

    try testing.expectEqual(@as(?Error, error.Aborted), leader.err);
    try testing.expect(waiter.err == null);
    try testing.expectEqual(@as(?OutcomeStatus, .installed), waiter.status);
}

test "prefix libexec is created with 0o755 while state fallback stays 0o700" {
    if (is_windows) return error.SkipZigTest;
    try requireCurl();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const bundle = try buildTestBundle(arena, "0.19.0", "fake-lean-modes", true, null);
    const routes = [_]Route{
        .{ .prefix = "/v0.19.0/", .mode = .serve_bytes, .bytes = bundle.archive_bytes },
    };
    var srv: FakeServer = .{ .listener = undefined, .routes = &routes };
    try srv.start();
    defer srv.deinit();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    const prefix = try std.fs.path.join(arena, &.{ root, "prefix" });
    const state = try std.fs.path.join(arena, &.{ root, "state" });
    try std.Io.Dir.cwd().createDirPath(testing.io, prefix);
    try std.Io.Dir.cwd().createDirPath(testing.io, state);
    const primary = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}", .{srv.listener.port});
    const fallback = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}/fb", .{srv.listener.port});

    var out_prefix = try ensureInstalled(testing.allocator, testing.io, .{
        .prefix_dir = prefix,
        .state_root = state,
        .pin = bundle.pin,
        .primary_base_override = primary,
        .fallback_base_override = fallback,
        .use_env_overrides = false,
        .inject_fallback_path = false,
    });
    defer out_prefix.deinit(testing.allocator);

    const libexec_parent = try std.fs.path.join(arena, &.{ prefix, "libexec" });
    const libexec_dir = try prefixLibexecDir(arena, prefix);
    const parent_mode = (try std.Io.Dir.cwd().statFile(testing.io, libexec_parent, .{})).permissions.toMode() & 0o777;
    const dir_mode = (try std.Io.Dir.cwd().statFile(testing.io, libexec_dir, .{})).permissions.toMode() & 0o777;
    try testing.expect((parent_mode & 0o700) == 0o700);
    try testing.expect((parent_mode & 0o055) != 0);
    try testing.expect((dir_mode & 0o700) == 0o700);
    try testing.expect((dir_mode & 0o055) != 0);

    var out_state = try ensureInstalled(testing.allocator, testing.io, .{
        .prefix_dir = null,
        .state_root = state,
        .pin = bundle.pin,
        .primary_base_override = primary,
        .fallback_base_override = fallback,
        .use_env_overrides = false,
        .inject_fallback_path = false,
    });
    defer out_state.deinit(testing.allocator);

    const fb_root = try fallbackRoot(arena, state);
    const fb_mode = (try std.Io.Dir.cwd().statFile(testing.io, fb_root, .{})).permissions.toMode() & 0o777;
    try testing.expectEqual(@as(@TypeOf(fb_mode), 0o700), fb_mode);
}

test "installFromLocal accepts unpacked directory and tar.gz archive matching pin" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];

    const binary_data = "local-install-lean-kernel-bytes";
    const bundle = try buildTestBundle(arena, "0.19.0", binary_data, true, null);

    const archive_path = try std.fs.path.join(arena, &.{ root, bundle.archive_name });
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = archive_path, .data = bundle.archive_bytes });

    const prefix_archive = try std.fs.path.join(arena, &.{ root, "prefix-archive" });
    const state_archive = try std.fs.path.join(arena, &.{ root, "state-archive" });
    var out_archive = try installFromLocal(testing.allocator, testing.io, .{
        .prefix_dir = prefix_archive,
        .state_root = state_archive,
        .from_path = archive_path,
        .pin = bundle.pin,
        .inject_fallback_path = false,
    });
    defer out_archive.deinit(testing.allocator);
    try testing.expectEqual(InstallLocation.prefix, out_archive.location);
    try testing.expectEqual(OutcomeStatus.installed, out_archive.status);

    var status_ok = try inspectStatus(testing.allocator, testing.io, .{
        .prefix_dir = prefix_archive,
        .state_root = state_archive,
        .expected_sha256 = bundle.pin.binary_sha256,
        .expected_bytes = binary_data.len,
        .has_archive_pin = true,
    });
    defer status_ok.deinit(testing.allocator);
    try testing.expectEqual(StatusKind.installed_ok, status_ok.kind);
    try testing.expectEqualStrings("prefix", status_ok.source.?);

    const unpacked_dir = try std.fs.path.join(arena, &.{ root, "unpacked" });
    const unpacked_mc = try std.fs.path.join(arena, &.{ unpacked_dir, "libexec", "metacodes" });
    try std.Io.Dir.cwd().createDirPath(testing.io, unpacked_mc);
    const bin_file = try std.fs.path.join(arena, &.{ unpacked_mc, kernel_binary_name });
    const manifest = try kernel_fixtures.leanKernelManifest(arena, &bundle.pin.binary_sha256, binary_data.len);
    const receipt = try kernel_fixtures.leanKernelBuildReceipt(arena, manifest, &bundle.pin.binary_sha256);
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = bin_file, .data = binary_data });
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = try std.fmt.allocPrint(arena, "{s}.provenance.json", .{bin_file}), .data = manifest });
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = try std.fmt.allocPrint(arena, "{s}.build-receipt.json", .{bin_file}), .data = receipt });

    const prefix_dir = try std.fs.path.join(arena, &.{ root, "prefix-dir" });
    const state_dir = try std.fs.path.join(arena, &.{ root, "state-dir" });
    const dir_only_pin: Pin = .{
        .version = "0.19.0",
        .binary_sha256 = bundle.pin.binary_sha256,
        .binary_bytes = binary_data.len,
        .archive = null,
    };
    var out_dir = try installFromLocal(testing.allocator, testing.io, .{
        .prefix_dir = prefix_dir,
        .state_root = state_dir,
        .from_path = unpacked_dir,
        .pin = dir_only_pin,
        .inject_fallback_path = false,
    });
    defer out_dir.deinit(testing.allocator);
    try testing.expectEqual(InstallLocation.prefix, out_dir.location);
    try testing.expectEqual(OutcomeStatus.installed, out_dir.status);
}

test "installFromLocal rejects tampered archive, format mismatch, missing pin, and path traversal" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];

    const binary_data = "local-tamper-test-bytes";
    const bundle = try buildTestBundle(arena, "0.19.0", binary_data, true, null);
    const prefix = try std.fs.path.join(arena, &.{ root, "prefix" });
    const state = try std.fs.path.join(arena, &.{ root, "state" });

    var tampered = try arena.dupe(u8, bundle.archive_bytes);
    tampered[tampered.len - 1] ^= 0xff;
    const tampered_path = try std.fs.path.join(arena, &.{ root, "tampered.tar.gz" });
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = tampered_path, .data = tampered });
    try testing.expectError(error.DigestMismatch, installFromLocal(testing.allocator, testing.io, .{
        .prefix_dir = prefix,
        .state_root = state,
        .from_path = tampered_path,
        .pin = bundle.pin,
        .inject_fallback_path = false,
    }));

    const valid_path = try std.fs.path.join(arena, &.{ root, "valid.tar.gz" });
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = valid_path, .data = bundle.archive_bytes });

    try testing.expectError(error.ArchivePinMissing, installFromLocal(testing.allocator, testing.io, .{
        .prefix_dir = prefix,
        .state_root = state,
        .from_path = valid_path,
        .pin = .{ .version = "0.19.0", .binary_sha256 = bundle.pin.binary_sha256, .archive = null },
        .inject_fallback_path = false,
    }));

    const xz_only_pin: Pin = .{
        .version = "0.19.0",
        .binary_sha256 = bundle.pin.binary_sha256,
        .archive = .{
            .name = "metacodes-lean-kernel-0.19.0-test.tar.xz",
            .sha256 = bundle.pin.archive.?.sha256,
            .bytes = bundle.pin.archive.?.bytes,
        },
    };
    try testing.expectError(error.ArchivePinFormatMismatch, installFromLocal(testing.allocator, testing.io, .{
        .prefix_dir = prefix,
        .state_root = state,
        .from_path = valid_path,
        .pin = xz_only_pin,
        .inject_fallback_path = false,
    }));

    const traversal_bytes = try archive_fixture.tarGz(arena, &.{
        .{ .name = "r/../escape", .data = "bad" },
    });
    const traversal_path = try std.fs.path.join(arena, &.{ root, "traversal.tar.gz" });
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = traversal_path, .data = traversal_bytes });
    const traversal_pin: Pin = .{
        .version = "0.19.0",
        .binary_sha256 = bundle.pin.binary_sha256,
        .archive = .{
            .name = "traversal.tar.gz",
            .sha256 = sha256Hex(traversal_bytes),
            .bytes = traversal_bytes.len,
        },
    };
    try testing.expectError(error.ArchiveExtractFailed, installFromLocal(testing.allocator, testing.io, .{
        .prefix_dir = prefix,
        .state_root = state,
        .from_path = traversal_path,
        .pin = traversal_pin,
        .inject_fallback_path = false,
    }));

    const alt_pin: Pin = .{
        .version = "0.19.0",
        .binary_sha256 = bundle.pin.binary_sha256,
        .binary_bytes = binary_data.len,
        .archive = .{
            .name = "metacodes-lean-kernel-0.19.0-test.tar.xz",
            .sha256 = ("b" ** 64).*,
            .bytes = 123,
        },
        .alt_archive = bundle.pin.archive,
    };
    var out_alt = try installFromLocal(testing.allocator, testing.io, .{
        .prefix_dir = prefix,
        .state_root = state,
        .from_path = valid_path,
        .pin = alt_pin,
        .inject_fallback_path = false,
    });
    defer out_alt.deinit(testing.allocator);
    try testing.expectEqual(OutcomeStatus.installed, out_alt.status);
}

test "remove deletes prefix and fallback Lean files while preserving project-rules" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];

    const binary_data = "remove-test-lean-kernel";
    const bundle = try buildTestBundle(arena, "0.19.0", binary_data, true, null);
    const archive_path = try std.fs.path.join(arena, &.{ root, bundle.archive_name });
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = archive_path, .data = bundle.archive_bytes });

    const prefix = try std.fs.path.join(arena, &.{ root, "prefix" });
    const state = try std.fs.path.join(arena, &.{ root, "state" });
    const project_rules_dir = try std.fs.path.join(arena, &.{ state, "project-rules" });
    const active_rule = try std.fs.path.join(arena, &.{ project_rules_dir, "active.json" });
    try std.Io.Dir.cwd().createDirPath(testing.io, project_rules_dir);
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = active_rule, .data = "{\"keep\":true}" });

    var out_prefix = try installFromLocal(testing.allocator, testing.io, .{
        .prefix_dir = prefix,
        .state_root = state,
        .from_path = archive_path,
        .pin = bundle.pin,
        .inject_fallback_path = false,
    });
    defer out_prefix.deinit(testing.allocator);

    var out_fb = try installFromLocal(testing.allocator, testing.io, .{
        .prefix_dir = null,
        .state_root = state,
        .from_path = archive_path,
        .pin = bundle.pin,
        .inject_fallback_path = false,
    });
    defer out_fb.deinit(testing.allocator);

    const removed = try remove(testing.allocator, testing.io, .{
        .prefix_dir = prefix,
        .state_root = state,
    });
    try testing.expect(removed.removed_prefix);
    try testing.expect(removed.removed_fallback);

    var after = try inspectStatus(testing.allocator, testing.io, .{
        .prefix_dir = prefix,
        .state_root = state,
        .expected_sha256 = bundle.pin.binary_sha256,
        .has_archive_pin = true,
    });
    defer after.deinit(testing.allocator);
    try testing.expectEqual(StatusKind.not_installed, after.kind);

    const kept = try std.Io.Dir.cwd().readFileAlloc(testing.io, active_rule, arena, .limited(1024));
    try testing.expectEqualStrings("{\"keep\":true}", kept);
}

test "inspectStatus reports not_installed, installed_ok, corrupt, and digest_mismatch" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    const prefix = try std.fs.path.join(arena, &.{ root, "prefix" });
    const state = try std.fs.path.join(arena, &.{ root, "state" });

    const binary_data = "status-test-lean-kernel";
    const bundle = try buildTestBundle(arena, "0.19.0", binary_data, true, null);
    const archive_path = try std.fs.path.join(arena, &.{ root, bundle.archive_name });
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = archive_path, .data = bundle.archive_bytes });

    var absent = try inspectStatus(testing.allocator, testing.io, .{
        .prefix_dir = prefix,
        .state_root = state,
        .expected_sha256 = bundle.pin.binary_sha256,
    });
    defer absent.deinit(testing.allocator);
    try testing.expectEqual(StatusKind.not_installed, absent.kind);

    var installed = try installFromLocal(testing.allocator, testing.io, .{
        .prefix_dir = prefix,
        .state_root = state,
        .from_path = archive_path,
        .pin = bundle.pin,
        .inject_fallback_path = false,
    });
    defer installed.deinit(testing.allocator);

    var ok = try inspectStatus(testing.allocator, testing.io, .{
        .prefix_dir = prefix,
        .state_root = state,
        .expected_sha256 = bundle.pin.binary_sha256,
    });
    defer ok.deinit(testing.allocator);
    try testing.expectEqual(StatusKind.installed_ok, ok.kind);

    var wrong_pin = bundle.pin.binary_sha256;
    wrong_pin[0] = if (wrong_pin[0] == '0') '1' else '0';
    var mismatch = try inspectStatus(testing.allocator, testing.io, .{
        .prefix_dir = prefix,
        .state_root = state,
        .expected_sha256 = wrong_pin,
    });
    defer mismatch.deinit(testing.allocator);
    try testing.expectEqual(StatusKind.digest_mismatch, mismatch.kind);

    const prov_path = try std.fmt.allocPrint(arena, "{s}.provenance.json", .{installed.path});
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = prov_path, .data = "not json" });
    var corrupt = try inspectStatus(testing.allocator, testing.io, .{
        .prefix_dir = prefix,
        .state_root = state,
        .expected_sha256 = bundle.pin.binary_sha256,
    });
    defer corrupt.deinit(testing.allocator);
    try testing.expectEqual(StatusKind.corrupt, corrupt.kind);
}

test "installFromLocal archive mode extracts verified private copy after source replacement" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];

    const binary_data = "toctou-protected-lean-kernel";
    const bundle = try buildTestBundle(arena, "0.19.0", binary_data, true, null);
    const archive_path = try std.fs.path.join(arena, &.{ root, bundle.archive_name });
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = archive_path, .data = bundle.archive_bytes });

    const HookCtx = struct {
        path: []const u8,
        fired: bool = false,
        fn replace(raw: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.fired = true;
            std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = self.path, .data = "replaced-corrupt-bytes" }) catch {};
        }
    };
    var hook_ctx: HookCtx = .{ .path = archive_path };

    const prefix = try std.fs.path.join(arena, &.{ root, "prefix" });
    const state = try std.fs.path.join(arena, &.{ root, "state" });
    var installed = try installFromLocal(testing.allocator, testing.io, .{
        .prefix_dir = prefix,
        .state_root = state,
        .from_path = archive_path,
        .pin = bundle.pin,
        .inject_fallback_path = false,
        .after_local_verify_ctx = &hook_ctx,
        .after_local_verify_hook = HookCtx.replace,
    });
    defer installed.deinit(testing.allocator);
    try testing.expect(hook_ctx.fired);
    try testing.expectEqual(OutcomeStatus.installed, installed.status);
    try testing.expectEqual(InstallLocation.prefix, installed.location);
}

test "remove keeps install.lock and unlinks symlinked staging without touching target" {
    if (is_windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    const state = try std.fs.path.join(arena, &.{ root, "state" });
    const fb_root = try fallbackRoot(arena, state);
    const outside_dir = try std.fs.path.join(arena, &.{ root, "outside" });
    const sentinel = try std.fs.path.join(arena, &.{ outside_dir, "keep.txt" });
    try std.Io.Dir.cwd().createDirPath(testing.io, fb_root);
    try std.Io.Dir.cwd().createDirPath(testing.io, outside_dir);
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = sentinel, .data = "untouched" });

    const lock_path = try std.fs.path.join(arena, &.{ fb_root, lock_file_name });
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = lock_path, .data = "" });
    const staging_link = try std.fs.path.join(arena, &.{ fb_root, staging_dir_name });
    try std.Io.Dir.cwd().symLink(testing.io, outside_dir, staging_link, .{});

    _ = try remove(testing.allocator, testing.io, .{
        .prefix_dir = null,
        .state_root = state,
    });

    const lock_z = try arena.dupeZ(u8, lock_path);
    try testing.expect(pfs.exists(lock_z.ptr));
    const staging_z = try arena.dupeZ(u8, staging_link);
    try testing.expectError(error.NotFound, pfs.statNoFollow(staging_z.ptr));
    const kept = try std.Io.Dir.cwd().readFileAlloc(testing.io, sentinel, arena, .limited(64));
    try testing.expectEqualStrings("untouched", kept);
}

test "a Lean install into a libexec that holds install.lock but cannot be written falls back to the state directory, and names both directories when neither can be written" {
    if (is_windows) return error.SkipZigTest;
    if (std.c.geteuid() == 0) return error.SkipZigTest;
    try requireCurl();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const bundle = try buildTestBundle(arena, "0.19.0", "fake-lean-kernel-read-only-libexec", true, null);
    const routes = [_]Route{
        .{ .prefix = "/v0.19.0/", .mode = .serve_bytes, .bytes = bundle.archive_bytes },
    };
    var srv: FakeServer = .{ .listener = undefined, .routes = &routes };
    try srv.start();
    defer srv.deinit();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    const prefix = try std.fs.path.join(arena, &.{ root, "prefix" });
    const state = try std.fs.path.join(arena, &.{ root, "state" });
    const blocked_state = try std.fs.path.join(arena, &.{ root, "blocked-state" });
    const primary = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}", .{srv.listener.port});
    const libexec = try prefixLibexecDir(arena, prefix);
    try std.Io.Dir.cwd().createDirPath(testing.io, libexec);
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = try std.fs.path.join(arena, &.{ libexec, lock_file_name }), .data = "" });
    try std.Io.Dir.cwd().createDirPath(testing.io, blocked_state);
    const libexec_z = try arena.dupeZ(u8, libexec);
    const blocked_z = try arena.dupeZ(u8, blocked_state);
    _ = pfs.chmod(libexec_z.ptr, 0o555);
    defer _ = pfs.chmod(libexec_z.ptr, 0o755);
    _ = pfs.chmod(blocked_z.ptr, 0o555);
    defer _ = pfs.chmod(blocked_z.ptr, 0o755);

    var installed = try ensureInstalled(testing.allocator, testing.io, .{
        .prefix_dir = prefix,
        .state_root = state,
        .pin = bundle.pin,
        .primary_base_override = primary,
        .fallback_base_override = primary,
        .use_env_overrides = false,
        .inject_fallback_path = false,
    });
    defer installed.deinit(testing.allocator);
    try testing.expectEqual(InstallLocation.state_fallback, installed.location);
    try testing.expect(std.mem.startsWith(u8, installed.path, try fallbackRoot(arena, state)));

    var failure: LocationFailure = .{};
    try testing.expectError(error.NoWritableLocation, ensureInstalled(testing.allocator, testing.io, .{
        .prefix_dir = prefix,
        .state_root = blocked_state,
        .pin = bundle.pin,
        .primary_base_override = primary,
        .fallback_base_override = primary,
        .use_env_overrides = false,
        .inject_fallback_path = false,
        .location_failure = &failure,
    }));
    try testing.expect(failure.prefix_reason != null);
    try testing.expect(failure.state_reason != null);
    try testing.expect(std.mem.indexOf(u8, errorHint(error.NoWritableLocation), "libexec/metacodes") != null);
}

test "a damaged Lean kernel in the prefix does not hide a valid kernel in the state fallback: it is removed and the fallback is used without a request" {
    try requireCurl();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const bundle = try buildTestBundle(arena, "0.19.0", "fake-lean-kernel-fallback-over-damaged-prefix", true, null);
    const routes = [_]Route{
        .{ .prefix = "/v0.19.0/", .mode = .serve_bytes, .bytes = bundle.archive_bytes },
    };
    var srv: FakeServer = .{ .listener = undefined, .routes = &routes };
    try srv.start();
    defer srv.deinit();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    const prefix = try std.fs.path.join(arena, &.{ root, "prefix" });
    const state = try std.fs.path.join(arena, &.{ root, "state" });
    const primary = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}", .{srv.listener.port});

    var placed = try ensureInstalled(testing.allocator, testing.io, .{
        .prefix_dir = null,
        .state_root = state,
        .pin = bundle.pin,
        .primary_base_override = primary,
        .fallback_base_override = primary,
        .use_env_overrides = false,
        .inject_fallback_path = false,
    });
    defer placed.deinit(testing.allocator);
    try testing.expectEqual(InstallLocation.state_fallback, placed.location);
    const requests = srv.requests.load(.monotonic);

    const damaged = try std.fs.path.join(arena, &.{ try prefixLibexecDir(arena, prefix), kernel_binary_name });
    try std.Io.Dir.cwd().createDirPath(testing.io, std.fs.path.dirname(damaged).?);
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = damaged, .data = "damaged kernel" });

    var repaired = try ensureInstalled(testing.allocator, testing.io, .{
        .prefix_dir = prefix,
        .state_root = state,
        .pin = bundle.pin,
        .primary_base_override = primary,
        .fallback_base_override = primary,
        .use_env_overrides = false,
        .inject_fallback_path = false,
    });
    defer repaired.deinit(testing.allocator);
    try testing.expectEqual(InstallLocation.state_fallback, repaired.location);
    try testing.expectEqualStrings(placed.path, repaired.path);
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(testing.io, damaged, .{}));
    try testing.expectEqual(requests, srv.requests.load(.monotonic));
}

fn expectWalkSequence(dir_path: []const u8, windows: bool, expected: []const []const u8) !void {
    var got: std.ArrayList([]const u8) = .empty;
    defer got.deinit(testing.allocator);
    var i = dirWalkStart(dir_path, windows);
    while (i < dir_path.len) : (i += 1) {
        if (isSep(dir_path[i], windows)) try got.append(testing.allocator, dir_path[0..i]);
    }
    try got.append(testing.allocator, dir_path);
    try testing.expectEqual(expected.len, got.items.len);
    for (expected, got.items) |want, have| try testing.expectEqualStrings(want, have);
}

test "ensureDirOrReadOnly skips Windows UNC, verbatim UNC, verbatim drive, and regular drive prefixes" {
    try expectWalkSequence("\\\\srv\\share", true, &.{"\\\\srv\\share"});
    try expectWalkSequence("\\\\srv\\share\\", true, &.{"\\\\srv\\share\\"});
    try expectWalkSequence("\\\\srv\\share\\a\\b", true, &.{ "\\\\srv\\share\\a", "\\\\srv\\share\\a\\b" });
    try expectWalkSequence("\\\\srv\\share\\\\a\\b", true, &.{ "\\\\srv\\share\\\\a", "\\\\srv\\share\\\\a\\b" });
    try expectWalkSequence("//srv/share/a/b", true, &.{ "//srv/share/a", "//srv/share/a/b" });
    try expectWalkSequence("\\\\srv/share\\a/b", true, &.{ "\\\\srv/share\\a", "\\\\srv/share\\a/b" });
    try expectWalkSequence("\\\\?\\UNC\\srv\\share", true, &.{"\\\\?\\UNC\\srv\\share"});
    try expectWalkSequence("\\\\?\\UNC\\srv\\share\\", true, &.{"\\\\?\\UNC\\srv\\share\\"});
    try expectWalkSequence("\\\\?\\UNC\\srv\\share\\a\\b", true, &.{ "\\\\?\\UNC\\srv\\share\\a", "\\\\?\\UNC\\srv\\share\\a\\b" });
    try expectWalkSequence("\\\\?\\unc\\srv\\share\\a\\b", true, &.{ "\\\\?\\unc\\srv\\share\\a", "\\\\?\\unc\\srv\\share\\a\\b" });
    try expectWalkSequence("//?/UNC/srv/share/a/b", true, &.{ "//?/UNC/srv/share/a", "//?/UNC/srv/share/a/b" });
    try expectWalkSequence("\\\\?\\C:\\", true, &.{"\\\\?\\C:\\"});
    try expectWalkSequence("\\\\?\\C:\\a\\b", true, &.{ "\\\\?\\C:\\a", "\\\\?\\C:\\a\\b" });
    try expectWalkSequence("//?/C:/a/b", true, &.{ "//?/C:/a", "//?/C:/a/b" });
    try expectWalkSequence("\\\\.\\C:\\a\\b", true, &.{ "\\\\.\\C:\\a", "\\\\.\\C:\\a\\b" });
    try expectWalkSequence("C:", true, &.{"C:"});
    try expectWalkSequence("C:\\", true, &.{"C:\\"});
    try expectWalkSequence("C:\\a\\b", true, &.{ "C:\\a", "C:\\a\\b" });
    try expectWalkSequence("C:\\\\a\\b", true, &.{ "C:\\\\a", "C:\\\\a\\b" });
    try expectWalkSequence("C:/a/b", true, &.{ "C:/a", "C:/a/b" });
    try expectWalkSequence("C:foo\\bar", true, &.{ "C:foo", "C:foo\\bar" });
    try expectWalkSequence("\\\\srv", true, &.{"\\\\srv"});
    try expectWalkSequence("\\\\srv\\", true, &.{"\\\\srv\\"});
    try expectWalkSequence("/a/b", false, &.{ "/a", "/a/b" });
    try expectWalkSequence("//srv/share/a", false, &.{ "/", "//srv", "//srv/share", "//srv/share/a" });
    try expectWalkSequence("\\\\srv\\share\\a", false, &.{"\\\\srv\\share\\a"});
    try expectWalkSequence("C:\\a/b", false, &.{ "C:\\a", "C:\\a/b" });
    try expectWalkSequence("/", false, &.{"/"});

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    const nested = try std.fs.path.join(arena, &.{ root, "a", "b", "c" });
    try ensureDirOrReadOnly(arena, nested, 0o755);
    try std.Io.Dir.cwd().access(testing.io, nested, .{});
}
