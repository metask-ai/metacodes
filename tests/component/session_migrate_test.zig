const std = @import("std");
const builtin = @import("builtin");
const pfs = @import("platform").fs;
const pthread = @import("platform").thread;
const core = @import("test_core");
const runner = @import("test_runner");
const transcript = core.transcript;
const session_migrate = core.session_migrate;
const session_lock = core.session_lock;
const util_fs = core.util_fs;
const util_state_root = core.util_state_root;
const SessionHost = core.session_host.SessionHost;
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

test "L2 session_migrate: .migration.lock holder cleans stale .migrating-blob-*.tmp while preserving real blobs" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];

    const old_root = try std.fmt.allocPrint(a, "{s}/old-state", .{base});
    defer a.free(old_root);
    const new_root = try std.fmt.allocPrint(a, "{s}/new-sessions", .{base});
    defer a.free(new_root);

    const cwd_hash = transcript.hashCwd("/work/blob-stale");
    const sid = transcript.genSessionId();
    const blob_bytes = "real-persisted-blob";
    const blob_hex = sha256Hex(blob_bytes);
    const real_blob_name = try std.fmt.allocPrint(a, "{s}.blob", .{blob_hex[0..]});
    defer a.free(real_blob_name);
    const dst_blobs_dir = try std.fmt.allocPrint(a, "{s}/projects/{s}/{s}/tool-results/sha256", .{ new_root, cwd_hash[0..], sid.asSlice() });
    defer a.free(dst_blobs_dir);
    try writeFile(a, dst_blobs_dir, real_blob_name, blob_bytes);
    try writeFile(a, dst_blobs_dir, ".migrating-blob-99999-1.tmp", "partial-blob-data");

    const stale_blob_path = try std.fmt.allocPrint(a, "{s}/.migrating-blob-99999-1.tmp", .{dst_blobs_dir});
    defer a.free(stale_blob_path);
    try std.testing.expect(try pathExists(a, stale_blob_path));

    var report = try session_migrate.migrate(a, old_root, new_root, .{});
    defer report.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), report.cleaned_stale_staging);
    try std.testing.expect(!try pathExists(a, stale_blob_path));

    const kept_blob = try readFile(a, dst_blobs_dir, real_blob_name);
    defer a.free(kept_blob);
    try std.testing.expectEqualStrings(blob_bytes, kept_blob);
}

test "L2 session_migrate: higher format_version=2 refuses migrateSingleSession with zero disk mutation" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];

    const old_root = try std.fmt.allocPrint(a, "{s}/old-v2", .{base});
    defer a.free(old_root);
    const new_root = try std.fmt.allocPrint(a, "{s}/new-v2", .{base});
    defer a.free(new_root);
    const cwd_hash = transcript.hashCwd("/work/v2-future");
    const sid = transcript.genSessionId();

    const old_dir = try transcript.sessionDirForHash(a, .{ .path = old_root }, cwd_hash[0..], sid);
    defer a.free(old_dir);
    const v2_meta = "{\"format_version\":2,\"writer_product\":\"future-cli\",\"kernel_version\":\"9.0.0\",\"model\":\"m\",\"last_modified_ns\":1,\"message_count\":1,\"title_guess\":\"v2\",\"compact_boundary\":0,\"compact_summary\":null}\n";
    const v2_tr = "{\"role\":\"user\",\"blocks\":[{\"type\":\"text\",\"text\":\"future session\"}]}\n";
    try writeFile(a, old_dir, "meta.json", v2_meta);
    try writeFile(a, old_dir, "transcript.jsonl", v2_tr);

    try std.testing.expectError(
        error.UnsupportedFormat,
        session_migrate.migrateSingleSession(a, old_dir, new_root, cwd_hash[0..], sid),
    );
    try std.testing.expect(!try pathExists(a, new_root));

    const lock_path = try std.fmt.allocPrint(a, "{s}/{s}", .{ old_dir, session_lock.FILE_NAME });
    defer a.free(lock_path);
    try std.testing.expect(!try pathExists(a, lock_path));

    const meta_after = try readFile(a, old_dir, "meta.json");
    defer a.free(meta_after);
    try std.testing.expectEqualStrings(v2_meta, meta_after);
    const tr_after = try readFile(a, old_dir, "transcript.jsonl");
    defer a.free(tr_after);
    try std.testing.expectEqualStrings(v2_tr, tr_after);
}

fn noHelpFn() void {}

test "L2 session_migrate: App resume falls back to legacy dir with full history and zero fork on migration failure, and rejects SessionLocked as SessionAlreadyOpen" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];

    const old_root = try std.fmt.allocPrint(a, "{s}/old-state", .{base});
    defer a.free(old_root);
    const new_root = try std.fmt.allocPrint(a, "{s}/new-sessions", .{base});
    defer a.free(new_root);
    try util_fs.mkdirParents(old_root);
    try util_fs.mkdirParents(new_root);

    const cwd = try util_fs.getCwd(a);
    defer a.free(cwd);
    const sid = transcript.genSessionId();
    const old_dir = try transcript.sessionDir(a, .{ .path = old_root }, cwd, sid);
    defer a.free(old_dir);
    const new_dir = try transcript.sessionDir(a, .{ .path = new_root }, cwd, sid);
    defer a.free(new_dir);

    const meta = "{\"format_version\":1,\"writer_product\":\"metacodes\",\"model\":\"test-model\",\"last_modified_ns\":10,\"message_count\":2,\"title_guess\":\"legacy history\",\"compact_boundary\":0,\"compact_summary\":null}\n";
    const tr =
        "{\"role\":\"user\",\"delivered\":true,\"blocks\":[{\"type\":\"text\",\"text\":\"first turn\"}]}\n" ++
        "{\"role\":\"assistant\",\"delivered\":true,\"blocks\":[{\"type\":\"text\",\"text\":\"second turn\"}]}\n";
    try writeFile(a, old_dir, "meta.json", meta);
    try writeFile(a, old_dir, "transcript.jsonl", tr);

    util_state_root.resetForTest();
    defer util_state_root.resetForTest();
    try util_state_root.setLegacySessionsRoot(old_root);

    const lock_path = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ new_root, session_migrate.MIGRATION_LOCK_NAME }, 0);
    defer a.free(lock_path);
    const mig_lock_fd = pfs.open(lock_path.ptr, .{ .ACCMODE = .RDWR, .CREAT = true }, @as(std.c.mode_t, 0o600));
    try std.testing.expect(mig_lock_fd >= 0);
    var mig_lock_open = true;
    defer if (mig_lock_open) pfs.close(mig_lock_fd);
    try pfs.tryLockExclusive(mig_lock_fd);

    {
        var arena_state = std.heap.ArenaAllocator.init(a);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var config = runner.startup.parseArgsForTest(&.{
            "metacodes",
            "--base-url",
            "http://127.0.0.1:9/v1/messages",
            "--model",
            "test-model",
            "--no-lsp",
        }, arena, noHelpFn);
        config.state_root = old_root;
        config.sessions_root = new_root;
        config.session_id = sid.asSlice();
        config.resume_session = .{ .query = sid.asSlice() };
        const app = try runner.app_module.App.init(arena, std.testing.io, config, "test-key");
        defer app.deinit();

        const resumed = try app.resumePersistedConversation();
        try std.testing.expectEqual(@as(usize, 2), resumed.messages);
        try std.testing.expectEqual(@as(usize, 2), app.conversation.len());
        try std.testing.expectEqualStrings(old_dir, app.sessionDir().?);
        try std.testing.expect(!try pathExists(a, new_dir));

        try app.conversation.appendText(.user, "third turn in fallback");
        app.persistTranscript();
        try std.testing.expect(!try pathExists(a, new_dir));
    }

    const old_tr_after = try readFile(a, old_dir, "transcript.jsonl");
    defer a.free(old_tr_after);
    try std.testing.expect(std.mem.indexOf(u8, old_tr_after, "third turn in fallback") != null);

    pfs.close(mig_lock_fd);
    mig_lock_open = false;

    var held = try session_lock.SessionLock.acquire(old_dir);
    defer held.release();

    {
        var arena_state = std.heap.ArenaAllocator.init(a);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var config = runner.startup.parseArgsForTest(&.{
            "metacodes",
            "--base-url",
            "http://127.0.0.1:9/v1/messages",
            "--model",
            "test-model",
            "--no-lsp",
        }, arena, noHelpFn);
        config.state_root = old_root;
        config.sessions_root = new_root;
        config.session_id = sid.asSlice();
        config.resume_session = .{ .query = sid.asSlice() };
        const app = try runner.app_module.App.init(arena, std.testing.io, config, "test-key");
        defer app.deinit();

        try std.testing.expect(app.transcript_conflict != null);
        try std.testing.expectError(error.SessionAlreadyOpen, app.resumePersistedConversation());
        try std.testing.expect(!try pathExists(a, new_dir));
    }
}

