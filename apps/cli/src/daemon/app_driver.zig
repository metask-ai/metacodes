//! **daemon 真 App driver(U10-D)** —— SessionHost 的 driver_fn:跑真 agent_loop,消费 host.inbox
//! → host.journal。**复用 web/session.zig 的 buildWebOptions**(与 web run() 同一份 Options,不漂移)。
//!
//! **职责边界(与 serve 分工)**:driver **只跑循环**(消息→run→journal)。per-session 资源
//! (wb/config_sink/ui_requester/lifecycle)由 **serve 建**——因为 wb 是 driver↔transport **共享**
//! 资源(transport 的 StateSource 要 wb.pendingId() + /respond 路由回本 wb),必须 serve 建、经
//! DriverCtx.wb 传给 driver + 同时给 WebServer。setup/teardown 顺序对齐 web run() 的 defer 契约,
//! 集中在 serve(见 serve.zig)。
//!
//! **allocator 分裂(与 web run() 一致,'allocator 一致铁律')**:
//! - **app.allocator**(App arena,与 app.conversation 同源)→ agent_loop.run + scoped_recall。
//! - **host.allocator**(serve 建 host 时的 web_alloc/c_allocator,线程安全)→ msg free / 命令批的回显。
//!
//! **journal**:与 web run() 同一套 wire v1 行(#444)——Run 由 startSubmission / beginPlannedRun
//! 开始(wb.beginRun,user_message 带 run_id),由 announceRunFinished / announceRunFailed 结束
//! (run_done);其间内核事件经 wb 带同一 run_id。
//!
//! **线程**:driver_fn 在 SessionHost 线程跑。App arena 单线程(每 session 一个 App,本 driver 唯一
//! toucher);host.journal/wb 线程安全(c_alloc)。

const std = @import("std");
const app_mod = @import("metacodes-runner").app_root;
const agent_loop = @import("metacodes-internal").core.agent_loop;
const project_activation = @import("metacodes-internal").core.project_rule_activation;
const run_journal = @import("metacodes-internal").core.tool_observation_journal;
const web_session = @import("../web/session.zig");
const WebBackend = @import("../web/backend.zig").WebBackend;
const registry = @import("registry.zig");
const SessionHost = registry.SessionHost;
const abort = @import("metacodes-internal").util.abort;
const time = @import("metacodes-internal").util.time;
const log = @import("metacodes-internal").util.log;

/// driver 注入上下文:该 session 的 App + 共享 wb(serve 建)。
pub const DriverCtx = struct {
    app: *app_mod.App,
    wb: *WebBackend, // serve 建、绑 host.journal,driver 取 backend() 喂 agent_loop
};

/// SessionHost.abort_fn:中断该 session 的 in-flight run(戳 app.abort)。requestStop/stopDriver 调它 →
/// agent_loop 的网络 IO 阻塞立即返回,join 不挂(见 registry.SessionHost.destroy)。
/// A socket read blocked on a silent provider never polls the flag, so the
/// in-flight request is shut down as well (the TUI's SIGINT bridge does the
/// same); a request that registers after this sees the flag and shuts itself
/// down. Without it a destroy over HTTP waits out the stream idle limit. This
/// runs off the driver thread while the driver may be switching routes, hence
/// `cancelInFlightRequest` (serialized with the switch) rather than
/// `provider().cancel`.
pub fn abortFn(ctx: *anyopaque, reason: abort.Reason) void {
    const dctx: *DriverCtx = @ptrCast(@alignCast(ctx));
    dctx.app.abort.abort(reason);
    dctx.app.cancelInFlightRequest(&dctx.app.abort);
}

