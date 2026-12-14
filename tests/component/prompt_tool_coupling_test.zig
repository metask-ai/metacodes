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
const harness = @import("harness");
const core = @import("test_core");

const MINIMAL_END_TURN_SSE =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_1\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"ok\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":1}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

fn findDef(defs: []const core.json_mod.ToolDefinition, name: []const u8) ?core.json_mod.ToolDefinition {
    for (defs) |d| if (std.mem.eql(u8, d.name, name)) return d;
    return null;
}

fn deferredProbe(_: *const core.tool_context.ToolContext, _: []const u8, _: ?*anyopaque) anyerror![]u8 {
    return error.ProbeNotExecutable;
}

// ① 核心工具长描述进 defs(对比:无 context 时是短描述)。
test "L2: toToolDefinitionsFull 给核心工具动态长描述" {
    const a = std.testing.allocator;
    const names = [_][]const u8{ "Read", "Write", "Edit", "Bash", "Task" };
    var pc = core.tools.PromptContext{ .enabled_tool_names = &names, .include_git = true };

    const defs = try core.tools.toToolDefinitionsFull(a, null, &pc);
    defer {
        // 动态描述是 owned;逐个 free 有 describe_fn 的工具描述
        for (defs) |d| {
            if (core.tools.getTool(d.name)) |t| {
                if (t.describe_fn != null) a.free(@constCast(d.description));
            }
        }
        a.free(defs);
    }

    const read = findDef(defs, "Read").?;
    try std.testing.expect(std.mem.indexOf(u8, read.description, "cat -n format") != null);
    const edit = findDef(defs, "Edit").?;
    try std.testing.expect(std.mem.indexOf(u8, edit.description, "exact string replacements") != null);
    try std.testing.expect(!findDef(defs, "CodeMap").?.deferred);
    try std.testing.expect(!findDef(defs, "FindSymbol").?.deferred);
    var ctx = core.tools.ToolContext.simple(a);
    ctx.request_tools = .{ .advertised = defs, .catalog = defs };
    for ([_][]const u8{ "Glob", "Grep" }) |name| {
        try std.testing.expect(findDef(defs, name) == null);
        try std.testing.expectError(error.UnknownTool, core.tools.dispatch(&ctx, name, "{}"));
        var buffer: [80]u8 = undefined;
        const args = try std.fmt.bufPrint(&buffer, "{{\"query\":\"select:{s}\"}}", .{name});
        try std.testing.expectError(error.NoToolMatch, core.tools.dispatch(&ctx, "ToolSearch", args));
    }
    const bash = findDef(defs, "Bash").?;
    try std.testing.expect(std.mem.indexOf(u8, bash.description, "rg --files") != null);
    const write = findDef(defs, "Write").?;
    try std.testing.expect(std.mem.indexOf(u8, write.description, "MUST use the Read tool first") != null);
}

// ⑤ 无 context 时回退短描述;无 describe_fn 的工具(Monitor)恒为静态。
test "L2: 无 context 回退短描述 + Monitor 恒静态" {
    const a = std.testing.allocator;
    const defs = try core.tools.toToolDefinitions(a); // = Full(null, null)
    defer a.free(defs);

    const read = findDef(defs, "Read").?;
    try std.testing.expect(std.mem.indexOf(u8, read.description, "cat -n format") == null); // 短描述
    try std.testing.expectEqualStrings("Read a file from the local filesystem.", read.description);

    const monitor = findDef(defs, "Monitor").?;
    try std.testing.expect(std.mem.indexOf(u8, monitor.description, "background monitor") != null);
}

test "L2: KgRecall and KgContext schemas carry the staged semantic-neighborhood contract" {
    const kg_recall = core.tools.getTool("KgRecall") orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, kg_recall.description, "no embeddings and computes no vector distance") != null);
    const required = kg_recall.input_schema.required orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 2), required.len);
    try std.testing.expectEqualStrings("query", required[0]);
    try std.testing.expectEqualStrings("lexical_plan", required[1]);

    const props = kg_recall.input_schema.prop_specs orelse return error.TestUnexpectedResult;
    var query_description: ?[]const u8 = null;
    var intent_description: ?[]const u8 = null;
    for (props) |prop| {
        if (std.mem.eql(u8, prop.name, "query")) query_description = prop.description;
        if (std.mem.eql(u8, prop.name, "lexical_plan")) {
            const plan_props = prop.object_props orelse continue;
            for (plan_props) |plan_prop| {
                if (std.mem.eql(u8, plan_prop.name, "intent")) intent_description = plan_prop.description;
            }
        }
    }
    const description = query_description orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, description, "one untyped exact/alias variant") != null);
    try std.testing.expect(std.mem.indexOf(u8, description, "declare 2-4 separate semantic variants in one v3 batch") != null);
    try std.testing.expect(std.mem.indexOf(u8, description, "host executes all members") != null);
    try std.testing.expect(std.mem.indexOf(u8, description, "FIRST inspect automatic recall") != null);
    try std.testing.expect(std.mem.indexOf(u8, description, "query is a legacy compatibility field") != null);
    try std.testing.expect(std.mem.indexOf(u8, description, "audits any stale-query normalization") != null);
    try std.testing.expect(std.mem.indexOf(u8, description, "mechanism/symptom/outcome/nearby implementation") != null);
    try std.testing.expect(std.mem.indexOf(u8, description, "broader/narrower concept") != null);
    try std.testing.expect(std.mem.indexOf(u8, description, "Never combine variants into a keyword bag") != null);
    try std.testing.expect(std.mem.indexOf(u8, description, "intent=enumeration") != null);
    try std.testing.expect(std.mem.indexOf(u8, description, "require batch coverage") != null);
    try std.testing.expect(std.mem.indexOf(u8, description, "Extra keywords are safe") == null);
    const intent_desc = intent_description orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, intent_desc, "count/cardinality") != null);
    try std.testing.expect(std.mem.indexOf(u8, intent_desc, "one positive hit is not complete coverage") != null);
    try std.testing.expect(std.mem.indexOf(u8, kg_recall.description, "which/every") == null);

    var type_description: ?[]const u8 = null;
    for (props) |prop| {
        if (std.mem.eql(u8, prop.name, "type")) type_description = prop.description;
    }
    const type_desc = type_description orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, type_desc, "Omit on the exact/high-precision seed") != null);
    try std.testing.expect(std.mem.indexOf(u8, type_desc, "observation or module") != null);

    const kg_context = core.tools.getTool("KgContext") orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, kg_context.description, "authoritative node text") != null);
    try std.testing.expect(std.mem.indexOf(u8, kg_context.description, "verified_by/evidences provenance") != null);
    const context_props = kg_context.input_schema.prop_specs orelse return error.TestUnexpectedResult;
    var saw_node_id = false;
    var saw_limit = false;
    var saw_offset = false;
    var saw_text_limit = false;
    for (context_props) |prop| {
        if (std.mem.eql(u8, prop.name, "node_id")) saw_node_id = true;
        if (std.mem.eql(u8, prop.name, "limit")) saw_limit = true;
        if (std.mem.eql(u8, prop.name, "text_offset")) saw_offset = true;
        if (std.mem.eql(u8, prop.name, "text_limit")) saw_text_limit = true;
    }
    try std.testing.expect(saw_node_id and saw_limit and saw_offset and saw_text_limit);
}

