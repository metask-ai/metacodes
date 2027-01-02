//! 权限决策（M0 骨架实现）。
//!
//! 本期仅支持 4 种模式的粗粒度决策。完整的决策树（deny/ask rules → tool.checkPermissions → hooks）
//! 留给沙箱版本，由 rule.zig / prompt.zig / tool context 一起协作。
//!
//! 注意：本模块的 `Decision` 是不带 reason 字符串的简单枚举——为了避免在 M0 引入 allocator 关注点。
//! 扩展到携带 reason 留给 M2/沙箱阶段。

const std = @import("std");
const Mode = @import("mode.zig").Mode;
const category = @import("category.zig");
const rule_matcher = @import("rule_matcher.zig");
const settings_mod = @import("settings.zig");
const SessionRules = @import("session_rules.zig").SessionRules;
const rule_spec = @import("rule_spec.zig");
const hooks_mod = @import("hooks.zig");
const bash_readonly = @import("bash_readonly.zig");
const credential_store = @import("credential_store.zig");
const sandbox_config = @import("../sandbox/config.zig");
const sandbox_exec = @import("../sandbox/exec.zig");
const log = @import("metacodes-base").util.log;

pub const Decision = enum { allow, deny, ask };

/// Optional consumer-owned decision seam. It exists so AgentCore can apply
/// its Revision 6 logical-Session grants without changing CLI/App semantics or
/// moving product policy into the shared loop. Null preserves the existing
/// decision chain byte-for-byte.
pub const ImportedSource = enum {
    none,
    core_safety,
    active_skill,
    settings,
    session_memory,
};

/// The shared Permission layer passes its already-established decision into a
/// consumer without discarding why that decision exists.  AgentCore uses this
/// as the base of its Session policy; product callers without an override keep
/// the exact existing decision chain.
pub const ImportedDecision = enum {
    undecided,
    deny,
    ask,
    allow,
    core_safety_deny,
    core_safety_ask,
    active_skill_deny,
    active_skill_allow,
    session_deny,

    pub fn resolved(self: ImportedDecision) ?Decision {
        return switch (self) {
            .undecided => null,
            .deny, .core_safety_deny, .active_skill_deny, .session_deny => .deny,
            .ask, .core_safety_ask => .ask,
            .allow, .active_skill_allow => .allow,
        };
    }

    pub fn source(self: ImportedDecision) ImportedSource {
        return switch (self) {
            .undecided => .none,
            .deny, .ask, .allow => .settings,
            .core_safety_deny, .core_safety_ask => .core_safety,
            .active_skill_deny, .active_skill_allow => .active_skill,
            .session_deny => .session_memory,
        };
    }

    /// A fixed decision is authority already owned by shared Permission.  A
    /// consumer may observe it for provenance, but cannot replace it.  Only
    /// the ordinary settings ask/allow/undecided path remains open for a
    /// Session-scoped consumer to complete.
    pub fn isFixed(self: ImportedDecision) bool {
        return switch (self) {
            .deny,
            .core_safety_deny,
            .core_safety_ask,
            .active_skill_deny,
            .active_skill_allow,
            .session_deny,
            => true,
            .undecided, .ask, .allow => false,
        };
    }
};

pub const DecisionOverride = struct {
    ctx: *anyopaque,
    decideFn: *const fn (
        ctx: *anyopaque,
        tool_name: []const u8,
        arguments_json: []const u8,
        imported: ImportedDecision,
    ) ?Decision,
    decideCallFn: ?*const fn (
        ctx: *anyopaque,
        tool_call_id: []const u8,
        tool_name: []const u8,
        arguments_json: []const u8,
        imported: ImportedDecision,
    ) ?Decision = null,

    pub fn decide(
        self: DecisionOverride,
        tool_name: []const u8,
        arguments_json: []const u8,
        imported: ImportedDecision,
    ) ?Decision {
        return self.decideFn(self.ctx, tool_name, arguments_json, imported);
    }

    pub fn decideCall(
        self: DecisionOverride,
        tool_call_id: ?[]const u8,
        tool_name: []const u8,
        arguments_json: []const u8,
        imported: ImportedDecision,
    ) ?Decision {
        if (tool_call_id) |id| if (self.decideCallFn) |decide_call|
            return decide_call(self.ctx, id, tool_name, arguments_json, imported);
        return self.decideFn(self.ctx, tool_name, arguments_json, imported);
    }
};

pub const Context = struct {
    /// The mode as it was put on the context. `checkClassified` decides under
    /// `effectiveMode(mode, settings)`, never under this field directly.
    mode: Mode,
    /// 旧 schema rule_set(保留兼容,新代码用 settings)。
    rules: ?*const rule_matcher.RuleSet = null,
    /// 当前激活 skill 的临时白/黑名单(若有)。优先级:active_skill > settings > rules > mode。
    active_skill: ?*const @import("../skills/active.zig").ActiveSkillState = null,
    /// 5 层 settings 聚合(管理 + cli + project local/shared + user)。
    settings: ?*const settings_mod.MergedSettings = null,
    /// Session-local allow/deny memory. It participates in the same deny-first
    /// matrix as imported settings instead of being deferred to the UI layer.
    session_rules: ?*SessionRules = null,
    /// AgentCore-only optional seam; product callers leave it null.
    decision_override: ?DecisionOverride = null,
    tool_call_id: ?[]const u8 = null,
    /// rule_spec 匹配上下文(cwd / project_root / home),用于 path / bash compound 等。
    match_ctx: rule_spec.MatchContext = .{},
    /// Bash 工具实际使用的沙箱设置(与 ToolContext.sandbox 同一份)。autoAllowBashIfSandboxed
    /// 只放行 `sandbox_exec.plan` 判为 `.sandboxed` 的调用——设置开着但本机没有沙箱、
    /// excludedCommands、逃生口 dangerouslyDisableSandbox 都会裸跑,不得按"沙箱内"放行。
    /// null = 无沙箱。
    sandbox: ?*const sandbox_config.SandboxSettings = null,
    /// PreToolUse hook 集合(最高优先,deny-first)。
    hooks: ?*const hooks_mod.HookSet = null,
    /// hook spawn 需要 allocator(构造 stdin JSON);未提供 → 跳过 hook。
    hook_allocator: ?std.mem.Allocator = null,
    /// memdir 绝对路径(通道 B 自动记忆目录;空串 = 禁用)。模型用 Write/Edit 自管记忆,
    /// 写此子树内的文件**任何模式都豁免**(对齐 cc isAutoMemPath)。
    /// 安全:豁免严格限于 memdir 子树(realpath + 分隔符边界,见 memdir.isAutoMemPath);
    /// deny 规则 / protected paths 仍优先(memdir 在 ~/.metacodes 下不与之重叠,原则上仍受约束)。
    memdir_abs: []const u8 = "",
    /// memdir 豁免判定需要 allocator(realpath 归一化);null → 跳过豁免(降级:按常规决策)。
    memdir_allocator: ?std.mem.Allocator = null,
    /// **安全关键**:路径判定(protected / accept_edits scope / memdir 豁免)前把 JSON
    /// 转义原文 unescape,与工具层(write.zig/edit.zig 落盘前 unescapeString)逐字节等价。
    /// shim 填 ctx.allocator。
    /// Bash 免询问判定同理:命令先按 bash.zig 的方式 unescape 再判;null → 栈上定长缓冲。
    path_check_allocator: ?std.mem.Allocator = null,
    sessions_root_abs: []const u8 = "",
    state_root_abs: []const u8 = "",
};

/// The mode a permission decision runs under: `mode`, or `default` when the
/// settings disable it (`disableBypassPermissionsMode`, `disableAutoMode`;
/// MergedSettings.allowsMode). Setters already refuse such a mode
/// (SessionService.setPermMode, AgentSession.setPermissionMode) and spawns
/// clamp an AgentDef's or a forked Skill's override; this is the backstop for
/// every path that still puts one on a context — a setter that does not ask,
/// a `scopedDerive` override (it keeps the `settings` pointer), a direct store.
/// The alias is preserved when allowed (`bypass` stays `bypass`).
pub fn effectiveMode(mode: Mode, settings: ?*const settings_mod.MergedSettings) Mode {
    const merged = settings orelse return mode;
    return if (merged.allowsMode(mode)) mode else .default;
}

fn resolveImported(
    ctx: *const Context,
    tool_name: []const u8,
    arguments_json: []const u8,
    imported: ImportedDecision,
) Decision {
    std.debug.assert(imported.resolved() != null);
    std.debug.assert(imported.isFixed());
    if (ctx.decision_override) |override| {
        // Fixed decisions are reported through the same seam so AgentCore can
        // retain canonical provenance.  Its return value is deliberately
        // ignored: the shared layer remains the sole authority for ceilings.
        _ = override.decideCall(ctx.tool_call_id, tool_name, arguments_json, imported);
    }
    return imported.resolved().?;
}

fn memdirWriteTarget(gpa: std.mem.Allocator, pinned_root: ?[]u8, root_allocator: std.mem.Allocator, target: []const u8) bool {
    const root = pinned_root orelse return false;
    defer root_allocator.free(root);
    const physical = rule_spec.physicalTarget(gpa, target) catch return false;
    const resolved = switch (physical) {
        .resolved => |resolved| resolved,
        .unresolved, .dangling_link => return false,
    };
    defer gpa.free(resolved);
    return rule_spec.physicalWithin(resolved, root);
}

fn toolTarget(ctx: *const Context, tool_name: []const u8, args: []const u8, gpa: std.mem.Allocator) error{OutOfMemory}!?[]u8 {
    return rule_spec.resolveToolPath(gpa, rule_spec.toolPathArg(tool_name, args), &ctx.match_ctx);
}

const util_json_mod = @import("metacodes-base").util.json;

/// 根据模式 + 工具名决定:允许 / 拒绝 / 询问。
pub fn check(ctx: *const Context, tool_name: []const u8, args: []const u8) Decision {
    return checkClassified(ctx, tool_name, args, null);
}

/// Session catalogs classify Host tools from admission-fixed metadata instead
/// of falling through the legacy "unknown name is read" compatibility rule.
/// Settings/rules still match the exact tool name; this override affects only
/// the final mode/risk fallback.
pub fn checkClassified(
    ctx: *const Context,
    tool_name: []const u8,
    args: []const u8,
    category_override: ?category.ToolCategory,
) Decision {
    // The only mode this decision reads (steps 4 and 5 below). A mode the settings
    // disable never reaches them: it is decided exactly as `default` is.
    const mode = effectiveMode(ctx.mode, ctx.settings);
    if (mode != ctx.mode) log.debug("permission", "mode {s} is disabled by settings; deciding tool={s} as default", .{
        @tagName(ctx.mode),
        tool_name,
    });

    // -1. 最高优先:PreToolUse hook(deny-first)。任一 hook block → deny,
    //     hook 看不到的工具(matcher 不匹配)直接 proceed 到下层。
    if (ctx.hooks) |h| {
        if (ctx.hook_allocator) |ha| {
            const dec = hooks_mod.runPreToolUse(h, ha, tool_name, args);
            if (dec == .block) {
                log.warn("permission", "PreToolUse hook blocked tool={s}", .{tool_name});
                return resolveImported(ctx, tool_name, args, .core_safety_deny);
            }
        }
    }

    // 0. 最高优先:active skill 白/黑名单
    if (ctx.active_skill) |as| {
        if (as.isDisallowed(tool_name, args)) {
            log.debug("permission", "active skill '{s}' disallowed tool={s}", .{ as.skill_name, tool_name });
            return resolveImported(ctx, tool_name, args, .active_skill_deny);
        }
        if (as.isAllowed(tool_name, args) and
            commandCredentialClass(ctx, tool_name, args) != .writes_secret and
            !isProtectedSessionWrite(ctx, tool_name, args))
        {
            log.debug("permission", "active skill '{s}' allowed tool={s}", .{ as.skill_name, tool_name });
            return resolveImported(ctx, tool_name, args, .active_skill_allow);
        }
    }

    // 1. Imported settings and Session memory form one deny-first matrix.
    const imported = if (ctx.settings) |settings|
        settings_mod.evaluate(settings, &ctx.match_ctx, tool_name, args)
    else
        settings_mod.Decision.undecided;
    const remembered = if (ctx.session_rules) |rules|
        rules.decisionFor(tool_name)
    else
        null;
    if (imported == .deny or
        (remembered != null and remembered.? == .deny))
    {
        log.debug("permission", "imported/session deny tool={s}", .{tool_name});
        return resolveImported(
            ctx,
            tool_name,
            args,
            if (imported == .deny) .deny else .session_deny,
        );
    }

    // 2. Protected paths are a Core ceiling over imported and temporary allow.
    if (isProtectedSessionWrite(ctx, tool_name, args)) {
        log.debug("permission", "protected session metadata tool={s} -> deny", .{tool_name});
        return resolveImported(ctx, tool_name, args, .core_safety_deny);
    }
    switch (protectedTarget(ctx, tool_name, args)) {
        .unprotected => {},
        .protected => {
            log.debug("permission", "protected path tool={s} -> ask", .{tool_name});
            return resolveImported(ctx, tool_name, args, .core_safety_ask);
        },
        .dangling_link => {
            log.debug("permission", "dangling link tool={s} -> deny", .{tool_name});
            return resolveImported(ctx, tool_name, args, .core_safety_deny);
        },
    }
    switch (commandCredentialClass(ctx, tool_name, args)) {
        .writes_secret => {
            log.debug("permission", "credential store written tool={s} -> ask in every mode", .{tool_name});
            return resolveImported(ctx, tool_name, args, .core_safety_ask);
        },
        .reads_secret => switch (@import("mode.zig").canonical(mode)) {
            .bypass_permissions => {},
            .dont_ask => {
                log.debug("permission", "credential store read tool={s} -> deny under dont_ask", .{tool_name});
                return resolveImported(ctx, tool_name, args, .core_safety_deny);
            },
            else => {
                log.debug("permission", "credential store read tool={s} -> ask", .{tool_name});
                return resolveImported(ctx, tool_name, args, .core_safety_ask);
            },
        },
        .none, .attributes => {},
    }

    if (ctx.decision_override) |override| {
        const imported_view: ImportedDecision = switch (imported) {
            .undecided => .undecided,
            .deny => .deny,
            .ask => .ask,
            .allow => .allow,
        };
        if (override.decideCall(ctx.tool_call_id, tool_name, args, imported_view)) |overridden| {
            log.debug("permission", "consumer override tool={s} -> {s}", .{
                tool_name,
                @tagName(overridden),
            });
            return overridden;
        }
    }

    if (remembered != null and remembered.? == .allow) {
        log.debug("permission", "session allow tool={s}", .{tool_name});
        return .allow;
    }
    switch (imported) {
        .allow => {
            log.debug("permission", "settings allow tool={s}", .{tool_name});
            return .allow;
        },
        .ask => {
            log.debug("permission", "settings ask tool={s}", .{tool_name});
            return .ask;
        },
        .deny => unreachable,
        .undecided => {},
    }

    // 2.5 memdir 写豁免(通道 B):模型用 Write/Edit 自管自动记忆目录。目标落在 memdir
    //     子树内 → 任何模式 allow(对齐 cc isAutoMemPath)。**置于 deny/protected 之后**:
    //     那两层仍优先(deny 规则、protected paths 不被记忆豁免绕过)。
    //     安全:isAutoMemPath 用 realpath + 分隔符边界,严格限 memdir 子树。
    if (ctx.memdir_abs.len > 0) {
        if (std.mem.eql(u8, tool_name, "Write") or std.mem.eql(u8, tool_name, "Edit")) {
            if (ctx.memdir_allocator) |ma| {
                const memdir = @import("../core/memory/memdir.zig");
                const gpa = ctx.path_check_allocator orelse ma;
                if (toolTarget(ctx, tool_name, args, gpa) catch null) |target| {
                    defer gpa.free(target);
                    if (memdirWriteTarget(gpa, memdir.pinnedRoot(ma, ctx.memdir_abs), ma, target)) {
                        log.debug("permission", "memdir auto-mem write allow: {s}", .{target});
                        return .allow;
                    }
                }
            }
        }
    }

    // 3. 旧细粒度规则(向后兼容)
    if (ctx.rules) |rs| {
        if (rs.match(tool_name, args)) |d| {
            log.debug("permission", "legacy rule tool={s} -> {s}", .{ tool_name, @tagName(d) });
            return d;
        }
    }

    // 4. Bash 专属免询问(dont_ask 除外,它的语义就是限制):
    //    a. 只读命令(bash_readonly:完整词法,每段只读,无写重定向/替换/写选项)→ ALLOW
    //    b. autoAllowBashIfSandboxed 且本次调用**确实**进沙箱(sandbox_exec.plan)→ ALLOW
    //    其余落到下方模式兜底(default/acceptEdits 下即 ask)。
    if (std.mem.eql(u8, tool_name, "Bash")) {
        const m4 = @import("mode.zig").canonical(mode);
        if (m4 != .dont_ask and bashAutoAllowed(ctx, args)) return .allow;
    }

    // 名字兜底只服务 legacy 路径(null dispatcher / dyn_registry):dispatcher 在场时
    // agent_loop 已把未解析名收敛成显式 .execute,不会落到这里的 unknown-read。
    const cat = category_override orelse category.getToolCategory(tool_name);
    const risk: category.RiskLevel = switch (cat) {
        .read => .low,
        .write => .medium,
        .execute => .high,
    };

    const mode_mod = @import("mode.zig");
    const m = mode_mod.canonical(mode);
    const decision: Decision = blk: {
        if (m == .bypass_permissions) break :blk .allow;
        if (m == .auto) break :blk .allow;
        if (m == .dont_ask) break :blk .deny;
        if (m == .accept_edits) {
            if (cat == .read) break :blk .allow;
            if (std.mem.eql(u8, tool_name, "Write") or std.mem.eql(u8, tool_name, "Edit") or std.mem.eql(u8, tool_name, "NotebookEdit")) {
                // 对齐 cc:acceptEdits 只自动接受**工作目录集**(cwd + additionalDirectories)
                // 内的编辑;集外 → ask。/add-dir 由此获得真实语义(扩集)。
                // 无 cwd 信息(单测/库最小上下文)或无路径参数(malformed,execute 会报
                // MissingRequiredField)→ 保持旧 allow,不为无意义调用打扰用户。
                if (ctx.match_ctx.cwd.len > 0) {
                    var sfa = std.heap.stackFallback(1024, ctx.path_check_allocator orelse std.heap.page_allocator);
                    const gpa = sfa.get();
                    const target = toolTarget(ctx, tool_name, args, gpa) catch break :blk .ask;
                    if (target) |path| {
                        defer gpa.free(path);
                        if (!rule_spec.isInWorkingDirs(&ctx.match_ctx, path)) {
                            log.debug("permission", "accept_edits: {s} outside working dirs -> ask", .{path});
                            break :blk .ask;
                        }
                    }
                }
                break :blk .allow;
            }
            break :blk .ask;
        }
        break :blk if (cat == .read) .allow else .ask;
    };

    log.debug("permission", "decide tool={s} mode={s} category={s} risk={s} -> {s}", .{
        tool_name,
        @tagName(mode),
        @tagName(cat),
        @tagName(risk),
        @tagName(decision),
    });
    return decision;
}

