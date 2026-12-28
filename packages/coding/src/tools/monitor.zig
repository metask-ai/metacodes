//! Monitor 工具:把命令丢后台跑,逐行 stdout 收集供模型轮询读取。
//!
//! 与 Bash(run_in_background=true) 的关系:Monitor **始终**后台,语义更明确。
//! Bash 后台是"一次性后台",而 Monitor 是"持续监视" — 默认无超时(or 长超时)。
//!
//! 调用方式:模型用 Monitor 启动,得到 job_id;BashOutput 读累积行;KillShell 停。
//! preview `monitor_events` 开启时 stdout 行改为推送事件(core/monitor_stream.zig),不再轮询。
//!
//! 设计:复用 JobRegistry 的 spawnBackground(脚本相同),默认不杀;monitor_events 下默认 300000 ms 过期。
//!
//! Schema:
//!   command:        必填,要 watch 的命令
//!   description:    必填,告诉用户在 watch 什么
//!   timeout_ms:     仅 monitor_events,可选,默认 300000,范围 1000..3600000
//!   persistent:     可选,bool,true → 不设超时(直到 session 结束或被 KillShell)
//!
//! 返回 JSON: {"job_id":"...","status":"running","description":"..."}

const std = @import("std");
const common = @import("metacodes-guard").tools.common;
const bash_readonly = @import("metacodes-guard").permission.bash_readonly;
const credential_store = @import("metacodes-guard").permission.credential_store;
const hidden_output = @import("../core/hidden_output.zig");
const util_json = @import("metacodes-base").util.json;
const ToolContext = @import("context.zig").ToolContext;
const monitor_stream = @import("../core/monitor_stream.zig");

pub const EVENTS_DESCRIPTION = "Start a background monitor that streams events from a long-running script. Each stdout line is an event: lines that arrive together are batched into one <task-notification> that reaches you on its own, so keep working and do not poll or sleep waiting for it. Events arrive on their own schedule and are not replies from the user. Only stdout is the event stream, stderr is not. In pipes use `grep --line-buffered` or awk with `fflush()` so lines are not held back in a buffer. Make the filter match failure states too (errors, tracebacks, FAILED, the process exiting), not only success: silence is not success. Output faster than the event rate limit is dropped and reported as a suppressed count, and a monitor that stays over the limit for 30 s is stopped. The monitor is killed after timeout_ms (default 300000, maximum 3600000) with one notice to re-arm it if still needed; persistent: true removes the timeout. Its exit produces a final notice. Stop it early with KillShell(job_id). For a single \"tell me when X is ready\", use Bash with run_in_background and an until-loop instead. Args: command (required), description (required, shown in every notification).";

const EVENTS_HINT = "Each stdout line reaches you as a <task-notification> event; keep working and do not poll, sleep or call BashOutput for it. A final notice arrives when the monitor exits or times out. KillShell(job_id) to stop.";

