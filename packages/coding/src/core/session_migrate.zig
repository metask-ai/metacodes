const std = @import("std");
const builtin = @import("builtin");
const pfs = @import("platform").fs;
const pdir = @import("platform").dir;
const platform_process = @import("platform").process;
const util_fs = @import("metacodes-base").util.fs;
const util_time = @import("metacodes-base").util.time;
const log = @import("metacodes-base").util.log;
const sync = @import("platform").sync;
const SessionId = @import("metacodes-kernel").session_id.SessionId;
const goal_mod = @import("metacodes-guard").core.goal;
const transcript = @import("transcript.zig");
const session_lock = @import("session_lock.zig");
const file_lock = @import("metacodes-base").util.file_lock;
const session_handoff = @import("session_handoff.zig");
const session_copy = @import("session_copy.zig");

const is_windows = builtin.os.tag == .windows;

pub const MIGRATION_LOCK_NAME = ".migration.lock";
const MIGRATION_PROBE_NAME = ".migration-probe";
pub const STATE_FILE_NAME = ".migration-state";
pub const STAGING_PREFIX = ".migrating-";
const STATE_SCHEMA = "metacodes-session-migration-v1";
const PROGRESS_BYTES_STEP: u64 = 4 * 1024 * 1024;
pub const PROGRESS_LABEL = "Moving saved sessions\u{2026}";
pub const WINDOWS_RENAME_MAX_ATTEMPTS: usize = 8;
pub const WINDOWS_RENAME_RETRY_MS: u64 = 25;
const MAX_WALK_DEPTH: u32 = 16;
const MAX_STATE_LEGACY_ROOTS: usize = 16;
const SHA256_HEX_LEN: usize = 64;

var staging_seq: std.atomic.Value(u64) = .init(0);

pub const SessionCwdMapping = struct {
    session_id: []const u8,
    cwd: []const u8,
};

pub const ProgressUpdate = struct {
    done: usize,
    total: usize,
    bytes: u64,
};

pub const Progress = struct {
    context: *anyopaque,
    report: *const fn (context: *anyopaque, update: ProgressUpdate) void,
};

const ProgressTracker = struct {
    progress: Progress,
    done: usize = 0,
    total: usize = 0,
    bytes: u64 = 0,
    reported_bytes: u64 = 0,

    fn atSession(self: *ProgressTracker, done: usize) void {
        self.done = done;
        self.emit();
    }

    fn addBytes(self: *ProgressTracker, count: u64) void {
        self.bytes += count;
        if (self.bytes - self.reported_bytes >= PROGRESS_BYTES_STEP) self.emit();
    }

    fn emit(self: *ProgressTracker) void {
        self.reported_bytes = self.bytes;
        self.progress.report(self.progress.context, .{ .done = self.done, .total = self.total, .bytes = self.bytes });
    }
};

pub const TranscriptSignature = struct {
    size: u64,
    tail: u64,
};

pub const SignatureMap = std.StringHashMapUnmanaged(TranscriptSignature);

pub const SignatureEntry = struct {
    session_id: []const u8,
    signature: TranscriptSignature,
};

pub const MigrateOptions = struct {
    legacy_blobs_only: bool = false,
    session_cwd_map: []const SessionCwdMapping = &.{},
    dry_run: bool = false,
    known_signatures: ?*const SignatureMap = null,
    progress: ?Progress = null,
};

pub const StartupOptions = struct {
    progress: ?Progress = null,
    once_per_process: bool = false,
};

pub const MigratedEntry = struct {
    session_id: []const u8,
    blobs_copied: usize = 0,
    bytes_copied: u64 = 0,
    files_cloned: usize = 0,
};

pub const DivergedEntry = struct {
    session_id: []const u8,
    legacy_path: []const u8,
};

pub const FailedEntry = struct {
    session_id: []const u8,
    reason: []const u8,
    source_path: ?[]const u8 = null,
};

pub const AnomalousEntry = struct {
    session_id: []const u8,
    path: []const u8,
    reason: []const u8,
};

pub const MigrateReport = struct {
    migrated: []MigratedEntry = &.{},
    missing_meta: [][]const u8 = &.{},
    skipped_existing: usize = 0,
    skipped_empty: usize = 0,
    skipped_locked: [][]const u8 = &.{},
    skipped_anomalous: []AnomalousEntry = &.{},
    unmapped_orphans: [][]const u8 = &.{},
    failed: []FailedEntry = &.{},
    refreshed: [][]const u8 = &.{},
    diverged: []DivergedEntry = &.{},
    signatures: []SignatureEntry = &.{},
    skipped_deleted: usize = 0,
    lock_contended: bool = false,
    target_unwritable: bool = false,
    source_unreadable: bool = false,
    compare_incomplete: bool = false,
    cleaned_stale_staging: usize = 0,

    pub fn deinit(self: *MigrateReport, allocator: std.mem.Allocator) void {
        for (self.migrated) |e| allocator.free(e.session_id);
        if (self.migrated.len > 0) allocator.free(self.migrated);
        for (self.missing_meta) |s| allocator.free(s);
        if (self.missing_meta.len > 0) allocator.free(self.missing_meta);
        for (self.skipped_locked) |s| allocator.free(s);
        if (self.skipped_locked.len > 0) allocator.free(self.skipped_locked);
        for (self.skipped_anomalous) |e| {
            allocator.free(e.session_id);
            allocator.free(e.path);
            allocator.free(e.reason);
        }
        if (self.skipped_anomalous.len > 0) allocator.free(self.skipped_anomalous);
        for (self.unmapped_orphans) |s| allocator.free(s);
        if (self.unmapped_orphans.len > 0) allocator.free(self.unmapped_orphans);
        for (self.failed) |e| {
            allocator.free(e.session_id);
            allocator.free(e.reason);
            if (e.source_path) |p| allocator.free(p);
        }
        if (self.failed.len > 0) allocator.free(self.failed);
        for (self.refreshed) |r| allocator.free(r);
        if (self.refreshed.len > 0) allocator.free(self.refreshed);
        for (self.diverged) |e| {
            allocator.free(e.session_id);
            allocator.free(e.legacy_path);
        }
        if (self.diverged.len > 0) allocator.free(self.diverged);
        for (self.signatures) |e| allocator.free(e.session_id);
        if (self.signatures.len > 0) allocator.free(self.signatures);
        self.* = .{};
    }
};

pub const StartupMigrationOutcome = struct {
    effective_sessions_root: []const u8,
    used_fallback: bool = false,
    skipped_unchanged: bool = false,
    warning: ?[]u8 = null,
    notice: ?[]u8 = null,
    report: MigrateReport = .{},

    pub fn deinit(self: *StartupMigrationOutcome, allocator: std.mem.Allocator) void {
        if (self.warning) |w| allocator.free(w);
        if (self.notice) |n| allocator.free(n);
        self.report.deinit(allocator);
        self.warning = null;
        self.notice = null;
    }
};

pub const SingleMigrateError = error{
    SessionLocked,
    MigrationLockBusy,
    UnsupportedFormat,
    TargetUnwritable,
    UnsafeSource,
    ChecksumMismatch,
    CopyFailed,
    RenameFailed,
    OutOfMemory,
};

pub const SingleMigrateResult = enum {
    migrated,
    already_present,
};

const testing_hooks = struct {
    var clone_disabled: bool = false;
    var before_target_replace: ?*const fn (dst_session_dir: []const u8) void = null;
    var before_dir_rename: ?*const fn (staging: [:0]const u8, dst: [:0]const u8) void = null;
    var after_staging_created: ?*const fn (staging: [:0]const u8, target_root: []const u8) void = null;
    var write_override: ?*const fn (fd: pfs.Fd, bytes: []const u8) CopyError!void = null;
    var rename_override: ?*const fn (staging: [*:0]const u8, dst: [*:0]const u8) pfs.RenameDirError!void = null;
    var sleep_override: ?*const fn (ms: u64) void = null;
    var available_disk_bytes_override: ?u64 = null;
    var deleted_marker_ttl_ns_override: ?i128 = null;
};

const ReportBuilder = struct {
    allocator: std.mem.Allocator,
    migrated: std.ArrayList(MigratedEntry) = .empty,
    missing_meta: std.ArrayList([]const u8) = .empty,
    skipped_existing: usize = 0,
    skipped_empty: usize = 0,
    skipped_locked: std.ArrayList([]const u8) = .empty,
    skipped_anomalous: std.ArrayList(AnomalousEntry) = .empty,
    unmapped_orphans: std.ArrayList([]const u8) = .empty,
    failed: std.ArrayList(FailedEntry) = .empty,
    refreshed: std.ArrayList([]const u8) = .empty,
    diverged: std.ArrayList(DivergedEntry) = .empty,
    signatures: std.ArrayList(SignatureEntry) = .empty,
    skipped_deleted: usize = 0,
    lock_contended: bool = false,
    target_unwritable: bool = false,
    source_unreadable: bool = false,
    compare_incomplete: bool = false,
    cleaned_stale_staging: usize = 0,

    fn deinit(self: *ReportBuilder) void {
        for (self.migrated.items) |e| self.allocator.free(e.session_id);
        self.migrated.deinit(self.allocator);
        for (self.missing_meta.items) |s| self.allocator.free(s);
        self.missing_meta.deinit(self.allocator);
        for (self.skipped_locked.items) |s| self.allocator.free(s);
        self.skipped_locked.deinit(self.allocator);
        for (self.skipped_anomalous.items) |e| {
            self.allocator.free(e.session_id);
            self.allocator.free(e.path);
            self.allocator.free(e.reason);
        }
        self.skipped_anomalous.deinit(self.allocator);
        for (self.unmapped_orphans.items) |s| self.allocator.free(s);
        self.unmapped_orphans.deinit(self.allocator);
        for (self.failed.items) |e| {
            self.allocator.free(e.session_id);
            self.allocator.free(e.reason);
            if (e.source_path) |p| self.allocator.free(p);
        }
        self.failed.deinit(self.allocator);
        for (self.refreshed.items) |r| self.allocator.free(r);
        self.refreshed.deinit(self.allocator);
        for (self.diverged.items) |e| {
            self.allocator.free(e.session_id);
            self.allocator.free(e.legacy_path);
        }
        self.diverged.deinit(self.allocator);
        for (self.signatures.items) |e| self.allocator.free(e.session_id);
        self.signatures.deinit(self.allocator);
    }

    fn finish(self: *ReportBuilder) error{OutOfMemory}!MigrateReport {
        const migrated = try self.migrated.toOwnedSlice(self.allocator);
        errdefer {
            for (migrated) |e| self.allocator.free(e.session_id);
            self.allocator.free(migrated);
        }
        const missing_meta = try self.missing_meta.toOwnedSlice(self.allocator);
        errdefer {
            for (missing_meta) |s| self.allocator.free(s);
            self.allocator.free(missing_meta);
        }
        const skipped_locked = try self.skipped_locked.toOwnedSlice(self.allocator);
        errdefer {
            for (skipped_locked) |s| self.allocator.free(s);
            self.allocator.free(skipped_locked);
        }
        const skipped_anomalous = try self.skipped_anomalous.toOwnedSlice(self.allocator);
        errdefer {
            for (skipped_anomalous) |e| {
                self.allocator.free(e.session_id);
                self.allocator.free(e.path);
                self.allocator.free(e.reason);
            }
            self.allocator.free(skipped_anomalous);
        }
        const unmapped_orphans = try self.unmapped_orphans.toOwnedSlice(self.allocator);
        errdefer {
            for (unmapped_orphans) |s| self.allocator.free(s);
            self.allocator.free(unmapped_orphans);
        }
        const failed = try self.failed.toOwnedSlice(self.allocator);
        errdefer {
            for (failed) |e| {
                self.allocator.free(e.session_id);
                self.allocator.free(e.reason);
                if (e.source_path) |p| self.allocator.free(p);
            }
            self.allocator.free(failed);
        }
        const refreshed = try self.refreshed.toOwnedSlice(self.allocator);
        errdefer {
            for (refreshed) |r| self.allocator.free(r);
            self.allocator.free(refreshed);
        }
        const diverged = try self.diverged.toOwnedSlice(self.allocator);
        errdefer {
            for (diverged) |e| {
                self.allocator.free(e.session_id);
                self.allocator.free(e.legacy_path);
            }
            self.allocator.free(diverged);
        }
        const signatures = try self.signatures.toOwnedSlice(self.allocator);
        return .{
            .migrated = migrated,
            .missing_meta = missing_meta,
            .skipped_existing = self.skipped_existing,
            .skipped_empty = self.skipped_empty,
            .skipped_locked = skipped_locked,
            .skipped_anomalous = skipped_anomalous,
            .unmapped_orphans = unmapped_orphans,
            .failed = failed,
            .refreshed = refreshed,
            .diverged = diverged,
            .signatures = signatures,
            .skipped_deleted = self.skipped_deleted,
            .lock_contended = self.lock_contended,
            .target_unwritable = self.target_unwritable,
            .source_unreadable = self.source_unreadable,
            .compare_incomplete = self.compare_incomplete,
            .cleaned_stale_staging = self.cleaned_stale_staging,
        };
    }

    fn recordMigrated(self: *ReportBuilder, sid: []const u8, stats: CopyStats) error{OutOfMemory}!void {
        for (self.migrated.items) |*entry| {
            if (std.mem.eql(u8, entry.session_id, sid)) {
                entry.blobs_copied += stats.blobs_copied;
                entry.bytes_copied += stats.bytes_copied;
                entry.files_cloned += stats.files_cloned;
                return;
            }
        }
        const owned_sid = try self.allocator.dupe(u8, sid);
        errdefer self.allocator.free(owned_sid);
        try self.migrated.append(self.allocator, .{
            .session_id = owned_sid,
            .blobs_copied = stats.blobs_copied,
            .bytes_copied = stats.bytes_copied,
            .files_cloned = stats.files_cloned,
        });
    }

    fn recordRefreshed(self: *ReportBuilder, sid: []const u8) error{OutOfMemory}!void {
        const owned = try self.allocator.dupe(u8, sid);
        errdefer self.allocator.free(owned);
        try self.refreshed.append(self.allocator, owned);
    }

    fn recordSignature(self: *ReportBuilder, sid: []const u8, signature: TranscriptSignature) error{OutOfMemory}!void {
        const owned = try self.allocator.dupe(u8, sid);
        errdefer self.allocator.free(owned);
        try self.signatures.append(self.allocator, .{ .session_id = owned, .signature = signature });
    }

    fn recordDiverged(self: *ReportBuilder, sid: []const u8, legacy_path: []const u8) error{OutOfMemory}!void {
        const owned_sid = try self.allocator.dupe(u8, sid);
        errdefer self.allocator.free(owned_sid);
        const owned_path = try self.allocator.dupe(u8, legacy_path);
        errdefer self.allocator.free(owned_path);
        try self.diverged.append(self.allocator, .{ .session_id = owned_sid, .legacy_path = owned_path });
    }

    fn recordMissingMeta(self: *ReportBuilder, sid: []const u8) error{OutOfMemory}!void {
        const owned = try self.allocator.dupe(u8, sid);
        errdefer self.allocator.free(owned);
        try self.missing_meta.append(self.allocator, owned);
    }

    fn recordLocked(self: *ReportBuilder, sid: []const u8) error{OutOfMemory}!void {
        const owned = try self.allocator.dupe(u8, sid);
        errdefer self.allocator.free(owned);
        try self.skipped_locked.append(self.allocator, owned);
    }

    fn recordAnomalous(self: *ReportBuilder, sid: []const u8, path: []const u8, reason: []const u8) error{OutOfMemory}!void {
        const owned_sid = try self.allocator.dupe(u8, sid);
        errdefer self.allocator.free(owned_sid);
        const owned_path = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(owned_path);
        const owned_reason = try self.allocator.dupe(u8, reason);
        errdefer self.allocator.free(owned_reason);
        try self.skipped_anomalous.append(self.allocator, .{
            .session_id = owned_sid,
            .path = owned_path,
            .reason = owned_reason,
        });
    }

    fn recordOrphan(self: *ReportBuilder, sid: []const u8) error{OutOfMemory}!void {
        const owned = try self.allocator.dupe(u8, sid);
        errdefer self.allocator.free(owned);
        try self.unmapped_orphans.append(self.allocator, owned);
    }

    fn recordFailed(self: *ReportBuilder, sid: []const u8, reason: []const u8) error{OutOfMemory}!void {
        return self.recordFailedAt(sid, reason, null);
    }

    fn recordFailedAt(self: *ReportBuilder, sid: []const u8, reason: []const u8, source_path: ?[]const u8) error{OutOfMemory}!void {
        const owned_sid = try self.allocator.dupe(u8, sid);
        errdefer self.allocator.free(owned_sid);
        const owned_reason = try self.allocator.dupe(u8, reason);
        errdefer self.allocator.free(owned_reason);
        const owned_path: ?[]const u8 = if (source_path) |p| try self.allocator.dupe(u8, p) else null;
        errdefer if (owned_path) |p| self.allocator.free(p);
        try self.failed.append(self.allocator, .{
            .session_id = owned_sid,
            .reason = owned_reason,
            .source_path = owned_path,
        });
    }
};

const MigrationLock = struct {
    fd: pfs.Fd,

    fn tryAcquire(allocator: std.mem.Allocator, target_sessions_root: []const u8) error{ WouldBlock, Unwritable, OutOfMemory }!MigrationLock {
        util_fs.mkdirParents(target_sessions_root) catch return error.Unwritable;
        const lock_path = try std.fmt.allocPrintSentinel(allocator, "{s}/{s}", .{ target_sessions_root, MIGRATION_LOCK_NAME }, 0);
        defer allocator.free(lock_path);
        const fd = pfs.open(lock_path.ptr, .{ .ACCMODE = .RDWR, .CREAT = true, .NOFOLLOW = true }, @as(std.c.mode_t, 0o600));
        if (fd < 0) return error.Unwritable;
        pfs.makeCloseOnExec(fd) catch {
            pfs.close(fd);
            return error.Unwritable;
        };
        pfs.tryLockExclusive(fd) catch |err| {
            pfs.close(fd);
            return switch (err) {
                error.WouldBlock => error.WouldBlock,
                error.LockFailed => error.Unwritable,
            };
        };
        const writable = canCreateInProjects(allocator, target_sessions_root) catch |err| {
            pfs.close(fd);
            return err;
        };
        if (!writable) {
            pfs.close(fd);
            return error.Unwritable;
        }
        return .{ .fd = fd };
    }

    fn canCreateInProjects(allocator: std.mem.Allocator, target_sessions_root: []const u8) error{OutOfMemory}!bool {
        const projects = try std.fmt.allocPrint(allocator, "{s}/projects", .{target_sessions_root});
        defer allocator.free(projects);
        util_fs.mkdirParents(projects) catch return false;
        const probe_path = try std.fmt.allocPrintSentinel(allocator, "{s}/{s}", .{ projects, MIGRATION_PROBE_NAME }, 0);
        defer allocator.free(probe_path);
        const probe = pfs.open(probe_path.ptr, .{ .ACCMODE = .RDWR, .CREAT = true, .NOFOLLOW = true }, @as(std.c.mode_t, 0o600));
        if (probe < 0) return false;
        pfs.close(probe);
        pfs.unlinkPath(probe_path.ptr) catch {};
        return true;
    }

    fn release(self: *MigrationLock) void {
        if (self.fd != pfs.invalid_fd) {
            pfs.close(self.fd);
            self.fd = pfs.invalid_fd;
        }
    }
};

const SourceLockProbe = union(enum) {
    no_lock,
    unlocked,
    locked,
    unsafe,
    held: pfs.Fd,

    fn release(self: *SourceLockProbe) void {
        switch (self.*) {
            .held => |fd| {
                pfs.close(fd);
                self.* = .unlocked;
            },
            else => {},
        }
    }
};

fn probeAndHoldSourceLock(allocator: std.mem.Allocator, source_session_dir: []const u8, dry_run: bool) error{OutOfMemory}!SourceLockProbe {
    if (session_handoff.isReservedForOther(source_session_dir, &.{})) return .locked;
    const lock_path = try std.fmt.allocPrintSentinel(allocator, "{s}/{s}", .{ source_session_dir, session_lock.FILE_NAME }, 0);
    defer allocator.free(lock_path);
    const st = pfs.statNoFollow(lock_path.ptr) catch |err| switch (err) {
        error.NotFound => return .no_lock,
        error.Unavailable => return .unsafe,
    };
    if (st.kind != .regular) return .unsafe;

    var fd = pfs.open(lock_path.ptr, .{ .ACCMODE = .RDWR, .NOFOLLOW = true }, 0);
    if (fd < 0 and !is_windows and (pfs.lastErrnoIs(.ACCES) or pfs.lastErrnoIs(.ROFS) or pfs.lastErrnoIs(.PERM))) {
        fd = pfs.open(lock_path.ptr, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true }, 0);
    }
    if (fd < 0) {
        if (pfs.lastErrnoIs(.NOENT)) return .no_lock;
        return .locked;
    }
    pfs.makeCloseOnExec(fd) catch {
        pfs.close(fd);
        return .locked;
    };
    if (dry_run) {
        defer pfs.close(fd);
        pfs.tryLockShared(fd) catch return .locked;
        pfs.unlock(fd);
        return .unlocked;
    }
    pfs.tryLockExclusive(fd) catch {
        pfs.close(fd);
        return .locked;
    };
    return .{ .held = fd };
}

const ProcessMemo = struct {
    var mutex: sync.Mutex = .{};
    var key: u64 = 0;
    var pair: ?u64 = null;
    var fell_back: bool = false;

    fn decisionFor(legacy_state_root: []const u8, sessions_root: []const u8) ?enum { kept, fell_back } {
        _ = mutex.lock();
        defer _ = mutex.unlock();
        if (pair != pairKey(legacy_state_root, sessions_root)) return null;
        return if (fell_back) .fell_back else .kept;
    }
};

pub const SessionsInUse = union(enum) {
    confirmed: struct { path: []const u8, basis: enum { this_process, configuration } },
    fallback: struct { path: []const u8, basis: enum { this_process, permissions } },
    unverified: []const u8,
    unknown,

    pub const Description = struct {
        state: []const u8,
        path: ?[]const u8 = null,
        basis: ?[]const u8 = null,
        reason: ?[]const u8 = null,
    };

    pub fn describe(self: SessionsInUse) Description {
        const state = @tagName(self);
        return switch (self) {
            .confirmed => |known| .{ .state = state, .path = known.path, .basis = @tagName(known.basis) },
            .fallback => |known| .{ .state = state, .path = known.path, .basis = @tagName(known.basis), .reason = "not_writable" },
            .unverified => |path| .{ .state = state, .path = path, .basis = "permissions" },
            .unknown => .{ .state = state },
        };
    }
};

pub fn sessionsInUse(sessions_root: []const u8, legacy_state_root: ?[]const u8) SessionsInUse {
    if (sessions_root.len == 0) return .unknown;
    const legacy = legacy_state_root orelse "";
    if (legacy.len == 0 or std.mem.eql(u8, legacy, sessions_root))
        return .{ .confirmed = .{ .path = sessions_root, .basis = .configuration } };
    if (ProcessMemo.decisionFor(legacy, sessions_root)) |decision| return switch (decision) {
        .kept => .{ .confirmed = .{ .path = sessions_root, .basis = .this_process } },
        .fell_back => .{ .fallback = .{ .path = legacy, .basis = .this_process } },
    };
    const check: MigrationTargetCheck = .{ .deadline = util_time.nowMs() + MigrationTargetCheck.BUDGET_MS };
    return switch (check.run(sessions_root)) {
        .granted => .{ .unverified = sessions_root },
        .denied => .{ .fallback = .{ .path = legacy, .basis = .permissions } },
        .unknown => .unknown,
    };
}

const MigrationTargetCheck = struct {
    deadline: i64,

    const BUDGET_MS: i64 = if (builtin.is_test) 60_000 else 1000;
    const PathBuffer = [std.fs.max_path_bytes + 1]u8;
    const Unclear = error{Unclear};
    const Place = enum { absent, directory, other };

    fn run(self: MigrationTargetCheck, sessions_root: []const u8) pfs.WriteAccess {
        const found = self.look(sessions_root) catch return .unknown;
        self.checkTime() catch return .unknown;
        return found;
    }

    fn look(self: MigrationTargetCheck, sessions_root: []const u8) Unclear!pfs.WriteAccess {
        var root_buf: PathBuffer = undefined;
        const root = try pathZ(&root_buf, "{s}", .{sessions_root});
        switch (try place(root)) {
            .absent => return self.nearestExisting(sessions_root),
            .directory => {},
            .other => return .denied,
        }
        try self.checkTime();
        var buf: PathBuffer = undefined;
        const lock = try pathZ(&buf, "{s}/{s}", .{ sessions_root, MIGRATION_LOCK_NAME });
        const by_lock: pfs.WriteAccess = if (pfs.statNoFollow(lock.ptr)) |found| switch (found.kind) {
            .regular => pfs.writeAccess(lock.ptr, .read_write_file),
            .directory, .symlink => .denied,
            .other => .unknown,
        } else |err| switch (err) {
            error.NotFound => pfs.writeAccess(root.ptr, .add_entries),
            error.Unavailable => .unknown,
        };
        if (by_lock != .granted) return by_lock;
        try self.checkTime();
        const projects = try pathZ(&buf, "{s}/projects", .{sessions_root});
        switch (try place(projects)) {
            .absent => return pfs.writeAccess(root.ptr, .add_entries),
            .directory => {},
            .other => return .denied,
        }
        var probe_buf: PathBuffer = undefined;
        const probe = try pathZ(&probe_buf, "{s}/projects/{s}", .{ sessions_root, MIGRATION_PROBE_NAME });
        if (pfs.presence(probe.ptr) != .absent) return .unknown;
        return pfs.writeAccess(projects.ptr, .add_entries);
    }

    fn nearestExisting(self: MigrationTargetCheck, sessions_root: []const u8) Unclear!pfs.WriteAccess {
        var dir = std.fs.path.dirname(sessions_root);
        while (dir) |path| : (dir = std.fs.path.dirname(path)) {
            try self.checkTime();
            var buf: PathBuffer = undefined;
            const existing = try pathZ(&buf, "{s}", .{path});
            switch (try place(existing)) {
                .absent => continue,
                .directory => return pfs.writeAccess(existing.ptr, .add_entries),
                .other => return .denied,
            }
        }
        return .unknown;
    }

    fn place(path: [:0]const u8) Unclear!Place {
        const found = pfs.statNoFollow(path.ptr) catch |err| return if (err == error.NotFound) .absent else error.Unclear;
        switch (found.kind) {
            .directory => return .directory,
            .regular, .other => return .other,
            .symlink => {},
        }
        var target_buf: [std.fs.max_path_bytes]u8 = undefined;
        const target = pfs.finalPathAnyVolume(path.ptr, &target_buf) orelse return error.Unclear;
        var buf: PathBuffer = undefined;
        const followed = pfs.statNoFollow((try pathZ(&buf, "{s}", .{target})).ptr) catch return error.Unclear;
        return switch (followed.kind) {
            .directory => .directory,
            .regular, .other => .other,
            .symlink => error.Unclear,
        };
    }

    fn pathZ(buf: *PathBuffer, comptime format: []const u8, args: anytype) Unclear![:0]const u8 {
        return std.fmt.bufPrintZ(buf, format, args) catch error.Unclear;
    }

    fn checkTime(self: MigrationTargetCheck) Unclear!void {
        if (util_time.nowMs() > self.deadline) return error.Unclear;
    }
};

pub fn runStartupMigration(
    allocator: std.mem.Allocator,
    legacy_state_root: []const u8,
    target_sessions_root: []const u8,
) error{OutOfMemory}!StartupMigrationOutcome {
    return runStartupMigrationWith(allocator, legacy_state_root, target_sessions_root, .{});
}

pub fn runStartupMigrationWith(
    allocator: std.mem.Allocator,
    legacy_state_root: []const u8,
    target_sessions_root: []const u8,
    options: StartupOptions,
) error{OutOfMemory}!StartupMigrationOutcome {
    if (target_sessions_root.len == 0 or legacy_state_root.len == 0 or std.mem.eql(u8, legacy_state_root, target_sessions_root)) {
        return .{
            .effective_sessions_root = if (target_sessions_root.len > 0) target_sessions_root else legacy_state_root,
        };
    }

    const fingerprint = try legacyFingerprint(allocator, legacy_state_root);
    const memo_key = pairKey(legacy_state_root, target_sessions_root) ^ fingerprint.value;
    if (options.once_per_process) {
        _ = ProcessMemo.mutex.lock();
        defer _ = ProcessMemo.mutex.unlock();
        if (ProcessMemo.key == memo_key) {
            return .{
                .effective_sessions_root = if (ProcessMemo.fell_back) legacy_state_root else target_sessions_root,
                .used_fallback = ProcessMemo.fell_back,
                .skipped_unchanged = true,
            };
        }
    }
    const outcome = try runStartupMigrationOnce(allocator, legacy_state_root, target_sessions_root, fingerprint, options.progress);
    if (options.once_per_process) {
        _ = ProcessMemo.mutex.lock();
        defer _ = ProcessMemo.mutex.unlock();
        ProcessMemo.key = memo_key;
        ProcessMemo.pair = pairKey(legacy_state_root, target_sessions_root);
        ProcessMemo.fell_back = outcome.used_fallback;
    }
    return outcome;
}

fn pairKey(legacy_state_root: []const u8, target_sessions_root: []const u8) u64 {
    var hasher = std.hash.Wyhash.init(0);
    hasher.update(legacy_state_root);
    hasher.update(&[_]u8{0});
    hasher.update(target_sessions_root);
    return hasher.final();
}

fn runStartupMigrationOnce(
    allocator: std.mem.Allocator,
    legacy_state_root: []const u8,
    target_sessions_root: []const u8,
    fingerprint: LegacyFingerprint,
    progress: ?Progress,
) error{OutOfMemory}!StartupMigrationOutcome {
    var state = try readStateForLegacy(allocator, target_sessions_root, legacy_state_root, .without_signatures);
    defer state.deinit(allocator);
    const same_legacy = if (state.legacy) |l| std.mem.eql(u8, l, legacy_state_root) else false;

    if (same_legacy and state.fingerprint != 0 and state.fingerprint == fingerprint.value and retriesUnchanged(&state)) {
        var lock = MigrationLock.tryAcquire(allocator, target_sessions_root) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.WouldBlock => return .{ .effective_sessions_root = target_sessions_root, .skipped_unchanged = true },
            error.Unwritable => {
                var report: MigrateReport = .{ .target_unwritable = true };
                return fallbackOutcome(allocator, legacy_state_root, target_sessions_root, &report);
            },
        };
        lock.release();
        return .{ .effective_sessions_root = target_sessions_root, .skipped_unchanged = true };
    }

    if (same_legacy) {
        state.deinit(allocator);
        state = .{};
        state = try readStateForLegacy(allocator, target_sessions_root, legacy_state_root, .with_signatures);
        for (state.diverged.items) |prev| {
            if (state.signatures.fetchRemove(prev.session_id)) |kv| {
                allocator.free(kv.key);
            }
        }
    }
    var blob_failed_start: usize = 0;
    var report = try migrateWithBlobSplit(allocator, legacy_state_root, target_sessions_root, .{
        .known_signatures = if (same_legacy) &state.signatures else null,
        .progress = progress,
    }, &blob_failed_start);
    errdefer report.deinit(allocator);

    if (report.target_unwritable) return fallbackOutcome(allocator, legacy_state_root, target_sessions_root, &report);
    if (report.lock_contended) return .{ .effective_sessions_root = target_sessions_root, .report = report };

    var lines = try buildNoticeLines(allocator, &report, blob_failed_start, legacy_state_root, target_sessions_root);
    defer lines.deinit(allocator);
    const unmoved_digest = lineDigest(lines.unmoved);
    const blob_failed_digest = lineDigest(lines.blob_failed);
    const diverged_digest = lineDigest(lines.diverged);
    const show_unmoved = unmoved_digest != 0 and unmoved_digest != state.notified_unmoved;
    const show_blob_failed = blob_failed_digest != 0;
    const show_diverged = diverged_digest != 0 and diverged_digest != state.notified_diverged;
    var notice_buf: std.ArrayList(u8) = .empty;
    errdefer notice_buf.deinit(allocator);
    if (show_unmoved) try notice_buf.appendSlice(allocator, lines.unmoved.?);
    if (show_blob_failed) {
        if (notice_buf.items.len > 0) try notice_buf.append(allocator, '\n');
        try notice_buf.appendSlice(allocator, lines.blob_failed.?);
    }
    if (show_diverged) {
        if (notice_buf.items.len > 0) try notice_buf.append(allocator, '\n');
        try notice_buf.appendSlice(allocator, lines.diverged.?);
    }
    const notice: ?[]u8 = if (notice_buf.items.len > 0) try notice_buf.toOwnedSlice(allocator) else null;
    errdefer if (notice) |n| allocator.free(n);

    var diverged_to_persist: std.ArrayList(DivergedEntry) = .empty;
    defer diverged_to_persist.deinit(allocator);
    try diverged_to_persist.appendSlice(allocator, report.diverged);
    if (same_legacy and report.skipped_locked.len > 0) {
        for (state.diverged.items) |prev| {
            var locked = false;
            for (report.skipped_locked) |sid| {
                if (std.mem.eql(u8, sid, prev.session_id)) {
                    locked = true;
                    break;
                }
            }
            if (!locked) continue;
            var present = false;
            for (diverged_to_persist.items) |cur| {
                if (std.mem.eql(u8, cur.session_id, prev.session_id)) {
                    present = true;
                    break;
                }
            }
            if (!present) try diverged_to_persist.append(allocator, prev);
        }
    }

    updateStateForLegacy(allocator, target_sessions_root, .{
        .legacy = legacy_state_root,
        .fingerprint = if (reportComplete(&report, fingerprint)) fingerprint.value else 0,
        .notified_unmoved = unmoved_digest,
        .notified_diverged = if (diverged_digest != 0) diverged_digest else state.notified_diverged,
        .signatures = report.signatures,
        .failed = report.failed,
        .diverged = diverged_to_persist.items,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.WriteFailed => log.warn("session_migrate", "cannot record the migration state under the shared sessions directory; the next start scans the legacy sessions again", .{}),
    };

    return .{
        .effective_sessions_root = target_sessions_root,
        .notice = notice,
        .report = report,
    };
}

fn fallbackOutcome(
    allocator: std.mem.Allocator,
    legacy_state_root: []const u8,
    target_sessions_root: []const u8,
    report: *MigrateReport,
) error{OutOfMemory}!StartupMigrationOutcome {
    const warning = try std.fmt.allocPrint(
        allocator,
        "warning: shared sessions directory '{s}' is not writable; falling back to '{s}' for this run (existing sessions remain intact). Sessions that were already moved resume from their older copies in the legacy directory, and new turns written now stay there",
        .{ target_sessions_root, legacy_state_root },
    );
    const owned = report.*;
    report.* = .{};
    return .{
        .effective_sessions_root = legacy_state_root,
        .used_fallback = true,
        .warning = warning,
        .report = owned,
    };
}