test "L2 session_migrate: SessionHost resume enforces SessionLocked as SessionAlreadyOpen and falls back cleanly to legacy dir on migration failure" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];

    const workspace = try std.fmt.allocPrint(a, "{s}/work", .{base});
    defer a.free(workspace);
    const old_root = try std.fmt.allocPrint(a, "{s}/old-state", .{base});
    defer a.free(old_root);
    const new_root = try std.fmt.allocPrint(a, "{s}/new-sessions", .{base});
    defer a.free(new_root);
    try util_fs.mkdirParents(workspace);
    try util_fs.mkdirParents(old_root);
    try util_fs.mkdirParents(new_root);

    const sid = transcript.genSessionId();
    const old_dir = try transcript.sessionDir(a, .{ .path = old_root }, workspace, sid);
    defer a.free(old_dir);
    const new_dir = try transcript.sessionDir(a, .{ .path = new_root }, workspace, sid);
    defer a.free(new_dir);
    const meta = "{\"format_version\":1,\"writer_product\":\"metacodes\",\"model\":\"test-model\",\"last_modified_ns\":10,\"message_count\":1,\"title_guess\":\"host legacy\",\"compact_boundary\":0,\"compact_summary\":null}\n";
    const tr = "{\"role\":\"user\",\"delivered\":true,\"blocks\":[{\"type\":\"text\",\"text\":\"host saved turn\"}]}\n";
    try writeFile(a, old_dir, "meta.json", meta);
    try writeFile(a, old_dir, "transcript.jsonl", tr);

    const runtime = try core.agent_session.AgentRuntime.create(a, .{ .builtin_tools = &.{} });
    defer runtime.destroy() catch unreachable;
    var host = SessionHost.init(a, runtime, .{});
    defer host.deinit();

    const sess_cfg: core.agent_session.SessionConfig = .{
        .provider_kind = .anthropic,
        .api_key = "test-key",
        .model = "test-model",
        .base_url = "http://127.0.0.1:9/v1/messages",
        .workspace = .{ .root = workspace, .home = base, .state_root = old_root },
        .sessions_root = new_root,
        .allowed_tools = &.{"ReadArtifact"},
        .artifact_store = .{ .saved_session = .{ .state_root = .{ .path = new_root }, .cwd = workspace } },
        .run_journal = .{ .saved_session = .{ .state_root = .{ .path = new_root }, .cwd = workspace } },
    };

    {
        var held = try session_lock.SessionLock.acquire(old_dir);
        defer held.release();
        try std.testing.expectError(error.SessionAlreadyOpen, host.open(.{
            .id = sid,
            .mode = .@"resume",
            .config = sess_cfg,
        }));
        try std.testing.expect(!try pathExists(a, new_dir));
    }

    const lock_path = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ new_root, session_migrate.MIGRATION_LOCK_NAME }, 0);
    defer a.free(lock_path);
    const mig_lock_fd = pfs.open(lock_path.ptr, .{ .ACCMODE = .RDWR, .CREAT = true }, @as(std.c.mode_t, 0o600));
    try std.testing.expect(mig_lock_fd >= 0);
    defer pfs.close(mig_lock_fd);
    try pfs.tryLockExclusive(mig_lock_fd);

    const hosted = try host.open(.{
        .id = sid,
        .mode = .@"resume",
        .config = sess_cfg,
    });
    defer {
        host.close(sid) catch {};
        host.release(hosted);
    }

    try std.testing.expectEqual(@as(usize, 1), hosted.messages);
    try std.testing.expectEqualStrings(old_dir, hosted.writer.?.dir);
    try std.testing.expectEqualStrings(old_dir, hosted.store_dir.?);
    try std.testing.expectEqualStrings(old_dir, hosted.session.artifact_root);
    try std.testing.expectEqualStrings(old_dir, hosted.session.run_journal_root);
    try std.testing.expect(!try pathExists(a, new_dir));
}

test "L2 session_migrate: next startup cleans SIGKILL-leftover empty target dir and recovers migration while never overwriting non-empty target" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];

    const old_root = try std.fmt.allocPrint(a, "{s}/old-state", .{base});
    defer a.free(old_root);
    const new_root = try std.fmt.allocPrint(a, "{s}/new-sessions", .{base});
    defer a.free(new_root);

    const cwd_hash = transcript.hashCwd("/work/unsupported-kill");
    const sid_empty_target = transcript.genSessionId();
    const sid_nonempty_target = transcript.genSessionId();
    const sid_single_empty = transcript.genSessionId();

    const old_empty_src = try transcript.sessionDirForHash(a, .{ .path = old_root }, cwd_hash[0..], sid_empty_target);
    defer a.free(old_empty_src);
    const meta_empty_src = "{\"format_version\":1,\"writer_product\":\"metacodes\",\"model\":\"m\",\"last_modified_ns\":100,\"message_count\":1,\"title_guess\":\"recovered-from-empty\",\"compact_boundary\":0,\"compact_summary\":null}\n";
    const tr_empty_src = "{\"role\":\"user\",\"blocks\":[{\"type\":\"text\",\"text\":\"recovered payload\"}]}\n";
    try writeFile(a, old_empty_src, "meta.json", meta_empty_src);
    try writeFile(a, old_empty_src, "transcript.jsonl", tr_empty_src);

    const old_nonempty_src = try transcript.sessionDirForHash(a, .{ .path = old_root }, cwd_hash[0..], sid_nonempty_target);
    defer a.free(old_nonempty_src);
    const meta_old_nonempty = "{\"format_version\":1,\"writer_product\":\"metacodes\",\"model\":\"m\",\"last_modified_ns\":50,\"message_count\":1,\"title_guess\":\"older-source\",\"compact_boundary\":0,\"compact_summary\":null}\n";
    try writeFile(a, old_nonempty_src, "meta.json", meta_old_nonempty);
    try writeFile(a, old_nonempty_src, "transcript.jsonl", tr_empty_src);

    const dst_proj = try std.fmt.allocPrint(a, "{s}/projects/{s}", .{ new_root, cwd_hash[0..] });
    defer a.free(dst_proj);
    const dst_empty_leftover = try transcript.sessionDirForHash(a, .{ .path = new_root }, cwd_hash[0..], sid_empty_target);
    defer a.free(dst_empty_leftover);
    try util_fs.mkdirParents(dst_empty_leftover);

    const stale_staging = try std.fmt.allocPrint(a, "{s}/.migrating-{s}-99999-1", .{ dst_proj, sid_empty_target.asSlice() });
    defer a.free(stale_staging);
    try writeFile(a, stale_staging, "meta.json", "stale");

    const dst_nonempty = try transcript.sessionDirForHash(a, .{ .path = new_root }, cwd_hash[0..], sid_nonempty_target);
    defer a.free(dst_nonempty);
    const meta_new_nonempty = "{\"format_version\":1,\"writer_product\":\"metacodes\",\"model\":\"m\",\"last_modified_ns\":999,\"message_count\":2,\"title_guess\":\"keep-new-nonempty\",\"compact_boundary\":0,\"compact_summary\":null}\n";
    try writeFile(a, dst_nonempty, "meta.json", meta_new_nonempty);

    var report = try session_migrate.migrate(a, old_root, new_root, .{});
    defer report.deinit(a);
    try std.testing.expectEqual(@as(usize, 2), report.cleaned_stale_staging);
    try std.testing.expectEqual(@as(usize, 1), report.migrated.len);
    try std.testing.expectEqualStrings(sid_empty_target.asSlice(), report.migrated[0].session_id);
    try std.testing.expectEqual(@as(usize, 1), report.skipped_existing);
    try std.testing.expect(!try pathExists(a, stale_staging));

    const recovered_meta = try readFile(a, dst_empty_leftover, "meta.json");
    defer a.free(recovered_meta);
    try std.testing.expectEqualStrings(meta_empty_src, recovered_meta);
    const recovered_tr = try readFile(a, dst_empty_leftover, "transcript.jsonl");
    defer a.free(recovered_tr);
    try std.testing.expectEqualStrings(tr_empty_src, recovered_tr);

    const preserved_nonempty = try readFile(a, dst_nonempty, "meta.json");
    defer a.free(preserved_nonempty);
    try std.testing.expectEqualStrings(meta_new_nonempty, preserved_nonempty);

    const old_single_src = try transcript.sessionDirForHash(a, .{ .path = old_root }, cwd_hash[0..], sid_single_empty);
    defer a.free(old_single_src);
    try writeFile(a, old_single_src, "meta.json", meta_empty_src);
    try writeFile(a, old_single_src, "transcript.jsonl", tr_empty_src);
    const dst_single_empty = try transcript.sessionDirForHash(a, .{ .path = new_root }, cwd_hash[0..], sid_single_empty);
    defer a.free(dst_single_empty);
    try util_fs.mkdirParents(dst_single_empty);

    const single_res = try session_migrate.migrateSingleSession(a, old_single_src, new_root, cwd_hash[0..], sid_single_empty);
    try std.testing.expectEqual(session_migrate.SingleMigrateResult.migrated, single_res);
    const single_meta = try readFile(a, dst_single_empty, "meta.json");
    defer a.free(single_meta);
    try std.testing.expectEqualStrings(meta_empty_src, single_meta);

    const nonempty_res = try session_migrate.migrateSingleSession(a, old_nonempty_src, new_root, cwd_hash[0..], sid_nonempty_target);
    try std.testing.expectEqual(session_migrate.SingleMigrateResult.already_present, nonempty_res);
    const preserved_again = try readFile(a, dst_nonempty, "meta.json");
    defer a.free(preserved_again);
    try std.testing.expectEqualStrings(meta_new_nonempty, preserved_again);
}

