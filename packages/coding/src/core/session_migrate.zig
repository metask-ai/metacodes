const std = @import("std");
const builtin = @import("builtin");
const pfs = @import("platform").fs;
const pdir = @import("platform").dir;
const platform_process = @import("platform").process;
const util_fs = @import("metacodes-base").util.fs;
const util_time = @import("metacodes-base").util.time;
const log = @import("metacodes-base").util.log;
const SessionId = @import("metacodes-kernel").session_id.SessionId;
const transcript = @import("transcript.zig");
const session_lock = @import("session_lock.zig");

const is_windows = builtin.os.tag == .windows;

pub const MIGRATION_LOCK_NAME = ".migration.lock";
pub const STAGING_PREFIX = ".migrating-";
pub const WINDOWS_RENAME_MAX_ATTEMPTS: usize = 8;
pub const WINDOWS_RENAME_RETRY_MS: u64 = 25;
const MAX_WALK_DEPTH: u32 = 16;
const SHA256_HEX_LEN: usize = 64;

var staging_seq: std.atomic.Value(u64) = .init(0);

pub const SessionCwdMapping = struct {
    session_id: []const u8,
    cwd: []const u8,
};

pub const MigrateOptions = struct {
    legacy_blobs_only: bool = false,
    session_cwd_map: []const SessionCwdMapping = &.{},
    dry_run: bool = false,
};

pub const MigratedEntry = struct {
    session_id: []const u8,
    blobs_copied: usize = 0,
    bytes_copied: u64 = 0,
};

pub const FailedEntry = struct {
    session_id: []const u8,
    reason: []const u8,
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
    lock_contended: bool = false,
    target_unwritable: bool = false,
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
        }
        if (self.failed.len > 0) allocator.free(self.failed);
        self.* = .{};
    }
};

