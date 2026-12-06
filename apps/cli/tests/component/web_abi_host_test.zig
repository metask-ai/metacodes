const std = @import("std");
const sdk = @import("agentcore-sdk");
const cc = @import("cc");
const core = @import("test_core");
const EventJournal = core.event_journal.EventJournal;
const wire = sdk.types;

fn journalLines(a: std.mem.Allocator, journal: *EventJournal) ![][]u8 {
    return (try journal.waitSince(a, 0, 1000)) orelse error.NoLines;
}

fn freeLines(a: std.mem.Allocator, lines: [][]u8) void {
    for (lines) |line| a.free(line);
    a.free(lines);
}

test "L2 web over ABI: an ABI event is journaled as the wire line web clients read" {
    const a = std.testing.allocator;
    var journal = EventJournal.init(a);
    defer journal.deinit();
    var wb = cc.web_backend.WebBackend.init(a, &journal);
    defer wb.deinit();
    const host = cc.web_abi_host.host(&wb);
    const json = "{\"tool_progress\":{\"id\":\"t1\",\"text\":\"half\"}}";
    const event: sdk.CoreEvent = .{ .tool_progress = .{ .id = "t1", .text = "half" } };
    host.on_event(host.ctx, 4, &event, json);
    const lines = try journalLines(a, &journal);
    defer freeLines(a, lines);
    try std.testing.expectEqual(@as(usize, 1), lines.len);
    try std.testing.expectEqualStrings("{\"v\":1,\"type\":\"tool_progress\",\"run_id\":4,\"data\":{\"id\":\"t1\",\"text\":\"half\"}}", lines[0]);
}

const Asker = struct {
    host: cc.abi_session.Host,
    request: sdk.UiRequest,
    answer: cc.abi_session.UiResult = .unavailable,

    fn run(self: *Asker) void {
        self.answer = self.host.on_ui_request(self.host.ctx, 1, &self.request, std.testing.allocator);
    }
};

fn ask(wb: *cc.web_backend.WebBackend, request: sdk.UiRequest, browser_answer: []const u8) !?[]u8 {
    const result = try askResult(wb, request, browser_answer);
    var response = std.mem.zeroes(wire.OwnedBytesV1);
    return switch (result.writeResponse(&response)) {
        wire.UI_ANSWERED => response.ptr.?[0..@intCast(response.len)],
        else => null,
    };
}

fn askResult(wb: *cc.web_backend.WebBackend, request: sdk.UiRequest, browser_answer: []const u8) !cc.abi_session.UiResult {
    var asker: Asker = .{ .host = cc.web_abi_host.host(wb), .request = request };
    const thread = try std.Thread.spawn(.{}, Asker.run, .{&asker});
    var id: u64 = 0;
    for (0..500) |_| {
        id = wb.pendingId();
        if (id != 0) break;
        @import("platform").sync.sleepMs(5);
    }
    try std.testing.expect(id != 0);
    try std.testing.expect(wb.respond(id, browser_answer));
    thread.join();
    return asker.answer;
}

fn questionRequest() sdk.UiRequest {
    return .{ .ask_question = &.{.{ .question = "Which?", .header = "Pick", .multi = false, .options = &.{} }} };
}

fn permissionRequest() sdk.UiRequest {
    return .{ .permission = .{
        .type = "permission",
        .request_id = "a" ** 64,
        .session_id = "1" ** 24,
        .run_id = 1,
        .tool_call_id = "c1",
        .tool = .{ .namespace = .builtin, .name = "Bash", .binding = "" },
        .canonical_arguments_digest = "c" ** 64,
        .policy_generation = 3,
        .arguments_json = "{\"command\":\"rm -rf build\"}",
        .hard_to_undo = true,
        .responses = &.{ .deny_once, .deny_session, .allow_once, .allow_session, .deny_tool, .allow_tool },
        .candidate = .{ .rule_id = "b" ** 64, .scope = .exact_arguments, .target = null },
    } };
}

