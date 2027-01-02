//! MCP stdio 传输：spawn 子进程，通过其 stdin/stdout 交换 JSON-RPC 消息。
//!
//! MCP spec 2024-11-05 规定 stdio 传输用 **newline-delimited JSON**（NDJSON）：
//! 每条 JSON-RPC 消息独占一行，以 `\n` 结尾。读取端按行切分。
//!
//! 设计：
//! - `StdioTransport.spawn(argv)` 创建子进程，持有 stdin/stdout 两个 pipe fd
//! - `send(json)` 写一行到 stdin
//! - `recvLine(allocator)` 读一行（阻塞，返 []u8 owned）
//! - `close()` 关 pipe，wait 子进程收尾
//!
//! abort-aware:设 `abort` 后,recvLine 用 poll(100ms)守卫阻塞 read,超时查 abort → error.Aborted。
//! 让挂死的 MCP server 能被 Ctrl+C(AbortSignal)打断,不再无限 wedge agent。未设 abort → 退回纯阻塞。

const std = @import("std");
const process = @import("platform").process;
const windows_cmd = @import("platform").windows_cmd;
const AbortSignal = @import("metacodes-base").util.abort.AbortSignal;
const Capture = @import("metacodes-guard").core.tool_result_artifact.Capture;
const util_time = @import("metacodes-base").util.time;
const log = @import("metacodes-base").util.log;

threadlocal var last_batch_rejection: ?windows_cmd.BatchCmdRejection = null;

pub fn takeLastBatchRejection() ?windows_cmd.BatchCmdRejection {
    const rejection = last_batch_rejection;
    last_batch_rejection = null;
    return rejection;
}

fn remainingPollMs(deadline_ms: ?i64) ?u32 {
    const deadline = deadline_ms orelse return 100;
    const left = deadline - util_time.nowMs();
    if (left <= 0) return null;
    return @intCast(@min(left, 100));
}

/// 单行(一条 JSON-RPC 响应/resource)字节上限(轴A OOM 防线)。MCP resource 可合法较大(文件内容),
/// 64MB 对真实响应绰绰;超此值必是无 `\n` 的病态/恶意巨型行 → 断帧报错 error.McpLineTooLarge。
const MAX_MCP_LINE_BYTES: usize = 64 * 1024 * 1024;

