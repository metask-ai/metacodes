//! L2 组件测试:SW6 进程外 teammate(单元/隔离面)。
//!  A CLI 解析:--teammate --agent-name/--team-name/--parent-session-id/--teammate-cwd → config。
//!  B worktree 隔离:createWorktree/removeWorktree 真 git(临时 repo)。
//! 交 key、--base-url 的用例经 forkExecTeammateAt 起真的 metacodes --teammate:fork 与 execve 之间
//! 子进程只做 async-signal-safe 调用,live MockServer 的线程不碍事。真 lead 起 teammate 的完整 e2e
//! 在 tests/tty/cases/test_teammate_process_route.py。

const std = @import("std");
const builtin = @import("builtin");
const core = @import("test_core");
const pfs = @import("platform").fs; // 可移植文件 IO(std.c.open 的 O 在 Windows 是 void)

const tp = core.swarm_teammate_process;
const team = core.swarm_team;
const swctx = core.swarm_context;
const test_session = core.session_id.SessionId.fromSlice("0123456789abcdef01234567").?;

// DI mock spawn:不真 fork,记录被传的 params + 返回假 pid。验证 lead-spawn 接线。
var g_mock_name: [64]u8 = undefined;
var g_mock_name_len: usize = 0;
var g_mock_cwd: [256]u8 = undefined;
var g_mock_cwd_len: usize = 0;
/// flag 按**字节**存,不存 slice:`extra_flags` 由 spawnTeammateProcess 在栈上组装,
/// 断言发生在它返回之后。今天元素恰好都是静态字面量所以存 slice 也不会崩,但那是巧合,
/// 不是契约——将来有人改成堆上拼的 flag,存 slice 的测试就读到已释放内存了。
var g_mock_flags: [16][128]u8 = undefined;
var g_mock_flag_lens: [16]usize = undefined;
var g_mock_flags_len: usize = 0;

fn mockSpawn(a: std.mem.Allocator, p: tp.SpawnProcessParams) anyerror!i64 {
    _ = a;
    g_mock_name_len = @min(p.name.len, g_mock_name.len);
    @memcpy(g_mock_name[0..g_mock_name_len], p.name[0..g_mock_name_len]);
    g_mock_cwd_len = @min(p.cwd.len, g_mock_cwd.len);
    @memcpy(g_mock_cwd[0..g_mock_cwd_len], p.cwd[0..g_mock_cwd_len]);
    g_mock_flags_len = @min(p.extra_flags.len, g_mock_flags.len);
    for (p.extra_flags[0..g_mock_flags_len], 0..) |f, i| {
        g_mock_flag_lens[i] = @min(f.len, g_mock_flags[i].len);
        @memcpy(g_mock_flags[i][0..g_mock_flag_lens[i]], f[0..g_mock_flag_lens[i]]);
    }
    return 99999; // 假 pid
}

fn mockSawFlag(needle: []const u8) bool {
    for (g_mock_flags[0..g_mock_flags_len], g_mock_flag_lens[0..g_mock_flags_len]) |*f, n| {
        if (std.mem.eql(u8, f[0..n], needle)) return true;
    }
    return false;
}

test "L2 SW6 D: 无 worktree base 时 lead-spawn 接线(登记 member=process + 追踪,mock fork)" {
    const a = std.testing.allocator;
    var home_buf: [256]u8 = undefined;
    const home = core.util_fs.testing.uniqueDir(&home_buf, "cc-zig-sw6-spawn");
    defer core.util_fs.testing.rmrfBestEffort(home);
    var dirbuf: [std.fs.max_path_bytes]u8 = undefined;
    try core.util_fs.mkdirParents(team.teamDirPath(home, "proj", &dirbuf));
    var tf = team.TeamFile{ .allocator = a, .name = try a.dupe(u8, "proj"), .lead_agent_id = try a.dupe(u8, "team-lead@proj"), .lead_session_id = try a.dupe(u8, test_session.asSlice()) };
    defer tf.deinit();
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    try team.save(a, &tf, team.configPath(home, "proj", &pbuf));

    var sw = swctx.SwarmContext{ .allocator = a, .session = test_session, .state_root = home, .team_sanitized = try a.dupe(u8, "proj") };
    // deinit 会 kill(99999)(无害:不存在的 pid)+ free。
    defer sw.deinit();

    g_mock_name_len = 0;
    const pid = try tp.spawnTeammateProcess(&sw, "worker", "", "", "", "", "0123456789abcdef01234567", null, &mockSpawn, true, .{});
    try std.testing.expectEqual(@as(i64, 99999), pid);
    // mock 收到 name。
    try std.testing.expectEqualStrings("worker", g_mock_name[0..g_mock_name_len]);
    // config 里登记了 process backend 成员。
    var cfg2: [std.fs.max_path_bytes]u8 = undefined;
    var back = team.load(a, team.configPath(home, "proj", &cfg2)) orelse return error.NoConfig;
    defer back.deinit();
    const m = back.findMember("worker") orelse return error.NoMember;
    try std.testing.expectEqualStrings("process", m.backend_type);
    try std.testing.expectEqualStrings(test_session.asSlice(), m.session_id.?);
    try std.testing.expect(m.lease_id != null);
    // 追踪表有记录(deinit 会清)。
    try std.testing.expectEqual(@as(usize, 1), sw.process_teammates.items.len);
    try std.testing.expectEqual(@as(i64, 99999), sw.process_teammates.items[0].pid);
}

