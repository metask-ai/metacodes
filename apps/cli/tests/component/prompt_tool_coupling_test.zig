//! L2 组件测试:提示词 × 工具关系 — 动态描述耦合端到端贯穿。
//!
//! 设计目标(prompt/tool 耦合守卫,原始设计稿已移出仓库):
//!   ① 核心工具用动态长描述(对应 cc tool.prompt(ctx)),进请求体 tools[].description
//!   ② 动态耦合:工具集变化 → USING_TOOLS 段 + 工具描述相应增删
//!   ③ Bash 描述按 include_git 增删 Git 协议段
//!   ④ subagent(只读 Explore)的 Bash 描述去 Git 段 + 加只读提醒
//!   ⑤ 无 describe_fn 的工具(Monitor)描述不变(回归)
//!
//! 大部分断言在 toToolDefinitionsFull / buildFull 层直接验(快,无网络);
//! 另有一条经 spawnAgent + MockServer.lastRequest() 验真请求体携带长描述。

const std = @import("std");
const cc = @import("cc");
const cli_args = @import("cli_arguments.zig");
test "L2: --sections refines --dump-prompt and is refused on its own" {
    const a = std.testing.allocator;
    {
        const argv = [_][*:0]const u8{ "metacodes", "--dump-prompt", "--sections" };
        const config = cli_args.parse(&argv, a);
        try std.testing.expect(config.dump_prompt and config.dump_prompt_sections);
        try std.testing.expect(config.parse_error == null);
    }
    {
        const argv = [_][*:0]const u8{ "metacodes", "--sections" };
        const config = cli_args.parse(&argv, a);
        const message = config.parse_error orelse return error.ExpectedParseError;
        defer a.free(message);
        try std.testing.expectEqualStrings("--sections requires --dump-prompt", message);
    }
}
