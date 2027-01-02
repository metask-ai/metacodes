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

test "L2 session_migrate: a read-only target that still holds its .migration.lock falls back unless it can hold sessions" {
    if (is_windows) return error.SkipZigTest;
    if (std.c.geteuid() == 0) return error.SkipZigTest;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];

    const old_root = try std.fmt.allocPrint(a, "{s}/old-state", .{base});
    defer a.free(old_root);
    try util_fs.mkdirParents(old_root);
    const target = try std.fmt.allocPrint(a, "{s}/metask/sessions", .{base});
    defer a.free(target);
    try writeFile(a, target, session_migrate.MIGRATION_LOCK_NAME, "");
    const target_z = try a.dupeZ(u8, target);
    defer a.free(target_z);
    try std.testing.expectEqual(@as(c_int, 0), pfs.chmod(target_z.ptr, 0o500));
    {
        defer _ = pfs.chmod(target_z.ptr, 0o700);
        var outcome = try session_migrate.runStartupMigration(a, old_root, target);
        defer outcome.deinit(a);
        try std.testing.expect(outcome.used_fallback);
        try std.testing.expectEqualStrings(old_root, outcome.effective_sessions_root);
        try std.testing.expect(std.mem.indexOf(u8, outcome.warning.?, "is not writable; falling back") != null);
    }

    const projects = try std.fmt.allocPrint(a, "{s}/projects", .{target});
    defer a.free(projects);
    try util_fs.mkdirParents(projects);
    try std.testing.expectEqual(@as(c_int, 0), pfs.chmod(target_z.ptr, 0o500));
    defer _ = pfs.chmod(target_z.ptr, 0o700);
    var outcome = try session_migrate.runStartupMigration(a, old_root, target);
    defer outcome.deinit(a);
    try std.testing.expect(!outcome.used_fallback);
    try std.testing.expectEqualStrings(target, outcome.effective_sessions_root);
    const probe = try std.fmt.allocPrint(a, "{s}/.migration-probe", .{projects});
    defer a.free(probe);
    try std.testing.expect(!try pathExists(a, probe));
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

    try writeFile(a, new_root, "projects", "not a directory");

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

    const blocked = try std.fmt.allocPrintSentinel(a, "{s}/projects", .{new_root}, 0);
    defer a.free(blocked);
    try pfs.unlinkPath(blocked.ptr);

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

test "L2 session_migrate: resuming a session deleted after lookup fails without clearing the deletion marker or recreating its directory" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    const old_root = try std.fmt.allocPrint(a, "{s}/old-state", .{base});
    defer a.free(old_root);
    const new_root = try std.fmt.allocPrint(a, "{s}/new-sessions", .{base});
    defer a.free(new_root);

    const cwd = try util_fs.getCwd(a);
    defer a.free(cwd);
    const sid = transcript.genSessionId();
    const old_dir = try transcript.sessionDir(a, .{ .path = old_root }, cwd, sid);
    defer a.free(old_dir);
    const new_dir = try transcript.sessionDir(a, .{ .path = new_root }, cwd, sid);
    defer a.free(new_dir);

    const meta = "{\"format_version\":1,\"writer_product\":\"metacodes\",\"model\":\"test-model\",\"last_modified_ns\":10,\"message_count\":2,\"title_guess\":\"deleted\",\"compact_boundary\":0,\"compact_summary\":null}\n";
    const tr =
        "{\"role\":\"user\",\"delivered\":true,\"blocks\":[{\"type\":\"text\",\"text\":\"first\"}]}\n" ++
        "{\"role\":\"assistant\",\"delivered\":true,\"blocks\":[{\"type\":\"text\",\"text\":\"second\"}]}\n";
    try writeFile(a, old_dir, "meta.json", meta);
    try writeFile(a, old_dir, "transcript.jsonl", tr);
    try writeFile(a, new_dir, "meta.json", meta);
    try writeFile(a, new_dir, "transcript.jsonl", tr);

    var outcome = try transcript.deleteSessionEverywhere(a, .{ .path = new_root }, null, cwd, sid);
    outcome.deinit(a);
    try std.testing.expect(transcript.isSessionDeleted(new_root, sid.asSlice()));
    try std.testing.expect(!try pathExists(a, new_dir));

    util_state_root.resetForTest();
    defer util_state_root.resetForTest();
    try util_state_root.setLegacySessionsRoot(old_root);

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

        try std.testing.expectError(error.TranscriptNotFound, app.resumePersistedConversation());
        try std.testing.expect(transcript.isSessionDeleted(new_root, sid.asSlice()));
        try std.testing.expect(!try pathExists(a, new_dir));
    }

    var mig = try session_migrate.runStartupMigration(a, old_root, new_root);
    defer mig.deinit(a);
    try std.testing.expect(transcript.isSessionDeleted(new_root, sid.asSlice()));
    try std.testing.expect(!try pathExists(a, new_dir));
}

test "L2 session_migrate: clearing after --resume opens and persists a new session directory" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    const state_root = try std.fmt.allocPrint(a, "{s}/state", .{base});
    defer a.free(state_root);
    const sessions_root = try std.fmt.allocPrint(a, "{s}/sessions", .{base});
    defer a.free(sessions_root);

    const cwd = try util_fs.getCwd(a);
    defer a.free(cwd);
    const sid = transcript.genSessionId();
    const original_dir = try transcript.sessionDir(a, .{ .path = sessions_root }, cwd, sid);
    defer a.free(original_dir);

    const meta = "{\"format_version\":1,\"writer_product\":\"metacodes\",\"model\":\"test-model\",\"last_modified_ns\":10,\"message_count\":2,\"title_guess\":\"resumed\",\"compact_boundary\":0,\"compact_summary\":null}\n";
    const tr =
        "{\"role\":\"user\",\"delivered\":true,\"blocks\":[{\"type\":\"text\",\"text\":\"first\"}]}\n" ++
        "{\"role\":\"assistant\",\"delivered\":true,\"blocks\":[{\"type\":\"text\",\"text\":\"second\"}]}\n";
    try writeFile(a, original_dir, "meta.json", meta);
    try writeFile(a, original_dir, "transcript.jsonl", tr);

    util_state_root.resetForTest();
    defer util_state_root.resetForTest();

    var rotated_dir_owned: ?[]u8 = null;
    defer if (rotated_dir_owned) |d| a.free(d);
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
        config.state_root = state_root;
        config.sessions_root = sessions_root;
        config.session_id = sid.asSlice();
        config.resume_session = .{ .query = sid.asSlice() };
        const app = try runner.app_module.App.init(arena, std.testing.io, config, "test-key");
        defer app.deinit();

        const resumed = try app.resumePersistedConversation();
        try std.testing.expectEqual(@as(usize, 2), resumed.messages);

        app.clearConversation();
        try std.testing.expect(!std.mem.eql(u8, app.session_id.asSlice(), sid.asSlice()));
        try std.testing.expect(app.transcript_writer != null);
        try std.testing.expect(app.transcript_meta_error == null);
        const next_dir = app.sessionDir() orelse return error.TestUnexpectedResult;
        rotated_dir_owned = try a.dupe(u8, next_dir);

        try app.conversation.appendText(.user, "after clear");
        app.persistTranscript();
    }

    const rotated_tr = try readFile(a, rotated_dir_owned.?, "transcript.jsonl");
    defer a.free(rotated_tr);
    try std.testing.expect(std.mem.indexOf(u8, rotated_tr, "after clear") != null);

    const original_tr = try readFile(a, original_dir, "transcript.jsonl");
    defer a.free(original_tr);
    try std.testing.expectEqualStrings(tr, original_tr);
}

test "L2 session_migrate: resuming a legacy session concurrently deleted while staying in place fails with TranscriptNotFound" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    const old_root = try std.fmt.allocPrint(a, "{s}/old-state", .{base});
    defer a.free(old_root);
    const new_root = try std.fmt.allocPrint(a, "{s}/new-sessions", .{base});
    defer a.free(new_root);

    const cwd = try util_fs.getCwd(a);
    defer a.free(cwd);
    const sid = transcript.genSessionId();
    const old_dir = try transcript.sessionDir(a, .{ .path = old_root }, cwd, sid);
    defer a.free(old_dir);

    const meta = "{\"format_version\":1,\"writer_product\":\"metacodes\",\"model\":\"test-model\",\"last_modified_ns\":10,\"message_count\":2,\"title_guess\":\"race-del\",\"compact_boundary\":0,\"compact_summary\":null}\n";
    const tr =
        "{\"role\":\"user\",\"delivered\":true,\"blocks\":[{\"type\":\"text\",\"text\":\"first\"}]}\n" ++
        "{\"role\":\"assistant\",\"delivered\":true,\"blocks\":[{\"type\":\"text\",\"text\":\"second\"}]}\n";
    try writeFile(a, old_dir, "meta.json", meta);
    try writeFile(a, old_dir, "transcript.jsonl", tr);
    try writeFile(a, new_root, "projects", "not a directory");

    const Race = struct {
        var sessions_root: []const u8 = "";
        var sid_text: []const u8 = "";
        fn markDeleted() void {
            const markers = std.fmt.allocPrint(std.heap.c_allocator, "{s}/{s}", .{ sessions_root, transcript.DELETED_MARKERS_DIR }) catch unreachable;
            defer std.heap.c_allocator.free(markers);
            writeFile(std.heap.c_allocator, markers, sid_text, "") catch unreachable;
        }
    };
    Race.sessions_root = new_root;
    Race.sid_text = sid.asSlice();
    session_migrate.resume_testing.once_it_stays = &Race.markDeleted;
    defer session_migrate.resume_testing.once_it_stays = null;

    util_state_root.resetForTest();
    defer util_state_root.resetForTest();
    try util_state_root.setLegacySessionsRoot(old_root);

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

    try std.testing.expectError(error.TranscriptNotFound, app.resumePersistedConversation());
    try std.testing.expect(app.transcript_writer == null);
    try std.testing.expect(transcript.isSessionDeleted(new_root, sid.asSlice()));
    try std.testing.expect(try session_lock.probe(old_dir) == .free);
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

    const projects = try std.fmt.allocPrint(a, "{s}/projects", .{new_root});
    defer a.free(projects);
    try std.Io.Dir.cwd().deleteTree(std.testing.io, projects);
    try writeFile(a, new_root, "projects", "not a directory");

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

const OtherMover = struct {
    var fd: pfs.Fd = pfs.invalid_fd;
    var retries: usize = 0;
    var root: []const u8 = "";
    var source: []const u8 = "";
    var target: []const u8 = "";

    fn starts(sessions_root: []const u8, limit_ms: i64) !void {
        const a = std.testing.allocator;
        const path = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ sessions_root, session_migrate.MIGRATION_LOCK_NAME }, 0);
        defer a.free(path);
        fd = pfs.open(path.ptr, .{ .ACCMODE = .RDWR, .CREAT = true }, @as(std.c.mode_t, 0o600));
        try std.testing.expect(fd >= 0);
        try pfs.tryLockExclusive(fd);
        retries = 0;
        session_migrate.resume_testing.limit_ms = limit_ms;
    }

    fn ends() void {
        if (fd != pfs.invalid_fd) pfs.close(fd);
        fd = pfs.invalid_fd;
        session_migrate.resume_testing.limit_ms = null;
        session_migrate.resume_testing.before_retry = null;
        session_migrate.resume_testing.once_it_stays = null;
    }

    fn letsGoAtTheThirdRetry() void {
        retries += 1;
        if (retries != 3) return;
        pfs.close(fd);
        fd = pfs.invalid_fd;
    }

    fn movesItAtTheThirdRetry() void {
        retries += 1;
        if (retries == 3) movesIt();
    }

    fn movesItOnceTheTargetCanBeWritten() void {
        var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
        const blocked = std.fmt.bufPrintZ(&path_buf, "{s}/projects", .{root}) catch unreachable;
        pfs.unlinkPath(blocked.ptr) catch return;
        movesIt();
    }

    fn movesIt() void {
        const a = std.testing.allocator;
        for ([_][]const u8{ "meta.json", "transcript.jsonl" }) |name| {
            const bytes = readFile(a, source, name) catch unreachable;
            defer a.free(bytes);
            writeFile(a, target, name, bytes) catch unreachable;
        }
    }
};

const SessionLeftBehind = struct {
    tmp: std.testing.TmpDir,
    arena_state: std.heap.ArenaAllocator,
    base: []const u8,
    old_root: []const u8,
    new_root: []const u8,
    cwd: []const u8,
    sid: SessionId,
    old_dir: []const u8,
    new_dir: []const u8,

    const meta = "{\"format_version\":1,\"writer_product\":\"metacodes\",\"model\":\"test-model\",\"last_modified_ns\":10,\"message_count\":1,\"title_guess\":\"left behind\",\"compact_boundary\":0,\"compact_summary\":null}\n";
    const saved = "{\"role\":\"user\",\"delivered\":true,\"blocks\":[{\"type\":\"text\",\"text\":\"left behind turn\"}]}\n";

    fn init(self: *SessionLeftBehind) !void {
        self.tmp = std.testing.tmpDir(.{});
        self.arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        const arena = self.arena_state.allocator();
        var root_buf: [std.fs.max_path_bytes]u8 = undefined;
        self.base = try arena.dupe(u8, root_buf[0..try self.tmp.dir.realPath(std.testing.io, &root_buf)]);
        self.old_root = try std.fmt.allocPrint(arena, "{s}/old-state", .{self.base});
        self.new_root = try std.fmt.allocPrint(arena, "{s}/new-sessions", .{self.base});
        try util_fs.mkdirParents(self.old_root);
        try util_fs.mkdirParents(self.new_root);
        self.cwd = try util_fs.getCwd(arena);
        self.sid = transcript.genSessionId();
        self.old_dir = try transcript.sessionDir(arena, .{ .path = self.old_root }, self.cwd, self.sid);
        self.new_dir = try transcript.sessionDir(arena, .{ .path = self.new_root }, self.cwd, self.sid);
        try writeFile(arena, self.old_dir, "meta.json", meta);
        try writeFile(arena, self.old_dir, "transcript.jsonl", saved);
        util_state_root.resetForTest();
        try util_state_root.setLegacySessionsRoot(self.old_root);
    }

    fn deinit(self: *SessionLeftBehind) void {
        OtherMover.ends();
        util_state_root.resetForTest();
        self.arena_state.deinit();
        self.tmp.cleanup();
    }

    fn move(self: *SessionLeftBehind, wait: session_migrate.ResumeWait) !session_migrate.ResumePlace {
        const arena = self.arena_state.allocator();
        const hash = try transcript.sessionCwdHash(arena, self.cwd);
        return session_migrate.moveForResume(arena, self.old_dir, self.new_root, hash[0..], self.sid, wait);
    }

    fn openApp(self: *SessionLeftBehind) !*runner.app_module.App {
        const arena = self.arena_state.allocator();
        var config = runner.startup.parseArgsForTest(&.{
            "metacodes",
            "--base-url",
            "http://127.0.0.1:9/v1/messages",
            "--model",
            "test-model",
            "--no-lsp",
        }, arena, noHelpFn);
        config.state_root = self.old_root;
        config.sessions_root = self.new_root;
        config.session_id = self.sid.asSlice();
        config.resume_session = .{ .query = self.sid.asSlice() };
        return runner.app_module.App.init(arena, std.testing.io, config, "test-key");
    }

    fn hostConfig(self: *SessionLeftBehind) core.agent_session.SessionConfig {
        return .{
            .provider_kind = .anthropic,
            .api_key = "test-key",
            .model = "test-model",
            .base_url = "http://127.0.0.1:9/v1/messages",
            .workspace = .{ .root = self.cwd, .home = self.base, .state_root = self.old_root },
            .sessions_root = self.new_root,
            .allowed_tools = &.{},
        };
    }

    fn expectOldUntouched(self: *SessionLeftBehind) !void {
        const arena = self.arena_state.allocator();
        try expectEntries(arena, self.old_dir, &.{ "meta.json", "transcript.jsonl" });
        try expectFileBytes(arena, self.old_dir, "meta.json", meta);
        try expectFileBytes(arena, self.old_dir, "transcript.jsonl", saved);
    }
};

