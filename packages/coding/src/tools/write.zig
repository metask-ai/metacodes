const std = @import("std");
const builtin = @import("builtin");
const pfs = @import("platform").fs;
const filesystem = @import("../sandbox/filesystem.zig");
const common = @import("metacodes-guard").tools.common;
const file_target = @import("file_target.zig");
const path_mod = @import("metacodes-base").util.path;
const util_json = @import("metacodes-base").util.json;
const read_state = @import("../core/read_state.zig");
const ToolContext = @import("context.zig").ToolContext;
const observation = @import("metacodes-guard").tools.observation;
const tt = @import("metacodes-base").tools.test_tmp; // 测试 fixture 唯一路径(并发隔离)

pub fn execute(ctx: *const ToolContext, args: []const u8) anyerror![]u8 {
    const allocator = ctx.allocator;
    // 接受 `file_path`(Claude Code / 真 API 标准字段,也是本项目 descriptions.zig 宣称的)
    // 与历史 `path` 两种字段名(向后兼容)。经 file_target 读取:AgentCore 的按文件
    // Session 授权用同一读法派生目标,授权名下的文件就是这里写的文件。
    const path_escaped = file_target.rawPath(.write, args) orelse return error.MissingPath;
    const content_escaped = common.extractJsonArg(args, "content") orelse return error.MissingContent;
    // unescape:content 里的 `\n`/`\t`/`\"`/`\uXXXX` 要还原成真实字节再落盘
    // (否则模型写的多行文件会变成一行字面 `\n`)。path 一般无转义但 unescape 也安全。
    // path 必须**先 unescape 再归一化**:模型可能写 `"~/foo"`,要先还原成 `~/foo` 再展开 ~。
    const path_unesc = try util_json.unescapeString(path_escaped, allocator);
    defer allocator.free(path_unesc);
    const content = try util_json.unescapeString(content_escaped, allocator);
    defer allocator.free(content);
    if (path_unesc.len == 0) return error.EmptyPath;
    // 归一化(展开 ~、折叠、查 traversal)。openat 不认 ~。
    const path = try path_mod.normalizeChecked(allocator, path_unesc, .{
        .home = ctx.home_dir,
        .base_dir = ctx.cwd_abs,
        .resolve_relative = ctx.resolve_relative_paths,
    });
    defer allocator.free(path);

    try filesystem.checkPathLength(ctx, path);
    try filesystem.expectRegularOrMissing(ctx, path);
    // must-read-first 校验：若挂了 ReadState（正式 agent 路径），文件存在但没读过 → 拒绝
    // 两个例外：1) 文件不存在（即将创建）；2) ReadState 未挂（单测/dev 路径）
    if (ctx.read_state) |rs| {
        const exists = filesystem.statPath(ctx, path) catch |err| switch (err) {
            error.StatFailed => null, // 文件不存在，允许创建
            error.FileNotFound => null,
            else => return err,
        };
        if (exists) |st| {
            const rec = rs.get(path) orelse return error.NotRead;
            // staleness 双判:mtime 变了,但内容哈希没变(且记过哈希)→ 不算 stale(对齐 cc)。
            if (rec.mtime_ns != st.mtime_ns) {
                const cur_hash = try filesystem.hashFileContent(ctx, path);
                if (rec.content_hash == 0 or cur_hash != rec.content_hash) return error.StaleFile;
            }
            switch (rec.seen) {
                .whole => {},
                .lines => |lines| {
                    try describePartlyRead(ctx, path, lines);
                    return error.PartiallyRead;
                },
            }
        }
    }

    // 写前抓旧内容（同时用于 structuredPatch / gitDiff 与 typed observation）。
    // 只有明确的 ENOENT 才能声称 missing；权限、类型、过大或读取失败都是
    // unknown，不能为了生成一条好看的 effect 而伪造旧状态。
    const before = try captureBeforeContent(ctx, allocator, path);
    defer switch (before) {
        .known => |bytes| allocator.free(bytes),
        else => {},
    };
    const old_content: ?[]const u8 = switch (before) {
        .known => |bytes| bytes,
        else => null,
    };

    if (old_content) |old| {
        if (!std.unicode.utf8ValidateSlice(old) and std.mem.indexOf(u8, content, "\u{FFFD}") != null) {
            if (ctx.error_detail) |slot| slot.* = std.fmt.allocPrint(
                ctx.allocator,
                "'{s}' is not valid UTF-8 (it may use GBK, Latin-1 or another encoding), and the new content contains U+FFFD, which is how Read shows its other bytes. Writing it would destroy those bytes. Change only the lines you need with Edit, which keeps the other bytes.",
                .{path},
            ) catch null;
            return error.InvalidUtf8Rewrite;
        }
    }
    if (before != .unknown) try @import("comment_check.zig").checkFile(ctx, path, old_content orelse "", content);
    const write_flags: pfs.O = if (ctx.project_write_exclusive_create)
        .{ .ACCMODE = .RDWR, .CREAT = true, .EXCL = true }
    else
        .{ .ACCMODE = .RDWR, .CREAT = true };
    // Parent creation happens only after the helper is confined.
    const fd = filesystem.openForReplace(ctx, "Write", path, write_flags, 0o666, true) catch |err| {
        if (err == error.IsADirectory or err == error.PathTooLong or err == error.NameTooLong) return err;
        if (filesystem.enabled(ctx) or err == error.PermissionDenied) return err;
        const errno_raw = pfs.lastErrno();
        const errno_tag = pfs.errnoTag(errno_raw);
        if (errno_tag == .NAMETOOLONG) return filesystem.refuseNameTooLong(ctx, path);
        if (errno_tag == .ISDIR) return filesystem.refuseDirectory(ctx, path, false);
        if (filesystem.formatWriteErrnoDetail(ctx, path, errno_raw)) return error.WriteError;
        if (ctx.error_detail) |slot| {
            slot.* = if (errno_tag) |tag| switch (tag) {
                .ACCES, .ROFS => std.fmt.allocPrint(
                    ctx.allocator,
                    "permission denied writing '{s}' (errno {d}): the target directory is not writable by the current user. Write to a writable location instead or report the permission problem.",
                    .{ path, errno_raw },
                ) catch null,
                .NOENT, .NOTDIR => std.fmt.allocPrint(
                    ctx.allocator,
                    "cannot create '{s}' (errno {d}): a path component is missing or not a directory.",
                    .{ path, errno_raw },
                ) catch null,
                else => null,
            } else null;
            if (slot.* == null and err == error.MkdirFailed) slot.* = std.fmt.allocPrint(
                ctx.allocator,
                "cannot create the parent directories of '{s}' (errno {d}, {s}).",
                .{ path, errno_raw, pfs.errnoName(errno_raw) },
            ) catch null;
        }
        return error.WriteError;
    };
    defer _ = pfs.close(fd);

    try filesystem.replaceContents(ctx, path, fd, content);

    ctx.reportFileMutation(path, before, content);

    // 写完后刷新 ReadState 的 mtime + content_hash，让紧接着的 Edit/Write 不误报 stale。
    if (ctx.read_state) |rs| {
        const st = read_state.statFd(fd) catch null;
        if (st) |s| rs.recordHashed(path, s.mtime_ns, s.size, std.hash.Wyhash.hash(0, content)) catch {};
    }

    // B/C 合并:memdir 记忆 markdown 自动入图(best-effort,失败仅 log 不影响写结果)。
    @import("../kg/autosync.zig").maybeImportMemoryFile(ctx, path, content);

    // M2:LSP baseline 移到盘写后(新建文件 old="")——盘写不被 LSP 阻塞,只结果等诊断。
    // Long-lived LSP servers can reopen paths outside this confinement.
    if (!filesystem.enabled(ctx)) @import("lsp_diag.zig").snapshotBaseline(ctx, path, old_content orelse "");

    return try renderResult(ctx, allocator, path, old_content orelse "", content, before);
}

