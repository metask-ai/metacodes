const std = @import("std");
const sdk = @import("agentcore-sdk");
const abi_session = @import("../abi_session.zig");
const TuiBackend = @import("tui/tui_backend.zig").TuiBackend;
const PermissionChoice = @import("tui/dialog/permission.zig").PermissionChoice;
const run_inputs = @import("run_inputs.zig");
const paste = @import("paste.zig");
const permission_rules = @import("../permission_rules.zig");

pub const Notifications = struct {
    ctx: *anyopaque,
    send: *const fn (ctx: *anyopaque, message: []const u8) void,
};

pub const RunControl = struct {
    session: *abi_session.Session,
    id: u64,
    background_refused: std.atomic.Value(bool) = .init(false),
    abort_requested: std.atomic.Value(bool) = .init(false),
    background_requested: std.atomic.Value(bool) = .init(false),

    pub fn input(self: *RunControl) @import("tui/tui_backend.zig").InputControl {
        return .{ .ctx = self, .abort = abort, .background = background };
    }

    fn abort(ctx: *anyopaque) void {
        const self: *RunControl = @ptrCast(@alignCast(ctx));
        self.abort_requested.store(true, .release);
        self.session.abort(self.id);
    }

    fn background(ctx: *anyopaque) void {
        const self: *RunControl = @ptrCast(@alignCast(ctx));
        self.background_requested.store(true, .release);
        self.applyBackground();
    }

    pub fn starting(self: *RunControl) void {
        if (self.abort_requested.load(.acquire)) {
            self.session.abort(self.id);
        } else if (self.background_requested.load(.acquire)) self.applyBackground();
    }

    fn applyBackground(self: *RunControl) void {
        self.session.requestBackground(self.id) catch {
            self.background_refused.store(true, .release);
            return;
        };
        self.background_refused.store(false, .release);
    }
};

pub const Adapter = struct {
    const Run = struct {
        session: *abi_session.Session,
        id: u64,
        inputs: *run_inputs.Pending,
        control: ?*RunControl = null,
    };

    notifications: Notifications,
    backend: ?*TuiBackend = null,
    active_run: ?Run = null,
    input_failure: ?anyerror = null,

    pub fn host(self: *Adapter) abi_session.Host {
        return .{ .ctx = self, .on_event = onEvent, .on_ui_request = onUiRequest, .on_pending_input = hasPendingInput };
    }

    pub fn beginRun(self: *Adapter, session: *abi_session.Session, id: u64, inputs: *run_inputs.Pending) void {
        std.debug.assert(self.active_run == null and id > 0);
        self.active_run = .{ .session = session, .id = id, .inputs = inputs };
        self.input_failure = null;
        inputs.observer = .{ .ctx = self, .show = showInput };
    }

    pub fn finishRun(self: *Adapter) !void {
        const run = self.active_run orelse return;
        try run.inputs.finish(run.session.last_input_counts.adopted);
        run.inputs.observer = null;
        self.active_run = null;
    }

    pub fn beginControlledRun(self: *Adapter, control: *RunControl, inputs: *run_inputs.Pending) void {
        self.beginRun(control.session, control.id, inputs);
        self.active_run.?.control = control;
    }

    fn hasPendingInput(ctx: *anyopaque, run_id: u64) bool {
        const self: *Adapter = @ptrCast(@alignCast(ctx));
        const run = self.active_run orelse return false;
        return run.id == run_id and run.inputs.queue.len() > 0;
    }

    fn submit(ctx: *anyopaque, input_id: u64, text: []const u8) !u32 {
        const self: *Adapter = @ptrCast(@alignCast(ctx));
        const run = self.active_run orelse return error.NoActiveRun;
        const expanded = if (self.backend) |backend|
            if (backend.state_root.len > 0) paste.expandPlaceholders(run.session.gpa, backend.state_root, text) catch null else null
        else
            null;
        defer if (expanded) |bytes| run.session.gpa.free(bytes);
        const receipt = try run.session.submitInput(run.id, input_id, expanded orelse text);
        return receipt.sequence;
    }

    fn showInput(ctx: *anyopaque, _: u64, text: []const u8) void {
        const self: *Adapter = @ptrCast(@alignCast(ctx));
        if (self.backend) |backend| backend.showQueuedInput(text);
    }
};