test "L2 session_migrate: resuming waits for the process that moves the saved sessions, and uses the shared copy as soon as there is one" {
    for ([_]*const fn () void{ OtherMover.letsGoAtTheThirdRetry, OtherMover.movesItAtTheThirdRetry }) |hook| {
        var left: SessionLeftBehind = undefined;
        try left.init();
        defer left.deinit();
        const arena = left.arena_state.allocator();
        OtherMover.source = left.old_dir;
        OtherMover.target = left.new_dir;
        try OtherMover.starts(left.new_root, 60_000);
        session_migrate.resume_testing.before_retry = hook;
        try std.testing.expectEqual(session_migrate.ResumePlace.shared, try left.move(.{}));
        try std.testing.expectEqual(@as(usize, 3), OtherMover.retries);
        try expectFileBytes(arena, left.new_dir, "transcript.jsonl", SessionLeftBehind.saved);
        try left.expectOldUntouched();
    }
}

test "L2 session_migrate: a wait for another process says so once, after a second, and ends when the time is up" {
    const Told = struct {
        var times: usize = 0;
        fn tell() void {
            times += 1;
        }
    };
    var left: SessionLeftBehind = undefined;
    try left.init();
    defer left.deinit();
    for ([_]struct { limit_ms: i64, told: usize }{ .{ .limit_ms = 300, .told = 0 }, .{ .limit_ms = 1_500, .told = 1 } }) |case| {
        Told.times = 0;
        try OtherMover.starts(left.new_root, case.limit_ms);
        defer OtherMover.ends();
        try std.testing.expectError(error.MigrationLockBusy, left.move(.{ .waiting = &Told.tell }));
        try std.testing.expectEqual(case.told, Told.times);
        try std.testing.expect(!try pathExists(std.testing.allocator, left.new_dir));
        try left.expectOldUntouched();
    }
    const wait: session_migrate.ResumeWait = .{};
    try std.testing.expectEqual(@as(i64, 10_000), wait.limit_ms);
    try std.testing.expectEqual(@as(i64, 2_000), session_migrate.ResumeWait.HOST_LIMIT_MS);
}

test "L2 session_migrate: an App resumes on the shared copy once the other move is over, and writes neither copy while it goes on" {
    for ([_]bool{ false, true }) |over| {
        var left: SessionLeftBehind = undefined;
        try left.init();
        defer left.deinit();
        const arena = left.arena_state.allocator();
        try OtherMover.starts(left.new_root, if (over) 60_000 else 300);
        if (over) session_migrate.resume_testing.before_retry = &OtherMover.letsGoAtTheThirdRetry;
        const app = try left.openApp();
        defer app.deinit();
        if (over) {
            const resumed = try app.resumePersistedConversation();
            try std.testing.expectEqual(@as(usize, 1), resumed.messages);
            try std.testing.expectEqualStrings(left.new_dir, app.sessionDir().?);
            try app.conversation.appendText(.user, "written after the move");
            app.persistTranscript();
            const written = try readFile(arena, left.new_dir, "transcript.jsonl");
            try std.testing.expect(std.mem.indexOf(u8, written, "written after the move") != null);
        } else {
            try std.testing.expectError(error.MigrationLockBusy, app.resumePersistedConversation());
            try app.conversation.appendText(.user, "must not be written");
            app.persistTranscript();
            try std.testing.expect(!try pathExists(std.testing.allocator, left.new_dir));
        }
        try left.expectOldUntouched();
    }
}

test "L2 session_migrate: a SessionHost resumes on the shared copy once the other move is over, and refuses while it goes on" {
    const a = std.testing.allocator;
    for ([_]bool{ false, true }) |over| {
        var left: SessionLeftBehind = undefined;
        try left.init();
        defer left.deinit();
        const runtime = try core.agent_session.AgentRuntime.create(a, .{ .builtin_tools = &.{} });
        defer runtime.destroy() catch unreachable;
        var host = SessionHost.init(a, runtime, .{});
        defer host.deinit();
        try OtherMover.starts(left.new_root, if (over) 60_000 else 300);
        if (over) session_migrate.resume_testing.before_retry = &OtherMover.letsGoAtTheThirdRetry;
        const opened = host.open(.{ .id = left.sid, .mode = .@"resume", .config = left.hostConfig() });
        if (over) {
            const hosted = try opened;
            defer {
                host.close(left.sid) catch {};
                host.release(hosted);
            }
            try std.testing.expectEqual(@as(usize, 1), hosted.messages);
            try std.testing.expectEqualStrings(left.new_dir, hosted.writer.?.dir);
        } else {
            try std.testing.expectError(error.MigrationLockBusy, opened);
            try std.testing.expect(!try pathExists(a, left.new_dir));
        }
        try left.expectOldUntouched();
    }
}

test "L2 session_migrate: a resume that was about to stay in the old directory leaves it when a shared copy appears before it holds the lock" {
    const a = std.testing.allocator;
    for ([_]enum { app, session_host }{ .app, .session_host }) |entry| {
        errdefer std.debug.print("{s}\n", .{@tagName(entry)});
        var left: SessionLeftBehind = undefined;
        try left.init();
        defer left.deinit();
        const arena = left.arena_state.allocator();
        OtherMover.root = left.new_root;
        OtherMover.source = left.old_dir;
        OtherMover.target = left.new_dir;
        try writeFile(arena, left.new_root, "projects", "not a directory");
        session_migrate.resume_testing.once_it_stays = &OtherMover.movesItOnceTheTargetCanBeWritten;
        switch (entry) {
            .app => {
                const app = try left.openApp();
                defer app.deinit();
                const resumed = try app.resumePersistedConversation();
                try std.testing.expectEqual(@as(usize, 1), resumed.messages);
                try std.testing.expectEqualStrings(left.new_dir, app.sessionDir().?);
            },
            .session_host => {
                const runtime = try core.agent_session.AgentRuntime.create(a, .{ .builtin_tools = &.{} });
                defer runtime.destroy() catch unreachable;
                var host = SessionHost.init(a, runtime, .{});
                defer host.deinit();
                const request: core.session_host.OpenSpec = .{ .id = left.sid, .mode = .@"resume", .config = left.hostConfig() };
                try std.testing.expectError(error.MigrationLockBusy, host.open(request));
                const hosted = try host.open(request);
                defer {
                    host.close(left.sid) catch {};
                    host.release(hosted);
                }
                try std.testing.expectEqualStrings(left.new_dir, hosted.writer.?.dir);
            },
        }
        try expectFileBytes(arena, left.old_dir, "transcript.jsonl", SessionLeftBehind.saved);
        try std.testing.expect(try session_lock.probe(left.old_dir) == .free);
    }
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
    try std.testing.expectEqual(@as(usize, 1), report.cleaned_stale_staging);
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

test "L2 session_migrate: cleanStaleStagingDirs preserves a newly created empty session dir while removing .migrating-* leftovers" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];

    const old_root = try std.fmt.allocPrint(a, "{s}/old-state", .{base});
    defer a.free(old_root);
    const new_root = try std.fmt.allocPrint(a, "{s}/new-sessions", .{base});
    defer a.free(new_root);

    const cwd_hash = transcript.hashCwd("/work/fresh-empty-race");
    const fresh_sid = transcript.genSessionId();
    const other_sid = transcript.genSessionId();

    const dst_proj = try std.fmt.allocPrint(a, "{s}/projects/{s}", .{ new_root, cwd_hash[0..] });
    defer a.free(dst_proj);
    const fresh_dir = try transcript.sessionDirForHash(a, .{ .path = new_root }, cwd_hash[0..], fresh_sid);
    defer a.free(fresh_dir);
    try util_fs.mkdirParents(fresh_dir);

    const stale_staging = try std.fmt.allocPrint(a, "{s}/.migrating-{s}-99999-1", .{ dst_proj, other_sid.asSlice() });
    defer a.free(stale_staging);
    try writeFile(a, stale_staging, "meta.json", "stale");

    var report = try session_migrate.migrate(a, old_root, new_root, .{});
    defer report.deinit(a);
    try std.testing.expect(!try pathExists(a, stale_staging));
    try std.testing.expect(try pathExists(a, fresh_dir));
    try std.testing.expectEqual(@as(usize, 1), report.cleaned_stale_staging);

    var held = try session_lock.SessionLock.acquire(fresh_dir);
    defer held.release();
    const meta_path = try std.fmt.allocPrintSentinel(a, "{s}/meta.json", .{fresh_dir}, 0);
    defer a.free(meta_path);
    const fd = pfs.open(meta_path.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o600));
    try std.testing.expect(fd >= 0);
    defer pfs.close(fd);
    const meta_bytes = "{\"format_version\":1,\"writer_product\":\"metacodes\",\"model\":\"m\",\"last_modified_ns\":1,\"message_count\":0,\"title_guess\":\"\",\"compact_boundary\":0,\"compact_summary\":null}\n";
    try std.testing.expect(pfs.writeAll(fd, meta_bytes));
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

const STAND_IN_KERNEL_TIMEOUT_MS: u64 = 30_000;

