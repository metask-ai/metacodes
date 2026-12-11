//! L2 组件测试:transcript 持久化 → 加载/resume 往返(原零覆盖盲区)。
//!
//! 验证:Conversation 写 JSONL(Writer.flush)→ loadTranscript 重建 Conversation,
//! 消息数/角色/text 内容一致。覆盖 transcript.zig 的 flush + loadTranscript +
//! parseMessageLine 全链路。纯文件 IO,无网络/模型。

const std = @import("std");
const cc = @import("test_core");
const pfs = @import("platform").fs;

const Conversation = cc.conversation.Conversation;
const transcript = cc.transcript;

fn firstText(m: anytype) []const u8 {
    for (m.blocks) |b| switch (b) {
        .text => |t| return t,
        else => {},
    };
    return "";
}

test "L2 transcript: 写 → loadTranscript 往返,消息数/角色/text 一致" {
    const a = std.testing.allocator;

    // 隔离 HOME(Writer.init 写 $HOME/.metacodes/projects/<hash>/<sid>/)
    var home_buf: [512]u8 = undefined;
    const home = cc.util_fs.testing.perPidDir(&home_buf, "cc-zig-transcript-l2");
    _ = pfs.mkdir(home.ptr, 0o755);
    defer cc.util_fs.testing.rmrfBestEffort(home);

    // 1) 造一段对话
    var conv = Conversation.init(a);
    defer conv.deinit();
    try conv.appendText(.user, "first user msg");
    try conv.appendText(.assistant, "first assistant reply");
    try conv.appendText(.user, "second user msg");

    // 2) 写盘
    var writer = try transcript.Writer.init(a, "/some/cwd", .{ .path = home }, "claude-sonnet-4-20250514", transcript.genSessionId());
    const session_dir = try a.dupe(u8, writer.dir);
    defer a.free(session_dir);
    writer.flush(&conv);
    writer.deinit();

    // 3) loadTranscript 进全新 Conversation
    var loaded = Conversation.init(a);
    defer loaded.deinit();
    try transcript.loadTranscript(&loaded, session_dir, a);

    // 4) 断言往返一致
    try std.testing.expectEqual(@as(usize, 3), loaded.messages.items.len);
    try std.testing.expectEqual(cc.types_mod.MessageRole.user, loaded.messages.items[0].role);
    try std.testing.expectEqual(cc.types_mod.MessageRole.assistant, loaded.messages.items[1].role);
    try std.testing.expectEqual(cc.types_mod.MessageRole.user, loaded.messages.items[2].role);
    try std.testing.expectEqualStrings("first user msg", firstText(loaded.messages.items[0]));
    try std.testing.expectEqualStrings("first assistant reply", firstText(loaded.messages.items[1]));
    try std.testing.expectEqualStrings("second user msg", firstText(loaded.messages.items[2]));

    // 清理 session 目录
    var pbuf: [512]u8 = undefined;
    const tpath = std.fmt.bufPrintZ(&pbuf, "{s}/transcript.jsonl", .{session_dir}) catch return;
    pfs.unlinkPath(tpath.ptr) catch {};
    const mpath = std.fmt.bufPrintZ(&pbuf, "{s}/meta.json", .{session_dir}) catch return;
    pfs.unlinkPath(mpath.ptr) catch {};
}

