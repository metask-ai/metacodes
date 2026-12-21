const std = @import("std");
const builtin = @import("builtin");
const pfs = @import("platform").fs;
const pthread = @import("platform").thread;
const core = @import("test_core");
const transcript = core.transcript;
const session_migrate = core.session_migrate;
const session_lock = core.session_lock;
const util_fs = core.util_fs;
const SessionId = core.session_id.SessionId;
const Conversation = core.conversation.Conversation;

const is_windows = builtin.os.tag == .windows;

fn writeFile(allocator: std.mem.Allocator, dir: []const u8, name: []const u8, bytes: []const u8) !void {
    try util_fs.mkdirParents(dir);
    const path = try std.fmt.allocPrintSentinel(allocator, "{s}/{s}", .{ dir, name }, 0);
    defer allocator.free(path);
    const fd = pfs.open(path.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o600));
    if (fd < 0) return error.TestOpenFailed;
    defer pfs.close(fd);
    if (!pfs.writeAll(fd, bytes)) return error.TestWriteFailed;
}

fn readFile(allocator: std.mem.Allocator, dir: []const u8, name: []const u8) ![]u8 {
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

fn pathExists(allocator: std.mem.Allocator, path: []const u8) !bool {
    const z = try allocator.dupeZ(u8, path);
    defer allocator.free(z);
    return pfs.exists(z.ptr);
}

fn sha256Hex(bytes: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

test "L2 session_migrate: idempotent copy preserves source, skips empty/lock-only, warns on anomalous, tracks missing_meta" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];

    const old_root = try std.fmt.allocPrint(a, "{s}/old-state", .{base});
    defer a.free(old_root);
    const new_root = try std.fmt.allocPrint(a, "{s}/new-sessions", .{base});
    defer a.free(new_root);
    const cwd_hash = transcript.hashCwd("/work/alpha");

    const sid_normal = transcript.genSessionId();
    const sid_missing_meta = transcript.genSessionId();
    const sid_empty = transcript.genSessionId();
    const sid_lock_only = transcript.genSessionId();
    const sid_anomalous = transcript.genSessionId();

    const dir_normal = try transcript.sessionDirForHash(a, .{ .path = old_root }, cwd_hash[0..], sid_normal);
    defer a.free(dir_normal);
    const meta_bytes = "{\"format_version\":1,\"writer_product\":\"metacodes\",\"model\":\"m\",\"last_modified_ns\":1000,\"message_count\":1,\"title_guess\":\"normal session\",\"compact_boundary\":0,\"compact_summary\":null}\n";
    const tr_bytes = "{\"role\":\"user\",\"blocks\":[{\"type\":\"text\",\"text\":\"normal session\"}]}\n";
    try writeFile(a, dir_normal, "meta.json", meta_bytes);
    try writeFile(a, dir_normal, "transcript.jsonl", tr_bytes);
    const blob_data = "tool-result-blob-payload-alpha";
    const blob_hex = sha256Hex(blob_data);
    const blob_dir = try std.fmt.allocPrint(a, "{s}/tool-results/sha256", .{dir_normal});
    defer a.free(blob_dir);
    const blob_file = try std.fmt.allocPrint(a, "{s}.blob", .{blob_hex[0..]});
    defer a.free(blob_file);
    try writeFile(a, blob_dir, blob_file, blob_data);

    const dir_missing_meta = try transcript.sessionDirForHash(a, .{ .path = old_root }, cwd_hash[0..], sid_missing_meta);
    defer a.free(dir_missing_meta);
    try writeFile(a, dir_missing_meta, "transcript.jsonl", tr_bytes);

    const dir_empty = try transcript.sessionDirForHash(a, .{ .path = old_root }, cwd_hash[0..], sid_empty);
    defer a.free(dir_empty);
    try util_fs.mkdirParents(dir_empty);

    const dir_lock_only = try transcript.sessionDirForHash(a, .{ .path = old_root }, cwd_hash[0..], sid_lock_only);
    defer a.free(dir_lock_only);
    try writeFile(a, dir_lock_only, session_lock.FILE_NAME, "{}");

    const dir_anomalous = try transcript.sessionDirForHash(a, .{ .path = old_root }, cwd_hash[0..], sid_anomalous);
    defer a.free(dir_anomalous);
    try writeFile(a, dir_anomalous, "spans.jsonl", "{\"span\":1}\n");

    var first = try session_migrate.migrate(a, old_root, new_root, .{});
    defer first.deinit(a);

    try std.testing.expect(!first.lock_contended);
    try std.testing.expect(!first.target_unwritable);
    try std.testing.expectEqual(@as(usize, 2), first.migrated.len);
    try std.testing.expectEqual(@as(usize, 1), first.missing_meta.len);
    try std.testing.expectEqualStrings(sid_missing_meta.asSlice(), first.missing_meta[0]);
    try std.testing.expectEqual(@as(usize, 2), first.skipped_empty);
    try std.testing.expectEqual(@as(usize, 1), first.skipped_anomalous.len);
    try std.testing.expectEqualStrings(sid_anomalous.asSlice(), first.skipped_anomalous[0].session_id);
    try std.testing.expectEqual(@as(usize, 0), first.failed.len);

    const dst_normal = try transcript.sessionDirForHash(a, .{ .path = new_root }, cwd_hash[0..], sid_normal);
    defer a.free(dst_normal);
    const copied_meta = try readFile(a, dst_normal, "meta.json");
    defer a.free(copied_meta);
    try std.testing.expectEqualStrings(meta_bytes, copied_meta);
    const dst_blob_dir = try std.fmt.allocPrint(a, "{s}/tool-results/sha256", .{dst_normal});
    defer a.free(dst_blob_dir);
    const copied_blob = try readFile(a, dst_blob_dir, blob_file);
    defer a.free(copied_blob);
    try std.testing.expectEqualStrings(blob_data, copied_blob);

    const src_meta_after = try readFile(a, dir_normal, "meta.json");
    defer a.free(src_meta_after);
    try std.testing.expectEqualStrings(meta_bytes, src_meta_after);
    const src_anomalous_after = try readFile(a, dir_anomalous, "spans.jsonl");
    defer a.free(src_anomalous_after);
    try std.testing.expectEqualStrings("{\"span\":1}\n", src_anomalous_after);

    const dst_anomalous = try transcript.sessionDirForHash(a, .{ .path = new_root }, cwd_hash[0..], sid_anomalous);
    defer a.free(dst_anomalous);
    try std.testing.expect(!try pathExists(a, dst_anomalous));

    var second = try session_migrate.migrate(a, old_root, new_root, .{});
    defer second.deinit(a);
    try std.testing.expectEqual(@as(usize, 0), second.migrated.len);
    try std.testing.expectEqual(@as(usize, 2), second.skipped_existing);
    try std.testing.expectEqual(@as(usize, 2), second.skipped_empty);
    try std.testing.expectEqual(@as(usize, 1), second.skipped_anomalous.len);
}