fn isPermanentFailure(reason: []const u8) bool {
    const permanent = [_][]const u8{
        "symlink_rejected",
        "project_dir_symlink",
        "hardlink_rejected",
        "unsupported_file_kind",
        "max_depth_exceeded",
        "checksum_mismatch",
        "invalid_blob_name",
        "unsafe_source_lock",
        "unsafe_target_lock",
        "target_occupied",
    };
    for (permanent) |p| if (std.mem.eql(u8, p, reason)) return true;
    return false;
}

fn isUnreadableSourceFailure(entry: FailedEntry) bool {
    if (entry.source_path == null) return false;
    const reasons = [_][]const u8{ "open_failed", "read_failed", "stat_failed" };
    for (reasons) |r| if (std.mem.eql(u8, r, entry.reason)) return true;
    return false;
}

fn reportComplete(report: *const MigrateReport, seen: LegacyFingerprint) bool {
    if (report.source_unreadable and !seen.unreadable) return false;
    if (report.skipped_locked.len > 0 or report.compare_incomplete) return false;
    for (report.failed) |f| if (!isPermanentFailure(f.reason) and !isUnreadableSourceFailure(f)) return false;
    return true;
}

fn retrySignature(path: []const u8) u64 {
    var buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const z = std.fmt.bufPrintZ(&buf, "{s}", .{path}) catch return 0;
    const st = pfs.statNoFollowByHandle(z.ptr) catch return 0;
    var hasher = std.hash.Wyhash.init(0);
    hashStat(&hasher, st);
    return hasher.final() | 1;
}

fn retriesUnchanged(state: *const MigrationState) bool {
    for (state.retries.items) |entry| {
        if (retrySignature(entry.path) != entry.signature) return false;
    }
    return true;
}

const NoticeCategory = enum {
    symlink,
    hardlink,
    no_session_files,
    unsupported_file,
    damaged_tool_result,
    unsafe_lock,
    copy_error,

    fn of(reason: []const u8) NoticeCategory {
        if (std.mem.eql(u8, reason, "symlink_rejected") or std.mem.eql(u8, reason, "project_dir_symlink")) return .symlink;
        if (std.mem.eql(u8, reason, "hardlink_rejected")) return .hardlink;
        if (std.mem.eql(u8, reason, "missing_meta_and_transcript")) return .no_session_files;
        if (std.mem.eql(u8, reason, "unsupported_file_kind") or std.mem.eql(u8, reason, "max_depth_exceeded")) return .unsupported_file;
        if (std.mem.eql(u8, reason, "checksum_mismatch") or std.mem.eql(u8, reason, "invalid_blob_name")) return .damaged_tool_result;
        if (std.mem.eql(u8, reason, "unsafe_source_lock") or std.mem.eql(u8, reason, "unsafe_target_lock")) return .unsafe_lock;
        return .copy_error;
    }

    fn label(self: NoticeCategory) []const u8 {
        return switch (self) {
            .symlink => "with a symbolic link",
            .hardlink => "with a hard-linked file",
            .no_session_files => "without meta.json or transcript.jsonl",
            .unsupported_file => "with an unsupported file",
            .damaged_tool_result => "with a damaged tool result",
            .unsafe_lock => "with an unsafe session.lock",
            .copy_error => "that could not be copied",
        };
    }
};

const MAX_NOTICE_PATHS: usize = 3;

const NoticeLines = struct {
    unmoved: ?[]u8 = null,
    blob_failed: ?[]u8 = null,
    diverged: ?[]u8 = null,

    fn deinit(self: *NoticeLines, allocator: std.mem.Allocator) void {
        if (self.unmoved) |l| allocator.free(l);
        if (self.blob_failed) |l| allocator.free(l);
        if (self.diverged) |l| allocator.free(l);
        self.* = .{};
    }
};

fn lineDigest(line: ?[]const u8) u64 {
    const text = line orelse return 0;
    return std.hash.Wyhash.hash(0, text) | 1;
}

fn buildNoticeLines(
    allocator: std.mem.Allocator,
    report: *const MigrateReport,
    blob_failed_start: usize,
    legacy_state_root: []const u8,
    target_sessions_root: []const u8,
) error{OutOfMemory}!NoticeLines {
    const split = @min(blob_failed_start, report.failed.len);
    var lines: NoticeLines = .{};
    errdefer lines.deinit(allocator);
    lines.unmoved = try buildUnmovedLine(allocator, report.failed[0..split], report.skipped_anomalous, legacy_state_root, target_sessions_root);
    lines.blob_failed = try buildBlobFailedLine(allocator, report.failed[split..], legacy_state_root);
    lines.diverged = try buildDivergedLine(allocator, report);
    return lines;
}

fn buildUnmovedLine(
    allocator: std.mem.Allocator,
    failed: []const FailedEntry,
    skipped_anomalous: []const AnomalousEntry,
    legacy_state_root: []const u8,
    target_sessions_root: []const u8,
) error{OutOfMemory}!?[]u8 {
    var counts = std.enums.EnumArray(NoticeCategory, usize).initFill(0);
    var unmoved: usize = 0;
    for (failed) |f| {
        counts.getPtr(NoticeCategory.of(f.reason)).* += 1;
        unmoved += 1;
    }
    for (skipped_anomalous) |e| {
        counts.getPtr(NoticeCategory.of(e.reason)).* += 1;
        unmoved += 1;
    }
    if (unmoved == 0) return null;

    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    const w = &out.writer;
    {
        w.print("note: {d} saved session{s} {s} not moved to '", .{ unmoved, if (unmoved == 1) "" else "s", if (unmoved == 1) "was" else "were" }) catch return error.OutOfMemory;
        writePrintable(w, target_sessions_root) catch return error.OutOfMemory;
        w.writeAll("' (") catch return error.OutOfMemory;
        var first = true;
        var it = counts.iterator();
        while (it.next()) |entry| {
            if (entry.value.* == 0) continue;
            if (!first) w.writeAll(", ") catch return error.OutOfMemory;
            first = false;
            w.print("{d} {s}", .{ entry.value.*, entry.key.label() }) catch return error.OutOfMemory;
        }
        w.writeAll("); the originals stay in '") catch return error.OutOfMemory;
        writePrintable(w, legacy_state_root) catch return error.OutOfMemory;
        w.writeAll("/projects'") catch return error.OutOfMemory;
    }
    return try out.toOwnedSlice();
}

fn buildBlobFailedLine(
    allocator: std.mem.Allocator,
    blob_failed_entries: []const FailedEntry,
    legacy_state_root: []const u8,
) error{OutOfMemory}!?[]u8 {
    const blob_failed = blob_failed_entries.len;
    if (blob_failed == 0) return null;
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    const w = &out.writer;
    w.print("note: {d} saved session{s} kept {s} transcript, but tool-result blob copy failed; older blobs stay in '", .{
        blob_failed,
        if (blob_failed == 1) "" else "s",
        if (blob_failed == 1) "its" else "their",
    }) catch return error.OutOfMemory;
    writePrintable(w, legacy_state_root) catch return error.OutOfMemory;
    w.writeAll("/agentcore/sessions'") catch return error.OutOfMemory;
    return try out.toOwnedSlice();
}

fn buildDivergedLine(allocator: std.mem.Allocator, report: *const MigrateReport) error{OutOfMemory}!?[]u8 {
    if (report.diverged.len == 0) return null;
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    const w = &out.writer;
    {
        const n = report.diverged.len;
        w.print("note: {d} moved session{s} {s} continued by an older metacodes and now differ{s} from the moved cop{s}; this version keeps the moved cop{s}, and the older cop{s} stay{s} at ", .{
            n,
            if (n == 1) "" else "s",
            if (n == 1) "was" else "were",
            if (n == 1) "s" else "",
            if (n == 1) "y" else "ies",
            if (n == 1) "y" else "ies",
            if (n == 1) "y" else "ies",
            if (n == 1) "s" else "",
        }) catch return error.OutOfMemory;
        for (report.diverged, 0..) |d, i| {
            if (i == MAX_NOTICE_PATHS) {
                w.print(" and {d} more", .{n - MAX_NOTICE_PATHS}) catch return error.OutOfMemory;
                break;
            }
            if (i > 0) w.writeAll(", ") catch return error.OutOfMemory;
            w.writeAll("'") catch return error.OutOfMemory;
            writePrintable(w, d.legacy_path) catch return error.OutOfMemory;
            w.writeAll("'") catch return error.OutOfMemory;
        }
    }
    return try out.toOwnedSlice();
}

fn writePrintable(w: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    var i: usize = 0;
    while (i < text.len) {
        const b = text[i];
        if (b < 0x20 or b == 0x7f) {
            try w.writeAll("\u{FFFD}");
            i += 1;
            continue;
        }
        const len = std.unicode.utf8ByteSequenceLength(b) catch {
            try w.writeAll("\u{FFFD}");
            i += 1;
            continue;
        };
        if (len > text.len - i or !std.unicode.utf8ValidateSlice(text[i .. i + len])) {
            try w.writeAll("\u{FFFD}");
            i += 1;
            continue;
        }
        if (len == 2 and b == 0xc2 and text[i + 1] < 0xa0) {
            try w.writeAll("\u{FFFD}");
        } else {
            try w.writeAll(text[i .. i + len]);
        }
        i += len;
    }
}

const MigrationState = struct {
    legacy: ?[]u8 = null,
    fingerprint: u64 = 0,
    notified_unmoved: u64 = 0,
    notified_diverged: u64 = 0,
    signatures: SignatureMap = .empty,
    retries: std.ArrayList(RetryEntry) = .empty,
    diverged: std.ArrayList(DivergedEntry) = .empty,

    fn deinit(self: *MigrationState, allocator: std.mem.Allocator) void {
        if (self.legacy) |l| allocator.free(l);
        self.legacy = null;
        for (self.retries.items) |entry| allocator.free(entry.path);
        self.retries.deinit(allocator);
        for (self.diverged.items) |entry| {
            allocator.free(entry.session_id);
            allocator.free(entry.legacy_path);
        }
        self.diverged.deinit(allocator);
        var it = self.signatures.keyIterator();
        while (it.next()) |key| allocator.free(key.*);
        self.signatures.deinit(allocator);
    }
};

const RetryEntry = struct {
    signature: u64,
    path: []u8,
};

const StateRecord = struct {
    legacy: []const u8,
    fingerprint: u64,
    notified_unmoved: u64,
    notified_diverged: u64,
    signatures: []const SignatureEntry,
    failed: []const FailedEntry = &.{},
    diverged: []const DivergedEntry = &.{},
};

const MAX_STATE_BYTES: usize = 16 * 1024 * 1024;

const StateDetail = enum { without_signatures, with_signatures };

fn readState(allocator: std.mem.Allocator, target_sessions_root: []const u8, detail: StateDetail) error{OutOfMemory}!MigrationState {
    return readStateForLegacy(allocator, target_sessions_root, null, detail);
}

fn readStateForLegacy(
    allocator: std.mem.Allocator,
    target_sessions_root: []const u8,
    legacy_filter: ?[]const u8,
    detail: StateDetail,
) error{OutOfMemory}!MigrationState {
    const path_z = try std.fmt.allocPrintSentinel(allocator, "{s}/{s}", .{ target_sessions_root, STATE_FILE_NAME }, 0);
    defer allocator.free(path_z);
    const bytes = (try readSmallFile(allocator, path_z, MAX_STATE_BYTES)) orelse return .{};
    defer allocator.free(bytes);

    var lines = std.mem.splitScalar(u8, bytes, '\n');
    const schema = lines.next() orelse return .{};
    if (!std.mem.eql(u8, schema, STATE_SCHEMA)) return .{};
    var state: MigrationState = .{};
    errdefer state.deinit(allocator);
    var active_match = false;
    var seen_any = false;
    var matched_once = false;
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "legacy=")) {
            const section_legacy = line["legacy=".len..];
            if (legacy_filter) |want| {
                if (matched_once) break;
                if (std.mem.eql(u8, section_legacy, want)) {
                    active_match = true;
                    matched_once = true;
                    state.legacy = try allocator.dupe(u8, section_legacy);
                } else {
                    active_match = false;
                }
            } else {
                if (seen_any) break;
                seen_any = true;
                active_match = true;
                state.legacy = try allocator.dupe(u8, section_legacy);
            }
            continue;
        }
        if (!active_match) continue;
        if (std.mem.startsWith(u8, line, "fingerprint=")) {
            state.fingerprint = std.fmt.parseInt(u64, line["fingerprint=".len..], 16) catch 0;
        } else if (std.mem.startsWith(u8, line, "notified_unmoved=")) {
            state.notified_unmoved = std.fmt.parseInt(u64, line["notified_unmoved=".len..], 16) catch 0;
        } else if (std.mem.startsWith(u8, line, "notified_diverged=")) {
            state.notified_diverged = std.fmt.parseInt(u64, line["notified_diverged=".len..], 16) catch 0;
        } else if (std.mem.startsWith(u8, line, "sig=")) {
            if (detail == .without_signatures) continue;
            try parseSignatureLine(allocator, &state.signatures, line["sig=".len..]);
        } else if (std.mem.startsWith(u8, line, "retry=")) {
            try parseRetryLine(allocator, &state.retries, line["retry=".len..]);
        } else if (std.mem.startsWith(u8, line, "diverged=")) {
            try parseDivergedLine(allocator, &state.diverged, line["diverged=".len..]);
        }
    }
    return state;
}

pub fn readDivergedSessions(allocator: std.mem.Allocator, target_sessions_root: []const u8) error{OutOfMemory}![]DivergedEntry {
    const path_z = try std.fmt.allocPrintSentinel(allocator, "{s}/{s}", .{ target_sessions_root, STATE_FILE_NAME }, 0);
    defer allocator.free(path_z);
    const bytes = (try readSmallFile(allocator, path_z, MAX_STATE_BYTES)) orelse return &.{};
    defer allocator.free(bytes);

    var lines = std.mem.splitScalar(u8, bytes, '\n');
    const schema = lines.next() orelse return &.{};
    if (!std.mem.eql(u8, schema, STATE_SCHEMA)) return &.{};

    var out: std.ArrayList(DivergedEntry) = .empty;
    errdefer {
        for (out.items) |entry| {
            allocator.free(entry.session_id);
            allocator.free(entry.legacy_path);
        }
        out.deinit(allocator);
    }
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(allocator);

    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "diverged=")) continue;
        const text = line["diverged=".len..];
        const colon = std.mem.indexOfScalar(u8, text, ':') orelse continue;
        const sid = text[0..colon];
        const legacy_path = text[colon + 1 ..];
        if (SessionId.fromSlice(sid) == null or legacy_path.len == 0 or seen.contains(sid)) continue;
        const owned_sid = try allocator.dupe(u8, sid);
        errdefer allocator.free(owned_sid);
        const owned_path = try allocator.dupe(u8, legacy_path);
        errdefer allocator.free(owned_path);
        try out.ensureUnusedCapacity(allocator, 1);
        try seen.put(allocator, owned_sid, {});
        out.appendAssumeCapacity(.{ .session_id = owned_sid, .legacy_path = owned_path });
    }
    return out.toOwnedSlice(allocator);
}

pub fn divergedLegacyPath(allocator: std.mem.Allocator, target_sessions_root: []const u8, session_id: []const u8) error{OutOfMemory}!?[]u8 {
    if (SessionId.fromSlice(session_id) == null) return null;
    const path_z = try std.fmt.allocPrintSentinel(allocator, "{s}/{s}", .{ target_sessions_root, STATE_FILE_NAME }, 0);
    defer allocator.free(path_z);
    const bytes = (try readSmallFile(allocator, path_z, MAX_STATE_BYTES)) orelse return null;
    defer allocator.free(bytes);

    var lines = std.mem.splitScalar(u8, bytes, '\n');
    const schema = lines.next() orelse return null;
    if (!std.mem.eql(u8, schema, STATE_SCHEMA)) return null;

    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "diverged=")) continue;
        const text = line["diverged=".len..];
        const colon = std.mem.indexOfScalar(u8, text, ':') orelse continue;
        if (!std.mem.eql(u8, text[0..colon], session_id)) continue;
        const legacy_path = text[colon + 1 ..];
        if (legacy_path.len == 0) continue;
        return try allocator.dupe(u8, legacy_path);
    }
    return null;
}

fn parseDivergedLine(allocator: std.mem.Allocator, list: *std.ArrayList(DivergedEntry), text: []const u8) error{OutOfMemory}!void {
    const colon = std.mem.indexOfScalar(u8, text, ':') orelse return;
    const sid = text[0..colon];
    const path = text[colon + 1 ..];
    if (SessionId.fromSlice(sid) == null or path.len == 0) return;
    const owned_sid = try allocator.dupe(u8, sid);
    errdefer allocator.free(owned_sid);
    const owned_path = try allocator.dupe(u8, path);
    errdefer allocator.free(owned_path);
    try list.append(allocator, .{ .session_id = owned_sid, .legacy_path = owned_path });
}

fn parseSignatureLine(allocator: std.mem.Allocator, map: *SignatureMap, text: []const u8) error{OutOfMemory}!void {
    var parts = std.mem.splitScalar(u8, text, ':');
    const sid = parts.next() orelse return;
    const size_text = parts.next() orelse return;
    const tail_text = parts.next() orelse return;
    if (SessionId.fromSlice(sid) == null or map.contains(sid)) return;
    const size = std.fmt.parseInt(u64, size_text, 10) catch return;
    const tail = std.fmt.parseInt(u64, tail_text, 16) catch return;
    const key = try allocator.dupe(u8, sid);
    errdefer allocator.free(key);
    try map.put(allocator, key, .{ .size = size, .tail = tail });
}

fn parseRetryLine(allocator: std.mem.Allocator, list: *std.ArrayList(RetryEntry), text: []const u8) error{OutOfMemory}!void {
    const colon = std.mem.indexOfScalar(u8, text, ':') orelse return;
    const signature = std.fmt.parseInt(u64, text[0..colon], 16) catch return;
    const path = text[colon + 1 ..];
    if (path.len == 0) return;
    const owned = try allocator.dupe(u8, path);
    errdefer allocator.free(owned);
    try list.append(allocator, .{ .signature = signature, .path = owned });
}

fn writeState(allocator: std.mem.Allocator, target_sessions_root: []const u8, record: StateRecord) error{ OutOfMemory, WriteFailed }!void {
    return writeStateWithPreserve(allocator, target_sessions_root, record, false);
}

fn updateStateForLegacy(allocator: std.mem.Allocator, target_sessions_root: []const u8, record: StateRecord) error{ OutOfMemory, WriteFailed }!void {
    return writeStateWithPreserve(allocator, target_sessions_root, record, true);
}

fn isStateSectionFieldLine(line: []const u8) bool {
    return std.mem.startsWith(u8, line, "fingerprint=") or
        std.mem.startsWith(u8, line, "notified_unmoved=") or
        std.mem.startsWith(u8, line, "notified_diverged=") or
        std.mem.startsWith(u8, line, "sig=") or
        std.mem.startsWith(u8, line, "retry=") or
        std.mem.startsWith(u8, line, "diverged=");
}

fn writeStateWithPreserve(
    allocator: std.mem.Allocator,
    target_sessions_root: []const u8,
    record: StateRecord,
    preserve_others: bool,
) error{ OutOfMemory, WriteFailed }!void {
    if (std.mem.indexOfScalar(u8, record.legacy, '\n') != null) return error.WriteFailed;
    const final_z = try std.fmt.allocPrintSentinel(allocator, "{s}/{s}", .{ target_sessions_root, STATE_FILE_NAME }, 0);
    defer allocator.free(final_z);
    const existing_bytes: ?[]u8 = if (preserve_others) try readSmallFile(allocator, final_z, MAX_STATE_BYTES) else null;
    defer if (existing_bytes) |b| allocator.free(b);

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    out.writer.print(
        STATE_SCHEMA ++ "\nlegacy={s}\nfingerprint={x:0>16}\nnotified_unmoved={x:0>16}\nnotified_diverged={x:0>16}\n",
        .{ record.legacy, record.fingerprint, record.notified_unmoved, record.notified_diverged },
    ) catch return error.OutOfMemory;
    for (record.signatures) |entry| {
        out.writer.print("sig={s}:{d}:{x:0>16}\n", .{ entry.session_id, entry.signature.size, entry.signature.tail }) catch return error.OutOfMemory;
    }
    for (record.failed) |entry| {
        if (!isUnreadableSourceFailure(entry)) continue;
        const path = entry.source_path.?;
        if (std.mem.indexOfScalar(u8, path, '\n') != null) continue;
        out.writer.print("retry={x:0>16}:{s}\n", .{ retrySignature(path), path }) catch return error.OutOfMemory;
    }
    for (record.diverged) |entry| {
        if (SessionId.fromSlice(entry.session_id) == null) continue;
        if (std.mem.indexOfScalar(u8, entry.legacy_path, '\n') != null) continue;
        out.writer.print("diverged={s}:{s}\n", .{ entry.session_id, entry.legacy_path }) catch return error.OutOfMemory;
    }
    if (existing_bytes) |prior| {
        var lines = std.mem.splitScalar(u8, prior, '\n');
        if (lines.next()) |schema| if (std.mem.eql(u8, schema, STATE_SCHEMA)) {
            var seen: [MAX_STATE_LEGACY_ROOTS][]const u8 = undefined;
            var seen_count: usize = 1;
            seen[0] = record.legacy;
            var copying = false;
            while (lines.next()) |line| {
                if (line.len == 0) continue;
                if (std.mem.startsWith(u8, line, "legacy=")) {
                    const sec = line["legacy=".len..];
                    var dup = sec.len == 0 or seen_count >= MAX_STATE_LEGACY_ROOTS;
                    if (!dup) for (seen[0..seen_count]) |prev| {
                        if (std.mem.eql(u8, prev, sec)) {
                            dup = true;
                            break;
                        }
                    };
                    if (dup or out.written().len + line.len + 1 > MAX_STATE_BYTES) {
                        copying = false;
                        continue;
                    }
                    seen[seen_count] = sec;
                    seen_count += 1;
                    copying = true;
                    out.writer.print("{s}\n", .{line}) catch return error.OutOfMemory;
                } else if (copying and isStateSectionFieldLine(line)) {
                    if (out.written().len + line.len + 1 > MAX_STATE_BYTES) {
                        copying = false;
                        continue;
                    }
                    out.writer.print("{s}\n", .{line}) catch return error.OutOfMemory;
                }
            }
        };
    }
    const bytes = out.written();
    const seq = staging_seq.fetchAdd(1, .monotonic);
    const tmp_z = try std.fmt.allocPrintSentinel(allocator, "{s}/{s}.{d}-{d}.tmp", .{ target_sessions_root, STATE_FILE_NAME, platform_process.currentPid(), seq }, 0);
    defer allocator.free(tmp_z);

    const fd = pfs.open(tmp_z.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .NOFOLLOW = true }, @as(std.c.mode_t, 0o600));
    if (fd < 0) return error.WriteFailed;
    var installed = false;
    defer if (!installed) {
        pfs.unlinkPath(tmp_z.ptr) catch {};
    };
    {
        defer pfs.close(fd);
        writeAllChecked(fd, bytes) catch return error.WriteFailed;
        pfs.fsyncChecked(fd) catch return error.WriteFailed;
    }
    if (pfs.renameReplace(tmp_z.ptr, final_z.ptr) != 0) return error.WriteFailed;
    installed = true;
}

fn readSmallFile(allocator: std.mem.Allocator, path_z: [:0]const u8, max_bytes: usize) error{OutOfMemory}!?[]u8 {
    const fd = pfs.openReadSharedNoFollow(path_z.ptr);
    if (fd < 0) return null;
    defer pfs.close(fd);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var buf: [4096]u8 = undefined;
    while (true) {
        const n = pfs.read(fd, &buf);
        if (n < 0) {
            if (!is_windows and pfs.lastErrnoIs(.INTR)) continue;
            out.deinit(allocator);
            return null;
        }
        if (n == 0) break;
        try out.appendSlice(allocator, buf[0..@intCast(n)]);
        if (out.items.len > max_bytes) {
            out.deinit(allocator);
            return null;
        }
    }
    return try out.toOwnedSlice(allocator);
}

const HASH_SEED_V2: u64 = 0x2026_1227_0000_0002;

const LegacyFingerprint = struct { value: u64, unreadable: bool = false };

fn legacyFingerprint(allocator: std.mem.Allocator, legacy_state_root: []const u8) error{OutOfMemory}!LegacyFingerprint {
    var unreadable = false;
    var hasher = std.hash.Wyhash.init(HASH_SEED_V2);
    const projects = try std.fmt.allocPrint(allocator, "{s}/projects", .{legacy_state_root});
    defer allocator.free(projects);
    const cwd_hashes = try listNoting(allocator, projects, &unreadable);
    defer freeStringSlice(allocator, cwd_hashes);
    sortNames(cwd_hashes);
    for (cwd_hashes) |cwd_hash| {
        if (!isSafeDirComponent(cwd_hash)) continue;
        hasher.update(cwd_hash);
        hasher.update("/");
        const proj_dir = try std.fmt.allocPrintSentinel(allocator, "{s}/{s}", .{ projects, cwd_hash }, 0);
        defer allocator.free(proj_dir);
        const is_file = if (pfs.statNoFollow(proj_dir.ptr)) |st| st.kind == .regular else |_| false;
        if (!is_file) try fingerprintSessionEntries(allocator, &hasher, proj_dir, &unreadable);
    }
    hasher.update("\x00agentcore\x00");
    const agentcore = try std.fmt.allocPrint(allocator, "{s}/agentcore/sessions", .{legacy_state_root});
    defer allocator.free(agentcore);
    try fingerprintSessionEntries(allocator, &hasher, agentcore, &unreadable);
    return .{ .value = hasher.final() | 1, .unreadable = unreadable };
}

fn fingerprintSessionEntries(allocator: std.mem.Allocator, hasher: *std.hash.Wyhash, dir: []const u8, unreadable: *bool) error{OutOfMemory}!void {
    const names = try listNoting(allocator, dir, unreadable);
    defer freeStringSlice(allocator, names);
    sortNames(names);
    var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    var transcript_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    for (names) |name| {
        if (SessionId.fromSlice(name) == null) continue;
        hasher.update(name);
        const path_z = std.fmt.bufPrintZ(&path_buf, "{s}/{s}", .{ dir, name }) catch {
            hasher.update("?");
            continue;
        };
        const st = pfs.statNoFollowByHandle(path_z.ptr) catch |err| {
            if (err != error.NotFound) unreadable.* = true;
            hasher.update("?");
            continue;
        };
        hashStat(hasher, st);
        if (st.kind != .directory) continue;
        const transcript_z = std.fmt.bufPrintZ(&transcript_buf, "{s}/transcript.jsonl", .{path_z}) catch continue;
        const tr_st = pfs.statNoFollowByHandle(transcript_z.ptr) catch |err| {
            if (err != error.NotFound) unreadable.* = true;
            continue;
        };
        hashStat(hasher, tr_st);
        const goal_z = std.fmt.bufPrintZ(&transcript_buf, "{s}/goal.json", .{path_z}) catch continue;
        if (pfs.statNoFollowByHandle(goal_z.ptr)) |goal_st| {
            hasher.update("\x00goal\x00");
            hashStat(hasher, goal_st);
        } else |err| {
            if (err != error.NotFound) unreadable.* = true;
        }
    }
}

fn hashStat(hasher: *std.hash.Wyhash, st: pfs.PathStat) void {
    hasher.update(@tagName(st.kind));
    hasher.update(std.mem.asBytes(&st.size));
    hasher.update(std.mem.asBytes(&st.modified_ns));
    hasher.update(std.mem.asBytes(&st.changed_ns));
    hasher.update(std.mem.asBytes(&st.inode));
}

fn sortNames(names: [][]u8) void {
    std.sort.heap([]u8, names, {}, struct {
        fn lt(_: void, a: []u8, b: []u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lt);
}

comptime {
    if (!builtin.is_test and (MigrationTargetCheck.BUDGET_MS != 1000 or UNMOVED_BUDGET_MS != 100))
        @compileError("the time limits widened for tests must not reach a product build");
}

pub const Unmoved = enum { some, none, unknown };

pub const UNMOVED_BUDGET_MS: u64 = if (builtin.is_test) 60_000 else 100;

pub fn unmovedSessions(legacy_state_root: []const u8, sessions_root: []const u8, budget_ms: u64) Unmoved {
    const search: UnmovedSearch = .{
        .legacy_root = legacy_state_root,
        .sessions_root = sessions_root,
        .deadline = util_time.nowMs() + @as(i64, @intCast(budget_ms)),
    };
    return search.run() catch .unknown;
}

const UnmovedSearch = struct {
    legacy_root: []const u8,
    sessions_root: []const u8,
    deadline: i64,

    const Failure = error{ OutOfTime, Unreadable };
    const PathBuffer = [std.fs.max_path_bytes + 1]u8;

    fn run(self: *const UnmovedSearch) Failure!Unmoved {
        var projects_buf: PathBuffer = undefined;
        var projects = try openListing(try pathZ(&projects_buf, "{s}/projects", .{self.legacy_root})) orelse return .none;
        defer pdir.close(&projects);
        while (pdir.next(&projects)) |project| {
            try self.checkTime();
            if (!isSafeDirComponent(project.name)) continue;
            var hash_buf: [256]u8 = undefined;
            const cwd_hash = std.fmt.bufPrint(&hash_buf, "{s}", .{project.name}) catch return error.Unreadable;
            var sessions_buf: PathBuffer = undefined;
            const project_path = try pathZ(&sessions_buf, "{s}/projects/{s}", .{ self.legacy_root, cwd_hash });
            const st = pfs.statNoFollow(project_path.ptr) catch return error.Unreadable;
            if (st.kind != .directory) continue;
            var sessions = try openListing(project_path) orelse continue;
            defer pdir.close(&sessions);
            while (pdir.next(&sessions)) |entry| {
                try self.checkTime();
                const id = SessionId.fromSlice(entry.name) orelse continue;
                if (transcript.isSessionDeleted(self.sessions_root, id.asSlice())) continue;
                if (try hasConversation(self.legacy_root, cwd_hash, &id) and !try self.wasMoved(cwd_hash, &id)) return .some;
            }
        }
        return .none;
    }

    fn wasMoved(self: *const UnmovedSearch, cwd_hash: []const u8, id: *const SessionId) Failure!bool {
        if (try hasConversation(self.sessions_root, cwd_hash, id)) return true;
        var projects_buf: PathBuffer = undefined;
        var projects = try openListing(try pathZ(&projects_buf, "{s}/projects", .{self.sessions_root})) orelse return false;
        defer pdir.close(&projects);
        while (pdir.next(&projects)) |project| {
            try self.checkTime();
            if (isSafeDirComponent(project.name) and try hasConversation(self.sessions_root, project.name, id)) return true;
        }
        return false;
    }

    fn checkTime(self: *const UnmovedSearch) Failure!void {
        if (util_time.nowMs() >= self.deadline) return error.OutOfTime;
    }

    fn openListing(path: [:0]const u8) Failure!?pdir.Iter {
        return pdir.open(path.ptr) orelse if (pfs.presence(path.ptr) == .absent) null else error.Unreadable;
    }

    fn pathZ(buf: *PathBuffer, comptime format: []const u8, args: anytype) Failure![:0]const u8 {
        return std.fmt.bufPrintZ(buf, format, args) catch error.Unreadable;
    }

    fn hasConversation(root: []const u8, cwd_hash: []const u8, id: *const SessionId) Failure!bool {
        var buf: PathBuffer = undefined;
        for ([_][]const u8{ "meta.json", "transcript.jsonl" }) |name| {
            const path = try pathZ(&buf, "{s}/projects/{s}/{s}/{s}", .{ root, cwd_hash, id.asSlice(), name });
            switch (pfs.presence(path.ptr)) {
                .present => return true,
                .absent => {},
                .unknown => return error.Unreadable,
            }
        }
        return false;
    }
};

pub fn migrate(
    allocator: std.mem.Allocator,
    source_state_dir: []const u8,
    target_sessions_root: []const u8,
    options: MigrateOptions,
) error{OutOfMemory}!MigrateReport {
    return migrateWithBlobSplit(allocator, source_state_dir, target_sessions_root, options, null);
}

fn migrateWithBlobSplit(
    allocator: std.mem.Allocator,
    source_state_dir: []const u8,
    target_sessions_root: []const u8,
    options: MigrateOptions,
    blob_failed_start: ?*usize,
) error{OutOfMemory}!MigrateReport {
    var builder: ReportBuilder = .{ .allocator = allocator };
    errdefer builder.deinit();

    if (source_state_dir.len == 0 or target_sessions_root.len == 0) {
        return builder.finish();
    }
    if (!options.legacy_blobs_only and std.mem.eql(u8, source_state_dir, target_sessions_root)) {
        return builder.finish();
    }

    var migration_lock: ?MigrationLock = null;
    defer if (migration_lock) |*l| l.release();

    if (!options.dry_run) {
        migration_lock = MigrationLock.tryAcquire(allocator, target_sessions_root) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.WouldBlock => {
                builder.lock_contended = true;
                return builder.finish();
            },
            error.Unwritable => {
                builder.target_unwritable = true;
                return builder.finish();
            },
        };
        builder.cleaned_stale_staging = try cleanStaleStagingDirs(allocator, target_sessions_root);
    }

    if (!options.legacy_blobs_only) {
        try migrateProjectsDir(allocator, &builder, source_state_dir, target_sessions_root, options);
    }
    if (blob_failed_start) |slot| slot.* = builder.failed.items.len;
    try migrateLegacyAgentcoreBlobs(allocator, &builder, source_state_dir, target_sessions_root, options);
    if (!options.dry_run and !options.legacy_blobs_only and !builder.source_unreadable and !builder.compare_incomplete and builder.skipped_locked.items.len == 0 and !builder.target_unwritable) {
        pruneStaleDeletedMarkers(allocator, source_state_dir, target_sessions_root) catch {};
    }

    return builder.finish();
}

const DELETED_MARKER_TTL_NS: i128 = 30 * std.time.ns_per_day;

fn pruneStaleDeletedMarkers(
    allocator: std.mem.Allocator,
    legacy_state_root: []const u8,
    target_sessions_root: []const u8,
) error{OutOfMemory}!void {
    const markers_dir = try std.fmt.allocPrint(allocator, "{s}/" ++ transcript.DELETED_MARKERS_DIR, .{target_sessions_root});
    defer allocator.free(markers_dir);
    var unreadable = false;
    const names = try listNoting(allocator, markers_dir, &unreadable);
    defer freeStringSlice(allocator, names);
    if (names.len == 0) return;

    var target_index = try buildTargetSessionIndex(allocator, target_sessions_root);
    defer target_index.deinit(allocator);
    var legacy_index = try buildTargetSessionIndex(allocator, legacy_state_root);
    defer legacy_index.deinit(allocator);

    const ttl_ns: i128 = if (builtin.is_test)
        testing_hooks.deleted_marker_ttl_ns_override orelse DELETED_MARKER_TTL_NS
    else
        DELETED_MARKER_TTL_NS;
    const now_ns = util_time.nowWallNs();

    for (names) |name| {
        if (!isMigratableSessionName(name)) continue;
        if (target_index.map.contains(name) or legacy_index.map.contains(name)) continue;
        const legacy_blob_z = try std.fmt.allocPrintSentinel(allocator, "{s}/agentcore/sessions/{s}", .{ legacy_state_root, name }, 0);
        defer allocator.free(legacy_blob_z);
        if (pfs.exists(legacy_blob_z.ptr)) continue;

        const marker_z = try std.fmt.allocPrintSentinel(allocator, "{s}/{s}", .{ markers_dir, name }, 0);
        defer allocator.free(marker_z);
        const st = pfs.statNoFollow(marker_z.ptr) catch continue;
        if (st.kind != .regular) continue;
        if (now_ns - st.modified_ns < ttl_ns) continue;
        pfs.unlinkPath(marker_z.ptr) catch {};
    }
}

pub fn migrateSingleSession(
    allocator: std.mem.Allocator,
    source_session_dir: []const u8,
    target_sessions_root: []const u8,
    target_cwd_hash: []const u8,
    sid: SessionId,
) SingleMigrateError!SingleMigrateResult {
    if (source_session_dir.len == 0 or target_sessions_root.len == 0 or !isSafeDirComponent(target_cwd_hash)) {
        return error.UnsafeSource;
    }

    const dst_project_dir = try std.fmt.allocPrint(allocator, "{s}/projects/{s}", .{ target_sessions_root, target_cwd_hash });
    defer allocator.free(dst_project_dir);
    const dst_dir_z = try std.fmt.allocPrintSentinel(allocator, "{s}/{s}", .{ dst_project_dir, sid.bytes[0..] }, 0);
    defer allocator.free(dst_dir_z);

    if (inspectTarget(dst_dir_z) == .payload) return .already_present;

    const src_z = try allocator.dupeZ(u8, source_session_dir);
    defer allocator.free(src_z);
    const src_st = pfs.statNoFollow(src_z.ptr) catch return error.UnsafeSource;
    if (src_st.kind != .directory) return error.UnsafeSource;

    transcript.checkWritableFormat(source_session_dir, allocator) catch |err| return switch (err) {
        error.UnsupportedTranscriptFormat => error.UnsupportedFormat,
        error.OutOfMemory => error.OutOfMemory,
        error.MetaTooLarge, error.InvalidMeta, error.OpenFailed, error.ReadFailed => error.UnsafeSource,
    };

    var migration_lock = MigrationLock.tryAcquire(allocator, target_sessions_root) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.WouldBlock => error.MigrationLockBusy,
        error.Unwritable => error.TargetUnwritable,
    };
    defer migration_lock.release();
    if (transcript.isSessionDeleted(target_sessions_root, sid.asSlice())) return error.UnsafeSource;

    const target_state = inspectTarget(dst_dir_z);
    switch (target_state) {
        .payload => return .already_present,
        .occupied, .unreadable => return error.TargetUnwritable,
        .absent, .no_payload => {},
    }

    var src_lock = try probeAndHoldSourceLock(allocator, source_session_dir, false);
    defer src_lock.release();
    switch (src_lock) {
        .locked => return error.SessionLocked,
        .unsafe => return error.UnsafeSource,
        .no_lock, .unlocked, .held => {},
    }

    var dst_lock: session_lock.SessionLock = .{};
    defer dst_lock.release();
    if (target_state == .no_payload) {
        dst_lock = session_lock.SessionLock.acquire(dst_dir_z) catch |err| return switch (err) {
            error.SessionAlreadyOpen, error.HandoffInProgress => error.SessionLocked,
            error.AccessDenied => error.TargetUnwritable,
            else => error.UnsafeSource,
        };
        publishMigrating(&dst_lock);
    }

    const placed = placeSessionCopy(allocator, .{
        .source_session_dir = source_session_dir,
        .dst_project_dir = dst_project_dir,
        .dst_session_z = dst_dir_z,
        .session_id = sid.asSlice(),
        .source_has_no_lock = src_lock == .no_lock,
        .heal = target_state == .no_payload,
        .dst_lock = &dst_lock,
        .hook_target_root = target_sessions_root,
    }) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.SymlinkRejected, error.HardlinkRejected, error.UnsupportedFileKind => error.UnsafeSource,
        error.ChecksumMismatch => error.ChecksumMismatch,
        error.TargetMkdirFailed, error.StagingMkdirFailed => error.TargetUnwritable,
        error.TargetCleanupFailed => error.RenameFailed,
        error.OpenedWhileMoving => switch (try probeAndHoldSourceLock(allocator, source_session_dir, true)) {
            .locked => error.SessionLocked,
            else => error.MigrationLockBusy,
        },
        else => error.CopyFailed,
    };
    return switch (placed) {
        .moved => switch (try withdrawIfDeleted(allocator, target_sessions_root, dst_dir_z, sid.asSlice())) {
            .no => .migrated,
            .withdrawn => error.UnsafeSource,
            .left_in_place => error.RenameFailed,
        },
        .already_exists => .already_present,
        .failed_keep_staging, .failed_cleanup => error.RenameFailed,
    };
}