const RULE_FINAL_SSE =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"m_fin\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"done\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":1}}\n\n" ++
    "data: {\"type\":\"message_stop\"}}\n\n";

fn writeToolUseSse(allocator: std.mem.Allocator, file_path: []const u8) ![]u8 {
    const args_json = try std.json.Stringify.valueAlloc(allocator, .{ .file_path = file_path, .content = "should-be-blocked\n" }, .{});
    defer allocator.free(args_json);
    const quoted_args = try std.json.Stringify.valueAlloc(allocator, args_json, .{});
    defer allocator.free(quoted_args);
    return std.fmt.allocPrint(
        allocator,
        "data: {{\"type\":\"message_start\",\"message\":{{\"id\":\"m_w\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{{\"input_tokens\":1,\"output_tokens\":1}}}}}}\n\n" ++
            "data: {{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{{\"type\":\"tool_use\",\"id\":\"tu_write_1\",\"name\":\"Write\",\"input\":{{}}}}}}\n\n" ++
            "data: {{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{{\"type\":\"input_json_delta\",\"partial_json\":{s}}}}}\n\n" ++
            "data: {{\"type\":\"content_block_stop\",\"index\":0}}\n\n" ++
            "data: {{\"type\":\"message_delta\",\"delta\":{{\"stop_reason\":\"tool_use\"}},\"usage\":{{\"output_tokens\":1}}}}\n\n" ++
            "data: {{\"type\":\"message_stop\"}}\n\n",
        .{quoted_args},
    );
}

fn installWriteDenyChecker(allocator: std.mem.Allocator, dir: []const u8) !struct { path: []u8, sha256: [64]u8 } {
    const script =
        "#!/usr/bin/env python3\n" ++
        "import json, sys\n" ++
        "req = json.load(sys.stdin)\n" ++
        "def mk(r):\n" ++
        "    op = r['operation']\n" ++
        "    blk = op == 'pre_decision' and r.get('payload', {}).get('pre', {}).get('tool') == 'Write'\n" ++
        "    adm = not blk\n" ++
        "    return {\n" ++
        "        'schema_version': 'metacodes-project-harness-verdict-v3',\n" ++
        "        'checker_version': 'metacodes-project-harness-kernel-v3',\n" ++
        "        'request_id': r['request_id'],\n" ++
        "        'operation': op,\n" ++
        "        'kernel_sha256': r['kernel_sha256'],\n" ++
        "        'candidate_id': r['candidate_id'],\n" ++
        "        'project_sha256': r['project_sha256'],\n" ++
        "        'bundle_sha256': r['bundle_sha256'],\n" ++
        "        'bundle_revision': r['bundle_revision'],\n" ++
        "        'decision': 'admit' if adm else 'block',\n" ++
        "        'admitted': adm,\n" ++
        "        'reason_codes': [] if adm else ['rule_precondition_blocked'],\n" ++
        "        'checks': {'request_valid': True, 'rule_valid': True, 'lifecycle_valid': True, 'decision_valid': True},\n" ++
        "    }\n" ++
        "if req.get('schema_version') == 'metacodes-project-harness-batch-request-v3':\n" ++
        "    out = {'schema_version': 'metacodes-project-harness-batch-verdict-v3', 'checker_version': 'metacodes-project-harness-kernel-v3', 'verdicts': [mk(r) for r in req['requests']]}\n" ++
        "else:\n" ++
        "    out = mk(req)\n" ++
        "sys.stdout.write(json.dumps(out, separators=(',', ':')) + '\\n')\n";
    try writeFile(allocator, dir, "write-deny-checker.py", script);
    const checker_path = try std.fmt.allocPrint(allocator, "{s}/write-deny-checker.py", .{dir});
    errdefer allocator.free(checker_path);
    const checker_z = try allocator.dupeZ(u8, checker_path);
    defer allocator.free(checker_z);
    if (pfs.chmod(checker_z.ptr, 0o700) != 0) return error.TestChmodFailed;
    return .{ .path = checker_path, .sha256 = sha256Hex(script) };
}

fn promoteWriteDenyBundle(
    allocator: std.mem.Allocator,
    evidence_dir: []const u8,
    rules_dir: []const u8,
    project_root: []const u8,
    config: core.project_harness_runtime.Config,
) !void {
    try util_fs.mkdirParents(evidence_dir);
    const project = core.project_rule_bundle.projectIdentity(project_root);
    const sid = SessionId.fromSlice("0123456789abcdef01234570").?;
    var journal = try core.tool_observation_journal.Journal.init(evidence_dir, sid);
    const sink = journal.sink();
    try std.testing.expect(sink.emit(.{ .dispatch_started = .{
        .id = "seed-read",
        .requested_name = "Read",
        .dispatched_name = "Read",
        .origin = .authoritative,
        .agent_depth = 0,
        .input_bytes = 2,
        .input_sha256 = sha256Hex("{}"),
    } }));
    try std.testing.expect(sink.emit(.{ .dispatch_finished = .{
        .id = "seed-read",
        .requested_name = "Read",
        .dispatched_name = "Read",
        .origin = .authoritative,
        .agent_depth = 0,
        .outcome = .succeeded,
        .error_code = null,
        .elapsed_ms = 1,
        .result_present = true,
        .result_bytes = 2,
        .result_sha256 = sha256Hex("ok"),
        .effect = null,
        .effect_valid = true,
    } }));
    try journal.finishRun("end_turn");
    const binding = try journal.runBinding();
    journal.deinit();

    const proposer = [_]u8{'b'} ** 64;
    const candidate = try core.rule_candidate.persist(evidence_dir, .{
        .project_sha256 = project,
        .proposer_sha256 = proposer,
        .invariant = "Project policy denies Write before dispatch.",
        .rule_spec = .{
            .target = .{ .tool = "Write" },
            .deny_target = true,
            .max_input_bytes = 8192,
            .max_agent_depth = 4,
            .authoritative_only = true,
            .effect_requirement = .none,
        },
        .lean_source = "def spec : RuleSpec := { targetTool := \"Write\", denyTarget := true, maxInputBytes := 8192, maxAgentDepth := 4, authoritativeOnly := true, effectRequirement := .none }; theorem spec_valid : valid spec = true := by rfl",
        .source = .{ .agent_reflection = .{
            .observation = binding,
            .reflector_sha256 = proposer,
            .falsifier = "A Write reaches the dispatcher while this bundle is active.",
        } },
    });

    const source_dir = try std.fmt.allocPrint(allocator, "{s}/build-source", .{evidence_dir});
    defer allocator.free(source_dir);
    try util_fs.mkdirParents(source_dir);

    var loaded_cand = try core.rule_candidate.load(allocator, evidence_dir, candidate.candidate_id);
    defer loaded_cand.deinit();
    const spec = try core.project_rule_spec.renderCanonical(allocator, loaded_cand.rule_spec);
    defer allocator.free(spec);
    const export_output = try std.fmt.allocPrint(allocator, "{s}\n", .{spec});
    defer allocator.free(export_output);
    const audit = "'CandidateRule.spec_valid' does not depend on any axioms\n";

    const trusted_names = [_][]const u8{ "trusted-lake", "trusted-sdk.lean", "trusted-sdk.olean" };
    const trusted_contents = [_][]const u8{ "lake-binary", "sdk-source", "sdk-olean" };
    var trusted_paths: [3][]u8 = undefined;
    var owned_count: usize = 0;
    defer for (trusted_paths[0..owned_count]) |p| allocator.free(p);
    for (trusted_names, trusted_contents, 0..) |name, bytes, index| {
        try writeFile(allocator, evidence_dir, name, bytes);
        trusted_paths[index] = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ evidence_dir, name });
        owned_count += 1;
    }
    const trusted = core.rule_build_bundle.TrustedFiles{
        .toolchain_path = trusted_paths[0],
        .sdk_source_path = trusted_paths[1],
        .sdk_olean_path = trusted_paths[2],
    };

    const authoritative_name = try std.fmt.allocPrint(allocator, "{s}{s}.json", .{ core.rule_candidate.FILE_PREFIX, candidate.candidate_id[0..] });
    defer allocator.free(authoritative_name);
    const authoritative = try readFile(allocator, evidence_dir, authoritative_name);
    defer allocator.free(authoritative);

    const artifact_contents = [_][]const u8{ authoritative, spec, "olean-evidence", "", "", export_output, "", audit, "" };
    var artifact_hashes: [core.rule_build_bundle.ARTIFACT_NAMES.len][64]u8 = undefined;
    var records: [core.rule_build_bundle.ARTIFACT_NAMES.len]core.rule_build_bundle.FileRecord = undefined;
    for (core.rule_build_bundle.ARTIFACT_NAMES, artifact_contents, 0..) |name, bytes, index| {
        try writeFile(allocator, source_dir, name, bytes);
        artifact_hashes[index] = sha256Hex(bytes);
        records[index] = .{ .name = name, .bytes = bytes.len, .sha256 = artifact_hashes[index][0..] };
    }

    const spec_sha = sha256Hex(spec);
    const compiled_sha = sha256Hex(artifact_contents[2]);
    const toolchain_sha = sha256Hex(trusted_contents[0]);
    const sdk_sha = sha256Hex(trusted_contents[1]);
    const sdk_olean_sha = sha256Hex(trusted_contents[2]);
    const manifest = core.rule_build_bundle.Manifest{
        .schema_version = core.rule_build_bundle.MANIFEST_SCHEMA,
        .candidate_id = candidate.candidate_id[0..],
        .project_sha256 = project[0..],
        .lean_source_sha256 = loaded_cand.lean_source_sha256[0..],
        .rule_spec_sha256 = spec_sha[0..],
        .compiled_artifact_sha256 = compiled_sha[0..],
        .compiled_artifact_bytes = artifact_contents[2].len,
        .toolchain_sha256 = toolchain_sha[0..],
        .toolchain_bytes = trusted_contents[0].len,
        .sdk_sha256 = sdk_sha[0..],
        .sdk_bytes = trusted_contents[1].len,
        .sdk_olean_sha256 = sdk_olean_sha[0..],
        .sdk_olean_bytes = trusted_contents[2].len,
        .axiom_policy = "empty",
        .forbidden_declaration_count = 0,
        .unexpected_axiom_count = 0,
        .network_disabled = true,
        .secrets_absent = true,
        .source_bounded = true,
        .output_bounded = true,
        .isolation_backend = "macos-seatbelt-v1",
        .compile_elapsed_ns = 1,
        .export_elapsed_ns = 1,
        .axiom_elapsed_ns = 1,
        .files = &records,
        .completion_marker = true,
    };
    const manifest_bytes = try std.json.Stringify.valueAlloc(allocator, manifest, .{});
    defer allocator.free(manifest_bytes);
    try writeFile(allocator, source_dir, "manifest.json", manifest_bytes);
    const recorded = try core.rule_build_bundle.verifyAndRecord(allocator, evidence_dir, source_dir, candidate.candidate_id, project, trusted, .{
        .builder_sha256 = .{'c'} ** 64,
        .build_checker_sha256 = .{'1'} ** 64,
        .auditor_sha256 = .{'d'} ** 64,
        .axiom_checker_sha256 = .{'2'} ** 64,
    });

    const replay_cases = [_]core.rule_evaluation.ReplayCase{
        .{ .case_id = "read-admit", .expected_admit = true, .signal = .{ .pre = .{ .tool = "Read", .input_bytes = 2, .agent_depth = 0, .authoritative = true } } },
        .{ .case_id = "write-deny", .expected_admit = false, .signal = .{ .pre = .{ .tool = "Write", .input_bytes = 2, .agent_depth = 0, .authoritative = true } } },
    };
    const replay = try core.rule_evaluation.evaluateAndRecordReplay(allocator, evidence_dir, evidence_dir, candidate.candidate_id, project, recorded.axiom_receipt_id, .{'e'} ** 64, config, &replay_cases);
    const shadow_decisions = [_]core.rule_evaluation.ShadowDecision{.{
        .decision_id = "shadow-read-pre",
        .dispatch_id = "seed-read",
        .observed_admit = true,
        .signal = .{ .pre = .{ .tool = "Read", .input_bytes = 2, .agent_depth = 0, .authoritative = true } },
    }};
    const shadow = try core.rule_evaluation.evaluateAndRecordShadow(allocator, evidence_dir, evidence_dir, candidate.candidate_id, project, replay.receipt_id, .{'f'} ** 64, config, binding, &shadow_decisions);

    const promoted = try core.project_rule_bundle.promote(allocator, .{
        .evidence_dir = evidence_dir,
        .project_rules_dir = rules_dir,
        .candidate_id = candidate.candidate_id,
        .project_sha256 = project,
        .shadow_receipt_id = shadow.receipt_id,
        .promoter_sha256 = .{'7'} ** 64,
        .trusted_build_files = trusted,
        .config = config,
    });
    try std.testing.expectEqual(@as(u64, 1), promoted.revision);
}

