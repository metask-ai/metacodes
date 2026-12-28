const std = @import("std");
const tt = @import("metacodes-base").tools.test_tmp; // 测试 fixture 唯一路径(并发隔离)
const pfs = @import("platform").fs;
const process = @import("platform").process;
const AbortSignal = @import("metacodes-base").util.abort.AbortSignal;
const artifact_store = @import("../core/tool_result_artifact.zig");
const spawn = @import("metacodes-base").util.spawn;
const util_time = @import("metacodes-base").util.time;
const util_json = @import("metacodes-base").util.json;
const json_depth = @import("metacodes-base").util.json_depth;

/// nowMs：毫秒时间戳，复用 util/time.zig 的单一实现
fn nowMs() util_time.Millis {
    return util_time.nowMs();
}

/// 写富错误 detail 到 ctx.error_detail 通道(传给模型可见)。slot 为 null 则静默。
/// 与 edit.zig 的 setDetail 同模式,提到 common 供内置工具共享。
/// msg 用 allocator 分配(errorToJson 会拷贝,arena 释放前读取安全)。
pub fn setErrorDetail(
    slot: ?*?[]const u8,
    allocator: std.mem.Allocator,
    comptime fmt: []const u8,
    args: anytype,
) void {
    const s = slot orelse return;
    s.* = std.fmt.allocPrint(allocator, fmt, args) catch null;
}

/// Progress 心跳:子进程长命令"仍在运行"提示。重构前是进程全局 g_progress_cb(多 Session
/// 串台),已移到 ToolContext.spawn_tick_fn(per-session),作为参数传入 spawnCaptureWithStderrTimed。
/// The raw value of the top-level member `field` of the tool-argument object
/// `data`, found by a structural scan (`util/json.topLevelField`), not by a
/// substring search: whitespace around the colon is allowed, and a key that
/// appears only inside a nested value or inside a string is not a match.
///
/// - string value: the bytes between the quotes, **still JSON-escaped**
///   (the caller unescapes);
/// - any other value: its lexeme (`123`, `true`, `null`, or a whole
///   object/array including its brackets).
///
/// The slice borrows `data`. Returns null when the member is absent or `data`
/// is not a well-formed object up to it. Arguments reach executors only
/// after `canonicalizeArgs` admitted them (issue #494), so a duplicate key
/// never gets here from the agent loop.
pub fn extractJsonArg(data: []const u8, field: []const u8) ?[]const u8 {
    const value = util_json.topLevelField(data, field) orelse return null;
    if (value.len >= 2 and value[0] == '"') return value[1 .. value.len - 1];
    return value;
}

pub const MAX_TOOL_CALL_ID_BYTES: usize = 1024;

pub fn validToolCallId(id: []const u8) bool {
    return id.len != 0 and id.len <= MAX_TOOL_CALL_ID_BYTES;
}

pub const ArgsError = error{
    /// The arguments name one key twice at the same level. Readers disagree
    /// on which one wins, so neither the permission check nor the tool may
    /// pick one (issue #494).
    DuplicateArgumentKey,
    /// The arguments are not one well-formed JSON object.
    InvalidArgumentsJson,
    ArgumentsTooDeep,
    OutOfMemory,
};

/// Whether two spellings are the same admitted arguments: equal bytes, or the
/// same `canonicalizeArgs` result. A record keeps the bytes the model sent
/// while the permission path sees the canonical spelling (#494), so anything
/// that pairs a permission request with its recorded call compares this way.
/// Arguments that are not admissible only match byte for byte.
pub fn sameArgs(scratch: std.mem.Allocator, a: []const u8, b: []const u8) error{OutOfMemory}!bool {
    if (std.mem.eql(u8, a, b)) return true;
    const canonical_a = canonicalizeArgs(scratch, a) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => false,
    };
    defer scratch.free(canonical_a);
    const canonical_b = canonicalizeArgs(scratch, b) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => false,
    };
    defer scratch.free(canonical_b);
    return std.mem.eql(u8, canonical_a, canonical_b);
}

/// Admit a tool call's arguments and return them in one canonical spelling
/// (allocator-owned): parsed strictly as one JSON object with no duplicate
/// key at any level, then written back compactly, members in their original
/// order, number lexemes unchanged. The permission check and the executor
/// both receive these bytes, so they read the same value for every key
/// whatever whitespace or escapes the model used (issue #494).
pub fn canonicalizeArgs(allocator: std.mem.Allocator, args: []const u8) ArgsError![]u8 {
    return canonicalizeArgsWithAliases(allocator, args, &.{});
}

pub const PathAlias = struct {
    name: []const u8,
    target: []const u8,
};

pub const workspace_alias = "WORKSPACE";
pub const seat_alias = "SEAT";

pub const path_argument_keys = [_][]const u8{ "file_path", "path", "notebook_path" };

pub fn expandPathAlias(allocator: std.mem.Allocator, aliases: []const PathAlias, path: []const u8) error{OutOfMemory}!?[]u8 {
    if (path.len == 0 or path[0] != '$') return null;
    for (aliases) |alias| {
        if (!std.mem.startsWith(u8, path[1..], alias.name)) continue;
        const rest = path[1 + alias.name.len ..];
        if (rest.len == 0) return try allocator.dupe(u8, alias.target);
        if (rest[0] == '/') return try std.mem.concat(allocator, u8, &.{ alias.target, rest });
    }
    return null;
}