test "L2 web over ABI: browser Stop cancels permission and question requests at the ABI boundary" {
    const a = std.testing.allocator;
    for ([_]sdk.UiRequest{ permissionRequest(), questionRequest() }) |request| {
        var journal = EventJournal.init(a);
        defer journal.deinit();
        var wb = cc.web_backend.WebBackend.init(a, &journal);
        defer wb.deinit();
        var signal = core.util_abort.AbortSignal.init();
        wb.abort = &signal;
        var asker: Asker = .{ .host = cc.web_abi_host.host(&wb), .request = request };
        const thread = try std.Thread.spawn(.{}, Asker.run, .{&asker});
        var id: u64 = 0;
        for (0..500) |_| {
            id = wb.pendingId();
            if (id != 0) break;
            @import("platform").sync.sleepMs(5);
        }
        signal.abort(.user_interrupt);
        thread.join();
        try std.testing.expect(id != 0);
        var response = std.mem.zeroes(wire.OwnedBytesV1);
        try std.testing.expectEqual(wire.UI_CANCELLED, asker.answer.writeResponse(&response));
        try std.testing.expect(response.ptr == null);
        try std.testing.expectEqual(@as(u64, 0), response.len);
        try std.testing.expectEqual(@as(u64, 0), wb.pendingId());
        const lines = try journalLines(a, &journal);
        defer freeLines(a, lines);
        try std.testing.expect(std.mem.indexOf(u8, lines[lines.len - 1], "\"outcome\":\"cancelled\"") != null);
    }
}

test "L2 web over ABI: an unreadable answer is unavailable and an undeclared kind is unrenderable, neither is cancelled" {
    const a = std.testing.allocator;
    for ([_]sdk.UiRequest{ permissionRequest(), questionRequest() }) |request| {
        var journal = EventJournal.init(a);
        defer journal.deinit();
        var wb = cc.web_backend.WebBackend.init(a, &journal);
        defer wb.deinit();
        var signal = core.util_abort.AbortSignal.init();
        wb.abort = &signal;
        const malformed = try askResult(&wb, request, "not json");
        var response = std.mem.zeroes(wire.OwnedBytesV1);
        try std.testing.expectEqual(wire.UI_UNAVAILABLE, malformed.writeResponse(&response));
        try std.testing.expect(response.ptr == null);
        try std.testing.expectEqual(@as(u64, 0), response.len);
        const accepted = try wb.declareCapabilities("{\"v\":1,\"type\":\"capabilities\",\"ui_requests\":[]}");
        defer a.free(accepted);
        const host = cc.web_abi_host.host(&wb);
        const unrenderable = host.on_ui_request(host.ctx, 1, &request, a);
        try std.testing.expectEqual(wire.UI_UNRENDERABLE, unrenderable.writeResponse(&response));
        try std.testing.expect(response.ptr == null);
        try std.testing.expectEqual(@as(u64, 0), response.len);
        try std.testing.expectEqual(@as(u64, 0), wb.pendingId());
    }
}

test "L2 web over ABI: a permission request is announced as a wire ui_request and the browser's choice answers the ABI" {
    const a = std.testing.allocator;
    var journal = EventJournal.init(a);
    defer journal.deinit();
    var wb = cc.web_backend.WebBackend.init(a, &journal);
    defer wb.deinit();
    const request = permissionRequest();
    const answer = (try ask(&wb, request, "{\"choice\":\"deny_tool_session\"}")).?;
    defer a.free(answer);
    var decoded = try sdk.protocol.decodeUiResponse(a, answer);
    defer decoded.deinit();
    const permission = decoded.value.permission;
    try std.testing.expectEqual(sdk.protocol.PermissionChoice.deny_tool, permission.permission);
    try std.testing.expectEqualStrings(request.permission.request_id, permission.request_id);
    try std.testing.expectEqual(request.permission.policy_generation, permission.policy_generation);
    try std.testing.expect(permission.rule_id == null);
    const lines = try journalLines(a, &journal);
    defer freeLines(a, lines);
    try std.testing.expect(std.mem.indexOf(u8, lines[0], "\"type\":\"ui_request\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, lines[0], "\"kind\":\"permission\",\"request\":{\"tool\":\"Bash\",\"args\":\"{\\\"command\\\":\\\"rm -rf build\\\"}\"}") != null);
}

