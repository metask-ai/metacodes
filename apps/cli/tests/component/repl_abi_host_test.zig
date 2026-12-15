const std = @import("std");
const sdk = @import("agentcore-sdk");
const cc = @import("cc");

const Notices = struct {
    bytes: [256]u8 = undefined,
    len: usize = 0,

    fn sink(self: *Notices) cc.repl_abi_host.Notifications {
        return .{ .ctx = self, .send = send };
    }

    fn send(ctx: *anyopaque, message: []const u8) void {
        const self: *Notices = @ptrCast(@alignCast(ctx));
        self.len = @min(message.len, self.bytes.len);
        @memcpy(self.bytes[0..self.len], message[0..self.len]);
    }
};

fn permissionRequest() sdk.protocol.PermissionRequest {
    return .{
        .type = "permission",
        .request_id = "1111111111111111111111111111111111111111111111111111111111111111",
        .session_id = "000000000000000000000001",
        .run_id = 7,
        .tool_call_id = "c1",
        .hard_to_undo = true,
        .tool = .{ .namespace = .builtin, .name = "Bash", .binding = "0000000000000000000000000000000000000000000000000000000000000000" },
        .canonical_arguments_digest = "3333333333333333333333333333333333333333333333333333333333333333",
        .policy_generation = 9,
        .arguments_json = "{\"command\":\"echo harmless\"}",
        .responses = &.{ .deny_once, .deny_session, .allow_once, .allow_session },
        .candidate = .{
            .rule_id = "2222222222222222222222222222222222222222222222222222222222222222",
            .scope = .exact_arguments,
            .target = null,
        },
    };
}

test "L2 REPL over ABI: rule views own the snapshot bytes and keep its session count" {
    const a = std.testing.allocator;
    const Rules = cc.permission_rules.Rules;
    var tool = "Bash".*;
    const rules = try Rules.create(a, .{ .allow = &.{&tool}, .ask = &.{"Edit"}, .deny = &.{"Write"}, .remembered = 2 });
    defer rules.destroy(a);
    @memset(&tool, 'x');
    try std.testing.expectEqual(2, rules.remembered);
    try std.testing.expectEqualStrings("Bash", try sdk.borrowedBytes(rules.set.allow.?[0]));
    try std.testing.expectEqualStrings("Edit", try sdk.borrowedBytes(rules.set.ask.?[0]));
    try std.testing.expectEqualStrings("Write", try sdk.borrowedBytes(rules.set.deny.?[0]));

    const empty = try Rules.create(a, .{});
    defer empty.destroy(a);
    try std.testing.expectEqual(0, empty.remembered);
    try std.testing.expect(empty.set.allow == null and empty.set.ask == null and empty.set.deny == null);
}

test "L2 REPL over ABI: callback events reach the terminal renderer" {
    const a = std.testing.allocator;
    var region = cc.tui_render_region.RenderRegion.init(a, -1, cc.tui_theme.monochrome, .none);
    defer region.deinit();
    var output: std.Io.Writer.Allocating = .init(a);
    defer output.deinit();
    region.sink = &output.writer;
    region.cols = 80;
    var backend = cc.tui_backend.TuiBackend.init(&region);
    defer backend.deinit();
    var notices: Notices = .{};
    var adapter: cc.repl_abi_host.Adapter = .{ .notifications = notices.sink(), .backend = &backend };
    const host = adapter.host();
    const event: sdk.CoreEvent = .{ .text_chunk = "shown by the ABI callback" };
    host.on_event(host.ctx, 7, &event, "");
    region.endScrollLine();
    try std.testing.expect(std.mem.indexOf(u8, output.written(), event.text_chunk) != null);
}