/// SessionHost.driver_fn:真 App 驱动循环(mirror web/session.zig run() 的 outer 循环,用 host 资源)。
/// 退出:host.stopRequested()。**wb/config_sink/lifecycle 由 serve 建/拆,不在此**。
/// **task#18:driver 线程 reap 后台 job 的 done 事件**。job 线程只置 e.status(不能安全用父栈
/// trampoline reporter,后台续跑时早失效)。driver(session 线程)周期排出新终态 job,发
/// agent_lifecycle.done 到 session journal → attach/SSE 客户端实时见后台 agent 完成(不必再轮询 roster)。
fn reapAgentDone(app: *app_mod.App, be: *const @import("metacodes-internal").core.protocol.ui_backend.UiBackend, session: @import("metacodes-internal").core.session_id.SessionId, infra: std.mem.Allocator) void {
    const aj = if (app.agent_jobs) |*a| a else return;
    const infos = aj.drainNewlyDoneForSession(infra, session) catch return;
    defer @import("metacodes-internal").core.agent_job_registry.AgentJobRegistry.freeDoneInfos(infra, infos);
    for (infos) |d| {
        be.emitEvent(session, .{ .agent_lifecycle = .{ .done = .{
            .id = d.id,
            .state = @tagName(d.status),
            .turns = d.turns,
            .tool_calls = d.tool_calls,
            .tokens = d.tokens,
        } } });
    }
}

