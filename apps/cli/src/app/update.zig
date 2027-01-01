//! `metacodes update`: bring the install the running executable belongs to up
//! to date from the release base (doc/UPDATE_DESIGN.md §3): CloudBase, or the
//! base `--release-base` names for this run. Every install takes that route,
//! a source (checkout) install included, which the published release replaces.
//!
//! The release is the latest one its base names (`latest.txt`, or `<base>/latest`
//! for a GitHub releases page), or `--version`: the archive is downloaded,
//! checked against the release's SHA256SUMS, unpacked by the restricted
//! extractor, verified against its own manifest, and then installed by *its
//! own* `bin/metacodes install --upgrade`.
//!
//! Update orchestrates; it never copies a file of the install itself. The
//! installer of the version being installed is the one that knows its layout
//! (§4, "Why the source installs itself"). It writes only `<prefix>/.update/`
//! (staging and the lock), renames the running executable aside on Windows,
//! and, when the TinyKG binaries change, has the new executable repin the
//! TinyKG service (§6.3).

const std = @import("std");
const builtin = @import("builtin");
const is_windows = builtin.os.tag == .windows;
const platform = @import("platform");
const process_scan = platform.process_scan;
const pprocess = platform.process;
const install = @import("install.zig");
const metacode_alias = @import("metacode_alias.zig");
const release_source = @import("release_source.zig");
const release_fetch = @import("release_fetch.zig");
const unit_archive = @import("metacodes-base").util.unit_archive;
const state_root = @import("metacodes-base").util.state_root;
const state_recovery = @import("metacodes-base").app.state_recovery;
const time = @import("metacodes-base").util.time;

pub const Pid = process_scan.Pid;

pub const Options = struct {
    /// The install to update: the physical prefix of the running executable.
    prefix: []const u8,
    check: bool = false,
    /// `--version X.Y.Z`.
    version: ?[]const u8 = null,
    /// `--release-base URL`, as given; serves this run only.
    release_base: ?[]const u8 = null,
    allow_downgrade: bool = false,
    no_sdk: bool = false,
    ignore_running: bool = false,
    skip_lean: bool = false,
    verbose: bool = false,
    command: ?[]const u8 = null,
    /// A leading `--state-dir`: the TinyKG repin must look at the same root
    /// the user's sessions do.
    state_dir: ?[]const u8 = null,
    /// The environment the TinyKG repin resolves the state root and its
    /// overrides from (§6.3); null reads none. curl inherits the process
    /// environment, proxies included.
    environ: ?*const std.process.Environ.Map = null,
    hooks: Hooks = .{},
};

/// What tests replace.
pub const Hooks = struct {
    /// Excluded from the process scan; null is this process.
    self_pid: ?Pid = null,
    /// `curl`; null looks it up on PATH.
    curl: ?[]const u8 = null,
    /// How long a stopped TinyKG service may take to exit.
    stop_wait_ms: u64 = 10_000,
    release_base: []const u8 = release_source.default_release_base,
};

pub const Action = enum {
    up_to_date,
    /// The install is newer than the latest published release.
    newer_installed,
    upgrade,
    downgrade,
    repair,
    refused,
};

pub const Outcome = struct {
    action: Action,
    from: []const u8,
    /// The version the install has after the run, or would have (`--check`).
    to: []const u8,
    prefix: []const u8,
    /// The release base used.
    origin: []const u8,
    /// An SDK was installed with the update.
    sdk: bool = false,
    stopped_services: []const Pid = &.{},
    /// Sessions left running (`--ignore-running`).
    running_sessions: []const Pid = &.{},
    sessions: []const Pid = &.{},
    services: []const Pid = &.{},
    notes: []const []const u8 = &.{},
    /// `--check` only: nothing was changed.
    checked_only: bool = false,

    /// Whether this run changed, or (`--check`) would change, the install.
    pub fn changes(self: Outcome) bool {
        return switch (self.action) {
            .upgrade, .downgrade, .repair => true,
            .up_to_date, .newer_installed, .refused => false,
        };
    }

    pub fn writeJson(self: Outcome, w: *std.Io.Writer) !void {
        try std.json.Stringify.value(.{
            .action = @tagName(self.action),
            .source = "release",
            .from = self.from,
            .to = self.to,
            .prefix = self.prefix,
            .origin = self.origin,
            .sdk = self.sdk,
            .checked_only = self.checked_only,
            .stopped_services = self.stopped_services,
            .running_sessions = self.running_sessions,
            .sessions = self.sessions,
            .services = self.services,
            .notes = self.notes,
        }, .{}, w);
        try w.writeByte('\n');
    }
};

pub const Error = error{
    /// The executable is not inside an install (no record).
    NotAnInstall,
    InvalidInstallRecord,
    /// The record's `update_source` is not a valid source.
    InvalidUpdateSource,
    InvalidVersion,
    InvalidReleaseBase,
    UpdateInProgress,
    UpdateDirLinked,
    SessionsRunning,
    IgnoreRunningUnsupported,
    ServiceDidNotStop,
    /// `--version` names an older release, and `--allow-downgrade` is absent.
    DowngradeRefused,
    /// The staged unit is not the release it was downloaded as.
    StagedUnitMismatch,
    InstallFailed,
    ProcessScanFailed,
};

// ── plans (pure) ─────────────────────────────────────────────────────────────

const first_unrecorded_base_release = "0.18.2";

const Order = enum { older, same, newer };

/// `a` relative to `b` in the installer's semantic-version order. Versions
/// that do not parse are the same only when equal; otherwise `a` is newer,
/// so an unreadable record never blocks a repair.
fn order(a: []const u8, b: []const u8) Order {
    if (std.mem.eql(u8, a, b)) return .same;
    if (install.isOlder(a, b)) return .older;
    if (install.isOlder(b, a)) return .newer;
    const pa = std.SemanticVersion.parse(a) catch return .newer;
    const pb = std.SemanticVersion.parse(b) catch return .newer;
    return if (pa.order(pb) == .eq) .same else .newer;
}

pub const ReleasePlan = struct { action: Action, tag: []const u8 };

/// doc/UPDATE_DESIGN.md §4.2 step 3.
pub fn planRelease(installed: []const u8, intact: bool, target: []const u8, explicit: bool, allow_downgrade: bool, from_development: bool) ReleasePlan {
    if (from_development) return .{ .action = .upgrade, .tag = target };
    return switch (order(target, installed)) {
        .same => .{ .action = if (intact) .up_to_date else .repair, .tag = target },
        .newer => .{ .action = .upgrade, .tag = target },
        .older => if (explicit)
            .{ .action = if (allow_downgrade) .downgrade else .refused, .tag = target }
        else if (intact)
            .{ .action = .newer_installed, .tag = installed }
        else
            .{ .action = .repair, .tag = installed },
    };
}

pub const Classified = struct {
    /// This install's TinyKG service: its `tinykgd` and their kgd parents.
    services: []const process_scan.Process,
    sessions: []const process_scan.Process,
};

