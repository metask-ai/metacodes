//! **daemon serve(U10-D,单 session MVP)** —— `metacodes serve [port]`:常驻进程,经
//! SessionRegistry+SessionHost+app_driver 跑一个真 session,HTTP/SSE transport(复用 WebServer),
//! SIGINT 优雅关停。**证明 daemon 机器全链**:message→agent_loop→journal→SSE + shutdown。
//!
//! **多 session(/s/<id>/*)= U10-C**(WebServer 多 session 化 + rich attach StateSource,下一轮);
//! 本 MVP 单 session,state_fn 用 trivial "{}"(rich /state 附着待 U10-C)。
//!
//! **关停顺序(关键正确性,显式非 defer)**:transport 先停(HTTP 线程不再碰 host)→ 再 reg.shutdownAll
//! (driver join + host destroy 释放 journal/inbox)→ 最后 defer 清 wb/config_sink(driver 已 join,安全)。
//! 顺序错则 UAF:wb.deinit 早于 driver join → driver 用已释放 wb。

const std = @import("std");
const app_mod = @import("metacodes-runner").app_root;
const time = @import("metacodes-base").util.time;
const log = @import("metacodes-base").util.log;
const registry = @import("registry.zig");
const app_driver = @import("app_driver.zig");
const shutdown = @import("../host_shutdown.zig");
const web_session = @import("../web/session.zig");
const WebBackend = @import("../web/backend.zig").WebBackend;
const server_mod = @import("../web/server.zig");
const WebServer = server_mod.WebServer;
const kernel_runtime = @import("../kernel_runtime.zig");

const SessionRegistry = registry.SessionRegistry;
const SessionHost = registry.SessionHost;

// U11:trivialState 已废——复用 web_session.StateSource(rich /state + /command 入队),
// 单/多 session daemon 与 --web 同一份快照与命令面。

/// 跑 daemon(单 session MVP)直到 SIGINT。返回进程退出码。`surface`:bind/token/版本(#251-#253)。
pub fn serve(app: *app_mod.App, allocator: std.mem.Allocator, surface: server_mod.Surface) !u8 {
    _ = allocator; // agent_loop 用 app.allocator(见 app_driver);web 基建用 c_allocator
    const web_alloc = std.heap.c_allocator; // journal/wb/inbox 跨线程并发,须线程安全

    // SIGINT → app.onSigint 调 main 登记的 interrupt_listener(host_shutdown.request)+ app.abort。serve 主循环 poll shutdown.requested()。
    try app.installSigintHandler();

    var reg = SessionRegistry.init(web_alloc);
    defer reg.deinit(); // 最后跑:此时 shutdownAll 已清空 map,只释放(空)map

    // ── 单 session 建立(serve owns per-session 资源) ──────────────────────────
    var dctx: app_driver.DriverCtx = undefined; // wb 定址后填(driver 在 start 后才读,happens-before)
    const host = try SessionHost.create(web_alloc, app.session_id, @ptrCast(&dctx), app_driver.driverFn, null, null);
    var registered = false;
    defer if (!registered) host.destroy();
    // host 建后 journal 就位 → 建 wb 绑 host.journal。
    var wb = WebBackend.init(web_alloc, &host.journal);
    defer wb.deinit(); // driver 已 join(下方显式 shutdownAll)后才跑,安全
    wb.abort = &app.abort;
    wb.usage_totals = &app.usage;
    const kernel = kernel_runtime.started() orelse return error.RuntimeNotStarted;
    const session = try web_session.openAbiSession(app, web_alloc, kernel, &wb);
    defer session.close();
    var abi = web_session.WebAbi{ .gpa = web_alloc, .session = session };
    defer abi.deinit();
    try abi.publish();
    dctx = .{ .app = app, .wb = &wb, .abi = &abi };

    // config 变更 → host.journal(SSE);setConfigEventSink 也 seed snapshot_cache(须在 server.start 前,
    // 对齐 web run() 的 U5 MINOR#3)。
    var config_sink = web_session.WebConfigSink{ .wb = &wb };
    app.setConfigEventSink(config_sink.sink());
    defer app.setConfigEventSink(null);

    // session_lifecycle.created 作 journal 首帧(serve owns lifecycle;closed 在关停显式发)。
    web_session.journalSessionLifecycle(&host.journal, web_alloc, .{ .created = app.session_id.asSlice() });

    defer {
        if (registered) host.stopDriver();
        while (true) {
            abi.stop() catch |err| {
                if (err == error.Busy) {
                    time.sleepMs(1);
                    continue;
                }
                log.err("daemon", "session background stop failed: {s}: {s}", .{ @errorName(err), session.lastRefusal() });
                break;
            };
            break;
        }
        reg.shutdownAll();
    }
    try reg.put(host);
    registered = true;
    try host.start(); // driver 线程起,读 dctx(已填)
    host.abort_fn = app_driver.abortFn;

    // ── transport(复用 WebServer,绑本 session)──────────────────────────────
    // U11(原 U10-C 待补项/task#22):rich /state + /command 都经 web_session.StateSource
    // ——与 --web 完全同一份(seq/roster/config 快照;命令 HTTP 线程只入 host.inbox,
    // driver 独占执行)。
    var state_src = web_session.StateSource{
        .app = app,
        .wb = &wb,
        .inbox = &host.inbox,
        .journal = &host.journal,
        .generating = &host.generating,
        .abi = &abi,
    };
    const srv = try WebServer.start(web_alloc, surface, .{
        .journal = &host.journal,
        .web_backend = &wb,
        .inbox = &host.inbox, // POST /message → host.inbox(driver 消费)
        .abort = &app.abort,
        .generating = &host.generating, // S1:/interrupt 生成期门(driver 维护),空闲期误打不吞下条消息
        .state_ctx = @ptrCast(&state_src),
        .state_fn = &web_session.StateSource.snapshot,
        .command_fn = &web_session.StateSource.command,
        .spans_fn = &web_session.StateSource.spans,
    });

    srv.announce("metacodes daemon (1 session)");

    // ── 主循环:poll 进程级停机 ────────────────────────────────────────────────
    while (!shutdown.requested()) time.sleepMs(50);

    // ── 关停(显式顺序,非 defer)──────────────────────────────────────────────
    // ① transport 先停:HTTP 线程不再碰 host.journal/inbox(先 close journal 唤醒 SSE,再 stop server)。
    host.journal.close();
    srv.stop();
    // ② lifecycle.closed(journal 已 close,append 仍记入 seq 供已连 SSE 收尾)。
    web_session.journalSessionLifecycle(&host.journal, web_alloc, .{ .closed = app.session_id.asSlice() });
    std.debug.print("\ndaemon closed.\n", .{});
    return 0;
}