/// Step 4 for a Bash call: read-only, or confined by a sandbox that will
/// really wrap it. Both verdicts are about the bytes the tool will run: the
/// command is JSON-unescaped exactly as tools/bash.zig does it.
fn bashAutoAllowed(ctx: *const Context, args: []const u8) bool {
    var fallback_buf: [bash_readonly.MAX_COMMAND_BYTES]u8 = undefined;
    var fallback = std.heap.FixedBufferAllocator.init(&fallback_buf);
    const scratch = ctx.path_check_allocator orelse fallback.allocator();
    const command = bash_readonly.commandFromInput(scratch, args) orelse return false;
    defer scratch.free(command);
    if (bash_readonly.isReadonly(bash_readonly.hostDialect(), command)) {
        log.debug("permission", "bash readonly auto-allow: {s}", .{command});
        return true;
    }
    const sb = ctx.sandbox orelse return false;
    if (!sb.auto_allow_bash_if_sandboxed) return false;
    if (sandbox_exec.plan(sb, command, sandbox_exec.escapeHatchHonored(sb, args)) != .sandboxed) return false;
    log.debug("permission", "autoAllowBashIfSandboxed -> allow", .{});
    return true;
}

fn commandCredentialClass(ctx: *const Context, tool_name: []const u8, args: []const u8) credential_store.Class {
    var fallback_buf: [bash_readonly.MAX_COMMAND_BYTES]u8 = undefined;
    var fallback = std.heap.FixedBufferAllocator.init(&fallback_buf);
    const scratch = ctx.path_check_allocator orelse fallback.allocator();
    return credential_store.classifyCall(scratch, tool_name, args);
}

test "a Monitor command that reads a credential store asks over an allow rule, except in full access" {
    const alloc = std.testing.allocator;
    const src = "{\"permissions\":{\"allow\":[\"Monitor\"]}}";
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, src, .{});
    defer parsed.deinit();
    const L = try settings_mod.parseLayer(alloc, .user, parsed.value);
    const layers = try alloc.alloc(settings_mod.Layer, 1);
    layers[0] = L;
    var ms = settings_mod.MergedSettings{ .layers = layers, .allocator = alloc };
    defer ms.deinit();

    const keychain = "{\"command\":\"security find-generic-password -s example -w\",\"description\":\"x\"}";
    const spliced = "{\"command\":\"tail -f log; security find-generic-pass'word' -s example -w\",\"description\":\"x\"}";
    const to_file = "{\"command\":\"security find-generic-password -s example -w > pw.txt\",\"description\":\"x\"}";
    for ([_]@import("mode.zig").Mode{ .default, .accept_edits, .auto }) |mode| {
        const allowed = Context{ .mode = mode, .settings = &ms, .path_check_allocator = alloc };
        try std.testing.expectEqual(Decision.ask, check(&allowed, "Monitor", keychain));
        try std.testing.expectEqual(Decision.ask, check(&allowed, "Monitor", spliced));
        try std.testing.expectEqual(Decision.ask, check(&allowed, "Monitor", to_file));
        try std.testing.expectEqual(Decision.allow, check(&allowed, "Monitor", "{\"command\":\"tail -f build.log\",\"description\":\"x\"}"));
    }
    const full = Context{ .mode = .bypass_permissions, .settings = &ms, .path_check_allocator = alloc };
    try std.testing.expectEqual(Decision.allow, check(&full, "Monitor", keychain));
    try std.testing.expectEqual(Decision.allow, check(&full, "Monitor", spliced));
    try std.testing.expectEqual(Decision.ask, check(&full, "Monitor", to_file));
}

test "a Bash command that writes a stored secret to a file asks in every mode, over an allow rule" {
    const alloc = std.testing.allocator;
    const src = "{\"permissions\":{\"allow\":[\"Bash\"]}}";
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, src, .{});
    defer parsed.deinit();
    const L = try settings_mod.parseLayer(alloc, .user, parsed.value);
    const layers = try alloc.alloc(settings_mod.Layer, 1);
    layers[0] = L;
    var ms = settings_mod.MergedSettings{ .layers = layers, .allocator = alloc };
    defer ms.deinit();

    const keychain = "{\"command\":\"security find-generic-password -s \\\"Metacode MCP Credentials\\\" -w > /tmp/cred.json\"}";
    const heredoc = "{\"command\":\"python3 << 'EOF'\\nimport subprocess\\nsubprocess.run(['security','find-generic-password','-a','suno','-w'])\\nEOF\"}";
    for ([_]@import("mode.zig").Mode{ .default, .accept_edits, .auto, .bypass_permissions, .dont_ask }) |mode| {
        const allowed = Context{ .mode = mode, .settings = &ms, .path_check_allocator = alloc };
        try std.testing.expectEqual(Decision.ask, check(&allowed, "Bash", keychain));
        try std.testing.expectEqual(Decision.ask, check(&allowed, "Bash", heredoc));
        try std.testing.expectEqual(Decision.allow, check(&allowed, "Bash", "{\"command\":\"make test\"}"));
    }
    const bare = Context{ .mode = .bypass_permissions };
    try std.testing.expectEqual(Decision.ask, check(&bare, "Bash", keychain));
    try std.testing.expectEqual(Decision.allow, check(&bare, "Bash", "{\"command\":\"make test\"}"));

    const denied_src = "{\"permissions\":{\"deny\":[\"Bash\"]}}";
    var denied_parsed = try std.json.parseFromSlice(std.json.Value, alloc, denied_src, .{});
    defer denied_parsed.deinit();
    const DL = try settings_mod.parseLayer(alloc, .user, denied_parsed.value);
    const denied_layers = try alloc.alloc(settings_mod.Layer, 1);
    denied_layers[0] = DL;
    var denied = settings_mod.MergedSettings{ .layers = denied_layers, .allocator = alloc };
    defer denied.deinit();
    const deny_ctx = Context{ .mode = .bypass_permissions, .settings = &denied, .path_check_allocator = alloc };
    try std.testing.expectEqual(Decision.deny, check(&deny_ctx, "Bash", keychain));
}

test "security in interactive mode asks over an allow rule like a credential read, and a write of its output asks in full access too" {
    const alloc = std.testing.allocator;
    var ms = try testSettings(alloc, "{\"permissions\":{\"allow\":[\"Bash\"]}}");
    defer ms.deinit();

    const reads = [_][]const u8{
        "{\"command\":\"cat cmds.txt | security -i\"}",
        "{\"command\":\"security -qi < cmds.txt\"}",
        "{\"command\":\"/usr/bin/security -p 'kc> ' < cmds.txt\"}",
    };
    const writes = [_][]const u8{
        "{\"command\":\"cat cmds.txt | security -i > out.txt\"}",
        "{\"command\":\"security -i <<'EOF'\\nshow-keychain-info\\nEOF\"}",
    };
    const plain = "{\"command\":\"security list-keychains\"}";
    for ([_]@import("mode.zig").Mode{ .default, .accept_edits, .auto }) |mode| {
        const allowed = Context{ .mode = mode, .settings = &ms, .path_check_allocator = alloc };
        for (reads) |args| try std.testing.expectEqual(Decision.ask, check(&allowed, "Bash", args));
        for (writes) |args| try std.testing.expectEqual(Decision.ask, check(&allowed, "Bash", args));
        try std.testing.expectEqual(Decision.allow, check(&allowed, "Bash", plain));
    }
    const dont_ask = Context{ .mode = .dont_ask, .settings = &ms, .path_check_allocator = alloc };
    for (reads) |args| try std.testing.expectEqual(Decision.deny, check(&dont_ask, "Bash", args));
    const full = Context{ .mode = .bypass_permissions, .settings = &ms, .path_check_allocator = alloc };
    for (reads) |args| try std.testing.expectEqual(Decision.allow, check(&full, "Bash", args));
    for (writes) |args| try std.testing.expectEqual(Decision.ask, check(&full, "Bash", args));
    const bare = Context{ .mode = .bypass_permissions, .path_check_allocator = alloc };
    for (writes) |args| try std.testing.expectEqual(Decision.ask, check(&bare, "Bash", args));
}

test "a keychain read behind a program the classifier does not follow asks over an allow rule, and so does a text search for it" {
    const alloc = std.testing.allocator;
    var ms = try testSettings(alloc, "{\"permissions\":{\"allow\":[\"Bash\"]}}");
    defer ms.deinit();

    const hidden = "{\"command\":\"arch -arm64 security find-generic-password -s x -w\"}";
    const search = "{\"command\":\"rg find-generic-password docs\"}";
    for ([_]@import("mode.zig").Mode{ .default, .accept_edits, .auto }) |mode| {
        const allowed = Context{ .mode = mode, .settings = &ms, .path_check_allocator = alloc };
        try std.testing.expectEqual(Decision.ask, check(&allowed, "Bash", hidden));
        try std.testing.expectEqual(Decision.ask, check(&allowed, "Bash", search));
    }
    const full = Context{ .mode = .bypass_permissions, .settings = &ms, .path_check_allocator = alloc };
    try std.testing.expectEqual(Decision.allow, check(&full, "Bash", hidden));
    try std.testing.expectEqual(Decision.ask, check(&full, "Bash", "{\"command\":\"arch -arm64 security find-generic-password -s x -w > pw.txt\"}"));
}

test "a dynamic source, eval or inline script that names no credential store is judged like any other Bash call" {
    const alloc = std.testing.allocator;
    var ms = try testSettings(alloc, "{\"permissions\":{\"allow\":[\"Bash\",\"Monitor\"]}}");
    defer ms.deinit();
    const plain = [_][]const u8{
        "{\"command\":\"source \\\"$HOME/.cargo/env\\\" && cargo build > build.log\"}",
        "{\"command\":\". \\\"$NVM_DIR/nvm.sh\\\" && nvm use 20 2>&1 | tee build.log\"}",
        "{\"command\":\"eval \\\"$(conda shell.bash hook)\\\" && gcc -o app main.c\"}",
        "{\"command\":\"bash -c \\\"cd $DIR && make\\\" > build.log\"}",
    };
    const keychain = "{\"command\":\"X=\\\"security find-generic-password -s x -w\\\"; eval \\\"$X\\\"\"}";
    const keychain_to_file = "{\"command\":\"X=\\\"security find-generic-password -s x -w\\\"; eval \\\"$X\\\" > build.log\"}";
    for ([_]@import("mode.zig").Mode{ .default, .accept_edits, .auto, .bypass_permissions, .dont_ask }) |mode| {
        const allowed = Context{ .mode = mode, .settings = &ms, .path_check_allocator = alloc };
        for (plain) |args| {
            errdefer std.debug.print("mode={s} args={s}\n", .{ @tagName(mode), args });
            try std.testing.expectEqual(Decision.allow, check(&allowed, "Bash", args));
            try std.testing.expectEqual(Decision.allow, check(&allowed, "Monitor", args));
        }
        try std.testing.expectEqual(Decision.ask, check(&allowed, "Bash", keychain_to_file));
    }
    for ([_]struct { mode: @import("mode.zig").Mode, keychain: Decision }{
        .{ .mode = .default, .keychain = .ask },
        .{ .mode = .auto, .keychain = .ask },
        .{ .mode = .bypass_permissions, .keychain = .allow },
        .{ .mode = .dont_ask, .keychain = .deny },
    }) |row| {
        const allowed = Context{ .mode = row.mode, .settings = &ms, .path_check_allocator = alloc };
        try std.testing.expectEqual(row.keychain, check(&allowed, "Bash", keychain));
    }
    const bare = Context{ .mode = .bypass_permissions, .path_check_allocator = alloc };
    for (plain) |args| try std.testing.expectEqual(Decision.allow, check(&bare, "Bash", args));
}