test "L2 transcript: openExisting resume 续写不重复已刷盘消息" {
    const a = std.testing.allocator;
    var home_buf: [512]u8 = undefined;
    const home = cc.util_fs.testing.perPidDir(&home_buf, "cc-zig-transcript-l2b");
    _ = pfs.mkdir(home.ptr, 0o755);
    defer cc.util_fs.testing.rmrfBestEffort(home);

    // 第一段:写 2 条
    var conv = Conversation.init(a);
    defer conv.deinit();
    try conv.appendText(.user, "msg A");
    try conv.appendText(.assistant, "reply A");
    var w1 = try transcript.Writer.init(a, "/cwd", .{ .path = home }, "m", transcript.genSessionId());
    const dir = try a.dupe(u8, w1.dir);
    defer a.free(dir);
    w1.flush(&conv);
    w1.deinit();

    // resume:openExisting(already_flushed=2),再追加 1 条,flush 只写新增
    try conv.appendText(.user, "msg B");
    const w2_dir = try a.dupe(u8, dir);
    errdefer a.free(w2_dir);
    var w2 = try transcript.Writer.openExisting(a, w2_dir, "m", 2);
    w2.flush(&conv);
    w2.deinit();

    // 加载应得 3 条(不重复)
    var loaded = Conversation.init(a);
    defer loaded.deinit();
    try transcript.loadTranscript(&loaded, dir, a);
    try std.testing.expectEqual(@as(usize, 3), loaded.messages.items.len);
    try std.testing.expectEqualStrings("msg B", firstText(loaded.messages.items[2]));

    var pbuf: [512]u8 = undefined;
    pfs.unlinkPath((std.fmt.bufPrintZ(&pbuf, "{s}/transcript.jsonl", .{dir}) catch return).ptr) catch {};
    pfs.unlinkPath((std.fmt.bufPrintZ(&pbuf, "{s}/meta.json", .{dir}) catch return).ptr) catch {};
}

test "L2 transcript: arbitrary tool bytes cannot poison the JSONL resume path" {
    const a = std.testing.allocator;
    var home_buf: [512]u8 = undefined;
    const home = cc.util_fs.testing.perPidDir(&home_buf, "cc-zig-transcript-utf8-boundary");
    _ = pfs.mkdir(home.ptr, 0o755);
    defer cc.util_fs.testing.rmrfBestEffort(home);

    var conv = Conversation.init(a);
    defer conv.deinit();
    const dirty = [_]u8{ 'p', 'r', 'e', 'v', 0xe4, '`' };
    try conv.appendText(.user, &dirty);

    var writer = try transcript.Writer.init(a, "/cwd", .{ .path = home }, "m", transcript.genSessionId());
    const dir = try a.dupe(u8, writer.dir);
    defer a.free(dir);
    writer.flush(&conv);
    writer.deinit();

    var loaded = Conversation.init(a);
    defer loaded.deinit();
    try transcript.loadTranscript(&loaded, dir, a);
    try std.testing.expectEqualStrings("prev�`", firstText(loaded.messages.items[0]));

    var pbuf: [512]u8 = undefined;
    pfs.unlinkPath((std.fmt.bufPrintZ(&pbuf, "{s}/transcript.jsonl", .{dir}) catch return).ptr) catch {};
    pfs.unlinkPath((std.fmt.bufPrintZ(&pbuf, "{s}/meta.json", .{dir}) catch return).ptr) catch {};
}