pub const moving_elsewhere = "saved sessions are being moved to the shared directory; try again in a moment";

pub const ResumeWait = struct {
    limit_ms: i64 = LIMIT_MS,
    waiting: ?*const fn () void = null,

    pub const LIMIT_MS: i64 = 10_000;
    pub const HOST_LIMIT_MS: i64 = 2_000;
    const RETRY_MS: i64 = 100;
    const TELL_AFTER_MS: i64 = 1_000;

    fn limit(self: ResumeWait) i64 {
        if (builtin.is_test) if (resume_testing.limit_ms) |ms| return ms;
        return self.limit_ms;
    }
};

pub const resume_testing = if (builtin.is_test) struct {
    pub var limit_ms: ?i64 = null;
    pub var before_retry: ?*const fn () void = null;
    pub var once_it_stays: ?*const fn () void = null;
} else struct {};

pub const ResumePlace = union(enum) {
    shared,
    stays: SingleMigrateError,
};

pub fn moveForResume(
    allocator: std.mem.Allocator,
    source_session_dir: []const u8,
    target_sessions_root: []const u8,
    target_cwd_hash: []const u8,
    sid: SessionId,
    wait: ResumeWait,
) error{ SessionLocked, MigrationLockBusy, UnsupportedFormat, SessionDeleted, OutOfMemory }!ResumePlace {
    const started = util_time.nowMs();
    var told = false;
    while (true) {
        const failure = if (migrateSingleSession(allocator, source_session_dir, target_sessions_root, target_cwd_hash, sid)) |_| return .shared else |err| err;
        switch (failure) {
            error.SessionLocked, error.UnsupportedFormat, error.OutOfMemory => |err| return err,
            error.MigrationLockBusy => {
                const waited = util_time.nowMs() - started;
                const left = wait.limit() - waited;
                if (left <= 0) return error.MigrationLockBusy;
                if (!told and waited >= ResumeWait.TELL_AFTER_MS) {
                    told = true;
                    if (wait.waiting) |tell| tell();
                }
                util_time.sleepMs(@intCast(@min(left, ResumeWait.RETRY_MS)));
                if (builtin.is_test) if (resume_testing.before_retry) |hook| hook();
            },
            error.TargetUnwritable, error.UnsafeSource, error.ChecksumMismatch, error.CopyFailed, error.RenameFailed => {
                if (transcript.isSessionDeleted(target_sessions_root, sid.asSlice())) return error.SessionDeleted;
                const target = try std.fmt.allocPrintSentinel(allocator, "{s}/projects/{s}/{s}", .{ target_sessions_root, target_cwd_hash, sid.asSlice() }, 0);
                defer allocator.free(target);
                if (inspectTarget(target) == .payload) return .shared;
                if (builtin.is_test) if (resume_testing.once_it_stays) |hook| hook();
                return .{ .stays = failure };
            },
        }
    }
}

pub const LeftInPlace = struct {
    sessions_root: []const u8,
    shared_dir: []const u8,
    current_dir: ?[]const u8 = null,
    raw_cwd: ?[]const u8 = null,
    session_id: ?SessionId = null,

    pub fn confirm(self: LeftInPlace) error{ MigrationLockBusy, TranscriptNotFound }!void {
        if (self.session_id) |sid| {
            if (transcript.isSessionDeleted(self.sessions_root, sid.asSlice())) return error.TranscriptNotFound;
        }
        if (isMoverActive(self.sessions_root) or sessionDirHasPayload(self.shared_dir)) return error.MigrationLockBusy;
        const cwd = self.raw_cwd orelse return;
        const sid = self.session_id orelse return;
        const hashes = transcript.sessionCwdHashes(std.heap.page_allocator, cwd) catch return error.MigrationLockBusy;
        if (self.hasCandidatePayload(hashes, sid)) return error.MigrationLockBusy;
    }

    fn hasCandidatePayload(self: LeftInPlace, hashes: transcript.CwdHashes, sid: SessionId) bool {
        var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
        if (std.fmt.bufPrint(&dir_buf, "{s}/projects/{s}/{s}", .{ self.sessions_root, hashes.canonical[0..], sid.asSlice() })) |dir| {
            if (!self.isCurrentDir(dir) and sessionDirHasPayload(dir)) return true;
        } else |_| {
            return true;
        }
        for (hashes.legacySlice()) |legacy_hash| {
            if (std.fmt.bufPrint(&dir_buf, "{s}/projects/{s}/{s}", .{ self.sessions_root, legacy_hash[0..], sid.asSlice() })) |dir| {
                if (!self.isCurrentDir(dir) and sessionDirHasPayload(dir)) return true;
            } else |_| {
                return true;
            }
        }
        return false;
    }

    fn isCurrentDir(self: LeftInPlace, candidate: []const u8) bool {
        const current = self.current_dir orelse return false;
        return std.mem.eql(u8, candidate, current);
    }
};

fn isMoverActive(sessions_root: []const u8) bool {
    var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const path = std.fmt.bufPrintZ(&path_buf, "{s}/{s}", .{ sessions_root, MIGRATION_LOCK_NAME }) catch return false;
    var fd = pfs.open(path.ptr, .{ .ACCMODE = .RDWR, .NOFOLLOW = true, .CLOEXEC = true }, 0);
    if (fd < 0) fd = pfs.open(path.ptr, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true, .CLOEXEC = true }, 0);
    if (fd < 0) return false;
    defer pfs.close(fd);
    pfs.tryLockShared(fd) catch |err| return err == error.WouldBlock;
    pfs.unlock(fd);
    return false;
}

fn hasLockFile(session_dir: []const u8) bool {
    var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const path = std.fmt.bufPrintZ(&path_buf, "{s}/{s}", .{ session_dir, session_lock.FILE_NAME }) catch return false;
    return pfs.exists(path.ptr);
}

pub const MutationRoots = struct {
    sessions_root: []const u8,
    legacy_root: ?[]const u8 = null,
};

pub fn renameSessionMigrating(
    allocator: std.mem.Allocator,
    roots: MutationRoots,
    cwd: []const u8,
    id: SessionId,
    custom_title: []const u8,
    reason_out: ?*?[]const u8,
) transcript.MetaMutationError!void {
    try transcript.validateCustomTitle(custom_title);
    const dir = try sessionDirForMutation(allocator, roots, cwd, id, reason_out);
    defer allocator.free(dir);
    try transcript.renameSessionDir(allocator, dir, custom_title);
}

pub fn setArchivedMigrating(
    allocator: std.mem.Allocator,
    roots: MutationRoots,
    cwd: []const u8,
    id: SessionId,
    archived: bool,
    reason_out: ?*?[]const u8,
) transcript.MetaMutationError!void {
    const dir = try sessionDirForMutation(allocator, roots, cwd, id, reason_out);
    defer allocator.free(dir);
    try transcript.setArchivedDir(allocator, dir, archived);
}

pub fn migrationFailureReason(err: SingleMigrateError) []const u8 {
    return switch (err) {
        error.SessionLocked => "the saved session is open in another process, so it could not be moved to the shared sessions directory",
        error.MigrationLockBusy => "another process is moving saved sessions to the shared sessions directory; retry in a moment",
        error.UnsupportedFormat => "the saved session was written by a newer metacodes and cannot be moved",
        error.TargetUnwritable => "the shared sessions directory is not writable, so the saved session could not be moved there",
        error.UnsafeSource => "the saved session contains a symbolic link, a hard-linked file or another unsupported file, so it could not be moved",
        error.ChecksumMismatch => "a tool result of the saved session failed its checksum, so it could not be moved",
        error.CopyFailed, error.RenameFailed => "the saved session could not be copied to the shared sessions directory",
        error.OutOfMemory => "out of memory while moving the saved session",
    };
}

fn sessionDirForMutation(
    allocator: std.mem.Allocator,
    roots: MutationRoots,
    cwd: []const u8,
    id: SessionId,
    reason_out: ?*?[]const u8,
) transcript.MetaMutationError![]u8 {
    if (reason_out) |out| out.* = null;
    const sessions_root: transcript.StateRoot = .{ .path = roots.sessions_root };
    const legacy_root: ?transcript.StateRoot = if (roots.legacy_root) |l| .{ .path = l } else null;
    const found = (try transcript.resolveExistingSessionDirWithLegacyRoot(allocator, sessions_root, legacy_root, cwd, id)) orelse
        return transcript.sessionDir(allocator, sessions_root, cwd, id);
    if (!found.is_legacy_root) return found.path;
    defer found.deinit(allocator);
    if (session_handoff.isReservedForOther(found.path, &.{})) return error.HandoffInProgress;
    try transcript.checkWritableFormat(found.path, allocator);
    const canonical_hash = try transcript.sessionCwdHash(allocator, cwd);
    _ = migrateSingleSession(allocator, found.path, roots.sessions_root, canonical_hash[0..], id) catch |err| {
        if (transcript.isSessionDeleted(roots.sessions_root, id.asSlice())) return error.NotFound;
        if (reason_out) |out| out.* = migrationFailureReason(err);
        return switch (err) {
            error.SessionLocked => error.SessionOpen,
            error.MigrationLockBusy => error.LockBusy,
            error.UnsupportedFormat => error.UnsupportedTranscriptFormat,
            error.TargetUnwritable => error.AccessDenied,
            error.OutOfMemory => error.OutOfMemory,
            error.UnsafeSource, error.ChecksumMismatch, error.CopyFailed, error.RenameFailed => error.WriteFailed,
        };
    };
    return transcript.sessionDirForHash(allocator, sessions_root, canonical_hash[0..], id);
}

const TargetState = enum { absent, payload, no_payload, occupied, unreadable };

fn inspectTarget(dst_z: [:0]const u8) TargetState {
    const st = pfs.statNoFollow(dst_z.ptr) catch |err| return switch (err) {
        error.NotFound => .absent,
        error.Unavailable => .unreadable,
    };
    if (st.kind != .directory) return .occupied;
    return if (sessionDirHasPayload(dst_z)) .payload else .no_payload;
}

fn sessionDirHasPayload(dir: []const u8) bool {
    var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    if (std.fmt.bufPrintZ(&path_buf, "{s}/meta.json", .{dir})) |meta_z| {
        if (pfs.exists(meta_z.ptr)) return true;
    } else |_| {}
    if (std.fmt.bufPrintZ(&path_buf, "{s}/transcript.jsonl", .{dir})) |tr_z| {
        if (pfs.exists(tr_z.ptr)) return true;
    } else |_| {}
    return false;
}

const PlaceRequest = struct {
    source_session_dir: []const u8,
    dst_project_dir: []const u8,
    dst_session_z: [:0]const u8,
    session_id: []const u8,
    source_has_no_lock: bool,
    heal: bool,
    dst_lock: *session_lock.SessionLock,
    hook_target_root: ?[]const u8 = null,
    tracker: ?*ProgressTracker = null,
    failed_source: ?*FailedSource = null,
};

const PlaceError = CopyError || error{ TargetMkdirFailed, StagingMkdirFailed, StagingSyncFailed, TargetCleanupFailed, OpenedWhileMoving };

const PlaceOutcome = union(enum) {
    moved: CopyStats,
    already_exists,
    failed_keep_staging,
    failed_cleanup,
};

fn placeErrorReason(err: PlaceError) []const u8 {
    return switch (err) {
        error.TargetMkdirFailed => "target_mkdir_failed",
        error.StagingMkdirFailed => "staging_mkdir_failed",
        error.StagingSyncFailed => "fsync_failed",
        error.TargetCleanupFailed => "target_cleanup_failed",
        error.OpenedWhileMoving => "opened_while_moving",
        error.SymlinkRejected => "symlink_rejected",
        error.HardlinkRejected => "hardlink_rejected",
        error.UnsupportedFileKind => "unsupported_file_kind",
        error.ChecksumMismatch => "checksum_mismatch",
        error.MaxDepthExceeded => "max_depth_exceeded",
        error.OpenFailed => "open_failed",
        error.ReadFailed => "read_failed",
        error.WriteFailed => "write_failed",
        error.NoSpace => "no_space",
        error.SyncFailed => "sync_failed",
        error.StatFailed => "stat_failed",
        error.VerifyFailed => "verify_failed",
        error.OutOfMemory => "out_of_memory",
    };
}

const FREE_SPACE_HEADROOM_BYTES: u64 = 1024 * 1024;

fn measureTreeBytes(allocator: std.mem.Allocator, dir_path: []const u8, depth: u32) error{OutOfMemory}!u64 {
    if (depth > MAX_WALK_DEPTH) return 0;
    const entries = try listEntryNames(allocator, dir_path);
    defer freeStringSlice(allocator, entries);
    var total: u64 = 0;
    for (entries) |name| {
        if (!isSafeDirComponent(name) or isSkippedSessionEntry(depth, name) or isStagingTempName(name)) continue;
        const child_z = try std.fmt.allocPrintSentinel(allocator, "{s}/{s}", .{ dir_path, name }, 0);
        defer allocator.free(child_z);
        const st = pfs.statNoFollow(child_z.ptr) catch continue;
        switch (st.kind) {
            .regular => total +|= st.size,
            .directory => total +|= try measureTreeBytes(allocator, child_z, depth + 1),
            else => {},
        }
    }
    return total;
}

fn checkTargetFreeSpace(allocator: std.mem.Allocator, src_dir: []const u8, dst_project_dir: []const u8) CopyError!void {
    const dst_project_z = try allocator.dupeZ(u8, dst_project_dir);
    defer allocator.free(dst_project_z);
    const available: u64 = if (builtin.is_test and testing_hooks.available_disk_bytes_override != null)
        testing_hooks.available_disk_bytes_override.?
    else
        pfs.freeDiskBytes(dst_project_z.ptr) orelse return;
    const needed = (try measureTreeBytes(allocator, src_dir, 0)) +| FREE_SPACE_HEADROOM_BYTES;
    if (available < needed) return error.NoSpace;
}

fn placeSessionCopy(allocator: std.mem.Allocator, req: PlaceRequest) PlaceError!PlaceOutcome {
    util_fs.mkdirParents(req.dst_project_dir) catch return error.TargetMkdirFailed;
    try checkTargetFreeSpace(allocator, req.source_session_dir, req.dst_project_dir);
    const staging_z = try makeStagingPathZ(allocator, req.dst_project_dir, req.session_id);
    defer allocator.free(staging_z);
    if (pfs.mkdir(staging_z.ptr, 0o700) != 0) return error.StagingMkdirFailed;

    var keep_staging = false;
    defer if (!keep_staging) {
        util_fs.removeTreeNoFollow(allocator, staging_z, .{ .max_depth = MAX_WALK_DEPTH + 4 }) catch {};
    };

    if (builtin.is_test) {
        if (req.hook_target_root) |root| if (testing_hooks.after_staging_created) |hook| hook(staging_z, root);
    }

    var stats: CopyStats = .{ .tracker = req.tracker, .failed_source = req.failed_source };
    try copyTreeValidated(allocator, req.source_session_dir, staging_z, "", 0, false, &stats);
    if (req.heal) {
        if (builtin.is_test) if (testing_hooks.before_target_replace) |hook| hook(req.dst_session_z);
        try mergeMissingTree(allocator, req.dst_session_z, staging_z, "", 0, &stats);
    }
    fsyncDirectory(allocator, staging_z) catch return error.StagingSyncFailed;
    if (req.source_has_no_lock and hasLockFile(req.source_session_dir)) return error.OpenedWhileMoving;

    if (req.heal) {
        req.dst_lock.release();
        util_fs.removeTreeNoFollow(allocator, req.dst_session_z, .{ .max_depth = MAX_WALK_DEPTH + 4 }) catch return error.TargetCleanupFailed;
    }

    switch (renameDirNoReplaceWithRetry(staging_z, req.dst_session_z)) {
        .moved => {
            keep_staging = true;
            fsyncDirectory(allocator, req.dst_project_dir) catch {};
            return .{ .moved = stats };
        },
        .already_exists => return .already_exists,
        .failed_keep_staging => {
            keep_staging = true;
            return .failed_keep_staging;
        },
        .failed_cleanup => return .failed_cleanup,
    }
}

fn cleanStaleStagingDirs(allocator: std.mem.Allocator, target_sessions_root: []const u8) error{OutOfMemory}!usize {
    const projects_dir = try std.fmt.allocPrint(allocator, "{s}/projects", .{target_sessions_root});
    defer allocator.free(projects_dir);

    const cwd_hashes = try listSubdirNames(allocator, projects_dir);
    defer freeStringSlice(allocator, cwd_hashes);

    var cleaned: usize = 0;
    for (cwd_hashes) |cwd_hash| {
        if (!isSafeDirComponent(cwd_hash)) continue;
        const proj_dir = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ projects_dir, cwd_hash });
        defer allocator.free(proj_dir);
        cleaned += try session_copy.removeAbandoned(allocator, proj_dir);
        const entries = try listEntryNames(allocator, proj_dir);
        defer freeStringSlice(allocator, entries);
        for (entries) |name| {
            if (std.mem.startsWith(u8, name, STAGING_PREFIX)) {
                const stale_path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ proj_dir, name });
                defer allocator.free(stale_path);
                util_fs.removeTreeNoFollow(allocator, stale_path, .{ .max_depth = MAX_WALK_DEPTH + 4 }) catch |err| {
                    log.warn("session_migrate", "failed to clean stale staging dir {s}: {s}", .{ stale_path, @errorName(err) });
                    continue;
                };
                cleaned += 1;
                continue;
            }
            if (SessionId.fromSlice(name) == null) continue;
            const session_dir_z = try std.fmt.allocPrintSentinel(allocator, "{s}/{s}", .{ proj_dir, name }, 0);
            defer allocator.free(session_dir_z);
            if (try isEmptyDirectory(allocator, session_dir_z)) {
                if (pfs.rmdir(session_dir_z.ptr) == 0) {
                    cleaned += 1;
                    continue;
                }
            }
            cleaned += try cleanSessionTempFiles(allocator, session_dir_z);
        }
    }
    return cleaned;
}

fn cleanSessionTempFiles(allocator: std.mem.Allocator, session_dir: []const u8) error{OutOfMemory}!usize {
    const blobs_dir = try std.fmt.allocPrint(allocator, "{s}/tool-results/sha256", .{session_dir});
    defer allocator.free(blobs_dir);
    const dirs = [_][]const u8{ session_dir, blobs_dir };
    for (dirs) |dir| {
        if (try hasStagingTempFile(allocator, dir)) break;
    } else return 0;
    var held = session_lock.SessionLock.acquireWith(session_dir, .{ .wait_ms = 0 }) catch return 0;
    defer held.release();
    publishMigrating(&held);
    var cleaned: usize = 0;
    for (dirs) |dir| cleaned += try cleanStaleTempFiles(allocator, dir);
    return cleaned;
}

fn hasStagingTempFile(allocator: std.mem.Allocator, dir: []const u8) error{OutOfMemory}!bool {
    const names = try listEntryNames(allocator, dir);
    defer freeStringSlice(allocator, names);
    for (names) |name| if (isStagingTempName(name)) return true;
    return false;
}

fn isStagingTempName(name: []const u8) bool {
    if (!std.mem.endsWith(u8, name, ".tmp")) return false;
    return std.mem.startsWith(u8, name, STAGING_PREFIX ++ "blob-") or std.mem.startsWith(u8, name, STAGING_PREFIX ++ "file-");
}

fn cleanStaleTempFiles(allocator: std.mem.Allocator, dir: []const u8) error{OutOfMemory}!usize {
    const names = try listEntryNames(allocator, dir);
    defer freeStringSlice(allocator, names);
    var cleaned: usize = 0;
    for (names) |name| {
        if (!isStagingTempName(name)) continue;
        const stale_z = try std.fmt.allocPrintSentinel(allocator, "{s}/{s}", .{ dir, name }, 0);
        defer allocator.free(stale_z);
        const st = pfs.statNoFollow(stale_z.ptr) catch continue;
        if (st.kind != .regular) continue;
        pfs.unlinkPath(stale_z.ptr) catch |err| {
            log.warn("session_migrate", "failed to clean stale staging file {s}: {s}", .{ stale_z, @errorName(err) });
            continue;
        };
        cleaned += 1;
    }
    return cleaned;
}

const DirClassification = enum {
    empty_or_lock_only,
    anomalous,
    valid_with_meta,
    valid_missing_meta,
};

fn classifySourceSessionDir(allocator: std.mem.Allocator, session_dir: []const u8, unreadable: *bool) error{OutOfMemory}!DirClassification {
    const names = try listNoting(allocator, session_dir, unreadable);
    defer freeStringSlice(allocator, names);

    if (names.len == 0) return .empty_or_lock_only;
    for (names) |name| {
        if (!isOccupancyFile(name)) break;
    } else return .empty_or_lock_only;

    var has_meta = false;
    var has_transcript = false;
    for (names) |name| {
        if (std.mem.eql(u8, name, "meta.json")) has_meta = true;
        if (std.mem.eql(u8, name, "transcript.jsonl")) has_transcript = true;
    }
    if (!has_meta and !has_transcript) return .anomalous;
    if (!has_meta) return .valid_missing_meta;
    return .valid_with_meta;
}

const Candidate = struct {
    cwd_hash: []u8,
    name: []u8,
};

fn freeCandidates(allocator: std.mem.Allocator, candidates: *std.ArrayList(Candidate)) void {
    for (candidates.items) |c| {
        allocator.free(c.cwd_hash);
        allocator.free(c.name);
    }
    candidates.deinit(allocator);
}

fn isMigratableSessionName(name: []const u8) bool {
    const parsed_id = SessionId.fromSlice(name) orelse return false;
    return !std.mem.eql(u8, &parsed_id.bytes, &SessionId.single.bytes);
}

fn migrateProjectsDir(
    allocator: std.mem.Allocator,
    builder: *ReportBuilder,
    source_state_dir: []const u8,
    target_sessions_root: []const u8,
    options: MigrateOptions,
) error{OutOfMemory}!void {
    const src_projects = try std.fmt.allocPrint(allocator, "{s}/projects", .{source_state_dir});
    defer allocator.free(src_projects);

    const cwd_hashes = try listNoting(allocator, src_projects, &builder.source_unreadable);
    defer freeStringSlice(allocator, cwd_hashes);

    var candidates: std.ArrayList(Candidate) = .empty;
    defer freeCandidates(allocator, &candidates);

    for (cwd_hashes) |cwd_hash| {
        if (!isSafeDirComponent(cwd_hash)) continue;
        const src_proj_dir = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ src_projects, cwd_hash });
        defer allocator.free(src_proj_dir);
        const src_proj_z = try allocator.dupeZ(u8, src_proj_dir);
        defer allocator.free(src_proj_z);
        const proj_st = pfs.statNoFollow(src_proj_z.ptr) catch |err| {
            if (err != error.NotFound) builder.source_unreadable = true;
            continue;
        };
        if (proj_st.kind != .directory and proj_st.kind != .symlink) continue;

        const session_names = try listNoting(allocator, src_proj_dir, &builder.source_unreadable);
        defer freeStringSlice(allocator, session_names);
        for (session_names) |name| {
            if (!isMigratableSessionName(name)) continue;
            if (proj_st.kind == .symlink) {
                if (transcript.isSessionDeleted(target_sessions_root, name)) continue;
                try builder.recordFailed(name, "project_dir_symlink");
                continue;
            }
            const owned_hash = try allocator.dupe(u8, cwd_hash);
            errdefer allocator.free(owned_hash);
            const owned_name = try allocator.dupe(u8, name);
            errdefer allocator.free(owned_name);
            try candidates.append(allocator, .{ .cwd_hash = owned_hash, .name = owned_name });
        }
    }

    if (candidates.items.len == 0) return;
    var target_index = try buildTargetSessionIndex(allocator, target_sessions_root);
    defer target_index.deinit(allocator);

    var tracker_storage: ProgressTracker = undefined;
    const tracker: ?*ProgressTracker = if (options.progress) |p| blk: {
        tracker_storage = .{ .progress = p, .total = candidates.items.len };
        break :blk &tracker_storage;
    } else null;
    if (tracker) |t| t.atSession(0);
    for (candidates.items, 0..) |candidate, index| {
        try migrateCandidate(allocator, builder, src_projects, target_sessions_root, candidate.cwd_hash, candidate.name, options, tracker, &target_index);
        if (tracker) |t| t.atSession(index + 1);
    }
}

const TargetSessionIndex = struct {
    map: std.StringHashMapUnmanaged(std.ArrayList([]u8)) = .empty,

    fn deinit(self: *TargetSessionIndex, a: std.mem.Allocator) void {
        var it = self.map.iterator();
        while (it.next()) |e| {
            a.free(e.key_ptr.*);
            for (e.value_ptr.items) |h| a.free(h);
            e.value_ptr.deinit(a);
        }
        self.map.deinit(a);
    }

    fn record(self: *TargetSessionIndex, a: std.mem.Allocator, sid: []const u8, cwd_hash: []const u8) error{OutOfMemory}!void {
        const h = try a.dupe(u8, cwd_hash);
        errdefer a.free(h);
        const gop = try self.map.getOrPut(a, sid);
        if (!gop.found_existing) {
            gop.key_ptr.* = a.dupe(u8, sid) catch |err| {
                self.map.removeByPtr(gop.key_ptr);
                return err;
            };
            gop.value_ptr.* = .empty;
        }
        try gop.value_ptr.append(a, h);
    }
};

fn buildTargetSessionIndex(a: std.mem.Allocator, target_root: []const u8) error{OutOfMemory}!TargetSessionIndex {
    var index: TargetSessionIndex = .{};
    errdefer index.deinit(a);
    var pbuf: [std.fs.max_path_bytes + 1]u8 = undefined;
    var dbuf: [std.fs.max_path_bytes + 1]u8 = undefined;
    var sbuf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const root_z = std.fmt.bufPrintZ(&pbuf, "{s}/projects", .{target_root}) catch return index;
    var proj_iter = pdir.open(root_z.ptr) orelse return index;
    defer pdir.close(&proj_iter);
    while (pdir.next(&proj_iter)) |proj| {
        if (!isSafeDirComponent(proj.name)) continue;
        const proj_z = std.fmt.bufPrintZ(&dbuf, "{s}/{s}", .{ root_z, proj.name }) catch continue;
        if ((pfs.statNoFollow(proj_z.ptr) catch continue).kind != .directory) continue;
        var sess_iter = pdir.open(proj_z.ptr) orelse continue;
        defer pdir.close(&sess_iter);
        while (pdir.next(&sess_iter)) |sess| {
            if (!isMigratableSessionName(sess.name)) continue;
            const sess_z = std.fmt.bufPrintZ(&sbuf, "{s}/{s}", .{ proj_z, sess.name }) catch continue;
            if ((pfs.statNoFollow(sess_z.ptr) catch continue).kind != .directory or !sessionDirHasPayload(sess_z)) continue;
            try index.record(a, sess.name, proj.name);
        }
    }
    return index;
}

const DeletedWhileMoving = enum { no, withdrawn, left_in_place };

fn withdrawIfDeleted(allocator: std.mem.Allocator, sessions_root: []const u8, dst_session_dir: []const u8, name: []const u8) error{OutOfMemory}!DeletedWhileMoving {
    if (!transcript.isSessionDeleted(sessions_root, name)) return .no;
    const id = SessionId.fromSlice(name) orelse return .no;
    transcript.withdrawUnopenedCopy(allocator, dst_session_dir, id) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        log.warn("session_migrate", "session {s} was deleted while it was being moved, and its new copy could not be taken back: {s}", .{ name, @errorName(err) });
        return .left_in_place;
    };
    return .withdrawn;
}

fn migrateCandidate(
    allocator: std.mem.Allocator,
    builder: *ReportBuilder,
    src_projects: []const u8,
    target_sessions_root: []const u8,
    cwd_hash: []const u8,
    name: []const u8,
    options: MigrateOptions,
    tracker: ?*ProgressTracker,
    target_index: *TargetSessionIndex,
) error{OutOfMemory}!void {
    if (transcript.isSessionDeleted(target_sessions_root, name)) {
        builder.skipped_deleted += 1;
        return;
    }

    const src_session_dir = try std.fmt.allocPrint(allocator, "{s}/{s}/{s}", .{ src_projects, cwd_hash, name });
    defer allocator.free(src_session_dir);
    const src_session_z = try allocator.dupeZ(u8, src_session_dir);
    defer allocator.free(src_session_z);
    const st = pfs.statNoFollow(src_session_z.ptr) catch |err| {
        if (err != error.NotFound) builder.source_unreadable = true;
        return;
    };
    if (st.kind != .directory) {
        if (st.kind == .symlink) try builder.recordFailed(name, "symlink_rejected");
        return;
    }

    const class = try classifySourceSessionDir(allocator, src_session_dir, &builder.source_unreadable);
    switch (class) {
        .empty_or_lock_only => {
            builder.skipped_empty += 1;
            return;
        },
        .anomalous => {
            log.warn("session_migrate", "preserving non-empty anomalous directory without meta.json/transcript.jsonl: {s}", .{src_session_dir});
            try builder.recordAnomalous(name, src_session_dir, "missing_meta_and_transcript");
            return;
        },
        .valid_with_meta, .valid_missing_meta => {},
    }

    const dst_proj_dir = try std.fmt.allocPrint(allocator, "{s}/projects/{s}", .{ target_sessions_root, cwd_hash });
    defer allocator.free(dst_proj_dir);
    const dst_session_z = try std.fmt.allocPrintSentinel(allocator, "{s}/{s}", .{ dst_proj_dir, name }, 0);
    defer allocator.free(dst_session_z);

    if (target_index.map.get(name)) |slot| {
        return refreshFromLegacy(allocator, builder, target_sessions_root, name, src_session_dir, slot.items, options, tracker);
    }

    const target_state = inspectTarget(dst_session_z);
    switch (target_state) {
        .payload => return refreshFromLegacy(allocator, builder, target_sessions_root, name, src_session_dir, &.{cwd_hash}, options, tracker),
        .occupied => return builder.recordFailed(name, "target_occupied"),
        .unreadable => return builder.recordFailed(name, "target_stat_failed"),
        .absent, .no_payload => {},
    }

    var src_lock = try probeAndHoldSourceLock(allocator, src_session_dir, options.dry_run);
    defer src_lock.release();
    switch (src_lock) {
        .locked => return builder.recordLocked(name),
        .unsafe => return builder.recordFailed(name, "unsafe_source_lock"),
        .no_lock, .unlocked, .held => {},
    }

    if (options.dry_run) {
        var stats: CopyStats = .{ .tracker = tracker };
        copyTreeValidated(allocator, src_session_dir, "", "", 0, true, &stats) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return builder.recordFailed(name, copyErrorReason(err));
        };
        try builder.recordMigrated(name, stats);
        if (class == .valid_missing_meta) try builder.recordMissingMeta(name);
        return;
    }

    var failed_source: FailedSource = .{};
    var dst_lock: session_lock.SessionLock = .{};
    defer dst_lock.release();
    if (target_state == .no_payload) {
        dst_lock = session_lock.SessionLock.acquire(dst_session_z) catch |err| return switch (err) {
            error.SessionAlreadyOpen, error.HandoffInProgress => builder.recordLocked(name),
            else => builder.recordFailed(name, "target_lock_failed"),
        };
        publishMigrating(&dst_lock);
    }

    const placed = placeSessionCopy(allocator, .{
        .source_session_dir = src_session_dir,
        .dst_project_dir = dst_proj_dir,
        .dst_session_z = dst_session_z,
        .session_id = name,
        .source_has_no_lock = src_lock == .no_lock,
        .heal = target_state == .no_payload,
        .dst_lock = &dst_lock,
        .tracker = tracker,
        .failed_source = &failed_source,
    }) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        if (err == error.OpenedWhileMoving) return builder.recordLocked(name);
        return builder.recordFailedAt(name, placeErrorReason(err), failed_source.get());
    };
    switch (placed) {
        .moved => |stats| {
            switch (try withdrawIfDeleted(allocator, target_sessions_root, dst_session_z, name)) {
                .no => {},
                .withdrawn => {
                    builder.skipped_deleted += 1;
                    return;
                },
                .left_in_place => return builder.recordFailed(name, "deleted_while_moving"),
            }
            try target_index.record(allocator, name, cwd_hash);
            try builder.recordMigrated(name, stats);
            if (class == .valid_missing_meta) try builder.recordMissingMeta(name);
        },
        .already_exists => builder.skipped_existing += 1,
        .failed_keep_staging => try builder.recordFailed(name, "rename_sharing_violation"),
        .failed_cleanup => try builder.recordFailed(name, "rename_failed"),
    }
}