pub const StdioTransport = struct {
    child: process.PipeChild,
    read_buf: std.ArrayList(u8),
    read_buf_pos: usize = 0,
    allocator: std.mem.Allocator,
    /// 可选中断信号(callTool 期设);null=纯阻塞(如 initialize 短握手)。
    abort: ?*const AbortSignal = null,
    /// Optional absolute deadline (`util_time.nowMs()` scale). A child that
    /// accepts a request and then emits no newline would otherwise block the
    /// caller forever; with a deadline the read fails instead. `null` keeps the
    /// original blocking behaviour.
    deadline_ms: ?i64 = null,
    torn: bool = false,

    /// spawn 子进程。argv 以 null 结尾，argv[0] 是绝对路径或在 PATH 内。
    /// 走可移植 platform/process.spawnPipes（POSIX fork+pipe / Windows CreateProcessW+CreatePipe）。
    pub fn spawn(allocator: std.mem.Allocator, argv: []const ?[*:0]const u8) !StdioTransport {
        return spawnWith(allocator, argv, .{});
    }

    /// `spawn` with an explicit environment, working directory and stderr
    /// destination (see `platform.process.PipeSpawnOptions`).
    pub fn spawnWith(
        allocator: std.mem.Allocator,
        argv: []const ?[*:0]const u8,
        options: process.PipeSpawnOptions,
    ) !StdioTransport {
        last_batch_rejection = null;
        var pipe_options = options;
        pipe_options.allow_batch_wrapper = true;
        const child = process.spawnPipesWith(argv, pipe_options) catch {
            // 子进程报了具体原因(程序不存在/不可执行)就记进日志;错误名保持 SpawnFailed,
            // 调用方语义不动。过去这里 spawn "成功"、server 立刻死、握手再撞 McpServerCrashed,
            // 原因全程无人知道。
            if (process.takeLastSpawnFailure()) |failure| {
                last_batch_rejection = failure.batch_rejection;
                var code_buf: [256]u8 = undefined;
                const argv0: []const u8 = if (argv.len > 0 and argv[0] != null) std.mem.span(argv[0].?) else "?";
                log.warn("mcp", "cannot start MCP server {s}: {s} failed ({s})", .{ argv0, @tagName(failure.step), failure.describeCode(&code_buf) });
            }
            return error.SpawnFailed;
        };
        var stripped_buf: [160]u8 = undefined;
        if (windows_cmd.formatStrippedPathDiagnostic(child.stripped_batch_path_segments, &stripped_buf)) |diag| {
            log.warn("mcp", "{s}", .{diag});
        }
        return .{
            .child = child,
            .read_buf = .empty,
            .allocator = allocator,
        };
    }

    /// 写一行 JSON。自动追加 '\n'。设了 `deadline_ms` 时,写前先 poll:子进程
    /// 停止排空 stdin 会让管道写在填满后阻塞,没有这一步 deadline 只覆盖读半程。
    pub fn send(self: *StdioTransport, json: []const u8) !void {
        if (self.torn) return error.McpConnectionFatal;
        var total: usize = 0;
        while (total < json.len) {
            try self.awaitWritable();
            self.torn = true;
            const n = self.child.writeWithDeadline(json[total..], self.deadline_ms) catch |err| return switch (err) {
                error.Timeout => error.Timeout,
                error.WriteFailed => error.WriteFailed,
            };
            if (n == 0) return error.WriteFailed;
            total += n;
        }
        try self.awaitWritable();
        const newline_n = self.child.writeWithDeadline("\n", self.deadline_ms) catch |err| return switch (err) {
            error.Timeout => error.Timeout,
            error.WriteFailed => error.WriteFailed,
        };
        if (newline_n == 0) return error.WriteFailed;
        self.torn = false;
    }

    fn awaitWritable(self: *StdioTransport) !void {
        if (self.deadline_ms == null) return;
        while (true) {
            const slice = remainingPollMs(self.deadline_ms) orelse return error.Timeout;
            if (self.child.pollWritable(slice)) return;
        }
    }

    /// 读一行（不含 '\n'）。阻塞直到拿到一行或 EOF。
    /// 返回 owned bytes；EOF 且缓冲区空时返 error.Eof。
    pub fn recvLine(self: *StdioTransport) ![]u8 {
        var chunk: [4096]u8 = undefined;
        while (true) {
            // 先看缓冲区里有没有换行
            if (std.mem.indexOfScalarPos(u8, self.read_buf.items, self.read_buf_pos, '\n')) |nl| {
                const line = self.read_buf.items[self.read_buf_pos..nl];
                const owned = try self.allocator.dupe(u8, line);
                self.read_buf_pos = nl + 1;
                // 压缩 buffer（避免无限增长）
                if (self.read_buf_pos > 4096) {
                    std.mem.copyForwards(u8, self.read_buf.items, self.read_buf.items[self.read_buf_pos..]);
                    self.read_buf.items.len -= self.read_buf_pos;
                    self.read_buf_pos = 0;
                }
                return owned;
            }
            // abort-aware:有 abort 时 pollReadable 守卫阻塞 read——超时(100ms)回查 abort,中断即返 error.Aborted。
            // 可移植:POSIX poll / Windows PeekNamedPipe(见 platform/process.PipeChild.pollReadable)。
            if (self.abort != null or self.deadline_ms != null) {
                while (true) {
                    if (self.abort) |ab| {
                        if (ab.isAborted()) return error.Aborted;
                    }
                    const slice = remainingPollMs(self.deadline_ms) orelse return error.Timeout;
                    if (self.child.pollReadable(slice)) break; // 有数据/EOF/错误 → 下面 read
                }
            }
            // 读更多
            const n = self.child.read(&chunk);
            if (n < 0) return error.ReadFailed;
            if (n == 0) {
                if (self.read_buf_pos >= self.read_buf.items.len) return error.Eof;
                // EOF 但缓冲区有残留，按"无换行的最后一行"返回
                const tail = try self.allocator.dupe(u8, self.read_buf.items[self.read_buf_pos..]);
                self.read_buf_pos = self.read_buf.items.len;
                return tail;
            }
            try self.read_buf.appendSlice(self.allocator, chunk[0..@as(usize, @intCast(n))]);
            // 轴A OOM 防线:单行(一条响应/resource)无换行时 read_buf 会无界增长。超上限断帧报错,
            // 而非把 GB 级单行 JSON 全堆进内存(恶意/超大 MCP resource)。
            if (self.read_buf.items.len - self.read_buf_pos > MAX_MCP_LINE_BYTES) return error.McpLineTooLarge;
        }
    }

    /// Receive one NDJSON frame directly into a kernel-private capture. Bytes
    /// already buffered by a preceding control response are drained first;
    /// bytes after the terminating newline remain available to the next frame.
    /// The line itself is never assembled in `read_buf`.
    pub fn recvLineCapture(self: *StdioTransport, capture: *Capture) !void {
        if (self.read_buf_pos < self.read_buf.items.len) {
            if (std.mem.indexOfScalarPos(u8, self.read_buf.items, self.read_buf_pos, '\n')) |nl| {
                try capture.write(self.read_buf.items[self.read_buf_pos..nl]);
                self.read_buf_pos = nl + 1;
                self.compactReadBuffer();
                return;
            }
            try capture.write(self.read_buf.items[self.read_buf_pos..]);
            self.read_buf.clearRetainingCapacity();
            self.read_buf_pos = 0;
        }

        var chunk: [32 * 1024]u8 = undefined;
        while (true) {
            if (self.abort != null or self.deadline_ms != null) {
                while (true) {
                    if (self.abort) |ab| {
                        if (ab.isAborted()) return error.Aborted;
                    }
                    const slice = remainingPollMs(self.deadline_ms) orelse return error.Timeout;
                    if (self.child.pollReadable(slice)) break;
                }
            }
            const n = self.child.read(&chunk);
            if (n < 0) return error.ReadFailed;
            if (n == 0) {
                if (capture.bytes == 0) return error.Eof;
                return;
            }
            const bytes = chunk[0..@as(usize, @intCast(n))];
            if (std.mem.indexOfScalar(u8, bytes, '\n')) |nl| {
                try capture.write(bytes[0..nl]);
                if (nl + 1 != bytes.len)
                    try self.read_buf.appendSlice(self.allocator, bytes[nl + 1 ..]);
                return;
            }
            try capture.write(bytes);
        }
    }

    fn compactReadBuffer(self: *StdioTransport) void {
        if (self.read_buf_pos == self.read_buf.items.len) {
            self.read_buf.clearRetainingCapacity();
            self.read_buf_pos = 0;
        } else if (self.read_buf_pos > 4096) {
            std.mem.copyForwards(u8, self.read_buf.items, self.read_buf.items[self.read_buf_pos..]);
            self.read_buf.items.len -= self.read_buf_pos;
            self.read_buf_pos = 0;
        }
    }

    pub fn close(self: *StdioTransport) void {
        self.child.closeStdin(); // EOF → 子进程正常退出
        self.child.closeStdout();
        self.child.terminate(); // kill 整组 + 回收（closeStdin 的 EOF 已让多数 server 自退，此为兜底）
        self.read_buf.deinit(self.allocator);
    }
};