test "L2 transcript: legacy invalid UTF-8 JSONL is repaired before resume" {
    const a = std.testing.allocator;
    var home_buf: [512]u8 = undefined;
    const home = cc.util_fs.testing.perPidDir(&home_buf, "cc-zig-transcript-legacy-repair");
    _ = pfs.mkdir(home.ptr, 0o755);
    defer cc.util_fs.testing.rmrfBestEffort(home);
    var writer = try transcript.Writer.init(a, "/cwd", .{ .path = home }, "m", transcript.genSessionId());
    const dir = try a.dupe(u8, writer.dir);
    defer a.free(dir);

    var path_buf: [512]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}/transcript.jsonl\x00", .{dir});
    const fd = pfs.open(@ptrCast(path.ptr), .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o600));
    try std.testing.expect(fd >= 0);
    const raw = "{\"role\":\"user\",\"blocks\":[{\"type\":\"text\",\"text\":\"prev\xe4`\"}]}\n";
    try std.testing.expectEqual(@as(isize, raw.len), pfs.write(fd, raw));
    _ = pfs.close(fd);
    defer writer.deinit();

    var loaded = Conversation.init(a);
    defer loaded.deinit();
    try std.testing.expectError(error.SessionLockFailed, transcript.loadTranscriptForResume(&loaded, home, a, &writer.session_lock));
    try transcript.loadTranscriptForResume(&loaded, dir, a, &writer.session_lock);
    try std.testing.expectEqualStrings("prev�`", firstText(loaded.messages.items[0]));

    // The repaired file is durable: a second load must not depend on the
    // in-memory recovery path.
    var loaded_again = Conversation.init(a);
    defer loaded_again.deinit();
    try transcript.loadTranscript(&loaded_again, dir, a);
    try std.testing.expectEqualStrings("prev�`", firstText(loaded_again.messages.items[0]));

    pfs.unlinkPath((std.fmt.bufPrintZ(&path_buf, "{s}/transcript.jsonl", .{dir}) catch return).ptr) catch {};
    pfs.unlinkPath((std.fmt.bufPrintZ(&path_buf, "{s}/transcript.jsonl.corrupt", .{dir}) catch return).ptr) catch {};
    pfs.unlinkPath((std.fmt.bufPrintZ(&path_buf, "{s}/meta.json", .{dir}) catch return).ptr) catch {};
}

test "L2 transcript: invalid UTF-8 in meta is repaired and remains listable" {
    const a = std.testing.allocator;
    var home_buf: [512]u8 = undefined;
    const home = cc.util_fs.testing.perPidDir(&home_buf, "cc-zig-transcript-meta-repair");
    _ = pfs.mkdir(home.ptr, 0o755);
    defer cc.util_fs.testing.rmrfBestEffort(home);
    var writer = try transcript.Writer.init(a, "/meta-repair-cwd", .{ .path = home }, "m", transcript.genSessionId());
    const dir = try a.dupe(u8, writer.dir);
    defer a.free(dir);
    writer.deinit();

    var path_buf: [512]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}/meta.json\x00", .{dir});
    const fd = pfs.open(@ptrCast(path.ptr), .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o600));
    try std.testing.expect(fd >= 0);
    const raw = "{\"model\":\"m\",\"last_modified_ns\":1,\"message_count\":0,\"title_guess\":\"bad\xe4`\"}\n";
    try std.testing.expectEqual(@as(isize, raw.len), pfs.write(fd, raw));
    _ = pfs.close(fd);

    const list = try transcript.listSessions("/meta-repair-cwd", .{ .path = home }, a);
    defer transcript.freeSessionList(list, a);
    try std.testing.expectEqual(@as(usize, 1), list.len);
    try std.testing.expectEqualStrings("bad�`", list[0].title);
    try std.testing.expect(std.unicode.utf8ValidateSlice(list[0].title));

    pfs.unlinkPath((std.fmt.bufPrintZ(&path_buf, "{s}/meta.json", .{dir}) catch return).ptr) catch {};
    pfs.unlinkPath((std.fmt.bufPrintZ(&path_buf, "{s}/meta.json.corrupt", .{dir}) catch return).ptr) catch {};
    pfs.unlinkPath((std.fmt.bufPrintZ(&path_buf, "{s}/transcript.jsonl", .{dir}) catch return).ptr) catch {};
}

