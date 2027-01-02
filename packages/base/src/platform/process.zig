//! W3 可移植子进程 spawn+capture（跨平台移植 roadmap，tinykg node 8867/8868）。
//!
//! 现状病灶：8 个 fork+execve 站点（common×2/auth/job_registry/input/mcp/lsp/hooks）。Windows
//! 无 fork/exec/waitpid/killpg。本模块提供中立 `capture`（spawn 命令、抽干 stdout[+stderr]、
//! 超时/进程组 kill/abort、tick 进度、返 exit code），覆盖 common.zig 的 spawn-capture 家族。
//!
//! - **POSIX**：fork + pipe + dup2 + execve；poll 抽干双 fd 带超时+abort+字节上限；waitpid；kill killpg 整组。
//! - **Windows**：CreateProcessW + CreatePipe + **reader 线程/fd 抽干**（避 pipe 满死锁）；
//!   WaitForSingleObject 分片轮询超时+abort；GetExitCodeProcess；kill TerminateProcess。
//!
//! **解耦**：abort/tick 走 opaque 回调（`?*const anyopaque` + fn 指针），platform/ 不依赖
//! util/abort。调用方（common.zig）把自己的 AbortSignal 包成回调传入。
//!
//! 未覆盖（后续增量）：双向 pipe（MCP/LSP 长连接）。落盘 job（spawnToFiles）在 Windows 已进
//! JobObject，killJob 整棵树终止。

const std = @import("std");
const builtin = @import("builtin");

const is_windows = builtin.os.tag == .windows;
const psync = @import("sync.zig");
const pfs = @import("fs.zig");
const psignal = @import("signal.zig");
const exe_lookup = @import("exe_lookup.zig");
const paths = @import("paths.zig");
const windows_cmd = @import("windows_cmd.zig");

// Windows spawn 串行锁。bInheritHandles=TRUE 的 CreateProcessW 会把**并发线程**同窗口期
// 创建的全部可继承句柄(别人的管道写端/落盘句柄)一并塞给本次子进程。长命子进程(MCP
// server、bg job、teammate)握着别人 stdout 管道的写端 → 那条 capture 的 ReadFile 永不
// EOF → reader join 永挂(全套件多线程 spawn 实测挂死,agent/swarm/skill-fork 组必现)。
// 临界区 = 创建可继承句柄 → CreateProcessW → 关父端可继承副本;锁外做 stdin 写/等待/读。
// 正解是 PROC_THREAD_ATTRIBUTE_HANDLE_LIST 白名单(roadmap);串行化是小而正确的第一刀。
var g_spawn_serial: psync.Mutex = .{};

// Names for the overlapped stdin named pipes.  The process id plus a
// monotonic counter keeps concurrent spawns from colliding without exposing
// any caller-controlled path.
var g_stdio_pipe_nonce = std.atomic.Value(u32).init(0);

pub const CaptureError = error{ SpawnFailed, PipeFailed, ReadError, OutOfMemory, Aborted, Timeout, ChildChdirFailed, ChildExecFailed };

/// The step at which a child gave up before it ran anything of the caller's.
pub const SpawnStep = enum(u8) {
    /// `chdir` into the requested working directory refused (POSIX), or
    /// `CreateProcessW` rejected `lpCurrentDirectory` (Windows).
    chdir = 1,
    /// `execve` refused the program (POSIX), or `CreateProcessW` could not
    /// start it (Windows).
    exec = 2,
};

/// A child's own account of why it never started.
///
/// POSIX: between fork and exec the child writes this record to a
/// close-on-exec pipe and `_exit`s; a parent that reads EOF instead knows the
/// exec succeeded. Windows: derived from `GetLastError` after `CreateProcessW`
/// refused. Before this channel existed every pre-exec failure looked exactly
/// like the command itself exiting 127 with nothing on either stream — a
/// renamed working directory and a missing shell were indistinguishable from
/// a typo, and a model given that signal retries until its turn budget is gone.
pub const SpawnFailure = struct {
    step: SpawnStep,
    /// errno on POSIX; the Win32 error code on Windows.
    code: i32,
    batch_rejection: ?windows_cmd.BatchCmdRejection = null,

    /// The path named nothing: POSIX `ENOENT`, Win32 `ERROR_FILE_NOT_FOUND` /
    /// `ERROR_PATH_NOT_FOUND` / `ERROR_DIRECTORY`. Only this reading licenses a
    /// "renamed or removed" diagnosis; `EACCES`, `ENOTDIR`, `ENAMETOOLONG` are
    /// different stories and are reported as what they are.
    pub fn isNotFound(self: SpawnFailure) bool {
        if (is_windows) {
            return self.code == ERROR_FILE_NOT_FOUND or self.code == ERROR_PATH_NOT_FOUND or self.code == ERROR_DIRECTORY;
        } else {
            return self.code == @intFromEnum(std.c.E.NOENT);
        }
    }

    /// Symbolic form for diagnostics: "ENOENT" on POSIX, "Win32 error 267" on Windows.
    pub fn describeCode(self: SpawnFailure, buf: []u8) []const u8 {
        if (self.batch_rejection) |rejection| {
            if (rejection.tryFormatDiagnostic(buf)) |msg| return msg;
        }
        if (is_windows) {
            return std.fmt.bufPrint(buf, "Win32 error {d}", .{self.code}) catch "?";
        } else {
            if (std.enums.fromInt(std.c.E, self.code)) |e| {
                if (std.enums.tagName(std.c.E, e)) |name| {
                    return std.fmt.bufPrint(buf, "E{s}", .{name}) catch "?";
                }
            }
            return std.fmt.bufPrint(buf, "errno {d}", .{self.code}) catch "?";
        }
    }
};

/// The most recent spawn on this thread that returned `ChildChdirFailed` or
/// `ChildExecFailed`; every spawn entry point clears it first, and
/// `takeLastSpawnFailure` clears it on read. Thread-local for the reason errno
/// is: the failing call and its reader share a thread, and the primitives keep
/// their signatures.
threadlocal var last_spawn_failure: ?SpawnFailure = null;

pub fn takeLastSpawnFailure() ?SpawnFailure {
    const failure = last_spawn_failure;
    last_spawn_failure = null;
    return failure;
}

fn spawnFailureError(failure: SpawnFailure) CaptureError {
    last_spawn_failure = failure;
    return switch (failure.step) {
        .chdir => error.ChildChdirFailed,
        .exec => error.ChildExecFailed,
    };
}

/// abort 轮询回调：返 true=应中止。tick 回调：周期报告 elapsed_ms + 命令 label。
pub const TimeoutStage = enum { before_first_stdout, after_first_stdout };

pub const TimeoutClock = union(enum) {
    from_spawn,
    from_first_stdout: struct { start_within_ms: u64 },
};

pub const CaptureOpts = struct {
    /// Windows callers that need to stop descendants must contain the process before resuming it.
    tree_stop: TreeStop = .best_effort,
    timeout_ms: u64 = 0,
    timeout_clock: TimeoutClock = .from_spawn,
    max_bytes: usize = 16 << 20,
    /// false → 子进程 stderr 丢弃（→/dev/null / NUL），结果 stderr 为空。
    want_stderr: bool = true,
    /// true → 超时时返回**已读部分输出**（Ok，timed_out=true，进程已 kill）而非 error.Timeout。
    /// 安全语义场景用（如 permission hook：慢但已产出 block 决策的 hook 超时也要保留其部分输出判决，
    /// 否则 fail-open 漏判）。默认 false（超时=error.Timeout，丢弃输出）。
    timeout_partial: bool = false,
    stdin_data: ?[]const u8 = null,
    /// true → 子进程继承父进程环境变量（POSIX environ / Windows 默认继承）；false → POSIX 空环境
    /// （工具用绝对路径，硬化），Windows 始终继承（CreateProcessW lpEnvironment=null）。
    inherit_env: bool = false,
    abort_ctx: ?*const anyopaque = null,
    abort_poll: ?*const fn (?*const anyopaque) bool = null,
    tick_ctx: ?*const anyopaque = null,
    tick_cb: ?*const fn (?*const anyopaque, elapsed_ms: u64, label: []const u8) void = null,
    tick_interval_ms: u64 = 2000,
    /// 非 null → 子进程在 spawn 时 chdir 到此目录(仅影响子进程,父进程 cwd 不变)。
    /// null → 继承父进程 cwd。借用切片,spawn 时消费,不持有。
    cwd: ?[]const u8 = null,
};

pub const Captured = struct {
    stdout: []u8, // owned
    stderr: []u8, // owned（want_stderr=false 时为空 slice）
    exit_code: i32,
    timed_out: bool = false, // 仅 timeout_partial=true 时有意义：超时被 kill 但返了部分输出。
    capture_complete: bool = true,
    timeout_stage: ?TimeoutStage = null,
    // 超时(非 timeout_partial) → error.Timeout；abort → error.Aborted；cap 命中 → Ok（返部分，进程已 kill）。
};

/// spawn argv、抽干 stdout[+stderr]、返回结果。timeout_ms==0 无超时。
pub fn capture(argv: []const ?[*:0]const u8, allocator: std.mem.Allocator, opts: CaptureOpts) CaptureError!Captured {
    last_spawn_failure = null;
    if (is_windows) return captureWindows(argv, allocator, opts);
    return capturePosix(argv, allocator, opts);
}

pub fn describeArgv(buf: *[1024]u8, argv: []const ?[*:0]const u8) []const u8 {
    var written: usize = 0;
    for (argv, 0..) |a_opt, idx| {
        if (idx >= 8) {
            const tail = " ...";
            if (written + tail.len < buf.len) {
                @memcpy(buf[written..][0..tail.len], tail);
                written += tail.len;
            }
            break;
        }
        const a = a_opt orelse break;
        const sp = std.mem.span(@as([*:0]const u8, a));
        const need = if (idx == 0) sp.len else sp.len + 1;
        if (written + need >= buf.len) break;
        if (idx != 0) {
            buf[written] = ' ';
            written += 1;
        }
        @memcpy(buf[written..][0..sp.len], sp);
        written += sp.len;
    }
    return buf[0..written];
}

pub fn captureWithSpawnRetry(argv: []const ?[*:0]const u8, allocator: std.mem.Allocator, opts: CaptureOpts) CaptureError!Captured {
    return capture(argv, allocator, opts) catch |e| switch (e) {
        error.Timeout, error.Aborted, error.OutOfMemory => return e,
        error.ChildChdirFailed, error.ChildExecFailed => return e,
        else => {
            psync.sleepMs(150);
            return capture(argv, allocator, opts);
        },
    };
}

/// 便捷：只捕 stdout（stderr 丢弃），无 abort/tick。
pub fn captureStdout(argv: []const ?[*:0]const u8, allocator: std.mem.Allocator, timeout_ms: u64, max_bytes: usize) CaptureError!Captured {
    return capture(argv, allocator, .{ .timeout_ms = timeout_ms, .max_bytes = max_bytes, .want_stderr = false });
}

/// spawn argv、**继承父进程 stdio**（交互式，如 $EDITOR）、等待，返回 exit code。
/// POSIX：fork+execve(inherit fd 0/1/2)+waitpid；Windows：CreateProcessW(继承 console)+Wait。
pub fn runInherit(argv: []const ?[*:0]const u8, inherit_env: bool) CaptureError!i32 {
    last_spawn_failure = null;
    if (is_windows) {
        const a = std.heap.page_allocator;
        const cmdline = buildWindowsCmdline(a, argv) catch return error.SpawnFailed;
        defer a.free(cmdline);
        var si = std.mem.zeroes(win.STARTUPINFOW);
        si.cb = @sizeOf(win.STARTUPINFOW); // 不设 USESTDHANDLES → 子进程继承本进程 console
        var pi = std.mem.zeroes(win.PROCESS.INFORMATION);
        if (win.kernel32.CreateProcessW(null, cmdline.ptr, null, null, @enumFromInt(0), .{}, null, null, &si, &pi) == .FALSE) return windowsSpawnFailure(GetLastError(), null);
        _ = WaitForSingleObject(pi.hProcess, INFINITE);
        var code: win.DWORD = 0;
        _ = GetExitCodeProcess(pi.hProcess, &code);
        win.CloseHandle(pi.hProcess);
        win.CloseHandle(pi.hThread);
        return @bitCast(code);
    }
    serialLock();
    const report = ReportPipe.open() orelse {
        serialUnlock();
        return error.PipeFailed;
    };
    const pid = std.c.fork();
    if (pid < 0) {
        report.closeBoth();
        serialUnlock();
        return error.SpawnFailed;
    }
    if (pid == 0) execChild(argv, inherit_env, null, report.wr);
    _ = std.c.close(report.wr);
    serialUnlock();
    if (awaitChildReport(report, pid)) |failure| return spawnFailureError(failure);
    return posixExitCode(waitpidRetry(pid));
}

pub fn execReplacing(argv: []const ?[*:0]const u8) CaptureError {
    last_spawn_failure = null;
    if (!is_windows) {
        const argv0 = argv[0] orelse return error.SpawnFailed;
        _ = std.c.execve(argv0, @as([*:null]const ?[*:0]const u8, @ptrCast(argv.ptr)), @ptrCast(std.c.environ));
        last_spawn_failure = .{ .step = .exec, .code = currentErrno() };
        return error.ChildExecFailed;
    }
    const a = std.heap.page_allocator;
    const cmdline = buildWindowsCmdline(a, argv) catch return error.SpawnFailed;
    defer a.free(cmdline);
    var si = std.mem.zeroes(win.STARTUPINFOW);
    si.cb = @sizeOf(win.STARTUPINFOW);
    si.dwFlags = win.STARTF_USESTDHANDLES;
    var inherit_handles: [4]win.HANDLE = undefined;
    var inherit_count: usize = 0;
    const std_ids = [3]win.DWORD{ STD_INPUT_HANDLE, STD_OUTPUT_HANDLE, STD_ERROR_HANDLE };
    const std_slots = [3]*?win.HANDLE{ &si.hStdInput, &si.hStdOutput, &si.hStdError };
    for (std_ids, std_slots) |id, slot| {
        const handle = GetStdHandle(id) orelse continue;
        if (handle == win.INVALID_HANDLE_VALUE) continue;
        if (SetHandleInformation(handle, HANDLE_FLAG_INHERIT, HANDLE_FLAG_INHERIT) == 0) continue;
        slot.* = handle;
        appendUniqueHandle(&inherit_handles, &inherit_count, handle);
    }
    if (inherit_count == 0) {
        const nul_r = try openNulRead();
        si.hStdInput = nul_r;
        appendUniqueHandle(&inherit_handles, &inherit_count, nul_r);
    }
    const job = CreateJobObjectW(null, null) orelse return error.SpawnFailed;
    var limits = std.mem.zeroes(JOBOBJECT_EXTENDED_LIMIT_INFORMATION);
    limits.basic.limit_flags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE | JOB_OBJECT_LIMIT_BREAKAWAY_OK;
    if (SetInformationJobObject(job, JobObjectExtendedLimitInformation, &limits, @sizeOf(JOBOBJECT_EXTENDED_LIMIT_INFORMATION)) == 0) {
        win.CloseHandle(job);
        return error.SpawnFailed;
    }
    var pi = std.mem.zeroes(win.PROCESS.INFORMATION);
    serialLock();
    const process_result = createProcessWithHandleList(cmdline.ptr, .{ .create_suspended = true }, null, &si, &pi, inherit_handles[0..inherit_count]) catch {
        serialUnlock();
        win.CloseHandle(job);
        return error.SpawnFailed;
    };
    serialUnlock();
    if (process_result.created == .FALSE) {
        win.CloseHandle(job);
        return windowsSpawnFailure(process_result.error_code, null);
    }
    if (AssignProcessToJobObject(job, pi.hProcess) == 0 or ResumeThread(pi.hThread) == std.math.maxInt(win.DWORD)) {
        _ = TerminateProcess(pi.hProcess, 1);
        _ = WaitForSingleObject(pi.hProcess, 2000);
        win.CloseHandle(pi.hThread);
        win.CloseHandle(pi.hProcess);
        win.CloseHandle(job);
        return error.SpawnFailed;
    }
    win.CloseHandle(pi.hThread);
    _ = SetConsoleCtrlHandler(ignoreInterrupt, .TRUE);
    _ = WaitForSingleObject(pi.hProcess, INFINITE);
    var code: win.DWORD = 1;
    _ = GetExitCodeProcess(pi.hProcess, &code);
    ExitProcess(code);
}

fn ignoreInterrupt(event: win.DWORD) callconv(.winapi) win.BOOL {
    const CTRL_C_EVENT: win.DWORD = 0;
    const CTRL_BREAK_EVENT: win.DWORD = 1;
    return if (event == CTRL_C_EVENT or event == CTRL_BREAK_EVENT) .TRUE else .FALSE;
}

/// spawn argv、**detached**（关闭 stdio、不等待，fire-and-forget，如打开浏览器）。
/// POSIX：fork+setpgid+close(0/1/2)+execve，父不 waitpid；Windows：CreateProcessW(DETACHED_PROCESS)。
pub fn spawnDetached(argv: []const ?[*:0]const u8, inherit_env: bool) CaptureError!void {
    last_spawn_failure = null;
    if (is_windows) {
        const a = std.heap.page_allocator;
        const cmdline = buildWindowsCmdline(a, argv) catch return error.SpawnFailed;
        defer a.free(cmdline);
        var si = std.mem.zeroes(win.STARTUPINFOW);
        si.cb = @sizeOf(win.STARTUPINFOW);
        var pi = std.mem.zeroes(win.PROCESS.INFORMATION);
        if (win.kernel32.CreateProcessW(null, cmdline.ptr, null, null, @enumFromInt(0), .{ .detached_process = true }, null, null, &si, &pi) == .FALSE) return windowsSpawnFailure(GetLastError(), null);
        win.CloseHandle(pi.hProcess);
        win.CloseHandle(pi.hThread);
        return;
    }
    serialLock();
    const report = ReportPipe.open() orelse {
        serialUnlock();
        return error.PipeFailed;
    };
    const pid = std.c.fork();
    if (pid < 0) {
        report.closeBoth();
        serialUnlock();
        return error.SpawnFailed;
    }
    if (pid == 0) {
        _ = std.c.setpgid(0, 0);
        _ = std.c.close(0);
        _ = std.c.close(1);
        _ = std.c.close(2);
        // Detached like spawnService: keeps none of the caller's descriptors.
        markInheritedCloseOnExec();
        execChild(argv, inherit_env, null, report.wr);
    }
    _ = std.c.close(report.wr);
    serialUnlock();
    // 父：fire-and-forget，不 waitpid（对齐原 openBrowser）——除非子进程根本没起来:
    // 那时 awaitChildReport 已把它收尸,这里只把原因交出去。
    if (awaitChildReport(report, pid)) |failure| return spawnFailureError(failure);
}

/// Start a long-lived background service: no controlling terminal, its own
/// session, stdin from the null device, stdout and stderr appended to
/// `log_fd` (opened by the caller, inheritable; the caller closes it after).
/// The service is not this process's child, so it outlives it and is never
/// left as a zombie: POSIX forks an intermediate that calls `setsid`, forks
/// the service and exits at once, and is reaped here. The report pipe still
/// tells an exec failure of the service apart from a successful start.
/// Windows: a windowless process whose handle is released immediately,
/// created outside the caller's Job Object when that job allows breakaway.
pub fn spawnService(argv: []const ?[*:0]const u8, log_fd: c_int) CaptureError!void {
    last_spawn_failure = null;
    if (is_windows) {
        const handle = try spawnToFilesIn(argv, log_fd, log_fd, null, true, null, .service);
        releaseExited(handle);
        return;
    }
    serialLock();
    const report = ReportPipe.open() orelse {
        serialUnlock();
        return error.PipeFailed;
    };
    const pid = std.c.fork();
    if (pid < 0) {
        report.closeBoth();
        serialUnlock();
        return error.SpawnFailed;
    }
    if (pid == 0) {
        // Intermediate: between fork and exec only async-signal-safe calls.
        _ = std.c.setsid();
        const null_fd = std.c.open("/dev/null", .{ .ACCMODE = .RDONLY }, @as(std.c.mode_t, 0));
        if (null_fd < 0 or std.c.dup2(null_fd, 0) < 0 or std.c.dup2(log_fd, 1) < 0 or std.c.dup2(log_fd, 2) < 0) {
            reportChildFailure(report.wr, .exec, currentErrno());
            std.c._exit(127);
        }
        if (null_fd > 2) _ = std.c.close(null_fd);
        if (log_fd > 2) _ = std.c.close(log_fd);
        // The service outlives this process: it must not keep a descriptor
        // this process inherited without close-on-exec (a shell's process
        // substitution, a caller's pass_fds), or whoever reads that pipe
        // never sees EOF. The report pipe still closes on exec as before.
        markInheritedCloseOnExec();
        const service = std.c.fork();
        if (service < 0) {
            reportChildFailure(report.wr, .exec, currentErrno());
            std.c._exit(127);
        }
        if (service == 0) execChild(argv, true, null, report.wr);
        std.c._exit(0);
    }
    _ = std.c.close(report.wr);
    serialUnlock();
    // EOF arrives once the service has exec'd (close-on-exec) and the
    // intermediate has exited; a failure record means it never started.
    if (awaitChildReport(report, pid)) |failure| return spawnFailureError(failure);
    _ = waitpidRetry(pid);
}

// ============================================================================
// 长连接双向 pipe 子进程（MCP/LSP stdio transport：spawn + 持久 stdin/stdout + terminate）
// ============================================================================

/// 长连接子进程句柄：持有进程 + stdin(父写)/stdout(父读) 端点。POSIX=pid+fd；Windows=HANDLE。
pub const PipeChild = struct {
    proc: if (is_windows) ?win.HANDLE else std.c.pid_t,
    job: if (is_windows) ?win.HANDLE else void = if (is_windows) null else {},
    stdin_h: if (is_windows) ?win.HANDLE else std.c.fd_t,
    stdout_h: if (is_windows) ?win.HANDLE else std.c.fd_t,
    /// Windows anonymous pipes are synchronous handles, so WriteFile can
    /// block forever when the child stops draining stdin.  The long-lived
    /// stdio transport uses a named pipe with an overlapped parent write end
    /// instead.  Keep this bit on the handle so callers that do not need a
    /// deadline (LSP, for example) still use the same safe write path.
    stdin_overlapped: bool = false,
    reaped: if (is_windows) void else bool = if (is_windows) {} else false,
    terminated: bool = false,
    group_killed: bool = false,
    stripped_batch_path_segments: usize = 0,
    cached_exit: i32 = 0,

    /// 写子进程 stdin。返回写出字节数（<0=错误）。
    pub fn write(self: *const PipeChild, data: []const u8) isize {
        if (is_windows) {
            if (self.stdin_overlapped) {
                return @intCast(self.writeWithDeadlineWindows(data, null) catch return -1);
            }
            const h = self.stdin_h orelse return -1;
            var wrote: win.DWORD = 0;
            if (WriteFile(h, data.ptr, @intCast(@min(data.len, std.math.maxInt(win.DWORD))), &wrote, null) == 0) return -1;
            return @intCast(wrote);
        }
        return std.c.write(self.stdin_h, data.ptr, data.len);
    }

    pub const WriteError = error{ Timeout, WriteFailed };

    /// Write one chunk, honoring an absolute monotonic deadline on POSIX and
    /// when the Windows stdin endpoint is overlapped.  Anonymous pipes cannot be made
    /// overlapped, hence spawnPipesWindows uses a named pipe for this endpoint.
    /// The operation is always completed (or cancelled and drained) before
    /// returning, so closing/terminating a child cannot leave a worker or an
    /// in-flight OVERLAPPED touching freed memory.
    pub fn writeWithDeadline(self: *const PipeChild, data: []const u8, deadline_ms: ?i64) WriteError!usize {
        if (is_windows and self.stdin_overlapped) return self.writeWithDeadlineWindows(data, deadline_ms);
        if (!is_windows) if (deadline_ms) |deadline| return self.writeWithDeadlinePosix(data, deadline);
        const n = self.write(data);
        if (n <= 0) return error.WriteFailed;
        return @intCast(n);
    }

    fn writeWithDeadlinePosix(self: *const PipeChild, data: []const u8, deadline_ms: i64) WriteError!usize {
        const flags = std.c.fcntl(self.stdin_h, std.c.F.GETFL);
        if (flags < 0) return error.WriteFailed;
        const nonblock: c_int = @bitCast(std.c.O{ .NONBLOCK = true });
        if (std.c.fcntl(self.stdin_h, std.c.F.SETFL, flags | nonblock) < 0) return error.WriteFailed;
        defer _ = std.c.fcntl(self.stdin_h, std.c.F.SETFL, flags);
        while (true) {
            const n = std.c.write(self.stdin_h, data.ptr, data.len);
            if (n > 0) return @intCast(n);
            if (n == 0 or !(pfs.lastErrnoIs(.AGAIN) or pfs.lastErrnoIs(.INTR))) return error.WriteFailed;
            const left = deadline_ms - nowMs();
            if (left <= 0) return error.Timeout;
            var pfds = [_]std.c.pollfd{.{ .fd = self.stdin_h, .events = std.c.POLL.OUT, .revents = 0 }};
            _ = std.c.poll(&pfds, 1, @intCast(@min(left, 100)));
        }
    }

    fn writeWithDeadlineWindows(self: *const PipeChild, data: []const u8, deadline_ms: ?i64) WriteError!usize {
        const h = self.stdin_h orelse return error.WriteFailed;
        const event = CreateEventW(null, 1, 0, null) orelse return error.WriteFailed;
        if (event == win.INVALID_HANDLE_VALUE) return error.WriteFailed;
        defer win.CloseHandle(event);

        var overlapped = std.mem.zeroes(WIN_OVERLAPPED);
        overlapped.hEvent = event;
        var wrote: win.DWORD = 0;
        const count: win.DWORD = @intCast(@min(data.len, std.math.maxInt(win.DWORD)));
        if (WriteFile(h, data.ptr, count, &wrote, @ptrCast(&overlapped)) == 0) {
            const code = GetLastError();
            if (code != ERROR_IO_PENDING) return error.WriteFailed;
        } else {
            return @intCast(wrote);
        }

        const wait_ms: win.DWORD = if (deadline_ms) |deadline| blk: {
            const now = nowMs();
            if (now >= deadline) break :blk 0;
            break :blk @intCast(@min(deadline - now, std.math.maxInt(win.DWORD)));
        } else INFINITE;
        const wait_result = WaitForSingleObject(event, wait_ms);
        if (wait_result != 0) {
            _ = CancelIoEx(h, @ptrCast(&overlapped));
            // Cancellation is asynchronous.  Drain the completion before
            // releasing the event/OVERLAPPED storage.
            _ = WaitForSingleObject(event, INFINITE);
            return if (wait_result == WAIT_TIMEOUT_) error.Timeout else error.WriteFailed;
        }
        if (GetOverlappedResult(h, @ptrCast(&overlapped), &wrote, 0) == 0) return error.WriteFailed;
        return @intCast(wrote);
    }

    /// 读子进程 stdout。返回读到字节数（0=EOF，<0=错误）。
    pub fn read(self: *const PipeChild, buf: []u8) isize {
        if (is_windows) {
            const h = self.stdout_h orelse return -1;
            var got: win.DWORD = 0;
            if (ReadFile(h, buf.ptr, @intCast(@min(buf.len, std.math.maxInt(win.DWORD))), &got, null) == 0) return -1; // ERROR_BROKEN_PIPE 等
            return @intCast(got);
        }
        return std.c.read(self.stdout_h, buf.ptr, buf.len);
    }

    /// stdout 是否在 timeout_ms 内可读（abort-aware 守卫用：超时回查 abort 再 poll）。
    /// 返 true=有数据可读 or EOF/错误（read 不会无限阻塞）；false=超时无数据。
    /// POSIX=poll；Windows=PeekNamedPipe 轮询（pipe HANDLE 无 poll）。
    /// stdin 是否在 timeout_ms 内可写。子进程停止排空 stdin 时,写会在管道满后
    /// 阻塞;调用方据此在 deadline 内放弃,而不是无限期挂住。
    ///
    /// **Windows 例外**:匿名管道没有可移植的"可写"查询,这里恒返 true.
    /// Deadline-aware callers must use `writeWithDeadline`; the stdio bridge's
    /// Windows endpoint is an overlapped named pipe, so that write path can
    /// cancel a pending operation even though readiness itself is unavailable.
    pub fn pollWritable(self: *const PipeChild, timeout_ms: u32) bool {
        if (is_windows) {
            return true;
        }
        if (self.stdin_h < 0) return true;
        var pfds = [_]std.c.pollfd{.{ .fd = self.stdin_h, .events = std.c.POLL.OUT, .revents = 0 }};
        return std.c.poll(&pfds, 1, @intCast(timeout_ms)) > 0;
    }

    pub fn pollReadable(self: *const PipeChild, timeout_ms: u32) bool {
        if (is_windows) {
            const h = self.stdout_h orelse return true;
            const deadline = nowMs() + @as(i64, timeout_ms);
            while (true) {
                var avail: win.DWORD = 0;
                if (PeekNamedPipe(h, null, 0, null, &avail, null) == 0) return true; // 错误/EOF → 交给 read
                if (avail > 0) return true;
                if (nowMs() >= deadline) return false;
                Sleep(10);
            }
        }
        if (self.stdout_h < 0) return true;
        var pfds = [_]std.c.pollfd{.{ .fd = self.stdout_h, .events = std.c.POLL.IN, .revents = 0 }};
        return std.c.poll(&pfds, 1, @intCast(timeout_ms)) > 0;
    }

    /// 关闭 stdin 端（发 EOF 给子进程，如 LSP shutdown）。
    pub fn closeStdin(self: *PipeChild) void {
        if (is_windows) {
            if (self.stdin_h) |h| {
                self.stdin_h = null;
                win.CloseHandle(h);
            }
        } else if (self.stdin_h >= 0) {
            const fd = self.stdin_h;
            self.stdin_h = -1;
            _ = std.c.close(fd);
        }
    }

    /// 关闭 stdout 端。
    pub fn closeStdout(self: *PipeChild) void {
        if (is_windows) {
            if (self.stdout_h) |h| {
                self.stdout_h = null;
                win.CloseHandle(h);
            }
        } else if (self.stdout_h >= 0) {
            const fd = self.stdout_h;
            self.stdout_h = -1;
            _ = std.c.close(fd);
        }
    }

    /// Whether the child has exited, without blocking. When it has, it is
    /// reaped (POSIX `waitpid`) or its process handle is closed (Windows).
    /// On POSIX a child killed by a signal reports the negated signal number.
    pub fn tryWait(self: *PipeChild) ReapStatus {
        if (is_windows) {
            const h = self.proc orelse return .{ .exited = self.cached_exit };
            const status = reapPid(h);
            switch (status) {
                .running => return .running,
                .exited => |code| {
                    self.proc = null;
                    self.cached_exit = code;
                    win.CloseHandle(h);
                    return .{ .exited = code };
                },
            }
        }
        if (self.reaped) return .{ .exited = self.cached_exit };
        const status = reapPid(self.proc);
        if (status == .exited) {
            self.reaped = true;
            self.cached_exit = status.exited;
        }
        return status;
    }

    /// Kill the child together with everything it started: on POSIX the
    /// child leads its own process group (`setpgid` at spawn), which gets
    /// SIGTERM, then SIGKILL 50 ms later; Windows terminates its Job Object.
    /// Does not reap: follow with `tryWait`. Safe after the child itself has
    /// exited, while descendants live on.
    pub fn killGroup(self: *PipeChild) void {
        if (self.terminated or self.group_killed) return;
        self.group_killed = true;
        if (is_windows) {
            killTreeWindows(self.proc, self.job);
        } else {
            killGroupPosix(self.proc);
        }
    }

    pub fn terminate(self: *PipeChild) void {
        if (is_windows) {
            if (self.terminated or (self.proc == null and self.job == null)) {
                self.terminated = true;
                return;
            }
            if (!self.group_killed and !waitTreeExitedWindows(self.proc, self.job, PIPE_TERMINATE_GRACE_MS)) {
                killTreeWindows(self.proc, self.job);
            }
            closeTreeHandlesWindows(&self.proc, &self.job);
            self.terminated = true;
        } else {
            if (self.reaped) {
                self.terminated = true;
                return;
            }
            killJob(self.proc);
            reapBlocking(self.proc);
            self.reaped = true;
            self.terminated = true;
        }
    }
};