const StandInKernelTimeoutEnv = struct {
    const name = "METACODES_LEAN_KERNEL_TIMEOUT_MS";
    saved: ?[:0]u8,

    fn set() !StandInKernelTimeoutEnv {
        const ppaths = @import("platform").paths;
        const saved = try ppaths.envOwnedZ(std.testing.allocator, name);
        errdefer if (saved) |value| std.testing.allocator.free(value);
        try ppaths.setEnvUtf8(name, std.fmt.comptimePrint("{d}", .{STAND_IN_KERNEL_TIMEOUT_MS}));
        return .{ .saved = saved };
    }

    fn restore(self: StandInKernelTimeoutEnv) void {
        @import("platform").paths.setEnvUtf8(name, self.saved) catch {};
        if (self.saved) |value| std.testing.allocator.free(value);
    }
};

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
    const kernel_timeout = try StandInKernelTimeoutEnv.set();
    defer kernel_timeout.restore();

    const hash = try transcript.sessionCwdHash(a, work_dir);
    const rules_dir = try std.fmt.allocPrint(a, "{s}/projects/{s}/project-rules", .{ state_root, hash[0..] });
    defer a.free(rules_dir);
    try promoteWriteDenyBundle(a, evidence_dir, rules_dir, work_dir, .{
        .checker_path = checker.path,
        .expected_sha256 = checker.sha256,
        .timeout_ms = STAND_IN_KERNEL_TIMEOUT_MS,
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
        if (try hosted.journal.waitSinceFrom(a, cursor, STAND_IN_KERNEL_TIMEOUT_MS + 5_000, &start)) |lines| {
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
    const kernel_timeout = try StandInKernelTimeoutEnv.set();
    defer kernel_timeout.restore();
    defer ppaths.unsetEnv("METACODES_NO_PROBE");
    defer ppaths.unsetEnv("METACODES_KG_AUTOSTART");

    const hash = try transcript.sessionCwdHash(a, work_dir);
    const rules_dir = try std.fmt.allocPrint(a, "{s}/projects/{s}/project-rules", .{ state_root, hash[0..] });
    defer a.free(rules_dir);
    try promoteWriteDenyBundle(a, evidence_dir, rules_dir, work_dir, .{
        .checker_path = checker.path,
        .expected_sha256 = checker.sha256,
        .timeout_ms = STAND_IN_KERNEL_TIMEOUT_MS,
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
            .timeout_ms = STAND_IN_KERNEL_TIMEOUT_MS,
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
    const kernel_timeout = try StandInKernelTimeoutEnv.set();
    defer kernel_timeout.restore();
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
    const kernel_timeout = try StandInKernelTimeoutEnv.set();
    defer kernel_timeout.restore();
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
    const kernel_timeout = try StandInKernelTimeoutEnv.set();
    defer kernel_timeout.restore();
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
    const kernel_timeout = try StandInKernelTimeoutEnv.set();
    defer kernel_timeout.restore();
    defer ppaths.unsetEnv("METACODES_NO_PROBE");
    defer ppaths.unsetEnv("METACODES_KG_AUTOSTART");

    const hash = try transcript.sessionCwdHash(a, work_dir);
    const rules_dir = try std.fmt.allocPrint(a, "{s}/projects/{s}/project-rules", .{ state_root, hash[0..] });
    defer a.free(rules_dir);
    try promoteWriteDenyBundle(a, evidence_dir, rules_dir, work_dir, .{
        .checker_path = checker.path,
        .expected_sha256 = checker.sha256,
        .timeout_ms = STAND_IN_KERNEL_TIMEOUT_MS,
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

const pr3b_meta = "{\"format_version\":1,\"writer_product\":\"metacodes\",\"model\":\"test-model\",\"last_modified_ns\":10,\"message_count\":2,\"title_guess\":\"legacy history\",\"compact_boundary\":0,\"compact_summary\":null}\n";
const pr3b_meta4 = "{\"format_version\":1,\"writer_product\":\"metacodes\",\"model\":\"test-model\",\"last_modified_ns\":20,\"message_count\":4,\"title_guess\":\"legacy history\",\"compact_boundary\":0,\"compact_summary\":null}\n";
const pr3b_tr =
    "{\"role\":\"user\",\"delivered\":true,\"blocks\":[{\"type\":\"text\",\"text\":\"first turn\"}]}\n" ++
    "{\"role\":\"assistant\",\"delivered\":true,\"blocks\":[{\"type\":\"text\",\"text\":\"second turn\"}]}\n";
const pr3b_tr_legacy_more = pr3b_tr ++
    "{\"role\":\"user\",\"delivered\":true,\"blocks\":[{\"type\":\"text\",\"text\":\"continued in the older version\"}]}\n" ++
    "{\"role\":\"assistant\",\"delivered\":true,\"blocks\":[{\"type\":\"text\",\"text\":\"older version reply\"}]}\n";
const pr3b_tr_shared_more = pr3b_tr ++
    "{\"role\":\"user\",\"delivered\":true,\"blocks\":[{\"type\":\"text\",\"text\":\"continued in the shared copy\"}]}\n";

const Pr3bRoots = struct {
    base: []const u8,
    old_root: []u8,
    new_root: []u8,
    work: []u8,

    fn init(a: std.mem.Allocator, base: []const u8) !Pr3bRoots {
        const old_root = try std.fmt.allocPrint(a, "{s}/old-state", .{base});
        errdefer a.free(old_root);
        const new_root = try std.fmt.allocPrint(a, "{s}/new-sessions", .{base});
        errdefer a.free(new_root);
        const work = try std.fmt.allocPrint(a, "{s}/repo", .{base});
        errdefer a.free(work);
        try util_fs.mkdirParents(old_root);
        try util_fs.mkdirParents(work);
        return .{ .base = base, .old_root = old_root, .new_root = new_root, .work = work };
    }

    fn deinit(self: *Pr3bRoots, a: std.mem.Allocator) void {
        a.free(self.old_root);
        a.free(self.new_root);
        a.free(self.work);
    }

    fn oldDir(self: *const Pr3bRoots, a: std.mem.Allocator, sid: SessionId) ![]u8 {
        return transcript.sessionDir(a, .{ .path = self.old_root }, self.work, sid);
    }

    fn newDir(self: *const Pr3bRoots, a: std.mem.Allocator, sid: SessionId) ![]u8 {
        return transcript.sessionDir(a, .{ .path = self.new_root }, self.work, sid);
    }
};

fn sortedEntryNames(a: std.mem.Allocator, dir: []const u8) ![][]u8 {
    const z = try a.dupeZ(u8, dir);
    defer a.free(z);
    var names: std.ArrayList([]u8) = .empty;
    errdefer {
        for (names.items) |n| a.free(n);
        names.deinit(a);
    }
    var it = @import("platform").dir.open(z.ptr) orelse return names.toOwnedSlice(a);
    defer @import("platform").dir.close(&it);
    while (@import("platform").dir.next(&it)) |ent| {
        if (std.mem.eql(u8, ent.name, ".") or std.mem.eql(u8, ent.name, "..")) continue;
        try names.append(a, try a.dupe(u8, ent.name));
    }
    const out = try names.toOwnedSlice(a);
    std.sort.heap([]u8, out, {}, struct {
        fn lt(_: void, x: []u8, y: []u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.lt);
    return out;
}

fn expectEntries(a: std.mem.Allocator, dir: []const u8, expected: []const []const u8) !void {
    const names = try sortedEntryNames(a, dir);
    defer {
        for (names) |n| a.free(n);
        a.free(names);
    }
    if (names.len != expected.len) {
        std.debug.print("entries of {s}:", .{dir});
        for (names) |n| std.debug.print(" {s}", .{n});
        std.debug.print("\n", .{});
    }
    try std.testing.expectEqual(expected.len, names.len);
    for (expected, names) |want, got| try std.testing.expectEqualStrings(want, got);
}

fn expectFileBytes(a: std.mem.Allocator, dir: []const u8, name: []const u8, expected: []const u8) !void {
    const got = try readFile(a, dir, name);
    defer a.free(got);
    try std.testing.expectEqualStrings(expected, got);
}

fn writeLegacyBlob(a: std.mem.Allocator, old_root: []const u8, sid: SessionId, data: []const u8) ![]u8 {
    const hex = sha256Hex(data);
    const dir = try std.fmt.allocPrint(a, "{s}/agentcore/sessions/{s}/tool-results/sha256", .{ old_root, sid.asSlice() });
    defer a.free(dir);
    const name = try std.fmt.allocPrint(a, "{s}.blob", .{hex[0..]});
    errdefer a.free(name);
    try writeFile(a, dir, name, data);
    return name;
}

fn pr3bTmpBase(tmp: *std.testing.TmpDir, buf: *[std.fs.max_path_bytes]u8) ![]const u8 {
    return buf[0..try tmp.dir.realPath(std.testing.io, buf)];
}

test "PR-3b B2 L2 session_migrate: legacy blobs of a session skipped as locked create no payload-less target dir, and the next startup moves the session with its blobs" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    var roots = try Pr3bRoots.init(a, try pr3bTmpBase(&tmp, &root_buf));
    defer roots.deinit(a);

    const sid = transcript.genSessionId();
    const old_dir = try roots.oldDir(a, sid);
    defer a.free(old_dir);
    const new_dir = try roots.newDir(a, sid);
    defer a.free(new_dir);
    try writeFile(a, old_dir, "meta.json", pr3b_meta);
    try writeFile(a, old_dir, "transcript.jsonl", pr3b_tr);
    const blob_data = "legacy rev<=33 tool result";
    const blob_name = try writeLegacyBlob(a, roots.old_root, sid, blob_data);
    defer a.free(blob_name);

    var held = try session_lock.SessionLock.acquire(old_dir);
    var r1 = try session_migrate.migrate(a, roots.old_root, roots.new_root, .{});
    defer r1.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), r1.skipped_locked.len);
    try std.testing.expect(!try pathExists(a, new_dir));
    held.release();

    var r2 = try session_migrate.migrate(a, roots.old_root, roots.new_root, .{});
    defer r2.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), r2.migrated.len);
    try std.testing.expectEqualStrings(sid.asSlice(), r2.migrated[0].session_id);
    try std.testing.expectEqual(@as(usize, 0), r2.skipped_existing);
    try expectEntries(a, new_dir, &.{ "meta.json", "tool-results", "transcript.jsonl" });
    try expectFileBytes(a, new_dir, "meta.json", pr3b_meta);
    try expectFileBytes(a, new_dir, "transcript.jsonl", pr3b_tr);
    const new_blobs = try std.fmt.allocPrint(a, "{s}/tool-results/sha256", .{new_dir});
    defer a.free(new_blobs);
    try expectEntries(a, new_blobs, &.{blob_name});
    try expectFileBytes(a, new_blobs, blob_name, blob_data);
    try expectFileBytes(a, old_dir, "transcript.jsonl", pr3b_tr);
}

test "PR-3b B2 L2 session_migrate: a payload-less target dir left by an earlier build heals at the next startup and on resume, keeping its blobs" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = try pr3bTmpBase(&tmp, &root_buf);
    const old_root = try std.fmt.allocPrint(a, "{s}/old-state", .{base});
    defer a.free(old_root);
    const new_root = try std.fmt.allocPrint(a, "{s}/new-sessions", .{base});
    defer a.free(new_root);
    try util_fs.mkdirParents(old_root);
    const cwd = try util_fs.getCwd(a);
    defer a.free(cwd);

    const blob_data = "blob the earlier build copied";
    const blob_hex = sha256Hex(blob_data);
    const blob_name = try std.fmt.allocPrint(a, "{s}.blob", .{blob_hex[0..]});
    defer a.free(blob_name);

    const sid_batch = transcript.genSessionId();
    const sid_resume = transcript.genSessionId();
    for ([_]SessionId{ sid_batch, sid_resume }) |sid| {
        const old_dir = try transcript.sessionDir(a, .{ .path = old_root }, cwd, sid);
        defer a.free(old_dir);
        try writeFile(a, old_dir, "meta.json", pr3b_meta);
        try writeFile(a, old_dir, "transcript.jsonl", pr3b_tr);
        const new_dir = try transcript.sessionDir(a, .{ .path = new_root }, cwd, sid);
        defer a.free(new_dir);
        const broken_blobs = try std.fmt.allocPrint(a, "{s}/tool-results/sha256", .{new_dir});
        defer a.free(broken_blobs);
        try writeFile(a, broken_blobs, blob_name, blob_data);
        try writeFile(a, new_dir, "session.lock", "");
    }

    const new_batch = try transcript.sessionDir(a, .{ .path = new_root }, cwd, sid_batch);
    defer a.free(new_batch);
    {
        const old_resume = try transcript.sessionDir(a, .{ .path = old_root }, cwd, sid_resume);
        defer a.free(old_resume);
        var keep_resume_aside = try session_lock.SessionLock.acquire(old_resume);
        defer keep_resume_aside.release();
        var report = try session_migrate.migrate(a, old_root, new_root, .{});
        defer report.deinit(a);
        try std.testing.expectEqual(@as(usize, 1), report.migrated.len);
        try std.testing.expectEqualStrings(sid_batch.asSlice(), report.migrated[0].session_id);
        try std.testing.expectEqual(@as(usize, 0), report.skipped_existing);
    }
    try expectEntries(a, new_batch, &.{ "meta.json", "tool-results", "transcript.jsonl" });
    try expectFileBytes(a, new_batch, "transcript.jsonl", pr3b_tr);
    const batch_blobs = try std.fmt.allocPrint(a, "{s}/tool-results/sha256", .{new_batch});
    defer a.free(batch_blobs);
    try expectFileBytes(a, batch_blobs, blob_name, blob_data);
    const project_dir = std.fs.path.dirname(new_batch).?;
    const project_entries = try sortedEntryNames(a, project_dir);
    defer {
        for (project_entries) |n| a.free(n);
        a.free(project_entries);
    }
    for (project_entries) |n| try std.testing.expect(!std.mem.startsWith(u8, n, session_migrate.STAGING_PREFIX));

    const new_resume = try transcript.sessionDir(a, .{ .path = new_root }, cwd, sid_resume);
    defer a.free(new_resume);
    util_state_root.resetForTest();
    defer util_state_root.resetForTest();
    try util_state_root.setLegacySessionsRoot(old_root);
    {
        var arena_state = std.heap.ArenaAllocator.init(a);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var config = runner.startup.parseArgsForTest(&.{ "metacodes", "--base-url", "http://127.0.0.1:9/v1/messages", "--model", "test-model", "--no-lsp" }, arena, noHelpFn);
        config.state_root = old_root;
        config.sessions_root = new_root;
        config.session_id = sid_resume.asSlice();
        config.resume_session = .{ .query = sid_resume.asSlice() };
        const app = try runner.app_module.App.init(arena, std.testing.io, config, "test-key");
        defer app.deinit();
        try std.testing.expectEqualStrings(new_resume, app.sessionDir().?);
        const resumed = try app.resumePersistedConversation();
        try std.testing.expectEqual(@as(usize, 2), resumed.messages);
    }
    try expectFileBytes(a, new_resume, "transcript.jsonl", pr3b_tr);
    const resume_blobs = try std.fmt.allocPrint(a, "{s}/tool-results/sha256", .{new_resume});
    defer a.free(resume_blobs);
    try expectFileBytes(a, resume_blobs, blob_name, blob_data);
}

test "PR-3b B4 L2 session_migrate: turns an older version appended to the legacy copy after migration refresh the untouched shared copy, with its new blobs" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    var roots = try Pr3bRoots.init(a, try pr3bTmpBase(&tmp, &root_buf));
    defer roots.deinit(a);

    const sid = transcript.genSessionId();
    const old_dir = try roots.oldDir(a, sid);
    defer a.free(old_dir);
    const new_dir = try roots.newDir(a, sid);
    defer a.free(new_dir);
    try writeFile(a, old_dir, "meta.json", pr3b_meta);
    try writeFile(a, old_dir, "transcript.jsonl", pr3b_tr);

    var first = try session_migrate.runStartupMigration(a, roots.old_root, roots.new_root);
    first.deinit(a);
    try expectFileBytes(a, new_dir, "transcript.jsonl", pr3b_tr);

    try writeFile(a, old_dir, "transcript.jsonl", pr3b_tr_legacy_more);
    try writeFile(a, old_dir, "meta.json", pr3b_meta4);
    try writeFile(a, old_dir, "spans.jsonl", "{\"span\":1}\n");
    const blob_data = "tool result the older version wrote";
    const blob_hex = sha256Hex(blob_data);
    const blob_name = try std.fmt.allocPrint(a, "{s}.blob", .{blob_hex[0..]});
    defer a.free(blob_name);
    const old_blobs = try std.fmt.allocPrint(a, "{s}/tool-results/sha256", .{old_dir});
    defer a.free(old_blobs);
    try writeFile(a, old_blobs, blob_name, blob_data);

    var second = try session_migrate.runStartupMigration(a, roots.old_root, roots.new_root);
    second.deinit(a);

    try expectFileBytes(a, new_dir, "transcript.jsonl", pr3b_tr_legacy_more);
    try expectFileBytes(a, new_dir, "meta.json", pr3b_meta4);
    try expectFileBytes(a, new_dir, "spans.jsonl", "{\"span\":1}\n");
    try expectEntries(a, new_dir, &.{ "meta.json", "session.lock", "spans.jsonl", "tool-results", "transcript.jsonl" });
    const new_blobs = try std.fmt.allocPrint(a, "{s}/tool-results/sha256", .{new_dir});
    defer a.free(new_blobs);
    try expectEntries(a, new_blobs, &.{blob_name});
    try expectFileBytes(a, new_blobs, blob_name, blob_data);
    try expectFileBytes(a, old_dir, "transcript.jsonl", pr3b_tr_legacy_more);
    try expectFileBytes(a, old_dir, "meta.json", pr3b_meta4);
}

test "PR-3b B4 L2 session_migrate: copies that both moved on leave both files untouched and give one notice naming the legacy copy, once" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    var roots = try Pr3bRoots.init(a, try pr3bTmpBase(&tmp, &root_buf));
    defer roots.deinit(a);

    const sid = transcript.genSessionId();
    const old_dir = try roots.oldDir(a, sid);
    defer a.free(old_dir);
    const new_dir = try roots.newDir(a, sid);
    defer a.free(new_dir);
    try writeFile(a, old_dir, "meta.json", pr3b_meta);
    try writeFile(a, old_dir, "transcript.jsonl", pr3b_tr);
    var first = try session_migrate.runStartupMigration(a, roots.old_root, roots.new_root);
    first.deinit(a);

    try writeFile(a, new_dir, "transcript.jsonl", pr3b_tr_shared_more);
    try writeFile(a, old_dir, "transcript.jsonl", pr3b_tr_legacy_more);
    try writeFile(a, old_dir, "meta.json", pr3b_meta4);

    var second = try session_migrate.runStartupMigration(a, roots.old_root, roots.new_root);
    defer second.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), second.report.diverged.len);
    try std.testing.expectEqualStrings(sid.asSlice(), second.report.diverged[0].session_id);
    try std.testing.expectEqualStrings(old_dir, second.report.diverged[0].legacy_path);
    try std.testing.expectEqual(@as(usize, 0), second.report.refreshed.len);
    const notice = second.notice orelse return error.TestExpectedNotice;
    try std.testing.expect(std.mem.indexOf(u8, notice, old_dir) != null);
    try std.testing.expect(std.mem.indexOf(u8, notice, "continued by an older metacodes") != null);
    try std.testing.expect(std.mem.indexOfScalar(u8, notice, '\n') == null);
    try expectFileBytes(a, new_dir, "transcript.jsonl", pr3b_tr_shared_more);
    try expectFileBytes(a, new_dir, "meta.json", pr3b_meta);
    try expectFileBytes(a, old_dir, "transcript.jsonl", pr3b_tr_legacy_more);

    var third = try session_migrate.runStartupMigration(a, roots.old_root, roots.new_root);
    defer third.deinit(a);
    try std.testing.expect(third.notice == null);
    try std.testing.expect(third.skipped_unchanged);
}