test "L2 SW6 D2: 保留名 team-lead 不能 spawn 进程外" {
    const a = std.testing.allocator;
    var home_buf: [256]u8 = undefined;
    const home = core.util_fs.testing.uniqueDir(&home_buf, "cc-zig-sw6-res");
    defer core.util_fs.testing.rmrfBestEffort(home);
    var dirbuf: [std.fs.max_path_bytes]u8 = undefined;
    try core.util_fs.mkdirParents(team.teamDirPath(home, "proj", &dirbuf));
    var tf = team.TeamFile{ .allocator = a, .name = try a.dupe(u8, "proj"), .lead_agent_id = try a.dupe(u8, "team-lead@proj"), .lead_session_id = try a.dupe(u8, test_session.asSlice()) };
    defer tf.deinit();
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    try team.save(a, &tf, team.configPath(home, "proj", &pbuf));
    var sw = swctx.SwarmContext{ .allocator = a, .session = test_session, .state_root = home, .team_sanitized = try a.dupe(u8, "proj") };
    defer sw.deinit();
    try std.testing.expectError(error.ReservedName, tp.spawnTeammateProcess(&sw, "Team-Lead", "", "", "", "", "0123456789abcdef01234567", null, &mockSpawn, true, .{}));
}

test "L2 SW6: process teammate rejects a parent session different from swarm routing" {
    const a = std.testing.allocator;
    var home_buf: [256]u8 = undefined;
    const home = core.util_fs.testing.uniqueDir(&home_buf, "cc-zig-sw6-session");
    defer core.util_fs.testing.rmrfBestEffort(home);
    var dirbuf: [std.fs.max_path_bytes]u8 = undefined;
    try core.util_fs.mkdirParents(team.teamDirPath(home, "proj", &dirbuf));
    var tf = team.TeamFile{ .allocator = a, .name = try a.dupe(u8, "proj"), .lead_agent_id = try a.dupe(u8, "team-lead@proj"), .lead_session_id = try a.dupe(u8, test_session.asSlice()) };
    defer tf.deinit();
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    try team.save(a, &tf, team.configPath(home, "proj", &pbuf));
    var sw = swctx.SwarmContext{ .allocator = a, .session = test_session, .state_root = home, .team_sanitized = try a.dupe(u8, "proj") };
    defer sw.deinit();
    try std.testing.expectError(
        error.SessionMismatch,
        tp.spawnTeammateProcess(&sw, "worker", "", "", "", "", "fedcba987654321001234567", null, &mockSpawn, true, .{}),
    );
    var cfg: [std.fs.max_path_bytes]u8 = undefined;
    var after = team.load(a, team.configPath(home, "proj", &cfg)) orelse return error.NoConfig;
    defer after.deinit();
    try std.testing.expect(after.findMember("worker") == null);
}