const Relation = enum { not_comparable, identical, source_extends, target_extends, diverged };

fn publishMigrating(held: *const session_lock.SessionLock) void {
    held.publish(&.{ .phase = .{ .busy = .migrating }, .phase_wall_ns = util_time.nowWallNs() }) catch |err|
        log.warn("session_migrate", "the session lock does not say that the session is being moved: {s}", .{@errorName(err)});
}

const RefreshResult = struct {
    kind: enum { skipped, refreshed, diverged, locked, failed, not_comparable },
    signature: ?TranscriptSignature = null,
};

fn refreshFromLegacy(
    allocator: std.mem.Allocator,
    builder: *ReportBuilder,
    target_sessions_root: []const u8,
    name: []const u8,
    src_session_dir: []const u8,
    target_hashes: []const []const u8,
    options: MigrateOptions,
    tracker: ?*ProgressTracker,
) error{OutOfMemory}!void {
    if (options.dry_run) {
        builder.skipped_existing += 1;
        return;
    }
    const signature = try legacyTranscriptSignature(allocator, src_session_dir);
    if (signature) |sig| if (options.known_signatures) |known| if (known.get(name)) |previous| {
        if (previous.size == sig.size and previous.tail == sig.tail) {
            builder.skipped_existing += 1;
            return builder.recordSignature(name, sig);
        }
    };

    var any_refreshed = false;
    var any_diverged = false;
    var any_locked = false;
    var any_failed = false;
    var all_comparable = true;
    var final_sig = signature;
    for (target_hashes) |h| {
        const dst_z = try std.fmt.allocPrintSentinel(allocator, "{s}/projects/{s}/{s}", .{ target_sessions_root, h, name }, 0);
        defer allocator.free(dst_z);
        const res = try refreshOneCopy(allocator, builder, name, src_session_dir, dst_z, tracker);
        switch (res.kind) {
            .skipped => {},
            .refreshed => any_refreshed = true,
            .diverged => any_diverged = true,
            .locked => any_locked = true,
            .failed => any_failed = true,
            .not_comparable => all_comparable = false,
        }
        if (res.signature) |sig| final_sig = sig;
    }
    if (any_refreshed) try builder.recordRefreshed(name);
    if (any_diverged) try builder.recordDiverged(name, src_session_dir);
    if (any_locked) try builder.recordLocked(name);
    if (!any_refreshed and !any_diverged and !any_locked and !any_failed) builder.skipped_existing += 1;
    if (!any_locked and !any_failed and all_comparable) {
        if (final_sig) |sig| try builder.recordSignature(name, sig);
    }
}

fn refreshOneCopy(
    allocator: std.mem.Allocator,
    builder: *ReportBuilder,
    name: []const u8,
    src_session_dir: []const u8,
    dst_session_dir: [:0]const u8,
    tracker: ?*ProgressTracker,
) error{OutOfMemory}!RefreshResult {
    switch (try compareTranscripts(allocator, src_session_dir, dst_session_dir)) {
        .not_comparable => return .{ .kind = .not_comparable },
        .target_extends => return .{ .kind = .skipped },
        .diverged => return .{ .kind = .diverged },
        .identical => if (!try goalShouldRefresh(allocator, src_session_dir, dst_session_dir, false)) return .{ .kind = .skipped },
        .source_extends => {},
    }

    var src_lock = try probeAndHoldSourceLock(allocator, src_session_dir, false);
    defer src_lock.release();
    switch (src_lock) {
        .locked => {
            builder.compare_incomplete = true;
            return .{ .kind = .locked };
        },
        .unsafe => {
            try builder.recordFailed(name, "unsafe_source_lock");
            return .{ .kind = .failed };
        },
        .no_lock, .unlocked, .held => {},
    }
    var dst_lock = session_lock.SessionLock.acquire(dst_session_dir) catch |err| {
        builder.compare_incomplete = true;
        return switch (err) {
            error.SessionAlreadyOpen, error.HandoffInProgress => .{ .kind = .locked },
            else => {
                try builder.recordFailed(name, "target_lock_failed");
                return .{ .kind = .failed };
            },
        };
    };
    defer dst_lock.release();
    publishMigrating(&dst_lock);
    const writer_lock_path = try std.fmt.allocPrint(allocator, "{s}/transcript.jsonl", .{dst_session_dir});
    defer allocator.free(writer_lock_path);
    var writer_lock = file_lock.acquire(writer_lock_path, .{}) catch |err| {
        builder.compare_incomplete = true;
        return switch (err) {
            error.LockBusy => .{ .kind = .locked },
            else => {
                try builder.recordFailed(name, "target_lock_failed");
                return .{ .kind = .failed };
            },
        };
    };
    defer writer_lock.release();

    const locked_signature = try legacyTranscriptSignature(allocator, src_session_dir);
    switch (try compareTranscripts(allocator, src_session_dir, dst_session_dir)) {
        .source_extends => {
            var stats: CopyStats = .{ .tracker = tracker };
            refreshSessionFiles(allocator, src_session_dir, dst_session_dir, &stats) catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                builder.compare_incomplete = true;
                try builder.recordFailed(name, copyErrorReason(err));
                return .{ .kind = .failed };
            };
            return .{ .kind = .refreshed, .signature = locked_signature };
        },
        .identical => {
            if (!try goalShouldRefresh(allocator, src_session_dir, dst_session_dir, false)) {
                return .{ .kind = .skipped, .signature = locked_signature };
            }
            var stats: CopyStats = .{ .tracker = tracker };
            if (builtin.is_test) if (testing_hooks.before_target_replace) |hook| hook(dst_session_dir);
            refreshGoal(allocator, src_session_dir, dst_session_dir, false, &stats) catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                builder.compare_incomplete = true;
                try builder.recordFailed(name, copyErrorReason(err));
                return .{ .kind = .failed };
            };
            fsyncDirectory(allocator, dst_session_dir) catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                builder.compare_incomplete = true;
                try builder.recordFailed(name, copyErrorReason(err));
                return .{ .kind = .failed };
            };
            return .{ .kind = .refreshed, .signature = locked_signature };
        },
        .diverged => return .{ .kind = .diverged, .signature = locked_signature },
        .target_extends => return .{ .kind = .skipped, .signature = locked_signature },
        .not_comparable => return .{ .kind = .not_comparable },
    }
}

const SIGNATURE_TAIL_BYTES: u64 = 4096;

fn legacyTranscriptSignature(allocator: std.mem.Allocator, session_dir: []const u8) error{OutOfMemory}!?TranscriptSignature {
    const path_z = try std.fmt.allocPrintSentinel(allocator, "{s}/transcript.jsonl", .{session_dir}, 0);
    defer allocator.free(path_z);
    const fd = pfs.openReadSharedNoFollow(path_z.ptr);
    if (fd < 0) return null;
    defer pfs.close(fd);
    const info = pfs.fileInfo(fd) catch return null;
    if (!info.is_regular) return null;
    const tail_len = @min(info.size, SIGNATURE_TAIL_BYTES);
    var buf: [SIGNATURE_TAIL_BYTES]u8 = undefined;
    if (tail_len > 0) {
        if (pfs.lseek(fd, @intCast(info.size - tail_len), .set) < 0) return null;
        if (!readExact(fd, buf[0..@intCast(tail_len)])) return null;
    }
    var hasher = std.hash.Wyhash.init(HASH_SEED_V2);
    hasher.update(buf[0..@intCast(tail_len)]);
    const goal_z = try std.fmt.allocPrintSentinel(allocator, "{s}/goal.json", .{session_dir}, 0);
    defer allocator.free(goal_z);
    if (try readSmallFile(allocator, goal_z, MAX_META_READ_BYTES)) |goal_bytes| {
        defer allocator.free(goal_bytes);
        hasher.update("\x00goal\x00");
        hasher.update(goal_bytes);
    }
    return .{ .size = info.size, .tail = hasher.final() };
}

fn compareTranscripts(allocator: std.mem.Allocator, src_session_dir: []const u8, dst_session_dir: []const u8) error{OutOfMemory}!Relation {
    const src_z = try std.fmt.allocPrintSentinel(allocator, "{s}/transcript.jsonl", .{src_session_dir}, 0);
    defer allocator.free(src_z);
    const dst_z = try std.fmt.allocPrintSentinel(allocator, "{s}/transcript.jsonl", .{dst_session_dir}, 0);
    defer allocator.free(dst_z);
    return compareFilePrefix(src_z, dst_z);
}

const COMPARE_CHUNK: usize = 16 * 1024;

fn compareFilePrefix(src_z: [:0]const u8, dst_z: [:0]const u8) Relation {
    const src_fd = pfs.openReadSharedNoFollow(src_z.ptr);
    if (src_fd < 0) return .not_comparable;
    defer pfs.close(src_fd);
    const dst_fd = pfs.openReadSharedNoFollow(dst_z.ptr);
    if (dst_fd < 0) return .not_comparable;
    defer pfs.close(dst_fd);
    const src_info = pfs.fileInfo(src_fd) catch return .not_comparable;
    const dst_info = pfs.fileInfo(dst_fd) catch return .not_comparable;
    if (!src_info.is_regular or !dst_info.is_regular) return .not_comparable;

    const common = @min(src_info.size, dst_info.size);
    var src_buf: [COMPARE_CHUNK]u8 = undefined;
    var dst_buf: [COMPARE_CHUNK]u8 = undefined;
    var compared: u64 = 0;
    var last_byte: u8 = '\n';
    while (compared < common) {
        const want: usize = @intCast(@min(@as(u64, COMPARE_CHUNK), common - compared));
        if (!readExact(src_fd, src_buf[0..want]) or !readExact(dst_fd, dst_buf[0..want])) return .not_comparable;
        if (!std.mem.eql(u8, src_buf[0..want], dst_buf[0..want])) return .diverged;
        last_byte = src_buf[want - 1];
        compared += want;
    }
    if (src_info.size == dst_info.size) return .identical;
    if (last_byte != '\n') return .diverged;
    return if (src_info.size > dst_info.size) .source_extends else .target_extends;
}

fn readExact(fd: pfs.Fd, buf: []u8) bool {
    var filled: usize = 0;
    while (filled < buf.len) {
        const n = pfs.read(fd, buf[filled..]);
        if (n < 0) {
            if (!is_windows and pfs.lastErrnoIs(.INTR)) continue;
            return false;
        }
        if (n == 0) return false;
        filled += @intCast(n);
    }
    return true;
}

fn refreshSessionFiles(allocator: std.mem.Allocator, src_dir: []const u8, dst_dir: []const u8, stats: *CopyStats) CopyError!void {
    const entries = try listEntryNames(allocator, src_dir);
    defer freeStringSlice(allocator, entries);
    sortNames(entries);

    for (entries) |name| {
        if (!isSafeDirComponent(name)) return error.UnsupportedFileKind;
        if (isSkippedSessionEntry(0, name)) continue;
        const src_child_z = try std.fmt.allocPrintSentinel(allocator, "{s}/{s}", .{ src_dir, name }, 0);
        defer allocator.free(src_child_z);
        const st = pfs.statNoFollow(src_child_z.ptr) catch return error.StatFailed;
        switch (st.kind) {
            .symlink => return error.SymlinkRejected,
            .other => return error.UnsupportedFileKind,
            .regular => {},
            .directory => {
                const dst_child = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ dst_dir, name });
                defer allocator.free(dst_child);
                const dst_child_z = try allocator.dupeZ(u8, dst_child);
                defer allocator.free(dst_child_z);
                if (pfs.mkdir(dst_child_z.ptr, 0o700) != 0 and !pfs.lastErrnoIs(.EXIST)) return error.WriteFailed;
                try mergeMissingTree(allocator, src_child_z, dst_child, name, 1, stats);
                try fsyncDirectory(allocator, dst_child);
            },
        }
    }

    for (entries) |name| {
        if (isSkippedSessionEntry(0, name) or std.mem.endsWith(u8, name, ".tmp")) continue;
        if (std.mem.eql(u8, name, "transcript.jsonl") or std.mem.eql(u8, name, "meta.json") or std.mem.eql(u8, name, "goal.json")) continue;
        const src_child_z = try std.fmt.allocPrintSentinel(allocator, "{s}/{s}", .{ src_dir, name }, 0);
        defer allocator.free(src_child_z);
        const st = pfs.statNoFollow(src_child_z.ptr) catch return error.StatFailed;
        if (st.kind != .regular) continue;
        const dst_child_z = try std.fmt.allocPrintSentinel(allocator, "{s}/{s}", .{ dst_dir, name }, 0);
        defer allocator.free(dst_child_z);
        if (!pfs.exists(dst_child_z.ptr)) {
            try installFileCopy(allocator, src_child_z, dst_dir, name, .no_replace, null, stats);
        } else if (compareFilePrefix(src_child_z, dst_child_z) == .source_extends) {
            try installFileCopy(allocator, src_child_z, dst_dir, name, .replace, null, stats);
        }
    }

    const src_transcript_z = try std.fmt.allocPrintSentinel(allocator, "{s}/transcript.jsonl", .{src_dir}, 0);
    defer allocator.free(src_transcript_z);
    if (builtin.is_test) if (testing_hooks.before_target_replace) |hook| hook(dst_dir);
    try installFileCopy(allocator, src_transcript_z, dst_dir, "transcript.jsonl", .replace, null, stats);
    try refreshMeta(allocator, src_dir, dst_dir, stats);
    try refreshGoal(allocator, src_dir, dst_dir, true, stats);
    try fsyncDirectory(allocator, dst_dir);
}

fn goalShouldRefresh(
    allocator: std.mem.Allocator,
    src_dir: []const u8,
    dst_dir: []const u8,
    allow_install_missing: bool,
) error{OutOfMemory}!bool {
    const src_goal_z = try std.fmt.allocPrintSentinel(allocator, "{s}/goal.json", .{src_dir}, 0);
    defer allocator.free(src_goal_z);
    const src_st = pfs.statNoFollow(src_goal_z.ptr) catch return false;
    if (src_st.kind != .regular) return false;
    const dst_goal_z = try std.fmt.allocPrintSentinel(allocator, "{s}/goal.json", .{dst_dir}, 0);
    defer allocator.free(dst_goal_z);
    const dst_st = pfs.statNoFollow(dst_goal_z.ptr) catch |err| return err == error.NotFound and allow_install_missing;
    if (dst_st.kind != .regular) return false;
    const src_bytes = (try readSmallFile(allocator, src_goal_z, MAX_META_READ_BYTES)) orelse return false;
    defer allocator.free(src_bytes);
    const dst_bytes = (try readSmallFile(allocator, dst_goal_z, MAX_META_READ_BYTES)) orelse return false;
    defer allocator.free(dst_bytes);
    if (std.mem.eql(u8, src_bytes, dst_bytes)) return false;
    var src_goal = goal_mod.decode(allocator, src_bytes) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return false;
    };
    defer src_goal.deinit(allocator);
    var dst_goal = goal_mod.decode(allocator, dst_bytes) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return true;
    };
    defer dst_goal.deinit(allocator);
    if (src_goal.updated_at_ms != dst_goal.updated_at_ms) return src_goal.updated_at_ms > dst_goal.updated_at_ms;
    return if (allow_install_missing) src_st.modified_ns >= dst_st.modified_ns else src_st.modified_ns > dst_st.modified_ns;
}

fn refreshGoal(
    allocator: std.mem.Allocator,
    src_dir: []const u8,
    dst_dir: []const u8,
    allow_install_missing: bool,
    stats: *CopyStats,
) CopyError!void {
    const src_goal_z = try std.fmt.allocPrintSentinel(allocator, "{s}/goal.json", .{src_dir}, 0);
    defer allocator.free(src_goal_z);
    const src_st = pfs.statNoFollow(src_goal_z.ptr) catch return;
    if (src_st.kind != .regular) return;
    const dst_goal_z = try std.fmt.allocPrintSentinel(allocator, "{s}/goal.json", .{dst_dir}, 0);
    defer allocator.free(dst_goal_z);
    if (!pfs.exists(dst_goal_z.ptr)) {
        if (allow_install_missing) {
            try installFileCopy(allocator, src_goal_z, dst_dir, "goal.json", .no_replace, null, stats);
        }
        return;
    }
    if (try goalShouldRefresh(allocator, src_dir, dst_dir, allow_install_missing)) {
        try installFileCopy(allocator, src_goal_z, dst_dir, "goal.json", .replace, null, stats);
    }
}

fn refreshMeta(allocator: std.mem.Allocator, src_dir: []const u8, dst_dir: []const u8, stats: *CopyStats) CopyError!void {
    const src_meta_z = try std.fmt.allocPrintSentinel(allocator, "{s}/meta.json", .{src_dir}, 0);
    defer allocator.free(src_meta_z);
    const dst_meta_z = try std.fmt.allocPrintSentinel(allocator, "{s}/meta.json", .{dst_dir}, 0);
    defer allocator.free(dst_meta_z);
    const src_st = pfs.statNoFollow(src_meta_z.ptr) catch return;
    if (src_st.kind != .regular) return;
    const dst_st = pfs.statNoFollow(dst_meta_z.ptr) catch {
        return installFileCopy(allocator, src_meta_z, dst_dir, "meta.json", .replace, null, stats);
    };
    const legacy_bytes = (try readSmallFile(allocator, src_meta_z, MAX_META_READ_BYTES)) orelse return error.ReadFailed;
    defer allocator.free(legacy_bytes);
    const shared_bytes = (try readSmallFile(allocator, dst_meta_z, MAX_META_READ_BYTES)) orelse {
        return installFileCopy(allocator, src_meta_z, dst_dir, "meta.json", .replace, null, stats);
    };
    defer allocator.free(shared_bytes);
    const merged = transcript.mergeRefreshedMeta(allocator, legacy_bytes, shared_bytes, src_st.modified_ns > dst_st.modified_ns) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidLegacyMeta, error.MetaTooLarge => return,
        error.InvalidSharedMeta => return installFileCopy(allocator, src_meta_z, dst_dir, "meta.json", .replace, null, stats),
    };
    defer allocator.free(merged);
    try installBytes(allocator, dst_dir, "meta.json", merged);
}

const MAX_META_READ_BYTES: usize = 1024 * 1024;

fn installBytes(allocator: std.mem.Allocator, dst_dir: []const u8, name: []const u8, bytes: []const u8) CopyError!void {
    const seq = staging_seq.fetchAdd(1, .monotonic);
    const tmp_z = try std.fmt.allocPrintSentinel(allocator, "{s}/" ++ STAGING_PREFIX ++ "file-{d}-{d}.tmp", .{ dst_dir, platform_process.currentPid(), seq }, 0);
    defer allocator.free(tmp_z);
    const final_z = try std.fmt.allocPrintSentinel(allocator, "{s}/{s}", .{ dst_dir, name }, 0);
    defer allocator.free(final_z);
    var unlink_tmp = true;
    defer if (unlink_tmp) {
        pfs.unlinkPath(tmp_z.ptr) catch {};
    };
    const fd = pfs.open(tmp_z.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true }, @as(std.c.mode_t, 0o600));
    if (fd < 0) return error.OpenFailed;
    {
        defer pfs.close(fd);
        try writeAllChecked(fd, bytes);
        pfs.fsyncChecked(fd) catch return error.SyncFailed;
    }
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    try verifyFileMatchesHashAndSize(tmp_z, bytes.len, hex[0..], null);
    if (pfs.renameReplace(tmp_z.ptr, final_z.ptr) != 0) return error.WriteFailed;
    unlink_tmp = false;
}

fn mergeMissingTree(
    allocator: std.mem.Allocator,
    src_dir: []const u8,
    dst_dir: []const u8,
    rel_prefix: []const u8,
    depth: u32,
    stats: *CopyStats,
) CopyError!void {
    if (depth > MAX_WALK_DEPTH) return error.MaxDepthExceeded;
    const entries = try listEntryNames(allocator, src_dir);
    defer freeStringSlice(allocator, entries);

    for (entries) |name| {
        if (!isSafeDirComponent(name)) return error.UnsupportedFileKind;
        if (isSkippedSessionEntry(depth, name) or isStagingTempName(name)) continue;
        const src_child_z = try std.fmt.allocPrintSentinel(allocator, "{s}/{s}", .{ src_dir, name }, 0);
        defer allocator.free(src_child_z);
        const dst_child = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ dst_dir, name });
        defer allocator.free(dst_child);
        const dst_child_z = try allocator.dupeZ(u8, dst_child);
        defer allocator.free(dst_child_z);
        const rel_path = if (rel_prefix.len == 0)
            try allocator.dupe(u8, name)
        else
            try std.fmt.allocPrint(allocator, "{s}/{s}", .{ rel_prefix, name });
        defer allocator.free(rel_path);

        const st = pfs.statNoFollow(src_child_z.ptr) catch return error.StatFailed;
        switch (st.kind) {
            .symlink => return error.SymlinkRejected,
            .other => return error.UnsupportedFileKind,
            .directory => {
                if (pfs.mkdir(dst_child_z.ptr, 0o700) != 0 and !pfs.lastErrnoIs(.EXIST)) return error.WriteFailed;
                try mergeMissingTree(allocator, src_child_z, dst_child, rel_path, depth + 1, stats);
                try fsyncDirectory(allocator, dst_child);
            },
            .regular => {
                if (pfs.exists(dst_child_z.ptr)) continue;
                try installFileCopy(allocator, src_child_z, dst_dir, name, .no_replace, expectedSha256BlobHex(rel_path), stats);
            },
        }
    }
}

const InstallMode = enum { replace, no_replace };

fn installFileCopy(
    allocator: std.mem.Allocator,
    src_z: [:0]const u8,
    dst_dir: []const u8,
    name: []const u8,
    mode: InstallMode,
    expected_blob_hex: ?[]const u8,
    stats: *CopyStats,
) CopyError!void {
    const seq = staging_seq.fetchAdd(1, .monotonic);
    const tmp_z = try std.fmt.allocPrintSentinel(allocator, "{s}/" ++ STAGING_PREFIX ++ "file-{d}-{d}.tmp", .{ dst_dir, platform_process.currentPid(), seq }, 0);
    defer allocator.free(tmp_z);
    const final_z = try std.fmt.allocPrintSentinel(allocator, "{s}/{s}", .{ dst_dir, name }, 0);
    defer allocator.free(final_z);
    var unlink_tmp = true;
    defer if (unlink_tmp) {
        pfs.unlinkPath(tmp_z.ptr) catch {};
    };

    const bytes = try copyAndVerifyRegularFile(src_z, tmp_z, expected_blob_hex, stats);
    switch (mode) {
        .replace => {
            if (pfs.renameReplace(tmp_z.ptr, final_z.ptr) != 0) return error.WriteFailed;
            unlink_tmp = false;
        },
        .no_replace => {
            const installed = pfs.installNoReplace(tmp_z.ptr, final_z.ptr) catch return error.WriteFailed;
            switch (installed) {
                .moved => unlink_tmp = false,
                .linked, .already_exists => {},
            }
            if (installed == .already_exists) return;
        },
    }
    stats.bytes_copied += bytes;
    if (expected_blob_hex != null) stats.blobs_copied += 1;
}

fn migrateLegacyAgentcoreBlobs(
    allocator: std.mem.Allocator,
    builder: *ReportBuilder,
    source_state_dir: []const u8,
    target_sessions_root: []const u8,
    options: MigrateOptions,
) error{OutOfMemory}!void {
    const legacy_root = try std.fmt.allocPrint(allocator, "{s}/agentcore/sessions", .{source_state_dir});
    defer allocator.free(legacy_root);

    const session_names = try listNoting(allocator, legacy_root, &builder.source_unreadable);
    defer freeStringSlice(allocator, session_names);

    for (session_names) |name| {
        if (!isMigratableSessionName(name)) continue;
        if (transcript.isSessionDeleted(target_sessions_root, name)) continue;

        const src_blobs_dir = try std.fmt.allocPrint(allocator, "{s}/{s}/tool-results/sha256", .{ legacy_root, name });
        defer allocator.free(src_blobs_dir);
        const src_blobs_z = try allocator.dupeZ(u8, src_blobs_dir);
        defer allocator.free(src_blobs_z);
        const st = pfs.statNoFollow(src_blobs_z.ptr) catch |err| {
            if (err != error.NotFound) builder.source_unreadable = true;
            continue;
        };
        if (st.kind != .directory) {
            if (st.kind == .symlink) try builder.recordFailed(name, "symlink_rejected");
            continue;
        }

        const blob_names = try listNoting(allocator, src_blobs_dir, &builder.source_unreadable);
        defer freeStringSlice(allocator, blob_names);
        if (blob_names.len == 0) continue;

        const resolved = try resolveCwdHashForLegacySession(
            allocator,
            name,
            options.session_cwd_map,
            target_sessions_root,
            source_state_dir,
        );
        defer if (resolved) |r| allocator.free(r.cwd_hash);
        const target = resolved orelse {
            try builder.recordOrphan(name);
            continue;
        };

        const dst_session_dir = try std.fmt.allocPrint(allocator, "{s}/projects/{s}/{s}", .{ target_sessions_root, target.cwd_hash, name });
        defer allocator.free(dst_session_dir);
        if (!options.legacy_blobs_only and !target.mapped and !sessionDirHasPayload(dst_session_dir)) continue;
        const dst_blobs_dir = try std.fmt.allocPrint(allocator, "{s}/tool-results/sha256", .{dst_session_dir});
        defer allocator.free(dst_blobs_dir);

        var stats: CopyStats = .{};
        var failed_reason: ?[]const u8 = null;

        for (blob_names) |blob_name| {
            const expected_hex = parseBlobHexName(blob_name) orelse {
                failed_reason = "invalid_blob_name";
                break;
            };
            const src_blob_path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ src_blobs_dir, blob_name });
            defer allocator.free(src_blob_path);
            const dst_blob_z = try std.fmt.allocPrintSentinel(allocator, "{s}/{s}", .{ dst_blobs_dir, blob_name }, 0);
            defer allocator.free(dst_blob_z);

            const copy_res = copySingleBlob(allocator, src_blob_path, dst_blobs_dir, dst_blob_z, expected_hex, options.dry_run, &stats) catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                failed_reason = copyErrorReason(err);
                break;
            };
            if (copy_res.copied) {
                stats.blobs_copied += 1;
                stats.bytes_copied += copy_res.bytes;
            }
        }

        if (failed_reason) |reason| {
            try builder.recordFailed(name, reason);
        } else if (stats.blobs_copied > 0) {
            try builder.recordMigrated(name, stats);
        }
    }
}

const ResolvedLegacyHash = struct {
    cwd_hash: []u8,
    mapped: bool,
};

fn resolveCwdHashForLegacySession(
    allocator: std.mem.Allocator,
    sid: []const u8,
    mappings: []const SessionCwdMapping,
    target_sessions_root: []const u8,
    source_state_dir: []const u8,
) error{OutOfMemory}!?ResolvedLegacyHash {
    for (mappings) |m| {
        if (std.mem.eql(u8, m.session_id, sid) and m.cwd.len > 0) {
            const h = try transcript.sessionCwdHash(allocator, m.cwd);
            return .{ .cwd_hash = try allocator.dupe(u8, h[0..]), .mapped = true };
        }
    }
    if (try findCwdHashInProjects(allocator, target_sessions_root, sid)) |found| return .{ .cwd_hash = found, .mapped = false };
    if (try findCwdHashInProjects(allocator, source_state_dir, sid)) |found| return .{ .cwd_hash = found, .mapped = false };
    return null;
}

fn findCwdHashInProjects(allocator: std.mem.Allocator, root: []const u8, sid: []const u8) error{OutOfMemory}!?[]u8 {
    const projects_dir = try std.fmt.allocPrint(allocator, "{s}/projects", .{root});
    defer allocator.free(projects_dir);
    const cwd_hashes = try listSubdirNames(allocator, projects_dir);
    defer freeStringSlice(allocator, cwd_hashes);
    for (cwd_hashes) |cwd_hash| {
        if (!isSafeDirComponent(cwd_hash)) continue;
        const candidate_z = try std.fmt.allocPrintSentinel(allocator, "{s}/{s}/{s}", .{ projects_dir, cwd_hash, sid }, 0);
        defer allocator.free(candidate_z);
        const st = pfs.statNoFollow(candidate_z.ptr) catch continue;
        if (st.kind == .directory) return try allocator.dupe(u8, cwd_hash);
    }
    return null;
}

const CopyError = error{
    SymlinkRejected,
    HardlinkRejected,
    UnsupportedFileKind,
    ChecksumMismatch,
    MaxDepthExceeded,
    OpenFailed,
    ReadFailed,
    WriteFailed,
    SyncFailed,
    StatFailed,
    VerifyFailed,
    NoSpace,
    OutOfMemory,
};

fn writeFailure() CopyError {
    return if (pfs.lastErrnoIsNoSpace()) error.NoSpace else error.WriteFailed;
}

fn copyErrorReason(err: CopyError) []const u8 {
    return switch (err) {
        error.SymlinkRejected => "symlink_rejected",
        error.HardlinkRejected => "hardlink_rejected",
        error.UnsupportedFileKind => "unsupported_file_kind",
        error.ChecksumMismatch => "checksum_mismatch",
        error.MaxDepthExceeded => "max_depth_exceeded",
        error.OpenFailed => "open_failed",
        error.ReadFailed => "read_failed",
        error.WriteFailed => "write_failed",
        error.NoSpace => "no_space",
        error.SyncFailed => "sync_failed",
        error.StatFailed => "stat_failed",
        error.VerifyFailed => "verify_failed",
        error.OutOfMemory => "out_of_memory",
    };
}

const CopyStats = struct {
    blobs_copied: usize = 0,
    bytes_copied: u64 = 0,
    files_cloned: usize = 0,
    tracker: ?*ProgressTracker = null,
    failed_source: ?*FailedSource = null,

    fn markSource(self: ?*CopyStats, path: []const u8) void {
        const stats = self orelse return;
        const site = stats.failed_source orelse return;
        site.set(path);
    }
};

const FailedSource = struct {
    buf: [std.fs.max_path_bytes]u8 = undefined,
    len: usize = 0,

    fn set(self: *FailedSource, path: []const u8) void {
        if (path.len > self.buf.len) return;
        @memcpy(self.buf[0..path.len], path);
        self.len = path.len;
    }

    fn get(self: *const FailedSource) ?[]const u8 {
        return if (self.len == 0) null else self.buf[0..self.len];
    }
};

fn isOccupancyFile(name: []const u8) bool {
    for ([_][]const u8{ session_lock.FILE_NAME, session_handoff.REQUEST_NAME, session_handoff.REPLY_NAME, session_copy.MARKER_NAME }) |occupancy_name| {
        if (std.mem.eql(u8, name, occupancy_name)) return true;
    }
    return false;
}

fn isSkippedSessionEntry(depth: u32, name: []const u8) bool {
    if (depth == 0) {
        if (isOccupancyFile(name)) return true;
        if (std.mem.eql(u8, name, "transcript.jsonl.lock")) return true;
        if (std.mem.startsWith(u8, name, ".deleting-")) return true;
    }
    return false;
}

fn copyTreeValidated(
    allocator: std.mem.Allocator,
    src_dir: []const u8,
    dst_dir: []const u8,
    rel_prefix: []const u8,
    depth: u32,
    dry_run: bool,
    stats: *CopyStats,
) CopyError!void {
    if (depth > MAX_WALK_DEPTH) return error.MaxDepthExceeded;

    var unreadable = false;
    const entries = try listNoting(allocator, src_dir, &unreadable);
    defer freeStringSlice(allocator, entries);
    if (unreadable) {
        CopyStats.markSource(stats, src_dir);
        return error.ReadFailed;
    }

    for (entries) |name| {
        if (!isSafeDirComponent(name)) return error.UnsupportedFileKind;
        if (isSkippedSessionEntry(depth, name)) continue;

        const src_child = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ src_dir, name });
        defer allocator.free(src_child);
        const src_child_z = try allocator.dupeZ(u8, src_child);
        defer allocator.free(src_child_z);
        const rel_path = if (rel_prefix.len == 0)
            try allocator.dupe(u8, name)
        else
            try std.fmt.allocPrint(allocator, "{s}/{s}", .{ rel_prefix, name });
        defer allocator.free(rel_path);

        const st = pfs.statNoFollow(src_child_z.ptr) catch {
            CopyStats.markSource(stats, src_child);
            return error.StatFailed;
        };
        switch (st.kind) {
            .symlink => return error.SymlinkRejected,
            .directory => {
                if (dry_run) {
                    try copyTreeValidated(allocator, src_child, "", rel_path, depth + 1, true, stats);
                } else {
                    const dst_child = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ dst_dir, name });
                    defer allocator.free(dst_child);
                    const dst_child_z = try allocator.dupeZ(u8, dst_child);
                    defer allocator.free(dst_child_z);
                    if (pfs.mkdir(dst_child_z.ptr, 0o700) != 0 and !pfs.lastErrnoIs(.EXIST)) {
                        return error.WriteFailed;
                    }
                    try copyTreeValidated(allocator, src_child, dst_child, rel_path, depth + 1, false, stats);
                    try fsyncDirectory(allocator, dst_child);
                }
            },
            .regular => {
                const expected_blob_hex = expectedSha256BlobHex(rel_path);
                const dst_child_z: ?[:0]u8 = if (dry_run)
                    null
                else
                    try std.fmt.allocPrintSentinel(allocator, "{s}/{s}", .{ dst_dir, name }, 0);
                defer if (dst_child_z) |z| allocator.free(z);

                const bytes = try copyAndVerifyRegularFile(src_child_z, dst_child_z, expected_blob_hex, stats);
                stats.bytes_copied += bytes;
                if (expected_blob_hex != null) stats.blobs_copied += 1;
            },
            .other => return error.UnsupportedFileKind,
        }
    }
}

