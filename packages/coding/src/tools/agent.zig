//! Task 工具(Agent 兼容别名):父 agent spawn 子 agent。
//!
//! 行为规范以本模块与 tests/integration/agents_e2e_test.zig 为准。
//!
//! Schema(已实现):
//! - subagent_type:str (必需) — Explore / Plan / general-purpose / <custom name>
//! - description:str  (必需) — 3-5 词 UI 标签
//! - prompt:str       (必需) — 委托消息
//! - max_turns:int    (可选) — 单次 spawn 覆盖子 agent 最大轮数
//! - model:str        (可选) — 单次 spawn 覆盖 model(haiku/sonnet/opus/全名/inherit)
//! - run_in_background:bool (可选) — true 则不阻塞,spawn 后台线程(agent_job_registry)
//!   立即返回 {agent_job_id, status:running};用 TaskOutput 轮询增量输出 / TaskStop 终止。
//!
//! AgentDef 的 background / effort / memory / mcpServers / isolation 字段均会影响真实
//! subagent 执行；其中 isolation:"worktree" 在有变化时保留 worktree，无变化时自动清理。
//!
//! 兼容:不带 subagent_type 但带 prompt 时,等同 subagent_type="general-purpose"(旧 Agent 工具语义)。

const std = @import("std");
const ToolContext = @import("context.zig").ToolContext;
const subagent = @import("../core/subagent.zig");
const util_json = @import("metacodes-base").util.json;
const filter_mod = @import("../agents/filter.zig");
const model_tiers_mod = @import("metacodes-ai").api.model_tiers;
const swarm_tools = @import("../swarm/tools.zig");

/// 最深嵌套层数。parent=0,孙=2;>= 这个值就拒绝 spawn。
/// 嵌套 subagent 是允许的(子 agent 也能调 Task),但深度有限保护栈。
/// pub:skills/tool.zig 和 AgentCore fork 复用同一中立上限。
pub const MAX_AGENT_DEPTH = @import("context.zig").MAX_AGENT_DEPTH;