fn onEvent(ctx: *anyopaque, run_id: u64, event: *const sdk.CoreEvent, _: []const u8) void {
    const adapter: *Adapter = @ptrCast(@alignCast(ctx));
    if (adapter.active_run) |run| {
        if (run.id == run_id) {
            if (event.* == .run_state and event.run_state.phase == .starting) {
                if (run.control) |control| control.starting();
            }
            if (event.* == .input_adopted) run.inputs.adopted(event.input_adopted.input_id);
            const terminal = event.* == .run_state and switch (event.run_state.phase) {
                .finalizing, .completed, .failed, .aborted, .poisoned => true,
                else => false,
            };
            if (!terminal) run.inputs.submitQueued(.{ .ctx = adapter, .submit = Adapter.submit }) catch |err| {
                adapter.input_failure = err;
            };
        }
    }
    if (event.* == .notification) return adapter.notifications.send(adapter.notifications.ctx, event.notification.message);
    const backend = adapter.backend orelse return;
    backend.emitAbi(event);
}

fn onUiRequest(ctx: *anyopaque, _: u64, request: *const sdk.UiRequest, gpa: std.mem.Allocator) abi_session.UiResult {
    const adapter: *Adapter = @ptrCast(@alignCast(ctx));
    const backend = adapter.backend orelse return .unavailable;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const response: sdk.UiResponse = switch (request.*) {
        .permission => |permission| .{ .permission = permissionResponse(permission, askPermission(backend, permission)) catch return .unavailable },
        .ask_question => |questions| return questionResponse(gpa, questions, backend.askQuestionsAbi(arena_state.allocator(), questions)),
    };
    return .{ .answered = sdk.protocol.encodeUiResponse(gpa, request.*, response) catch return .unavailable };
}

pub fn questionResponse(gpa: std.mem.Allocator, questions: []const sdk.protocol.AskQuestion, result: anyerror![]const sdk.protocol.Answer) abi_session.UiResult {
    const answers = result catch |err| return switch (err) {
        error.InputAborted => .cancelled,
        else => .unavailable,
    };
    return .{ .answered = sdk.protocol.encodeUiResponse(gpa, .{ .ask_question = questions }, .{ .answers = answers }) catch return .unavailable };
}

fn askPermission(backend: *TuiBackend, request: sdk.protocol.PermissionRequest) PermissionChoice {
    const tool = request.tool.name;
    const app = backend.currentApp() orelse return backend.askPermission(tool, request.arguments_json, request.hard_to_undo, false);
    const choice = backend.askPermission(tool, request.arguments_json, request.hard_to_undo, TuiBackend.alwaysComesBack(app));
    switch (choice) {
        .allow_always => permission_rules.rememberAllow(app, tool),
        .deny_tool_session => permission_rules.rememberDeny(app, tool),
        .allow_once, .deny_once => {},
    }
    return choice;
}

fn offered(request: sdk.protocol.PermissionRequest, response: sdk.protocol.PermissionChoice) bool {
    return std.mem.indexOfScalar(sdk.protocol.PermissionChoice, request.responses, response) != null;
}

pub fn permissionResponse(request: sdk.protocol.PermissionRequest, choice: PermissionChoice) !sdk.protocol.PermissionResponse {
    const selected: sdk.protocol.PermissionChoice = switch (choice) {
        .allow_once => .allow_once,
        .deny_once => .deny_once,
        .allow_always => if (offered(request, .allow_tool)) .allow_tool else .allow_once,
        .deny_tool_session => if (offered(request, .deny_tool)) .deny_tool else .deny_once,
    };
    return .{ .permission = selected, .request_id = request.request_id, .policy_generation = request.policy_generation };
}