/// doc/UPDATE_DESIGN.md §6.2: a process is the service when it is the
/// prefix's `tinykgd`, the prefix's CLI or runner executable that is the
/// parent of one, or on Windows the prefix's CLI that is the parent of such a
/// runner (`metacodes kgd` waiting on the runner it handed itself to).
pub fn classify(arena: std.mem.Allocator, processes: []const process_scan.Process, prefix: []const u8, self_pid: Pid) !Classified {
    const exe_suffix = if (is_windows) ".exe" else "";
    const daemon = try std.fs.path.join(arena, &.{ prefix, "vendor", "tinykg", "tinykgd" ++ exe_suffix });
    const cli = try std.fs.path.join(arena, &.{ prefix, "bin", "metacodes" ++ exe_suffix });
    const runner = try std.fs.path.join(arena, &.{ prefix, "bin", @import("build_info").runner_executable });
    const is_host = try arena.alloc(bool, processes.len);
    for (processes, is_host) |process, *host| {
        host.* = (samePath(process.exe, cli) or samePath(process.exe, runner)) and hasChild(processes, process.pid, daemon);
    }
    const is_service = try arena.alloc(bool, processes.len);
    for (processes, is_host, is_service) |process, host, *service| {
        service.* = host or samePath(process.exe, daemon) or (is_windows and samePath(process.exe, cli) and for (processes, is_host) |child, child_is_host| {
            if (child_is_host and child.ppid == process.pid and samePath(child.exe, runner)) break true;
        } else false);
    }
    var services: std.ArrayList(process_scan.Process) = .empty;
    var sessions: std.ArrayList(process_scan.Process) = .empty;
    for (processes, is_service) |process, service| {
        if (process.pid == self_pid) continue;
        try (if (service) &services else &sessions).append(arena, process);
    }
    return .{ .services = services.items, .sessions = sessions.items };
}

fn hasChild(processes: []const process_scan.Process, pid: Pid, exe: []const u8) bool {
    for (processes) |process| {
        if (process.ppid == pid and samePath(process.exe, exe)) return true;
    }
    return false;
}

fn samePath(a: []const u8, b: []const u8) bool {
    return if (is_windows) std.ascii.eqlIgnoreCase(stripVerbatim(a), stripVerbatim(b)) else std.mem.eql(u8, a, b);
}

fn stripVerbatim(path: []const u8) []const u8 {
    return if (std.mem.startsWith(u8, path, "\\\\?\\")) path[4..] else path;
}

/// The release target id of the platform this executable was built for
/// (release/LAYOUT.md), used when the installed manifest cannot say.
pub fn hostTargetId() []const u8 {
    const arch = @tagName(builtin.cpu.arch);
    return switch (builtin.os.tag) {
        .macos => arch ++ "-macos",
        .windows => arch ++ "-windows-gnu",
        .linux => arch ++ "-linux-" ++ @tagName(builtin.abi),
        else => arch ++ "-" ++ @tagName(builtin.os.tag),
    };
}

// ── the run ──────────────────────────────────────────────────────────────────

pub const Log = struct {
    w: *std.Io.Writer,
    label: []const u8 = "update",
    full: bool = true,

    pub fn note(self: Log, comptime fmt: []const u8, args: anytype) void {
        self.w.print("{s}: ", .{self.label}) catch {};
        self.w.print(fmt ++ "\n", args) catch {};
        self.w.flush() catch {};
    }

    pub fn detail(self: Log, comptime fmt: []const u8, args: anytype) void {
        if (self.full) self.note(fmt, args);
    }
};

/// `arena` owns everything returned.
pub fn run(arena: std.mem.Allocator, io: std.Io, options: Options, out: *std.Io.Writer) !Outcome {
    const prefix = options.prefix;
    const measurement = install.measure(arena, io, prefix) catch |err| return switch (err) {
        error.NoInstallRecord => error.NotAnInstall,
        error.InvalidInstallRecord => error.InvalidInstallRecord,
        else => err,
    };
    if (measurement.record.invalid_update_source) return error.InvalidUpdateSource;
    const log: Log = .{ .w = out, .full = options.verbose };

    if (options.ignore_running and is_windows) return error.IgnoreRunningUnsupported;
    if (options.version) |v| if (!release_fetch.isStableVersion(v)) return error.InvalidVersion;

    // One update of a prefix at a time. The lock is the OS's, so a crashed
    // run releases it.
    const update_dir = try std.fs.path.join(arena, &.{ prefix, ".update" });
    try refuseLink(arena, update_dir);
    try std.Io.Dir.cwd().createDirPath(io, update_dir);
    const lock_path = try std.fs.path.join(arena, &.{ update_dir, "lock" });
    try refuseLink(arena, lock_path);
    var lock = std.Io.Dir.cwd().createFile(io, lock_path, .{
        .lock = .exclusive,
        .lock_nonblocking = true,
        .truncate = false,
    }) catch |err| return switch (err) {
        error.WouldBlock => error.UpdateInProgress,
        else => err,
    };
    defer lock.close(io);
    removeLeftovers(arena, io, prefix, update_dir);

    const self_pid: Pid = options.hooks.self_pid orelse @intCast(pprocess.currentPid());
    return runRelease(arena, io, options, measurement, update_dir, self_pid, log);
}

fn refuseLink(arena: std.mem.Allocator, path: []const u8) !void {
    const stat = platform.fs.statNoFollow(try arena.dupeZ(u8, path)) catch return;
    if (stat.kind == .symlink) return error.UpdateDirLinked;
}

/// Staging of runs that crashed, and (Windows) executables renamed aside by
/// earlier runs that have exited since.
const product_executable = @import("metacodes-base").util.product_executable;

fn removeOldExecutables(io: std.Io, bin: []const u8) void {
    var dir = std.Io.Dir.cwd().openDir(io, bin, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind == .file and product_executable.isOldExecutableName(entry.name))
            dir.deleteFile(io, entry.name) catch {};
    }
}

fn allDigits(slice: []const u8) bool {
    if (slice.len == 0) return false;
    for (slice) |ch| if (!std.ascii.isDigit(ch)) return false;
    return true;
}

fn isKernelOldLeftover(name: []const u8) bool {
    if (!std.mem.endsWith(u8, name, ".old")) return false;
    const without_old = name[0 .. name.len - ".old".len];
    const last_dot = std.mem.lastIndexOfScalar(u8, without_old, '.') orelse return false;
    const last_seg = without_old[last_dot + 1 ..];
    if (!allDigits(last_seg)) return false;
    const before_last = without_old[0..last_dot];
    return std.mem.startsWith(u8, before_last, "metacodes-");
}