test "L2 web over ABI: all browser permission choices use canonical SDK responses and whole-tool choices never become candidate-scoped" {
    const a = std.testing.allocator;
    var journal = EventJournal.init(a);
    defer journal.deinit();
    var wb = cc.web_backend.WebBackend.init(a, &journal);
    defer wb.deinit();
    const request = permissionRequest();
    const choices = [_]struct { browser: []const u8, abi: sdk.protocol.PermissionChoice }{
        .{ .browser = "allow_once", .abi = .allow_once },
        .{ .browser = "deny_once", .abi = .deny_once },
        .{ .browser = "allow_always", .abi = .allow_tool },
        .{ .browser = "deny_tool_session", .abi = .deny_tool },
    };
    for (choices) |choice| {
        const browser_answer = try std.fmt.allocPrint(a, "{{\"choice\":\"{s}\"}}", .{choice.browser});
        defer a.free(browser_answer);
        const answer = (try ask(&wb, request, browser_answer)) orelse return error.MissingAnswer;
        defer a.free(answer);
        var decoded = try sdk.protocol.decodeUiResponse(a, answer);
        defer decoded.deinit();
        const permission = decoded.value.permission;
        try std.testing.expectEqual(choice.abi, permission.permission);
        try std.testing.expectEqualStrings(request.permission.request_id, permission.request_id);
        try std.testing.expectEqual(request.permission.policy_generation, permission.policy_generation);
        try std.testing.expect(permission.rule_id == null);
    }
}

test "L2 web over ABI: browser permission answers narrow to offered scopes without changing the decision" {
    const a = std.testing.allocator;
    var journal = EventJournal.init(a);
    defer journal.deinit();
    var wb = cc.web_backend.WebBackend.init(a, &journal);
    defer wb.deinit();
    const once = [_]sdk.protocol.PermissionChoice{ .allow_once, .deny_once };
    const scoped = [_]sdk.protocol.PermissionChoice{ .allow_once, .allow_session, .deny_once, .deny_session };
    const cases = [_]struct {
        offered: []const sdk.protocol.PermissionChoice,
        candidate: bool = true,
        browser: []const u8,
        expected: ?sdk.protocol.PermissionChoice,
    }{
        .{ .offered = &once, .browser = "allow_always", .expected = .allow_once },
        .{ .offered = &once, .browser = "deny_tool_session", .expected = .deny_once },
        .{ .offered = &scoped, .browser = "allow_always", .expected = .allow_once },
        .{ .offered = &scoped, .browser = "deny_tool_session", .expected = .deny_once },
        .{ .offered = &scoped, .candidate = false, .browser = "allow_always", .expected = .allow_once },
        .{ .offered = &scoped, .candidate = false, .browser = "deny_tool_session", .expected = .deny_once },
        .{ .offered = &.{ .deny_once, .deny_session }, .browser = "allow_always", .expected = null },
        .{ .offered = &.{ .allow_once, .allow_session }, .browser = "deny_tool_session", .expected = null },
    };
    for (cases) |scenario| {
        var request = permissionRequest();
        request.permission.responses = scenario.offered;
        if (!scenario.candidate) request.permission.candidate = null;
        const browser_answer = try std.fmt.allocPrint(a, "{{\"choice\":\"{s}\"}}", .{scenario.browser});
        defer a.free(browser_answer);
        const answer = try ask(&wb, request, browser_answer);
        defer if (answer) |bytes| a.free(bytes);
        if (scenario.expected) |expected| {
            var decoded = try sdk.protocol.decodeUiResponse(a, answer orelse return error.MissingAnswer);
            defer decoded.deinit();
            try std.testing.expectEqual(expected, decoded.value.permission.permission);
            try std.testing.expectEqualStrings(request.permission.request_id, decoded.value.permission.request_id);
            try std.testing.expectEqual(request.permission.policy_generation, decoded.value.permission.policy_generation);
            try std.testing.expect(decoded.value.permission.rule_id == null);
        } else {
            try std.testing.expect(answer == null);
        }
    }
}

test "L2 web over ABI: a multi-select answer reaches the ABI as one value per picked option" {
    const a = std.testing.allocator;
    var journal = EventJournal.init(a);
    defer journal.deinit();
    var wb = cc.web_backend.WebBackend.init(a, &journal);
    defer wb.deinit();
    const options = [_]sdk.protocol.AskOption{ .{ .label = "Red", .description = "" }, .{ .label = "Blue", .description = "" } };
    const questions = [_]sdk.protocol.AskQuestion{
        .{ .question = "Colors?", .header = "Colors", .multi = true, .options = &options },
        .{ .question = "One?", .header = "One", .multi = false, .options = &options },
    };
    const answer = (try ask(&wb, .{ .ask_question = &questions }, "{\"answers\":[\"Red, Blue\",\"Blue\"]}")).?;
    defer a.free(answer);
    try std.testing.expectEqualStrings("{\"answers\":[{\"values\":[\"Red\",\"Blue\"]},{\"values\":[\"Blue\"]}]}", answer);
}