pub const StartupMigrationOutcome = struct {
    effective_sessions_root: []const u8,
    used_fallback: bool = false,
    warning: ?[]u8 = null,
    report: MigrateReport = .{},

    pub fn deinit(self: *StartupMigrationOutcome, allocator: std.mem.Allocator) void {
        if (self.warning) |w| allocator.free(w);
        self.report.deinit(allocator);
        self.warning = null;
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
    var before_dir_rename: ?*const fn (staging: [:0]const u8, dst: [:0]const u8) void = null;
    var after_staging_created: ?*const fn (staging: [:0]const u8, target_root: []const u8) void = null;
    var write_override: ?*const fn (fd: pfs.Fd, bytes: []const u8) CopyError!void = null;
    var rename_override: ?*const fn (staging: [*:0]const u8, dst: [*:0]const u8) pfs.RenameDirError!void = null;
    var sleep_override: ?*const fn (ms: u64) void = null;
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
    lock_contended: bool = false,
    target_unwritable: bool = false,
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
        }
        self.failed.deinit(self.allocator);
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
        return .{
            .migrated = migrated,
            .missing_meta = missing_meta,
            .skipped_existing = self.skipped_existing,
            .skipped_empty = self.skipped_empty,
            .skipped_locked = skipped_locked,
            .skipped_anomalous = skipped_anomalous,
            .unmapped_orphans = unmapped_orphans,
            .failed = failed,
            .lock_contended = self.lock_contended,
            .target_unwritable = self.target_unwritable,
            .cleaned_stale_staging = self.cleaned_stale_staging,
        };
    }

    fn recordMigrated(self: *ReportBuilder, sid: []const u8, blobs_copied: usize, bytes_copied: u64) error{OutOfMemory}!void {
        for (self.migrated.items) |*entry| {
            if (std.mem.eql(u8, entry.session_id, sid)) {
                entry.blobs_copied += blobs_copied;
                entry.bytes_copied += bytes_copied;
                return;
            }
        }
        const owned_sid = try self.allocator.dupe(u8, sid);
        errdefer self.allocator.free(owned_sid);
        try self.migrated.append(self.allocator, .{
            .session_id = owned_sid,
            .blobs_copied = blobs_copied,
            .bytes_copied = bytes_copied,
        });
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
        const owned_sid = try self.allocator.dupe(u8, sid);
        errdefer self.allocator.free(owned_sid);
        const owned_reason = try self.allocator.dupe(u8, reason);
        errdefer self.allocator.free(owned_reason);
        try self.failed.append(self.allocator, .{
            .session_id = owned_sid,
            .reason = owned_reason,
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
        return .{ .fd = fd };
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
    pfs.tryLockExclusive(fd) catch {
        pfs.close(fd);
        return .locked;
    };
    if (dry_run) {
        pfs.close(fd);
        return .unlocked;
    }
    return .{ .held = fd };
}

pub fn runStartupMigration(
    allocator: std.mem.Allocator,
    legacy_state_root: []const u8,
    target_sessions_root: []const u8,
) error{OutOfMemory}!StartupMigrationOutcome {
    if (target_sessions_root.len == 0 or legacy_state_root.len == 0 or std.mem.eql(u8, legacy_state_root, target_sessions_root)) {
        return .{
            .effective_sessions_root = if (target_sessions_root.len > 0) target_sessions_root else legacy_state_root,
        };
    }

    var report = try migrate(allocator, legacy_state_root, target_sessions_root, .{});
    errdefer report.deinit(allocator);

    if (report.target_unwritable) {
        const warning = try std.fmt.allocPrint(
            allocator,
            "warning: shared sessions directory '{s}' is not writable; falling back to '{s}' for this run (existing sessions remain intact; new turns written under the fallback stay in the legacy directory)",
            .{ target_sessions_root, legacy_state_root },
        );
        return .{
            .effective_sessions_root = legacy_state_root,
            .used_fallback = true,
            .warning = warning,
            .report = report,
        };
    }

    return .{
        .effective_sessions_root = target_sessions_root,
        .used_fallback = false,
        .warning = null,
        .report = report,
    };
}

pub fn migrate(
    allocator: std.mem.Allocator,
    source_state_dir: []const u8,
    target_sessions_root: []const u8,
    options: MigrateOptions,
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
        try migrateProjectsDir(allocator, &builder, source_state_dir, target_sessions_root, options.dry_run);
    }
    try migrateLegacyAgentcoreBlobs(allocator, &builder, source_state_dir, target_sessions_root, options);

    return builder.finish();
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

    if (pfs.exists(dst_dir_z.ptr) and !try isEmptyDirectory(allocator, dst_dir_z)) return .already_present;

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

    if (pfs.exists(dst_dir_z.ptr)) {
        if (try isEmptyDirectory(allocator, dst_dir_z)) {
            if (pfs.rmdir(dst_dir_z.ptr) != 0) return .already_present;
        } else {
            return .already_present;
        }
    }

    var src_lock = try probeAndHoldSourceLock(allocator, source_session_dir, false);
    defer src_lock.release();
    switch (src_lock) {
        .locked => return error.SessionLocked,
        .unsafe => return error.UnsafeSource,
        .no_lock, .unlocked, .held => {},
    }

    util_fs.mkdirParents(dst_project_dir) catch return error.TargetUnwritable;
    const staging_z = try makeStagingPathZ(allocator, dst_project_dir, sid.asSlice());
    defer allocator.free(staging_z);
    if (pfs.mkdir(staging_z.ptr, 0o700) != 0) return error.TargetUnwritable;

    var keep_staging = false;
    defer if (!keep_staging) {
        util_fs.removeTreeNoFollow(allocator, staging_z, .{ .max_depth = MAX_WALK_DEPTH + 4 }) catch {};
    };

    if (builtin.is_test) {
        if (testing_hooks.after_staging_created) |hook| hook(staging_z, target_sessions_root);
    }

    var stats: CopyStats = .{};
    copyTreeValidated(allocator, source_session_dir, staging_z, "", 0, false, &stats) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.SymlinkRejected, error.HardlinkRejected, error.UnsupportedFileKind => error.UnsafeSource,
        error.ChecksumMismatch => error.ChecksumMismatch,
        else => error.CopyFailed,
    };

    fsyncDirectory(allocator, staging_z) catch return error.CopyFailed;

    switch (renameDirNoReplaceWithRetry(staging_z, dst_dir_z)) {
        .moved => {
            keep_staging = true;
            fsyncDirectory(allocator, dst_project_dir) catch {};
            return .migrated;
        },
        .already_exists => return .already_present,
        .failed_keep_staging => {
            keep_staging = true;
            return error.RenameFailed;
        },
        .failed_cleanup => return error.RenameFailed,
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
            const blobs_dir = try std.fmt.allocPrint(allocator, "{s}/{s}/tool-results/sha256", .{ proj_dir, name });
            defer allocator.free(blobs_dir);
            const blob_entries = try listEntryNames(allocator, blobs_dir);
            defer freeStringSlice(allocator, blob_entries);
            for (blob_entries) |blob_name| {
                if (!std.mem.startsWith(u8, blob_name, STAGING_PREFIX ++ "blob-")) continue;
                if (!std.mem.endsWith(u8, blob_name, ".tmp")) continue;
                const stale_blob_z = try std.fmt.allocPrintSentinel(allocator, "{s}/{s}", .{ blobs_dir, blob_name }, 0);
                defer allocator.free(stale_blob_z);
                const st = pfs.statNoFollow(stale_blob_z.ptr) catch continue;
                if (st.kind != .regular) continue;
                pfs.unlinkPath(stale_blob_z.ptr) catch |err| {
                    log.warn("session_migrate", "failed to clean stale blob staging file {s}: {s}", .{ stale_blob_z, @errorName(err) });
                    continue;
                };
                cleaned += 1;
            }
        }
    }
    return cleaned;
}