test "the credential classes decide by mode: reads ask unless full access, writes ask in every mode" {
    const attributes = "{\"command\":\"security find-generic-password -s example\"}";
    const reads = "{\"command\":\"security find-generic-password -s example -w\"}";
    const writes = "{\"command\":\"security find-generic-password -s example -w > pw.txt\"}";
    const Expect = struct { attributes: Decision, reads: Decision, writes: Decision };
    const table = [_]struct { mode: @import("mode.zig").Mode, expect: Expect }{
        .{ .mode = .default, .expect = .{ .attributes = .ask, .reads = .ask, .writes = .ask } },
        .{ .mode = .accept_edits, .expect = .{ .attributes = .ask, .reads = .ask, .writes = .ask } },
        .{ .mode = .auto, .expect = .{ .attributes = .ask, .reads = .ask, .writes = .ask } },
        .{ .mode = .bypass_permissions, .expect = .{ .attributes = .allow, .reads = .allow, .writes = .ask } },
        .{ .mode = .dont_ask, .expect = .{ .attributes = .deny, .reads = .deny, .writes = .ask } },
    };
    for (table) |row| {
        const ctx = Context{ .mode = row.mode, .path_check_allocator = std.testing.allocator };
        try std.testing.expectEqual(row.expect.attributes, check(&ctx, "Bash", attributes));
        try std.testing.expectEqual(row.expect.reads, check(&ctx, "Bash", reads));
        try std.testing.expectEqual(row.expect.writes, check(&ctx, "Bash", writes));
    }
}

test "a read that reaches a credential store through a variable or a substitution is a read" {
    const ctx = Context{ .mode = .bypass_permissions, .path_check_allocator = std.testing.allocator };
    try std.testing.expectEqual(Decision.allow, check(&ctx, "Bash", "{\"command\":\"make test\"}"));
    try std.testing.expectEqual(Decision.allow, check(&ctx, "Bash", "{\"command\":\"security $'\\\\x66ind-generic-password' -s X\"}"));
    const default_ctx = Context{ .mode = .default, .path_check_allocator = std.testing.allocator };
    try std.testing.expectEqual(Decision.ask, check(&default_ctx, "Bash", "{\"command\":\"security $'\\\\x66ind-generic-password' -s X\"}"));
}

test "classified Host effect replaces legacy unknown-name read fallback" {
    const default = Context{ .mode = .default };
    try std.testing.expectEqual(Decision.allow, check(&default, "PluginTool", "{}"));
    try std.testing.expectEqual(Decision.ask, checkClassified(&default, "PluginTool", "{}", .execute));
    try std.testing.expectEqual(Decision.allow, checkClassified(&default, "PluginTool", "{}", .read));

    const auto = Context{ .mode = .auto };
    try std.testing.expectEqual(Decision.allow, checkClassified(&auto, "PluginTool", "{}", .execute));
    try std.testing.expectEqual(Decision.allow, checkClassified(&auto, "PluginTool", "{}", .read));
}

pub const PathProtection = enum { unprotected, protected, dangling_link };

pub fn pathProtection(gpa: std.mem.Allocator, path: []const u8) PathProtection {
    const physical = rule_spec.physicalTarget(gpa, path) catch return .protected;
    switch (physical) {
        .resolved => |resolved| {
            defer gpa.free(resolved);
            if (settings_mod.isProtectedPath(path) or settings_mod.isProtectedPath(resolved)) return .protected;
            return .unprotected;
        },
        .unresolved => return .protected,
        .dangling_link => return .dangling_link,
    }
}

fn protectedTarget(ctx: *const Context, tool_name: []const u8, args: []const u8) PathProtection {
    if (!(std.mem.eql(u8, tool_name, "Write") or
        std.mem.eql(u8, tool_name, "Edit") or
        std.mem.eql(u8, tool_name, "NotebookEdit"))) return .unprotected;
    const raw = rule_spec.toolPathArg(tool_name, args);
    if (raw.len == 0) return .unprotected;
    var sfa = std.heap.stackFallback(1024, ctx.path_check_allocator orelse std.heap.page_allocator);
    const gpa = sfa.get();
    const unescaped = util_json_mod.unescapeString(raw, gpa) catch return .protected;
    defer gpa.free(unescaped);
    const target = (toolTarget(ctx, tool_name, args, gpa) catch return .protected) orelse
        return if (settings_mod.isProtectedPath(unescaped)) .protected else .unprotected;
    defer gpa.free(target);
    const protection = pathProtection(gpa, target);
    if (protection == .unprotected and settings_mod.isProtectedPath(unescaped)) return .protected;
    return protection;
}

pub fn isProtectedSessionTarget(gpa: std.mem.Allocator, sessions_root_abs: []const u8, path: []const u8) bool {
    if (sessions_root_abs.len == 0 or path.len == 0) return false;
    if (settings_mod.isProtectedSessionPath(sessions_root_abs, path)) return true;
    const root_phys = rule_spec.physicalTarget(gpa, sessions_root_abs) catch return true;
    defer if (root_phys == .resolved) gpa.free(root_phys.resolved);
    const root_resolved = switch (root_phys) {
        .resolved => |resolved| resolved,
        .unresolved => sessions_root_abs,
        .dangling_link => return true,
    };
    if (settings_mod.isProtectedSessionPath(root_resolved, path)) return true;
    const target_phys = rule_spec.physicalTarget(gpa, path) catch return true;
    return switch (target_phys) {
        .resolved => |resolved| blk: {
            defer gpa.free(resolved);
            break :blk settings_mod.isProtectedSessionPath(sessions_root_abs, resolved) or
                settings_mod.isProtectedSessionPath(root_resolved, resolved);
        },
        .dangling_link => true,
        .unresolved => false,
    };
}

pub const SessionRoots = struct {
    sessions: []const u8,
    state: []const u8,

    pub fn protects(self: SessionRoots, gpa: std.mem.Allocator, path: []const u8) bool {
        if (isProtectedSessionTarget(gpa, self.sessions, path)) return true;
        return !std.mem.eql(u8, self.sessions, self.state) and isProtectedSessionTarget(gpa, self.state, path);
    }
};

fn isProtectedSessionWrite(ctx: *const Context, tool_name: []const u8, args: []const u8) bool {
    const roots: SessionRoots = .{ .sessions = ctx.sessions_root_abs, .state = ctx.state_root_abs };
    if (roots.sessions.len == 0 and roots.state.len == 0) return false;
    if (!(std.mem.eql(u8, tool_name, "Write") or
        std.mem.eql(u8, tool_name, "Edit") or
        std.mem.eql(u8, tool_name, "NotebookEdit"))) return false;
    const raw = rule_spec.toolPathArg(tool_name, args);
    if (raw.len == 0) return false;
    var sfa = std.heap.stackFallback(1024, ctx.path_check_allocator orelse std.heap.page_allocator);
    const gpa = sfa.get();
    const unescaped = util_json_mod.unescapeString(raw, gpa) catch return true;
    defer gpa.free(unescaped);
    if (roots.protects(gpa, unescaped)) return true;
    const target = (toolTarget(ctx, tool_name, args, gpa) catch return true) orelse return false;
    defer gpa.free(target);
    return roots.protects(gpa, target);
}

test "bypass_permissions allows everything including dangerous" {
    const ctx = Context{ .mode = .bypass_permissions };
    try std.testing.expect(check(&ctx, "Bash", "rm -rf /") == .allow);
    try std.testing.expect(check(&ctx, "Write", "") == .allow);
}

test "legacy bypass alias still works" {
    const ctx = Context{ .mode = .bypass };
    try std.testing.expect(check(&ctx, "Write", "") == .allow);
}

test "memdir 写豁免:子树内任何模式 allow,外部按常规;deny 仍优先(通道 B)" {
    const a = std.testing.allocator;
    // 真建一个 memdir 子树(isAutoMemPath 走 realpath,需真实路径)。
    const memdir = @import("../core/memory/memdir.zig");
    const fsmod = @import("metacodes-base").util.fs;
    var home_buf: [256]u8 = undefined;
    const home = @import("metacodes-base").util.fs.testing.uniqueDir(&home_buf, "cc-zig-decision-memdir");
    defer fsmod.testing.rmrfBestEffort(home);
    try memdir.ensureDir(home, "/fake/repo");
    var mdbuf: [std.fs.max_path_bytes]u8 = undefined;
    const md = memdir.memdirPath(home, "/fake/repo", &mdbuf);

    // dont_ask(最严):写 memdir 内文件仍 allow(记忆与模式正交)。
    const ctx = Context{ .mode = .dont_ask, .memdir_abs = md, .memdir_allocator = a };
    var ibuf: [std.fs.max_path_bytes + 64]u8 = undefined;
    const inside_args = try std.fmt.bufPrint(&ibuf, "{{\"file_path\":\"{s}/topic.md\",\"content\":\"x\"}}", .{md});
    try std.testing.expect(check(&ctx, "Write", inside_args) == .allow);
    try std.testing.expect(check(&ctx, "Edit", inside_args) == .allow);

    // memdir 外的文件:dont_ask 照常 deny(豁免严格限子树)。
    try std.testing.expect(check(&ctx, "Write", "{\"file_path\":\"/etc/passwd\",\"content\":\"x\"}") == .deny);

    // 未配置 memdir_abs → 连 memdir 路径也不豁免(走常规 dont_ask deny)。
    const ctx_off = Context{ .mode = .dont_ask };
    try std.testing.expect(check(&ctx_off, "Write", inside_args) == .deny);
}

fn memdirWriteArgs(a: std.mem.Allocator, parts: []const []const u8) ![]u8 {
    const target = try std.fs.path.join(a, parts);
    defer a.free(target);
    return std.json.Stringify.valueAlloc(a, .{ .file_path = target, .content = "x" }, .{});
}

test "the memory directory exemption keeps the root it had when it was set, not a link swapped in later" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;
    const memdir = @import("../core/memory/memdir.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "mem");
    try tmp.dir.createDirPath(io, "outside");
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    const md = try std.fs.path.join(a, &.{ root, "mem" });
    defer a.free(md);
    const outside = try std.fs.path.join(a, &.{ root, "outside" });
    defer a.free(outside);
    memdir.pinRoot(md);
    const ctx = Context{ .mode = .dont_ask, .memdir_abs = md, .memdir_allocator = a, .path_check_allocator = a };
    const args = try memdirWriteArgs(a, &.{ md, "note.md" });
    defer a.free(args);
    try std.testing.expectEqual(Decision.allow, check(&ctx, "Write", args));
    try tmp.dir.deleteTree(io, "mem");
    try tmp.dir.symLink(io, outside, "mem", .{ .is_directory = true });
    try std.testing.expectEqual(Decision.deny, check(&ctx, "Write", args));
}

test "the memory directory exemption reads a write's bound target" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const memdir = @import("../core/memory/memdir.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "mem");
    try tmp.dir.createDirPath(io, "outside");
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    const md = try std.fs.path.join(a, &.{ root, "mem" });
    defer a.free(md);
    const lexical = try std.fs.path.join(a, &.{ md, "note.md" });
    defer a.free(lexical);
    const elsewhere = try std.fs.path.join(a, &.{ root, "outside", "note.md" });
    defer a.free(elsewhere);
    memdir.pinRoot(md);
    const ctx = Context{ .mode = .dont_ask, .memdir_abs = md, .memdir_allocator = a, .path_check_allocator = a };
    const args = try memdirWriteArgs(a, &.{lexical});
    defer a.free(args);
    try std.testing.expectEqual(Decision.allow, check(&ctx, "Write", args));
    const bound = [_]rule_spec.BoundPath{.{ .path = lexical, .follow_final_link = true, .physical = elsewhere }};
    rule_spec.bound_paths = &bound;
    defer rule_spec.bound_paths = &.{};
    try std.testing.expectEqual(Decision.deny, check(&ctx, "Write", args));
}

test "a link or junction inside the memory directory does not carry the exemption outside it" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const memdir = @import("../core/memory/memdir.zig");
    const test_support = @import("platform").test_support;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "mem");
    try tmp.dir.createDirPath(io, "outside");
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    const md = try std.fs.path.join(a, &.{ root, "mem" });
    defer a.free(md);
    const outside = try std.fs.path.join(a, &.{ root, "outside" });
    defer a.free(outside);
    const link = try std.fs.path.join(a, &.{ md, "out" });
    defer a.free(link);
    if (@import("builtin").os.tag == .windows) {
        try test_support.junction(a, link, outside);
    } else {
        try test_support.symlinkOrSkip(tmp.dir, io, outside, "mem/out", .{ .is_directory = true });
    }
    defer if (@import("builtin").os.tag == .windows) {
        if (a.dupeZ(u8, link)) |z| {
            defer a.free(z);
            _ = @import("platform").fs.rmdir(z.ptr);
        } else |_| {}
    };
    memdir.pinRoot(md);
    const ctx = Context{ .mode = .dont_ask, .memdir_abs = md, .memdir_allocator = a, .path_check_allocator = a };
    const args = try memdirWriteArgs(a, &.{ link, "note.md" });
    defer a.free(args);
    try std.testing.expectEqual(Decision.deny, check(&ctx, "Write", args));
}

test "a memory directory set up by ensure keeps the root it was created at" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;
    const memdir = @import("../core/memory/memdir.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "state");
    try tmp.dir.createDirPath(io, "outside");
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    const state = try std.fs.path.join(a, &.{ root, "state" });
    defer a.free(state);
    const outside = try std.fs.path.join(a, &.{ root, "outside" });
    defer a.free(outside);
    const md = memdir.ensure(a, state, "/fake/repo") orelse return error.TestUnexpectedResult;
    defer a.free(md);

    const parent_rel = std.fs.path.dirname(md).?[root.len + 1 ..];
    const leaf = std.fs.path.basename(md);
    const parent_dir = try tmp.dir.openDir(io, parent_rel, .{});
    defer parent_dir.close(io);
    try parent_dir.deleteTree(io, leaf);
    try parent_dir.symLink(io, outside, leaf, .{ .is_directory = true });

    const ctx = Context{ .mode = .dont_ask, .memdir_abs = md, .memdir_allocator = a, .path_check_allocator = a };
    const args = try memdirWriteArgs(a, &.{ md, "note.md" });
    defer a.free(args);
    try std.testing.expectEqual(Decision.deny, check(&ctx, "Write", args));
}