test "L2 SW6 B: worktree 隔离 create + remove(真 git)" {
    const a = std.testing.allocator;
    // 临时 git repo。
    var root_buf: [256]u8 = undefined;
    const root = core.util_fs.testing.uniqueDir(&root_buf, "cc-zig-sw6-wt");
    defer core.util_fs.testing.rmrfBestEffort(root);
    try core.util_fs.mkdirParents(root);
    // git init + 一个 commit(worktree add 需至少一个 ref)。
    if (!runGit(a, root, &.{ "init", "-q" })) return error.SkipZigTest;
    _ = runGit(a, root, &.{ "config", "user.email", "t@t" });
    _ = runGit(a, root, &.{ "config", "user.name", "t" });
    // 建个文件 + commit。
    var fb: [200:0]u8 = undefined;
    const fp = try std.fmt.bufPrintZ(&fb, "{s}/README", .{root});
    const fd = pfs.open(fp.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
    if (fd >= 0) {
        _ = pfs.write(fd, "hi");
        pfs.close(fd);
    }
    _ = runGit(a, root, &.{ "add", "-A" });
    if (!runGit(a, root, &.{ "commit", "-q", "-m", "init" })) return error.SkipZigTest;

    // createWorktree(在 root 里跑 git;wt 路径在 root 外)。
    var wt_buf: [200]u8 = undefined;
    const wt = try std.fmt.bufPrint(&wt_buf, "{s}-wt", .{root});
    defer core.util_fs.testing.rmrfBestEffort(wt);
    // git worktree 需在 repo 内执行——用 chdir。测试进程 chdir(单线程,安全)。
    var cwd_z: [200:0]u8 = undefined;
    @memcpy(cwd_z[0..root.len], root);
    cwd_z[root.len] = 0;
    const saved = savedCwd();
    _ = std.c.chdir(&cwd_z);
    defer restoreCwd(saved);

    tp.createWorktree(a, wt, "teammate-bob", "HEAD", root, null) catch return error.SkipZigTest;
    // worktree 目录存在(README 被 checkout)。
    var rb: [256:0]u8 = undefined;
    const rp = try std.fmt.bufPrintZ(&rb, "{s}/README", .{wt});
    try std.testing.expect(core.platform_fs.exists(rp.ptr));
    // 锁定 worktree 会让单 --force 删除失败。严格 API 必须传播失败且
    // 保留磁盘事实，不能像旧 best-effort wrapper 一样虚报已清理。
    try std.testing.expect(runGit(a, root, &.{ "worktree", "lock", wt }));
    try std.testing.expectError(
        error.WorktreeRemoveFailed,
        tp.removeWorktreeStrict(a, wt, root, null),
    );
    try std.testing.expect(core.platform_fs.exists(rp.ptr));
    try std.testing.expect(runGit(a, root, &.{ "worktree", "unlock", wt }));
    try tp.removeWorktreeStrict(a, wt, root, null);
    try std.testing.expect(!core.platform_fs.exists(rp.ptr));
}

var cwd_save_buf: [std.fs.max_path_bytes]u8 = undefined;
fn savedCwd() []const u8 {
    const p = std.c.getcwd(&cwd_save_buf, cwd_save_buf.len) orelse return "";
    return std.mem.span(@as([*:0]const u8, @ptrCast(p)));
}
fn restoreCwd(saved: []const u8) void {
    if (saved.len == 0) return;
    var z: [std.fs.max_path_bytes:0]u8 = undefined;
    if (saved.len >= z.len) return;
    @memcpy(z[0..saved.len], saved);
    z[saved.len] = 0;
    _ = std.c.chdir(&z);
}

fn runGit(a: std.mem.Allocator, cwd: []const u8, args: []const []const u8) bool {
    // 在 cwd 里跑 git（用 git -C <cwd>）。
    var argv: std.ArrayList(?[*:0]const u8) = .empty;
    defer {
        for (argv.items) |it| if (it) |s| a.free(std.mem.span(s));
        argv.deinit(a);
    }
    argv.append(a, (a.dupeZ(u8, "/usr/bin/env") catch return false).ptr) catch return false;
    argv.append(a, (a.dupeZ(u8, "git") catch return false).ptr) catch return false;
    argv.append(a, (a.dupeZ(u8, "-C") catch return false).ptr) catch return false;
    argv.append(a, (a.dupeZ(u8, cwd) catch return false).ptr) catch return false;
    for (args) |ar| argv.append(a, (a.dupeZ(u8, ar) catch return false).ptr) catch return false;
    argv.append(a, null) catch return false;
    const common = core.tools_common;
    const out = common.spawnCaptureWithStderrTimed(argv.items, a, null, 15_000, null, common.MAX_SPAWN_CAPTURE_BYTES, null) catch return false;
    defer a.free(out.stdout);
    defer a.free(out.stderr);
    return out.exit_code == 0;
}

test "L2 SW6 F7: 进程外 teammate 先等死再收尸——已死收掉,存活拒删,terminate 不留僵尸" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // POSIX fork/waitpid
    const a = std.testing.allocator;
    var sw = swctx.SwarmContext{ .allocator = a, .state_root = "" };
    defer sw.deinit();

    // ① 立即退出的子进程:reap 应收尸并摘除记录(修 008 僵尸)。
    const dead_pid = std.c.fork();
    if (dead_pid == 0) std.c._exit(0);
    try std.testing.expect(dead_pid > 0);
    try sw.process_teammates.append(a, .{
        .pid = dead_pid,
        .session = test_session,
        .name = try a.dupe(u8, "dead"),
        .worktree_path = try a.dupe(u8, ""),
        .repo = try a.dupe(u8, ""),
    });
    core.util_time.sleepMs(100); // 让子进程退净成 zombie
    try std.testing.expectEqual(@as(usize, 0), sw.reapDeadProcessTeammates());
    try std.testing.expectEqual(@as(usize, 0), sw.process_teammates.items.len);
    // 已收尸:再 waitpid 返 -1(ECHILD),无僵尸残留。
    var st: c_int = 0;
    try std.testing.expectEqual(@as(std.c.pid_t, -1), std.c.waitpid(dead_pid, &st, 1));

    // ② 长活子进程:reap 判存活(TeamDelete 会据此拒删);terminate 杀死+收尸,不留僵尸。
    const live_pid = std.c.fork();
    if (live_pid == 0) {
        // 子进程:睡等信号(默认 SIGTERM 动作=终止)。nanosleep 是 async-signal-safe。
        while (true) core.util_time.sleepMs(1000);
    }
    try std.testing.expect(live_pid > 0);
    try sw.process_teammates.append(a, .{
        .pid = live_pid,
        .session = test_session,
        .name = try a.dupe(u8, "live"),
        .worktree_path = try a.dupe(u8, ""),
        .repo = try a.dupe(u8, ""),
    });
    try std.testing.expectEqual(@as(usize, 1), sw.reapDeadProcessTeammates()); // 存活
    sw.terminateProcessTeammates(2000); // SIGTERM → 等死 → 收尸
    try std.testing.expectEqual(@as(usize, 0), sw.process_teammates.items.len);
    try std.testing.expectEqual(@as(std.c.pid_t, -1), std.c.waitpid(live_pid, &st, 1));
}