const DirClassification = enum {
    empty_or_lock_only,
    anomalous,
    valid_with_meta,
    valid_missing_meta,
};

fn classifySourceSessionDir(allocator: std.mem.Allocator, session_dir: []const u8) error{OutOfMemory}!DirClassification {
    const names = try listEntryNames(allocator, session_dir);
    defer freeStringSlice(allocator, names);

    if (names.len == 0) return .empty_or_lock_only;
    if (names.len == 1 and std.mem.eql(u8, names[0], session_lock.FILE_NAME)) return .empty_or_lock_only;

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

fn migrateProjectsDir(
    allocator: std.mem.Allocator,
    builder: *ReportBuilder,
    source_state_dir: []const u8,
    target_sessions_root: []const u8,
    dry_run: bool,
) error{OutOfMemory}!void {
    const src_projects = try std.fmt.allocPrint(allocator, "{s}/projects", .{source_state_dir});
    defer allocator.free(src_projects);

    const cwd_hashes = try listSubdirNames(allocator, src_projects);
    defer freeStringSlice(allocator, cwd_hashes);

    for (cwd_hashes) |cwd_hash| {
        if (!isSafeDirComponent(cwd_hash)) continue;
        const src_proj_dir = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ src_projects, cwd_hash });
        defer allocator.free(src_proj_dir);
        const src_proj_z = try allocator.dupeZ(u8, src_proj_dir);
        defer allocator.free(src_proj_z);
        const proj_st = pfs.statNoFollow(src_proj_z.ptr) catch continue;
        if (proj_st.kind != .directory) continue;

        const session_names = try listEntryNames(allocator, src_proj_dir);
        defer freeStringSlice(allocator, session_names);

        for (session_names) |name| {
            const parsed_id = SessionId.fromSlice(name) orelse continue;
            if (std.mem.eql(u8, &parsed_id.bytes, &SessionId.single.bytes)) continue;

            const src_session_dir = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ src_proj_dir, name });
            defer allocator.free(src_session_dir);
            const src_session_z = try allocator.dupeZ(u8, src_session_dir);
            defer allocator.free(src_session_z);
            const st = pfs.statNoFollow(src_session_z.ptr) catch continue;
            if (st.kind != .directory) {
                if (st.kind == .symlink) {
                    try builder.recordFailed(name, "symlink_rejected");
                }
                continue;
            }

            const class = try classifySourceSessionDir(allocator, src_session_dir);
            switch (class) {
                .empty_or_lock_only => {
                    builder.skipped_empty += 1;
                    continue;
                },
                .anomalous => {
                    log.warn("session_migrate", "preserving non-empty anomalous directory without meta.json/transcript.jsonl: {s}", .{src_session_dir});
                    try builder.recordAnomalous(name, src_session_dir, "missing_meta_and_transcript");
                    continue;
                },
                .valid_with_meta, .valid_missing_meta => {},
            }

            const dst_proj_dir = try std.fmt.allocPrint(allocator, "{s}/projects/{s}", .{ target_sessions_root, cwd_hash });
            defer allocator.free(dst_proj_dir);
            const dst_session_z = try std.fmt.allocPrintSentinel(allocator, "{s}/{s}", .{ dst_proj_dir, name }, 0);
            defer allocator.free(dst_session_z);

            if (pfs.exists(dst_session_z.ptr)) {
                builder.skipped_existing += 1;
                continue;
            }

            var src_lock = try probeAndHoldSourceLock(allocator, src_session_dir, dry_run);
            defer src_lock.release();
            switch (src_lock) {
                .locked => {
                    try builder.recordLocked(name);
                    continue;
                },
                .unsafe => {
                    try builder.recordFailed(name, "unsafe_source_lock");
                    continue;
                },
                .no_lock, .unlocked, .held => {},
            }

            if (dry_run) {
                var stats: CopyStats = .{};
                copyTreeValidated(allocator, src_session_dir, "", "", 0, true, &stats) catch |err| {
                    if (err == error.OutOfMemory) return error.OutOfMemory;
                    try builder.recordFailed(name, copyErrorReason(err));
                    continue;
                };
                try builder.recordMigrated(name, stats.blobs_copied, stats.bytes_copied);
                if (class == .valid_missing_meta) try builder.recordMissingMeta(name);
                continue;
            }

            util_fs.mkdirParents(dst_proj_dir) catch {
                try builder.recordFailed(name, "target_mkdir_failed");
                continue;
            };
            const staging_z = try makeStagingPathZ(allocator, dst_proj_dir, name);
            defer allocator.free(staging_z);
            if (pfs.mkdir(staging_z.ptr, 0o700) != 0) {
                try builder.recordFailed(name, "staging_mkdir_failed");
                continue;
            }

            var keep_staging = false;
            defer if (!keep_staging) {
                util_fs.removeTreeNoFollow(allocator, staging_z, .{ .max_depth = MAX_WALK_DEPTH + 4 }) catch {};
            };

            var stats: CopyStats = .{};
            copyTreeValidated(allocator, src_session_dir, staging_z, "", 0, false, &stats) catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                try builder.recordFailed(name, copyErrorReason(err));
                continue;
            };

            fsyncDirectory(allocator, staging_z) catch {
                try builder.recordFailed(name, "fsync_failed");
                continue;
            };

            switch (renameDirNoReplaceWithRetry(staging_z, dst_session_z)) {
                .moved => {
                    keep_staging = true;
                    fsyncDirectory(allocator, dst_proj_dir) catch {};
                    try builder.recordMigrated(name, stats.blobs_copied, stats.bytes_copied);
                    if (class == .valid_missing_meta) try builder.recordMissingMeta(name);
                },
                .already_exists => {
                    builder.skipped_existing += 1;
                },
                .failed_keep_staging => {
                    keep_staging = true;
                    try builder.recordFailed(name, "rename_sharing_violation");
                },
                .failed_cleanup => {
                    try builder.recordFailed(name, "rename_failed");
                },
            }
        }
    }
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

    const session_names = try listEntryNames(allocator, legacy_root);
    defer freeStringSlice(allocator, session_names);

    for (session_names) |name| {
        const parsed_id = SessionId.fromSlice(name) orelse continue;
        if (std.mem.eql(u8, &parsed_id.bytes, &SessionId.single.bytes)) continue;

        const src_blobs_dir = try std.fmt.allocPrint(allocator, "{s}/{s}/tool-results/sha256", .{ legacy_root, name });
        defer allocator.free(src_blobs_dir);
        const src_blobs_z = try allocator.dupeZ(u8, src_blobs_dir);
        defer allocator.free(src_blobs_z);
        const st = pfs.statNoFollow(src_blobs_z.ptr) catch continue;
        if (st.kind != .directory) {
            if (st.kind == .symlink) try builder.recordFailed(name, "symlink_rejected");
            continue;
        }

        const blob_names = try listEntryNames(allocator, src_blobs_dir);
        defer freeStringSlice(allocator, blob_names);
        if (blob_names.len == 0) continue;

        const cwd_hash = try resolveCwdHashForLegacySession(
            allocator,
            name,
            options.session_cwd_map,
            target_sessions_root,
            source_state_dir,
        );
        defer if (cwd_hash) |h| allocator.free(h);
        const resolved_hash = cwd_hash orelse {
            try builder.recordOrphan(name);
            continue;
        };

        const dst_session_dir = try std.fmt.allocPrint(allocator, "{s}/projects/{s}/{s}", .{ target_sessions_root, resolved_hash, name });
        defer allocator.free(dst_session_dir);
        const dst_tool_results = try std.fmt.allocPrint(allocator, "{s}/tool-results", .{dst_session_dir});
        defer allocator.free(dst_tool_results);
        const dst_blobs_dir = try std.fmt.allocPrint(allocator, "{s}/sha256", .{dst_tool_results});
        defer allocator.free(dst_blobs_dir);

        var copied_count: usize = 0;
        var copied_bytes: u64 = 0;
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

            const copy_res = copySingleBlob(allocator, src_blob_path, dst_blobs_dir, dst_blob_z, expected_hex, options.dry_run) catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                failed_reason = copyErrorReason(err);
                break;
            };
            if (copy_res.copied) {
                copied_count += 1;
                copied_bytes += copy_res.bytes;
            }
        }

        if (failed_reason) |reason| {
            try builder.recordFailed(name, reason);
        } else if (copied_count > 0) {
            try builder.recordMigrated(name, copied_count, copied_bytes);
        }
    }
}

