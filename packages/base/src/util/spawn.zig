const std = @import("std");
const process = @import("platform").process;
const AbortSignal = @import("abort.zig").AbortSignal;
const log = @import("log.zig");

pub fn captureStdout(
    argv: []const ?[*:0]const u8,
    allocator: std.mem.Allocator,
    abort: ?*const AbortSignal,
    timeout_ms: u64,
    max_bytes: usize,
) ![]u8 {
    logArgv(argv, timeout_ms);
    const AbortBridge = struct {
        fn poll(ctx: ?*const anyopaque) bool {
            const a: *const AbortSignal = @ptrCast(@alignCast(ctx.?));
            return a.isAborted();
        }
    };
    const r = process.captureWithSpawnRetry(argv, allocator, .{
        .timeout_ms = timeout_ms,
        .max_bytes = if (max_bytes == 0) std.math.maxInt(usize) else max_bytes,
        .want_stderr = false,
        .abort_ctx = @ptrCast(abort),
        .abort_poll = if (abort != null) AbortBridge.poll else null,
    }) catch |e| switch (e) {
        error.Timeout => return error.Timeout,
        error.Aborted => return error.Aborted,
        error.OutOfMemory => return error.OutOfMemory,
        error.ChildChdirFailed, error.ChildExecFailed => return e,
        else => return error.SpawnError,
    };
    allocator.free(r.stderr);
    return r.stdout;
}

pub fn logArgv(argv: []const ?[*:0]const u8, timeout_ms: u64) void {
    var buf: [1024]u8 = undefined;
    log.info("spawn", "exec argv=[{s}] timeout_ms={d}", .{ process.describeArgv(&buf, argv), timeout_ms });
}
