//! L2 组件测试:headless --json NDJSON 输出格式 + 退出码(原零覆盖盲区)。
//!
//! emitJson 直写 fd 1 难捕获 → 抽出 buildResultLine(纯函数返字符串)+ exitCodeFor。
//! 验证 result 事件 NDJSON 是合法 JSON、字段完整(stop_reason/turns/tool_calls/
//! input_tokens/output_tokens/cost_usd/text)、退出码逻辑正确。

const std = @import("std");
const cc = @import("test_runner");
const core = @import("test_core");

const headless = cc.repl_headless;
const RunResult = core.agent_loop.RunResult;
const UsageTotals = cc.app_module.UsageTotals;

test "L2 headless --json: result 行字段完整 + 合法 JSON + text 转义" {
    const a = std.testing.allocator;
    const usage = UsageTotals{
        .input_tokens = 120,
        .output_tokens = 45,
        .cache_read_input_tokens = 80,
        .cache_creation_input_tokens = 20,
    };
    const result = RunResult{ .stop_reason = .end_turn, .turns = 3, .tool_calls = 2 };

    const line = try headless.buildResultLine(a, "hi \"there\"\nline2", "final", null, null, &.{}, result, &usage, "claude-sonnet-4-20250514");
    defer a.free(line);

    // 尾部换行(NDJSON)
    try std.testing.expect(std.mem.endsWith(u8, line, "}\n"));
    // 字段存在
    for ([_][]const u8{
        "\"type\":\"result\"",            "\"stop_reason\":\"end_turn\"",
        "\"turns\":3",                    "\"tool_calls\":2",
        "\"input_tokens\":120",           "\"output_tokens\":45",
        "\"cache_read_input_tokens\":80", "\"cache_creation_input_tokens\":20",
        "\"cost_usd\":",                  "\"text_kind\":\"final\"",
    }) |needle| {
        try std.testing.expect(std.mem.indexOf(u8, line, needle) != null);
    }
    // 整行是合法 JSON(text 含引号/换行须被正确转义)
    const parsed = try std.json.parseFromSlice(std.json.Value, a, std.mem.trimEnd(u8, line, "\n"), .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try std.testing.expectEqualStrings("hi \"there\"\nline2", obj.get("text").?.string);
    try std.testing.expectEqual(@as(i64, 3), obj.get("turns").?.integer);
    try std.testing.expectEqualStrings("known", obj.get("usage_status").?.string);
    try std.testing.expect(obj.get("mcp_unavailable") == null);
}

test "L2 headless --json: unknown usage is explicit and does not look like known zero" {
    const a = std.testing.allocator;
    const usage = UsageTotals{};
    const result = RunResult{
        .stop_reason = .end_turn,
        .turns = 1,
        .tool_calls = 0,
        .usage_status = .unknown,
    };
    const line = try headless.buildResultLine(a, "HELLO", "final", null, null, &.{}, result, &usage, "gpt-4o");
    defer a.free(line);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, std.mem.trimEnd(u8, line, "\n"), .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try std.testing.expectEqualStrings("unknown", obj.get("usage_status").?.string);
    // Numeric fields remain backwards-compatible, while the status prevents
    // consumers from treating those placeholders as a free/known response.
    try std.testing.expectEqual(@as(i64, 0), obj.get("input_tokens").?.integer);
    try std.testing.expectEqual(@as(i64, 0), obj.get("output_tokens").?.integer);
}

test "L2 headless --json: stop_reason 各值都能序列化(含 tool_loop、stalled)" {
    const a = std.testing.allocator;
    const usage = UsageTotals{};
    for ([_]core.agent_loop.StopReason{ .end_turn, .max_turns, .aborted, .api_error, .tool_error, .tool_loop, .stalled }) |sr| {
        const line = try headless.buildResultLine(a, "", "none", null, null, &.{}, .{ .stop_reason = sr, .turns = 1, .tool_calls = 0 }, &usage, "m");
        defer a.free(line);
        const parsed = try std.json.parseFromSlice(std.json.Value, a, std.mem.trimEnd(u8, line, "\n"), .{});
        defer parsed.deinit();
        try std.testing.expectEqualStrings(@tagName(sr), parsed.value.object.get("stop_reason").?.string);
    }
}

test "L2 headless 退出码:受控停止含 tool_loop → 0,硬错误 → 1" {
    try std.testing.expectEqual(@as(u8, 0), headless.exitCodeFor(.end_turn));
    try std.testing.expectEqual(@as(u8, 0), headless.exitCodeFor(.max_turns));
    try std.testing.expectEqual(@as(u8, 0), headless.exitCodeFor(.budget));
    try std.testing.expectEqual(@as(u8, 0), headless.exitCodeFor(.tool_loop));
    // 停滞闸门停下的 run 同样是受控停止(对话完整,可续接),不是失败。
    try std.testing.expectEqual(@as(u8, 0), headless.exitCodeFor(.stalled));
    try std.testing.expectEqual(@as(u8, 1), headless.exitCodeFor(.tool_error));
    try std.testing.expectEqual(@as(u8, 1), headless.exitCodeFor(.aborted));
    try std.testing.expectEqual(@as(u8, 1), headless.exitCodeFor(.api_error));
}

test "L2 headless breaker fallback:跳过只有 tool_use 的尾消息" {
    const a = std.testing.allocator;
    var conv = core.conversation.Conversation.init(a);
    defer conv.deinit();
    try conv.appendText(.assistant, "work completed before breaker");
    const blocks = try a.alloc(core.message.Block, 1);
    blocks[0] = .{ .tool_use = .{
        .id = try a.dupe(u8, "tu-final"),
        .name = try a.dupe(u8, "Read"),
        .input = try a.dupe(u8, "{}"),
    } };
    try conv.append(.{ .role = .assistant, .blocks = blocks });

    const text = try headless.lastAssistantText(&conv, a);
    defer a.free(text);
    try std.testing.expectEqualStrings("work completed before breaker", text);
}

test "L2 headless --json: text 含非法 UTF-8(二进制工具输出混入)→ result 行严格可解码,坏字节成 U+FFFD" {
    const a = std.testing.allocator;
    const usage = UsageTotals{};
    const result = RunResult{ .stop_reason = .end_turn, .turns = 1, .tool_calls = 1 };
    // 2026-09-05 WorkBuddy 现场:Read 一个 ReportLab PDF,第二行的二进制标记 %\x93\x8c\x8b\x9e 原样
    // 进了 stdout,trace.py 的 strict decode 把整个 cohort 判废。结尾再补半个"判"(E5 88)当被截断的字符。
    const dirty = "%PDF-1.3\n%\x93\x8c\x8b\x9e ReportLab Generated PDF\n结论:\xe5\x88";
    const line = try headless.buildResultLine(a, dirty, "final", null, null, &.{}, result, &usage, "m");
    defer a.free(line);
    try std.testing.expect(std.unicode.utf8ValidateSlice(line));
    // std.json 的 Scanner 校验字符串内 UTF-8:能 parse 即严格可解码。
    const parsed = try std.json.parseFromSlice(std.json.Value, a, std.mem.trimEnd(u8, line, "\n"), .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings(
        "%PDF-1.3\n%\u{FFFD}\u{FFFD}\u{FFFD}\u{FFFD} ReportLab Generated PDF\n结论:\u{FFFD}\u{FFFD}",
        parsed.value.object.get("text").?.string,
    );
}

test "the result line names the sandbox only when the settings turn it on" {
    const a = std.testing.allocator;
    const line = "{\"type\":\"result\",\"text\":\"done\"}\n";
    const without = try headless.withSandbox(a, line, null);
    defer a.free(without);
    try std.testing.expectEqualStrings(line, without);
    const missing = try headless.withSandbox(a, line, .unavailable);
    defer a.free(missing);
    try std.testing.expectEqualStrings("{\"type\":\"result\",\"text\":\"done\",\"sandbox\":\"unavailable\"}\n", missing);
}