pub fn execute(ctx: *const ToolContext, args: []const u8) anyerror![]u8 {
    // Precondition: depth guard
    if (ctx.agent_depth >= MAX_AGENT_DEPTH) return error.AgentDepthExceeded;
    if (ctx.project_rule_gate != null and
        ((util_json.topLevelBoolField(args, "run_in_background") orelse false) or
            util_json.topLevelStringField(args, "name") != null))
        return error.ProjectRulesRequireSynchronousAgent;

    const api_client = ctx.api_client;
    if (ctx.provider == null and api_client == null) return error.AgentUnavailable;
    const tool_defs = ctx.tool_defs orelse return error.AgentUnavailable;
    const perm = ctx.permission_ctx orelse return error.AgentUnavailable;

    // 缺 prompt:返回**具名** error(对齐 Bash=MissingCommand / Grep=MissingPattern 约定),
    // 让 agent_loop 的 "{name} failed with MissingPrompt" 现场告诉模型缺哪个字段,
    // 而非笼统 MissingField(模型据此原地空参重试,见 e2e Task input={} 风暴)。
    const prompt_raw = util_json.topLevelStringField(args, "prompt") orelse return error.MissingPrompt;
    const prompt = try util_json.unescapeString(prompt_raw, ctx.allocator);
    defer ctx.allocator.free(prompt);

    // subagent_type:缺省 "general-purpose"(向后兼容旧 Agent 调用)
    const subagent_type_raw = util_json.topLevelStringField(args, "subagent_type") orelse "general-purpose";

    // 找 AgentDef(builtin + personal + project)
    var maybe_def: ?*const @import("../agents/def.zig").AgentDef = null;
    if (ctx.agents) |as| {
        maybe_def = as.find(subagent_type_raw);
    }

    // 没找到 — 用 general-purpose 兜底(但若 general-purpose 也没注册说明 AgentSet 未挂)
    var fallback_def: ?*const @import("../agents/def.zig").AgentDef = null;
    if (maybe_def == null and ctx.agents != null) {
        fallback_def = ctx.agents.?.find("general-purpose");
    }
    const def_opt = maybe_def orelse fallback_def;
    const requested_background = util_json.topLevelBoolField(args, "run_in_background") orelse false;
    const bg = requested_background or (if (def_opt) |d| d.background else false);
    const teammate_request = util_json.topLevelStringField(args, "name") != null;
    const out_of_process_teammate = teammate_request and ctx.swarm != null and ctx.swarm.?.out_of_process;
    if (ctx.project_rule_gate != null and (bg or teammate_request))
        return error.ProjectRulesRequireSynchronousAgent;

    // AgentDef.memory:解析唯一受限目录，并把它同时接到 system prompt、permission memdir
    // 豁免和 sandbox additional_dirs。三层必须同源，避免“提示说能写但权限/沙箱拒绝”。
    var memory_dir_owned: ?[]u8 = null;
    defer if (memory_dir_owned) |p| ctx.allocator.free(p);
    if (def_opt) |d| {
        memory_dir_owned = try @import("../agents/memory.zig").resolveDir(
            ctx.allocator,
            d.name,
            d.memory_scope,
            ctx.state_root,
            ctx.project_dir,
        );
    }

    // AgentDef.isolation=worktree:标准 subagent 与 in-process teammate 使用同一个真实 git
    // worktree，所有文件/Bash 相对路径都以它为根。out-of-process teammate 已由 SW6 自己
    // 创建和持有 worktree，避免双重隔离。
    var agent_worktree: ?@import("../agents/isolation.zig").Worktree = null;
    var worktree_moved = false;
    defer if (!worktree_moved) if (agent_worktree) |*wt| {
        if (!wt.finalized) _ = wt.finalize(ctx.abort);
        wt.deinit();
    };
    if (def_opt) |d| {
        if (d.isolation == .worktree and !out_of_process_teammate) {
            agent_worktree = try @import("../agents/isolation.zig").Worktree.create(
                std.heap.c_allocator,
                ctx.state_root,
                ctx.project_dir,
                ctx,
                ctx.abort,
            );
        }
    }
    const effective_cwd = if (agent_worktree) |*wt| wt.path else ctx.cwd_abs;
    const effective_project_dir = if (agent_worktree) |*wt| wt.path else ctx.project_dir;
    const memory_dir = if (memory_dir_owned) |p| p else "";

    var effective_perm = perm.scopedDerive(null);
    if (memory_dir.len > 0) effective_perm.memdir_abs = memory_dir;

    var additional_dirs_owned: ?[][]const u8 = null;
    defer if (additional_dirs_owned) |dirs| ctx.allocator.free(dirs);
    var effective_additional_dirs = ctx.additional_dirs;
    if (memory_dir.len > 0) {
        const dirs = try ctx.allocator.alloc([]const u8, ctx.additional_dirs.len + 1);
        @memcpy(dirs[0..ctx.additional_dirs.len], ctx.additional_dirs);
        dirs[ctx.additional_dirs.len] = memory_dir;
        additional_dirs_owned = dirs;
        effective_additional_dirs = dirs;
    }
    // Permission path matching must use the same roots as tool execution.
    // In particular an isolated worktree must not resolve relative allow/deny
    // rules against the parent's checkout.  The worker registries deep-copy
    // and rewire these slices before this execute call returns.
    effective_perm.match_ctx.cwd = effective_cwd;
    effective_perm.match_ctx.project_root = effective_project_dir;
    effective_perm.match_ctx.home = ctx.home_dir;
    effective_perm.match_ctx.additional_dirs = effective_additional_dirs;

    // AgentDef.mcpServers:过滤统一资源工具拿到的 session 视图；namespaced MCP tool defs
    // 由 filterToolDefs 使用同一 allowlist 裁剪。
    var filtered_mcp_sessions: ?[]@import("../core/mcp_session.zig").McpSessionEntry = null;
    defer if (filtered_mcp_sessions) |sessions| ctx.allocator.free(sessions);
    var effective_mcp_sessions = ctx.mcp_sessions;
    if (def_opt) |d| {
        if (d.mcp_servers.len > 0) {
            if (ctx.mcp_sessions) |sessions_ptr| {
                filtered_mcp_sessions = try filter_mod.filterMcpSessions(ctx.allocator, sessions_ptr.*, d.mcp_servers);
                effective_mcp_sessions = &filtered_mcp_sessions.?;
            } else {
                filtered_mcp_sessions = try ctx.allocator.alloc(@import("../core/mcp_session.zig").McpSessionEntry, 0);
                effective_mcp_sessions = &filtered_mcp_sessions.?;
            }
        }
    }

    // permission mode override: the AgentDef's permissionMode, unless the parent's
    // settings disable it (then default, reported in the result below).
    const mode_override: ModeOverride = if (def_opt) |d|
        resolvePermissionMode(perm, d.name, d.permission_mode)
    else
        .{};
    const perm_override = mode_override.mode;

    // 准备 effective tool_defs:若 def 存在,filter;否则用父全集
    var effective_tool_defs: []const @import("metacodes-ai").json.ToolDefinition = tool_defs;
    var filtered_owned: ?[]@import("metacodes-ai").json.ToolDefinition = null;
    defer if (filtered_owned) |f| ctx.allocator.free(f);
    // redescribeForContext 会为有 describe_fn/env override 的工具分配新 description。
    // filtered slice 只拥有结构体数组，不会自动释放这些字符串；保留重写前借用指针，
    // 函数退出时只释放发生变化的 description，避免误 free 父 registry 的静态/长寿命字符串。
    var original_descriptions: ?[][]const u8 = null;
    defer if (original_descriptions) |originals| {
        if (filtered_owned) |filtered| {
            for (filtered, originals) |current, original| {
                if (current.description.ptr != original.ptr) ctx.allocator.free(current.description);
            }
        }
        ctx.allocator.free(originals);
    };
    var effective_tool_names: ?[][]const u8 = null;
    defer if (effective_tool_names) |names| ctx.allocator.free(names);
    if (def_opt) |d| {
        const filtered = try filter_mod.filterToolDefs(ctx.allocator, tool_defs, d);
        filtered_owned = filtered;
        effective_tool_defs = filtered;

        // 动态耦合:用 subagent 的 PromptContext 重写有 describe_fn 工具的描述。
        // 只读 agent(Explore/Plan)的 Bash 会去掉 Git 段 + 加只读提醒(对齐 cc Explore)。
        // 描述里引用其它工具的判断基于过滤后的工具集。
        const tools_mod = @import("../tools.zig");
        const names = try ctx.allocator.alloc([]const u8, filtered.len);
        effective_tool_names = names;
        for (filtered, 0..) |fd, i| names[i] = fd.name;
        const sub_prompt_ctx = tools_mod.PromptContext{
            .preview = ctx.preview,
            .permission_mode = mode_override.mode orelse .default,
            .enabled_tool_names = names,
            .agent_type = d.name,
            .include_git = true,
            // AgentDef may intentionally hide KgRecall while retaining the
            // persistent Task tools. Runtime capability, not a filtered tool
            // name, decides which Task contract the child sees.
            .tinykg_enabled = ctx.kg != null,
        };
        const originals = try ctx.allocator.alloc([]const u8, filtered.len);
        for (filtered, 0..) |fd, i| originals[i] = fd.description;
        original_descriptions = originals;
        try tools_mod.redescribeForContext(ctx.allocator, filtered, &sub_prompt_ctx);
    }

    var ceiling_owned: ?[]@import("metacodes-ai").json.ToolDefinition = null;
    defer if (ceiling_owned) |definitions| ctx.allocator.free(definitions);
    if (ctx.execution_policy) |policy| {
        var kept: std.ArrayList(@import("metacodes-ai").json.ToolDefinition) = .empty;
        errdefer kept.deinit(ctx.allocator);
        for (effective_tool_defs) |definition| {
            if (policy.allowsTool(definition.name)) try kept.append(ctx.allocator, definition);
        }
        ceiling_owned = try kept.toOwnedSlice(ctx.allocator);
        effective_tool_defs = ceiling_owned.?;
    }

    // AgentDef is an execution boundary, not merely a provider-schema filter.
    // The child intentionally shares DynRegistry for allowed MCP/Skill tools;
    // cap dispatch to the exact filtered definitions so guessed or ToolSearch-
    // discovered names cannot reactivate a removed tool.
    var child_tool_policy = @import("context.zig").ToolSetExecutionPolicy{
        .definitions = effective_tool_defs,
        .parent = ctx.execution_policy,
    };
    const child_execution_policy = child_tool_policy.executionPolicy();

    // per-spawn overrides
    const max_turns_input = parseUintField(args, "max_turns") orelse 0;
    const max_turns: u32 = blk: {
        if (max_turns_input > 0) break :blk @intCast(max_turns_input);
        if (def_opt) |d| break :blk d.max_turns;
        break :blk 20;
    };

    // model override:Task 工具参数 > AgentDef.model > null(继承父)。
    // "inherit" / 空 / 缺失 → null;档位名(low/mid/high;兼容别名 haiku/sonnet/opus)
    // 查当前 provider 档位表,未配置的档位回退 inherit——绝不产出跨 provider 的
    // 硬编码模型 ID(issue #11);其余字符串视作显式模型名透传。档位可附带推理
    // 深度,优先级 AgentDef.effort > 档位 effort > inherit。
    const model_arg = util_json.topLevelStringField(args, "model");
    const model_selection = resolveModelSelection(
        ctx.model_tiers,
        model_arg,
        if (def_opt) |d| d.model else null,
    );
    const model_override = model_selection.model;
    const parent_provider = ctx.provider orelse api_client.?.provider();
    const child_effort = swarm_tools.resolveTeammateEffort(
        if (def_opt) |d| d.effort else null,
        model_selection,
        parent_provider.reasoningEffort(),
    );

    // subagent system prompt:def + 环境 + CLAUDE.md/git(Explore/Plan 跳过) + skills preload
    const preload_mod = @import("../agents/preload.zig");
    var sys_prompt: []const u8 = "";
    var sys_prompt_owned: ?[]u8 = null;
    defer if (sys_prompt_owned) |p| ctx.allocator.free(p);
    if (def_opt) |d| {
        const sp = try preload_mod.buildSubagentContext(ctx.allocator, d, .{
            .cwd = effective_cwd,
            .project_dir = effective_project_dir,
            .parent_model = ctx.parent_model,
            .session_id = ctx.session_id,
            .skills = ctx.skills,
            .skip_codebase_context = preload_mod.shouldSkipCodebaseContext(d.name),
            .abort = ctx.abort,
            // task#25:preload skill 注入 shell 走沙箱
            .env = ctx.childEnv().with(.{
                .cwd_abs = effective_cwd,
                .additional_dirs = effective_additional_dirs,
            }),
            .memory_dir = memory_dir,
            // def.tools 是意图白名单；真正可用集合还受父 arm/capability 与永久禁用集约束。
            .allowed_tool_names = if (d.tools.len > 0) effective_tool_names.? else null,
        });
        sys_prompt_owned = sp;
        sys_prompt = sp;
    } else {
        sys_prompt = "You are a subagent. Complete the task and return a concise summary.\n";
    }

    // Swarm 分支:给了 `name` → spawn 一个持久 teammate(而非一次性 subagent)。
    // 对齐 cc AgentTool 的 name+team_name 分支,但 metacodes 一 lead 一队(team 隐含在
    // SwarmContext),故只需 name 触发。
    if (util_json.topLevelStringField(args, "name")) |name_raw| {
        const sw = ctx.swarm orelse return error.SwarmUnavailable;
        if (!sw.is_lead) return error.NotTeamLead; // teammate 不 spawn teammate(扁平 roster)
        if (!sw.hasTeam()) return error.NoActiveTeam;
        const name = try util_json.unescapeString(name_raw, ctx.allocator);
        defer ctx.allocator.free(name);

        // Issue #277: under the host scheduler the runtime starts no teammate.
        // Record the request for the embedding Host to fulfil (it creates a
        // teammate Session), and tell the model it was requested. The lead
        // addresses the teammate once it has joined the roster.
        if (sw.scheduler == .host) {
            var name_buf: [64]u8 = undefined;
            const name_s = @import("../swarm/team.zig").sanitizeAgentName(name, &name_buf);
            if (name_s.len == 0) return error.BadName;
            try sw.requestSpawn(name_s, prompt, subagent_type_raw, if (child_effort) |e| @tagName(e) else null, model_override);
            return std.fmt.allocPrint(ctx.allocator, "{{\"teammate\":\"{s}\",\"backend\":\"host\",\"status\":\"requested\"}}", .{name_s});
        }
        if (sw.teammates == null) return error.NoActiveTeam; // lead 无 registry(不该发生)

        // SW6:进程外 backend(--teammate-mode process)→ fork+exec + worktree 隔离。
        if (sw.out_of_process) {
            const tp = @import("../swarm/teammate_process.zig");
            // worktree 路径 = {home}/.metacodes/worktrees/{team}-{name};repo = project_dir(git 根)。
            var name_buf: [64]u8 = undefined;
            const name_s = @import("../swarm/team.zig").sanitizeAgentName(name, &name_buf);
            var wt_buf: [std.fs.max_path_bytes]u8 = undefined;
            const wt: []const u8 = if (ctx.state_root.len > 0 and ctx.project_dir.len > 0)
                (std.fmt.bufPrint(&wt_buf, "{s}/worktrees/{s}-{s}", .{ ctx.state_root, sw.team_sanitized, name_s }) catch "")
            else
                "";
            // ctx.lsp 就是 lead 的 LSP 装配结果(--no-lsp → null),据此把逃生口带过进程边界。
            // **成立的前提**:这条路要 ctx.swarm 非 null,而 subagent 拿不到 swarm
            // (agent_loop.Options.swarm 注释:"null = 非 lead 上下文"),所以这里只可能是顶层
            // lead loop,ctx.lsp 忠实反映用户的开关。若将来把 lsp 透传进 subagent,这个等价
            // 关系就断了,得改用显式的配置字段。
            const task_effort: tp.TaskEffort = if (child_effort) |level| .{ .level = level } else if (model_override != null) .model_default else .lead;
            sw.repository_programs = try @import("../sandbox/filesystem.zig").repositoryPrograms(ctx);
            var shared_reason: ?[]u8 = null;
            defer if (shared_reason) |reason| sw.allocator.free(reason);
            const pid = tp.spawnTeammateProcess(sw, name, prompt, wt, if (wt.len > 0) "HEAD" else "", ctx.project_dir, ctx.session.asSlice(), ctx.abort, &tp.forkExecTeammate, ctx.lsp != null, .{ .model = model_override, .effort = task_effort, .sandboxed = ctx, .shared_directory_reason = if (@import("../sandbox/filesystem.zig").enabled(ctx)) &shared_reason else null }) catch |err| switch (err) {
                error.TaskModelNeedsLeadProvider => return @import("../core/tool_error.zig").errorToJson("InvalidModelForProcessTeammate", "cannot start a process teammate on model \"{s}\": the lead's route names no provider or endpoint (--provider, --base-url), so the model's name alone would pick the provider. Leave out `model`, or use an agent type without one, to run the teammate on the lead's model.", .{model_override.?}, ctx.allocator),
                else => return err,
            };
            const reason = shared_reason orelse return std.fmt.allocPrint(ctx.allocator, "{{\"teammate\":\"{s}\",\"pid\":{d},\"backend\":\"process\",\"status\":\"spawned\"}}", .{ name_s, pid });
            var process_out: std.Io.Writer.Allocating = .init(ctx.allocator);
            defer process_out.deinit();
            try process_out.writer.print("{{\"teammate\":\"{s}\",\"pid\":{d},\"backend\":\"process\",\"status\":\"spawned\",\"shares_working_directory\":true,\"worktree_error\":", .{ name_s, pid });
            try util_json.writeJsonString(&process_out.writer, reason);
            try process_out.writer.writeByte('}');
            return process_out.toOwnedSlice();
        }

        const reg = &sw.teammates.?; // ctx *const 浅层,pointee 可变,无需 @constCast
        const teammate_worktree = agent_worktree;
        const teammate_worktree_path: ?[]u8 = if (teammate_worktree) |wt| try ctx.allocator.dupe(u8, wt.path) else null;
        defer if (teammate_worktree_path) |path| ctx.allocator.free(path);
        if (teammate_worktree != null) worktree_moved = true; // spawnTeammate consume-on-call
        const entry = reg.spawnTeammate(.{
            .preview = ctx.preview,
            .name = name,
            .team = sw.team_sanitized,
            .prompt = prompt,
            .session = ctx.session,
            .system_prompt = sys_prompt,
            .tool_defs = effective_tool_defs,
            .permission_ctx = effective_perm,
            .agent_type = subagent_type_raw,
            .model_override = model_override,
            .env = ctx.childEnv().with(.{
                .cwd_abs = effective_cwd,
                .resolve_relative_paths = teammate_worktree != null or ctx.resolve_relative_paths,
                .additional_dirs = effective_additional_dirs,
            }),
            .reasoning_effort_override = child_effort,
            .perm_override = perm_override,
            .project_dir = effective_project_dir,
            .mcp_sessions = if (effective_mcp_sessions) |sessions| sessions.* else &.{},
            .worktree = teammate_worktree,
            .dyn_registry = ctx.dyn_registry,
            .resource_lease = ctx.resource_lease,
            .request_gate = ctx.request_gate,
            .host_services = if (ctx.host_services) |hs| hs.skillOnly() else null,
        }) catch |err| return err;
        var teammate_out: std.Io.Writer.Allocating = .init(ctx.allocator);
        defer teammate_out.deinit();
        try teammate_out.writer.writeAll("{\"teammate\":");
        try util_json.writeJsonString(&teammate_out.writer, entry.name);
        try teammate_out.writer.writeAll(",\"agent_id\":");
        try util_json.writeJsonString(&teammate_out.writer, entry.agent_id);
        try teammate_out.writer.writeAll(",\"status\":\"spawned\"");
        try writeModeNotice(&teammate_out.writer, mode_override.refused);
        if (teammate_worktree_path) |path| {
            try teammate_out.writer.writeAll(",\"worktree_path\":");
            try util_json.writeJsonString(&teammate_out.writer, path);
        }
        try teammate_out.writer.writeByte('}');
        return try teammate_out.toOwnedSlice();
    }

    // run_in_background:true → 不阻塞,spawn 后台线程,立即返回 agent-job-id。
    // 后续用 TaskOutput(agent_job_id) 轮询增量输出 / TaskStop(agent_job_id) 终止。
    if (bg) {
        const reg = ctx.agent_jobs orelse return error.AgentJobsUnavailable;
        var background_tool_defs_owned: ?[]@import("metacodes-ai").json.ToolDefinition = null;
        defer if (background_tool_defs_owned) |owned| ctx.allocator.free(owned);
        if (ctx.host_run) |host| {
            if (!host.background_host_tools) {
                var kept: std.ArrayList(@import("metacodes-ai").json.ToolDefinition) = .empty;
                errdefer kept.deinit(ctx.allocator);
                for (effective_tool_defs) |definition| {
                    if (host.hostMeta(definition.name) == null) try kept.append(ctx.allocator, definition);
                }
                background_tool_defs_owned = try kept.toOwnedSlice(ctx.allocator);
            }
        }
        const background_tool_defs = background_tool_defs_owned orelse effective_tool_defs;
        const background_worktree = agent_worktree;
        const background_worktree_path: ?[]u8 = if (background_worktree) |wt| try ctx.allocator.dupe(u8, wt.path) else null;
        defer if (background_worktree_path) |path| ctx.allocator.free(path);
        if (background_worktree != null) worktree_moved = true; // spawnBackground consume-on-call
        const job_id = try reg.spawnBackground(.{
            .prompt = prompt,
            .system_prompt = sys_prompt,
            .session = ctx.session,
            .tool_defs = background_tool_defs,
            .host_run = ctx.host_run,
            .permission_ctx = effective_perm,
            .agents = ctx.agents,
            .dyn_registry = ctx.dyn_registry,
            .resource_lease = ctx.resource_lease,
            .request_gate = ctx.request_gate,
            .skills = ctx.skills,
            .agent_depth = ctx.agent_depth + 1,
            .preview = ctx.preview,
            .max_turns = max_turns,
            .model_override = model_override,
            .env = ctx.childEnv().with(.{
                .cwd_abs = effective_cwd,
                .resolve_relative_paths = background_worktree != null or ctx.resolve_relative_paths,
                .additional_dirs = effective_additional_dirs,
            }),
            .reasoning_effort_override = child_effort,
            .overrides_override = if (def_opt) |d| d.overrides else null,
            .perm_override = perm_override,
            .project_dir = effective_project_dir,
            .parent_model = ctx.parent_model,
            // desc = 纯描述(进度树行 `├ <desc>`);agent_type 单独传(标题按 type 分组)。
            // 无 description 时退回纯 type 作描述。
            .desc = util_json.topLevelStringField(args, "description") orelse subagent_type_raw,
            .agent_type = subagent_type_raw,
            // subagent 只接 skill 激活(skillOnly 投影:不碰父 worktree 栈/ToolSearch 集)。
            .host_services = if (ctx.host_services) |hs| hs.skillOnly() else null,

            .mcp_sessions = if (effective_mcp_sessions) |sessions| sessions.* else &.{},
            .worktree = background_worktree,
        });
        // U6 A2:父 session 广播"后台 agent 起了"(spawned)。后台 done 在 job 线程晚发,
        // 不在此站点(存量债 task#18:cross-thread done → 走 snapshotJobs 轮询或 web journal)。
        if (ctx.event_reporter) |r| r.agentLifecycle(.{ .spawned = .{
            .id = job_id,
            .agent_type = subagent_type_raw,
            .desc = util_json.topLevelStringField(args, "description") orelse subagent_type_raw,
            .foreground = false,
        } });
        if (def_opt) |d| if (d.overrides) |o| {
            if (reg.makeProviderFor(model_override)) |owned_bg| {
                var prov_bg = owned_bg;
                defer prov_bg.deinit();
                emitUnsentOverridesNotice(ctx, prov_bg.provider().unsentOverrides(o));
            } else |_| {}
        };
        var background_out: std.Io.Writer.Allocating = .init(ctx.allocator);
        defer background_out.deinit();
        try background_out.writer.writeAll("{\"agent_job_id\":");
        try util_json.writeJsonString(&background_out.writer, job_id);
        try background_out.writer.writeAll(",\"status\":\"running\",\"subagent_type\":");
        try util_json.writeJsonString(&background_out.writer, subagent_type_raw);
        try writeModeNotice(&background_out.writer, mode_override.refused);
        if (background_worktree_path) |path| {
            try background_out.writer.writeAll(",\"worktree_path\":");
            try util_json.writeJsonString(&background_out.writer, path);
        }
        try background_out.writer.writeByte('}');
        return try background_out.toOwnedSlice();
    }

    // 同步路径:注册前台进度 entry(供进度树实时显示),并发安全靠 per-call client。
    // desc(纯描述,不带 "type: " 前缀)给进度树行;agent_type 给标题分组。
    const fg_desc = util_json.topLevelStringField(args, "description") orelse subagent_type_raw;
    var fg_entry: ?*@import("../core/agent_job_registry.zig").JobEntry = null;
    if (ctx.agent_jobs) |reg| {
        fg_entry = reg.registerForegroundForSession(subagent_type_raw, fg_desc, prompt, ctx.session);
    }
    // U6 A2:父 session 广播"前台 agent 起了"(spawned)。同步路径 → done 在本函数末发。
    if (ctx.event_reporter) |r| r.agentLifecycle(.{ .spawned = .{
        .id = if (fg_entry) |e| e.idSlice() else "",
        .agent_type = subagent_type_raw,
        .desc = fg_desc,
        .foreground = true,
    } });
    // **U6 F1(review MINOR)**:前台 spawn/run **失败**也必须发 done——否则 spawned 已发但
    // execute 提前 error 返回,SSE 客户端永久卡"running"(entry 又被下方 defer 移除,/state 也
    // 对不上)。errdefer 只在 error 路径 fire;成功路径由 done_emitted 抑制(防与正常 done 双发)。
    var done_emitted = false;
    errdefer if (!done_emitted) {
        if (ctx.event_reporter) |r| r.agentLifecycle(.{ .done = .{
            .id = if (fg_entry) |e| e.idSlice() else "",
            .state = "failed",
            .turns = 0,
            .tool_calls = 0,
            .tokens = 0,
        } });
    };
    // 父轮把 Region 1 进度树视为 transient:tool_result 返回后移除该前台 entry。
    defer if (fg_entry) |e| {
        if (ctx.agent_jobs) |reg| reg.removeForeground(e);
    };

    // per-call client:并发同步 Task(executeSlots 把多个 Task 放 worker 线程)各用独立
    // Client,绝不跨线程共享 ctx.api_client 的 http.Client。无 registry(headless)则退回
    // ctx.api_client(headless 无 TUI,串行可接受)。
    // P0.5:per-call **OwnedProvider**(据 parent provider_kind 造对应具体 client)→ 子 agent 继承
    // 父 provider(不再一律 Anthropic)。无 registry(headless)退回 ctx 的 Anthropic client。
    const pf = @import("metacodes-ai").api.provider_factory;
    var owned_prov: ?pf.OwnedProvider = null;
    defer if (owned_prov) |*o| o.deinit();
    if (ctx.agent_jobs) |reg| {
        // slotSafe 只在 agent_jobs 非空时把同步 Task 标成可并发；因此独立 client
        // 是 correctness 前提，不是 best-effort 优化。创建失败必须让本 slot 失败，
        // 不能退回共享 http.Client 制造数据竞争。
        owned_prov = try reg.makeProviderFor(model_override);
    }
    const call_prov: @import("metacodes-ai").api.provider.Provider =
        if (owned_prov) |*o| o.provider() else (ctx.provider orelse api_client.?.provider());
    if (def_opt) |d| if (d.overrides) |o| {
        emitUnsentOverridesNotice(ctx, call_prov.unsentOverrides(o));
    };
    const call_anthropic: ?*@import("metacodes-ai").client.Client =
        if (owned_prov) |*o| o.webSearchClient() else api_client;

    // L1:前台进度/token/流式 text 走 JobEntry backend(取代旧 progress_reporter/usage_sink
    // 两通道)。无 fg_entry(无 registry/headless)→ null-writer backend(丢弃流式输出)。
    // 单一 spawnAgentSink 调用 + 单一 SpawnOptions(避免两份字段漂移)。
    var null_wb = @import("../core/writer_backend.zig").WriterBackend.initNull();
    const be: @import("metacodes-guard").core.protocol.ui_backend.UiBackend =
        if (fg_entry) |e| e.backend() else null_wb.backend();
    // **allocator 一致铁律**:spawnAgentSink 的 allocator 必须与 call_prov 的 allocator 一致 ——
    // provider 的流式事件(tool_use/text)所有权转移进 subagent 的 agent_loop,不一致 → Invalid free
    // (后台路径已用 GPA panic 实测过同款机制)。owned_prov 用 c_allocator(见 registry.makeProvider),
    // 故这里也用 c_allocator;它还顺带线程安全(并发前台 Task 在 worker 线程跑)。final_text 后面
    // serializeString 拷进 ctx.allocator 的输出 JSON(拷贝非转移),result.deinit 用 c_allocator 释放,一致。
    const call_allocator: std.mem.Allocator = if (owned_prov != null) std.heap.c_allocator else ctx.allocator;
    const result = try subagent.spawnAgentSink(
        call_allocator,
        call_prov,
        call_anthropic,
        tool_defs, // 父 tool_defs (override 通过 SpawnOptions 传)
        &effective_perm,
        ctx.abort,
        prompt,
        .{
            .max_turns = max_turns,
            .session = ctx.session,
            .system_prompt = sys_prompt,
            .agent_depth = ctx.agent_depth + 1,
            .preview = ctx.preview,
            .dyn_registry = ctx.dyn_registry,
            .resource_lease = ctx.resource_lease,
            .request_gate = ctx.request_gate,
            .tool_defs_override = if (filtered_owned != null or ceiling_owned != null) effective_tool_defs else null,
            .skills_set = ctx.skills,
            .tool_dispatcher = ctx.tool_dispatcher,
            .host_run = ctx.host_run,
            .execution_policy = child_execution_policy,
            .tool_observer = ctx.tool_observer,
            .execution_boundary = ctx.execution_boundary,
            .project_rule_gate = ctx.project_rule_gate,
            .permission_mode_override = perm_override,
            .model_override = model_override,
            .env = ctx.childEnv().with(.{
                .cwd_abs = effective_cwd,
                .resolve_relative_paths = agent_worktree != null or ctx.resolve_relative_paths,
                .additional_dirs = effective_additional_dirs,
            }),
            .reasoning_effort_override = child_effort,
            .overrides_override = if (def_opt) |d| d.overrides else null,
            .host_services = if (ctx.host_services) |hs| hs.skillOnly() else null,
            .project_dir = effective_project_dir,

            .mcp_sessions = effective_mcp_sessions,
            .mcp_unavailable = ctx.mcp_unavailable,
            .mcp_late = ctx.mcp_late,
        },
        &be,
    );
    defer result.deinit();

    // 同步 worktree 由当前调用持有：agent 结束后立即判定是否保留。路径要在外层 defer
    // deinit 之前写进 tool_result，供父 agent 验收或继续处理有变化的 worktree。
    var worktree_kept = false;
    var worktree_cleanup_complete = false;
    const worktree_path = if (agent_worktree) |*wt| blk: {
        worktree_kept = wt.finalize(ctx.abort);
        worktree_cleanup_complete = wt.cleanup_complete orelse false;
        break :blk wt.path;
    } else "";

    // 标记前台 entry 完成(终值),removeForeground 由上面的 defer 兜底。
    var fg_tokens: u64 = 0;
    if (fg_entry) |e| {
        if (ctx.agent_jobs) |reg| reg.finishForeground(e, result.turns, result.tool_calls, result.stop_reason);
        e.lockPublic();
        fg_tokens = e.tokens;
        e.unlockPublic();
    }

    // U6 A2:前台 agent 结束 → done(同步路径,本站点即终态,threading 与 spawned 同)。
    if (ctx.event_reporter) |r| r.agentLifecycle(.{ .done = .{
        .id = if (fg_entry) |e| e.idSlice() else "",
        .state = @tagName(result.stop_reason),
        .turns = result.turns,
        .tool_calls = result.tool_calls,
        .tokens = fg_tokens,
    } });
    done_emitted = true; // U6 F1:正常 done 已发 → 抑制 errdefer 的失败兜底 done(防双发)

    // 输出 JSON
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(ctx.allocator);
    try out.appendSlice(ctx.allocator, "{\"subagent_type\":");
    try util_json.serializeString(if (def_opt) |d| d.name else "general-purpose", &out, ctx.allocator);
    try out.appendSlice(ctx.allocator, ",\"final_text\":");
    try util_json.serializeString(result.final_text, &out, ctx.allocator);
    try out.appendSlice(ctx.allocator, ",\"stop_reason\":\"");
    try out.appendSlice(ctx.allocator, @tagName(result.stop_reason));
    const numeric_tail = try std.fmt.allocPrint(
        ctx.allocator,
        "\",\"turns\":{d},\"tool_calls\":{d},\"tokens\":{d}",
        .{ result.turns, result.tool_calls, fg_tokens },
    );
    defer ctx.allocator.free(numeric_tail);
    try out.appendSlice(ctx.allocator, numeric_tail);
    if (mode_override.refused) |refused| {
        try out.appendSlice(ctx.allocator, ",\"permission_mode_notice\":");
        try util_json.serializeString(modeNotice(refused), &out, ctx.allocator);
    }
    if (agent_worktree != null) {
        try out.appendSlice(ctx.allocator, ",\"worktree_path\":");
        try util_json.serializeString(worktree_path, &out, ctx.allocator);
        try out.appendSlice(ctx.allocator, ",\"worktree_kept\":");
        try out.appendSlice(ctx.allocator, if (worktree_kept) "true" else "false");
        try out.appendSlice(ctx.allocator, ",\"worktree_cleanup_complete\":");
        try out.appendSlice(ctx.allocator, if (worktree_cleanup_complete) "true" else "false");
    }
    try out.append(ctx.allocator, '}');
    return try out.toOwnedSlice(ctx.allocator);
}