pub fn canonicalizeArgsWithAliases(allocator: std.mem.Allocator, args: []const u8, aliases: []const PathAlias) ArgsError![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const value = json_depth.parseFromSliceLeaky(std.json.Value, arena, args, .{
        .duplicate_field_behavior = .@"error",
        .parse_numbers = false,
        // A string value may be as long as the arguments themselves (Write
        // content); std's default cap would turn a large file into a parse error.
        .max_value_len = args.len,
    }) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.DuplicateField => error.DuplicateArgumentKey,
        error.JsonNestingTooDeep => error.ArgumentsTooDeep,
        else => error.InvalidArgumentsJson,
    };
    if (value != .object) return error.InvalidArgumentsJson;
    if (aliases.len > 0) for (path_argument_keys) |key| {
        const member = value.object.getPtr(key) orelse continue;
        if (member.* != .string) continue;
        if (try expandPathAlias(arena, aliases, member.string)) |expanded| member.* = .{ .string = expanded };
    };
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    json_depth.write(value, .{}, &out.writer) catch |err| return switch (err) {
        error.JsonNestingTooDeep => error.ArgumentsTooDeep,
        error.WriteFailed => error.OutOfMemory,
    };
    return out.toOwnedSlice() catch return error.OutOfMemory;
}

/// 把 posix fd 上的全部内容读到 allocator 拥有的 buffer 中。
///
/// 读到 EOF（read 返回 0）为止。单次 read 错误返回 `error.ReadError`。
/// 调用方负责 `allocator.free(result)`。
/// **注意(轴A)**:本函数**无界**——整读进内存。新代码若读的是用户可控大小的文件,用
/// `readAllFromFdCapped` 而非本函数,否则巨型文件 OOM。仅在文件大小已被上游守卫/已知有界时用本函数。
pub fn readAllFromFd(fd: pfs.Fd, allocator: std.mem.Allocator) ![]u8 {
    var buf: [65536]u8 = undefined;
    var result = std.ArrayList(u8).empty;
    errdefer result.deinit(allocator);

    while (true) {
        const n = pfs.readZ(fd, &buf) catch return error.ReadError;
        if (n == 0) break;
        try result.appendSlice(allocator, buf[0..@as(usize, @intCast(n))]);
    }

    return try result.toOwnedSlice(allocator);
}

/// **轴A 单一入口:有界整读文件**。累积超 max_bytes → 释放已读 + 返回 `error.FileTooLarge`(内存
/// 上限 = max_bytes + 一个 chunk)。所有"读用户可控大小文件"的工具应走此函数,而非无界 readAllFromFd
/// ——建立文件读的统一摄取预算(消除 Write/NotebookEdit 等各自裸读绕过守卫的假象)。max_bytes=0 = 不限。
pub fn readAllFromFdCapped(fd: pfs.Fd, allocator: std.mem.Allocator, max_bytes: usize) ![]u8 {
    var buf: [65536]u8 = undefined;
    var result = std.ArrayList(u8).empty;
    errdefer result.deinit(allocator);

    while (true) {
        const n = pfs.readZ(fd, &buf) catch return error.ReadError;
        if (n == 0) break;
        try result.appendSlice(allocator, buf[0..@as(usize, @intCast(n))]);
        if (max_bytes > 0 and result.items.len > max_bytes) {
            return error.FileTooLarge; // errdefer 释放 result(勿再显式 deinit → 双 free)
        }
    }

    return try result.toOwnedSlice(allocator);
}

/// 子进程 spawn + stdout 捕获（pipe + fork + execve 模式）。
///
/// argv 以 null 结尾。argv[0] 必须是绝对路径。
/// 捕获 stdout 全部内容，忽略 stderr，等待子进程退出。
/// 返回的 bytes 由 allocator 拥有，调用方 free。
pub fn spawnCaptureStdout(
    argv: []const ?[*:0]const u8,
    allocator: std.mem.Allocator,
) ![]u8 {
    return spawnCaptureStdoutAbortable(argv, allocator, null);
}

/// 带 AbortSignal 的子进程 spawn。
///
/// 关键不同：
/// 1. 子进程 setpgid(0,0) 独立进程组，防止孙进程逃逸成孤儿
/// 2. 父进程 poll 轮询 stdout，每 100ms 检查 abort
/// 3. abort 触发：killpg(-pgid, SIGTERM) → 等 2s → killpg(SIGKILL)
/// 4. 返回 error.Aborted
pub fn spawnCaptureStdoutAbortable(
    argv: []const ?[*:0]const u8,
    allocator: std.mem.Allocator,
    abort: ?*const AbortSignal,
) ![]u8 {
    return spawn.captureStdout(argv, allocator, abort, 0, 0);
}

pub fn spawnCaptureStdoutAbortableTimed(
    argv: []const ?[*:0]const u8,
    allocator: std.mem.Allocator,
    abort: ?*const AbortSignal,
    timeout_ms: u64,
) ![]u8 {
    return spawn.captureStdout(argv, allocator, abort, timeout_ms, 0);
}

/// 巨型仓库防护变体:max_bytes>0 时,捕获到 ≥max_bytes 就 killpg 子进程并返回已读部分
/// (截断但有效,不报错)。用于 `rg --files` 在 Chrome 这种仓库会吐几十 MB 路径、列表阶段
/// 就卡死的场景——只读够前 N 个文件即可(后续反正被 MAX_FILES 截)。max_bytes==0 = 不限。
pub fn spawnCaptureStdoutCapped(
    argv: []const ?[*:0]const u8,
    allocator: std.mem.Allocator,
    abort: ?*const AbortSignal,
    timeout_ms: u64,
    max_bytes: usize,
) ![]u8 {
    return spawn.captureStdout(argv, allocator, abort, timeout_ms, max_bytes);
}

/// v39 G2(终局取证:并行工具爆发下受限容器 fork 压力,Glob/Grep SpawnError
/// 24 次/48 trial,无重试直接把瞬时资源竖成模型可见故障)。spawn 层一次
/// 150ms 退避重试:只针对 SpawnError 类(fork/exec 资源性失败),Timeout/
/// Abort/OOM 语义不变。
pub fn captureWithSpawnRetry(
    argv: []const ?[*:0]const u8,
    allocator: std.mem.Allocator,
    opts: process.CaptureOpts,
) process.CaptureError!process.Captured {
    return process.captureWithSpawnRetry(argv, allocator, opts);
}