pub fn execute(ctx: *const ToolContext, args: []const u8) anyerror![]u8 {
    // Monitor is detached by definition.  Until background workers own an
    // independent durable RunControl/journal, it cannot participate in a
    // governed Run without making the post verdict lie about quiescence.
    // Reject before sandbox profile creation or process spawn.
    if (ctx.project_rule_gate != null)
        return error.ProjectRulesRequireSynchronousExecution;
    const command_escaped = common.extractJsonArg(args, "command") orelse return error.MissingCommand;
    const command = try util_json.unescapeString(command_escaped, ctx.allocator);
    defer ctx.allocator.free(command);
    if (command.len == 0) return error.EmptyCommand;
    const hidden = hidden_output.hides(credential_store.classify(ctx.allocator, command));
    const shell_command: []const u8 = if (hidden) try hidden_output.wrapCommand(ctx.allocator, bash_readonly.hostDialect(), command) else command;
    defer if (hidden) ctx.allocator.free(shell_command);
    const description_escaped = common.extractJsonArg(args, "description");
    const description = if (description_escaped) |raw| blk: {
        const decoded = try util_json.unescapeString(raw, ctx.allocator);
        break :blk decoded;
    } else try ctx.allocator.dupe(u8, "background monitor");
    defer ctx.allocator.free(description);

    const jobs = ctx.jobs orelse return error.JobsUnavailable;

    // **task#12(Linus review):sandbox 包裹**——Monitor 跑模型任意 shell,必须与 Bash 同样套
    // sandbox-exec(否则 sandbox 开启时,模型改用 Monitor(command=…)即可脱管跑任意命令写任意目录)。
    // 镜像 bash.zig:80-100;Monitor 恒后台 → detach(profile 文件进程还在跑,不能删)。
    var sandbox_wrap: ?@import("metacodes-guard").sandbox.exec.ShellWrap = null;
    defer if (sandbox_wrap) |*sw| sw.deinit();
    const eff_command: []const u8 = blk: {
        const sb = ctx.sandbox orelse break :blk shell_command;
        if (!sb.enabled) break :blk shell_command;
        const sandbox_exec = @import("metacodes-guard").sandbox.exec;
        const cwd = if (ctx.cwd_abs.len > 0) ctx.cwd_abs else ".";
        // In a linked git worktree, `git commit` writes the main repository's
        // .git, outside the worktree: allow it, as the profile intends.
        const main_git_dir = if (ctx.cwd_abs.len > 0) sandbox_exec.linkedWorktreeGitDir(ctx.allocator, ctx.cwd_abs) else null;
        defer if (main_git_dir) |g| ctx.allocator.free(g);
        const maybe = sandbox_exec.wrapAsShellString(ctx.allocator, shell_command, .{
            .cwd = cwd,
            .home = ctx.home_dir,
            .sandbox = sb,
            .main_git_dir = main_git_dir,
            .additional_dirs = ctx.additional_dirs,
            .disable_for_this_command = false, // Monitor 无 dangerouslyDisableSandbox 参数
        }) catch |e| {
            if (e == error.OutOfMemory) return e;
            var why_arena = std.heap.ArenaAllocator.init(ctx.allocator);
            defer why_arena.deinit();
            if (sandbox_exec.describeFailure(why_arena.allocator(), ctx.sandbox.?, e)) |why| common.setErrorDetail(ctx.error_detail, ctx.allocator, "{s}", .{why});
            // 其它 error:拒跑,绝不降级为裸命令(同 bash.zig / skills/render.zig)
            return error.SandboxUnavailable;
        };
        if (maybe) |sw| {
            sandbox_wrap = sw;
            break :blk sw.command;
        }
        break :blk shell_command;
    };

    // 启动后台 job(已 sandbox 包裹)
    const cwd_opt: ?[]const u8 = if (ctx.cwd_abs.len > 0) ctx.cwd_abs else null;
    if (ctx.preview.monitor_events) return startEventMonitor(ctx, jobs, eff_command, cwd_opt, description, args, hidden);
    const entry = jobs.spawnBackgroundOwned(eff_command, cwd_opt, ctx.session) catch |err| {
        var aw: std.Io.Writer.Allocating = .init(ctx.allocator);
        defer aw.deinit();
        try aw.writer.writeAll("{\"error\":\"spawn_failed\",\"message\":");
        try util_json.writeJsonString(&aw.writer, @errorName(err));
        try aw.writer.writeAll("}");
        return try aw.toOwnedSlice();
    };
    if (hidden) jobs.hideOutput(entry.id[0..]);

    var aw: std.Io.Writer.Allocating = .init(ctx.allocator);
    defer aw.deinit();
    try aw.writer.writeAll("{\"job_id\":");
    try util_json.writeJsonString(&aw.writer, entry.id[0..]);
    try aw.writer.writeAll(",\"status\":\"running\",\"description\":");
    try util_json.writeJsonString(&aw.writer, description);
    try aw.writer.writeAll(",\"hint\":");
    try util_json.writeJsonString(&aw.writer, "Its exit is announced to you automatically. Use BashOutput(job_id, until=\"output\") to read streamed lines as they arrive (by default BashOutput waits up to wait_ms for the job to exit), or until=\"pattern\" to wait for a specific line; polls that keep getting only a few lines are batched by poll_guard. KillShell(job_id) to stop.");
    try aw.writer.writeAll("}");
    return try aw.toOwnedSlice();
}