const CLONE_MIN_BYTES: u64 = 256 * 1024;

fn cloneAllowed() bool {
    if (builtin.is_test and (testing_hooks.clone_disabled or testing_hooks.write_override != null)) return false;
    return true;
}

fn copyAndVerifyRegularFile(
    src_z: [:0]const u8,
    dst_z_opt: ?[:0]const u8,
    expected_blob_hex: ?[]const u8,
    stats: ?*CopyStats,
) CopyError!u64 {
    const src_fd = pfs.openReadSharedNoFollow(src_z.ptr);
    if (src_fd < 0) {
        CopyStats.markSource(stats, src_z);
        return error.OpenFailed;
    }
    defer pfs.close(src_fd);
    pfs.makeCloseOnExec(src_fd) catch return error.OpenFailed;

    const src_info = pfs.fileInfo(src_fd) catch {
        CopyStats.markSource(stats, src_z);
        return error.StatFailed;
    };
    if (!src_info.is_regular) return error.UnsupportedFileKind;
    if (src_info.link_count != 1) return error.HardlinkRejected;

    var dst_fd: pfs.Fd = pfs.invalid_fd;
    defer if (dst_fd != pfs.invalid_fd) pfs.close(dst_fd);
    var cloned = false;

    if (dst_z_opt) |dst_z| {
        if (src_info.size >= CLONE_MIN_BYTES and cloneAllowed()) switch (pfs.cloneFileNoReplace(src_fd, dst_z.ptr, 0o600)) {
            .cloned => |fd| {
                dst_fd = fd;
                cloned = true;
            },
            .already_exists => return error.OpenFailed,
            .unsupported => {},
        };
        if (!cloned) {
            dst_fd = pfs.open(dst_z.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true }, @as(std.c.mode_t, 0o600));
            if (dst_fd < 0) return if (pfs.lastErrnoIsNoSpace()) error.NoSpace else error.OpenFailed;
        }
        pfs.makeCloseOnExec(dst_fd) catch return error.OpenFailed;
    }

    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    var buf: [64 * 1024]u8 = undefined;
    var total_bytes: u64 = 0;
    while (true) {
        const n = pfs.read(src_fd, &buf);
        if (n < 0) {
            if (!is_windows and pfs.lastErrnoIs(.INTR)) continue;
            CopyStats.markSource(stats, src_z);
            return error.ReadFailed;
        }
        if (n == 0) break;
        const count: usize = @intCast(n);
        const chunk = buf[0..count];
        hasher.update(chunk);
        if (dst_fd != pfs.invalid_fd and !cloned) {
            try writeAllChecked(dst_fd, chunk);
        }
        total_bytes += count;
        if (stats) |s| if (s.tracker) |t| t.addBytes(count);
    }

    if (total_bytes != src_info.size) return error.VerifyFailed;

    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    const hex = std.fmt.bytesToHex(digest, .lower);
    if (expected_blob_hex) |expected| {
        if (!std.mem.eql(u8, hex[0..], expected)) return error.ChecksumMismatch;
    }

    if (dst_z_opt) |dst_z| {
        pfs.fsyncChecked(dst_fd) catch return if (pfs.lastErrnoIsNoSpace()) error.NoSpace else error.SyncFailed;
        pfs.close(dst_fd);
        dst_fd = pfs.invalid_fd;

        try verifyFileMatchesHashAndSize(dst_z, total_bytes, hex[0..], if (stats) |s| s.tracker else null);
        if (cloned) if (stats) |s| {
            s.files_cloned += 1;
        };
    }
    return total_bytes;
}

fn verifyFileMatchesHashAndSize(path_z: [:0]const u8, expected_bytes: u64, expected_hex: []const u8, tracker: ?*ProgressTracker) CopyError!void {
    const fd = pfs.openReadSharedNoFollow(path_z.ptr);
    if (fd < 0) return error.VerifyFailed;
    defer pfs.close(fd);
    const info = pfs.fileInfo(fd) catch return error.VerifyFailed;
    if (!info.is_regular or info.link_count != 1 or info.size != expected_bytes) return error.VerifyFailed;

    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    var buf: [64 * 1024]u8 = undefined;
    var read_total: u64 = 0;
    while (true) {
        const n = pfs.read(fd, &buf);
        if (n < 0) {
            if (!is_windows and pfs.lastErrnoIs(.INTR)) continue;
            return error.VerifyFailed;
        }
        if (n == 0) break;
        const count: usize = @intCast(n);
        hasher.update(buf[0..count]);
        read_total += count;
        if (tracker) |t| t.addBytes(count);
    }
    if (read_total != expected_bytes) return error.VerifyFailed;
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    const actual_hex = std.fmt.bytesToHex(digest, .lower);
    if (!std.mem.eql(u8, actual_hex[0..], expected_hex)) return error.VerifyFailed;
}

pub const ToolResultDigest = [SHA256_HEX_LEN]u8;

pub const ToolResultReference = struct {
    digest: ToolResultDigest,
    is_image: bool = false,
};

pub const ToolResultReferences = struct {
    files: []const ToolResultReference,
    malformed_images: usize = 0,
};

pub const ImagesCopied = struct {
    referenced: usize = 0,
    copied: usize = 0,
    missing: usize = 0,
    failed: usize = 0,
};

pub const ToolResultsCopied = struct {
    referenced: usize = 0,
    copied: usize = 0,
    missing: usize = 0,
    failed: usize = 0,
    bytes: u64 = 0,
    files_cloned: usize = 0,
    images: ?ImagesCopied = null,

    const Outcome = enum { copied, missing, failed };

    fn count(self: *ToolResultsCopied, outcome: Outcome, is_image: bool) void {
        self.referenced += 1;
        const images: ?*ImagesCopied = if (is_image) images: {
            if (self.images == null) self.images = .{};
            break :images &self.images.?;
        } else null;
        if (images) |counted| counted.referenced += 1;
        switch (outcome) {
            inline else => |tag| {
                @field(self, @tagName(tag)) += 1;
                if (images) |counted| @field(counted, @tagName(tag)) += 1;
            },
        }
    }
};

pub const CopyProgress = struct {
    files_done: usize,
    files_total: usize,
    bytes_done: u64,
    bytes_total: ?u64,
};

pub const CopyObserver = struct {
    context: *anyopaque,
    report: *const fn (context: *anyopaque, progress: CopyProgress) void,
};

const CopyReporter = struct {
    observer: ?CopyObserver,
    bytes_total: ?u64,

    fn report(context: *anyopaque, update: ProgressUpdate) void {
        const self: *const CopyReporter = @ptrCast(@alignCast(context));
        const observer = self.observer orelse return;
        const bytes_done = update.bytes / 2;
        observer.report(observer.context, .{
            .files_done = update.done,
            .files_total = update.total,
            .bytes_done = if (self.bytes_total) |total| @min(bytes_done, total) else bytes_done,
            .bytes_total = self.bytes_total,
        });
    }
};

const StoredToolResult = union(enum) {
    missing,
    unreadable: []u8,
    present: struct { path: []u8, size: u64 },

    fn path(self: StoredToolResult) ?[]u8 {
        return switch (self) {
            .missing => null,
            .unreadable => |found| found,
            .present => |found| found.path,
        };
    }
};

fn locateToolResult(allocator: std.mem.Allocator, source_dirs: []const []const u8, digest: *const ToolResultDigest) error{OutOfMemory}!StoredToolResult {
    for (source_dirs) |source_dir| {
        const path_z = try std.fmt.allocPrintSentinel(allocator, "{s}/tool-results/sha256/{s}.blob", .{ source_dir, digest }, 0);
        defer allocator.free(path_z);
        const st = pfs.statNoFollow(path_z.ptr) catch |err| switch (err) {
            error.NotFound => continue,
            error.Unavailable => return .{ .unreadable = try allocator.dupe(u8, path_z) },
        };
        return .{ .present = .{ .path = try allocator.dupe(u8, path_z), .size = st.size } };
    }
    return .missing;
}

pub fn copyToolResults(
    allocator: std.mem.Allocator,
    source_dirs: []const []const u8,
    dst_session_dir: []const u8,
    references: ToolResultReferences,
    observer: ?CopyObserver,
) error{ OutOfMemory, NoSpace }!ToolResultsCopied {
    const files = references.files;
    const stored = try allocator.alloc(StoredToolResult, files.len);
    var located: usize = 0;
    defer {
        for (stored[0..located]) |found| if (found.path()) |path| allocator.free(path);
        allocator.free(stored);
    }
    var reporter: CopyReporter = .{ .observer = observer, .bytes_total = 0 };
    for (files, stored) |*file, *found| {
        found.* = try locateToolResult(allocator, source_dirs, &file.digest);
        located += 1;
        switch (found.*) {
            .missing => {},
            .unreadable => reporter.bytes_total = null,
            .present => |present| if (reporter.bytes_total) |*total| {
                total.* += present.size;
            },
        }
    }

    const dst_blobs_dir = try std.fmt.allocPrint(allocator, "{s}/tool-results/sha256", .{dst_session_dir});
    defer allocator.free(dst_blobs_dir);
    var tracker: ProgressTracker = .{ .progress = .{ .context = &reporter, .report = CopyReporter.report }, .total = files.len };
    var stats: CopyStats = .{ .tracker = &tracker };
    var result: ToolResultsCopied = .{};
    for (0..references.malformed_images) |_| result.count(.failed, true);
    for (files, stored, 0..) |*file, found, index| {
        tracker.atSession(index);
        const source = found.path() orelse {
            result.count(.missing, file.is_image);
            continue;
        };
        const dst_blob_z = try std.fmt.allocPrintSentinel(allocator, "{s}/{s}.blob", .{ dst_blobs_dir, &file.digest }, 0);
        defer allocator.free(dst_blob_z);
        const copied = copySingleBlob(allocator, source, dst_blobs_dir, dst_blob_z, &file.digest, false, &stats) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NoSpace => return error.NoSpace,
            else => {
                log.warn("session_copy", "tool result {s} was not copied: {s}", .{ source, @errorName(err) });
                result.count(.failed, file.is_image);
                continue;
            },
        };
        result.count(.copied, file.is_image);
        result.bytes += copied.bytes;
    }
    tracker.atSession(files.len);
    if (result.copied > 0) fsyncDirectory(allocator, dst_blobs_dir) catch |err|
        log.warn("session_copy", "copied tool results in {s} may not survive a power loss: {s}", .{ dst_blobs_dir, @errorName(err) });
    result.files_cloned = stats.files_cloned;
    return result;
}

const SingleBlobResult = struct {
    copied: bool,
    bytes: u64,
};

fn copySingleBlob(
    allocator: std.mem.Allocator,
    src_blob_path: []const u8,
    dst_blobs_dir: []const u8,
    dst_blob_z: [:0]const u8,
    expected_hex: []const u8,
    dry_run: bool,
    stats: ?*CopyStats,
) CopyError!SingleBlobResult {
    const src_z = try allocator.dupeZ(u8, src_blob_path);
    defer allocator.free(src_z);
    const src_st = pfs.statNoFollow(src_z.ptr) catch return error.StatFailed;
    if (src_st.kind == .symlink) return error.SymlinkRejected;
    if (src_st.kind != .regular) return error.UnsupportedFileKind;

    if (pfs.exists(dst_blob_z.ptr)) {
        const existing_st = pfs.statNoFollow(dst_blob_z.ptr) catch return error.VerifyFailed;
        if (existing_st.kind != .regular) return error.VerifyFailed;
        try verifyFileMatchesHashAndSize(dst_blob_z, existing_st.size, expected_hex, null);
        return .{ .copied = false, .bytes = 0 };
    }

    if (dry_run) {
        const bytes = try copyAndVerifyRegularFile(src_z, null, expected_hex, stats);
        return .{ .copied = true, .bytes = bytes };
    }

    util_fs.mkdirParents(dst_blobs_dir) catch return writeFailure();
    const seq = staging_seq.fetchAdd(1, .monotonic);
    const pid = platform_process.currentPid();
    const tmp_z = try std.fmt.allocPrintSentinel(
        allocator,
        "{s}/" ++ STAGING_PREFIX ++ "blob-{d}-{d}.tmp",
        .{ dst_blobs_dir, pid, seq },
        0,
    );
    defer allocator.free(tmp_z);
    var unlink_tmp = true;
    defer if (unlink_tmp) {
        pfs.unlinkPath(tmp_z.ptr) catch {};
    };

    const bytes = try copyAndVerifyRegularFile(src_z, tmp_z, expected_hex, stats);
    const installed = pfs.installNoReplace(tmp_z.ptr, dst_blob_z.ptr) catch return writeFailure();
    switch (installed) {
        .moved => {
            unlink_tmp = false;
            try fsyncDirectory(allocator, dst_blobs_dir);
            return .{ .copied = true, .bytes = bytes };
        },
        .linked => {
            pfs.unlinkPath(tmp_z.ptr) catch return error.WriteFailed;
            unlink_tmp = false;
            try fsyncDirectory(allocator, dst_blobs_dir);
            return .{ .copied = true, .bytes = bytes };
        },
        .already_exists => {
            return .{ .copied = false, .bytes = 0 };
        },
    }
}

const RenameOutcome = enum {
    moved,
    already_exists,
    failed_keep_staging,
    failed_cleanup,
};

fn renameDirNoReplaceWithRetry(staging_z: [:0]const u8, dst_z: [:0]const u8) RenameOutcome {
    if (pfs.exists(dst_z.ptr)) return .already_exists;
    if (builtin.is_test) {
        if (testing_hooks.before_dir_rename) |hook| hook(staging_z, dst_z);
    }

    var attempt: usize = 0;
    while (attempt < WINDOWS_RENAME_MAX_ATTEMPTS) : (attempt += 1) {
        const res = if (builtin.is_test and testing_hooks.rename_override != null)
            testing_hooks.rename_override.?(staging_z.ptr, dst_z.ptr)
        else
            pfs.renameDirNoReplace(staging_z.ptr, dst_z.ptr);

        if (res) |_| {
            return .moved;
        } else |err| switch (err) {
            error.PathAlreadyExists => return .already_exists,
            error.RetryableSharingError => {
                if (attempt + 1 < WINDOWS_RENAME_MAX_ATTEMPTS) {
                    if (builtin.is_test and testing_hooks.sleep_override != null) {
                        testing_hooks.sleep_override.?(WINDOWS_RENAME_RETRY_MS);
                    } else {
                        util_time.sleepMs(WINDOWS_RENAME_RETRY_MS);
                    }
                    continue;
                }
                return .failed_keep_staging;
            },
            error.Unsupported => {
                if (pfs.mkdir(dst_z.ptr, 0o700) != 0) {
                    if (pfs.lastErrnoIs(.EXIST)) return .already_exists;
                    return .failed_cleanup;
                }
                if (pfs.renameReplace(staging_z.ptr, dst_z.ptr) == 0) return .moved;
                const exists_race = pfs.lastErrnoIs(.EXIST) or pfs.lastErrnoIs(.NOTEMPTY);
                if (!exists_race) _ = pfs.rmdir(dst_z.ptr);
                return if (exists_race) .already_exists else .failed_cleanup;
            },
            error.AccessDenied, error.RenameFailed => return .failed_cleanup,
        }
    }
    return .failed_keep_staging;
}

fn makeStagingPathZ(allocator: std.mem.Allocator, parent_dir: []const u8, sid: []const u8) error{OutOfMemory}![:0]u8 {
    const seq = staging_seq.fetchAdd(1, .monotonic);
    const pid = platform_process.currentPid();
    return std.fmt.allocPrintSentinel(
        allocator,
        "{s}/" ++ STAGING_PREFIX ++ "{s}-{d}-{d}",
        .{ parent_dir, sid, pid, seq },
        0,
    );
}

fn writeAllChecked(fd: pfs.Fd, bytes: []const u8) CopyError!void {
    if (builtin.is_test) {
        if (testing_hooks.write_override) |hook| return hook(fd, bytes);
    }
    var offset: usize = 0;
    while (offset < bytes.len) {
        const n = pfs.write(fd, bytes[offset..]);
        if (n < 0) {
            if (!is_windows and pfs.lastErrnoIs(.INTR)) continue;
            return writeFailure();
        }
        if (n == 0) return writeFailure();
        offset += @intCast(n);
    }
}

fn fsyncDirectory(allocator: std.mem.Allocator, directory: []const u8) CopyError!void {
    if (is_windows) return;
    const path_z = try allocator.dupeZ(u8, directory);
    defer allocator.free(path_z);
    const fd = pfs.open(path_z.ptr, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true }, 0);
    if (fd < 0) return error.SyncFailed;
    defer pfs.close(fd);
    pfs.makeCloseOnExec(fd) catch return error.SyncFailed;
    pfs.fsyncChecked(fd) catch return error.SyncFailed;
}

fn expectedSha256BlobHex(rel_path: []const u8) ?[]const u8 {
    const prefix = "tool-results/sha256/";
    if (!std.mem.startsWith(u8, rel_path, prefix)) return null;
    const filename = rel_path[prefix.len..];
    if (std.mem.indexOfScalar(u8, filename, '/') != null) return null;
    return parseBlobHexName(filename);
}

fn parseBlobHexName(filename: []const u8) ?[]const u8 {
    const suffix = ".blob";
    if (filename.len != SHA256_HEX_LEN + suffix.len) return null;
    if (!std.mem.endsWith(u8, filename, suffix)) return null;
    const hex = filename[0..SHA256_HEX_LEN];
    for (hex) |c| {
        if (!((c >= '0' and c <= '9') or (c >= 'a' and c <= 'f'))) return null;
    }
    return hex;
}

fn isEmptyDirectory(allocator: std.mem.Allocator, path_z: [:0]const u8) error{OutOfMemory}!bool {
    const st = pfs.statNoFollow(path_z.ptr) catch return false;
    if (st.kind != .directory) return false;
    const entries = try listEntryNames(allocator, path_z);
    defer freeStringSlice(allocator, entries);
    return entries.len == 0;
}

fn isSafeDirComponent(name: []const u8) bool {
    if (name.len == 0) return false;
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
    if (std.mem.indexOfAny(u8, name, "/\\\x00") != null) return false;
    return true;
}

fn listEntryNames(allocator: std.mem.Allocator, dir: []const u8) error{OutOfMemory}![][]u8 {
    var unreadable = false;
    return listNoting(allocator, dir, &unreadable);
}

fn listNoting(allocator: std.mem.Allocator, dir: []const u8, unreadable: *bool) error{OutOfMemory}![][]u8 {
    const dir_z = try allocator.dupeZ(u8, dir);
    defer allocator.free(dir_z);
    var it = pdir.open(dir_z.ptr) orelse {
        if (pfs.presence(dir_z.ptr) != .absent) unreadable.* = true;
        return try allocator.alloc([]u8, 0);
    };
    defer pdir.close(&it);

    var names: std.ArrayList([]u8) = .empty;
    errdefer {
        for (names.items) |n| allocator.free(n);
        names.deinit(allocator);
    }
    while (pdir.next(&it)) |ent| {
        if (std.mem.eql(u8, ent.name, ".") or std.mem.eql(u8, ent.name, "..")) continue;
        const owned = try allocator.dupe(u8, ent.name);
        names.append(allocator, owned) catch |err| {
            allocator.free(owned);
            return err;
        };
    }
    if (pdir.cutShort(&it)) unreadable.* = true;
    return names.toOwnedSlice(allocator);
}

fn listSubdirNames(allocator: std.mem.Allocator, dir: []const u8) error{OutOfMemory}![][]u8 {
    return listEntryNames(allocator, dir);
}

fn freeStringSlice(allocator: std.mem.Allocator, items: [][]u8) void {
    for (items) |s| allocator.free(s);
    allocator.free(items);
}

test "parseBlobHexName validates 64-hex .blob names" {
    const valid = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef.blob";
    try std.testing.expectEqualStrings(valid[0..64], parseBlobHexName(valid).?);
    try std.testing.expect(parseBlobHexName("short.blob") == null);
    try std.testing.expect(parseBlobHexName("0123456789ABCDEF0123456789abcdef0123456789abcdef0123456789abcdef.blob") == null);
    try std.testing.expect(parseBlobHexName("0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef.txt") == null);
}

test "renameDirNoReplaceWithRetry handles concurrent exists race and bounded Windows sharing retry" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];

    const staging = try std.fmt.allocPrintSentinel(allocator, "{s}/.migrating-s1", .{root}, 0);
    defer allocator.free(staging);
    const dst = try std.fmt.allocPrintSentinel(allocator, "{s}/s1", .{root}, 0);
    defer allocator.free(dst);
    try std.testing.expectEqual(@as(c_int, 0), pfs.mkdir(staging.ptr, 0o700));

    const Race = struct {
        fn inject(_: [:0]const u8, target: [:0]const u8) void {
            _ = pfs.mkdir(target.ptr, 0o700);
        }
    };
    testing_hooks.before_dir_rename = Race.inject;
    defer testing_hooks.before_dir_rename = null;
    try std.testing.expectEqual(RenameOutcome.already_exists, renameDirNoReplaceWithRetry(staging, dst));
    testing_hooks.before_dir_rename = null;

    const RetryState = struct {
        var calls: usize = 0;
        var sleeps: usize = 0;
        var fail_count: usize = 0;
        fn renameFail(_: [*:0]const u8, _: [*:0]const u8) pfs.RenameDirError!void {
            calls += 1;
            if (calls <= fail_count) return error.RetryableSharingError;
        }
        fn sleepCount(ms: u64) void {
            std.debug.assert(ms == WINDOWS_RENAME_RETRY_MS);
            sleeps += 1;
        }
    };

    const staging2 = try std.fmt.allocPrintSentinel(allocator, "{s}/.migrating-s2", .{root}, 0);
    defer allocator.free(staging2);
    const dst2 = try std.fmt.allocPrintSentinel(allocator, "{s}/s2", .{root}, 0);
    defer allocator.free(dst2);

    RetryState.calls = 0;
    RetryState.sleeps = 0;
    RetryState.fail_count = 3;
    testing_hooks.rename_override = RetryState.renameFail;
    testing_hooks.sleep_override = RetryState.sleepCount;
    defer {
        testing_hooks.rename_override = null;
        testing_hooks.sleep_override = null;
    }
    try std.testing.expectEqual(RenameOutcome.moved, renameDirNoReplaceWithRetry(staging2, dst2));
    try std.testing.expectEqual(@as(usize, 4), RetryState.calls);
    try std.testing.expectEqual(@as(usize, 3), RetryState.sleeps);

    RetryState.calls = 0;
    RetryState.sleeps = 0;
    RetryState.fail_count = 20;
    try std.testing.expectEqual(RenameOutcome.failed_keep_staging, renameDirNoReplaceWithRetry(staging2, dst2));
    try std.testing.expectEqual(@as(usize, WINDOWS_RENAME_MAX_ATTEMPTS), RetryState.calls);
    try std.testing.expectEqual(@as(usize, WINDOWS_RENAME_MAX_ATTEMPTS - 1), RetryState.sleeps);
}

fn testWriteFile(allocator: std.mem.Allocator, dir: []const u8, name: []const u8, bytes: []const u8) !void {
    try util_fs.mkdirParents(dir);
    const path = try std.fmt.allocPrintSentinel(allocator, "{s}/{s}", .{ dir, name }, 0);
    defer allocator.free(path);
    const fd = pfs.open(path.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o600));
    if (fd < 0) return error.TestOpenFailed;
    defer pfs.close(fd);
    if (!pfs.writeAll(fd, bytes)) return error.TestWriteFailed;
}

fn testReadFile(allocator: std.mem.Allocator, dir: []const u8, name: []const u8) ![]u8 {
    const path = try std.fmt.allocPrintSentinel(allocator, "{s}/{s}", .{ dir, name }, 0);
    defer allocator.free(path);
    const fd = pfs.open(path.ptr, .{ .ACCMODE = .RDONLY }, 0);
    if (fd < 0) return error.TestOpenFailed;
    defer pfs.close(fd);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var buf: [4096]u8 = undefined;
    while (true) {
        const n = pfs.read(fd, &buf);
        if (n < 0) return error.TestReadFailed;
        if (n == 0) break;
        try out.appendSlice(allocator, buf[0..@intCast(n)]);
    }
    return out.toOwnedSlice(allocator);
}

test "L2 session_migrate: mid-copy write failure (ENOSPC) leaves no partial destination, cleans staging, and preserves source" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];

    const old_root = try std.fmt.allocPrint(allocator, "{s}/old", .{base});
    defer allocator.free(old_root);
    const new_root = try std.fmt.allocPrint(allocator, "{s}/new", .{base});
    defer allocator.free(new_root);

    const cwd_hash = transcript.hashCwd("/work/enospc");
    const sid = transcript.genSessionId();
    const src_dir = try transcript.sessionDirForHash(allocator, .{ .path = old_root }, cwd_hash[0..], sid);
    defer allocator.free(src_dir);
    const meta_bytes = "{\"format_version\":1,\"writer_product\":\"metacodes\",\"model\":\"m\",\"last_modified_ns\":100,\"message_count\":1,\"title_guess\":\"enospc\",\"compact_boundary\":0,\"compact_summary\":null}\n";
    const tr_bytes = "{\"role\":\"user\",\"blocks\":[{\"type\":\"text\",\"text\":\"keep source safe\"}]}\n";
    try testWriteFile(allocator, src_dir, "meta.json", meta_bytes);
    try testWriteFile(allocator, src_dir, "transcript.jsonl", tr_bytes);

    const WriteInjector = struct {
        var calls: usize = 0;
        fn failMidCopy(fd: pfs.Fd, bytes: []const u8) CopyError!void {
            calls += 1;
            if (calls == 1 and bytes.len > 8) {
                _ = pfs.write(fd, bytes[0..8]);
            }
            return error.WriteFailed;
        }
    };
    WriteInjector.calls = 0;
    testing_hooks.write_override = WriteInjector.failMidCopy;
    defer testing_hooks.write_override = null;

    var report = try migrate(allocator, old_root, new_root, .{});
    defer report.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), report.migrated.len);
    try std.testing.expectEqual(@as(usize, 1), report.failed.len);
    try std.testing.expectEqualStrings(sid.asSlice(), report.failed[0].session_id);
    try std.testing.expectEqualStrings("write_failed", report.failed[0].reason);

    const dst_proj = try std.fmt.allocPrint(allocator, "{s}/projects/{s}", .{ new_root, cwd_hash[0..] });
    defer allocator.free(dst_proj);
    const dst_entries = try listEntryNames(allocator, dst_proj);
    defer freeStringSlice(allocator, dst_entries);
    try std.testing.expectEqual(@as(usize, 0), dst_entries.len);

    try std.testing.expectError(
        error.CopyFailed,
        migrateSingleSession(allocator, src_dir, new_root, cwd_hash[0..], sid),
    );
    const dst_entries_after = try listEntryNames(allocator, dst_proj);
    defer freeStringSlice(allocator, dst_entries_after);
    try std.testing.expectEqual(@as(usize, 0), dst_entries_after.len);

    const src_meta_after = try testReadFile(allocator, src_dir, "meta.json");
    defer allocator.free(src_meta_after);
    try std.testing.expectEqualStrings(meta_bytes, src_meta_after);
    const src_tr_after = try testReadFile(allocator, src_dir, "transcript.jsonl");
    defer allocator.free(src_tr_after);
    try std.testing.expectEqualStrings(tr_bytes, src_tr_after);
}

test "L2 session_migrate: a session file can be replaced or removed while a move reads it" {
    const allocator = std.testing.allocator;
    const Writer = struct {
        const Change = enum { replace, remove };
        var change: Change = undefined;
        var from: [:0]const u8 = undefined;
        var to: [:0]const u8 = undefined;
        var changed: ?bool = null;

        fn whileCopying(_: pfs.Fd, _: []const u8) CopyError!void {
            changed = switch (change) {
                .replace => pfs.renameReplace(from.ptr, to.ptr) == 0,
                .remove => if (pfs.unlinkPath(to.ptr)) |_| true else |_| false,
            };
            return error.WriteFailed;
        }
    };
    testing_hooks.write_override = Writer.whileCopying;
    defer testing_hooks.write_override = null;
    for (std.enums.values(Writer.Change)) |change| {
        errdefer std.debug.print("change: {s}\n", .{@tagName(change)});
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var root_buf: [std.fs.max_path_bytes]u8 = undefined;
        const base = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
        try testWriteFile(allocator, base, "transcript.jsonl", "{\"role\":\"user\"}\n");
        try testWriteFile(allocator, base, "newer.jsonl", "{\"role\":\"user\"}\n{\"role\":\"assistant\"}\n");
        const source = try std.fmt.allocPrintSentinel(allocator, "{s}/transcript.jsonl", .{base}, 0);
        defer allocator.free(source);
        const newer = try std.fmt.allocPrintSentinel(allocator, "{s}/newer.jsonl", .{base}, 0);
        defer allocator.free(newer);
        const copy = try std.fmt.allocPrintSentinel(allocator, "{s}/copy.jsonl", .{base}, 0);
        defer allocator.free(copy);
        Writer.change = change;
        Writer.from = newer;
        Writer.to = source;
        Writer.changed = null;
        try std.testing.expectError(error.WriteFailed, copyAndVerifyRegularFile(source, copy, null, null));
        try std.testing.expectEqual(@as(?bool, true), Writer.changed);
    }
    if (is_windows) std.debug.print("ran on Windows: a session file is replaced and removed while a move reads it\n", .{});
}

test "L2 session_migrate: a move for resume that fails stays with the old copy, unless a shared copy has appeared" {
    const allocator = std.testing.allocator;
    const Injector = struct {
        var copy_appears: bool = false;
        fn rename(_: [*:0]const u8, dst: [*:0]const u8) pfs.RenameDirError!void {
            if (copy_appears) testWriteFile(allocator, std.mem.span(dst), "meta.json", "{}") catch return error.RenameFailed;
            return error.AccessDenied;
        }
    };
    testing_hooks.rename_override = Injector.rename;
    defer testing_hooks.rename_override = null;
    for ([_]bool{ false, true }) |appears| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var root_buf: [std.fs.max_path_bytes]u8 = undefined;
        const base = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
        const old_root = try std.fmt.allocPrint(allocator, "{s}/old", .{base});
        defer allocator.free(old_root);
        const new_root = try std.fmt.allocPrint(allocator, "{s}/new", .{base});
        defer allocator.free(new_root);
        const cwd_hash = transcript.hashCwd("/work/resume-failed-move");
        const sid = transcript.genSessionId();
        const src_dir = try transcript.sessionDirForHash(allocator, .{ .path = old_root }, cwd_hash[0..], sid);
        defer allocator.free(src_dir);
        try testWriteFile(allocator, src_dir, "meta.json", "{\"format_version\":1,\"writer_product\":\"metacodes\",\"model\":\"m\",\"last_modified_ns\":200,\"message_count\":1,\"title_guess\":\"t\",\"compact_boundary\":0,\"compact_summary\":null}\n");
        try testWriteFile(allocator, src_dir, "transcript.jsonl", "{\"role\":\"user\",\"blocks\":[{\"type\":\"text\",\"text\":\"x\"}]}\n");
        Injector.copy_appears = appears;
        const place = try moveForResume(allocator, src_dir, new_root, cwd_hash[0..], sid, .{});
        try std.testing.expectEqual(if (appears) ResumePlace.shared else ResumePlace{ .stays = error.RenameFailed }, place);
    }
}

test "L2 session_migrate: a session without a lock file that somebody opens during the copy is not moved then, and is moved whole the next time" {
    const allocator = std.testing.allocator;
    const Opener = struct {
        var source: []const u8 = "";
        var stays_open: bool = false;
        var lock: session_lock.SessionLock = .{};
        var opened: bool = false;

        fn write(fd: pfs.Fd, bytes: []const u8) CopyError!void {
            if (!opened) {
                opened = true;
                lock = session_lock.SessionLock.acquire(source) catch return error.WriteFailed;
                if (!stays_open) lock.release();
            }
            if (!pfs.writeAll(fd, bytes)) return error.WriteFailed;
        }
    };
    defer testing_hooks.write_override = null;
    for ([_]bool{ true, false }) |stays_open| for ([_]bool{ true, false }) |single| {
        errdefer std.debug.print("stays open {}, single {}\n", .{ stays_open, single });
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var root_buf: [std.fs.max_path_bytes]u8 = undefined;
        const base = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
        const old_root = try std.fmt.allocPrint(allocator, "{s}/old", .{base});
        defer allocator.free(old_root);
        const new_root = try std.fmt.allocPrint(allocator, "{s}/new", .{base});
        defer allocator.free(new_root);
        const cwd_hash = transcript.hashCwd("/work/opened-while-moving");
        const sid = transcript.genSessionId();
        const source = try transcript.sessionDirForHash(allocator, .{ .path = old_root }, cwd_hash[0..], sid);
        defer allocator.free(source);
        const target = try transcript.sessionDirForHash(allocator, .{ .path = new_root }, cwd_hash[0..], sid);
        defer allocator.free(target);
        const line = "{\"role\":\"user\",\"blocks\":[{\"type\":\"text\",\"text\":\"x\"}]}\n";
        try testWriteFile(allocator, source, "meta.json", "{\"format_version\":1,\"writer_product\":\"metacodes\",\"model\":\"m\",\"last_modified_ns\":200,\"message_count\":1,\"title_guess\":\"t\",\"compact_boundary\":0,\"compact_summary\":null}\n");
        try testWriteFile(allocator, source, "transcript.jsonl", line);

        Opener.source = source;
        Opener.stays_open = stays_open;
        Opener.opened = false;
        testing_hooks.write_override = Opener.write;
        if (single) {
            const expected = if (stays_open) error.SessionLocked else error.MigrationLockBusy;
            try std.testing.expectError(expected, migrateSingleSession(allocator, source, new_root, cwd_hash[0..], sid));
        } else {
            var report = try migrate(allocator, old_root, new_root, .{});
            defer report.deinit(allocator);
            try std.testing.expectEqual(@as(usize, 0), report.migrated.len);
            try std.testing.expectEqual(@as(usize, 1), report.skipped_locked.len);
        }
        testing_hooks.write_override = null;
        try std.testing.expect(Opener.opened);
        try std.testing.expect(!sessionDirHasPayload(target));
        if (stays_open) Opener.lock.release();

        try testWriteFile(allocator, source, "transcript.jsonl", line ++ line);
        if (single) {
            try std.testing.expectEqual(SingleMigrateResult.migrated, try migrateSingleSession(allocator, source, new_root, cwd_hash[0..], sid));
        } else {
            var report = try migrate(allocator, old_root, new_root, .{});
            defer report.deinit(allocator);
            try std.testing.expectEqual(@as(usize, 1), report.migrated.len);
        }
        const moved = try testReadFile(allocator, target, "transcript.jsonl");
        defer allocator.free(moved);
        try std.testing.expectEqualStrings(line ++ line, moved);
    };
}