test "PR-3b F1 L2 session_migrate: turns written during a fallback run reach the shared copy at the next startup when the shared copy did not move on" {
    if (is_windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = try pr3bTmpBase(&tmp, &root_buf);
    const old_root = try std.fmt.allocPrint(a, "{s}/dot-metacodes", .{base});
    defer a.free(old_root);
    const metask_home = try std.fmt.allocPrintSentinel(a, "{s}/dot-metask", .{base}, 0);
    defer a.free(metask_home);
    const new_root = try std.fmt.allocPrint(a, "{s}/sessions", .{metask_home});
    defer a.free(new_root);
    const work_dir = try std.fmt.allocPrint(a, "{s}/repo", .{base});
    defer a.free(work_dir);
    try util_fs.mkdirParents(work_dir);

    const sid = transcript.genSessionId();
    const old_dir = try transcript.sessionDir(a, .{ .path = old_root }, work_dir, sid);
    defer a.free(old_dir);
    const new_dir = try transcript.sessionDir(a, .{ .path = new_root }, work_dir, sid);
    defer a.free(new_dir);
    try writeFile(a, old_dir, "meta.json", pr3b_meta);
    try writeFile(a, old_dir, "transcript.jsonl", pr3b_tr);

    {
        var run1 = try session_migrate.runStartupMigration(a, old_root, new_root);
        defer run1.deinit(a);
        try std.testing.expect(!run1.used_fallback);
    }
    try std.testing.expectEqual(@as(c_int, 0), pfs.chmod(metask_home.ptr, 0o000));
    {
        defer _ = pfs.chmod(metask_home.ptr, 0o700);
        var run2 = try session_migrate.runStartupMigration(a, old_root, new_root);
        defer run2.deinit(a);
        try std.testing.expect(run2.used_fallback);
        const found = (try transcript.resolveExistingSessionDirWithLegacyRoot(a, .{ .path = run2.effective_sessions_root }, null, work_dir, sid)).?;
        defer found.deinit(a);
        var conv = Conversation.init(a);
        defer conv.deinit();
        try transcript.loadTranscript(&conv, found.path, a);
        var writer = try transcript.Writer.openExisting(a, try a.dupe(u8, found.path), "test-model", conv.len());
        defer writer.deinit();
        try conv.appendText(.user, "turn written during the fallback run");
        writer.flush(&conv);
    }

    var run3 = try session_migrate.runStartupMigration(a, old_root, new_root);
    defer run3.deinit(a);
    try std.testing.expect(!run3.used_fallback);
    const legacy_tr = try readFile(a, old_dir, "transcript.jsonl");
    defer a.free(legacy_tr);
    try std.testing.expect(std.mem.indexOf(u8, legacy_tr, "during the fallback run") != null);
    try expectFileBytes(a, new_dir, "transcript.jsonl", legacy_tr);
}

test "PR-3b F1 L2 session_migrate: a fallback run that resumed the stale legacy copy of a session the shared root moved on leaves both copies and names the legacy one" {
    if (is_windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = try pr3bTmpBase(&tmp, &root_buf);
    const old_root = try std.fmt.allocPrint(a, "{s}/dot-metacodes", .{base});
    defer a.free(old_root);
    const metask_home = try std.fmt.allocPrintSentinel(a, "{s}/dot-metask", .{base}, 0);
    defer a.free(metask_home);
    const new_root = try std.fmt.allocPrint(a, "{s}/sessions", .{metask_home});
    defer a.free(new_root);
    const work_dir = try std.fmt.allocPrint(a, "{s}/repo", .{base});
    defer a.free(work_dir);
    try util_fs.mkdirParents(work_dir);

    const sid = transcript.genSessionId();
    const old_dir = try transcript.sessionDir(a, .{ .path = old_root }, work_dir, sid);
    defer a.free(old_dir);
    const new_dir = try transcript.sessionDir(a, .{ .path = new_root }, work_dir, sid);
    defer a.free(new_dir);
    try writeFile(a, old_dir, "meta.json", pr3b_meta);
    try writeFile(a, old_dir, "transcript.jsonl", pr3b_tr);

    {
        var run1 = try session_migrate.runStartupMigration(a, old_root, new_root);
        defer run1.deinit(a);
        var conv = Conversation.init(a);
        defer conv.deinit();
        try transcript.loadTranscript(&conv, new_dir, a);
        var writer = try transcript.Writer.openExisting(a, try a.dupe(u8, new_dir), "test-model", conv.len());
        defer writer.deinit();
        try conv.appendText(.user, "turn 3 written under the shared root");
        writer.flush(&conv);
    }
    try std.testing.expectEqual(@as(c_int, 0), pfs.chmod(metask_home.ptr, 0o000));
    {
        defer _ = pfs.chmod(metask_home.ptr, 0o700);
        var run2 = try session_migrate.runStartupMigration(a, old_root, new_root);
        defer run2.deinit(a);
        try std.testing.expect(run2.used_fallback);
        try std.testing.expect(std.mem.indexOf(u8, run2.warning.?, "resume from their older copies") != null);
        var conv = Conversation.init(a);
        defer conv.deinit();
        try transcript.loadTranscript(&conv, old_dir, a);
        var writer = try transcript.Writer.openExisting(a, try a.dupe(u8, old_dir), "test-model", conv.len());
        defer writer.deinit();
        try conv.appendText(.user, "turn written during the fallback run");
        writer.flush(&conv);
    }
    const shared_before = try readFile(a, new_dir, "transcript.jsonl");
    defer a.free(shared_before);
    const legacy_before = try readFile(a, old_dir, "transcript.jsonl");
    defer a.free(legacy_before);

    var run3 = try session_migrate.runStartupMigration(a, old_root, new_root);
    defer run3.deinit(a);
    try std.testing.expect(!run3.used_fallback);
    try std.testing.expectEqual(@as(usize, 1), run3.report.diverged.len);
    try std.testing.expect(std.mem.indexOf(u8, run3.notice.?, old_dir) != null);
    try expectFileBytes(a, new_dir, "transcript.jsonl", shared_before);
    try expectFileBytes(a, old_dir, "transcript.jsonl", legacy_before);
    try std.testing.expect(std.mem.indexOf(u8, shared_before, "under the shared root") != null);
    try std.testing.expect(std.mem.indexOf(u8, shared_before, "during the fallback run") == null);
}

test "PR-3b B3 L2 transcript: deleting a migrated session removes the shared copy and the legacy original, so it is not listed and the next startup does not bring it back" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    var roots = try Pr3bRoots.init(a, try pr3bTmpBase(&tmp, &root_buf));
    defer roots.deinit(a);

    const sid = transcript.genSessionId();
    const sid_legacy_only = transcript.genSessionId();
    const old_dir = try roots.oldDir(a, sid);
    defer a.free(old_dir);
    const new_dir = try roots.newDir(a, sid);
    defer a.free(new_dir);
    try writeFile(a, old_dir, "meta.json", pr3b_meta);
    try writeFile(a, old_dir, "transcript.jsonl", pr3b_tr);
    var r1 = try session_migrate.migrate(a, roots.old_root, roots.new_root, .{});
    r1.deinit(a);
    try std.testing.expect(try pathExists(a, new_dir));

    const old_only = try roots.oldDir(a, sid_legacy_only);
    defer a.free(old_only);
    try writeFile(a, old_only, "meta.json", pr3b_meta);
    try writeFile(a, old_only, "transcript.jsonl", pr3b_tr);

    var outcome = try transcript.deleteSessionEverywhere(a, .{ .path = roots.new_root }, .{ .path = roots.old_root }, roots.work, sid);
    defer outcome.deinit(a);
    try std.testing.expect(outcome.legacy_retained == null);
    try std.testing.expect(!try pathExists(a, new_dir));
    try std.testing.expect(!try pathExists(a, old_dir));

    var only = try transcript.deleteSessionEverywhere(a, .{ .path = roots.new_root }, .{ .path = roots.old_root }, roots.work, sid_legacy_only);
    defer only.deinit(a);
    try std.testing.expect(only.legacy_retained == null);
    try std.testing.expect(!try pathExists(a, old_only));

    const merged = try transcript.listSessionsMerged(roots.work, .{ .path = roots.new_root }, .{ .path = roots.old_root }, a);
    defer transcript.freeSessionList(merged, a);
    try std.testing.expectEqual(@as(usize, 0), merged.len);
    try std.testing.expectError(error.NotFound, transcript.deleteSessionEverywhere(a, .{ .path = roots.new_root }, .{ .path = roots.old_root }, roots.work, sid));

    var r2 = try session_migrate.migrate(a, roots.old_root, roots.new_root, .{});
    defer r2.deinit(a);
    try std.testing.expectEqual(@as(usize, 0), r2.migrated.len);
    try std.testing.expect(!try pathExists(a, new_dir));
}

test "PR-3b B3 L2 transcript: a legacy original that cannot be deleted stays on disk behind a deletion marker that listing, resume and migration honour" {
    if (is_windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    var roots = try Pr3bRoots.init(a, try pr3bTmpBase(&tmp, &root_buf));
    defer roots.deinit(a);

    const sid = transcript.genSessionId();
    const old_dir = try roots.oldDir(a, sid);
    defer a.free(old_dir);
    const new_dir = try roots.newDir(a, sid);
    defer a.free(new_dir);
    try writeFile(a, old_dir, "meta.json", pr3b_meta);
    try writeFile(a, old_dir, "transcript.jsonl", pr3b_tr);
    var r1 = try session_migrate.migrate(a, roots.old_root, roots.new_root, .{});
    r1.deinit(a);

    const old_project = std.fs.path.dirname(old_dir).?;
    const old_project_z = try a.dupeZ(u8, old_project);
    defer a.free(old_project_z);
    const old_dir_z = try a.dupeZ(u8, old_dir);
    defer a.free(old_dir_z);
    try std.testing.expectEqual(@as(c_int, 0), pfs.chmod(old_dir_z.ptr, 0o500));
    try std.testing.expectEqual(@as(c_int, 0), pfs.chmod(old_project_z.ptr, 0o500));
    defer {
        _ = pfs.chmod(old_project_z.ptr, 0o700);
        _ = pfs.chmod(old_dir_z.ptr, 0o700);
    }

    var outcome = try transcript.deleteSessionEverywhere(a, .{ .path = roots.new_root }, .{ .path = roots.old_root }, roots.work, sid);
    defer outcome.deinit(a);
    try std.testing.expectEqualStrings(old_dir, outcome.legacy_retained.?);
    try std.testing.expect(!try pathExists(a, new_dir));
    try expectFileBytes(a, old_dir, "transcript.jsonl", pr3b_tr);
    try expectFileBytes(a, old_dir, "meta.json", pr3b_meta);
    const markers = try std.fmt.allocPrint(a, "{s}/{s}", .{ roots.new_root, transcript.DELETED_MARKERS_DIR });
    defer a.free(markers);
    try expectEntries(a, markers, &.{sid.asSlice()});

    const merged = try transcript.listSessionsMerged(roots.work, .{ .path = roots.new_root }, .{ .path = roots.old_root }, a);
    defer transcript.freeSessionList(merged, a);
    try std.testing.expectEqual(@as(usize, 0), merged.len);
    try std.testing.expect((try transcript.resolveExistingSessionDirWithLegacyRoot(a, .{ .path = roots.new_root }, .{ .path = roots.old_root }, roots.work, sid)) == null);
    try std.testing.expectError(error.NotFound, transcript.deleteSessionEverywhere(a, .{ .path = roots.new_root }, .{ .path = roots.old_root }, roots.work, sid));

    var r2 = try session_migrate.migrate(a, roots.old_root, roots.new_root, .{});
    defer r2.deinit(a);
    try std.testing.expectEqual(@as(usize, 0), r2.migrated.len);
    try std.testing.expectEqual(@as(usize, 1), r2.skipped_deleted);
    try std.testing.expect(!try pathExists(a, new_dir));
}

test "PR-3b B3 L2 transcript: a legacy original another process holds open refuses the delete and removes nothing" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    var roots = try Pr3bRoots.init(a, try pr3bTmpBase(&tmp, &root_buf));
    defer roots.deinit(a);

    const sid = transcript.genSessionId();
    const old_dir = try roots.oldDir(a, sid);
    defer a.free(old_dir);
    const new_dir = try roots.newDir(a, sid);
    defer a.free(new_dir);
    try writeFile(a, old_dir, "meta.json", pr3b_meta);
    try writeFile(a, old_dir, "transcript.jsonl", pr3b_tr);
    var r1 = try session_migrate.migrate(a, roots.old_root, roots.new_root, .{});
    r1.deinit(a);

    var held = try session_lock.SessionLock.acquire(old_dir);
    defer held.release();
    try std.testing.expectError(error.SessionOpen, transcript.deleteSessionEverywhere(a, .{ .path = roots.new_root }, .{ .path = roots.old_root }, roots.work, sid));
    try expectFileBytes(a, new_dir, "transcript.jsonl", pr3b_tr);
    try expectFileBytes(a, old_dir, "transcript.jsonl", pr3b_tr);
}

test "PR-3b F2 L2 session_migrate: sessions that cannot move give one notice line with counts and reasons, and the next start repeats nothing" {
    if (is_windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    var roots = try Pr3bRoots.init(a, try pr3bTmpBase(&tmp, &root_buf));
    defer roots.deinit(a);

    const linked_hash = "00000000000000aa";
    const external = try std.fmt.allocPrint(a, "{s}/relocated-project", .{roots.base});
    defer a.free(external);
    const sid_linked_a = transcript.genSessionId();
    const sid_linked_b = transcript.genSessionId();
    for ([_]SessionId{ sid_linked_a, sid_linked_b }) |sid| {
        const dir = try std.fmt.allocPrint(a, "{s}/{s}", .{ external, sid.asSlice() });
        defer a.free(dir);
        try writeFile(a, dir, "meta.json", pr3b_meta);
        try writeFile(a, dir, "transcript.jsonl", pr3b_tr);
    }
    const projects = try std.fmt.allocPrint(a, "{s}/projects", .{roots.old_root});
    defer a.free(projects);
    try util_fs.mkdirParents(projects);
    const link_rel = try std.fmt.allocPrint(a, "old-state/projects/{s}", .{linked_hash});
    defer a.free(link_rel);
    try tmp.dir.symLink(std.testing.io, external, link_rel, .{});

    const sid_symlink_inside = transcript.genSessionId();
    const sid_hardlink = transcript.genSessionId();
    const sid_anomalous = transcript.genSessionId();
    const sid_ok = transcript.genSessionId();
    const dir_symlink_inside = try roots.oldDir(a, sid_symlink_inside);
    defer a.free(dir_symlink_inside);
    try writeFile(a, dir_symlink_inside, "meta.json", pr3b_meta);
    try writeFile(a, dir_symlink_inside, "transcript.jsonl", pr3b_tr);
    const inner_link_rel = try std.fmt.allocPrint(a, "{s}/notes.txt", .{dir_symlink_inside[roots.base.len + 1 ..]});
    defer a.free(inner_link_rel);
    try tmp.dir.symLink(std.testing.io, external, inner_link_rel, .{});
    const dir_hardlink = try roots.oldDir(a, sid_hardlink);
    defer a.free(dir_hardlink);
    try writeFile(a, dir_hardlink, "meta.json", pr3b_meta);
    try writeFile(a, dir_hardlink, "transcript.jsonl", pr3b_tr);
    const hard_src = try std.fmt.allocPrintSentinel(a, "{s}/transcript.jsonl", .{dir_hardlink}, 0);
    defer a.free(hard_src);
    const hard_dst = try std.fmt.allocPrintSentinel(a, "{s}/backup.jsonl", .{roots.base}, 0);
    defer a.free(hard_dst);
    _ = try pfs.installNoReplace(hard_src.ptr, hard_dst.ptr);
    const dir_anomalous = try roots.oldDir(a, sid_anomalous);
    defer a.free(dir_anomalous);
    try writeFile(a, dir_anomalous, "spans.jsonl", "{\"span\":1}\n");
    const dir_ok = try roots.oldDir(a, sid_ok);
    defer a.free(dir_ok);
    try writeFile(a, dir_ok, "meta.json", pr3b_meta);
    try writeFile(a, dir_ok, "transcript.jsonl", pr3b_tr);

    var first = try session_migrate.runStartupMigration(a, roots.old_root, roots.new_root);
    defer first.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), first.report.migrated.len);
    try std.testing.expectEqualStrings(sid_ok.asSlice(), first.report.migrated[0].session_id);
    var linked_failures: usize = 0;
    for (first.report.failed) |f| {
        if (std.mem.eql(u8, f.reason, "project_dir_symlink")) linked_failures += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), linked_failures);
    const expected = try std.fmt.allocPrint(a, "note: 5 saved sessions were not moved to '{s}' (3 with a symbolic link, 1 with a hard-linked file, 1 without meta.json or transcript.jsonl); the originals stay in '{s}/projects'", .{ roots.new_root, roots.old_root });
    defer a.free(expected);
    try std.testing.expectEqualStrings(expected, first.notice.?);
    const sid_ok_new = try roots.newDir(a, sid_ok);
    defer a.free(sid_ok_new);
    try expectFileBytes(a, sid_ok_new, "transcript.jsonl", pr3b_tr);
    const sid_symlink_new = try roots.newDir(a, sid_symlink_inside);
    defer a.free(sid_symlink_new);
    try std.testing.expect(!try pathExists(a, sid_symlink_new));

    var second = try session_migrate.runStartupMigration(a, roots.old_root, roots.new_root);
    defer second.deinit(a);
    try std.testing.expect(second.notice == null);
    try std.testing.expect(second.skipped_unchanged);
}