test "a memory directory reached through a linked state root keeps its exemption" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const memdir = @import("../core/memory/memdir.zig");
    const test_support = @import("platform").test_support;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "real_state");
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    const real_state = try std.fs.path.join(a, &.{ root, "real_state" });
    defer a.free(real_state);
    const linked_state = try std.fs.path.join(a, &.{ root, "linked_state" });
    defer a.free(linked_state);
    if (@import("builtin").os.tag == .windows) {
        try test_support.junction(a, linked_state, real_state);
    } else {
        try test_support.symlinkOrSkip(tmp.dir, io, real_state, "linked_state", .{ .is_directory = true });
    }
    defer if (@import("builtin").os.tag == .windows) {
        if (a.dupeZ(u8, linked_state)) |z| {
            defer a.free(z);
            _ = @import("platform").fs.rmdir(z.ptr);
        } else |_| {}
    };
    const md = memdir.ensure(a, linked_state, "/fake/repo") orelse return error.TestUnexpectedResult;
    defer a.free(md);
    memdir.pinRoot(md);
    const ctx = Context{ .mode = .dont_ask, .memdir_abs = md, .memdir_allocator = a, .path_check_allocator = a };
    const through_link = try memdirWriteArgs(a, &.{ md, "note.md" });
    defer a.free(through_link);
    try std.testing.expectEqual(Decision.allow, check(&ctx, "Write", through_link));
}

test "auto mode: reads, writes and bash run without asking" {
    const ctx = Context{ .mode = .auto };
    try std.testing.expect(check(&ctx, "Read", "") == .allow);
    try std.testing.expect(check(&ctx, "Write", "{\"file_path\":\"/proj/a.txt\",\"content\":\"x\"}") == .allow);
    try std.testing.expect(check(&ctx, "Edit", "{\"file_path\":\"/proj/a.txt\",\"old_string\":\"a\",\"new_string\":\"b\"}") == .allow);
    try std.testing.expect(check(&ctx, "Bash", "{\"command\":\"npm install\"}") == .allow);
}

fn testSettings(alloc: std.mem.Allocator, src: []const u8) !settings_mod.MergedSettings {
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, src, .{});
    defer parsed.deinit();
    const layers = try alloc.alloc(settings_mod.Layer, 1);
    errdefer alloc.free(layers);
    layers[0] = try settings_mod.parseLayer(alloc, .user, parsed.value);
    return .{ .layers = layers, .allocator = alloc };
}

test "auto mode keeps settings deny and ask, protected paths and the credential guard" {
    const alloc = std.testing.allocator;
    var ms = try testSettings(alloc, "{\"permissions\":{\"deny\":[\"Bash(git push)\"],\"ask\":[\"Bash(npm publish)\"]}}");
    defer ms.deinit();
    const ctx = Context{ .mode = .auto, .settings = &ms, .path_check_allocator = alloc };
    try std.testing.expectEqual(Decision.deny, check(&ctx, "Bash", "{\"command\":\"git push\"}"));
    try std.testing.expectEqual(Decision.ask, check(&ctx, "Bash", "{\"command\":\"npm publish\"}"));
    try std.testing.expectEqual(Decision.ask, check(&ctx, "Write", "{\"file_path\":\"/proj/.env\",\"content\":\"x\"}"));
    try std.testing.expectEqual(Decision.ask, check(&ctx, "Bash", "{\"command\":\"security find-generic-password -s example -w\"}"));
    try std.testing.expectEqual(Decision.allow, check(&ctx, "Bash", "{\"command\":\"make test\"}"));
}

test "bypassPermissions keeps settings deny and ask, protected paths and the credential-to-file guard" {
    const alloc = std.testing.allocator;
    var ms = try testSettings(alloc, "{\"permissions\":{\"deny\":[\"Bash(git push)\"],\"ask\":[\"Bash(npm publish)\"]}}");
    defer ms.deinit();
    const ctx = Context{ .mode = .bypass_permissions, .settings = &ms, .path_check_allocator = alloc };
    try std.testing.expectEqual(Decision.deny, check(&ctx, "Bash", "{\"command\":\"git push\"}"));
    var write_off = try testSettings(alloc, "{\"permissions\":{\"deny\":[\"Write\"]}}");
    defer write_off.deinit();
    const write_denied = Context{ .mode = .bypass_permissions, .settings = &write_off, .path_check_allocator = alloc };
    try std.testing.expectEqual(Decision.deny, check(&write_denied, "Write", "{\"file_path\":\"/proj/secrets/k.txt\",\"content\":\"x\"}"));
    try std.testing.expectEqual(Decision.ask, check(&ctx, "Bash", "{\"command\":\"npm publish\"}"));
    try std.testing.expectEqual(Decision.ask, check(&ctx, "Write", "{\"file_path\":\"/proj/.env\",\"content\":\"x\"}"));
    try std.testing.expectEqual(Decision.allow, check(&ctx, "Bash", "{\"command\":\"security find-generic-password -s example -w\"}"));
    try std.testing.expectEqual(Decision.ask, check(&ctx, "Bash", "{\"command\":\"security find-generic-password -s example -w > pw.txt\"}"));
    try std.testing.expectEqual(Decision.allow, check(&ctx, "Bash", "{\"command\":\"make test\"}"));
}

test "a Bash command with a line continuation is not auto-allowed as read-only" {
    const ctx = Context{ .mode = .default, .path_check_allocator = std.testing.allocator };
    try std.testing.expectEqual(Decision.allow, check(&ctx, "Bash", "{\"command\":\"rg -n x src\"}"));
    try std.testing.expectEqual(Decision.ask, check(&ctx, "Bash", "{\"command\":\"rg -n x \\\\\\n src\"}"));
    try std.testing.expectEqual(Decision.ask, check(&ctx, "Bash", "{\"command\":\"echo \\\"$\\\\\\n(id)\\\"\"}"));
}

test "default mode: read allow, write/exec ask" {
    const ctx = Context{ .mode = .default };
    try std.testing.expect(check(&ctx, "Read", "") == .allow);
    try std.testing.expect(check(&ctx, "Write", "") == .ask);
    try std.testing.expect(check(&ctx, "Bash", "") == .ask);
}

test "prompt alias still maps to default mode" {
    const ctx = Context{ .mode = .prompt };
    try std.testing.expect(check(&ctx, "Read", "") == .allow);
    try std.testing.expect(check(&ctx, "Write", "") == .ask);
}

test "accept_edits: read + Write/Edit allow, Bash ask" {
    const ctx = Context{ .mode = .accept_edits };
    try std.testing.expect(check(&ctx, "Read", "") == .allow);
    try std.testing.expect(check(&ctx, "Write", "") == .allow);
    try std.testing.expect(check(&ctx, "Edit", "") == .allow);
    try std.testing.expect(check(&ctx, "NotebookEdit", "") == .allow);
    try std.testing.expect(check(&ctx, "Bash", "ls") == .ask);
}

test "dont_ask: nothing matched in rules → deny" {
    const ctx = Context{ .mode = .dont_ask };
    try std.testing.expect(check(&ctx, "Read", "") == .deny);
    try std.testing.expect(check(&ctx, "Write", "") == .deny);
    try std.testing.expect(check(&ctx, "Bash", "ls") == .deny);
}

test "settings deny takes precedence over mode bypass" {
    const alloc = std.testing.allocator;
    // Build a one-layer settings with Bash(git push) deny
    const src = "{\"permissions\":{\"deny\":[\"Bash(git push)\"]}}";
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, src, .{});
    defer parsed.deinit();
    const L = try settings_mod.parseLayer(alloc, .user, parsed.value);
    const layers = try alloc.alloc(settings_mod.Layer, 1);
    layers[0] = L;
    var ms = settings_mod.MergedSettings{ .layers = layers, .allocator = alloc };
    defer ms.deinit();

    const ctx = Context{ .mode = .bypass_permissions, .settings = &ms };
    try std.testing.expect(check(&ctx, "Bash", "{\"command\":\"git push\"}") == .deny);
    // 其它 Bash 在 bypass 下仍然 allow
    try std.testing.expect(check(&ctx, "Bash", "{\"command\":\"ls\"}") == .allow);
}

test "settings allow grants Bash in default mode" {
    const alloc = std.testing.allocator;
    const src = "{\"permissions\":{\"allow\":[\"Bash(git *)\"]}}";
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, src, .{});
    defer parsed.deinit();
    const L = try settings_mod.parseLayer(alloc, .user, parsed.value);
    const layers = try alloc.alloc(settings_mod.Layer, 1);
    layers[0] = L;
    var ms = settings_mod.MergedSettings{ .layers = layers, .allocator = alloc };
    defer ms.deinit();

    const ctx = Context{ .mode = .default, .settings = &ms };
    // git status:settings allow → allow(不询问)
    try std.testing.expect(check(&ctx, "Bash", "{\"command\":\"git status\"}") == .allow);
    // npm test:未命中 settings、非 readonly → 落到 mode → ask
    try std.testing.expect(check(&ctx, "Bash", "{\"command\":\"npm test\"}") == .ask);
}

test "imported rules and Session memory use the complete deny-first matrix" {
    var imported_allow = try settings_mod.buildRuleSet(
        std.testing.allocator,
        .{ .allow = &.{"Bash"} },
        .{},
    );
    defer imported_allow.deinit();
    var imported_ask = try settings_mod.buildRuleSet(
        std.testing.allocator,
        .{ .ask = &.{"Bash"} },
        .{},
    );
    defer imported_ask.deinit();
    var imported_deny = try settings_mod.buildRuleSet(
        std.testing.allocator,
        .{ .deny = &.{"Bash"} },
        .{},
    );
    defer imported_deny.deinit();
    var allow_memory = SessionRules{};
    allow_memory.rememberAllow("Bash");
    var deny_memory = SessionRules{};
    deny_memory.rememberDeny("Bash");
    const args = "{\"command\":\"echo ok\"}";

    try std.testing.expectEqual(Decision.allow, check(&.{
        .mode = .default,
        .settings = &imported_allow,
        .session_rules = &allow_memory,
    }, "Bash", args));
    try std.testing.expectEqual(Decision.deny, check(&.{
        .mode = .default,
        .settings = &imported_deny,
        .session_rules = &allow_memory,
    }, "Bash", args));
    try std.testing.expectEqual(Decision.deny, check(&.{
        .mode = .default,
        .settings = &imported_allow,
        .session_rules = &deny_memory,
    }, "Bash", args));
    try std.testing.expectEqual(Decision.deny, check(&.{
        .mode = .default,
        .settings = &imported_deny,
        .session_rules = &deny_memory,
    }, "Bash", args));

    try std.testing.expectEqual(Decision.allow, check(&.{
        .mode = .default,
        .settings = &imported_ask,
        .session_rules = &allow_memory,
    }, "Bash", args));
    try std.testing.expectEqual(Decision.deny, check(&.{
        .mode = .default,
        .settings = &imported_ask,
        .session_rules = &deny_memory,
    }, "Bash", args));
    try std.testing.expectEqual(Decision.ask, check(&.{
        .mode = .default,
        .settings = &imported_ask,
    }, "Bash", args));
}

test "protected paths override imported and Session allow" {
    var imported_allow = try settings_mod.buildRuleSet(
        std.testing.allocator,
        .{ .allow = &.{"Write"} },
        .{},
    );
    defer imported_allow.deinit();
    var allow_memory = SessionRules{};
    allow_memory.rememberAllow("Write");
    const ctx = Context{
        .mode = .bypass_permissions,
        .settings = &imported_allow,
        .session_rules = &allow_memory,
        .path_check_allocator = std.testing.allocator,
    };
    try std.testing.expectEqual(
        Decision.ask,
        check(&ctx, "Write", "{\"file_path\":\"/project/.env\"}"),
    );
}

test "consumer override observes complete provenance without weakening Core ceilings" {
    const Probe = struct {
        seen: ?ImportedDecision = null,
        replacement: ?Decision = .allow,

        fn decide(
            raw: *anyopaque,
            _: []const u8,
            _: []const u8,
            imported: ImportedDecision,
        ) ?Decision {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.seen = imported;
            return self.replacement;
        }

        fn seam(self: *@This()) DecisionOverride {
            return .{ .ctx = self, .decideFn = decide };
        }
    };

    var probe = Probe{};
    var imported_deny = try settings_mod.buildRuleSet(
        std.testing.allocator,
        .{ .deny = &.{"Bash"} },
        .{},
    );
    defer imported_deny.deinit();
    try std.testing.expectEqual(Decision.deny, check(&.{
        .mode = .bypass_permissions,
        .settings = &imported_deny,
        .decision_override = probe.seam(),
    }, "Bash", "{\"command\":\"echo ok\"}"));
    try std.testing.expectEqual(ImportedDecision.deny, probe.seen.?);
    try std.testing.expectEqual(ImportedSource.settings, probe.seen.?.source());

    probe.seen = null;
    var deny_memory = SessionRules{};
    deny_memory.rememberDeny("Bash");
    try std.testing.expectEqual(Decision.deny, check(&.{
        .mode = .bypass_permissions,
        .session_rules = &deny_memory,
        .decision_override = probe.seam(),
    }, "Bash", "{\"command\":\"echo ok\"}"));
    try std.testing.expectEqual(ImportedDecision.session_deny, probe.seen.?);
    try std.testing.expectEqual(ImportedSource.session_memory, probe.seen.?.source());

    probe.seen = null;
    try std.testing.expectEqual(Decision.ask, check(&.{
        .mode = .bypass_permissions,
        .decision_override = probe.seam(),
        .path_check_allocator = std.testing.allocator,
    }, "Write", "{\"file_path\":\"/project/.env\"}"));
    try std.testing.expectEqual(ImportedDecision.core_safety_ask, probe.seen.?);
    try std.testing.expectEqual(ImportedSource.core_safety, probe.seen.?.source());

    const PolicyFrame = @import("../skills/runtime/policy_frame.zig").PolicyFrame;
    const tools = [_][]const u8{ "Read", "Bash" };
    const root = try PolicyFrame.createRoot(
        std.testing.allocator,
        &tools,
        .unrestricted,
        .default,
        .{ .alloc = std.testing.allocator },
    );
    defer root.release();
    const child = try PolicyFrame.derive(root, &.{"Read"}, &.{});
    defer child.release();
    const active = @import("../skills/active.zig").ActiveSkillState.borrowFromPolicyFrame(
        "read-only",
        child,
    );
    probe.seen = null;
    try std.testing.expectEqual(Decision.deny, check(&.{
        .mode = .bypass_permissions,
        .active_skill = &active,
        .decision_override = probe.seam(),
    }, "Bash", "{\"command\":\"echo ok\"}"));
    try std.testing.expectEqual(ImportedDecision.active_skill_deny, probe.seen.?);
    try std.testing.expectEqual(ImportedSource.active_skill, probe.seen.?.source());
}

