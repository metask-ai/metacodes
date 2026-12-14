const cc = @import("cc");
const core = @import("test_core");
const util_time = @import("metacodes-base").util.time;
const SessionId = core.ui_backend.SessionId;
const Native = @This();

tui: *cc.tui_backend.TuiBackend,
usage: ?*cc.app_module.UsageTotals = null,

pub fn backend(adapter: *Native) core.ui_backend.UiBackend {
    return .{ .ctx = adapter, .emit = emit, .poll = poll };
}

fn emit(ctx: *anyopaque, _: SessionId, ev: core.ui_event.CoreEvent) void {
    const adapter: *Native = @ptrCast(@alignCast(ctx));
    const self = adapter.tui;
    switch (ev) {
        .stream_begin => self.beginStream(),
        .text_chunk => |t| {
            self.region.endGenThinking(util_time.nowMs());
            self.region.writeGenAssistantText(t);
        },
        .thinking_chunk => |t| self.region.writeGenThinking(t, util_time.nowMs()),
        .tool_start => |s| self.startTool(s),
        .set_current_tool => |s| self.region.setCurrentTool(s.name, util_time.nowMs()),
        .tool_progress => |p| self.region.setToolProgress(p.id, p.text),
        .clear_current_tool => self.finishToolRound(),
        .tool_result => |r| self.finishTool(r),
        .usage => |u| {
            if (adapter.usage) |acc| acc.apply(u);
        },
        .auto_compact => |c| self.noteAutoCompact(c),
        .context_warning => |w| self.noteContextWarning(w),
        .retry_notice => |r| self.noteRetry(r),
        .environment_fault => |f| self.noteEnvironmentFault(f),
        .stream_done => {
            self.endStream();
            if (self.currentApp()) |app| app.persistTranscript();
        },
        .output_segment_end => |e| self.endSegment(e),
        .progress, .session_lifecycle, .agent_lifecycle, .tasks_changed, .config_changed, .ui_request_pending, .ui_request_resolved, .prompt_manifest, .goal_updated, .notification, .file_changes, .output_segment_begin, .thinking_discarded, .input_adopted => {},
        .diag_turn_begin, .diag_turn_end, .diag_model_request, .diag_compact_request, .diag_compact_begin, .diag_compact_end, .diag_tool_stage, .diag_breaker_tripped, .diag_cache_break, .diag_continuation, .context_projection, .policy_decision, .diag_run_end => {},
    }
}

fn poll(ctx: *anyopaque, _: SessionId) ?core.ui_event.UiEvent {
    const adapter: *Native = @ptrCast(@alignCast(ctx));
    const self = adapter.tui;
    if (self.input_abort) |sig| {
        if (sig.isAborted()) return .{ .interrupt = sig.reason() };
    }
    const q = self.queue orelse return null;
    const msg = q.popPrompt(null) orelse return null;
    if (self.input_abort) |sig| if (sig.isAborted()) {
        if (!q.pushFront(msg)) q.allocator.free(msg);
        return .{ .interrupt = sig.reason() };
    };
    self.showQueuedInput(msg);
    const expanded = self.expandQueuedInput(q.allocator, msg) orelse return .{ .queue_message = msg };
    q.allocator.free(msg);
    return .{ .queue_message = expanded };
}