test "PR-3b F3 L2 state_root: METASK_HOME moves the shared root but still migrates and merges the legacy state root, while an explicit state root keeps sessions in place" {
    if (is_windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = try pr3bTmpBase(&tmp, &root_buf);
    const home = try std.fmt.allocPrint(a, "{s}/home", .{base});
    defer a.free(home);
    const metask_home = try std.fmt.allocPrint(a, "{s}/custom-metask", .{base});
    defer a.free(metask_home);
    const legacy = try std.fmt.allocPrint(a, "{s}/.metacodes", .{home});
    defer a.free(legacy);
    const expected_sessions = try std.fmt.allocPrint(a, "{s}/sessions", .{metask_home});
    defer a.free(expected_sessions);
    const work = try std.fmt.allocPrint(a, "{s}/repo", .{base});
    defer a.free(work);
    try util_fs.mkdirParents(work);

    const ppaths = @import("platform").paths;
    const saved = [_][:0]const u8{ "HOME", "METASK_HOME", "METACODES_HOME", "METACODES_SESSIONS_DIR" };
    var saved_values: [saved.len]?[:0]u8 = undefined;
    for (saved, 0..) |name, i| saved_values[i] = try ppaths.envOwnedZ(a, name);
    defer for (saved, 0..) |name, i| {
        ppaths.setEnvUtf8(name, saved_values[i]) catch {};
        if (saved_values[i]) |v| a.free(v);
    };
    try ppaths.setEnvUtf8("HOME", home);
    try ppaths.setEnvUtf8("METASK_HOME", metask_home);
    try ppaths.setEnvUtf8("METACODES_HOME", null);
    try ppaths.setEnvUtf8("METACODES_SESSIONS_DIR", null);
    util_state_root.resetForTest();
    defer util_state_root.resetForTest();

    const sessions = try util_state_root.resolveSessionsRoot();
    try std.testing.expectEqualStrings(expected_sessions, sessions.path);
    try std.testing.expectEqualStrings(legacy, util_state_root.legacySessionsRoot().?);

    const sid = transcript.genSessionId();
    const old_dir = try transcript.sessionDir(a, .{ .path = legacy }, work, sid);
    defer a.free(old_dir);
    try writeFile(a, old_dir, "meta.json", pr3b_meta);
    try writeFile(a, old_dir, "transcript.jsonl", pr3b_tr);
    var outcome = try session_migrate.runStartupMigration(a, util_state_root.legacySessionsRoot().?, sessions.path);
    defer outcome.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), outcome.report.migrated.len);
    const new_dir = try transcript.sessionDir(a, .{ .path = expected_sessions }, work, sid);
    defer a.free(new_dir);
    try expectFileBytes(a, new_dir, "transcript.jsonl", pr3b_tr);

    const explicit_state = try std.fmt.allocPrint(a, "{s}/explicit-state", .{base});
    defer a.free(explicit_state);
    try ppaths.setEnvUtf8("METACODES_HOME", explicit_state);
    util_state_root.resetForTest();
    try std.testing.expect(util_state_root.legacySessionsRoot() == null);
}

fn appendStatLine(out: *std.ArrayList(u8), a: std.mem.Allocator, label: []const u8, name: []const u8, path_z: [:0]const u8) !void {
    if (pfs.statNoFollow(path_z.ptr)) |st| {
        try out.print(a, "{s} entry {s}: kind={s} size={d} mtime={d} ctime={d} inode={d}\n", .{ label, name, @tagName(st.kind), st.size, st.modified_ns, st.changed_ns, st.inode });
    } else |err| try out.print(a, "{s} entry {s}: {s}\n", .{ label, name, @errorName(err) });
    if (pfs.statNoFollowByHandle(path_z.ptr)) |st| {
        try out.print(a, "{s} handle {s}: kind={s} size={d} mtime={d} ctime={d} inode={d}\n", .{ label, name, @tagName(st.kind), st.size, st.modified_ns, st.changed_ns, st.inode });
    } else |err| try out.print(a, "{s} handle {s}: {s}\n", .{ label, name, @errorName(err) });
}

fn legacyStatSnapshot(a: std.mem.Allocator, old_root: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    const projects = try std.fmt.allocPrint(a, "{s}/projects", .{old_root});
    defer a.free(projects);
    const hashes = try sortedEntryNames(a, projects);
    defer {
        for (hashes) |n| a.free(n);
        a.free(hashes);
    }
    for (hashes) |hash| {
        const proj = try std.fmt.allocPrint(a, "{s}/{s}", .{ projects, hash });
        defer a.free(proj);
        const sessions = try sortedEntryNames(a, proj);
        defer {
            for (sessions) |n| a.free(n);
            a.free(sessions);
        }
        for (sessions) |sid| {
            const dir_z = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ proj, sid }, 0);
            defer a.free(dir_z);
            try appendStatLine(&out, a, "dir", sid, dir_z);
            const tr_z = try std.fmt.allocPrintSentinel(a, "{s}/{s}/transcript.jsonl", .{ proj, sid }, 0);
            defer a.free(tr_z);
            try appendStatLine(&out, a, "transcript", sid, tr_z);
        }
    }
    return out.toOwnedSlice(a);
}

fn printSnapshotDiff(before: []const u8, after: []const u8) void {
    std.debug.print("\nlegacy stat snapshot changed between the first and the second start:\n", .{});
    var before_lines = std.mem.splitScalar(u8, before, '\n');
    var after_lines = std.mem.splitScalar(u8, after, '\n');
    while (true) {
        const b = before_lines.next();
        const c = after_lines.next();
        if (b == null and c == null) break;
        const bl = b orelse "";
        const cl = c orelse "";
        if (!std.mem.eql(u8, bl, cl)) std.debug.print("  before: {s}\n  after:  {s}\n", .{ bl, cl });
    }
}

test "PR-3b F4 L2 session_migrate: a completed migration records its state so later starts skip the scan until the legacy root changes, and reports progress per session" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    var roots = try Pr3bRoots.init(a, try pr3bTmpBase(&tmp, &root_buf));
    defer roots.deinit(a);

    for (0..3) |_| {
        const sid = transcript.genSessionId();
        const dir = try roots.oldDir(a, sid);
        defer a.free(dir);
        try writeFile(a, dir, "meta.json", pr3b_meta);
        try writeFile(a, dir, "transcript.jsonl", pr3b_tr);
    }

    const Recorder = struct {
        calls: std.ArrayList([2]usize) = .empty,
        fn report(context: *anyopaque, update: session_migrate.ProgressUpdate) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.calls.append(std.testing.allocator, .{ update.done, update.total }) catch {};
        }
    };
    var recorder: Recorder = .{};
    defer recorder.calls.deinit(a);

    const before_first = try legacyStatSnapshot(a, roots.old_root);
    defer a.free(before_first);
    var first = try session_migrate.runStartupMigrationWith(a, roots.old_root, roots.new_root, .{
        .progress = .{ .context = &recorder, .report = Recorder.report },
    });
    defer first.deinit(a);
    try std.testing.expect(!first.skipped_unchanged);
    try std.testing.expectEqual(@as(usize, 3), first.report.migrated.len);
    try std.testing.expectEqual(@as(usize, 4), recorder.calls.items.len);
    for (recorder.calls.items, 0..) |call, i| {
        try std.testing.expectEqual(i, call[0]);
        try std.testing.expectEqual(@as(usize, 3), call[1]);
    }
    const state = try readFile(a, roots.new_root, session_migrate.STATE_FILE_NAME);
    defer a.free(state);
    try std.testing.expect(std.mem.indexOf(u8, state, "fingerprint=0000000000000000") == null);
    try std.testing.expect(std.mem.indexOf(u8, state, roots.old_root) != null);

    const before_second = try legacyStatSnapshot(a, roots.old_root);
    defer a.free(before_second);
    var second = try session_migrate.runStartupMigration(a, roots.old_root, roots.new_root);
    defer second.deinit(a);
    if (!second.skipped_unchanged) printSnapshotDiff(before_first, before_second);
    try std.testing.expect(second.skipped_unchanged);
    try std.testing.expectEqual(@as(usize, 0), second.report.migrated.len);

    const sid_new = transcript.genSessionId();
    const dir_new = try roots.oldDir(a, sid_new);
    defer a.free(dir_new);
    try writeFile(a, dir_new, "meta.json", pr3b_meta);
    try writeFile(a, dir_new, "transcript.jsonl", pr3b_tr);
    var third = try session_migrate.runStartupMigration(a, roots.old_root, roots.new_root);
    defer third.deinit(a);
    try std.testing.expect(!third.skipped_unchanged);
    try std.testing.expectEqual(@as(usize, 1), third.report.migrated.len);
    try std.testing.expectEqualStrings(sid_new.asSlice(), third.report.migrated[0].session_id);

    var once_a = try session_migrate.runStartupMigrationWith(a, roots.old_root, roots.new_root, .{ .once_per_process = true });
    defer once_a.deinit(a);
    var once_b = try session_migrate.runStartupMigrationWith(a, roots.old_root, roots.new_root, .{ .once_per_process = true });
    defer once_b.deinit(a);
    try std.testing.expect(once_b.skipped_unchanged);
    try std.testing.expect(once_b.notice == null);
}

fn setMtimeSeconds(a: std.mem.Allocator, path: []const u8, seconds: i64) !void {
    if (is_windows) return error.SkipZigTest;
    const z = try a.dupeZ(u8, path);
    defer a.free(z);
    const fd = pfs.open(z.ptr, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true }, 0);
    if (fd < 0) return error.TestOpenFailed;
    defer pfs.close(fd);
    const times = [2]std.c.timespec{
        .{ .sec = @intCast(seconds), .nsec = 0 },
        .{ .sec = @intCast(seconds), .nsec = 0 },
    };
    if (std.c.futimens(fd, &times) != 0) return error.TestFutimensFailed;
}

fn modifiedSeconds(a: std.mem.Allocator, path: []const u8) !i64 {
    const z = try a.dupeZ(u8, path);
    defer a.free(z);
    const st = try pfs.statNoFollow(z.ptr);
    return @intCast(@divFloor(st.modified_ns, std.time.ns_per_s));
}

const MetaRefreshOutcome = struct {
    parsed: std.json.Parsed(std.json.Value),
    shared_tr: []u8,

    fn deinit(self: *MetaRefreshOutcome, a: std.mem.Allocator) void {
        self.parsed.deinit();
        a.free(self.shared_tr);
    }

    fn field(self: *const MetaRefreshOutcome, key: []const u8) ?std.json.Value {
        return self.parsed.value.object.get(key);
    }
};

fn refreshMetaScenario(a: std.mem.Allocator, base: []const u8, shared_meta: []const u8, legacy_meta: []const u8, legacy_written_later: ?bool) !MetaRefreshOutcome {
    var roots = try Pr3bRoots.init(a, base);
    defer roots.deinit(a);
    const sid = transcript.genSessionId();
    const old_dir = try roots.oldDir(a, sid);
    defer a.free(old_dir);
    const new_dir = try roots.newDir(a, sid);
    defer a.free(new_dir);
    try writeFile(a, old_dir, "meta.json", pr3b_meta);
    try writeFile(a, old_dir, "transcript.jsonl", pr3b_tr);
    var first = try session_migrate.runStartupMigration(a, roots.old_root, roots.new_root);
    first.deinit(a);

    try writeFile(a, new_dir, "meta.json", shared_meta);
    try writeFile(a, old_dir, "transcript.jsonl", pr3b_tr_legacy_more);
    try writeFile(a, old_dir, "meta.json", legacy_meta);
    if (legacy_written_later) |later| {
        const shared_meta_path = try std.fmt.allocPrint(a, "{s}/meta.json", .{new_dir});
        defer a.free(shared_meta_path);
        const legacy_meta_path = try std.fmt.allocPrint(a, "{s}/meta.json", .{old_dir});
        defer a.free(legacy_meta_path);
        const reference = try modifiedSeconds(a, shared_meta_path);
        try setMtimeSeconds(a, legacy_meta_path, if (later) reference + 60 else reference - 60);
    }

    var second = try session_migrate.runStartupMigration(a, roots.old_root, roots.new_root);
    defer second.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), second.report.refreshed.len);
    const meta_bytes = try readFile(a, new_dir, "meta.json");
    defer a.free(meta_bytes);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, meta_bytes, .{ .allocate = .alloc_always });
    errdefer parsed.deinit();
    return .{ .parsed = parsed, .shared_tr = try readFile(a, new_dir, "transcript.jsonl") };
}

const pr3b_meta_renamed = "{\"format_version\":1,\"writer_product\":\"metacodes\",\"model\":\"test-model\",\"last_modified_ns\":10,\"message_count\":2,\"title_guess\":\"legacy history\",\"compact_boundary\":0,\"compact_summary\":null,\"custom_title\":\"renamed in the shared copy\",\"x_host_extension\":{\"k\":1}}\n";
const pr3b_meta_archived = "{\"format_version\":1,\"writer_product\":\"metacodes\",\"model\":\"test-model\",\"last_modified_ns\":10,\"message_count\":2,\"title_guess\":\"legacy history\",\"compact_boundary\":0,\"compact_summary\":null,\"archived\":true}\n";
const pr3b_meta_auto = "{\"format_version\":1,\"writer_product\":\"metacodes\",\"model\":\"test-model\",\"last_modified_ns\":10,\"message_count\":2,\"title_guess\":\"legacy history\",\"compact_boundary\":0,\"compact_summary\":null,\"auto_title\":\"Fix the build\",\"created_at_ms\":1700000000000,\"creator_product\":\"metacodes\"}\n";
const pr3b_meta4_named = "{\"format_version\":1,\"writer_product\":\"metacodes\",\"model\":\"test-model\",\"last_modified_ns\":20,\"message_count\":4,\"title_guess\":\"legacy history\",\"compact_boundary\":0,\"compact_summary\":null,\"custom_title\":\"renamed in the legacy copy\"}\n";

test "PR-3b S1 L2 session_migrate: refreshing from the legacy copy keeps a rename made in the shared copy and its unknown host keys" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    var outcome = try refreshMetaScenario(a, try pr3bTmpBase(&tmp, &root_buf), pr3b_meta_renamed, pr3b_meta4, null);
    defer outcome.deinit(a);
    try std.testing.expectEqualStrings(pr3b_tr_legacy_more, outcome.shared_tr);
    try std.testing.expectEqualStrings("renamed in the shared copy", outcome.field("custom_title").?.string);
    try std.testing.expectEqual(@as(i64, 4), outcome.field("message_count").?.integer);
    try std.testing.expectEqual(@as(i64, 20), outcome.field("last_modified_ns").?.integer);
    try std.testing.expectEqual(@as(i64, 1), outcome.field("x_host_extension").?.object.get("k").?.integer);
}