fn exitCode(status: c_int) i32 {
    // POSIX WEXITSTATUS 等价：(status >> 8) & 0xff；若被信号终止，返回 -signo
    if ((status & 0x7f) == 0) return @as(i32, @intCast((status >> 8) & 0xff));
    return -@as(i32, @intCast(status & 0x7f));
}

/// 带 stdout+stderr+exit_code 的子进程结果。调用方需 allocator.free(stdout) / free(stderr)。
pub const SpawnOut = struct {
    stdout: []u8,
    stderr: []u8,
    exit_code: i32,
    capture_complete: bool = true,
};

/// Byte-zero native subprocess capture. Both channels are kernel-private
/// files created before spawn; no producer byte is first accumulated in an
/// ArrayList. The caller owns both sealed captures and must call `deinit`.
pub const SpoolSpawnOut = struct {
    stdout: artifact_store.Capture,
    stderr: artifact_store.Capture,
    exit_code: i32,
    capture_complete: bool,

    pub fn deinit(self: *SpoolSpawnOut) void {
        self.stdout.deinit();
        self.stderr.deinit();
        self.* = undefined;
    }
};

const SPOOL_POLL_MS: u64 = 25;

const ExitWait = struct {
    next_ms: u64 = FIRST_MS,

    const FIRST_MS: u64 = 1;
    const MAX_MS: u64 = SPOOL_POLL_MS;

    fn take(self: *ExitWait) u64 {
        const wait_ms = self.next_ms;
        self.next_ms = @min(wait_ms * 2, MAX_MS);
        return wait_ms;
    }
};

const ExitWaitHook = struct {
    ctx: *anyopaque,
    on_wait: *const fn (ctx: *anyopaque, proc: process.ProcHandle, wait_ms: u64) void,
};

threadlocal var test_exit_wait_hook: ?ExitWaitHook = null;

/// Spawn a finite native producer with stdout/stderr redirected into private
/// Session captures. This is the common byte-zero seam for Grep, Glob and
/// WebFetch. It preserves abort, timeout, progress ticks, process-group kill,
/// a combined disk bound, and the historical one-shot transient spawn retry.
pub fn spawnCaptureToSpoolTimed(
    argv: []const ?[*:0]const u8,
    allocator: std.mem.Allocator,
    artifact_root: []const u8,
    abort: ?*const AbortSignal,
    timeout_ms: u64,
    tick_fn: ?*const fn (elapsed_ms: u64, argv0: []const u8) void,
    max_bytes: usize,
    stderr_max_bytes: usize,
    cwd: ?[]const u8,
) !SpoolSpawnOut {
    if (max_bytes == 0 or stderr_max_bytes == 0) return error.InvalidCaptureLimit;
    spawn.logArgv(argv, timeout_ms);

    var stdout = try artifact_store.Capture.begin(allocator, artifact_root, max_bytes);
    errdefer stdout.deinit();
    var stderr = try artifact_store.Capture.begin(allocator, artifact_root, stderr_max_bytes);
    errdefer stderr.deinit();

    const out_fd = try stdout.outputFd();
    const err_fd = try stderr.outputFd();
    const proc = process.spawnToFilesWithEnv(argv, out_fd, err_fd, cwd, false) catch |first_err| blk: {
        switch (first_err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ChildChdirFailed, error.ChildExecFailed => return first_err,
            else => {},
        }
        util_time.sleepMs(150);
        // 第二次同样放行子进程自己交代的失败:150ms 里 cwd 被改名/shell 消失,报告不能被
        // 抹成可重试的 SpawnError(codex R1 #3)。
        break :blk process.spawnToFilesWithEnv(argv, out_fd, err_fd, cwd, false) catch |second_err| switch (second_err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ChildChdirFailed, error.ChildExecFailed => return second_err,
            else => return error.SpawnError,
        };
    };
    var proc_live = true;
    defer if (proc_live) {
        process.killJob(proc);
        process.reapBlocking(proc);
    };

    const started = nowMs();
    var last_tick = started;
    var exit_code: i32 = 0;
    var capture_complete = true;
    var exit_wait: ExitWait = .{};
    while (true) {
        if (abort) |signal| if (signal.isAborted()) {
            process.killJob(proc);
            process.reapBlocking(proc);
            proc_live = false;
            return error.Aborted;
        };
        const current = nowMs();
        const elapsed: u64 = @intCast(@max(current - started, 0));
        if (timeout_ms > 0 and elapsed >= timeout_ms) {
            process.killJob(proc);
            process.reapBlocking(proc);
            proc_live = false;
            return error.Timeout;
        }
        if (tick_fn) |tick| {
            if (current - last_tick >= 2000) {
                tick(elapsed, processLabel(argv));
                last_tick = current;
            }
        }

        switch (process.reapNonblock(proc)) {
            .running => {},
            .exited => |code| {
                exit_code = code;
                process.reapBlocking(proc); // closes Windows HANDLE; POSIX is already reaped
                proc_live = false;
                break;
            },
        }

        const out_bytes = try stdout.observedExternalBytes();
        const err_bytes = try stderr.observedExternalBytes();
        if (out_bytes +| err_bytes >= max_bytes) {
            capture_complete = false;
            process.killJob(proc);
            process.reapBlocking(proc);
            proc_live = false;
            exit_code = -9;
            break;
        }
        const wait_ms = exit_wait.take();
        if (@import("builtin").is_test) if (test_exit_wait_hook) |hook| hook.on_wait(hook.ctx, proc, wait_ms);
        util_time.sleepMs(wait_ms);
    }

    const stdout_complete = try stdout.sealExternal();
    const stderr_complete = try stderr.sealExternal();
    return .{
        .stdout = stdout,
        .stderr = stderr,
        .exit_code = exit_code,
        .capture_complete = capture_complete and stdout_complete and stderr_complete,
    };
}