test "L2 session_migrate: a session stays in its old directory only while nobody moves sessions and there is no shared copy" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    const shared_dir = try std.fmt.allocPrint(allocator, "{s}/projects/p/s", .{base});
    defer allocator.free(shared_dir);
    const left: LeftInPlace = .{ .sessions_root = base, .shared_dir = shared_dir };
    try left.confirm();
    var mover = try MigrationLock.tryAcquire(allocator, base);
    try std.testing.expectError(error.MigrationLockBusy, left.confirm());
    mover.release();
    try left.confirm();
    try testWriteFile(allocator, shared_dir, "meta.json", "{}");
    try std.testing.expectError(error.MigrationLockBusy, left.confirm());
}

test "L2 session_migrate: LeftInPlace.confirm checks legacy project directory names under sessions_root and skips current_dir" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    const work_dir = try std.fmt.allocPrint(allocator, "{s}/work", .{base});
    defer allocator.free(work_dir);
    try util_fs.mkdirParents(work_dir);
    const raw_cwd = try std.fmt.allocPrint(allocator, "{s}/", .{work_dir});
    defer allocator.free(raw_cwd);
    const hashes = try transcript.sessionCwdHashes(allocator, raw_cwd);
    try std.testing.expect(hashes.legacySlice().len >= 1);
    const legacy_hash = hashes.legacySlice()[0];
    const sid = transcript.genSessionId();

    const sessions_root = try std.fmt.allocPrint(allocator, "{s}/shared", .{base});
    defer allocator.free(sessions_root);
    const shared_dir = try transcript.sessionDirForHash(allocator, .{ .path = sessions_root }, hashes.canonical[0..], sid);
    defer allocator.free(shared_dir);
    const legacy_shared_dir = try transcript.sessionDirForHash(allocator, .{ .path = sessions_root }, legacy_hash[0..], sid);
    defer allocator.free(legacy_shared_dir);
    const old_root_dir = try std.fmt.allocPrint(allocator, "{s}/old/projects/{s}/{s}", .{ base, legacy_hash[0..], sid.asSlice() });
    defer allocator.free(old_root_dir);

    const left_from_old: LeftInPlace = .{
        .sessions_root = sessions_root,
        .shared_dir = shared_dir,
        .current_dir = old_root_dir,
        .raw_cwd = raw_cwd,
        .session_id = sid,
    };
    try left_from_old.confirm();

    try testWriteFile(allocator, legacy_shared_dir, "meta.json", "{}");
    try std.testing.expectError(error.MigrationLockBusy, left_from_old.confirm());

    const left_in_legacy_shared: LeftInPlace = .{
        .sessions_root = sessions_root,
        .shared_dir = shared_dir,
        .current_dir = legacy_shared_dir,
        .raw_cwd = raw_cwd,
        .session_id = sid,
    };
    try left_in_legacy_shared.confirm();
}

test "L2 session_migrate: moveForResume returns SessionDeleted and LeftInPlace.confirm returns TranscriptNotFound when deletion marker is set" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    const old_root = try std.fmt.allocPrint(allocator, "{s}/old", .{base});
    defer allocator.free(old_root);
    const new_root = try std.fmt.allocPrint(allocator, "{s}/shared", .{base});
    defer allocator.free(new_root);

    const work_dir = try std.fmt.allocPrint(allocator, "{s}/work", .{base});
    defer allocator.free(work_dir);
    try util_fs.mkdirParents(work_dir);
    const cwd_hash = try transcript.sessionCwdHash(allocator, work_dir);
    const sid = transcript.genSessionId();

    const src_dir = try transcript.sessionDirForHash(allocator, .{ .path = old_root }, cwd_hash[0..], sid);
    defer allocator.free(src_dir);
    const shared_dir = try transcript.sessionDirForHash(allocator, .{ .path = new_root }, cwd_hash[0..], sid);
    defer allocator.free(shared_dir);
    try testWriteFile(allocator, src_dir, "meta.json", "{\"format_version\":1,\"writer_product\":\"metacodes\",\"model\":\"m\",\"last_modified_ns\":5,\"message_count\":1,\"title_guess\":\"del\",\"compact_boundary\":0,\"compact_summary\":null}\n");
    try testWriteFile(allocator, src_dir, "transcript.jsonl", "{\"role\":\"user\",\"blocks\":[{\"type\":\"text\",\"text\":\"hi\"}]}\n");

    const markers_dir = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ new_root, transcript.DELETED_MARKERS_DIR });
    defer allocator.free(markers_dir);
    try testWriteFile(allocator, markers_dir, sid.asSlice(), "");

    try std.testing.expectError(error.SessionDeleted, moveForResume(allocator, src_dir, new_root, cwd_hash[0..], sid, .{}));

    const left: LeftInPlace = .{
        .sessions_root = new_root,
        .shared_dir = shared_dir,
        .current_dir = src_dir,
        .raw_cwd = work_dir,
        .session_id = sid,
    };
    try std.testing.expectError(error.TranscriptNotFound, left.confirm());
}

test "L2 session_migrate: Windows sharing violation retry via migrate() preserves staging and source on exhaustion and succeeds on bounded retry" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];

    const old_root = try std.fmt.allocPrint(allocator, "{s}/old", .{base});
    defer allocator.free(old_root);
    const new_root = try std.fmt.allocPrint(allocator, "{s}/new", .{base});
    defer allocator.free(new_root);

    const cwd_hash = transcript.hashCwd("/work/win-retry");
    const sid = transcript.genSessionId();
    const src_dir = try transcript.sessionDirForHash(allocator, .{ .path = old_root }, cwd_hash[0..], sid);
    defer allocator.free(src_dir);
    const meta_bytes = "{\"format_version\":1,\"writer_product\":\"metacodes\",\"model\":\"m\",\"last_modified_ns\":200,\"message_count\":1,\"title_guess\":\"win retry\",\"compact_boundary\":0,\"compact_summary\":null}\n";
    const tr_bytes = "{\"role\":\"user\",\"blocks\":[{\"type\":\"text\",\"text\":\"win retry payload\"}]}\n";
    try testWriteFile(allocator, src_dir, "meta.json", meta_bytes);
    try testWriteFile(allocator, src_dir, "transcript.jsonl", tr_bytes);

    const SharingInjector = struct {
        var calls: usize = 0;
        var sleeps: usize = 0;
        var fail_limit: usize = 0;
        fn renameHook(staging: [*:0]const u8, dst: [*:0]const u8) pfs.RenameDirError!void {
            calls += 1;
            if (calls <= fail_limit) return error.RetryableSharingError;
            return pfs.renameDirNoReplace(staging, dst);
        }
        fn sleepHook(ms: u64) void {
            std.debug.assert(ms == WINDOWS_RENAME_RETRY_MS);
            sleeps += 1;
        }
    };

    SharingInjector.calls = 0;
    SharingInjector.sleeps = 0;
    SharingInjector.fail_limit = 20;
    testing_hooks.rename_override = SharingInjector.renameHook;
    testing_hooks.sleep_override = SharingInjector.sleepHook;
    defer {
        testing_hooks.rename_override = null;
        testing_hooks.sleep_override = null;
    }

    var failed_report = try migrate(allocator, old_root, new_root, .{});
    defer failed_report.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), failed_report.migrated.len);
    try std.testing.expectEqual(@as(usize, 1), failed_report.failed.len);
    try std.testing.expectEqualStrings(sid.asSlice(), failed_report.failed[0].session_id);
    try std.testing.expectEqualStrings("rename_sharing_violation", failed_report.failed[0].reason);
    try std.testing.expectEqual(@as(usize, WINDOWS_RENAME_MAX_ATTEMPTS), SharingInjector.calls);
    try std.testing.expectEqual(@as(usize, WINDOWS_RENAME_MAX_ATTEMPTS - 1), SharingInjector.sleeps);

    const dst_proj = try std.fmt.allocPrint(allocator, "{s}/projects/{s}", .{ new_root, cwd_hash[0..] });
    defer allocator.free(dst_proj);
    const dst_dir_z = try std.fmt.allocPrintSentinel(allocator, "{s}/{s}", .{ dst_proj, sid.asSlice() }, 0);
    defer allocator.free(dst_dir_z);
    try std.testing.expect(!pfs.exists(dst_dir_z.ptr));

    const entries_after_exhaust = try listEntryNames(allocator, dst_proj);
    defer freeStringSlice(allocator, entries_after_exhaust);
    try std.testing.expectEqual(@as(usize, 1), entries_after_exhaust.len);
    try std.testing.expect(std.mem.startsWith(u8, entries_after_exhaust[0], STAGING_PREFIX));
    const kept_staging = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ dst_proj, entries_after_exhaust[0] });
    defer allocator.free(kept_staging);
    const kept_meta = try testReadFile(allocator, kept_staging, "meta.json");
    defer allocator.free(kept_meta);
    try std.testing.expectEqualStrings(meta_bytes, kept_meta);

    SharingInjector.calls = 0;
    SharingInjector.sleeps = 0;
    SharingInjector.fail_limit = 3;
    var recovered = try migrate(allocator, old_root, new_root, .{});
    defer recovered.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), recovered.cleaned_stale_staging);
    try std.testing.expectEqual(@as(usize, 1), recovered.migrated.len);
    try std.testing.expectEqual(@as(usize, 0), recovered.failed.len);
    try std.testing.expectEqual(@as(usize, 4), SharingInjector.calls);
    try std.testing.expectEqual(@as(usize, 3), SharingInjector.sleeps);

    const dst_meta = try testReadFile(allocator, dst_dir_z, "meta.json");
    defer allocator.free(dst_meta);
    try std.testing.expectEqualStrings(meta_bytes, dst_meta);
    const entries_after_ok = try listEntryNames(allocator, dst_proj);
    defer freeStringSlice(allocator, entries_after_ok);
    try std.testing.expectEqual(@as(usize, 1), entries_after_ok.len);
    try std.testing.expectEqualStrings(sid.asSlice(), entries_after_ok[0]);
}

test "L2 session_migrate: migrateSingleSession holds .migration.lock so concurrent migrate() cannot delete active staging" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];

    const old_root = try std.fmt.allocPrint(allocator, "{s}/old", .{base});
    defer allocator.free(old_root);
    const new_root = try std.fmt.allocPrint(allocator, "{s}/new", .{base});
    defer allocator.free(new_root);

    const cwd_hash = transcript.hashCwd("/work/single-lock");
    const sid = transcript.genSessionId();
    const src_dir = try transcript.sessionDirForHash(allocator, .{ .path = old_root }, cwd_hash[0..], sid);
    defer allocator.free(src_dir);
    const meta_bytes = "{\"format_version\":1,\"writer_product\":\"metacodes\",\"model\":\"m\",\"last_modified_ns\":300,\"message_count\":1,\"title_guess\":\"single lock\",\"compact_boundary\":0,\"compact_summary\":null}\n";
    const tr_bytes = "{\"role\":\"user\",\"blocks\":[{\"type\":\"text\",\"text\":\"protected staging\"}]}\n";
    try testWriteFile(allocator, src_dir, "meta.json", meta_bytes);
    try testWriteFile(allocator, src_dir, "transcript.jsonl", tr_bytes);

    const RaceHook = struct {
        var old_dir: []const u8 = "";
        var ran: bool = false;
        var contender_saw_lock: bool = false;
        var contender_cleaned: usize = 99;
        var staging_survived: bool = false;
        fn onStagingCreated(staging: [:0]const u8, target_root: []const u8) void {
            ran = true;
            var rep = migrate(std.testing.allocator, old_dir, target_root, .{}) catch unreachable;
            defer rep.deinit(std.testing.allocator);
            contender_saw_lock = rep.lock_contended;
            contender_cleaned = rep.cleaned_stale_staging;
            staging_survived = pfs.exists(staging.ptr);
        }
    };
    RaceHook.old_dir = old_root;
    RaceHook.ran = false;
    RaceHook.contender_saw_lock = false;
    RaceHook.contender_cleaned = 99;
    RaceHook.staging_survived = false;
    testing_hooks.after_staging_created = RaceHook.onStagingCreated;
    defer testing_hooks.after_staging_created = null;

    const outcome = try migrateSingleSession(allocator, src_dir, new_root, cwd_hash[0..], sid);
    try std.testing.expectEqual(SingleMigrateResult.migrated, outcome);
    try std.testing.expect(RaceHook.ran);
    try std.testing.expect(RaceHook.contender_saw_lock);
    try std.testing.expectEqual(@as(usize, 0), RaceHook.contender_cleaned);
    try std.testing.expect(RaceHook.staging_survived);

    const dst_dir = try transcript.sessionDirForHash(allocator, .{ .path = new_root }, cwd_hash[0..], sid);
    defer allocator.free(dst_dir);
    const dst_tr = try testReadFile(allocator, dst_dir, "transcript.jsonl");
    defer allocator.free(dst_tr);
    try std.testing.expectEqualStrings(tr_bytes, dst_tr);
}

test "a directory that could not be read only while moving is tried again at the next start, and one that never can be costs no rescan and no notice" {
    if (is_windows or std.c.geteuid() == 0) return error.SkipZigTest;
    const a = std.testing.allocator;
    const When = enum { while_moving, always_the_project, always_the_session };
    for (std.enums.values(When)) |when| {
        errdefer std.debug.print("unreadable: {s}\n", .{@tagName(when)});
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var root_buf: [std.fs.max_path_bytes]u8 = undefined;
        const base = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
        const legacy = try std.fmt.allocPrint(a, "{s}/legacy", .{base});
        defer a.free(legacy);
        const shared = try std.fmt.allocPrint(a, "{s}/shared", .{base});
        defer a.free(shared);
        const id = transcript.genSessionId();
        const source = try transcript.sessionDir(a, .{ .path = legacy }, "/work", id);
        defer a.free(source);
        const target = try transcript.sessionDir(a, .{ .path = shared }, "/work", id);
        defer a.free(target);
        try testWriteFile(a, source, "transcript.jsonl", "{\"role\":\"user\",\"blocks\":[{\"type\":\"text\",\"text\":\"t\"}]}\n");
        const project = std.fs.path.dirname(source).?;
        try testWriteFile(a, std.fs.path.dirname(project).?, ".DS_Store", "");
        const denied = try a.dupeZ(u8, if (when == .always_the_session) source else project);
        defer a.free(denied);
        const seen_before = try legacyFingerprint(a, legacy);
        try std.testing.expect(!seen_before.unreadable);
        try std.testing.expectEqual(@as(c_int, 0), pfs.chmod(denied.ptr, 0));
        defer _ = pfs.chmod(denied.ptr, 0o700);
        {
            var first = if (when == .while_moving)
                try runStartupMigrationOnce(a, legacy, shared, seen_before, null)
            else
                try runStartupMigration(a, legacy, shared);
            defer first.deinit(a);
            try std.testing.expect(first.report.source_unreadable and first.notice == null);
            try std.testing.expectEqual(@as(usize, 0), first.report.migrated.len);
        }
        if (when != .while_moving) {
            var second = try runStartupMigration(a, legacy, shared);
            defer second.deinit(a);
            try std.testing.expect(second.skipped_unchanged and second.notice == null);
        }
        try std.testing.expectEqual(@as(c_int, 0), pfs.chmod(denied.ptr, 0o700));
        var readable = if (when == .while_moving)
            try runStartupMigrationOnce(a, legacy, shared, seen_before, null)
        else
            try runStartupMigration(a, legacy, shared);
        defer readable.deinit(a);
        try std.testing.expect(!readable.skipped_unchanged);
        try std.testing.expectEqual(@as(usize, 1), readable.report.migrated.len);
        try std.testing.expect(transcript.hasTranscriptFile(target));
    }
}

test "a session deleted while it is being moved does not come back, and a new copy somebody opened stays and is reported" {
    const a = std.testing.allocator;
    const Deletion = struct {
        var legacy: []const u8 = "";
        var shared: []const u8 = "";
        var id: SessionId = undefined;
        var opened: bool = false;
        var ran: bool = false;

        fn beforeRename(staging: [:0]const u8, _: [:0]const u8) void {
            var outcome = transcript.deleteSessionEverywhere(std.testing.allocator, .{ .path = shared }, .{ .path = legacy }, "/work", id) catch return;
            outcome.deinit(std.testing.allocator);
            ran = true;
            if (opened) testWriteFile(std.testing.allocator, staging, session_lock.FILE_NAME, "") catch {};
        }
    };
    testing_hooks.before_dir_rename = Deletion.beforeRename;
    defer testing_hooks.before_dir_rename = null;
    for ([_]bool{ false, true }) |opened| for ([_]bool{ false, true }) |single| {
        errdefer std.debug.print("opened {}, single {}\n", .{ opened, single });
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var root_buf: [std.fs.max_path_bytes]u8 = undefined;
        const base = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
        const legacy = try std.fmt.allocPrint(a, "{s}/legacy", .{base});
        defer a.free(legacy);
        const shared = try std.fmt.allocPrint(a, "{s}/shared", .{base});
        defer a.free(shared);
        const id = transcript.genSessionId();
        const source = try transcript.sessionDir(a, .{ .path = legacy }, "/work", id);
        defer a.free(source);
        const target = try transcript.sessionDir(a, .{ .path = shared }, "/work", id);
        defer a.free(target);
        try testWriteFile(a, source, "meta.json", "{\"format_version\":1,\"model\":\"m\",\"last_modified_ns\":1,\"message_count\":1,\"title_guess\":\"t\",\"compact_boundary\":0,\"compact_summary\":null}\n");
        try testWriteFile(a, source, "transcript.jsonl", "{\"role\":\"user\",\"blocks\":[{\"type\":\"text\",\"text\":\"t\"}]}\n");
        Deletion.legacy = legacy;
        Deletion.shared = shared;
        Deletion.id = id;
        Deletion.opened = opened;
        Deletion.ran = false;
        if (single) {
            const hash = std.fs.path.basename(std.fs.path.dirname(target).?);
            const expected = if (opened) error.RenameFailed else error.UnsafeSource;
            try std.testing.expectError(expected, migrateSingleSession(a, source, shared, hash, id));
        } else {
            var report = try migrate(a, legacy, shared, .{});
            defer report.deinit(a);
            try std.testing.expectEqual(@as(usize, 0), report.migrated.len);
            try std.testing.expectEqual(@as(usize, if (opened) 0 else 1), report.skipped_deleted);
            try std.testing.expectEqual(@as(usize, if (opened) 1 else 0), report.failed.len);
            if (opened) try std.testing.expectEqualStrings("deleted_while_moving", report.failed[0].reason);
        }
        try std.testing.expect(Deletion.ran);
        try std.testing.expect(transcript.isSessionDeleted(shared, id.asSlice()));
        try std.testing.expectEqual(opened, transcript.hasTranscriptFile(target));
        const listed = try transcript.listSessionsMerged("/work", .{ .path = shared }, .{ .path = legacy }, a);
        defer transcript.freeSessionList(listed, a);
        try std.testing.expectEqual(@as(usize, if (opened) 1 else 0), listed.len);
    };
}

test "renameDirNoReplaceWithRetry error.Unsupported fallback never overwrites an existing empty dir and succeeds on absent target" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];

    const UnsupportedHook = struct {
        fn alwaysUnsupported(_: [*:0]const u8, _: [*:0]const u8) pfs.RenameDirError!void {
            return error.Unsupported;
        }
    };
    testing_hooks.rename_override = UnsupportedHook.alwaysUnsupported;
    defer testing_hooks.rename_override = null;

    const staging_busy = try std.fmt.allocPrintSentinel(allocator, "{s}/.migrating-u1", .{root}, 0);
    defer allocator.free(staging_busy);
    const dst_empty = try std.fmt.allocPrintSentinel(allocator, "{s}/u1", .{root}, 0);
    defer allocator.free(dst_empty);
    try testWriteFile(allocator, staging_busy, "marker.txt", "from-staging");
    const InjectEmptyDst = struct {
        fn inject(_: [:0]const u8, target: [:0]const u8) void {
            _ = pfs.mkdir(target.ptr, 0o700);
        }
    };
    testing_hooks.before_dir_rename = InjectEmptyDst.inject;
    defer testing_hooks.before_dir_rename = null;

    try std.testing.expectEqual(RenameOutcome.already_exists, renameDirNoReplaceWithRetry(staging_busy, dst_empty));
    testing_hooks.before_dir_rename = null;

    const dst_empty_entries = try listEntryNames(allocator, dst_empty);
    defer freeStringSlice(allocator, dst_empty_entries);
    try std.testing.expectEqual(@as(usize, 0), dst_empty_entries.len);
    const staging_marker = try testReadFile(allocator, staging_busy, "marker.txt");
    defer allocator.free(staging_marker);
    try std.testing.expectEqualStrings("from-staging", staging_marker);

    const staging_ok = try std.fmt.allocPrintSentinel(allocator, "{s}/.migrating-u2", .{root}, 0);
    defer allocator.free(staging_ok);
    const dst_free = try std.fmt.allocPrintSentinel(allocator, "{s}/u2", .{root}, 0);
    defer allocator.free(dst_free);
    try testWriteFile(allocator, staging_ok, "marker.txt", "moved-cleanly");

    try std.testing.expectEqual(RenameOutcome.moved, renameDirNoReplaceWithRetry(staging_ok, dst_free));
    const moved_marker = try testReadFile(allocator, dst_free, "marker.txt");
    defer allocator.free(moved_marker);
    try std.testing.expectEqualStrings("moved-cleanly", moved_marker);
}

test "L2 session_migrate: copy-on-write clones keep the verified bytes, owner-only mode and single link, and the byte copy fallback produces the same files" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];

    const old_root = try std.fmt.allocPrint(allocator, "{s}/old", .{base});
    defer allocator.free(old_root);
    const cloned_root = try std.fmt.allocPrint(allocator, "{s}/cloned", .{base});
    defer allocator.free(cloned_root);
    const copied_root = try std.fmt.allocPrint(allocator, "{s}/copied", .{base});
    defer allocator.free(copied_root);

    const cwd_hash = transcript.hashCwd("/work/clone");
    const sid = transcript.genSessionId();
    const src_dir = try transcript.sessionDirForHash(allocator, .{ .path = old_root }, cwd_hash[0..], sid);
    defer allocator.free(src_dir);
    const meta_bytes = "{\"format_version\":1,\"writer_product\":\"metacodes\",\"model\":\"m\",\"last_modified_ns\":5,\"message_count\":1,\"title_guess\":\"clone\",\"compact_boundary\":0,\"compact_summary\":null}\n";
    const big = try allocator.alloc(u8, 512 * 1024);
    defer allocator.free(big);
    for (big, 0..) |*b, i| b.* = if (i % 97 == 96) '\n' else @as(u8, 'a' + @as(u8, @intCast(i % 26)));
    try testWriteFile(allocator, src_dir, "meta.json", meta_bytes);
    try testWriteFile(allocator, src_dir, "transcript.jsonl", big);
    const src_tr_z = try std.fmt.allocPrintSentinel(allocator, "{s}/transcript.jsonl", .{src_dir}, 0);
    defer allocator.free(src_tr_z);
    try std.testing.expectEqual(@as(c_int, 0), pfs.chmod(src_tr_z.ptr, 0o644));

    var cloned = try migrate(allocator, old_root, cloned_root, .{});
    defer cloned.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), cloned.migrated.len);
    if (builtin.os.tag.isDarwin()) try std.testing.expectEqual(@as(usize, 1), cloned.migrated[0].files_cloned);
    if (is_windows) try std.testing.expectEqual(@as(usize, 0), cloned.migrated[0].files_cloned);

    testing_hooks.clone_disabled = true;
    defer testing_hooks.clone_disabled = false;
    var copied = try migrate(allocator, old_root, copied_root, .{});
    defer copied.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), copied.migrated.len);
    try std.testing.expectEqual(@as(usize, 0), copied.migrated[0].files_cloned);
    try std.testing.expectEqual(cloned.migrated[0].bytes_copied, copied.migrated[0].bytes_copied);

    for ([_][]const u8{ cloned_root, copied_root }) |root| {
        const dst_dir = try transcript.sessionDirForHash(allocator, .{ .path = root }, cwd_hash[0..], sid);
        defer allocator.free(dst_dir);
        const tr = try testReadFile(allocator, dst_dir, "transcript.jsonl");
        defer allocator.free(tr);
        try std.testing.expectEqualSlices(u8, big, tr);
        const meta = try testReadFile(allocator, dst_dir, "meta.json");
        defer allocator.free(meta);
        try std.testing.expectEqualStrings(meta_bytes, meta);
        const dst_tr_z = try std.fmt.allocPrintSentinel(allocator, "{s}/transcript.jsonl", .{dst_dir}, 0);
        defer allocator.free(dst_tr_z);
        const fd = pfs.open(dst_tr_z.ptr, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true }, 0);
        try std.testing.expect(fd >= 0);
        defer pfs.close(fd);
        const info = try pfs.fileInfo(fd);
        try std.testing.expectEqual(@as(u32, 1), @as(u32, @intCast(info.link_count)));
        if (!is_windows) try std.testing.expectEqual(@as(u32, 0o600), @as(u32, @intCast(info.mode & 0o777)));
    }
}

test "L2 session_migrate: a moved session keeps its goal and the anchor beside it" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    const old_root = try std.fmt.allocPrint(allocator, "{s}/old", .{base});
    defer allocator.free(old_root);
    const new_root = try std.fmt.allocPrint(allocator, "{s}/new", .{base});
    defer allocator.free(new_root);

    const cwd_hash = transcript.hashCwd("/work/goal");
    const sid = transcript.genSessionId();
    const src_dir = try transcript.sessionDirForHash(allocator, .{ .path = old_root }, cwd_hash[0..], sid);
    defer allocator.free(src_dir);
    const goal = "{\"objective\":\"ship it\",\"status\":\"active\"}\n";
    const anchor = "none\n";
    try testWriteFile(allocator, src_dir, "meta.json", "{\"format_version\":1,\"writer_product\":\"metacodes\",\"model\":\"m\",\"last_modified_ns\":5,\"message_count\":1,\"title_guess\":\"goal\",\"compact_boundary\":0,\"compact_summary\":null}\n");
    try testWriteFile(allocator, src_dir, "transcript.jsonl", "{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"hi\"}]}\n");
    try testWriteFile(allocator, src_dir, "goal.json", goal);
    try testWriteFile(allocator, src_dir, "goal.anchor", anchor);

    var moved = try migrate(allocator, old_root, new_root, .{});
    defer moved.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), moved.migrated.len);
    const dst_dir = try transcript.sessionDirForHash(allocator, .{ .path = new_root }, cwd_hash[0..], sid);
    defer allocator.free(dst_dir);
    for ([_][2][]const u8{ .{ "goal.json", goal }, .{ "goal.anchor", anchor } }) |file| {
        const got = try testReadFile(allocator, dst_dir, file[0]);
        defer allocator.free(got);
        try std.testing.expectEqualStrings(file[1], got);
    }
    try std.testing.expect(isSkippedSessionEntry(0, session_lock.FILE_NAME));
    try std.testing.expect(!isSkippedSessionEntry(0, "goal.anchor"));
}

test "L2 session_migrate: refreshing a legacy-extended session updates goal.json when edited during downgrade" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    const old_root = try std.fmt.allocPrint(allocator, "{s}/old", .{base});
    defer allocator.free(old_root);
    const new_root = try std.fmt.allocPrint(allocator, "{s}/new", .{base});
    defer allocator.free(new_root);

    const cwd_hash = transcript.hashCwd("/work/goal-downgrade");
    const sid = transcript.genSessionId();
    const src_dir = try transcript.sessionDirForHash(allocator, .{ .path = old_root }, cwd_hash[0..], sid);
    defer allocator.free(src_dir);
    const dst_dir = try transcript.sessionDirForHash(allocator, .{ .path = new_root }, cwd_hash[0..], sid);
    defer allocator.free(dst_dir);

    const meta = "{\"format_version\":1,\"writer_product\":\"metacodes\",\"model\":\"m\",\"last_modified_ns\":5,\"message_count\":1,\"title_guess\":\"goal\",\"compact_boundary\":0,\"compact_summary\":null}\n";
    const tr1 = "{\"role\":\"user\",\"blocks\":[{\"type\":\"text\",\"text\":\"one\"}]}\n";
    const tr2 = tr1 ++ "{\"role\":\"assistant\",\"blocks\":[{\"type\":\"text\",\"text\":\"two\"}]}\n";
    const tr3 = tr2 ++ "{\"role\":\"user\",\"blocks\":[{\"type\":\"text\",\"text\":\"three\"}]}\n";
    const goal_blue = "{\"id\":\"019a00000000000000000001\",\"objective\":\"ship the blue widget\",\"status\":\"active\",\"token_budget\":null,\"tokens_used\":0,\"time_used_ms\":0,\"created_at_ms\":1000,\"updated_at_ms\":1000}\n";
    const goal_red = "{\"id\":\"019a00000000000000000001\",\"objective\":\"ship the red widget\",\"status\":\"active\",\"token_budget\":null,\"tokens_used\":0,\"time_used_ms\":0,\"created_at_ms\":1000,\"updated_at_ms\":2000}\n";
    const goal_green = "{\"id\":\"019a00000000000000000001\",\"objective\":\"ship the green widget\",\"status\":\"active\",\"token_budget\":null,\"tokens_used\":0,\"time_used_ms\":0,\"created_at_ms\":1000,\"updated_at_ms\":3000}\n";

    try testWriteFile(allocator, src_dir, "meta.json", meta);
    try testWriteFile(allocator, src_dir, "transcript.jsonl", tr1);
    try testWriteFile(allocator, src_dir, "goal.json", goal_blue);

    var first = try runStartupMigration(allocator, old_root, new_root);
    defer first.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), first.report.migrated.len);

    try testWriteFile(allocator, src_dir, "transcript.jsonl", tr2);
    try testWriteFile(allocator, src_dir, "goal.json", goal_red);

    var second = try runStartupMigration(allocator, old_root, new_root);
    defer second.deinit(allocator);
    try std.testing.expect(!second.skipped_unchanged);
    try std.testing.expectEqual(@as(usize, 1), second.report.refreshed.len);
    const dst_goal_red = try testReadFile(allocator, dst_dir, "goal.json");
    defer allocator.free(dst_goal_red);
    try std.testing.expectEqualStrings(goal_red, dst_goal_red);

    try testWriteFile(allocator, dst_dir, "goal.json", goal_green);
    try testWriteFile(allocator, src_dir, "transcript.jsonl", tr3);

    var third = try runStartupMigration(allocator, old_root, new_root);
    defer third.deinit(allocator);
    try std.testing.expect(!third.skipped_unchanged);
    try std.testing.expectEqual(@as(usize, 1), third.report.refreshed.len);
    const dst_goal_kept = try testReadFile(allocator, dst_dir, "goal.json");
    defer allocator.free(dst_goal_kept);
    try std.testing.expectEqualStrings(goal_green, dst_goal_kept);
}

test "L2 session_migrate: editing only goal.json during downgrade refreshes the shared copy without resurrecting a cleared goal" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    const old_root = try std.fmt.allocPrint(allocator, "{s}/old", .{base});
    defer allocator.free(old_root);
    const new_root = try std.fmt.allocPrint(allocator, "{s}/new", .{base});
    defer allocator.free(new_root);

    const cwd_hash = transcript.hashCwd("/work/goal-only-downgrade");
    const sid = transcript.genSessionId();
    const src_dir = try transcript.sessionDirForHash(allocator, .{ .path = old_root }, cwd_hash[0..], sid);
    defer allocator.free(src_dir);
    const dst_dir = try transcript.sessionDirForHash(allocator, .{ .path = new_root }, cwd_hash[0..], sid);
    defer allocator.free(dst_dir);

    const meta = "{\"format_version\":1,\"writer_product\":\"metacodes\",\"model\":\"m\",\"last_modified_ns\":5,\"message_count\":1,\"title_guess\":\"goal\",\"compact_boundary\":0,\"compact_summary\":null}\n";
    const tr = "{\"role\":\"user\",\"blocks\":[{\"type\":\"text\",\"text\":\"one\"}]}\n";
    const goal_blue = "{\"id\":\"019a00000000000000000002\",\"objective\":\"ship the blue widget\",\"status\":\"active\",\"token_budget\":null,\"tokens_used\":0,\"time_used_ms\":0,\"created_at_ms\":1000,\"updated_at_ms\":1000}\n";
    const goal_red = "{\"id\":\"019a00000000000000000002\",\"objective\":\"ship the red widget\",\"status\":\"active\",\"token_budget\":null,\"tokens_used\":0,\"time_used_ms\":0,\"created_at_ms\":1000,\"updated_at_ms\":2000}\n";
    const goal_later = "{\"id\":\"019a00000000000000000002\",\"objective\":\"ship the yellow widget\",\"status\":\"active\",\"token_budget\":null,\"tokens_used\":0,\"time_used_ms\":0,\"created_at_ms\":1000,\"updated_at_ms\":2500}\n";

    try testWriteFile(allocator, src_dir, "meta.json", meta);
    try testWriteFile(allocator, src_dir, "transcript.jsonl", tr);
    try testWriteFile(allocator, src_dir, "goal.json", goal_blue);

    var first = try runStartupMigration(allocator, old_root, new_root);
    defer first.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), first.report.migrated.len);

    try testWriteFile(allocator, src_dir, "goal.json", goal_red);

    var second = try runStartupMigration(allocator, old_root, new_root);
    defer second.deinit(allocator);
    try std.testing.expect(!second.skipped_unchanged);
    try std.testing.expectEqual(@as(usize, 1), second.report.refreshed.len);
    const dst_goal_red = try testReadFile(allocator, dst_dir, "goal.json");
    defer allocator.free(dst_goal_red);
    try std.testing.expectEqualStrings(goal_red, dst_goal_red);

    const dst_goal_z = try std.fmt.allocPrintSentinel(allocator, "{s}/goal.json", .{dst_dir}, 0);
    defer allocator.free(dst_goal_z);
    try pfs.unlinkPath(dst_goal_z.ptr);
    try testWriteFile(allocator, src_dir, "goal.json", goal_later);

    var third = try runStartupMigration(allocator, old_root, new_root);
    defer third.deinit(allocator);
    try std.testing.expect(!pfs.exists(dst_goal_z.ptr));
}