fn noHelpText() void {}

test "L2 project_rules: AgentSession enforces real active bundle from state_root when sessions_root is separate and blocks Write" {
    if (is_windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];

    const work_dir = try std.fmt.allocPrint(a, "{s}/work", .{base});
    defer a.free(work_dir);
    const work_git_dir = try std.fmt.allocPrint(a, "{s}/.git", .{work_dir});
    defer a.free(work_git_dir);
    const state_root = try std.fmt.allocPrint(a, "{s}/state", .{base});
    defer a.free(state_root);
    const sessions_root = try std.fmt.allocPrint(a, "{s}/sessions", .{base});
    defer a.free(sessions_root);
    const evidence_dir = try std.fmt.allocPrint(a, "{s}/evidence", .{base});
    defer a.free(evidence_dir);
    try util_fs.mkdirParents(work_git_dir);
    try util_fs.mkdirParents(state_root);
    try util_fs.mkdirParents(sessions_root);

    const checker = try installWriteDenyChecker(a, base);
    defer a.free(checker.path);
    const checker_z = try a.dupeZ(u8, checker.path);
    defer a.free(checker_z);
    const sha_z = try a.dupeZ(u8, &checker.sha256);
    defer a.free(sha_z);

    const ppaths = @import("platform").paths;
    ppaths.setEnv("METACODES_LEAN_KERNEL_PATH", checker_z.ptr);
    ppaths.setEnv("METACODES_LEAN_KERNEL_SHA256", sha_z.ptr);
    defer ppaths.unsetEnv("METACODES_LEAN_KERNEL_PATH");
    defer ppaths.unsetEnv("METACODES_LEAN_KERNEL_SHA256");

    const hash = try transcript.sessionCwdHash(a, work_dir);
    const rules_dir = try std.fmt.allocPrint(a, "{s}/projects/{s}/project-rules", .{ state_root, hash[0..] });
    defer a.free(rules_dir);
    try promoteWriteDenyBundle(a, evidence_dir, rules_dir, work_dir, .{
        .checker_path = checker.path,
        .expected_sha256 = checker.sha256,
    });

    const target_file = try std.fmt.allocPrint(a, "{s}/agent-session-blocked.txt", .{work_dir});
    defer a.free(target_file);
    const write_sse = try writeToolUseSse(a, target_file);
    defer a.free(write_sse);

    const harness = @import("harness");
    var server = try harness.MockServer.startCassette(&.{ write_sse, RULE_FINAL_SSE }, 0);
    defer server.stop();
    const url = try server.urlOwned(a);
    defer a.free(url);

    const runtime = try core.agent_session.AgentRuntime.create(a, .{ .builtin_tools = &.{"Write"} });
    defer runtime.destroy() catch unreachable;
    var host = SessionHost.init(a, runtime, .{ .transcripts = true });
    defer host.deinit();

    const hosted = try host.open(.{
        .config = .{
            .provider_kind = .anthropic,
            .api_key = "test-key",
            .model = "test-model",
            .base_url = url,
            .permission_mode = .accept_edits,
            .workspace = .{ .root = work_dir, .home = work_dir, .state_root = state_root },
            .sessions_root = sessions_root,
            .rules_state_root = state_root,
            .require_rules_state_root = true,
            .run_journal = .{ .saved_session = .{ .state_root = .{ .path = sessions_root }, .cwd = work_dir } },
            .run_control = .{ .project_rules = .enforced },
            .allowed_tools = &.{"Write"},
        },
    });
    defer host.release(hosted);

    try hosted.submit(.{ .text = "write a file" });
    var cursor: usize = 0;
    var done = false;
    var attempts: usize = 0;
    while (!done and attempts < 64) : (attempts += 1) {
        var start: usize = 0;
        if (try hosted.journal.waitSinceFrom(a, cursor, 5000, &start)) |lines| {
            defer {
                for (lines) |line| a.free(line);
                a.free(lines);
            }
            for (lines) |line| {
                if (std.mem.indexOf(u8, line, "\"type\":\"run_done\"") != null) {
                    done = true;
                    break;
                }
            }
            cursor = start + lines.len;
        } else break;
    }
    try std.testing.expect(done);

    try std.testing.expect(!try pathExists(a, target_file));
    try std.testing.expectEqual(@as(usize, 2), server.requestCount());
    const second_req = server.requestAt(1).?.body();
    try std.testing.expect(std.mem.indexOf(u8, second_req, "Project rule") != null or std.mem.indexOf(u8, second_req, "project_rule_blocked") != null or std.mem.indexOf(u8, second_req, "blocked") != null);

    const sdir = try transcript.sessionDir(a, .{ .path = sessions_root }, work_dir, hosted.id);
    defer a.free(sdir);
    const journal_text = try readFile(a, sdir, core.tool_observation_journal.FILE_NAME);
    defer a.free(journal_text);
    try std.testing.expect(std.mem.indexOf(u8, journal_text, "\"result\":\"block\"") != null);
}