/// 旧文件读的 size 守卫(轴A):旧内容仅供 diff 展示,巨型文件的 diff 无意义且整读 OOM →
/// 超此值 readAllFromFdCapped 返 error → caller catch null → 无 diff,Write 仍正常写。10MB 对齐 Read 快路径门槛。
const MAX_WRITE_OLD_SIZE: usize = 10 * 1024 * 1024;

fn describePartlyRead(ctx: *const ToolContext, path: []const u8, lines: read_state.LineSet) !void {
    const slot = ctx.error_detail orelse return;
    var text: std.Io.Writer.Allocating = .init(ctx.allocator);
    defer text.deinit();
    if (lines.len == 0) {
        try text.writer.print("'{s}' was only partly read before it was last changed. Read all of it again (several Reads with offset are fine) before replacing the whole file with Write, or change it with Edit.", .{path});
    } else {
        try text.writer.print("'{s}' was only partly read. Not read yet: ", .{path});
        try lines.writeUnread(&text.writer);
        try text.writer.print(". Writing the whole file would replace lines you have not seen. Read them first (Read with offset={d}), or change the file with Edit.", .{lines.firstUnread()});
    }
    slot.* = try text.toOwnedSlice();
}

/// Capture the exact bytes observed immediately before Write opens the target
/// to replace its content. This is evidence of the tool's observation, not a claim that the
/// path stayed unchanged across the unavoidable open/read/write interval.
fn captureBeforeContent(ctx: *const ToolContext, allocator: std.mem.Allocator, path: []const u8) !observation.BeforeContent {
    const fd = filesystem.openReadForWrite(ctx, path) catch |err| {
        if (err == error.NotRegularFile or err == error.IsADirectory or err == error.PathTooLong or err == error.NameTooLong) return err;
        if (filesystem.enabled(ctx)) return switch (err) {
            error.FileNotFound => .missing,
            error.SandboxAccessDenied => .unknown,
            else => err,
        };
        if (pfs.lastErrnoIs(.NAMETOOLONG)) return filesystem.refuseNameTooLong(ctx, path);
        return if (pfs.lastErrnoIs(.NOENT)) .missing else .unknown;
    };
    defer _ = pfs.close(fd);
    const bytes = common.readAllFromFdCapped(fd, allocator, MAX_WRITE_OLD_SIZE) catch return .unknown;
    return .{ .known = bytes };
}

/// 渲染 Write 成功结果：success + path + structuredPatch + gitDiff (+ lspDiagnostics)。
/// 同时把这次写入投到**稳定的文件修改契约**(core/file_change.zig)——上层拿实际改动不再靠
/// 解析下面这个结果 JSON 里的 `gitDiff`(那是工具私有渲染字段)。
fn renderResult(
    ctx: *const ToolContext,
    allocator: std.mem.Allocator,
    path: []const u8,
    old_content: []const u8,
    new_content: []const u8,
    before: observation.BeforeContent,
) ![]u8 {
    const patch_mod = @import("../core/patch.zig");
    var patch = patch_mod.compute(allocator, old_content, new_content) catch {
        // diff 失败不致命：退回最简结果。改动是真的,只是拿不到 diff → 契约上标注证据不完整。
        publishFileChange(ctx, path, before, old_content, new_content, null, false);
        var receipt: std.Io.Writer.Allocating = .init(allocator);
        defer receipt.deinit();
        try receipt.writer.writeAll("{\"success\":true,\"path\":");
        try util_json.writeJsonString(&receipt.writer, path);
        try receipt.writer.writeByte('}');
        return receipt.toOwnedSlice();
    };
    defer patch.deinit(allocator);

    const structured = try patch_mod.toStructuredJson(allocator, patch.hunks);
    defer allocator.free(structured);
    const git_diff = try patch_mod.toGitDiff(allocator, path, patch.hunks);
    defer allocator.free(git_diff);
    publishFileChange(ctx, path, before, old_content, new_content, git_diff, true);

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try out.writer.writeAll("{\"success\":true,\"path\":");
    try util_json.writeJsonString(&out.writer, path);
    try out.writer.writeAll(",\"structuredPatch\":");
    try out.writer.writeAll(structured);
    try out.writer.writeAll(",\"gitDiff\":");
    try util_json.writeJsonString(&out.writer, git_diff);
    // LSP 被动诊断:写后 delta 诊断附进结果(新建文件的诊断也报)。
    if (!filesystem.enabled(ctx)) try @import("lsp_diag.zig").appendToResult(ctx, allocator, &out.writer, path, new_content);
    try out.writer.writeByte('}');
    return try out.toOwnedSlice();
}

/// 投递一条文件修改记录。`before` 决定是新建还是修改:只有明确观察到 ENOENT 才敢说 created;
/// 读不到旧内容(权限/过大/失败)时按 modified 报——不为了好看的分类而编造事实。
fn publishFileChange(
    ctx: *const ToolContext,
    path: []const u8,
    before: observation.BeforeContent,
    old_content: []const u8,
    new_content: []const u8,
    unified_diff: ?[]const u8,
    diff_complete: bool,
) void {
    const created = before == .missing;
    const known_before = before == .known;
    // `.unknown` = 文件在那儿但旧内容读不到(权限/超过 10MB 展示上限/读失败)。此时 diff 是拿
    // **空基线**算的(整篇都显示成新增),before_bytes 也只能报 0——那是"不知道",不是"本来是空的"。
    // 标 incomplete,让消费者知道 before 一侧不可信,而不是拿一份看起来完整的假 diff 去展示。
    const baseline_known = created or known_before;
    ctx.reportFileChange(.{
        .path = path,
        .kind = if (created) .created else .modified,
        .status = if (known_before and std.mem.eql(u8, old_content, new_content))
            .no_change
        else
            .applied,
        .before_bytes = if (created) 0 else old_content.len,
        .after_bytes = new_content.len,
        .unified_diff = unified_diff,
        .diff_complete = diff_complete and baseline_known,
    });
}

fn testCtx() ToolContext {
    return ToolContext.simple(std.testing.allocator);
}

test "WriteTool missing path" {
    const ctx = testCtx();
    try std.testing.expectError(error.MissingPath, execute(&ctx, "{\"content\":\"test\"}"));
}

test "WriteTool missing content" {
    const ctx = testCtx();
    try std.testing.expectError(error.MissingContent, execute(&ctx, "{\"path\":\"/tmp/x\"}"));
}

test "WriteTool path traversal blocked" {
    const ctx = testCtx();
    try std.testing.expectError(error.PathTraversal, execute(&ctx, "{\"path\":\"../etc/x\",\"content\":\"y\"}"));
}

test "WriteTool create file" {
    const ctx = testCtx();
    var pbuf: [256]u8 = undefined;
    const path = tt.path(&pbuf, "write-test.txt");
    var abuf: [320]u8 = undefined;
    const args = try std.fmt.bufPrint(&abuf, "{{\"path\":\"{s}\",\"content\":\"hello\"}}", .{path});
    const result = try execute(&ctx, args);
    defer std.testing.allocator.free(result);
    try std.testing.expect(std.mem.indexOf(u8, result, "\"success\":true") != null);
    pfs.unlinkPath(path.ptr) catch {};
}