fn processLabel(argv: []const ?[*:0]const u8) []const u8 {
    const raw = argv[0] orelse return "?";
    const full = std.mem.span(raw);
    const slash = std.mem.lastIndexOfScalar(u8, full, '/');
    return if (slash) |index| full[index + 1 ..] else full;
}

/// spawn 子进程并同时捕获 stdout 和 stderr 到两个独立 buffer，返回 exit_code。
/// 与 util.spawn.captureStdout 语义一致（abort/timeout 行为、进程组、kill 策略相同），
/// 区别只在于多了一条 stderr pipe。给 Bash tool 使用，让模型能看到错误信息。
///
/// timeout_ms == 0 无超时；>0 时超时返 error.Timeout（已发 kill）。abort 触发返 error.Aborted。
/// 子进程输出捕获的字节上限(轴A OOM 防线):stdout+stderr 合计达此值 → killpg 止血,返回已读部分。
/// 16MB 远超任何合法命令/网页展示需求(Bash 展示只 30KB、WebFetch 8KB),只堵"疯产命令/巨型下载
/// 在超时窗口内产 GB → OOM"。8 并发 job × 16MB = 128MB 上界,可控。0 = 不限(危险,勿用)。
pub const MAX_SPAWN_CAPTURE_BYTES: usize = 16 * 1024 * 1024;

pub fn spawnCaptureWithStderrTimed(
    argv: []const ?[*:0]const u8,
    allocator: std.mem.Allocator,
    abort: ?*const AbortSignal,
    timeout_ms: u64,
    /// 子进程"仍在运行"心跳(每 2s),per-session 经 ToolContext.spawn_tick_fn 传入。
    /// null = 不显示心跳。替代旧进程全局 g_progress_cb(多 Session 串台)。
    tick_fn: ?*const fn (elapsed_ms: u64, argv0: []const u8) void,
    /// 捕获字节上限(stdout+stderr 合计);达此值 killpg + 返回已读部分。0 = 不限。
    max_bytes: usize,
    /// 缺陷 B 修复:子进程 cwd(null=继承父进程 cwd)。
    cwd: ?[]const u8,
) !SpawnOut {
    return captureTimed(argv, allocator, abort, timeout_ms, tick_fn, max_bytes, cwd, .best_effort);
}

/// Capture a command in the shell selected for the Bash tool. Git Bash can
/// leave its command holding stdout after the shell exits on Windows.
pub fn captureBashCommand(
    command: []const u8,
    allocator: std.mem.Allocator,
    abort: ?*const AbortSignal,
    timeout_ms: u64,
    tick_fn: ?*const fn (elapsed_ms: u64, argv0: []const u8) void,
    max_bytes: usize,
    cwd: ?[]const u8,
) !SpawnOut {
    const shell_mod = @import("../core/shell.zig");
    const shell = shell_mod.detectBashTool();
    const cmd_z = try shell_mod.wrapCommand(allocator, shell, command);
    defer allocator.free(cmd_z);
    var argv: shell_mod.ExecArgs = undefined;
    shell_mod.deriveExecArgs(shell, cmd_z.ptr, &argv);
    return captureTimed(&argv, allocator, abort, timeout_ms, tick_fn, max_bytes, cwd, if (shell.kind == .bash) .required else .best_effort);
}

test "captureBashCommand requires a job when Windows selects Git Bash" {
    if (@import("builtin").os.tag != .windows or @import("../core/shell.zig").detectBashTool().kind != .bash)
        return error.SkipZigTest;
    process.test_refuse_job_assignment = true;
    defer process.test_refuse_job_assignment = false;
    try std.testing.expectError(error.SpawnError, captureBashCommand("echo ok", std.testing.allocator, null, 5000, null, 4096, null));
}

fn captureTimed(
    argv: []const ?[*:0]const u8,
    allocator: std.mem.Allocator,
    abort: ?*const AbortSignal,
    timeout_ms: u64,
    tick_fn: ?*const fn (elapsed_ms: u64, argv0: []const u8) void,
    max_bytes: usize,
    cwd: ?[]const u8,
    tree_stop: process.TreeStop,
) !SpawnOut {
    spawn.logArgv(argv, timeout_ms);
    // 委托可移植 platform/process.zig(POSIX fork+poll / Windows CreateProcessW+reader线程)。
    // AbortSignal / tick_fn 包成 opaque 回调(process 层不依赖 util/abort)。行为对齐:
    // timeout→error.Timeout、abort→error.Aborted、cap 命中→Ok 部分、tick label=basename(argv0)。
    const AbortBridge = struct {
        fn poll(ctx: ?*const anyopaque) bool {
            const a: *const AbortSignal = @ptrCast(@alignCast(ctx.?));
            return a.isAborted();
        }
    };
    const TickBridge = struct {
        f: *const fn (u64, []const u8) void,
        fn cb(ctx: ?*const anyopaque, elapsed: u64, label: []const u8) void {
            const self: *const @This() = @ptrCast(@alignCast(ctx.?));
            self.f(elapsed, label);
        }
    };
    var tick_bridge: ?TickBridge = if (tick_fn) |tf| .{ .f = tf } else null;
    const r = captureWithSpawnRetry(argv, allocator, .{
        .tree_stop = tree_stop,
        .timeout_ms = timeout_ms,
        .max_bytes = if (max_bytes == 0) std.math.maxInt(usize) else max_bytes,
        .want_stderr = true,
        .abort_ctx = @ptrCast(abort),
        .abort_poll = if (abort != null) AbortBridge.poll else null,
        .tick_ctx = if (tick_bridge) |*t| @ptrCast(t) else null,
        .tick_cb = if (tick_bridge != null) TickBridge.cb else null,
        .cwd = cwd,
    }) catch |e| switch (e) {
        error.Timeout => return error.Timeout,
        error.Aborted => return error.Aborted,
        error.OutOfMemory => return error.OutOfMemory,
        // 子进程自己交代的失败原样上抛(process.takeLastSpawnFailure 有原因),
        // 让工具层能说清是 cwd 没了还是程序起不来,而不是笼统的 SpawnError。
        error.ChildChdirFailed, error.ChildExecFailed => return e,
        else => return error.SpawnError,
    };
    return .{ .stdout = r.stdout, .stderr = r.stderr, .exit_code = r.exit_code, .capture_complete = r.capture_complete };
}