test "PR-3b S1 L2 session_migrate: refreshing from the legacy copy keeps a session archived in the shared copy archived" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    var outcome = try refreshMetaScenario(a, try pr3bTmpBase(&tmp, &root_buf), pr3b_meta_archived, pr3b_meta4, null);
    defer outcome.deinit(a);
    try std.testing.expect(outcome.field("archived").?.bool);
    try std.testing.expectEqual(@as(i64, 4), outcome.field("message_count").?.integer);
}

test "PR-3b S1 L2 session_migrate: refreshing from the legacy copy keeps the shared copy's auto title, creation time and creator" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    var outcome = try refreshMetaScenario(a, try pr3bTmpBase(&tmp, &root_buf), pr3b_meta_auto, pr3b_meta4, null);
    defer outcome.deinit(a);
    try std.testing.expectEqualStrings("Fix the build", outcome.field("auto_title").?.string);
    try std.testing.expectEqual(@as(i64, 1700000000000), outcome.field("created_at_ms").?.integer);
    try std.testing.expectEqualStrings("metacodes", outcome.field("creator_product").?.string);
    try std.testing.expectEqual(@as(i64, 4), outcome.field("message_count").?.integer);
}

test "PR-3b S1 L2 session_migrate: when both copies were renamed, the copy whose meta.json was written later decides the name" {
    if (is_windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var root_buf: [std.fs.max_path_bytes]u8 = undefined;
        var outcome = try refreshMetaScenario(a, try pr3bTmpBase(&tmp, &root_buf), pr3b_meta_renamed, pr3b_meta4_named, true);
        defer outcome.deinit(a);
        try std.testing.expectEqualStrings("renamed in the legacy copy", outcome.field("custom_title").?.string);
    }
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var root_buf: [std.fs.max_path_bytes]u8 = undefined;
        var outcome = try refreshMetaScenario(a, try pr3bTmpBase(&tmp, &root_buf), pr3b_meta_renamed, pr3b_meta4_named, false);
        defer outcome.deinit(a);
        try std.testing.expectEqualStrings("renamed in the shared copy", outcome.field("custom_title").?.string);
    }
}

fn olderVersionContinuesWithOldTimes(a: std.mem.Allocator, old_dir: []const u8, restore_by_rename: bool) !void {
    const tr_path = try std.fmt.allocPrint(a, "{s}/transcript.jsonl", .{old_dir});
    defer a.free(tr_path);
    const old_seconds = try modifiedSeconds(a, tr_path) - 3600;
    if (restore_by_rename) {
        try writeFile(a, old_dir, "transcript.restored", pr3b_tr_legacy_more);
        const from = try std.fmt.allocPrintSentinel(a, "{s}/transcript.restored", .{old_dir}, 0);
        defer a.free(from);
        const to = try std.fmt.allocPrintSentinel(a, "{s}/transcript.jsonl", .{old_dir}, 0);
        defer a.free(to);
        try std.testing.expectEqual(@as(c_int, 0), pfs.renameReplace(from.ptr, to.ptr));
    } else {
        try writeFile(a, old_dir, "transcript.jsonl", pr3b_tr_legacy_more);
    }
    try setMtimeSeconds(a, tr_path, old_seconds);
    try setMtimeSeconds(a, old_dir, old_seconds);
}

test "PR-3b S3 L2 session_migrate: turns an older version wrote while the clock ran behind still refresh the shared copy" {
    if (is_windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    var roots = try Pr3bRoots.init(a, try pr3bTmpBase(&tmp, &root_buf));
    defer roots.deinit(a);
    const sid = transcript.genSessionId();
    const old_dir = try roots.oldDir(a, sid);
    defer a.free(old_dir);
    const new_dir = try roots.newDir(a, sid);
    defer a.free(new_dir);
    try writeFile(a, old_dir, "meta.json", pr3b_meta);
    try writeFile(a, old_dir, "transcript.jsonl", pr3b_tr);
    var first = try session_migrate.runStartupMigration(a, roots.old_root, roots.new_root);
    first.deinit(a);

    try olderVersionContinuesWithOldTimes(a, old_dir, false);
    var second = try session_migrate.runStartupMigration(a, roots.old_root, roots.new_root);
    second.deinit(a);
    try expectFileBytes(a, new_dir, "transcript.jsonl", pr3b_tr_legacy_more);
}

test "PR-3b S3 L2 session_migrate: a legacy transcript restored with its old modification time still refreshes the shared copy" {
    if (is_windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    var roots = try Pr3bRoots.init(a, try pr3bTmpBase(&tmp, &root_buf));
    defer roots.deinit(a);
    const sid = transcript.genSessionId();
    const old_dir = try roots.oldDir(a, sid);
    defer a.free(old_dir);
    const new_dir = try roots.newDir(a, sid);
    defer a.free(new_dir);
    try writeFile(a, old_dir, "meta.json", pr3b_meta);
    try writeFile(a, old_dir, "transcript.jsonl", pr3b_tr);
    var first = try session_migrate.runStartupMigration(a, roots.old_root, roots.new_root);
    first.deinit(a);

    try olderVersionContinuesWithOldTimes(a, old_dir, true);
    var second = try session_migrate.runStartupMigration(a, roots.old_root, roots.new_root);
    second.deinit(a);
    try expectFileBytes(a, new_dir, "transcript.jsonl", pr3b_tr_legacy_more);
}

test "PR-3b S4 L2 session_migrate: copying one large transcript reports progress by bytes before the session finishes" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    var roots = try Pr3bRoots.init(a, try pr3bTmpBase(&tmp, &root_buf));
    defer roots.deinit(a);
    const sid = transcript.genSessionId();
    const old_dir = try roots.oldDir(a, sid);
    defer a.free(old_dir);
    const line = "{\"role\":\"user\",\"delivered\":true,\"blocks\":[{\"type\":\"text\",\"text\":\"" ++ ("x" ** 960) ++ "\"}]}\n";
    const big = try a.alloc(u8, line.len * 12 * 1024);
    defer a.free(big);
    for (0..12 * 1024) |i| @memcpy(big[i * line.len ..][0..line.len], line);
    try writeFile(a, old_dir, "meta.json", pr3b_meta);
    try writeFile(a, old_dir, "transcript.jsonl", big);

    const Recorder = struct {
        mid_session: usize = 0,
        max_bytes: u64 = 0,
        fn report(context: *anyopaque, update: session_migrate.ProgressUpdate) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (update.done < update.total and update.bytes > 0) self.mid_session += 1;
            self.max_bytes = @max(self.max_bytes, update.bytes);
        }
    };
    var recorder: Recorder = .{};
    var outcome = try session_migrate.runStartupMigrationWith(a, roots.old_root, roots.new_root, .{
        .progress = .{ .context = &recorder, .report = Recorder.report },
    });
    defer outcome.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), outcome.report.migrated.len);
    try std.testing.expect(recorder.mid_session >= 2);
    try std.testing.expect(recorder.max_bytes >= big.len);
}

test "PR-3b S8 L2 session_migrate: renaming or archiving a session that only the legacy root holds moves it first and changes the moved copy" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    var roots = try Pr3bRoots.init(a, try pr3bTmpBase(&tmp, &root_buf));
    defer roots.deinit(a);
    const sid_rename = transcript.genSessionId();
    const sid_archive = transcript.genSessionId();
    for ([_]SessionId{ sid_rename, sid_archive }) |sid| {
        const old_dir = try roots.oldDir(a, sid);
        defer a.free(old_dir);
        try writeFile(a, old_dir, "meta.json", pr3b_meta);
        try writeFile(a, old_dir, "transcript.jsonl", pr3b_tr);
    }
    const mutation_roots: session_migrate.MutationRoots = .{ .sessions_root = roots.new_root, .legacy_root = roots.old_root };

    var reason: ?[]const u8 = null;
    try session_migrate.renameSessionMigrating(a, mutation_roots, roots.work, sid_rename, "named after the move", &reason);
    try std.testing.expect(reason == null);
    try session_migrate.setArchivedMigrating(a, mutation_roots, roots.work, sid_archive, true, &reason);
    try std.testing.expect(reason == null);

    const new_rename = try roots.newDir(a, sid_rename);
    defer a.free(new_rename);
    const new_archive = try roots.newDir(a, sid_archive);
    defer a.free(new_archive);
    try expectFileBytes(a, new_rename, "transcript.jsonl", pr3b_tr);
    const renamed_meta = try readFile(a, new_rename, "meta.json");
    defer a.free(renamed_meta);
    try std.testing.expect(std.mem.indexOf(u8, renamed_meta, "\"custom_title\":\"named after the move\"") != null);
    const archived_meta = try readFile(a, new_archive, "meta.json");
    defer a.free(archived_meta);
    try std.testing.expect(std.mem.indexOf(u8, archived_meta, "\"archived\":true") != null);
    for ([_]SessionId{ sid_rename, sid_archive }) |sid| {
        const old_dir = try roots.oldDir(a, sid);
        defer a.free(old_dir);
        try expectFileBytes(a, old_dir, "meta.json", pr3b_meta);
    }
    const merged = try transcript.listSessionsMerged(roots.work, .{ .path = roots.new_root }, .{ .path = roots.old_root }, a);
    defer transcript.freeSessionList(merged, a);
    for (merged) |entry| try std.testing.expect(std.mem.startsWith(u8, entry.path, roots.new_root));
}

test "PR-3b S8 L2 session_migrate: renaming a legacy-only session whose move fails returns the existing error with a reason and leaves the original untouched" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    var roots = try Pr3bRoots.init(a, try pr3bTmpBase(&tmp, &root_buf));
    defer roots.deinit(a);
    const sid = transcript.genSessionId();
    const old_dir = try roots.oldDir(a, sid);
    defer a.free(old_dir);
    try writeFile(a, old_dir, "meta.json", pr3b_meta);
    try writeFile(a, old_dir, "transcript.jsonl", pr3b_tr);
    try writeFile(a, roots.base, "not-a-directory", "blocks the shared root");
    const blocked_root = try std.fmt.allocPrint(a, "{s}/not-a-directory/sessions", .{roots.base});
    defer a.free(blocked_root);

    var reason: ?[]const u8 = null;
    try std.testing.expectError(error.AccessDenied, session_migrate.renameSessionMigrating(a, .{ .sessions_root = blocked_root, .legacy_root = roots.old_root }, roots.work, sid, "never applied", &reason));
    try std.testing.expect(std.mem.indexOf(u8, reason.?, "not writable") != null);
    try std.testing.expectError(error.AccessDenied, session_migrate.setArchivedMigrating(a, .{ .sessions_root = blocked_root, .legacy_root = roots.old_root }, roots.work, sid, true, &reason));
    try expectFileBytes(a, old_dir, "meta.json", pr3b_meta);
    try expectFileBytes(a, old_dir, "transcript.jsonl", pr3b_tr);
    try expectEntries(a, old_dir, &.{ "meta.json", "transcript.jsonl" });
}

test "PR-3b T1 L2 session_migrate: a source file carrying a BSD immutable flag is copied byte by byte and the copy carries no flag" {
    if (comptime !builtin.os.tag.isDarwin()) return error.SkipZigTest;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    var roots = try Pr3bRoots.init(a, try pr3bTmpBase(&tmp, &root_buf));
    defer roots.deinit(a);
    const sid = transcript.genSessionId();
    const old_dir = try roots.oldDir(a, sid);
    defer a.free(old_dir);
    const new_dir = try roots.newDir(a, sid);
    defer a.free(new_dir);
    const big_transcript = try a.alloc(u8, 512 * 1024);
    defer a.free(big_transcript);
    for (big_transcript, 0..) |*b, n| b.* = if (n % 97 == 96) '\n' else 'x';
    try writeFile(a, old_dir, "meta.json", pr3b_meta);
    try writeFile(a, old_dir, "transcript.jsonl", big_transcript);

    const Flags = struct {
        extern "c" fn fchflags(fd: c_int, flags: c_uint) c_int;
        const uf_immutable: c_uint = 0x2;
        fn set(allocator: std.mem.Allocator, path: []const u8, flags: c_uint) !void {
            const z = try allocator.dupeZ(u8, path);
            defer allocator.free(z);
            const fd = pfs.open(z.ptr, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true }, 0);
            if (fd < 0) return error.TestOpenFailed;
            defer pfs.close(fd);
            if (fchflags(fd, flags) != 0) return error.TestChflagsFailed;
        }
        fn of(allocator: std.mem.Allocator, path: []const u8) !u32 {
            const z = try allocator.dupeZ(u8, path);
            defer allocator.free(z);
            const fd = pfs.open(z.ptr, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true }, 0);
            if (fd < 0) return error.TestOpenFailed;
            defer pfs.close(fd);
            var st: std.c.Stat = undefined;
            if (std.c.fstat(fd, &st) != 0) return error.TestStatFailed;
            return st.flags;
        }
    };
    const src_tr = try std.fmt.allocPrint(a, "{s}/transcript.jsonl", .{old_dir});
    defer a.free(src_tr);
    try Flags.set(a, src_tr, Flags.uf_immutable);
    defer Flags.set(a, src_tr, 0) catch {};

    var report = try session_migrate.migrate(a, roots.old_root, roots.new_root, .{});
    defer report.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), report.migrated.len);
    try std.testing.expectEqual(@as(usize, 0), report.failed.len);
    try std.testing.expectEqual(@as(usize, 0), report.migrated[0].files_cloned);
    try expectFileBytes(a, new_dir, "transcript.jsonl", big_transcript);
    const dst_tr = try std.fmt.allocPrint(a, "{s}/transcript.jsonl", .{new_dir});
    defer a.free(dst_tr);
    try std.testing.expectEqual(@as(u32, 0), try Flags.of(a, dst_tr));
}

fn chmodPath(a: std.mem.Allocator, path: []const u8, mode: c_uint) !void {
    const z = try a.dupeZ(u8, path);
    defer a.free(z);
    if (pfs.chmod(z.ptr, mode) != 0) return error.TestChmodFailed;
}

fn touchWriteOnly(a: std.mem.Allocator, path: []const u8, seconds: i64) !void {
    if (is_windows) return error.SkipZigTest;
    const z = try a.dupeZ(u8, path);
    defer a.free(z);
    const fd = pfs.open(z.ptr, .{ .ACCMODE = .WRONLY, .NOFOLLOW = true }, 0);
    if (fd < 0) return error.TestOpenFailed;
    defer pfs.close(fd);
    const times = [2]std.c.timespec{
        .{ .sec = @intCast(seconds), .nsec = 0 },
        .{ .sec = @intCast(seconds), .nsec = 0 },
    };
    if (std.c.futimens(fd, &times) != 0) return error.TestFutimensFailed;
}