/// spawn 长连接子进程，返回持久 stdin(父写)/stdout(父读) 端点。stderr 丢弃（→null/NUL）。
pub fn spawnPipes(argv: []const ?[*:0]const u8, inherit_env: bool, cwd: ?[]const u8) CaptureError!PipeChild {
    return spawnPipesWith(argv, .{ .inherit_env = inherit_env, .cwd = cwd });
}

pub const PipeSpawnOptions = struct {
    /// Exact child environment as `KEY=VALUE` entries, borrowed for the call.
    /// null keeps the `inherit_env` behaviour.
    env: ?[]const [:0]const u8 = null,
    /// Used only when `env` is null: POSIX inherits the parent environment
    /// when true and passes an empty one when false; Windows always inherits.
    inherit_env: bool = false,
    cwd: ?[]const u8 = null,
    /// Open descriptor (a CRT fd on Windows) that receives the child's
    /// stderr, borrowed for the call; null discards stderr.
    stderr_fd: ?c_int = null,
    allow_batch_wrapper: bool = false,
};

/// `spawnPipes` with an explicit environment and a stderr destination
/// (MCP stdio servers: the environment is the configured one, and server
/// diagnostics go to a log the user can read).
pub fn spawnPipesWith(argv: []const ?[*:0]const u8, options: PipeSpawnOptions) CaptureError!PipeChild {
    last_spawn_failure = null;
    if (is_windows) return spawnPipesWindows(argv, options);
    return spawnPipesPosix(argv, options);
}

fn spawnPipesPosix(argv: []const ?[*:0]const u8, options: PipeSpawnOptions) CaptureError!PipeChild {
    const cwd = options.cwd;
    // The child may not allocate between fork and execve: build envp here.
    var envp_storage: ?[]?[*:0]const u8 = null;
    defer if (envp_storage) |storage| std.heap.page_allocator.free(storage);
    if (options.env) |entries| {
        const storage = std.heap.page_allocator.alloc(?[*:0]const u8, entries.len + 1) catch return error.SpawnFailed;
        for (entries, 0..) |entry, index| storage[index] = entry.ptr;
        storage[entries.len] = null;
        envp_storage = storage;
    }
    const envp: [*:null]const ?[*:0]const u8 = if (envp_storage) |storage|
        @ptrCast(storage.ptr)
    else if (options.inherit_env)
        @ptrCast(std.c.environ)
    else
        &.{null};
    var in_pipe: [2]std.c.fd_t = undefined; // 父写 → 子读
    var out_pipe: [2]std.c.fd_t = undefined; // 子写 → 父读
    // 从建第一条 pipe 到父端关完子进程侧的端,持 fork 串行锁(见 g_fork_serial)。
    serialLock();
    var fork_locked = true;
    defer if (fork_locked) serialUnlock();
    if (!openPipeCloexec(&in_pipe)) return error.PipeFailed;
    if (!openPipeCloexec(&out_pipe)) {
        closePair(in_pipe);
        return error.PipeFailed;
    }
    const report = ReportPipe.open() orelse {
        closePair(in_pipe);
        closePair(out_pipe);
        return error.PipeFailed;
    };
    const pid = std.c.fork();
    if (pid < 0) {
        closePair(in_pipe);
        closePair(out_pipe);
        report.closeBoth();
        return error.SpawnFailed;
    }
    if (pid == 0) {
        _ = std.c.setpgid(0, 0);
        _ = std.c.close(in_pipe[1]);
        _ = std.c.close(out_pipe[0]);
        const stderr_target = options.stderr_fd orelse std.c.open("/dev/null", .{ .ACCMODE = .WRONLY }, @as(std.c.mode_t, 0));
        wireStdioOrExit(.{ in_pipe[0], out_pipe[1], stderr_target }, report.wr);
        execChildEnvp(argv, envp, cwd, report.wr);
    }
    _ = std.c.close(in_pipe[0]); // 父不读 stdin pipe
    _ = std.c.close(out_pipe[1]); // 父不写 stdout pipe
    _ = std.c.close(report.wr);
    _ = std.c.setpgid(pid, pid);
    serialUnlock(); // 子进程侧的端全关,可继承窗口结束
    fork_locked = false;
    if (awaitChildReport(report, pid)) |failure| {
        _ = std.c.close(in_pipe[1]);
        _ = std.c.close(out_pipe[0]);
        return spawnFailureError(failure);
    }
    return .{ .proc = pid, .stdin_h = in_pipe[1], .stdout_h = out_pipe[0] };
}

const WindowsPipeLaunch = struct {
    app_w: [:0]u16,
    cmdline: [:0]u16,
    env_block: ?[]u16,
    stripped_path_segments: usize = 0,
};

fn findWindowsEnvValue(entries: []const [:0]const u8, name: []const u8) ?[]const u8 {
    var found: ?[]const u8 = null;
    for (entries) |entry| {
        const eq = std.mem.indexOfScalarPos(u8, entry, 1, '=') orelse continue;
        if (std.ascii.eqlIgnoreCase(entry[0..eq], name)) {
            found = entry[eq + 1 ..];
        }
    }
    return found;
}

fn collectWindowsPathEnv(alloc: std.mem.Allocator, entries: []const [:0]const u8) error{OutOfMemory}![]const u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(alloc);
    for (entries) |entry| {
        const eq = std.mem.indexOfScalarPos(u8, entry, 1, '=') orelse continue;
        if (!std.ascii.eqlIgnoreCase(entry[0..eq], "PATH")) continue;
        if (buf.items.len > 0) try buf.append(alloc, ';');
        try buf.appendSlice(alloc, entry[eq + 1 ..]);
    }
    return buf.toOwnedSlice(alloc);
}

fn systemDirectoryWindows(alloc: std.mem.Allocator) error{OutOfMemory}![]const u8 {
    var buf_w: [win.PATH_MAX_WIDE]u16 = undefined;
    const len = GetSystemDirectoryW(&buf_w, @intCast(buf_w.len));
    if (len > 0 and len < buf_w.len) {
        if (std.unicode.utf16LeToUtf8Alloc(alloc, buf_w[0..len])) |utf8| {
            const trimmed = std.mem.trimEnd(u8, utf8, "\\/");
            if (trimmed.len == utf8.len) return utf8;
            defer alloc.free(utf8);
            return alloc.dupe(u8, trimmed);
        } else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {},
        }
    }
    return alloc.dupe(u8, "C:\\Windows\\System32");
}

fn systemCmdExePath(alloc: std.mem.Allocator) error{OutOfMemory}![]u8 {
    const sys_dir = try systemDirectoryWindows(alloc);
    defer alloc.free(sys_dir);
    return std.fmt.allocPrint(alloc, "{s}\\cmd.exe", .{sys_dir});
}

fn unsupportedExeBatchRejection(allow_batch_wrapper: bool) ?windows_cmd.BatchCmdRejection {
    return if (allow_batch_wrapper) .unsupported_extension else null;
}

fn prepareWindowsPipeLaunch(
    scratch: std.mem.Allocator,
    argv: []const ?[*:0]const u8,
    options: PipeSpawnOptions,
) CaptureError!WindowsPipeLaunch {
    const cwd = options.cwd;
    var effective_argv = argv;
    if (effective_argv.len > 0) {
        if (effective_argv[0]) |a0| {
            if (std.mem.eql(u8, std.mem.span(a0), "/usr/bin/env")) effective_argv = effective_argv[1..];
        }
    }
    const raw_argv0_z = (if (effective_argv.len > 0) effective_argv[0] else null) orelse return error.SpawnFailed;
    const raw_argv0 = std.mem.span(raw_argv0_z);
    if (!std.unicode.utf8ValidateSlice(raw_argv0)) return error.SpawnFailed;
    if (raw_argv0.len == 0) return windowsSpawnFailure(ERROR_FILE_NOT_FOUND, cwd);

    if (windows_cmd.classifyWindowsExecutable(raw_argv0) == .batch_wrapper) {
        if (windows_cmd.hasExtendedPathPrefix(raw_argv0)) {
            if (!options.allow_batch_wrapper) return windowsSpawnFailure(ERROR_BAD_EXE_FORMAT, cwd);
            return spawnFailureError(.{
                .step = .exec,
                .code = @bitCast(ERROR_INVALID_PARAMETER),
                .batch_rejection = .extended_path_prefix,
            });
        }
        if (windows_cmd.hasReservedDeviceBasename(raw_argv0)) {
            if (!options.allow_batch_wrapper) return windowsSpawnFailure(ERROR_BAD_EXE_FORMAT, cwd);
            return spawnFailureError(.{
                .step = .exec,
                .code = @bitCast(ERROR_INVALID_PARAMETER),
                .batch_rejection = .reserved_device_name,
            });
        }
    }

    const pathext_opt: ?[]const u8 = if (options.env) |entries|
        (findWindowsEnvValue(entries, "PATHEXT") orelse (paths.envOwned(scratch, "PATHEXT") catch return error.OutOfMemory))
    else
        (paths.envOwned(scratch, "PATHEXT") catch return error.OutOfMemory);

    const resolved_exe: []const u8 = if (exe_lookup.isPathLike(.windows, raw_argv0)) blk: {
        const anchored_abs: []const u8 = if (exe_lookup.isAbsolutePath(.windows, raw_argv0)) abs_blk: {
            if (std.mem.startsWith(u8, raw_argv0, "\\\\?\\")) break :abs_blk raw_argv0;
            const copy = scratch.dupe(u8, raw_argv0) catch return error.OutOfMemory;
            for (copy) |*c| {
                if (c.* == '/') c.* = '\\';
            }
            break :abs_blk copy;
        } else rel_blk: {
            const parent_cwd_buf = scratch.alloc(u8, std.fs.max_path_bytes) catch return error.OutOfMemory;
            const parent_cwd = pfs.getCwd(parent_cwd_buf) orelse return error.SpawnFailed;
            break :rel_blk std.fs.path.resolveWindows(scratch, &.{ parent_cwd, raw_argv0 }) catch return error.OutOfMemory;
        };
        var lookup_buf: [exe_lookup.max_exe_path_bytes]u8 = undefined;
        if (exe_lookup.lookupWith(.windows, anchored_abs, "", pathext_opt, exe_lookup.realProbe, null, &lookup_buf)) |hit| {
            break :blk scratch.dupe(u8, hit) catch return error.OutOfMemory;
        }
        if (windows_cmd.classifyWindowsExecutable(anchored_abs) == .direct_pe) {
            break :blk anchored_abs;
        }
        return windowsSpawnFailure(ERROR_FILE_NOT_FOUND, cwd);
    } else blk: {
        const path_val: []const u8 = if (options.env) |entries|
            (collectWindowsPathEnv(scratch, entries) catch return error.OutOfMemory)
        else
            ((paths.envOwned(scratch, "PATH") catch return error.OutOfMemory) orelse "");
        var lookup_buf: [exe_lookup.max_exe_path_bytes]u8 = undefined;
        if (exe_lookup.lookupAbsolutePathOnlyWith(.windows, raw_argv0, path_val, pathext_opt, exe_lookup.realProbe, null, &lookup_buf)) |hit| {
            break :blk scratch.dupe(u8, hit) catch return error.OutOfMemory;
        }
        const sys_dir = systemDirectoryWindows(scratch) catch return error.OutOfMemory;
        if (exe_lookup.lookupAbsolutePathOnlyWith(.windows, raw_argv0, sys_dir, pathext_opt, exe_lookup.realProbe, null, &lookup_buf)) |hit| {
            break :blk scratch.dupe(u8, hit) catch return error.OutOfMemory;
        }
        return windowsSpawnFailure(ERROR_FILE_NOT_FOUND, cwd);
    };

    switch (windows_cmd.classifyWindowsExecutable(resolved_exe)) {
        .unsupported => {
            if (unsupportedExeBatchRejection(options.allow_batch_wrapper)) |rejection| {
                return spawnFailureError(.{
                    .step = .exec,
                    .code = @bitCast(ERROR_BAD_EXE_FORMAT),
                    .batch_rejection = rejection,
                });
            }
            return windowsSpawnFailure(ERROR_BAD_EXE_FORMAT, cwd);
        },
        .direct_pe => {
            const app_w = std.unicode.utf8ToUtf16LeAllocZ(scratch, resolved_exe) catch return error.SpawnFailed;
            const cmdline = buildWindowsCmdline(scratch, effective_argv) catch return error.SpawnFailed;
            const env_block: ?[]u16 = if (options.env) |entries|
                (buildWindowsEnvBlock(scratch, entries) catch return error.SpawnFailed)
            else
                null;
            return .{ .app_w = app_w, .cmdline = cmdline, .env_block = env_block };
        },
        .batch_wrapper => {
            if (!options.allow_batch_wrapper) return windowsSpawnFailure(ERROR_BAD_EXE_FORMAT, cwd);
            const sys_cmd = systemCmdExePath(scratch) catch return error.OutOfMemory;
            var args_list: std.ArrayList([]const u8) = .empty;
            for (effective_argv[1..]) |a_opt| {
                const a = a_opt orelse break;
                args_list.append(scratch, std.mem.span(a)) catch return error.OutOfMemory;
            }
            var rejection: windows_cmd.BatchCmdRejection = .unsupported_extension;
            const cmdline = windows_cmd.buildWindowsBatchCmdlineChecked(
                scratch,
                sys_cmd,
                resolved_exe,
                args_list.items,
                &rejection,
            ) catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                else => spawnFailureError(.{
                    .step = .exec,
                    .code = @bitCast(ERROR_INVALID_PARAMETER),
                    .batch_rejection = rejection,
                }),
            };
            const app_w = std.unicode.utf8ToUtf16LeAllocZ(scratch, sys_cmd) catch return error.SpawnFailed;
            const base_env = if (options.env) |entries|
                entries
            else
                (paths.environment(scratch) catch return error.OutOfMemory);
            const sanitized_env = windows_cmd.sanitizeBatchChildEnv(scratch, base_env) catch return error.OutOfMemory;
            const env_block = buildWindowsEnvBlock(scratch, sanitized_env.entries) catch return error.SpawnFailed;
            return .{
                .app_w = app_w,
                .cmdline = cmdline,
                .env_block = env_block,
                .stripped_path_segments = sanitized_env.stripped_path_segments,
            };
        },
    }
}

fn createPipeJobObject() ?win.HANDLE {
    const job = CreateJobObjectW(null, null) orelse return null;
    var limits = std.mem.zeroes(JOBOBJECT_EXTENDED_LIMIT_INFORMATION);
    limits.basic.limit_flags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
    if (SetInformationJobObject(
        job,
        JobObjectExtendedLimitInformation,
        &limits,
        @sizeOf(JOBOBJECT_EXTENDED_LIMIT_INFORMATION),
    ) == 0) {
        win.CloseHandle(job);
        return null;
    }
    return job;
}

fn assignPipeJobObject(job: win.HANDLE, process: win.HANDLE) bool {
    if (builtin.is_test and test_refuse_job_assignment) return false;
    return AssignProcessToJobObject(job, process) != 0;
}

fn spawnPipesWindows(argv: []const ?[*:0]const u8, options: PipeSpawnOptions) CaptureError!PipeChild {
    const cwd = options.cwd;
    var scratch_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();

    const launch = try prepareWindowsPipeLaunch(scratch, argv, options);
    if (options.stderr_fd) |fd| {
        var stripped_buf: [160]u8 = undefined;
        if (windows_cmd.formatStrippedPathDiagnostic(launch.stripped_path_segments, &stripped_buf)) |diag| {
            var line_buf: [192]u8 = undefined;
            if (std.fmt.bufPrint(&line_buf, "[metacodes] {s}\n", .{diag})) |line| {
                _ = pfs.writeAll(fd, line);
            } else |_| {}
        }
    }
    const stderr_handle: ?win.HANDLE = if (options.stderr_fd) |fd| blk: {
        const raw = _get_osfhandle(fd);
        if (raw == std.math.maxInt(usize)) return error.SpawnFailed;
        break :blk @ptrFromInt(raw);
    } else null;
    // 缺陷 B 修复:cwd 转 UTF-16(Windows CreateProcessW 第 8 参数 lpCurrentDirectory)。
    const cwd_w: ?[:0]u16 = if (cwd) |c| (std.unicode.utf8ToUtf16LeAllocZ(scratch, c) catch return error.SpawnFailed) else null;

    const job_h = createPipeJobObject() orelse return error.SpawnFailed;
    var job_owned = true;
    errdefer if (job_owned) win.CloseHandle(job_h);

    // 可继承句柄窗口期串行(见 g_spawn_serial)。
    serialLock();
    var spawn_locked = true;
    defer if (spawn_locked) serialUnlock();
    // stdin uses a named pipe because anonymous CreatePipe handles do not
    // support overlapped I/O.  The parent keeps the overlapped server/write
    // endpoint; the child receives only the synchronous client/read endpoint.
    // This makes a blocked WriteFile cancellable at the transport deadline.
    var in_wr: win.HANDLE = undefined;
    var in_rd: win.HANDLE = undefined;
    var stdin_pipe_name_buf: [128]u8 = undefined;
    const stdin_pipe_name = std.fmt.bufPrintZ(
        &stdin_pipe_name_buf,
        "\\\\.\\pipe\\metacodes-stdin-{d}-{x}-{d}",
        .{ GetCurrentProcessId(), @intFromPtr(&g_stdio_pipe_nonce), g_stdio_pipe_nonce.fetchAdd(1, .monotonic) },
    ) catch return error.PipeFailed;
    const stdin_pipe_name_w = std.unicode.utf8ToUtf16LeAllocZ(scratch, stdin_pipe_name) catch return error.PipeFailed;
    var sa = win.SECURITY_ATTRIBUTES{ .nLength = @sizeOf(win.SECURITY_ATTRIBUTES), .lpSecurityDescriptor = null, .bInheritHandle = @enumFromInt(1) };
    in_wr = CreateNamedPipeW(
        stdin_pipe_name_w.ptr,
        PIPE_ACCESS_OUTBOUND | FILE_FLAG_OVERLAPPED,
        PIPE_TYPE_BYTE | PIPE_READMODE_BYTE | PIPE_WAIT,
        1,
        64 * 1024,
        64 * 1024,
        0,
        null,
    );
    if (in_wr == win.INVALID_HANDLE_VALUE) return error.PipeFailed;
    // The server endpoint is overlapped, so ConnectNamedPipe also receives an
    // OVERLAPPED record (passing null is invalid for FILE_FLAG_OVERLAPPED).
    // Start listening before CreateFile: a synchronous client waits for the
    // server's ConnectNamedPipe call rather than establishing a connection on
    // its own.
    const connect_event = CreateEventW(null, 1, 0, null) orelse {
        win.CloseHandle(in_wr);
        return error.PipeFailed;
    };
    defer win.CloseHandle(connect_event);
    var connect_overlapped = std.mem.zeroes(WIN_OVERLAPPED);
    connect_overlapped.hEvent = connect_event;
    var connect_pending = false;
    const connect_ok = ConnectNamedPipe(in_wr, @ptrCast(&connect_overlapped));
    if (connect_ok != 0) {
        // A successful immediate connect would likewise indicate a client
        // that raced us before our own child endpoint existed.
        win.CloseHandle(in_wr);
        return error.PipeFailed;
    }
    {
        const code = GetLastError();
        // No client should be connected yet: this process has not called
        // CreateFile.  Treat an already-connected instance as a race with a
        // foreign process rather than handing that process's endpoint to the
        // child below (or blocking forever on a second CreateFile).
        if (code == ERROR_PIPE_CONNECTED) {
            win.CloseHandle(in_wr);
            return error.PipeFailed;
        }
        if (code != ERROR_IO_PENDING) {
            win.CloseHandle(in_wr);
            return error.PipeFailed;
        }
        connect_pending = code == ERROR_IO_PENDING;
    }
    // The client endpoint is the only stdin handle allowed into the child.
    in_rd = CreateFileW(
        stdin_pipe_name_w.ptr,
        0x80000000,
        0x00000001 | 0x00000002,
        &sa,
        3,
        0,
        null,
    );
    if (in_rd == win.INVALID_HANDLE_VALUE) {
        if (connect_pending) {
            _ = CancelIoEx(in_wr, @ptrCast(&connect_overlapped));
            _ = WaitForSingleObject(connect_event, INFINITE);
        }
        win.CloseHandle(in_wr);
        return error.PipeFailed;
    }
    if (connect_pending) {
        const connect_wait = WaitForSingleObject(connect_event, INFINITE);
        if (connect_wait != 0) {
            _ = CancelIoEx(in_wr, @ptrCast(&connect_overlapped));
            _ = WaitForSingleObject(connect_event, INFINITE);
            win.CloseHandle(in_rd);
            win.CloseHandle(in_wr);
            return error.PipeFailed;
        }
    }
    if (connect_pending) {
        var connected_bytes: win.DWORD = 0;
        if (GetOverlappedResult(in_wr, @ptrCast(&connect_overlapped), &connected_bytes, 0) == 0) {
            win.CloseHandle(in_rd);
            win.CloseHandle(in_wr);
            return error.PipeFailed;
        }
    }
    // CreateFile inherited the bit from SECURITY_ATTRIBUTES; set it
    // explicitly so the handle-list contract remains true if that default
    // changes in a future Windows CRT.
    if (SetHandleInformation(in_rd, HANDLE_FLAG_INHERIT, HANDLE_FLAG_INHERIT) == 0) {
        win.CloseHandle(in_rd);
        win.CloseHandle(in_wr);
        return error.PipeFailed;
    }
    var out_rd: win.HANDLE = undefined;
    var out_wr: win.HANDLE = undefined;
    if (CreatePipe(&out_rd, &out_wr, &sa, 0) == 0) {
        win.CloseHandle(in_rd);
        win.CloseHandle(in_wr);
        return error.PipeFailed;
    }
    if (SetHandleInformation(out_rd, HANDLE_FLAG_INHERIT, 0) == 0) {
        win.CloseHandle(out_rd);
        win.CloseHandle(out_wr);
        win.CloseHandle(in_rd);
        win.CloseHandle(in_wr);
        return error.PipeFailed;
    }
    if (stderr_handle) |handle| {
        if (SetHandleInformation(handle, HANDLE_FLAG_INHERIT, HANDLE_FLAG_INHERIT) == 0) {
            win.CloseHandle(out_rd);
            win.CloseHandle(out_wr);
            win.CloseHandle(in_rd);
            win.CloseHandle(in_wr);
            return error.PipeFailed;
        }
    }
    // The borrowed stderr handle is inheritable only for this CreateProcess.
    defer if (stderr_handle) |handle| {
        _ = SetHandleInformation(handle, HANDLE_FLAG_INHERIT, 0);
    };
    var si = std.mem.zeroes(win.STARTUPINFOW);
    si.cb = @sizeOf(win.STARTUPINFOW);
    si.dwFlags = win.STARTF_USESTDHANDLES;
    si.hStdInput = in_rd;
    si.hStdOutput = out_wr;
    si.hStdError = stderr_handle;
    var pi = std.mem.zeroes(win.PROCESS.INFORMATION);
    const cwd_ptr: ?[*:0]u16 = if (cwd_w) |w| w.ptr else null;
    const handle_storage = [_]win.HANDLE{ in_rd, out_wr, stderr_handle orelse in_rd };
    const inherit_handles = handle_storage[0..if (stderr_handle != null) 3 else 2];
    const process_result = createProcessWithHandleListEnv(
        launch.app_w.ptr,
        launch.cmdline.ptr,
        .{
            .create_no_window = true,
            .create_suspended = true,
            .create_unicode_environment = launch.env_block != null,
        },
        cwd_ptr,
        if (launch.env_block) |block| @ptrCast(block.ptr) else null,
        &si,
        &pi,
        inherit_handles,
    ) catch {
        win.CloseHandle(in_rd);
        win.CloseHandle(in_wr);
        win.CloseHandle(out_rd);
        win.CloseHandle(out_wr);
        return error.SpawnFailed;
    };
    const created = process_result.created;
    const create_error = process_result.error_code;
    win.CloseHandle(in_rd); // 父端关子进程侧
    win.CloseHandle(out_wr);
    serialUnlock(); // 可继承句柄的父端副本已全关
    spawn_locked = false;
    if (created == .FALSE) {
        win.CloseHandle(in_wr);
        win.CloseHandle(out_rd);
        return windowsSpawnFailure(create_error, cwd);
    }
    if (!assignPipeJobObject(job_h, pi.hProcess) or
        ResumeThread(pi.hThread) == std.math.maxInt(win.DWORD))
    {
        _ = TerminateJobObject(job_h, 1);
        _ = TerminateProcess(pi.hProcess, 1);
        _ = WaitForSingleObject(pi.hProcess, 2000);
        win.CloseHandle(pi.hThread);
        win.CloseHandle(pi.hProcess);
        win.CloseHandle(in_wr);
        win.CloseHandle(out_rd);
        return error.SpawnFailed;
    }
    win.CloseHandle(pi.hThread);
    job_owned = false;
    return .{
        .proc = pi.hProcess,
        .job = job_h,
        .stdin_h = in_wr,
        .stdout_h = out_rd,
        .stdin_overlapped = true,
        .stripped_batch_path_segments = launch.stripped_path_segments,
    };
}

// ============================================================================
// 后台 job 进程（Bash bg：spawn detached、stdout/stderr 落盘 fd、非阻塞 reap、kill）
// ============================================================================

/// 进程句柄：POSIX=pid；Windows=进程 HANDLE 与其所在的 Job Object。
pub const ProcHandle = if (is_windows) WindowsProc else std.c.pid_t;

const WindowsProc = struct {
    process: win.HANDLE,
    job: ?win.HANDLE,
};

pub const TreeStop = enum { required, best_effort };

pub var test_refuse_job_assignment: bool = false;
var test_after_service_created: ?*const fn (win.HANDLE) void = null;

extern "c" fn _get_osfhandle(fd: c_int) callconv(.c) usize; // MSVCRT fd → HANDLE（intptr）
extern "c" fn _wopen(path: [*:0]const u16, oflag: c_int, ...) callconv(.c) c_int;
extern "kernel32" fn GetCurrentProcessId() callconv(.winapi) win.DWORD;

/// 当前进程 pid。POSIX=getpid；Windows=GetCurrentProcessId(避开 std.c.getpid 在 windows
/// 返回类型不宜 `{d}` 格式化的问题)。仅用于 LSP processId 等信息性字段。
pub fn currentPid() i32 {
    // @bitCast(非 @intCast):Windows PID 是 DWORD(u32),理论可 > i32 max → @intCast 在
    // ReleaseSafe 会 panic;processId 仅信息性,位模式重解释即可(负值也无碍)。
    if (is_windows) return @bitCast(GetCurrentProcessId());
    return std.c.getpid();
}

/// spawn 后台子进程，stdout→out_fd、stderr→err_fd（已 open 的文件 fd），返回进程句柄。
/// POSIX：fork+setpgid+dup2+execve；Windows：_get_osfhandle+CreateProcessW(CREATE_NO_WINDOW)。
/// inherit_env=true（bg job 需 PATH 等）。argv 须 null 结尾。
/// cwd 非 null → 子进程在 spawn 时 chdir(借用,spawn 时消费)。
pub fn spawnToFiles(argv: []const ?[*:0]const u8, out_fd: c_int, err_fd: c_int, cwd: ?[]const u8) CaptureError!ProcHandle {
    return spawnToFilesWithEnv(argv, out_fd, err_fd, cwd, true);
}

/// Variant used by the native tool-result spool adapter. Ordinary tool
/// capture historically executes with an empty POSIX environment, while
/// background shell jobs require inheritance. Keep that authority choice at
/// the call site instead of changing `spawnToFiles` compatibility semantics.
pub fn spawnToFilesWithEnv(
    argv: []const ?[*:0]const u8,
    out_fd: c_int,
    err_fd: c_int,
    cwd: ?[]const u8,
    inherit_env: bool,
) CaptureError!ProcHandle {
    return spawnToFilesStopping(argv, out_fd, err_fd, cwd, inherit_env, null, .best_effort);
}

/// `.required`: the Windows child runs only inside its own Job Object, so
/// `killJob` reaches every descendant; a host that refuses the job gets
/// `SpawnFailed`. `.best_effort` keeps the job when it can be had and
/// otherwise runs the child alone, stopped by `TerminateProcess`. POSIX
/// stops the process group either way.
pub fn spawnToFilesStopping(
    argv: []const ?[*:0]const u8,
    out_fd: c_int,
    err_fd: c_int,
    cwd: ?[]const u8,
    inherit_env: bool,
    env: ?[]const [:0]const u8,
    tree_stop: TreeStop,
) CaptureError!ProcHandle {
    return spawnToFilesIn(argv, out_fd, err_fd, cwd, inherit_env, env, .{ .job = tree_stop });
}

const Placement = union(enum) {
    job: TreeStop,
    service,
};