pub fn mapPermissionMode(mode: @import("../agents/def.zig").PermissionMode) @import("metacodes-ai").types.PermissionMode {
    return switch (mode) {
        .default => .default,
        .acceptEdits => .accept_edits,
        .auto => .auto,
        .dontAsk => .dont_ask,
        .bypassPermissions => .bypass_permissions,
    };
}

/// The permission mode a spawn gives its child for an AgentDef's `permissionMode`
/// (a Task subagent, background job or in-process teammate, or a forked Skill
/// bound to that agent).
pub const ModeOverride = struct {
    /// null = no `permissionMode`: the child inherits the parent's mode.
    mode: ?@import("metacodes-ai").types.PermissionMode = null,
    /// The `permissionMode` the parent's settings disable, which was not applied.
    refused: ?@import("../agents/def.zig").PermissionMode = null,
};

/// Resolve an AgentDef's `permissionMode` against the parent's settings. A mode the
/// settings disable (`disableBypassPermissionsMode`, `disableAutoMode`;
/// PermissionContext.modeAllowed) is not applied: the child runs as `default` —
/// what the decision-time backstop (permission/decision.zig effectiveMode) would
/// make of it anyway — and one warning is logged for this spawn. The caller
/// reports `refused` where the parent can see it (modeNotice).
pub fn resolvePermissionMode(
    perm: *const @import("metacodes-guard").permission_root.PermissionContext,
    agent_name: []const u8,
    requested: ?@import("../agents/def.zig").PermissionMode,
) ModeOverride {
    const def_mode = requested orelse return .{};
    const mode = mapPermissionMode(def_mode);
    if (perm.modeAllowed(mode)) return .{ .mode = mode };
    @import("metacodes-base").util.log.warn(
        "agent",
        "subagent '{s}': permissionMode {s} is disabled by settings; it runs as default",
        .{ agent_name, @tagName(def_mode) },
    );
    return .{ .mode = .default, .refused = def_mode };
}