fn startEventMonitor(
    ctx: *const ToolContext,
    jobs: *@import("../core/job_registry.zig").JobRegistry,
    command: []const u8,
    cwd: ?[]const u8,
    description: []const u8,
    args: []const u8,
    hidden: bool,
) anyerror![]u8 {
    const persistent = if (common.extractJsonArg(args, "persistent")) |raw| std.mem.eql(u8, raw, "true") else false;
    const requested: ?u64 = if (common.extractJsonArg(args, "timeout_ms")) |raw| std.fmt.parseInt(u64, raw, 10) catch null else null;
    const timeout_ms: ?u64 = if (persistent) null else monitor_stream.clampTimeout(requested);
    const entry = jobs.spawnMonitorOwned(command, cwd, ctx.session, description, timeout_ms) catch |err| {
        var aw: std.Io.Writer.Allocating = .init(ctx.allocator);
        defer aw.deinit();
        try aw.writer.writeAll("{\"error\":\"spawn_failed\",\"message\":");
        try util_json.writeJsonString(&aw.writer, @errorName(err));
        try aw.writer.writeAll("}");
        return try aw.toOwnedSlice();
    };
    if (hidden) jobs.hideOutput(entry.id[0..]);
    var aw: std.Io.Writer.Allocating = .init(ctx.allocator);
    defer aw.deinit();
    try aw.writer.writeAll("{\"job_id\":");
    try util_json.writeJsonString(&aw.writer, entry.id[0..]);
    try aw.writer.writeAll(",\"status\":\"running\",\"description\":");
    try util_json.writeJsonString(&aw.writer, description);
    if (timeout_ms) |limit| try aw.writer.print(",\"timeout_ms\":{d}", .{limit}) else try aw.writer.writeAll(",\"persistent\":true");
    try aw.writer.writeAll(",\"hint\":");
    try util_json.writeJsonString(&aw.writer, EVENTS_HINT);
    try aw.writer.writeAll("}");
    return try aw.toOwnedSlice();
}

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;

test "Monitor: missing command errors" {
    const ctx = ToolContext.simple(testing.allocator);
    try testing.expectError(error.MissingCommand, execute(&ctx, "{\"description\":\"x\"}"));
}

test "Monitor: empty command errors" {
    const ctx = ToolContext.simple(testing.allocator);
    try testing.expectError(error.EmptyCommand, execute(&ctx, "{\"command\":\"\"}"));
}

test "Monitor: no jobs registry → JobsUnavailable" {
    const ctx = ToolContext.simple(testing.allocator);
    try testing.expectError(error.JobsUnavailable, execute(&ctx, "{\"command\":\"echo hi\"}"));
}

test "Monitor: launches background job and returns job_id" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // 用 std.posix.poll 等子进程,POSIX 专属
    const a = testing.allocator;
    const JobRegistry = @import("../core/job_registry.zig").JobRegistry;
    var jobs = try JobRegistry.init(a);
    defer jobs.deinit();
    var ctx = ToolContext.simple(a);
    ctx.jobs = &jobs;

    const out = try execute(&ctx, "{\"command\":\"sleep 0.05\",\"description\":\"sleep test\"}");
    defer a.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "\"job_id\":") != null);
    try testing.expect(std.mem.indexOf(u8, out, "\"description\":\"sleep test\"") != null);
    try testing.expect(std.mem.indexOf(u8, out, "BashOutput") != null);
    // 等子进程退出,避免 leak — 用 poll 替代 sleep,跨 Zig 版本一致
    var pfd = [_]std.posix.pollfd{};
    _ = std.posix.poll(&pfd, 200) catch {};
    jobs.reapExited();
}

test "Monitor JSON escapes description and preserves UTF-8" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = testing.allocator;
    const JobRegistry = @import("../core/job_registry.zig").JobRegistry;
    var jobs = try JobRegistry.init(a);
    defer jobs.deinit();
    var ctx = ToolContext.simple(a);
    ctx.jobs = &jobs;
    const out = try execute(&ctx, "{\"command\":\"sleep 0.01\",\"description\":\"a\\\"b\\n中文\"}");
    defer a.free(out);
    const Parsed = struct { description: []const u8 };
    var parsed = try std.json.parseFromSlice(Parsed, a, out, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    try std.testing.expectEqualStrings("a\"b\n中文", parsed.value.description);
}