fn spawnToFilesIn(
    argv: []const ?[*:0]const u8,
    out_fd: c_int,
    err_fd: c_int,
    cwd: ?[]const u8,
    inherit_env: bool,
    env: ?[]const [:0]const u8,
    placement: Placement,
) CaptureError!ProcHandle {
    last_spawn_failure = null;
    if (is_windows) {
        const out_raw = _get_osfhandle(out_fd);
        const err_raw = _get_osfhandle(err_fd);
        if (out_raw == std.math.maxInt(usize) or err_raw == std.math.maxInt(usize)) return error.SpawnFailed;
        const out_h: win.HANDLE = @ptrFromInt(out_raw);
        const err_h: win.HANDLE = @ptrFromInt(err_raw);
        const a = std.heap.page_allocator;
        const cmdline = buildWindowsCmdline(a, argv) catch return error.SpawnFailed;
        defer a.free(cmdline);
        const env_block: ?[]u16 = if (env) |entries|
            (buildWindowsEnvBlock(a, entries) catch return error.SpawnFailed)
        else
            null;
        defer if (env_block) |block| a.free(block);
        // 缺陷 B 修复:cwd 转 UTF-16。
        const cwd_w: ?[:0]u16 = if (cwd) |c| (std.unicode.utf8ToUtf16LeAllocZ(a, c) catch return error.SpawnFailed) else null;
        defer if (cwd_w) |w| a.free(w);
        // 可继承句柄窗口期串行(见 g_spawn_serial);spawn 后立即撤销落盘 fd 的可继承标记
        // ——fd 生命周期远长于本次 spawn,留着会泄给后续任何 bInheritHandles 子进程。
        serialLock();
        if (SetHandleInformation(out_h, HANDLE_FLAG_INHERIT, HANDLE_FLAG_INHERIT) == 0) {
            serialUnlock();
            return error.SpawnFailed;
        }
        if (SetHandleInformation(err_h, HANDLE_FLAG_INHERIT, HANDLE_FLAG_INHERIT) == 0) {
            _ = SetHandleInformation(out_h, HANDLE_FLAG_INHERIT, 0);
            serialUnlock();
            return error.SpawnFailed;
        }
        // Give the child an explicit NUL stdin and include it in the
        // inheritance allow-list.  A null hStdInput combined with
        // bInheritHandles=TRUE leaves the child vulnerable to inheriting an
        // unrelated caller pipe.
        const nul_r = openNulRead() catch {
            _ = SetHandleInformation(out_h, HANDLE_FLAG_INHERIT, 0);
            _ = SetHandleInformation(err_h, HANDLE_FLAG_INHERIT, 0);
            serialUnlock();
            return error.PipeFailed;
        };
        var si = std.mem.zeroes(win.STARTUPINFOW);
        si.cb = @sizeOf(win.STARTUPINFOW);
        si.dwFlags = win.STARTF_USESTDHANDLES;
        si.hStdOutput = out_h;
        si.hStdError = err_h;
        si.hStdInput = nul_r;
        var inherit_handles: [4]win.HANDLE = undefined;
        var inherit_count: usize = 0;
        appendUniqueHandle(&inherit_handles, &inherit_count, out_h);
        appendUniqueHandle(&inherit_handles, &inherit_count, err_h);
        appendUniqueHandle(&inherit_handles, &inherit_count, nul_r);
        var pi = std.mem.zeroes(win.PROCESS.INFORMATION);
        const cwd_ptr: ?win.LPCWSTR = if (cwd_w) |w| w.ptr else null;
        const process_result = createLeavingJobWhenAllowed(
            cmdline.ptr,
            .{
                .create_no_window = true,
                .create_suspended = placement == .job,
                .create_unicode_environment = env_block != null,
                .create_breakaway_from_job = placement == .service,
            },
            cwd_ptr,
            if (env_block) |block| @ptrCast(block.ptr) else null,
            &si,
            &pi,
            inherit_handles[0..inherit_count],
        ) catch {
            win.CloseHandle(nul_r);
            _ = SetHandleInformation(out_h, HANDLE_FLAG_INHERIT, 0);
            _ = SetHandleInformation(err_h, HANDLE_FLAG_INHERIT, 0);
            serialUnlock();
            return error.SpawnFailed;
        };
        const created = process_result.created;
        const create_error = process_result.error_code;
        win.CloseHandle(nul_r);
        _ = SetHandleInformation(out_h, HANDLE_FLAG_INHERIT, 0);
        _ = SetHandleInformation(err_h, HANDLE_FLAG_INHERIT, 0);
        serialUnlock();
        if (created == .FALSE) return windowsSpawnFailure(create_error, cwd);
        const tree_stop = switch (placement) {
            .job => |stop| stop,
            .service => {
                if (builtin.is_test) if (test_after_service_created) |hook| hook(pi.hProcess);
                win.CloseHandle(pi.hThread);
                return .{ .process = pi.hProcess, .job = null };
            },
        };
        const job = jobContaining(pi.hProcess);
        if (job == null and tree_stop == .required) {
            _ = TerminateProcess(pi.hProcess, 1);
            _ = WaitForSingleObject(pi.hProcess, 2000);
            win.CloseHandle(pi.hThread);
            win.CloseHandle(pi.hProcess);
            return error.SpawnFailed;
        }
        const proc: WindowsProc = .{ .process = pi.hProcess, .job = job };
        if (ResumeThread(pi.hThread) == std.math.maxInt(win.DWORD)) {
            win.CloseHandle(pi.hThread);
            killJob(proc);
            reapBlocking(proc);
            return error.SpawnFailed;
        }
        win.CloseHandle(pi.hThread);
        return proc;
    }
    var envp_storage: ?[]?[*:0]const u8 = null;
    defer if (envp_storage) |storage| std.heap.page_allocator.free(storage);
    if (env) |entries| {
        const storage = std.heap.page_allocator.alloc(?[*:0]const u8, entries.len + 1) catch return error.SpawnFailed;
        for (entries, 0..) |entry, index| storage[index] = entry.ptr;
        storage[entries.len] = null;
        envp_storage = storage;
    }
    const envp: [*:null]const ?[*:0]const u8 = if (envp_storage) |storage|
        @ptrCast(storage.ptr)
    else if (inherit_env)
        @ptrCast(std.c.environ)
    else
        &.{null};
    serialLock();
    const report = ReportPipe.open() orelse {
        serialUnlock();
        return error.PipeFailed;
    };
    const pid = std.c.fork();
    if (pid < 0) {
        report.closeBoth();
        serialUnlock();
        return error.SpawnFailed;
    }
    if (pid == 0) {
        _ = std.c.setpgid(0, 0);
        // stdin 接 /dev/null。落盘作业在自己的进程组里跑,若继承控制终端当 stdin,任何读
        // stdin 的子进程(ssh 不带 -n、交互式命令)一读就被 SIGTTIN 停成 T 态:不退出、不报错、
        // 不被收尸(2026-09-23 实录:8 个 ssh 僵尸挂在各会话下)。open 失败(-1)保持旧的继承行为。
        const in_fd = std.c.open("/dev/null", .{ .ACCMODE = .RDONLY }, @as(std.c.mode_t, 0));
        // out_fd/err_fd 是调用方开的落盘文件:父进程关着 stdio 时它们也可能落在 0..2。
        wireStdioOrExit(.{ in_fd, out_fd, err_fd }, report.wr);
        execChildEnvp(argv, envp, cwd, report.wr);
    }
    _ = std.c.close(report.wr);
    _ = std.c.setpgid(pid, pid);
    serialUnlock();
    if (awaitChildReport(report, pid)) |failure| return spawnFailureError(failure);
    return pid;
}

pub const ReapStatus = union(enum) { running, exited: i32 };

/// 非阻塞查子进程是否退出。POSIX=waitpid(WNOHANG)；Windows=WaitForSingleObject(0)+GetExitCodeProcess。
pub fn reapNonblock(h: ProcHandle) ReapStatus {
    return reapPid(if (is_windows) h.process else h);
}

fn reapPid(h: if (is_windows) win.HANDLE else std.c.pid_t) ReapStatus {
    if (is_windows) {
        // 只有 WAIT_TIMEOUT(0x102)=仍运行;WAIT_OBJECT_0(0)=已退;WAIT_FAILED(0xFFFFFFFF)/
        // WAIT_ABANDONED 等=异常,当已退处理(否则失败的 wait 让死 job 永远"运行中"卡看板)。
        const w = WaitForSingleObject(h, 0);
        if (w == WAIT_TIMEOUT_) return .running;
        var code: win.DWORD = 0;
        _ = GetExitCodeProcess(h, &code);
        return .{ .exited = @bitCast(code) };
    }
    var status: c_int = 0;
    const WNOHANG: c_int = 1;
    const rc = std.c.waitpid(h, &status, WNOHANG);
    if (rc == 0) return .running;
    return .{ .exited = posixExitCode(status) };
}

pub const KILL_GRACE_MS: u64 = 200;
const PIPE_TERMINATE_GRACE_MS: u64 = 200;
const GROUP_KILL_GRACE_MS: u64 = 50;

/// 杀子进程树 = terminate → KILL_GRACE_MS → forceKill。POSIX killpg（-pid=杀整组，因
/// spawnToFiles 已 setpgid(pid,pid) 使 pgid==pid）；不在这里收尸，未收尸的 leader 让 pgid 不被复用。
/// Windows TerminateJobObject（整棵树），并等 Job 里的进程都退出（最多 2s），之后删它们
/// 打开的文件不会撞上共享冲突。之后须 reapBlocking 收尸。
pub fn killJob(h: ProcHandle) void {
    terminate(h);
    if (!is_windows) psync.sleepMs(KILL_GRACE_MS);
    forceKill(h);
}

pub fn terminate(h: ProcHandle) void {
    if (is_windows) {
        const stopped_tree = if (h.job) |job| TerminateJobObject(job, 1) != 0 else false;
        if (!stopped_tree) _ = TerminateProcess(h.process, 1);
    } else {
        _ = std.c.kill(-h, std.c.SIG.TERM);
    }
}

pub fn forceKill(h: ProcHandle) void {
    if (is_windows) {
        if (h.job == null) return;
        killTreeWindows(h.process, h.job);
    } else {
        _ = std.c.kill(-h, std.c.SIG.KILL);
    }
}

/// reapNonblock 报告 .exited 后释放句柄：Windows 关进程与 Job 句柄（不终止 Job，进程自己
/// 留下的后代照常运行）；POSIX 已由 waitpid 收尸，无事可做。
pub fn releaseExited(h: ProcHandle) void {
    if (is_windows) {
        win.CloseHandle(h.process);
        if (h.job) |job| win.CloseHandle(job);
    }
}

/// 阻塞 reap（收尸，防僵尸）。POSIX waitpid(0)；Windows CloseHandle 进程与 Job（已 Terminate/退出）。
pub fn reapBlocking(h: ProcHandle) void {
    if (is_windows) {
        _ = WaitForSingleObject(h.process, 2000);
        win.CloseHandle(h.process);
        if (h.job) |job| win.CloseHandle(job);
    } else {
        _ = waitpidRetry(h);
    }
}

fn labelOf(argv: []const ?[*:0]const u8) []const u8 {
    const a0 = argv[0] orelse return "?";
    const full = std.mem.span(a0);
    const slash = std.mem.lastIndexOfScalar(u8, full, '/');
    return if (slash) |i| full[i + 1 ..] else full;
}

// ============================================================================
// POSIX backend
// ============================================================================

fn nowMs() i64 {
    // 显式 if/else(非 if-return 落穿):后者在 refAllDecls(zig test)下 POSIX 分支仍被分析,
    // std.c.clock_gettime 的 clockid_t=void 在 windows winapi 报错。else 块保证 comptime 死分支。
    if (is_windows) {
        // Match util/time.nowMs(), which supplies StdioTransport deadlines on
        // Windows. Mixing QPC with GetTickCount64 would make an absolute
        // deadline meaningless because the clocks have unrelated epochs.
        var frequency: i64 = 0;
        var counter: i64 = 0;
        if (QueryPerformanceFrequency(&frequency) != 0 and frequency > 0 and QueryPerformanceCounter(&counter) != 0) {
            return @intCast(@divTrunc(@as(i128, counter) * 1000, @as(i128, frequency)));
        }
        return @intCast(GetTickCount64()); // fallback if QPC is unavailable
    } else {
        var ts: std.c.timespec = undefined;
        _ = std.c.clock_gettime(std.c.CLOCK.MONOTONIC, &ts);
        return @as(i64, ts.sec) * 1000 + @divTrunc(ts.nsec, 1_000_000);
    }
}

fn posixExitCode(status: c_int) i32 {
    if ((status & 0x7f) == 0) return @as(i32, @intCast((status >> 8) & 0xff));
    return -@as(i32, @intCast(status & 0x7f));
}

fn killGroupPosix(pgid: std.c.pid_t) void {
    _ = std.c.kill(-pgid, std.c.SIG.TERM);
    psync.sleepMs(GROUP_KILL_GRACE_MS);
    _ = std.c.kill(-pgid, std.c.SIG.KILL);
}

/// fork-child 内 chdir(缺陷 B)。异步信号安全:仅栈 buffer + chdir,无 malloc/lock。
/// 成功返 true;失败或 cwd 过长返 false,errno 说明原因(调用方经报告管道交给父进程)。
/// 三处 spawn 原语共用,避免 7 行代码重复(Linus R2)。
fn chdirChild(cwd: ?[]const u8) bool {
    const c = cwd orelse return true;
    if (c.len >= std.fs.max_path_bytes) {
        std.c._errno().* = @intFromEnum(std.c.E.NAMETOOLONG);
        return false;
    }
    var cwd_z: [std.fs.max_path_bytes:0]u8 = undefined;
    @memcpy(cwd_z[0..c.len], c);
    cwd_z[c.len] = 0;
    return std.c.chdir(&cwd_z) == 0;
}

// ============================================================================
// 子进程失败报告通道(POSIX)
// ============================================================================

/// POSIX fork serial lock. Every pipe here is created close-on-exec on both
/// ends (`openPipeCloexec`): the child gets its ends through `dup2`, which
/// clears the flag on the copy, and the parent's ends never cross a later
/// exec. Without the flag, a fork on another thread would hand an end to an
/// unrelated child, whose exec'd program then holds a write end open and the
/// reader's EOF never comes. macOS has no `pipe2`, so `pipe` and the `fcntl`
/// that marks it are two steps; holding this lock from the first pipe until
/// the parent has closed every child-side end keeps any fork in this process
/// out of that gap — the rule `g_spawn_serial` already applies to inheritable
/// handles on Windows. Forks outside this module take it through
/// `forkSerialLock`/`forkSerialUnlock`.
var g_fork_serial: psync.Mutex = .{};

pub fn forkSerialLock() void {
    serialLock();
}

pub fn forkSerialUnlock() void {
    serialUnlock();
}

pub const SpawnLock = struct {
    lock: *const fn () callconv(.c) void,
    unlock: *const fn () callconv(.c) void,
};

var g_shared_spawn_lock = std.atomic.Value(?*const SpawnLock).init(null);

pub fn shareSpawnLock(shared: *const SpawnLock) void {
    if (g_shared_spawn_lock.cmpxchgStrong(null, shared, .acq_rel, .acquire)) |installed| {
        std.debug.assert(installed.?.lock == shared.lock and installed.?.unlock == shared.unlock);
    }
}

pub fn sharedSpawnLock() ?*const SpawnLock {
    return g_shared_spawn_lock.load(.acquire);
}

pub fn stopSharingSpawnLockForTest() void {
    g_shared_spawn_lock.store(null, .release);
}

fn localSerial() *psync.Mutex {
    return if (is_windows) &g_spawn_serial else &g_fork_serial;
}

pub fn localSpawnSerialLock() callconv(.c) void {
    localSerial().lock();
}

pub fn localSpawnSerialUnlock() callconv(.c) void {
    localSerial().unlock();
}

fn serialLock() void {
    if (g_shared_spawn_lock.load(.acquire)) |shared| shared.lock() else localSerial().lock();
}

fn serialUnlock() void {
    if (g_shared_spawn_lock.load(.acquire)) |shared| shared.unlock() else localSerial().unlock();
}

fn closePair(p: [2]std.c.fd_t) void {
    _ = std.c.close(p[0]);
    _ = std.c.close(p[1]);
}

/// The only way this module makes a pipe: both ends close-on-exec. The end a
/// child needs reaches it through `dup2` onto 0/1/2, which clears the flag on
/// the copy; the end the parent keeps (a stdio server's stdin and stdout for
/// the server's whole life, capture's stdin while it is fed) stays out of
/// every later exec — a sibling spawn, the TinyKG service, a Bash job. Caller
/// holds `g_fork_serial`.
fn openPipeCloexec(fds: *[2]std.c.fd_t) bool {
    if (std.c.pipe(fds) != 0) return false;
    if (!setCloseOnExec(fds[0]) or !setCloseOnExec(fds[1])) {
        closePair(fds.*);
        return false;
    }
    return true;
}

/// 阻塞收尸,EINTR 重试。被信号(SIGWINCH/SIGINT 等)打断的 waitpid 返 -1/EINTR;不重试就
/// 把已退出的子进程留成僵尸,还会把"退出码 0"报给调用方(codex R1 #2)。返回 wait status
/// (交给 posixExitCode);其它错误(ECHILD)按旧行为当 0。
fn waitpidRetry(pid: std.c.pid_t) c_int {
    var status: c_int = 0;
    while (true) {
        const rc = std.c.waitpid(pid, &status, 0);
        if (rc >= 0) return status;
        if (std.c.errno(rc) != .INTR) return 0;
    }
}

/// 子进程侧:把 `srcs[slot]` 接到 stdio 槽位 0/1/2(-1 = 不动该槽)。
///
/// 父进程若关着某个 stdio,pipe()/open() 会把 0/1/2 发回来当管道端;朴素的
/// `dup2(src, slot); close(src)` 在 src == slot 时先 no-op 再把刚接好的槽关掉,
/// src 落在别的槽上时又会被后一个 dup2 盖掉(codex R1 #1)。所以分三步:先把所有落在
/// 0..2 的源抬到 ≥3(F_DUPFD_CLOEXEC),再 dup2,最后只关 ≥3 的源(同一源接多个槽只关一次)。
/// 只用 fcntl/dup2/close,异步信号安全。同一个低位源出现在多个槽位时,每个槽位各拿一份
/// 抬起来的副本(第一阶段不关原 fd),所以 {0, hi, 0} 这类形状是安全的。
///
/// 抬不上去(EMFILE/ENFILE)就返回 false,**一个槽都不接**:半接好的 stdio 会让后一个 dup2
/// 盖掉还没用到的源,或让一个低位源穿过 exec 泄给程序;调用方经报告通道交代 errno 后
/// `_exit`(codex R2 #2)。
fn applyStdioWiring(srcs_in: [3]std.c.fd_t) bool {
    var srcs = srcs_in;
    for (&srcs) |*s| {
        if (s.* >= 0 and s.* < 3) {
            const lifted = std.c.fcntl(s.*, std.c.F.DUPFD_CLOEXEC, @as(c_int, 3));
            if (lifted < 3) return false;
            s.* = lifted;
        }
    }
    for (srcs, 0..) |s, slot| {
        if (s >= 0) _ = std.c.dup2(s, @intCast(slot));
    }
    for (srcs, 0..) |s, i| {
        if (s < 3) continue;
        var seen = false;
        for (srcs[0..i]) |earlier| {
            if (earlier == s) seen = true;
        }
        if (!seen) _ = std.c.close(s);
    }
    return true;
}

/// 子进程侧:接线失败就把 fcntl 的 errno 当 exec 步骤的失败交代出去,然后退出。
fn wireStdioOrExit(srcs: [3]std.c.fd_t, report_fd: std.c.fd_t) void {
    if (applyStdioWiring(srcs)) return;
    reportChildFailure(report_fd, .exec, currentErrno());
    std.c._exit(127);
}

/// Wire form of the child's report: `extern` so both sides of the fork agree
/// on the layout; written and read as raw bytes.
const ChildReport = extern struct {
    step: u8,
    pad: [3]u8 = .{ 0, 0, 0 },
    code: i32,
};

/// The parent stops waiting for a report after this long. A successful exec
/// produces EOF within microseconds; the bound only matters if a descriptor
/// leaked into a process forked outside `g_fork_serial`, and then the worst
/// case is a late report being missed — the child still exits 127, exactly
/// the behaviour before the channel existed. It never makes a running child
/// look failed.
const REPORT_WAIT_MS: i64 = 2000;

/// The close-on-exec pipe carrying the child's report.
const ReportPipe = struct {
    rd: std.c.fd_t,
    wr: std.c.fd_t,

    fn open() ?ReportPipe {
        var fds: [2]std.c.fd_t = undefined;
        // Close-on-exec on the write end *is* the mechanism: a successful
        // execve closes it and the parent reads EOF. The read end gets the
        // flag too so a sibling spawn's child cannot inherit it either.
        if (!openPipeCloexec(&fds)) return null;
        // A parent running with any of 0/1/2 closed would get one of them back
        // from pipe(); the child's dup2 onto 0/1/2 would then clobber the write
        // end and a failure record could land in the program's stdout instead
        // of here. Keep both ends above the stdio range.
        const rd = liftAboveStdio(fds[0]) orelse {
            closePair(fds);
            return null;
        };
        const wr = liftAboveStdio(fds[1]) orelse {
            _ = std.c.close(rd);
            _ = std.c.close(fds[1]);
            return null;
        };
        return .{ .rd = rd, .wr = wr };
    }

    fn closeBoth(self: ReportPipe) void {
        _ = std.c.close(self.rd);
        _ = std.c.close(self.wr);
    }
};

fn setCloseOnExec(fd: std.c.fd_t) bool {
    const current = std.c.fcntl(fd, std.c.F.GETFD);
    return current >= 0 and std.c.fcntl(fd, std.c.F.SETFD, current | std.c.FD_CLOEXEC) >= 0;
}

/// Child side, between fork and exec (async-signal-safe): mark every
/// descriptor ≥ 3 close-on-exec, so the program exec'd next starts with
/// stdio only. Marking rather than closing keeps the report pipe usable
/// until the exec, which then closes it as the parent expects.
fn markInheritedCloseOnExec() void {
    if (builtin.os.tag == .linux) {
        // CLOSE_RANGE_CLOEXEC is `1 << 2` in the kernel UAPI
        // (linux/close_range.h). std.os.linux.CLOSE_RANGE (Zig 0.16) puts
        // CLOEXEC at bit 1, which the kernel reads as CLOSE_RANGE_UNSHARE, so
        // the raw syscall is used. Before Linux 5.11 it fails and the loop runs.
        const close_range_cloexec: usize = 1 << 2;
        const rc = std.os.linux.syscall3(.close_range, 3, std.math.maxInt(u32), close_range_cloexec);
        if (std.os.linux.errno(rc) == .SUCCESS) return;
    }
    var rl: std.c.rlimit = undefined;
    const ceiling: u64 = 1 << 20;
    const limit: u64 = if (std.c.getrlimit(.NOFILE, &rl) == 0) @min(@as(u64, @intCast(rl.cur)), ceiling) else ceiling;
    var fd: std.c.fd_t = 3;
    while (@as(u64, @intCast(fd)) < limit) : (fd += 1) _ = setCloseOnExec(fd);
}

/// Returns `fd` itself when it is already ≥ 3, otherwise a close-on-exec
/// duplicate ≥ 3 (the original is closed). Null when the dup fails.
fn liftAboveStdio(fd: std.c.fd_t) ?std.c.fd_t {
    if (fd >= 3) return fd;
    const lifted = std.c.fcntl(fd, std.c.F.DUPFD_CLOEXEC, @as(c_int, 3));
    _ = std.c.close(fd);
    return if (lifted >= 3) lifted else null;
}

fn currentErrno() i32 {
    return @intCast(std.c._errno().*);
}

/// Child side, between fork and exec: one fixed-size write and nothing else —
/// no allocation, no locks — so it is async-signal-safe.
fn reportChildFailure(fd: std.c.fd_t, step: SpawnStep, code: i32) void {
    const report = ChildReport{ .step = @intFromEnum(step), .code = code };
    const bytes = std.mem.asBytes(&report);
    var off: usize = 0;
    while (off < bytes.len) {
        const n = std.c.write(fd, bytes.ptr + off, bytes.len - off);
        if (n < 0) {
            if (std.c.errno(n) == .INTR) continue;
            return;
        }
        if (n == 0) return;
        off += @intCast(n);
    }
}

/// The child's tail shared by every POSIX spawn: enter the working directory,
/// exec, and account for whichever step refused. Never returns.
fn execChild(argv: []const ?[*:0]const u8, inherit_env: bool, cwd: ?[]const u8, report_fd: std.c.fd_t) noreturn {
    const envp: [*:null]const ?[*:0]const u8 = if (inherit_env) @ptrCast(std.c.environ) else &.{null};
    execChildEnvp(argv, envp, cwd, report_fd);
}

fn execChildEnvp(
    argv: []const ?[*:0]const u8,
    envp: [*:null]const ?[*:0]const u8,
    cwd: ?[]const u8,
    report_fd: std.c.fd_t,
) noreturn {
    if (!chdirChild(cwd)) {
        reportChildFailure(report_fd, .chdir, currentErrno());
        std.c._exit(127);
    }
    const argv0 = argv[0] orelse {
        reportChildFailure(report_fd, .exec, @intFromEnum(std.c.E.INVAL));
        std.c._exit(127);
    };
    // 父进程恒忽略 SIGPIPE;忽略态会穿过 exec 继承,子程序应拿回默认行为。
    psignal.defaultBrokenPipeInChild();
    _ = std.c.execve(argv0, @as([*:null]const ?[*:0]const u8, @ptrCast(argv.ptr)), envp);
    reportChildFailure(report_fd, .exec, currentErrno());
    std.c._exit(127);
}

/// Parent side. Waits for the child's report, or for the EOF a successful exec
/// produces. On a report the child has already exited: it is reaped here and
/// the failure returned; null means the child is running the program. Always
/// closes the read end.
fn awaitChildReport(report: ReportPipe, pid: std.c.pid_t) ?SpawnFailure {
    defer _ = std.c.close(report.rd);
    var record: ChildReport = undefined;
    const bytes = std.mem.asBytes(&record);
    var got: usize = 0;
    const deadline = nowMs() + REPORT_WAIT_MS;
    while (got < bytes.len) {
        const remaining = deadline - nowMs();
        if (remaining <= 0) break;
        var pfd = [_]std.c.pollfd{.{ .fd = report.rd, .events = std.c.POLL.IN, .revents = 0 }};
        const rc = std.c.poll(&pfd, 1, @intCast(@min(remaining, 100)));
        if (rc < 0) {
            if (std.c.errno(rc) == .INTR) continue;
            break;
        }
        if (rc == 0) continue;
        const n = std.c.read(report.rd, bytes.ptr + got, bytes.len - got);
        if (n < 0) {
            if (std.c.errno(n) == .INTR) continue;
            break;
        }
        if (n == 0) break; // EOF: the write end went away with a successful exec
        got += @intCast(n);
    }
    if (got == 0) return null;
    // Even a short record came from a child that gave up before exec.
    const failure: SpawnFailure = if (got < bytes.len)
        .{ .step = .exec, .code = 0 }
    else
        .{ .step = std.enums.fromInt(SpawnStep, record.step) orelse .exec, .code = record.code };
    _ = waitpidRetry(pid);
    return failure;
}

const CAPTURE_POLL_MS: c_int = 100;

fn captureTimedOut(opts: CaptureOpts, spawned_ms: i64, first_stdout_ms: ?i64, now_ms: i64) bool {
    return switch (opts.timeout_clock) {
        .from_spawn => opts.timeout_ms > 0 and now_ms - spawned_ms >= @as(i64, @intCast(opts.timeout_ms)),
        .from_first_stdout => |clock| if (first_stdout_ms) |started|
            opts.timeout_ms > 0 and now_ms - started >= @as(i64, @intCast(opts.timeout_ms))
        else
            now_ms - spawned_ms >= @as(i64, @intCast(clock.start_within_ms)),
    };
}

const ExitWait = struct {
    next_ms: c_int = FIRST_MS,

    const FIRST_MS: c_int = 1;
    const MAX_MS: c_int = CAPTURE_POLL_MS;

    fn take(self: *ExitWait) c_int {
        const wait_ms = self.next_ms;
        self.next_ms = @min(wait_ms * 2, MAX_MS);
        return wait_ms;
    }
};

const ExitWaitLog = struct {
    waits: [32]c_int = undefined,
    len: usize = 0,

    fn record(self: *ExitWaitLog, wait_ms: c_int) void {
        if (self.len == self.waits.len) return;
        self.waits[self.len] = wait_ms;
        self.len += 1;
    }

    fn recorded(self: *const ExitWaitLog) []const c_int {
        return self.waits[0..self.len];
    }
};

threadlocal var test_exit_wait_log: ?*ExitWaitLog = null;