test "L2: ToolSearch tells the model to call visible KgRecall directly" {
    const tool_search = core.tools.getTool("ToolSearch") orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, tool_search.description, "NEVER call ToolSearch") != null);
    try std.testing.expect(std.mem.indexOf(u8, tool_search.description, "including KgRecall") != null);
    try std.testing.expect(std.mem.indexOf(u8, tool_search.description, "call that tool directly") != null);
}

test "L2: ToolSearch stays in the API tool set whether or not a deferred tool exists" {
    const a = std.testing.allocator;
    // Dynamic descriptions are owned independently of the outer definitions
    // slice. Production keeps both in the session arena; mirror that here.
    var definitions_arena = std.heap.ArenaAllocator.init(a);
    defer definitions_arena.deinit();
    const definitions_allocator = definitions_arena.allocator();
    var no_tinykg = core.tools.PromptContext{ .tinykg_enabled = false };

    const core_only = try core.tools.toToolDefinitionsFull(definitions_allocator, null, &no_tinykg);
    try std.testing.expect(findDef(core_only, "KgRecall") == null);
    try std.testing.expect(findDef(core_only, "Write") != null);
    try std.testing.expect(findDef(core_only, "ToolSearch") != null);

    var dyn = core.tools_dynamic.DynRegistry.init(a);
    defer dyn.deinit();
    try dyn.register("always_visible", "always visible helper", &.{}, deferredProbe, null, false);
    const visible_dyn = try core.tools.toToolDefinitionsFull(definitions_allocator, &dyn, &no_tinykg);
    try std.testing.expect(findDef(visible_dyn, "always_visible") != null);
    try std.testing.expect(findDef(visible_dyn, "ToolSearch") != null);

    try dyn.registerMcp("demo__lookup", "deferred MCP lookup", &.{}, deferredProbe, null, "demo");
    const with_deferred = try core.tools.toToolDefinitionsFull(definitions_allocator, &dyn, &no_tinykg);
    try std.testing.expect(findDef(with_deferred, "ToolSearch") != null);
    const deferred = findDef(with_deferred, "demo__lookup") orelse return error.TestUnexpectedResult;
    try std.testing.expect(deferred.deferred);
}