test "Monitor: unescapes command before spawning and captures separate stdout lines" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = testing.allocator;
    const JobRegistry = @import("../core/job_registry.zig").JobRegistry;
    const pfs = @import("platform").fs;
    var jobs = try JobRegistry.init(a);
    defer jobs.deinit();
    var ctx = ToolContext.simple(a);
    ctx.jobs = &jobs;

    const out = try execute(&ctx, "{\"command\":\"echo \\\"x\\\" 2\\u003e/dev/null; echo \\\"y\\\"\",\"description\":\"t\"}");
    defer a.free(out);
    const job_id = common.extractJsonArg(out, "job_id") orelse return error.MissingJobId;
    var waited: usize = 0;
    while (waited < 2_000) : (waited += 20) {
        jobs.reapExited();
        if ((jobs.get(job_id) orelse return error.JobNotFound).status != .running) break;
        var ts = std.c.timespec{ .sec = 0, .nsec = 20 * 1_000_000 };
        var rem: std.c.timespec = undefined;
        _ = std.c.nanosleep(&ts, &rem);
    }
    jobs.reapExited();
    const job = jobs.get(job_id) orelse return error.JobNotFound;
    try testing.expect(job.status != .running);

    const stdout_fd = try pfs.openZ(job.stdout_path, .{ .ACCMODE = .RDONLY }, 0);
    defer _ = pfs.close(stdout_fd);
    const stdout = try common.readAllFromFd(stdout_fd, a);
    defer a.free(stdout);
    const stderr_fd = try pfs.openZ(job.stderr_path, .{ .ACCMODE = .RDONLY }, 0);
    defer _ = pfs.close(stderr_fd);
    const stderr = try common.readAllFromFd(stderr_fd, a);
    defer a.free(stderr);

    try testing.expectEqualStrings("x\ny\n", stdout);
    try testing.expectEqualStrings("", stderr);
}

test "Monitor: sandbox 开启时命令被 sandbox-exec 包裹(cwd 外写被拦,task#12 Linus review)" {
    if (@import("builtin").os.tag != .macos) return error.SkipZigTest; // Seatbelt 仅 macOS
    const a = testing.allocator;
    const JobRegistry = @import("../core/job_registry.zig").JobRegistry;
    const SandboxSettings = @import("metacodes-guard").sandbox.config.SandboxSettings;
    var jobs = try JobRegistry.init(a);
    defer jobs.deinit();
    var sbx = SandboxSettings{ .enabled = true, .allocator = a };
    defer sbx.deinit();
    var ctx = ToolContext.simple(a);
    ctx.jobs = &jobs;
    ctx.sandbox = &sbx; // 开 sandbox
    ctx.cwd_abs = "/tmp"; // 白名单 cwd
    ctx.home_dir = "/tmp";

    // /Users/Shared 世界可写但**不在** sandbox 白名单(cwd/dev/tmp/home 之外)→ 好判别标靶。
    const escape = "/Users/Shared/cc-mon-sbx-escape-test";
    @import("platform").fs.unlinkPath(escape) catch {};
    defer @import("platform").fs.unlinkPath(escape) catch {};

    const out = try execute(&ctx, "{\"command\":\"touch /Users/Shared/cc-mon-sbx-escape-test\"}");
    defer a.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "\"job_id\":") != null);

    // 等 job 退出(≤2s;touch 快,sandbox 拦则失败退,不拦则成功退)。
    const pfs = @import("platform").fs; // 可移植 exists（std.c.fstatat 在 linux 下 void）
    var waited: u32 = 0;
    while (waited < 10_000) : (waited += 20) {
        jobs.reapExited();
        if (pfs.exists(escape)) break; // 出现(不该)
        // Success means the sandboxed command exits without creating the
        // escape file. The old loop only broke on failure, so every successful
        // run paid the full 2 s deadline despite already having a reaped job.
        if (jobs.activeCount() == 0) break;
        var ts = std.c.timespec{ .sec = 0, .nsec = 20 * 1_000_000 };
        var rem: std.c.timespec = undefined;
        _ = std.c.nanosleep(&ts, &rem);
    }
    jobs.reapExited();
    // sandbox 开 → touch cwd 外被 sandbox-exec 拦 → 文件不存在。
    // **toggle-verify**:去掉 monitor 的 wrap(直投 raw command)→ touch 不受限 → 文件被创建 → 测试红。
    try testing.expect(!pfs.exists(escape));
}