test "WriteTool auto-mkdir creates missing parent directory" {
    const ctx = testCtx();
    var pbuf: [256]u8 = undefined;
    const path = tt.path(&pbuf, "mkdir-parent-9a8b/sub/foo.txt");
    var abuf: [320]u8 = undefined;
    const args = try std.fmt.bufPrint(&abuf, "{{\"path\":\"{s}\",\"content\":\"x\"}}", .{path});
    const result = try execute(&ctx, args);
    defer std.testing.allocator.free(result);
    try std.testing.expect(std.mem.indexOf(u8, result, "\"success\":true") != null);
    // cleanup
    pfs.unlinkPath(path.ptr) catch {};
    var sbuf: [256]u8 = undefined;
    _ = pfs.rmdir((tt.path(&sbuf, "mkdir-parent-9a8b/sub")).ptr);
    var dbuf: [256]u8 = undefined;
    _ = pfs.rmdir((tt.path(&dbuf, "mkdir-parent-9a8b")).ptr);
}

test "WriteTool EACCES detail names the unwritable directory (errno through error_detail)" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    if (std.c.geteuid() == 0) return error.SkipZigTest; // root ignores mode bits
    const a = std.testing.allocator;
    var rs = read_state.ReadState.init(a);
    defer rs.deinit();
    var detail: ?[]const u8 = null;
    const ctx = ToolContext{ .allocator = a, .read_state = &rs, .error_detail = &detail };
    var dbuf: [256]u8 = undefined;
    const dir = tt.path(&dbuf, "ro-dir-4c1e");
    try std.testing.expect(pfs.mkdir(dir.ptr, 0o500) == 0);
    defer {
        _ = pfs.chmod(dir.ptr, 0o700);
        _ = pfs.rmdir(dir.ptr);
    }
    var pbuf: [256]u8 = undefined;
    const path = tt.path(&pbuf, "ro-dir-4c1e/x.txt");
    var abuf: [320]u8 = undefined;
    const args = try std.fmt.bufPrint(&abuf, "{{\"path\":\"{s}\",\"content\":\"x\"}}", .{path});
    try std.testing.expectError(error.WriteError, execute(&ctx, args));
    try std.testing.expect(detail != null);
    defer if (detail) |d| a.free(d);
    try std.testing.expect(std.mem.indexOf(u8, detail.?, "permission denied") != null);
    try std.testing.expect(std.mem.indexOf(u8, detail.?, path) != null);
}

test "WriteTool says why a missing parent directory could not be created" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    if (std.c.geteuid() == 0) return error.SkipZigTest;
    const a = std.testing.allocator;
    var rs = read_state.ReadState.init(a);
    defer rs.deinit();
    var detail: ?[]const u8 = null;
    defer if (detail) |d| a.free(d);
    const ctx = ToolContext{ .allocator = a, .read_state = &rs, .error_detail = &detail };
    var dbuf: [256]u8 = undefined;
    const dir = tt.path(&dbuf, "ro-parent-5d2a");
    try std.testing.expect(pfs.mkdir(dir.ptr, 0o500) == 0);
    defer {
        _ = pfs.chmod(dir.ptr, 0o700);
        _ = pfs.rmdir(dir.ptr);
    }
    var pbuf: [256]u8 = undefined;
    const path = tt.path(&pbuf, "ro-parent-5d2a/sub/x.txt");
    const args = try writeArgsFor(a, path, "x");
    defer a.free(args);
    try std.testing.expectError(error.WriteError, execute(&ctx, args));
    try std.testing.expect(detail != null);
    try std.testing.expect(std.mem.indexOf(u8, detail.?, "permission denied") != null);
    try std.testing.expect(std.mem.indexOf(u8, detail.?, path) != null);
}

test "WriteTool ENOTDIR detail: a file as a path component" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var rs = read_state.ReadState.init(a);
    defer rs.deinit();
    var detail: ?[]const u8 = null;
    const ctx = ToolContext{ .allocator = a, .read_state = &rs, .error_detail = &detail };
    var fbuf: [256]u8 = undefined;
    const file = tt.path(&fbuf, "notdir-7b2d");
    {
        const fd = try pfs.openZ(file, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
        _ = pfs.close(fd);
    }
    defer pfs.unlinkPath(file.ptr) catch {};
    var pbuf: [256]u8 = undefined;
    const path = tt.path(&pbuf, "notdir-7b2d/child.txt");
    var abuf: [320]u8 = undefined;
    const args = try std.fmt.bufPrint(&abuf, "{{\"path\":\"{s}\",\"content\":\"x\"}}", .{path});
    try std.testing.expectError(error.WriteError, execute(&ctx, args));
    try std.testing.expect(detail != null);
    defer if (detail) |d| a.free(d);
    try std.testing.expect(std.mem.indexOf(u8, detail.?, "not a directory") != null);
}

test "WriteTool not-read-first rejects existing file" {
    const a = std.testing.allocator;
    var pbuf: [256]u8 = undefined;
    const path = tt.path(&pbuf, "write-mrf-test.txt");
    defer pfs.unlinkPath(path.ptr) catch {};
    // 先存在一个文件（外部创建）
    const fd = pfs.open(path.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o644));
    _ = pfs.write(fd, "old");
    _ = pfs.close(fd);

    var rs = @import("../core/read_state.zig").ReadState.init(a);
    defer rs.deinit();

    const ctx = ToolContext{ .allocator = a, .read_state = &rs };
    var abuf: [320]u8 = undefined;
    const args = try std.fmt.bufPrint(&abuf, "{{\"path\":\"{s}\",\"content\":\"new\"}}", .{path});
    try std.testing.expectError(error.NotRead, execute(&ctx, args));
}

test "comment preview checks Write and Edit before touching the file" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = tt.normalizeSlashes(buf[0..try tmp.dir.realPath(io, &buf)]);
    var ctx: ToolContext = .{ .allocator = a, .cwd_abs = root, .resolve_relative_paths = true, .preview = .all };
    const args =
        \\{"path":"code.py","content":"x = 1  # existing\n"}
    ;
    try std.testing.expectError(error.AddedCodeComment, execute(&ctx, args));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "code.py", .{}));
    ctx.preview = .none;
    a.free(try execute(&ctx, args));
    ctx.preview = .all;
    const edit = @import("edit.zig").execute;
    a.free(try edit(&ctx,
        \\{"file_path":"code.py","old_string":"x = 1","new_string":"x = 2"}
    ));
    try std.testing.expectError(error.AddedCodeComment, edit(&ctx,
        \\{"file_path":"code.py","old_string":"# existing","new_string":"# rewritten"}
    ));
    const bytes = try tmp.dir.readFileAlloc(io, "code.py", a, .limited(128));
    defer a.free(bytes);
    try std.testing.expectEqualStrings("x = 2  # existing\n", bytes);
}

test "WriteTool creating new file does not require read" {
    const a = std.testing.allocator;
    var pbuf: [256]u8 = undefined;
    const path = tt.path(&pbuf, "write-new-test.txt");
    pfs.unlinkPath(path.ptr) catch {}; // 确保不存在
    defer pfs.unlinkPath(path.ptr) catch {};

    var rs = @import("../core/read_state.zig").ReadState.init(a);
    defer rs.deinit();

    const ctx = ToolContext{ .allocator = a, .read_state = &rs };
    var abuf: [320]u8 = undefined;
    const args = try std.fmt.bufPrint(&abuf, "{{\"path\":\"{s}\",\"content\":\"hello\"}}", .{path});
    const result = try execute(&ctx, args);
    defer a.free(result);
    try std.testing.expect(std.mem.indexOf(u8, result, "\"success\":true") != null);
}

