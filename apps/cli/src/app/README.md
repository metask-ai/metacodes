# app/

安装、更新、登录和终端设置等命令的前端实现。

`apps/metacodes/main.zig` 装配产品。CLI 的命令分派和 `printHelp` 在 `apps/cli/src/main.zig`，
会话参数由 `packages/runner/src/arguments.zig` 解析。
版本常量单源在 `packages/base/src/version.zig`。