fn waitForExit(jobs: *@import("../core/job_registry.zig").JobRegistry, job_id: []const u8) !void {
    var waited: usize = 0;
    while (waited < 5_000) : (waited += 20) {
        jobs.reapExited();
        if ((jobs.get(job_id) orelse return error.JobNotFound).status != .running) return;
        testSleepMs(20);
    }
    return error.JobDidNotExit;
}

test "Monitor with monitor_events: start result describes push events and stdout arrives as events" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = testing.allocator;
    const JobRegistry = @import("../core/job_registry.zig").JobRegistry;
    var jobs = try JobRegistry.init(a);
    defer jobs.deinit();
    var ctx = ToolContext.simple(a);
    ctx.jobs = &jobs;
    ctx.preview = .{ .monitor_events = true };

    const out = try execute(&ctx, "{\"command\":\"echo ready; echo oops >&2; exit 3\",\"description\":\"build\",\"timeout_ms\":5}");
    defer a.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "\"timeout_ms\":1000") != null);
    try testing.expect(std.mem.indexOf(u8, out, "BashOutput(") == null);
    try testing.expect(std.mem.indexOf(u8, out, "<task-notification>") != null);
    const job_id = common.extractJsonArg(out, "job_id") orelse return error.MissingJobId;
    try waitForExit(&jobs, job_id);

    const owner = ctx.session;
    const exits = try jobs.takeUnannouncedExits(owner, a);
    defer @import("../core/job_registry.zig").freeJobExitEvents(a, exits);
    try testing.expectEqual(@as(usize, 0), exits.len);

    const notices = try jobs.takeMonitorEvents(owner, a, (jobs.get(job_id) orelse return error.JobNotFound).started_ms);
    defer monitor_stream.freeNotices(a, notices);
    try testing.expectEqual(@as(usize, 1), notices.len);
    try testing.expectEqualStrings("ready", notices[0].event);
    try testing.expectEqualStrings("build", notices[0].description);
    try testing.expectEqual(@as(?monitor_stream.End, .{ .script_failed = 3 }), notices[0].end);

    const again = try jobs.takeMonitorEvents(owner, a, (jobs.get(job_id) orelse return error.JobNotFound).started_ms);
    defer monitor_stream.freeNotices(a, again);
    try testing.expectEqual(@as(usize, 0), again.len);
    try testing.expectEqual(@as(u32, 0), jobs.pendingNotifySummary(owner).count);
}

test "Monitor with monitor_events: an expired monitor is killed with one re-arm notice" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = testing.allocator;
    const JobRegistry = @import("../core/job_registry.zig").JobRegistry;
    var jobs = try JobRegistry.init(a);
    defer jobs.deinit();
    var ctx = ToolContext.simple(a);
    ctx.jobs = &jobs;
    ctx.preview = .{ .monitor_events = true };

    const out = try execute(&ctx, "{\"command\":\"echo one; sleep 30\",\"description\":\"tail\"}");
    defer a.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "\"timeout_ms\":300000") != null);
    const job_id = common.extractJsonArg(out, "job_id") orelse return error.MissingJobId;
    const started = (jobs.get(job_id) orelse return error.JobNotFound).started_ms;

    var first: []monitor_stream.Notice = &.{};
    var waited: usize = 0;
    while (first.len == 0 and waited < 5_000) : (waited += 20) {
        first = try jobs.takeMonitorEvents(ctx.session, a, started);
        if (first.len == 0) {
            a.free(first);
            testSleepMs(20);
        }
    }
    defer monitor_stream.freeNotices(a, first);
    try testing.expectEqual(@as(usize, 1), first.len);
    try testing.expectEqualStrings("one", first[0].event);
    try testing.expectEqual(@as(?monitor_stream.End, null), first[0].end);

    const expired = try jobs.takeMonitorEvents(ctx.session, a, started + @as(i64, monitor_stream.DEFAULT_TIMEOUT_MS));
    defer monitor_stream.freeNotices(a, expired);
    try testing.expectEqual(@as(usize, 1), expired.len);
    try testing.expectEqual(@as(?monitor_stream.End, .{ .expired = .{ .after_ms = monitor_stream.DEFAULT_TIMEOUT_MS, .events_delivered = 1 } }), expired[0].end);
    try testing.expect((jobs.get(job_id) orelse return error.JobNotFound).status != .running);
}

