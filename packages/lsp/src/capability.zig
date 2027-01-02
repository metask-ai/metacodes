//! 符号能力状态的**唯一**词汇表(issue #17)。
//!
//! 病根:符号能力曾有两个互不约束的谓词——决策侧 `hasSymbolsFor` 查编译期静态 `SERVERS` 表
//! (只看扩展名),使用侧 `service.getOrSpawn` 查运行期(which → spawn → broken-set)。tree-sitter
//! 时代 grammar 静态链接,"扩展名注册"⇔"能力可用"成立,一个谓词两个状态就够;`1515b34` 把符号
//! 来源换成外部 LSP 进程后,依赖的性质从编译期事实变成运行期进程,能力契约却没跟着改——
//! 于是"能力缺失"被压成空结果,模型读成"查无定义"。
//!
//! 修法:三态取代两态,且**原因只有这一份定义**。上层拿到 `Unavailable` 必须把它讲出来,
//! 绝不允许退化成裸 `[]` / 空大纲。
const std = @import("std");

/// 符号能力缺失的原因。**不是**"查无符号"——文件真的没有符号时走的是"能力在位 + 空列表"。
///
/// 产出方分两层(各自只产自己能观测到的子集,注释标明):
///  - 工具层(`tools/symbol_provider.zig`):`lsp_disabled` / `path_unresolved`
///    以及门禁阶段的 `no_server_for_language` / `server_not_installed`。
///  - LSP 层(`lsp/service.zig`):`no_server_for_language` / `outside_workspace` /
///    `server_not_installed` / `server_unavailable`。
pub const Reason = enum {
    /// 当前上下文没有 LSP 服务。两种来源:用户 `--no-lsp` 关掉了;或者这个执行上下文本就
    /// 没装配 Service——**subagent 就是后者**(`agent_loop.Options.lsp` 不透传进子 loop,原因见
    /// 那里:`lsp/client.zig` 要求 sendRequest 由单一 caller 线程串行调,而 subagent 跑在后台
    /// 线程上)。措辞因此不能咬死是 `--no-lsp` 干的。(工具层产)
    lsp_disabled,
    /// 该扩展名在 `SERVERS` 里没有注册的 language server。
    no_server_for_language,
    /// 注册表里有,但它的可执行文件此刻解析不到(不在 PATH)。**issue #17 的原始病例**。
    server_not_installed,
    unsupported_windows_wrapper,
    /// 二进制在,但 server 起不来:spawn/initialize 失败、已在 broken-set、client 满员,
    /// 或 didOpen/documentSymbol 请求失败。
    server_unavailable,
    /// 文件不在 git workspace 内(或解析不出 server root),LSP 按设计不启动。
    outside_workspace,
    /// 拿不到 cwd,相对路径转不成绝对路径,无法构造 LSP URI。(工具层产)
    path_unresolved,
};

/// `why()` 输出的建议缓冲大小(最长一条 = 前缀 + 一个 server 二进制名)。
pub const WHY_BUF: usize = 256;

/// 能力缺失(原因 + 一个静态细节串)。`detail` 指向 `SERVERS` 里的常量(binary / server_id),
/// 无所有权、可自由按值复制、生命周期与程序等长。
pub const Unavailable = struct {
    reason: Reason,
    /// `.server_not_installed` → 缺失的可执行名;`.server_unavailable` → server_id;其余为空。
    detail: []const u8 = "",

    /// 一句"为什么没有符号"的说明,供工具直接嵌进给模型看的输出。**不带主语和句号**,
    /// 调用方自己包前后文——措辞只有这一份,CodeMap / FindSymbol / Read-outline 不会各自漂移。
    /// `buf` 建议 `WHY_BUF` 字节;不够时退回不含 detail 的静态串(绝不截断出半截单词)。
    pub fn why(self: Unavailable, buf: []u8) []const u8 {
        return switch (self.reason) {
            .lsp_disabled => "language server integration is not available in this context (on by default; only headless -p mode accepts --no-lsp to turn it off)",
            .no_server_for_language => "no language server is registered for this file type",
            .server_not_installed => std.fmt.bufPrint(
                buf,
                "the '{s}' language server is not installed (not found in PATH)",
                .{self.detail},
            ) catch "the language server for this file type is not installed (not found in PATH)",
            .unsupported_windows_wrapper => std.fmt.bufPrint(
                buf,
                "the '{s}' language server was found on PATH only as a non-batch Windows script wrapper (such as .ps1 or .vbs), which cannot be started directly; install a .exe, .com, .cmd, or .bat distribution instead",
                .{self.detail},
            ) catch "the language server for this file type was found on PATH only as a non-batch Windows script wrapper (such as .ps1 or .vbs), which cannot be started directly; install a .exe, .com, .cmd, or .bat distribution instead",
            .server_unavailable => std.fmt.bufPrint(
                buf,
                "the '{s}' language server could not be started",
                .{self.detail},
            ) catch "the language server for this file type could not be started",
            .outside_workspace => "this file is outside a git workspace, where language servers are not started",
            .path_unresolved => "this file path could not be resolved to an absolute path",
        };
    }
};