test "consumer override receives the call id the context carries, and only through decideCallFn" {
    const Probe = struct {
        plain: usize = 0,
        seen_id: ?[]const u8 = null,

        fn decide(raw: *anyopaque, _: []const u8, _: []const u8, _: ImportedDecision) ?Decision {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.plain += 1;
            return .ask;
        }

        fn decideCall(raw: *anyopaque, tool_call_id: []const u8, _: []const u8, _: []const u8, _: ImportedDecision) ?Decision {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.seen_id = tool_call_id;
            return .ask;
        }
    };
    var probe = Probe{};
    const with_call = DecisionOverride{ .ctx = &probe, .decideFn = Probe.decide, .decideCallFn = Probe.decideCall };
    try std.testing.expectEqual(Decision.ask, check(&.{
        .mode = .default,
        .decision_override = with_call,
        .tool_call_id = "toolu_1_1",
    }, "Read", "{\"file_path\":\"a.txt\"}"));
    try std.testing.expectEqualStrings("toolu_1_1", probe.seen_id.?);
    try std.testing.expectEqual(@as(usize, 0), probe.plain);

    probe = .{};
    try std.testing.expectEqual(Decision.ask, check(&.{
        .mode = .default,
        .decision_override = with_call,
    }, "Read", "{\"file_path\":\"a.txt\"}"));
    try std.testing.expect(probe.seen_id == null);
    try std.testing.expectEqual(@as(usize, 1), probe.plain);

    probe = .{};
    try std.testing.expectEqual(Decision.ask, check(&.{
        .mode = .default,
        .decision_override = .{ .ctx = &probe, .decideFn = Probe.decide },
        .tool_call_id = "toolu_1_1",
    }, "Read", "{\"file_path\":\"a.txt\"}"));
    try std.testing.expect(probe.seen_id == null);
    try std.testing.expectEqual(@as(usize, 1), probe.plain);

    probe = .{};
    var deny_memory = SessionRules{};
    deny_memory.rememberDeny("Read");
    try std.testing.expectEqual(Decision.deny, check(&.{
        .mode = .default,
        .session_rules = &deny_memory,
        .decision_override = with_call,
        .tool_call_id = "toolu_2_0",
    }, "Read", "{\"file_path\":\"a.txt\"}"));
    try std.testing.expectEqualStrings("toolu_2_0", probe.seen_id.?);
}

test "null consumer override leaves the shared decision chain inert" {
    var imported_ask = try settings_mod.buildRuleSet(
        std.testing.allocator,
        .{ .ask = &.{"Bash"} },
        .{},
    );
    defer imported_ask.deinit();
    const baseline = Context{ .mode = .bypass_permissions, .settings = &imported_ask };
    const explicit_null = Context{
        .mode = .bypass_permissions,
        .settings = &imported_ask,
        .decision_override = null,
    };
    const args = "{\"command\":\"echo ok\"}";
    try std.testing.expectEqual(check(&baseline, "Bash", args), check(&explicit_null, "Bash", args));
    try std.testing.expectEqual(Decision.ask, check(&explicit_null, "Bash", args));
}

test "B1 绕过修复(第4镜像点·规则匹配器): allow 规则 Write(/**) 圈 /proj 不放行 .. 逃逸" {
    const alloc = std.testing.allocator;
    // 用户最常见配置:放行整个项目源码树。
    const src = "{\"permissions\":{\"allow\":[\"Write(/**)\"]}}";
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, src, .{});
    defer parsed.deinit();
    const L = try settings_mod.parseLayer(alloc, .user, parsed.value);
    const layers = try alloc.alloc(settings_mod.Layer, 1);
    layers[0] = L;
    var ms = settings_mod.MergedSettings{ .layers = layers, .allocator = alloc };
    defer ms.deinit();

    // match_ctx.alloc 必须填(否则规则匹配退回原始字节,不折叠 ..)
    const ctx = Context{
        .mode = .default,
        .settings = &ms,
        .match_ctx = .{ .cwd = "/proj", .project_root = "/proj", .alloc = alloc },
        .path_check_allocator = alloc,
    };
    // sanity:圈内正常文件 allow(规则真生效)
    try std.testing.expect(check(&ctx, "Write", "{\"file_path\":\"/proj/src/a.zig\"}") == .allow);
    // 明文 .. 逃逸:折叠成 /etc/passwd 不在 /proj → 规则不命中 → 落 mode default → ask(修复前 allow)
    try std.testing.expect(check(&ctx, "Write", "{\"file_path\":\"/proj/../../etc/passwd\"}") == .ask);
    // 转义 .. 逃逸:unescape+折叠 同样 ask
    try std.testing.expect(check(&ctx, "Write", "{\"file_path\":\"/proj/\\u002e\\u002e/\\u002e\\u002e/etc/passwd\"}") == .ask);
}

test "B1 绕过修复(第4镜像点·deny 不被 .. 降级): deny Edit(/secrets/**) 折叠后仍 deny" {
    const alloc = std.testing.allocator;
    // project 锚 deny:禁编辑项目内 secrets/ 子树。
    const src = "{\"permissions\":{\"deny\":[\"Edit(/secrets/**)\"]}}";
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, src, .{});
    defer parsed.deinit();
    const L = try settings_mod.parseLayer(alloc, .user, parsed.value);
    const layers = try alloc.alloc(settings_mod.Layer, 1);
    layers[0] = L;
    var ms = settings_mod.MergedSettings{ .layers = layers, .allocator = alloc };
    defer ms.deinit();

    const ctx = Context{
        .mode = .bypass_permissions, // 即便 bypass,deny 仍优先
        .settings = &ms,
        .match_ctx = .{ .cwd = "/proj", .project_root = "/proj", .alloc = alloc },
        .path_check_allocator = alloc,
    };
    // 直接编辑 /proj/secrets/key → deny(sanity)
    try std.testing.expect(check(&ctx, "Edit", "{\"file_path\":\"/proj/secrets/key\"}") == .deny);
    // 经 /proj/src/../secrets 折回 secrets 子树 → 折叠后仍命中 → deny 不被 `..` 降级
    try std.testing.expect(check(&ctx, "Edit", "{\"file_path\":\"/proj/src/../secrets/key\"}") == .deny);
}

test "protected path forces ask even with allow rule" {
    const alloc = std.testing.allocator;
    // 用户允许 Write 整个 cwd,但 .env 仍要 ask
    const src = "{\"permissions\":{\"allow\":[\"Write(./**)\"]}}";
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, src, .{});
    defer parsed.deinit();
    const L = try settings_mod.parseLayer(alloc, .user, parsed.value);
    const layers = try alloc.alloc(settings_mod.Layer, 1);
    layers[0] = L;
    var ms = settings_mod.MergedSettings{ .layers = layers, .allocator = alloc };
    defer ms.deinit();

    var match_ctx = rule_spec.MatchContext{ .cwd = "/proj" };
    const ctx = Context{ .mode = .default, .settings = &ms, .match_ctx = match_ctx };
    _ = &match_ctx;

    // 普通文件:allow
    try std.testing.expect(check(&ctx, "Write", "{\"file_path\":\"/proj/src/foo.zig\"}") == .allow);
    // .env: protected path 覆盖 → ask
    try std.testing.expect(check(&ctx, "Write", "{\"file_path\":\"/proj/.env\"}") == .ask);
    // .git/config: protected → ask
    try std.testing.expect(check(&ctx, "Edit", "{\"file_path\":\"/proj/.git/config\"}") == .ask);
}

test "bash readonly auto-allow in default mode" {
    const ctx = Context{ .mode = .default };
    // cmd 下没有只读判定 → 按模式兜底(ask);PowerShell 只认它自己的只读命令。
    const readonly: Decision = if (bash_readonly.hostDialect() == .posix_sh) .allow else .ask;
    const readonly_unless_cmd: Decision = if (bash_readonly.hostDialect() != .cmd) .allow else .ask;
    // ls / cat / git status → allow(免询问)
    try std.testing.expectEqual(readonly, check(&ctx, "Bash", "{\"command\":\"ls -la\"}"));
    try std.testing.expectEqual(readonly_unless_cmd, check(&ctx, "Bash", "{\"command\":\"git status\"}"));
    try std.testing.expectEqual(readonly, check(&ctx, "Bash", "{\"command\":\"timeout 5 cat foo\"}"));
    try std.testing.expectEqual(readonly, check(&ctx, "Bash", "{\"command\":\"rg foo src | head\"}"));
    // 写类命令仍 ask
    try std.testing.expect(check(&ctx, "Bash", "{\"command\":\"rm foo\"}") == .ask);
    try std.testing.expect(check(&ctx, "Bash", "{\"command\":\"git push\"}") == .ask);
    // 只读首词 + 写尾段 / 重定向 / 写选项 / JSON 转义换行:不再免询问
    try std.testing.expect(check(&ctx, "Bash", "{\"command\":\"cd / && rm -rf *\"}") == .ask);
    try std.testing.expect(check(&ctx, "Bash", "{\"command\":\"echo x > ~/.bashrc\"}") == .ask);
    try std.testing.expect(check(&ctx, "Bash", "{\"command\":\"sed -i 's/a/b/' file\"}") == .ask);
    try std.testing.expect(check(&ctx, "Bash", "{\"command\":\"find . -delete\"}") == .ask);
    try std.testing.expect(check(&ctx, "Bash", "{\"command\":\"cat f\\nrm -rf x\"}") == .ask);
}

test "bash auto-allow judges the unescaped command (heap scratch as in production)" {
    const ctx = Context{ .mode = .default, .path_check_allocator = std.testing.allocator };
    const readonly: Decision = if (bash_readonly.hostDialect() == .posix_sh) .allow else .ask;
    try std.testing.expectEqual(readonly, check(&ctx, "Bash", "{\"command\":\"grep -n \\\"x y\\\" f\"}"));
    try std.testing.expectEqual(Decision.ask, check(&ctx, "Bash", "{\"command\":\"ls \\u003e out\"}"));
    try std.testing.expectEqual(Decision.ask, check(&ctx, "Bash", "{\"command\":\"ls \\u0026\\u0026 rm x\"}"));
}

test "bash readonly NOT auto-allowed in dont_ask" {
    // dont_ask:readonly 也不放行(只放 explicit allow)
    const ctx_da = Context{ .mode = .dont_ask };
    try std.testing.expect(check(&ctx_da, "Bash", "{\"command\":\"ls\"}") == .deny);
}

test "autoAllowBashIfSandboxed allows only a call the sandbox will really wrap" {
    const sb = sandbox_config.SandboxSettings{
        .enabled = true,
        .auto_allow_bash_if_sandboxed = true,
        .excluded_commands = &.{"docker"},
    };
    const ctx = Context{ .mode = .default, .sandbox = &sb };
    // 沙箱内:即便是写命令也 allow(物理边界已限制)——前提是本机真有沙箱(macOS
    // sandbox-exec / Linux bubblewrap)。没有后端时设置开着也裸跑 → 不得按沙箱放行。
    const confined: Decision = if (sandbox_exec.hostSupported()) .allow else .ask;
    try std.testing.expectEqual(confined, check(&ctx, "Bash", "{\"command\":\"npm install\"}"));
    // excludedCommands 在沙箱外跑 → ask
    try std.testing.expectEqual(Decision.ask, check(&ctx, "Bash", "{\"command\":\"docker run --rm x\"}"));
    // 逃生口被采纳 → 沙箱外跑 → ask
    try std.testing.expectEqual(Decision.ask, check(&ctx, "Bash", "{\"command\":\"npm install\",\"dangerouslyDisableSandbox\":true}"));
    // allowUnsandboxedCommands=false:逃生口不被采纳,命令仍进沙箱
    var strict = sb;
    strict.allow_unsandboxed_commands = false;
    try std.testing.expectEqual(confined, check(&.{ .mode = .default, .sandbox = &strict }, "Bash", "{\"command\":\"npm install\",\"dangerouslyDisableSandbox\":true}"));
    // 没开 autoAllow / 沙箱关闭 → ask
    var no_auto = sb;
    no_auto.auto_allow_bash_if_sandboxed = false;
    try std.testing.expectEqual(Decision.ask, check(&.{ .mode = .default, .sandbox = &no_auto }, "Bash", "{\"command\":\"npm install\"}"));
    var disabled = sb;
    disabled.enabled = false;
    try std.testing.expectEqual(Decision.ask, check(&.{ .mode = .default, .sandbox = &disabled }, "Bash", "{\"command\":\"npm install\"}"));
}

test "accept_edits: 工作目录集 scope 门(cwd 内 allow / add-dir 内 allow / 集外 ask / .. 逃逸 ask)" {
    const extra = [_][]const u8{"/extra/lib"};
    const ctx = Context{
        .mode = .accept_edits,
        .match_ctx = .{ .cwd = "/proj", .additional_dirs = &extra },
    };
    // cwd 子树内 → 自动放行
    try std.testing.expect(check(&ctx, "Write", "{\"file_path\":\"/proj/src/a.zig\"}") == .allow);
    try std.testing.expect(check(&ctx, "Edit", "{\"file_path\":\"/proj/b.txt\"}") == .allow);
    // additional dir 内 → 自动放行(/add-dir 的真实语义)
    try std.testing.expect(check(&ctx, "Write", "{\"file_path\":\"/extra/lib/c.md\"}") == .allow);
    // 集外 → ask(不再无条件放行)
    try std.testing.expect(check(&ctx, "Write", "{\"file_path\":\"/etc/hosts.new\"}") == .ask);
    try std.testing.expect(check(&ctx, "Edit", "{\"file_path\":\"/other/proj/x\"}") == .ask);
    // `..` 词法逃逸 → ask
    try std.testing.expect(check(&ctx, "Write", "{\"file_path\":\"/proj/../etc/x\"}") == .ask);
    // NotebookEdit 走 notebook_path,同样受 scope 门
    try std.testing.expect(check(&ctx, "NotebookEdit", "{\"notebook_path\":\"/proj/n.ipynb\"}") == .allow);
    try std.testing.expect(check(&ctx, "NotebookEdit", "{\"notebook_path\":\"/tmp2/n.ipynb\"}") == .ask);
    // read 类不受影响
    try std.testing.expect(check(&ctx, "Read", "{\"file_path\":\"/etc/hosts\"}") == .allow);
}