fn removeLibexecOldLeftovers(arena: std.mem.Allocator, io: std.Io, prefix: []const u8) void {
    const cwd = std.Io.Dir.cwd();
    if (std.fs.path.join(arena, &.{ prefix, "libexec", "metacodes" })) |libexec| {
        if (cwd.openDir(io, libexec, .{ .iterate = true })) |opened| {
            var dir = opened;
            defer dir.close(io);
            var it = dir.iterate();
            while (it.next(io) catch null) |entry| {
                if (entry.kind == .file and isKernelOldLeftover(entry.name))
                    dir.deleteFile(io, entry.name) catch {};
            }
        } else |_| {}
    } else |_| {}
}

fn removeLeftovers(arena: std.mem.Allocator, io: std.Io, prefix: []const u8, update_dir: []const u8) void {
    const cwd = std.Io.Dir.cwd();
    if (cwd.openDir(io, update_dir, .{ .iterate = true })) |opened| {
        var dir = opened;
        defer dir.close(io);
        var it = dir.iterate();
        while (it.next(io) catch null) |entry| {
            if (entry.kind == .directory and std.mem.startsWith(u8, entry.name, "run-")) dir.deleteTree(io, entry.name) catch {};
        }
    } else |_| {}
    removeLibexecOldLeftovers(arena, io, prefix);
    if (!is_windows) return;
    if (std.fs.path.join(arena, &.{ prefix, "bin" })) |bin| removeOldExecutables(io, bin) else |_| {}
}

fn stagingDir(arena: std.mem.Allocator, io: std.Io, update_dir: []const u8) ![]const u8 {
    var raw: [8]u8 = undefined;
    if (!platform.rng.randomBytes(&raw)) return error.Unexpected;
    const hex = std.fmt.bytesToHex(raw, .lower);
    const dir = try std.fs.path.join(arena, &.{ update_dir, try std.fmt.allocPrint(arena, "run-{s}", .{&hex}) });
    try std.Io.Dir.cwd().createDirPath(io, dir);
    return dir;
}

fn runRelease(
    arena: std.mem.Allocator,
    io: std.Io,
    options: Options,
    measurement: install.Measurement,
    update_dir: []const u8,
    self_pid: Pid,
    log: Log,
) !Outcome {
    const prefix = options.prefix;
    const base = if (options.release_base) |raw| release_source.checkBase(raw) catch return error.InvalidReleaseBase else options.hooks.release_base;
    const installed = measurement.installedVersion();
    const channel = if (measurement.manifest) |manifest| manifest.release.channel else "";
    const from_development = measurement.record.update_source == .checkout or std.mem.eql(u8, channel, "pre");
    var outcome: Outcome = .{ .action = .up_to_date, .from = installed, .to = installed, .prefix = prefix, .origin = base };

    const fetcher = try release_fetch.Fetcher.init(arena, base, user_agent, options.hooks.curl);
    var report: release_fetch.Report = .{};
    errdefer |err| reportFetch(log, report, base, err);

    const latest: ?release_fetch.Located = if (options.version == null) blk: {
        log.detail("checking {s} for the latest release", .{base});
        break :blk try fetcher.latest(arena, base, &report);
    } else null;
    const target = options.version orelse latest.?.tag;
    const plan = planRelease(installed, measurement.intact(), target, options.version != null, options.allow_downgrade, from_development);
    outcome.action = plan.action;
    outcome.to = plan.tag;
    switch (plan.action) {
        .up_to_date => {
            if (log.full) log.note("metacodes {s} is up to date ({s})", .{ installed, base }) else log.note("metacodes {s} is up to date", .{installed});
            return outcome;
        },
        .newer_installed => {
            log.note("metacodes {s} is newer than the latest published release {s}; nothing to do", .{ installed, target });
            outcome.to = installed;
            return outcome;
        },
        .refused => {
            log.note("{s} is older than the installed {s}; pass --allow-downgrade to install it", .{ target, installed });
            return error.DowngradeRefused;
        },
        .repair => log.note("{s}; reinstalling metacodes {s}", .{ measurement.problem orelse "the install is not intact", plan.tag }),
        .upgrade, .downgrade => switch (measurement.record.update_source) {
            .checkout => |path| log.note("metacodes {s} (source build from {s}) → {s}", .{ installed, path, plan.tag }),
            .default_release, .mirror => if (from_development)
                log.note("metacodes {s} (development build) → {s}", .{ installed, plan.tag })
            else
                log.note("metacodes {s} → {s}", .{ installed, plan.tag }),
        },
    }
    const return_command = try returnCommand(arena, measurement, prefix);
    if (options.check) {
        if (from_development) log.note("a real run replaces the {s} with release {s}; to return to a dev build, run:\n  {s}", .{ sourceName(measurement), plan.tag, return_command });
        return checkedOnly(arena, io, prefix, self_pid, options.ignore_running, log, outcome);
    }
    var running = try checkSessions(arena, io, prefix, self_pid, options.ignore_running, log);

    // Download, verify and unpack everything before anything changes.
    const release_files = if (latest) |found| found.files else try fetcher.releaseFiles(arena, base, &report);
    const files = try fetcher.at(release_files.origin());
    const sums_url = try release_files.url(arena, plan.tag, try std.fmt.allocPrint(arena, "metacodes-{s}-SHA256SUMS", .{plan.tag}));
    const sums_bytes = try files.getSmall(arena, sums_url, release_fetch.max_sums_bytes, &report);
    const sums = release_fetch.parseSums(arena, sums_bytes) catch |err| return switch (err) {
        error.MalformedSums, error.DuplicateSum => error.MissingOnMirror,
        error.OutOfMemory => error.OutOfMemory,
    };
    const target_id = if (measurement.manifest) |manifest| (if (manifest.target.id.len > 0) manifest.target.id else hostTargetId()) else hostTargetId();
    const want_sdk = measurement.sdk != null and !options.no_sdk;
    const assets = try release_fetch.selectAssets(arena, sums, plan.tag, target_id, want_sdk);

    const staging = try stagingDir(arena, io, update_dir);
    defer std.Io.Dir.cwd().deleteTree(io, staging) catch {};
    const unit_root = try stageArchive(arena, &files, io, release_files, plan.tag, assets.cli, staging, "cli", try std.fmt.allocPrint(arena, "metacodes-{s}-{s}", .{ plan.tag, target_id }), &report, log);
    const unit_manifest = try verifyStagedUnit(arena, io, unit_root, plan.tag, target_id, log);
    const sdk_root: ?[]const u8 = if (assets.sdk) |sdk| blk: {
        const root = try stageArchive(arena, &files, io, release_files, plan.tag, sdk, staging, "sdk", null, &report, log);
        const sdk_manifest = install.readSdkManifest(arena, io, root) catch return error.StagedUnitMismatch;
        if (try install.firstMismatch(arena, io, root, sdk_manifest.files)) |path| {
            log.note("the SDK archive's {s} does not match its manifest", .{path});
            return error.StagedUnitMismatch;
        }
        break :blk root;
    } else null;

    const exe_name = if (is_windows) "metacodes.exe" else "metacodes";
    const unit_exe = try std.fs.path.join(arena, &.{ unit_root, "bin", exe_name });
    const help = try commandHelp(arena, unit_exe, &.{ "install", "--help" });
    const unit_knows_alias = std.mem.indexOf(u8, help, "--no-alias") != null;
    const drops_sdk = assets.sdk_missing and std.mem.indexOf(u8, help, "--no-sdk") != null;
    if (assets.sdk_missing) log.detail("release {s} carries no AgentCore SDK for {s}; {s}", .{
        plan.tag,
        target_id,
        if (drops_sdk) "the installed SDK is removed unless something still uses it" else "the installed SDK stays",
    });
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{ unit_exe, "install", "--prefix", prefix, "--upgrade" });
    if (sdk_root) |root| try argv.appendSlice(arena, &.{ "--sdk", root });
    if (drops_sdk) try argv.append(arena, "--no-sdk");
    if (install.isOlder(plan.tag, first_unrecorded_base_release) and std.mem.indexOf(u8, help, "--release-base") != null)
        try argv.appendSlice(arena, &.{ "--release-base", release_source.cloudbase_release_base });
    const older_than_installed = install.isOlder(plan.tag, installed);
    if (older_than_installed and std.mem.indexOf(u8, help, "--allow-downgrade") != null) try argv.append(arena, "--allow-downgrade");
    if (options.verbose and std.mem.indexOf(u8, help, "--verbose") != null) try argv.append(arena, "--verbose");
    if (options.skip_lean and std.mem.indexOf(u8, help, "--skip-lean") != null) try argv.append(arena, "--skip-lean");
    if (older_than_installed and std.mem.indexOf(u8, try commandHelp(arena, unit_exe, &.{"--help"}), "  update") == null) {
        log.note("metacodes {s} has no `update`; coming back needs scripts/install.sh", .{plan.tag});
    }

    outcome.stopped_services = try stopServices(arena, io, prefix, self_pid, options.hooks.stop_wait_ms, log, next_session_note);
    // A session that started while the service stopped.
    running = try checkSessions(arena, io, prefix, self_pid, options.ignore_running, log);
    outcome.running_sessions = running;

    try delegate(arena, io, prefix, argv.items, log);
    if (!unit_knows_alias) {
        var home_buf: [std.fs.max_path_bytes]u8 = undefined;
        metacode_alias.cleanupOnDowngrade(arena, io, .{
            .prefix = prefix,
            .executable = try std.fs.path.join(arena, &.{ prefix, "bin", exe_name }),
            .launcher = envValue(options.environ, platform.paths.launcher_env_name),
            .home = homeValueFor(is_windows, options.environ, &home_buf),
            .metacode_data_dir = envValue(options.environ, "METACODE_DATA_DIR"),
            .log_prefix = "update",
        }, log.w);
    }
    if (plan.action == .downgrade or older_than_installed) {
        if (try install.removePrefixLeanForDowngrade(arena, io, prefix, unit_manifest, log.w)) {
            log.detail("removed leftover Lean component files from {s} after downgrading to {s}", .{ try std.fs.path.join(arena, &.{ prefix, "libexec", "metacodes" }), plan.tag });
        }
    }
    install.removeLegacyTui(arena, io, prefix, unit_manifest, log.w);
    outcome.sdk = sdk_root != null;
    try repinTinyKg(arena, io, options, measurement.manifest, unit_manifest, log, &outcome);
    if (log.full) {
        log.note("metacodes {s} is installed at {s}; changes: {s}", .{ plan.tag, prefix, try std.fs.path.join(arena, &.{ prefix, "share", "doc", try std.fmt.allocPrint(arena, "CHANGELOG-{s}.md", .{plan.tag}) }) });
    } else {
        const command = options.command orelse try std.fs.path.join(arena, &.{ prefix, "bin", if (is_windows) "metacodes.exe" else "metacodes" });
        log.w.print("metacodes {s} is updated.\n  run: {s}\n", .{ plan.tag, command }) catch {};
        log.w.flush() catch {};
    }
    if (from_development) log.note("replaced the {s} with release {s}; to return to a dev build, run:\n  {s}", .{ sourceName(measurement), plan.tag, return_command });
    if (running.len > 0) log.note("{d} session(s) still run the previous version; restart them", .{running.len});
    return outcome;
}