test "L2 session_migrate: crash recovery cleans stale .migrating-* ONLY for .migration.lock holder and concurrent waiter sees merged list" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];

    const old_root = try std.fmt.allocPrint(a, "{s}/old", .{base});
    defer a.free(old_root);
    const new_root = try std.fmt.allocPrint(a, "{s}/new", .{base});
    defer a.free(new_root);
    const work_dir = try std.fmt.allocPrint(a, "{s}/work", .{base});
    defer a.free(work_dir);
    try util_fs.mkdirParents(work_dir);

    const cwd_hash = try transcript.sessionCwdHash(a, work_dir);
    const sid_old = transcript.genSessionId();
    const dir_old = try transcript.sessionDirForHash(a, .{ .path = old_root }, cwd_hash[0..], sid_old);
    defer a.free(dir_old);
    try writeFile(a, dir_old, "meta.json", "{\"format_version\":1,\"writer_product\":\"metacodes\",\"model\":\"m\",\"last_modified_ns\":500,\"message_count\":1,\"title_guess\":\"legacy visible\",\"compact_boundary\":0,\"compact_summary\":null}\n");
    try writeFile(a, dir_old, "transcript.jsonl", "{\"role\":\"user\",\"blocks\":[{\"type\":\"text\",\"text\":\"legacy visible\"}]}\n");

    const stale_dir = try std.fmt.allocPrint(a, "{s}/projects/{s}/.migrating-000001a20000000000000099-9999-0", .{ new_root, cwd_hash[0..] });
    defer a.free(stale_dir);
    try writeFile(a, stale_dir, "partial.tmp", "half-written");

    try util_fs.mkdirParents(new_root);
    const lock_path = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ new_root, session_migrate.MIGRATION_LOCK_NAME }, 0);
    defer a.free(lock_path);
    const lock_fd = pfs.open(lock_path.ptr, .{ .ACCMODE = .RDWR, .CREAT = true, .NOFOLLOW = true }, @as(std.c.mode_t, 0o600));
    try std.testing.expect(lock_fd >= 0);
    var lock_open = true;
    defer if (lock_open) pfs.close(lock_fd);
    try pfs.tryLockExclusive(lock_fd);

    const WorkerCtx = struct {
        allocator: std.mem.Allocator,
        old_root: []const u8,
        new_root: []const u8,
        work_dir: []const u8,
        contended: bool = false,
        cleaned: usize = 99,
        merged_count: usize = 0,
        err_seen: bool = false,

        fn run(ctx: *@This()) void {
            var report = session_migrate.migrate(ctx.allocator, ctx.old_root, ctx.new_root, .{}) catch {
                ctx.err_seen = true;
                return;
            };
            defer report.deinit(ctx.allocator);
            ctx.contended = report.lock_contended;
            ctx.cleaned = report.cleaned_stale_staging;

            const merged = transcript.listSessionsMerged(ctx.work_dir, .{ .path = ctx.new_root }, .{ .path = ctx.old_root }, ctx.allocator) catch {
                ctx.err_seen = true;
                return;
            };
            defer transcript.freeSessionList(merged, ctx.allocator);
            ctx.merged_count = merged.len;
        }
    };

    var ctx: WorkerCtx = .{
        .allocator = a,
        .old_root = old_root,
        .new_root = new_root,
        .work_dir = work_dir,
    };
    const worker = try pthread.spawn(.io_worker, WorkerCtx.run, .{&ctx});
    worker.join();

    try std.testing.expect(!ctx.err_seen);
    try std.testing.expect(ctx.contended);
    try std.testing.expectEqual(@as(usize, 0), ctx.cleaned);
    try std.testing.expectEqual(@as(usize, 1), ctx.merged_count);
    try std.testing.expect(try pathExists(a, stale_dir));

    pfs.close(lock_fd);
    lock_open = false;

    var holder_report = try session_migrate.migrate(a, old_root, new_root, .{});
    defer holder_report.deinit(a);
    try std.testing.expect(!holder_report.lock_contended);
    try std.testing.expectEqual(@as(usize, 1), holder_report.cleaned_stale_staging);
    try std.testing.expect(!try pathExists(a, stale_dir));
    try std.testing.expectEqual(@as(usize, 1), holder_report.migrated.len);
}