fn resolveCwdHashForLegacySession(
    allocator: std.mem.Allocator,
    sid: []const u8,
    mappings: []const SessionCwdMapping,
    target_sessions_root: []const u8,
    source_state_dir: []const u8,
) error{OutOfMemory}!?[]u8 {
    for (mappings) |m| {
        if (std.mem.eql(u8, m.session_id, sid) and m.cwd.len > 0) {
            const h = try transcript.sessionCwdHash(allocator, m.cwd);
            return try allocator.dupe(u8, h[0..]);
        }
    }
    if (try findCwdHashInProjects(allocator, target_sessions_root, sid)) |found| return found;
    if (try findCwdHashInProjects(allocator, source_state_dir, sid)) |found| return found;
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
    OutOfMemory,
};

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
        error.SyncFailed => "sync_failed",
        error.StatFailed => "stat_failed",
        error.VerifyFailed => "verify_failed",
        error.OutOfMemory => "out_of_memory",
    };
}

const CopyStats = struct {
    blobs_copied: usize = 0,
    bytes_copied: u64 = 0,
};

fn isSkippedSessionEntry(depth: u32, name: []const u8) bool {
    if (depth == 0) {
        if (std.mem.eql(u8, name, session_lock.FILE_NAME)) return true;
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

    const entries = try listEntryNames(allocator, src_dir);
    defer freeStringSlice(allocator, entries);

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

        const st = pfs.statNoFollow(src_child_z.ptr) catch return error.StatFailed;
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

                const bytes = try copyAndVerifyRegularFile(src_child_z, dst_child_z, expected_blob_hex);
                stats.bytes_copied += bytes;
                if (expected_blob_hex != null) stats.blobs_copied += 1;
            },
            .other => return error.UnsupportedFileKind,
        }
    }
}