fn sourceName(measurement: install.Measurement) []const u8 {
    return switch (measurement.record.update_source) {
        .checkout => "source build",
        .default_release, .mirror => "development build",
    };
}

fn returnCommand(arena: std.mem.Allocator, measurement: install.Measurement, prefix: []const u8) ![]const u8 {
    return switch (measurement.record.update_source) {
        .checkout => |path| std.fmt.allocPrint(arena, "sh {s}/scripts/install.sh --dev --prefix {s}", .{ path, prefix }),
        .default_release, .mirror => std.fmt.allocPrint(arena, "scripts/install.sh --dev --prefix {s}", .{prefix}),
    };
}

pub const blocksMigration = migrationBlocker(struct {
    fn none() void {}
}.none);

pub fn migrationBlocker(comptime after_stop: fn () void) fn (std.mem.Allocator, std.Io, []const u8, *std.Io.Writer, bool) bool {
    return struct {
        fn blocks(arena: std.mem.Allocator, io: std.Io, prefix: []const u8, out: *std.Io.Writer, verbose: bool) bool {
            const processes = process_scan.listUnder(arena, io, prefix) catch return true;
            const self_pid: Pid = @intCast(pprocess.currentPid());
            const classes = classify(arena, processes, prefix, self_pid) catch return true;
            if (classes.sessions.len > 0) return true;
            if (classes.services.len == 0) return false;
            _ = stopServices(arena, io, prefix, self_pid, 10_000, .{ .w = out, .label = "install", .full = verbose }, "") catch return true;
            after_stop();
            const after = process_scan.listUnder(arena, io, prefix) catch return true;
            const again = classify(arena, after, prefix, self_pid) catch return true;
            return again.sessions.len > 0;
        }
    }.blocks;
}

pub fn commandName(arena: std.mem.Allocator, io: std.Io, exe: []const u8) ?[]const u8 {
    const launcher = platform.paths.launcherEnv() orelse return null;
    const body = std.Io.Dir.cwd().readFileAlloc(io, launcher, arena, .limited(64 << 10)) catch return null;
    const target = (install.launcherTarget(arena, body) catch return null) orelse return null;
    if (!samePath(target, exe)) return null;
    return install.commandOf(launcher);
}

pub const user_agent = "metacodes-update/" ++ @import("metacodes-base").version.semver;

fn reportFetch(log: Log, report: release_fetch.Report, base: []const u8, err: anyerror) void {
    switch (err) {
        error.MissingOnMirror => log.note("{s} answered {s} with a page or unreadable text, not the file: the release base does not have it", .{ base, report.url }),
        error.NoLatestTag => log.note("{s} names no latest release: {s}/latest does not redirect to a release tag", .{ base, base }),
        error.MalformedLatestManifest => log.note("{s}/latest.txt is not a release manifest this update can read", .{base}),
        else => {},
    }
    if (report.url.len == 0 or report.curl_exit == 0) return;
    log.note("curl exited {d} for {s} (its message is above)", .{ report.curl_exit, report.url });
}