test "L2 session_migrate: active session.lock skips locked source and retries cleanly once released" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];

    const old_root = try std.fmt.allocPrint(a, "{s}/old", .{base});
    defer a.free(old_root);
    const new_root = try std.fmt.allocPrint(a, "{s}/new", .{base});
    defer a.free(new_root);
    const cwd_hash = transcript.hashCwd("/work/locked");
    const sid = transcript.genSessionId();

    const src_dir = try transcript.sessionDirForHash(a, .{ .path = old_root }, cwd_hash[0..], sid);
    defer a.free(src_dir);
    try writeFile(a, src_dir, "meta.json", "{\"format_version\":1,\"writer_product\":\"metacodes\",\"model\":\"m\",\"last_modified_ns\":100,\"message_count\":1,\"title_guess\":\"locked\",\"compact_boundary\":0,\"compact_summary\":null}\n");
    try writeFile(a, src_dir, "transcript.jsonl", "{\"role\":\"user\",\"blocks\":[{\"type\":\"text\",\"text\":\"locked\"}]}\n");

    var active = try session_lock.SessionLock.acquire(src_dir);
    var active_held = true;
    defer if (active_held) active.release();

    var r1 = try session_migrate.migrate(a, old_root, new_root, .{});
    defer r1.deinit(a);
    try std.testing.expectEqual(@as(usize, 0), r1.migrated.len);
    try std.testing.expectEqual(@as(usize, 1), r1.skipped_locked.len);
    try std.testing.expectEqualStrings(sid.asSlice(), r1.skipped_locked[0]);

    const dst_dir = try transcript.sessionDirForHash(a, .{ .path = new_root }, cwd_hash[0..], sid);
    defer a.free(dst_dir);
    try std.testing.expect(!try pathExists(a, dst_dir));

    active.release();
    active_held = false;

    var r2 = try session_migrate.migrate(a, old_root, new_root, .{});
    defer r2.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), r2.migrated.len);
    try std.testing.expectEqual(@as(usize, 0), r2.skipped_locked.len);
    try std.testing.expect(try pathExists(a, dst_dir));
}