/// 一次扫描里出现多种缺失原因时,该报哪一个。**按"用户能拿它做什么"排序**,不是按发生顺序。
///
/// 为什么不能用"先到先得":FindSymbol 的候选文件来自 `rg -l -w`,顺序是目录遍历序。一个顺带
/// 提到该名字的 `README.md` 排在 `.py` 前面,就会让结论变成"这种文件类型没有注册 language
/// server"——把真正要说的"pyright 没装"盖掉。恰恰是本 issue 要修的那种"说了等于没说"。
pub fn actionability(r: Reason) u8 {
    return switch (r) {
        .server_not_installed, .unsupported_windows_wrapper => 4, // 最可操作:装上就有
        .server_unavailable => 3, // 装了但起不来:去查 server
        .outside_workspace => 2, // 换个位置打开就有
        .lsp_disabled => 1, // 去掉 --no-lsp 就有(全局性,不会与别的原因混)
        .no_server_for_language, .path_unresolved => 0, // 对这个文件本来就无解,没什么可做
    };
}

/// 在已记录的原因与新出现的原因之间取更值得报告的那个(`null` = 还没记过)。
/// 同级**保留先记下的那个**——否则同一批候选文件里换个遍历顺序就会换掉 `detail`(报的
/// server 名跟着抖),结论不稳定。
pub fn moreActionable(current: ?Unavailable, candidate: Unavailable) Unavailable {
    const cur = current orelse return candidate;
    return if (actionability(candidate.reason) > actionability(cur.reason)) candidate else cur;
}

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;

test "why: server_not_installed 点名缺失的二进制" {
    var buf: [WHY_BUF]u8 = undefined;
    const u = Unavailable{ .reason = .server_not_installed, .detail = "pyright-langserver" };
    const s = u.why(&buf);
    try testing.expect(std.mem.indexOf(u8, s, "pyright-langserver") != null);
    try testing.expect(std.mem.indexOf(u8, s, "not installed") != null);
}

test "why: buf 太小 → 退回不含 detail 的静态串,不产半截输出" {
    var tiny: [4]u8 = undefined;
    const u = Unavailable{ .reason = .server_not_installed, .detail = "pyright-langserver" };
    const s = u.why(&tiny);
    try testing.expect(std.mem.indexOf(u8, s, "not installed") != null);
    try testing.expect(std.mem.indexOf(u8, s, "pyright-langserver") == null);
}

test "why: 每个 reason 都有非空说明(新增 reason 漏写措辞会在此暴露)" {
    var buf: [WHY_BUF]u8 = undefined;
    inline for (@typeInfo(Reason).@"enum".fields) |f| {
        const u = Unavailable{ .reason = @field(Reason, f.name), .detail = "srv" };
        try testing.expect(u.why(&buf).len > 0);
    }
}

test "why: lsp_disabled 说清'默认是开的' + 关它的开关名" {
    var buf: [WHY_BUF]u8 = undefined;
    const s = (Unavailable{ .reason = .lsp_disabled }).why(&buf);
    // 默认翻转后措辞必须跟着翻:引导用户去掉 --no-lsp,而不是再加一个已经默认开的 --lsp。
    try testing.expect(std.mem.indexOf(u8, s, "--no-lsp") != null);
    try testing.expect(std.mem.indexOf(u8, s, "on by default") != null);
    try testing.expect(std.mem.indexOf(u8, s, "-p") != null);
    try testing.expect(std.mem.indexOf(u8, s, "only headless -p mode accepts --no-lsp") != null);
}

test "actionability: 能装的排在没得治的前面(混合候选文件时的取舍)" {
    try testing.expect(actionability(.server_not_installed) > actionability(.no_server_for_language));
    try testing.expect(actionability(.server_not_installed) > actionability(.outside_workspace));
    try testing.expect(actionability(.server_unavailable) > actionability(.no_server_for_language));
    try testing.expect(actionability(.outside_workspace) > actionability(.no_server_for_language));
    // lsp_disabled 是全局的,不会和别的原因混;但也不该被"这类型没 server"盖掉。
    try testing.expect(actionability(.lsp_disabled) > actionability(.no_server_for_language));
}

test "moreActionable: 先到的没得治的原因会被后到的可操作原因顶掉" {
    const md = Unavailable{ .reason = .no_server_for_language };
    const py = Unavailable{ .reason = .server_not_installed, .detail = "pyright-langserver" };
    // README.md 先被 rg 列出来,.py 在后 —— 结论必须是"pyright 没装"。
    try testing.expectEqual(Reason.server_not_installed, moreActionable(md, py).reason);
    // 反向也一样:更可操作的先到就守住,不被后面的噪声覆盖。
    try testing.expectEqual(Reason.server_not_installed, moreActionable(py, md).reason);
    // 首次记录直接采用。
    try testing.expectEqual(Reason.no_server_for_language, moreActionable(null, md).reason);
    // 同级不抖动(保持先到的,detail 稳定)。
    const py2 = Unavailable{ .reason = .server_not_installed, .detail = "gopls" };
    try testing.expectEqualStrings("pyright-langserver", moreActionable(py, py2).detail);
}

test "why: unsupported_windows_wrapper names binary and explains non-batch script wrappers are unsupported" {
    var buf: [WHY_BUF]u8 = undefined;
    const u = Unavailable{ .reason = .unsupported_windows_wrapper, .detail = "typescript-language-server" };
    const s = u.why(&buf);
    try testing.expect(std.mem.indexOf(u8, s, "typescript-language-server") != null);
    try testing.expect(std.mem.indexOf(u8, s, "found on PATH") != null);
    try testing.expect(std.mem.indexOf(u8, s, ".ps1") != null);
    try testing.expect(std.mem.indexOf(u8, s, ".cmd") != null);
    try testing.expect(std.mem.indexOf(u8, s, ".cmd/script wrapper") == null);
    try testing.expect(std.mem.indexOf(u8, s, "not installed") == null);
}