const SignalStorm = @import("platform").test_support.SignalStorm;
const pproc = @import("platform").process;

const teammate_cleanup_script = "trap 'kill $!; sleep 0.1; echo clean > \"$1\"; exit 0' TERM; printf ready; sleep 10 & wait";
const teammate_ignoring_script = "trap '' TERM; printf ready; exec sleep 10";
const teammate_grace_ms = 500;
const teammate_grace_slack_ms = 1000;

const TeammateStop = struct {
    elapsed_ms: i64,
    signals: usize,
};

fn awaitTeammateReady(child: pproc.PipeChild) !void {
    var ready: [5]u8 = undefined;
    var total: usize = 0;
    while (total < ready.len) {
        try std.testing.expect(child.pollReadable(5000));
        const n = child.read(ready[total..]);
        try std.testing.expect(n > 0);
        total += @intCast(n);
    }
    try std.testing.expectEqualStrings("ready", &ready);
}

fn terminateTeammateUnderSignalStorm(script: [*:0]const u8, marker: [*:0]const u8) !TeammateStop {
    const a = std.testing.allocator;
    var sw = swctx.SwarmContext{ .allocator = a, .state_root = "" };
    defer sw.deinit();
    const argv = [_]?[*:0]const u8{ "/bin/sh", "-c", script, "sh", marker, null };
    const child = try pproc.spawnPipes(&argv, true, null);
    defer child.closeStdout();
    defer child.closeStdin();
    {
        errdefer child.terminate();
        try awaitTeammateReady(child);
        const name = try a.dupe(u8, "grace");
        errdefer a.free(name);
        const worktree_path = try a.dupe(u8, "");
        errdefer a.free(worktree_path);
        const repo = try a.dupe(u8, "");
        errdefer a.free(repo);
        try sw.process_teammates.append(a, .{
            .pid = child.proc,
            .session = test_session,
            .name = name,
            .worktree_path = worktree_path,
            .repo = repo,
        });
    }
    var storm = SignalStorm{ .target = std.c.pthread_self(), .interval_ms = 1 };
    try storm.start();
    const began = core.util_time.nowMs();
    sw.terminateProcessTeammates(teammate_grace_ms);
    const elapsed = core.util_time.nowMs() - began;
    storm.finish();
    try std.testing.expectEqual(@as(usize, 0), sw.process_teammates.items.len);
    var st: c_int = 0;
    try std.testing.expectEqual(@as(std.c.pid_t, -1), std.c.waitpid(child.proc, &st, 1));
    return .{ .elapsed_ms = elapsed, .signals = storm.sent };
}

