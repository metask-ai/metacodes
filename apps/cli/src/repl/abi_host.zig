const std = @import("std");
const sdk = @import("agentcore-sdk");
const abi_session = @import("../abi_session.zig");
const TuiBackend = @import("tui/tui_backend.zig").TuiBackend;
const PermissionChoice = @import("tui/dialog/permission.zig").PermissionChoice;

pub const Notifications = struct {
    ctx: *anyopaque,
    send: *const fn (ctx: *anyopaque, message: []const u8) void,
};

pub const Adapter = struct {
    notifications: Notifications,
    backend: ?*TuiBackend = null,

    pub fn host(self: *Adapter) abi_session.Host {
        return .{ .ctx = self, .on_event = onEvent, .on_ui_request = onUiRequest };
    }
};

fn onEvent(ctx: *anyopaque, _: u64, event: *const sdk.CoreEvent, _: []const u8) void {
    const adapter: *Adapter = @ptrCast(@alignCast(ctx));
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
        .permission => |permission| .{ .permission = permissionResponse(permission, backend.askPermission(
            permission.tool.name,
            permission.arguments_json,
            permission.hard_to_undo,
            false,
        )) catch return .unavailable },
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

pub fn permissionResponse(request: sdk.protocol.PermissionRequest, choice: PermissionChoice) !sdk.protocol.PermissionResponse {
    const selected: sdk.protocol.PermissionChoice = switch (choice) {
        .allow_once => .allow_once,
        .deny_once => .deny_once,
        .deny_tool_session => return error.WholeToolDenialUnavailable,
        .allow_always => return error.PersistentPermissionUnavailable,
    };
    return .{ .permission = selected, .request_id = request.request_id, .policy_generation = request.policy_generation };
}
