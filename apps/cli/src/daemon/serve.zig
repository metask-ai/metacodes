const std = @import("std");
const time = @import("metacodes-base").util.time;
const log = @import("metacodes-base").util.log;
const app_driver = @import("app_driver.zig");
const shutdown = @import("../host_shutdown.zig");
const web_session = @import("../web/session.zig");
const server_mod = @import("../web/server.zig");

pub fn serve(binding: *web_session.SessionBinding, surface: server_mod.Surface) !u8 {
    const web_alloc = std.heap.c_allocator;
    const id = try binding.prepareSingleDaemon();
    const host = try app_driver.attach(binding, web_alloc, id);
    defer binding.deinit();
    defer {
        host.stopDriver();
        while (true) {
            binding.abi.stop() catch |err| {
                if (err == error.Busy) {
                    time.sleepMs(1);
                    continue;
                }
                log.err("daemon", "session background stop failed: {s}: {s}", .{ @errorName(err), binding.abi.session.lastRefusal() });
                break;
            };
            break;
        }
    }
    try host.start();
    host.abort_fn = app_driver.abortFn;

    const srv = try binding.startServer(web_alloc, surface);
    srv.announce("metacodes daemon (1 session)");

    // ── 主循环:poll 进程级停机 ────────────────────────────────────────────────
    while (!shutdown.requested()) time.sleepMs(50);

    // ── 关停(显式顺序,非 defer)──────────────────────────────────────────────
    // ① transport 先停:HTTP 线程不再碰 host.journal/inbox(先 close journal 唤醒 SSE,再 stop server)。
    host.journal.close();
    srv.stop();
    // ② lifecycle.closed(journal 已 close,append 仍记入 seq 供已连 SSE 收尾)。
    web_session.journalSessionLifecycle(&host.journal, web_alloc, .{ .closed = id.asSlice() });
    std.debug.print("\ndaemon closed.\n", .{});
    return 0;
}