test "L2 transcript: torn final JSONL record is atomically discarded" {
    const a = std.testing.allocator;
    var home_buf: [512]u8 = undefined;
    const home = cc.util_fs.testing.perPidDir(&home_buf, "cc-zig-transcript-torn-tail");
    _ = pfs.mkdir(home.ptr, 0o755);
    defer cc.util_fs.testing.rmrfBestEffort(home);
    var writer = try transcript.Writer.init(a, "/cwd", .{ .path = home }, "m", transcript.genSessionId());
    const dir = try a.dupe(u8, writer.dir);
    defer a.free(dir);

    var path_buf: [512]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}/transcript.jsonl\x00", .{dir});
    const fd = pfs.open(@ptrCast(path.ptr), .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o600));
    try std.testing.expect(fd >= 0);
    const complete = "{\"role\":\"user\",\"blocks\":[{\"type\":\"text\",\"text\":\"kept\"}]}\n";
    const torn = "{\"role\":\"assistant\",\"blocks\":[{\"type\":\"text\",\"text\":\"partial";
    try std.testing.expectEqual(@as(isize, complete.len), pfs.write(fd, complete));
    try std.testing.expectEqual(@as(isize, torn.len), pfs.write(fd, torn));
    _ = pfs.close(fd);
    defer writer.deinit();

    var loaded = Conversation.init(a);
    defer loaded.deinit();
    try transcript.loadTranscriptForResume(&loaded, dir, a, &writer.session_lock);
    try std.testing.expectEqual(@as(usize, 1), loaded.len());
    try std.testing.expectEqualStrings("kept", firstText(loaded.messages.items[0]));

    // The repaired file is durable and the original torn bytes are retained as
    // evidence. A second load must see the same complete prefix.
    var loaded_again = Conversation.init(a);
    defer loaded_again.deinit();
    try transcript.loadTranscript(&loaded_again, dir, a);
    try std.testing.expectEqual(@as(usize, 1), loaded_again.len());

    var repaired_buf: [512]u8 = undefined;
    const repaired_path = try std.fmt.bufPrint(&repaired_buf, "{s}/transcript.jsonl", .{dir});
    const repaired = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, repaired_path, a, .limited(4096));
    defer a.free(repaired);
    try std.testing.expectEqualStrings(complete, repaired);
    const backup_path = try std.fmt.bufPrint(&repaired_buf, "{s}/transcript.jsonl.corrupt", .{dir});
    const backup = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, backup_path, a, .limited(4096));
    defer a.free(backup);
    try std.testing.expectEqualStrings(complete ++ torn, backup);

    pfs.unlinkPath((std.fmt.bufPrintZ(&path_buf, "{s}/transcript.jsonl", .{dir}) catch return).ptr) catch {};
    pfs.unlinkPath((std.fmt.bufPrintZ(&path_buf, "{s}/transcript.jsonl.corrupt", .{dir}) catch return).ptr) catch {};
    pfs.unlinkPath((std.fmt.bufPrintZ(&path_buf, "{s}/meta.json", .{dir}) catch return).ptr) catch {};
}

test "L2 transcript R2/F1回归: /retry 回卷后 flush 全量重写,resume 不复活被丢弃回合" {
    // 缺陷形态:Writer.flushed_count 单调 + O_APPEND——回卷(4→3)再重生成(→4)后
    // flush 无事可写,盘上仍是回卷前的旧第 4 条;loadTranscript 复活被丢弃的回合、
    // 丢掉重生成的回合。修复:conversation.shrink_epoch 变更 → Writer 原子全量重写。
    const a = std.testing.allocator;
    var home_buf: [512]u8 = undefined;
    const home = cc.util_fs.testing.perPidDir(&home_buf, "cc-zig-transcript-l2-retry");
    _ = pfs.mkdir(home.ptr, 0o755);
    defer cc.util_fs.testing.rmrfBestEffort(home);

    var conv = Conversation.init(a);
    defer conv.deinit();
    try conv.appendText(.user, "q1");
    try conv.appendText(.assistant, "a1");
    try conv.appendText(.user, "q2");
    try conv.appendText(.assistant, "a2-stale"); // 将被 /retry 丢弃的旧回合

    var writer = try transcript.Writer.init(a, "/some/cwd", .{ .path = home }, "claude-sonnet-4-20250514", transcript.genSessionId());
    const dir = try a.dupe(u8, writer.dir);
    defer a.free(dir);
    writer.flush(&conv); // 盘上 4 条(含 a2-stale)

    // /retry 语义:回卷到最后一条 user(q2,idx=2),重生成新回合 → 长度又回到 4。
    conv.rollbackForRetry(2);
    try conv.appendText(.assistant, "a2-regenerated");
    writer.flush(&conv);
    writer.deinit();

    var loaded = Conversation.init(a);
    defer loaded.deinit();
    try transcript.loadTranscript(&loaded, dir, a);
    try std.testing.expectEqual(@as(usize, 4), loaded.messages.items.len);
    try std.testing.expectEqualStrings("a2-regenerated", firstText(loaded.messages.items[3]));
    // 旧回合绝不能复活。
    for (loaded.messages.items) |m| {
        try std.testing.expect(std.mem.indexOf(u8, firstText(m), "a2-stale") == null);
    }

    var pbuf: [512]u8 = undefined;
    pfs.unlinkPath((std.fmt.bufPrintZ(&pbuf, "{s}/transcript.jsonl", .{dir}) catch return).ptr) catch {};
    pfs.unlinkPath((std.fmt.bufPrintZ(&pbuf, "{s}/meta.json", .{dir}) catch return).ptr) catch {};
}