/// What the parent is told about a refused `permissionMode` (the Task result's
/// `permission_mode_notice`, the forked Skill's result).
pub fn modeNotice(refused: @import("../agents/def.zig").PermissionMode) []const u8 {
    return switch (refused) {
        inline else => |tag| "permissionMode " ++ @tagName(tag) ++ " is disabled by settings; the subagent runs as default",
    };
}

/// `,"permission_mode_notice":"..."` when the spawn refused the AgentDef's mode.
fn writeModeNotice(writer: *std.Io.Writer, refused: ?@import("../agents/def.zig").PermissionMode) !void {
    const mode = refused orelse return;
    try writer.writeAll(",\"permission_mode_notice\":");
    try util_json.writeJsonString(writer, modeNotice(mode));
}

/// 结果为 borrowed 引用,不分配(借档位表 / def.model / args 的字符串内存)。
/// pub:skills/cli_adapter.zig 的 fork 分支与 /model 路径复用同一档位语义。
pub const ModelSelection = model_tiers_mod.Resolved;

/// Task model 参数 / AgentDef.model → {model 覆盖, 档位 effort}。纯函数直测。
/// 档位名查表(未配置 → inherit);显式模型名透传;"inherit"/空 → 全 inherit。
pub fn resolveModelSelection(
    tiers: ?*const model_tiers_mod.ProviderTiers,
    model_arg: ?[]const u8,
    def_model: ?[]const u8,
) ModelSelection {
    if (model_arg) |m| if (m.len > 0 and !std.mem.eql(u8, m, "inherit"))
        return model_tiers_mod.resolveName(tiers, m);
    if (def_model) |m| if (m.len > 0 and !std.mem.eql(u8, m, "inherit"))
        return model_tiers_mod.resolveName(tiers, m);
    return .{ .model = null, .effort = null };
}