fn capturePosix(argv: []const ?[*:0]const u8, allocator: std.mem.Allocator, opts: CaptureOpts) CaptureError!Captured {
    // 从建第一条 pipe 到父端关完子进程侧的端,持 fork 串行锁(见 g_fork_serial);
    // 喂 stdin 与抽干在锁外。
    serialLock();
    var fork_locked = true;
    defer if (fork_locked) serialUnlock();

    var out_pipe: [2]std.c.fd_t = undefined;
    if (!openPipeCloexec(&out_pipe)) return error.PipeFailed;
    var err_pipe: [2]std.c.fd_t = .{ -1, -1 };
    if (opts.want_stderr) {
        if (!openPipeCloexec(&err_pipe)) {
            closePair(out_pipe);
            return error.PipeFailed;
        }
    }
    var in_pipe: [2]std.c.fd_t = .{ -1, -1 };
    if (opts.stdin_data != null) {
        if (!openPipeCloexec(&in_pipe)) {
            closePair(out_pipe);
            if (opts.want_stderr) closePair(err_pipe);
            return error.PipeFailed;
        }
    }
    const report = ReportPipe.open() orelse {
        closePair(out_pipe);
        if (opts.want_stderr) closePair(err_pipe);
        if (opts.stdin_data != null) closePair(in_pipe);
        return error.PipeFailed;
    };

    const pid = std.c.fork();
    if (pid < 0) {
        closePair(out_pipe);
        if (opts.want_stderr) closePair(err_pipe);
        if (opts.stdin_data != null) closePair(in_pipe);
        report.closeBoth();
        return error.SpawnFailed;
    }
    if (pid == 0) {
        _ = std.c.setpgid(0, 0);
        // 先关父端的端,再统一接线(applyStdioWiring:源若落在 0..2 先抬走再 dup2)。
        _ = std.c.close(out_pipe[0]);
        if (opts.stdin_data != null) _ = std.c.close(in_pipe[1]);
        if (opts.want_stderr) _ = std.c.close(err_pipe[0]);
        const stderr_src: std.c.fd_t = if (opts.want_stderr) err_pipe[1] else std.c.open("/dev/null", .{ .ACCMODE = .WRONLY }, @as(std.c.mode_t, 0));
        wireStdioOrExit(.{ if (opts.stdin_data != null) in_pipe[0] else -1, out_pipe[1], stderr_src }, report.wr);
        execChild(argv, opts.inherit_env, opts.cwd, report.wr);
    }

    const start = nowMs();
    _ = std.c.close(out_pipe[1]);
    if (opts.want_stderr) _ = std.c.close(err_pipe[1]);
    if (opts.stdin_data != null) _ = std.c.close(in_pipe[0]);
    _ = std.c.close(report.wr);
    _ = std.c.setpgid(pid, pid);
    serialUnlock(); // 子进程侧的端全关,可继承窗口结束
    fork_locked = false;

    if (awaitChildReport(report, pid)) |failure| {
        _ = std.c.close(out_pipe[0]);
        if (opts.want_stderr) _ = std.c.close(err_pipe[0]);
        if (opts.stdin_data != null) _ = std.c.close(in_pipe[1]);
        return spawnFailureError(failure);
    }

    var stdin_fd = in_pipe[1];
    defer if (stdin_fd >= 0) {
        _ = std.c.close(stdin_fd);
    };
    defer _ = std.c.close(out_pipe[0]);
    defer if (opts.want_stderr) {
        _ = std.c.close(err_pipe[0]);
    };
    var reaped = false;
    errdefer if (!reaped) {
        killGroupPosix(pid);
        _ = waitpidRetry(pid);
    };
    if (stdin_fd >= 0) {
        const flags = std.c.fcntl(stdin_fd, std.c.F.GETFL);
        const nonblock: c_int = @bitCast(std.c.O{ .NONBLOCK = true });
        if (flags < 0 or std.c.fcntl(stdin_fd, std.c.F.SETFL, flags | nonblock) < 0) return error.PipeFailed;
    }
    const data = opts.stdin_data orelse "";
    var written: usize = 0;

    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    var err = std.ArrayList(u8).empty;
    errdefer err.deinit(allocator);

    var buf: [4096]u8 = undefined;
    var last_tick = start;
    var out_done = false;
    var err_done = !opts.want_stderr;
    var timed_out = false;
    var capture_complete = true;
    const label = labelOf(argv);

    var status: c_int = 0;
    var exit_wait: ExitWait = .{};
    var first_stdout_ms: ?i64 = null;
    var timeout_stage: ?TimeoutStage = null;
    while (true) {
        if (written == data.len and stdin_fd >= 0) {
            _ = std.c.close(stdin_fd);
            stdin_fd = -1;
        }
        const drained = out_done and err_done and stdin_fd < 0;
        if (drained) {
            const waited = std.c.waitpid(pid, &status, std.c.W.NOHANG);
            if (waited == pid) {
                reaped = true;
                break;
            }
            if (waited < 0 and !pfs.lastErrnoIs(.INTR)) return error.ReadError;
        }
        if (opts.abort_poll) |poll| if (poll(opts.abort_ctx)) return error.Aborted;
        const elapsed = nowMs() - start;
        if (captureTimedOut(opts, start, first_stdout_ms, start + elapsed)) {
            killGroupPosix(pid);
            timed_out = true;
            timeout_stage = if (first_stdout_ms == null) .before_first_stdout else .after_first_stdout;
            break;
        }
        if (opts.tick_cb) |cb| {
            const interval: i64 = @intCast(@min(opts.tick_interval_ms, @as(u64, std.math.maxInt(i64))));
            if (nowMs() - last_tick >= interval) {
                cb(opts.tick_ctx, @intCast(elapsed), label);
                last_tick = nowMs();
            }
        }
        var pfds = [_]std.c.pollfd{
            .{ .fd = if (out_done) -1 else out_pipe[0], .events = std.c.POLL.IN, .revents = 0 },
            .{ .fd = if (err_done) -1 else err_pipe[0], .events = std.c.POLL.IN, .revents = 0 },
            .{ .fd = stdin_fd, .events = std.c.POLL.OUT, .revents = 0 },
        };
        const wait_ms = if (drained) exit_wait.take() else CAPTURE_POLL_MS;
        if (builtin.is_test and drained) if (test_exit_wait_log) |log| log.record(wait_ms);
        const rc = std.c.poll(&pfds, pfds.len, wait_ms);
        if (rc < 0) {
            if (pfs.lastErrnoIs(.INTR)) continue;
            return error.ReadError;
        }
        if (rc == 0) continue;
        const terminal_events = std.c.POLL.HUP | std.c.POLL.ERR | std.c.POLL.NVAL;
        if (!out_done and (pfds[0].revents & (std.c.POLL.IN | terminal_events)) != 0) {
            const n = std.c.read(out_pipe[0], &buf, buf.len);
            if (n < 0) {
                if (pfs.lastErrnoIs(.INTR)) continue;
                return error.ReadError;
            }
            if (n == 0) out_done = true else {
                if (first_stdout_ms == null) first_stdout_ms = nowMs();
                try out.appendSlice(allocator, buf[0..@intCast(n)]);
            }
        }
        if (!err_done and (pfds[1].revents & (std.c.POLL.IN | terminal_events)) != 0) {
            const n = std.c.read(err_pipe[0], &buf, buf.len);
            if (n < 0) {
                if (pfs.lastErrnoIs(.INTR)) continue;
                return error.ReadError;
            }
            if (n == 0) err_done = true else try err.appendSlice(allocator, buf[0..@intCast(n)]);
        }
        if (stdin_fd >= 0 and pfds[2].revents != 0) {
            if ((pfds[2].revents & terminal_events) != 0) {
                _ = std.c.close(stdin_fd);
                stdin_fd = -1;
            } else if ((pfds[2].revents & std.c.POLL.OUT) != 0) {
                const n = std.c.write(stdin_fd, data.ptr + written, @min(data.len - written, 4096));
                if (n > 0) {
                    written += @intCast(n);
                } else if (n == 0 or (!pfs.lastErrnoIs(.INTR) and !pfs.lastErrnoIs(.AGAIN))) {
                    _ = std.c.close(stdin_fd);
                    stdin_fd = -1;
                }
            }
        }
        if (out.items.len + err.items.len >= opts.max_bytes) {
            killGroupPosix(pid); // cap 命中：止血，返已读部分（Ok，非错误，对齐 common.zig）
            capture_complete = false;
            break;
        }
    }
    if (!reaped) status = waitpidRetry(pid);
    reaped = true;

    if (timed_out and !opts.timeout_partial) return error.Timeout; // errdefer 释放 out/err（勿显式 deinit → 双 free）
    const stdout = try out.toOwnedSlice(allocator);
    errdefer allocator.free(stdout);
    return .{
        .stdout = stdout,
        .stderr = try err.toOwnedSlice(allocator),
        .exit_code = posixExitCode(status),
        .timed_out = timed_out,
        .capture_complete = capture_complete and !timed_out,
        .timeout_stage = timeout_stage,
    };
}

// ============================================================================
// Windows backend
// ============================================================================

const win = std.os.windows;

const HANDLE_FLAG_INHERIT: win.DWORD = 0x00000001;
const FILE_FLAG_OVERLAPPED: win.DWORD = 0x40000000;
const PIPE_ACCESS_OUTBOUND: win.DWORD = 0x00000002;
const PIPE_TYPE_BYTE: win.DWORD = 0x00000000;
const PIPE_READMODE_BYTE: win.DWORD = 0x00000000;
const PIPE_WAIT: win.DWORD = 0x00000000;
const ERROR_PIPE_CONNECTED: u32 = 535;
const ERROR_IO_PENDING: u32 = 997;
// PROC_THREAD_ATTRIBUTE_HANDLE_LIST.  Passing this attribute together with
// EXTENDED_STARTUPINFO_PRESENT makes CreateProcess inherit exactly the handles
// listed by the caller, even when bInheritHandles is TRUE.  In particular it
// prevents a long-lived service from retaining an unrelated caller stdout
// pipe (which would keep that pipe from ever reaching EOF).
const PROC_THREAD_ATTRIBUTE_HANDLE_LIST: win.DWORD_PTR = 0x0002_0002;
const INFINITE: win.DWORD = 0xFFFFFFFF;
const WAIT_TIMEOUT_: win.DWORD = 0x00000102;

extern "kernel32" fn GetTickCount64() callconv(.winapi) u64;
extern "kernel32" fn QueryPerformanceCounter(lpPerformanceCount: *i64) callconv(.winapi) c_int;
extern "kernel32" fn QueryPerformanceFrequency(lpFrequency: *i64) callconv(.winapi) c_int;
extern "kernel32" fn CreatePipe(hReadPipe: *win.HANDLE, hWritePipe: *win.HANDLE, lpPipeAttributes: ?*win.SECURITY_ATTRIBUTES, nSize: win.DWORD) callconv(.winapi) c_int;
extern "kernel32" fn CreateNamedPipeW(
    lpName: [*:0]const u16,
    dwOpenMode: win.DWORD,
    dwPipeMode: win.DWORD,
    nMaxInstances: win.DWORD,
    nOutBufferSize: win.DWORD,
    nInBufferSize: win.DWORD,
    nDefaultTimeOut: win.DWORD,
    lpSecurityAttributes: ?*win.SECURITY_ATTRIBUTES,
) callconv(.winapi) win.HANDLE;
extern "kernel32" fn ConnectNamedPipe(hNamedPipe: win.HANDLE, lpOverlapped: ?*anyopaque) callconv(.winapi) c_int;
extern "kernel32" fn CreateFileW(lpFileName: [*:0]const u16, dwDesiredAccess: win.DWORD, dwShareMode: win.DWORD, lpSecurityAttributes: ?*win.SECURITY_ATTRIBUTES, dwCreationDisposition: win.DWORD, dwFlagsAndAttributes: win.DWORD, hTemplateFile: ?win.HANDLE) callconv(.winapi) win.HANDLE;
extern "kernel32" fn SetHandleInformation(hObject: win.HANDLE, dwMask: win.DWORD, dwFlags: win.DWORD) callconv(.winapi) c_int;
extern "kernel32" fn InitializeProcThreadAttributeList(
    lpAttributeList: ?*anyopaque,
    dwAttributeCount: win.DWORD,
    dwFlags: win.DWORD,
    lpSize: *win.SIZE_T,
) callconv(.winapi) win.BOOL;
extern "kernel32" fn UpdateProcThreadAttribute(
    lpAttributeList: *anyopaque,
    dwFlags: win.DWORD,
    attribute: win.DWORD_PTR,
    lpValue: *const anyopaque,
    cbSize: win.SIZE_T,
    lpPreviousValue: ?*anyopaque,
    lpReturnSize: ?*win.SIZE_T,
) callconv(.winapi) win.BOOL;
extern "kernel32" fn DeleteProcThreadAttributeList(lpAttributeList: *anyopaque) callconv(.winapi) void;
extern "kernel32" fn ReadFile(hFile: win.HANDLE, lpBuffer: [*]u8, nToRead: win.DWORD, lpRead: *win.DWORD, lpOverlapped: ?*anyopaque) callconv(.winapi) c_int;
extern "kernel32" fn WriteFile(hFile: win.HANDLE, lpBuffer: [*]const u8, nToWrite: win.DWORD, lpWritten: *win.DWORD, lpOverlapped: ?*anyopaque) callconv(.winapi) c_int;
extern "kernel32" fn CreateEventW(lpEventAttributes: ?*win.SECURITY_ATTRIBUTES, bManualReset: c_int, bInitialState: c_int, lpName: ?[*:0]const u16) callconv(.winapi) ?win.HANDLE;
extern "kernel32" fn GetOverlappedResult(hFile: win.HANDLE, lpOverlapped: *anyopaque, lpNumberOfBytesTransferred: *win.DWORD, bWait: c_int) callconv(.winapi) c_int;
extern "kernel32" fn CancelIoEx(hFile: win.HANDLE, lpOverlapped: ?*anyopaque) callconv(.winapi) c_int;
extern "kernel32" fn WaitForSingleObject(hHandle: win.HANDLE, dwMilliseconds: win.DWORD) callconv(.winapi) win.DWORD;
extern "kernel32" fn GetExitCodeProcess(hProcess: win.HANDLE, lpExitCode: *win.DWORD) callconv(.winapi) c_int;
extern "kernel32" fn TerminateProcess(hProcess: win.HANDLE, uExitCode: win.UINT) callconv(.winapi) c_int;
extern "kernel32" fn CreateJobObjectW(lpJobAttributes: ?*win.SECURITY_ATTRIBUTES, lpName: ?[*:0]const u16) callconv(.winapi) ?win.HANDLE;
extern "kernel32" fn AssignProcessToJobObject(hJob: win.HANDLE, hProcess: win.HANDLE) callconv(.winapi) c_int;
extern "kernel32" fn TerminateJobObject(hJob: win.HANDLE, uExitCode: win.UINT) callconv(.winapi) c_int;
extern "kernel32" fn ResumeThread(hThread: win.HANDLE) callconv(.winapi) win.DWORD;
extern "kernel32" fn SetInformationJobObject(hJob: win.HANDLE, info_class: c_int, info: *const anyopaque, info_len: win.DWORD) callconv(.winapi) c_int;
extern "kernel32" fn ExitProcess(exit_code: win.UINT) callconv(.winapi) noreturn;
extern "kernel32" fn GetStdHandle(nStdHandle: win.DWORD) callconv(.winapi) ?win.HANDLE;
extern "kernel32" fn SetConsoleCtrlHandler(handler: ?*const fn (win.DWORD) callconv(.winapi) win.BOOL, add: win.BOOL) callconv(.winapi) win.BOOL;
const STD_INPUT_HANDLE: win.DWORD = @bitCast(@as(i32, -10));
const STD_OUTPUT_HANDLE: win.DWORD = @bitCast(@as(i32, -11));
const STD_ERROR_HANDLE: win.DWORD = @bitCast(@as(i32, -12));
const JobObjectExtendedLimitInformation: c_int = 9;
const JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE: u32 = 0x2000;
const JOB_OBJECT_LIMIT_BREAKAWAY_OK: u32 = 0x800;
const JOBOBJECT_BASIC_LIMIT_INFORMATION = extern struct {
    per_process_user_time_limit: i64,
    per_job_user_time_limit: i64,
    limit_flags: u32,
    minimum_working_set_size: usize,
    maximum_working_set_size: usize,
    active_process_limit: u32,
    affinity: usize,
    priority_class: u32,
    scheduling_class: u32,
};
const IO_COUNTERS = extern struct {
    read_operation_count: u64,
    write_operation_count: u64,
    other_operation_count: u64,
    read_transfer_count: u64,
    write_transfer_count: u64,
    other_transfer_count: u64,
};
const JOBOBJECT_EXTENDED_LIMIT_INFORMATION = extern struct {
    basic: JOBOBJECT_BASIC_LIMIT_INFORMATION,
    io_info: IO_COUNTERS,
    process_memory_limit: usize,
    job_memory_limit: usize,
    peak_process_memory_used: usize,
    peak_job_memory_used: usize,
};

comptime {
    if (@sizeOf(usize) == 8 and @sizeOf(JOBOBJECT_EXTENDED_LIMIT_INFORMATION) != 144) @compileError("JOBOBJECT_EXTENDED_LIMIT_INFORMATION is 144 bytes on 64-bit Windows");
}

const JOBOBJECT_BASIC_ACCOUNTING_INFORMATION = extern struct {
    total_user_time: i64,
    total_kernel_time: i64,
    this_period_total_user_time: i64,
    this_period_total_kernel_time: i64,
    total_page_fault_count: u32,
    total_processes: u32,
    active_processes: u32,
    total_terminated_processes: u32,
};
const JobObjectBasicAccountingInformation: c_int = 1;
extern "kernel32" fn QueryInformationJobObject(hJob: ?win.HANDLE, info_class: c_int, info: *anyopaque, info_len: win.DWORD, return_len: ?*win.DWORD) callconv(.winapi) c_int;
extern "kernel32" fn GetSystemDirectoryW(lpBuffer: [*]u16, uSize: win.UINT) callconv(.winapi) win.UINT;
extern "kernel32" fn OpenProcess(dwDesiredAccess: win.DWORD, bInheritHandle: c_int, dwProcessId: win.DWORD) callconv(.winapi) ?win.HANDLE;
const PROCESS_SYNCHRONIZE: win.DWORD = 0x0010_0000;

fn isJobEmpty(job: win.HANDLE) bool {
    var info: JOBOBJECT_BASIC_ACCOUNTING_INFORMATION = undefined;
    if (QueryInformationJobObject(job, JobObjectBasicAccountingInformation, &info, @sizeOf(JOBOBJECT_BASIC_ACCOUNTING_INFORMATION), null) == 0) return true;
    return info.active_processes == 0;
}

fn waitJobEmpty(job: win.HANDLE, timeout_ms: u64) void {
    const deadline = nowMs() + @as(i64, @intCast(timeout_ms));
    while (true) {
        if (isJobEmpty(job) or nowMs() >= deadline) return;
        Sleep(10);
    }
}

fn waitTreeExitedWindows(proc: ?win.HANDLE, job: ?win.HANDLE, timeout_ms: u64) bool {
    const deadline = nowMs() + @as(i64, @intCast(timeout_ms));
    if (proc) |p| {
        const rem = deadline - nowMs();
        const wait_ms: win.DWORD = if (rem <= 0) 0 else @intCast(@min(rem, std.math.maxInt(win.DWORD)));
        if (WaitForSingleObject(p, wait_ms) == WAIT_TIMEOUT_) return false;
    }
    const j = job orelse return true;
    while (true) {
        if (isJobEmpty(j)) return true;
        if (nowMs() >= deadline) return false;
        Sleep(10);
    }
}

fn killTreeWindows(proc: ?win.HANDLE, job: ?win.HANDLE) void {
    const stopped_tree = if (job) |j| TerminateJobObject(j, 1) != 0 else false;
    if (!stopped_tree) {
        if (proc) |p| _ = TerminateProcess(p, 1);
    }
    if (job) |j| waitJobEmpty(j, 2000);
}

fn closeTreeHandlesWindows(proc: *?win.HANDLE, job: *?win.HANDLE) void {
    if (proc.*) |p| {
        proc.* = null;
        _ = WaitForSingleObject(p, 2000);
        win.CloseHandle(p);
    }
    if (job.*) |j| {
        job.* = null;
        win.CloseHandle(j);
    }
}

fn jobContaining(process: win.HANDLE) ?win.HANDLE {
    if (builtin.is_test and test_refuse_job_assignment) return null;
    const job = CreateJobObjectW(null, null) orelse return null;
    if (AssignProcessToJobObject(job, process) != 0) return job;
    win.CloseHandle(job);
    return null;
}
extern "kernel32" fn PeekNamedPipe(hNamedPipe: win.HANDLE, lpBuffer: ?[*]u8, nBufferSize: win.DWORD, lpBytesRead: ?*win.DWORD, lpTotalBytesAvail: ?*win.DWORD, lpBytesLeftThisMessage: ?*win.DWORD) callconv(.winapi) c_int;
extern "kernel32" fn Sleep(dwMilliseconds: win.DWORD) callconv(.winapi) void;
extern "kernel32" fn GetLastError() callconv(.winapi) u32;
extern "kernel32" fn GetFileAttributesW(lpFileName: [*:0]const u16) callconv(.winapi) u32;

/// The Win32 OVERLAPPED layout is stable and is not exposed by the trimmed
/// std.os.windows bindings used by this project.
const WIN_OVERLAPPED = extern struct {
    internal: usize = 0,
    internal_high: usize = 0,
    offset: win.DWORD = 0,
    offset_high: win.DWORD = 0,
    hEvent: win.HANDLE = undefined,
};

const StartupInfoExW = extern struct {
    startup_info: win.STARTUPINFOW,
    attribute_list: ?*anyopaque,
};

const CreateProcessResult = struct {
    created: win.BOOL,
    error_code: u32,
};

/// Create a process with a strict inherited-handle allow-list.
///
/// The attribute-list storage only has to live through CreateProcessW.  Keep
/// this helper small and synchronous so no caller can accidentally release
/// the list while the kernel is consuming it.  The handles themselves must be
/// inheritable; CreateProcess still enforces that requirement for entries in
/// PROC_THREAD_ATTRIBUTE_HANDLE_LIST.
/// CreateProcessW environment block: `KEY=VALUE` UTF-16 strings, each
/// NUL-terminated, sorted by name case-insensitively (as Windows expects),
/// closed by an extra NUL.
fn buildWindowsEnvBlock(allocator: std.mem.Allocator, entries: []const [:0]const u8) ![]u16 {
    const sorted = try allocator.dupe([:0]const u8, entries);
    defer allocator.free(sorted);
    std.mem.sort([:0]const u8, sorted, {}, struct {
        fn lessThan(_: void, lhs: [:0]const u8, rhs: [:0]const u8) bool {
            const lhs_name = lhs[0 .. std.mem.indexOfScalarPos(u8, lhs, 1, '=') orelse lhs.len];
            const rhs_name = rhs[0 .. std.mem.indexOfScalarPos(u8, rhs, 1, '=') orelse rhs.len];
            return std.ascii.lessThanIgnoreCase(lhs_name, rhs_name);
        }
    }.lessThan);
    var block: std.ArrayList(u16) = .empty;
    errdefer block.deinit(allocator);
    for (sorted) |entry| {
        const wide = try std.unicode.utf8ToUtf16LeAlloc(allocator, entry);
        defer allocator.free(wide);
        try block.appendSlice(allocator, wide);
        try block.append(allocator, 0);
    }
    if (sorted.len == 0) try block.append(allocator, 0);
    try block.append(allocator, 0);
    return block.toOwnedSlice(allocator);
}

fn createProcessWithHandleList(
    cmdline: win.LPWSTR,
    flags: win.CreateProcessFlags,
    cwd: ?win.LPCWSTR,
    startup_info: *const win.STARTUPINFOW,
    process_info: *win.PROCESS.INFORMATION,
    handles: []const win.HANDLE,
) CaptureError!CreateProcessResult {
    return createProcessWithHandleListEnv(null, cmdline, flags, cwd, null, startup_info, process_info, handles);
}

fn createLeavingJobWhenAllowed(
    cmdline: win.LPWSTR,
    flags: win.CreateProcessFlags,
    cwd: ?win.LPCWSTR,
    environment: ?[*:0]const u16,
    startup_info: *const win.STARTUPINFOW,
    process_info: *win.PROCESS.INFORMATION,
    handles: []const win.HANDLE,
) CaptureError!CreateProcessResult {
    const first = try createProcessWithHandleListEnv(null, cmdline, flags, cwd, environment, startup_info, process_info, handles);
    if (first.created != .FALSE or !flags.create_breakaway_from_job or first.error_code != ERROR_ACCESS_DENIED) return first;
    var inside = flags;
    inside.create_breakaway_from_job = false;
    return createProcessWithHandleListEnv(null, cmdline, inside, cwd, environment, startup_info, process_info, handles);
}

/// `environment` is a double-NUL-terminated UTF-16 block
/// (`flags.create_unicode_environment`) or null to inherit the parent's.
fn createProcessWithHandleListEnv(
    application_name: ?win.LPCWSTR,
    cmdline: win.LPWSTR,
    flags: win.CreateProcessFlags,
    cwd: ?win.LPCWSTR,
    environment: ?[*:0]const u16,
    startup_info: *const win.STARTUPINFOW,
    process_info: *win.PROCESS.INFORMATION,
    handles: []const win.HANDLE,
) CaptureError!CreateProcessResult {
    if (handles.len == 0) return error.SpawnFailed;

    var attribute_size: win.SIZE_T = 0;
    // The first call is expected to fail with ERROR_INSUFFICIENT_BUFFER and
    // reports the required opaque structure size in attribute_size.
    _ = InitializeProcThreadAttributeList(null, 1, 0, &attribute_size);
    if (attribute_size == 0) return error.SpawnFailed;

    const allocator = std.heap.page_allocator;
    const storage = allocator.alignedAlloc(u8, std.mem.Alignment.fromByteUnits(@alignOf(usize)), attribute_size) catch return error.SpawnFailed;
    defer allocator.free(storage);

    const attribute_list: *anyopaque = @ptrCast(storage.ptr);
    if (InitializeProcThreadAttributeList(attribute_list, 1, 0, &attribute_size) == .FALSE) return error.SpawnFailed;
    defer DeleteProcThreadAttributeList(attribute_list);

    const handle_bytes = handles.len * @sizeOf(win.HANDLE);
    if (UpdateProcThreadAttribute(
        attribute_list,
        0,
        PROC_THREAD_ATTRIBUTE_HANDLE_LIST,
        @ptrCast(handles.ptr),
        handle_bytes,
        null,
        null,
    ) == .FALSE) return error.SpawnFailed;

    var startup_ex = StartupInfoExW{
        .startup_info = startup_info.*,
        .attribute_list = attribute_list,
    };
    // CreateProcessW interprets lpStartupInfo as STARTUPINFOEXW when
    // EXTENDED_STARTUPINFO_PRESENT is set; the embedded STARTUPINFO.cb must
    // therefore advertise the larger structure, per the Win32 contract.
    startup_ex.startup_info.cb = @sizeOf(StartupInfoExW);
    var process_flags = flags;
    process_flags.extended_startupinfo_present = true;
    const created = win.kernel32.CreateProcessW(
        application_name,
        cmdline,
        null,
        null,
        @enumFromInt(1),
        process_flags,
        environment,
        cwd,
        @ptrCast(&startup_ex),
        process_info,
    );
    // Preserve the failure code before the deferred attribute-list cleanup
    // runs; callers need the exact CreateProcessW error for cwd/exec
    // classification.
    return .{
        .created = created,
        .error_code = if (created == .FALSE) GetLastError() else 0,
    };
}

const ERROR_FILE_NOT_FOUND: u32 = 2;
const ERROR_PATH_NOT_FOUND: u32 = 3;
const ERROR_ACCESS_DENIED: u32 = 5;
const ERROR_INVALID_PARAMETER: u32 = 87;
const ERROR_BAD_EXE_FORMAT: u32 = 193;
const ERROR_DIRECTORY: u32 = 267;
const FILE_ATTRIBUTE_DIRECTORY: u32 = 0x10;

/// `CreateProcessW` refused with `code` (captured straight after the call —
/// any Win32 call in between overwrites it). Classified the way the POSIX
/// child report is, so callers see the same two errors on both platforms. A
/// not-found code does not say whether the program or `lpCurrentDirectory` was
/// missing; the directory is looked at to settle the wording — naming only,
/// it gates no retry.
fn windowsSpawnFailure(code: u32, cwd: ?[]const u8) CaptureError {
    const step: SpawnStep = switch (code) {
        ERROR_DIRECTORY => .chdir,
        ERROR_FILE_NOT_FOUND, ERROR_PATH_NOT_FOUND => blk: {
            const c = cwd orelse break :blk .exec;
            break :blk if (windowsIsDirectory(c)) .exec else .chdir;
        },
        ERROR_ACCESS_DENIED, ERROR_BAD_EXE_FORMAT => .exec,
        else => return error.SpawnFailed,
    };
    return spawnFailureError(.{ .step = step, .code = @bitCast(code) });
}

/// `lpCurrentDirectory` must name a directory (a regular file at that path is
/// just as unusable as nothing), so the attribute bit is required, not mere
/// existence (codex R1 #5). The path is evaluated as the caller gave it;
/// `CreateProcessW` wants a full path there, and every caller in this
/// repository passes an absolute session root.
fn windowsIsDirectory(path: []const u8) bool {
    var wbuf: [win.PATH_MAX_WIDE + 1]u16 = undefined;
    const wlen = std.unicode.utf8ToUtf16Le(&wbuf, path) catch return false;
    if (wlen >= wbuf.len) return false;
    wbuf[wlen] = 0;
    const attrs = GetFileAttributesW(@ptrCast(&wbuf));
    if (attrs == 0xFFFF_FFFF) return false; // INVALID_FILE_ATTRIBUTES
    return (attrs & FILE_ATTRIBUTE_DIRECTORY) != 0;
}

// 每个 reader 线程独占自己的 list（out_reader→out / err_reader→err），main 在 join 后才读，
// 无跨线程并发访问同一 list → 无需锁。
const WinReader = struct {
    handle: win.HANDLE,
    list: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    max_bytes: usize,
    oom: bool = false,
    failed: *std.atomic.Value(bool),
    done: std.atomic.Value(bool) = .init(false),
    first_read_ms: std.atomic.Value(i64) = .init(0),
    has_read: std.atomic.Value(bool) = .init(false),
    /// 读满 max_bytes 时置真,让主循环 TerminateProcess——否则子进程继续写、pipe 满、子阻塞
    /// 在 write,reader 已退,主循环 WaitForSingleObject 无限空转(无 timeout 时永挂)。对齐
    /// POSIX 的 cap-kill 语义(cap 命中=Ok 返部分,非 Timeout)。
    capped: *std.atomic.Value(bool),

    fn run(self: *WinReader) void {
        defer self.done.store(true, .release);
        var buf: [4096]u8 = undefined;
        while (true) {
            var read_n: win.DWORD = 0;
            const ok = ReadFile(self.handle, &buf, buf.len, &read_n, null);
            if (ok == 0) {
                if (win.GetLastError() != .BROKEN_PIPE) self.failed.store(true, .release);
                break;
            }
            if (read_n == 0) break;
            if (!self.has_read.load(.monotonic)) {
                self.first_read_ms.store(nowMs(), .monotonic);
                self.has_read.store(true, .release);
            }
            self.list.appendSlice(self.allocator, buf[0..read_n]) catch {
                self.oom = true;
                self.failed.store(true, .release);
                break;
            };
            if (self.list.items.len >= self.max_bytes) {
                self.capped.store(true, .release);
                break;
            }
        }
    }
};

const WinWriter = struct {
    handle: win.HANDLE,
    data: []const u8,
    done: std.atomic.Value(bool) = .init(false),

    fn run(self: *WinWriter) void {
        defer self.done.store(true, .release);
        defer win.CloseHandle(self.handle);
        var written: usize = 0;
        while (written < self.data.len) {
            var count: win.DWORD = 0;
            if (WriteFile(self.handle, self.data.ptr + written, @intCast(@min(self.data.len - written, 4096)), &count, null) == 0 or count == 0) break;
            written += count;
        }
    }
};

fn makeInheritablePipe(rd: *win.HANDLE, wr: *win.HANDLE) CaptureError!void {
    var sa = win.SECURITY_ATTRIBUTES{ .nLength = @sizeOf(win.SECURITY_ATTRIBUTES), .lpSecurityDescriptor = null, .bInheritHandle = @enumFromInt(1) };
    if (CreatePipe(rd, wr, &sa, 0) == 0) return error.PipeFailed;
    if (SetHandleInformation(rd.*, HANDLE_FLAG_INHERIT, 0) == 0) {
        win.CloseHandle(rd.*);
        win.CloseHandle(wr.*);
        return error.PipeFailed;
    }
}

/// 打开 NUL 设备的可继承写句柄(丢弃 stderr 用,等价 POSIX /dev/null)。
fn openNulWrite() CaptureError!win.HANDLE {
    const GENERIC_WRITE: win.DWORD = 0x4000_0000;
    const FILE_SHARE_RW: win.DWORD = 0x1 | 0x2;
    const OPEN_EXISTING: win.DWORD = 3;
    var sa = win.SECURITY_ATTRIBUTES{ .nLength = @sizeOf(win.SECURITY_ATTRIBUTES), .lpSecurityDescriptor = null, .bInheritHandle = @enumFromInt(1) };
    const nul_w = std.unicode.utf8ToUtf16LeStringLiteral("NUL");
    const h = CreateFileW(nul_w, GENERIC_WRITE, FILE_SHARE_RW, &sa, OPEN_EXISTING, 0, null);
    if (h == win.INVALID_HANDLE_VALUE) return error.PipeFailed;
    return h;
}

/// Open an inheritable read handle for NUL (the Windows equivalent of the
/// POSIX /dev/null stdin used by detached/background children).
fn openNulRead() CaptureError!win.HANDLE {
    const GENERIC_READ: win.DWORD = 0x8000_0000;
    const FILE_SHARE_RW: win.DWORD = 0x1 | 0x2;
    const OPEN_EXISTING: win.DWORD = 3;
    var sa = win.SECURITY_ATTRIBUTES{ .nLength = @sizeOf(win.SECURITY_ATTRIBUTES), .lpSecurityDescriptor = null, .bInheritHandle = @enumFromInt(1) };
    const nul_r = std.unicode.utf8ToUtf16LeStringLiteral("NUL");
    const h = CreateFileW(nul_r, GENERIC_READ, FILE_SHARE_RW, &sa, OPEN_EXISTING, 0, null);
    if (h == win.INVALID_HANDLE_VALUE) return error.PipeFailed;
    return h;
}