test "PR-3b R1 L2 session_migrate: an unreadable source file does not force a rescan on every start, and a change to its time or permissions retries it" {
    if (is_windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    var roots = try Pr3bRoots.init(a, try pr3bTmpBase(&tmp, &root_buf));
    defer roots.deinit(a);
    const sid = transcript.genSessionId();
    const old_dir = try roots.oldDir(a, sid);
    defer a.free(old_dir);
    const new_dir = try roots.newDir(a, sid);
    defer a.free(new_dir);
    try writeFile(a, old_dir, "meta.json", pr3b_meta);
    try writeFile(a, old_dir, "transcript.jsonl", pr3b_tr);
    const meta_path = try std.fmt.allocPrint(a, "{s}/meta.json", .{old_dir});
    defer a.free(meta_path);
    try chmodPath(a, meta_path, 0o200);
    defer chmodPath(a, meta_path, 0o600) catch {};

    var first = try session_migrate.runStartupMigration(a, roots.old_root, roots.new_root);
    defer first.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), first.report.failed.len);
    try std.testing.expectEqualStrings("open_failed", first.report.failed[0].reason);
    try std.testing.expectEqualStrings(meta_path, first.report.failed[0].source_path.?);
    try std.testing.expect(first.notice != null);
    try std.testing.expect(!try pathExists(a, new_dir));

    var second = try session_migrate.runStartupMigration(a, roots.old_root, roots.new_root);
    defer second.deinit(a);
    try std.testing.expect(second.skipped_unchanged);

    try touchWriteOnly(a, meta_path, try modifiedSeconds(a, old_dir) - 600);
    var third = try session_migrate.runStartupMigration(a, roots.old_root, roots.new_root);
    defer third.deinit(a);
    try std.testing.expect(!third.skipped_unchanged);
    try std.testing.expectEqual(@as(usize, 1), third.report.failed.len);
    try std.testing.expect(third.notice == null);

    var fourth = try session_migrate.runStartupMigration(a, roots.old_root, roots.new_root);
    defer fourth.deinit(a);
    try std.testing.expect(fourth.skipped_unchanged);

    try chmodPath(a, meta_path, 0o600);
    var fifth = try session_migrate.runStartupMigration(a, roots.old_root, roots.new_root);
    defer fifth.deinit(a);
    try std.testing.expect(!fifth.skipped_unchanged);
    try std.testing.expectEqual(@as(usize, 1), fifth.report.migrated.len);
    try expectFileBytes(a, new_dir, "meta.json", pr3b_meta);
}

test "PR-3b R2 L2 transcript: a second shared copy under a legacy cwd hash that cannot be removed is hidden by the deletion marker and reported as retained" {
    if (is_windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    var roots = try Pr3bRoots.init(a, try pr3bTmpBase(&tmp, &root_buf));
    defer roots.deinit(a);
    const link_rel = "repo-link";
    try tmp.dir.symLink(std.testing.io, roots.work, link_rel, .{});
    const link_cwd = try std.fmt.allocPrint(a, "{s}/{s}", .{ roots.base, link_rel });
    defer a.free(link_cwd);

    const sid = transcript.genSessionId();
    const canonical_dir = try transcript.sessionDir(a, .{ .path = roots.new_root }, roots.work, sid);
    defer a.free(canonical_dir);
    const raw_hash = transcript.hashCwd(link_cwd);
    const raw_dir = try transcript.sessionDirForHash(a, .{ .path = roots.new_root }, raw_hash[0..], sid);
    defer a.free(raw_dir);
    try std.testing.expect(!std.mem.eql(u8, canonical_dir, raw_dir));
    for ([_][]const u8{ canonical_dir, raw_dir }) |dir| {
        try writeFile(a, dir, "meta.json", pr3b_meta);
        try writeFile(a, dir, "transcript.jsonl", pr3b_tr);
    }
    const raw_project = std.fs.path.dirname(raw_dir).?;
    try chmodPath(a, raw_project, 0o500);
    defer chmodPath(a, raw_project, 0o700) catch {};

    var outcome = try transcript.deleteSessionEverywhere(a, .{ .path = roots.new_root }, null, link_cwd, sid);
    defer outcome.deinit(a);
    try std.testing.expectEqualStrings(raw_dir, outcome.legacy_retained.?);
    try std.testing.expect(!try pathExists(a, canonical_dir));
    try expectFileBytes(a, raw_dir, "transcript.jsonl", pr3b_tr);
    const markers = try std.fmt.allocPrint(a, "{s}/{s}", .{ roots.new_root, transcript.DELETED_MARKERS_DIR });
    defer a.free(markers);
    try expectEntries(a, markers, &.{sid.asSlice()});

    const merged = try transcript.listSessionsMerged(link_cwd, .{ .path = roots.new_root }, null, a);
    defer transcript.freeSessionList(merged, a);
    try std.testing.expectEqual(@as(usize, 0), merged.len);
    try std.testing.expect((try transcript.resolveExistingSessionDirWithLegacyRoot(a, .{ .path = roots.new_root }, null, link_cwd, sid)) == null);
    try std.testing.expectError(error.NotFound, transcript.deleteSessionEverywhere(a, .{ .path = roots.new_root }, null, link_cwd, sid));
}

test "PR-3b N1 L2 session_migrate: a fallback run that rewrote the legacy meta with default title and archive flags does not undo a rename and archive made in the shared copy" {
    if (is_windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    var roots = try Pr3bRoots.init(a, try pr3bTmpBase(&tmp, &root_buf));
    defer roots.deinit(a);
    const sid = transcript.genSessionId();
    const old_dir = try roots.oldDir(a, sid);
    defer a.free(old_dir);
    const new_dir = try roots.newDir(a, sid);
    defer a.free(new_dir);
    try writeFile(a, old_dir, "meta.json", pr3b_meta);
    try writeFile(a, old_dir, "transcript.jsonl", pr3b_tr);
    var first = try session_migrate.runStartupMigration(a, roots.old_root, roots.new_root);
    first.deinit(a);

    try transcript.renameSessionDir(a, new_dir, "named in the shared copy");
    try transcript.setArchivedDir(a, new_dir, true);
    const shared_meta_path = try std.fmt.allocPrint(a, "{s}/meta.json", .{new_dir});
    defer a.free(shared_meta_path);
    try setMtimeSeconds(a, shared_meta_path, try modifiedSeconds(a, shared_meta_path) - 600);

    {
        var conv = Conversation.init(a);
        defer conv.deinit();
        try transcript.loadTranscript(&conv, old_dir, a);
        var writer = try transcript.Writer.openExisting(a, try a.dupe(u8, old_dir), "test-model", conv.len());
        defer writer.deinit();
        try conv.appendText(.user, "turn written during the fallback run");
        writer.flush(&conv);
    }
    const legacy_meta = try readFile(a, old_dir, "meta.json");
    defer a.free(legacy_meta);
    try std.testing.expect(std.mem.indexOf(u8, legacy_meta, "\"custom_title\":\"\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, legacy_meta, "\"archived\":false") != null);

    var second = try session_migrate.runStartupMigration(a, roots.old_root, roots.new_root);
    defer second.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), second.report.refreshed.len);
    const shared_tr = try readFile(a, new_dir, "transcript.jsonl");
    defer a.free(shared_tr);
    try std.testing.expect(std.mem.indexOf(u8, shared_tr, "during the fallback run") != null);
    const merged_meta = try readFile(a, new_dir, "meta.json");
    defer a.free(merged_meta);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, merged_meta, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("named in the shared copy", parsed.value.object.get("custom_title").?.string);
    try std.testing.expect(parsed.value.object.get("archived").?.bool);
    try std.testing.expectEqual(@as(i64, 3), parsed.value.object.get("message_count").?.integer);
}

test "L2 transcript: renameSessionDir and setArchivedDir retry briefly on transient lock contention (#1796)" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    const sid = transcript.genSessionId();
    const h = transcript.hashCwd("/work/lock-retry");
    const dir = try transcript.sessionDirForHash(a, .{ .path = base }, h[0..], sid);
    defer a.free(dir);
    try writeFile(a, dir, "meta.json", "{\"format_version\":1,\"writer_product\":\"metacodes\",\"model\":\"m\",\"last_modified_ns\":1000,\"message_count\":1,\"title_guess\":\"orig\",\"custom_title\":\"\",\"archived\":false,\"compact_boundary\":0,\"compact_summary\":null}\n");
    try writeFile(a, dir, "transcript.jsonl", "{\"role\":\"user\",\"blocks\":[{\"type\":\"text\",\"text\":\"orig\"}]}\n");

    const Holder = struct {
        path: []const u8,
        hold_ms: i64,
        acquired: std.atomic.Value(bool) = .init(false),
        release_now: std.atomic.Value(bool) = .init(false),

        fn run(self: *@This()) void {
            var lock = session_lock.SessionLock.acquire(self.path) catch return;
            self.acquired.store(true, .release);
            const until = core.util_time.nowMs() + self.hold_ms;
            while (!self.release_now.load(.acquire) and core.util_time.nowMs() < until) {
                core.util_time.sleepMs(5);
            }
            lock.release();
        }
    };

    var short_holder = Holder{ .path = dir, .hold_ms = 60 };
    const t1 = try pthread.spawn(.full, Holder.run, .{&short_holder});
    while (!short_holder.acquired.load(.acquire)) core.util_time.sleepMs(2);
    try transcript.renameSessionDir(a, dir, "renamed after brief lock");
    t1.join();

    var long_holder = Holder{ .path = dir, .hold_ms = 2_000 };
    const t2 = try pthread.spawn(.full, Holder.run, .{&long_holder});
    while (!long_holder.acquired.load(.acquire)) core.util_time.sleepMs(2);
    try std.testing.expectError(error.SessionOpen, transcript.setArchivedDir(a, dir, true));
    long_holder.release_now.store(true, .release);
    t2.join();

    const meta = try transcript.readSessionMeta(dir, a);
    defer meta.deinit(a);
    try std.testing.expectEqualStrings("renamed after brief lock", meta.custom_title);
    try std.testing.expect(!meta.archived);
}

test "L2 transcript: deleteSessionWithLegacyRoot cleans leftover agentcore/sessions blobs (#1796)" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    const legacy = try std.fmt.allocPrint(a, "{s}/legacy", .{base});
    defer a.free(legacy);
    const shared = try std.fmt.allocPrint(a, "{s}/shared", .{base});
    defer a.free(shared);
    const cwd = "/work/del-blobs";
    const h = transcript.hashCwd(cwd);
    const sid = transcript.genSessionId();

    const legacy_dir = try transcript.sessionDirForHash(a, .{ .path = legacy }, h[0..], sid);
    defer a.free(legacy_dir);
    try writeFile(a, legacy_dir, "meta.json", "{\"format_version\":1,\"writer_product\":\"metacodes\",\"model\":\"m\",\"last_modified_ns\":1000,\"message_count\":1,\"title_guess\":\"del\",\"compact_boundary\":0,\"compact_summary\":null}\n");
    try writeFile(a, legacy_dir, "transcript.jsonl", "{\"role\":\"user\",\"blocks\":[{\"type\":\"text\",\"text\":\"del\"}]}\n");

    const blob_dir = try std.fmt.allocPrint(a, "{s}/agentcore/sessions/{s}/tool-results/sha256", .{ legacy, sid.asSlice() });
    defer a.free(blob_dir);
    try writeFile(a, blob_dir, "abc.blob", "leftover");

    const legacy_session_blobs = try std.fmt.allocPrint(a, "{s}/agentcore/sessions/{s}", .{ legacy, sid.asSlice() });
    defer a.free(legacy_session_blobs);
    try std.testing.expect(try pathExists(a, legacy_session_blobs));

    const outcome = try transcript.deleteSessionEverywhere(a, .{ .path = shared }, .{ .path = legacy }, cwd, sid);
    try std.testing.expect(outcome.legacy_retained == null);
    try std.testing.expect(!try pathExists(a, legacy_dir));
    try std.testing.expect(!try pathExists(a, legacy_session_blobs));
}

test "L2 session_migrate: diverged status persists across restarts and clears once resolved (#1796)" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    var roots = try Pr3bRoots.init(a, try pr3bTmpBase(&tmp, &root_buf));
    defer roots.deinit(a);

    const sid = transcript.genSessionId();
    const old_dir = try roots.oldDir(a, sid);
    defer a.free(old_dir);
    const new_dir = try roots.newDir(a, sid);
    defer a.free(new_dir);
    try writeFile(a, old_dir, "meta.json", pr3b_meta);
    try writeFile(a, old_dir, "transcript.jsonl", pr3b_tr);

    var first = try session_migrate.runStartupMigration(a, roots.old_root, roots.new_root);
    first.deinit(a);
    try std.testing.expect((try session_migrate.divergedLegacyPath(a, roots.new_root, sid.asSlice())) == null);

    try writeFile(a, new_dir, "transcript.jsonl", pr3b_tr_shared_more);
    try writeFile(a, old_dir, "transcript.jsonl", pr3b_tr_legacy_more);
    try writeFile(a, old_dir, "meta.json", pr3b_meta4);

    var second = try session_migrate.runStartupMigration(a, roots.old_root, roots.new_root);
    defer second.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), second.report.diverged.len);

    const persisted_path = (try session_migrate.divergedLegacyPath(a, roots.new_root, sid.asSlice())) orelse return error.TestExpectedDiverged;
    defer a.free(persisted_path);
    try std.testing.expectEqualStrings(old_dir, persisted_path);

    const all_diverged = try session_migrate.readDivergedSessions(a, roots.new_root);
    defer {
        for (all_diverged) |e| {
            a.free(e.session_id);
            a.free(e.legacy_path);
        }
        a.free(all_diverged);
    }
    try std.testing.expectEqual(@as(usize, 1), all_diverged.len);
    try std.testing.expectEqualStrings(sid.asSlice(), all_diverged[0].session_id);
    try std.testing.expectEqualStrings(old_dir, all_diverged[0].legacy_path);

    var third = try session_migrate.runStartupMigration(a, roots.old_root, roots.new_root);
    defer third.deinit(a);
    try std.testing.expect(third.skipped_unchanged);
    try std.testing.expect(third.notice == null);

    const still_diverged = (try session_migrate.divergedLegacyPath(a, roots.new_root, sid.asSlice())) orelse return error.TestExpectedDiverged;
    defer a.free(still_diverged);
    try std.testing.expectEqualStrings(old_dir, still_diverged);

    try writeFile(a, old_dir, "transcript.jsonl", pr3b_tr_shared_more);
    var fourth = try session_migrate.runStartupMigration(a, roots.old_root, roots.new_root);
    defer fourth.deinit(a);
    try std.testing.expectEqual(@as(usize, 0), fourth.report.diverged.len);
    try std.testing.expect((try session_migrate.divergedLegacyPath(a, roots.new_root, sid.asSlice())) == null);
}

test "L2 session_migrate: unrelated legacy change keeps unchanged diverged session marker and clears it when shared copy reconciles (#1796)" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    var roots = try Pr3bRoots.init(a, try pr3bTmpBase(&tmp, &root_buf));
    defer roots.deinit(a);

    const sid_div = transcript.genSessionId();
    const div_old = try roots.oldDir(a, sid_div);
    defer a.free(div_old);
    const div_new = try roots.newDir(a, sid_div);
    defer a.free(div_new);
    try writeFile(a, div_old, "meta.json", pr3b_meta);
    try writeFile(a, div_old, "transcript.jsonl", pr3b_tr);

    const sid_other = transcript.genSessionId();
    const other_old = try roots.oldDir(a, sid_other);
    defer a.free(other_old);
    try writeFile(a, other_old, "meta.json", pr3b_meta);
    try writeFile(a, other_old, "transcript.jsonl", pr3b_tr);

    var first = try session_migrate.runStartupMigration(a, roots.old_root, roots.new_root);
    first.deinit(a);

    try writeFile(a, div_new, "transcript.jsonl", pr3b_tr_shared_more);
    try writeFile(a, div_old, "transcript.jsonl", pr3b_tr_legacy_more);
    try writeFile(a, div_old, "meta.json", pr3b_meta4);

    var second = try session_migrate.runStartupMigration(a, roots.old_root, roots.new_root);
    defer second.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), second.report.diverged.len);
    try std.testing.expect(second.notice != null);

    try writeFile(a, other_old, "transcript.jsonl", pr3b_tr_legacy_more);
    try writeFile(a, other_old, "meta.json", pr3b_meta4);

    var third = try session_migrate.runStartupMigration(a, roots.old_root, roots.new_root);
    defer third.deinit(a);
    try std.testing.expect(!third.skipped_unchanged);
    try std.testing.expectEqual(@as(usize, 1), third.report.refreshed.len);
    try std.testing.expectEqual(@as(usize, 1), third.report.diverged.len);
    try std.testing.expect(third.notice == null);

    const still_marked = (try session_migrate.divergedLegacyPath(a, roots.new_root, sid_div.asSlice())) orelse return error.TestExpectedDiverged;
    defer a.free(still_marked);
    try std.testing.expectEqualStrings(div_old, still_marked);

    try writeFile(a, div_new, "transcript.jsonl", pr3b_tr_legacy_more);
    try writeFile(a, other_old, "transcript.jsonl", pr3b_tr_legacy_more ++ "{\"role\":\"user\",\"blocks\":[{\"type\":\"text\",\"text\":\"bump\"}]}\n");

    var fourth = try session_migrate.runStartupMigration(a, roots.old_root, roots.new_root);
    defer fourth.deinit(a);
    try std.testing.expect(!fourth.skipped_unchanged);
    try std.testing.expectEqual(@as(usize, 0), fourth.report.diverged.len);
    try std.testing.expect((try session_migrate.divergedLegacyPath(a, roots.new_root, sid_div.asSlice())) == null);
}