test "L2 session_migrate: rejects symlinks and hardlinks inside source session directory safely" {
    if (is_windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];

    const old_root = try std.fmt.allocPrint(a, "{s}/old", .{base});
    defer a.free(old_root);
    const new_root = try std.fmt.allocPrint(a, "{s}/new", .{base});
    defer a.free(new_root);
    const cwd_hash = transcript.hashCwd("/work/unsafe");

    const sid_sym = transcript.genSessionId();
    const dir_sym = try transcript.sessionDirForHash(a, .{ .path = old_root }, cwd_hash[0..], sid_sym);
    defer a.free(dir_sym);
    try writeFile(a, dir_sym, "meta.json", "{\"format_version\":1,\"writer_product\":\"metacodes\",\"model\":\"m\",\"last_modified_ns\":1,\"message_count\":1,\"title_guess\":\"sym\",\"compact_boundary\":0,\"compact_summary\":null}\n");
    const secret_dir = try std.fmt.allocPrint(a, "{s}/outside", .{base});
    defer a.free(secret_dir);
    try writeFile(a, secret_dir, "secret.txt", "do-not-follow");
    const secret_file = try std.fmt.allocPrint(a, "{s}/secret.txt", .{secret_dir});
    defer a.free(secret_file);
    const sym_rel = try std.fmt.allocPrint(a, "old/projects/{s}/{s}/transcript.jsonl", .{ cwd_hash[0..], sid_sym.asSlice() });
    defer a.free(sym_rel);
    try tmp.dir.symLink(std.testing.io, secret_file, sym_rel, .{});

    const sid_hl = transcript.genSessionId();
    const dir_hl = try transcript.sessionDirForHash(a, .{ .path = old_root }, cwd_hash[0..], sid_hl);
    defer a.free(dir_hl);
    try writeFile(a, dir_hl, "meta.json", "{\"format_version\":1,\"writer_product\":\"metacodes\",\"model\":\"m\",\"last_modified_ns\":2,\"message_count\":1,\"title_guess\":\"hl\",\"compact_boundary\":0,\"compact_summary\":null}\n");
    try writeFile(a, dir_hl, "transcript.jsonl", "{\"role\":\"user\",\"blocks\":[{\"type\":\"text\",\"text\":\"hl\"}]}\n");
    const hl_src = try std.fmt.allocPrintSentinel(a, "{s}/transcript.jsonl", .{dir_hl}, 0);
    defer a.free(hl_src);
    const hl_alias = try std.fmt.allocPrintSentinel(a, "{s}/outside/hardlink-alias", .{base}, 0);
    defer a.free(hl_alias);
    _ = try pfs.installNoReplace(hl_src.ptr, hl_alias.ptr);

    var report = try session_migrate.migrate(a, old_root, new_root, .{});
    defer report.deinit(a);
    try std.testing.expectEqual(@as(usize, 0), report.migrated.len);
    try std.testing.expectEqual(@as(usize, 2), report.failed.len);

    var saw_sym = false;
    var saw_hl = false;
    for (report.failed) |f| {
        if (std.mem.eql(u8, f.session_id, sid_sym.asSlice())) {
            try std.testing.expectEqualStrings("symlink_rejected", f.reason);
            saw_sym = true;
        }
        if (std.mem.eql(u8, f.session_id, sid_hl.asSlice())) {
            try std.testing.expectEqualStrings("hardlink_rejected", f.reason);
            saw_hl = true;
        }
    }
    try std.testing.expect(saw_sym);
    try std.testing.expect(saw_hl);

    const dst_sym = try transcript.sessionDirForHash(a, .{ .path = new_root }, cwd_hash[0..], sid_sym);
    defer a.free(dst_sym);
    const dst_hl = try transcript.sessionDirForHash(a, .{ .path = new_root }, cwd_hash[0..], sid_hl);
    defer a.free(dst_hl);
    try std.testing.expect(!try pathExists(a, dst_sym));
    try std.testing.expect(!try pathExists(a, dst_hl));
}

