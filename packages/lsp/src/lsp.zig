//! LSP 子系统根(Y2 Step2:被动诊断,对标 hermes)。
//!
//! v1 passive-only + documentSymbol:push diagnostics(publishDiagnostics)+ didOpen/didChange/didSave
//! + textDocument/documentSymbol(替 tree-sitter 供 CodeMap/FindSymbol/Read-outline);不做 pull
//! (textDocument/diagnostic)、不做 hover/definition。**默认开**(`--no-lsp` 关)+ git
//! workspace gate + 二进制可用性门 + 按需 spawn + broken-set + idle-reap + graceful degradation。
//!
//! 模块:transport(Content-Length 帧+spawn)/protocol(JSON-RPC envelope)/client(单 server
//! reader 线程+req/resp 关联+wait diagnostics)/service(spawn cache+broken-set+delta baseline)/
//! workspace(git 门)/servers(ServerDef 注册表 + 二进制可用性谓词)/capability(符号能力
//! 三态词汇表)/reporter(格式化+XSS)/range_shift(行移 delta)。
//!
//! ## Windows 支持现状
//!
//! | 环节 | 状态 |
//! |------|------|
//! | PATH 解析 server 二进制(`servers.which`) | ✅ 已平台正确化,下沉到 `platform.exe_lookup`(`;` 切 / `\` 拼 / `PATHEXT` 试探) |
//! | 子进程 spawn / pipe / poll / terminate(`transport` → `platform.process`) | ✅ 已有真 Windows 实现(CreatePipe + CreateProcessW + PeekNamedPipe + TerminateProcess) |
//! | `workspace.isInsideWorkspace` 的边界判定 | ✅ 已支持盘符、UNC 共享根、`\\?\` 前缀、混用斜杠与 ASCII 大小写比对(`util/path.zig` + `workspace.zig`) |
//! | `client.pathToUri` / `uriToPath` 产的 `file://` URI | ✅ 已支持盘符(`file:///c%3A/...`)、UNC(`file://server/share/...`)、verbatim 前缀与百分号编解码,并有往返单测(`service.getOrSpawn` 共用) |
//! | npm 装出的 `.cmd` / `.bat` server 垫片 | ✅ 通过系统 `System32\cmd.exe /d /v:off /s /c` + 参数危险字符拒绝 + `NoDefaultCurrentDirectoryInExePath=1` + 剥离非绝对 `PATH` 段 + Job Object 整树回收安全放行(`.ps1`/`.vbs` 等非批处理脚本仍显式提示不支持) |
//!
//! 上表任一行状态变化时,**同时更新这里**——这张表是唯一的 Windows 就绪声明。

pub const transport = @import("transport.zig");
pub const protocol = @import("protocol.zig");
pub const reporter = @import("reporter.zig");
pub const workspace = @import("workspace.zig");
pub const servers = @import("servers.zig");
pub const capability = @import("capability.zig");
pub const client = @import("client.zig");
pub const service = @import("service.zig");
pub const symbols = @import("symbols.zig");

test {
    _ = transport;
    _ = protocol;
    _ = reporter;
    _ = workspace;
    _ = servers;
    _ = capability;
    _ = client;
    _ = service;
    _ = symbols;
}