fn appendUniqueHandle(handles: *[4]win.HANDLE, len: *usize, handle: win.HANDLE) void {
    for (handles[0..len.*]) |existing| {
        if (existing == handle) return;
    }
    handles[len.*] = handle;
    len.* += 1;
}

fn captureWindows(argv: []const ?[*:0]const u8, allocator: std.mem.Allocator, opts: CaptureOpts) CaptureError!Captured {
    // cmdline 在建任何可继承句柄之前构造(review-2 F1):可失败(argv 非法 UTF-8/OOM),
    // 若在句柄之后 early-return 会把可继承写端永久泄漏 → 后续任意 capture 永不 EOF。
    const cmdline = buildWindowsCmdline(allocator, argv) catch return error.SpawnFailed;
    defer allocator.free(cmdline);
    // 缺陷 B 修复:cwd 转 UTF-16。
    const cwd_w: ?[:0]u16 = if (opts.cwd) |c| (std.unicode.utf8ToUtf16LeAllocZ(allocator, c) catch return error.SpawnFailed) else null;
    defer if (cwd_w) |w| allocator.free(w);
    // 可继承句柄窗口期串行(见 g_spawn_serial);锁外做 stdin 写与读取/等待。
    serialLock();
    var spawn_locked = true;
    defer if (spawn_locked) serialUnlock();
    var out_rd: win.HANDLE = undefined;
    var out_wr: win.HANDLE = undefined;
    try makeInheritablePipe(&out_rd, &out_wr);

    // stderr:want_stderr 时独立 pipe 收集;否则送 NUL 设备**丢弃**(而非复用 stdout 写端——
    // 那会把 stderr 混进 stdout,污染 captureStdout 家族解析的命令输出,且违反 want_stderr=false
    // 契约。对齐 POSIX 的 dup2(child_stderr, /dev/null))。
    var err_rd: ?win.HANDLE = null;
    var err_wr: win.HANDLE = undefined;
    var err_is_nul = false;
    if (opts.want_stderr) {
        var rd: win.HANDLE = undefined;
        var wr: win.HANDLE = undefined;
        makeInheritablePipe(&rd, &wr) catch {
            win.CloseHandle(out_rd);
            win.CloseHandle(out_wr);
            return error.PipeFailed;
        };
        err_rd = rd;
        err_wr = wr;
    } else {
        err_wr = openNulWrite() catch {
            win.CloseHandle(out_rd);
            win.CloseHandle(out_wr);
            return error.PipeFailed;
        };
        err_is_nul = true;
    }

    // stdin pipe（若需喂入）：read 端可继承（子读），write 端不可继承（父写）——与 stdout 反。
    var in_rd: ?win.HANDLE = null;
    var in_wr: win.HANDLE = undefined;
    if (opts.stdin_data != null) {
        var sa = win.SECURITY_ATTRIBUTES{ .nLength = @sizeOf(win.SECURITY_ATTRIBUTES), .lpSecurityDescriptor = null, .bInheritHandle = @enumFromInt(1) };
        var rd: win.HANDLE = undefined;
        var wr: win.HANDLE = undefined;
        if (CreatePipe(&rd, &wr, &sa, 0) == 0 or SetHandleInformation(wr, HANDLE_FLAG_INHERIT, 0) == 0) {
            win.CloseHandle(out_rd);
            win.CloseHandle(out_wr);
            if (err_rd) |h| win.CloseHandle(h);
            win.CloseHandle(err_wr); // err_wr 恒有效(pipe wr 或 NUL),父端副本总要关
            return error.PipeFailed;
        }
        in_rd = rd;
        in_wr = wr;
    }
    var stdin_nul: ?win.HANDLE = null;
    if (in_rd == null) {
        stdin_nul = openNulRead() catch {
            win.CloseHandle(out_rd);
            win.CloseHandle(out_wr);
            if (err_rd) |h| win.CloseHandle(h);
            win.CloseHandle(err_wr);
            return error.PipeFailed;
        };
    }

    var si = std.mem.zeroes(win.STARTUPINFOW);
    si.cb = @sizeOf(win.STARTUPINFOW);
    si.dwFlags = win.STARTF_USESTDHANDLES;
    si.hStdOutput = out_wr;
    si.hStdError = err_wr;
    si.hStdInput = if (in_rd) |h| h else stdin_nul; // 无输入时接 NUL，禁止继承调用方 stdin
    var inherit_handles: [4]win.HANDLE = undefined;
    var inherit_count: usize = 0;
    appendUniqueHandle(&inherit_handles, &inherit_count, out_wr);
    appendUniqueHandle(&inherit_handles, &inherit_count, err_wr);
    appendUniqueHandle(&inherit_handles, &inherit_count, si.hStdInput.?);

    var pi = std.mem.zeroes(win.PROCESS.INFORMATION);
    const cwd_ptr: ?win.LPCWSTR = if (cwd_w) |w| w.ptr else null;
    const process_result = createProcessWithHandleList(cmdline.ptr, .{ .create_no_window = true, .create_suspended = true }, cwd_ptr, &si, &pi, inherit_handles[0..inherit_count]) catch {
        win.CloseHandle(out_rd);
        win.CloseHandle(out_wr);
        if (err_rd) |h| win.CloseHandle(h);
        win.CloseHandle(err_wr);
        if (in_rd) |h| win.CloseHandle(h);
        if (in_rd != null) win.CloseHandle(in_wr);
        if (stdin_nul) |h| win.CloseHandle(h);
        return error.SpawnFailed;
    };
    const created = process_result.created;
    const create_error = process_result.error_code;
    // 父端**先**关掉全部可继承句柄副本(out_wr/in_rd/err_wr)再解串行锁——锁窗口 = 可继承
    // 句柄存活期。stdin 写(in_wr 不可继承)移到锁外,大输入阻塞不占全局锁。
    win.CloseHandle(out_wr);
    if (in_rd) |h| win.CloseHandle(h); // 父端关 stdin read 端（子已继承副本）
    if (stdin_nul) |h| win.CloseHandle(h);
    win.CloseHandle(err_wr); // err_wr 恒有效(pipe wr 或 NUL),父端副本总要关
    serialUnlock();
    spawn_locked = false;
    const tree: WindowsProc = .{ .process = pi.hProcess, .job = if (created != .FALSE) jobContaining(pi.hProcess) else null };
    defer if (tree.job) |job| win.CloseHandle(job);
    // A descendant can keep the output pipes open after the shell dies.
    // Keep the child suspended unless cancellation can stop the whole job.
    const start = nowMs();
    const resumed = created != .FALSE and (tree.job != null or opts.tree_stop == .best_effort) and
        ResumeThread(pi.hThread) != std.math.maxInt(win.DWORD);
    var stdin_pending = in_rd != null;
    defer if (stdin_pending) win.CloseHandle(in_wr);
    if (created == .FALSE) {
        win.CloseHandle(out_rd);
        if (err_rd) |h| win.CloseHandle(h);
        return windowsSpawnFailure(create_error, opts.cwd);
    }
    if (!resumed) {
        terminate(tree);
        _ = WaitForSingleObject(pi.hProcess, 2000);
        win.CloseHandle(out_rd);
        if (err_rd) |h| win.CloseHandle(h);
        win.CloseHandle(pi.hProcess);
        win.CloseHandle(pi.hThread);
        return error.SpawnFailed;
    }

    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    var err = std.ArrayList(u8).empty;
    errdefer err.deinit(allocator);

    var capped = std.atomic.Value(bool).init(false);
    var failed = std.atomic.Value(bool).init(false);
    var out_thread: ?std.Thread = null;
    var err_thread: ?std.Thread = null;
    var in_thread: ?std.Thread = null;
    var completed = false;
    defer {
        if (!completed) terminate(tree);
        if (in_thread) |t| t.join();
        if (out_thread) |t| t.join();
        if (err_thread) |t| t.join();
        win.CloseHandle(out_rd);
        if (err_rd) |h| win.CloseHandle(h);
        _ = WaitForSingleObject(pi.hProcess, INFINITE);
        win.CloseHandle(pi.hProcess);
        win.CloseHandle(pi.hThread);
    }
    var out_reader = WinReader{ .handle = out_rd, .list = &out, .allocator = allocator, .max_bytes = opts.max_bytes, .capped = &capped, .failed = &failed };
    out_thread = @import("thread.zig").spawn(.full, WinReader.run, .{&out_reader}) catch return error.SpawnFailed;
    var err_reader: WinReader = undefined;
    if (err_rd) |h| {
        err_reader = WinReader{ .handle = h, .list = &err, .allocator = allocator, .max_bytes = opts.max_bytes, .capped = &capped, .failed = &failed };
        err_thread = @import("thread.zig").spawn(.full, WinReader.run, .{&err_reader}) catch return error.SpawnFailed;
    }
    var writer: WinWriter = undefined;
    if (stdin_pending) {
        writer = .{ .handle = in_wr, .data = opts.stdin_data.? };
        in_thread = @import("thread.zig").spawn(.waiter, WinWriter.run, .{&writer}) catch return error.SpawnFailed;
        stdin_pending = false;
    }

    // 分片轮询等进程：每 100ms 查 abort/timeout/tick。
    var last_tick = start;
    var timed_out = false;
    var timeout_stage: ?TimeoutStage = null;
    var aborted = false;
    const label = labelOf(argv);
    while (true) {
        if (failed.load(.acquire)) {
            terminate(tree);
            break;
        }
        const w = WaitForSingleObject(pi.hProcess, 100);
        if (w != WAIT_TIMEOUT_ and out_reader.done.load(.acquire) and
            (err_rd == null or err_reader.done.load(.acquire)) and
            (in_thread == null or writer.done.load(.acquire))) break;
        // reader 读满 max_bytes → kill 子进程(否则它继续写、pipe 满、阻塞在 write,主循环
        // 无 timeout 时永挂)。cap 命中=Ok 返部分(非 aborted/timed_out),对齐 POSIX。
        if (capped.load(.acquire)) {
            terminate(tree);
            break;
        }
        if (opts.abort_poll) |poll| if (poll(opts.abort_ctx)) {
            terminate(tree);
            aborted = true;
            break;
        };
        const elapsed = nowMs() - start;
        const first_stdout_ms: ?i64 = if (out_reader.has_read.load(.acquire)) out_reader.first_read_ms.load(.monotonic) else null;
        if (captureTimedOut(opts, start, first_stdout_ms, start + elapsed)) {
            terminate(tree);
            timed_out = true;
            timeout_stage = if (first_stdout_ms == null) .before_first_stdout else .after_first_stdout;
            break;
        }
        if (opts.tick_cb) |cb| {
            const interval: i64 = @intCast(@min(opts.tick_interval_ms, @as(u64, std.math.maxInt(i64))));
            if (nowMs() - last_tick >= interval) {
                cb(opts.tick_ctx, @intCast(elapsed), label);
                last_tick = nowMs();
            }
        }
        if (w != WAIT_TIMEOUT_) Sleep(1);
    }

    if (in_thread) |t| t.join();
    in_thread = null;
    if (out_thread) |t| t.join();
    out_thread = null;
    if (err_thread) |t| t.join();
    err_thread = null;
    completed = true;

    var code: win.DWORD = 0;
    _ = GetExitCodeProcess(pi.hProcess, &code);
    if (out_reader.oom or (err_rd != null and err_reader.oom)) return error.OutOfMemory;
    if (failed.load(.acquire)) return error.ReadError;
    if (aborted) return error.Aborted; // errdefer 释放 out/err（勿显式 deinit → 双 free）
    if (timed_out and !opts.timeout_partial) return error.Timeout;
    const stdout = try out.toOwnedSlice(allocator);
    errdefer allocator.free(stdout);
    return .{
        .stdout = stdout,
        .stderr = try err.toOwnedSlice(allocator),
        .exit_code = @bitCast(code),
        .timed_out = timed_out,
        .capture_complete = !capped.load(.acquire) and !timed_out,
        .timeout_stage = timeout_stage,
    };
}

/// argv(UTF-8 C 串) → Windows 命令行 UTF-16(带标准 quoting)。
/// argv → 整条 WTF-16 命令行(CreateProcessW 参数形式;引号规则与 CommandLineToArgvW 往返一致)。
///
/// ⚠️ 本函数含 **exec 语义变换**,不是通用 argv→cmdline 序列化:
///   ① 剥离 "/usr/bin/env" 前缀(翻译成 CreateProcessW 原生 PATH 搜索);
///   ② argv[0] 正斜杠→反斜杠(CreateProcessW 不认相对路径正斜杠,实测 ERROR_FILE_NOT_FOUND)。
/// pub 消费方 parseArgsForTest 依赖"argv[0] 恒为裸名(如 \"metacodes\")"这一前提——
/// 若未来测试 argv[0] 含 '/' 或为 env,请改用纯 quoting 变体而非静默吞变换(review F9)。
pub fn buildWindowsCmdline(allocator: std.mem.Allocator, argv: []const ?[*:0]const u8) ![:0]u16 {
    var u8buf = std.ArrayList(u8).empty;
    defer u8buf.deinit(allocator);
    // "/usr/bin/env prog args" 的语义 = 按 PATH 解析 prog 再 exec——CreateProcessW 原生就
    // 按 PATH 搜索模块。POSIX 调用方统一用 env 前缀,Windows 后端在此剥掉,免得每个
    // 调用点各写一份 if(windows)。注意:不支持 `env KEY=VAL prog` 形态(仓内无此用法)。
    var args = argv;
    if (args.len > 0) {
        if (args[0]) |a0| {
            if (std.mem.eql(u8, std.mem.span(a0), "/usr/bin/env")) args = args[1..];
        }
    }
    var first = true;
    for (args) |a_opt| {
        const a = a_opt orelse break;
        if (!first) try u8buf.append(allocator, ' ');
        if (first) {
            // argv[0](模块路径)正斜杠 → 反斜杠:CreateProcessW 对**相对路径**里的
            // 正斜杠直接 ERROR_FILE_NOT_FOUND(ctypes 实测;绝对路径两种都认)。
            // POSIX 风格相对路径("zig-out/bin/x")是跨平台调用方的常态,平台层归一。
            var norm_buf: [std.fs.max_path_bytes]u8 = undefined;
            const span = std.mem.span(a);
            if (span.len <= norm_buf.len and std.mem.indexOfScalar(u8, span, '/') != null) {
                for (span, 0..) |c, i| norm_buf[i] = if (c == '/') '\\' else c;
                try appendQuotedArg(allocator, &u8buf, norm_buf[0..span.len]);
            } else {
                try appendQuotedArg(allocator, &u8buf, span);
            }
            first = false;
            continue;
        }
        try appendQuotedArg(allocator, &u8buf, std.mem.span(a));
    }
    return try std.unicode.utf8ToUtf16LeAllocZ(allocator, u8buf.items);
}

fn appendQuotedArg(allocator: std.mem.Allocator, buf: *std.ArrayList(u8), arg: []const u8) !void {
    const needs_quote = arg.len == 0 or std.mem.indexOfAny(u8, arg, " \t\n\x0b\"") != null;
    if (!needs_quote) {
        try buf.appendSlice(allocator, arg);
        return;
    }
    try buf.append(allocator, '"');
    var backslashes: usize = 0;
    for (arg) |c| {
        if (c == '\\') {
            backslashes += 1;
        } else if (c == '"') {
            try buf.appendNTimes(allocator, '\\', backslashes * 2 + 1);
            try buf.append(allocator, '"');
            backslashes = 0;
        } else {
            try buf.appendNTimes(allocator, '\\', backslashes);
            try buf.append(allocator, c);
            backslashes = 0;
        }
    }
    try buf.appendNTimes(allocator, '\\', backslashes * 2);
    try buf.append(allocator, '"');
}

// ============================================================================
// Tests
// ============================================================================

// 这 2 个测试 fork 真子进程。`zig build test` 的并行多-binary runner 下 fork 会崩
// (与其它并行 test binary 争 stdout/资源);standalone `zig test` 与 CI 专用 job 都正常。
// 故 env-gate:默认 skip，CI（cross-platform.yml 设 METACODES_PROC_TEST=1）与手动跑时启用。
fn procSpawnTestsEnabled() bool {
    return @import("paths.zig").envIsPresent("METACODES_PROC_TEST");
}

test "capture stdout+stderr 分别捕获" {
    if (!procSpawnTestsEnabled()) return error.SkipZigTest;
    const a = std.testing.allocator;
    const argv: []const ?[*:0]const u8 = if (is_windows)
        &.{ "cmd.exe", "/c", "echo out-line & echo err-line 1>&2", null }
    else
        &.{ "/bin/sh", "-c", "echo out-line; echo err-line 1>&2", null };
    const r = try capture(argv, a, .{ .timeout_ms = 10_000 });
    defer a.free(r.stdout);
    defer a.free(r.stderr);
    try std.testing.expect(std.mem.indexOf(u8, r.stdout, "out-line") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.stderr, "err-line") != null);
    try std.testing.expectEqual(@as(i32, 0), r.exit_code);
}