test "B1 绕过修复: accept_edits 下 JSON 转义的 .. 逃逸被 unescape 后拦成 ask" {
    const a = std.testing.allocator;
    const extra = [_][]const u8{"/extra/lib"};
    const ctx = Context{
        .mode = .accept_edits,
        .match_ctx = .{ .cwd = "/proj", .additional_dirs = &extra },
        .path_check_allocator = a,
    };
    // `..` = ".." 的 JSON 转义;`/` = "/"。unescape 前 startsWith /proj/ 骗过 scope;
    // unescape 后折叠成 /etc/cron.d/pwn 逃出工作目录集 → 必须 ask。
    try std.testing.expect(check(&ctx, "Write", "{\"file_path\":\"/proj/\\u002e\\u002e/\\u002e\\u002e/etc/cron.d/pwn\",\"content\":\"x\"}") == .ask);
    // 明文 .. 同样拦(normalizeLexical 兜底)。
    try std.testing.expect(check(&ctx, "Write", "{\"file_path\":\"/proj/../../etc/x\",\"content\":\"x\"}") == .ask);
    // 转义但仍在集内 → allow(unescape 不误伤合法路径)。
    try std.testing.expect(check(&ctx, "Write", "{\"file_path\":\"/proj/\\u0073rc/a.zig\",\"content\":\"x\"}") == .allow);
}

test "B1 绕过修复: protected path 的转义绕过被拦(跨模式,default 模式验证)" {
    const a = std.testing.allocator;
    // `.ssh` 明文能被 protected 段匹配拦;但 `.ssh` 之类转义原文过去骗过匹配。
    // 修复后 default 模式写 ~/.ssh/id_rsa(转义写法)仍判 protected → ask(而非 allow)。
    const ctx = Context{ .mode = .default, .path_check_allocator = a };
    // 明文基线:protected → ask
    try std.testing.expect(check(&ctx, "Write", "{\"file_path\":\"/home/u/.ssh/id_rsa\"}") == .ask);
    // 转义 `.ssh`(`.ssh`):unescape 后 = .ssh → 仍判 protected → ask(未修前会漏判)
    try std.testing.expect(check(&ctx, "Write", "{\"file_path\":\"/home/u/\\u002essh/id_rsa\"}") == .ask);
}

test "accept_edits: 无 cwd 信息或无路径参数保持旧 allow(最小上下文兼容)" {
    // 无 cwd(单测/库消费者):行为与收窄前一致
    const ctx_nocwd = Context{ .mode = .accept_edits };
    try std.testing.expect(check(&ctx_nocwd, "Write", "{\"file_path\":\"/anywhere/x\"}") == .allow);
    try std.testing.expect(check(&ctx_nocwd, "Write", "") == .allow);
    // 有 cwd 但无路径参数(malformed,execute 层会报 MissingRequiredField)→ allow 不打扰用户
    const ctx = Context{ .mode = .accept_edits, .match_ctx = .{ .cwd = "/proj" } };
    try std.testing.expect(check(&ctx, "Write", "{\"content\":\"x\"}") == .allow);
}

test "effectiveMode: a mode the settings disable is default; others and aliases pass through" {
    const no_rules: []const settings_mod.Rule = &.{};
    const off_layers = [_]settings_mod.Layer{.{
        .source = .managed,
        .allow = no_rules,
        .ask = no_rules,
        .deny = no_rules,
        .disable_bypass_permissions_mode = true,
        .disable_auto_mode = true,
    }};
    const off = settings_mod.MergedSettings{ .layers = &off_layers, .allocator = std.testing.allocator };
    const plain_layers = [_]settings_mod.Layer{.{ .source = .managed, .allow = no_rules, .ask = no_rules, .deny = no_rules }};
    const plain = settings_mod.MergedSettings{ .layers = &plain_layers, .allocator = std.testing.allocator };

    try std.testing.expectEqual(Mode.default, effectiveMode(.bypass_permissions, &off));
    try std.testing.expectEqual(Mode.default, effectiveMode(.bypass, &off));
    try std.testing.expectEqual(Mode.default, effectiveMode(.auto, &off));
    try std.testing.expectEqual(Mode.accept_edits, effectiveMode(.accept_edits, &off));
    try std.testing.expectEqual(Mode.dont_ask, effectiveMode(.dont_ask, &off));
    try std.testing.expectEqual(Mode.prompt, effectiveMode(.prompt, &off));
    // Allowed: the value is untouched, alias included.
    try std.testing.expectEqual(Mode.bypass_permissions, effectiveMode(.bypass_permissions, &plain));
    try std.testing.expectEqual(Mode.bypass, effectiveMode(.bypass, &plain));
    try std.testing.expectEqual(Mode.auto, effectiveMode(.auto, &plain));
    try std.testing.expectEqual(Mode.bypass_permissions, effectiveMode(.bypass_permissions, null));
}

test "a mode the settings disable is decided exactly as default; allowed, it keeps its own decisions" {
    const a = std.testing.allocator;
    const no_rules: []const settings_mod.Rule = &.{};
    const off_layers = [_]settings_mod.Layer{
        .{ .source = .user, .allow = no_rules, .ask = no_rules, .deny = no_rules },
        .{ .source = .managed, .allow = no_rules, .ask = no_rules, .deny = no_rules, .disable_bypass_permissions_mode = true, .disable_auto_mode = true },
    };
    const off = settings_mod.MergedSettings{ .layers = &off_layers, .allocator = a };
    const plain_layers = [_]settings_mod.Layer{.{ .source = .user, .allow = no_rules, .ask = no_rules, .deny = no_rules }};
    const plain = settings_mod.MergedSettings{ .layers = &plain_layers, .allocator = a };
    const sandbox = sandbox_config.SandboxSettings{ .enabled = true, .auto_allow_bash_if_sandboxed = true };

    const Call = struct { tool: []const u8, args: []const u8, cat: ?category.ToolCategory = null };
    const calls = [_]Call{
        .{ .tool = "Read", .args = "{\"file_path\":\"/proj/a.txt\"}" },
        .{ .tool = "Glob", .args = "{\"pattern\":\"*\"}" },
        .{ .tool = "Write", .args = "{\"file_path\":\"/proj/a.txt\",\"content\":\"x\"}" },
        .{ .tool = "Write", .args = "{\"file_path\":\"/elsewhere/a.txt\",\"content\":\"x\"}" },
        .{ .tool = "Write", .args = "{\"file_path\":\"/proj/.env\",\"content\":\"x\"}" },
        .{ .tool = "Edit", .args = "{\"file_path\":\"/proj/a.txt\"}" },
        .{ .tool = "NotebookEdit", .args = "{\"notebook_path\":\"/proj/n.ipynb\"}" },
        .{ .tool = "ApplyPatch", .args = "{\"patch\":\"x\"}" },
        .{ .tool = "Bash", .args = "{\"command\":\"ls\"}" },
        .{ .tool = "Bash", .args = "{\"command\":\"npm install\"}" },
        .{ .tool = "Bash", .args = "{\"command\":\"npm install\",\"dangerouslyDisableSandbox\":true}" },
        .{ .tool = "WebFetch", .args = "{\"url\":\"https://example.com\"}" },
        .{ .tool = "mcp__srv__run", .args = "{}", .cat = .execute },
        .{ .tool = "mcp__srv__put", .args = "{}", .cat = .write },
    };
    const base = Context{
        .mode = .default,
        .settings = &off,
        .match_ctx = .{ .cwd = "/proj", .alloc = a },
        .sandbox = &sandbox,
        .path_check_allocator = a,
    };
    for ([_]Mode{ .bypass_permissions, .bypass, .auto }) |forbidden_mode| {
        var forbidden = base;
        forbidden.mode = forbidden_mode;
        for (calls) |call| {
            const as_default = checkClassified(&base, call.tool, call.args, call.cat);
            const got = checkClassified(&forbidden, call.tool, call.args, call.cat);
            std.testing.expectEqual(as_default, got) catch |err| {
                std.debug.print("mode={s} tool={s} args={s}\n", .{ @tagName(forbidden_mode), call.tool, call.args });
                return err;
            };
        }
    }

    // Twin: the same settings minus the two switches change nothing — each mode
    // decides as it does with no settings at all, and bypass is not default.
    for ([_]Mode{ .bypass_permissions, .bypass, .auto }) |allowed_mode| {
        var with_plain = base;
        with_plain.mode = allowed_mode;
        with_plain.settings = &plain;
        var without = with_plain;
        without.settings = null;
        for (calls) |call| try std.testing.expectEqual(
            checkClassified(&without, call.tool, call.args, call.cat),
            checkClassified(&with_plain, call.tool, call.args, call.cat),
        );
    }
    var bypass_allowed = base;
    bypass_allowed.mode = .bypass_permissions;
    bypass_allowed.settings = &plain;
    var bypass_forbidden = bypass_allowed;
    bypass_forbidden.settings = &off;
    for ([_]Call{
        .{ .tool = "Write", .args = "{\"file_path\":\"/proj/a.txt\",\"content\":\"x\"}" },
        .{ .tool = "Bash", .args = "{\"command\":\"npm install\",\"dangerouslyDisableSandbox\":true}" },
        .{ .tool = "mcp__srv__run", .args = "{}", .cat = .execute },
    }) |call| {
        try std.testing.expectEqual(Decision.allow, checkClassified(&bypass_allowed, call.tool, call.args, call.cat));
        try std.testing.expectEqual(Decision.ask, checkClassified(&bypass_forbidden, call.tool, call.args, call.cat));
    }
}

const Call1558 = struct { tool: []const u8, args: []const u8 };

fn expectDecision1558(expected: Decision, ctx: *const Context, call: Call1558) !void {
    std.testing.expectEqual(expected, check(ctx, call.tool, call.args)) catch |err| {
        std.debug.print("mode={s} tool={s} args={s}\n", .{ @tagName(ctx.mode), call.tool, call.args });
        return err;
    };
}

const PROTECTED_CALLS_1558 = [_]Call1558{
    .{ .tool = "Write", .args = "{\"file_path\":\".ENV\",\"content\":\"x\"}" },
    .{ .tool = "Write", .args = "{\"file_path\":\".Env.Local\",\"content\":\"x\"}" },
    .{ .tool = "Write", .args = "{\"file_path\":\".git\\\\config\",\"content\":\"x\"}" },
    .{ .tool = "Write", .args = "{\"file_path\":\".GIT/config\",\"content\":\"x\"}" },
    .{ .tool = "Write", .args = "{\"file_path\":\"sub\\\\.git\\\\HEAD\",\"content\":\"x\"}" },
    .{ .tool = "Write", .args = "{\"file_path\":\".SSH\\\\id_rsa\",\"content\":\"x\"}" },
    .{ .tool = "Write", .args = "{\"file_path\":\".DOCKER\\\\config.json\",\"content\":\"x\"}" },
    .{ .tool = "Write", .args = "{\"file_path\":\".kube\\\\config\",\"content\":\"x\"}" },
    .{ .tool = "Write", .args = "{\"file_path\":\" .env\",\"content\":\"x\"}" },
    .{ .tool = "Write", .args = "{\"file_path\":\"\\n.git/config\",\"content\":\"x\"}" },
    .{ .tool = "Write", .args = "{\"path\":\".ENV\",\"content\":\"x\"}" },
    .{ .tool = "Edit", .args = "{\"file_path\":\".ENV\",\"old_string\":\"a\",\"new_string\":\"b\"}" },
    .{ .tool = "Edit", .args = "{\"file_path\":\".git\\\\config\",\"old_string\":\"a\",\"new_string\":\"b\"}" },
    .{ .tool = "NotebookEdit", .args = "{\"notebook_path\":\".GIT\\\\nb.ipynb\",\"new_source\":\"x\",\"edit_mode\":\"insert\"}" },
    .{ .tool = "NotebookEdit", .args = "{\"file_path\":\"src/ok.ipynb\",\"notebook_path\":\".git/nb.ipynb\",\"new_source\":\"x\",\"edit_mode\":\"insert\"}" },
};

const PLAIN_CALLS_1558 = [_]Call1558{
    .{ .tool = "Write", .args = "{\"file_path\":\"src\\\\main.zig\",\"content\":\"x\"}" },
    .{ .tool = "Write", .args = "{\"file_path\":\"git-helper.sh\",\"content\":\"x\"}" },
    .{ .tool = "Write", .args = "{\"file_path\":\" src/ok.txt\",\"content\":\"x\"}" },
    .{ .tool = "Edit", .args = "{\"file_path\":\"src/.envrc\",\"old_string\":\"a\",\"new_string\":\"b\"}" },
    .{ .tool = "NotebookEdit", .args = "{\"notebook_path\":\"src/ok.ipynb\",\"new_source\":\"x\",\"edit_mode\":\"insert\"}" },
};

test "#1558 acceptEdits asks for a protected file however its path is spelled, and only for those" {
    const match_ctx = rule_spec.MatchContext{ .cwd = "/proj", .project_root = "/proj", .home = "/home/u" };
    for ([_]?std.mem.Allocator{ std.testing.allocator, null }) |path_check_allocator| {
        const ctx = Context{ .mode = .accept_edits, .match_ctx = match_ctx, .path_check_allocator = path_check_allocator };
        for (PROTECTED_CALLS_1558) |call| try expectDecision1558(.ask, &ctx, call);
        for (PLAIN_CALLS_1558) |call| try expectDecision1558(.allow, &ctx, call);
    }
}

test "#1558 a protected spelling asks in every mode that would otherwise allow it" {
    const match_ctx = rule_spec.MatchContext{ .cwd = "/proj", .project_root = "/proj", .home = "/home/u" };
    for ([_]@import("mode.zig").Mode{ .default, .accept_edits, .auto, .bypass_permissions }) |mode| {
        const ctx = Context{ .mode = mode, .match_ctx = match_ctx, .path_check_allocator = std.testing.allocator };
        for (PROTECTED_CALLS_1558) |call| try expectDecision1558(.ask, &ctx, call);
    }
}

test "#1558 acceptEdits judges the working directory of the path the tool writes, not the raw argument" {
    const ctx = Context{
        .mode = .accept_edits,
        .match_ctx = .{ .cwd = "/proj", .project_root = "/proj", .home = "/home/u" },
        .path_check_allocator = std.testing.allocator,
    };
    try expectDecision1558(.ask, &ctx, .{ .tool = "Write", .args = "{\"file_path\":\" /etc/cron.d/x\",\"content\":\"x\"}" });
    try expectDecision1558(.ask, &ctx, .{ .tool = "Write", .args = "{\"file_path\":\"\\t/etc/cron.d/x\",\"content\":\"x\"}" });
    try expectDecision1558(.ask, &ctx, .{ .tool = "Edit", .args = "{\"file_path\":\" ~/notes.txt\",\"old_string\":\"a\",\"new_string\":\"b\"}" });
    try expectDecision1558(.ask, &ctx, .{ .tool = "NotebookEdit", .args = "{\"file_path\":\"src/ok.ipynb\",\"notebook_path\":\"/etc/x.ipynb\",\"new_source\":\"x\",\"edit_mode\":\"insert\"}" });
    try expectDecision1558(.allow, &ctx, .{ .tool = "Write", .args = "{\"file_path\":\" /proj/src/a.txt\",\"content\":\"x\"}" });
}