fn parseUintField(data: []const u8, field: []const u8) ?u64 {
    var buf: [128]u8 = undefined;
    if (field.len > 100) return null;
    buf[0] = '"';
    @memcpy(buf[1..][0..field.len], field);
    buf[1 + field.len] = '"';
    buf[2 + field.len] = ':';
    const pat = buf[0 .. 3 + field.len];
    const idx = std.mem.indexOf(u8, data, pat) orelse return null;
    var p = idx + pat.len;
    while (p < data.len and (data[p] == ' ' or data[p] == '\t')) : (p += 1) {}
    var e = p;
    while (e < data.len and data[e] >= '0' and data[e] <= '9') : (e += 1) {}
    if (e == p) return null;
    return std.fmt.parseInt(u64, data[p..e], 10) catch null;
}

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;

test "Task without deps returns AgentUnavailable" {
    const ctx = ToolContext{ .allocator = testing.allocator };
    try testing.expectError(error.AgentUnavailable, execute(&ctx, "{\"prompt\":\"hi\"}"));
}

test "Task depth guard rejects at MAX" {
    const ctx = ToolContext{
        .allocator = testing.allocator,
        .agent_depth = MAX_AGENT_DEPTH,
    };
    try testing.expectError(error.AgentDepthExceeded, execute(&ctx, "{\"prompt\":\"hi\"}"));
}