test "L2 session_migrate: unwritable target falls back cleanly to legacy root with warning" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];

    const old_root = try std.fmt.allocPrint(a, "{s}/old-state", .{base});
    defer a.free(old_root);
    const blocker_dir = try std.fmt.allocPrint(a, "{s}/blocker", .{base});
    defer a.free(blocker_dir);
    try writeFile(a, blocker_dir, "not-a-dir", "file-blocks-mkdir");
    const blocked_target = try std.fmt.allocPrint(a, "{s}/not-a-dir/sessions", .{blocker_dir});
    defer a.free(blocked_target);

    const cwd_hash = transcript.hashCwd("/work/fallback");
    const sid = transcript.genSessionId();
    const src_dir = try transcript.sessionDirForHash(a, .{ .path = old_root }, cwd_hash[0..], sid);
    defer a.free(src_dir);
    try writeFile(a, src_dir, "meta.json", "{\"format_version\":1,\"writer_product\":\"metacodes\",\"model\":\"m\",\"last_modified_ns\":10,\"message_count\":1,\"title_guess\":\"safe\",\"compact_boundary\":0,\"compact_summary\":null}\n");

    var outcome = try session_migrate.runStartupMigration(a, old_root, blocked_target);
    defer outcome.deinit(a);
    try std.testing.expect(outcome.used_fallback);
    try std.testing.expect(outcome.report.target_unwritable);
    try std.testing.expectEqualStrings(old_root, outcome.effective_sessions_root);
    try std.testing.expect(outcome.warning != null);
    try std.testing.expect(std.mem.indexOf(u8, outcome.warning.?, "falling back") != null);

    const listed = try transcript.listSessions("/work/fallback", .{ .path = outcome.effective_sessions_root }, a);
    defer transcript.freeSessionList(listed, a);
    try std.testing.expectEqual(@as(usize, 1), listed.len);
    try std.testing.expectEqualStrings("safe", listed[0].title);
}