test "extractJsonArg string value" {
    const data = "{\"path\":\"/etc/hostname\",\"limit\":100}";
    try std.testing.expectEqualStrings("/etc/hostname", extractJsonArg(data, "path").?);
}

test "extractJsonArg numeric value" {
    const data = "{\"path\":\"/etc/hostname\",\"limit\":100}";
    try std.testing.expectEqualStrings("100", extractJsonArg(data, "limit").?);
}

test "extractJsonArg missing field" {
    const data = "{\"path\":\"/etc/hostname\"}";
    try std.testing.expect(extractJsonArg(data, "missing") == null);
}

test "extractJsonArg with spaces" {
    const data = "{\"path\": \"/etc/hostname\", \"limit\": 100}";
    try std.testing.expectEqualStrings("/etc/hostname", extractJsonArg(data, "path").?);
    try std.testing.expectEqualStrings("100", extractJsonArg(data, "limit").?);
}

test "extractJsonArg escaped quote in value" {
    const data = "{\"msg\":\"hello \\\"world\\\"\"}";
    try std.testing.expectEqualStrings("hello \\\"world\\\"", extractJsonArg(data, "msg").?);
}

test "extractJsonArg boolean" {
    const data = "{\"replace_all\":true}";
    try std.testing.expectEqualStrings("true", extractJsonArg(data, "replace_all").?);
}

test "extractJsonArg empty string value" {
    const data = "{\"path\":\"\"}";
    try std.testing.expectEqualStrings("", extractJsonArg(data, "path").?);
}

test "extractJsonArg nested quote escape preserved" {
    // extractJsonArg 返回原始未反转义的片段
    const data = "{\"msg\":\"a\\\"b\"}";
    try std.testing.expectEqualStrings("a\\\"b", extractJsonArg(data, "msg").?);
}

test "extractJsonArg even backslashes before closing quote" {
    // Two backslashes encode one literal backslash; the following quote is
    // the JSON terminator, not an escaped quote inside the value.
    const data = "{\"msg\":\"fragment\\\\\"}";
    try std.testing.expectEqualStrings("fragment\\\\", extractJsonArg(data, "msg").?);
}

test "extractJsonArg false bool" {
    const data = "{\"enabled\":false}";
    try std.testing.expectEqualStrings("false", extractJsonArg(data, "enabled").?);
}

test "extractJsonArg field ordering" {
    const data = "{\"a\":1,\"b\":2,\"c\":3}";
    try std.testing.expectEqualStrings("1", extractJsonArg(data, "a").?);
    try std.testing.expectEqualStrings("2", extractJsonArg(data, "b").?);
    try std.testing.expectEqualStrings("3", extractJsonArg(data, "c").?);
}

test "extractJsonArg: whitespace before the colon (#494)" {
    const data = "{\"pattern\":\"needle\",\"path\" : \"target.ts\",\"output_mode\":\"content\"}";
    try std.testing.expectEqualStrings("target.ts", extractJsonArg(data, "path").?);
    try std.testing.expectEqualStrings("content", extractJsonArg(data, "output_mode").?);
}

test "extractJsonArg: only top-level members match" {
    // The key inside a nested object or inside a string is not the argument.
    const nested = "{\"edits\":[{\"path\":\"inner\"}],\"path\":\"outer\"}";
    try std.testing.expectEqualStrings("outer", extractJsonArg(nested, "path").?);
    const in_string = "{\"pattern\":\"\\\"path\\\":\\\"x\\\"\"}";
    try std.testing.expect(extractJsonArg(in_string, "path") == null);
    try std.testing.expect(extractJsonArg("{\"o\":{\"path\":\"x\"}}", "path") == null);
    // An object value comes back whole.
    try std.testing.expectEqualStrings("{\"a\":[1,2]}", extractJsonArg("{\"o\":{\"a\":[1,2]},\"b\":1}", "o").?);
}

test "canonicalizeArgs: one spelling for every reader (#494)" {
    const a = std.testing.allocator;
    const out = try canonicalizeArgs(a, " { \"pattern\" : \"needle\" ,\n\"path\" : \"t\\u0061rget.ts\", \"n\": 1.50, \"-i\": true, \"o\": {\"k\" : [1, null]} } ");
    defer a.free(out);
    try std.testing.expectEqualStrings("{\"pattern\":\"needle\",\"path\":\"target.ts\",\"n\":1.50,\"-i\":true,\"o\":{\"k\":[1,null]}}", out);
}