test "active project rules reject detached Agent before provider or worker side effects" {
    const GateProbe = struct {
        fn pre(_: *anyopaque, _: @import("project_rule_gate.zig").PreSignal) @import("project_rule_gate.zig").PreResult {
            return .admit;
        }
        fn post(_: *anyopaque, _: @import("project_rule_gate.zig").PostSignal) @import("project_rule_gate.zig").Result {
            return .admit;
        }
    };
    var marker: u8 = 0;
    const ctx = ToolContext{
        .allocator = testing.allocator,
        .project_rule_gate = .{
            .ctx = @ptrCast(&marker),
            .preFn = GateProbe.pre,
            .postFn = GateProbe.post,
        },
    };
    try testing.expectError(
        error.ProjectRulesRequireSynchronousAgent,
        execute(&ctx, "{\"prompt\":\"hi\",\"run_in_background\":true}"),
    );
    try testing.expectError(
        error.ProjectRulesRequireSynchronousAgent,
        execute(&ctx, "{\"prompt\":\"hi\",\"name\":\"worker\"}"),
    );
}

test "resolveModelSelection: 参数 > def;档位查表;未配置档位与 inherit 全回退" {
    var tiers = model_tiers_mod.ProviderTiers{};
    tiers.low = .{ .model = @constCast("cheap-model"), .effort = .medium };

    // Task 参数优先于 def;档位命中带回 model+effort。
    const arg_wins = resolveModelSelection(&tiers, "low", "some-def-model");
    try testing.expectEqualStrings("cheap-model", arg_wins.model.?);
    try testing.expectEqual(@import("metacodes-ai").types.ReasoningEffort.medium, arg_wins.effort.?);

    // def 的兼容别名 haiku → low 档;显式全名透传且无档位 effort。
    const def_alias = resolveModelSelection(&tiers, null, "haiku");
    try testing.expectEqualStrings("cheap-model", def_alias.model.?);
    const explicit = resolveModelSelection(&tiers, null, "gpt-5.6-sol");
    try testing.expectEqualStrings("gpt-5.6-sol", explicit.model.?);
    try testing.expect(explicit.effort == null);

    // 未配置档位(mid)与 "inherit"/null:全 inherit——绝不回退硬编码模型 ID。
    const unconfigured = resolveModelSelection(&tiers, "mid", null);
    try testing.expect(unconfigured.model == null and unconfigured.effort == null);
    const inherit = resolveModelSelection(&tiers, "inherit", "inherit");
    try testing.expect(inherit.model == null and inherit.effort == null);
    const no_table = resolveModelSelection(null, "opus", null);
    try testing.expect(no_table.model == null and no_table.effort == null);
}