// ============================================================================
// Tests（用 cat 做最简 echo server，验证 send/recv 往返）
// ============================================================================

const testing = std.testing;

test "StdioTransport: cat echoes lines" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // POSIX 专属测试脚手架(spawn 命令/shell hook/系统文件/Seatbelt)
    const allocator = testing.allocator;
    const argv = [_]?[*:0]const u8{ "/bin/cat", null };
    var t = try StdioTransport.spawn(allocator, argv[0..]);
    defer t.close();

    try t.send("hello");
    const line = try t.recvLine();
    defer allocator.free(line);
    try testing.expectEqualStrings("hello", line);
}

test "StdioTransport: multiple lines preserve order" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // POSIX 专属测试脚手架(spawn 命令/shell hook/系统文件/Seatbelt)
    const allocator = testing.allocator;
    const argv = [_]?[*:0]const u8{ "/bin/cat", null };
    var t = try StdioTransport.spawn(allocator, argv[0..]);
    defer t.close();

    try t.send("one");
    try t.send("two");
    try t.send("three");
    const l1 = try t.recvLine();
    defer allocator.free(l1);
    const l2 = try t.recvLine();
    defer allocator.free(l2);
    const l3 = try t.recvLine();
    defer allocator.free(l3);
    try testing.expectEqualStrings("one", l1);
    try testing.expectEqualStrings("two", l2);
    try testing.expectEqualStrings("three", l3);
}