fn copyAndVerifyRegularFile(
    src_z: [:0]const u8,
    dst_z_opt: ?[:0]const u8,
    expected_blob_hex: ?[]const u8,
) CopyError!u64 {
    const src_fd = pfs.open(src_z.ptr, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true }, 0);
    if (src_fd < 0) return error.OpenFailed;
    defer pfs.close(src_fd);
    pfs.makeCloseOnExec(src_fd) catch return error.OpenFailed;

    const src_info = pfs.fileInfo(src_fd) catch return error.StatFailed;
    if (!src_info.is_regular) return error.UnsupportedFileKind;
    if (src_info.link_count != 1) return error.HardlinkRejected;

    var dst_fd: pfs.Fd = pfs.invalid_fd;
    defer if (dst_fd != pfs.invalid_fd) pfs.close(dst_fd);

    if (dst_z_opt) |dst_z| {
        dst_fd = pfs.open(dst_z.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true }, @as(std.c.mode_t, 0o600));
        if (dst_fd < 0) return error.OpenFailed;
        pfs.makeCloseOnExec(dst_fd) catch return error.OpenFailed;
    }

    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    var buf: [64 * 1024]u8 = undefined;
    var total_bytes: u64 = 0;
    while (true) {
        const n = pfs.read(src_fd, &buf);
        if (n < 0) {
            if (!is_windows and pfs.lastErrnoIs(.INTR)) continue;
            return error.ReadFailed;
        }
        if (n == 0) break;
        const count: usize = @intCast(n);
        const chunk = buf[0..count];
        hasher.update(chunk);
        if (dst_fd != pfs.invalid_fd) {
            try writeAllChecked(dst_fd, chunk);
        }
        total_bytes += count;
    }

    if (total_bytes != src_info.size) return error.VerifyFailed;

    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    const hex = std.fmt.bytesToHex(digest, .lower);
    if (expected_blob_hex) |expected| {
        if (!std.mem.eql(u8, hex[0..], expected)) return error.ChecksumMismatch;
    }

    if (dst_z_opt) |dst_z| {
        pfs.fsyncChecked(dst_fd) catch return error.SyncFailed;
        pfs.close(dst_fd);
        dst_fd = pfs.invalid_fd;

        try verifyFileMatchesHashAndSize(dst_z, total_bytes, hex[0..]);
    }
    return total_bytes;
}