test "resolvePermissionMode: a mode the parent's settings disable becomes default and is reported" {
    const permission = @import("metacodes-guard").permission_root;
    const settings_mod = @import("metacodes-guard").permission.settings;
    const no_rules: []const settings_mod.Rule = &.{};
    const layers = [_]settings_mod.Layer{
        .{ .source = .managed, .allow = no_rules, .ask = no_rules, .deny = no_rules, .disable_bypass_permissions_mode = true, .disable_auto_mode = true },
    };
    const disabling = settings_mod.MergedSettings{ .layers = &layers, .allocator = testing.allocator };
    var perm = permission.createContext(.default, testing.allocator);
    perm.settings = &disabling;

    try testing.expectEqual(ModeOverride{}, resolvePermissionMode(&perm, "a", null));
    const refused = resolvePermissionMode(&perm, "a", .bypassPermissions);
    try testing.expectEqual(@as(?@import("metacodes-ai").types.PermissionMode, .default), refused.mode);
    try testing.expectEqual(@as(?@import("../agents/def.zig").PermissionMode, .bypassPermissions), refused.refused);
    try testing.expectEqual(@as(?@import("../agents/def.zig").PermissionMode, .auto), resolvePermissionMode(&perm, "a", .auto).refused);
    const edits = resolvePermissionMode(&perm, "a", .acceptEdits);
    try testing.expectEqual(@as(?@import("metacodes-ai").types.PermissionMode, .accept_edits), edits.mode);
    try testing.expect(edits.refused == null);
    try testing.expectEqualStrings(
        "permissionMode bypassPermissions is disabled by settings; the subagent runs as default",
        modeNotice(.bypassPermissions),
    );

    // Twin: no settings → applied as asked.
    perm.settings = null;
    const applied = resolvePermissionMode(&perm, "a", .bypassPermissions);
    try testing.expectEqual(@as(?@import("metacodes-ai").types.PermissionMode, .bypass_permissions), applied.mode);
    try testing.expect(applied.refused == null);
}