test "Monitor with monitor_events: persistent monitors report no timeout" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = testing.allocator;
    const JobRegistry = @import("../core/job_registry.zig").JobRegistry;
    var jobs = try JobRegistry.init(a);
    defer jobs.deinit();
    var ctx = ToolContext.simple(a);
    ctx.jobs = &jobs;
    ctx.preview = .{ .monitor_events = true };
    const out = try execute(&ctx, "{\"command\":\"true\",\"description\":\"p\",\"persistent\":true}");
    defer a.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "\"persistent\":true") != null);
    const job_id = common.extractJsonArg(out, "job_id") orelse return error.MissingJobId;
    try testing.expectEqual(@as(?u64, null), (jobs.get(job_id) orelse return error.JobNotFound).kind.monitor.timeout_ms);
}

test "a real POSIX signal reaches Monitor and BashOutput with its name" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = testing.allocator;
    const JobRegistry = @import("../core/job_registry.zig").JobRegistry;
    var jobs = try JobRegistry.init(a);
    defer jobs.deinit();
    const job = try jobs.spawnMonitorOwned("kill -TERM $$", null, @import("metacodes-kernel").session_id.SessionId.single, "watch", null);
    try waitForExit(&jobs, job.idSlice());
    const notices = try jobs.takeMonitorEvents(@import("metacodes-kernel").session_id.SessionId.single, a, (jobs.get(job.idSlice()) orelse return error.JobNotFound).started_ms);
    defer monitor_stream.freeNotices(a, notices);
    const notification = try @import("../core/job_notification.zig").renderMonitor(a, notices);
    defer a.free(notification);
    const expected_notice = try std.fmt.allocPrint(a, "<task-notification>\n<task-id>{s}</task-id>\n<summary>Monitor \"watch\" was ended by SIGTERM.</summary>\n</task-notification>", .{job.idSlice()});
    defer a.free(expected_notice);
    try testing.expectEqualStrings(expected_notice, notification);
    const ctx = ToolContext{ .allocator = a, .jobs = &jobs };
    const args = try std.fmt.allocPrint(a, "{{\"job_id\":\"{s}\",\"stdout\":false,\"stderr\":false}}", .{job.idSlice()});
    defer a.free(args);
    const result = try @import("bash_output.zig").execute(&ctx, args);
    defer a.free(result);
    const expected_result = try std.fmt.allocPrint(a, "{{\"job_id\":\"{s}\",\"status\":\"killed\",\"exit_code\":-15,\"signal\":\"SIGTERM\",\"waited_ms\":0,\"returned_on\":\"exit\"}}", .{job.idSlice()});
    defer a.free(expected_result);
    try testing.expectEqualStrings(expected_result, result);
}

test "an unknown POSIX signal is reported by number" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = testing.allocator;
    const Event = @import("../core/job_registry.zig").JobExitEvent;
    var event = Event{
        .id = "000000000001".*,
        .status = .killed,
        .exit_code = -127,
        .started_ms = 0,
        .ended_ms = 1000,
        .command_preview = try a.dupe(u8, "cmd"),
        .stdout_unread = 0,
        .stderr_unread = 0,
    };
    defer event.deinit(a);
    if (comptime @hasField(Event, "signal")) event.signal = 127;
    const actual = try @import("../core/job_notification.zig").render(a, &.{event});
    defer a.free(actual);
    try testing.expectEqualStrings("<task-notification>\n<task-id>000000000001</task-id>\n<status>killed</status>\n<exit-code>-127</exit-code>\n<summary>Background job `cmd` was ended by signal 127 after 1s. Unread output: stdout 0 bytes, stderr 0 bytes. Read it with BashOutput(job_id=\"000000000001\"); do not re-run the command.</summary>\n</task-notification>", actual);
}