test "spawned children get the default SIGPIPE back while the parent ignores it" {
    if (!procSpawnTestsEnabled() or is_windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var saved: std.posix.Sigaction = undefined;
    std.posix.sigaction(std.posix.SIG.PIPE, null, &saved);
    defer std.posix.sigaction(std.posix.SIG.PIPE, &saved, null);
    psignal.ignoreBrokenPipe();
    // 带着"忽略"启动的 shell 无法再取消忽略(POSIX),`kill -PIPE $$` 会被吞掉、打出 survived;
    // 拿回默认处置的 shell 被自己的 SIGPIPE 结束,什么也打不出来。
    const argv: []const ?[*:0]const u8 = &.{ "/bin/sh", "-c", "kill -PIPE $$; echo survived", null };
    const r = try captureStdout(argv, a, 10_000, 1 << 20);
    defer a.free(r.stdout);
    defer a.free(r.stderr);
    try std.testing.expect(std.mem.indexOf(u8, r.stdout, "survived") == null);
}

test "capture and spawnPipes children on Windows do not share the parent's console" {
    if (!is_windows or !procSpawnTestsEnabled()) return error.SkipZigTest;
    const before = ConsoleCodePage.GetConsoleOutputCP();
    if (before == 0) return error.SkipZigTest;
    defer _ = ConsoleCodePage.SetConsoleOutputCP(before);
    const other: [*:0]const u8 = if (before == 437) "chcp 850" else "chcp 437";
    const a = std.testing.allocator;
    const r = try capture(&.{ "cmd.exe", "/c", other, null }, a, .{ .timeout_ms = 10_000 });
    a.free(r.stdout);
    a.free(r.stderr);
    try std.testing.expectEqual(@as(i32, 0), r.exit_code);
    try std.testing.expectEqual(before, ConsoleCodePage.GetConsoleOutputCP());

    var child = try spawnPipes(&.{ "cmd.exe", "/c", other, null }, true, null);
    defer child.terminate();
    defer child.closeStdout();
    defer child.closeStdin();
    while (child.tryWait() == .running) Sleep(10);
    try std.testing.expectEqual(before, ConsoleCodePage.GetConsoleOutputCP());
}

const ConsoleCodePage = struct {
    extern "kernel32" fn GetConsoleOutputCP() callconv(.winapi) win.UINT;
    extern "kernel32" fn SetConsoleOutputCP(code_page: win.UINT) callconv(.winapi) win.BOOL;
};

test "captureStdout 便捷+非零 exit" {
    if (!procSpawnTestsEnabled()) return error.SkipZigTest;
    const a = std.testing.allocator;
    const argv: []const ?[*:0]const u8 = if (is_windows)
        &.{ "cmd.exe", "/c", "echo hi & exit 3", null }
    else
        &.{ "/bin/sh", "-c", "echo hi; exit 3", null };
    const r = try captureStdout(argv, a, 10_000, 1 << 20);
    defer a.free(r.stdout);
    defer a.free(r.stderr);
    try std.testing.expect(std.mem.indexOf(u8, r.stdout, "hi") != null);
    try std.testing.expectEqual(@as(i32, 3), r.exit_code);
    try std.testing.expectEqual(@as(usize, 0), r.stderr.len); // want_stderr=false
}

test "capturePosix drains short-lived stdout after pipe hangup" {
    if (is_windows or !procSpawnTestsEnabled()) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const argv: []const ?[*:0]const u8 =
        &.{ "/bin/sh", "-c", "printf hup-drained", null };
    const result = try captureStdout(argv, allocator, 1_000, 1 << 20);
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    try std.testing.expectEqualStrings("hup-drained", result.stdout);
    try std.testing.expectEqual(@as(i32, 0), result.exit_code);
}

test "capture stdin_data 喂入子进程 stdin" {
    if (!procSpawnTestsEnabled()) return error.SkipZigTest;
    const a = std.testing.allocator;
    // 子进程回显 stdin：POSIX cat / Windows more。
    const argv: []const ?[*:0]const u8 = if (is_windows)
        &.{ "cmd.exe", "/c", "more", null }
    else
        &.{ "/bin/sh", "-c", "cat", null };
    const r = try capture(argv, a, .{ .stdin_data = "piped-input-42\n", .want_stderr = false, .timeout_ms = 10_000 });
    defer a.free(r.stdout);
    defer a.free(r.stderr);
    try std.testing.expect(std.mem.indexOf(u8, r.stdout, "piped-input-42") != null);
}

test "capture cwd:子进程 pwd 在指定 cwd 而非父进程 cwd" {
    // 缺陷 B 回归测试:capture opts.cwd 非 null → 子进程 chdir 后再 exec。
    if (!procSpawnTestsEnabled()) return error.SkipZigTest;
    const a = std.testing.allocator;
    // 选一个肯定存在、非当前 cwd 的目录:/tmp(POSIX) 或 %SystemRoot%(Windows)。
    var target_dir_owned: ?[]u8 = null;
    const target_dir: []const u8 = if (is_windows) blk: {
        target_dir_owned = (std.process.Environ{ .block = .global }).getAlloc(a, "SystemRoot") catch null;
        break :blk target_dir_owned orelse "C:\\Windows";
    } else "/tmp";
    defer if (target_dir_owned) |value| a.free(value);
    const argv: []const ?[*:0]const u8 = if (is_windows)
        &.{ "cmd.exe", "/c", "cd", null }
    else
        &.{ "/bin/sh", "-c", "pwd", null };
    const r = try capture(argv, a, .{ .cwd = target_dir, .want_stderr = false, .timeout_ms = 10_000 });
    defer a.free(r.stdout);
    defer a.free(r.stderr);
    // Windows `cmd /c cd` may normalize drive-letter case and append a
    // trailing separator. Compare the canonical text case-insensitively after
    // trimming those presentation differences.
    const observed = std.mem.trim(u8, r.stdout, " \r\n");
    if (is_windows) {
        const expected = std.mem.trim(u8, target_dir, "\\/");
        try std.testing.expect(std.ascii.eqlIgnoreCase(observed, expected));
    } else {
        // 保留前导 '/' 锚定路径边界:macOS chdir("/tmp") 解析符号链接后 pwd 打
        // /private/tmp,endsWith("/tmp") 仍成立;裸 "tmp" 子串任何含 tmp 的 cwd
        // 都能满足,会漏掉 chdir 回归。
        try std.testing.expect(std.mem.endsWith(u8, observed, target_dir));
    }
}

/// Per-process scratch path for the vanishing-cwd tests: `<tmp>/metacodes-proc-<pid>-<name>`.
fn testScratchPath(a: std.mem.Allocator, buf: []u8, name: []const u8) ![:0]const u8 {
    var root_owned: ?[]u8 = null;
    defer if (root_owned) |r| a.free(r);
    const root: []const u8 = if (is_windows) blk: {
        root_owned = (std.process.Environ{ .block = .global }).getAlloc(a, "TEMP") catch null;
        break :blk root_owned orelse "C:\\Windows\\Temp";
    } else "/tmp";
    return std.fmt.bufPrintZ(buf, "{s}/metacodes-proc-{d}-{s}", .{ root, currentPid(), name });
}

/// A directory that really existed and then went away — what an agent does
/// to its own cwd when it renames or removes it mid-session.
fn testVanishedDir(a: std.mem.Allocator, buf: []u8, name: []const u8) ![:0]const u8 {
    const dir = try testScratchPath(a, buf, name);
    _ = std.c.mkdir(dir.ptr, 0o700);
    if (std.c.rmdir(dir.ptr) != 0) return error.TestScratchDirNotRemovable;
    return dir;
}

test "capture: cwd 在 spawn 前消失 → ChildChdirFailed 带原因,不再伪装成 exit 127" {
    if (!procSpawnTestsEnabled()) return error.SkipZigTest;
    const a = std.testing.allocator;
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try testVanishedDir(a, &dir_buf, "vanished-cwd");
    const argv: []const ?[*:0]const u8 = if (is_windows)
        &.{ "cmd.exe", "/c", "echo still-ran", null }
    else
        &.{ "/bin/sh", "-c", "echo still-ran", null };
    try std.testing.expectError(error.ChildChdirFailed, capture(argv, a, .{ .cwd = dir, .timeout_ms = 10_000 }));
    const failure = takeLastSpawnFailure() orelse return error.TestExpectedSpawnFailure;
    try std.testing.expectEqual(SpawnStep.chdir, failure.step);
    var code_buf: [32]u8 = undefined;
    if (!is_windows) {
        try std.testing.expectEqual(@as(i32, @intFromEnum(std.c.E.NOENT)), failure.code);
        try std.testing.expectEqualStrings("ENOENT", failure.describeCode(&code_buf));
    }
    // 取过一次即清空:下一次 spawn 的失败不会被旧记录冒充。
    try std.testing.expect(takeLastSpawnFailure() == null);
}

test "capture: 程序不存在 → ChildExecFailed(ENOENT),而不是 exit 127 双空流" {
    if (!procSpawnTestsEnabled()) return error.SkipZigTest;
    const a = std.testing.allocator;
    const argv: []const ?[*:0]const u8 = if (is_windows)
        &.{ "C:\\metacodes-no-such-program.exe", null }
    else
        &.{ "/metacodes-no-such-program", null };
    try std.testing.expectError(error.ChildExecFailed, capture(argv, a, .{ .timeout_ms = 10_000 }));
    const failure = takeLastSpawnFailure() orelse return error.TestExpectedSpawnFailure;
    try std.testing.expectEqual(SpawnStep.exec, failure.step);
    if (!is_windows) try std.testing.expectEqual(@as(i32, @intFromEnum(std.c.E.NOENT)), failure.code);
}

test "capture: 成功的 spawn 不留下上一次的失败记录" {
    if (!procSpawnTestsEnabled()) return error.SkipZigTest;
    const a = std.testing.allocator;
    const bad: []const ?[*:0]const u8 = if (is_windows)
        &.{ "C:\\metacodes-no-such-program.exe", null }
    else
        &.{ "/metacodes-no-such-program", null };
    try std.testing.expectError(error.ChildExecFailed, capture(bad, a, .{ .timeout_ms = 10_000 }));
    // 故意不 take:下一次成功的 spawn 必须自己清掉它。
    const good: []const ?[*:0]const u8 = if (is_windows)
        &.{ "cmd.exe", "/c", "echo fine", null }
    else
        &.{ "/bin/sh", "-c", "echo fine", null };
    const r = try capture(good, a, .{ .timeout_ms = 10_000 });
    defer a.free(r.stdout);
    defer a.free(r.stderr);
    try std.testing.expectEqual(@as(i32, 0), r.exit_code);
    try std.testing.expect(takeLastSpawnFailure() == null);
}

test "spawnPipes / spawnToFiles: 同一条报告通道,cwd 消失同样返 ChildChdirFailed" {
    if (is_windows or !procSpawnTestsEnabled()) return error.SkipZigTest;
    const a = std.testing.allocator;
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try testVanishedDir(a, &dir_buf, "vanished-cwd-2");
    const argv: []const ?[*:0]const u8 = &.{ "/bin/sh", "-c", "echo still-ran", null };
    try std.testing.expectError(error.ChildChdirFailed, spawnPipes(argv, true, dir));
    try std.testing.expectEqual(SpawnStep.chdir, (takeLastSpawnFailure() orelse return error.TestExpectedSpawnFailure).step);
    const devnull = std.c.open("/dev/null", .{ .ACCMODE = .WRONLY }, @as(std.c.mode_t, 0));
    try std.testing.expect(devnull >= 0);
    defer _ = std.c.close(devnull);
    try std.testing.expectError(error.ChildChdirFailed, spawnToFiles(argv, devnull, devnull, dir));
    try std.testing.expectEqual(SpawnStep.chdir, (takeLastSpawnFailure() orelse return error.TestExpectedSpawnFailure).step);
}

test "runInherit / spawnDetached: 程序不存在 → ChildExecFailed(同一条报告通道)" {
    if (!procSpawnTestsEnabled()) return error.SkipZigTest;
    const bad: []const ?[*:0]const u8 = if (is_windows)
        &.{ "C:\\metacodes-no-such-program.exe", null }
    else
        &.{ "/metacodes-no-such-program", null };
    try std.testing.expectError(error.ChildExecFailed, runInherit(bad, true));
    try std.testing.expectEqual(SpawnStep.exec, (takeLastSpawnFailure() orelse return error.TestExpectedSpawnFailure).step);
    try std.testing.expectError(error.ChildExecFailed, spawnDetached(bad, true));
    try std.testing.expectEqual(SpawnStep.exec, (takeLastSpawnFailure() orelse return error.TestExpectedSpawnFailure).step);
}

test "capture: 父进程 fd 1/2 已关闭时,子进程 stdout/stderr 接线仍正确(codex R1 #1)" {
    // 关掉 1/2 会毁掉测试进程自己的输出,所以在 fork 出来的副本里做:副本关 1/2、走一次
    // capture、把结果经管道交回。父进程关着 stdio 时 pipe() 会把 1/2 发回来,子进程
    // dup2(2, 1) 之后再 close(out_pipe[1]=2) 就把刚接好的 stderr 关掉了——err-line 丢失。
    if (is_windows or !procSpawnTestsEnabled()) return error.SkipZigTest;
    var result_pipe: [2]std.c.fd_t = undefined;
    try std.testing.expect(std.c.pipe(&result_pipe) == 0);
    const helper = std.c.fork();
    try std.testing.expect(helper >= 0);
    if (helper == 0) {
        _ = std.c.close(result_pipe[0]);
        _ = std.c.close(1);
        _ = std.c.close(2);
        const argv: []const ?[*:0]const u8 = &.{ "/bin/sh", "-c", "echo out-line; echo err-line 1>&2", null };
        const r = capture(argv, std.heap.page_allocator, .{ .timeout_ms = 10_000 }) catch {
            _ = std.c.write(result_pipe[1], "spawn-error", 11);
            std.c._exit(0);
        };
        var msg_buf: [64]u8 = undefined;
        const msg = std.fmt.bufPrint(&msg_buf, "out={d} err={d} code={d}", .{
            @intFromBool(std.mem.indexOf(u8, r.stdout, "out-line") != null),
            @intFromBool(std.mem.indexOf(u8, r.stderr, "err-line") != null),
            r.exit_code,
        }) catch "fmt";
        _ = std.c.write(result_pipe[1], msg.ptr, msg.len);
        std.c._exit(0);
    }
    _ = std.c.close(result_pipe[1]);
    var buf: [128]u8 = undefined;
    var total: usize = 0;
    while (total < buf.len) {
        const n = std.c.read(result_pipe[0], buf[total..].ptr, buf.len - total);
        if (n <= 0) break;
        total += @intCast(n);
    }
    _ = std.c.close(result_pipe[0]);
    var st: c_int = 0;
    _ = std.c.waitpid(helper, &st, 0);
    try std.testing.expectEqualStrings("out=1 err=1 code=0", buf[0..total]);
}

/// 测试助手:在 fork 出来的副本里把结论写回父进程后退出。
fn reportAndExit(fd: std.c.fd_t, msg: []const u8) noreturn {
    _ = std.c.write(fd, msg.ptr, msg.len);
    std.c._exit(0);
}

/// 两个 fd 是否指向同一个文件对象(dev+ino),**原样比较、不做整型转换**:platform/fs.fileInfo
/// 把 darwin 的 `dev_t`(i32)`@intCast` 成 u64,devfs 上 /dev/null 的 st_dev 在 CI 的 macOS 上
/// 为负 → 子进程里安全 panic、静默死掉,父端只读到 EOF(CI macOS 一次实红)。Linux 上
/// `std.c.fstat` 是 void(glibc 不导出该符号),走 statx(AT_EMPTY_PATH)。
fn sameFile(a: std.c.fd_t, b: std.c.fd_t) bool {
    if (builtin.os.tag == .linux) {
        const linux = std.os.linux;
        const AT_EMPTY_PATH: u32 = 0x1000;
        var sa: linux.Statx = undefined;
        var sb: linux.Statx = undefined;
        if (@as(isize, @bitCast(linux.statx(a, "", AT_EMPTY_PATH, linux.STATX.BASIC_STATS, &sa))) < 0) return false;
        if (@as(isize, @bitCast(linux.statx(b, "", AT_EMPTY_PATH, linux.STATX.BASIC_STATS, &sb))) < 0) return false;
        return sa.ino == sb.ino and sa.dev_major == sb.dev_major and sa.dev_minor == sb.dev_minor;
    } else {
        var sa: std.c.Stat = undefined;
        var sb: std.c.Stat = undefined;
        if (std.c.fstat(a, &sa) != 0 or std.c.fstat(b, &sb) != 0) return false;
        return sa.ino == sb.ino and sa.dev == sb.dev;
    }
}

/// 读回副本写的结论。
fn readHelperReport(fd: std.c.fd_t, buf: []u8) []const u8 {
    var total: usize = 0;
    while (total < buf.len) {
        const n = std.c.read(fd, buf[total..].ptr, buf.len - total);
        if (n <= 0) break;
        total += @intCast(n);
    }
    return buf[0..total];
}

test "applyStdioWiring: stdio 全关时的重复低位源({0, hi, 0})各自抬起,接线正确(codex R2 #1)" {
    if (is_windows or !procSpawnTestsEnabled()) return error.SkipZigTest;
    var result_pipe: [2]std.c.fd_t = undefined;
    try std.testing.expect(std.c.pipe(&result_pipe) == 0);
    const helper = std.c.fork();
    try std.testing.expect(helper >= 0);
    if (helper == 0) {
        _ = std.c.close(result_pipe[0]);
        _ = std.c.close(0);
        _ = std.c.close(1);
        _ = std.c.close(2);
        // 0/1/2 空着:pipe() 拿到 {0,1},open 拿到 2,再 open 一次拿一个 ≥3 的源。
        var a: [2]std.c.fd_t = undefined;
        if (std.c.pipe(&a) != 0) reportAndExit(result_pipe[1], "pipe-failed");
        const two = std.c.open("/dev/null", .{ .ACCMODE = .WRONLY }, @as(std.c.mode_t, 0));
        const hi = std.c.open("/dev/null", .{ .ACCMODE = .WRONLY }, @as(std.c.mode_t, 0));
        if (!(a[0] == 0 and a[1] == 1 and two == 2 and hi >= 3)) reportAndExit(result_pipe[1], "layout-unexpected");
        // 探针:各源的高位副本(接线会覆盖/关掉原 fd)。
        const probe_pipe = std.c.dup(a[0]);
        const probe_hi = std.c.dup(hi);
        _ = std.c.close(two); // 槽位 2 空出来
        if (!applyStdioWiring(.{ a[0], hi, a[0] })) reportAndExit(result_pipe[1], "wiring-returned-false");
        // 0 与 2 都应是管道读端,1 应是 /dev/null。
        if (!sameFile(0, probe_pipe) or !sameFile(2, probe_pipe) or !sameFile(1, probe_hi)) reportAndExit(result_pipe[1], "miswired");
        reportAndExit(result_pipe[1], "ok");
    }
    _ = std.c.close(result_pipe[1]);
    var buf: [64]u8 = undefined;
    const got = readHelperReport(result_pipe[0], &buf);
    _ = std.c.close(result_pipe[0]);
    var st: c_int = 0;
    _ = std.c.waitpid(helper, &st, 0);
    try std.testing.expectEqualStrings("ok", got);
}

test "applyStdioWiring: 低位源抬不起来(RLIMIT_NOFILE 收紧 → EMFILE)→ 返回 false,不半接(codex R2 #2)" {
    if (is_windows or !procSpawnTestsEnabled()) return error.SkipZigTest;
    var result_pipe: [2]std.c.fd_t = undefined;
    try std.testing.expect(std.c.pipe(&result_pipe) == 0);
    const helper = std.c.fork();
    try std.testing.expect(helper >= 0);
    if (helper == 0) {
        _ = std.c.close(result_pipe[0]);
        _ = std.c.close(0);
        var a: [2]std.c.fd_t = undefined;
        if (std.c.pipe(&a) != 0 or a[0] != 0) reportAndExit(result_pipe[1], "layout-unexpected");
        // 探针 = 读端自己的副本(同一个打开文件描述;写端在 macOS 上是另一个 inode,不能当探针),
        // 必须在收紧 rlimit 之前 dup。
        const probe_pipe = std.c.dup(a[0]);
        if (probe_pipe < 3) reportAndExit(result_pipe[1], "probe-failed");
        // pipe()/dup() 各取最低空闲 fd,所以 [3, probe] 此刻全被占着;把软上限设成 probe+1,
        // F_DUPFD_CLOEXEC(3) 在上限内找不到空位 → EMFILE(上限设成 3 会因 arg ≥ 上限而返 EINVAL,
        // 测的就不是"没 fd 可用"了)。已开着的 fd 照常可用。
        var rl: std.c.rlimit = undefined;
        if (std.c.getrlimit(.NOFILE, &rl) != 0) reportAndExit(result_pipe[1], "getrlimit-failed");
        rl.cur = @intCast(probe_pipe + 1);
        if (std.c.setrlimit(.NOFILE, &rl) != 0) reportAndExit(result_pipe[1], "setrlimit-failed");
        if (applyStdioWiring(.{ a[0], -1, -1 })) reportAndExit(result_pipe[1], "wiring-returned-true");
        const e = std.c.errno(@as(c_int, -1)); // 紧接着读,后面的 fstat 会盖掉它
        // 失败时一个槽都不接:0 仍是那条管道的读端,且 errno 说明原因。
        if (!sameFile(0, probe_pipe)) reportAndExit(result_pipe[1], "slot-touched");
        if (e != .MFILE and e != .NFILE) reportAndExit(result_pipe[1], "unexpected-errno");
        reportAndExit(result_pipe[1], "ok");
    }
    _ = std.c.close(result_pipe[1]);
    var buf: [64]u8 = undefined;
    const got = readHelperReport(result_pipe[0], &buf);
    _ = std.c.close(result_pipe[0]);
    var st: c_int = 0;
    _ = std.c.waitpid(helper, &st, 0);
    try std.testing.expectEqualStrings("ok", got);
}

test "capture 超时返 error.Timeout（有缓冲输出，验不 double-free）" {
    if (!procSpawnTestsEnabled()) return error.SkipZigTest;
    const a = std.testing.allocator; // testing.allocator 会捕获 double-free/leak
    // 先产出 "before"（进 out 缓冲）再长眠 → 400ms 超时命中带数据的 timeout 路径。
    const argv: []const ?[*:0]const u8 = if (is_windows)
        &.{ "cmd.exe", "/c", "echo before& ping -n 12 127.0.0.1 >nul", null }
    else
        &.{ "/bin/sh", "-c", "echo before; sleep 10", null };
    try std.testing.expectError(error.Timeout, capture(argv, a, .{ .timeout_ms = 400 }));
}

test "capture: a first-stdout clock leaves the time before the first output out of the limit" {
    if (!procSpawnTestsEnabled()) return error.SkipZigTest;
    const a = std.testing.allocator;
    const argv: []const ?[*:0]const u8 = if (is_windows)
        &.{ "cmd.exe", "/c", "ping -n 4 127.0.0.1 >nul& echo started& exit 2", null }
    else
        &.{ "/bin/sh", "-c", "sleep 2.5; echo started; exit 2", null };
    const from_first = try capture(argv, a, .{
        .timeout_ms = 2000,
        .timeout_partial = true,
        .timeout_clock = .{ .from_first_stdout = .{ .start_within_ms = 60_000 } },
    });
    defer a.free(from_first.stdout);
    defer a.free(from_first.stderr);
    try std.testing.expect(!from_first.timed_out);
    try std.testing.expect(from_first.timeout_stage == null);
    try std.testing.expectEqual(@as(i32, 2), from_first.exit_code);
    try std.testing.expect(std.mem.startsWith(u8, from_first.stdout, "started"));

    const from_spawn = try capture(argv, a, .{ .timeout_ms = 2000, .timeout_partial = true });
    defer a.free(from_spawn.stdout);
    defer a.free(from_spawn.stderr);
    try std.testing.expect(from_spawn.timed_out);
    try std.testing.expect(from_spawn.timeout_stage == .before_first_stdout);

    const no_output = try capture(argv, a, .{
        .timeout_ms = 60_000,
        .timeout_partial = true,
        .timeout_clock = .{ .from_first_stdout = .{ .start_within_ms = 400 } },
    });
    defer a.free(no_output.stdout);
    defer a.free(no_output.stderr);
    try std.testing.expect(no_output.timed_out);
    try std.testing.expect(no_output.timeout_stage == .before_first_stdout);
    try std.testing.expectEqual(@as(usize, 0), no_output.stdout.len);

    const late_argv: []const ?[*:0]const u8 = if (is_windows)
        &.{ "cmd.exe", "/c", "echo started& ping -n 12 127.0.0.1 >nul", null }
    else
        &.{ "/bin/sh", "-c", "echo started; sleep 10", null };
    const after_output = try capture(late_argv, a, .{
        .timeout_ms = 400,
        .timeout_partial = true,
        .timeout_clock = .{ .from_first_stdout = .{ .start_within_ms = 60_000 } },
    });
    defer a.free(after_output.stdout);
    defer a.free(after_output.stderr);
    try std.testing.expect(after_output.timed_out);
    try std.testing.expect(after_output.timeout_stage == .after_first_stdout);
}

test "capture: large unread stdin respects the timeout" {
    if (!procSpawnTestsEnabled()) return error.SkipZigTest;
    const data = try std.testing.allocator.alloc(u8, 256 * 1024);
    defer std.testing.allocator.free(data);
    @memset(data, 'x');
    const argv: []const ?[*:0]const u8 = if (is_windows)
        &.{ "cmd.exe", "/c", "ping -n 12 127.0.0.1 >nul", null }
    else
        &.{ "/bin/sh", "-c", "sleep 10", null };
    const start = nowMs();
    try std.testing.expectError(error.Timeout, capture(argv, std.testing.allocator, .{ .stdin_data = data, .timeout_ms = 400 }));
    try std.testing.expect(nowMs() - start < 3000);
}

test "capture: large stdin and stdout make progress together" {
    if (!procSpawnTestsEnabled()) return error.SkipZigTest;
    const a = std.testing.allocator;
    const data = try a.alloc(u8, 1024 * 1024);
    defer a.free(data);
    for (data, 0..) |*byte, i| byte.* = @intCast(i % 251);
    const argv: []const ?[*:0]const u8 = if (is_windows)
        &.{ "vendor/busybox/bin/busybox-windows-x86_64.exe", "cat", null }
    else
        &.{ "/bin/cat", null };
    const result = try capture(argv, a, .{ .stdin_data = data, .timeout_ms = 30_000, .max_bytes = 2 * 1024 * 1024 });
    defer a.free(result.stdout);
    defer a.free(result.stderr);
    try std.testing.expectEqualSlices(u8, data, result.stdout);
    try std.testing.expectEqual(@as(i32, 0), result.exit_code);
    try std.testing.expect(result.capture_complete);
}

test "capture: pending stdin preserves partial timeout and output cap results" {
    if (!procSpawnTestsEnabled()) return error.SkipZigTest;
    const a = std.testing.allocator;
    const data = try a.alloc(u8, 256 * 1024);
    defer a.free(data);
    @memset(data, 'x');
    const argv: []const ?[*:0]const u8 = if (is_windows)
        &.{ "cmd.exe", "/c", "echo before& ping -n 12 127.0.0.1 >nul", null }
    else
        &.{ "/bin/sh", "-c", "printf before; sleep 10", null };
    for ([_]usize{ 1, 1024 * 1024 }) |limit| {
        const result = try capture(argv, a, .{
            .stdin_data = data,
            .max_bytes = limit,
            .timeout_ms = 400,
            .timeout_partial = true,
        });
        defer a.free(result.stdout);
        defer a.free(result.stderr);
        try std.testing.expect(std.mem.startsWith(u8, result.stdout, "before"));
        try std.testing.expectEqual(limit > 1, result.timed_out);
        try std.testing.expect(!result.capture_complete);
    }
}

test "capture: a child can close stdin before consuming large input" {
    if (!procSpawnTestsEnabled()) return error.SkipZigTest;
    const a = std.testing.allocator;
    const data = try a.alloc(u8, 256 * 1024);
    defer a.free(data);
    @memset(data, 'x');
    const argv: []const ?[*:0]const u8 = if (is_windows)
        &.{ "cmd.exe", "/c", "echo done", null }
    else
        &.{ "/bin/sh", "-c", "exec 0<&-; printf done", null };
    const result = try capture(argv, a, .{ .stdin_data = data, .timeout_ms = 2000 });
    defer a.free(result.stdout);
    defer a.free(result.stderr);
    try std.testing.expect(std.mem.startsWith(u8, result.stdout, "done"));
    try std.testing.expectEqual(@as(i32, 0), result.exit_code);
    try std.testing.expect(result.capture_complete);
}

test "capture: large unread stdin can be aborted" {
    if (!procSpawnTestsEnabled()) return error.SkipZigTest;
    const Abort = struct {
        fn poll(ctx: ?*const anyopaque) bool {
            const start: *const i64 = @ptrCast(@alignCast(ctx.?));
            return nowMs() - start.* >= 100;
        }
    };
    const data = try std.testing.allocator.alloc(u8, 256 * 1024);
    defer std.testing.allocator.free(data);
    @memset(data, 'x');
    const argv: []const ?[*:0]const u8 = if (is_windows)
        &.{ "cmd.exe", "/c", "ping -n 12 127.0.0.1 >nul", null }
    else
        &.{ "/bin/sh", "-c", "sleep 10", null };
    const start = nowMs();
    try std.testing.expectError(error.Aborted, capture(argv, std.testing.allocator, .{
        .stdin_data = data,
        .timeout_ms = 2000,
        .abort_poll = Abort.poll,
        .abort_ctx = &start,
    }));
    try std.testing.expect(nowMs() - start < 3000);
    if (!is_windows) {
        var status: c_int = 0;
        try std.testing.expectEqual(@as(c_int, -1), std.c.waitpid(-1, &status, std.c.W.NOHANG));
        try std.testing.expect(pfs.lastErrnoIs(.CHILD));
    }
}

test "capture: output allocation failure stops and reaps the child" {
    if (!procSpawnTestsEnabled() or is_windows) return error.SkipZigTest;
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    const start = nowMs();
    try std.testing.expectError(error.OutOfMemory, capture(&.{ "/bin/sh", "-c", "printf x; sleep 10", null }, failing.allocator(), .{ .timeout_ms = 2000 }));
    try std.testing.expect(nowMs() - start < 3000);
    var status: c_int = 0;
    try std.testing.expectEqual(@as(c_int, -1), std.c.waitpid(-1, &status, std.c.W.NOHANG));
    try std.testing.expect(pfs.lastErrnoIs(.CHILD));
}

test "capture: stdin larger than a pipe buffer reaches the child" {
    if (!procSpawnTestsEnabled()) return error.SkipZigTest;
    const a = std.testing.allocator;
    const data = try a.alloc(u8, 256 * 1024);
    defer a.free(data);
    for (data, 0..) |*byte, i| byte.* = if (i % 64 == 63) '\n' else 'x';
    const argv: []const ?[*:0]const u8 = if (is_windows)
        &.{ "cmd.exe", "/c", "sort /o nul", null }
    else
        &.{ "/bin/sh", "-c", "wc -c", null };
    const r = try capture(argv, a, .{ .stdin_data = data, .timeout_ms = 10_000 });
    defer a.free(r.stdout);
    defer a.free(r.stderr);
    if (r.exit_code != 0) std.debug.print("exit {d}, stderr: {s}\n", .{ r.exit_code, r.stderr });
    try std.testing.expectEqual(@as(i32, 0), r.exit_code);
    try std.testing.expect(!r.timed_out);
}

fn ignoreInterruptSignal(_: std.posix.SIG) callconv(.c) void {}

const SignalStorm = struct {
    target: std.c.pthread_t,
    stop: std.atomic.Value(bool) = .init(false),
    sent: usize = 0,
    previous: std.posix.Sigaction = undefined,
    thread: ?std.Thread = null,

    fn start(self: *SignalStorm) !void {
        const action: std.posix.Sigaction = .{
            .handler = .{ .handler = ignoreInterruptSignal },
            .mask = std.posix.sigemptyset(),
            .flags = 0,
        };
        std.posix.sigaction(std.posix.SIG.USR1, &action, &self.previous);
        self.thread = @import("thread.zig").spawn(.waiter, run, .{self}) catch |e| {
            std.posix.sigaction(std.posix.SIG.USR1, &self.previous, null);
            return e;
        };
    }

    fn finish(self: *SignalStorm) void {
        self.stop.store(true, .release);
        if (self.thread) |thread| thread.join();
        std.posix.sigaction(std.posix.SIG.USR1, &self.previous, null);
    }

    fn run(self: *SignalStorm) void {
        while (!self.stop.load(.acquire)) {
            const due = nowMs() + 20;
            while (nowMs() < due and !self.stop.load(.acquire)) std.Thread.yield() catch {};
            _ = std.c.pthread_kill(self.target, std.posix.SIG.USR1);
            self.sent += 1;
        }
    }
};

test "capture: a signal without SA_RESTART while waiting on a running child does not fail the capture" {
    if (is_windows or !procSpawnTestsEnabled()) return error.SkipZigTest;
    const a = std.testing.allocator;
    var storm = SignalStorm{ .target = std.c.pthread_self() };
    try storm.start();
    const result = capture(&.{ "/bin/sh", "-c", "sleep 0.5; echo done", null }, a, .{ .timeout_ms = 10_000 });
    storm.finish();
    const r = try result;
    defer a.free(r.stdout);
    defer a.free(r.stderr);
    try std.testing.expect(storm.sent >= 5);
    try std.testing.expectEqual(@as(i32, 0), r.exit_code);
    try std.testing.expectEqualStrings("done\n", r.stdout);
}

test "capture: a signal without SA_RESTART while feeding stdin does not truncate it" {
    if (is_windows or !procSpawnTestsEnabled()) return error.SkipZigTest;
    const a = std.testing.allocator;
    const input = try a.alloc(u8, 256 * 1024);
    defer a.free(input);
    @memset(input, 'x');
    var storm = SignalStorm{ .target = std.c.pthread_self() };
    try storm.start();
    const result = capture(&.{ "/bin/sh", "-c", "sleep 0.5; wc -c", null }, a, .{ .stdin_data = input, .timeout_ms = 10_000 });
    storm.finish();
    const r = try result;
    defer a.free(r.stdout);
    defer a.free(r.stderr);
    try std.testing.expect(storm.sent >= 5);
    try std.testing.expectEqual(@as(i32, 0), r.exit_code);
    try std.testing.expectEqualStrings("262144", std.mem.trim(u8, r.stdout, " \t\n"));
}

test "capture: signals without SA_RESTART do not extend the timeout" {
    if (is_windows or !procSpawnTestsEnabled()) return error.SkipZigTest;
    const a = std.testing.allocator;
    var storm = SignalStorm{ .target = std.c.pthread_self() };
    try storm.start();
    const began = nowMs();
    const result = capture(&.{ "/bin/sh", "-c", "sleep 10", null }, a, .{ .timeout_ms = 400 });
    const elapsed = nowMs() - began;
    storm.finish();
    try std.testing.expectError(error.Timeout, result);
    try std.testing.expect(storm.sent >= 5);
    try std.testing.expect(elapsed < 3000);
}

test "Windows capture refuses to run the command when job assignment fails" {
    if (!is_windows or !procSpawnTestsEnabled()) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd = cwd_buf[0..try tmp.dir.realPath(std.testing.io, &cwd_buf)];
    const argv: []const ?[*:0]const u8 = &.{ "cmd.exe", "/d", "/c", "echo started>started.txt", null };

    test_refuse_job_assignment = true;
    defer test_refuse_job_assignment = false;
    try std.testing.expectError(error.SpawnFailed, capture(argv, std.testing.allocator, .{
        .cwd = cwd,
        .tree_stop = .required,
        .stdin_data = "input",
        .timeout_ms = 5000,
    }));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, "started.txt", .{}));
}

test "capture: a timeout stops the child that still holds stdout, not only the shell" {
    if (!procSpawnTestsEnabled()) return error.SkipZigTest;
    const a = std.testing.allocator;
    const argv: []const ?[*:0]const u8 = if (is_windows)
        &.{ "cmd.exe", "/c", "ping -n 30 127.0.0.1", null }
    else
        &.{ "/bin/sh", "-c", "sleep 30; :", null };
    const t0 = nowMs();
    try std.testing.expectError(error.Timeout, capture(argv, a, .{ .timeout_ms = 400 }));
    try std.testing.expect(nowMs() - t0 < 5000);
}

const ExitHold = struct {
    log: ExitWaitLog = .{},
    dir: std.Io.Dir,
    released: bool = false,

    const RELEASE_AFTER_WAITS = 9;
    const RELEASE_FILE = "release";

    fn poll(ctx: ?*const anyopaque) bool {
        const self: *ExitHold = @ptrCast(@alignCast(@constCast(ctx.?)));
        if (self.released or self.log.len < RELEASE_AFTER_WAITS) return false;
        self.dir.writeFile(std.testing.io, .{ .sub_path = RELEASE_FILE, .data = "" }) catch return false;
        self.released = true;
        return false;
    }
};

test "capture: a child that closed its pipes is polled for exit with a doubling wait" {
    if (is_windows or !procSpawnTestsEnabled()) return error.SkipZigTest;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd = cwd_buf[0..try tmp.dir.realPath(std.testing.io, &cwd_buf)];
    var hold = ExitHold{ .dir = tmp.dir };
    test_exit_wait_log = &hold.log;
    defer test_exit_wait_log = null;
    const argv: []const ?[*:0]const u8 =
        &.{ "/bin/sh", "-c", "printf held; exec >&- 2>&-; while [ ! -e " ++ ExitHold.RELEASE_FILE ++ " ]; do sleep 0.01; done", null };
    const result = try capture(argv, a, .{
        .cwd = cwd,
        .timeout_ms = 10_000,
        .abort_poll = ExitHold.poll,
        .abort_ctx = &hold,
    });
    defer a.free(result.stdout);
    defer a.free(result.stderr);
    try std.testing.expectEqualStrings("held", result.stdout);
    try std.testing.expectEqual(@as(i32, 0), result.exit_code);
    const waits = hold.log.recorded();
    try std.testing.expect(waits.len >= ExitHold.RELEASE_AFTER_WAITS);
    try std.testing.expectEqualSlices(c_int, &.{ 1, 2, 4, 8, 16, 32, 64, 100, 100 }, waits[0..ExitHold.RELEASE_AFTER_WAITS]);
    for (waits[ExitHold.RELEASE_AFTER_WAITS..]) |wait_ms| try std.testing.expectEqual(@as(c_int, 100), wait_ms);
}

test "capture: a timeout stops a child that closed its pipes and keeps running" {
    if (is_windows or !procSpawnTestsEnabled()) return error.SkipZigTest;
    var log: ExitWaitLog = .{};
    test_exit_wait_log = &log;
    defer test_exit_wait_log = null;
    const began = nowMs();
    try std.testing.expectError(error.Timeout, capture(
        &.{ "/bin/sh", "-c", "exec >&- 2>&-; exec sleep 30", null },
        std.testing.allocator,
        .{ .timeout_ms = 400 },
    ));
    const elapsed = nowMs() - began;
    try std.testing.expect(log.len > 0);
    try std.testing.expect(elapsed >= 400);
    try std.testing.expect(elapsed < 5000);
    var status: c_int = 0;
    try std.testing.expectEqual(@as(c_int, -1), std.c.waitpid(-1, &status, std.c.W.NOHANG));
    try std.testing.expect(pfs.lastErrnoIs(.CHILD));
}

test "spawnPipes 双向 echo（写 stdin 读回 stdout）" {
    if (!procSpawnTestsEnabled()) return error.SkipZigTest;
    const argv: []const ?[*:0]const u8 = if (is_windows)
        &.{ "cmd.exe", "/c", "more", null }
    else
        &.{ "/bin/sh", "-c", "cat", null };
    var child = try spawnPipes(argv, true, null);
    const msg = "ping-pong-99\n";
    _ = child.write(msg);
    child.closeStdin(); // EOF → cat/more 回显后退出
    var buf: [128]u8 = undefined;
    var total: usize = 0;
    while (total < buf.len) {
        const n = child.read(buf[total..]);
        if (n <= 0) break;
        total += @intCast(n);
    }
    child.closeStdout();
    child.terminate();
    try std.testing.expect(std.mem.indexOf(u8, buf[0..total], "ping-pong-99") != null);
}

test "PipeChild.terminate kills TERM-ignoring descendants after the leader exits" {
    if (is_windows or !procSpawnTestsEnabled()) return error.SkipZigTest;
    var child = try spawnPipes(&.{ "/bin/sh", "-c", "sh -c 'trap \"\" TERM; printf ready; sleep 10' & read line; exit 0", null }, true, null);
    defer child.closeStdout();
    var terminated = false;
    defer if (!terminated) child.terminate();
    defer child.closeStdin();
    try std.testing.expect(child.pollReadable(2000));
    var ready: [5]u8 = undefined;
    var total: usize = 0;
    while (total < ready.len) {
        try std.testing.expect(child.pollReadable(2000));
        const n = child.read(ready[total..]);
        try std.testing.expect(n > 0);
        total += @intCast(n);
    }
    try std.testing.expectEqualStrings("ready", &ready);
    try std.testing.expectEqual(@as(isize, 5), child.write("exit\n"));
    child.terminate();
    terminated = true;
    try std.testing.expect(child.pollReadable(2000));
    var buf: [1]u8 = undefined;
    try std.testing.expectEqual(@as(isize, 0), child.read(&buf));
    var status: c_int = 0;
    try std.testing.expectEqual(@as(std.c.pid_t, -1), std.c.waitpid(child.proc, &status, 1));
    try std.testing.expect(std.c.errno(-1) == .CHILD);
}

fn readPipeChildExactly(child: *const PipeChild, out: []u8) !void {
    var total: usize = 0;
    while (total < out.len) {
        try std.testing.expect(child.pollReadable(2000));
        const n = child.read(out[total..]);
        try std.testing.expect(n > 0);
        total += @intCast(n);
    }
}

test "PipeChild.terminate: signals without SA_RESTART do not cut the TERM grace short" {
    if (is_windows or !procSpawnTestsEnabled()) return error.SkipZigTest;
    var child = try spawnPipes(&.{ "/bin/sh", "-c", "trap '' TERM; printf ready; sleep 10", null }, true, null);
    defer child.closeStdout();
    defer child.closeStdin();
    var terminated = false;
    defer if (!terminated) child.terminate();
    var ready: [5]u8 = undefined;
    try readPipeChildExactly(&child, &ready);
    try std.testing.expectEqualStrings("ready", &ready);
    var storm = SignalStorm{ .target = std.c.pthread_self() };
    try storm.start();
    const began = nowMs();
    child.terminate();
    const elapsed = nowMs() - began;
    storm.finish();
    terminated = true;
    try std.testing.expect(storm.sent >= 5);
    try std.testing.expect(elapsed >= PIPE_TERMINATE_GRACE_MS - 1);
}

test "PipeChild.killGroup: signals without SA_RESTART do not cut the TERM grace short" {
    if (is_windows or !procSpawnTestsEnabled()) return error.SkipZigTest;
    var child = try spawnPipes(&.{ "/bin/sh", "-c", "trap '' TERM; printf ready; sleep 10", null }, true, null);
    defer child.closeStdout();
    defer child.closeStdin();
    var ready: [5]u8 = undefined;
    try readPipeChildExactly(&child, &ready);
    var storm = SignalStorm{ .target = std.c.pthread_self() };
    try storm.start();
    const began = nowMs();
    child.killGroup();
    const elapsed = nowMs() - began;
    storm.finish();
    const deadline = nowMs() + 2000;
    while (child.tryWait() == .running and nowMs() < deadline) psync.sleepMs(5);
    try std.testing.expect(storm.sent >= 1);
    try std.testing.expect(elapsed >= GROUP_KILL_GRACE_MS - 1);
}

test "killJob: signals without SA_RESTART do not cut the TERM grace short" {
    if (is_windows or !procSpawnTestsEnabled()) return error.SkipZigTest;
    const devnull = std.c.open("/dev/null", .{ .ACCMODE = .WRONLY });
    try std.testing.expect(devnull >= 0);
    defer _ = std.c.close(devnull);
    const proc = try spawnToFiles(&.{ "/bin/sh", "-c", "trap '' TERM; sleep 10", null }, devnull, devnull, null);
    var storm = SignalStorm{ .target = std.c.pthread_self() };
    try storm.start();
    const began = nowMs();
    killJob(proc);
    const elapsed = nowMs() - began;
    storm.finish();
    reapBlocking(proc);
    try std.testing.expect(storm.sent >= 5);
    try std.testing.expect(elapsed >= KILL_GRACE_MS - 1);
}

test "openPipeCloexec marks both ends close-on-exec" {
    if (is_windows) return error.SkipZigTest;
    serialLock();
    defer serialUnlock();
    var fds: [2]std.c.fd_t = undefined;
    try std.testing.expect(openPipeCloexec(&fds));
    defer closePair(fds);
    for (fds) |fd| try std.testing.expect(std.c.fcntl(fd, std.c.F.GETFD) & std.c.FD_CLOEXEC != 0);
}

