const std = @import("std");
const app_mod = @import("metacodes-runner").app_root;
const time = @import("metacodes-base").util.time;
const log = @import("metacodes-base").util.log;
const registry = @import("registry.zig");
const app_driver = @import("app_driver.zig");
const shutdown = @import("../host_shutdown.zig");
const web_session = @import("../web/session.zig");
const server_mod = @import("../web/server.zig");
const WebServer = server_mod.WebServer;
const kernel_runtime = @import("../kernel_runtime.zig");

const SessionHost = registry.SessionHost;

// U11:trivialState 已废——复用 web_session.StateSource(rich /state + /command 入队),
// 单/多 session daemon 与 --web 同一份快照与命令面。

/// 跑 daemon(单 session MVP)直到 SIGINT。返回进程退出码。`surface`:bind/token/版本(#251-#253)。
pub fn serve(app: *app_mod.App, allocator: std.mem.Allocator, surface: server_mod.Surface) !u8 {
    _ = allocator; // agent_loop 用 app.allocator(见 app_driver);web 基建用 c_allocator
    const web_alloc = std.heap.c_allocator; // journal/wb/inbox 跨线程并发,须线程安全

    // SIGINT → app.onSigint 调 main 登记的 interrupt_listener(host_shutdown.request)+ app.abort。serve 主循环 poll shutdown.requested()。
    try app.installSigintHandler();

    const kernel = kernel_runtime.started() orelse return error.RuntimeNotStarted;

    // ── 单 session 建立(serve owns per-session 资源) ──────────────────────────
    var dctx: app_driver.DriverCtx = undefined; // wb 定址后填(driver 在 start 后才读,happens-before)
    const host = try SessionHost.create(web_alloc, app.session_id, @ptrCast(&dctx), app_driver.driverFn, null, null);
    // host 建后 journal 就位 → 建 wb 绑 host.journal。
    const resources = try @import("../web/abi_host.zig").OwnedBackend.adopt(web_alloc, &host.journal, host, SessionHost.releaseAfterSession);
    resources.inbox = &host.inbox;
    const wb = &resources.backend;
    wb.abort = &app.abort;
    wb.usage_totals = &app.usage;
    const session = try web_session.openAbiSession(app, web_alloc, kernel, resources.callbacks());
    defer session.close() catch |err| {
        log.err("daemon", "Session destroy refused; retaining callbacks: {s}: {s}", .{ @errorName(err), session.lastRefusal() });
        session.deferClose();
    };
    var abi = web_session.WebAbi{ .gpa = web_alloc, .session = session };
    defer abi.deinit();
    try abi.publish();
    dctx = .{ .app = app, .wb = wb, .abi = &abi };

    // config 变更 → host.journal(SSE);setConfigEventSink 也 seed snapshot_cache(须在 server.start 前,
    // 对齐 web run() 的 U5 MINOR#3)。
    var config_sink = web_session.WebConfigSink{ .wb = wb, .mode_source = .kernel };
    app.setConfigEventSink(config_sink.sink());
    defer app.setConfigEventSink(null);

    // session_lifecycle.created 作 journal 首帧(serve owns lifecycle;closed 在关停显式发)。
    web_session.journalSessionLifecycle(&host.journal, web_alloc, .{ .created = app.session_id.asSlice() });

    defer {
        host.stopDriver();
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
    }
    try host.start(); // driver 线程起,读 dctx(已填)
    host.abort_fn = app_driver.abortFn;

    // ── transport(复用 WebServer,绑本 session)──────────────────────────────
    // U11(原 U10-C 待补项/task#22):rich /state + /command 都经 web_session.StateSource
    // ——与 --web 完全同一份(seq/roster/config 快照;命令 HTTP 线程只入 host.inbox,
    // driver 独占执行)。
    var state_src = web_session.StateSource{
        .app = app,
        .wb = wb,
        .inbox = &host.inbox,
        .journal = &host.journal,
        .generating = &host.generating,
        .abi = &abi,
    };
    const srv = try WebServer.start(web_alloc, surface, .{
        .journal = &host.journal,
        .web_backend = wb,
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