test "L2 session_migrate: refresh and heal create and hold the target session.lock and the transcript writer lock while they replace target files" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    const old_root = try std.fmt.allocPrint(allocator, "{s}/old", .{base});
    defer allocator.free(old_root);
    const new_root = try std.fmt.allocPrint(allocator, "{s}/new", .{base});
    defer allocator.free(new_root);

    const cwd_hash = transcript.hashCwd("/work/target-lock");
    const sid_refresh = transcript.genSessionId();
    const sid_heal = transcript.genSessionId();
    const meta_bytes = "{\"format_version\":1,\"writer_product\":\"metacodes\",\"model\":\"m\",\"last_modified_ns\":5,\"message_count\":1,\"title_guess\":\"lock\",\"compact_boundary\":0,\"compact_summary\":null}\n";
    const tr1 = "{\"role\":\"user\",\"blocks\":[{\"type\":\"text\",\"text\":\"one\"}]}\n";
    const tr2 = tr1 ++ "{\"role\":\"assistant\",\"blocks\":[{\"type\":\"text\",\"text\":\"two\"}]}\n";
    const src_refresh = try transcript.sessionDirForHash(allocator, .{ .path = old_root }, cwd_hash[0..], sid_refresh);
    defer allocator.free(src_refresh);
    const src_heal = try transcript.sessionDirForHash(allocator, .{ .path = old_root }, cwd_hash[0..], sid_heal);
    defer allocator.free(src_heal);
    const dst_refresh = try transcript.sessionDirForHash(allocator, .{ .path = new_root }, cwd_hash[0..], sid_refresh);
    defer allocator.free(dst_refresh);
    const dst_heal = try transcript.sessionDirForHash(allocator, .{ .path = new_root }, cwd_hash[0..], sid_heal);
    defer allocator.free(dst_heal);
    try testWriteFile(allocator, src_refresh, "meta.json", meta_bytes);
    try testWriteFile(allocator, src_refresh, "transcript.jsonl", tr1);
    try testWriteFile(allocator, dst_refresh, "meta.json", meta_bytes);
    try testWriteFile(allocator, dst_refresh, "transcript.jsonl", tr1);
    try testWriteFile(allocator, src_refresh, "transcript.jsonl", tr2);
    try testWriteFile(allocator, src_heal, "meta.json", meta_bytes);
    try testWriteFile(allocator, src_heal, "transcript.jsonl", tr1);
    const heal_blobs = try std.fmt.allocPrint(allocator, "{s}/tool-results/sha256", .{dst_heal});
    defer allocator.free(heal_blobs);
    try testWriteFile(allocator, heal_blobs, "note.txt", "left by an earlier build");

    const Probe = struct {
        var calls: usize = 0;
        var session_lock_held: usize = 0;
        var writer_lock_held: usize = 0;
        var said_migrating: usize = 0;
        fn check(dst: []const u8) void {
            calls += 1;
            switch (session_lock.probe(dst) catch .free) {
                .free => {},
                .held => |holder| if (holder == .process) if (holder.process.presence) |presence| {
                    if (std.meta.eql(presence.phase, .{ .busy = .migrating }) and !presence.handoff) said_migrating += 1;
                },
            }
            if (session_lock.SessionLock.acquire(dst)) |held| {
                var h = held;
                h.release();
            } else |err| {
                if (err == error.SessionAlreadyOpen) session_lock_held += 1;
            }
            var path_buf: [std.fs.max_path_bytes]u8 = undefined;
            const path = std.fmt.bufPrint(&path_buf, "{s}/transcript.jsonl", .{dst}) catch return;
            if (file_lock.acquire(path, .{ .retries = 0 })) |held| {
                var h = held;
                h.release();
            } else |err| {
                if (err == error.LockBusy) writer_lock_held += 1;
            }
        }
    };
    Probe.calls = 0;
    Probe.session_lock_held = 0;
    Probe.writer_lock_held = 0;
    Probe.said_migrating = 0;
    testing_hooks.before_target_replace = Probe.check;
    defer testing_hooks.before_target_replace = null;

    var report = try migrate(allocator, old_root, new_root, .{});
    defer report.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), report.refreshed.len);
    try std.testing.expectEqual(@as(usize, 1), report.migrated.len);
    try std.testing.expectEqual(@as(usize, 2), Probe.calls);
    try std.testing.expectEqual(@as(usize, 2), Probe.session_lock_held);
    try std.testing.expectEqual(@as(usize, 1), Probe.writer_lock_held);
    try std.testing.expectEqual(@as(usize, 2), Probe.said_migrating);
    const refreshed_tr = try testReadFile(allocator, dst_refresh, "transcript.jsonl");
    defer allocator.free(refreshed_tr);
    try std.testing.expectEqualStrings(tr2, refreshed_tr);
    const healed_note = try testReadFile(allocator, heal_blobs, "note.txt");
    defer allocator.free(healed_note);
    try std.testing.expectEqualStrings("left by an earlier build", healed_note);
}

const OomRerunFixture = struct {
    old_root: []const u8,
    new_root: []const u8,
    state_bytes: []const u8,

    fn run(allocator: std.mem.Allocator, fixture: *const OomRerunFixture) !void {
        try testWriteFile(std.testing.allocator, fixture.new_root, STATE_FILE_NAME, fixture.state_bytes);
        var outcome = try runStartupMigration(allocator, fixture.old_root, fixture.new_root);
        outcome.deinit(allocator);
    }
};

test "L2 session_migrate: running out of memory while re-reading the migration state frees everything exactly once" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    const old_root = try std.fmt.allocPrint(allocator, "{s}/old", .{base});
    defer allocator.free(old_root);
    const new_root = try std.fmt.allocPrint(allocator, "{s}/new", .{base});
    defer allocator.free(new_root);

    const cwd_hash = transcript.hashCwd("/work/oom-rerun");
    const sid = transcript.genSessionId();
    const src_dir = try transcript.sessionDirForHash(allocator, .{ .path = old_root }, cwd_hash[0..], sid);
    defer allocator.free(src_dir);
    const meta_bytes = "{\"format_version\":1,\"writer_product\":\"metacodes\",\"model\":\"m\",\"last_modified_ns\":5,\"message_count\":1,\"title_guess\":\"oom\",\"compact_boundary\":0,\"compact_summary\":null}\n";
    const tr = "{\"role\":\"user\",\"blocks\":[{\"type\":\"text\",\"text\":\"oom\"}]}\n";
    try testWriteFile(allocator, src_dir, "meta.json", meta_bytes);
    try testWriteFile(allocator, src_dir, "transcript.jsonl", tr);
    var first = try runStartupMigration(allocator, old_root, new_root);
    first.deinit(allocator);

    const state_bytes = try std.fmt.allocPrint(allocator, STATE_SCHEMA ++ "\nlegacy={s}\nfingerprint=0000000000000001\nnotified_unmoved=0000000000000000\nnotified_diverged=0000000000000000\nsig={s}:1:0000000000000001\n", .{ old_root, sid.asSlice() });
    defer allocator.free(state_bytes);
    const fixture: OomRerunFixture = .{ .old_root = old_root, .new_root = new_root, .state_bytes = state_bytes };
    try std.testing.checkAllAllocationFailures(allocator, OomRerunFixture.run, .{&fixture});
}

const UnmovedRig = struct {
    tmp: std.testing.TmpDir,
    base_buf: [std.fs.max_path_bytes]u8,
    legacy: []u8,
    shared: []u8,

    const project = "9f2c4e1a0b3d5c7e";

    fn init(self: *UnmovedRig) !void {
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        const base = self.base_buf[0..try self.tmp.dir.realPath(std.testing.io, &self.base_buf)];
        self.legacy = try std.fmt.allocPrint(std.testing.allocator, "{s}/legacy", .{base});
        errdefer std.testing.allocator.free(self.legacy);
        self.shared = try std.fmt.allocPrint(std.testing.allocator, "{s}/shared", .{base});
    }

    fn deinit(self: *UnmovedRig) void {
        std.testing.allocator.free(self.legacy);
        std.testing.allocator.free(self.shared);
        self.tmp.cleanup();
    }

    fn save(root: []const u8, project_name: []const u8, id: *const SessionId, name: []const u8) !void {
        const dir = try std.fmt.allocPrint(std.testing.allocator, "{s}/projects/{s}/{s}", .{ root, project_name, id.asSlice() });
        defer std.testing.allocator.free(dir);
        try testWriteFile(std.testing.allocator, dir, name, "{}\n");
    }

    fn expect(self: *const UnmovedRig, expected: Unmoved) !void {
        try std.testing.expectEqual(expected, unmovedSessions(self.legacy, self.shared, 60_000));
    }
};

test "legacy sessions count as unmoved until every one of them is in the shared directory" {
    var rig: UnmovedRig = undefined;
    try rig.init();
    defer rig.deinit();
    try rig.expect(.none);
    const first = transcript.genSessionId();
    const second = transcript.genSessionId();
    const locked_only = transcript.genSessionId();
    try UnmovedRig.save(rig.legacy, UnmovedRig.project, &locked_only, session_lock.FILE_NAME);
    try rig.expect(.none);
    try UnmovedRig.save(rig.legacy, UnmovedRig.project, &first, "transcript.jsonl");
    try UnmovedRig.save(rig.legacy, UnmovedRig.project, &second, "meta.json");
    try rig.expect(.some);
    try UnmovedRig.save(rig.shared, UnmovedRig.project, &first, "transcript.jsonl");
    try rig.expect(.some);
    try UnmovedRig.save(rig.shared, "0011223344556677", &second, "meta.json");
    try rig.expect(.none);
    const removed = transcript.genSessionId();
    try UnmovedRig.save(rig.legacy, UnmovedRig.project, &removed, "transcript.jsonl");
    try rig.expect(.some);
    const markers = try std.fmt.allocPrint(std.testing.allocator, "{s}/" ++ transcript.DELETED_MARKERS_DIR, .{rig.shared});
    defer std.testing.allocator.free(markers);
    try testWriteFile(std.testing.allocator, markers, removed.asSlice(), "");
    try rig.expect(.none);
    try std.testing.expectEqual(Unmoved.unknown, unmovedSessions(rig.legacy, rig.shared, 0));
}

test "a legacy directory that cannot be read leaves the answer unknown" {
    if (is_windows or std.c.geteuid() == 0) return error.SkipZigTest;
    var rig: UnmovedRig = undefined;
    try rig.init();
    defer rig.deinit();
    const id = transcript.genSessionId();
    try UnmovedRig.save(rig.legacy, UnmovedRig.project, &id, "transcript.jsonl");
    const project = try std.fmt.allocPrintSentinel(std.testing.allocator, "{s}/projects/{s}", .{ rig.legacy, UnmovedRig.project }, 0);
    defer std.testing.allocator.free(project);
    try std.testing.expectEqual(@as(c_int, 0), pfs.chmod(project.ptr, 0));
    defer _ = pfs.chmod(project.ptr, 0o700);
    try rig.expect(.unknown);
}

test "a session being handed over stays where it is until the request is withdrawn: startup move, rename and delete all wait for it" {
    const a = std.testing.allocator;
    var rig: UnmovedRig = undefined;
    try rig.init();
    defer rig.deinit();
    const cwd = "/work/handed-over";
    const hash = try transcript.sessionCwdHash(a, cwd);
    const id = transcript.genSessionId();
    const legacy_dir = try transcript.sessionDirForHash(a, .{ .path = rig.legacy }, hash[0..], id);
    defer a.free(legacy_dir);
    try testWriteFile(a, legacy_dir, "meta.json", "{\"format_version\":1,\"writer_product\":\"metacodes\",\"model\":\"m\",\"last_modified_ns\":5,\"message_count\":1,\"title_guess\":\"hello\",\"compact_boundary\":0,\"compact_summary\":null}\n");
    try testWriteFile(a, legacy_dir, "transcript.jsonl", "{\"role\":\"user\",\"delivered\":true,\"blocks\":[{\"type\":\"text\",\"text\":\"hello\"}]}\n");
    const roots: MutationRoots = .{ .sessions_root = rig.shared, .legacy_root = rig.legacy };
    const request = try session_handoff.submit(legacy_dir, .init("metawork"));

    var report = try migrate(a, rig.legacy, rig.shared, .{});
    defer report.deinit(a);
    try std.testing.expectEqual(@as(usize, 0), report.migrated.len);
    try std.testing.expectEqual(@as(usize, 1), report.skipped_locked.len);
    var reason: ?[]const u8 = null;
    try std.testing.expectError(error.HandoffInProgress, renameSessionMigrating(a, roots, cwd, id, "New title", &reason));
    try std.testing.expect(reason == null);
    try std.testing.expectError(error.HandoffInProgress, setArchivedMigrating(a, roots, cwd, id, true, &reason));
    try std.testing.expectError(error.HandoffInProgress, transcript.deleteSessionEverywhere(a, .{ .path = rig.shared }, .{ .path = rig.legacy }, cwd, id));
    try rig.expect(.some);

    session_handoff.withdraw(legacy_dir, request);
    try renameSessionMigrating(a, roots, cwd, id, "New title", &reason);
    try rig.expect(.none);
}

const CopyRig = struct {
    const artifact = @import("metacodes-guard").core.tool_result_artifact;
    const session_bundle = @import("session_bundle.zig");
    const a = std.testing.allocator;
    const cwd = "/work/copied";

    tmp: std.testing.TmpDir,
    root_buf: [std.fs.max_path_bytes]u8,
    root: []const u8,
    sid: SessionId,
    dir: []u8,

    fn init(self: *CopyRig) !void {
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        self.root = self.root_buf[0..try self.tmp.dir.realPath(std.testing.io, &self.root_buf)];
        self.sid = transcript.genSessionId();
        self.dir = try transcript.sessionDir(a, .{ .path = self.root }, cwd, self.sid);
    }

    fn deinit(self: *CopyRig) void {
        a.free(self.dir);
        self.tmp.cleanup();
    }

    fn store(self: *CopyRig, root: []const u8, bytes: []const u8) !ToolResultDigest {
        _ = self;
        const receipt = try artifact.persist(a, root, bytes);
        return receipt.sha256;
    }

    fn blobPath(self: *CopyRig, session_dir: []const u8, digest: *const ToolResultDigest) ![:0]u8 {
        _ = self;
        return std.fmt.allocPrintSentinel(a, "{s}/tool-results/sha256/{s}.blob", .{ session_dir, digest }, 0);
    }

    fn save(self: *CopyRig, referenced: []const ToolResultDigest, after: []const u8) !void {
        var text: std.Io.Writer.Allocating = .init(a);
        defer text.deinit();
        try text.writer.writeAll("{\"role\":\"user\",\"delivered\":true,\"blocks\":[{\"type\":\"text\",\"text\":\"copy me\"}]}\n");
        for (referenced) |*digest| try text.writer.print("{{\"role\":\"user\",\"delivered\":true,\"blocks\":[{{\"type\":\"tool_result\",\"tool_use_id\":\"t\",\"content\":\"{{\\\"artifact_id\\\":\\\"sha256:{s}\\\"}}\",\"is_error\":false}}]}}\n", .{digest});
        try text.writer.writeAll(after);
        try testWriteFile(a, self.dir, "transcript.jsonl", text.written());
        try testWriteFile(a, self.dir, "meta.json", "{\"format_version\":1,\"writer_product\":\"metacodes\",\"model\":\"m\",\"last_modified_ns\":5,\"message_count\":1,\"title_guess\":\"copy me\",\"compact_boundary\":0,\"compact_summary\":null}\n");
    }

    fn copy(self: *CopyRig, options: session_bundle.RestoreOptions) !session_bundle.Restored {
        const path = try std.fmt.allocPrint(a, "{s}/transcript.jsonl", .{self.dir});
        defer a.free(path);
        return session_bundle.restoreCopy(a, .{ .path = self.root }, cwd, path, options);
    }

    fn copyDir(self: *CopyRig, id: SessionId) ![]u8 {
        return transcript.sessionDir(a, .{ .path = self.root }, cwd, id);
    }

    fn sessions(self: *CopyRig) !usize {
        const names = try listEntryNames(a, std.fs.path.dirname(self.dir).?);
        defer freeStringSlice(a, names);
        return names.len;
    }

    fn fingerprint(self: *CopyRig) !u64 {
        var hasher = std.hash.Wyhash.init(0);
        var walker = blk: {
            const dir = try std.Io.Dir.cwd().openDir(std.testing.io, self.dir, .{ .iterate = true });
            break :blk .{ .dir = dir, .walk = try dir.walk(a) };
        };
        defer walker.dir.close(std.testing.io);
        defer walker.walk.deinit();
        var sum: u64 = 0;
        while (try walker.walk.next(std.testing.io)) |entry| {
            hasher = std.hash.Wyhash.init(0);
            hasher.update(entry.path);
            if (entry.kind == .file) {
                const bytes = try entry.dir.readFileAlloc(std.testing.io, entry.basename, a, .limited(64 * 1024 * 1024));
                defer a.free(bytes);
                hasher.update(bytes);
            }
            sum +%= hasher.final();
        }
        return sum;
    }
};

test "a copied session gets the tool results it refers to and no other, says what is missing or damaged, and the original is not touched" {
    const a = std.testing.allocator;
    var rig: CopyRig = undefined;
    try rig.init();
    defer rig.deinit();
    const long = try a.alloc(u8, CLONE_MIN_BYTES + 77);
    defer a.free(long);
    for (long, 0..) |*byte, index| byte.* = @truncate(index *% 31);
    const kept = try rig.store(rig.dir, long);
    const unnamed = try rig.store(rig.dir, "nobody refers to this one");
    const damaged = try rig.store(rig.dir, "damaged on disk");
    const torn = try rig.store(rig.dir, "named only by the record still being written");
    const earlier_root = try std.fmt.allocPrint(a, "{s}/state", .{rig.root});
    defer a.free(earlier_root);
    const earlier_session = try std.fmt.allocPrint(a, "{s}/agentcore/sessions/{s}", .{ earlier_root, rig.sid.asSlice() });
    defer a.free(earlier_session);
    const earlier = try rig.store(earlier_session, "kept where older versions put it");
    const missing: ToolResultDigest = ("0" ** 64).*;
    const damaged_path = try rig.blobPath(rig.dir, &damaged);
    defer a.free(damaged_path);
    try pfs.unlinkPath(damaged_path.ptr);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = damaged_path, .data = "changed on disk" });
    const writing = try std.fmt.allocPrint(a, "{{\"role\":\"user\",\"blocks\":[{{\"type\":\"tool_result\",\"tool_use_id\":\"t\",\"content\":\"{{\\\"artifact_id\\\":\\\"sha256:{s}\\\"}}", .{&torn});
    defer a.free(writing);
    try rig.save(&.{ kept, kept, damaged, missing, earlier }, writing);
    var writer = try session_lock.SessionLock.acquire(rig.dir);
    defer writer.release();
    const before = try rig.fingerprint();

    for ([_]bool{ false, true }) |clone_disabled| {
        testing_hooks.clone_disabled = clone_disabled;
        defer testing_hooks.clone_disabled = false;
        const Seen = struct {
            var last: CopyProgress = undefined;
            fn report(_: *anyopaque, progress: CopyProgress) void {
                last = progress;
            }
        };
        var context: u8 = 0;
        const copied = try rig.copy(.{ .earlier_state_dirs = &.{earlier_root}, .observer = .{ .context = &context, .report = Seen.report } });
        const results = copied.tool_results;
        try std.testing.expectEqual(@as(usize, 4), results.referenced);
        try std.testing.expectEqual(@as(usize, 2), results.copied);
        try std.testing.expectEqual(@as(usize, 1), results.missing);
        try std.testing.expectEqual(@as(usize, 1), results.failed);
        try std.testing.expectEqual(@as(u64, long.len + "kept where older versions put it".len), results.bytes);
        try std.testing.expect(results.images == null);
        if (clone_disabled or is_windows) try std.testing.expectEqual(@as(usize, 0), results.files_cloned);
        if (!clone_disabled and builtin.os.tag.isDarwin()) try std.testing.expectEqual(@as(usize, 1), results.files_cloned);
        try std.testing.expectEqual(@as(usize, 4), Seen.last.files_done);
        try std.testing.expectEqual(@as(usize, 4), Seen.last.files_total);
        try std.testing.expectEqual(results.bytes + "damaged on disk".len, Seen.last.bytes_total.?);
        try std.testing.expect(Seen.last.bytes_done <= Seen.last.bytes_total.?);

        const dir = try rig.copyDir(copied.id);
        defer a.free(dir);
        const id = try std.fmt.allocPrint(a, "sha256:{s}", .{&kept});
        defer a.free(id);
        var chunk = try CopyRig.artifact.readChunk(a, dir, id, CLONE_MIN_BYTES, 77);
        defer chunk.deinit();
        try std.testing.expectEqualSlices(u8, long[CLONE_MIN_BYTES..], chunk.bytes);
        for ([_]*const ToolResultDigest{ &unnamed, &torn, &damaged, &missing }) |absent| {
            const path = try rig.blobPath(dir, absent);
            defer a.free(path);
            try std.testing.expect(!pfs.exists(path.ptr));
        }
        const marker = try std.fmt.allocPrintSentinel(a, "{s}/" ++ session_copy.MARKER_NAME, .{dir}, 0);
        defer a.free(marker);
        try std.testing.expect(!pfs.exists(marker.ptr));
    }
    try std.testing.expectEqual(before, try rig.fingerprint());
}

fn imageLine(a: std.mem.Allocator, comptime kind: enum { text, tool_result }, comptime text: []const u8, id: []const u8, comptime more: []const u8) ![]u8 {
    const start = switch (kind) {
        .text => "{\"role\":\"user\",\"delivered\":true,\"blocks\":[{\"type\":\"text\",\"text\":\"" ++ text ++ "\",\"image_ref\":{\"artifact_id\":\"",
        .tool_result => "{\"role\":\"user\",\"delivered\":true,\"blocks\":[{\"type\":\"tool_result\",\"tool_use_id\":\"toolu_01\",\"content\":\"" ++ text ++ "\",\"is_error\":false,\"delivered\":true,\"image_ref\":{\"artifact_id\":\"",
    };
    return std.mem.concat(a, u8, &.{ start, id, "\",\"media_type\":\"image/png\",\"bytes\":70" ++ more ++ "}}]}\n" });
}

test "a copied session gets the images it refers to, counts them apart, and keeps every byte of the conversation" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var rig: CopyRig = undefined;
    try rig.init();
    defer rig.deinit();
    const user = try rig.store(rig.dir, "image the user gave");
    const read = try rig.store(rig.dir, "image a tool read");
    const rejected = try rig.store(rig.dir, "image the provider rejected");
    const both = try rig.store(rig.dir, "image that is a tool output too");
    const damaged = try rig.store(rig.dir, "image damaged on disk");
    const decoy = try rig.store(rig.dir, "named only by a path");
    const missing: ToolResultDigest = ("0" ** 64).*;
    try std.Io.Dir.cwd().deleteFile(std.testing.io, try std.fmt.allocPrint(a, "{s}/tool-results/sha256/{s}.blob", .{ rig.dir, &damaged }));
    try testWriteFile(a, try std.fmt.allocPrint(a, "{s}/tool-results/sha256", .{rig.dir}), try std.fmt.allocPrint(a, "{s}.blob", .{&damaged}), "changed");
    const decoy_path = try std.json.Stringify.valueAlloc(a, try std.fmt.allocPrint(a, "{s}/tool-results/sha256/{s}.blob", .{ rig.dir, &decoy }), .{});
    var lines: std.Io.Writer.Allocating = .init(a);
    const named = struct {
        fn id(arena: std.mem.Allocator, digest: *const ToolResultDigest) ![]const u8 {
            return std.fmt.allocPrint(arena, "sha256:{s}", .{digest});
        }
    }.id;
    for ([_][]const u8{
        try imageLine(a, .text, "[kept in the session]", try named(a, &user), ""),
        try imageLine(a, .text, "[shown again]", try named(a, &user), ""),
        try imageLine(a, .tool_result, "[kept in the session]", try named(a, &read), ""),
        try imageLine(a, .text, "[rejected: Unsupported image]", try named(a, &rejected), ",\"withheld\":\"provider_rejected\""),
        try imageLine(a, .tool_result, "[more keys]", try named(a, &both), ",\"width\":1,\"path\":\"/etc/passwd\",\"later\":{\"b\":2,  \"a\":[1]}"),
        try imageLine(a, .text, "[gone]", try named(a, &missing), ""),
        try imageLine(a, .text, "[damaged]", try named(a, &damaged), ""),
        try imageLine(a, .text, "[bad id]", "sha256:ABC", ""),
        try std.fmt.allocPrint(a, "{{\"role\":\"user\",\"blocks\":[{{\"type\":\"text\",\"text\":\"[not an object]\",\"image_ref\":{s}}}]}}\n", .{decoy_path}),
    }) |line| try lines.writer.writeAll(line);
    try rig.save(&.{both}, lines.written());
    const before = try rig.fingerprint();
    const Seen = struct {
        var last: CopyProgress = undefined;
        fn report(_: *anyopaque, progress: CopyProgress) void {
            last = progress;
        }
    };
    var context: u8 = 0;
    const copied = try rig.copy(.{ .observer = .{ .context = &context, .report = Seen.report } });
    const results = copied.tool_results;
    try std.testing.expectEqual(ImagesCopied{ .referenced = 8, .copied = 4, .missing = 1, .failed = 3 }, results.images.?);
    try std.testing.expectEqual(@as(usize, 8), results.referenced);
    try std.testing.expectEqual(@as(usize, 4), results.copied);
    try std.testing.expectEqual(@as(usize, 1), results.missing);
    try std.testing.expectEqual(@as(usize, 3), results.failed);
    try std.testing.expectEqual(@as(usize, 6), Seen.last.files_total);
    try std.testing.expectEqual(@as(usize, 6), Seen.last.files_done);
    const dir = try rig.copyDir(copied.id);
    defer std.testing.allocator.free(dir);
    for ([_]*const ToolResultDigest{ &user, &read, &rejected, &both, &missing, &damaged, &decoy }, 0..) |digest, index| {
        const path = try rig.blobPath(dir, digest);
        defer std.testing.allocator.free(path);
        try std.testing.expectEqual(index < 4, pfs.exists(path.ptr));
    }
    const original = try testReadFile(a, rig.dir, "transcript.jsonl");
    try std.testing.expectEqualStrings(original, try testReadFile(a, dir, "transcript.jsonl"));
    try std.testing.expectEqual(before, try rig.fingerprint());
}