/// Download one asset into `<staging>/<sub>.<ext>`, check it, unpack it into
/// `<staging>/<sub>/`, and return the unpacked root.
fn stageArchive(
    arena: std.mem.Allocator,
    fetcher: *const release_fetch.Fetcher,
    io: std.Io,
    files: release_fetch.Files,
    tag: []const u8,
    asset: release_fetch.Asset,
    staging: []const u8,
    sub: []const u8,
    expected_root: ?[]const u8,
    report: *release_fetch.Report,
    log: Log,
) ![]const u8 {
    const format = unit_archive.Format.of(asset.name) orelse return error.StagedUnitMismatch;
    const archive = try std.fs.path.join(arena, &.{ staging, asset.name });
    const url = try files.url(arena, tag, asset.name);
    log.detail("downloading {s}", .{asset.name});
    const bytes = try fetcher.download(arena, io, url, archive, release_fetch.max_archive_bytes, asset.sha256, report);
    log.detail("{s}: {d} bytes, SHA-256 matches the release", .{ asset.name, bytes });
    const dest = try std.fs.path.join(arena, &.{ staging, sub });
    try std.Io.Dir.cwd().createDirPath(io, dest);
    var archive_report: unit_archive.Report = .{};
    const root = unit_archive.extract(arena, io, archive, format, dest, expected_root, .{}, &archive_report) catch |err| {
        log.note("{s} cannot be unpacked: {s}{s}{s}", .{ asset.name, @errorName(err), if (archive_report.member != null) " at " else "", archive_report.member orelse "" });
        return err;
    };
    return std.fs.path.join(arena, &.{ dest, root });
}

/// The staged unit is the release asked for, for this install's target, and
/// every file it lists is the one its manifest names.
fn verifyStagedUnit(arena: std.mem.Allocator, io: std.Io, unit_root: []const u8, tag: []const u8, target_id: []const u8, log: Log) !install.UnitManifest {
    const manifest = install.readUnitManifest(arena, io, unit_root) catch {
        log.note("the archive holds no metacodes-cli schema 2 manifest", .{});
        return error.StagedUnitMismatch;
    };
    if (!std.mem.eql(u8, manifest.release.version, tag) or !std.mem.eql(u8, manifest.release.channel, "stable") or !std.mem.eql(u8, manifest.target.id, target_id)) {
        log.note("the archive holds metacodes {s} ({s}, {s}), not {s} (stable, {s})", .{ manifest.release.version, manifest.release.channel, manifest.target.id, tag, target_id });
        return error.StagedUnitMismatch;
    }
    if (try install.firstMismatch(arena, io, unit_root, manifest.files)) |path| {
        log.note("the archive's {s} does not match its manifest", .{path});
        return error.StagedUnitMismatch;
    }
    return manifest;
}

/// A staged executable's help text (`install --help`, `--help`): which
/// options and commands it knows. Empty when it cannot say.
fn commandHelp(arena: std.mem.Allocator, exe: []const u8, args: []const []const u8) ![]const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(arena, exe);
    try argv.appendSlice(arena, args);
    const captured = pprocess.capture(try zArgv(arena, argv.items), arena, .{ .timeout_ms = 60_000, .inherit_env = true }) catch return "";
    return captured.stdout;
}

/// Refuse while sessions run from the prefix, unless `ignore`; returns the
/// sessions that were ignored.
fn checkSessions(arena: std.mem.Allocator, io: std.Io, prefix: []const u8, self_pid: Pid, ignore: bool, log: Log) ![]const Pid {
    const processes = process_scan.listUnder(arena, io, prefix) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => return error.ProcessScanFailed,
    };
    const classes = try classify(arena, processes, prefix, self_pid);
    if (classes.sessions.len == 0) return &.{};
    var pids: std.ArrayList(Pid) = .empty;
    for (classes.sessions) |session| try pids.append(arena, session.pid);
    if (ignore) {
        log.note("{d} process(es) run from {s}; going ahead (--ignore-running)", .{ classes.sessions.len, prefix });
        return pids.items;
    }
    log.note("these processes run from {s}:", .{prefix});
    for (classes.sessions) |session| log.note("  pid {d}  {s}", .{ session.pid, session.exe });
    log.note("exit them first{s}", .{if (is_windows) "" else ", or pass --ignore-running (they keep running the previous version, and their Lean checks fail closed until they restart; they never reinstall the previous version's Lean component)"});
    return error.SessionsRunning;
}

fn checkedOnly(arena: std.mem.Allocator, io: std.Io, prefix: []const u8, self_pid: Pid, ignore: bool, log: Log, plan: Outcome) !Outcome {
    var outcome = plan;
    outcome.checked_only = true;
    const processes = process_scan.listUnder(arena, io, prefix) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => {
            try appendNote(arena, &outcome, try std.fmt.allocPrint(arena, "the processes that run from {s} could not be listed; a real run stops with ProcessScanFailed", .{prefix}));
            log.note("{s}", .{outcome.notes[outcome.notes.len - 1]});
            return outcome;
        },
    };
    const classes = try classify(arena, processes, prefix, self_pid);
    outcome.sessions = try pidsOf(arena, classes.sessions);
    outcome.services = try pidsOf(arena, try serviceRoots(arena, classes.services));
    if (classes.sessions.len > 0) {
        log.note("these processes run from {s}:", .{prefix});
        for (classes.sessions) |session| log.note("  pid {d}  {s}", .{ session.pid, session.exe });
        if (ignore)
            log.note("a real run goes ahead and leaves them running (--ignore-running)", .{})
        else
            log.note("the update would be refused until they exit{s}", .{if (is_windows) "" else ", or with --ignore-running"});
    }
    if (outcome.services.len > 0) log.note("a real run stops this install's TinyKG service (pid {any})", .{outcome.services});
    if ((outcome.action == .downgrade or install.isOlder(outcome.to, outcome.from)) and install.hasPrefixLeanFiles(arena, io, prefix)) {
        const libexec = try std.fs.path.join(arena, &.{ prefix, "libexec", "metacodes" });
        const note = try std.fmt.allocPrint(arena, "a real downgrade removes Lean component files in {s} unless {s} pins the same Lean kernel", .{ libexec, outcome.to });
        try appendNote(arena, &outcome, note);
        log.note("{s}", .{note});
    }
    return outcome;
}

fn pidsOf(arena: std.mem.Allocator, processes: []const process_scan.Process) ![]const Pid {
    const pids = try arena.alloc(Pid, processes.len);
    for (processes, pids) |process, *pid| pid.* = process.pid;
    return pids;
}