const FIXTURE_V1_LEGACY_META = @embedFile("../fixtures/saved_sessions/v1_legacy/meta.json");
const FIXTURE_V1_LEGACY_TRANSCRIPT = @embedFile("../fixtures/saved_sessions/v1_legacy/transcript.jsonl");
const FIXTURE_V1_EXT_META = @embedFile("../fixtures/saved_sessions/v1_extensions/meta.json");
const FIXTURE_V1_EXT_TRANSCRIPT = @embedFile("../fixtures/saved_sessions/v1_extensions/transcript.jsonl");
const FIXTURE_V2_FUTURE_META = @embedFile("../fixtures/saved_sessions/v2_future/meta.json");
const FIXTURE_V2_FUTURE_TRANSCRIPT = @embedFile("../fixtures/saved_sessions/v2_future/transcript.jsonl");

fn writeSessionFixture(a: std.mem.Allocator, dir: []const u8, meta_bytes: []const u8, transcript_bytes: []const u8) !void {
    try cc.util_fs.mkdirParents(dir);
    const meta_path = try std.fmt.allocPrintSentinel(a, "{s}/meta.json", .{dir}, 0);
    defer a.free(meta_path);
    const transcript_path = try std.fmt.allocPrintSentinel(a, "{s}/transcript.jsonl", .{dir}, 0);
    defer a.free(transcript_path);
    const mfd = pfs.open(meta_path.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o600));
    try std.testing.expect(mfd >= 0);
    defer _ = pfs.close(mfd);
    try std.testing.expectEqual(@as(isize, @intCast(meta_bytes.len)), pfs.write(mfd, meta_bytes));
    const tfd = pfs.open(transcript_path.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o600));
    try std.testing.expect(tfd >= 0);
    defer _ = pfs.close(tfd);
    try std.testing.expectEqual(@as(isize, @intCast(transcript_bytes.len)), pfs.write(tfd, transcript_bytes));
}

fn readFileExact(a: std.mem.Allocator, dir: []const u8, name: []const u8) ![]u8 {
    const path = try std.fmt.allocPrint(a, "{s}/{s}", .{ dir, name });
    defer a.free(path);
    return std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, a, .limited(1024 * 1024));
}

fn countDirEntries(dir_path: []const u8) !usize {
    var d = try std.Io.Dir.openDirAbsolute(std.testing.io, dir_path, .{ .iterate = true });
    defer d.close(std.testing.io);
    var it = d.iterate();
    var count: usize = 0;
    while (try it.next(std.testing.io)) |_| count += 1;
    return count;
}