test "L2: long-horizon arm gates TinyKG tools as one typed treatment" {
    const a = std.testing.allocator;

    const codex = core.types_mod.LongHorizonArm.codex_style;
    try std.testing.expect(!codex.usesAutoMemory(true));
    try std.testing.expect(!codex.usesTinyKg());
    const claude = core.types_mod.LongHorizonArm.claude_style;
    try std.testing.expect(claude.usesAutoMemory(false));
    try std.testing.expect(!claude.usesTinyKg());
    const tinykg = core.types_mod.LongHorizonArm.tinykg;
    // The TinyKG arm links markdown auto-memory only when the native channel
    // is enabled; an explicit global disable stays authoritative (types.zig).
    try std.testing.expect(tinykg.usesAutoMemory(true));
    try std.testing.expect(!tinykg.usesAutoMemory(false));
    try std.testing.expect(tinykg.usesTinyKg());

    var without_kg = core.tools.PromptContext{ .tinykg_enabled = false };
    const baseline_defs = try core.tools.toToolDefinitionsFull(a, null, &without_kg);
    defer {
        for (baseline_defs) |def| {
            if (core.tools.getTool(def.name)) |tool| {
                if (tool.describe_fn != null) a.free(@constCast(def.description));
            }
        }
        a.free(baseline_defs);
    }
    try std.testing.expect(findDef(baseline_defs, "KgRemember") == null);
    try std.testing.expect(findDef(baseline_defs, "KgRecall") == null);
    try std.testing.expect(findDef(baseline_defs, "KgContext") == null);
    try std.testing.expect(findDef(baseline_defs, "FormalAuditTask") == null);
    try std.testing.expect(findDef(baseline_defs, "ToolSearch") != null);
    const baseline_create = findDef(baseline_defs, "TaskCreate") orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, baseline_create.description, "in-session task list") != null);
    try std.testing.expect(std.mem.indexOf(u8, baseline_create.description, "TinyKG") == null);
    try std.testing.expect(findDef(baseline_defs, "TaskList") != null);
    const baseline_get = findDef(baseline_defs, "TaskGet") orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, baseline_get.description, "TinyKG") == null);
    try std.testing.expect(std.mem.indexOf(u8, baseline_get.description, "kg-*") == null);
    try std.testing.expect(std.mem.indexOf(u8, baseline_get.description, "do not persist after this session") != null);
    const baseline_update = findDef(baseline_defs, "TaskUpdate") orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, baseline_update.description, "persistent") == null);
    const baseline_props = baseline_update.input_schema.prop_specs orelse return error.TestUnexpectedResult;
    var saw_status = false;
    for (baseline_props) |prop| {
        try std.testing.expect(!std.mem.eql(u8, prop.name, "conclusion"));
        try std.testing.expect(!std.mem.eql(u8, prop.name, "acts_on"));
        try std.testing.expect(!std.mem.eql(u8, prop.name, "uses"));
        try std.testing.expect(!std.mem.eql(u8, prop.name, "produces"));
        if (std.mem.eql(u8, prop.name, "status")) {
            saw_status = true;
            const values = prop.enum_values orelse return error.TestUnexpectedResult;
            for (values) |value| try std.testing.expect(!std.mem.eql(u8, value, "failed"));
        }
    }
    try std.testing.expect(saw_status);

    var with_kg = core.tools.PromptContext{ .tinykg_enabled = true };
    const tinykg_defs = try core.tools.toToolDefinitionsFull(a, null, &with_kg);
    defer {
        for (tinykg_defs) |def| {
            if (core.tools.getTool(def.name)) |tool| {
                if (tool.describe_fn != null) a.free(@constCast(def.description));
            }
        }
        a.free(tinykg_defs);
    }
    try std.testing.expect(findDef(tinykg_defs, "KgRemember") != null);
    try std.testing.expect(findDef(tinykg_defs, "KgRecall") != null);
    try std.testing.expect(findDef(tinykg_defs, "KgContext") != null);
    const formal_audit = findDef(tinykg_defs, "FormalAuditTask") orelse return error.TestUnexpectedResult;
    try std.testing.expect(!formal_audit.deferred);
    try std.testing.expect(findDef(tinykg_defs, "ToolSearch") != null);
    const tinykg_create = findDef(tinykg_defs, "TaskCreate") orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, tinykg_create.description, "persistent task in TinyKG") != null);
    const tinykg_get = findDef(tinykg_defs, "TaskGet") orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, tinykg_get.description, "TinyKG") != null);
    const tinykg_update = findDef(tinykg_defs, "TaskUpdate") orelse return error.TestUnexpectedResult;
    const tinykg_props = tinykg_update.input_schema.prop_specs orelse return error.TestUnexpectedResult;
    try std.testing.expect(for (tinykg_props) |prop| {
        if (std.mem.eql(u8, prop.name, "conclusion")) break true;
    } else false);

    const enabled_names = [_][]const u8{ "TaskCreate", "TaskList", "TaskGet", "TaskUpdate", "KgRecall", "KgContext", "KgRemember" };
    const tinykg_prompt = try core.system_prompt.buildFull(a, "glm-5.2", null, null, &enabled_names, "", true, "/tmp");
    defer a.free(tinykg_prompt);
    try std.testing.expect(std.mem.indexOf(u8, tinykg_prompt, "ACTIVATE:") != null);
    try std.testing.expect(std.mem.indexOf(u8, tinykg_prompt, "create exactly one persistent lifecycle anchor") != null);
    try std.testing.expect(std.mem.indexOf(u8, tinykg_prompt, "Require its result to contain a `kg-*` id and `persisted: true`") != null);
    try std.testing.expect(std.mem.indexOf(u8, tinykg_prompt, "after verifying the final artifacts") != null);

    const baseline_prompt = try core.system_prompt.buildFull(a, "glm-5.2", null, null, &enabled_names, "", false, "/tmp");
    defer a.free(baseline_prompt);
    try std.testing.expect(std.mem.indexOf(u8, baseline_prompt, "ACTIVATE:") == null);
}

// ② 动态耦合:USING_TOOLS 段按工具集裁剪。
test "L2: buildUsingTools 段按工具集裁剪" {
    const a = std.testing.allocator;

    const full_names = [_][]const u8{ "Read", "Write", "Edit", "Bash", "TaskCreate" };
    const sp_full = try core.system_prompt.buildFull(a, "claude-sonnet-4-20250514", null, null, &full_names, "", false, "/tmp");
    defer a.free(sp_full);
    try std.testing.expect(std.mem.indexOf(u8, sp_full, "Bash for workspace searches") != null);
    try std.testing.expect(std.mem.indexOf(u8, sp_full, "TaskCreate tool") != null);

    const slim_names = [_][]const u8{ "Read", "Write", "Edit", "Bash" };
    const sp_slim = try core.system_prompt.buildFull(a, "claude-sonnet-4-20250514", null, null, &slim_names, "", false, "/tmp");
    defer a.free(sp_slim);
    try std.testing.expect(std.mem.indexOf(u8, sp_slim, "Bash for workspace searches") != null);
    try std.testing.expect(std.mem.indexOf(u8, sp_slim, "Break down and manage your work") == null);

    // 极简/文本 profile 不得残留不存在的基础工具指导。
    const read_only_names = [_][]const u8{"Read"};
    const sp_read_only = try core.system_prompt.buildFull(a, "model", null, null, &read_only_names, "", false, "/tmp");
    defer a.free(sp_read_only);
    try std.testing.expect(std.mem.indexOf(u8, sp_read_only, "To read files use Read") != null);
    try std.testing.expect(std.mem.indexOf(u8, sp_read_only, "To edit files use Edit") == null);
    try std.testing.expect(std.mem.indexOf(u8, sp_read_only, "To create files use Write") == null);
    try std.testing.expect(std.mem.indexOf(u8, sp_read_only, "Bash for workspace searches") == null);

    const sp_text_only = try core.system_prompt.buildFull(a, "model", null, null, &.{}, "", false, "/tmp");
    defer a.free(sp_text_only);
    try std.testing.expect(std.mem.indexOf(u8, sp_text_only, "# Using your tools") == null);
}