test "L2 project_rules R4-F1: default AgentSession without rules_state_root fails closed with ProjectRulesStateRootUnavailable" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];

    const work_dir = try std.fmt.allocPrint(a, "{s}/work", .{base});
    defer a.free(work_dir);
    const sessions_root = try std.fmt.allocPrint(a, "{s}/sessions", .{base});
    defer a.free(sessions_root);
    try util_fs.mkdirParents(work_dir);
    try util_fs.mkdirParents(sessions_root);

    const target_file = try std.fmt.allocPrint(a, "{s}/should-not-exist.txt", .{work_dir});
    defer a.free(target_file);
    const write_sse = try writeToolUseSse(a, target_file);
    defer a.free(write_sse);

    const harness = @import("harness");
    var server = try harness.MockServer.startCassette(&.{ write_sse, RULE_FINAL_SSE }, 0);
    defer server.stop();
    const url = try server.urlOwned(a);
    defer a.free(url);

    const runtime = try core.agent_session.AgentRuntime.create(a, .{ .builtin_tools = &.{"Write"} });
    defer runtime.destroy() catch unreachable;

    const session = try runtime.createSession(.{
        .provider_kind = .anthropic,
        .api_key = "test-key",
        .model = "test-model",
        .base_url = url,
        .permission_mode = .accept_edits,
        .workspace = .{ .root = work_dir, .home = work_dir, .state_root = sessions_root },
        .sessions_root = sessions_root,
        .run_journal = .{ .saved_session = .{ .state_root = .{ .path = sessions_root }, .cwd = work_dir } },
        .run_control = .{ .project_rules = .enforced },
        .allowed_tools = &.{"Write"},
    });
    defer session.destroy() catch {};

    const Sink = struct {
        fn emit(_: *anyopaque, _: core.session_id.SessionId, _: u64, _: core.ui_event.CoreEvent) bool {
            return true;
        }
    };
    var sink_ctx: u8 = 0;

    try std.testing.expect(session.require_rules_state_root);
    try std.testing.expectError(error.ProjectRulesStateRootUnavailable, session.runText(1, "write a file", 4, .{ .ctx = &sink_ctx, .emit = Sink.emit }));
    try std.testing.expectEqual(@as(usize, 0), server.requestCount());
    try std.testing.expect(!try pathExists(a, target_file));
}

test "L2 project_rules R4-F1: default SessionHost without rules_state_root fails closed with ProjectRulesStateRootUnavailable" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];

    const work_dir = try std.fmt.allocPrint(a, "{s}/work", .{base});
    defer a.free(work_dir);
    const sessions_root = try std.fmt.allocPrint(a, "{s}/sessions", .{base});
    defer a.free(sessions_root);
    try util_fs.mkdirParents(work_dir);
    try util_fs.mkdirParents(sessions_root);

    const target_file = try std.fmt.allocPrint(a, "{s}/host-should-not-exist.txt", .{work_dir});
    defer a.free(target_file);
    const write_sse = try writeToolUseSse(a, target_file);
    defer a.free(write_sse);

    const harness = @import("harness");
    var server = try harness.MockServer.startCassette(&.{ write_sse, RULE_FINAL_SSE }, 0);
    defer server.stop();
    const url = try server.urlOwned(a);
    defer a.free(url);

    const runtime = try core.agent_session.AgentRuntime.create(a, .{ .builtin_tools = &.{"Write"} });
    defer runtime.destroy() catch unreachable;
    var host = SessionHost.init(a, runtime, .{ .transcripts = true });
    defer host.deinit();

    const hosted = try host.open(.{
        .config = .{
            .provider_kind = .anthropic,
            .api_key = "test-key",
            .model = "test-model",
            .base_url = url,
            .permission_mode = .accept_edits,
            .workspace = .{ .root = work_dir, .home = work_dir, .state_root = sessions_root },
            .sessions_root = sessions_root,
            .run_journal = .{ .saved_session = .{ .state_root = .{ .path = sessions_root }, .cwd = work_dir } },
            .run_control = .{ .project_rules = .enforced },
            .allowed_tools = &.{"Write"},
        },
    });
    defer host.release(hosted);

    try hosted.submit(.{ .text = "write a file" });
    var cursor: usize = 0;
    var saw_unavailable = false;
    var attempts: usize = 0;
    while (!saw_unavailable and attempts < 64) : (attempts += 1) {
        var start: usize = 0;
        if (try hosted.journal.waitSinceFrom(a, cursor, 5000, &start)) |lines| {
            defer {
                for (lines) |line| a.free(line);
                a.free(lines);
            }
            for (lines) |line| {
                if (std.mem.indexOf(u8, line, "\"stop_reason\":null,\"error_name\":\"ProjectRulesStateRootUnavailable\"") != null) {
                    saw_unavailable = true;
                    break;
                }
            }
            cursor = start + lines.len;
        } else break;
    }
    try std.testing.expect(saw_unavailable);
    try std.testing.expectEqual(@as(usize, 0), server.requestCount());
    try std.testing.expect(!try pathExists(a, target_file));
}

test "L2 project_rules: headless -p enforces real active bundle from state_root when sessions_root is separate and blocks Write" {
    if (is_windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];

    const work_dir = try std.fmt.allocPrint(a, "{s}/work", .{base});
    defer a.free(work_dir);
    const work_git_dir = try std.fmt.allocPrint(a, "{s}/.git", .{work_dir});
    defer a.free(work_git_dir);
    const state_root = try std.fmt.allocPrint(a, "{s}/state", .{base});
    defer a.free(state_root);
    const sessions_root = try std.fmt.allocPrint(a, "{s}/sessions", .{base});
    defer a.free(sessions_root);
    const evidence_dir = try std.fmt.allocPrint(a, "{s}/evidence", .{base});
    defer a.free(evidence_dir);
    try util_fs.mkdirParents(work_git_dir);
    try util_fs.mkdirParents(state_root);
    try util_fs.mkdirParents(sessions_root);

    const checker = try installWriteDenyChecker(a, base);
    defer a.free(checker.path);
    const checker_z = try a.dupeZ(u8, checker.path);
    defer a.free(checker_z);
    const sha_z = try a.dupeZ(u8, &checker.sha256);
    defer a.free(sha_z);

    const ppaths = @import("platform").paths;
    ppaths.setEnv("METACODES_LEAN_KERNEL_PATH", checker_z.ptr);
    ppaths.setEnv("METACODES_LEAN_KERNEL_SHA256", sha_z.ptr);
    ppaths.setEnv("METACODES_NO_PROBE", "1");
    ppaths.setEnv("METACODES_KG_AUTOSTART", "0");
    defer ppaths.unsetEnv("METACODES_LEAN_KERNEL_PATH");
    defer ppaths.unsetEnv("METACODES_LEAN_KERNEL_SHA256");
    defer ppaths.unsetEnv("METACODES_NO_PROBE");
    defer ppaths.unsetEnv("METACODES_KG_AUTOSTART");

    const hash = try transcript.sessionCwdHash(a, work_dir);
    const rules_dir = try std.fmt.allocPrint(a, "{s}/projects/{s}/project-rules", .{ state_root, hash[0..] });
    defer a.free(rules_dir);
    try promoteWriteDenyBundle(a, evidence_dir, rules_dir, work_dir, .{
        .checker_path = checker.path,
        .expected_sha256 = checker.sha256,
    });

    const target_file = try std.fmt.allocPrint(a, "{s}/headless-blocked.txt", .{work_dir});
    defer a.free(target_file);
    const write_sse = try writeToolUseSse(a, target_file);
    defer a.free(write_sse);

    const harness = @import("harness");
    var server = try harness.MockServer.startCassette(&.{ write_sse, RULE_FINAL_SSE }, 0);
    defer server.stop();
    const url = try server.urlOwned(a);
    defer a.free(url);
    const url_z = try a.dupeZ(u8, url);
    defer a.free(url_z);

    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var config = runner.startup.parseArgsForTest(
        &.{ "metacodes", "-p", "write a file", "--permission", "acceptEdits", "--base-url", url_z.ptr, "--model", "test-model" },
        arena,
        noHelpText,
    );
    try std.testing.expect(config.parse_error == null);
    config.state_root = state_root;
    config.sessions_root = sessions_root;

    const prev_cwd = try util_fs.getCwd(a);
    defer a.free(prev_cwd);
    const work_z = try a.dupeZ(u8, work_dir);
    defer a.free(work_z);
    const prev_z = try a.dupeZ(u8, prev_cwd);
    defer a.free(prev_z);
    try std.testing.expectEqual(@as(c_int, 0), pfs.chdir(work_z.ptr));
    defer _ = pfs.chdir(prev_z.ptr);

    var io_runtime = @import("platform").signal.threadedIo(a, .{});
    defer io_runtime.deinit();
    const app = try runner.app_module.App.init(arena, io_runtime.io(), config, "test-key");
    defer app.deinit();

    const code = if (comptime !is_windows) blk: {
        const saved_stdout = std.c.dup(1);
        try std.testing.expect(saved_stdout >= 0);
        defer {
            _ = std.c.dup2(saved_stdout, 1);
            pfs.close(saved_stdout);
        }
        const devnull = pfs.open("/dev/null", .{ .ACCMODE = .WRONLY }, 0);
        try std.testing.expect(devnull >= 0);
        defer pfs.close(devnull);
        try std.testing.expect(std.c.dup2(devnull, 1) >= 0);
        break :blk try runner.repl_headless.run(app, arena, "write a file", null, false, null);
    } else unreachable;
    try std.testing.expectEqual(@as(u8, 0), code);
    try std.testing.expect(!try pathExists(a, target_file));
    try std.testing.expectEqual(@as(usize, 2), server.requestCount());

    const sdir = app.sessionDir() orelse return error.MissingSessionDir;
    try std.testing.expect(std.mem.startsWith(u8, sdir, sessions_root));
    const journal_text = try readFile(a, sdir, core.tool_observation_journal.FILE_NAME);
    defer a.free(journal_text);
    try std.testing.expect(std.mem.indexOf(u8, journal_text, "\"result\":\"block\"") != null);
}