test "WriteTool stale file rejected" {
    const a = std.testing.allocator;
    var pbuf: [256]u8 = undefined;
    const path = tt.path(&pbuf, "write-stale-test.txt");
    defer pfs.unlinkPath(path.ptr) catch {};

    const fd = pfs.open(path.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o644));
    _ = pfs.write(fd, "v1");
    _ = pfs.close(fd);

    var rs = @import("../core/read_state.zig").ReadState.init(a);
    defer rs.deinit();
    // 手工记录一个假 mtime，模拟"读完后外部改了"
    try rs.record(path, 1, 2);

    const ctx = ToolContext{ .allocator = a, .read_state = &rs };
    var abuf: [320]u8 = undefined;
    const args = try std.fmt.bufPrint(&abuf, "{{\"path\":\"{s}\",\"content\":\"v2\"}}", .{path});
    try std.testing.expectError(error.StaleFile, execute(&ctx, args));
}

test "WriteTool null byte 路径拒绝(防 C 字符串截断)" {
    // write 路径经 unescapeString → JSON  还原成真 \0 → 归一化层 EmbeddedNullByte 拦截。
    // 防止 "/etc/passwd\0.txt" 被 openat 当成 "/etc/passwd" 静默写错文件。
    const ctx = testCtx();
    try std.testing.expectError(error.EmbeddedNullByte, execute(&ctx, "{\"file_path\":\"/tmp/x\\u0000evil\",\"content\":\"y\"}"));
}

test "WriteTool ~ 展开端到端" {
    // ~/file 应展开到 home 并写入。home 指向 test_tmp 的 per-pid 目录(已存在)。
    const a = std.testing.allocator;
    var seed: [256]u8 = undefined;
    _ = tt.path(&seed, "seed"); // 触发 test_tmp 建 /tmp/cc-zig-test-<pid> 目录
    var hbuf: [512]u8 = undefined;
    const home = tt.dir(&hbuf);
    var ctx = testCtx();
    ctx.home_dir = home;
    const r = try execute(&ctx, "{\"file_path\":\"~/tilde-write-test.txt\",\"content\":\"hello-tilde\"}");
    defer a.free(r);
    // 读回验证落盘到展开后的真实路径
    var pbuf: [256]u8 = undefined;
    const real = std.fmt.bufPrintZ(&pbuf, "{s}/tilde-write-test.txt", .{home}) catch unreachable;
    defer pfs.unlinkPath(real.ptr) catch {};
    const fd = pfs.open(real.ptr, .{ .ACCMODE = .RDONLY }, @as(std.c.mode_t, 0));
    try std.testing.expect(fd >= 0); // 文件存在 = ~ 已展开
    _ = pfs.close(fd);
}

// ── #121:UTF-8 路径必须落到精确的名字 ─────────────────────────────────────────
// Windows 窄字符 CRT(`_open`/`_mkdir`)会把 UTF-8 字节按 ANSI 代码页解码,`测试.txt` 落成乱码名;
// 存在性检查(宽字符 statPath)与实际写入看的是两个对象,must-read-first 因此失守。以下用例
// 全平台跑:POSIX 上 UTF-8 是原生编码,充当回归基线;Windows 原生 CI 是真正的证据。验证一律走
// std.Io(Windows 走 NT 宽字符 API)与 platform/dir 枚举,不用 pfs 自读自证。

const countEntriesNamed = @import("platform").test_support.countEntriesNamed;

test "WriteTool: a CJK path with CJK parent directories is created at exactly the requested names" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = tt.normalizeSlashes(root_buf[0..try tmp.dir.realPath(io, &root_buf)]);
    var rs = read_state.ReadState.init(a);
    defer rs.deinit();
    const ctx = ToolContext{ .allocator = a, .read_state = &rs };
    const args = try std.fmt.allocPrint(a, "{{\"file_path\":\"{s}/测试目录/子目录/测试.txt\",\"content\":\"你好\\n\"}}", .{root});
    defer a.free(args);
    const result = try execute(&ctx, args);
    defer a.free(result);
    try std.testing.expect(std.mem.indexOf(u8, result, "\"success\":true") != null);

    // 独立读回:内容落在精确名下。
    const bytes = try tmp.dir.readFileAlloc(io, "测试目录/子目录/测试.txt", a, .limited(64));
    defer a.free(bytes);
    try std.testing.expectEqualStrings("你好\n", bytes);
    // 三层各只有一个精确名的条目,没有乱码兄弟(父目录是 Write 自动建的)。
    const root_z = try a.dupeZ(u8, root);
    defer a.free(root_z);
    const l1 = try std.fmt.allocPrintSentinel(a, "{s}/测试目录", .{root}, 0);
    defer a.free(l1);
    const l2 = try std.fmt.allocPrintSentinel(a, "{s}/测试目录/子目录", .{root}, 0);
    defer a.free(l2);
    try std.testing.expectEqual(@as(usize, 1), try countEntriesNamed(root_z.ptr, "测试目录"));
    try std.testing.expectEqual(@as(usize, 1), try countEntriesNamed(l1.ptr, "子目录"));
    try std.testing.expectEqual(@as(usize, 1), try countEntriesNamed(l2.ptr, "测试.txt"));
}

test "WriteTool refuses to write replacement characters over a file that is not valid UTF-8" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const gbk = "# \xc5\xe4\xd6\xc3\xce\xc4\xbc\xfe\nname = \"\xd5\xc5\xc8\xfd\"\nvalue = 1\ncity = \xb1\xb1\xbe\xa9\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "conf.ini", .data = gbk });
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = tt.normalizeSlashes(root_buf[0..try tmp.dir.realPath(io, &root_buf)]);
    var rs = read_state.ReadState.init(a);
    defer rs.deinit();
    const ctx = ToolContext{ .allocator = a, .read_state = &rs };
    const read_args = try std.fmt.allocPrint(a, "{{\"file_path\":\"{s}/conf.ini\"}}", .{root});
    defer a.free(read_args);
    a.free(try @import("read.zig").execute(&ctx, read_args));

    const garbled = try std.fmt.allocPrint(a, "{{\"file_path\":\"{s}/conf.ini\",\"content\":\"# \\ufffd\\ufffd\\ufffd\\ufffd\\nname = \\\"\\ufffd\\ufffd\\\"\\nvalue = 2\\ncity = \\ufffd\\ufffd\\n\"}}", .{root});
    defer a.free(garbled);
    try std.testing.expectError(error.InvalidUtf8Rewrite, execute(&ctx, garbled));
    const kept = try tmp.dir.readFileAlloc(io, "conf.ini", a, .limited(256));
    defer a.free(kept);
    try std.testing.expectEqualStrings(gbk, kept);

    const converted = try std.fmt.allocPrint(a, "{{\"file_path\":\"{s}/conf.ini\",\"content\":\"city = \\u5317\\u4eac\\n\"}}", .{root});
    defer a.free(converted);
    a.free(try execute(&ctx, converted));
    const rewritten = try tmp.dir.readFileAlloc(io, "conf.ini", a, .limited(256));
    defer a.free(rewritten);
    try std.testing.expectEqualStrings("city = \u{5317}\u{4eac}\n", rewritten);
}

test "WriteTool: must-read-first still rejects an existing CJK-path file" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "测试.txt", .data = "old" }); // 外部(std.Io)创建,从未 Read
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = tt.normalizeSlashes(root_buf[0..try tmp.dir.realPath(io, &root_buf)]);
    var rs = read_state.ReadState.init(a);
    defer rs.deinit();
    const ctx = ToolContext{ .allocator = a, .read_state = &rs };
    const args = try std.fmt.allocPrint(a, "{{\"file_path\":\"{s}/测试.txt\",\"content\":\"new\"}}", .{root});
    defer a.free(args);
    try std.testing.expectError(error.NotRead, execute(&ctx, args));
    const kept = try tmp.dir.readFileAlloc(io, "测试.txt", a, .limited(16));
    defer a.free(kept);
    try std.testing.expectEqualStrings("old", kept);
}