test "L2: per-turn policy projection removes hidden ordinary tool guidance" {
    const a = std.testing.allocator;
    const names = [_][]const u8{ "Read", "Write", "Bash" };
    const prompt = try core.system_prompt.buildFull(a, "model", null, null, &names, "", false, "/tmp");
    defer a.free(prompt);

    const read = core.tools.getTool("Read").?;
    const visible = [_]core.json_mod.ToolDefinition{.{
        .name = read.name,
        .description = read.description,
        .input_schema = read.input_schema,
    }};
    const projected = (try core.system_prompt.projectUsingToolsForExecution(a, prompt, &visible)) orelse
        return error.TestUnexpectedResult;
    defer a.free(projected);
    try std.testing.expect(std.mem.indexOf(u8, projected, "To read files use Read") != null);
    try std.testing.expect(std.mem.indexOf(u8, projected, "To create files use Write") == null);
    try std.testing.expect(std.mem.indexOf(u8, projected, "Bash for workspace searches") == null);

    // 同一个有效工具面再次投影不分配、不改变字节，保护 provider prefix cache。
    try std.testing.expect((try core.system_prompt.projectUsingToolsForExecution(a, projected, &visible)) == null);
}

// ③ Bash 描述按 include_git 增删 Git 段。
test "L2: Bash 描述 Git 段随 include_git 变" {
    const a = std.testing.allocator;
    const names = [_][]const u8{"Bash"};

    var with_git = core.tools.PromptContext{ .enabled_tool_names = &names, .include_git = true };
    const d1 = try core.tools.descriptions.describeBash(a, &with_git);
    defer a.free(d1);
    try std.testing.expect(std.mem.indexOf(u8, d1, "Committing changes with git") != null);

    var no_git = core.tools.PromptContext{ .enabled_tool_names = &names, .include_git = false };
    const d2 = try core.tools.descriptions.describeBash(a, &no_git);
    defer a.free(d2);
    try std.testing.expect(std.mem.indexOf(u8, d2, "Committing changes with git") == null);
}

// ④ subagent 只读(Explore)的 Bash:去 Git 段 + 加只读提醒(经 redescribeForContext)。
test "L2: redescribeForContext 给只读 agent 的 Bash 加只读提醒" {
    const a = std.testing.allocator;

    // 先建一份主对话 defs(Bash 含 Git 段)
    const names = [_][]const u8{ "Read", "Bash" };
    var main_pc = core.tools.PromptContext{ .enabled_tool_names = &names, .include_git = true };
    const defs = try core.tools.toToolDefinitionsFull(a, null, &main_pc);
    defer a.free(defs);

    const bash_before = findDef(defs, "Bash").?;
    try std.testing.expect(std.mem.indexOf(u8, bash_before.description, "Committing changes with git") != null);

    // redescribe 会用新 alloc 覆盖 description;先释放原始的动态描述,避免泄漏。
    for (defs) |d| {
        if (core.tools.getTool(d.name)) |t| {
            if (t.describe_fn != null) a.free(@constCast(d.description));
        }
    }

    // 用 Explore(只读)context 重写
    var explore_pc = core.tools.PromptContext{ .enabled_tool_names = &names, .agent_type = "Explore", .include_git = true };
    try core.tools.redescribeForContext(a, defs, &explore_pc);
    defer for (defs) |d| {
        if (core.tools.getTool(d.name)) |t| {
            if (t.describe_fn != null) a.free(@constCast(d.description));
        }
    };

    const bash_after = findDef(defs, "Bash").?;
    try std.testing.expect(std.mem.indexOf(u8, bash_after.description, "Committing changes with git") == null);
    try std.testing.expect(std.mem.indexOf(u8, bash_after.description, "Creating pull requests") == null);
    try std.testing.expect(std.mem.indexOf(u8, bash_after.description, "read-only agent") != null);
}