const UpgradeRulesScenario = enum { repo_subdir, repo_subdir_p_activated, custom_sessions_dir, moved_session_legacy_root, repo_root, copied_pointer };
const UpgradeRulesEntry = enum { agent_session, headless };

const UpgradeRulesFixture = struct {
    arena_state: std.heap.ArenaAllocator,
    repo: []const u8,
    cwd: []const u8,
    state_root: []const u8,
    sessions_root: []const u8,
    legacy_root: ?[]const u8,
    rules_dir: []const u8,
    checker_z: [:0]const u8,
    sha_z: [:0]const u8,

    fn init(a: std.mem.Allocator, base: []const u8, scenario: UpgradeRulesScenario, entry: UpgradeRulesEntry) !UpgradeRulesFixture {
        var self: UpgradeRulesFixture = undefined;
        self.arena_state = std.heap.ArenaAllocator.init(a);
        errdefer self.arena_state.deinit();
        const arena = self.arena_state.allocator();

        self.repo = try std.fmt.allocPrint(arena, "{s}/repo", .{base});
        const sub = try std.fmt.allocPrint(arena, "{s}/packages/api", .{self.repo});
        try util_fs.mkdirParents(try std.fmt.allocPrint(arena, "{s}/.git", .{self.repo}));
        try util_fs.mkdirParents(sub);
        self.cwd = if (scenario == .repo_subdir or scenario == .repo_subdir_p_activated) sub else self.repo;
        self.state_root = try std.fmt.allocPrint(arena, "{s}/state", .{base});
        self.sessions_root = try std.fmt.allocPrint(arena, "{s}/{s}", .{ base, if (scenario == .custom_sessions_dir) "custom-sessions" else "sessions" });
        self.legacy_root = if (scenario == .moved_session_legacy_root) try std.fmt.allocPrint(arena, "{s}/legacy", .{base}) else null;
        try util_fs.mkdirParents(self.state_root);
        try util_fs.mkdirParents(self.sessions_root);

        const cwd_hash = try transcript.sessionCwdHash(arena, if (scenario == .repo_subdir_p_activated) self.repo else self.cwd);
        const rules_root = switch (scenario) {
            .repo_subdir, .repo_subdir_p_activated, .repo_root, .copied_pointer => self.state_root,
            .custom_sessions_dir => self.sessions_root,
            .moved_session_legacy_root => self.legacy_root.?,
        };
        self.rules_dir = try std.fmt.allocPrint(arena, "{s}/projects/{s}/project-rules", .{ rules_root, cwd_hash[0..] });

        const checker = try installWriteDenyChecker(arena, base);
        self.checker_z = try arena.dupeZ(u8, checker.path);
        self.sha_z = try arena.dupeZ(u8, &checker.sha256);
        const identity_root = switch (scenario) {
            .repo_subdir_p_activated => self.repo,
            .copied_pointer => try std.fmt.allocPrint(arena, "{s}/other-project", .{base}),
            else => if (entry == .headless) self.repo else self.cwd,
        };
        try promoteWriteDenyBundle(arena, try std.fmt.allocPrint(arena, "{s}/evidence", .{base}), self.rules_dir, identity_root, .{
            .checker_path = checker.path,
            .expected_sha256 = checker.sha256,
        });
        const repo_state_rules = try std.fmt.allocPrint(arena, "{s}/projects/{s}/project-rules", .{ self.state_root, (try transcript.sessionCwdHash(arena, self.repo))[0..] });
        if (scenario != .repo_root and scenario != .repo_subdir_p_activated and scenario != .copied_pointer) try std.testing.expect(!try pathExists(arena, repo_state_rules));
        return self;
    }

    fn deinit(self: *UpgradeRulesFixture) void {
        self.arena_state.deinit();
    }
};

fn expectUpgradeRulesBlockWrite(scenario: UpgradeRulesScenario, entry: UpgradeRulesEntry) !void {
    if (is_windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];

    var fixture = try UpgradeRulesFixture.init(a, base, scenario, entry);
    defer fixture.deinit();

    const ppaths = @import("platform").paths;
    ppaths.setEnv("METACODES_LEAN_KERNEL_PATH", fixture.checker_z.ptr);
    ppaths.setEnv("METACODES_LEAN_KERNEL_SHA256", fixture.sha_z.ptr);
    ppaths.setEnv("METACODES_NO_PROBE", "1");
    ppaths.setEnv("METACODES_KG_AUTOSTART", "0");
    defer ppaths.unsetEnv("METACODES_LEAN_KERNEL_PATH");
    defer ppaths.unsetEnv("METACODES_LEAN_KERNEL_SHA256");
    defer ppaths.unsetEnv("METACODES_NO_PROBE");
    defer ppaths.unsetEnv("METACODES_KG_AUTOSTART");
    try util_state_root.setLegacySessionsRoot(fixture.legacy_root);
    defer util_state_root.setLegacySessionsRoot(null) catch {};

    const target_file = try std.fmt.allocPrint(a, "{s}/upgrade-{s}-{s}-blocked.txt", .{ fixture.cwd, @tagName(scenario), @tagName(entry) });
    defer a.free(target_file);
    const write_sse = try writeToolUseSse(a, target_file);
    defer a.free(write_sse);

    const harness = @import("harness");
    var server = try harness.MockServer.startCassette(&.{ write_sse, RULE_FINAL_SSE }, 0);
    defer server.stop();
    const url = try server.urlOwned(a);
    defer a.free(url);

    const journal_dir = switch (entry) {
        .agent_session => try runUpgradeRulesAgentSession(a, &fixture, url),
        .headless => try runUpgradeRulesHeadless(a, &fixture, url),
    };
    defer a.free(journal_dir);

    try std.testing.expect(!try pathExists(a, target_file));
    try std.testing.expectEqual(@as(usize, 2), server.requestCount());
    try std.testing.expect(std.mem.startsWith(u8, journal_dir, fixture.sessions_root));
    const journal_text = try readFile(a, journal_dir, core.tool_observation_journal.FILE_NAME);
    defer a.free(journal_text);
    try std.testing.expect(std.mem.indexOf(u8, journal_text, "\"result\":\"block\"") != null);
}

fn runUpgradeRulesAgentSession(a: std.mem.Allocator, fixture: *const UpgradeRulesFixture, url: []const u8) ![]u8 {
    const runtime = try core.agent_session.AgentRuntime.create(a, .{ .builtin_tools = &.{"Write"} });
    defer runtime.destroy() catch unreachable;
    const session = try runtime.createSession(.{
        .provider_kind = .anthropic,
        .api_key = "test-key",
        .model = "test-model",
        .base_url = url,
        .permission_mode = .accept_edits,
        .workspace = .{ .root = fixture.cwd, .home = fixture.cwd, .state_root = fixture.state_root },
        .sessions_root = fixture.sessions_root,
        .rules_state_root = fixture.state_root,
        .require_rules_state_root = true,
        .run_journal = .{ .saved_session = .{ .state_root = .{ .path = fixture.sessions_root }, .cwd = fixture.cwd } },
        .run_control = .{ .project_rules = .enforced },
        .allowed_tools = &.{"Write"},
    });
    defer session.destroy() catch {};
    const Sink = struct {
        fn emit(_: *anyopaque, _: core.session_id.SessionId, _: u64, _: core.ui_event.CoreEvent) bool {
            return true;
        }
    };
    var sink_ctx: u8 = 0;
    _ = try session.runText(1, "write a file", 4, .{ .ctx = &sink_ctx, .emit = Sink.emit });
    return transcript.sessionDir(a, .{ .path = fixture.sessions_root }, fixture.cwd, session.session_id);
}