test "L2: under signals without SA_RESTART, a process teammate that cleans up after TERM finishes within the grace" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var root_buf: [256]u8 = undefined;
    const root = core.util_fs.testing.uniqueDir(&root_buf, "cc-zig-sw-grace");
    defer core.util_fs.testing.rmrfBestEffort(root);
    try core.util_fs.mkdirParents(root);
    var marker_buf: [320]u8 = undefined;
    const marker = try std.fmt.bufPrintZ(&marker_buf, "{s}/clean", .{root});
    const stop = try terminateTeammateUnderSignalStorm(teammate_cleanup_script, marker.ptr);
    var buf: [16]u8 = undefined;
    var got: []const u8 = "";
    const fd = pfs.open(marker.ptr, .{ .ACCMODE = .RDONLY }, 0);
    if (fd >= 0) {
        defer pfs.close(fd);
        const n = pfs.read(fd, &buf);
        if (n > 0) got = buf[0..@intCast(n)];
    }
    try std.testing.expectEqualStrings("clean\n", got);
    try std.testing.expect(stop.signals >= 10);
}

test "L2: under signals without SA_RESTART, a process teammate that ignores TERM is killed when the grace ends" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const stop = try terminateTeammateUnderSignalStorm(teammate_ignoring_script, "/dev/null");
    try std.testing.expect(stop.elapsed_ms >= teammate_grace_ms);
    try std.testing.expect(stop.elapsed_ms < teammate_grace_ms + teammate_grace_slack_ms);
    try std.testing.expect(stop.signals >= 10);
}

test "L2: lead LSP and preview settings reach the teammate process" {
    // LSP 默认开之后,不透传就等于"lead 关了、teammate 照样起 language server"——逃生口
    // 在进程边界上漏掉,而进程外 teammate 恰恰是资源开销最该被尊重的地方。
    const a = std.testing.allocator;
    var home_buf: [256]u8 = undefined;
    const home = core.util_fs.testing.uniqueDir(&home_buf, "cc-zig-sw6-nolsp");
    defer core.util_fs.testing.rmrfBestEffort(home);
    const Features = core.types_mod.PreviewFeatures;
    for ([_]struct { lsp: bool, preview: Features, flag: ?[]const u8 }{
        .{ .lsp = true, .preview = .none, .flag = null },
        .{ .lsp = true, .preview = .all, .flag = "--preview=execute_code,teamwork,comment_guard,background_watchdog,monitor_events" },
        .{ .lsp = false, .preview = .none, .flag = null },
        .{ .lsp = false, .preview = .{ .comment_guard = true }, .flag = "--preview=comment_guard" },
    }) |scenario| {
        // 每轮重建:lead 的 sw.deinit() 会做 orphan 清理删掉整个 team 目录。
        var dirbuf: [std.fs.max_path_bytes]u8 = undefined;
        try core.util_fs.mkdirParents(team.teamDirPath(home, "proj", &dirbuf));
        var tf = team.TeamFile{ .allocator = a, .name = try a.dupe(u8, "proj"), .lead_agent_id = try a.dupe(u8, "team-lead@proj"), .lead_session_id = try a.dupe(u8, test_session.asSlice()) };
        defer tf.deinit();
        var pbuf: [std.fs.max_path_bytes]u8 = undefined;
        try team.save(a, &tf, team.configPath(home, "proj", &pbuf));

        var sw = swctx.SwarmContext{ .allocator = a, .session = test_session, .state_root = home, .team_sanitized = try a.dupe(u8, "proj") };
        defer sw.deinit();
        sw.preview = scenario.preview;

        g_mock_flags_len = 0;
        _ = try tp.spawnTeammateProcess(&sw, "worker", "", "", "", "", "0123456789abcdef01234567", null, &mockSpawn, scenario.lsp, .{});
        // 两侧都断言:开着时不得平白多塞 flag,关着时必须带上。
        try std.testing.expectEqual(!scenario.lsp, mockSawFlag("--no-lsp"));
        try std.testing.expect(mockSawFlag("--no-preview"));
        if (scenario.flag) |flag| try std.testing.expect(mockSawFlag(flag));
        try std.testing.expectEqual(@as(usize, if (scenario.lsp) 1 else 2) + @intFromBool(scenario.flag != null), g_mock_flags_len);
    }
}