fn verifyFileMatchesHashAndSize(path_z: [:0]const u8, expected_bytes: u64, expected_hex: []const u8) CopyError!void {
    const fd = pfs.open(path_z.ptr, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true }, 0);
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
    }
    if (read_total != expected_bytes) return error.VerifyFailed;
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    const actual_hex = std.fmt.bytesToHex(digest, .lower);
    if (!std.mem.eql(u8, actual_hex[0..], expected_hex)) return error.VerifyFailed;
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
) CopyError!SingleBlobResult {
    const src_z = try allocator.dupeZ(u8, src_blob_path);
    defer allocator.free(src_z);
    const src_st = pfs.statNoFollow(src_z.ptr) catch return error.StatFailed;
    if (src_st.kind == .symlink) return error.SymlinkRejected;
    if (src_st.kind != .regular) return error.UnsupportedFileKind;

    if (pfs.exists(dst_blob_z.ptr)) {
        const existing_st = pfs.statNoFollow(dst_blob_z.ptr) catch return error.VerifyFailed;
        if (existing_st.kind != .regular) return error.VerifyFailed;
        try verifyFileMatchesHashAndSize(dst_blob_z, existing_st.size, expected_hex);
        return .{ .copied = false, .bytes = 0 };
    }

    if (dry_run) {
        const bytes = try copyAndVerifyRegularFile(src_z, null, expected_hex);
        return .{ .copied = true, .bytes = bytes };
    }

    util_fs.mkdirParents(dst_blobs_dir) catch return error.WriteFailed;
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

    const bytes = try copyAndVerifyRegularFile(src_z, tmp_z, expected_hex);
    const installed = pfs.installNoReplace(tmp_z.ptr, dst_blob_z.ptr) catch return error.WriteFailed;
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
            return error.WriteFailed;
        }
        if (n == 0) return error.WriteFailed;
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
    const dir_z = try allocator.dupeZ(u8, dir);
    defer allocator.free(dir_z);
    var it = pdir.open(dir_z.ptr) orelse return try allocator.alloc([]u8, 0);
    defer pdir.close(&it);

    var names: std.ArrayList([]u8) = .empty;
    errdefer {
        for (names.items) |n| allocator.free(n);
        names.deinit(allocator);
    }
    while (pdir.next(&it)) |ent| {
        if (std.mem.eql(u8, ent.name, ".") or std.mem.eql(u8, ent.name, "..")) continue;
        try names.append(allocator, try allocator.dupe(u8, ent.name));
    }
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
