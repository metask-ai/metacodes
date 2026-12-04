const std = @import("std");
const app_mod = @import("metacodes-runner").app_root;
const sdk = @import("agentcore-sdk");
const web_session = @import("../web/session.zig");
const WebBackend = @import("../web/backend.zig").WebBackend;
const registry = @import("registry.zig");
const SessionHost = registry.SessionHost;
const abort = @import("metacodes-base").util.abort;
const time = @import("metacodes-base").util.time;
const log = @import("metacodes-base").util.log;

pub const DriverCtx = struct {
    app: *app_mod.App,
    wb: *WebBackend,
    abi: *web_session.WebAbi,
};

pub fn abortFn(ctx: *anyopaque, reason: abort.Reason) void {
    const dctx: *DriverCtx = @ptrCast(@alignCast(ctx));
    dctx.app.abort.abort(reason);
    dctx.abi.session.abort(dctx.wb.runId());
}

pub fn driverFn(host: *SessionHost, ctx: *anyopaque) void {
    const dctx: *DriverCtx = @ptrCast(@alignCast(ctx));
    const app = dctx.app;
    const infra = host.allocator;
    const wb = dctx.wb;
    const abi = dctx.abi;

    while (!host.stopRequested()) {
        abi.pollEvents() catch |err| {
            log.err("daemon", "ABI idle events failed: {s}: {s}", .{ @errorName(err), abi.session.lastRefusal() });
            return;
        };
        var batch: web_session.CommandBatch = .{};
        defer batch.deinit(infra);
        while (host.inbox.popCommand()) |command| {
            defer infra.free(command);
            if (host.stopRequested()) break;
            host.generating.store(true, .release);
            defer host.generating.store(false, .release);
            web_session.execAbiCommand(app, abi, wb, infra, command, &batch);
        }
        if (host.stopRequested()) break;
        if (app.abort.isAborted() and app.abort.reason() == .user_interrupt) app.abort.reset();

        var submission: ?@import("../web/submission.zig").Submission = null;
        defer if (submission) |*message| message.deinit(infra);
        if (batch.run_planned) {
            if (!web_session.prepareAbiBatch(abi, wb, infra, &batch)) continue;
            web_session.beginPlannedRun(wb, &batch);
        } else {
            submission = host.inbox.popFront() orelse abi.takeLeadSubmission(infra) orelse {
                time.sleepMs(50);
                continue;
            };
            if (!web_session.startAbiSubmission(app, abi, wb, infra, &submission.?)) continue;
        }
        host.generating.store(true, .release);
        defer host.generating.store(false, .release);
        const message_input = [_][]const u8{if (submission) |message| message.text else ""};
        const inputs: []const []const u8 = if (submission != null) &message_input else batch.inputs.items;
        const result = (if (submission == null and batch.run_kind == .history)
            web_session.runAbiHistory(abi.session, &app.abort, wb.runId())
        else
            web_session.runAbiInputs(abi.session, &app.abort, wb.runId(), inputs)) catch |err| {
            log.err("daemon", "ABI run failed: {s}: {s}", .{ @errorName(err), abi.session.lastRefusal() });
            web_session.announceRunFailed(wb, @errorName(err));
            continue;
        };
        abi.publishToApp(app) catch {};
        const stop = sdk.types.StopReason.fromCode(result.stop_reason_code) catch {
            web_session.announceRunFailed(wb, "UnknownStopReason");
            continue;
        };
        var arena_state = std.heap.ArenaAllocator.init(infra);
        defer arena_state.deinit();
        const failure = abi.session.lastModelError(arena_state.allocator());
        wb.endRun(.{ .stop_reason = @tagName(stop), .model_error = if (failure) |detail| web_session.modelErrorView(detail) else null });
        if (stop == .aborted and app.abort.reason() == .user_interrupt and !host.stopRequested()) app.abort.reset();
    }
}