test "a full disk leaves no copy and is not counted as a file that failed, and the next copy works" {
    if (is_windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var rig: CopyRig = undefined;
    try rig.init();
    defer rig.deinit();
    const first = try rig.store(rig.dir, "fits");
    const second = try rig.store(rig.dir, "does not fit");
    try rig.save(&.{ first, second }, "");
    const Full = struct {
        var files: usize = 0;
        fn write(fd: pfs.Fd, bytes: []const u8) CopyError!void {
            files += 1;
            if (files == 2) return error.NoSpace;
            if (!pfs.writeAll(fd, bytes)) return error.WriteFailed;
        }
    };
    Full.files = 0;
    testing_hooks.write_override = Full.write;
    const refused = rig.copy(.{});
    testing_hooks.write_override = null;
    try std.testing.expectError(error.NoSpace, refused);
    try std.testing.expectEqual(@as(usize, 1), try rig.sessions());
    const copied = try rig.copy(.{});
    try std.testing.expectEqual(@as(usize, 2), copied.tool_results.copied);
    const list = try transcript.listSessions(CopyRig.cwd, .{ .path = rig.root }, a);
    defer transcript.freeSessionList(list, a);
    try std.testing.expectEqual(@as(usize, 2), list.len);
}

test "a tool result whose size cannot be read leaves the total unknown, never zero" {
    if (is_windows or std.c.geteuid() == 0) return error.SkipZigTest;
    const a = std.testing.allocator;
    var rig: CopyRig = undefined;
    try rig.init();
    defer rig.deinit();
    const digest = try rig.store(rig.dir, "behind a closed directory");
    try rig.save(&.{digest}, "");
    const store_dir = try std.fmt.allocPrintSentinel(a, "{s}/tool-results", .{rig.dir}, 0);
    defer a.free(store_dir);
    try std.testing.expectEqual(@as(c_int, 0), pfs.chmod(store_dir.ptr, 0));
    defer _ = pfs.chmod(store_dir.ptr, 0o700);
    const Seen = struct {
        var total: ?u64 = 0;
        fn report(_: *anyopaque, progress: CopyProgress) void {
            total = progress.bytes_total;
        }
    };
    var context: u8 = 0;
    const copied = try rig.copy(.{ .observer = .{ .context = &context, .report = Seen.report } });
    try std.testing.expect(Seen.total == null);
    try std.testing.expectEqual(@as(usize, 1), copied.tool_results.failed);
    try std.testing.expectEqual(@as(usize, 0), copied.tool_results.missing);
}

test "a copy left behind by a crash is gone after the next copy, and one still being made is not" {
    const a = std.testing.allocator;
    var rig: CopyRig = undefined;
    try rig.init();
    defer rig.deinit();
    try rig.save(&.{}, "");
    const crashed = try rig.copyDir(transcript.genSessionId());
    defer a.free(crashed);
    const running = try rig.copyDir(transcript.genSessionId());
    defer a.free(running);
    try testWriteFile(a, crashed, session_copy.MARKER_NAME, "");
    try testWriteFile(a, crashed, "transcript.jsonl", "{}\n");
    try util_fs.mkdirParents(running);
    var held = try session_lock.SessionLock.acquire(running);
    defer held.release();
    try session_copy.begin(running, &held);
    _ = try rig.copy(.{});
    for ([_]struct { []const u8, bool }{ .{ crashed, false }, .{ running, true } }) |expected| {
        const path = try a.dupeZ(u8, expected[0]);
        defer a.free(path);
        try std.testing.expectEqual(expected[1], pfs.exists(path.ptr));
    }
}

test "a move started elsewhere leaves the unfinished files of a running copy alone and removes them once nobody holds the session" {
    const a = std.testing.allocator;
    var rig: CopyRig = undefined;
    try rig.init();
    defer rig.deinit();
    const digest = try rig.store(rig.dir, "a tool result copied while another process cleans up");
    try rig.save(&.{digest}, "");

    const Cleaner = struct {
        var root: []const u8 = "";
        var calls: usize = 0;
        var removed: usize = 0;

        fn whileCopying(fd: pfs.Fd, bytes: []const u8) CopyError!void {
            calls += 1;
            removed += cleanStaleStagingDirs(std.testing.allocator, root) catch return error.WriteFailed;
            if (!pfs.writeAll(fd, bytes)) return error.WriteFailed;
        }
    };
    Cleaner.root = rig.root;
    Cleaner.calls = 0;
    Cleaner.removed = 0;
    testing_hooks.clone_disabled = true;
    defer testing_hooks.clone_disabled = false;
    testing_hooks.write_override = Cleaner.whileCopying;
    defer testing_hooks.write_override = null;
    const copied = try rig.copy(.{});
    testing_hooks.write_override = null;
    try std.testing.expect(Cleaner.calls > 0);
    try std.testing.expectEqual(@as(usize, 0), Cleaner.removed);
    try std.testing.expectEqual(@as(usize, 1), copied.tool_results.copied);
    try std.testing.expectEqual(@as(usize, 0), copied.tool_results.failed);

    const dir = try rig.copyDir(copied.id);
    defer a.free(dir);
    const blobs = try std.fmt.allocPrint(a, "{s}/tool-results/sha256", .{dir});
    defer a.free(blobs);
    try testWriteFile(a, blobs, STAGING_PREFIX ++ "blob-1-1.tmp", "half");
    try testWriteFile(a, dir, STAGING_PREFIX ++ "file-1-1.tmp", "half");
    {
        var held = try session_lock.SessionLock.acquire(dir);
        defer held.release();
        try std.testing.expectEqual(@as(usize, 0), try cleanStaleStagingDirs(a, rig.root));
    }
    try std.testing.expectEqual(@as(usize, 2), try cleanStaleStagingDirs(a, rig.root));
}

const TargetCase = struct {
    name: []const u8,
    falls_back: bool,
    prepare: *const fn (dir: std.Io.Dir) anyerror!void,
    needs: enum { nothing, permissions, links } = .nothing,

    const io = std.testing.io;

    fn mode(dir: std.Io.Dir, comptime path: []const u8, bits: c_uint) !void {
        var buf: [std.fs.max_path_bytes + path.len + 2]u8 = undefined;
        const len = try dir.realPath(io, buf[0..std.fs.max_path_bytes]);
        _ = try std.fmt.bufPrintZ(buf[len..], std.fs.path.sep_str ++ path, .{});
        try std.testing.expectEqual(@as(c_int, 0), pfs.chmod(@ptrCast(&buf), bits));
    }

    fn nothing(_: std.Io.Dir) !void {}

    fn parentReadOnly(dir: std.Io.Dir) !void {
        try dir.createDirPath(io, "metask");
        try mode(dir, "metask", 0o500);
    }

    fn empty(dir: std.Io.Dir) !void {
        try dir.createDirPath(io, "metask/sessions");
    }

    fn readOnly(dir: std.Io.Dir) !void {
        try empty(dir);
        try mode(dir, "metask/sessions", 0o500);
    }

    fn readOnlyWithLock(dir: std.Io.Dir) !void {
        try empty(dir);
        try dir.writeFile(io, .{ .sub_path = "metask/sessions/" ++ MIGRATION_LOCK_NAME, .data = "" });
        try mode(dir, "metask/sessions", 0o500);
    }

    fn readOnlyWithLockAndProjects(dir: std.Io.Dir) !void {
        try dir.createDirPath(io, "metask/sessions/projects");
        try readOnlyWithLock(dir);
    }

    fn projectsReadOnly(dir: std.Io.Dir) !void {
        try dir.createDirPath(io, "metask/sessions/projects");
        try mode(dir, "metask/sessions/projects", 0o500);
    }

    fn lockReadOnly(dir: std.Io.Dir) !void {
        try empty(dir);
        try dir.writeFile(io, .{ .sub_path = "metask/sessions/" ++ MIGRATION_LOCK_NAME, .data = "" });
        try mode(dir, "metask/sessions/" ++ MIGRATION_LOCK_NAME, 0o400);
    }

    fn lockIsDirectory(dir: std.Io.Dir) !void {
        try dir.createDirPath(io, "metask/sessions/" ++ MIGRATION_LOCK_NAME);
    }

    fn lockIsLink(dir: std.Io.Dir) !void {
        try empty(dir);
        try dir.writeFile(io, .{ .sub_path = "elsewhere", .data = "" });
        try dir.symLink(io, "../../elsewhere", "metask/sessions/" ++ MIGRATION_LOCK_NAME, .{});
    }

    fn rootIsFile(dir: std.Io.Dir) !void {
        try dir.createDirPath(io, "metask");
        try dir.writeFile(io, .{ .sub_path = "metask/sessions", .data = "" });
    }

    fn projectsIsFile(dir: std.Io.Dir) !void {
        try empty(dir);
        try dir.writeFile(io, .{ .sub_path = "metask/sessions/projects", .data = "" });
    }

    fn rootIsLink(dir: std.Io.Dir) !void {
        try dir.createDirPath(io, "metask");
        try dir.createDirPath(io, "volume");
        try dir.symLink(io, "../volume", "metask/sessions", .{ .is_directory = true });
    }

    fn entries(a: std.mem.Allocator, dir: std.Io.Dir) ![]u8 {
        var listing: std.Io.Writer.Allocating = .init(a);
        errdefer listing.deinit();
        var opened = try dir.openDir(io, ".", .{ .iterate = true });
        defer opened.close(io);
        var walker = try opened.walk(a);
        defer walker.deinit();
        while (try walker.next(io)) |entry| try listing.writer.print("{s}\n", .{entry.path});
        return listing.toOwnedSlice();
    }

    fn unlock(dir: std.Io.Dir) void {
        inline for ([_][]const u8{ "metask", "metask/sessions", "metask/sessions/projects" }) |path| mode(dir, path, 0o700) catch {};
    }
};

test "what a start would do about the shared directory is told beforehand without touching it, and the start then does that" {
    const a = std.testing.allocator;
    const denies = !is_windows and std.c.geteuid() != 0;
    for ([_]TargetCase{
        .{ .name = "nothing there yet", .falls_back = false, .prepare = TargetCase.nothing },
        .{ .name = "parent read-only", .falls_back = true, .prepare = TargetCase.parentReadOnly, .needs = .permissions },
        .{ .name = "empty", .falls_back = false, .prepare = TargetCase.empty },
        .{ .name = "read-only", .falls_back = true, .prepare = TargetCase.readOnly, .needs = .permissions },
        .{ .name = "read-only with a lock", .falls_back = true, .prepare = TargetCase.readOnlyWithLock, .needs = .permissions },
        .{ .name = "read-only with a lock and room for sessions", .falls_back = false, .prepare = TargetCase.readOnlyWithLockAndProjects, .needs = .permissions },
        .{ .name = "projects read-only", .falls_back = true, .prepare = TargetCase.projectsReadOnly, .needs = .permissions },
        .{ .name = "lock read-only", .falls_back = true, .prepare = TargetCase.lockReadOnly, .needs = .permissions },
        .{ .name = "lock is a directory", .falls_back = true, .prepare = TargetCase.lockIsDirectory },
        .{ .name = "lock is a link", .falls_back = true, .prepare = TargetCase.lockIsLink, .needs = .links },
        .{ .name = "a file in its place", .falls_back = true, .prepare = TargetCase.rootIsFile },
        .{ .name = "projects is a file", .falls_back = true, .prepare = TargetCase.projectsIsFile },
        .{ .name = "a link to a directory", .falls_back = false, .prepare = TargetCase.rootIsLink, .needs = .links },
    }) |case| {
        errdefer std.debug.print("case: {s}\n", .{case.name});
        switch (case.needs) {
            .nothing => {},
            .permissions => if (!denies) continue,
            .links => if (is_windows) continue,
        }
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        defer TargetCase.unlock(tmp.dir);
        var root_buf: [std.fs.max_path_bytes]u8 = undefined;
        const base = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
        const legacy = try std.fmt.allocPrint(a, "{s}/legacy", .{base});
        defer a.free(legacy);
        const shared = try std.fmt.allocPrint(a, "{s}/metask/sessions", .{base});
        defer a.free(shared);
        try case.prepare(tmp.dir);

        const before = try TargetCase.entries(a, tmp.dir);
        defer a.free(before);
        const told = sessionsInUse(shared, legacy).describe();
        const after = try TargetCase.entries(a, tmp.dir);
        defer a.free(after);
        try std.testing.expectEqualStrings(before, after);
        try std.testing.expectEqualStrings(if (case.falls_back) "fallback" else "unverified", told.state);
        try std.testing.expectEqualStrings("permissions", told.basis.?);
        try std.testing.expectEqual(case.falls_back, told.reason != null);

        var outcome = try runStartupMigrationWith(a, legacy, shared, .{ .once_per_process = true });
        defer outcome.deinit(a);
        try std.testing.expectEqual(case.falls_back, outcome.used_fallback);
        try std.testing.expectEqualStrings(outcome.effective_sessions_root, told.path.?);
        const decided = sessionsInUse(shared, legacy).describe();
        try std.testing.expectEqualStrings(if (case.falls_back) "fallback" else "confirmed", decided.state);
        try std.testing.expectEqualStrings("this_process", decided.basis.?);
        try std.testing.expectEqualStrings(outcome.effective_sessions_root, decided.path.?);
    }
}

test "where nothing can fall back the configured directory is the one in use, and what cannot be judged is unknown" {
    const configured = sessionsInUse("/somewhere/sessions", null).describe();
    try std.testing.expectEqualStrings("confirmed", configured.state);
    try std.testing.expectEqualStrings("configuration", configured.basis.?);
    try std.testing.expectEqualStrings("/somewhere/sessions", configured.path.?);
    try std.testing.expectEqualStrings("confirmed", sessionsInUse("/same", "/same").describe().state);
    const nowhere = sessionsInUse("", "/legacy").describe();
    try std.testing.expectEqualStrings("unknown", nowhere.state);
    try std.testing.expect(nowhere.path == null and nowhere.basis == null and nowhere.reason == null);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    const late: MigrationTargetCheck = .{ .deadline = 0 };
    try std.testing.expectEqual(pfs.WriteAccess.unknown, late.run(base));
    if (is_windows or std.c.geteuid() == 0) return;
    try tmp.dir.symLink(std.testing.io, "gone", "dangling", .{});
    const dangling = try std.fmt.allocPrint(std.testing.allocator, "{s}/dangling", .{base});
    defer std.testing.allocator.free(dangling);
    try std.testing.expectEqualStrings("unknown", sessionsInUse(dangling, "/legacy").describe().state);
    try tmp.dir.createDirPath(std.testing.io, "metask/sessions");
    try TargetCase.mode(tmp.dir, "metask", 0);
    defer TargetCase.unlock(tmp.dir);
    const hidden = try std.fmt.allocPrint(std.testing.allocator, "{s}/metask/sessions", .{base});
    defer std.testing.allocator.free(hidden);
    try std.testing.expectEqualStrings("unknown", sessionsInUse(hidden, "/legacy").describe().state);
}

fn testTreeSnapshot(allocator: std.mem.Allocator, root: []const u8) ![]u8 {
    var paths: std.ArrayList([]u8) = .empty;
    defer {
        for (paths.items) |p| allocator.free(p);
        paths.deinit(allocator);
    }
    var opened = try std.Io.Dir.openDirAbsolute(std.testing.io, root, .{ .iterate = true });
    defer opened.close(std.testing.io);
    var walker = try opened.walk(allocator);
    defer walker.deinit();
    while (try walker.next(std.testing.io)) |entry| {
        if (entry.kind != .file) continue;
        try paths.append(allocator, try allocator.dupe(u8, entry.path));
    }
    sortNames(paths.items);
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    for (paths.items) |rel| {
        const bytes = try testReadFile(allocator, root, rel);
        defer allocator.free(bytes);
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
        const hex = std.fmt.bytesToHex(digest, .lower);
        try out.writer.print("{s}:{s}\n", .{ rel, hex });
    }
    return out.toOwnedSlice();
}

fn testSeedSession(allocator: std.mem.Allocator, root: []const u8, cwd_hash: []const u8, sid: []const u8, transcript_bytes: []const u8) ![]u8 {
    const dir = try std.fmt.allocPrint(allocator, "{s}/projects/{s}/{s}", .{ root, cwd_hash, sid });
    errdefer allocator.free(dir);
    try util_fs.mkdirParents(dir);
    try testWriteFile(allocator, dir, "meta.json", "{\"model\":\"m\",\"last_modified_ns\":1,\"message_count\":1,\"title_guess\":\"t\"}\n");
    try testWriteFile(allocator, dir, "transcript.jsonl", transcript_bytes);
    return dir;
}

fn testLegacy0191Fingerprint(allocator: std.mem.Allocator, legacy_state_root: []const u8) !u64 {
    var unreadable = false;
    var hasher = std.hash.Wyhash.init(0);
    const projects = try std.fmt.allocPrint(allocator, "{s}/projects", .{legacy_state_root});
    defer allocator.free(projects);
    const cwd_hashes = try listNoting(allocator, projects, &unreadable);
    defer freeStringSlice(allocator, cwd_hashes);
    sortNames(cwd_hashes);
    for (cwd_hashes) |cwd_hash| {
        if (!isSafeDirComponent(cwd_hash)) continue;
        hasher.update(cwd_hash);
        hasher.update("/");
        const proj_dir = try std.fmt.allocPrintSentinel(allocator, "{s}/{s}", .{ projects, cwd_hash }, 0);
        defer allocator.free(proj_dir);
        const is_file = if (pfs.statNoFollow(proj_dir.ptr)) |st| st.kind == .regular else |_| false;
        if (!is_file) try fingerprintSessionEntries(allocator, &hasher, proj_dir, &unreadable);
    }
    hasher.update("\x00agentcore\x00");
    const agentcore = try std.fmt.allocPrint(allocator, "{s}/agentcore/sessions", .{legacy_state_root});
    defer allocator.free(agentcore);
    try fingerprintSessionEntries(allocator, &hasher, agentcore, &unreadable);
    return hasher.final() | 1;
}

fn testLegacy0191Signature(allocator: std.mem.Allocator, session_dir: []const u8) !TranscriptSignature {
    const path_z = try std.fmt.allocPrintSentinel(allocator, "{s}/transcript.jsonl", .{session_dir}, 0);
    defer allocator.free(path_z);
    const fd = pfs.openReadSharedNoFollow(path_z.ptr);
    try std.testing.expect(fd >= 0);
    defer pfs.close(fd);
    const info = try pfs.fileInfo(fd);
    const tail_len = @min(info.size, SIGNATURE_TAIL_BYTES);
    var buf: [SIGNATURE_TAIL_BYTES]u8 = undefined;
    if (tail_len > 0) {
        try std.testing.expect(pfs.lseek(fd, @intCast(info.size - tail_len), .set) >= 0);
        try std.testing.expect(readExact(fd, buf[0..@intCast(tail_len)]));
    }
    return .{ .size = info.size, .tail = std.hash.Wyhash.hash(0, buf[0..@intCast(tail_len)]) };
}

test "concurrent open of canonical and longer legacy copy shares the canonical session lock" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    const sessions_root: transcript.StateRoot = .{ .path = base };
    const cwd = "/work/proj/";
    const hashes = try transcript.sessionCwdHashes(a, cwd);
    const legacy_hash = hashes.legacySlice()[0];
    const sid = SessionId.fromSlice("019a00000000000000000201").?;
    const line1 = "{\"role\":\"user\",\"blocks\":[{\"type\":\"text\",\"text\":\"one\"}]}\n";
    const line2 = "{\"role\":\"assistant\",\"blocks\":[{\"type\":\"text\",\"text\":\"two\"}]}\n";

    const canon_dir = try testSeedSession(a, base, hashes.canonical[0..], sid.asSlice(), line1);
    defer a.free(canon_dir);
    const legacy_dir = try testSeedSession(a, base, legacy_hash[0..], sid.asSlice(), line1 ++ line2);
    defer a.free(legacy_dir);

    const old_path = try transcript.sessionDir(a, sessions_root, cwd, sid);
    defer a.free(old_path);
    try std.testing.expectEqualStrings(canon_dir, old_path);

    {
        var old_lock = try session_lock.SessionLock.acquireWith(old_path, .{ .wait_ms = 0 });
        defer old_lock.release();
        const resolved = (try transcript.resolveExistingSessionDirWithLegacyRoot(a, sessions_root, null, cwd, sid)).?;
        defer a.free(resolved.path);
        try std.testing.expectEqualStrings(canon_dir, resolved.path);
        try std.testing.expect(!resolved.is_legacy_hash);
        try std.testing.expectError(error.SessionAlreadyOpen, session_lock.SessionLock.acquireWith(resolved.path, .{ .wait_ms = 0 }));
    }

    {
        const resolved = (try transcript.resolveExistingSessionDirWithLegacyRoot(a, sessions_root, null, cwd, sid)).?;
        defer a.free(resolved.path);
        try std.testing.expectEqualStrings(canon_dir, resolved.path);
        try std.testing.expect(!resolved.is_legacy_hash);
        var new_lock = try session_lock.SessionLock.acquireWith(resolved.path, .{ .wait_ms = 0 });
        defer new_lock.release();
        try std.testing.expectError(error.SessionAlreadyOpen, session_lock.SessionLock.acquireWith(old_path, .{ .wait_ms = 0 }));
    }
}

test "single shared copy under canonical hash is refreshed in place without creating a legacy-hash duplicate" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    const old_root = try std.fmt.allocPrint(a, "{s}/old", .{base});
    defer a.free(old_root);
    const new_root = try std.fmt.allocPrint(a, "{s}/new", .{base});
    defer a.free(new_root);

    const sid = "019a00000000000000000101";
    const h_old = "1111111111111111";
    const h_canon = "2222222222222222";
    const line1 = "{\"role\":\"user\",\"blocks\":[{\"type\":\"text\",\"text\":\"one\"}]}\n";
    const old_plus = line1 ++ "{\"role\":\"assistant\",\"blocks\":[{\"type\":\"text\",\"text\":\"two\"}]}\n";

    const old_dir = try testSeedSession(a, old_root, h_old, sid, old_plus);
    defer a.free(old_dir);
    const canon_dir = try testSeedSession(a, new_root, h_canon, sid, line1);
    defer a.free(canon_dir);

    const before = try testTreeSnapshot(a, old_root);
    defer a.free(before);

    var report = try migrate(a, old_root, new_root, .{});
    defer report.deinit(a);

    const after = try testTreeSnapshot(a, old_root);
    defer a.free(after);
    try std.testing.expectEqualStrings(before, after);

    try std.testing.expectEqual(@as(usize, 0), report.migrated.len);
    try std.testing.expectEqual(@as(usize, 1), report.refreshed.len);
    try std.testing.expectEqual(@as(usize, 0), report.diverged.len);

    const refreshed_bytes = try testReadFile(a, canon_dir, "transcript.jsonl");
    defer a.free(refreshed_bytes);
    try std.testing.expectEqualStrings(old_plus, refreshed_bytes);

    const dup_z = try std.fmt.allocPrintSentinel(a, "{s}/projects/{s}/{s}", .{ new_root, h_old, sid }, 0);
    defer a.free(dup_z);
    try std.testing.expect(!pfs.exists(dup_z.ptr));
}

test "two shared copies both shorter than legacy are both refreshed in place" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    const old_root = try std.fmt.allocPrint(a, "{s}/old", .{base});
    defer a.free(old_root);
    const new_root = try std.fmt.allocPrint(a, "{s}/new", .{base});
    defer a.free(new_root);

    const sid = "019a00000000000000000102";
    const h_old = "aaaaaaaaaaaaaaaa";
    const h_canon = "bbbbbbbbbbbbbbbb";
    const h_third = "cccccccccccccccc";
    const l1 = "{\"role\":\"user\",\"blocks\":[{\"type\":\"text\",\"text\":\"1\"}]}\n";
    const l2 = "{\"role\":\"assistant\",\"blocks\":[{\"type\":\"text\",\"text\":\"2\"}]}\n";
    const l3 = "{\"role\":\"user\",\"blocks\":[{\"type\":\"text\",\"text\":\"3\"}]}\n";
    const l4 = "{\"role\":\"assistant\",\"blocks\":[{\"type\":\"text\",\"text\":\"4\"}]}\n";
    const l5 = "{\"role\":\"user\",\"blocks\":[{\"type\":\"text\",\"text\":\"5\"}]}\n";
    const two = l1 ++ l2;
    const three = l1 ++ l2 ++ l3;
    const five = l1 ++ l2 ++ l3 ++ l4 ++ l5;

    const old_dir = try testSeedSession(a, old_root, h_old, sid, five);
    defer a.free(old_dir);
    const canon_dir = try testSeedSession(a, new_root, h_canon, sid, two);
    defer a.free(canon_dir);
    const legacy_new_dir = try testSeedSession(a, new_root, h_old, sid, three);
    defer a.free(legacy_new_dir);

    const before = try testTreeSnapshot(a, old_root);
    defer a.free(before);

    var report = try migrate(a, old_root, new_root, .{});
    defer report.deinit(a);

    const after = try testTreeSnapshot(a, old_root);
    defer a.free(after);
    try std.testing.expectEqualStrings(before, after);

    try std.testing.expectEqual(@as(usize, 0), report.diverged.len);
    try std.testing.expectEqual(@as(usize, 0), report.migrated.len);
    try std.testing.expectEqual(@as(usize, 1), report.refreshed.len);
    try std.testing.expectEqual(@as(usize, 1), report.signatures.len);

    const c_bytes = try testReadFile(a, canon_dir, "transcript.jsonl");
    defer a.free(c_bytes);
    try std.testing.expectEqualStrings(five, c_bytes);

    const l_bytes = try testReadFile(a, legacy_new_dir, "transcript.jsonl");
    defer a.free(l_bytes);
    try std.testing.expectEqualStrings(five, l_bytes);

    const third_z = try std.fmt.allocPrintSentinel(a, "{s}/projects/{s}/{s}", .{ new_root, h_third, sid }, 0);
    defer a.free(third_z);
    try std.testing.expect(!pfs.exists(third_z.ptr));
}

test "two identical shared copies matching legacy are skipped silently" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    const old_root = try std.fmt.allocPrint(a, "{s}/old", .{base});
    defer a.free(old_root);
    const new_root = try std.fmt.allocPrint(a, "{s}/new", .{base});
    defer a.free(new_root);

    const sid = "019a00000000000000000105";
    const h_old = "1212121212121212";
    const h_canon = "3434343434343434";
    const line1 = "{\"role\":\"user\",\"blocks\":[{\"type\":\"text\",\"text\":\"one\"}]}\n";
    const line2 = "{\"role\":\"assistant\",\"blocks\":[{\"type\":\"text\",\"text\":\"two\"}]}\n";
    const content = line1 ++ line2;

    const old_dir = try testSeedSession(a, old_root, h_old, sid, content);
    defer a.free(old_dir);
    const canon_dir = try testSeedSession(a, new_root, h_canon, sid, content);
    defer a.free(canon_dir);
    const legacy_new_dir = try testSeedSession(a, new_root, h_old, sid, content);
    defer a.free(legacy_new_dir);

    const before_old = try testTreeSnapshot(a, old_root);
    defer a.free(before_old);

    var report = try migrate(a, old_root, new_root, .{});
    defer report.deinit(a);

    const after_old = try testTreeSnapshot(a, old_root);
    defer a.free(after_old);
    try std.testing.expectEqualStrings(before_old, after_old);

    try std.testing.expectEqual(@as(usize, 0), report.diverged.len);
    try std.testing.expectEqual(@as(usize, 0), report.migrated.len);
    try std.testing.expectEqual(@as(usize, 0), report.refreshed.len);
    try std.testing.expectEqual(@as(usize, 1), report.skipped_existing);

    const c_bytes = try testReadFile(a, canon_dir, "transcript.jsonl");
    defer a.free(c_bytes);
    try std.testing.expectEqualStrings(content, c_bytes);
    const l_bytes = try testReadFile(a, legacy_new_dir, "transcript.jsonl");
    defer a.free(l_bytes);
    try std.testing.expectEqualStrings(content, l_bytes);
}

test "true diverged copy is preserved untouched and reported once" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    const old_root = try std.fmt.allocPrint(a, "{s}/old", .{base});
    defer a.free(old_root);
    const new_root = try std.fmt.allocPrint(a, "{s}/new", .{base});
    defer a.free(new_root);

    const sid = "019a00000000000000000103";
    const h_old = "eeeeeeeeeeeeeeee";
    const h_canon = "ffffffffffffffff";
    const line1 = "{\"role\":\"user\",\"blocks\":[{\"type\":\"text\",\"text\":\"one\"}]}\n";
    const branch_a = line1 ++ "{\"role\":\"assistant\",\"blocks\":[{\"type\":\"text\",\"text\":\"branch-a\"}]}\n";
    const branch_b = line1 ++ "{\"role\":\"assistant\",\"blocks\":[{\"type\":\"text\",\"text\":\"branch-b\"}]}\n";
    const branch_c = line1 ++ "{\"role\":\"assistant\",\"blocks\":[{\"type\":\"text\",\"text\":\"branch-c\"}]}\n";

    const old_dir = try testSeedSession(a, old_root, h_old, sid, branch_a);
    defer a.free(old_dir);
    const canon_dir = try testSeedSession(a, new_root, h_canon, sid, branch_b);
    defer a.free(canon_dir);
    const legacy_new_dir = try testSeedSession(a, new_root, h_old, sid, branch_c);
    defer a.free(legacy_new_dir);

    const before = try testTreeSnapshot(a, old_root);
    defer a.free(before);
    var report = try migrate(a, old_root, new_root, .{});
    defer report.deinit(a);
    const after = try testTreeSnapshot(a, old_root);
    defer a.free(after);
    try std.testing.expectEqualStrings(before, after);

    try std.testing.expectEqual(@as(usize, 0), report.refreshed.len);
    try std.testing.expectEqual(@as(usize, 1), report.diverged.len);
    const c_bytes = try testReadFile(a, canon_dir, "transcript.jsonl");
    defer a.free(c_bytes);
    const l_bytes = try testReadFile(a, legacy_new_dir, "transcript.jsonl");
    defer a.free(l_bytes);
    try std.testing.expectEqualStrings(branch_b, c_bytes);
    try std.testing.expectEqualStrings(branch_c, l_bytes);
}

test "multi-copy locked copy withholds signature until unlocked retry" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    const old_root = try std.fmt.allocPrint(a, "{s}/old", .{base});
    defer a.free(old_root);
    const new_root = try std.fmt.allocPrint(a, "{s}/new", .{base});
    defer a.free(new_root);

    const sid = "019a00000000000000000106";
    const h_old = "1010101010101010";
    const h_canon = "2020202020202020";
    const l1 = "{\"role\":\"user\",\"blocks\":[{\"type\":\"text\",\"text\":\"1\"}]}\n";
    const l2 = "{\"role\":\"assistant\",\"blocks\":[{\"type\":\"text\",\"text\":\"2\"}]}\n";
    const l3 = "{\"role\":\"user\",\"blocks\":[{\"type\":\"text\",\"text\":\"3\"}]}\n";
    const short_tr = l1;
    const full_tr = l1 ++ l2 ++ l3;

    const old_dir = try testSeedSession(a, old_root, h_old, sid, full_tr);
    defer a.free(old_dir);
    const canon_dir = try testSeedSession(a, new_root, h_canon, sid, short_tr);
    defer a.free(canon_dir);
    const legacy_new_dir = try testSeedSession(a, new_root, h_old, sid, short_tr);
    defer a.free(legacy_new_dir);

    {
        var lock = try session_lock.SessionLock.acquireWith(canon_dir, .{ .wait_ms = 0 });
        defer lock.release();
        var r1 = try migrate(a, old_root, new_root, .{});
        defer r1.deinit(a);
        try std.testing.expectEqual(@as(usize, 1), r1.skipped_locked.len);
        try std.testing.expectEqual(@as(usize, 0), r1.signatures.len);
        try std.testing.expect(r1.compare_incomplete);
        const l_bytes = try testReadFile(a, legacy_new_dir, "transcript.jsonl");
        defer a.free(l_bytes);
        try std.testing.expectEqualStrings(full_tr, l_bytes);
    }

    var r2 = try migrate(a, old_root, new_root, .{});
    defer r2.deinit(a);
    try std.testing.expectEqual(@as(usize, 0), r2.skipped_locked.len);
    try std.testing.expectEqual(@as(usize, 1), r2.signatures.len);
    const c_bytes = try testReadFile(a, canon_dir, "transcript.jsonl");
    defer a.free(c_bytes);
    try std.testing.expectEqualStrings(full_tr, c_bytes);
}

test "upgrade from 0.19.1 state rescans once without legacy changes and skips on second start" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    const old_root = try std.fmt.allocPrint(a, "{s}/old", .{base});
    defer a.free(old_root);
    const new_root = try std.fmt.allocPrint(a, "{s}/new", .{base});
    defer a.free(new_root);

    const sid = "019a00000000000000000107";
    const h_old = "4545454545454545";
    const h_canon = "5656565656565656";
    const l1 = "{\"role\":\"user\",\"blocks\":[{\"type\":\"text\",\"text\":\"1\"}]}\n";
    const l2 = "{\"role\":\"assistant\",\"blocks\":[{\"type\":\"text\",\"text\":\"2\"}]}\n";
    const l3 = "{\"role\":\"user\",\"blocks\":[{\"type\":\"text\",\"text\":\"3\"}]}\n";
    const l4 = "{\"role\":\"assistant\",\"blocks\":[{\"type\":\"text\",\"text\":\"4\"}]}\n";
    const l5 = "{\"role\":\"user\",\"blocks\":[{\"type\":\"text\",\"text\":\"5\"}]}\n";
    const two = l1 ++ l2;
    const five = l1 ++ l2 ++ l3 ++ l4 ++ l5;

    const old_dir = try testSeedSession(a, old_root, h_old, sid, five);
    defer a.free(old_dir);
    const legacy_new_dir = try testSeedSession(a, new_root, h_old, sid, five);
    defer a.free(legacy_new_dir);
    const canon_dir = try testSeedSession(a, new_root, h_canon, sid, two);
    defer a.free(canon_dir);

    const old_fp = try testLegacy0191Fingerprint(a, old_root);
    const old_sig = try testLegacy0191Signature(a, old_dir);
    try writeState(a, new_root, .{
        .legacy = old_root,
        .fingerprint = old_fp,
        .notified_unmoved = 0,
        .notified_diverged = 0,
        .signatures = &.{.{ .session_id = sid, .signature = old_sig }},
    });

    const before_old = try testTreeSnapshot(a, old_root);
    defer a.free(before_old);

    var first = try runStartupMigration(a, old_root, new_root);
    defer first.deinit(a);
    try std.testing.expect(!first.skipped_unchanged);
    try std.testing.expectEqual(@as(usize, 0), first.report.diverged.len);
    try std.testing.expectEqual(@as(usize, 1), first.report.refreshed.len);
    const c_bytes = try testReadFile(a, canon_dir, "transcript.jsonl");
    defer a.free(c_bytes);
    try std.testing.expectEqualStrings(five, c_bytes);
    const l_bytes = try testReadFile(a, legacy_new_dir, "transcript.jsonl");
    defer a.free(l_bytes);
    try std.testing.expectEqualStrings(five, l_bytes);

    var second = try runStartupMigration(a, old_root, new_root);
    defer second.deinit(a);
    try std.testing.expect(second.skipped_unchanged);

    const after_old = try testTreeSnapshot(a, old_root);
    defer a.free(after_old);
    try std.testing.expectEqualStrings(before_old, after_old);

    var parsed = try readState(a, new_root, .with_signatures);
    defer parsed.deinit(a);
    try std.testing.expect(parsed.fingerprint != 0);
    try std.testing.expect(parsed.fingerprint != old_fp);
    try std.testing.expect(parsed.signatures.get(sid) != null);
    try std.testing.expect(parsed.signatures.get(sid).?.tail != old_sig.tail);
}

test "L2 session_migrate: alternating startups between two legacy directories skip unchanged rescans and do not repeat notices" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    const legacy_a = try std.fmt.allocPrint(a, "{s}/legacy-a", .{base});
    defer a.free(legacy_a);
    const legacy_b = try std.fmt.allocPrint(a, "{s}/legacy-b", .{base});
    defer a.free(legacy_b);
    const shared = try std.fmt.allocPrint(a, "{s}/shared", .{base});
    defer a.free(shared);

    const h = transcript.hashCwd("/work/alternating");
    const tr_base = "{\"role\":\"user\",\"blocks\":[{\"type\":\"text\",\"text\":\"base\"}]}\n";
    const tr_div_a = "{\"role\":\"user\",\"blocks\":[{\"type\":\"text\",\"text\":\"legacy-a\"}]}\n";
    const tr_div_b = "{\"role\":\"user\",\"blocks\":[{\"type\":\"text\",\"text\":\"legacy-b\"}]}\n";
    const tr_shared = "{\"role\":\"user\",\"blocks\":[{\"type\":\"text\",\"text\":\"shared\"}]}\n";

    const sid_a_ok = transcript.genSessionId();
    const sid_a_bad = transcript.genSessionId();
    const sid_a_div = transcript.genSessionId();
    const sid_b_ok = transcript.genSessionId();
    const sid_b_bad = transcript.genSessionId();
    const sid_b_div = transcript.genSessionId();

    const dir_a_ok = try testSeedSession(a, legacy_a, h[0..], sid_a_ok.asSlice(), tr_base);
    defer a.free(dir_a_ok);
    const dir_a_bad = try transcript.sessionDirForHash(a, .{ .path = legacy_a }, h[0..], sid_a_bad);
    defer a.free(dir_a_bad);
    try testWriteFile(a, dir_a_bad, "note.txt", "anomalous");
    const dir_a_div = try testSeedSession(a, legacy_a, h[0..], sid_a_div.asSlice(), tr_div_a);
    defer a.free(dir_a_div);
    const dir_a_div_shared = try testSeedSession(a, shared, h[0..], sid_a_div.asSlice(), tr_shared);
    defer a.free(dir_a_div_shared);

    const dir_b_ok = try testSeedSession(a, legacy_b, h[0..], sid_b_ok.asSlice(), tr_base);
    defer a.free(dir_b_ok);
    const dir_b_bad = try transcript.sessionDirForHash(a, .{ .path = legacy_b }, h[0..], sid_b_bad);
    defer a.free(dir_b_bad);
    try testWriteFile(a, dir_b_bad, "note.txt", "anomalous");
    const dir_b_div = try testSeedSession(a, legacy_b, h[0..], sid_b_div.asSlice(), tr_div_b);
    defer a.free(dir_b_div);
    const dir_b_div_shared = try testSeedSession(a, shared, h[0..], sid_b_div.asSlice(), tr_shared);
    defer a.free(dir_b_div_shared);

    var r1 = try runStartupMigration(a, legacy_a, shared);
    defer r1.deinit(a);
    try std.testing.expect(!r1.skipped_unchanged);
    try std.testing.expectEqual(@as(usize, 1), r1.report.migrated.len);
    try std.testing.expect(r1.notice != null);

    var r2 = try runStartupMigration(a, legacy_b, shared);
    defer r2.deinit(a);
    try std.testing.expect(!r2.skipped_unchanged);
    try std.testing.expectEqual(@as(usize, 1), r2.report.migrated.len);
    try std.testing.expect(r2.notice != null);

    var r3 = try runStartupMigration(a, legacy_a, shared);
    defer r3.deinit(a);
    try std.testing.expect(r3.skipped_unchanged);
    try std.testing.expect(r3.notice == null);

    var r4 = try runStartupMigration(a, legacy_b, shared);
    defer r4.deinit(a);
    try std.testing.expect(r4.skipped_unchanged);
    try std.testing.expect(r4.notice == null);

    const sid_a_new = transcript.genSessionId();
    const dir_a_new = try testSeedSession(a, legacy_a, h[0..], sid_a_new.asSlice(), tr_base);
    defer a.free(dir_a_new);

    var r5 = try runStartupMigration(a, legacy_a, shared);
    defer r5.deinit(a);
    try std.testing.expect(!r5.skipped_unchanged);
    try std.testing.expectEqual(@as(usize, 1), r5.report.migrated.len);
    try std.testing.expect(r5.notice == null);

    var r6 = try runStartupMigration(a, legacy_b, shared);
    defer r6.deinit(a);
    try std.testing.expect(r6.skipped_unchanged);
    try std.testing.expect(r6.notice == null);
}

test "free-space check refuses copy before staging when target lacks room (#1796)" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    const legacy = try std.fmt.allocPrint(a, "{s}/legacy", .{base});
    defer a.free(legacy);
    const shared = try std.fmt.allocPrint(a, "{s}/shared", .{base});
    defer a.free(shared);
    const h = transcript.hashCwd("/work/nospace");
    const sid = transcript.genSessionId();
    const src_dir = try testSeedSession(a, legacy, h[0..], sid.asSlice(), "{\"role\":\"user\",\"blocks\":[{\"type\":\"text\",\"text\":\"hi\"}]}\n");
    defer a.free(src_dir);

    testing_hooks.available_disk_bytes_override = 1024;
    defer testing_hooks.available_disk_bytes_override = null;

    var report = try migrate(a, legacy, shared, .{});
    defer report.deinit(a);
    try std.testing.expectEqual(@as(usize, 0), report.migrated.len);
    try std.testing.expectEqual(@as(usize, 1), report.failed.len);
    try std.testing.expectEqualStrings("no_space", report.failed[0].reason);

    const dst_proj = try std.fmt.allocPrint(a, "{s}/projects/{s}", .{ shared, h[0..] });
    defer a.free(dst_proj);
    const names = try listEntryNames(a, dst_proj);
    defer freeStringSlice(a, names);
    try std.testing.expectEqual(@as(usize, 0), names.len);
}

test "stale deletion marker is pruned only when no copy remains anywhere (#1796)" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    const legacy = try std.fmt.allocPrint(a, "{s}/legacy", .{base});
    defer a.free(legacy);
    const shared = try std.fmt.allocPrint(a, "{s}/shared", .{base});
    defer a.free(shared);
    const h = transcript.hashCwd("/work/prune");

    const sid_gone = transcript.genSessionId();
    const sid_legacy = transcript.genSessionId();
    const sid_blob = transcript.genSessionId();

    const markers_dir = try std.fmt.allocPrint(a, "{s}/" ++ transcript.DELETED_MARKERS_DIR, .{shared});
    defer a.free(markers_dir);
    try testWriteFile(a, markers_dir, sid_gone.asSlice(), "");
    try testWriteFile(a, markers_dir, sid_legacy.asSlice(), "");
    try testWriteFile(a, markers_dir, sid_blob.asSlice(), "");

    const legacy_dir = try testSeedSession(a, legacy, h[0..], sid_legacy.asSlice(), "{\"role\":\"user\",\"blocks\":[{\"type\":\"text\",\"text\":\"keep\"}]}\n");
    defer a.free(legacy_dir);
    const blob_dir = try std.fmt.allocPrint(a, "{s}/agentcore/sessions/{s}/tool-results/sha256", .{ legacy, sid_blob.asSlice() });
    defer a.free(blob_dir);
    try testWriteFile(a, blob_dir, "keep.blob", "data");

    testing_hooks.deleted_marker_ttl_ns_override = 0;
    defer testing_hooks.deleted_marker_ttl_ns_override = null;

    var report = try migrate(a, legacy, shared, .{});
    defer report.deinit(a);

    const gone_z = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ markers_dir, sid_gone.asSlice() }, 0);
    defer a.free(gone_z);
    const legacy_z = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ markers_dir, sid_legacy.asSlice() }, 0);
    defer a.free(legacy_z);
    const blob_z = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ markers_dir, sid_blob.asSlice() }, 0);
    defer a.free(blob_z);
    try std.testing.expect(!pfs.exists(gone_z.ptr));
    try std.testing.expect(pfs.exists(legacy_z.ptr));
    try std.testing.expect(pfs.exists(blob_z.ptr));
}

test "blob-phase failure is reported separately from unmoved sessions (#1796)" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    const legacy = try std.fmt.allocPrint(a, "{s}/legacy", .{base});
    defer a.free(legacy);
    const shared = try std.fmt.allocPrint(a, "{s}/shared", .{base});
    defer a.free(shared);
    const h = transcript.hashCwd("/work/blobfail");
    const sid = transcript.genSessionId();

    const shared_dir = try testSeedSession(a, shared, h[0..], sid.asSlice(), "{\"role\":\"user\",\"blocks\":[{\"type\":\"text\",\"text\":\"ok\"}]}\n");
    defer a.free(shared_dir);
    const bad_blob_dir = try std.fmt.allocPrint(a, "{s}/agentcore/sessions/{s}/tool-results/sha256", .{ legacy, sid.asSlice() });
    defer a.free(bad_blob_dir);
    try testWriteFile(a, bad_blob_dir, "not-a-sha256.blob", "bad");

    var outcome = try runStartupMigration(a, legacy, shared);
    defer outcome.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), outcome.report.failed.len);
    try std.testing.expectEqualStrings("invalid_blob_name", outcome.report.failed[0].reason);
    try std.testing.expect(outcome.notice != null);
    try std.testing.expect(std.mem.indexOf(u8, outcome.notice.?, "was not moved") == null);
    try std.testing.expect(std.mem.indexOf(u8, outcome.notice.?, "were not moved") == null);
    try std.testing.expect(std.mem.indexOf(u8, outcome.notice.?, "tool-result blob copy failed") != null);
}