const OverrideFields = @import("metacodes-ai").api.request_overrides.OverrideFields;

fn formatUnsentOverridesWarning(buf: []u8, unsent: OverrideFields) ?[]const u8 {
    if (unsent.isEmpty()) return null;
    var pos: usize = 0;
    const Append = struct {
        fn slice(out: []u8, cursor: *usize, text: []const u8) bool {
            if (cursor.* + text.len > out.len) return false;
            @memcpy(out[cursor.* .. cursor.* + text.len], text);
            cursor.* += text.len;
            return true;
        }
    };
    if (!Append.slice(buf, &pos, "subagent request overrides not sent on this provider/model: ")) return null;
    var wrote_any = false;
    inline for (comptime std.meta.tags(OverrideFields.Field)) |field| {
        if (unsent.has(field)) {
            if (wrote_any) {
                if (!Append.slice(buf, &pos, ", ")) return null;
            }
            if (!Append.slice(buf, &pos, @tagName(field))) return null;
            wrote_any = true;
        }
    }
    return buf[0..pos];
}

pub fn emitUnsentOverridesNotice(ctx: *const ToolContext, unsent: OverrideFields) void {
    const reporter = ctx.event_reporter orelse return;
    var buf: [256]u8 = undefined;
    const notice = formatUnsentOverridesWarning(&buf, unsent) orelse return;
    _ = reporter.notify(notice);
}

test "parseUintField extracts max_turns" {
    try testing.expect(parseUintField("{\"max_turns\":42}", "max_turns").? == 42);
    try testing.expect(parseUintField("{\"max_turns\": 7 }", "max_turns").? == 7);
    try testing.expect(parseUintField("{}", "max_turns") == null);
}

test "emitUnsentOverridesNotice forwards unsent subagent fields to parent reporter" {
    const Rec = struct {
        buf: [256]u8 = undefined,
        len: usize = 0,
        calls: usize = 0,
        fn agentFn(_: *anyopaque, _: @import("metacodes-guard").core.protocol.ui_event.AgentLifecycle) void {}
        fn tasksFn(_: *anyopaque, _: @import("metacodes-guard").core.protocol.ui_event.TasksChanged) void {}
        fn notifyFn(raw: *anyopaque, message: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            const n = @min(message.len, self.buf.len);
            @memcpy(self.buf[0..n], message[0..n]);
            self.len = n;
        }
    };
    var rec = Rec{};
    var ctx = ToolContext.simple(testing.allocator);
    ctx.event_reporter = .{
        .ctx = @ptrCast(&rec),
        .agentFn = &Rec.agentFn,
        .tasksFn = &Rec.tasksFn,
        .notificationFn = &Rec.notifyFn,
    };
    emitUnsentOverridesNotice(&ctx, .{});
    try testing.expectEqual(@as(usize, 0), rec.calls);
    emitUnsentOverridesNotice(&ctx, .{ .top_p = true, .temperature = true });
    try testing.expectEqual(@as(usize, 1), rec.calls);
    try testing.expectEqualStrings(
        "subagent request overrides not sent on this provider/model: temperature, top_p",
        rec.buf[0..rec.len],
    );
}