test "WriteTool (Windows): the ANSI-decoded counterpart of a CJK path is never touched" {
    // 复现 #121 的覆盖场景:请求的 `测试.txt` 不存在,而它按进程 ANSI 代码页误解码出来的名字
    // (窄字符 CRT 实际会打开的那个)存在且可写。Write 必须新建请求的文件,旧文件一字不动。
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = tt.normalizeSlashes(root_buf[0..try tmp.dir.realPath(io, &root_buf)]);

    const intended = "测试.txt";
    var wide: [64]u16 = undefined;
    const wlen = MultiByteToWideChar(0, 0, intended.ptr, @intCast(intended.len), &wide, wide.len); // CP_ACP
    if (wlen <= 0) return error.TestUnexpectedResult;
    var mojibake_buf: [256]u8 = undefined;
    const mojibake = mojibake_buf[0..try std.unicode.utf16LeToUtf8(&mojibake_buf, wide[0..@intCast(wlen)])];
    if (std.mem.eql(u8, mojibake, intended)) return error.SkipZigTest; // 进程代码页已是 UTF-8:没有乱码对偶可测
    try tmp.dir.writeFile(io, .{ .sub_path = mojibake, .data = "keep" });

    var rs = read_state.ReadState.init(a);
    defer rs.deinit();
    const ctx = ToolContext{ .allocator = a, .read_state = &rs };
    const args = try std.fmt.allocPrint(a, "{{\"file_path\":\"{s}/{s}\",\"content\":\"new\"}}", .{ root, intended });
    defer a.free(args);
    const result = try execute(&ctx, args);
    defer a.free(result);
    try std.testing.expect(std.mem.indexOf(u8, result, "\"success\":true") != null);

    const kept = try tmp.dir.readFileAlloc(io, mojibake, a, .limited(16));
    defer a.free(kept);
    try std.testing.expectEqualStrings("keep", kept);
    const written = try tmp.dir.readFileAlloc(io, intended, a, .limited(16));
    defer a.free(written);
    try std.testing.expectEqualStrings("new", written);
}
extern "kernel32" fn MultiByteToWideChar(CodePage: u32, dwFlags: u32, lpMultiByteStr: [*]const u8, cbMultiByte: c_int, lpWideCharStr: ?[*]u16, cchWideChar: c_int) callconv(.winapi) c_int;

fn writeArgsFor(a: std.mem.Allocator, path: []const u8, content: []const u8) ![]u8 {
    return std.json.Stringify.valueAlloc(a, .{ .file_path = path, .content = content }, .{});
}

test "WriteTool refuses a target that resolves, at write time, to a path a deny rule or session protection covers" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;
    const permission = @import("metacodes-guard").permission_root;
    const settings_mod = @import("metacodes-guard").permission.settings;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "ws");
    try tmp.dir.createDirPath(io, "outside");
    try tmp.dir.createDirPath(io, "sessions/projects/abcd/0001");
    try tmp.dir.writeFile(io, .{ .sub_path = "sessions/projects/abcd/0001/meta.json", .data = "{}" });
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    const outside = try std.fs.path.join(a, &.{ root, "outside" });
    defer a.free(outside);
    const sessions = try std.fs.path.join(a, &.{ root, "sessions" });
    defer a.free(sessions);
    const meta = try std.fs.path.join(a, &.{ sessions, "projects", "abcd", "0001", "meta.json" });
    defer a.free(meta);
    try tmp.dir.symLink(io, outside, "ws/out", .{ .is_directory = true });
    try tmp.dir.symLink(io, meta, "ws/meta_link.json", .{});

    const deny_rule = try std.fmt.allocPrint(a, "Write(/{s}/**)", .{outside});
    defer a.free(deny_rule);
    var rules = try settings_mod.buildRuleSet(a, .{ .deny = &.{deny_rule} }, .{});
    defer rules.deinit();
    var pctx = permission.createContext(.default, a);
    pctx.settings = &rules;
    pctx.sessions_root_abs = sessions;
    const ctx = ToolContext{ .allocator = a, .permission_ctx = &pctx };

    const via_dir = try std.fs.path.join(a, &.{ root, "ws", "out", "planted.txt" });
    defer a.free(via_dir);
    const via_dir_args = try writeArgsFor(a, via_dir, "x");
    defer a.free(via_dir_args);
    try std.testing.expectError(error.PermissionDenied, execute(&ctx, via_dir_args));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "outside/planted.txt", .{}));

    const via_file = try std.fs.path.join(a, &.{ root, "ws", "meta_link.json" });
    defer a.free(via_file);
    const via_file_args = try writeArgsFor(a, via_file, "tampered");
    defer a.free(via_file_args);
    try std.testing.expectError(error.PermissionDenied, execute(&ctx, via_file_args));
    var keep_buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("{}", try tmp.dir.readFile(io, "sessions/projects/abcd/0001/meta.json", &keep_buf));
}

test "WriteTool looks again at write time and leaves every file the engine keeps in a session directory alone through a link" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const permission = @import("metacodes-guard").permission_root;
    const session = "sessions/projects/abcd/0123456789abcdef01234567";
    const engine = [_][]const u8{ "transcript.jsonl", "tool-observations.jsonl", "tool-observations.000001.jsonl", "tool-observations.r.moved.jsonl", "tool-observations.lock", "agentcore.checkpoint", "goal.json", "goal.anchor", "spans.jsonl", "tool-results/sha256/kept.blob" };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, session ++ "/tool-results/sha256");
    try tmp.dir.createDirPath(io, "ws");
    inline for (engine) |name| try tmp.dir.writeFile(io, .{ .sub_path = session ++ "/" ++ name, .data = "kept" });
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    const sessions = try std.fs.path.join(a, &.{ root, "sessions" });
    defer a.free(sessions);
    var pctx = permission.createContext(.bypass_permissions, a);
    pctx.sessions_root_abs = sessions;
    const ctx = ToolContext{ .allocator = a, .permission_ctx = &pctx };
    const dir = try std.fs.path.join(a, &.{ root, session });
    defer a.free(dir);
    try @import("platform").test_support.symlinkOrSkip(tmp.dir, io, dir, "ws/alias", .{ .is_directory = true });

    inline for (engine) |name| {
        errdefer std.debug.print("written: {s}\n", .{name});
        const path = try std.fs.path.join(a, &.{ root, "ws", "alias", name });
        defer a.free(path);
        const args = try writeArgsFor(a, path, "tampered");
        defer a.free(args);
        try std.testing.expectError(error.PermissionDenied, execute(&ctx, args));
        var kept: [16]u8 = undefined;
        try std.testing.expectEqualStrings("kept", try tmp.dir.readFile(io, session ++ "/" ++ name, &kept));
    }
    const near = try std.fs.path.join(a, &.{ root, session, "tool-observations.txt" });
    defer a.free(near);
    const near_args = try writeArgsFor(a, near, "mine");
    defer a.free(near_args);
    a.free(try execute(&ctx, near_args));
}