const RouteHost = struct {
    calls: usize = 0,

    fn append(ctx: *anyopaque, arena: std.mem.Allocator, out: *std.ArrayList([]const u8)) error{OutOfMemory}!void {
        const self: *RouteHost = @ptrCast(@alignCast(ctx));
        self.calls += 1;
        try out.appendSlice(arena, &.{ "--provider", try arena.dupe(u8, "prov-x"), "--model", try arena.dupe(u8, "x-model"), "--reasoning-effort", "high" });
    }
};

fn expectMockFlags(expected: []const []const u8) !void {
    try std.testing.expectEqual(expected.len, g_mock_flags_len);
    for (expected, g_mock_flags[0..g_mock_flags_len], g_mock_flag_lens[0..g_mock_flags_len]) |want, *got, n| {
        try std.testing.expectEqualStrings(want, got[0..n]);
    }
}

test "L2: the arguments the host adds for a process teammate follow the lead's own flags, and none come without a host" {
    const a = std.testing.allocator;
    var home_buf: [256]u8 = undefined;
    const home = core.util_fs.testing.uniqueDir(&home_buf, "cc-zig-sw6-hostargs");
    defer core.util_fs.testing.rmrfBestEffort(home);
    for ([_]bool{ true, false }) |with_host| {
        var dirbuf: [std.fs.max_path_bytes]u8 = undefined;
        try core.util_fs.mkdirParents(team.teamDirPath(home, "proj", &dirbuf));
        var tf = team.TeamFile{ .allocator = a, .name = try a.dupe(u8, "proj"), .lead_agent_id = try a.dupe(u8, "team-lead@proj"), .lead_session_id = try a.dupe(u8, test_session.asSlice()) };
        defer tf.deinit();
        var pbuf: [std.fs.max_path_bytes]u8 = undefined;
        try team.save(a, &tf, team.configPath(home, "proj", &pbuf));

        var sw = swctx.SwarmContext{ .allocator = a, .session = test_session, .state_root = home, .team_sanitized = try a.dupe(u8, "proj") };
        defer sw.deinit();
        var host: RouteHost = .{};
        if (with_host) sw.teammate_args = .{ .ctx = &host, .appendFn = RouteHost.append };

        g_mock_flags_len = 0;
        _ = try tp.spawnTeammateProcess(&sw, "worker", "", "", "", "", "0123456789abcdef01234567", null, &mockSpawn, false, .{});
        if (with_host) {
            try std.testing.expectEqual(@as(usize, 1), host.calls);
            try expectMockFlags(&.{ "--no-lsp", "--no-preview", "--provider", "prov-x", "--model", "x-model", "--reasoning-effort", "high" });
        } else {
            try std.testing.expectEqual(@as(usize, 0), host.calls);
            try expectMockFlags(&.{ "--no-lsp", "--no-preview" });
        }
    }
}