test "L2 saved-session contract: legacy pre-format_version fixture restores as format 1 and records version metadata on write" {
    const a = std.testing.allocator;
    var home_buf: [512]u8 = undefined;
    const home = cc.util_fs.testing.perPidDir(&home_buf, "cc-zig-compat-legacy");
    _ = pfs.mkdir(home.ptr, 0o755);
    defer cc.util_fs.testing.rmrfBestEffort(home);

    const cwd = "/compat/legacy-ws";
    const sid = cc.session_id.SessionId.fromSlice("aa11bb22cc33dd44ee55ff66").?;
    const dir = try transcript.sessionDir(a, .{ .path = home }, cwd, sid);
    defer a.free(dir);
    try writeSessionFixture(a, dir, FIXTURE_V1_LEGACY_META, FIXTURE_V1_LEGACY_TRANSCRIPT);

    const info = try transcript.readFormatInfo(dir, a);
    defer info.deinit(a);
    try std.testing.expectEqual(@as(u32, 1), info.format_version);
    try std.testing.expectEqualStrings("", info.writer_product);
    try std.testing.expectEqualStrings("", info.kernel_version);

    const listed = try transcript.listSessions(cwd, .{ .path = home }, a);
    defer transcript.freeSessionList(listed, a);
    try std.testing.expectEqual(@as(usize, 1), listed.len);
    try std.testing.expectEqual(@as(u32, 1), listed[0].format_version);
    try std.testing.expectEqualStrings("Legacy saved session", listed[0].title);

    var conv = Conversation.init(a);
    defer conv.deinit();
    try transcript.loadTranscript(&conv, dir, a);
    try std.testing.expectEqual(@as(usize, 4), conv.len());
    try std.testing.expect(conv.messages.items[0].origin == .participant);
    try std.testing.expect(conv.messages.items[2].origin == .host);
    try std.testing.expectEqualStrings("Legacy answer ready", firstText(conv.messages.items[3]));

    const writer_dir = try a.dupe(u8, dir);
    var writer = try transcript.Writer.openExisting(a, writer_dir, "claude-sonnet-4-20250514", conv.len());
    defer writer.deinit();
    try conv.appendText(.user, "new turn after legacy restore");
    writer.flush(&conv);

    const updated_info = try transcript.readFormatInfo(dir, a);
    defer updated_info.deinit(a);
    try std.testing.expectEqual(transcript.FORMAT_VERSION, updated_info.format_version);
    try std.testing.expectEqualStrings("metacodes", updated_info.writer_product);
    try std.testing.expectEqualStrings(cc.version.semver, updated_info.kernel_version);

    var reloaded = Conversation.init(a);
    defer reloaded.deinit();
    try transcript.loadTranscript(&reloaded, dir, a);
    try std.testing.expectEqual(@as(usize, 5), reloaded.len());
    try std.testing.expectEqualStrings("new turn after legacy restore", firstText(reloaded.messages.items[4]));
}