test "sameArgs: raw and canonical spellings of one call match; different calls do not" {
    const a = std.testing.allocator;
    try std.testing.expect(try sameArgs(a, "{\"file_path\": \"x\", \"content\": \"y\"}", "{\"file_path\":\"x\",\"content\":\"y\"}"));
    try std.testing.expect(!try sameArgs(a, "{\"file_path\": \"x\"}", "{\"file_path\":\"z\"}"));
    try std.testing.expect(!try sameArgs(a, "{\"a\":1,\"b\":2}", "{\"b\":2,\"a\":1}"));
    try std.testing.expect(!try sameArgs(a, "{\"k\":1,\"k\":1}", "{\"k\":1}"));
    try std.testing.expect(try sameArgs(a, "not json", "not json"));
}

test "canonicalizeArgsWithAliases: a leading alias in a path argument becomes its target" {
    const a = std.testing.allocator;
    const aliases = [_]PathAlias{ .{ .name = "SEAT", .target = "/state/seats/a-1" }, .{ .name = "WORKSPACE", .target = "/ws" } };
    const cases = [_]struct { in: []const u8, out: []const u8 }{
        .{ .in = "{\"file_path\":\"$SEAT/handoff.md\",\"content\":\"$SEAT/x\"}", .out = "{\"file_path\":\"/state/seats/a-1/handoff.md\",\"content\":\"$SEAT/x\"}" },
        .{ .in = "{\"pattern\":\"x\",\"path\":\"$WORKSPACE\"}", .out = "{\"pattern\":\"x\",\"path\":\"/ws\"}" },
        .{ .in = "{\"notebook_path\":\"$WORKSPACE/n.ipynb\"}", .out = "{\"notebook_path\":\"/ws/n.ipynb\"}" },
        .{ .in = "{\"file_path\":\"$SEAT/../b-1/handoff.md\"}", .out = "{\"file_path\":\"/state/seats/a-1/../b-1/handoff.md\"}" },
        .{ .in = "{\"file_path\":\"$SEATS/x\"}", .out = "{\"file_path\":\"$SEATS/x\"}" },
        .{ .in = "{\"file_path\":\"a/$SEAT/x\"}", .out = "{\"file_path\":\"a/$SEAT/x\"}" },
        .{ .in = "{\"command\":\"cat $SEAT/packet.md\"}", .out = "{\"command\":\"cat $SEAT/packet.md\"}" },
        .{ .in = "{\"o\":{\"file_path\":\"$SEAT/x\"}}", .out = "{\"o\":{\"file_path\":\"$SEAT/x\"}}" },
    };
    for (cases) |case| {
        const out = try canonicalizeArgsWithAliases(a, case.in, &aliases);
        defer a.free(out);
        try std.testing.expectEqualStrings(case.out, out);
    }
    const plain = try canonicalizeArgs(a, "{\"file_path\":\"$SEAT/x\"}");
    defer a.free(plain);
    try std.testing.expectEqualStrings("{\"file_path\":\"$SEAT/x\"}", plain);
}

test "canonicalizeArgs: duplicate keys at any level are refused" {
    const a = std.testing.allocator;
    try std.testing.expectError(error.DuplicateArgumentKey, canonicalizeArgs(a, "{\"file_path\":\"a\",\"file_path\":\"b\"}"));
    try std.testing.expectError(error.DuplicateArgumentKey, canonicalizeArgs(a, "{\"pattern\":\"x\",\"-i\":true,\"-n\":true,\"-i\":true,\"-n\":true}"));
    try std.testing.expectError(error.DuplicateArgumentKey, canonicalizeArgs(a, "{\"o\":{\"k\":1,\"k\":1}}"));
}

test "canonicalizeArgs: arguments nested 300 levels deep are refused, not written back" {
    const a = std.testing.allocator;
    const deep = try json_depth.nested(a, "{\"command\":\"true\",\"x\":", 300, "}");
    defer a.free(deep);
    try std.testing.expectError(error.ArgumentsTooDeep, canonicalizeArgs(a, deep));
    try std.testing.expect(!try sameArgs(a, deep, "{\"command\":\"true\"}"));
    const at_limit = try json_depth.nested(a, "{\"command\":\"true\",\"x\":", json_depth.max_depth - 1, "}");
    defer a.free(at_limit);
    const canonical = try canonicalizeArgs(a, at_limit);
    defer a.free(canonical);
    try std.testing.expectEqualStrings(at_limit, canonical);
}

test "canonicalizeArgs: anything but one JSON object is refused" {
    const a = std.testing.allocator;
    for ([_][]const u8{ "", "ls", "[]", "\"x\"", "{\"a\":1", "{\"a\":1}{}", "{\"a\":1,}" }) |bad| {
        try std.testing.expectError(error.InvalidArgumentsJson, canonicalizeArgs(a, bad));
    }
    const empty = try canonicalizeArgs(a, " {} ");
    defer a.free(empty);
    try std.testing.expectEqualStrings("{}", empty);
}

test "spawnCaptureStdout echo" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // POSIX 专属测试脚手架(spawn 命令/shell hook/系统文件/Seatbelt)
    const argv = [_]?[*:0]const u8{ "/bin/echo", "hello", null };
    const out = try spawnCaptureStdout(argv[0..argv.len], std.testing.allocator);
    defer std.testing.allocator.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "hello") != null);
}

test "spawnCaptureStdoutAbortable without abort behaves same as base" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // POSIX 专属测试脚手架(spawn 命令/shell hook/系统文件/Seatbelt)
    const argv = [_]?[*:0]const u8{ "/bin/echo", "world", null };
    const out = try spawnCaptureStdoutAbortable(argv[0..argv.len], std.testing.allocator, null);
    defer std.testing.allocator.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "world") != null);
}

test "spawnCaptureStdoutAbortable returns error.Aborted when abort pre-set" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // spawn /bin/sleep 等 POSIX 命令
    var sig = AbortSignal.init();
    sig.abort(.user_ctrl_c);
    const argv = [_]?[*:0]const u8{ "/bin/sleep", "10", null };
    const result = spawnCaptureStdoutAbortable(argv[0..argv.len], std.testing.allocator, &sig);
    try std.testing.expectError(error.Aborted, result);
}