fn serviceRoots(arena: std.mem.Allocator, services: []const process_scan.Process) ![]const process_scan.Process {
    var roots: std.ArrayList(process_scan.Process) = .empty;
    for (services) |service| {
        const has_parent_in_list = for (services) |other| {
            if (other.pid == service.ppid) break true;
        } else false;
        if (!has_parent_in_list) try roots.append(arena, service);
    }
    return roots.items;
}

const next_session_note = "; the next session starts the new one";

/// Stop this install's TinyKG service and wait for both of its processes.
pub fn stopServices(arena: std.mem.Allocator, io: std.Io, prefix: []const u8, self_pid: Pid, wait_ms: u64, log: Log, comptime then: []const u8) ![]const Pid {
    const processes = process_scan.listUnder(arena, io, prefix) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => return error.ProcessScanFailed,
    };
    const classes = try classify(arena, processes, prefix, self_pid);
    if (classes.services.len == 0) return &.{};
    var stopped: std.ArrayList(Pid) = .empty;
    // The supervisor (a parent) is asked first; its tinykgd follows. An
    // orphaned tinykgd is asked directly.
    for (try serviceRoots(arena, classes.services)) |service| {
        // The pid must still be the same program: never signal a reused pid.
        const now = process_scan.exePath(arena, io, service.pid) orelse continue;
        if (!samePath(now, service.exe)) continue;
        process_scan.terminate(service.pid) catch {
            log.note("could not stop the TinyKG service (pid {d})", .{service.pid});
            return error.ServiceDidNotStop;
        };
        try stopped.append(arena, service.pid);
    }
    log.detail("stopping this install's TinyKG service (pid {any})" ++ then, .{stopped.items});
    const deadline = time.nowMs() + @as(i64, @intCast(wait_ms));
    for (classes.services) |service| {
        while (process_scan.alive(service.pid)) {
            if (time.nowMs() > deadline) {
                log.note("the TinyKG service process {d} did not exit within {d} s", .{ service.pid, wait_ms / 1000 });
                return error.ServiceDidNotStop;
            }
            time.sleepMs(50);
        }
    }
    return stopped.items;
}

/// Run an installer: with the console inherited under --verbose, else with its
/// output captured: its warnings and recovery line are shown, the rest only
/// when it fails. On
/// Windows the running executable is renamed aside first, and back if the
/// installer failed before replacing it.
fn delegate(arena: std.mem.Allocator, io: std.Io, prefix: []const u8, argv: []const []const u8, log: Log) !void {
    var aside: ?[]const u8 = null;
    const exe = try std.fs.path.join(arena, &.{ prefix, "bin", if (is_windows) "metacodes.exe" else "metacodes" });
    if (is_windows) {
        const renamed = try std.fmt.allocPrint(arena, "{s}.{d}.old", .{ exe, pprocess.currentPid() });
        renameZ(arena, exe, renamed) catch |err| {
            log.note("cannot move the running {s} aside: {s}", .{ exe, @errorName(err) });
            return error.InstallFailed;
        };
        aside = renamed;
    }
    const argv_z = try zArgv(arena, argv);
    const code = runInstaller(arena, argv_z, log) catch |err| blk: {
        log.note("cannot run {s}: {s}", .{ argv[0], @errorName(err) });
        break :blk -1;
    };
    if (code == 0) return;
    if (aside) |renamed| {
        if (std.Io.Dir.cwd().access(io, exe, .{})) |_| {} else |_| {
            renameZ(arena, renamed, exe) catch {};
        }
    }
    log.note("the installer exited with {d}; rerun `metacodes update` to finish", .{code});
    return error.InstallFailed;
}

fn runInstaller(arena: std.mem.Allocator, argv: []const ?[*:0]const u8, log: Log) !i32 {
    if (log.full) return pprocess.runInherit(argv, true);
    const captured = try pprocess.capture(argv, arena, .{ .timeout_ms = 900_000, .inherit_env = true });
    if (captured.exit_code != 0) {
        log.w.writeAll(captured.stdout) catch {};
        log.w.writeAll(captured.stderr) catch {};
    } else {
        writeInstallerNotices(log.w, captured.stdout);
        writeInstallerNotices(log.w, captured.stderr);
    }
    return captured.exit_code;
}

fn writeInstallerNotices(w: *std.Io.Writer, text: []const u8) void {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (!std.mem.startsWith(u8, line, "warning: ") and !state_recovery.isReportLine(line)) continue;
        w.writeAll(line) catch return;
        w.writeByte('\n') catch return;
    }
    w.flush() catch {};
}

fn renameZ(arena: std.mem.Allocator, from: []const u8, to: []const u8) !void {
    const from_z = try arena.dupeZ(u8, from);
    const to_z = try arena.dupeZ(u8, to);
    if (platform.fs.renameReplace(from_z.ptr, to_z.ptr) != 0) return error.RenameFailed;
}

/// doc/UPDATE_DESIGN.md §6.3: when the TinyKG binaries change, the new
/// executable rewrites the service pin (`kg install` keeps the key).
fn repinTinyKg(arena: std.mem.Allocator, io: std.Io, options: Options, old: ?install.UnitManifest, new: install.UnitManifest, log: Log, outcome: *Outcome) !void {
    if (old) |previous| if (!tinyKgChanged(previous, new)) return;
    for ([_][]const u8{ "METACODES_KG_CONFIG", "METACODES_KG_URL", "METACODES_KG_API_KEY", "METACODES_KG_EXPECTED_BUILD_ID" }) |name| {
        if (envSet(options.environ, name)) {
            try appendNote(arena, outcome, try std.fmt.allocPrint(arena, "the TinyKG binaries changed but {s} is set; repin that service yourself (`metacodes kg install`)", .{name}));
            log.note("{s}", .{outcome.notes[outcome.notes.len - 1]});
            return;
        }
    }
    const exe = try std.fs.path.join(arena, &.{ options.prefix, "bin", if (is_windows) "metacodes.exe" else "metacodes" });
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    var home_buf: [std.fs.max_path_bytes]u8 = undefined;
    const resolved = state_root.resolveFrom(.{
        .flag = options.state_dir,
        .env = envValue(options.environ, state_root.env_variable),
        .exe_path = exe,
        .home = homeValueFor(is_windows, options.environ, &home_buf),
    }, &root_buf) catch return;
    const daemon_config = try std.fmt.allocPrint(arena, "{s}/kg/daemon.json", .{resolved.path});
    std.Io.Dir.cwd().access(io, daemon_config, .{}) catch return; // never provisioned
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(arena, exe);
    if (options.state_dir) |dir| try argv.appendSlice(arena, &.{ "--state-dir", dir });
    try argv.appendSlice(arena, &.{ "kg", "install" });
    log.detail("the TinyKG binaries changed; repinning the TinyKG service ({s})", .{daemon_config});
    const argv_z = try zArgv(arena, argv.items);
    if (options.verbose) {
        const code = pprocess.runInherit(argv_z, true) catch -1;
        if (code != 0) try repinFailed(arena, outcome, log);
        return;
    }
    const captured = pprocess.capture(argv_z, arena, .{ .timeout_ms = 120_000, .inherit_env = true }) catch |err| {
        log.note("cannot run {s} kg install: {s}", .{ exe, @errorName(err) });
        return repinFailed(arena, outcome, log);
    };
    if (captured.exit_code == 0) return;
    log.w.writeAll(captured.stdout) catch {};
    log.w.writeAll(captured.stderr) catch {};
    try repinFailed(arena, outcome, log);
}

