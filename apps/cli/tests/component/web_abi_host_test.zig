const std = @import("std");
const sdk = @import("agentcore-sdk");
const cc = @import("cc");
const core = @import("test_core");
const EventJournal = core.event_journal.EventJournal;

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
    answer: ?[]u8 = null,

    fn run(self: *Asker) void {
        self.answer = self.host.on_ui_request(self.host.ctx, 1, &self.request, std.testing.allocator);
    }
};

fn ask(wb: *cc.web_backend.WebBackend, request: sdk.UiRequest, browser_answer: []const u8) !?[]u8 {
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

test "L2 web over ABI: a permission request is announced as a wire ui_request and the browser's choice answers the ABI" {
    const a = std.testing.allocator;
    var journal = EventJournal.init(a);
    defer journal.deinit();
    var wb = cc.web_backend.WebBackend.init(a, &journal);
    defer wb.deinit();
    const request: sdk.UiRequest = .{ .permission = .{
        .type = "permission",
        .request_id = "req-1",
        .session_id = "000001a23e9d4f4e769f380a",
        .run_id = 1,
        .tool_call_id = "c1",
        .hard_to_undo = true,
        .tool = .{ .namespace = .builtin, .name = "Bash", .binding = "" },
        .canonical_arguments_digest = "d",
        .policy_generation = 3,
        .arguments_json = "{\"command\":\"rm -rf build\"}",
        .responses = &.{ .allow_once, .allow_session, .deny_once, .deny_session },
        .candidate = null,
    } };
    const answer = (try ask(&wb, request, "{\"choice\":\"deny_tool_session\"}")).?;
    defer a.free(answer);
    try std.testing.expectEqualStrings("{\"permission\":{\"permission\":\"deny_session\",\"request_id\":\"req-1\",\"policy_generation\":3,\"rule_id\":null}}", answer);
    const lines = try journalLines(a, &journal);
    defer freeLines(a, lines);
    try std.testing.expect(std.mem.indexOf(u8, lines[0], "\"type\":\"ui_request\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, lines[0], "\"kind\":\"permission\",\"request\":{\"tool\":\"Bash\",\"args\":\"{\\\"command\\\":\\\"rm -rf build\\\"}\"}") != null);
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