const CountingSpawnLock = struct {
    var locks = std.atomic.Value(u32).init(0);
    var unlocks = std.atomic.Value(u32).init(0);

    fn lock() callconv(.c) void {
        _ = locks.fetchAdd(1, .monotonic);
        localSpawnSerialLock();
    }

    fn unlock() callconv(.c) void {
        _ = unlocks.fetchAdd(1, .monotonic);
        localSpawnSerialUnlock();
    }

    const hook: SpawnLock = .{ .lock = lock, .unlock = unlock };
};

test "a shared spawn lock serializes forkSerialLock and capture instead of the local one" {
    shareSpawnLock(&CountingSpawnLock.hook);
    defer stopSharingSpawnLockForTest();
    shareSpawnLock(&CountingSpawnLock.hook);
    const locks_before = CountingSpawnLock.locks.load(.monotonic);
    const unlocks_before = CountingSpawnLock.unlocks.load(.monotonic);
    forkSerialLock();
    forkSerialUnlock();
    try std.testing.expectEqual(locks_before + 1, CountingSpawnLock.locks.load(.monotonic));
    try std.testing.expectEqual(unlocks_before + 1, CountingSpawnLock.unlocks.load(.monotonic));
    if (!procSpawnTestsEnabled()) return;
    const a = std.testing.allocator;
    const argv: []const ?[*:0]const u8 = if (is_windows)
        &.{ "cmd.exe", "/c", "echo shared", null }
    else
        &.{ "/bin/sh", "-c", "echo shared", null };
    const r = try capture(argv, a, .{ .timeout_ms = 10_000 });
    defer a.free(r.stdout);
    defer a.free(r.stderr);
    try std.testing.expectEqual(@as(i32, 0), r.exit_code);
    try std.testing.expectEqual(locks_before + 2, CountingSpawnLock.locks.load(.monotonic));
    try std.testing.expectEqual(unlocks_before + 2, CountingSpawnLock.unlocks.load(.monotonic));
}

test "spawnPipes: a later spawn does not inherit the parent's ends" {
    // The parent's ends used to be inheritable for the child's whole life:
    // every later fork+exec (another MCP server, the TinyKG service, a Bash
    // job) held the server's stdin write end, so closing it never reached the
    // server, and a killed metacodes left the server running for as long as
    // that sibling lived.
    if (is_windows or !procSpawnTestsEnabled()) return error.SkipZigTest;
    var server = try spawnPipes(&.{ "/bin/cat", null }, true, null);
    defer server.terminate();
    var sibling = try spawnPipes(&.{ "/bin/sleep", "10", null }, true, null);
    defer {
        sibling.closeStdin();
        sibling.closeStdout();
        sibling.terminate();
    }
    server.closeStdin();
    // cat exits on EOF, and its stdout then reads as EOF too.
    try std.testing.expect(server.pollReadable(3000));
    var buf: [16]u8 = undefined;
    try std.testing.expectEqual(@as(isize, 0), server.read(&buf));
    server.closeStdout();
}

const CaptureThread = struct {
    argv: []const ?[*:0]const u8,
    stdin_data: []const u8,
    result: CaptureError!Captured = error.SpawnFailed,

    fn run(self: *CaptureThread) void {
        self.result = capture(self.argv, std.testing.allocator, .{ .timeout_ms = 4000, .stdin_data = self.stdin_data });
    }
};

test "capture: a spawn while stdin is being fed does not inherit its write end" {
    // capture holds the stdin write end until it has written `stdin_data`. A
    // spawn on another thread in that window used to inherit it, and the
    // capture child then waited for an EOF that came only when the sibling
    // exited: a hook, formal kernel or plugin call hung behind an unrelated
    // background job.
    if (is_windows or !procSpawnTestsEnabled()) return error.SkipZigTest;
    const a = std.testing.allocator;
    var marker_buf: [256]u8 = undefined;
    const marker = try testScratchPath(a, &marker_buf, "capture-stdin-started");
    _ = std.c.unlink(marker.ptr);
    defer _ = std.c.unlink(marker.ptr);
    // More than a pipe buffer, so capture is still writing while the child
    // sleeps; the child marks that it is running before it reads anything.
    const input = try a.alloc(u8, 256 * 1024);
    defer a.free(input);
    @memset(input, 'x');
    var job = CaptureThread{
        .argv = &.{ "/bin/sh", "-c", "touch \"$0\"; sleep 1; cat >/dev/null; echo done", marker.ptr, null },
        .stdin_data = input,
    };
    const thread = try std.Thread.spawn(.{}, CaptureThread.run, .{&job});
    var waited: u32 = 0;
    while (std.c.access(marker.ptr, 0) != 0) : (waited += 1) {
        if (waited >= 500) break;
        const req = std.c.timespec{ .sec = 0, .nsec = 10 * std.time.ns_per_ms };
        var rem: std.c.timespec = undefined;
        _ = std.c.nanosleep(&req, &rem);
    }
    const marked = std.c.access(marker.ptr, 0) == 0;
    // The capture child is running, so capture now holds its stdin write end.
    var sibling = spawnPipes(&.{ "/bin/sleep", "8", null }, true, null);
    thread.join();
    if (sibling) |*child| {
        child.closeStdin();
        child.closeStdout();
        child.terminate();
    } else |_| {}
    try std.testing.expect(marked);
    _ = try sibling;
    const captured = try job.result;
    defer a.free(captured.stdout);
    defer a.free(captured.stderr);
    try std.testing.expect(std.mem.indexOf(u8, captured.stdout, "done") != null);
}

test "runInherit 返回 exit code" {
    if (!procSpawnTestsEnabled()) return error.SkipZigTest;
    const argv: []const ?[*:0]const u8 = if (is_windows)
        &.{ "cmd.exe", "/c", "exit 7", null }
    else
        &.{ "/bin/sh", "-c", "exit 7", null };
    try std.testing.expectEqual(@as(i32, 7), try runInherit(argv, true));
}

test "spawnDetached 不阻塞不报错" {
    if (!procSpawnTestsEnabled()) return error.SkipZigTest;
    const argv: []const ?[*:0]const u8 = if (is_windows)
        &.{ "cmd.exe", "/c", "exit 0", null }
    else
        &.{ "/bin/sh", "-c", "true", null };
    try spawnDetached(argv, true);
}

test "spawnService: the service writes to the log, has no terminal, outlives the call; a missing program is reported" {
    if (is_windows or !procSpawnTestsEnabled()) return error.SkipZigTest;
    const a = std.testing.allocator;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const log_path = try testScratchPath(a, &path_buf, "service.log");
    _ = std.c.unlink(log_path.ptr);
    defer _ = std.c.unlink(log_path.ptr);
    const log_fd = std.c.open(log_path.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true }, @as(std.c.mode_t, 0o600));
    try std.testing.expect(log_fd >= 0);
    // The service reads stdin (null device: immediate EOF), reports whether it
    // still has a controlling terminal, and is still running when we return.
    const argv: []const ?[*:0]const u8 = &.{ "/bin/sh", "-c", "read x; echo stdin=$?; (exec 3</dev/tty) 2>/dev/null && echo tty=yes || echo tty=no; sleep 0.3; echo done", null };
    try spawnService(argv, log_fd);
    _ = std.c.close(log_fd);
    var waited: u32 = 0;
    var contents: []u8 = &.{};
    defer a.free(contents);
    while (waited < 50) : (waited += 1) {
        a.free(contents);
        contents = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, log_path, a, .limited(4096));
        if (std.mem.indexOf(u8, contents, "done") != null) break;
        std.Io.sleep(std.testing.io, .fromMilliseconds(100), .awake) catch {};
    }
    try std.testing.expect(std.mem.indexOf(u8, contents, "stdin=1") != null);
    try std.testing.expect(std.mem.indexOf(u8, contents, "tty=no") != null);
    try std.testing.expect(std.mem.indexOf(u8, contents, "done") != null);

    const bad: []const ?[*:0]const u8 = &.{ "/metacodes-no-such-program", null };
    const null_fd = std.c.open("/dev/null", .{ .ACCMODE = .WRONLY }, @as(std.c.mode_t, 0));
    defer _ = std.c.close(null_fd);
    try std.testing.expectError(error.ChildExecFailed, spawnService(bad, null_fd));
    try std.testing.expectEqual(SpawnStep.exec, (takeLastSpawnFailure() orelse return error.TestExpectedSpawnFailure).step);
}

test "a file handed to a child as its output is written each time, also when the same one is handed on again" {
    if (!procSpawnTestsEnabled()) return error.SkipZigTest;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = dir_buf[0..try tmp.dir.realPath(std.testing.io, &dir_buf)];
    const path = try std.fmt.allocPrintSentinel(a, "{s}/output.log", .{dir}, 0);
    defer a.free(path);
    const fd = pfs.open(path.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true }, 0o600);
    try std.testing.expect(fd >= 0);
    defer pfs.close(fd);
    const as_output: []const ?[*:0]const u8 = if (is_windows) &.{ "cmd.exe", "/c", "echo standard output", null } else &.{ "/bin/sh", "-c", "echo standard output", null };
    const as_errors: []const ?[*:0]const u8 = if (is_windows) &.{ "cmd.exe", "/c", "echo standard error 1>&2", null } else &.{ "/bin/sh", "-c", "echo standard error 1>&2", null };
    for (0..2) |_| {
        const writer = try spawnToFiles(as_output, fd, fd, null);
        while (reapNonblock(writer) == .running) psync.sleepMs(5);
        if (is_windows) reapBlocking(writer);
        var child = try spawnPipesWith(as_errors, .{ .inherit_env = true, .stderr_fd = fd });
        defer child.terminate();
        child.closeStdin();
        while (child.tryWait() == .running) psync.sleepMs(5);
        child.closeStdout();
    }
    const written = try tmp.dir.readFileAlloc(std.testing.io, "output.log", a, .limited(4096));
    defer a.free(written);
    for ([_][]const u8{ "standard output", "standard error" }) |line| try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, written, line));
}

test "spawnService Windows allow-list does not retain caller pipe handles" {
    if (!is_windows or !procSpawnTestsEnabled()) return error.SkipZigTest;

    // Keep an unrelated inheritable write end open while spawnService creates
    // a long-lived child.  Before PROC_THREAD_ATTRIBUTE_HANDLE_LIST was used,
    // that child retained the write end and the parent could not observe EOF.
    var probe_rd: win.HANDLE = undefined;
    var probe_wr: win.HANDLE = undefined;
    var sa = win.SECURITY_ATTRIBUTES{ .nLength = @sizeOf(win.SECURITY_ATTRIBUTES), .lpSecurityDescriptor = null, .bInheritHandle = @enumFromInt(1) };
    try std.testing.expect(CreatePipe(&probe_rd, &probe_wr, &sa, 0) != 0);
    defer win.CloseHandle(probe_rd);
    try std.testing.expect(SetHandleInformation(probe_rd, HANDLE_FLAG_INHERIT, 0) != 0);

    // NUL is a fixed ASCII device path and is safe to open through the CRT;
    // spawnService consumes the fd through _get_osfhandle on Windows.
    const nul_path = std.unicode.utf8ToUtf16LeStringLiteral("NUL");
    const log_fd = _wopen(nul_path, 0x0001);
    try std.testing.expect(log_fd >= 0);
    defer pfs.close(log_fd);
    const argv: []const ?[*:0]const u8 = &.{ "cmd.exe", "/c", "ping -n 10 127.0.0.1 >NUL", null };
    try spawnService(argv, log_fd);

    // Closing our copy should immediately break the read side while the
    // service remains alive.  PeekNamedPipe reports failure for a broken pipe;
    // success with zero bytes means another process still owns the write end.
    win.CloseHandle(probe_wr);
    var available: win.DWORD = 0;
    try std.testing.expect(PeekNamedPipe(probe_rd, null, 0, null, &available, null) == 0);
}

var service_log_path: [:0]const u8 = "";
var service_ran_before_creator_returned = false;

fn awaitServiceOutput(_: win.HANDLE) void {
    var polls: usize = 0;
    while (polls < 500) : (polls += 1) {
        const bytes = std.Io.Dir.cwd().readFileAlloc(std.testing.io, service_log_path, std.testing.allocator, .limited(64)) catch &.{};
        defer std.testing.allocator.free(bytes);
        if (std.mem.indexOf(u8, bytes, "running") != null) {
            service_ran_before_creator_returned = true;
            return;
        }
        Sleep(20);
    }
}

test "spawnService Windows: the service runs from the moment it is created, so a creator that dies right then cannot leave it suspended" {
    if (!is_windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = dir_buf[0..try tmp.dir.realPath(std.testing.io, &dir_buf)];
    service_log_path = try std.fmt.allocPrintSentinel(std.testing.allocator, "{s}/service.log", .{dir}, 0);
    defer std.testing.allocator.free(service_log_path);
    const log_fd = pfs.open(service_log_path.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o600);
    try std.testing.expect(log_fd >= 0);
    defer pfs.close(log_fd);
    service_ran_before_creator_returned = false;
    test_after_service_created = awaitServiceOutput;
    defer test_after_service_created = null;
    const argv: []const ?[*:0]const u8 = &.{ "cmd.exe", "/c", "echo running", null };
    try spawnService(argv, log_fd);
    try std.testing.expect(service_ran_before_creator_returned);
}

test "spawnService POSIX: the service keeps none of the caller's inherited descriptors" {
    if (is_windows or !procSpawnTestsEnabled()) return error.SkipZigTest;

    // A pipe without close-on-exec, as a shell hands its process substitution
    // (`2> >(tee …)`) to metacodes. An autostarted kgd used to keep the write
    // end, so the reader never saw EOF while the service ran.
    var probe: [2]std.c.fd_t = undefined;
    try std.testing.expect(std.c.pipe(&probe) == 0);
    defer _ = std.c.close(probe[0]);
    try std.testing.expect(probe[1] > 2);

    const null_fd = std.c.open("/dev/null", .{ .ACCMODE = .WRONLY }, @as(std.c.mode_t, 0));
    try std.testing.expect(null_fd >= 0);
    defer _ = std.c.close(null_fd);
    const argv: []const ?[*:0]const u8 = &.{ "/bin/sh", "-c", "sleep 5", null };
    try spawnService(argv, null_fd);

    // Our write end is the only one left: the read end reports hangup now,
    // seconds before the service exits.
    _ = std.c.close(probe[1]);
    var pfd = [_]std.c.pollfd{.{ .fd = probe[0], .events = std.c.POLL.IN, .revents = 0 }};
    try std.testing.expectEqual(@as(c_int, 1), std.c.poll(&pfd, 1, 2000));
    var byte: [1]u8 = undefined;
    try std.testing.expectEqual(@as(isize, 0), std.c.read(probe[0], &byte, 1));
}

test "buildWindowsCmdline quoting" {
    const a = std.testing.allocator;
    const argv: []const ?[*:0]const u8 = &.{ "prog", "a b", "c\"d", null };
    const w = try buildWindowsCmdline(a, argv);
    defer a.free(w);
    const u8out = try std.unicode.utf16LeToUtf8Alloc(a, w);
    defer a.free(u8out);
    try std.testing.expectEqualStrings("prog \"a b\" \"c\\\"d\"", u8out);
}

test "buildWindowsCmdline: env 前缀剥离 + argv0 正斜杠归一(非 argv0 参数不动)" {
    const a = std.testing.allocator;
    const argv: []const ?[*:0]const u8 = &.{ "/usr/bin/env", "zig-out/bin/tool", "arg/with/slash", null };
    const w = try buildWindowsCmdline(a, argv);
    defer a.free(w);
    const u8out = try std.unicode.utf16LeToUtf8Alloc(a, w);
    defer a.free(u8out);
    try std.testing.expectEqualStrings("zig-out\\bin\\tool arg/with/slash", u8out);
}

test "spawnToFiles: 子进程 stdin 是 /dev/null,不继承父进程的 fd 0(读 stdin 的命令立即 EOF)" {
    // 落盘作业跑在自己的进程组里;若继承控制终端当 stdin,`ssh`(不带 -n)这类读 stdin 的命令
    // 一读就 SIGTTIN 停成 T 态,永远不退出(2026-09-23:8 个 ssh 僵尸)。副本里把 fd 0 换成一根
    // 永不关闭写端的管道:子进程若继承它,`cat` 永远读不到 EOF;接了 /dev/null 则立即结束。
    if (is_windows or !procSpawnTestsEnabled()) return error.SkipZigTest;
    var result_pipe: [2]std.c.fd_t = undefined;
    try std.testing.expect(std.c.pipe(&result_pipe) == 0);
    const helper = std.c.fork();
    try std.testing.expect(helper >= 0);
    if (helper == 0) {
        _ = std.c.close(result_pipe[0]);
        var hang: [2]std.c.fd_t = undefined;
        if (std.c.pipe(&hang) != 0) reportAndExit(result_pipe[1], "pipe-failed");
        _ = std.c.dup2(hang[0], 0); // 写端 hang[1] 故意不关:继承者会永远阻塞
        var out: [2]std.c.fd_t = undefined;
        if (std.c.pipe(&out) != 0) reportAndExit(result_pipe[1], "pipe-failed");
        const argv: []const ?[*:0]const u8 = &.{ "/bin/sh", "-c", "cat; if [ /dev/fd/0 -ef /dev/null ]; then echo stdin-is-devnull; else echo stdin-other; fi", null };
        const proc = spawnToFiles(argv, out[1], out[1], null) catch reportAndExit(result_pipe[1], "spawn-error");
        _ = std.c.close(out[1]);
        const deadline = nowMs() + 5_000;
        var exited = false;
        while (nowMs() < deadline) {
            switch (reapNonblock(proc)) {
                .exited => {
                    exited = true;
                    break;
                },
                .running => {
                    const req = std.c.timespec{ .sec = 0, .nsec = 20_000_000 };
                    var rem: std.c.timespec = undefined;
                    _ = std.c.nanosleep(&req, &rem);
                },
            }
        }
        if (!exited) {
            killJob(proc);
            reapBlocking(proc);
            reportAndExit(result_pipe[1], "child-hung-on-inherited-stdin");
        }
        var buf: [128]u8 = undefined;
        reportAndExit(result_pipe[1], readHelperReport(out[0], &buf));
    }
    _ = std.c.close(result_pipe[1]);
    var buf: [128]u8 = undefined;
    const got = readHelperReport(result_pipe[0], &buf);
    _ = std.c.close(result_pipe[0]);
    var st: c_int = 0;
    _ = std.c.waitpid(helper, &st, 0);
    try std.testing.expectEqualStrings("stdin-is-devnull\n", got);
}

pub fn ntStatusCrashCode(os_tag: std.Target.Os.Tag, exit_code: i32) ?u32 {
    if (os_tag != .windows) return null;
    const raw: u32 = @bitCast(exit_code);
    const ntstatus_severity_and_reserved_n_mask: u32 = 0xD0000000;
    const ntstatus_error_severity_with_reserved_n_clear: u32 = 0xC0000000;
    if (raw & ntstatus_severity_and_reserved_n_mask == ntstatus_error_severity_with_reserved_n_clear) return raw;
    return null;
}

const windows_crash_field_prefix = ",\"shell_crash\":\"";
const windows_crash_field_suffix = "\"";
const windows_crash_text_prefix = "Shell/process exited with NTSTATUS 0x";
const windows_crash_text_suffix = "; shell crash, not command exit.";
const windows_crash_text_bytes = windows_crash_text_prefix.len + 8 + windows_crash_text_suffix.len;
pub const WINDOWS_CRASH_FIELD_BYTES: usize = windows_crash_field_prefix.len + windows_crash_text_bytes + windows_crash_field_suffix.len;

pub fn windowsCrashText(buf: []u8, os_tag: std.Target.Os.Tag, exit_code: i32) ?[]const u8 {
    const raw = ntStatusCrashCode(os_tag, exit_code) orelse return null;
    return std.fmt.bufPrint(buf, windows_crash_text_prefix ++ "{X:0>8}" ++ windows_crash_text_suffix, .{raw}) catch unreachable;
}

pub fn writeWindowsCrashField(writer: *std.Io.Writer, os_tag: std.Target.Os.Tag, exit_code: i32) !void {
    var buf: [windows_crash_text_bytes]u8 = undefined;
    const crash_text = windowsCrashText(&buf, os_tag, exit_code) orelse return;
    try writer.writeAll(windows_crash_field_prefix);
    try writer.writeAll(crash_text);
    try writer.writeAll(windows_crash_field_suffix);
}

test "ntStatusCrashCode recognizes Windows NTSTATUS crash codes only on Windows" {
    try std.testing.expectEqual(@as(?u32, 0xC0000005), ntStatusCrashCode(.windows, -1073741819));
    try std.testing.expectEqual(@as(?u32, 0xC0000000), ntStatusCrashCode(.windows, -1073741824));
    try std.testing.expectEqual(@as(?u32, 0xC0000409), ntStatusCrashCode(.windows, @bitCast(@as(u32, 0xC0000409))));
    try std.testing.expectEqual(@as(?u32, 0xC000013A), ntStatusCrashCode(.windows, @bitCast(@as(u32, 0xC000013A))));
    try std.testing.expectEqual(@as(?u32, 0xE06D7363), ntStatusCrashCode(.windows, @bitCast(@as(u32, 0xE06D7363))));
    try std.testing.expectEqual(@as(?u32, 0xE0434352), ntStatusCrashCode(.windows, @bitCast(@as(u32, 0xE0434352))));
    try std.testing.expectEqual(@as(?u32, null), ntStatusCrashCode(.windows, -1));
    try std.testing.expectEqual(@as(?u32, null), ntStatusCrashCode(.windows, -2));
    try std.testing.expectEqual(@as(?u32, null), ntStatusCrashCode(.windows, -196608));
    try std.testing.expectEqual(@as(?u32, null), ntStatusCrashCode(.windows, @bitCast(@as(u32, 0x80000003))));
    try std.testing.expectEqual(@as(?u32, null), ntStatusCrashCode(.windows, @bitCast(@as(u32, 0xD0000005))));
    try std.testing.expectEqual(@as(?u32, null), ntStatusCrashCode(.windows, 255));
    try std.testing.expectEqual(@as(?u32, null), ntStatusCrashCode(.windows, 256));
    try std.testing.expectEqual(@as(?u32, null), ntStatusCrashCode(.windows, 259));
    try std.testing.expectEqual(@as(?u32, null), ntStatusCrashCode(.windows, 0));
    try std.testing.expectEqual(@as(?u32, null), ntStatusCrashCode(.windows, 1));
    try std.testing.expectEqual(@as(?u32, null), ntStatusCrashCode(.windows, 127));
    try std.testing.expectEqual(@as(?u32, null), ntStatusCrashCode(.windows, std.math.maxInt(i32)));
    try std.testing.expectEqual(@as(?u32, null), ntStatusCrashCode(.linux, -1073741819));
    try std.testing.expectEqual(@as(?u32, null), ntStatusCrashCode(.macos, -1073741819));
    try std.testing.expectEqual(@as(?u32, null), ntStatusCrashCode(.linux, -1));
    try std.testing.expectEqual(@as(?u32, null), ntStatusCrashCode(.macos, -196608));
    try std.testing.expectEqual(@as(usize, 94), WINDOWS_CRASH_FIELD_BYTES);

    var aw: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    try writeWindowsCrashField(&aw.writer, .windows, -1073741819);
    try std.testing.expectEqualStrings(
        ",\"shell_crash\":\"Shell/process exited with NTSTATUS 0xC0000005; shell crash, not command exit.\"",
        aw.written(),
    );
    try std.testing.expectEqual(WINDOWS_CRASH_FIELD_BYTES, aw.written().len);

    aw.clearRetainingCapacity();
    try writeWindowsCrashField(&aw.writer, .macos, -1073741819);
    try std.testing.expectEqual(@as(usize, 0), aw.written().len);
    try writeWindowsCrashField(&aw.writer, .windows, 1);
    try std.testing.expectEqual(@as(usize, 0), aw.written().len);
    try writeWindowsCrashField(&aw.writer, .windows, -1);
    try std.testing.expectEqual(@as(usize, 0), aw.written().len);
    try writeWindowsCrashField(&aw.writer, .windows, -196608);
    try std.testing.expectEqual(@as(usize, 0), aw.written().len);
}

test "Windows crash text uses the existing NTSTATUS decision on every host" {
    var buf: [128]u8 = undefined;
    const cases = [_]struct { os_tag: std.Target.Os.Tag, code: i32, expected: []const u8 }{
        .{ .os_tag = .windows, .code = -1073741819, .expected = "Shell/process exited with NTSTATUS 0xC0000005; shell crash, not command exit." },
        .{ .os_tag = .windows, .code = -1, .expected = "" },
        .{ .os_tag = .windows, .code = @bitCast(@as(u32, 0x80000003)), .expected = "" },
        .{ .os_tag = .windows, .code = 0, .expected = "" },
        .{ .os_tag = .windows, .code = 1, .expected = "" },
        .{ .os_tag = .macos, .code = -1073741819, .expected = "" },
        .{ .os_tag = .linux, .code = -1073741819, .expected = "" },
    };
    for (cases) |case| {
        const actual: ?[]const u8 = if (comptime @hasDecl(@This(), "windowsCrashText")) @field(@This(), "windowsCrashText")(&buf, case.os_tag, case.code) else null;
        try std.testing.expectEqualStrings(case.expected, actual orelse "");
    }
}

test "SpawnFailure.describeCode renders secret-safe Windows batch rejection diagnostics" {
    const failure = SpawnFailure{
        .step = .exec,
        .code = 87,
        .batch_rejection = .{ .forbidden_char = .{
            .source = .{ .argv = 1 },
            .category = .shell_metacharacter,
        } },
    };
    var wide_buf: [256]u8 = undefined;
    const wide_msg = failure.describeCode(&wide_buf);
    try std.testing.expect(std.mem.indexOf(u8, wide_msg, "argv[1]") != null);
    try std.testing.expect(std.mem.indexOf(u8, wide_msg, "shell metacharacter") != null);

    var narrow_buf: [32]u8 = undefined;
    const narrow_msg = failure.describeCode(&narrow_buf);
    try std.testing.expect(std.mem.indexOf(u8, narrow_msg, "argv[1]") != null);
    try std.testing.expect(std.mem.indexOf(u8, narrow_msg, "shell metacharacter") != null);
}

test "PipeChild handle lifecycle allows tryWait followed by killGroup and repeated terminate/close" {
    if (!procSpawnTestsEnabled()) return error.SkipZigTest;
    const argv: []const ?[*:0]const u8 = if (is_windows)
        &.{ "cmd.exe", "/c", "echo ok", null }
    else
        &.{ "/bin/sh", "-c", "echo ok", null };
    var child = try spawnPipes(argv, true, null);
    defer child.terminate();
    defer child.closeStdout();
    child.closeStdin();
    child.closeStdin();
    const deadline = nowMs() + 5000;
    while (child.tryWait() == .running and nowMs() < deadline) psync.sleepMs(10);
    const second_wait = child.tryWait();
    switch (second_wait) {
        .exited => |code| try std.testing.expectEqual(@as(i32, 0), code),
        .running => return error.TestUnexpectedResult,
    }
    child.killGroup();
    child.closeStdout();
    child.closeStdout();
    child.terminate();
    child.terminate();
}

test "PipeChild.killGroup kills surviving descendants once after tryWait and sends no signal on repeat or after terminate" {
    if (is_windows or !procSpawnTestsEnabled()) return error.SkipZigTest;

    var victim = try spawnPipes(&.{ "/bin/sh", "-c", "exec sleep 30", null }, true, null);
    defer {
        victim.closeStdin();
        victim.closeStdout();
        victim.terminate();
    }

    var leader = try spawnPipes(
        &.{ "/bin/sh", "-c", "sleep 30 </dev/null >/dev/null 2>&1 & echo $!; exit 0", null },
        true,
        null,
    );
    defer leader.closeStdout();
    leader.closeStdin();

    var pid_buf: [64]u8 = undefined;
    const pid_text = try readFirstPipeLine(&leader, &pid_buf, 5000);
    const desc_pid = try std.fmt.parseInt(std.c.pid_t, pid_text, 10);
    defer _ = std.c.kill(desc_pid, std.c.SIG.KILL);

    const reap_deadline = nowMs() + 5000;
    while (leader.tryWait() == .running and nowMs() < reap_deadline) psync.sleepMs(10);
    switch (leader.tryWait()) {
        .exited => |code| try std.testing.expectEqual(@as(i32, 0), code),
        .running => return error.TestUnexpectedResult,
    }
    try std.testing.expectEqual(@as(c_int, 0), std.c.kill(desc_pid, @enumFromInt(0)));

    leader.killGroup();
    const kill_deadline = nowMs() + 2000;
    while (std.c.kill(desc_pid, @enumFromInt(0)) == 0 and nowMs() < kill_deadline) psync.sleepMs(10);
    try std.testing.expect(std.c.kill(desc_pid, @enumFromInt(0)) != 0);

    const saved_leader_proc = leader.proc;
    leader.proc = victim.proc;
    defer leader.proc = saved_leader_proc;
    leader.killGroup();
    try std.testing.expectEqual(ReapStatus.running, victim.tryWait());

    var terminated_child = try spawnPipes(&.{ "/bin/sh", "-c", "exec sleep 30", null }, true, null);
    defer terminated_child.closeStdout();
    terminated_child.closeStdin();
    terminated_child.terminate();
    const saved_term_proc = terminated_child.proc;
    terminated_child.proc = victim.proc;
    defer terminated_child.proc = saved_term_proc;
    terminated_child.killGroup();
    try std.testing.expectEqual(ReapStatus.running, victim.tryWait());
}

fn readAllPipeStdout(alloc: std.mem.Allocator, child: *PipeChild, timeout_ms: i64) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    const deadline = nowMs() + timeout_ms;
    var chunk: [1024]u8 = undefined;
    while (nowMs() < deadline) {
        if (!child.pollReadable(100)) continue;
        const n = child.read(&chunk);
        if (n <= 0) break;
        try out.appendSlice(alloc, chunk[0..@intCast(n)]);
    }
    return out.toOwnedSlice(alloc);
}

fn readFirstPipeLine(child: *PipeChild, buf: []u8, timeout_ms: i64) ![]const u8 {
    const deadline = nowMs() + timeout_ms;
    var len: usize = 0;
    while (len < buf.len and nowMs() < deadline) {
        if (!child.pollReadable(100)) continue;
        var b: [1]u8 = undefined;
        const n = child.read(&b);
        if (n <= 0) break;
        if (b[0] == '\n') return std.mem.trim(u8, buf[0..len], " \r\t");
        buf[len] = b[0];
        len += 1;
    }
    return error.TestExpectedPidLine;
}