fn repinFailed(arena: std.mem.Allocator, outcome: *Outcome, log: Log) !void {
    try appendNote(arena, outcome, "repinning the TinyKG service failed; run `metacodes kg install` before the next session");
    log.note("{s}", .{outcome.notes[outcome.notes.len - 1]});
}

fn tinyKgChanged(old: install.UnitManifest, new: install.UnitManifest) bool {
    for ([_][]const u8{ "vendor/tinykg/tinykg", "vendor/tinykg/tinykgd", "vendor/tinykg/tinykg.exe", "vendor/tinykg/tinykgd.exe" }) |path| {
        const a = digestOf(old, path);
        const b = digestOf(new, path);
        if (a == null and b == null) continue;
        if (a == null or b == null or !std.mem.eql(u8, a.?, b.?)) return true;
    }
    return false;
}

fn digestOf(manifest: install.UnitManifest, path: []const u8) ?[]const u8 {
    for (manifest.files) |file| if (std.mem.eql(u8, file.path, path)) return file.sha256;
    return null;
}

fn appendNote(arena: std.mem.Allocator, outcome: *Outcome, note: []const u8) !void {
    var notes: std.ArrayList([]const u8) = .empty;
    try notes.appendSlice(arena, outcome.notes);
    try notes.append(arena, note);
    outcome.notes = notes.items;
}

fn envValue(environ: ?*const std.process.Environ.Map, name: []const u8) ?[]const u8 {
    const map = environ orelse return null;
    const value = map.get(name) orelse return null;
    return if (value.len == 0) null else value;
}

fn homeValueFor(comptime windows: bool, environ: ?*const std.process.Environ.Map, out: []u8) ?[]const u8 {
    if (!windows) return envValue(environ, "HOME");
    return @import("platform").paths.windowsHomeFrom(envValue(environ, "HOME"), envValue(environ, "USERPROFILE"), envValue(environ, "HOMEDRIVE"), envValue(environ, "HOMEPATH"), out);
}

fn envSet(environ: ?*const std.process.Environ.Map, name: []const u8) bool {
    return envValue(environ, name) != null;
}

fn zArgv(arena: std.mem.Allocator, argv: []const []const u8) ![]const ?[*:0]const u8 {
    const out = try arena.alloc(?[*:0]const u8, argv.len + 1);
    for (argv, 0..) |arg, i| out[i] = (try arena.dupeZ(u8, arg)).ptr;
    out[argv.len] = null;
    return out;
}

// ── tests ────────────────────────────────────────────────────────────────────

const testing = std.testing;

test "update planRelease: up to date, repair, upgrade, newer installed, downgrade" {
    const t = struct {
        fn plan(installed: []const u8, intact: bool, target: []const u8, explicit: bool, allow: bool) ReleasePlan {
            return planRelease(installed, intact, target, explicit, allow, false);
        }
    };
    try testing.expectEqual(Action.up_to_date, t.plan("0.8.0", true, "0.8.0", false, false).action);
    try testing.expectEqual(Action.repair, t.plan("0.8.0", false, "0.8.0", false, false).action);
    try testing.expectEqual(Action.upgrade, t.plan("0.8.0", true, "0.9.0", false, false).action);
    try testing.expectEqual(Action.upgrade, t.plan("0.8.0", false, "0.10.0", false, false).action);
    // GitHub's Latest label behind the install.
    const behind = t.plan("0.9.1", true, "0.9.0", false, false);
    try testing.expectEqual(Action.newer_installed, behind.action);
    // A half-finished upgrade is completed, not undone by an older latest.
    const half = t.plan("0.9.1", false, "0.9.0", false, false);
    try testing.expectEqual(Action.repair, half.action);
    try testing.expectEqualStrings("0.9.1", half.tag);
    // An explicit older version needs --allow-downgrade.
    try testing.expectEqual(Action.refused, t.plan("0.9.1", true, "0.8.0", true, false).action);
    try testing.expectEqual(Action.downgrade, t.plan("0.9.1", true, "0.8.0", true, true).action);
    try testing.expectEqual(Action.up_to_date, t.plan("0.9.1", true, "0.9.1", true, false).action);
    // A pre-release install moves to its release.
    try testing.expectEqual(Action.upgrade, t.plan("0.9.0-dev+abc", true, "0.9.0", false, false).action);
    // An unreadable record never blocks the latest.
    try testing.expectEqual(Action.upgrade, t.plan("garbage", false, "0.9.0", false, false).action);
}

test "update planRelease: a development install moves to the release whatever its number, and never reports itself up to date" {
    try testing.expectEqual(Action.upgrade, planRelease("0.9.1-dev+abc", true, "0.9.0", false, false, true).action);
    try testing.expectEqualStrings("0.9.0", planRelease("0.9.1-dev+abc", true, "0.9.0", false, false, true).tag);
    try testing.expectEqual(Action.upgrade, planRelease("0.9.0", true, "0.9.0", false, false, true).action);
    try testing.expectEqual(Action.upgrade, planRelease("0.9.1-dev+abc", true, "0.8.0", true, false, true).action);
}