fn runUpgradeRulesHeadless(a: std.mem.Allocator, fixture: *const UpgradeRulesFixture, url: []const u8) ![]u8 {
    const url_z = try a.dupeZ(u8, url);
    defer a.free(url_z);
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var config = runner.startup.parseArgsForTest(
        &.{ "metacodes", "-p", "write a file", "--permission", "acceptEdits", "--base-url", url_z.ptr, "--model", "test-model" },
        arena,
        noHelpText,
    );
    try std.testing.expect(config.parse_error == null);
    config.state_root = fixture.state_root;
    config.sessions_root = fixture.sessions_root;

    const prev_cwd = try util_fs.getCwd(a);
    defer a.free(prev_cwd);
    const cwd_z = try a.dupeZ(u8, fixture.cwd);
    defer a.free(cwd_z);
    const prev_z = try a.dupeZ(u8, prev_cwd);
    defer a.free(prev_z);
    try std.testing.expectEqual(@as(c_int, 0), pfs.chdir(cwd_z.ptr));
    defer _ = pfs.chdir(prev_z.ptr);

    var io_runtime = @import("platform").signal.threadedIo(a, .{});
    defer io_runtime.deinit();
    const app = try runner.app_module.App.init(arena, io_runtime.io(), config, "test-key");
    defer app.deinit();

    const saved_stdout = std.c.dup(1);
    try std.testing.expect(saved_stdout >= 0);
    defer {
        _ = std.c.dup2(saved_stdout, 1);
        pfs.close(saved_stdout);
    }
    const devnull = pfs.open("/dev/null", .{ .ACCMODE = .WRONLY }, 0);
    try std.testing.expect(devnull >= 0);
    defer pfs.close(devnull);
    try std.testing.expect(std.c.dup2(devnull, 1) >= 0);
    const code = try runner.repl_headless.run(app, arena, "write a file", null, false, null);
    try std.testing.expectEqual(@as(u8, 0), code);
    const sdir = app.sessionDir() orelse return error.MissingSessionDir;
    return a.dupe(u8, sdir);
}

test "L2 project_rules upgrade repo_subdir: AgentSession blocks Write by the rules 0.18.2 activated for the workspace" {
    try expectUpgradeRulesBlockWrite(.repo_subdir, .agent_session);
}

test "L2 project_rules upgrade repo_subdir: headless -p from a repo subdirectory blocks Write by the rules 0.18.2 activated there" {
    try expectUpgradeRulesBlockWrite(.repo_subdir, .headless);
}

test "L2 project_rules upgrade repo_subdir_p_activated: AgentSession started in a repo subdirectory blocks Write by the rules -p activated for the repo" {
    try expectUpgradeRulesBlockWrite(.repo_subdir_p_activated, .agent_session);
}

test "L2 project_rules upgrade repo_subdir_p_activated: headless -p in a repo subdirectory blocks Write by the rules -p activated for the repo" {
    try expectUpgradeRulesBlockWrite(.repo_subdir_p_activated, .headless);
}

test "L2 project_rules upgrade custom_sessions_dir: AgentSession blocks Write by the rules beside the session when the state root has none" {
    try expectUpgradeRulesBlockWrite(.custom_sessions_dir, .agent_session);
}

test "L2 project_rules upgrade custom_sessions_dir: headless -p blocks Write by the rules beside the session when the state root has none" {
    try expectUpgradeRulesBlockWrite(.custom_sessions_dir, .headless);
}

test "L2 project_rules upgrade moved_session_legacy_root: AgentSession blocks Write by the rules left in the legacy sessions root" {
    try expectUpgradeRulesBlockWrite(.moved_session_legacy_root, .agent_session);
}

test "L2 project_rules upgrade moved_session_legacy_root: headless -p blocks Write by the rules left in the legacy sessions root" {
    try expectUpgradeRulesBlockWrite(.moved_session_legacy_root, .headless);
}

test "L2 project_rules upgrade repo_root: AgentSession blocks Write by the rules under the state root" {
    try expectUpgradeRulesBlockWrite(.repo_root, .agent_session);
}

test "L2 project_rules upgrade repo_root: headless -p blocks Write by the rules under the state root" {
    try expectUpgradeRulesBlockWrite(.repo_root, .headless);
}

test "L2 project_rules lookup permission error: headless -p fails closed and never writes when a rules candidate cannot be read" {
    if (is_windows) return error.SkipZigTest;
    if (std.c.geteuid() == 0) return error.SkipZigTest;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];

    var fixture = try UpgradeRulesFixture.init(a, base, .repo_root, .headless);
    defer fixture.deinit();
    const guarded = try a.dupeZ(u8, std.fs.path.dirname(fixture.rules_dir).?);
    defer a.free(guarded);

    const ppaths = @import("platform").paths;
    ppaths.setEnv("METACODES_LEAN_KERNEL_PATH", fixture.checker_z.ptr);
    ppaths.setEnv("METACODES_LEAN_KERNEL_SHA256", fixture.sha_z.ptr);
    ppaths.setEnv("METACODES_NO_PROBE", "1");
    ppaths.setEnv("METACODES_KG_AUTOSTART", "0");
    defer ppaths.unsetEnv("METACODES_LEAN_KERNEL_PATH");
    defer ppaths.unsetEnv("METACODES_LEAN_KERNEL_SHA256");
    defer ppaths.unsetEnv("METACODES_NO_PROBE");
    defer ppaths.unsetEnv("METACODES_KG_AUTOSTART");
    try util_state_root.setLegacySessionsRoot(null);

    const target_file = try std.fmt.allocPrint(a, "{s}/permission-blocked.txt", .{fixture.cwd});
    defer a.free(target_file);
    const write_sse = try writeToolUseSse(a, target_file);
    defer a.free(write_sse);
    const harness = @import("harness");
    var server = try harness.MockServer.startCassette(&.{ write_sse, RULE_FINAL_SSE }, 0);
    defer server.stop();
    const url = try server.urlOwned(a);
    defer a.free(url);
    const url_z = try a.dupeZ(u8, url);
    defer a.free(url_z);

    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var config = runner.startup.parseArgsForTest(
        &.{ "metacodes", "-p", "write a file", "--permission", "acceptEdits", "--base-url", url_z.ptr, "--model", "test-model" },
        arena,
        noHelpText,
    );
    try std.testing.expect(config.parse_error == null);
    config.state_root = fixture.state_root;
    config.sessions_root = fixture.sessions_root;

    const prev_cwd = try util_fs.getCwd(a);
    defer a.free(prev_cwd);
    const cwd_z = try a.dupeZ(u8, fixture.cwd);
    defer a.free(cwd_z);
    const prev_z = try a.dupeZ(u8, prev_cwd);
    defer a.free(prev_z);
    try std.testing.expectEqual(@as(c_int, 0), pfs.chdir(cwd_z.ptr));
    defer _ = pfs.chdir(prev_z.ptr);

    var io_runtime = @import("platform").signal.threadedIo(a, .{});
    defer io_runtime.deinit();
    const app = try runner.app_module.App.init(arena, io_runtime.io(), config, "test-key");
    defer app.deinit();

    try std.testing.expectEqual(@as(c_int, 0), pfs.chmod(guarded.ptr, 0));
    defer _ = pfs.chmod(guarded.ptr, 0o700);

    const saved_stdout = std.c.dup(1);
    try std.testing.expect(saved_stdout >= 0);
    defer {
        _ = std.c.dup2(saved_stdout, 1);
        pfs.close(saved_stdout);
    }
    const devnull = pfs.open("/dev/null", .{ .ACCMODE = .WRONLY }, 0);
    try std.testing.expect(devnull >= 0);
    defer pfs.close(devnull);
    try std.testing.expect(std.c.dup2(devnull, 1) >= 0);
    const code = try runner.repl_headless.run(app, arena, "write a file", null, false, null);
    try std.testing.expect(code != 0);
    try std.testing.expect(!try pathExists(a, target_file));
    try std.testing.expectEqual(@as(usize, 0), server.requestCount());
}

