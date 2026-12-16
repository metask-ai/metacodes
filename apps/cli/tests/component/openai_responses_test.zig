//! Issue #4 Part B:OpenAI **Responses API**(/v1/responses)显式协议支持的 L2 组件测试。
//!
//! 证明点:同一 OpenAIClient + 同一 agent_loop,`protocol=.responses` 时讲 Responses wire——
//! 请求是 input items / instructions / 扁平 tools / store:false;SSE 是 typed 事件流
//! (无 [DONE] 哨兵);function_call 的 call_id 闭环回传;usage/stop 归一进中立 IR。
//! 协议是显式配置(--openai-protocol / env),**绝不从 base_url/model 推断**——本套件
//! base_url 全指 MockServer,却按 protocol 讲 Responses wire,正是这条铁律的证词。
//!
//! cassette 约定:每个事件带 `event: <type>` 行 + `data: {...,"type":...}`(还原真实
//! Responses SSE 形态;解析只认 data 行的 "type" 字段,event 行被跳过)。

const std = @import("std");
const cli_args = @import("cli_arguments.zig");
const core = @import("test_core");

const openai = core.api_openai;
test "Responses(flag): --openai-protocol responses 解析进 Config;词表外 fail-closed" {
    const a = std.testing.allocator;
    {
        const argv = [_][*:0]const u8{ "metacodes", "--openai-protocol", "responses" };
        const config = cli_args.parse(&argv, a);
        try std.testing.expect(config.parse_error == null);
        try std.testing.expectEqual(core.types_mod.OpenAIProtocol.responses, config.openai_protocol);
    }
    {
        // 别名 "chat" 与默认值等价。
        const argv = [_][*:0]const u8{ "metacodes", "--openai-protocol", "chat" };
        const config = cli_args.parse(&argv, a);
        try std.testing.expect(config.parse_error == null);
        try std.testing.expectEqual(core.types_mod.OpenAIProtocol.chat_completions, config.openai_protocol);
    }
    {
        // 拼错 → parse error(main 打印后 exit 2),绝不静默落默认端点。
        const argv = [_][*:0]const u8{ "metacodes", "--openai-protocol", "response" };
        const config = cli_args.parse(&argv, a);
        try std.testing.expect(config.parse_error != null);
        a.free(config.parse_error.?);
    }
}

// ── (i) reasoning 续传:store:false 下的推理状态原样回传(issue #23)──────────