test "L2 session_migrate: readDivergedSessions handles all allocation failures cleanly without double-free (#1796)" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = try pr3bTmpBase(&tmp, &root_buf);

    const sid1 = transcript.genSessionId();
    const sid2 = transcript.genSessionId();
    const state_bytes = try std.fmt.allocPrint(
        a,
        "metacodes-session-migration-v1\nlegacy={s}/old\nfingerprint=0000000000000001\nnotified_unmoved=0000000000000000\nnotified_diverged=0000000000000000\ndiverged={s}:{s}/old/a\ndiverged={s}:{s}/old/dup\ndiverged={s}:C:\\Users\\Alice\\old\\b\n",
        .{ base, sid1.asSlice(), base, sid1.asSlice(), base, sid2.asSlice() },
    );
    defer a.free(state_bytes);
    try writeFile(a, base, session_migrate.STATE_FILE_NAME, state_bytes);

    const Runner = struct {
        fn run(alloc: std.mem.Allocator, root: []const u8) !void {
            const entries = try session_migrate.readDivergedSessions(alloc, root);
            defer {
                for (entries) |e| {
                    alloc.free(e.session_id);
                    alloc.free(e.legacy_path);
                }
                alloc.free(entries);
            }
            try std.testing.expectEqual(@as(usize, 2), entries.len);
        }
    };
    try std.testing.checkAllAllocationFailures(a, Runner.run, .{base});
}

test "L2 session_migrate: meta.json merges user fields by per-field timestamps instead of file mtime (#1796)" {
    if (is_windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    var roots = try Pr3bRoots.init(a, try pr3bTmpBase(&tmp, &root_buf));
    defer roots.deinit(a);

    const sid = transcript.genSessionId();
    const old_dir = try roots.oldDir(a, sid);
    defer a.free(old_dir);
    const new_dir = try roots.newDir(a, sid);
    defer a.free(new_dir);
    try writeFile(a, old_dir, "meta.json", pr3b_meta);
    try writeFile(a, old_dir, "transcript.jsonl", pr3b_tr);
    var first = try session_migrate.runStartupMigration(a, roots.old_root, roots.new_root);
    first.deinit(a);

    try transcript.renameSessionDir(a, new_dir, "shared rename");
    try transcript.setArchivedDir(a, old_dir, true);
    const shared_meta_path = try std.fmt.allocPrint(a, "{s}/meta.json", .{new_dir});
    defer a.free(shared_meta_path);
    try setMtimeSeconds(a, shared_meta_path, try modifiedSeconds(a, shared_meta_path) - 600);
    try writeFile(a, old_dir, "transcript.jsonl", pr3b_tr_legacy_more);

    var second = try session_migrate.runStartupMigration(a, roots.old_root, roots.new_root);
    defer second.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), second.report.refreshed.len);

    const merged_meta = try transcript.readSessionMeta(new_dir, a);
    defer merged_meta.deinit(a);
    try std.testing.expectEqualStrings("shared rename", merged_meta.custom_title);
    try std.testing.expect(merged_meta.archived);

    const explicit_unarchive = try transcript.mergeRefreshedMeta(
        a,
        "{\"format_version\":1,\"model\":\"m\",\"last_modified_ns\":10,\"message_count\":2,\"title_guess\":\"t\",\"custom_title\":\"old\",\"custom_title_updated_at_ns\":100,\"archived\":true,\"archived_updated_at_ns\":200,\"compact_boundary\":0,\"compact_summary\":null}\n",
        "{\"format_version\":1,\"model\":\"m\",\"last_modified_ns\":5,\"message_count\":1,\"title_guess\":\"t\",\"custom_title\":\"\",\"custom_title_updated_at_ns\":300,\"archived\":false,\"archived_updated_at_ns\":400,\"compact_boundary\":0,\"compact_summary\":null}\n",
        true,
    );
    defer a.free(explicit_unarchive);
    const parsed_unarchive = try std.json.parseFromSlice(std.json.Value, a, explicit_unarchive, .{});
    defer parsed_unarchive.deinit();
    try std.testing.expectEqualStrings("", parsed_unarchive.value.object.get("custom_title").?.string);
    try std.testing.expect(!parsed_unarchive.value.object.get("archived").?.bool);
    try std.testing.expectEqual(@as(i64, 300), parsed_unarchive.value.object.get("custom_title_updated_at_ns").?.integer);
    try std.testing.expectEqual(@as(i64, 400), parsed_unarchive.value.object.get("archived_updated_at_ns").?.integer);

    const legacy_newer_ts = try transcript.mergeRefreshedMeta(
        a,
        "{\"format_version\":1,\"model\":\"m\",\"last_modified_ns\":10,\"message_count\":2,\"title_guess\":\"t\",\"custom_title\":\"legacy newest\",\"custom_title_updated_at_ns\":500,\"archived\":true,\"archived_updated_at_ns\":600,\"compact_boundary\":0,\"compact_summary\":null}\n",
        "{\"format_version\":1,\"model\":\"m\",\"last_modified_ns\":5,\"message_count\":1,\"title_guess\":\"t\",\"custom_title\":\"shared older\",\"custom_title_updated_at_ns\":100,\"archived\":false,\"archived_updated_at_ns\":200,\"compact_boundary\":0,\"compact_summary\":null}\n",
        false,
    );
    defer a.free(legacy_newer_ts);
    const parsed_legacy = try std.json.parseFromSlice(std.json.Value, a, legacy_newer_ts, .{});
    defer parsed_legacy.deinit();
    try std.testing.expectEqualStrings("legacy newest", parsed_legacy.value.object.get("custom_title").?.string);
    try std.testing.expect(parsed_legacy.value.object.get("archived").?.bool);
}

test "L2 session_migrate: Windows legacy-hash copy refreshed during downgrade updates canonical-hash copy on upgrade back (#1796)" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = try pr3bTmpBase(&tmp, &root_buf);
    const old_root = try std.fmt.allocPrint(a, "{s}/legacy-root", .{base});
    defer a.free(old_root);
    const new_root = try std.fmt.allocPrint(a, "{s}/shared-root", .{base});
    defer a.free(new_root);

    const win_cwd = "C:\\Users\\Alice\\repo\\";
    const hashes = try transcript.sessionCwdHashesForStyle(a, win_cwd, null, true);
    try std.testing.expect(hashes.legacySlice().len >= 1);
    const legacy_hash = hashes.legacySlice()[0];
    const canon_hash = hashes.canonical;
    try std.testing.expect(!std.mem.eql(u8, canon_hash[0..], legacy_hash[0..]));

    const sid = transcript.genSessionId();
    const old_legacy_dir = try transcript.sessionDirForHash(a, .{ .path = old_root }, legacy_hash[0..], sid);
    defer a.free(old_legacy_dir);
    const new_legacy_dir = try transcript.sessionDirForHash(a, .{ .path = new_root }, legacy_hash[0..], sid);
    defer a.free(new_legacy_dir);
    const new_canon_dir = try transcript.sessionDirForHash(a, .{ .path = new_root }, canon_hash[0..], sid);
    defer a.free(new_canon_dir);

    try writeFile(a, old_legacy_dir, "meta.json", pr3b_meta);
    try writeFile(a, old_legacy_dir, "transcript.jsonl", pr3b_tr);
    try writeFile(a, new_legacy_dir, "meta.json", pr3b_meta);
    try writeFile(a, new_legacy_dir, "transcript.jsonl", pr3b_tr);
    try writeFile(a, new_canon_dir, "meta.json", pr3b_meta);
    try writeFile(a, new_canon_dir, "transcript.jsonl", pr3b_tr);

    var initial = try session_migrate.runStartupMigration(a, old_root, new_root);
    initial.deinit(a);

    try writeFile(a, old_legacy_dir, "meta.json", pr3b_meta4);
    try writeFile(a, old_legacy_dir, "transcript.jsonl", pr3b_tr_legacy_more);
    try writeFile(a, new_legacy_dir, "meta.json", pr3b_meta4);
    try writeFile(a, new_legacy_dir, "transcript.jsonl", pr3b_tr_legacy_more);

    var upgraded = try session_migrate.runStartupMigration(a, old_root, new_root);
    defer upgraded.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), upgraded.report.refreshed.len);
    try std.testing.expectEqual(@as(usize, 0), upgraded.report.diverged.len);
    try expectFileBytes(a, new_canon_dir, "transcript.jsonl", pr3b_tr_legacy_more);
    try expectFileBytes(a, new_legacy_dir, "transcript.jsonl", pr3b_tr_legacy_more);
    const canon_meta = try transcript.readSessionMeta(new_canon_dir, a);
    defer canon_meta.deinit(a);
    try std.testing.expectEqual(@as(usize, 4), canon_meta.message_count);

    var repeat = try session_migrate.runStartupMigration(a, old_root, new_root);
    defer repeat.deinit(a);
    try std.testing.expect(repeat.skipped_unchanged);
}

test "L2 transcript: readSessionMeta caches rederived legacy title_guess in memory without mutating meta.json (#1795)" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    const root: transcript.StateRoot = .{ .path = base };
    const sid = transcript.genSessionId();
    const dir = try transcript.sessionDir(a, root, "/work/legacy-title", sid);
    defer a.free(dir);

    const skill_lead = "{\\\"type\\\":\\\"metask.skill-invocation/v1\\\",\\\"invocation_name\\\":\\\"review\\\",\\\"arguments\\\":{\\\"values\\\":[\\\"pr42\\\"]}}";
    const meta_raw = "{\"format_version\":1,\"writer_product\":\"metacodes\",\"model\":\"m\",\"last_modified_ns\":12345,\"message_count\":1,\"title_guess\":\"{\\\"type\\\":\\\"metask.skill-invocation/v1\\\",\",\"compact_boundary\":0,\"compact_summary\":null}\n";
    const tr_raw = try std.fmt.allocPrint(a, "{{\"role\":\"user\",\"blocks\":[{{\"type\":\"text\",\"text\":\"{s}\"}}]}}\n", .{skill_lead});
    defer a.free(tr_raw);
    try writeFile(a, dir, "meta.json", meta_raw);
    try writeFile(a, dir, "transcript.jsonl", tr_raw);

    const first = try transcript.readSessionMeta(dir, a);
    defer first.deinit(a);
    try std.testing.expectEqualStrings("/review pr42", first.title_guess);
    try std.testing.expectEqual(@as(i128, 12345), first.last_modified_ns);

    const after_first = try readFile(a, dir, "meta.json");
    defer a.free(after_first);
    try std.testing.expectEqualStrings(meta_raw, after_first);

    const second = try transcript.readSessionMeta(dir, a);
    defer second.deinit(a);
    try std.testing.expectEqualStrings("/review pr42", second.title_guess);

    const tr_path = try std.fs.path.join(a, &.{ dir, "transcript.jsonl" });
    defer a.free(tr_path);
    const same_size_raw = try a.dupe(u8, tr_raw);
    defer a.free(same_size_raw);
    const needle_idx = std.mem.indexOf(u8, same_size_raw, "pr42") orelse return error.TestUnexpectedResult;
    @memcpy(same_size_raw[needle_idx .. needle_idx + 4], "pr99");
    try std.testing.expectEqual(tr_raw.len, same_size_raw.len);
    const old_stat = try std.Io.Dir.cwd().statFile(std.testing.io, tr_path, .{});
    const replaced_tmp = try std.fs.path.join(a, &.{ dir, "transcript.jsonl.new" });
    defer a.free(replaced_tmp);
    try writeFile(a, dir, "transcript.jsonl.new", same_size_raw);
    {
        var f = try std.Io.Dir.cwd().openFile(std.testing.io, replaced_tmp, .{ .mode = .read_write });
        defer f.close(std.testing.io);
        try f.setTimestamps(std.testing.io, .{ .access_timestamp = .{ .new = old_stat.atime orelse old_stat.mtime }, .modify_timestamp = .{ .new = old_stat.mtime } });
    }
    try std.Io.Dir.rename(std.Io.Dir.cwd(), replaced_tmp, std.Io.Dir.cwd(), tr_path, std.testing.io);
    const same_size_updated = try transcript.readSessionMeta(dir, a);
    defer same_size_updated.deinit(a);
    try std.testing.expectEqualStrings("/review pr99", same_size_updated.title_guess);

    try writeFile(a, dir, "transcript.jsonl", "{not json\n");
    const invalidated = try transcript.readSessionMeta(dir, a);
    defer invalidated.deinit(a);
    try std.testing.expectEqualStrings("{\"type\":\"metask.skill-invocation/v1\",", invalidated.title_guess);

    const after_invalidated = try readFile(a, dir, "meta.json");
    defer a.free(after_invalidated);
    try std.testing.expectEqualStrings(meta_raw, after_invalidated);
}

test "L2 transcript: oversized transcript (>128 MiB) fails fast with actionable recovery diagnostic (#1795)" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    const root: transcript.StateRoot = .{ .path = base };
    const sid = transcript.genSessionId();
    const dir = try transcript.sessionDir(a, root, "/work/huge", sid);
    defer a.free(dir);
    try util_fs.mkdirParents(dir);

    const over_bytes: u64 = 128 * 1024 * 1024 + 512 * 1024;
    const tr_path = try std.fmt.allocPrintSentinel(a, "{s}/transcript.jsonl", .{dir}, 0);
    defer a.free(tr_path);
    const fd = pfs.open(tr_path.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o600));
    try std.testing.expect(fd >= 0);
    defer pfs.close(fd);
    try std.testing.expect(pfs.lseek(fd, @intCast(over_bytes - 1), .set) >= 0);
    try std.testing.expect(pfs.writeAll(fd, "\n"));

    var conv = Conversation.init(a);
    defer conv.deinit();
    try std.testing.expectError(error.TranscriptTooLarge, transcript.loadTranscript(&conv, dir, a));

    const diag = try transcript.transcriptTooLargeDiagnostic(a, dir, over_bytes);
    defer a.free(diag);
    try std.testing.expect(std.mem.indexOf(u8, diag, "transcript.jsonl") != null);
    try std.testing.expect(std.mem.indexOf(u8, diag, "128.5 MiB") != null);
    try std.testing.expect(std.mem.indexOf(u8, diag, "128 MiB") != null);
    try std.testing.expect(std.mem.indexOf(u8, diag, "trim older lines") != null);
}