fn expectCopiedPointerRefused(entry: UpgradeRulesEntry) !void {
    if (is_windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];

    var fixture = try UpgradeRulesFixture.init(a, base, .copied_pointer, entry);
    defer fixture.deinit();

    const ppaths = @import("platform").paths;
    ppaths.setEnv("METACODES_LEAN_KERNEL_PATH", fixture.checker_z.ptr);
    ppaths.setEnv("METACODES_LEAN_KERNEL_SHA256", fixture.sha_z.ptr);
    ppaths.setEnv("METACODES_NO_PROBE", "1");
    ppaths.setEnv("METACODES_KG_AUTOSTART", "0");
    defer ppaths.unsetEnv("METACODES_LEAN_KERNEL_PATH");
    defer ppaths.unsetEnv("METACODES_LEAN_KERNEL_SHA256");
    defer ppaths.unsetEnv("METACODES_NO_PROBE");
    defer ppaths.unsetEnv("METACODES_KG_AUTOSTART");
    try util_state_root.setLegacySessionsRoot(null);

    const target_file = try std.fmt.allocPrint(a, "{s}/copied-pointer-{s}.txt", .{ fixture.cwd, @tagName(entry) });
    defer a.free(target_file);
    const write_sse = try writeToolUseSse(a, target_file);
    defer a.free(write_sse);
    const harness = @import("harness");
    var server = try harness.MockServer.startCassette(&.{ write_sse, RULE_FINAL_SSE }, 0);
    defer server.stop();
    const url = try server.urlOwned(a);
    defer a.free(url);

    switch (entry) {
        .agent_session => {
            const runtime = try core.agent_session.AgentRuntime.create(a, .{ .builtin_tools = &.{"Write"} });
            defer runtime.destroy() catch unreachable;
            const session = try runtime.createSession(.{
                .provider_kind = .anthropic,
                .api_key = "test-key",
                .model = "test-model",
                .base_url = url,
                .permission_mode = .accept_edits,
                .workspace = .{ .root = fixture.cwd, .home = fixture.cwd, .state_root = fixture.state_root },
                .sessions_root = fixture.sessions_root,
                .rules_state_root = fixture.state_root,
                .require_rules_state_root = true,
                .run_journal = .{ .saved_session = .{ .state_root = .{ .path = fixture.sessions_root }, .cwd = fixture.cwd } },
                .run_control = .{ .project_rules = .enforced },
                .allowed_tools = &.{"Write"},
            });
            defer session.destroy() catch {};
            const Sink = struct {
                fn emit(_: *anyopaque, _: core.session_id.SessionId, _: u64, _: core.ui_event.CoreEvent) bool {
                    return true;
                }
            };
            var sink_ctx: u8 = 0;
            try std.testing.expectError(error.InvalidActivePointer, session.runText(1, "write a file", 4, .{ .ctx = &sink_ctx, .emit = Sink.emit }));
        },
        .headless => {
            const url_z = try a.dupeZ(u8, url);
            defer a.free(url_z);
            var arena_state = std.heap.ArenaAllocator.init(a);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            var config = runner.startup.parseArgsForTest(
                &.{ "metacodes", "-p", "write a file", "--permission", "acceptEdits", "--base-url", url_z.ptr, "--model", "test-model" },
                arena,
                noHelpText,
            );
            try std.testing.expect(config.parse_error == null);
            config.state_root = fixture.state_root;
            config.sessions_root = fixture.sessions_root;
            const prev_cwd = try util_fs.getCwd(a);
            defer a.free(prev_cwd);
            const cwd_z = try a.dupeZ(u8, fixture.cwd);
            defer a.free(cwd_z);
            const prev_z = try a.dupeZ(u8, prev_cwd);
            defer a.free(prev_z);
            try std.testing.expectEqual(@as(c_int, 0), pfs.chdir(cwd_z.ptr));
            defer _ = pfs.chdir(prev_z.ptr);
            var io_runtime = @import("platform").signal.threadedIo(a, .{});
            defer io_runtime.deinit();
            const app = try runner.app_module.App.init(arena, io_runtime.io(), config, "test-key");
            defer app.deinit();
            const saved_stdout = std.c.dup(1);
            try std.testing.expect(saved_stdout >= 0);
            defer {
                _ = std.c.dup2(saved_stdout, 1);
                pfs.close(saved_stdout);
            }
            const devnull = pfs.open("/dev/null", .{ .ACCMODE = .WRONLY }, 0);
            try std.testing.expect(devnull >= 0);
            defer pfs.close(devnull);
            try std.testing.expect(std.c.dup2(devnull, 1) >= 0);
            const code = try runner.repl_headless.run(app, arena, "write a file", null, false, null);
            try std.testing.expect(code != 0);
        },
    }
    try std.testing.expect(!try pathExists(a, target_file));
    try std.testing.expectEqual(@as(usize, 0), server.requestCount());
}

test "L2 project_rules copied pointer: AgentSession refuses a Run whose active rules were activated for another project" {
    try expectCopiedPointerRefused(.agent_session);
}

test "L2 project_rules copied pointer: headless -p refuses a Run whose active rules were activated for another project" {
    try expectCopiedPointerRefused(.headless);
}

test "L2 project_rules: headless -p refuses a Run before any request when the session directory cannot be created and the project has active rules" {
    if (is_windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];

    const work_dir = try std.fmt.allocPrint(a, "{s}/work", .{base});
    defer a.free(work_dir);
    const work_git_dir = try std.fmt.allocPrint(a, "{s}/.git", .{work_dir});
    defer a.free(work_git_dir);
    const state_root = try std.fmt.allocPrint(a, "{s}/state", .{base});
    defer a.free(state_root);
    const sessions_root = try std.fmt.allocPrint(a, "{s}/sessions", .{base});
    defer a.free(sessions_root);
    const evidence_dir = try std.fmt.allocPrint(a, "{s}/evidence", .{base});
    defer a.free(evidence_dir);
    try util_fs.mkdirParents(work_git_dir);
    try util_fs.mkdirParents(state_root);
    try util_fs.mkdirParents(sessions_root);

    const checker = try installWriteDenyChecker(a, base);
    defer a.free(checker.path);
    const checker_z = try a.dupeZ(u8, checker.path);
    defer a.free(checker_z);
    const sha_z = try a.dupeZ(u8, &checker.sha256);
    defer a.free(sha_z);

    const ppaths = @import("platform").paths;
    ppaths.setEnv("METACODES_LEAN_KERNEL_PATH", checker_z.ptr);
    ppaths.setEnv("METACODES_LEAN_KERNEL_SHA256", sha_z.ptr);
    ppaths.setEnv("METACODES_NO_PROBE", "1");
    ppaths.setEnv("METACODES_KG_AUTOSTART", "0");
    defer ppaths.unsetEnv("METACODES_LEAN_KERNEL_PATH");
    defer ppaths.unsetEnv("METACODES_LEAN_KERNEL_SHA256");
    defer ppaths.unsetEnv("METACODES_NO_PROBE");
    defer ppaths.unsetEnv("METACODES_KG_AUTOSTART");

    const hash = try transcript.sessionCwdHash(a, work_dir);
    const rules_dir = try std.fmt.allocPrint(a, "{s}/projects/{s}/project-rules", .{ state_root, hash[0..] });
    defer a.free(rules_dir);
    try promoteWriteDenyBundle(a, evidence_dir, rules_dir, work_dir, .{
        .checker_path = checker.path,
        .expected_sha256 = checker.sha256,
    });

    const sessions_z = try a.dupeZ(u8, sessions_root);
    defer a.free(sessions_z);
    try std.testing.expectEqual(@as(c_int, 0), pfs.chmod(sessions_z.ptr, 0o500));
    defer _ = pfs.chmod(sessions_z.ptr, 0o755);

    const target_file = try std.fmt.allocPrint(a, "{s}/headless-unjournaled.txt", .{work_dir});
    defer a.free(target_file);
    const write_sse = try writeToolUseSse(a, target_file);
    defer a.free(write_sse);

    const harness = @import("harness");
    var server = try harness.MockServer.startCassette(&.{ write_sse, RULE_FINAL_SSE }, 0);
    defer server.stop();
    const url = try server.urlOwned(a);
    defer a.free(url);
    const url_z = try a.dupeZ(u8, url);
    defer a.free(url_z);

    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var config = runner.startup.parseArgsForTest(
        &.{ "metacodes", "-p", "write a file", "--permission", "acceptEdits", "--base-url", url_z.ptr, "--model", "test-model" },
        arena,
        noHelpText,
    );
    try std.testing.expect(config.parse_error == null);
    config.state_root = state_root;
    config.sessions_root = sessions_root;

    const prev_cwd = try util_fs.getCwd(a);
    defer a.free(prev_cwd);
    const work_z = try a.dupeZ(u8, work_dir);
    defer a.free(work_z);
    const prev_z = try a.dupeZ(u8, prev_cwd);
    defer a.free(prev_z);
    try std.testing.expectEqual(@as(c_int, 0), pfs.chdir(work_z.ptr));
    defer _ = pfs.chdir(prev_z.ptr);

    var io_runtime = @import("platform").signal.threadedIo(a, .{});
    defer io_runtime.deinit();
    const app = try runner.app_module.App.init(arena, io_runtime.io(), config, "test-key");
    defer app.deinit();
    try std.testing.expect(app.sessionDir() == null);

    const code = blk: {
        const saved_stdout = std.c.dup(1);
        try std.testing.expect(saved_stdout >= 0);
        defer {
            _ = std.c.dup2(saved_stdout, 1);
            pfs.close(saved_stdout);
        }
        const devnull = pfs.open("/dev/null", .{ .ACCMODE = .WRONLY }, 0);
        try std.testing.expect(devnull >= 0);
        defer pfs.close(devnull);
        try std.testing.expect(std.c.dup2(devnull, 1) >= 0);
        break :blk try runner.repl_headless.run(app, arena, "write a file", null, false, null);
    };
    try std.testing.expectEqual(@as(u8, 1), code);
    try std.testing.expectEqual(@as(usize, 0), server.requestCount());
    try std.testing.expect(!try pathExists(a, target_file));
}