test "L2 session_migrate: transitional dual-dir merge gives new root precedence and migrates legacy-only session on resume" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];

    const old_root = try std.fmt.allocPrint(a, "{s}/old-state", .{base});
    defer a.free(old_root);
    const new_root = try std.fmt.allocPrint(a, "{s}/new-sessions", .{base});
    defer a.free(new_root);
    const work_dir = try std.fmt.allocPrint(a, "{s}/repo", .{base});
    defer a.free(work_dir);
    try util_fs.mkdirParents(work_dir);

    const cwd_hash = try transcript.sessionCwdHash(a, work_dir);
    const sid_both = transcript.genSessionId();
    const sid_legacy_only = transcript.genSessionId();

    const old_both = try transcript.sessionDirForHash(a, .{ .path = old_root }, cwd_hash[0..], sid_both);
    defer a.free(old_both);
    try writeFile(a, old_both, "meta.json", "{\"format_version\":1,\"writer_product\":\"metacodes\",\"model\":\"m\",\"last_modified_ns\":9999,\"message_count\":1,\"title_guess\":\"old-copy\",\"compact_boundary\":0,\"compact_summary\":null}\n");
    try writeFile(a, old_both, "transcript.jsonl", "{\"role\":\"user\",\"blocks\":[{\"type\":\"text\",\"text\":\"old-copy\"}]}\n");

    const new_both = try transcript.sessionDirForHash(a, .{ .path = new_root }, cwd_hash[0..], sid_both);
    defer a.free(new_both);
    try writeFile(a, new_both, "meta.json", "{\"format_version\":1,\"writer_product\":\"metacodes\",\"model\":\"m\",\"last_modified_ns\":100,\"message_count\":2,\"title_guess\":\"new-copy-wins\",\"compact_boundary\":0,\"compact_summary\":null}\n");
    try writeFile(a, new_both, "transcript.jsonl", "{\"role\":\"user\",\"blocks\":[{\"type\":\"text\",\"text\":\"new-copy-wins\"}]}\n");

    const old_only = try transcript.sessionDirForHash(a, .{ .path = old_root }, cwd_hash[0..], sid_legacy_only);
    defer a.free(old_only);
    try writeFile(a, old_only, "meta.json", "{\"format_version\":1,\"writer_product\":\"metacodes\",\"model\":\"m\",\"last_modified_ns\":500,\"message_count\":1,\"title_guess\":\"legacy-only\",\"compact_boundary\":0,\"compact_summary\":null}\n");
    try writeFile(a, old_only, "transcript.jsonl", "{\"role\":\"user\",\"blocks\":[{\"type\":\"text\",\"text\":\"legacy-only\"}]}\n");

    const merged = try transcript.listSessionsMerged(work_dir, .{ .path = new_root }, .{ .path = old_root }, a);
    defer transcript.freeSessionList(merged, a);
    try std.testing.expectEqual(@as(usize, 2), merged.len);

    var saw_both = false;
    var saw_legacy = false;
    for (merged) |e| {
        if (std.mem.eql(u8, e.id, sid_both.asSlice())) {
            try std.testing.expectEqualStrings("new-copy-wins", e.title);
            saw_both = true;
        }
        if (std.mem.eql(u8, e.id, sid_legacy_only.asSlice())) {
            try std.testing.expectEqualStrings("legacy-only", e.title);
            saw_legacy = true;
        }
    }
    try std.testing.expect(saw_both);
    try std.testing.expect(saw_legacy);

    const found_legacy = (try transcript.resolveExistingSessionDirWithLegacyRoot(a, .{ .path = new_root }, .{ .path = old_root }, work_dir, sid_legacy_only)).?;
    defer found_legacy.deinit(a);
    try std.testing.expect(found_legacy.is_legacy_root);
    try std.testing.expectEqualStrings(old_only, found_legacy.path);

    const mig_res = try session_migrate.migrateSingleSession(a, found_legacy.path, new_root, cwd_hash[0..], sid_legacy_only);
    try std.testing.expectEqual(session_migrate.SingleMigrateResult.migrated, mig_res);

    const found_after = (try transcript.resolveExistingSessionDirWithLegacyRoot(a, .{ .path = new_root }, .{ .path = old_root }, work_dir, sid_legacy_only)).?;
    defer found_after.deinit(a);
    try std.testing.expect(!found_after.is_legacy_root);

    var conv = Conversation.init(a);
    defer conv.deinit();
    try transcript.loadTranscript(&conv, found_after.path, a);
    try std.testing.expectEqual(@as(usize, 1), conv.len());

    var writer = try transcript.Writer.openExisting(a, try a.dupe(u8, found_after.path), "m", conv.len());
    defer writer.deinit();
    try conv.appendText(.assistant, "continued in new root");
    writer.flush(&conv);

    const old_after = try readFile(a, old_only, "transcript.jsonl");
    defer a.free(old_after);
    try std.testing.expect(std.mem.indexOf(u8, old_after, "continued in new root") == null);
}