test "spawnCaptureStdoutAbortable: abort mid-run kills process" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // spawn /bin/sleep 等 POSIX 命令
    var sig = AbortSignal.init();
    const argv = [_]?[*:0]const u8{ "/bin/sleep", "5", null };

    // 200ms 后触发 abort
    const t0 = nowMs();
    const trigger = try std.Thread.spawn(.{}, struct {
        fn run(s: *AbortSignal) void {
            util_time.sleepMs(200);
            s.abort(.user_ctrl_c);
        }
    }.run, .{&sig});

    const result = spawnCaptureStdoutAbortable(argv[0..argv.len], std.testing.allocator, &sig);
    trigger.join();
    const dt = nowMs() - t0;

    try std.testing.expectError(error.Aborted, result);
    // killGroup 含 2s sleep（SIGTERM 后等），所以总时间应该在 ~2s 左右但 < 5s
    try std.testing.expect(dt < 4500);
}

test "spawnCaptureStdoutCapped 截断无限输出且不挂死" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // spawn /bin/sleep 等 POSIX 命令
    const a = std.testing.allocator;
    // `yes` 无限打印,无 cap 会挂死;cap=8KB 必须很快返回 ≤ 略多于 8KB。
    var argv = [_]?[*:0]const u8{ "/usr/bin/yes", "abcdefgh", null };
    const out = spawnCaptureStdoutCapped(argv[0..argv.len], a, null, 5000, 8 * 1024) catch |e| {
        // 某些环境 yes 路径不同 → 跳过(不算失败)
        if (e == error.SpawnError or e == error.ChildExecFailed) return;
        return e;
    };
    defer a.free(out);
    // 读到了内容,且被 cap 截断在合理范围(cap + 一次 read buffer 4KB 余量内)
    try std.testing.expect(out.len >= 8 * 1024);
    try std.testing.expect(out.len < 8 * 1024 + 8 * 1024);
}

test "readAllFromFdCapped:超 cap 返 FileTooLarge、cap 内正常读(轴A 统一入口)" {
    const a = std.testing.allocator;
    var path_buf: [512]u8 = undefined;
    const path = tt.path(&path_buf, "readcapped-test.txt");
    const fd_w = pfs.open(path.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
    try std.testing.expect(fd_w >= 0);
    var payload: [10000]u8 = undefined;
    @memset(&payload, 'z');
    _ = pfs.write(fd_w, &payload); // 10KB
    _ = pfs.close(fd_w);
    defer pfs.unlinkPath(path.ptr) catch {};

    // cap=5KB < 10KB → FileTooLarge。
    {
        const fd = pfs.openZ(path, .{ .ACCMODE = .RDONLY }, 0) catch unreachable;
        defer pfs.close(fd);
        try std.testing.expectError(error.FileTooLarge, readAllFromFdCapped(fd, a, 5 * 1024));
    }
    // cap=1MB > 10KB → 正常读全。
    {
        const fd = pfs.openZ(path, .{ .ACCMODE = .RDONLY }, 0) catch unreachable;
        defer pfs.close(fd);
        const r = try readAllFromFdCapped(fd, a, 1024 * 1024);
        defer a.free(r);
        try std.testing.expectEqual(@as(usize, 10000), r.len);
    }
    // cap=0 → 不限,读全。
    {
        const fd = pfs.openZ(path, .{ .ACCMODE = .RDONLY }, 0) catch unreachable;
        defer pfs.close(fd);
        const r = try readAllFromFdCapped(fd, a, 0);
        defer a.free(r);
        try std.testing.expectEqual(@as(usize, 10000), r.len);
    }
}

test "spawnCaptureWithStderrTimed:max_bytes 封顶无限输出 killpg 止血不挂死(P0 轴A)" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // spawn /bin/sleep 等 POSIX 命令
    const a = std.testing.allocator;
    const t0 = nowMs();
    // `yes` 无限打印 stdout;无 cap 会挂到 timeout;cap=32KB → 读够即 killpg,快速返回 ≤ 略多于 32KB。
    var argv = [_]?[*:0]const u8{ "/usr/bin/yes", "abcdefgh", null };
    const out = spawnCaptureWithStderrTimed(argv[0..argv.len], a, null, 8000, null, 32 * 1024, null) catch |e| {
        if (e == error.SpawnError or e == error.ChildExecFailed) return; // 环境无 yes → 跳过
        return e;
    };
    defer a.free(out.stdout);
    defer a.free(out.stderr);
    const dt = nowMs() - t0;
    // 封顶:stdout 读到 ~32KB 就止血(cap + 4KB read buffer 余量),不是无限;killGroup 含 2s sleep。
    try std.testing.expect(out.stdout.len >= 32 * 1024);
    try std.testing.expect(out.stdout.len < 32 * 1024 + 8 * 1024);
    try std.testing.expect(dt < 5000); // 远快于 8000ms timeout → 证明是 cap 而非超时才停
}

test "spawnCaptureToSpoolTimed captures both channels without full buffers" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    const root = root_buffer[0..root_len];
    var argv = [_]?[*:0]const u8{ "/bin/sh", "-c", "printf native-out; printf native-err >&2", null };
    var captured = try spawnCaptureToSpoolTimed(
        &argv,
        allocator,
        root,
        null,
        5_000,
        null,
        64 * 1024,
        8 * 1024,
        null,
    );
    defer captured.deinit();
    try std.testing.expect(captured.capture_complete);
    const stdout = try captured.stdout.readRangeAlloc(allocator, 0, @intCast(captured.stdout.bytes));
    defer allocator.free(stdout);
    const stderr = try captured.stderr.readRangeAlloc(allocator, 0, @intCast(captured.stderr.bytes));
    defer allocator.free(stderr);
    try std.testing.expectEqualStrings("native-out", stdout);
    try std.testing.expectEqualStrings("native-err", stderr);
}