test "L2 REPL over ABI: an unavailable terminal denies with canonical request identity" {
    const a = std.testing.allocator;
    var region = cc.tui_render_region.RenderRegion.init(a, -1, cc.tui_theme.monochrome, .none);
    defer region.deinit();
    var backend = cc.tui_backend.TuiBackend.init(&region);
    defer backend.deinit();
    var notices: Notices = .{};
    var adapter: cc.repl_abi_host.Adapter = .{ .notifications = notices.sink(), .backend = &backend };
    const host = adapter.host();
    const request: sdk.UiRequest = .{ .permission = permissionRequest() };
    const request_bytes = try std.json.Stringify.valueAlloc(a, request.permission, .{});
    defer a.free(request_bytes);
    var decoded = try sdk.protocol.decodeUiRequest(a, request_bytes);
    defer decoded.deinit();
    try std.testing.expect(decoded.value.permission.hard_to_undo);
    const bytes = switch (host.on_ui_request(host.ctx, 7, &decoded.value, a)) {
        .answered => |bytes| bytes,
        else => return error.NoAnswer,
    };
    defer a.free(bytes);
    var parsed = try sdk.protocol.decodeUiResponse(a, bytes);
    defer parsed.deinit();
    try std.testing.expectEqual(.deny_once, parsed.value.permission.permission);
    try std.testing.expectEqualStrings(request.permission.request_id, parsed.value.permission.request_id);
    try std.testing.expectEqual(request.permission.policy_generation, parsed.value.permission.policy_generation);
    adapter.backend = null;
    try std.testing.expect(host.on_ui_request(host.ctx, 7, &request, a) == .unavailable);
}

test "L2 REPL over ABI: a notification reaches the host without an active rendering phase" {
    var notices: Notices = .{};
    var adapter: cc.repl_abi_host.Adapter = .{ .notifications = notices.sink() };
    const host = adapter.host();
    const event: sdk.CoreEvent = .{ .notification = .{ .message = "Review is ready" } };
    host.on_event(host.ctx, 7, &event, "");
    try std.testing.expectEqualStrings(event.notification.message, notices.bytes[0..notices.len]);
}

test "L2 REPL over ABI: whole-tool choices never become candidate-scoped grants or denials" {
    const a = std.testing.allocator;
    const request = permissionRequest();
    const response = cc.permission_rules.response(request, .allow_once);
    const bytes = try sdk.protocol.encodeUiResponse(a, .{ .permission = request }, .{ .permission = response });
    defer a.free(bytes);
    var parsed = try sdk.protocol.decodeUiResponse(a, bytes);
    defer parsed.deinit();
    try std.testing.expectEqual(.allow_once, parsed.value.permission.permission);
    try std.testing.expect(parsed.value.permission.rule_id == null);
    const always = cc.permission_rules.response(request, .allow_always);
    try std.testing.expectEqual(.allow_once, always.permission);
    try std.testing.expect(always.rule_id == null);
    const denied = cc.permission_rules.response(request, .deny_tool_session);
    try std.testing.expectEqual(.deny_once, denied.permission);
    try std.testing.expect(denied.rule_id == null);

    var whole_tool = request;
    whole_tool.responses = &.{ .deny_once, .deny_session, .allow_once, .allow_session, .deny_tool, .allow_tool };
    const tool_allowed = cc.permission_rules.response(whole_tool, .allow_always);
    try std.testing.expectEqual(.allow_tool, tool_allowed.permission);
    try std.testing.expect(tool_allowed.rule_id == null);
    const tool_denied = cc.permission_rules.response(whole_tool, .deny_tool_session);
    try std.testing.expectEqual(.deny_tool, tool_denied.permission);
    try std.testing.expect(tool_denied.rule_id == null);
}

test "L2 REPL over ABI: a cancelled question remains distinct from an unavailable terminal" {
    const a = std.testing.allocator;
    const questions: []const sdk.protocol.AskQuestion = &.{.{
        .question = "Choose",
        .header = "Choice",
        .multi = false,
        .options = &.{ .{ .label = "A", .description = "" }, .{ .label = "B", .description = "" } },
    }};
    try std.testing.expect(cc.repl_abi_host.questionResponse(a, questions, error.InputAborted) == .cancelled);
    try std.testing.expect(cc.repl_abi_host.questionResponse(a, questions, error.NotATty) == .unavailable);
    try std.testing.expect(cc.repl_abi_host.questionResponse(a, questions, error.OutOfMemory) == .unavailable);
}