test "StdioTransport: EOF after close returns error" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // POSIX 专属测试脚手架(spawn 命令/shell hook/系统文件/Seatbelt)
    const allocator = testing.allocator;
    // `/bin/sh -c true`,不是 `/bin/true`:macOS 上没有 /bin/true(只有 /usr/bin/true)。这个测试
    // 此前在 macOS 上一直"绿":exec 失败的子进程静默退出 127,父端读到的 EOF 恰好是它要的 EOF。
    // 子进程报告通道把那次 exec 失败暴露成 SpawnFailed 之后,它才第一次真的测到"子进程退出后 EOF"。
    const argv = [_]?[*:0]const u8{ "/bin/sh", "-c", "true", null };
    var t = try StdioTransport.spawn(allocator, argv[0..]);
    defer t.close();
    // 子进程立即退出，EOF
    const result = t.recvLine();
    try testing.expectError(error.Eof, result);
}

test "StdioTransport: Windows blocked stdin write honors deadline" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    // A long built-in cmd loop keeps cmd.exe alive without reading stdin.  It
    // has no child process for PipeChild.terminate to orphan. A payload larger
    // than the named-pipe buffer forces a pending overlapped WriteFile, which
    // must be cancelled at the transport deadline rather than parking the
    // daemon.
    const allocator = testing.allocator;
    const argv = [_]?[*:0]const u8{ "cmd.exe", "/c", "for /L %i in (1,1,10000000) do @rem", null };
    var t = try StdioTransport.spawn(allocator, argv[0..]);
    defer t.close();
    t.deadline_ms = util_time.nowMs() + 250;
    const payload = "x" ** (2 * 1024 * 1024);
    try testing.expectError(error.Timeout, t.send(payload));
}

test "StdioTransport: a send its deadline cut short refuses every later send" {
    const allocator = testing.allocator;
    const argv: []const ?[*:0]const u8 = if (@import("builtin").os.tag == .windows)
        &.{ "cmd.exe", "/c", "for /L %i in (1,1,10000000) do @rem", null }
    else
        &.{ "/bin/sh", "-c", "exec sleep 30", null };
    var t = try StdioTransport.spawn(allocator, argv);
    defer t.close();
    t.deadline_ms = util_time.nowMs() + 250;
    const payload = "x" ** (2 * 1024 * 1024);
    try testing.expectError(error.Timeout, t.send(payload));
    try testing.expect(t.torn);
    t.deadline_ms = util_time.nowMs() + 250;
    try testing.expectError(error.McpConnectionFatal, t.send("{}"));
}