test "L2 saved-session contract: v1 extensions survive append, compaction, and rewind while provider projection filters unknown blocks" {
    const a = std.testing.allocator;
    var home_buf: [512]u8 = undefined;
    const home = cc.util_fs.testing.perPidDir(&home_buf, "cc-zig-compat-ext");
    _ = pfs.mkdir(home.ptr, 0o755);
    defer cc.util_fs.testing.rmrfBestEffort(home);

    const cwd = "/compat/ext-ws";
    const sid = cc.session_id.SessionId.fromSlice("11223344556677889900aabb").?;
    const dir = try transcript.sessionDir(a, .{ .path = home }, cwd, sid);
    defer a.free(dir);
    try writeSessionFixture(a, dir, FIXTURE_V1_EXT_META, FIXTURE_V1_EXT_TRANSCRIPT);

    var conv = Conversation.init(a);
    defer conv.deinit();
    try transcript.loadTranscript(&conv, dir, a);
    try std.testing.expectEqual(@as(usize, 4), conv.len());
    try std.testing.expectEqualStrings("automation_bot", conv.messages.items[1].unknown_origin);

    var api_arena = std.heap.ArenaAllocator.init(a);
    defer api_arena.deinit();
    var api_msgs = std.ArrayList(cc.types_mod.ApiMessage).empty;
    for (conv.messages.items) |m| try cc.kernel_loop.appendHistoryMessage(&api_msgs, api_arena.allocator(), m);
    try std.testing.expectEqual(@as(usize, 4), api_msgs.items.len);
    try std.testing.expectEqual(@as(usize, 1), api_msgs.items[0].content.len);
    try std.testing.expectEqual(@as(usize, 1), api_msgs.items[1].content.len);
    try std.testing.expectEqual(@as(usize, 1), api_msgs.items[3].content.len);

    const writer_dir = try a.dupe(u8, dir);
    var writer = try transcript.Writer.openExisting(a, writer_dir, "claude-sonnet-4-20250514", conv.len());
    defer writer.deinit();

    try conv.appendText(.user, "appended question");
    try conv.appendText(.assistant, "appended answer");
    writer.flush(&conv);

    {
        const raw_t = try readFileExact(a, dir, "transcript.jsonl");
        defer a.free(raw_t);
        const raw_m = try readFileExact(a, dir, "meta.json");
        defer a.free(raw_m);
        try std.testing.expect(std.mem.indexOf(u8, raw_m, "\"workspace_label\":\"demo-ws\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, raw_m, "\"future_meta\":{\"flags\":[true,false],\"rev\":7}") != null);
        try std.testing.expect(std.mem.indexOf(u8, raw_m, "\"writer_product\":\"metacodes\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, raw_t, "\"trace_id\":\"tr-v1-01\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, raw_t, "\"audio_clip\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, raw_t, "\"citation\":{\"source\":\"doc.md\",\"line\":12}") != null);
        try std.testing.expect(std.mem.indexOf(u8, raw_t, "\"origin\":\"automation_bot\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, raw_t, "\"citation_card\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, raw_t, "\"telemetry_badge\"") != null);
    }

    try conv.restoreCompactState(2, "compacted v1 summary");
    writer.flush(&conv);

    {
        const raw_t = try readFileExact(a, dir, "transcript.jsonl");
        defer a.free(raw_t);
        const raw_m = try readFileExact(a, dir, "meta.json");
        defer a.free(raw_m);
        try std.testing.expect(std.mem.indexOf(u8, raw_m, "\"compact_boundary\":2") != null);
        try std.testing.expect(std.mem.indexOf(u8, raw_m, "\"workspace_label\":\"demo-ws\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, raw_m, "\"future_meta\":{\"flags\":[true,false],\"rev\":7}") != null);
        try std.testing.expect(std.mem.indexOf(u8, raw_t, "\"audio_clip\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, raw_t, "\"citation_card\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, raw_t, "\"telemetry_badge\"") != null);
    }

    conv.rollbackForRetry(2);
    try conv.appendText(.assistant, "rewound replacement");
    writer.flush(&conv);

    {
        const raw_t = try readFileExact(a, dir, "transcript.jsonl");
        defer a.free(raw_t);
        const raw_m = try readFileExact(a, dir, "meta.json");
        defer a.free(raw_m);
        try std.testing.expect(std.mem.indexOf(u8, raw_m, "\"workspace_label\":\"demo-ws\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, raw_m, "\"future_meta\":{\"flags\":[true,false],\"rev\":7}") != null);
        try std.testing.expect(std.mem.indexOf(u8, raw_t, "\"trace_id\":\"tr-v1-01\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, raw_t, "\"ext_tags\":[\"alpha\",\"beta\"]") != null);
        try std.testing.expect(std.mem.indexOf(u8, raw_t, "\"citation\":{\"source\":\"doc.md\",\"line\":12}") != null);
        try std.testing.expect(std.mem.indexOf(u8, raw_t, "\"audio_clip\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, raw_t, "\"origin\":\"automation_bot\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, raw_t, "\"citation_card\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, raw_t, "\"server_hint\":{\"tier\":\"fast\"}") != null);
        try std.testing.expect(std.mem.indexOf(u8, raw_t, "\"client_seq\":2") != null);
        try std.testing.expect(std.mem.indexOf(u8, raw_t, "\"telemetry_badge\"") == null);
    }

    var reloaded = Conversation.init(a);
    defer reloaded.deinit();
    try transcript.loadTranscript(&reloaded, dir, a);
    try std.testing.expectEqual(@as(usize, 4), reloaded.len());
    try std.testing.expectEqualStrings("automation_bot", reloaded.messages.items[1].unknown_origin);
    try std.testing.expectEqualStrings("rewound replacement", firstText(reloaded.messages.items[3]));
}