pub fn driverFn(host: *SessionHost, ctx: *anyopaque) void {
    const dctx: *DriverCtx = @ptrCast(@alignCast(ctx));
    const app = dctx.app;
    const app_alloc = app.allocator; // agent_loop + scoped_recall(与 conversation 同源)
    const infra = host.allocator; // msg free / 命令批的回显(线程安全 c_alloc)
    const wb = dctx.wb;
    const be = wb.backend();
    var lead_mail = @import("../session_service.zig").LeadMail{};

    while (!host.stopRequested()) {
        // U11:斜杠命令(host.inbox,transport 只入队)在 driver 独占点执行——与 web run()
        // 同一 execCommand(execLine canonical 命令面)。带 run 计划的命令(/commit /review
        // /init /retry;append 已在 service 内完成)→ 本轮直接跑 agent_loop,不等 inbox;
        // 这一批命令全部跑完才 beginPlannedRun(Run 的行连续,见 web_session.CommandBatch)。
        var batch: web_session.CommandBatch = .{};
        defer batch.deinit(infra);
        while (host.inbox.popCommand()) |c| {
            defer infra.free(c);
            // 命令执行期也亮 generating(对齐 web run):`!cmd` 可长时间阻塞,不亮则
            // /interrupt 被 409 门挡死——daemon session 没有终端 SIGINT 兜底,必须能中断。
            host.generating.store(true, .seq_cst);
            defer host.generating.store(false, .seq_cst);
            _ = web_session.execCommand(app, wb, infra, c, &batch);
        }
        // 停机窗口:排水期间 requestStop 可能已发——AbortSignal 是 first-reason-wins,
        // 其 user_ctrl_c 会被先落座的 user_interrupt **遮蔽**。此时绝不复位、绝不起 run
        // (复位会清掉停机 abort,让一整轮 un-aborted run 卡住 destroy 的 join);
        // 直接回环,由循环条件 stopRequested 退出。计划中的 Run 尚未 begin,不留半截 Run。
        if (host.stopRequested()) continue;
        // 命令期被打断的残留 interrupt 复位——否则毒化紧随的 pending run / inbox 消息
        // (already-aborted 即刻吞掉)。
        if (app.abort.isAborted() and app.abort.reason() == .user_interrupt) app.abort.reset();

        if (batch.run_planned) {
            web_session.beginPlannedRun(wb, &batch);
        } else {
            var msg = host.inbox.popFront() orelse idle: {
                reapAgentDone(app, &be, host.id, infra); // 空闲期也 reap:后台 job 可能在无新消息时完成
                // #277: a teammate's reply is the lead's next turn.
                if (lead_mail.take(app, infra)) |text| break :idle @import("../web/submission.zig").Submission{ .text = text };
                time.sleepMs(50);
                continue;
            };
            defer msg.deinit(infra); // msg 来自 host.inbox(infra alloc)

            // 与 web run() 同一入口:先应用消息自带的 model/permission_mode,再提交 prompt
            // (service.submitPrompt)、beginRun 并回显 user_message;应用失败 → message_rejected,无 run。
            if (!web_session.startSubmission(app, wb, infra, &msg)) continue;
        }
        // 自此到 announceRunFinished/announceRunFailed 是一个 Run:每条出口都写它的 run_done。

        var lease_report: run_journal.OpenReport = .{};
        var lease_text: [512]u8 = undefined;
        const run_control: ?*project_activation.RunControl = if (app.sessionDir()) |dir|
            project_activation.RunControl.init(
                app_alloc,
                dir,
                app.session_id,
                if (app.project_dir_or_empty().len > 0) app.project_dir_or_empty() else app.cwdAbs(),
                &app.abort,
                &lease_report,
            ) catch |err| {
                log.err("daemon", "run control failed closed: {s}: {s}", .{
                    @errorName(err),
                    run_journal.describeRefusal(&lease_text, err, &lease_report) orelse "",
                });
                web_session.announceRunFailed(wb, @errorName(err));
                continue;
            }
        else
            null;
        defer if (run_control) |control| control.deinit();
        if (run_control != null) if (lease_report.unfinished) |abandoned|
            log.warn("daemon", "{s}", .{run_journal.describeAbandoned(&lease_text, &abandoned)});
        if (run_control) |control| control.requireDetachedIdle(
            (if (app.jobs) |*jobs| jobs.runningCountForOwner(app.session_id) else 0) +|
                (if (app.agent_jobs) |*jobs| jobs.runningCountForSession(app.session_id) else 0),
            app.swarm.hasTeam(),
        ) catch |err| {
            control.finishRun(@errorName(err)) catch {};
            log.err("daemon", "project rules rejected detached workers: {s}", .{@errorName(err)});
            web_session.announceRunFailed(wb, @errorName(err));
            continue;
        };

        const scoped_recall = if (app.kg) |*k| (@import("metacodes-internal").kg.scoped_recall.build(app_alloc, k, &app.conversation, &app.abort, .{ .advisor = app.jevAdvisor() }) catch null) else null;
        defer if (scoped_recall) |s| app_alloc.free(s);

        // 生成期门(S1):transport 的 /interrupt 只在此窗口打 abort。true→run→false(defer 保证异常也复位)。
        host.generating.store(true, .seq_cst);
        defer host.generating.store(false, .seq_cst);

        var options = web_session.buildWebOptions(app, dctx.wb, scoped_recall);
        options.tool_observer = if (run_control) |control| control.observer() else null;
        options.execution_boundary = if (run_control) |control| control.executionBoundary() else null;
        options.project_rule_gate = if (run_control) |control| control.formalGate() else null;
        var model_failure: ?@import("metacodes-internal").api.model_error.Detail = null;
        options.model_error_out = &model_failure;
        const result = agent_loop.run(
            &app.conversation,
            app.provider(),
            app.tool_defs,
            &app.permission_ctx,
            options,
            &be,
            app_alloc, // 与 conversation 同源
        ) catch |err| {
            if (run_control) |control| control.finishRun(@errorName(err)) catch |finish_err| {
                log.err("daemon", "run control finish failed: {s}", .{@errorName(finish_err)});
            };
            log.err("daemon", "agent_loop failed: {s}", .{@errorName(err)});
            web_session.announceRunFailed(wb, @errorName(err));
            continue;
        };
        if (run_control) |control| control.finishRun(@tagName(result.stop_reason)) catch |err| {
            log.err("daemon", "run control finish failed: {s}", .{@errorName(err)});
            web_session.announceRunFailed(wb, @errorName(err));
            continue;
        };

        app.persistTranscript();
        web_session.announceRunFinished(wb, @tagName(result.stop_reason), if (model_failure) |*detail| detail else null);
        reapAgentDone(app, &be, host.id, infra); // 本轮内完成的后台 job → 发 done

        // abort 复位:user_interrupt(前端 Stop)复位继续下一条;user_ctrl_c(host 停)由循环条件
        // stopRequested() 处理(serve 关停时 requestStop 置 stop_flag),不在此复位。
        if (result.stop_reason == .aborted and app.abort.reason() == .user_interrupt) {
            app.abort.reset();
        }
    }
}