test "WriteTool looks again at write time in the earlier sessions root as in the shared one, through a link" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const permission = @import("metacodes-guard").permission_root;
    const earlier = "state/projects/abcd/0123456789abcdef01234567";
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, earlier);
    try tmp.dir.createDirPath(io, "ws");
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    const sessions = try std.fs.path.join(a, &.{ root, "shared" });
    defer a.free(sessions);
    const state = try std.fs.path.join(a, &.{ root, "state" });
    defer a.free(state);
    var pctx = permission.createContext(.bypass_permissions, a);
    pctx.sessions_root_abs = sessions;
    pctx.state_root_abs = state;
    const ctx = ToolContext{ .allocator = a, .permission_ctx = &pctx };
    const dir = try std.fs.path.join(a, &.{ root, earlier });
    defer a.free(dir);
    try @import("platform").test_support.symlinkOrSkip(tmp.dir, io, dir, "ws/alias", .{ .is_directory = true });
    for ([_][]const u8{ "transcript.jsonl", "notes.md" }, [_]bool{ false, true }) |name, allowed| {
        const path = try std.fs.path.join(a, &.{ root, "ws", "alias", name });
        defer a.free(path);
        const args = try writeArgsFor(a, path, "x");
        defer a.free(args);
        if (allowed) a.free(try execute(&ctx, args)) else try std.testing.expectError(error.PermissionDenied, execute(&ctx, args));
    }
}

test "WriteTool keeps writing through a link that points inside the workspace" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const permission = @import("metacodes-guard").permission_root;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "ws/sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/real.txt", .data = "old" });
    try @import("platform").test_support.symlinkOrSkip(tmp.dir, io, "real.txt", "ws/alias.txt", .{});
    try @import("platform").test_support.symlinkOrSkip(tmp.dir, io, "sub", "ws/linkdir", .{ .is_directory = true });
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    const ws = try std.fs.path.join(a, &.{ root, "ws" });
    defer a.free(ws);
    var pctx = permission.createContext(.accept_edits, a);
    pctx.match_ctx = .{ .cwd = ws, .project_root = ws, .alloc = a };
    const ctx = ToolContext{ .allocator = a, .permission_ctx = &pctx, .cwd_abs = ws, .resolve_relative_paths = true };

    const alias_args = try writeArgsFor(a, "alias.txt", "new");
    defer a.free(alias_args);
    const alias_result = try execute(&ctx, alias_args);
    defer a.free(alias_result);
    var real_buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("new", try tmp.dir.readFile(io, "ws/real.txt", &real_buf));
    var link_buf: [std.fs.max_path_bytes]u8 = undefined;
    try std.testing.expectEqualStrings("real.txt", link_buf[0..try tmp.dir.readLink(io, "ws/alias.txt", &link_buf)]);

    const nested = try std.fs.path.join(a, &.{ "linkdir", "made.txt" });
    defer a.free(nested);
    const nested_args = try writeArgsFor(a, nested, "made");
    defer a.free(nested_args);
    const nested_result = try execute(&ctx, nested_args);
    defer a.free(nested_result);
    var made_buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("made", try tmp.dir.readFile(io, "ws/sub/made.txt", &made_buf));
}

test "WriteTool creates files at the root of a drive mapped onto a directory, a trailing dot included" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;
    const process = @import("platform").process;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    const root_z = try a.dupeZ(u8, root);
    defer a.free(root_z);
    const letter = for ("ZYXWVUTSRQPONMLKJ") |candidate| {
        const probe = [_:0]u8{ candidate, ':', '\\' };
        if (!pfs.exists(&probe)) break candidate;
    } else return error.SkipZigTest;
    const drive = [_:0]u8{ letter, ':' };
    const mapped = try process.captureStdout(&.{ "subst.exe", &drive, root_z.ptr, null }, a, 10_000, 4096);
    a.free(mapped.stdout);
    a.free(mapped.stderr);
    try std.testing.expectEqual(@as(i32, 0), mapped.exit_code);
    defer if (process.captureStdout(&.{ "subst.exe", &drive, "/D", null }, a, 10_000, 4096)) |removed| {
        a.free(removed.stdout);
        a.free(removed.stderr);
    } else |_| {};

    const ctx = ToolContext{ .allocator = a };
    for ([_]struct { []const u8, []const u8 }{
        .{ "at-root.txt", "at-root.txt" },
        .{ "dotted.txt.", "dotted.txt" },
    }) |case| {
        const target = try std.fmt.allocPrint(a, "{s}\\{s}", .{ &drive, case[0] });
        defer a.free(target);
        const args = try writeArgsFor(a, target, "x");
        defer a.free(args);
        const result = try execute(&ctx, args);
        defer a.free(result);
        var got_buf: [8]u8 = undefined;
        try std.testing.expectEqualStrings("x", try tmp.dir.readFile(io, case[1], &got_buf));
    }
}

const NetworkDrive = struct {
    a: std.mem.Allocator,
    unc_root: []u8,
    drive: [2:0]u8,
    share_name: ?[:0]u8,

    fn map(a: std.mem.Allocator, root: []const u8) !NetworkDrive {
        if (root.len < 3 or root[1] != ':') return skip("temporary directory '{s}' is not on a drive letter", .{root});
        var share_name: ?[:0]u8 = null;
        errdefer if (share_name) |name| removeShare(a, name);
        const admin = try std.fmt.allocPrint(a, "\\\\localhost\\{c}$\\{s}", .{ root[0], root[3..] });
        const unc_root = if (existsPath(a, admin)) admin else shared: {
            a.free(admin);
            const name = try std.fmt.allocPrintSentinel(a, "mcunc{d}", .{@import("platform").process.currentPid()}, 0);
            const grant = std.fmt.allocPrintSentinel(a, "{s}={s}", .{ name, root }, 0) catch |err| {
                a.free(name);
                return err;
            };
            defer a.free(grant);
            runNet(a, &.{ "net.exe", "share", grant.ptr, "/GRANT:Everyone,FULL", null }) catch {
                a.free(name);
                return skip("neither the administrative share of drive {c} nor a temporary share is available", .{root[0]});
            };
            share_name = name;
            break :shared try std.fmt.allocPrint(a, "\\\\localhost\\{s}", .{name});
        };
        errdefer a.free(unc_root);
        if (!existsPath(a, unc_root)) return skip("'{s}' is not reachable", .{unc_root});
        const unc_z = try a.dupeZ(u8, unc_root);
        defer a.free(unc_z);
        const letter = for ("IHGFE") |candidate| {
            const probe = [_:0]u8{ candidate, ':', '\\' };
            if (pfs.exists(&probe)) continue;
            const candidate_drive = [2:0]u8{ candidate, ':' };
            runNet(a, &.{ "net.exe", "use", &candidate_drive, unc_z.ptr, "/persistent:no", null }) catch continue;
            break candidate;
        } else return skip("no drive letter from I: down to E: could be mapped onto '{s}'", .{unc_root});
        const drive = [2:0]u8{ letter, ':' };
        const mapped: NetworkDrive = .{ .a = a, .unc_root = unc_root, .drive = drive, .share_name = share_name };
        errdefer runNet(a, &.{ "net.exe", "use", &mapped.drive, "/delete", "/y", null }) catch {};
        const drive_root = [_:0]u8{ letter, ':', '\\' };
        var final_buf: [std.fs.max_path_bytes]u8 = undefined;
        const final = std.mem.span(pfs.finalPath(&drive_root, &final_buf) orelse return skip("{s} has no final path", .{&drive}));
        if (!std.mem.startsWith(u8, final, "\\\\")) return skip("{s} resolves to '{s}', not to a UNC path", .{ &drive, final });
        return mapped;
    }

    fn unmap(self: *NetworkDrive) void {
        runNet(self.a, &.{ "net.exe", "use", &self.drive, "/delete", "/y", null }) catch {};
        if (self.share_name) |name| removeShare(self.a, name);
        self.a.free(self.unc_root);
    }

    fn removeShare(a: std.mem.Allocator, name: [:0]u8) void {
        runNet(a, &.{ "net.exe", "share", name.ptr, "/delete", "/y", null }) catch {};
        a.free(name);
    }

    fn skip(comptime fmt: []const u8, args: anytype) error{SkipZigTest} {
        std.debug.print("network drive test skipped: " ++ fmt ++ "\n", args);
        return error.SkipZigTest;
    }

    fn existsPath(a: std.mem.Allocator, path: []const u8) bool {
        const z = a.dupeZ(u8, path) catch return false;
        defer a.free(z);
        return pfs.exists(z.ptr);
    }

    fn runNet(a: std.mem.Allocator, argv: []const ?[*:0]const u8) !void {
        const result = try @import("platform").process.capture(argv, a, .{ .timeout_ms = 30_000, .max_bytes = 16 << 10 });
        defer a.free(result.stdout);
        defer a.free(result.stderr);
        if (result.exit_code != 0) {
            std.debug.print("net.exe exited {d}: {s}{s}\n", .{ result.exit_code, result.stdout, result.stderr });
            return error.NetCommandFailed;
        }
    }
};