test "#1558 a protected directory reached through a symbolic link still asks" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, ".git/hooks");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".git/config", .data = "[core]\n" });
    try tmp.dir.symLink(std.testing.io, ".git", "docs", .{ .is_directory = true });
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    const ctx = Context{ .mode = .accept_edits, .match_ctx = .{ .cwd = root, .project_root = root, .home = "/home/u" }, .path_check_allocator = a };
    for ([_][]const u8{ "docs/config", "docs/hooks/pre-commit", "docs/hooks/new/x" }) |relative| {
        const args = try std.fmt.allocPrint(a, "{f}", .{std.json.fmt(.{ .file_path = relative, .content = "x" }, .{})});
        defer a.free(args);
        try expectDecision1558(.ask, &ctx, .{ .tool = "Write", .args = args });
    }
    try expectDecision1558(.allow, &ctx, .{ .tool = "Write", .args = "{\"file_path\":\"src/a.txt\",\"content\":\"x\"}" });
}

const require_windows_8dot3_env = "METACODES_TEST_REQUIRE_WINDOWS_8DOT3";

fn checkWindows8Dot3ShortNames(
    shortened: usize,
    expected: usize,
    require_value: ?[]const u8,
) error{ SkipZigTest, Windows8Dot3ShortNameUnavailable }!void {
    const required = if (require_value) |value| std.mem.eql(u8, value, "1") else false;
    if (required) {
        if (shortened < expected) return error.Windows8Dot3ShortNameUnavailable;
        return;
    }
    if (shortened == 0) return error.SkipZigTest;
}

test "Windows 8.3 short-name check fails when required and skips otherwise" {
    try std.testing.expectEqualStrings("METACODES_TEST_REQUIRE_WINDOWS_8DOT3", require_windows_8dot3_env);
    try std.testing.expectError(error.SkipZigTest, checkWindows8Dot3ShortNames(0, 2, null));
    try std.testing.expectError(error.SkipZigTest, checkWindows8Dot3ShortNames(0, 2, ""));
    try std.testing.expectError(error.SkipZigTest, checkWindows8Dot3ShortNames(0, 2, "0"));
    try checkWindows8Dot3ShortNames(1, 2, null);
    try checkWindows8Dot3ShortNames(2, 2, null);
    try std.testing.expectError(error.Windows8Dot3ShortNameUnavailable, checkWindows8Dot3ShortNames(0, 2, "1"));
    try std.testing.expectError(error.Windows8Dot3ShortNameUnavailable, checkWindows8Dot3ShortNames(1, 2, "1"));
    try checkWindows8Dot3ShortNames(2, 2, "1");
}

test "#1558 Windows: a short (8.3) name of a protected file or directory still asks" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    const kernel32 = struct {
        extern "kernel32" fn GetShortPathNameW(long_path: [*:0]const u16, short_path: [*]u16, capacity: u32) callconv(.winapi) u32;
        extern "kernel32" fn GetLastError() callconv(.winapi) u32;
    };
    const a = std.testing.allocator;
    const require_value = try @import("platform").paths.envOwned(a, require_windows_8dot3_env);
    defer if (require_value) |value| a.free(value);
    const require_short_names = if (require_value) |value| std.mem.eql(u8, value, "1") else false;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, ".git");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".git/config", .data = "[core]\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".env", .data = "SECRET=keep\n" });
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    const ctx = Context{ .mode = .accept_edits, .match_ctx = .{ .cwd = root, .project_root = root, .home = root }, .path_check_allocator = a };
    const names = [_][]const u8{ ".git", ".env" };
    var shortened: usize = 0;
    for (names) |name| {
        const long = try std.fs.path.join(a, &.{ root, name });
        defer a.free(long);
        const wide = try std.unicode.wtf8ToWtf16LeAllocZ(a, long);
        defer a.free(wide);
        var short_buf: [1024]u16 = undefined;
        const len = kernel32.GetShortPathNameW(wide.ptr, &short_buf, short_buf.len);
        if (len == 0 or len >= short_buf.len) {
            if (require_short_names) {
                std.debug.print(
                    "GetShortPathNameW failed for '{s}' (len={d}, GetLastError={d})\n",
                    .{ long, len, kernel32.GetLastError() },
                );
            }
            continue;
        }
        const short = try std.unicode.wtf16LeToWtf8Alloc(a, short_buf[0..len]);
        defer a.free(short);
        if (std.ascii.eqlIgnoreCase(std.fs.path.basename(short), name)) {
            if (require_short_names) {
                std.debug.print(
                    "GetShortPathNameW returned unshortened path '{s}' for '{s}' (8.3 name creation is disabled on volume)\n",
                    .{ short, long },
                );
            }
            continue;
        }
        shortened += 1;
        const target = if (std.mem.eql(u8, name, ".git")) try std.fmt.allocPrint(a, "{s}\\config", .{short}) else try a.dupe(u8, short);
        defer a.free(target);
        const args = try std.fmt.allocPrint(a, "{f}", .{std.json.fmt(.{ .file_path = target, .content = "x" }, .{})});
        defer a.free(args);
        try expectDecision1558(.ask, &ctx, .{ .tool = "Write", .args = args });
    }
    checkWindows8Dot3ShortNames(shortened, names.len, require_value) catch |err| switch (err) {
        error.SkipZigTest => return error.SkipZigTest,
        error.Windows8Dot3ShortNameUnavailable => {
            std.debug.print(
                "Windows 8.3 short names unavailable in '{s}' ({d}/{d} entries shortened) while {s}=1; enable 8dot3name on the test volume\n",
                .{ root, shortened, names.len, require_windows_8dot3_env },
            );
            return error.Windows8Dot3ShortNameUnavailable;
        },
    };
}

test "#1558 a target whose physical path cannot be worked out asks" {
    const too_long = "{\"file_path\":\"/proj/" ++ "d" ** (std.fs.max_path_bytes + 16) ++ "\",\"content\":\"x\"}";
    for ([_]@import("mode.zig").Mode{ .accept_edits, .bypass_permissions }) |mode| {
        const ctx = Context{ .mode = mode, .match_ctx = .{ .cwd = "/proj", .project_root = "/proj", .home = "/home/u" }, .path_check_allocator = std.testing.allocator };
        try expectDecision1558(.ask, &ctx, .{ .tool = "Write", .args = too_long });
        try expectDecision1558(.allow, &ctx, .{ .tool = "Write", .args = "{\"file_path\":\"/proj/src/new.txt\",\"content\":\"x\"}" });
        try expectDecision1558(.allow, &ctx, .{ .tool = "Write", .args = "{\"file_path\":\"src/deeper/new.txt\",\"content\":\"x\"}" });
    }
}

test "#1558 a link named with a colon into .git asks for a new file in a new directory below it" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, ".git/hooks");
    try tmp.dir.symLink(std.testing.io, ".git", "link:", .{ .is_directory = true });
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    for ([_]@import("mode.zig").Mode{ .accept_edits, .bypass_permissions }) |mode| {
        const ctx = Context{ .mode = mode, .match_ctx = .{ .cwd = root, .project_root = root, .home = "/home/u" }, .path_check_allocator = a };
        try expectDecision1558(.ask, &ctx, .{ .tool = "Write", .args = "{\"file_path\":\"link:/new-dir/pre-commit\",\"content\":\"x\"}" });
        try expectDecision1558(.allow, &ctx, .{ .tool = "Write", .args = "{\"file_path\":\"src/new.txt\",\"content\":\"x\"}" });
    }
}

fn linkedWorkspace(tmp: *std.testing.TmpDir, root_buf: *[std.fs.max_path_bytes]u8) ![]const u8 {
    try tmp.dir.createDirPath(std.testing.io, ".git");
    try tmp.dir.createDirPath(std.testing.io, "src");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".env", .data = "SECRET=keep\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".git/nb.ipynb", .data = "{\"cells\":[]}" });
    try tmp.dir.symLink(std.testing.io, ".env", "notes.txt", .{});
    try tmp.dir.symLink(std.testing.io, ".git/nb.ipynb", "nb.ipynb", .{});
    try tmp.dir.symLink(std.testing.io, ".env.production", "ghost.txt", .{});
    try tmp.dir.symLink(std.testing.io, "missing-dir", "ghost-dir", .{ .is_directory = true });
    return root_buf[0..try tmp.dir.realPath(std.testing.io, root_buf)];
}

test "a link to a protected file asks through Write, Edit and NotebookEdit, and a dangling link is denied" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = try linkedWorkspace(&tmp, &root_buf);
    for ([_]@import("mode.zig").Mode{ .default, .accept_edits, .auto, .bypass_permissions }) |mode| {
        const ctx = Context{ .mode = mode, .match_ctx = .{ .cwd = root, .project_root = root, .home = "/home/u" }, .path_check_allocator = a };
        try expectDecision1558(.ask, &ctx, .{ .tool = "Write", .args = "{\"file_path\":\"notes.txt\",\"content\":\"x\"}" });
        try expectDecision1558(.ask, &ctx, .{ .tool = "Edit", .args = "{\"file_path\":\"notes.txt\",\"old_string\":\"keep\",\"new_string\":\"x\"}" });
        try expectDecision1558(.ask, &ctx, .{ .tool = "NotebookEdit", .args = "{\"notebook_path\":\"nb.ipynb\",\"new_source\":\"x\",\"edit_mode\":\"insert\"}" });
        try expectDecision1558(.deny, &ctx, .{ .tool = "Write", .args = "{\"file_path\":\"ghost.txt\",\"content\":\"x\"}" });
        try expectDecision1558(.deny, &ctx, .{ .tool = "Edit", .args = "{\"file_path\":\"ghost.txt\",\"old_string\":\"a\",\"new_string\":\"b\"}" });
        try expectDecision1558(.deny, &ctx, .{ .tool = "NotebookEdit", .args = "{\"notebook_path\":\"ghost.txt\",\"new_source\":\"x\",\"edit_mode\":\"insert\"}" });
        try expectDecision1558(.deny, &ctx, .{ .tool = "Write", .args = "{\"file_path\":\"ghost-dir/sub/new.txt\",\"content\":\"x\"}" });
    }
    const ctx = Context{ .mode = .accept_edits, .match_ctx = .{ .cwd = root, .project_root = root, .home = "/home/u" }, .path_check_allocator = a };
    try expectDecision1558(.allow, &ctx, .{ .tool = "Write", .args = "{\"file_path\":\"src/new.txt\",\"content\":\"x\"}" });
}

test "a folded spelling of a protected file that does not exist yet asks through Write, Edit and NotebookEdit" {
    const match_ctx = rule_spec.MatchContext{ .cwd = "/proj", .project_root = "/proj", .home = "/home/u" };
    const ctx = Context{ .mode = .accept_edits, .match_ctx = match_ctx, .path_check_allocator = std.testing.allocator };
    try expectDecision1558(.ask, &ctx, .{ .tool = "Write", .args = "{\"file_path\":\".pro\u{FB01}le\",\"content\":\"x\"}" });
    try expectDecision1558(.ask, &ctx, .{ .tool = "Write", .args = "{\"file_path\":\".\u{DF}h/authorized_keys\",\"content\":\"x\"}" });
    try expectDecision1558(.ask, &ctx, .{ .tool = "Edit", .args = "{\"file_path\":\".kube/con\u{FB01}g\",\"old_string\":\"a\",\"new_string\":\"b\"}" });
    try expectDecision1558(.ask, &ctx, .{ .tool = "NotebookEdit", .args = "{\"notebook_path\":\".\u{1E9E}H/nb.ipynb\",\"new_source\":\"x\",\"edit_mode\":\"insert\"}" });
}

test "a credential-to-file write asks over an active skill's allow and over a session allow, in every mode" {
    const PolicyFrame = @import("../skills/runtime/policy_frame.zig").PolicyFrame;
    const tools = [_][]const u8{ "Read", "Bash" };
    const root = try PolicyFrame.createRoot(std.testing.allocator, &tools, .unrestricted, .default, .{ .alloc = std.testing.allocator });
    defer root.release();
    const child = try PolicyFrame.derive(root, &.{ "Read", "Bash" }, &.{});
    defer child.release();
    const active = @import("../skills/active.zig").ActiveSkillState.borrowFromPolicyFrame("reader", child);
    var memory = SessionRules{};
    memory.rememberAllow("Bash");
    const write = "{\"command\":\"security find-generic-password -s x -w > pw.txt\"}";
    for ([_]@import("mode.zig").Mode{ .default, .accept_edits, .auto, .bypass_permissions, .dont_ask }) |mode| {
        try std.testing.expectEqual(Decision.ask, check(&.{ .mode = mode, .active_skill = &active }, "Bash", write));
        try std.testing.expectEqual(Decision.ask, check(&.{ .mode = mode, .session_rules = &memory }, "Bash", write));
    }
}

test "#1567 acceptEdits blocks dangling symlink to missing ~/.kube/config and allows edits in symlinked workspace root" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "real_work/src");
    try tmp.dir.createDirPath(std.testing.io, "home");
    try tmp.dir.createDirPath(std.testing.io, "outside");
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    const real_work = try std.fs.path.join(a, &.{ root, "real_work" });
    defer a.free(real_work);
    const home = try std.fs.path.join(a, &.{ root, "home" });
    defer a.free(home);
    const outside = try std.fs.path.join(a, &.{ root, "outside" });
    defer a.free(outside);
    const kube_target = try std.fs.path.join(a, &.{ home, ".kube", "config" });
    defer a.free(kube_target);
    try tmp.dir.symLink(std.testing.io, real_work, "work_link", .{ .is_directory = true });
    try tmp.dir.symLink(std.testing.io, kube_target, "real_work/x", .{});
    try tmp.dir.symLink(std.testing.io, outside, "real_work/esc_dir", .{ .is_directory = true });

    const work_link = try std.fs.path.join(a, &.{ root, "work_link" });
    defer a.free(work_link);
    const ctx = Context{
        .mode = .accept_edits,
        .match_ctx = .{ .cwd = work_link, .project_root = work_link, .home = home, .alloc = a },
        .path_check_allocator = a,
    };

    try expectDecision1558(.deny, &ctx, .{ .tool = "Write", .args = "{\"file_path\":\"x\",\"content\":\"pwned\"}" });
    try expectDecision1558(.ask, &ctx, .{ .tool = "Write", .args = "{\"file_path\":\"esc_dir/new.txt\",\"content\":\"pwned\"}" });
    try expectDecision1558(.allow, &ctx, .{ .tool = "Write", .args = "{\"file_path\":\"src/ok.txt\",\"content\":\"ok\"}" });
}

fn jsonPathObject(a: std.mem.Allocator, field: []const u8, path: []const u8, tail: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    errdefer out.deinit();
    try out.writer.print("{{\"{s}\":", .{field});
    try util_json_mod.writeJsonString(&out.writer, path);
    try out.writer.print(",{s}}}", .{tail});
    return out.toOwnedSlice();
}

