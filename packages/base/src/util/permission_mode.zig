/// 权限模式(Claude Code 的 5 个执行模式 + 历史别名;不含 plan 模式)。
///
/// - default      :仅只读工具免询问(对齐官方;旧 cc-zig 的 `prompt` 等价)
/// - accept_edits :读 + 文件编辑 + fs 命令(mkdir/touch/mv/cp/rm/rmdir/sed) 免询问(限工作目录)
/// - auto         :全部尝试 ALLOW + 后台分类器(短期用 risk-level 近似)
/// - dont_ask     :只放行 permissions.allow 预批准的;其它全 deny
/// - bypass_permissions :跳过所有 prompt;rm -rf / 仍 prompt 作为电路断路器
///
/// 兼容别名:
///   prompt → default
///   bypass → bypass_permissions
///
/// 数值显式钉住:2 曾是已移除的 `plan`,留空不复用,任何仍按整数存放模式的地方
/// (AgentCore 检查点字节、测试里的"非法字节")都不会因删除而错位。
pub const PermissionMode = enum(u8) {
    default = 0,
    accept_edits = 1,
    auto = 3,
    dont_ask = 4,
    bypass_permissions = 5,
    // ---- 历史别名(已弃用,仍接受) ----
    /// @deprecated 用 default
    prompt = 6,
    /// @deprecated 用 bypass_permissions
    bypass = 7,
};

pub fn nextInteractive(mode: PermissionMode) PermissionMode {
    return switch (mode) {
        .default, .prompt => .accept_edits,
        .accept_edits, .auto, .dont_ask, .bypass_permissions, .bypass => .default,
    };
}