test "spawnCaptureToSpoolTimed kills an unbounded producer and seals a partial receipt" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    const root = root_buffer[0..root_len];
    var argv = [_]?[*:0]const u8{ "/usr/bin/yes", "spooled", null };
    var captured = try spawnCaptureToSpoolTimed(
        &argv,
        allocator,
        root,
        null,
        5_000,
        null,
        32 * 1024,
        4 * 1024,
        null,
    );
    defer captured.deinit();
    try std.testing.expect(!captured.capture_complete);
    try std.testing.expect(captured.stdout.bytes <= 32 * 1024);
    try std.testing.expect(captured.stdout.bytes > 0);
}

const ExitHold = struct {
    waits: [32]u64 = undefined,
    len: usize = 0,
    proc: ?process.ProcHandle = null,
    release_dir: ?std.Io.Dir = null,
    released: bool = false,

    const RELEASE_AFTER_WAITS = 8;
    const RELEASE_FILE = "release";

    fn hook(self: *ExitHold) ExitWaitHook {
        return .{ .ctx = self, .on_wait = onWait };
    }

    fn onWait(ctx: *anyopaque, proc: process.ProcHandle, wait_ms: u64) void {
        const self: *ExitHold = @ptrCast(@alignCast(ctx));
        self.proc = proc;
        if (self.len < self.waits.len) {
            self.waits[self.len] = wait_ms;
            self.len += 1;
        }
        const dir = self.release_dir orelse return;
        if (self.released or self.len < RELEASE_AFTER_WAITS) return;
        dir.writeFile(std.testing.io, .{ .sub_path = RELEASE_FILE, .data = "" }) catch return;
        self.released = true;
    }

    fn recorded(self: *const ExitHold) []const u64 {
        return self.waits[0..self.len];
    }
};

test "spawnCaptureToSpoolTimed polls a running child for exit with a doubling wait" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var hold = ExitHold{ .release_dir = tmp.dir };
    test_exit_wait_hook = hold.hook();
    defer test_exit_wait_hook = null;
    var argv = [_]?[*:0]const u8{ "/bin/sh", "-c", "printf held; while [ ! -e " ++ ExitHold.RELEASE_FILE ++ " ]; do /bin/sleep 0.01; done", null };
    var captured = try spawnCaptureToSpoolTimed(
        &argv,
        allocator,
        root,
        null,
        10_000,
        null,
        64 * 1024,
        8 * 1024,
        root,
    );
    defer captured.deinit();
    try std.testing.expect(captured.capture_complete);
    try std.testing.expectEqual(@as(i32, 0), captured.exit_code);
    const stdout = try captured.stdout.readRangeAlloc(allocator, 0, @intCast(captured.stdout.bytes));
    defer allocator.free(stdout);
    try std.testing.expectEqualStrings("held", stdout);
    const waits = hold.recorded();
    try std.testing.expect(waits.len >= ExitHold.RELEASE_AFTER_WAITS);
    try std.testing.expectEqualSlices(u64, &.{ 1, 2, 4, 8, 16, 25, 25, 25 }, waits[0..ExitHold.RELEASE_AFTER_WAITS]);
    for (waits[ExitHold.RELEASE_AFTER_WAITS..]) |wait_ms| try std.testing.expectEqual(@as(u64, 25), wait_ms);
}

test "spawnCaptureToSpoolTimed stops and reaps a child that closed its output and keeps running" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var hold = ExitHold{};
    test_exit_wait_hook = hold.hook();
    defer test_exit_wait_hook = null;
    var argv = [_]?[*:0]const u8{ "/bin/sh", "-c", "exec >&- 2>&-; exec /bin/sleep 30", null };
    const began = nowMs();
    try std.testing.expectError(error.Timeout, spawnCaptureToSpoolTimed(
        &argv,
        std.testing.allocator,
        root,
        null,
        400,
        null,
        64 * 1024,
        8 * 1024,
        null,
    ));
    const elapsed = nowMs() - began;
    try std.testing.expect(elapsed >= 400);
    try std.testing.expect(elapsed < 5000);
    try std.testing.expect(hold.len > 0);
    const pid = hold.proc.?;
    try std.testing.expectEqual(@as(c_int, -1), std.c.kill(pid, @enumFromInt(0)));
    try std.testing.expect(pfs.lastErrnoIs(.SRCH));
    try std.testing.expectEqual(@as(c_int, -1), std.c.kill(-pid, @enumFromInt(0)));
    try std.testing.expect(pfs.lastErrnoIs(.SRCH));
}

test "validToolCallId accepts 1..1024 bytes and rejects empty or oversized ids" {
    try std.testing.expect(!validToolCallId(""));
    try std.testing.expect(validToolCallId("a"));
    const max_id = "b" ** MAX_TOOL_CALL_ID_BYTES;
    const too_long = "c" ** (MAX_TOOL_CALL_ID_BYTES + 1);
    try std.testing.expect(validToolCallId(max_id));
    try std.testing.expect(!validToolCallId(too_long));
    const utf8_max = ("中" ** 341) ++ "a";
    const utf8_over = "中" ** 342;
    try std.testing.expectEqual(@as(usize, MAX_TOOL_CALL_ID_BYTES), utf8_max.len);
    try std.testing.expectEqual(@as(usize, MAX_TOOL_CALL_ID_BYTES + 2), utf8_over.len);
    try std.testing.expect(validToolCallId(utf8_max));
    try std.testing.expect(!validToolCallId(utf8_over));
}