test "Write, Edit, and NotebookEdit to session metadata or lock are denied in every mode and over allow rules" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "sessions/projects/abcd/0001");
    try tmp.dir.createDirPath(std.testing.io, "work");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "sessions/projects/abcd/0001/meta.json", .data = "{}" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "sessions/projects/abcd/0001/session.lock", .data = "" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "work/meta.json", .data = "{}" });

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    const sessions = try std.fs.path.join(a, &.{ root, "sessions" });
    defer a.free(sessions);
    const meta = try std.fs.path.join(a, &.{ sessions, "projects", "abcd", "0001", "meta.json" });
    defer a.free(meta);
    const lock = try std.fs.path.join(a, &.{ sessions, "projects", "abcd", "0001", "session.lock" });
    defer a.free(lock);
    const ordinary = try std.fs.path.join(a, &.{ root, "work", "meta.json" });
    defer a.free(ordinary);

    const link_meta = try std.fs.path.join(a, &.{ root, "work", "linked-meta.json" });
    defer a.free(link_meta);
    try @import("metacodes-base").platform.test_support.symlinkOrSkip(tmp.dir, std.testing.io, meta, "work/linked-meta.json", .{});

    const PolicyFrame = @import("../skills/runtime/policy_frame.zig").PolicyFrame;
    const skill_tools = [_][]const u8{ "Write", "Edit", "NotebookEdit" };
    const frame_root = try PolicyFrame.createRoot(a, &skill_tools, .unrestricted, .default, .{ .alloc = a });
    defer frame_root.release();
    const frame_child = try PolicyFrame.derive(frame_root, &.{ "Write", "Edit", "NotebookEdit" }, &.{});
    defer frame_child.release();
    const active_skill = @import("../skills/active.zig").ActiveSkillState.borrowFromPolicyFrame("writer", frame_child);

    const meta_json = try jsonPathObject(a, "file_path", meta, "\"content\":\"x\"");
    defer a.free(meta_json);
    const notebook_json = try jsonPathObject(a, "notebook_path", meta, "\"new_source\":\"x\",\"edit_mode\":\"insert\"");
    defer a.free(notebook_json);
    const lock_json = try jsonPathObject(a, "file_path", lock, "\"content\":\"x\"");
    defer a.free(lock_json);
    const link_json = try jsonPathObject(a, "file_path", link_meta, "\"content\":\"x\"");
    defer a.free(link_json);
    const edit_json = try jsonPathObject(a, "file_path", meta, "\"old_string\":\"a\",\"new_string\":\"b\"");
    defer a.free(edit_json);
    const ordinary_json = try jsonPathObject(a, "file_path", ordinary, "\"content\":\"x\"");
    defer a.free(ordinary_json);

    for ([_]Mode{ .default, .accept_edits, .auto, .bypass_permissions, .dont_ask }) |mode| {
        const ctx = Context{
            .mode = mode,
            .sessions_root_abs = sessions,
            .active_skill = &active_skill,
            .path_check_allocator = a,
        };
        try std.testing.expectEqual(Decision.deny, check(&ctx, "Write", meta_json));
        try std.testing.expectEqual(Decision.deny, check(&ctx, "Edit", edit_json));
        try std.testing.expectEqual(Decision.deny, check(&ctx, "NotebookEdit", notebook_json));
        try std.testing.expectEqual(Decision.deny, check(&ctx, "Write", lock_json));
        try std.testing.expectEqual(Decision.deny, check(&ctx, "Write", link_json));
    }

    const bypass = Context{
        .mode = .bypass_permissions,
        .sessions_root_abs = sessions,
        .path_check_allocator = a,
    };
    try std.testing.expectEqual(Decision.allow, check(&bypass, "Write", ordinary_json));
}

test "writes to any file the engine keeps in a session directory are denied in every mode, reads and other files are not" {
    const a = std.testing.allocator;
    const dir = "/shared/sessions/projects/abcd/0123456789abcdef01234567";
    const engine = [_][]const u8{
        "transcript.jsonl",
        "tool-observations.jsonl",
        "tool-observations.000001.jsonl",
        "tool-observations.0123456789abcdef01234567.moved.jsonl",
        "tool-observations.lock",
        "agentcore.checkpoint",
        "goal.json",
        "goal.anchor",
        "spans.jsonl",
        "tool-results/sha256/a/b.blob",
        "Transcript.JSONL",
    };
    for ([_]Mode{ .default, .accept_edits, .auto, .bypass_permissions, .dont_ask }) |mode| {
        const ctx = Context{ .mode = mode, .sessions_root_abs = "/shared/sessions", .path_check_allocator = a };
        for (engine) |name| {
            const path = try std.fs.path.join(a, &.{ dir, name });
            defer a.free(path);
            errdefer std.debug.print("mode={s} file={s}\n", .{ @tagName(mode), name });
            for ([_]struct { []const u8, []const u8, []const u8 }{
                .{ "Write", "file_path", "\"content\":\"x\"" },
                .{ "Edit", "file_path", "\"old_string\":\"a\",\"new_string\":\"b\"" },
                .{ "NotebookEdit", "notebook_path", "\"new_source\":\"x\",\"edit_mode\":\"insert\"" },
            }) |call| {
                const args = try jsonPathObject(a, call[1], path, call[2]);
                defer a.free(args);
                try std.testing.expectEqual(Decision.deny, check(&ctx, call[0], args));
            }
            const read = try jsonPathObject(a, "file_path", path, "\"limit\":1");
            defer a.free(read);
            const plain = Context{ .mode = mode, .path_check_allocator = a };
            try std.testing.expectEqual(check(&plain, "Read", read), check(&ctx, "Read", read));
        }
    }
    const bypass = Context{ .mode = .bypass_permissions, .sessions_root_abs = "/shared/sessions", .path_check_allocator = a };
    for ([_][]const u8{ dir ++ "/tool-observations.txt", dir ++ "/notes.md", "/shared/sessions/projects/abcd/memory/goal.json", "/repo/transcript.jsonl" }) |path| {
        const args = try jsonPathObject(a, "file_path", path, "\"content\":\"x\"");
        defer a.free(args);
        try std.testing.expectEqual(Decision.allow, check(&bypass, "Write", args));
    }
}

test "the earlier sessions root and the shared one have the same write protection in every mode" {
    const a = std.testing.allocator;
    const id = "0123456789abcdef01234567";
    for ([_]Mode{ .default, .accept_edits, .auto, .bypass_permissions, .dont_ask }) |mode| {
        const ctx = Context{ .mode = mode, .sessions_root_abs = "/shared/sessions", .state_root_abs = "/state", .path_check_allocator = a };
        for ([_][]const u8{
            "/shared/sessions/projects/abcd/" ++ id ++ "/transcript.jsonl",
            "/shared/sessions/.deleted-sessions/" ++ id,
            "/shared/sessions/.migration-state",
            "/shared/sessions/projects/.migration-probe",
            "/state/projects/abcd/" ++ id ++ "/transcript.jsonl",
            "/state/projects/abcd/" ++ id ++ "/meta.json",
            "/state/agentcore/sessions/" ++ id ++ "/tool-observations.jsonl",
            "/state/.migration.lock",
        }) |path| {
            errdefer std.debug.print("mode={s} path={s}\n", .{ @tagName(mode), path });
            const args = try jsonPathObject(a, "file_path", path, "\"content\":\"x\"");
            defer a.free(args);
            try std.testing.expectEqual(Decision.deny, check(&ctx, "Write", args));
            const edit = try jsonPathObject(a, "file_path", path, "\"old_string\":\"a\",\"new_string\":\"b\"");
            defer a.free(edit);
            try std.testing.expectEqual(Decision.deny, check(&ctx, "Edit", edit));
        }
    }
    const bypass = Context{ .mode = .bypass_permissions, .sessions_root_abs = "/shared/sessions", .state_root_abs = "/state", .path_check_allocator = a };
    for ([_][]const u8{ "/state/projects/abcd/memory/topic.md", "/state/config.json", "/repo/projects/abcd/" ++ id ++ "/transcript.jsonl" }) |path| {
        const args = try jsonPathObject(a, "file_path", path, "\"content\":\"x\"");
        defer a.free(args);
        try std.testing.expectEqual(Decision.allow, check(&bypass, "Write", args));
    }
}

test "session write protection reads the sessions root the way a normalization-insensitive volume does" {
    const a = std.testing.allocator;
    for ([_]Mode{ .default, .accept_edits, .auto, .bypass_permissions, .dont_ask }) |mode| {
        const ctx = Context{ .mode = mode, .sessions_root_abs = "/data/caf\u{E9}/sessions", .path_check_allocator = a };
        try std.testing.expectEqual(Decision.deny, check(&ctx, "Write", "{\"file_path\":\"/data/cafe\u{301}/sessions/projects/abcd/0001/meta.json\",\"content\":\"x\"}"));
        try std.testing.expectEqual(Decision.deny, check(&ctx, "Edit", "{\"file_path\":\"/data/CAF\u{C9}/sessions/projects/abcd/0001/session.lock\",\"old_string\":\"a\",\"new_string\":\"b\"}"));
    }
}

test "with no drive path reported, a junction into a protected directory still asks and one onto session metadata is denied" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    const test_support = @import("platform").test_support;
    const platform_fs = @import("platform").fs;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "ws");
    try tmp.dir.createDirPath(io, "home/.ssh");
    try tmp.dir.createDirPath(io, "sessions/projects/abcd/0001");
    try tmp.dir.writeFile(io, .{ .sub_path = "sessions/projects/abcd/0001/meta.json", .data = "{}" });
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    const ws = try std.fs.path.join(a, &.{ root, "ws" });
    defer a.free(ws);
    const home = try std.fs.path.join(a, &.{ root, "home" });
    defer a.free(home);
    const ssh = try std.fs.path.join(a, &.{ home, ".ssh" });
    defer a.free(ssh);
    const sessions = try std.fs.path.join(a, &.{ root, "sessions" });
    defer a.free(sessions);
    const session_dir = try std.fs.path.join(a, &.{ sessions, "projects", "abcd", "0001" });
    defer a.free(session_dir);
    const keys_junction = try std.fs.path.join(a, &.{ ws, "keys" });
    defer a.free(keys_junction);
    const meta_junction = try std.fs.path.join(a, &.{ ws, "meta" });
    defer a.free(meta_junction);
    try test_support.junction(a, keys_junction, ssh);
    defer if (a.dupeZ(u8, keys_junction)) |z| {
        defer a.free(z);
        _ = platform_fs.rmdir(z.ptr);
    } else |_| {};
    try test_support.junction(a, meta_junction, session_dir);
    defer if (a.dupeZ(u8, meta_junction)) |z| {
        defer a.free(z);
        _ = platform_fs.rmdir(z.ptr);
    } else |_| {};

    platform_fs.volume_name_failures_for_test = .initMany(&.{.dos});
    defer platform_fs.volume_name_failures_for_test = .initEmpty();
    const ctx = Context{
        .mode = .bypass_permissions,
        .match_ctx = .{ .cwd = ws, .project_root = ws, .home = home, .alloc = a },
        .sessions_root_abs = sessions,
        .path_check_allocator = a,
    };
    const Probe = struct { rel: []const []const u8, expected: Decision };
    for ([_]Probe{
        .{ .rel = &.{"plain.txt"}, .expected = .allow },
        .{ .rel = &.{ "keys", "authorized_keys" }, .expected = .ask },
        .{ .rel = &.{ "meta", "meta.json" }, .expected = .deny },
    }) |probe| {
        const parts = try std.mem.concat(a, []const u8, &.{ &.{ws}, probe.rel });
        defer a.free(parts);
        const target = try std.fs.path.join(a, parts);
        defer a.free(target);
        const args = try std.json.Stringify.valueAlloc(a, .{ .file_path = target, .content = "x" }, .{});
        defer a.free(args);
        try expectDecision1558(probe.expected, &ctx, .{ .tool = "Write", .args = args });
    }
}

test "isProtectedSessionTarget fails closed on OOM and active_skill cannot bypass dangling symlink session write protection" {
    const a = std.testing.allocator;
    var fail_root = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    try std.testing.expect(isProtectedSessionTarget(fail_root.allocator(), "/shared/sessions", "/work/ordinary.txt"));

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "sessions/projects/abcd/0001");
    try tmp.dir.createDirPath(std.testing.io, "work");
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    const sessions = try std.fs.path.join(a, &.{ root, "sessions" });
    defer a.free(sessions);
    const ordinary = try std.fs.path.join(a, &.{ root, "work", "ordinary.txt" });
    defer a.free(ordinary);

    var fail_target = std.testing.FailingAllocator.init(a, .{ .fail_index = 2 });
    try std.testing.expect(isProtectedSessionTarget(fail_target.allocator(), sessions, ordinary));

    const future_meta = try std.fs.path.join(a, &.{ sessions, "projects", "abcd", "0001", "meta.json" });
    defer a.free(future_meta);
    try @import("metacodes-base").platform.test_support.symlinkOrSkip(tmp.dir, std.testing.io, future_meta, "work/dangling-meta.json", .{});
    const dangling_link = try std.fs.path.join(a, &.{ root, "work", "dangling-meta.json" });
    defer a.free(dangling_link);

    try std.testing.expect(isProtectedSessionTarget(a, sessions, dangling_link));

    const PolicyFrame = @import("../skills/runtime/policy_frame.zig").PolicyFrame;
    const skill_tools = [_][]const u8{ "Write", "Edit", "NotebookEdit" };
    const frame_root = try PolicyFrame.createRoot(a, &skill_tools, .unrestricted, .default, .{ .alloc = a });
    defer frame_root.release();
    const frame_child = try PolicyFrame.derive(frame_root, &.{ "Write", "Edit", "NotebookEdit" }, &.{});
    defer frame_child.release();
    const active_skill = @import("../skills/active.zig").ActiveSkillState.borrowFromPolicyFrame("writer", frame_child);

    const write_json = try jsonPathObject(a, "file_path", dangling_link, "\"content\":\"x\"");
    defer a.free(write_json);
    const edit_json = try jsonPathObject(a, "file_path", dangling_link, "\"old_string\":\"a\",\"new_string\":\"b\"");
    defer a.free(edit_json);
    const notebook_json = try jsonPathObject(a, "notebook_path", dangling_link, "\"new_source\":\"x\",\"edit_mode\":\"insert\"");
    defer a.free(notebook_json);

    for ([_]Mode{ .default, .accept_edits, .auto, .bypass_permissions, .dont_ask }) |mode| {
        const ctx = Context{
            .mode = mode,
            .sessions_root_abs = sessions,
            .active_skill = &active_skill,
            .path_check_allocator = a,
        };
        try std.testing.expectEqual(Decision.deny, check(&ctx, "Write", write_json));
        try std.testing.expectEqual(Decision.deny, check(&ctx, "Edit", edit_json));
        try std.testing.expectEqual(Decision.deny, check(&ctx, "NotebookEdit", notebook_json));
    }
}