test "L2 session_migrate: legacy rev<=33 tool-results blobs with session_cwd_map, SHA-256 verification, unmapped_orphans, and strict dry_run zero-write" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];

    const old_root = try std.fmt.allocPrint(a, "{s}/old-state", .{base});
    defer a.free(old_root);
    const new_root = try std.fmt.allocPrint(a, "{s}/brand-new-sessions", .{base});
    defer a.free(new_root);
    const work_mapped = try std.fmt.allocPrint(a, "{s}/mapped-work", .{base});
    defer a.free(work_mapped);
    try util_fs.mkdirParents(work_mapped);
    const work_proj = try std.fmt.allocPrint(a, "{s}/proj-work", .{base});
    defer a.free(work_proj);
    try util_fs.mkdirParents(work_proj);

    const sid_mapped = transcript.genSessionId();
    const sid_proj = transcript.genSessionId();
    const sid_corrupt = transcript.genSessionId();
    const sid_orphan = transcript.genSessionId();

    const proj_hash = try transcript.sessionCwdHash(a, work_proj);
    const old_proj_session = try transcript.sessionDirForHash(a, .{ .path = old_root }, proj_hash[0..], sid_proj);
    defer a.free(old_proj_session);
    try writeFile(a, old_proj_session, "meta.json", "{\"format_version\":1,\"writer_product\":\"metacodes\",\"model\":\"m\",\"last_modified_ns\":1,\"message_count\":1,\"title_guess\":\"proj\",\"compact_boundary\":0,\"compact_summary\":null}\n");

    const blob_a = "rev33-mapped-blob-content";
    const hex_a = sha256Hex(blob_a);
    const blob_a_name = try std.fmt.allocPrint(a, "{s}.blob", .{hex_a[0..]});
    defer a.free(blob_a_name);
    const src_a_dir = try std.fmt.allocPrint(a, "{s}/agentcore/sessions/{s}/tool-results/sha256", .{ old_root, sid_mapped.asSlice() });
    defer a.free(src_a_dir);
    try writeFile(a, src_a_dir, blob_a_name, blob_a);

    const blob_b = "rev33-proj-blob-content";
    const hex_b = sha256Hex(blob_b);
    const blob_b_name = try std.fmt.allocPrint(a, "{s}.blob", .{hex_b[0..]});
    defer a.free(blob_b_name);
    const src_b_dir = try std.fmt.allocPrint(a, "{s}/agentcore/sessions/{s}/tool-results/sha256", .{ old_root, sid_proj.asSlice() });
    defer a.free(src_b_dir);
    try writeFile(a, src_b_dir, blob_b_name, blob_b);

    const wrong_hex = sha256Hex("expected-different-bytes");
    const corrupt_name = try std.fmt.allocPrint(a, "{s}.blob", .{wrong_hex[0..]});
    defer a.free(corrupt_name);
    const src_c_dir = try std.fmt.allocPrint(a, "{s}/agentcore/sessions/{s}/tool-results/sha256", .{ old_root, sid_corrupt.asSlice() });
    defer a.free(src_c_dir);
    try writeFile(a, src_c_dir, corrupt_name, "tampered-bytes");

    const blob_orphan = "orphan-blob-content";
    const hex_orphan = sha256Hex(blob_orphan);
    const orphan_name = try std.fmt.allocPrint(a, "{s}.blob", .{hex_orphan[0..]});
    defer a.free(orphan_name);
    const src_o_dir = try std.fmt.allocPrint(a, "{s}/agentcore/sessions/{s}/tool-results/sha256", .{ old_root, sid_orphan.asSlice() });
    defer a.free(src_o_dir);
    try writeFile(a, src_o_dir, orphan_name, blob_orphan);

    const cwd_map = [_]session_migrate.SessionCwdMapping{
        .{ .session_id = sid_mapped.asSlice(), .cwd = work_mapped },
        .{ .session_id = sid_corrupt.asSlice(), .cwd = work_mapped },
    };

    var dry = try session_migrate.migrate(a, old_root, new_root, .{
        .legacy_blobs_only = true,
        .session_cwd_map = &cwd_map,
        .dry_run = true,
    });
    defer dry.deinit(a);
    try std.testing.expect(!try pathExists(a, new_root));
    try std.testing.expectEqual(@as(usize, 2), dry.migrated.len);
    try std.testing.expectEqual(@as(usize, 1), dry.unmapped_orphans.len);
    try std.testing.expectEqualStrings(sid_orphan.asSlice(), dry.unmapped_orphans[0]);
    try std.testing.expectEqual(@as(usize, 1), dry.failed.len);
    try std.testing.expectEqualStrings(sid_corrupt.asSlice(), dry.failed[0].session_id);
    try std.testing.expectEqualStrings("checksum_mismatch", dry.failed[0].reason);

    var dry_full = try session_migrate.migrate(a, old_root, new_root, .{
        .legacy_blobs_only = false,
        .session_cwd_map = &cwd_map,
        .dry_run = true,
    });
    defer dry_full.deinit(a);
    try std.testing.expect(!try pathExists(a, new_root));

    var real = try session_migrate.migrate(a, old_root, new_root, .{
        .legacy_blobs_only = true,
        .session_cwd_map = &cwd_map,
        .dry_run = false,
    });
    defer real.deinit(a);
    try std.testing.expectEqual(@as(usize, 2), real.migrated.len);
    try std.testing.expectEqual(@as(usize, 1), real.unmapped_orphans.len);
    try std.testing.expectEqualStrings(sid_orphan.asSlice(), real.unmapped_orphans[0]);
    try std.testing.expectEqual(@as(usize, 1), real.failed.len);
    try std.testing.expectEqualStrings("checksum_mismatch", real.failed[0].reason);

    const mapped_hash = try transcript.sessionCwdHash(a, work_mapped);
    const dst_a_dir = try std.fmt.allocPrint(a, "{s}/projects/{s}/{s}/tool-results/sha256", .{ new_root, mapped_hash[0..], sid_mapped.asSlice() });
    defer a.free(dst_a_dir);
    const dst_a_bytes = try readFile(a, dst_a_dir, blob_a_name);
    defer a.free(dst_a_bytes);
    try std.testing.expectEqualStrings(blob_a, dst_a_bytes);

    const dst_b_dir = try std.fmt.allocPrint(a, "{s}/projects/{s}/{s}/tool-results/sha256", .{ new_root, proj_hash[0..], sid_proj.asSlice() });
    defer a.free(dst_b_dir);
    const dst_b_bytes = try readFile(a, dst_b_dir, blob_b_name);
    defer a.free(dst_b_bytes);
    try std.testing.expectEqualStrings(blob_b, dst_b_bytes);

    const dst_corrupt_path = try std.fmt.allocPrint(a, "{s}/projects/{s}/{s}/tool-results/sha256/{s}", .{ new_root, mapped_hash[0..], sid_corrupt.asSlice(), corrupt_name });
    defer a.free(dst_corrupt_path);
    try std.testing.expect(!try pathExists(a, dst_corrupt_path));

    const src_orphan_after = try readFile(a, src_o_dir, orphan_name);
    defer a.free(src_orphan_after);
    try std.testing.expectEqualStrings(blob_orphan, src_orphan_after);

    var rerun = try session_migrate.migrate(a, old_root, new_root, .{
        .legacy_blobs_only = true,
        .session_cwd_map = &cwd_map,
        .dry_run = false,
    });
    defer rerun.deinit(a);
    try std.testing.expectEqual(@as(usize, 0), rerun.migrated.len);
    try std.testing.expectEqual(@as(usize, 1), rerun.unmapped_orphans.len);
}