test "L2 saved-session contract: future format_version allows list, read, and export while refusing write with zero disk mutations" {
    const a = std.testing.allocator;
    var home_buf: [512]u8 = undefined;
    const home = cc.util_fs.testing.perPidDir(&home_buf, "cc-zig-compat-future");
    _ = pfs.mkdir(home.ptr, 0o755);
    defer cc.util_fs.testing.rmrfBestEffort(home);

    const cwd = "/compat/future-ws";
    const sid = cc.session_id.SessionId.fromSlice("fedcba9876543210fedcba98").?;
    const dir = try transcript.sessionDir(a, .{ .path = home }, cwd, sid);
    defer a.free(dir);
    try writeSessionFixture(a, dir, FIXTURE_V2_FUTURE_META, FIXTURE_V2_FUTURE_TRANSCRIPT);

    const listed = try transcript.listSessions(cwd, .{ .path = home }, a);
    defer transcript.freeSessionList(listed, a);
    try std.testing.expectEqual(@as(usize, 1), listed.len);
    try std.testing.expectEqual(@as(u32, 2), listed[0].format_version);
    try std.testing.expectEqualStrings("metacodes", listed[0].writer_product);
    try std.testing.expectEqualStrings("2.0.0", listed[0].kernel_version);

    var conv = Conversation.init(a);
    defer conv.deinit();
    try transcript.loadTranscript(&conv, dir, a);
    try std.testing.expectEqual(@as(usize, 2), conv.len());
    try std.testing.expectEqualStrings("future v2 question", firstText(conv.messages.items[0]));

    var bundle = try cc.session_bundle.collect(a, dir);
    defer bundle.deinit(a);
    try std.testing.expect(bundle.has(cc.session_bundle.meta_name));
    try std.testing.expect(bundle.has(cc.session_bundle.transcript_name));

    try std.testing.expectError(
        error.UnsupportedTranscriptFormat,
        transcript.Writer.init(a, cwd, .{ .path = home }, "m", sid),
    );
    const open_dir = try a.dupe(u8, dir);
    errdefer a.free(open_dir);
    try std.testing.expectError(
        error.UnsupportedTranscriptFormat,
        transcript.Writer.openExisting(a, open_dir, "m", 2),
    );
    a.free(open_dir);

    const t_path = try std.fmt.allocPrint(a, "{s}/transcript.jsonl", .{dir});
    defer a.free(t_path);
    try std.testing.expectError(
        error.UnsupportedTranscriptFormat,
        cc.session_bundle.restore(a, .{ .path = home }, cwd, t_path, "rep-v2"),
    );

    try std.testing.expectEqual(@as(usize, 2), try countDirEntries(dir));
    const after_meta = try readFileExact(a, dir, "meta.json");
    defer a.free(after_meta);
    const after_transcript = try readFileExact(a, dir, "transcript.jsonl");
    defer a.free(after_transcript);
    try std.testing.expectEqualStrings(FIXTURE_V2_FUTURE_META, after_meta);
    try std.testing.expectEqualStrings(FIXTURE_V2_FUTURE_TRANSCRIPT, after_transcript);
}
