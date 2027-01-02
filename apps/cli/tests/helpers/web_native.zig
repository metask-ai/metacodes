const std = @import("std");
const core = @import("test_core");
const WebBackend = @import("cc").web_backend.WebBackend;
const SessionId = core.session_id.SessionId;

pub fn backend(web: *WebBackend) core.ui_backend.UiBackend {
    return .{ .ctx = web, .emit = emit, .poll = poll, .supports_async_wait_notice = false };
}

fn emit(ctx: *anyopaque, _: SessionId, event: core.ui_event.CoreEvent) void {
    const web: *WebBackend = @ptrCast(@alignCast(ctx));
    if (event == .usage) {
        if (web.usage_totals) |totals| totals.apply(event.usage);
    }
    const run_id = web.runId();
    const line = if (run_id == 0)
        core.wire.writeEvent(web.allocator, event) catch return
    else
        core.wire.writeRunEvent(web.allocator, .{ .run_id = run_id }, event) catch return;
    defer web.allocator.free(line);
    web.journalLine(line);
}

fn poll(_: *anyopaque, _: SessionId) ?core.ui_event.UiEvent {
    return null;
}

pub fn requester(web: *WebBackend) core.ui_request.UiRequester {
    return .{ .ctx = web, .requestFn = request };
}

fn request(ctx: *anyopaque, _: SessionId, allocator: std.mem.Allocator, req: *const core.ui_request.UiRequest, out: *core.ui_request.UiResponse) anyerror!core.ui_request.RequestOutcome {
    const web: *WebBackend = @ptrCast(@alignCast(ctx));
    return switch (try web.request(allocator, req, out)) {
        .answered => .answered,
        .unrenderable => .unrenderable,
    };
}