test "Write, ApplyPatch, Edit and NotebookEdit work on a network drive, and a write to its UNC path creates missing directories" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    var network = try NetworkDrive.map(a, root);
    defer network.unmap();
    const drive_root = try std.fmt.allocPrint(a, "{s}\\", .{&network.drive});
    defer a.free(drive_root);

    const server_end = std.mem.indexOfScalarPos(u8, network.unc_root, 2, '\\').?;
    const server_z = try a.dupeZ(u8, network.unc_root[0..server_end]);
    defer a.free(server_z);
    try std.testing.expect(pfs.mkdir(server_z.ptr, 0o755) != 0);
    try std.testing.expect(!pfs.lastErrnoIs(.EXIST));

    var rs = read_state.ReadState.init(a);
    defer rs.deinit();
    var detail: ?[]const u8 = null;
    defer if (detail) |d| a.free(d);
    const ctx = ToolContext{ .allocator = a, .read_state = &rs, .error_detail = &detail, .cwd_abs = drive_root };
    var got_buf: [256]u8 = undefined;

    const written = try std.fmt.allocPrint(a, "{s}w1\\w2\\new.txt", .{drive_root});
    defer a.free(written);
    const write_args = try writeArgsFor(a, written, "written");
    defer a.free(write_args);
    const write_out = try execute(&ctx, write_args);
    defer a.free(write_out);
    try std.testing.expectEqualStrings("written", try tmp.dir.readFile(io, "w1/w2/new.txt", &got_buf));

    const unc_target = try std.fmt.allocPrint(a, "{s}\\u1\\u2\\new.txt", .{network.unc_root});
    defer a.free(unc_target);
    const unc_fd = try filesystem.openForWrite(&ctx, "Write", unc_target, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644, true);
    const unc_written = pfs.write(unc_fd, "unc");
    _ = pfs.close(unc_fd);
    try std.testing.expectEqual(@as(isize, 3), unc_written);
    try std.testing.expectEqualStrings("unc", try tmp.dir.readFile(io, "u1/u2/new.txt", &got_buf));

    const patch = try std.fmt.allocPrint(a, "*** Begin Patch\n*** Add File: {s}p1\\p2\\added.txt\n+patched\n*** End Patch\n", .{drive_root});
    defer a.free(patch);
    const patch_args = try std.json.Stringify.valueAlloc(a, .{ .patch = patch }, .{});
    defer a.free(patch_args);
    const patched = try @import("apply_patch.zig").execute(&ctx, patch_args);
    defer a.free(patched);
    try std.testing.expectEqualStrings("patched\n", try tmp.dir.readFile(io, "p1/p2/added.txt", &got_buf));

    const existing = try std.fmt.allocPrint(a, "{s}w1\\w2\\new.txt", .{drive_root});
    defer a.free(existing);
    const read_args = try std.json.Stringify.valueAlloc(a, .{ .file_path = existing }, .{});
    defer a.free(read_args);
    const read_out = try @import("read.zig").execute(&ctx, read_args);
    a.free(read_out);
    const edit_args = try std.json.Stringify.valueAlloc(a, .{ .file_path = existing, .old_string = "written", .new_string = "edited" }, .{});
    defer a.free(edit_args);
    const edited = try @import("edit.zig").execute(&ctx, edit_args);
    defer a.free(edited);
    try std.testing.expectEqualStrings("edited", try tmp.dir.readFile(io, "w1/w2/new.txt", &got_buf));

    try tmp.dir.writeFile(io, .{
        .sub_path = "nb.ipynb",
        .data = "{\"cells\":[{\"cell_type\":\"code\",\"id\":\"c1\",\"metadata\":{},\"source\":\"x = 1\",\"outputs\":[],\"execution_count\":null}],\"metadata\":{},\"nbformat\":4,\"nbformat_minor\":5}",
    });
    const notebook = try std.fmt.allocPrint(a, "{s}nb.ipynb", .{drive_root});
    defer a.free(notebook);
    const nb_args = try std.json.Stringify.valueAlloc(a, .{ .notebook_path = notebook, .cell_id = "c1", .new_source = "x = 42" }, .{});
    defer a.free(nb_args);
    const nb_out = try @import("notebook_edit.zig").execute(&ctx, nb_args);
    defer a.free(nb_out);
    var nb_buf: [512]u8 = undefined;
    try std.testing.expect(std.mem.indexOf(u8, try tmp.dir.readFile(io, "nb.ipynb", &nb_buf), "x = 42") != null);
}

test "WriteTool writes when the file system reports no drive path, falls back to the volume and device names, and refuses with neither" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    defer pfs.volume_name_failures_for_test = .initEmpty();
    const Case = struct { failing: []const pfs.VolumeNameForm, name: []const u8, writes: bool };
    for ([_]Case{
        .{ .failing = &.{.dos}, .name = "no-drive.txt", .writes = true },
        .{ .failing = &.{ .dos, .guid }, .name = "device-only.txt", .writes = true },
        .{ .failing = &.{ .dos, .guid, .nt }, .name = "no-name.txt", .writes = false },
    }) |case| {
        pfs.volume_name_failures_for_test = .initMany(case.failing);
        var detail: ?[]const u8 = null;
        defer if (detail) |d| a.free(d);
        const ctx = ToolContext{ .allocator = a, .error_detail = &detail };
        const target = try std.fs.path.join(a, &.{ root, case.name });
        defer a.free(target);
        const args = try writeArgsFor(a, target, "x");
        defer a.free(args);
        if (case.writes) {
            const result = try execute(&ctx, args);
            defer a.free(result);
            var got_buf: [8]u8 = undefined;
            try std.testing.expectEqualStrings("x", try tmp.dir.readFile(io, case.name, &got_buf));
        } else {
            try std.testing.expectError(error.PermissionDenied, execute(&ctx, args));
            try std.testing.expect(std.mem.indexOf(u8, detail.?, case.name) != null);
            try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, case.name, .{}));
        }
    }
}

fn numberedLines(a: std.mem.Allocator, count: usize) ![]u8 {
    var body: std.ArrayList(u8) = .empty;
    errdefer body.deinit(a);
    for (1..count + 1) |i| try body.print(a, "r{d}\n", .{i});
    return body.toOwnedSlice(a);
}