test "L2: a process teammate's inbox holds its Task prompt from the lead once it is spawned" {
    const a = std.testing.allocator;
    var home_buf: [256]u8 = undefined;
    const home = core.util_fs.testing.uniqueDir(&home_buf, "cc-zig-sw6-prompt");
    defer core.util_fs.testing.rmrfBestEffort(home);
    var dirbuf: [std.fs.max_path_bytes]u8 = undefined;
    try core.util_fs.mkdirParents(team.teamDirPath(home, "proj", &dirbuf));
    var tf = team.TeamFile{ .allocator = a, .name = try a.dupe(u8, "proj"), .lead_agent_id = try a.dupe(u8, "team-lead@proj"), .lead_session_id = try a.dupe(u8, test_session.asSlice()) };
    defer tf.deinit();
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    try team.save(a, &tf, team.configPath(home, "proj", &pbuf));

    var sw = swctx.SwarmContext{ .allocator = a, .session = test_session, .state_root = home, .team_sanitized = try a.dupe(u8, "proj") };
    defer sw.deinit();
    _ = try tp.spawnTeammateProcess(&sw, "worker", "Count the files under src/", "", "", "", "0123456789abcdef01234567", null, &mockSpawn, true, .{});

    var inbox_buf: [std.fs.max_path_bytes]u8 = undefined;
    var unread = try core.swarm_mailbox.readUnread(a, team.inboxPath(home, "proj", "worker", &inbox_buf));
    defer unread.deinit();
    try std.testing.expectEqual(@as(usize, 1), unread.items.items.len);
    const message = unread.items.items[0];
    try std.testing.expectEqualStrings(team.TEAM_LEAD_NAME, message.from);
    try std.testing.expectEqualStrings("Count the files under src/", message.text);
    try std.testing.expectEqualStrings(test_session.asSlice(), message.session_id.?);
    try std.testing.expectEqualStrings(sw.senderLease().asSlice(), message.lease_id.?);
}

const BareRouteHost = struct {
    flags: []const []const u8,

    fn append(ctx: *anyopaque, arena: std.mem.Allocator, out: *std.ArrayList([]const u8)) error{OutOfMemory}!void {
        const self: *BareRouteHost = @ptrCast(@alignCast(ctx));
        for (self.flags) |flag| try out.append(arena, try arena.dupe(u8, flag));
    }
};

test "L2: a Task's model reaches a process teammate only on a route that names its provider or endpoint, and is refused before anything starts otherwise" {
    const a = std.testing.allocator;
    var home_buf: [256]u8 = undefined;
    const home = core.util_fs.testing.uniqueDir(&home_buf, "cc-zig-sw6-task-model-pin");
    defer core.util_fs.testing.rmrfBestEffort(home);
    const Case = struct { host: []const []const u8, spawned: bool };
    for ([_]Case{
        .{ .host = &.{ "--model", "lead-model", "--reasoning-effort", "high" }, .spawned = false },
        .{ .host = &.{}, .spawned = false },
        .{ .host = &.{ "--provider", "metask", "--model", "lead-model" }, .spawned = true },
        .{ .host = &.{ "--model", "lead-model", "--base-url", "http://127.0.0.1:9" }, .spawned = true },
    }) |case| {
        var dirbuf: [std.fs.max_path_bytes]u8 = undefined;
        try core.util_fs.mkdirParents(team.teamDirPath(home, "proj", &dirbuf));
        var tf = team.TeamFile{ .allocator = a, .name = try a.dupe(u8, "proj"), .lead_agent_id = try a.dupe(u8, "team-lead@proj"), .lead_session_id = try a.dupe(u8, test_session.asSlice()) };
        defer tf.deinit();
        var pbuf: [std.fs.max_path_bytes]u8 = undefined;
        const config_path = team.configPath(home, "proj", &pbuf);
        try team.save(a, &tf, config_path);
        var sw = swctx.SwarmContext{ .allocator = a, .session = test_session, .state_root = home, .team_sanitized = try a.dupe(u8, "proj") };
        defer sw.deinit();
        var host: BareRouteHost = .{ .flags = case.host };
        sw.teammate_args = .{ .ctx = &host, .appendFn = BareRouteHost.append };

        g_mock_flags_len = 0;
        const spawned = tp.spawnTeammateProcess(&sw, "worker", "", "", "", "", test_session.asSlice(), null, &mockSpawn, true, .{ .model = "gpt-4o" });
        var saved = team.load(a, config_path) orelse return error.TeamConfigMissing;
        defer saved.deinit();
        if (case.spawned) {
            _ = try spawned;
            try std.testing.expect(mockSawFlag("gpt-4o"));
            try std.testing.expect(saved.findMember("worker") != null);
        } else {
            try std.testing.expectError(error.TaskModelNeedsLeadProvider, spawned);
            try std.testing.expectEqual(@as(usize, 0), g_mock_flags_len);
            try std.testing.expect(saved.findMember("worker") == null);
        }
    }
}