test "Monitor hidden end names a signal or stop and keeps natural exit codes" {
    const a = testing.allocator;
    const JobRegistry = @import("../core/job_registry.zig").JobRegistry;
    const JobEntry = @import("../core/job_registry.zig").JobEntry;
    const owner = @import("metacodes-kernel").session_id.SessionId.single;
    var jobs = try JobRegistry.init(a);
    defer jobs.deinit();
    const cases = [_]struct { status: @import("../core/job_registry.zig").JobStatus, code: i32, signal: ?u8, ending: []const u8 }{
        .{ .status = .killed, .code = -15, .signal = 15, .ending = "It was ended by SIGTERM. To use the password, pass it to the target program within the same command." },
        .{ .status = .killed, .code = -9, .signal = 9, .ending = "It was ended by SIGKILL. To use the password, pass it to the target program within the same command." },
        .{ .status = .killed, .code = -9, .signal = null, .ending = "It was stopped before it exited. To use the password, pass it to the target program within the same command." },
        .{ .status = .exited, .code = 0, .signal = null, .ending = "Exit code 0. To use the password, pass it to the target program within the same command." },
        .{ .status = .exited, .code = 1, .signal = null, .ending = "Exit code 1. To use the password, pass it to the target program within the same command." },
        .{ .status = .exited, .code = -1, .signal = null, .ending = "Exit code -1. To use the password, pass it to the target program within the same command." },
    };
    for (cases) |case| {
        if (@import("builtin").os.tag == .windows and case.signal != null) continue;
        const job = try jobs.spawnMonitorOwned("exit 0", null, owner, "w", null);
        try waitForExit(&jobs, job.idSlice());
        const entry = &jobs.jobs.items[jobs.jobs.items.len - 1];
        entry.status = case.status;
        entry.exit_code = case.code;
        entry.output_hidden = true;
        if (comptime @hasField(JobEntry, "signal")) entry.signal = case.signal;
        const notices = try jobs.takeMonitorEvents(owner, a, entry.started_ms);
        defer monitor_stream.freeNotices(a, notices);
        const actual = try @import("../core/job_notification.zig").renderMonitor(a, notices);
        defer a.free(actual);
        const expected = try std.fmt.allocPrint(a, "<task-notification>\n<task-id>{s}</task-id>\n<summary>Monitor \"w\" Output hidden: this command read a stored password. {s}</summary>\n</task-notification>", .{ job.idSlice(), case.ending });
        defer a.free(expected);
        try testing.expectEqualStrings(expected, actual);
    }
}

test "Monitor with monitor_events: a timed monitor whose timer cannot start is not spawned" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = testing.allocator;
    const JobRegistry = @import("../core/job_registry.zig").JobRegistry;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    const marker = try std.fmt.allocPrintSentinel(a, "{s}/ran", .{root}, 0);
    defer a.free(marker);
    var jobs = try JobRegistry.init(a);
    defer jobs.deinit();
    var ctx = ToolContext.simple(a);
    ctx.jobs = &jobs;
    ctx.preview = .{ .monitor_events = true };
    ctx.cwd_abs = root;

    JobRegistry.fail_sweeper_spawn_in_tests = true;
    defer JobRegistry.fail_sweeper_spawn_in_tests = false;
    const out = try execute(&ctx, "{\"command\":\"touch ran\",\"description\":\"timed\",\"timeout_ms\":5000}");
    defer a.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "\"error\":\"spawn_failed\"") != null);
    try testing.expect(common.extractJsonArg(out, "job_id") == null);
    try testing.expectEqual(@as(usize, 0), jobs.jobs.items.len);
    testSleepMs(300);
    try testing.expect(!@import("platform").fs.exists(marker));
}

fn testSleepMs(ms: u64) void {
    var ts = std.c.timespec{ .sec = @intCast(ms / 1000), .nsec = @intCast((ms % 1000) * 1_000_000) };
    var rem: std.c.timespec = undefined;
    _ = std.c.nanosleep(&ts, &rem);
}