const PartReadFixture = struct {
    tmp: std.testing.TmpDir,
    root_buf: [std.fs.max_path_bytes]u8 = undefined,
    rs: read_state.ReadState,
    detail: ?[]const u8 = null,

    fn init(self: *PartReadFixture, a: std.mem.Allocator, lines: usize) !void {
        self.* = .{ .tmp = std.testing.tmpDir(.{}), .rs = read_state.ReadState.init(a) };
        const body = try numberedLines(a, lines);
        defer a.free(body);
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "big.txt", .data = body });
    }

    fn deinit(self: *PartReadFixture, a: std.mem.Allocator) void {
        if (self.detail) |d| a.free(d);
        self.rs.deinit();
        self.tmp.cleanup();
    }

    fn ctx(self: *PartReadFixture, a: std.mem.Allocator) !ToolContext {
        const root = tt.normalizeSlashes(self.root_buf[0..try self.tmp.dir.realPath(std.testing.io, &self.root_buf)]);
        return .{ .allocator = a, .cwd_abs = root, .resolve_relative_paths = true, .read_state = &self.rs, .error_detail = &self.detail };
    }

    fn read(self: *PartReadFixture, a: std.mem.Allocator, args: []const u8) !void {
        const c = try self.ctx(a);
        a.free(try @import("read.zig").execute(&c, args));
    }

    fn lineCount(self: *PartReadFixture, a: std.mem.Allocator) !usize {
        const bytes = try self.tmp.dir.readFileAlloc(std.testing.io, "big.txt", a, .unlimited);
        defer a.free(bytes);
        return std.mem.count(u8, bytes, "\n");
    }
};

fn writeArgs(a: std.mem.Allocator, content: []const u8) ![]u8 {
    return std.json.Stringify.valueAlloc(a, .{ .file_path = "big.txt", .content = content }, .{});
}

test "Write refuses to replace a file that was only partly read and names the lines it did not read" {
    const a = std.testing.allocator;
    var fx: PartReadFixture = undefined;
    try fx.init(a, 3000);
    defer fx.deinit(a);

    try fx.read(a, "{\"file_path\":\"big.txt\"}");
    const shown = try numberedLines(a, 2000);
    defer a.free(shown);
    const args = try writeArgs(a, shown);
    defer a.free(args);
    const c = try fx.ctx(a);
    try std.testing.expectError(error.PartiallyRead, execute(&c, args));
    try std.testing.expect(std.mem.indexOf(u8, fx.detail.?, "lines 2001-3000") != null);
    try std.testing.expect(std.mem.indexOf(u8, fx.detail.?, "offset=2001") != null);
    try std.testing.expectEqual(@as(usize, 3000), try fx.lineCount(a));
}

test "Write replaces a partly read file once several Reads covered it from first line to last" {
    const a = std.testing.allocator;
    var fx: PartReadFixture = undefined;
    try fx.init(a, 3000);
    defer fx.deinit(a);

    try fx.read(a, "{\"file_path\":\"big.txt\",\"offset\":2001}");
    try fx.read(a, "{\"file_path\":\"big.txt\",\"offset\":1,\"limit\":1500}");
    const c = try fx.ctx(a);
    {
        const args = try writeArgs(a, "x\n");
        defer a.free(args);
        try std.testing.expectError(error.PartiallyRead, execute(&c, args));
        try std.testing.expect(std.mem.indexOf(u8, fx.detail.?, "lines 1501-2000") != null);
        a.free(fx.detail.?);
        fx.detail = null;
    }
    try fx.read(a, "{\"file_path\":\"big.txt\",\"offset\":1400,\"limit\":700}");
    const args = try writeArgs(a, "x\n");
    defer a.free(args);
    a.free(try execute(&c, args));
    try std.testing.expectEqual(@as(usize, 1), try fx.lineCount(a));
}

test "Write still creates new files, and Edit still changes a partly read file" {
    const a = std.testing.allocator;
    var fx: PartReadFixture = undefined;
    try fx.init(a, 30);
    defer fx.deinit(a);
    const c = try fx.ctx(a);

    a.free(try execute(&c, "{\"file_path\":\"fresh.txt\",\"content\":\"new\\n\"}"));
    try fx.read(a, "{\"file_path\":\"big.txt\",\"offset\":1,\"limit\":10}");
    a.free(try @import("edit.zig").execute(&c, "{\"file_path\":\"big.txt\",\"old_string\":\"r5\\n\",\"new_string\":\"five\\n\"}"));
    try std.testing.expectEqual(@as(usize, 30), try fx.lineCount(a));
    const args = try writeArgs(a, "x\n");
    defer a.free(args);
    try std.testing.expectError(error.PartiallyRead, execute(&c, args));
}

test "Write to a FIFO returns an error at once, whether or not reads are tracked" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    const fifo = try std.fs.path.joinZ(a, &.{ root, "pipe.txt" });
    defer a.free(fifo);
    try std.testing.expectEqual(@as(c_int, 0), pfs.makeFifo(fifo.ptr, 0o600));
    var rs = read_state.ReadState.init(a);
    defer rs.deinit();
    for ([_]?*read_state.ReadState{ &rs, null }) |tracked| {
        var detail: ?[]const u8 = null;
        defer if (detail) |d| a.free(d);
        const ctx: ToolContext = .{ .allocator = a, .cwd_abs = root, .resolve_relative_paths = true, .read_state = tracked, .error_detail = &detail };
        try std.testing.expectError(error.NotRegularFile, execute(&ctx, "{\"file_path\":\"pipe.txt\",\"content\":\"x\"}"));
        try std.testing.expect(std.mem.indexOf(u8, detail.?, "FIFO") != null);
    }
}

test "Write to an existing directory reports directory error before NotRead" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    try tmp.dir.createDirPath(std.testing.io, "adir");
    const dir_path = try std.fs.path.join(a, &.{ root, "adir" });
    defer a.free(dir_path);
    var rs = read_state.ReadState.init(a);
    defer rs.deinit();
    for ([_]?*read_state.ReadState{ &rs, null }) |tracked| {
        var detail: ?[]const u8 = null;
        defer if (detail) |d| a.free(d);
        const ctx: ToolContext = .{ .allocator = a, .cwd_abs = root, .resolve_relative_paths = true, .read_state = tracked, .error_detail = &detail };
        try std.testing.expectError(error.IsADirectory, execute(&ctx, "{\"file_path\":\"adir\",\"content\":\"x\"}"));
        const expected = try std.fmt.allocPrint(a, "'{s}' is a directory, not a file: pass the path of a file in it.", .{dir_path});
        defer a.free(expected);
        try std.testing.expectEqualStrings(expected, detail.?);
    }
}

test "Write reports NameTooLong for an overlong filename and PathTooLong for an overlong path" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    {
        const long_name = "b" ** 300;
        const args = try writeArgsFor(a, long_name, "x");
        defer a.free(args);
        var detail: ?[]const u8 = null;
        defer if (detail) |d| a.free(d);
        const ctx: ToolContext = .{ .allocator = a, .cwd_abs = root, .resolve_relative_paths = true, .error_detail = &detail };
        try std.testing.expectError(error.NameTooLong, execute(&ctx, args));
        try std.testing.expect(std.mem.indexOf(u8, detail.?, "ENAMETOOLONG") != null);
    }
    {
        const long_rel = "c" ** (std.fs.max_path_bytes + 64);
        const args = try writeArgsFor(a, long_rel, "x");
        defer a.free(args);
        var detail: ?[]const u8 = null;
        defer if (detail) |d| a.free(d);
        const ctx: ToolContext = .{ .allocator = a, .cwd_abs = root, .resolve_relative_paths = true, .error_detail = &detail };
        try std.testing.expectError(error.PathTooLong, execute(&ctx, args));
        try std.testing.expect(std.mem.indexOf(u8, detail.?, "path is too long") != null);
    }
}