test "update classify: the service is tinykgd, the process that hosts it and on Windows the kgd waiting on that host; an ancestor REPL stays a session" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const sep = std.fs.path.sep_str;
    const ext = if (is_windows) ".exe" else "";
    const prefix = if (is_windows) "C:\\mc" else "/opt/mc";
    const cli = prefix ++ sep ++ "bin" ++ sep ++ "metacodes" ++ ext;
    const daemon = prefix ++ sep ++ "vendor" ++ sep ++ "tinykg" ++ sep ++ "tinykgd" ++ ext;
    const kernel = prefix ++ sep ++ "libexec" ++ sep ++ "metacodes" ++ sep ++ "metacodes-lean-kernel" ++ ext;
    const runner = prefix ++ sep ++ "bin" ++ sep ++ @import("build_info").runner_executable;
    const processes = [_]process_scan.Process{
        .{ .pid = 10, .ppid = 1, .exe = cli }, // kgd
        .{ .pid = 11, .ppid = 10, .exe = daemon }, // its tinykgd
        .{ .pid = 20, .ppid = 5, .exe = cli }, // a REPL
        .{ .pid = 21, .ppid = 20, .exe = kernel }, // its kernel
        .{ .pid = 30, .ppid = 5, .exe = cli }, // this update
        .{ .pid = 40, .ppid = 1, .exe = daemon }, // an orphaned tinykgd
        .{ .pid = 50, .ppid = 1, .exe = runner }, // kgd that metacodes handed to the runner by exec
        .{ .pid = 51, .ppid = 50, .exe = daemon },
        .{ .pid = 60, .ppid = 1, .exe = cli }, // kgd whose runner runs as metacodes' child
        .{ .pid = 61, .ppid = 60, .exe = runner },
        .{ .pid = 62, .ppid = 61, .exe = daemon },
        .{ .pid = 70, .ppid = 5, .exe = runner }, // a print-mode run
        .{ .pid = 100, .ppid = 5, .exe = cli }, // a REPL whose TinyKG autostart started the kgd below
        .{ .pid = 200, .ppid = 100, .exe = if (is_windows) cli else runner },
        .{ .pid = 300, .ppid = 200, .exe = if (is_windows) runner else daemon },
    } ++ (if (is_windows) [_]process_scan.Process{.{ .pid = 400, .ppid = 300, .exe = daemon }} else [_]process_scan.Process{});
    const classes = try classify(arena, &processes, prefix, 30);
    var service_pids: [16]Pid = undefined;
    for (classes.services, 0..) |s, i| service_pids[i] = s.pid;
    const services: []const Pid = if (is_windows) &.{ 10, 11, 40, 50, 51, 60, 61, 62, 200, 300, 400 } else &.{ 10, 11, 40, 50, 51, 61, 62, 200, 300 };
    try testing.expectEqualSlices(Pid, services, service_pids[0..classes.services.len]);
    var session_pids: [16]Pid = undefined;
    for (classes.sessions, 0..) |s, i| session_pids[i] = s.pid;
    const sessions: []const Pid = if (is_windows) &.{ 20, 21, 70, 100 } else &.{ 20, 21, 60, 70, 100 };
    try testing.expectEqualSlices(Pid, sessions, session_pids[0..classes.sessions.len]);
}

test "update repin: the home is the shared Windows home rule, and HOME alone elsewhere" {
    var map = std.process.Environ.Map.init(std.testing.allocator);
    defer map.deinit();
    var out: [std.fs.max_path_bytes]u8 = undefined;
    try map.put("USERPROFILE", "C:\\profile\\u");
    try std.testing.expectEqualStrings("C:\\profile\\u", homeValueFor(true, &map, &out).?);
    try std.testing.expect(homeValueFor(false, &map, &out) == null);
    try map.put("HOME", "/c/home/h");
    try std.testing.expectEqualStrings("C:\\home\\h", homeValueFor(true, &map, &out).?);
    try std.testing.expectEqualStrings("/c/home/h", homeValueFor(false, &map, &out).?);
}

test "update hostTargetId" {
    const id = hostTargetId();
    try testing.expect(std.mem.indexOf(u8, id, @tagName(builtin.cpu.arch)) != null);
}

test "update: with no --release-base, every install reads CloudBase" {
    try testing.expectEqualStrings(release_source.cloudbase_release_base, (Hooks{}).release_base);
}

test "update removeLibexecOldLeftovers deletes only metacodes pid-suffixed .old files" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const prefix = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    try tmp.dir.createDirPath(testing.io, "libexec/metacodes");
    const removed = [_][]const u8{
        "libexec/metacodes/metacodes-formal-kernel.exe.1234.old",
        "libexec/metacodes/metacodes-project-kernel.exe.1234.1.old",
        "libexec/metacodes/metacodes-lean-kernel.exe.99.old",
    };
    const kept = [_][]const u8{
        "libexec/metacodes/custom.old",
        "libexec/metacodes/metacodes-lean-kernel.exe.old",
        "libexec/metacodes/metacodes-lean-kernel.exe.abc.old",
        "libexec/metacodes/metacodes-lean-kernel.exe",
    };
    for (removed) |rel| try tmp.dir.writeFile(testing.io, .{ .sub_path = rel, .data = "old" });
    for (kept) |rel| try tmp.dir.writeFile(testing.io, .{ .sub_path = rel, .data = "keep" });
    removeLibexecOldLeftovers(a, testing.io, prefix);
    for (removed) |rel| try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, rel, .{}));
    for (kept) |rel| try tmp.dir.access(testing.io, rel, .{});
}

test "update writeInstallerNotices forwards only warning lines and the recovery line" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    writeInstallerNotices(&out.writer, "installed metacodes\nwarning: lean kernel unavailable\r\nordinary line\nwarning: second\n");
    try testing.expectEqualStrings("warning: lean kernel unavailable\nwarning: second\n", out.written());

    var recovery: std.Io.Writer.Allocating = .init(testing.allocator);
    defer recovery.deinit();
    writeInstallerNotices(&recovery.writer, "recovered settings from /p/state (left in place)\n  recovered config.json\nmoved nothing\ncould not recover your sign-in, settings and sessions from /p/state: /p/state (AccessDenied); it is tried again next time\nthe earlier sign-in and keys stay in /p/state (auth.json): sign in again, or copy them into /h/.metacodes if you need them\n");
    try testing.expectEqualStrings("recovered settings from /p/state (left in place)\ncould not recover your sign-in, settings and sessions from /p/state: /p/state (AccessDenied); it is tried again next time\nthe earlier sign-in and keys stay in /p/state (auth.json): sign in again, or copy them into /h/.metacodes if you need them\n", recovery.written());
}

test "update removeOldExecutables removes renamed product executables only" {
    const old_runner = product_executable.names[1] ++ ".exe.22.old";
    const live_runner = product_executable.names[1] ++ ".exe";
    try testing.expect(product_executable.isOldExecutableName("metacodes.exe.123.old"));
    try testing.expect(product_executable.isOldExecutableName(old_runner));
    try testing.expect(product_executable.isOldExecutableName("metacodes-tui.exe.44.old"));
    try testing.expect(!product_executable.isOldExecutableName("metacodes.exe"));
    try testing.expect(!product_executable.isOldExecutableName(live_runner));
    try testing.expect(!product_executable.isOldExecutableName("metacodes-tui.exe"));
    try testing.expect(!product_executable.isOldExecutableName("other.exe.789.old"));

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "bin");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "bin/metacodes.exe.11.old", .data = "old" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "bin/" ++ old_runner, .data = "old" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "bin/metacodes-tui.exe.44.1.old", .data = "old" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "bin/keep.exe.33.old", .data = "keep" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "bin/metacodes.exe", .data = "live" });
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(testing.io, &buf);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const bin = try std.fs.path.join(arena_state.allocator(), &.{ buf[0..len], "bin" });

    removeOldExecutables(testing.io, bin);

    try testing.expectError(error.FileNotFound, tmp.dir.statFile(testing.io, "bin/metacodes.exe.11.old", .{}));
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(testing.io, "bin/" ++ old_runner, .{}));
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(testing.io, "bin/metacodes-tui.exe.44.1.old", .{}));
    _ = try tmp.dir.statFile(testing.io, "bin/keep.exe.33.old", .{});
    _ = try tmp.dir.statFile(testing.io, "bin/metacodes.exe", .{});
}