const PipeTreeReader = struct {
    child: *PipeChild,
    pid_buf: [64]u8 = undefined,
    pid_len: usize = 0,
    pid_ready: std.atomic.Value(bool) = .init(false),
    eof_seen: std.atomic.Value(bool) = .init(false),

    fn run(self: *PipeTreeReader) void {
        var line_done = false;
        var buf: [256]u8 = undefined;
        while (true) {
            const n = self.child.read(&buf);
            if (n <= 0) {
                self.eof_seen.store(true, .release);
                if (!line_done) self.pid_ready.store(true, .release);
                return;
            }
            if (!line_done) {
                for (buf[0..@intCast(n)]) |c| {
                    if (c == '\n') {
                        line_done = true;
                        self.pid_ready.store(true, .release);
                        break;
                    }
                    if (self.pid_len < self.pid_buf.len) {
                        self.pid_buf[self.pid_len] = c;
                        self.pid_len += 1;
                    }
                }
            }
        }
    }
};

test "Windows PipeChild keeps .cmd/.bat gated off by default until allow_batch_wrapper is enabled" {
    if (!is_windows or !procSpawnTestsEnabled()) return error.SkipZigTest;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "gated.cmd", .data = "@echo ran>ran.txt\r\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "gated.bat", .data = "@echo ran>ran.txt\r\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "script.vbs", .data = "" });

    for ([_][]const u8{ "gated.cmd", "gated.bat" }) |name| {
        const script_z = try std.fs.path.joinZ(a, &.{ root, name });
        defer a.free(script_z);
        try std.testing.expectError(error.ChildExecFailed, spawnPipes(&.{ script_z.ptr, null }, true, root));
        const failure = takeLastSpawnFailure() orelse return error.TestExpectedSpawnFailure;
        try std.testing.expectEqual(SpawnStep.exec, failure.step);
        try std.testing.expectEqual(@as(i32, @bitCast(ERROR_BAD_EXE_FORMAT)), failure.code);
    }

    const vbs_z = try std.fs.path.joinZ(a, &.{ root, "script.vbs" });
    defer a.free(vbs_z);
    try std.testing.expectError(
        error.ChildExecFailed,
        spawnPipesWith(&.{ vbs_z.ptr, null }, .{ .cwd = root, .allow_batch_wrapper = false }),
    );
    const vbs_off = takeLastSpawnFailure() orelse return error.TestExpectedSpawnFailure;
    try std.testing.expect(vbs_off.batch_rejection == null);

    try std.testing.expectError(
        error.ChildExecFailed,
        spawnPipesWith(&.{ vbs_z.ptr, null }, .{ .cwd = root, .allow_batch_wrapper = true }),
    );
    const vbs_on = takeLastSpawnFailure() orelse return error.TestExpectedSpawnFailure;
    try std.testing.expectEqual(
        windows_cmd.BatchCmdRejection.unsupported_extension,
        vbs_on.batch_rejection orelse return error.TestUnexpectedResult,
    );
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, "ran.txt", .{}));
}

test "unsupportedExeBatchRejection tags unsupported_extension only when allow_batch_wrapper is enabled" {
    try std.testing.expect(unsupportedExeBatchRejection(false) == null);
    const rej = unsupportedExeBatchRejection(true) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(windows_cmd.BatchCmdRejection.unsupported_extension, rej);
    var user_buf: [512]u8 = undefined;
    const msg = rej.formatUserFailureDetail(&user_buf);
    try std.testing.expect(std.mem.indexOf(u8, msg, "cannot be started directly") != null);
    try std.testing.expect(std.mem.indexOf(u8, msg, "`node`") != null);
}

test "Windows PipeChild hardened .cmd launch blocks injection and CWD trojans while preserving complex and Unicode arguments" {
    if (!is_windows or !procSpawnTestsEnabled()) return error.SkipZigTest;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];

    try tmp.dir.createDirPath(std.testing.io, "Program Files (x86)\\npm");
    try tmp.dir.createDirPath(std.testing.io, "trusted-bin");
    try tmp.dir.createDirPath(std.testing.io, "work");
    try tmp.dir.createDirPath(std.testing.io, "work\\张三\\目录 (1)");

    const busybox_bytes = try std.Io.Dir.cwd().readFileAlloc(
        std.testing.io,
        "vendor/busybox/bin/busybox-windows-x86_64.exe",
        a,
        .limited(16 * 1024 * 1024),
    );
    defer a.free(busybox_bytes);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "trusted-bin\\busybox-helper.exe", .data = busybox_bytes });

    const rg_rel = if (builtin.cpu.arch == .aarch64)
        "vendor/ripgrep/bin/rg-windows-aarch64.exe"
    else
        "vendor/ripgrep/bin/rg-windows-x86_64.exe";
    const rg_bytes = try std.Io.Dir.cwd().readFileAlloc(
        std.testing.io,
        rg_rel,
        a,
        .limited(16 * 1024 * 1024),
    );
    defer a.free(rg_bytes);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "trusted-bin\\rg_helper.exe", .data = rg_bytes });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "work\\张三\\目录 (1)\\probe.txt", .data = "unicode-path-ok\n" });

    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "work\\busybox-helper.cmd",
        .data = "@echo hijacked>\"%~dp0hijacked.txt\"\r\n@exit /b 99\r\n",
    });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "work\\rg_helper.cmd",
        .data = "@echo hijacked>\"%~dp0hijacked.txt\"\r\n@exit /b 99\r\n",
    });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "work\\bare-shim.cmd",
        .data = "@echo hijacked>\"%~dp0hijacked.txt\"\r\n@exit /b 99\r\n",
    });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "work\\cmd.cmd",
        .data = "@echo hijacked>\"%~dp0hijacked.txt\"\r\n@exit /b 99\r\n",
    });

    const shim_body =
        "@ECHO off\r\n" ++
        "GOTO start\r\n" ++
        ":find_dp0\r\n" ++
        "SET dp0=%~dp0\r\n" ++
        "EXIT /b\r\n" ++
        ":start\r\n" ++
        "SETLOCAL\r\n" ++
        "CALL :find_dp0\r\n" ++
        "IF EXIST \"%dp0%\\node.exe\" (\r\n" ++
        "  SET \"_prog=%dp0%\\node.exe\"\r\n" ++
        ") ELSE (\r\n" ++
        "  SET \"_prog=busybox-helper\"\r\n" ++
        "  SET PATHEXT=%PATHEXT:;.JS;=;%\r\n" ++
        ")\r\n" ++
        "endLocal & goto #_undefined_# 2>NUL || \"%_prog%\" printf -- \"<%%s>\\n\" %*\r\n";
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "Program Files (x86)\\npm\\echo-args.cmd", .data = shim_body });

    const delayed_body =
        "@ECHO off\r\n" ++
        "SETLOCAL EnableDelayedExpansion\r\n" ++
        "SET \"_prog=busybox-helper\"\r\n" ++
        "\"%_prog%\" printf -- \"<%%s>\\n\" %*\r\n";
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "Program Files (x86)\\npm\\echo-delayed.cmd", .data = delayed_body });

    const bare_shim_body =
        "@ECHO off\r\n" ++
        "\"%~dp0..\\..\\trusted-bin\\busybox-helper.exe\" printf -- \"bare-cmd-ok\"\r\n";
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "Program Files (x86)\\npm\\bare-shim.cmd", .data = bare_shim_body });

    const rg_shim_body =
        "@ECHO off\r\n" ++
        "SETLOCAL\r\n" ++
        "SET \"_prog=rg_helper\"\r\n" ++
        "\"%_prog%\" --no-filename %*\r\n";
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "Program Files (x86)\\npm\\run-rg.cmd", .data = rg_shim_body });

    const shim_path_z = try std.fs.path.joinZ(a, &.{ root, "Program Files (x86)", "npm", "echo-args.cmd" });
    defer a.free(shim_path_z);
    const delayed_path_z = try std.fs.path.joinZ(a, &.{ root, "Program Files (x86)", "npm", "echo-delayed.cmd" });
    defer a.free(delayed_path_z);
    const rg_shim_z = try std.fs.path.joinZ(a, &.{ root, "Program Files (x86)", "npm", "run-rg.cmd" });
    defer a.free(rg_shim_z);
    const npm_dir = try std.fs.path.join(a, &.{ root, "Program Files (x86)", "npm" });
    defer a.free(npm_dir);
    const trusted_bin = try std.fs.path.join(a, &.{ root, "trusted-bin" });
    defer a.free(trusted_bin);
    const work_dir = try std.fs.path.join(a, &.{ root, "work" });
    defer a.free(work_dir);
    const sentinel_path = try std.fs.path.join(a, &.{ work_dir, "sentinel.txt" });
    defer a.free(sentinel_path);
    const err_log_z = try std.fs.path.joinZ(a, &.{ root, "batch-stderr.log" });
    defer a.free(err_log_z);

    const sys_dir = try systemDirectoryWindows(a);
    defer a.free(sys_dir);
    const sys_root = std.fs.path.dirname(sys_dir) orelse "C:\\Windows";
    const sysroot_entry = try std.fmt.allocPrintSentinel(a, "SystemRoot={s}", .{sys_root}, 0);
    defer a.free(sysroot_entry);
    const path_entry = try std.fmt.allocPrintSentinel(a, "PATH={s};{s}", .{ trusted_bin, sys_dir }, 0);
    defer a.free(path_entry);
    const pathext_entry: [:0]const u8 = "PATHEXT=.COM;.EXE;.BAT;.CMD";
    const poisoned_cwd_zero: [:0]const u8 = "NoDefaultCurrentDirectoryInExePath=0";
    const poisoned_cwd_empty: [:0]const u8 = "NoDefaultCurrentDirectoryInExePath=";
    const comspec_poison = try std.fmt.allocPrintSentinel(a, "COMSPEC={s}\\cmd.cmd", .{work_dir}, 0);
    defer a.free(comspec_poison);
    const child_env = [_][:0]const u8{
        path_entry,
        pathext_entry,
        sysroot_entry,
        poisoned_cwd_zero,
        poisoned_cwd_empty,
        comspec_poison,
    };

    const amp_attack = try std.fmt.allocPrintSentinel(a, "safe & echo pwned > \"{s}\"", .{sentinel_path}, 0);
    defer a.free(amp_attack);
    const quote_attack = try std.fmt.allocPrintSentinel(a, "a\" & echo pwned > \"{s}\" & \"", .{sentinel_path}, 0);
    defer a.free(quote_attack);

    const attacks = [_][:0]const u8{
        amp_attack,
        "| echo pwned",
        "%TEMP%",
        "%CMDCMDLINE:~-1%",
        "!TEMP!",
        quote_attack,
        "line1\r\nline2",
        "--api-key=sk-LIVE-SECRET-98765&evil",
    };
    for (attacks) |attack| {
        for ([_][:0]const u8{ shim_path_z, delayed_path_z }) |script_z| {
            try std.testing.expectError(
                error.ChildExecFailed,
                spawnPipesWith(&.{ script_z.ptr, attack.ptr, null }, .{
                    .env = &child_env,
                    .cwd = work_dir,
                    .allow_batch_wrapper = true,
                }),
            );
            const failure = takeLastSpawnFailure() orelse return error.TestExpectedSpawnFailure;
            try std.testing.expectEqual(SpawnStep.exec, failure.step);
            try std.testing.expectEqual(@as(i32, @bitCast(ERROR_INVALID_PARAMETER)), failure.code);
            var diag_buf: [256]u8 = undefined;
            const diag = failure.describeCode(&diag_buf);
            try std.testing.expect(std.mem.indexOf(u8, diag, "argv[1]") != null);
            try std.testing.expect(std.mem.indexOf(u8, diag, "sk-LIVE-SECRET") == null);
            try std.testing.expect(std.mem.indexOf(u8, diag, "--api-key") == null);
        }
    }
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, "work\\sentinel.txt", .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, "work\\hijacked.txt", .{}));

    const trailing_slash_dir = try std.fmt.allocPrintSentinel(a, "{s}\\Program Files (x86)\\Workspace\\", .{root}, 0);
    defer a.free(trailing_slash_dir);
    for ([_][:0]const u8{ shim_path_z, delayed_path_z }) |script_z| {
        const err_fd = pfs.open(err_log_z.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o600);
        try std.testing.expect(err_fd >= 0);
        var err_fd_open = true;
        defer if (err_fd_open) pfs.close(err_fd);
        var child = try spawnPipesWith(
            &.{
                script_z.ptr,
                "--yes",
                "@scope/pkg@1.2.3",
                trailing_slash_dir.ptr,
                "",
                "http://127.0.0.1:8080/mcp",
                null,
            },
            .{
                .env = &child_env,
                .cwd = work_dir,
                .stderr_fd = err_fd,
                .allow_batch_wrapper = true,
            },
        );
        pfs.close(err_fd);
        err_fd_open = false;
        defer child.terminate();
        defer child.closeStdout();
        child.closeStdin();
        const stdout = try readAllPipeStdout(a, &child, 10_000);
        defer a.free(stdout);
        child.terminate();
        const normalized = try std.mem.replaceOwned(u8, a, stdout, "\r\n", "\n");
        defer a.free(normalized);
        const expected = try std.fmt.allocPrint(
            a,
            "<--yes>\n<@scope/pkg@1.2.3>\n<{s}>\n<>\n<http://127.0.0.1:8080/mcp>\n",
            .{trailing_slash_dir},
        );
        defer a.free(expected);
        if (!std.mem.eql(u8, expected, normalized)) {
            const err_bytes = tmp.dir.readFileAlloc(std.testing.io, "batch-stderr.log", a, .limited(64 * 1024)) catch "";
            defer if (err_bytes.len > 0) a.free(err_bytes);
            const hijacked = if (tmp.dir.access(std.testing.io, "work\\hijacked.txt", .{})) |_| true else |_| false;
            std.debug.print("batch test mismatch (hijacked={}): stderr={s}\n", .{ hijacked, err_bytes });
        }
        try std.testing.expectEqualStrings(expected, normalized);
        try std.testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, "work\\hijacked.txt", .{}));
    }

    {
        const rel_path_entry = try std.fmt.allocPrintSentinel(a, "PATH=.;{s};{s}", .{ npm_dir, sys_dir }, 0);
        defer a.free(rel_path_entry);
        const err_fd = pfs.open(err_log_z.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o600);
        try std.testing.expect(err_fd >= 0);
        var err_fd_open = true;
        defer if (err_fd_open) pfs.close(err_fd);
        var bare_cmd_child = try spawnPipesWith(
            &.{ "bare-shim", null },
            .{
                .env = &.{ rel_path_entry, pathext_entry, sysroot_entry },
                .cwd = work_dir,
                .stderr_fd = err_fd,
                .allow_batch_wrapper = true,
            },
        );
        pfs.close(err_fd);
        err_fd_open = false;
        defer bare_cmd_child.terminate();
        defer bare_cmd_child.closeStdout();
        bare_cmd_child.closeStdin();
        const bare_out = try readAllPipeStdout(a, &bare_cmd_child, 10_000);
        defer a.free(bare_out);
        bare_cmd_child.terminate();
        if (!std.mem.eql(u8, "bare-cmd-ok", bare_out)) {
            const err_bytes = tmp.dir.readFileAlloc(std.testing.io, "batch-stderr.log", a, .limited(64 * 1024)) catch "";
            defer if (err_bytes.len > 0) a.free(err_bytes);
            std.debug.print("bare batch test mismatch: stderr={s}\n", .{err_bytes});
        }
        try std.testing.expectEqualStrings("bare-cmd-ok", bare_out);
        try std.testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, "work\\hijacked.txt", .{}));
    }

    const unicode_probe_z = try std.fs.path.joinZ(a, &.{ work_dir, "张三", "目录 (1)", "probe.txt" });
    defer a.free(unicode_probe_z);
    {
        const err_fd = pfs.open(err_log_z.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o600);
        try std.testing.expect(err_fd >= 0);
        var err_fd_open = true;
        defer if (err_fd_open) pfs.close(err_fd);
        var rg_child = try spawnPipesWith(
            &.{ rg_shim_z.ptr, "unicode-path-ok", unicode_probe_z.ptr, null },
            .{
                .env = &child_env,
                .cwd = work_dir,
                .stderr_fd = err_fd,
                .allow_batch_wrapper = true,
            },
        );
        pfs.close(err_fd);
        err_fd_open = false;
        defer rg_child.terminate();
        defer rg_child.closeStdout();
        rg_child.closeStdin();
        const rg_out = try readAllPipeStdout(a, &rg_child, 10_000);
        defer a.free(rg_out);
        rg_child.terminate();
        const trimmed_rg = std.mem.trim(u8, rg_out, " \r\n");
        if (!std.mem.eql(u8, "unicode-path-ok", trimmed_rg)) {
            const err_bytes = tmp.dir.readFileAlloc(std.testing.io, "batch-stderr.log", a, .limited(64 * 1024)) catch "";
            defer if (err_bytes.len > 0) a.free(err_bytes);
            std.debug.print("rg batch test mismatch: stderr={s}\n", .{err_bytes});
        }
        try std.testing.expectEqualStrings("unicode-path-ok", trimmed_rg);
        try std.testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, "work\\hijacked.txt", .{}));
    }
}

test "Windows PipeChild Job Object kills entire .cmd process tree, unblocks reader join, prevents job inheritance, and fails closed" {
    if (!is_windows or !procSpawnTestsEnabled()) return error.SkipZigTest;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];

    const busybox_bytes = try std.Io.Dir.cwd().readFileAlloc(
        std.testing.io,
        "vendor/busybox/bin/busybox-windows-x86_64.exe",
        a,
        .limited(16 * 1024 * 1024),
    );
    defer a.free(busybox_bytes);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "busybox-sleeper.exe", .data = busybox_bytes });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "tree-hang.cmd",
        .data = "@\"%~dp0busybox-sleeper.exe\" sh -c \"echo $$; sleep 60; :\"\r\n",
    });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "leader-exits.cmd",
        .data = "@start /b \"\" \"%~dp0busybox-sleeper.exe\" sh -c \"echo $$; sleep 60; :\"\r\n@exit /b 0\r\n",
    });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "refused.cmd",
        .data = "@echo ran>\"%~dp0refused_ran.txt\"\r\n",
    });

    const tree_hang_z = try std.fs.path.joinZ(a, &.{ root, "tree-hang.cmd" });
    defer a.free(tree_hang_z);
    const leader_exits_z = try std.fs.path.joinZ(a, &.{ root, "leader-exits.cmd" });
    defer a.free(leader_exits_z);
    const refused_z = try std.fs.path.joinZ(a, &.{ root, "refused.cmd" });
    defer a.free(refused_z);
    const log_path_z = try std.fs.path.joinZ(a, &.{ root, "server.log" });
    defer a.free(log_path_z);

    {
        test_refuse_job_assignment = true;
        defer test_refuse_job_assignment = false;
        try std.testing.expectError(
            error.SpawnFailed,
            spawnPipesWith(&.{ refused_z.ptr, null }, .{ .cwd = root, .allow_batch_wrapper = true }),
        );
        try std.testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, "refused_ran.txt", .{}));
    }

    {
        const log_fd = pfs.open(log_path_z.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o600);
        try std.testing.expect(log_fd >= 0);
        var child = try spawnPipesWith(
            &.{ tree_hang_z.ptr, null },
            .{ .inherit_env = true, .cwd = root, .stderr_fd = log_fd, .allow_batch_wrapper = true },
        );
        pfs.close(log_fd);
        var reader_ctx = PipeTreeReader{ .child = &child };
        var reader_thread: ?std.Thread = null;
        defer child.closeStdout();
        defer {
            child.closeStdin();
            child.terminate();
            if (reader_thread) |t| t.join();
        }

        reader_thread = try @import("thread.zig").spawn(.waiter, PipeTreeReader.run, .{&reader_ctx});
        const ready_deadline = nowMs() + 10_000;
        while (!reader_ctx.pid_ready.load(.acquire) and nowMs() < ready_deadline) Sleep(10);
        try std.testing.expect(reader_ctx.pid_ready.load(.acquire));

        const pid_text = std.mem.trim(u8, reader_ctx.pid_buf[0..reader_ctx.pid_len], " \r\n\t");
        const grandchild_pid = try std.fmt.parseInt(win.DWORD, pid_text, 10);
        const gh = OpenProcess(PROCESS_SYNCHRONIZE, 0, grandchild_pid) orelse return error.TestUnexpectedResult;
        defer win.CloseHandle(gh);
        try std.testing.expectEqual(WAIT_TIMEOUT_, WaitForSingleObject(gh, 0));

        const stop_start = nowMs();
        child.closeStdin();
        child.terminate();
        if (reader_thread) |t| {
            t.join();
            reader_thread = null;
        }
        child.closeStdout();
        const stop_elapsed = nowMs() - stop_start;

        try std.testing.expect(stop_elapsed < 5000);
        try std.testing.expect(reader_ctx.eof_seen.load(.acquire));
        try std.testing.expectEqual(@as(win.DWORD, 0), WaitForSingleObject(gh, 1000));

        const reopen_fd = pfs.open(log_path_z.ptr, .{ .ACCMODE = .WRONLY, .TRUNC = true }, 0o600);
        try std.testing.expect(reopen_fd >= 0);
        pfs.close(reopen_fd);
        try pfs.unlinkPath(log_path_z.ptr);
    }

    {
        var child = try spawnPipesWith(
            &.{ tree_hang_z.ptr, null },
            .{ .inherit_env = true, .cwd = root, .allow_batch_wrapper = true },
        );
        defer {
            child.closeStdin();
            child.closeStdout();
            child.terminate();
        }
        var pid_buf: [64]u8 = undefined;
        const pid_text = try readFirstPipeLine(&child, &pid_buf, 10_000);
        const grandchild_pid = try std.fmt.parseInt(win.DWORD, pid_text, 10);
        const gh = OpenProcess(PROCESS_SYNCHRONIZE, 0, grandchild_pid) orelse return error.TestUnexpectedResult;
        defer win.CloseHandle(gh);
        try std.testing.expectEqual(WAIT_TIMEOUT_, WaitForSingleObject(gh, 0));

        const job = child.job orelse return error.TestUnexpectedResult;
        child.job = null;
        win.CloseHandle(job);

        try std.testing.expectEqual(@as(win.DWORD, 0), WaitForSingleObject(gh, 3000));
    }

    {
        var child = try spawnPipesWith(
            &.{ leader_exits_z.ptr, null },
            .{ .inherit_env = true, .cwd = root, .allow_batch_wrapper = true },
        );
        defer {
            child.closeStdin();
            child.closeStdout();
            child.terminate();
        }
        var pid_buf: [64]u8 = undefined;
        const pid_text = try readFirstPipeLine(&child, &pid_buf, 10_000);
        const grandchild_pid = try std.fmt.parseInt(win.DWORD, pid_text, 10);
        const gh = OpenProcess(PROCESS_SYNCHRONIZE, 0, grandchild_pid) orelse return error.TestUnexpectedResult;
        defer win.CloseHandle(gh);

        const leader_deadline = nowMs() + 5000;
        while (child.tryWait() == .running and nowMs() < leader_deadline) Sleep(10);
        try std.testing.expect(child.proc == null);
        try std.testing.expectEqual(WAIT_TIMEOUT_, WaitForSingleObject(gh, 0));

        child.killGroup();
        try std.testing.expectEqual(@as(win.DWORD, 0), WaitForSingleObject(gh, 1000));
        var eof_buf: [16]u8 = undefined;
        try std.testing.expect(child.read(&eof_buf) <= 0);
        child.terminate();
        child.terminate();
    }
}

test "Windows spawnPipes supports bare, relative, and absolute native .exe paths without CWD hijacking" {
    if (!is_windows or !procSpawnTestsEnabled()) return error.SkipZigTest;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];

    const busybox_bytes = try std.Io.Dir.cwd().readFileAlloc(
        std.testing.io,
        "vendor/busybox/bin/busybox-windows-x86_64.exe",
        a,
        .limited(16 * 1024 * 1024),
    );
    defer a.free(busybox_bytes);
    try tmp.dir.createDirPath(std.testing.io, "bin");
    try tmp.dir.createDirPath(std.testing.io, "work");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "bin\\busybox-pe-echo.exe", .data = busybox_bytes });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "work\\busybox-pe-echo.cmd",
        .data = "@echo hijacked>\"%~dp0pe_hijacked.txt\"\r\n",
    });

    const abs_exe_z = try std.fs.path.joinZ(a, &.{ root, "bin", "busybox-pe-echo.exe" });
    defer a.free(abs_exe_z);
    const bin_dir = try std.fs.path.join(a, &.{ root, "bin" });
    defer a.free(bin_dir);
    const work_dir = try std.fs.path.join(a, &.{ root, "work" });
    defer a.free(work_dir);
    const path_entry = try std.fmt.allocPrintSentinel(a, "PATH=.;{s}", .{bin_dir}, 0);
    defer a.free(path_entry);

    {
        var abs_child = try spawnPipes(&.{ abs_exe_z.ptr, "printf", "abs-ok", null }, true, work_dir);
        defer abs_child.terminate();
        defer abs_child.closeStdout();
        abs_child.closeStdin();
        const out = try readAllPipeStdout(a, &abs_child, 5000);
        defer a.free(out);
        try std.testing.expectEqualStrings("abs-ok", out);
    }

    {
        var bare_child = try spawnPipesWith(
            &.{ "busybox-pe-echo", "printf", "bare-ok", null },
            .{ .env = &.{ path_entry, "PATHEXT=.COM;.EXE;.BAT;.CMD" }, .cwd = work_dir },
        );
        defer bare_child.terminate();
        defer bare_child.closeStdout();
        bare_child.closeStdin();
        const out = try readAllPipeStdout(a, &bare_child, 5000);
        defer a.free(out);
        try std.testing.expectEqualStrings("bare-ok", out);
    }

    {
        var rel_child = try spawnPipes(
            &.{ "vendor/busybox/bin/busybox-windows-x86_64.exe", "printf", "rel-ok", null },
            true,
            work_dir,
        );
        defer rel_child.terminate();
        defer rel_child.closeStdout();
        rel_child.closeStdin();
        const out = try readAllPipeStdout(a, &rel_child, 5000);
        defer a.free(out);
        try std.testing.expectEqualStrings("rel-ok", out);
    }

    try std.testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, "work\\pe_hijacked.txt", .{}));
}

test "Windows spawnPipesWith strips non-absolute PATH segments only for .cmd/.bat, preserves .exe PATH verbatim, and rejects extended prefixes and reserved device names" {
    if (!is_windows or !procSpawnTestsEnabled()) return error.SkipZigTest;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];

    const busybox_bytes = try std.Io.Dir.cwd().readFileAlloc(
        std.testing.io,
        "vendor/busybox/bin/busybox-windows-x86_64.exe",
        a,
        .limited(16 * 1024 * 1024),
    );
    defer a.free(busybox_bytes);
    try tmp.dir.createDirPath(std.testing.io, "bin");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "bin\\busybox-env.exe", .data = busybox_bytes });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "bin\\echo-path.cmd", .data = "@echo %PATH%\r\n" });

    const bin_dir = try std.fs.path.join(a, &.{ root, "bin" });
    defer a.free(bin_dir);
    const exe_z = try std.fs.path.joinZ(a, &.{ bin_dir, "busybox-env.exe" });
    defer a.free(exe_z);
    const cmd_z = try std.fs.path.joinZ(a, &.{ bin_dir, "echo-path.cmd" });
    defer a.free(cmd_z);
    const log_z = try std.fs.path.joinZ(a, &.{ root, "stripped.log" });
    defer a.free(log_z);

    const sys_dir = try systemDirectoryWindows(a);
    defer a.free(sys_dir);
    const raw_path_1 = try std.fmt.allocPrintSentinel(a, "Path=.;.\\secret-rel;{s};", .{bin_dir}, 0);
    defer a.free(raw_path_1);
    const raw_path_2 = try std.fmt.allocPrintSentinel(a, "PATH=C:rel2;{s}", .{sys_dir}, 0);
    defer a.free(raw_path_2);

    {
        const log_fd = pfs.open(log_z.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o600);
        try std.testing.expect(log_fd >= 0);
        var batch_child = try spawnPipesWith(
            &.{ cmd_z.ptr, null },
            .{ .env = &.{ raw_path_1, raw_path_2 }, .cwd = root, .stderr_fd = log_fd, .allow_batch_wrapper = true },
        );
        pfs.close(log_fd);
        defer batch_child.terminate();
        defer batch_child.closeStdout();
        batch_child.closeStdin();
        try std.testing.expectEqual(@as(usize, 3), batch_child.stripped_batch_path_segments);
        const out = try readAllPipeStdout(a, &batch_child, 5000);
        defer a.free(out);
        const trimmed = std.mem.trim(u8, out, " \r\n");
        const expected_batch_path = try std.fmt.allocPrint(a, "{s};{s}", .{ bin_dir, sys_dir });
        defer a.free(expected_batch_path);
        try std.testing.expectEqualStrings(expected_batch_path, trimmed);

        const log_bytes = try tmp.dir.readFileAlloc(std.testing.io, "stripped.log", a, .limited(16 * 1024));
        defer a.free(log_bytes);
        try std.testing.expect(std.mem.indexOf(u8, log_bytes, "stripped 3 non-absolute PATH segment(s)") != null);
        try std.testing.expect(std.mem.indexOf(u8, log_bytes, "secret-rel") == null);
        try std.testing.expect(std.mem.indexOf(u8, log_bytes, bin_dir) == null);
    }

    {
        const pe_path_entry = try std.fmt.allocPrintSentinel(a, "PATH=.;.\\keep-rel;{s}", .{bin_dir}, 0);
        defer a.free(pe_path_entry);
        var pe_child = try spawnPipesWith(
            &.{ exe_z.ptr, "sh", "-c", "printf '%s' \"$PATH\"", null },
            .{ .env = &.{pe_path_entry}, .cwd = root, .allow_batch_wrapper = true },
        );
        defer pe_child.terminate();
        defer pe_child.closeStdout();
        pe_child.closeStdin();
        try std.testing.expectEqual(@as(usize, 0), pe_child.stripped_batch_path_segments);
        const pe_out = try readAllPipeStdout(a, &pe_child, 5000);
        defer a.free(pe_out);
        const expected_pe = try std.fmt.allocPrint(a, ".;.\\keep-rel;{s}", .{bin_dir});
        defer a.free(expected_pe);
        try std.testing.expectEqualStrings(expected_pe, pe_out);
    }

    {
        const verbatim_cmd_z = try std.fmt.allocPrintSentinel(a, "\\\\?\\{s}", .{cmd_z}, 0);
        defer a.free(verbatim_cmd_z);
        try std.testing.expectError(
            error.ChildExecFailed,
            spawnPipesWith(&.{ verbatim_cmd_z.ptr, null }, .{ .cwd = root, .allow_batch_wrapper = true }),
        );
        const f1 = takeLastSpawnFailure() orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(windows_cmd.BatchCmdRejection.extended_path_prefix, f1.batch_rejection orelse return error.TestUnexpectedResult);

        const con_cmd_z = try std.fs.path.joinZ(a, &.{ bin_dir, "CON.cmd" });
        defer a.free(con_cmd_z);
        try std.testing.expectError(
            error.ChildExecFailed,
            spawnPipesWith(&.{ con_cmd_z.ptr, null }, .{ .cwd = root, .allow_batch_wrapper = true }),
        );
        const f2 = takeLastSpawnFailure() orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(windows_cmd.BatchCmdRejection.reserved_device_name, f2.batch_rejection orelse return error.TestUnexpectedResult);
    }
}