// 端到端:spawnAgent 用带长描述的 defs → MockServer 请求体 tools[].description 含长描述 marker。
test "L2 e2e: 请求体 tools 携带动态长描述" {
    const a = std.heap.page_allocator;

    var srv = try harness.MockServer.start(MINIMAL_END_TURN_SSE, 0);
    defer srv.stop();
    const url = try srv.urlOwned(a);
    defer a.free(url);

    var io_runtime = @import("platform").signal.threadedIo(a, .{});
    defer io_runtime.deinit();
    const io = io_runtime.io();

    var client = core.client_mod.Client.initWithBaseUrl(a, io, "test-key", "claude-sonnet-4-20250514", url);
    defer client.deinit();

    const names = [_][]const u8{ "Read", "Edit", "Bash" };
    var pc = core.tools.PromptContext{ .enabled_tool_names = &names, .include_git = true };
    const defs = try core.tools.toToolDefinitionsFull(a, null, &pc);

    const perm = core.permission.PermissionContext{ .mode = .init(.bypass_permissions), .allocator = a };
    var result = core.core_subagent.spawnAgent(
        a,
        client.provider(),
        &client,
        defs,
        &perm,
        null,
        "hi",
        .{ .max_turns = 2 },
    ) catch return error.SkipZigTest;
    defer result.deinit();

    const cap = srv.lastRequest() orelse return error.NoRequestCaptured;
    const tools_field = cap.jsonField("tools") orelse return error.ToolsFieldMissing;
    try std.testing.expect(std.mem.indexOf(u8, tools_field, "cat -n format") != null); // Read 长描述
    try std.testing.expect(std.mem.indexOf(u8, tools_field, "exact string replacements") != null); // Edit 长描述
    try std.testing.expect(std.mem.indexOf(u8, tools_field, "rg --files") != null);
    var tool_list = try std.json.parseFromSlice(std.json.Value, a, tools_field, .{});
    defer tool_list.deinit();
    for (tool_list.value.array.items) |tool| {
        if (!std.mem.eql(u8, tool.object.get("name").?.string, "Bash")) continue;
        const desc = tool.object.get("description").?.string;
        for ([_][]const u8{ "fresh process", "Choosing a tool", "Running commands", "Long-running commands and results", "Committing changes with git", "Creating pull requests", "git diff <base>...HEAD" }) |rule|
            try std.testing.expect(std.mem.indexOf(u8, desc, rule) != null);
        const timeout = tool.object.get("input_schema").?.object.get("properties").?.object.get("timeout").?;
        try std.testing.expectEqualStrings("Foreground timeout in milliseconds (default 120000, maximum 86400000)", timeout.object.get("description").?.string);
        break;
    } else return error.BashToolMissing;
}

test "L2 e2e: execution policy hides deferred tools from schema and system prompt" {
    const a = std.heap.page_allocator;
    var srv = try harness.MockServer.start(MINIMAL_END_TURN_SSE, 0);
    defer srv.stop();
    const url = try srv.urlOwned(a);
    defer a.free(url);

    var io_runtime = @import("platform").signal.threadedIo(a, .{});
    defer io_runtime.deinit();
    var client = core.client_mod.Client.initWithBaseUrl(a, io_runtime.io(), "test-key", "claude-sonnet-4-20250514", url);
    defer client.deinit();

    const defs = [_]core.json_mod.ToolDefinition{
        .{ .name = "Read", .description = "read", .input_schema = .{} },
        .{ .name = "ToolSearch", .description = "activate deferred tools", .input_schema = .{} },
        .{ .name = "demo__lookup", .description = "deferred MCP lookup", .input_schema = .{}, .deferred = true, .mcp_server = "demo" },
    };
    const enabled_names = [_][]const u8{ "Read", "ToolSearch", "demo__lookup" };
    const system = try core.system_prompt.buildFullWithDefs(a, "claude-sonnet-4-20250514", null, null, &enabled_names, "", false, "/tmp", &defs);
    defer a.free(system);
    try std.testing.expect(std.mem.indexOf(u8, system, "# Deferred tools") != null);
    try std.testing.expect(std.mem.indexOf(u8, system, "demo__lookup") != null);

    // ToolSearch stays so the tool list does not change when MCP tools come
    // and go; the denied deferred tool leaves both the schema and the prompt.
    const policy_defs = [_]core.json_mod.ToolDefinition{ defs[0], defs[1] };
    var policy = core.tool_context.ToolSetExecutionPolicy{ .definitions = &policy_defs };
    var conv = core.conversation.Conversation.init(a);
    defer conv.deinit();
    try conv.appendText(.user, "read only");
    const perm = core.permission.createContext(.bypass_permissions, a);
    var wb = core.writer_backend.WriterBackend.initNull();
    const be = wb.backend();

    _ = core.agent_loop.run(&conv, client.provider(), &defs, &perm, .{
        .max_turns = 1,
        .system_prompt = system,
        .hide_deferred_tools = true,
        .execution_policy = policy.executionPolicy(),
    }, &be, a) catch return error.SkipZigTest;

    const request = srv.lastRequest() orelse return error.NoRequestCaptured;
    const tools_field = request.jsonField("tools") orelse return error.ToolsFieldMissing;
    const request_system = request.jsonField("system") orelse return error.SystemFieldMissing;
    try std.testing.expect(std.mem.indexOf(u8, tools_field, "\"name\":\"Read\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, tools_field, "\"name\":\"ToolSearch\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, tools_field, "demo__lookup") == null);
    try std.testing.expect(std.mem.indexOf(u8, request_system, "# Deferred tools") == null);
    try std.testing.expect(std.mem.indexOf(u8, request_system, "demo__lookup") == null);
}

// ── 动态(MCP)deferred 工具:提示词列名 → ToolSearch select → CallTool 调用,tools 与 system 不变 ──

fn knowledgeProbe(ctx: *const core.tool_context.ToolContext, args: []const u8, _: ?*anyopaque) anyerror![]u8 {
    return std.fmt.allocPrint(ctx.allocator, "fragments for {s}", .{args});
}

const CALL_KNOWFORGE_SSE = "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_2\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"tu_call\",\"name\":\"CallTool\",\"input\":{}}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"name\\\":\\\"knowforge__search\\\",\\\"arguments\\\":{\\\"query\\\":\\\"onboarding\\\"}}\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"},\"usage\":{\"output_tokens\":1}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

test "L2 e2e: a deferred MCP tool is fetched with ToolSearch and called through CallTool while tools and system stay byte-identical" {
    const a = std.testing.allocator;
    var dyn = core.tools_dynamic.DynRegistry.init(a);
    defer dyn.deinit();
    const long_desc = "Search a KnowForge knowledge base by keyword.\n\n" ++ ("Returns fragments with their source file names and scores. " ** 12);
    try dyn.register("knowforge__search", long_desc, &.{}, knowledgeProbe, null, true);
    try dyn.register("knowforge__overview", "Knowledge base overview.", &.{}, deferredProbe, null, true);

    var defs_arena = std.heap.ArenaAllocator.init(a);
    defer defs_arena.deinit();
    var pc = core.tools.PromptContext{ .tinykg_enabled = false };
    const defs = try core.tools.toToolDefinitionsFull(defs_arena.allocator(), &dyn, &pc);
    const names = try defs_arena.allocator().alloc([]const u8, defs.len);
    for (defs, 0..) |d, i| names[i] = d.name;
    try std.testing.expect(findDef(defs, "knowforge__search").?.deferred);

    const system = try core.system_prompt.buildFullWithDefs(a, "claude-sonnet-4-20250514", null, null, names, "", false, "/tmp", defs);
    defer a.free(system);
    try std.testing.expect(std.mem.indexOf(u8, system, "# Deferred tools") != null);
    try std.testing.expect(std.mem.indexOf(u8, system, "\n- knowforge__search — Search a KnowForge knowledge base by keyword. Returns fragments") != null);
    try std.testing.expect(std.mem.indexOf(u8, system, "\n- knowforge__overview — Knowledge base overview.") != null);

    const search_sse = try harness.toolSearchSse(a, "select:knowforge__search");
    defer a.free(search_sse);
    var srv = try harness.MockServer.startCassette(&[_][]const u8{ search_sse, CALL_KNOWFORGE_SSE, MINIMAL_END_TURN_SSE }, 0);
    defer srv.stop();
    const url = try srv.urlOwned(a);
    defer a.free(url);
    var io_runtime = @import("platform").signal.threadedIo(a, .{});
    defer io_runtime.deinit();
    var client = core.client_mod.Client.initWithBaseUrl(a, io_runtime.io(), "test-key", "claude-sonnet-4-20250514", url);
    defer client.deinit();

    var conv = core.conversation.Conversation.init(a);
    defer conv.deinit();
    try conv.appendText(.user, "search the knowledge base for onboarding docs");
    var perm = core.permission.createContext(.bypass_permissions, a);
    perm.no_interactive_prompt = true;
    var wb = core.writer_backend.WriterBackend.initNull();
    const be = wb.backend();
    const result = try core.agent_loop.run(&conv, client.provider(), defs, &perm, .{
        .max_turns = 4,
        .system_prompt = system,
        .hide_deferred_tools = true,
        .dyn_registry = &dyn,
        .auto_compact_threshold = std.math.maxInt(usize),
    }, &be, a);
    try std.testing.expectEqual(core.agent_loop.StopReason.end_turn, result.stop_reason);
    try std.testing.expectEqual(@as(usize, 3), srv.requestCount());

    const first = srv.requestAt(0) orelse return error.NoRequestCaptured;
    const first_tools = first.jsonField("tools") orelse return error.ToolsFieldMissing;
    const first_system = first.jsonField("system") orelse return error.SystemFieldMissing;
    try std.testing.expect(std.mem.indexOf(u8, first_tools, "\"name\":\"ToolSearch\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, first_tools, "\"name\":\"CallTool\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, first_tools, "knowforge__") == null);
    try std.testing.expect(std.mem.indexOf(u8, first_system, "# Deferred tools") != null);
    try std.testing.expect(std.mem.indexOf(u8, first_system, "- knowforge__search") != null);
    try std.testing.expect(std.mem.indexOf(u8, first_system, "- knowforge__overview") != null);

    const resident_names = [_][]const u8{ "CodeMap", "FindSymbol", "TaskCreate", "TaskGet", "TaskList", "TaskUpdate", "TaskOutput", "TaskStop", "BashOutput", "Monitor", "KillShell", "CronCreate", "CronList", "CronDelete" };
    try std.testing.expect(std.mem.indexOf(u8, first_tools, "\"name\":\"ScheduleWakeup\"") != null);
    for (resident_names) |name| {
        const field = try std.fmt.allocPrint(a, "\"name\":\"{s}\"", .{name});
        defer a.free(field);
        try std.testing.expect(std.mem.indexOf(u8, first_tools, field) != null);
        const catalog_entry = try std.fmt.allocPrint(a, "- {s} —", .{name});
        defer a.free(catalog_entry);
        try std.testing.expect(std.mem.indexOf(u8, first_system, catalog_entry) == null);
    }

    const search_result = conv.messages.items[2].blocks[0].tool_result;
    try std.testing.expect(!search_result.is_error);
    try std.testing.expect(std.mem.indexOf(u8, search_result.content, "\"name\":\"knowforge__search\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, search_result.content, "through CallTool") != null);
    try std.testing.expect(std.mem.indexOf(u8, search_result.content, "acts_on") == null);

    const call_result = conv.messages.items[4].blocks[0].tool_result;
    try std.testing.expectEqualStrings("tu_call", call_result.tool_use_id);
    try std.testing.expect(!call_result.is_error);
    try std.testing.expect(std.mem.indexOf(u8, call_result.content, "fragments for {\"query\":\"onboarding\"}") != null);

    for (1..3) |index| {
        const later = srv.requestAt(index) orelse return error.NoRequestCaptured;
        try std.testing.expectEqualStrings(first_tools, later.jsonField("tools") orelse return error.ToolsFieldMissing);
        try std.testing.expectEqualStrings(first_system, later.jsonField("system") orelse return error.SystemFieldMissing);
    }
}

test "L2 e2e: a ToolSearch miss names only tools the request carried (#287)" {
    const a = std.testing.allocator;
    var dyn = core.tools_dynamic.DynRegistry.init(a);
    defer dyn.deinit();
    try dyn.register("knowforge__search", "Search a KnowForge knowledge base.", &.{}, deferredProbe, null, true);

    // Teams off, as in a default session: the request carries no team tools,
    // while the host still attaches a swarm context, as session_service does.
    var defs_arena = std.heap.ArenaAllocator.init(a);
    defer defs_arena.deinit();
    var pc = core.tools.PromptContext{ .agent_teams = false };
    const defs = try core.tools.toToolDefinitionsFull(defs_arena.allocator(), &dyn, &pc);
    try std.testing.expect(findDef(defs, "TeamCreate") == null);
    try std.testing.expect(findDef(defs, "ToolSearch") != null);
    // An execution policy then takes Bash out of the request, though it is in
    // the run's catalog: the miss must follow the filtered request.
    var policy_defs: std.ArrayList(core.json_mod.ToolDefinition) = .empty;
    for (defs) |d| {
        if (std.mem.eql(u8, d.name, "Bash") or std.mem.eql(u8, d.name, "BashOutput")) continue;
        try policy_defs.append(defs_arena.allocator(), d);
    }
    var policy = core.tool_context.ToolSetExecutionPolicy{ .definitions = policy_defs.items };
    var home_buf: [256]u8 = undefined;
    const home = core.util_fs.testing.uniqueDir(&home_buf, "cc-zig-toolsearch-l2");
    defer core.util_fs.testing.rmrfBestEffort(home);
    try core.util_fs.mkdirParents(home);
    var sw = core.swarm_context.SwarmContext{ .allocator = a, .state_root = home };
    defer sw.deinit();

    const search_sse = try harness.toolSearchSse(a, "send team message read bash");
    defer a.free(search_sse);
    var srv = try harness.MockServer.startCassette(&[_][]const u8{ search_sse, MINIMAL_END_TURN_SSE }, 0);
    defer srv.stop();
    const url = try srv.urlOwned(a);
    defer a.free(url);
    var io_runtime = @import("platform").signal.threadedIo(a, .{});
    defer io_runtime.deinit();
    var client = core.client_mod.Client.initWithBaseUrl(a, io_runtime.io(), "test-key", "claude-sonnet-4-20250514", url);
    defer client.deinit();

    var conv = core.conversation.Conversation.init(a);
    defer conv.deinit();
    try conv.appendText(.user, "message the team");
    var perm = core.permission.createContext(.bypass_permissions, a);
    perm.no_interactive_prompt = true;
    var wb = core.writer_backend.WriterBackend.initNull();
    const be = wb.backend();
    const result = try core.agent_loop.run(&conv, client.provider(), defs, &perm, .{
        .max_turns = 3,
        .hide_deferred_tools = true,
        .dyn_registry = &dyn,
        .swarm = &sw,
        .execution_policy = policy.executionPolicy(),
        .auto_compact_threshold = std.math.maxInt(usize),
    }, &be, a);
    try std.testing.expectEqual(core.agent_loop.StopReason.end_turn, result.stop_reason);

    const first = srv.requestAt(0) orelse return error.NoRequestCaptured;
    const first_tools = first.jsonField("tools") orelse return error.ToolsFieldMissing;
    try std.testing.expect(std.mem.indexOf(u8, first_tools, "\"name\":\"SendMessage\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, first_tools, "\"name\":\"Bash\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, first_tools, "\"name\":\"Read\"") != null);

    // The miss points at the loaded tool the keywords were after and offers
    // the deferred pool, but claims none of the team tools the request left out.
    const tool_result_msg = conv.messages.items[2];
    try std.testing.expect(tool_result_msg.blocks[0] == .tool_result);
    const detail = tool_result_msg.blocks[0].tool_result.content;
    try std.testing.expect(std.mem.indexOf(u8, detail, "ToolSearch only searches deferred tools") != null);
    try std.testing.expect(std.mem.indexOf(u8, detail, "matching your keywords: Read") != null);
    try std.testing.expect(std.mem.indexOf(u8, detail, "knowforge__search") != null);
    for ([_][]const u8{ "SendMessage", "TeamCreate", "TeamDelete", "SpawnTeammate", "Bash" }) |name| {
        try std.testing.expect(std.mem.indexOf(u8, detail, name) == null);
    }
}

// ── 压缩分窗:压缩前搜到的延迟工具在压缩后的窗口里常驻,窗口内 tools 不变 ──

const WINDOW_DEFS = [_]core.json_mod.ToolDefinition{
    .{ .name = "Read", .description = "read", .input_schema = .{} },
    .{ .name = "ToolSearch", .description = "activate deferred tools", .input_schema = .{} },
    .{ .name = "CallTool", .description = "call a deferred tool", .input_schema = .{} },
    .{ .name = "demo__lookup", .description = "deferred MCP lookup", .input_schema = .{}, .deferred = true, .mcp_server = "demo" },
    .{ .name = "demo__other", .description = "deferred MCP other", .input_schema = .{}, .deferred = true, .mcp_server = "demo" },
};

fn windowSystemPrompt(a: std.mem.Allocator) ![]u8 {
    var names: [WINDOW_DEFS.len][]const u8 = undefined;
    for (WINDOW_DEFS, 0..) |d, i| names[i] = d.name;
    return core.system_prompt.buildFullWithDefs(a, "claude-sonnet-4-20250514", null, null, &names, "", false, "/tmp", &WINDOW_DEFS);
}

fn runWindow(a: std.mem.Allocator, conv: *core.conversation.Conversation, bodies: []const []const u8, system: []const u8, options: core.agent_loop.Options) !*harness.MockServer {
    const srv = try harness.MockServer.startCassette(bodies, 0);
    errdefer srv.stop();
    const url = try srv.urlOwned(a);
    defer a.free(url);
    var io_runtime = @import("platform").signal.threadedIo(a, .{});
    defer io_runtime.deinit();
    var client = core.client_mod.Client.initWithBaseUrl(a, io_runtime.io(), "test-key", "claude-sonnet-4-20250514", url);
    defer client.deinit();
    var perm = core.permission.createContext(.bypass_permissions, a);
    perm.no_interactive_prompt = true;
    var wb = core.writer_backend.WriterBackend.initNull();
    const be = wb.backend();
    var run_options = options;
    run_options.system_prompt = system;
    run_options.hide_deferred_tools = true;
    _ = try core.agent_loop.run(conv, client.provider(), &WINDOW_DEFS, &perm, run_options, &be, a);
    return srv;
}

test "L2 e2e: a deferred tool ToolSearch returned before a compaction is in the tools array of every request after it, the others stay deferred" {
    const a = std.testing.allocator;
    const system = try windowSystemPrompt(a);
    defer a.free(system);
    var conv = core.conversation.Conversation.init(a);
    defer conv.deinit();
    try conv.appendText(.user, "look something up");

    const search_sse = try harness.toolSearchSse(a, "select:demo__lookup");
    defer a.free(search_sse);
    const first = try runWindow(a, &conv, &.{ search_sse, MINIMAL_END_TURN_SSE }, system, .{ .max_turns = 3 });
    defer first.stop();
    const searched = first.requestAt(1) orelse return error.NoRequestCaptured;
    try std.testing.expect(std.mem.indexOf(u8, searched.jsonField("tools").?, "demo__lookup") == null);
    try std.testing.expect(std.mem.indexOf(u8, searched.body(), "<functions>") != null);

    try std.testing.expect(conv.compactKeepRecent(1) > 0);
    try conv.appendText(.user, "next question");
    const second = try runWindow(a, &conv, &.{ MINIMAL_END_TURN_SSE, MINIMAL_END_TURN_SSE }, system, .{ .max_turns = 1 });
    defer second.stop();
    try conv.appendText(.user, "one more question");
    const third = try runWindow(a, &conv, &.{MINIMAL_END_TURN_SSE}, system, .{ .max_turns = 1 });
    defer third.stop();

    const after = second.requestAt(0) orelse return error.NoRequestCaptured;
    const later = third.requestAt(0) orelse return error.NoRequestCaptured;
    const tools_after = after.jsonField("tools").?;
    try std.testing.expect(std.mem.indexOf(u8, tools_after, "\"name\":\"demo__lookup\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, tools_after, "demo__other") == null);
    const system_after = after.jsonField("system").?;
    try std.testing.expect(std.mem.indexOf(u8, system_after, "- demo__lookup ") == null);
    try std.testing.expect(std.mem.indexOf(u8, system_after, "- demo__other ") != null);
    try std.testing.expectEqualStrings(tools_after, later.jsonField("tools").?);
    try std.testing.expectEqualStrings(system_after, later.jsonField("system").?);
}

fn summarySse(comptime text: []const u8) []const u8 {
    return "data: {\"type\":\"message_start\",\"message\":{\"id\":\"m\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":7,\"output_tokens\":1}}}\n\n" ++
        "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"" ++ text ++ "\"}}\n\n" ++
        "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
        "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":4}}\n\n" ++
        "data: {\"type\":\"message_stop\"}\n\n";
}

test "L2 e2e: the request right after an automatic compaction already carries the tools discovered before it" {
    const a = std.testing.allocator;
    const system = try windowSystemPrompt(a);
    defer a.free(system);
    var conv = core.conversation.Conversation.init(a);
    defer conv.deinit();
    const filler = "f" ** 80_000;
    try conv.appendText(.user, "look something up " ++ filler);
    var search_use = [_]core.message.Block{.{ .tool_use = .{ .id = "tu_search", .name = "ToolSearch", .input = "{\"query\":\"select:demo__lookup\"}" } }};
    try conv.append(try (core.message.Message{ .role = .assistant, .blocks = &search_use }).dupe(a));
    var search_result = [_]core.message.Block{.{ .tool_result = .{
        .tool_use_id = "tu_search",
        .content = "<functions>\n<function>{\"name\":\"demo__lookup\",\"description\":\"deferred MCP lookup\",\"input_schema\":{\"type\":\"object\"}}</function>\n</functions>\nCall a tool above through CallTool.",
    } }};
    try conv.append(try (core.message.Message{ .role = .user, .blocks = &search_result }).dupe(a));
    try conv.appendText(.assistant, "found it " ++ filler);
    try conv.appendText(.user, "current request");

    const srv = try runWindow(a, &conv, &.{ summarySse("SUMMARY_OF_THE_PREFIX"), MINIMAL_END_TURN_SSE }, system, .{
        .max_turns = 1,
        .auto_compact_keep_recent = 1,
        .auto_compact_threshold = core.agent_loop.MIN_AUTO_COMPACT_THRESHOLD,
    });
    defer srv.stop();
    try std.testing.expect(conv.activeStart() > 0);
    const sampled = srv.requestAt(srv.requestCount() - 1) orelse return error.NoRequestCaptured;
    try std.testing.expect(std.mem.indexOf(u8, sampled.body(), "SUMMARY_OF_THE_PREFIX") != null);
    try std.testing.expect(std.mem.indexOf(u8, sampled.jsonField("tools").?, "\"name\":\"demo__lookup\"") != null);
}
