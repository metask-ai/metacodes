//! App 应用生命周期：持有所有顶层组件（Config, Conversation, Client, ToolDefs, Permission, AbortSignal）。
//!
//! 目的：让 main.zig 只负责参数解析 + 启动 App。所有业务状态和循环逻辑从 main.zig 下沉到
//! 此模块 + core/agent_loop.zig。
//!
//! M1.5 起加入 AbortSignal + SIGINT 绑定。signal handler 只做 atomic store，async-signal-safe。

const std = @import("std");
const json_depth = @import("metacodes-base").util.json_depth;
const session_auth = @import("metacodes-base").app.session_auth;
const session_host = @import("metacodes-base").app.session_host;
const reports = @import("metacodes-base").app.config_reports;
const inputs = @import("metacodes-base").app.session_inputs;
const provider_commands = @import("metacodes-base").app.provider_commands;
const provider_keys = @import("metacodes-base").app.provider_keys;
const startup_view = @import("metacodes-base").app.startup_view;
const next_step = @import("metacodes-base").next_step;
const pfs = @import("metacodes-internal").platform.fs;
const platform_signal = @import("metacodes-internal").platform.signal;
const platform_paths = @import("metacodes-internal").platform.paths;
const sync = @import("metacodes-internal").platform.sync;
const login_worker = @import("metacodes-internal").api.login_worker;

/// **U5 B1:slice-safe snapshot 发布缓存(A')**。UAF-critical、运行时会 free+reassign 的 slice
/// 字段(model/dirs)的 owned dup，mutex 守护。核心不变式：这些 slice 的 free+reassign（driver 侧
/// switchModel/addDirectory）与任何跨线程 读+dup（HTTP /state）**必须经本 mutex 互斥**——否则
/// HTTP 线程读 live slice 撞 driver 无锁 free = UAF。
/// **refresh 骑 emit（App.emitConfig）**：emit⟺refresh 一个不变式，因"所有 mutation 都 emit"
/// (U4 grep-guard 单写侧) 自动保证"所有 mutation 都刷 cache"，零新增枚举义务（不手工 per-mutation refresh）。
/// 标量(mode/reasoning/usage/generating)不进 cache——值语义无 UAF，跨字段良性 skew（display）。
/// snapshotSlices/readOwned 返回的 owned slice 束（命名类型：匿名 struct 跨函数不 unify）。
/// caller free：model + 每个 dirs 元素 + dirs slice。
pub const SnapshotSlices = struct { model: []u8, dirs: [][]u8 };

const SnapshotCache = struct {
    mutex: sync.Mutex = .{},
    allocator: std.mem.Allocator,
    model: []u8 = &.{}, // owned dup
    dirs: [][]u8 = &.{}, // owned dup（slice-of-owned）

    fn deinit(self: *SnapshotCache) void {
        _ = self.mutex.lock();
        defer _ = self.mutex.unlock();
        self.freeDirsLocked();
        if (self.model.len > 0) self.allocator.free(self.model);
        self.model = &.{};
    }
    fn freeDirsLocked(self: *SnapshotCache) void {
        for (self.dirs) |d| self.allocator.free(d);
        if (self.dirs.len > 0) self.allocator.free(self.dirs);
        self.dirs = &.{};
    }
    /// 刷 model（emitConfig(.model) 骑此）。锁内 free 旧 + dup 新。
    fn setModel(self: *SnapshotCache, m: []const u8) void {
        _ = self.mutex.lock();
        defer _ = self.mutex.unlock();
        // OOM:保留旧值(降级不崩)。但 emitConfig 仍会 journal.append 推进 seq → 快照留
        // (旧 model, 新 seq)= U5 B3 无缺口不变式在此 OOM 下降级(同 journal.append 自身 OOM 丢行,
        // 整层 best-effort)。故 warn(不静默),对齐 journal.zig:48 的 drop 记账。
        const dup = self.allocator.dupe(u8, m) catch {
            @import("metacodes-internal").util.log.warn("web", "snapshot cache model refresh dropped (OOM) — attach 快照可能暂缺此变更", .{});
            return;
        };
        if (self.model.len > 0) self.allocator.free(self.model);
        self.model = dup;
    }
    /// 刷 dirs（emitConfig(.dirs) 骑此）。锁内 free 旧 + dup 新（全量）。
    fn setDirs(self: *SnapshotCache, dirs: []const []const u8) void {
        _ = self.mutex.lock();
        defer _ = self.mutex.unlock();
        var out = self.allocator.alloc([]u8, dirs.len) catch {
            @import("metacodes-internal").util.log.warn("web", "snapshot cache dirs refresh dropped (OOM) — attach 快照可能暂缺此变更", .{});
            return; // OOM:保留旧(同 setModel:best-effort,warn 不静默)
        };
        var n: usize = 0;
        for (dirs) |d| {
            out[n] = self.allocator.dupe(u8, d) catch {
                for (out[0..n]) |x| self.allocator.free(x);
                self.allocator.free(out);
                @import("metacodes-internal").util.log.warn("web", "snapshot cache dirs refresh dropped (OOM) — attach 快照可能暂缺此变更", .{});
                return; // OOM:保留旧
            };
            n += 1;
        }
        self.freeDirsLocked();
        self.dirs = out;
    }
    /// 读侧（HTTP /state）：锁内 dup 出 model + dirs 给调用方（caller free）。
    /// 单次持锁读全部 slice → 这批 slice 彼此一致且都安全（driver free 被锁挡）。
    fn readOwned(self: *SnapshotCache, alloc: std.mem.Allocator) !SnapshotSlices {
        _ = self.mutex.lock();
        defer _ = self.mutex.unlock();
        const m = try alloc.dupe(u8, self.model);
        errdefer alloc.free(m);
        var d = try alloc.alloc([]u8, self.dirs.len);
        var n: usize = 0;
        errdefer {
            for (d[0..n]) |x| alloc.free(x);
            alloc.free(d);
        }
        for (self.dirs) |src| {
            d[n] = try alloc.dupe(u8, src);
            n += 1;
        }
        return .{ .model = m, .dirs = d };
    }
};
const types = @import("metacodes-internal").types;
const client_mod = @import("metacodes-internal").client;
const api_keys_mod = @import("metacodes-internal").api.api_keys;
const models_cache_mod = @import("metacodes-internal").api.models_cache;
const openrouter_catalog_mod = @import("metacodes-internal").api.openrouter_catalog;
const openai_mod = @import("metacodes-internal").api.openai_client;
const provider_factory_mod = @import("metacodes-internal").api.provider_factory;
const gemini_mod = @import("metacodes-internal").api.gemini_client;
const bedrock_mod = @import("metacodes-internal").api.bedrock_client;
const provider_host_mod = @import("metacodes-internal").provider.host;
const provider_binding_mod = @import("metacodes-internal").provider.runtime_binding;
const provider_api_key_store = @import("metacodes-internal").provider.api_key_store;
const provider_control_plane = @import("metacodes-internal").provider.control_plane;
const provider_config_store = @import("metacodes-internal").provider.config_store;
const provider_selection_mod = @import("metacodes-internal").provider.selection;
const provider_ids_mod = @import("metacodes-internal").provider.ids;
const provider_credential_mod = @import("metacodes-internal").provider.credential;
const provider_config_doc = @import("metacodes-internal").provider.config_doc;
const model_listing_mod = @import("model_listing.zig");
const route_strings_mod = @import("app/route_strings.zig");
pub const route_state_mod = @import("app/route_state.zig");
pub const metask_session_list_mod = @import("app/metask_session_list.zig");
const routing_mod = @import("routing.zig");
pub const metask_listing_mod = @import("metacodes-internal").api.metask_listing;
const sign_out_mod = @import("app/sign_out.zig");
const presets_mod = @import("app/presets.zig");
const teammate_route = @import("app/teammate_route.zig");
const provider_startup_mod = @import("metacodes-internal").provider.startup;
const kg_provider_audit = @import("metacodes-internal").kg.provider_audit;
const provider_oauth_mod = @import("metacodes-internal").provider.oauth;
const selection_credentials = @import("metacodes-internal").api.selection_credentials;
const provider_profile_mod = @import("metacodes-internal").provider.profile;
const oauth_exchange_mod = @import("metacodes-internal").api.oauth_exchange;
const token_refresh_mod = @import("metacodes-internal").api.token_refresh;
const oauth_revoke_mod = @import("metacodes-internal").api.oauth_revoke;
const metask_oauth_mod = @import("metacodes-internal").api.metask_oauth;
const provider_mod = @import("metacodes-internal").api.provider;
const request_overrides = @import("metacodes-internal").api.request_overrides;
const dialect_mod = @import("metacodes-internal").api.dialect;
const json_mod = @import("metacodes-internal").json;
const tools_mod = @import("metacodes-internal").tools_root;
const permission_mod = @import("metacodes-internal").permission_root;
const Conversation = @import("metacodes-internal").core.conversation.Conversation;
const AbortSignal = @import("metacodes-internal").util.abort.AbortSignal;
const SkillSet = @import("metacodes-internal").skills.skill.SkillSet;
const ReadState = @import("metacodes-internal").core.read_state.ReadState;
const transcript = @import("metacodes-internal").core.transcript;
const pricing = @import("metacodes-internal").util.pricing;
const agent_loop = @import("metacodes-internal").core.agent_loop;
const model_switch = @import("metacodes-internal").core.model_switch;
const api_stream = @import("metacodes-internal").api.stream;
const JobRegistry = @import("metacodes-internal").core.job_registry.JobRegistry;
const TaskStore = @import("metacodes-internal").core.task_store.TaskStore;
const system_prompt_mod = @import("metacodes-internal").core.system_prompt;
const DynRegistry = @import("metacodes-internal").tools.dynamic.DynRegistry;
const skill_tool_mod = @import("metacodes-internal").skills.tool;
const SKILL_TOOL_NAME = @import("metacodes-internal").skills.runtime.model_tool.TOOL_NAME;
const skill_cli_adapter = @import("metacodes-internal").skills.cli_adapter;
const skill_overrides_mod = @import("metacodes-internal").skills.overrides;
const plugin_mod = @import("metacodes-internal").plugin.root;
const path_util = @import("metacodes-internal").util.path;
const McpClient = @import("metacodes-internal").mcp.client.McpClient;
const mcp_startup = @import("metacodes-internal").mcp.startup;
const mcp_hotplug = @import("app/mcp_hotplug.zig");
const mcp_follow = @import("metacodes-internal").mcp.follow;
const mcp_config_mod = @import("metacodes-internal").mcp.config;
const tool_changes_mod = @import("metacodes-internal").core.tool_changes;
const util_time_mod = @import("metacodes-internal").util.time;
pub const ModelRoutes = @import("app/model_routes.zig");
pub const PermissionPolicy = @import("app/permission_policy.zig");
const kg_startup = @import("metacodes-internal").kg.startup;
const time_context_mod = @import("metacodes-internal").core.time_context;
const McpSession = @import("metacodes-internal").mcp.registry_bridge.McpSession;
const ActiveSkillState = @import("metacodes-internal").skills.active.ActiveSkillState;
const AgentSet = @import("metacodes-internal").agents.set.AgentSet;
const WorktreeEntry = @import("metacodes-internal").tools.worktree.WorktreeEntry;
const CronRegistry = @import("metacodes-internal").core.cron_registry.CronRegistry;
const GoalState = @import("metacodes-internal").core.goal.State;

fn stallGate(config: *const types.Config) inputs.StallGate {
    return switch (config.stall_gate) {
        .host_default => .host_default,
        .enforce => .enforce,
        .observe => .observe,
        .off => .off,
    };
}

fn gateMode(enforce: bool, observe: bool) ?inputs.TurnPolicy.Mode {
    if (enforce) return .enforce;
    return if (observe) .observe else null;
}

pub fn turnPolicy(config: *const types.Config) inputs.TurnPolicy {
    var policy: inputs.TurnPolicy = .{
        .test_integrity = gateMode(config.test_integrity, config.test_integrity_observe),
        .stall_gate = stallGate(config),
        .progress_updates = config.progress_updates,
        .progress_updates_observe = config.progress_updates_observe,
    };
    if (config.delivery_cadence or config.delivery_cadence_observe) {
        policy.delivery_cadence = .{ .observe = config.delivery_cadence_observe, .first = config.delivery_cadence_first, .second = config.delivery_cadence_second };
    }
    const command = config.host_check_command orelse return policy;
    const check = gateMode(config.check_gate, config.check_gate_observe) orelse return policy;
    policy.check_gate = .{ .command = command, .mode = check, .max_continuations = config.check_gate_max };
    if (gateMode(config.verifier, config.verifier_observe)) |verifier| {
        policy.isolated_verifier = .{ .mode = verifier, .model = config.verifier_model };
    }
    policy.learning_turn = gateMode(config.learning_turn, config.learning_turn_observe);
    return policy;
}

/// 跨 turn 累加的 token 计数。L1:类型下沉到 core/usage.zig(usage 走 CoreEvent 总线后
/// 需 core 可引用);app 只 re-export,行为不变(app.usage / costUsd / 各 UI 读法照旧)。
pub const UsageTotals = @import("metacodes-internal").core.usage.UsageTotals;

/// 全局 AbortSignal 指针，供 signal handler 访问。installSigintHandler 绑定后非 null。
/// signal handler 只读该指针 + 调 abort.abort()——不分配、不 IO、不获锁。
/// **多 Session 说明**:这是唯一剩的进程全局,但**不是**多 session 缺陷——SIGINT 是进程级
/// 单一信号,只服务前台 TUI(N=1)会话。多 session(GUI)经每个会话的 per-instance
/// app.abort.abort() 直接中断,旁路 SIGINT。故无需做成 per-session 路由表。
var g_abort_signal: ?*AbortSignal = null;

fn buildCliPluginSnapshot(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    home: []const u8,
    packed_data_dirs: ?[]const u8,
    packed_process_dirs: ?[]const u8,
) !?*plugin_mod.runtime.Snapshot {
    if (packed_data_dirs == null and packed_process_dirs == null) return null;
    var roots: std.ArrayList([]u8) = .empty;
    defer {
        for (roots.items) |root| allocator.free(root);
        roots.deinit(allocator);
    }
    var packages: std.ArrayList(plugin_mod.runtime.PackageSource) = .empty;
    defer packages.deinit(allocator);
    var process_packages: std.ArrayList(plugin_mod.runtime.PackageSource) = .empty;
    defer process_packages.deinit(allocator);

    try appendCliPluginSources(allocator, cwd, home, packed_data_dirs, &roots, &packages);
    try appendCliPluginSources(allocator, cwd, home, packed_process_dirs, &roots, &process_packages);
    if (packages.items.len == 0 and process_packages.items.len == 0)
        return error.InvalidPackageRoot;

    return try plugin_mod.runtime.Snapshot.create(allocator, .{
        .generation = @enumFromInt(1),
        .supported_capabilities = plugin_mod.support.acceptedCapabilities(.cli_data),
        .packages = packages.items,
        .process_packages = process_packages.items,
    });
}

fn appendCliPluginSources(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    home: []const u8,
    packed_dirs: ?[]const u8,
    roots: *std.ArrayList([]u8),
    packages: *std.ArrayList(plugin_mod.runtime.PackageSource),
) !void {
    const encoded_dirs = packed_dirs orelse return;
    var iterator = std.mem.splitScalar(u8, encoded_dirs, 0);
    while (iterator.next()) |raw| {
        if (raw.len == 0) return error.InvalidPackageRoot;
        const root = try path_util.normalize(allocator, raw, .{
            .home = home,
            .base_dir = cwd,
            .resolve_relative = true,
        });
        try roots.append(allocator, root);
        try packages.append(allocator, .{ .root = root, .layer = .session });
    }
}

fn executeCliProcessTool(
    ctx: *const @import("metacodes-internal").tools.context.ToolContext,
    args: []const u8,
    raw: ?*anyopaque,
) anyerror!@import("metacodes-internal").core.tool_result.ToolResultBody {
    var body: @import("metacodes-internal").core.tool_result.ToolResultBody = undefined;
    try executeCliProcessToolInto(&body, ctx, args, raw);
    return body;
}

/// `executeCliProcessTool` writing its result to `out`. In a function
/// returning a ToolResultBody, each `return error.X` would copy a 3.7 KiB
/// constant, one per error name (doc/PERF_MEMORY_PRINCIPLES.md §3g).
fn executeCliProcessToolInto(
    out: *@import("metacodes-internal").core.tool_result.ToolResultBody,
    ctx: *const @import("metacodes-internal").tools.context.ToolContext,
    args: []const u8,
    raw: ?*anyopaque,
) anyerror!void {
    const isolated: *const @import("metacodes-internal").core.tool_catalog.IsolatedTool =
        @ptrCast(@alignCast(raw orelse return error.ProcessPluginUnavailable));
    const outcome = try isolated.execute(isolated.ctx, ctx, args);
    out.* = switch (outcome) {
        .ok => |body| body,
        .host_failed => |detail| {
            installCliProcessError(ctx, detail);
            return error.ProcessPluginFailed;
        },
        .host_rejected => |detail| {
            installCliProcessError(ctx, detail);
            return error.ProcessPluginRejected;
        },
        // process.zig never produces fatal. Keep the legacy adapter fail-closed
        // if another isolated implementation violates that contract.
        .host_fatal => return error.ProcessPluginProtocolViolation,
    };
}

fn installCliProcessError(
    ctx: *const @import("metacodes-internal").tools.context.ToolContext,
    detail: ?[]u8,
) void {
    const bytes = detail orelse return;
    if (ctx.error_detail) |slot| {
        slot.* = bytes;
    } else {
        ctx.allocator.free(bytes);
    }
}

/// 一个已连接 MCP server 的资源捆绑：name（owned）+ heap-allocated client + session。
/// session 内的 binding 指针指向同一个 client；client 必须比 session 活得久。
pub const McpSessionEntry = @import("metacodes-internal").core.mcp_session.McpSessionEntry;

/// The name a message uses when nothing better is known.
pub const default_command = @import("metacodes-base").app.invocation.default_command;

/// `App.api_key_catalog_load`.
pub const ApiKeyCatalogLoad = union(enum) {
    /// This route has no account key list (not Anthropic, a Metask device
    /// session, or `METACODES_NO_PROBE`): the menu says it is unavailable.
    off,
    /// Not loaded yet; the first key menu loads it.
    deferred,
    loading: *api_keys_mod.Load,
    loaded,
};

/// The historical Metask API-key route: no provider named (or `metask` named
/// with an API key), no Metask session login, the Messages transport.
///
/// The key's gateway answers `/v1/models` with the models that key can use,
/// which need not include a single entry of the compiled Metask profile. The
/// provider host offers that document instead, so the picker lists what the
/// session can actually run, marks the one it is running, and a pick reaches
/// the endpoint the session already talks to.
pub const MetaskKeyRoute = struct {
    /// Where this session's Messages requests and its `/v1/models` probe go,
    /// without the `/v1/messages` path (owned).
    gateway_origin: []u8,
    /// The key the route authenticates with when none was picked in
    /// `/models`. Borrowed, never freed through this field: the key the
    /// session started with (`App.init`'s caller keeps it for the process,
    /// exactly as it does `App.api_key`), a `/login`'s (held by
    /// `App.selected_api_key_owned`), or after `/logout` the Metask key
    /// `.env` holds (the host's layer, kept for the process).
    startup_key: []const u8,
    /// The newest `/v1/models` document that origin answered (owned), or null
    /// until one has.
    models_json: ?[]u8 = null,

    /// The route `config` starts on, or null when it starts on another one.
    /// `messages_url` is the session's Messages endpoint.
    pub fn of(config: types.Config, messages_url: []const u8) ?[]const u8 {
        if (config.metask_oauth_selected) return null;
        if (config.provider_kind != .anthropic) return null;
        if (config.provider_profile) |name| if (!std.ascii.eqlIgnoreCase(name, "metask")) return null;
        return gatewayOriginOf(messages_url);
    }

    /// `messages_url` without its `/v1/messages` path, or null when it does
    /// not end in one (the same rule `Client.fetchModelsList` derives its
    /// `/v1/models` URL by).
    pub const gatewayOriginOf = metask_listing_mod.gatewayOrigin;

    fn deinit(self: *MetaskKeyRoute, allocator: std.mem.Allocator) void {
        allocator.free(self.gateway_origin);
        if (self.models_json) |document| allocator.free(document);
        self.* = undefined;
    }
};

const PendingModelSwitchCompact = struct {
    previous_model: []u8,
    previous_context_window: u32,
    current_context_window: u32,
    settled: bool = false,
};

pub const SessionFactory = struct {
    const Id = @import("metacodes-base").util.session_id.SessionId;

    pub const Source = struct {
        config: types.Config,
        api_key: []const u8,
        metask_custom_base_url: bool = false,
        check_retired_stored_global: bool = false,
        cli_reasoning_effort_explicit: bool = false,
        model_named: bool = false,
    };

    config: types.Config,
    api_key: []const u8,
    first: ?*App = null,
    sync_mutex: sync.Mutex = .{},
    retired_model_owned: ?[]u8 = null,
    retired_base_url_owned: ?[]u8 = null,
    retired_web_search_url_owned: ?[]u8 = null,
    retired_web_search_model_owned: ?[]u8 = null,
    metask_custom_base_url: bool = false,
    check_retired_stored_global: bool = false,
    cli_reasoning_effort_explicit: bool = false,
    model_named: bool = false,

    pub fn take(gpa: std.mem.Allocator, source: Source, first: ?*App, keep_first: bool) !SessionFactory {
        if (first) |app| app.detachSigintAbort();
        errdefer if (first) |app| app.deinit();
        var factory = try init(gpa, source, first);
        if (keep_first) {
            factory.first = first;
        } else if (first) |app| app.deinit();
        return factory;
    }

    pub fn takeFirst(self: *SessionFactory) ?*App {
        const first = self.first;
        self.first = null;
        return first;
    }

    pub fn init(gpa: std.mem.Allocator, source: Source, first: ?*const App) !SessionFactory {
        var config = source.config;
        const state_root = try gpa.dupe(u8, if (first) |app| app.stateRoot() else config.state_root);
        errdefer gpa.free(state_root);
        const sessions = if (first) |app| app.sessionsRoot() else if (config.sessions_root.len > 0) config.sessions_root else state_root;
        const sessions_root = try gpa.dupe(u8, sessions);
        errdefer gpa.free(sessions_root);
        config.state_root = state_root;
        config.sessions_root = sessions_root;
        config.session_id = null;
        config.resume_session = null;
        var factory: SessionFactory = .{
            .config = config,
            .api_key = source.api_key,
            .metask_custom_base_url = source.metask_custom_base_url,
            .check_retired_stored_global = source.check_retired_stored_global,
            .cli_reasoning_effort_explicit = source.cli_reasoning_effort_explicit,
            .model_named = source.model_named,
        };
        if (first) |app| {
            if (app.retired_built_in_global_switched) {
                try factory.adoptRetiredSwitchLocked(gpa, app);
            }
            if (app.retired_built_in_global_checked) {
                factory.check_retired_stored_global = false;
            }
        }
        return factory;
    }

    fn adoptRetiredSwitchLocked(self: *SessionFactory, gpa: std.mem.Allocator, app: *const App) std.mem.Allocator.Error!void {
        if (self.retired_model_owned != null) return;
        const owned_model = try gpa.dupe(u8, app.activeModel());
        errdefer gpa.free(owned_model);
        const owned_base_url: ?[]u8 = if (app.config.base_url) |url| try gpa.dupe(u8, url) else null;
        errdefer if (owned_base_url) |url| gpa.free(url);
        var owned_ws_url: ?[]u8 = null;
        errdefer if (owned_ws_url) |url| gpa.free(url);
        var owned_ws_model: ?[]u8 = null;
        errdefer if (owned_ws_model) |model| gpa.free(model);
        var next_web_search = app.config.web_search;
        if (next_web_search) |*ws| {
            const url = try gpa.dupe(u8, ws.url);
            owned_ws_url = url;
            const model = try gpa.dupe(u8, ws.model);
            owned_ws_model = model;
            ws.url = url;
            ws.model = model;
        }
        self.retired_model_owned = owned_model;
        self.retired_base_url_owned = owned_base_url;
        self.retired_web_search_url_owned = owned_ws_url;
        self.retired_web_search_model_owned = owned_ws_model;
        self.config.model = owned_model;
        self.config.reasoning_effort = app.config.reasoning_effort;
        self.config.provider_kind = app.config.provider_kind;
        self.config.openai_protocol = app.config.openai_protocol;
        self.config.auth_scheme = app.config.auth_scheme;
        self.config.dialect = app.config.dialect;
        self.config.base_url = owned_base_url;
        self.config.web_search = next_web_search;
    }

    fn freeRetiredOwned(self: *const SessionFactory, gpa: std.mem.Allocator) void {
        if (self.retired_model_owned) |m| gpa.free(m);
        if (self.retired_base_url_owned) |url| gpa.free(url);
        if (self.retired_web_search_url_owned) |url| gpa.free(url);
        if (self.retired_web_search_model_owned) |m| gpa.free(m);
    }

    pub fn deinit(self: *const SessionFactory, gpa: std.mem.Allocator) void {
        if (self.first) |app| app.deinit();
        self.freeRetiredOwned(gpa);
        gpa.free(self.config.sessions_root);
        gpa.free(self.config.state_root);
    }

    pub fn files(self: *const SessionFactory, gpa: std.mem.Allocator, id: Id) !SessionFiles {
        return SessionFiles.init(gpa, self.config.sessions_root, id);
    }

    pub const PreflightError = session_host.PreflightError;

    pub fn takePool(gpa: std.mem.Allocator, source: Source, first: ?*App, keep_first: bool) !session_host.Pool {
        const factory = try take(gpa, source, first, keep_first);
        return @import("app/session_host.zig").takePool(gpa, factory);
    }

    pub fn preflight(self: *const SessionFactory, gpa: std.mem.Allocator, id: Id, restore: bool, diagnostic: *?[]u8) PreflightError!?SessionFiles {
        const saved = self.files(gpa, id) catch |err| switch (err) {
            error.NoHome => return if (restore) error.TranscriptNotFound else null,
            else => return error.CreateFailed,
        };
        errdefer saved.deinit(gpa);
        saved.checkWritable(gpa) catch |err| switch (err) {
            error.UnsupportedTranscriptFormat => {
                diagnostic.* = saved.unsupportedDiagnostic(gpa);
                return error.UnsupportedTranscriptFormat;
            },
            error.MetaTooLarge, error.InvalidMeta, error.OpenFailed, error.ReadFailed => return if (restore) error.RestoreFailed else error.CreateFailed,
            error.OutOfMemory => return error.CreateFailed,
        };
        const persisted = SessionFiles.hasTranscript(saved.dir);
        if (!persisted) {
            const raw_cwd = @import("metacodes-base").util.fs.getCwd(gpa) catch return error.CreateFailed;
            defer gpa.free(raw_cwd);
            const legacy_root: ?transcript.StateRoot = if (@import("metacodes-base").util.state_root.legacySessionsRoot()) |p| .{ .path = p } else null;
            const found_opt = transcript.resolveExistingSessionDirWithLegacyRoot(gpa, .{ .path = self.config.sessions_root }, legacy_root, raw_cwd, id) catch return error.CreateFailed;
            if (found_opt) |found| {
                defer found.deinit(gpa);
                if (!restore) {
                    if (SessionFiles.hasTranscript(found.path)) return error.TranscriptExists;
                    return saved;
                }
                transcript.checkWritableFormat(found.path, gpa) catch |err| switch (err) {
                    error.UnsupportedTranscriptFormat => {
                        diagnostic.* = SessionFiles.diagnosticAt(found.path, gpa);
                        return error.UnsupportedTranscriptFormat;
                    },
                    error.MetaTooLarge, error.InvalidMeta, error.OpenFailed, error.ReadFailed => return error.RestoreFailed,
                    error.OutOfMemory => return error.CreateFailed,
                };
                if (!SessionFiles.hasTranscript(found.path)) return error.TranscriptNotFound;
                return saved;
            }
            if (restore) return error.TranscriptNotFound;
            return saved;
        }
        if (!restore) return error.TranscriptExists;
        return saved;
    }

    pub fn open(self: *SessionFactory, gpa: std.mem.Allocator, io: std.Io, id: *const Id, restore: bool) !*App {
        self.sync_mutex.lock();
        var config = self.config;
        const check_retired = self.check_retired_stored_global;
        const metask_custom_base_url = self.metask_custom_base_url;
        const cli_reasoning_effort_explicit = self.cli_reasoning_effort_explicit;
        self.sync_mutex.unlock();

        config.session_id = id.asSlice();
        if (restore) config.resume_session = .{ .query = id.asSlice() };
        const app = try App.initWithOptions(gpa, io, config, self.api_key, .{
            .metask_custom_base_url = metask_custom_base_url,
            .check_retired_stored_global = check_retired,
            .cli_reasoning_effort_explicit = cli_reasoning_effort_explicit,
            .model_named = self.model_named,
        });
        if (app.transcript_meta_error) |err| if (err == error.MigrationLockBusy) {
            app.deinit();
            return error.MigrationLockBusy;
        };
        if (check_retired and app.retired_built_in_global_checked) {
            const adopt_err: ?std.mem.Allocator.Error = blk: {
                self.sync_mutex.lock();
                defer self.sync_mutex.unlock();
                if (self.check_retired_stored_global) {
                    if (app.retired_built_in_global_switched) {
                        self.adoptRetiredSwitchLocked(gpa, app) catch |err| break :blk err;
                    }
                    self.check_retired_stored_global = false;
                }
                break :blk null;
            };
            if (adopt_err) |err| {
                app.deinit();
                return err;
            }
        }
        return app;
    }
};

pub const SessionFiles = struct {
    cwd: []const u8,
    dir: []const u8,

    pub fn init(gpa: std.mem.Allocator, root: []const u8, id: @import("metacodes-base").util.session_id.SessionId) !SessionFiles {
        if (root.len == 0) return error.NoHome;
        const raw_cwd = try @import("metacodes-base").util.fs.getCwd(gpa);
        errdefer gpa.free(raw_cwd);
        const cwd = transcript.canonicalSessionCwd(gpa, raw_cwd) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidCwd => raw_cwd,
        };
        if (cwd.ptr != raw_cwd.ptr) gpa.free(raw_cwd);
        errdefer gpa.free(cwd);
        return .{ .cwd = cwd, .dir = try transcript.sessionDir(gpa, .{ .path = root }, cwd, id) };
    }

    pub fn deinit(self: SessionFiles, gpa: std.mem.Allocator) void {
        gpa.free(self.dir);
        gpa.free(self.cwd);
    }

    pub fn checkWritable(self: SessionFiles, gpa: std.mem.Allocator) !void {
        try transcript.checkWritableFormat(self.dir, gpa);
    }

    pub fn unsupportedDiagnostic(self: SessionFiles, gpa: std.mem.Allocator) ?[]u8 {
        return diagnosticAt(self.dir, gpa);
    }

    pub fn diagnosticAt(dir: []const u8, gpa: std.mem.Allocator) ?[]u8 {
        const info: transcript.FormatInfo = transcript.readFormatInfo(dir, gpa) catch .{ .format_version = transcript.FORMAT_VERSION + 1 };
        defer info.deinit(gpa);
        return transcript.formatUnsupportedDiagnostic(gpa, info) catch null;
    }

    pub fn hasTranscript(dir: []const u8) bool {
        var path_buffer: [std.fs.max_path_bytes + 1]u8 = undefined;
        const path = std.fmt.bufPrintZ(&path_buffer, "{s}/transcript.jsonl", .{dir}) catch return false;
        return pfs.exists(path.ptr);
    }
};

pub const App = struct {
    const HandedKey = struct { secret: []const u8, route: teammate_route.KeyRoute };

    /// Which provider's credential the live clients carry (`App.live_route`).
    pub const LiveRoute = struct {
        provider: provider_ids_mod.Slug,
        channel: ?provider_ids_mod.Slug = null,
        /// The credential is that provider's OAuth access token: the one thing
        /// the turn-boundary refresh may replace (`refreshRouteCredential`).
        oauth: bool,
    };

    const OAuthRenewalRoute = struct {
        provider: provider_ids_mod.Slug,
        exchange: union(enum) {
            metask,
            form: struct {
                token_url: []const u8,
                declared_client_id: ?[]const u8,
            },
        },

        const metask: OAuthRenewalRoute = .{ .provider = provider_ids_mod.Slug.lit("metask"), .exchange = .metask };

        fn createForm(
            allocator: std.mem.Allocator,
            provider_id: provider_ids_mod.Slug,
            token_url: []const u8,
            declared_client_id: ?[]const u8,
        ) error{OutOfMemory}!*OAuthRenewalRoute {
            const owned_url = try allocator.dupe(u8, token_url);
            errdefer allocator.free(owned_url);
            const owned_client = if (declared_client_id) |id| try allocator.dupe(u8, id) else null;
            errdefer if (owned_client) |id| allocator.free(id);
            const route = try allocator.create(OAuthRenewalRoute);
            route.* = .{ .provider = provider_id, .exchange = .{ .form = .{ .token_url = owned_url, .declared_client_id = owned_client } } };
            return route;
        }

        fn destroy(route: *OAuthRenewalRoute, allocator: std.mem.Allocator) void {
            switch (route.exchange) {
                .metask => {},
                .form => |endpoint| {
                    allocator.free(endpoint.token_url);
                    if (endpoint.declared_client_id) |id| allocator.free(id);
                },
            }
            allocator.destroy(route);
        }

        fn renews(route: *const OAuthRenewalRoute, provider_id: provider_ids_mod.Slug, token_url: []const u8, declared_client_id: ?[]const u8) bool {
            if (!route.provider.eql(provider_id)) return false;
            return switch (route.exchange) {
                .metask => false,
                .form => |endpoint| std.mem.eql(u8, endpoint.token_url, token_url) and
                    std.mem.eql(u8, endpoint.declared_client_id orelse "", declared_client_id orelse "") and
                    (endpoint.declared_client_id == null) == (declared_client_id == null),
            };
        }
    };

    allocator: std.mem.Allocator,
    config: types.Config,
    /// Owned `<$HOME>/.metacodes` when the host passed no `config.state_root`
    /// (embedders and tests that build an App directly); the CLI always passes one.
    state_root_default: ?[]u8 = null,
    api_key: []const u8,
    selected_api_key_owned: ?[]u8 = null,
    /// The key `selected_api_key_owned` held before `/login`, `/logout` or a
    /// `/models` pick replaced it (#485). A client may still borrow it (a
    /// `/models` key switch points them straight at it), so it stays readable
    /// for one more generation, as `route_strings` keeps a route's
    /// (`retireApiKey`).
    retired_api_key: ?[]u8 = null,
    api_key_catalog: api_keys_mod.Catalog,
    /// When `api_key_catalog` is filled: never on this route, or once, the
    /// first time the `/models` key menu needs it (`ensureApiKeyCatalog`).
    api_key_catalog_load: ApiKeyCatalogLoad = .off,
    /// The background `/v1/models` fetch a cache-served start runs, until the
    /// REPL takes its answer (`adoptModelCatalogRefresh`) or the App ends.
    models_refresh: ?*models_cache_mod.Refresh = null,
    /// A background fetch of OpenRouter's listing, for a start that found
    /// none kept or a day-old one, a sign-in in the TUI, or a retry from
    /// `/model` (`api/openrouter_catalog.zig`); the REPL takes it at the idle
    /// points it takes `models_refresh` at, and on its input loop's tick.
    openrouter_refresh: ?*openrouter_catalog_mod.Refresh = null,
    openrouter_refresh_shown: bool = false,
    openrouter_progress: struct { bytes: u64 = 0, at_ms: i64 = 0 } = .{},
    openrouter_failure: ?openrouter_catalog_mod.Failure = null,
    openrouter_background: bool = false,
    openrouter_retry_pause_ms: u32 = 2000,
    metask_session_list: metask_session_list_mod.Schedule = .{},
    metask_listed_beside: bool = false,
    metask_live_listing_complete: bool = false,
    metask_custom_base_url: bool = false,
    model_named: bool = false,
    retired_built_in_global_checked: bool = false,
    retired_built_in_global_switched: bool = false,
    metask_live_gateway: ?[]u8 = null,
    metask_live_previous_kept: ?[]u8 = null,
    startup_warned_model: ?[]const u8 = null,
    /// The REPL hosts this App: catalogs may refresh in the background
    /// (`InitOptions.models_cache`).
    background_catalogs: bool = false,
    model_switch_owned: ?[]u8 = null,
    // ── issue #16: the provider control plane this session talks to ─────────
    /// Registry + catalog + kernel, created on first use. Null until something
    /// asks for a provider view, so a session that never opens the picker pays
    /// nothing for it.
    provider_host: ?*provider_host_mod.Host = null,
    /// Set when the session runs the historical Metask API-key route; null on
    /// every other route. See `MetaskKeyRoute`.
    metask_key_route: ?MetaskKeyRoute = null,
    /// What the model route rests on (#484): bound, and where its credential
    /// came from (the banner names it), or unbound: no usable model, so
    /// nothing is sent until a route with a credential is chosen
    /// (`app/route_state.zig`). The host sets it (`InitOptions.route_state`);
    /// a committed `/model` choice binds it (`bindCommittedSelection`).
    route_state: route_state_mod.RouteState = .{ .bound = .unknown },
    /// Providers `<state root>/.env` holds keys for while naming none of them
    /// (#486), for the unbound reminder. Borrowed from the host.
    unchosen_local_providers: []const []const u8 = &.{},
    /// The route `<state root>/.env` configures, which `/logout` falls back
    /// to (#485): its preset, else its provider (#489). Borrowed from the
    /// host; null when it configures none.
    local_route: ?LocalRoute = null,
    /// Said once under the banner, one notice per line: a stored default
    /// passed over for want of a credential (#485), `.env`'s provider ranked
    /// below Metask, `.env` keys of several providers and none chosen (#486).
    /// Borrowed from the host.
    startup_notice: ?[]const u8 = null,
    startup_alert: ?[]const u8 = null,
    command_name: []const u8 = "",
    command_line_base_url: ?[]u8 = null,
    handed_key: ?HandedKey = null,
    /// `/login` sign-ins cancelled with Esc while their thread was still in a
    /// request it cannot abandon (the first device-code POST). The dialog
    /// closes at once; the thread is joined once it settles (`reapLoginWorkers`)
    /// or at exit.
    parked_login_workers: [4]?*login_worker.LoginWorker = .{null} ** 4,
    /// Strings a committed offer put into borrowing client fields. Owned here
    /// because `Client.base_url` and `api_key` are borrowed slices that must
    /// outlive every in-flight request.
    /// Strings a committed route lends to the live clients. Keeps one previous
    /// generation readable; see `app/route_strings.zig` for why.
    route_strings: route_strings_mod.RouteStrings = undefined,
    session_selection_dir: ?[]u8 = null,
    /// One OAuth session per provider, kept for the process.
    ///
    /// Single flight is a property of a `Session` object, so a fresh one per
    /// call would let two concurrent callers both refresh — and with a rotating
    /// refresh token the loser presents one the server already invalidated.
    /// Holding it here makes the guarantee real across callers rather than
    /// within one call.
    oauth_session: ?provider_oauth_mod.Session = null,
    oauth_session_provider: ?provider_ids_mod.Slug = null,
    oauth_session_guard: token_refresh_mod.SessionBorrowGate = .{},
    oauth_exchange_timeout_ms: u32 = oauth_exchange_mod.EXCHANGE_TIMEOUT_MS,
    oauth_shutdown_grace_ms: u32 = provider_oauth_mod.DEFAULT_SHUTDOWN_GRACE_MS,
    oauth_renewal_route: std.atomic.Value(?*const OAuthRenewalRoute) = .init(null),
    retained_renewal_routes: std.ArrayList(*OAuthRenewalRoute) = .empty,
    /// The route the live clients were last bound to (`bindCommittedSelection`),
    /// or null before the first bind, when it is the one the session started
    /// on (`liveRoute`). The kernel's effective selection can name another: a
    /// commit to the global or once scope binds the clients while a narrower
    /// scope still holds the previous route.
    live_route: ?LiveRoute = null,
    /// Last control-plane event projected into the TinyKG audit plane. Events
    /// are recorded once; a restart starts from the journal's current head
    /// rather than replaying a ring that may already have evicted.
    provider_audit_cursor: u64 = 0,
    session_follows_global: bool = false,
    /// 模型档位表(<state root>/config.json 的 model_tiers;null=未配置)。
    model_tiers_table: ?@import("metacodes-internal").api.model_tiers.TierTable = null,
    /// `config.json` `model_prices`, installed for every cost meter while this App lives.
    model_prices: ?[]@import("metacodes-internal").util.pricing.ModelPrice = null,
    pending_model_switch_compact: ?PendingModelSwitchCompact = null,
    // ── 会话身份(M6)──────────────────────────────────────────────────────
    /// 本 App 实例的会话标识。**cc-zig 的多 Session 模型 = 多个 App 实例,各为一个
    /// SessionContext(见下分区注释),共享一个进程。**
    /// **现状是 multi-session-READY,不是 DONE**:当前仍是一进程一 App 一 session
    /// (main 只 create 一个 App,无 sessions HashMap,无多线程跑多 run())。M1-M6 移除了
    /// 多 session 的**前提障碍**(清掉会串台的进程全局 permission/progress/ui-runner,给 App
    /// 身份 + session 路由通了),使"未来加 sessions map + 起多线程跑多个 App"成为可能;
    /// 但 M6 本身没有第二个 session 在跑。剩 g_abort_signal 待 M7 路由。
    /// session_id 用于把本会话的 emit/UiRequest 路由到对应 UI 视图。init 时 gen() 一个。
    /// **TODO**:本 id 与 transcript 目录名 id 是两个独立 gen(),将来应统一(App 生成、transcript 复用)。
    session_id: @import("metacodes-internal").core.session_id.SessionId = @import("metacodes-internal").core.session_id.SessionId.single,
    /// Sessions this foreground handed to the background with Ctrl+B, oldest
    /// first. A background job keeps its origin session for routing, so the
    /// foreground that rotated away from it would otherwise lose sight of it
    /// (#219); the agent tree and switcher show `agentJobScope()`, which adds
    /// these. `/resume` clears the list: the resumed conversation is not their
    /// successor. Owned by `allocator`.
    handed_off_sessions: std.ArrayList(@import("metacodes-internal").core.session_id.SessionId) = .empty,

    // ── ProcessContainer 区(进程级,逻辑上只读)──────────────────────────────
    // config / api_key / api_client / tool_defs / enabled_tool_names / skills / agents /
    // dyn_registry / settings / sandbox_settings / hooks / rule_set。
    // 逻辑上只读配置/能力。**当前每 App 各持一份**(各自 Client/SkillSet…)。真多 session 时,
    // tool_defs/skills/agents 可提取到共享 ProcessContainer(只读,省内存);**api_client 建议保持
    // per-session**(避免共享 http 连接的线程竞争,同 agent_job_registry 每 job 一个 Client)。
    // 这是 GUI 集成时的优化,非 M6 的活——此处仅画线,非已实现的物理共享。
    //
    // ── SessionContext 区(每会话独立可变;就是"一个 App = 一个 session"的本体)────
    // conversation / read_state / jobs / agent_jobs / tasks / cron_registry /
    // mcp_sessions / worktree_stack / abort / permission_ctx / session_rules /
    // usage / transcript_writer / active_skill /
    // cwd_abs / project_dir / system_prompt。
    // 这些是会话状态,每 App 实例独立 = 天然 per-session 隔离。
    // **注:此分区是注释级"地图"(未来真拆分的指引),非编译器 enforced 边界——
    //   加字段时自觉归对区。真拆 struct 时才需 enforcement。**
    conversation: Conversation,
    /// The I/O runtime the process runs on; shared with the kernel flows a
    /// command runs inline (`/login`, issue #33).
    io: std.Io,
    provider_io: *std.Io.Threaded,
    api_client: client_mod.Client,
    /// OpenAI 后端(config.provider_kind==.openai 时非 null)。与 api_client 二选一:
    /// provider() 据 config.provider_kind 选哪个的 .provider()。**core/UI 只见 App.provider()
    /// 返回的中立 Provider,不知道背后是哪家**(多 Provider 重构 P3 组装层)。
    openai_client: ?openai_mod.OpenAIClient = null,
    /// Gemini 后端(config.provider_kind==.gemini 时非 null)。持有状态缓存句柄表(C3)。
    gemini_client: ?gemini_mod.GeminiClient = null,
    /// Bedrock Converse backend (config.provider_kind==.bedrock 时非 null)。
    bedrock_client: ?bedrock_mod.BedrockClient = null,
    /// Held while a route switch builds a transport client and while it moves
    /// `config.provider_kind`, and by `cancelInFlightRequest`: another thread
    /// calling `provider()` would otherwise read the new kind before the new
    /// client is visible to it (or the client half-written). Clients are never
    /// freed before `deinit`, so this is the only window.
    route_mutex: sync.Mutex = .{},
    /// Built once, after every MCP server has reported (`publishMcpServers`:
    /// in `init`, or at the interactive REPL's first join point). An MCP
    /// change during the session publishes a new slice beside it
    /// (`publishToolGeneration`) and frees nothing, so the slices, the dynamic
    /// descriptions (`describe_fn`, env overrides) and `enabled_tool_names`
    /// live in `tool_defs_arena`, released in `deinit`. A description may also be a
    /// static string, so the defs are never freed one by one. Empty while
    /// `tool_surface` is not `.ready`.
    tool_defs: []json_mod.ToolDefinition,
    /// Whether `tool_defs`, `enabled_tool_names` and `system_prompt` have
    /// been built, or what they are waiting for.
    tool_surface: ToolSurface = .unbuilt,
    tool_defs_arena: std.heap.ArenaAllocator,
    /// 当前启用的工具名（含动态 Skill/MCP）。用于 system prompt 的 # Using your tools
    /// 段按工具集裁剪 + 构造 PromptContext。在 `tool_defs_arena` 里。
    enabled_tool_names: []const []const u8 = &.{},
    permission_ctx: permission_mod.PermissionContext,
    /// Session 级权限记忆(always-allow / session-deny)。挂到 permission_ctx.session_rules。
    /// 每 App(= 每 session)一份;多 Session 化后随 SessionContext 走,不再进程全局。
    session_rules: @import("metacodes-internal").permission.session_rules.SessionRules = .{},
    abort: AbortSignal,
    /// Ctrl+B 转后台请求信号(地址稳定:watcher 线程 store、agent_loop turn 边界 load)。
    /// 与 abort 分开:abort=用户中断(对话留前台),background=主对话转后台续跑。
    background_request: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    hosted: @import("metacodes-internal").core.hosted_session.HostedSession = .{},
    skills: SkillSet,
    /// Canonical Skill Runtime; `skills` above is only its legacy-shaped
    /// presentation/preload projection.
    skill_runtime: skill_cli_adapter.Runtime,
    /// `skillOverrides` from the Claude Code settings files. `skills` and
    /// `skill_runtime` point here; `/skills` changes it (`applySkillOverrides`).
    skill_overrides: skill_overrides_mod.Overrides,
    /// Host-admitted immutable plugin generation. The snapshot owns manifest
    /// descriptors/provenance and only projects bounded contributions into
    /// canonical registries; AgentLoop remains the sole orchestration owner.
    plugin_snapshot: ?*plugin_mod.runtime.Snapshot = null,
    read_state: ReadState,
    /// LSP 服务(默认开;`--no-lsp` 或创建失败时为 null)。Edit/Write finalizeWrite 取诊断,
    /// Read-outline 取符号。session 退出 shutdown。
    lsp_service: ?*@import("metacodes-internal").lsp.service.Service = null,
    /// Session transcript writer；失败初始化则保持 null（日志落盘 fallback）
    transcript_writer: ?transcript.Writer = null,
    borrowed_session_dir: ?[]u8 = null,
    transcript_conflict: ?@import("metacodes-internal").core.session_lock.LockHolder = null,
    transcript_format_unsupported: ?[]u8 = null,
    transcript_meta_error: ?anyerror = null,
    transcript_not_opened: ?transcript.FlushError = null,
    /// `sessionDir()` published for other threads (web `GET /spans`); kept in
    /// step with `transcript_writer` by `publishSessionDir`.
    session_dir_cell: @import("metacodes-internal").telemetry.store.DirCell = .{},
    /// 本 session 累计用量（跨多 turn）
    usage: UsageTotals = .{},
    /// Internal-only large-result projection/recovery counters. Evaluation
    /// and formal observation adapters may snapshot these; no UI owns them.
    tool_result_metrics: @import("metacodes-internal").core.tool_result_metrics.Metrics = .{},
    /// 本 session 的文件修改结果账本(见 core/file_change.zig)。Run 及其子执行产生的每条
    /// 文件修改都记这里,上层无需解析 tool_result 里工具私有的 gitDiff。
    ///
    /// **c_allocator 而非 app.allocator**:后台 subagent / swarm teammate 线程共享这个账本指针
    /// 并会往里写(见 agent.zig 三处 spawn 的 file_change_journal 透传)。Journal 的 mutex 只
    /// 串行化它自己的调用,串行化不了 allocator;App GPA 非线程安全(teammate.zig 头注已立此
    /// 铁律),拿它给 teammate 线程用就是堆损坏。init 在下面补上。
    file_change_journal: @import("metacodes-internal").core.file_change.Journal = .{ .allocator = undefined },
    /// 从 config.json 加载的细粒度权限规则；null 时仅靠四模式兜底
    rule_set: ?permission_mod.RuleSet = null,
    /// 5 层 settings 聚合(allow/ask/deny + additionalDirectories + disable flags)。
    /// 启动时 loader.load;挂到 permission_ctx.settings。
    settings: ?permission_mod.MergedSettings = null,
    /// Sandbox 配置(从 settings 的 sandbox 段解析,跨层合并)。
    sandbox_settings: ?@import("metacodes-internal").sandbox.config.SandboxSettings = null,
    /// PreToolUse hooks(从 settings.hooks.PreToolUse 解析)。
    hooks: ?@import("metacodes-internal").permission.hooks.HookSet = null,
    /// 最近一次 loadHooks 发现的坏配置(每处被跳过的文件/事件/entry/hook 一条)。
    /// 坏 hook 不报错只是永不触发——`/hooks` 列出,启动横幅与 `/doctor` 计数。
    hook_diagnostics: ?@import("metacodes-internal").permission.hooks.Diagnostics = null,
    /// 会话根目录:启动时对进程 cwd 拍的字符串快照。读它的有七处(Bash 子进程 chdir、
    /// Read/Write/Edit 的 base_dir、权限 match_ctx.cwd、沙箱 profile、系统提示词、
    /// project_dir、KG 项目目录),而 agent 的工作本身就会改名/搬走目录。写它的有三条路:
    /// `enterTeammateWorktree`(进程队友启动后换到自己的 worktree)、
    /// `refreshWorkspaceRoot`(每轮 run 装配前校验一次,改名了就整体跟过去)与
    /// `switchWorkingRoot`(EnterWorktree / ExitWorktree,run 中途也会发生;工具每次调用经
    /// HostServices.workingRoot 读当前值)。旧串一律退役,不释放。
    cwd_abs: ?[]u8 = null,
    /// `refreshWorkspaceRoot` 已就"目录不存在"提醒过(每个状态只提醒一次,不刷屏)。
    root_missing_warned: bool = false,
    /// 改名后退役的旧根 / 旧 project_dir / 旧 system prompt:不释放,留到 deinit。web 与 daemon
    /// 线程直接读 `cwdAbs()` / `project_dir_or_empty()`,正在跑的 run 也借着旧串;改名极少发生,
    /// 每次多留几个字符串,换来"借用者永不悬垂"。
    retired_workspace_strings: std.ArrayList([]u8) = .empty,
    /// 额外工作目录(--add-dir / settings additionalDirectories),已解析为**绝对路径**、
    /// owned(app.allocator)。loadSettings 每次重建(先 free 旧);消费点:
    /// permission match_ctx.additional_dirs(accept_edits scope 门)+ ToolContext.additional_dirs
    /// (sandbox 可写白名单)。null = 无。
    additional_dirs_abs: ?[]const []const u8 = null,
    /// **配置变更事件出口(U4)**:driver(TUI/web)经 setConfigEventSink 设。model/dirs/reasoning
    /// 单写侧(switchModel/addDirectory/setReasoningEffort)经它 emit config_changed;mode 走
    /// permission_ctx.event_sink(setConfigEventSink 同步设)。null = 无 UI/headless(不 emit)。
    config_event_sink: ?@import("metacodes-internal").core.protocol.ui_event.ConfigEventSink = null,
    /// **U5 B1:slice-safe snapshot 发布缓存**。UAF-critical slice(model/dirs)的 mutex 守护 owned dup，
    /// refresh 骑 emitConfig；/state(HTTP 线程)经 snapshotSlices 安全读。setConfigEventSink 装配时
    /// seed + 每 emit refresh。null 化在 deinit。见 SnapshotCache。
    snapshot_cache: ?SnapshotCache = null,
    /// 后台 Bash 作业注册表（失败初始化则 null）
    jobs: ?JobRegistry = null,
    /// 后台 subagent 作业注册表（Task run_in_background）。失败初始化则 null。
    agent_jobs: ?@import("metacodes-internal").core.agent_job_registry.AgentJobRegistry = null,
    /// Swarm 会话状态（teams/teammates）。lead(主 App)持有;TeamCreate 时惰性建 teammates
    /// registry。teammate 不 spawn teammate → subagent 侧不挂 swarm。
    swarm: @import("metacodes-internal").swarm.context.SwarmContext = undefined,
    /// 本 session 的 memdir 绝对路径(通道 B 自动记忆;`{home}/.metacodes/projects/<hash>/memory`,
    /// owned)。init 时算一次,挂 permission_ctx.memdir_abs(写豁免)。空串=禁用/无 home。
    memdir_abs: []u8 = &.{},
    /// TinyKG 客户端(记忆/计划/DAG;设计 KG_DESIGN v3-final)。null = 未初始化
    /// (缺 home 等);non-null 但 !ready = degraded。工具经 ctx.kg 拿指针。
    kg: ?@import("metacodes-internal").kg.client.KgClient = null,
    /// Starts this install's TinyKG service when a session needs it; owned
    /// here, shared by `kg` and every clone of it (address-stable).
    kg_autostart: ?*@import("metacodes-internal").kg.autostart.Autostart = null,
    /// per-project 指针目录 `{home}/.metacodes/projects/<hash>`(kg_root/kg_inbox 落此)。owned。
    kg_projects_dir: []u8 = &.{},
    kg_cwd: []const u8 = "",
    /// KG 启动注入快照(kg/inject.zig;owned)。空串=空态(不注入)。
    kg_summary: []u8 = &.{},
    kg_startup: ?*kg_startup.Startup = null,
    /// System-One advisor runtime (`packages/coding/src/jev/runtime.zig`); null = not configured.
    jev: ?*@import("metacodes-internal").jev.runtime.Runtime = null,
    /// 模型长任务 scratchpad（Task* 工具共享）
    tasks: TaskStore,
    /// Session-scoped objective state for /goal and /loop.
    goal_state: GoalState,
    /// Issue #277: charges `goal_state` for every Run on this App - REPL,
    /// web, daemon, headless alike - and writes goal.json when it changes.
    /// Set once `app` has its final address.
    goal_meter: ?@import("metacodes-internal").core.goal.Meter = null,
    /// 预构造的 system prompt（app 启动时一次性 build）。null = build 失败时降级为无 prompt。
    system_prompt: ?[]u8 = null,
    rsi_policy: ?@import("metacodes-internal").skills.rsi.Loaded = null,
    /// 首条 user-context message(CLAUDE.md 链 + AutoMem + currentDate,`<system-reminder>` 包裹)。
    /// init 时构建一次(memoize),agent_loop 每轮 prepend。owned;deinit free。
    /// null = 无记忆内容 / CLAUDE_CODE_DISABLE_CLAUDE_MDS。
    user_context: ?[]u8 = null,
    /// Issue #276: the date `user_context` states and the date the model was
    /// last told; runs announce a later local date once (agent_loop).
    time_announcer: ?@import("metacodes-internal").core.time_context.Announcer = null,
    session_start: i64 = 0,
    session_zone: time_context_mod.Zone = .utc_unknown,
    /// 运行时工具表（Skill + MCP 工具都注册到这里）。
    dyn_registry: DynRegistry,
    /// 已连接的 MCP server。每个 owns 一个 McpClient + McpSession（一一对应）。
    /// 退出时 deinit 反向关闭：先 session（释放 binding 内存）再 client（关 transport）。
    mcp_sessions: std.ArrayList(McpSessionEntry),
    /// Every configured MCP server and its startup outcome (for /mcp).
    mcp_report: McpReport = .{},
    mcp_unavailable: []const @import("metacodes-internal").core.mcp_session.McpUnavailable = &.{},
    /// Owns the resolved MCP configuration, the startup jobs and `mcp_report`
    /// (child of `allocator`, released in deinit). Null until MCP servers are
    /// loaded.
    mcp_arena: ?*std.heap.ArenaAllocator = null,
    /// MCP startup progress for renderers on any thread (counters only).
    mcp_status: mcp_startup.Status = .{},
    mcp_watch: ?mcp_hotplug.Watch = null,
    mcp_watch_dirty: bool = false,
    mcp_reload_ms: i64 = 0,
    mcp_known: std.StringHashMapUnmanaged(mcp_follow.Key) = .empty,
    mcp_known_mutex: sync.Mutex = .{},
    mcp_logins_tried: std.StringHashMapUnmanaged(mcp_hotplug.Observation) = .empty,
    mcp_reload_blocked: bool = false,
    mcp_bad_sources: std.ArrayList([]const u8) = .empty,
    mcp_hot: ?*mcp_startup.Startup = null,
    mcp_hot_arenas: std.ArrayList(*std.heap.ArenaAllocator) = .empty,
    mcp_events: std.ArrayList([]u8) = .empty,
    mcp_retired: std.ArrayList(McpSessionEntry) = .empty,
    mcp_session_configs: std.StringHashMapUnmanaged(mcp_config_mod.Server) = .empty,
    mcp_relists: std.ArrayList(*McpRelist) = .empty,
    skills_current: ?*SkillSet = null,
    skills_generations: std.ArrayList(*SkillSet) = .empty,
    skill_reload_ms: i64 = 0,
    skill_changed: std.ArrayList([]u8) = .empty,
    /// 当前激活的 skill 状态(allowed/disallowed 临时白黑名单)。
    /// 激活 Skill 工具时设;loop.zig 处理下条 user message 前清。
    active_skill: ?ActiveSkillState = null,
    /// 启动时缓存的 project root(沿 cwd 向上找 .git);null = 不在 git repo。
    /// 供 ${CLAUDE_PROJECT_DIR} 替换用。
    project_dir: ?[]u8 = null,
    /// 已加载的 subagent 定义集合(builtin + personal + project)。
    agents: AgentSet,
    /// 当前进入的 worktree 栈(支持嵌套)。EnterWorktree push,ExitWorktree pop。
    worktree_stack: std.ArrayList(WorktreeEntry),
    /// Session 级 cron 调度。CronCreate/Delete/List 用;REPL 读 prompt 前 collectDue。
    cron_registry: CronRegistry,
    /// 模型上下文窗口表(~/.metacode/models.toml)。api_client.model_context 借用它做 auto-compact 阈值。
    model_context: @import("metacodes-internal").api.model_context.ModelContext,

    /// What a host settles before `App.init` instead of leaving it to init.
    pub const MetaskStartListing = union(enum) {
        not_needed,
        live: struct { body: []const u8, at_ms: i64, complete: bool = true, previous_kept: ?[]const u8 = null },
        kept: []const u8,
        failed: []const u8,
    };

    pub const InitOptions = struct {
        metask_session: ?*?provider_oauth_mod.Session = null,
        metask_start_listing: MetaskStartListing = .not_needed,
        /// Answer `/v1/models` from the state root's copy of an earlier
        /// start's answer when it is fresh, refreshing it in the background
        /// (`api/models_cache.zig`). Only the REPL sets it: it is the host
        /// that takes the refreshed answer, at its idle points
        /// (`adoptModelCatalogRefresh`).
        models_cache: bool = false,
        /// Bound (and to what), or unbound (#484). An unbound App neither
        /// probes `/v1/models` nor opens a session directory for a new
        /// session; `api_key` is then empty and never sent.
        route_state: route_state_mod.RouteState = .{ .bound = .unknown },
        /// `App.unchosen_local_providers`; borrowed for the App's life.
        unchosen_local_providers: []const []const u8 = &.{},
        /// `App.local_route`; borrowed for the App's life.
        local_route: ?LocalRoute = null,
        /// `App.startup_notice`; borrowed for the App's life.
        startup_notice: ?[]const u8 = null,
        startup_alert: ?[]const u8 = null,
        command_name: []const u8 = "",
        command_line_base_url: ?[]const u8 = null,
        handed_key: ?[]const u8 = null,
        startup_warned_model: ?[]const u8 = null,
        metask_custom_base_url: bool = false,
        check_retired_stored_global: bool = false,
        cli_reasoning_effort_explicit: bool = false,
        model_named: bool = false,
    };

    pub const LocalRoute = presets_mod.LocalRoute;

    pub fn init(
        allocator: std.mem.Allocator,
        io: std.Io,
        config: types.Config,
        api_key: []const u8,
    ) !*App {
        return initWithOptions(allocator, io, config, api_key, .{});
    }

    pub fn initWithOptions(
        allocator: std.mem.Allocator,
        io: std.Io,
        config: types.Config,
        initial_key: []const u8,
        options: InitOptions,
    ) !*App {
        const app = try allocator.create(App);
        errdefer allocator.destroy(app);
        const provider_io = try allocator.create(std.Io.Threaded);
        errdefer allocator.destroy(provider_io);
        provider_io.* = provider_factory_mod.providerIo(allocator, .{});
        errdefer provider_io.deinit();
        var active_config = config;
        if (!config.permission_mode_explicit) active_config.permission_mode = @import("metacodes-internal").permission.settings.startupMode(null);
        active_config.preview = try @import("metacodes-internal").core.file_config.resolvePreview(allocator, config.state_root, config.preview);

        const state_root_default = if (active_config.state_root.len == 0)
            if (platform_paths.homeDir()) |home| try @import("metacodes-internal").util.state_root.legacyDefault(allocator, home) else null
        else
            null;
        errdefer if (state_root_default) |root| allocator.free(root);
        if (state_root_default) |root| active_config.state_root = root;

        var login: ?provider_oauth_mod.Session = null;
        errdefer if (login) |*session| session.deinit();
        var owned_key: ?[]u8 = null;
        errdefer if (owned_key) |key| provider_oauth_mod.secureFree(allocator, key);
        if (config.metask_oauth_selected and std.ascii.eqlIgnoreCase(config.provider_profile orelse "", "metask")) {
            if (options.metask_session) |slot| {
                login = slot.* orelse return error.NoTokens;
                slot.* = null;
            } else {
                login = try provider_oauth_mod.Session.initHome(allocator, active_config.state_root, provider_ids_mod.Slug.lit("metask"));
                if (!try login.?.load()) return error.NoTokens;
            }
            const tokens = login.?.tokens orelse return error.NoTokens;
            if (config.metask_session_gateway) |expected| {
                if (!std.mem.eql(u8, expected, tokens.gateway_url orelse "")) return error.GatewayChanged;
            }
            if (options.route_state != .unbound and (options.metask_session != null or config.metask_session_gateway == null)) {
                if (!std.mem.eql(u8, initial_key, tokens.access_token)) return error.GatewayChanged;
            }
            if (options.metask_session == null)
                owned_key = try oauth_exchange_mod.metaskAccessToken(&login.?, provider_io.io(), @import("metacodes-internal").util.time.nowUnix(), oauth_exchange_mod.EXCHANGE_TIMEOUT_MS);
        }
        const api_key = owned_key orelse initial_key;
        // 顺序：先把 conversation/skills/jobs/tasks/abort 等"空壳"放好,
        // 然后注册动态工具（Skill 需要 &app.skills 指针）,
        // 最后 toToolDefinitionsWithDyn 一次性构造给 API 的 tool 清单。
        app.* = .{
            .allocator = allocator,
            .config = active_config,
            .state_root_default = state_root_default,
            .oauth_session = login,
            .oauth_session_provider = if (login != null) provider_ids_mod.Slug.lit("metask") else null,
            .api_key = api_key,
            .api_key_catalog = api_keys_mod.Catalog.init(allocator),
            .route_strings = route_strings_mod.RouteStrings.init(allocator),
            .route_state = options.route_state,
            .unchosen_local_providers = options.unchosen_local_providers,
            .local_route = options.local_route,
            .startup_notice = options.startup_notice,
            .startup_alert = options.startup_alert,
            .command_name = options.command_name,
            .openrouter_background = options.models_cache and !@import("metacodes-internal").platform.paths.envIsPresent("METACODES_NO_PROBE"),
            .metask_session_list = .{ .background = options.models_cache and !@import("metacodes-internal").platform.paths.envIsPresent("METACODES_NO_PROBE") },
            .startup_warned_model = options.startup_warned_model,
            .metask_custom_base_url = options.metask_custom_base_url,
            .model_named = options.model_named,
            // 本会话身份(路由 + transcript 目录)。`--session <id>` 显式指定(subprocess resume 复用
            // 挂起 session 的目录,task#20);否则 gen 新的。非法/非 24-char id 回退 gen。
            .session_id = if (config.session_id) |s|
                (@import("metacodes-internal").core.session_id.SessionId.fromSlice(s) orelse @import("metacodes-internal").core.session_id.gen())
            else
                @import("metacodes-internal").core.session_id.gen(),
            .conversation = Conversation.init(allocator),
            .file_change_journal = @import("metacodes-internal").core.file_change.Journal.init(std.heap.c_allocator),
            .io = io,
            .provider_io = provider_io,
            .api_client = client_mod.Client.initWithBaseUrl(allocator, provider_io.io(), api_key, config.model, config.base_url),
            .tool_defs = &.{}, // 占位，下面重建
            .tool_defs_arena = std.heap.ArenaAllocator.init(allocator),
            .permission_ctx = permission_mod.createContext(active_config.permission_mode, allocator),
            .abort = AbortSignal.init(),
            .skills = SkillSet.init(allocator),
            .skill_runtime = skill_cli_adapter.Runtime.init(allocator, io),
            .skill_overrides = skill_overrides_mod.Overrides.init(allocator),
            .read_state = ReadState.init(allocator),
            .tasks = TaskStore.init(allocator),
            .goal_state = GoalState.init(allocator),
            .dyn_registry = DynRegistry.init(allocator),
            .mcp_sessions = .empty,
            .agents = AgentSet.init(allocator),
            .worktree_stack = .empty,
            .cron_registry = CronRegistry.init(allocator),
            .model_context = @import("metacodes-internal").api.model_context.ModelContext.init(allocator),
        };
        app.api_client.observe_io.bind(&app.api_client.http_client);
        app.permission_ctx.sessions_root_abs = app.sessionsRoot();
        app.permission_ctx.state_root_abs = app.stateRoot();
        login = null;
        errdefer if (app.oauth_session) |*session| session.deinit();
        if (owned_key) |key| app.route_strings.installSecret(key);
        owned_key = null;
        errdefer app.route_strings.deinit();
        errdefer app.tool_defs_arena.deinit();

        if (app.config.rsi) {
            const path = config.rsi_policy_path orelse return error.SkillPolicyRequired;
            app.rsi_policy = try @import("metacodes-internal").skills.rsi.Loaded.load(allocator, path);
        }
        errdefer if (app.rsi_policy) |*policy| policy.deinit();

        // OpenAI 后端:仅当 provider_kind==.openai 才建(chat/completions 或 Responses,
        // 按 config.openai_protocol 显式选择)。base_url 复用 config.base_url(record/replay
        // 指 MockServer);null → 按 protocol 选 OpenAI 官方端点。
        if (config.provider_kind == .openai) {
            app.openai_client = openai_mod.OpenAIClient.init(allocator, provider_io.io(), api_key, config.model, config.base_url);
            app.openai_client.?.observe_io.bind(&app.openai_client.?.http_client);
            app.openai_client.?.protocol = config.openai_protocol;
            app.openai_client.?.web_search = config.web_search;
            app.openai_client.?.max_tokens_override = config.max_tokens;
            app.openai_client.?.auth_scheme = config.auth_scheme;
            app.openai_client.?.reasoning_effort = config.reasoning_effort;
            app.openai_client.?.overrides = buildOverridesFromConfig(config);
            app.openai_client.?.token_refresh.setRenewal(app.tokenRenewalHook());
        }
        app.api_client.token_refresh.setRenewal(app.tokenRenewalHook());
        // Gemini 后端:仅当 provider_kind==.gemini 才建(讲 generateContent 协议 + 有状态缓存)。
        if (config.provider_kind == .gemini) {
            app.gemini_client = gemini_mod.GeminiClient.init(allocator, provider_io.io(), api_key, config.model, config.base_url);
            app.gemini_client.?.observe_io.bind(&app.gemini_client.?.http_client);
            app.gemini_client.?.overrides = buildOverridesFromConfig(config);
            app.gemini_client.?.max_tokens_override = config.max_tokens;
        }
        // Bedrock 后端:仅当 provider_kind==.bedrock 才建(Converse + AWS event stream)。
        if (config.provider_kind == .bedrock) {
            app.bedrock_client = initBedrockClient(allocator, provider_io.io(), api_key, config.model, config.base_url, config);
            app.bedrock_client.?.observe_io.bind(&app.bedrock_client.?.http_client);
        }

        // A Metask login is process-scoped: retain the same Session object
        // used by turn-boundary refresh so a gateway 401 can force-refresh the
        // rotating token without opening a second single-flight domain.
        if (app.oauth_session != null) app.armMetaskRefresh(true);

        // 启动时先事务化解析 CLI data packages，再由 canonical Runtime 一次性解析
        // enterprise / personal / project / plugin Skill sources。插件失败不降级：用户
        // 显式声明的 package 若不可信或 Host 不支持，启动必须 fail closed。
        const cwd_for_skills = @import("metacodes-internal").util.fs.getCwd(allocator) catch null;
        defer if (cwd_for_skills) |c| allocator.free(c);
        if ((config.plugin_dirs != null or config.process_plugin_dirs != null) and cwd_for_skills == null)
            return error.GetCwdFailed;
        app.plugin_snapshot = try buildCliPluginSnapshot(
            allocator,
            cwd_for_skills orelse "",
            @import("metacodes-internal").platform.paths.homeDir() orelse "",
            config.plugin_dirs,
            config.process_plugin_dirs,
        );
        // Bind every App-owned provider path to one immutable resolver. The
        // clients are allocated before package discovery, but no model request
        // is admitted before this point. Snapshot destruction happens only
        // after clients, subagents, and swarm workers have drained.
        const app_dialect_resolver = if (app.plugin_snapshot) |snapshot|
            snapshot.dialectResolver()
        else
            dialect_mod.Resolver.builtin();
        app.api_client.dialect_resolver = app_dialect_resolver;
        // issue #16: the resolved offer's provider-declared auth scheme. Null
        // (no `--provider`) keeps the historical bearer header byte for byte.
        app.api_client.auth_scheme = config.auth_scheme;
        const bound = app.route_state == .bound;
        if (bound and app.config.dialect.bound() == null and app.config.dialect.request_profile == null and
            (MetaskKeyRoute.of(app.config, app.api_client.base_url) != null or std.ascii.eqlIgnoreCase(config.provider_profile orelse "", "metask")))
        {
            app.config.dialect = .{ .route = .metask };
        }
        // The route's declared vendor dialect, like the auth scheme.
        app.api_client.declared_dialect = app.config.dialect;
        if (app.openai_client) |*client| {
            client.dialect_resolver = app_dialect_resolver;
            client.declared_dialect = app.config.dialect;
        }
        if (app.gemini_client) |*client| {
            client.dialect_resolver = app_dialect_resolver;
            client.declared_dialect = app.config.dialect;
        }
        if (app.bedrock_client) |*client| {
            client.dialect_resolver = app_dialect_resolver;
            client.declared_dialect = app.config.dialect;
            client.auth_scheme = config.auth_scheme;
        }
        const plugin_skill_sources = if (app.plugin_snapshot) |snapshot| snapshot.skill_sources else &.{};
        const plugin_agent_sources = if (app.plugin_snapshot) |snapshot| snapshot.agent_sources else &.{};
        if (cwd_for_skills) |cwd| {
            var add_dir_scratch = std.heap.ArenaAllocator.init(allocator);
            defer add_dir_scratch.deinit();
            const skill_add_dirs = cliAddDirs(add_dir_scratch.allocator(), config.add_dirs, cwd) catch &.{};
            app.skill_runtime.loadDefaultWithExtraSources(
                cwd,
                @import("metacodes-internal").platform.paths.homeDir() orelse "",
                app.stateRoot(),
                skill_add_dirs,
                if (app.plugin_snapshot != null) "plugin-generation-1" else "",
                plugin_skill_sources,
                &app.skills,
            ) catch |err| {
                @import("metacodes-internal").util.log.warn(
                    "skill",
                    "canonical catalog load failed: {s}",
                    .{@errorName(err)},
                );
            };
        }
        // 加载 subagent 定义(builtin + namespaced plugin + personal + project)
        app.agents.loadFromStandardPathsWithPluginSources(
            cwd_for_skills orelse "",
            plugin_agent_sources,
            app.stateRoot(),
            null,
        ) catch |err| {
            if (app.plugin_snapshot != null) return err;
        };
        // 缓存 project root(供 ${CLAUDE_PROJECT_DIR} 替换)
        if (cwd_for_skills) |cwd| {
            app.project_dir = @import("metacodes-internal").util.path.findRepoRoot(allocator, cwd) catch null;
            app.cwd_abs = allocator.dupe(u8, cwd) catch null;
        }

        // 模型档位表(model_tiers):同一份 <state root>/config.json。解析失败降级为
        // 未配置(档位名全 inherit)并告警——配置拼写错误不该炸启动,但绝不静默。
        if (app.stateRoot().len > 0) {
            app.model_tiers_table = @import("metacodes-internal").api.model_tiers.loadFromHome(allocator, app.stateRoot()) catch |err| tier_err: {
                @import("metacodes-internal").util.log.warn("config", "model_tiers 解析失败({s}),按未配置处理", .{@errorName(err)});
                break :tier_err null;
            };
            app.model_prices = pricing.loadConfiguredFromHome(allocator, app.stateRoot()) catch |err| prices_err: {
                @import("metacodes-internal").util.log.warn("config", "model_prices 解析失败({s}),按内置价格表计费", .{@errorName(err)});
                break :prices_err null;
            };
            if (app.model_prices) |prices| pricing.installConfigured(prices);
        }

        // Session 级权限记忆挂到 permission_ctx(persist 路径复用 match_ctx.home/project_root,
        // 在 settings 加载处统一设,无需独立 persist context)。
        app.permission_ctx.session_rules = &app.session_rules;
        // The App's settings loader reads `.claude/settings*.json` back on the
        // next start, so here an "allow always" answer may outlive the Session.
        app.permission_ctx.always_allow = .settings_file;
        app.permission_ctx.session = app.session_id; // 权限对话框路由到本会话视图(M5/M6)

        // `skillOverrides` (user < project < local settings) shape the Skill
        // listings below and gate every activation from here on. The local
        // layer lives where `/skills` writes it: the project root, or the
        // working directory outside a repository (Claude Code).
        app.skill_overrides.load(
            @import("metacodes-internal").platform.paths.homeDir() orelse "",
            app.project_dir orelse app.cwd_abs,
        ) catch |err| {
            @import("metacodes-internal").util.log.warn("skill", "skillOverrides not loaded: {s}", .{@errorName(err)});
        };
        app.skill_runtime.overrides = &app.skill_overrides;
        app.skills.overrides = &app.skill_overrides;

        // Model-facing Skill is present only when the canonical snapshot has
        // at least one model-invocable record.
        if (app.skill_runtime.hasModelInvocable()) {
            skill_tool_mod.registerSkillTool(&app.dyn_registry, &app.skill_runtime) catch |err| {
                @import("metacodes-internal").util.log.warn("skill", "register Skill tool failed: {s}", .{@errorName(err)});
            };
        }

        // Process tools enter the CLI through its canonical typed dynamic
        // registry. Definitions borrow the immutable snapshot (destroyed only
        // after dyn_registry), while typed artifact receipts pass through the
        // same isolated adapter used by AgentRuntime without flattening.
        if (app.plugin_snapshot) |snapshot| {
            for (snapshot.process_tools) |*tool| {
                try app.dyn_registry.registerBorrowedDefinitionBody(
                    tool.definition,
                    executeCliProcessTool,
                    @ptrCast(@constCast(tool)),
                    .execute,
                );
            }
        }

        // MCP servers connect from here on, each on a worker thread, while the
        // rest of init runs; failures are logged one by one and never stop the
        // start. Their tools are registered, and the tool surface built, only
        // once every server has reported (`publishMcpServers` below, or the
        // REPL's first join point).
        if (!app.defersMcpStartupToTeammateWorktree()) app.beginMcpStartup();
        // A failed init frees the App the workers count into: stop them first.
        errdefer app.cancelMcpStartup();

        // 加载模型上下文窗口表(~/.metacode/models.toml)并挂到 client。
        // precedence 高于 probe → auto-compact 阈值优先用此表(offline 可靠 + 用户可编辑)。
        app.model_context.loadOrBundle(app.stateRoot());
        app.api_client.model_context = &app.model_context;
        if (app.openai_client) |*client| {
            client.model_context = &app.model_context;
        }
        if (app.gemini_client) |*client| {
            client.model_context = &app.model_context;
        }
        if (app.bedrock_client) |*client| {
            client.model_context = &app.model_context;
        }

        // Metask's authenticated catalog is authoritative for this session.
        // Fetch it with the bearer (or, when the gateway does not answer,
        // take the copy kept from an earlier answer), project
        // limits/capabilities into the provider host, and retain unknown
        // fields as unknown rather than inheriting the historical static
        // inventory.
        errdefer app.metask_session_list.deinit(allocator);
        errdefer if (app.metask_live_gateway) |gw| allocator.free(gw);
        errdefer if (app.metask_live_previous_kept) |kept_body| allocator.free(kept_body);
        if (config.metask_oauth_selected) if (config.provider_profile) |profile_name| if (std.ascii.eqlIgnoreCase(profile_name, "metask")) metask_catalog: {
            if (app.oauth_session) |*session| if (session.tokens) |tokens| {
                var gateway_buffer: [1024]u8 = undefined;
                const requested = if (config.base_url) |base_url| metask_listing_mod.requestGateway(&gateway_buffer, base_url) else (metask_oauth_mod.modelGateway(tokens.gateway_url) catch null);
                const gateway = requested orelse {
                    @import("metacodes-internal").util.log.warn("catalog", "Metask gateway origin unavailable; keeping the compiled route", .{});
                    break :metask_catalog;
                };
                const session_route: metask_listing_mod.Route = .{ .session = .{ .gateway = gateway, .bearer = tokens.access_token } };
                app.metask_session_list.begin(app.allocator, gateway) catch |err| {
                    @import("metacodes-internal").util.log.warn("catalog", "Metask model list refresh not set up: {s}", .{@errorName(err)});
                };
                const handed: ?[]const u8 = switch (options.metask_start_listing) {
                    .live => |live| live.body,
                    .kept => |body| body,
                    .not_needed, .failed => null,
                };
                const prior_kept_before_fetch = if (options.metask_start_listing == .not_needed) metask_listing_mod.kept(app.allocator, app.stateRoot(), session_route) else null;
                defer if (prior_kept_before_fetch) |body| app.allocator.free(body);
                var fetched_complete = false;
                const fetched: ?[]u8 = if (options.metask_start_listing != .not_needed) null else switch (metask_listing_mod.fetch(app.allocator, provider_io.io(), session_route, metask_listing_mod.LISTING_DEADLINE_MS)) {
                    .body => |body| blk: {
                        fetched_complete = true;
                        break :blk body;
                    },
                    .truncated => |body| body,
                    .refused => blk: {
                        @import("metacodes-internal").util.log.warn("catalog", "Metask /v1/models fetch failed: the sign-in was refused", .{});
                        break :blk null;
                    },
                    .failed => |why| blk: {
                        @import("metacodes-internal").util.log.warn("catalog", "Metask /v1/models fetch failed: {s}", .{why});
                        break :blk null;
                    },
                };
                defer if (fetched) |body| app.allocator.free(body);
                const truncated_live = (fetched != null and !fetched_complete) or
                    (options.metask_start_listing == .live and !options.metask_start_listing.live.complete);
                const remembered_fallback = if (truncated_live) metask_listing_mod.rememberedCopy(app.allocator, app.stateRoot(), session_route) else null;
                defer if (remembered_fallback) |body| app.allocator.free(body);
                const disk_kept_fallback = if (truncated_live and remembered_fallback == null and prior_kept_before_fetch == null)
                    metask_listing_mod.kept(app.allocator, app.stateRoot(), session_route)
                else
                    null;
                defer if (disk_kept_fallback) |body| app.allocator.free(body);
                const kept_list: ?[]const u8 = prior_kept_before_fetch orelse disk_kept_fallback;
                const now_ms = @import("metacodes-internal").util.time.nowMs();
                app.metask_session_list.missedAtStart(now_ms);
                const fallback_complete: ?[]const u8 = if (truncated_live) (remembered_fallback orelse kept_list) else null;
                const live_or_kept = fetched orelse handed orelse kept_list orelse break :metask_catalog;
                const gateway_owned = !options.metask_custom_base_url and
                    routing_mod.sessionGatewayMatches(session, gateway) and
                    (if (config.base_url) |base_url| routing_mod.requestGatewayMatches(base_url, gateway) else true);
                const host = app.providerHost() catch |err| {
                    @import("metacodes-internal").util.log.warn("catalog", "Metask provider host unavailable: {s}", .{@errorName(err)});
                    break :metask_catalog;
                };
                var active_listing: []const u8 = live_or_kept;
                if (truncated_live) {
                    var adopted_fallback = false;
                    if (fallback_complete) |prev| {
                        if (host.ingestMetask(gateway, prev, .messages_and_chat)) |_| {
                            active_listing = prev;
                            metask_listing_mod.rememberInMemory(app.stateRoot(), session_route, prev);
                            @import("metacodes-internal").util.log.warn("catalog", "Metask's model list is the one kept from an earlier answer", .{});
                            adopted_fallback = true;
                        } else |_| {}
                    }
                    if (!adopted_fallback) {
                        if (host.ingestMetask(gateway, live_or_kept, .messages_and_chat)) |_| {} else |err| {
                            @import("metacodes-internal").util.log.warn("catalog", "Metask model ingestion failed: {s}", .{@errorName(err)});
                        }
                    }
                } else if (host.ingestMetask(gateway, live_or_kept, .messages_and_chat)) |_| {
                    if (fetched != null and fetched_complete) {
                        metask_listing_mod.keep(app.allocator, app.stateRoot(), session_route, live_or_kept);
                        app.metask_session_list.listedAt(now_ms);
                        if (gateway_owned) {
                            app.metask_live_listing_complete = true;
                            app.metask_live_gateway = app.allocator.dupe(u8, gateway) catch null;
                            app.metask_live_previous_kept = if (prior_kept_before_fetch) |b| app.allocator.dupe(u8, b) catch null else null;
                        }
                    } else if (options.metask_start_listing == .live and options.metask_start_listing.live.complete) {
                        metask_listing_mod.rememberInMemory(app.stateRoot(), session_route, live_or_kept);
                        app.metask_session_list.listedAt(options.metask_start_listing.live.at_ms);
                        if (gateway_owned) {
                            app.metask_live_listing_complete = true;
                            app.metask_live_gateway = app.allocator.dupe(u8, gateway) catch null;
                            app.metask_live_previous_kept = if (options.metask_start_listing.live.previous_kept) |b| app.allocator.dupe(u8, b) catch null else null;
                        }
                    } else {
                        metask_listing_mod.rememberInMemory(app.stateRoot(), session_route, live_or_kept);
                        @import("metacodes-internal").util.log.warn("catalog", "Metask's model list is the one kept from an earlier answer", .{});
                    }
                } else |err| {
                    @import("metacodes-internal").util.log.warn("catalog", "Metask model ingestion failed: {s}", .{@errorName(err)});
                }
                // The route selected before App construction was derived
                // from this same gateway origin; re-seed it after the
                // dynamic profile replacement so picker/turn-boundary
                // state points at the new offer generation.
                app.seedStartupSelection(host);
                app.api_client.catalog.loadFromModelsListJson(active_listing) catch |err| {
                    @import("metacodes-internal").util.log.debug("catalog", "Metask client catalog parse failed: {s}", .{@errorName(err)});
                };
                app.syncClientCatalogs();
                // No snapshot refresh here: the registry and swarm do not exist yet; their
                // first snapshot is taken from the fully loaded catalog at registry init below.
            };
        };

        // 探测 <base_url>/v1/models 取 model catalog（max_tokens）。失败静默，走本地 fallback。
        // METACODES_NO_PROBE=1 跳过：离线/沙箱/TTY 测试下 probeModels 的网络调用会 hang,
        // 跳过让 REPL 立即可用(走本地 model 单价表)。
        // **仅 anthropic 模式 probe**:probeModels 打 Anthropic 的 /v1/models,openai 模式下
        // api_client 是死资源、且其 base_url 指向 Anthropic 端点——probe 它=对错端点发真请求
        // (用真 key),必须跳过。OpenAI/Gemini 的 context window 走 ModelContext，未命中时
        // 才退回各 client 的硬编码默认值。
        const metask_session_active =
            std.ascii.eqlIgnoreCase(config.provider_profile orelse "", "metask") and
            app.oauth_session != null;
        // Recorded whether or not the probe below runs or answers: a later
        // `/models` key switch probes this same gateway again.
        if (bound) if (MetaskKeyRoute.of(app.config, app.api_client.base_url)) |origin| {
            app.metask_key_route = .{ .gateway_origin = try allocator.dupe(u8, origin), .startup_key = api_key };
        };
        errdefer if (app.metask_key_route) |*route| route.deinit(allocator);
        if (bound) app.listMetaskBeside();
        if (config.provider_kind == .anthropic) {
            if (!bound) {
                @import("metacodes-internal").util.log.debug("catalog", "probeModels skipped (no model is set up)", .{});
            } else if (namedByStartAlias(app.allocator, config.provider_profile)) {
                @import("metacodes-internal").util.log.debug("catalog", "probeModels skipped ({s} is an alias that starts on the compiled list)", .{config.provider_profile.?});
            } else if ((!@import("metacodes-internal").platform.paths.envIsPresent("METACODES_NO_PROBE") or options.metask_start_listing == .kept) and !metask_session_active) {
                // The account's key list waits for the `/models` key menu (ensureApiKeyCatalog).
                app.api_key_catalog_load = .deferred;
                app.loadModelCatalog(options.models_cache, options.metask_start_listing);
                app.syncClientCatalogs();
                app.background_catalogs = options.models_cache;
            } else {
                @import("metacodes-internal").util.log.debug("catalog", "probeModels skipped (METACODES_NO_PROBE)", .{});
            }
            // CLI --max-tokens 覆盖
            app.api_client.setMaxTokensOverride(config.max_tokens);
            app.api_client.reasoning_effort = config.reasoning_effort;
        } else if (config.provider_kind == .openai and bound and !metask_session_active and
            !namedByStartAlias(app.allocator, config.provider_profile) and
            (app.config.dialect.bound() == .metask or std.ascii.eqlIgnoreCase(config.provider_profile orelse "", "metask")))
        {
            app.loadMetaskChatKeyCatalog(provider_io.io(), api_key, options.models_cache, options.metask_start_listing);
        } else {
            @import("metacodes-internal").util.log.debug("catalog", "probeModels skipped (provider={s})", .{@tagName(config.provider_kind)});
        }

        // 初始化 transcript writer：需要 cwd + HOME
        // A new unbound session makes no session directory (#484): nothing
        // can happen in it worth keeping until a route binds, which opens the
        // writer then (`adoptBoundRoute`). A resumed one reopens its own.
        if (config.teammate_name.len > 0) {
            app.initBorrowedSessionDir() catch |err| {
                @import("metacodes-internal").util.log.warn("transcript", "borrowed session dir failed: {s}", .{@errorName(err)});
            };
        } else if (bound or config.session_id != null) app.initTranscriptWriter(if (config.resume_session != null) .resume_existing else .create_or_open) catch |err| {
            @import("metacodes-internal").util.log.warn("transcript", "init failed: {s} (session will not persist)", .{@errorName(err)});
        };

        // 计算本 session 的 memdir 路径(通道 B 自动记忆)+ mkdir + 挂权限豁免。
        app.initMemdir();

        // 初始化 TinyKG(记忆/计划/DAG 真相源)。best-effort:失败 → kg=null/degraded,
        // 注入段不出现；允许 TinyKG 的 treatment 仍广告工具并显式返回 kg_unavailable。
        app.initKg();

        // System-One advisor (Jev): METACODES_JEV_* over `jev` in
        // <state root>/config.json over the built-in default (CLI only).
        // Off with an empty url. Never fatal.
        app.jev = @import("metacodes-internal").jev.runtime.load(app.allocator, app.api_client.http_client.io, app.homeDir(), app.stateRoot(), app.config.jev_builtin_default);

        // 从 config.json 加载 permission_rules（旧 schema，向后兼容）
        app.loadPermissionRules() catch |err| {
            @import("metacodes-internal").util.log.debug("permission", "no rules loaded: {s}", .{@errorName(err)});
        };

        // 加载 5 层 settings（新 schema permissions.allow/ask/deny）并挂到 permission_ctx
        app.loadSettings() catch |err| {
            @import("metacodes-internal").util.log.debug("permission", "no settings loaded: {s}", .{@errorName(err)});
        };
        if (!app.config.permission_mode_explicit) {
            const startup = @import("metacodes-internal").permission.settings.startupMode(if (app.settings) |*merged| merged else null);
            app.config.permission_mode = startup;
            app.setPermMode(startup);
        }

        // 初始化 job registry
        app.jobs = JobRegistry.initFor(allocator, app.stateRoot()) catch |err| blk: {
            @import("metacodes-internal").util.log.warn("job", "registry init failed: {s}", .{@errorName(err)});
            break :blk null;
        };

        // 初始化后台 subagent registry（Task run_in_background）。每个 job 内部自建
        // 专属 Client（指向同 endpoint），故这里只需 api_key/base_url/model。
        // Background jobs allocate and free from worker threads.  The session
        // arena is not thread-safe; keep the registry and all job-owned state
        // on c_allocator (the provider/agent_loop allocator must match too).
        // registry/swarm receive an owned snapshot here and are refreshed after every parent
        // catalog mutation; workers never read &app.api_client.catalog concurrently.
        const model_limits = @import("metacodes-internal").api.model_limits.ModelLimitsSource{
            .catalog = &app.api_client.catalog,
            .model_context = &app.model_context,
            .max_tokens_override = config.max_tokens,
        };
        app.agent_jobs = @import("metacodes-internal").core.agent_job_registry.AgentJobRegistry.initForRoute(.{
            .endpoint = .{
                .credential = .{ .fixed = app.api_key },
                .base_url = config.base_url,
                .model = app.config.model,
                .provider_kind = app.config.provider_kind,
                .openai_protocol = app.config.openai_protocol,
                .auth_scheme = config.auth_scheme,
                .dialect = app.config.dialect,
                .web_search = config.web_search,
            },
            .dialect_resolver = app_dialect_resolver,
            .limits = model_limits,
            .request_overrides = buildOverridesFromConfig(config),
            .token_renewal = app.childTokenRenewal(),
        }) catch |err| blk: {
            @import("metacodes-internal").util.log.warn("agent", "agent_jobs registry init failed: {s}", .{@errorName(err)});
            break :blk null;
        };

        // Swarm 会话状态(lead 视角)。teammates registry 惰性(TeamCreate 才建);此处只装
        // 构造参数 + home。api_key/base_url/model 借 App 生命周期稳定内存(App 存活期不变)。
        app.swarm = .{
            .allocator = allocator,
            .preview = app.config.preview.features(),
            .session = app.session_id,
            .state_root = app.stateRoot(),
            .api_key = app.api_key,
            .base_url = config.base_url,
            .model = app.config.model,
            .provider_kind = app.config.provider_kind,
            .openai_protocol = app.config.openai_protocol,
            .auth_scheme = app.config.auth_scheme,
            .dialect = app.config.dialect,
            .dialect_resolver = app_dialect_resolver,
            .limits = model_limits,
            .token_renewal = app.childTokenRenewal(),
            .agent_jobs = if (app.agent_jobs) |*jobs| jobs else null,
            .out_of_process = config.teammate_out_of_process, // SW6:--teammate-mode process
            .teammate_args = .{ .ctx = app, .appendFn = appendTeammateArgs, .handedKeyFn = handedTeammateKey },
        };

        errdefer if (app.model_switch_owned) |m| allocator.free(m);
        if (options.check_retired_stored_global and app.metask_live_listing_complete) {
            if (app.providerHost()) |host| {
                app.applyRetiredBuiltInGlobalSelection(host, options.cli_reasoning_effort_explicit);
            } else |_| {}
        }

        // LSP 服务(默认开,`--no-lsp` 关)。**建 Service ≠ 起 language server**:这里只装一个
        // 惰性管理器 + idle reaper 线程;真正 spawn 要等某个文件同时满足"有注册 server + 二进制
        // 已装 + 在 git workspace + 命中 root marker"。没装 server 的机器上默认开是零成本。
        // best-effort:创建失败仅 log,不阻断启动。
        // abort 适配:app.abort(AbortSignal)→ LSP 中立 AbortCheck,让 LSP 等待可 Ctrl+C 中断(M2)。
        if (config.lsp_enabled) {
            const lsp_abort = @import("metacodes-internal").lsp.transport.AbortCheck.fromSignal(&app.abort);
            app.lsp_service = @import("metacodes-internal").lsp.service.Service.create(allocator, app.cwdAbs(), lsp_abort) catch |err| blk: {
                @import("metacodes-internal").util.log.warn("lsp", "service init failed: {s} (LSP disabled)", .{@errorName(err)});
                break :blk null;
            };
            if (app.lsp_service != null) @import("metacodes-internal").util.log.info("lsp", "language server integration enabled (disable with --no-lsp)", .{});
        }

        // Wait for the MCP servers, register their tools and build the tool
        // surface and system prompt (`publishMcpServers`). The interactive
        // REPL (`mcp_connect = .first_request`) shows its prompt first and
        // does this at its first join point, before any request is assembled.
        if (!app.mcpJoinDeferred()) try app.publishMcpServers();

        // One instant and zone for the session-start date text and the
        // announcer that tracks what the model was told since (issue #276).
        const time_context = @import("metacodes-internal").core.time_context;
        app.session_start = @import("metacodes-internal").util.time.nowUnix();
        app.session_zone = time_context.systemZone(app.session_start);
        app.time_announcer = time_context.Announcer.init(app.session_start, &app.session_zone, time_context.Announcer.defaultNow);
        app.goal_meter = .{
            .state = &app.goal_state,
            .observer = .{ .ctx = app, .changed = goalChanged },
        };
        app.user_context = app.buildUserContext();

        if (options.handed_key) |key| {
            if (teammate_route.startupKeyRoute(&config)) |route| {
                app.handed_key = .{ .secret = key, .route = route };
                if (options.command_line_base_url) |url| app.command_line_base_url = allocator.dupe(u8, url) catch null;
            }
        }

        // The process OTLP exporter lives while any App does; the last
        // `deinit` flushes it (telemetry.zig). Nothing fails after this point.
        @import("metacodes-internal").telemetry.telemetry.acquire(@import("metacodes-internal").version.semver);
        return app;
    }

    // 构造首条 user-context message(通道 A:CLAUDE.md 链 + currentDate,system-reminder 包裹)。
    // 向上递归从 cwd 收集 CLAUDE.md;User 级读 ~/.claude/CLAUDE.md。失败仅 log,保持 null。
    // 通道 B(AutoMem):读 memdir 的 MEMORY.md 索引(已截断)拼进同一 user message。
    fn buildUserContext(app: *App) ?[]u8 {
        const allocator = app.allocator;
        const auto_mem: []u8 = blk: {
            if (app.memdir_abs.len == 0) break :blk &.{};
            const memdir = @import("metacodes-internal").core.memory.memdir;
            const idx = memdir.readIndexTruncated(allocator, app.stateRoot(), app.cwdAbs()) catch null;
            break :blk (idx orelse &.{});
        };
        defer if (auto_mem.len > 0) allocator.free(auto_mem);
        return @import("metacodes-internal").core.memory.user_context.build(allocator, .{
            .cwd = app.cwdAbs(),
            .home = app.homeDir(),
            .state_root = app.stateRoot(),
            .auto_mem = auto_mem,
            .kg_summary = app.kg_summary,
            .now = app.session_start,
            .zone = app.session_zone,
        }) catch |err| blk: {
            @import("metacodes-internal").util.log.warn("memory", "user_context build failed: {s}", .{@errorName(err)});
            break :blk null;
        };
    }

    fn refreshMetaskToken(ctx: *anyopaque, allocator: std.mem.Allocator, stale_access_token: []const u8) anyerror![]u8 {
        return metaskTokenAfterExpiry(@ptrCast(@alignCast(ctx)), allocator, stale_access_token, .any, null);
    }

    fn refreshMetaskTokenAbortable(ctx: *anyopaque, allocator: std.mem.Allocator, stale_access_token: []const u8, abort: ?*const AbortSignal) anyerror![]u8 {
        return metaskTokenAfterExpiry(@ptrCast(@alignCast(ctx)), allocator, stale_access_token, .any, abort);
    }

    fn refreshIssuedMetaskToken(ctx: *anyopaque, allocator: std.mem.Allocator, stale_access_token: []const u8) anyerror![]u8 {
        return metaskTokenAfterExpiry(@ptrCast(@alignCast(ctx)), allocator, stale_access_token, .issued_by_session, null);
    }

    fn refreshIssuedMetaskTokenAbortable(ctx: *anyopaque, allocator: std.mem.Allocator, stale_access_token: []const u8, abort: ?*const AbortSignal) anyerror![]u8 {
        return metaskTokenAfterExpiry(@ptrCast(@alignCast(ctx)), allocator, stale_access_token, .issued_by_session, abort);
    }

    fn metaskTokenAfterExpiry(
        app: *App,
        allocator: std.mem.Allocator,
        stale_access_token: []const u8,
        lineage: enum { any, issued_by_session },
        abort: ?*const AbortSignal,
    ) anyerror![]u8 {
        if (abort) |signal| try signal.throwIfAborted();
        try app.oauth_session_guard.borrowAbortable(abort);
        defer app.oauth_session_guard.releaseBorrow();
        // Metask's sign-in only. A `/model` switch to another OAuth provider
        // makes the process's session that provider's (`oauthAccessToken`):
        // its refresh token is not Metask's to see, nor its token a Metask
        // request's.
        const owner = app.oauth_session_provider orelse return error.NoTokens;
        if (!owner.eqlText("metask")) return error.NoTokens;
        const session = if (app.oauth_session) |*loaded| loaded else return error.NoTokens;
        if (!metaskGatewayServes(session, app.config.base_url orelse return error.GatewayChanged) and !session.hasPendingPersist()) return error.GatewayChanged;
        var site_buf: [1024]u8 = undefined;
        const token_url = try metask_oauth_mod.tokenUrl(metask_oauth_mod.siteUrl(), &site_buf);
        var exchange = oauth_exchange_mod.MetaskHttpExchange{
            .allocator = app.allocator,
            .io = app.provider_io.io(),
            .token_url = token_url,
            .timeout_ms = app.oauth_exchange_timeout_ms,
        };
        const now = @import("metacodes-internal").util.time.nowUnix();
        const cancel = token_refresh_mod.cancelCheck(abort);
        const token = switch (lineage) {
            .any => try session.refreshIfStaleAbortable(now, exchange.exchange(), stale_access_token, cancel),
            .issued_by_session => try session.refreshIssuedAbortable(now, exchange.exchange(), stale_access_token, cancel),
        };
        defer provider_oauth_mod.secureFree(app.allocator, token);
        return allocator.dupe(u8, token);
    }

    fn renewRouteTokenBeforeSend(ctx: *anyopaque, allocator: std.mem.Allocator, current_access_token: []const u8) anyerror!?[]u8 {
        return renewRouteTokenBeforeSendAbortable(ctx, allocator, current_access_token, null);
    }

    fn renewRouteTokenBeforeSendAbortable(ctx: *anyopaque, allocator: std.mem.Allocator, current_access_token: []const u8, abort: ?*const AbortSignal) anyerror!?[]u8 {
        if (abort) |signal| try signal.throwIfAborted();
        const app: *App = @ptrCast(@alignCast(ctx));
        const route = app.oauth_renewal_route.load(.acquire) orelse return null;
        try app.oauth_session_guard.borrowAbortable(abort);
        defer app.oauth_session_guard.releaseBorrow();
        const owner = app.oauth_session_provider orelse return null;
        if (!owner.eql(route.provider)) return null;
        const session = if (app.oauth_session) |*loaded| loaded else return null;
        const now = @import("metacodes-internal").util.time.nowUnix();
        const io = app.provider_io.io();
        const cancel = token_refresh_mod.cancelCheck(abort);
        const replacement = switch (route.exchange) {
            .metask => blk: {
                if (!metaskGatewayServes(session, app.config.base_url orelse return null) and !session.hasPendingPersist()) return null;
                var site_buf: [1024]u8 = undefined;
                var exchange = oauth_exchange_mod.MetaskHttpExchange{
                    .allocator = app.allocator,
                    .io = io,
                    .token_url = try metask_oauth_mod.tokenUrl(metask_oauth_mod.siteUrl(), &site_buf),
                    .timeout_ms = app.oauth_exchange_timeout_ms,
                };
                break :blk try session.replacementAccessTokenAbortable(now, exchange.exchange(), current_access_token, cancel);
            },
            .form => |endpoint| blk: {
                var exchange = oauth_exchange_mod.HttpExchange{
                    .allocator = app.allocator,
                    .io = io,
                    .endpoint = .{ .token_url = endpoint.token_url, .client_id = session.clientIdFor(endpoint.declared_client_id) },
                    .timeout_ms = app.oauth_exchange_timeout_ms,
                };
                break :blk try session.replacementAccessTokenAbortable(now, exchange.exchange(), current_access_token, cancel);
            },
        } orelse return null;
        defer provider_oauth_mod.secureFree(app.allocator, replacement);
        return try allocator.dupe(u8, replacement);
    }

    fn tokenRenewalHook(app: *App) client_mod.PreSendRenewal {
        return .{ .ctx = @ptrCast(app), .run = renewRouteTokenBeforeSend, .run_abortable = renewRouteTokenBeforeSendAbortable };
    }

    fn childTokenRenewal(app: *App) client_mod.TokenRenewal {
        return .{
            .before_send = app.tokenRenewalHook(),
            .after_token_expired = .{ .ctx = @ptrCast(app), .run = refreshIssuedMetaskToken, .run_abortable = refreshIssuedMetaskTokenAbortable },
        };
    }

    fn armTokenRenewal(app: *App, route: ?*const OAuthRenewalRoute) void {
        app.oauth_renewal_route.store(route, .release);
    }

    const SetAsideOAuthSession = struct {
        session: ?provider_oauth_mod.Session,
        provider: ?provider_ids_mod.Slug,
    };

    fn notifyOAuthSessionShutdown(app: *App) void {
        app.oauth_session_guard.borrowForNotify();
        defer app.oauth_session_guard.releaseBorrow();
        if (app.oauth_session) |*held| {
            held.shutdown_grace_ms = app.oauth_shutdown_grace_ms;
            held.beginShutdown();
        }
    }

    fn takeOAuthSession(app: *App) SetAsideOAuthSession {
        app.notifyOAuthSessionShutdown();
        app.oauth_session_guard.lockExclusive();
        defer app.oauth_session_guard.unlockExclusive();
        if (app.oauth_session) |*held| {
            held.shutdown_grace_ms = app.oauth_shutdown_grace_ms;
            held.drainBackground();
        }
        const taken: SetAsideOAuthSession = .{ .session = app.oauth_session, .provider = app.oauth_session_provider };
        app.oauth_session = null;
        app.oauth_session_provider = null;
        return taken;
    }

    fn installOAuthSession(app: *App, session: ?provider_oauth_mod.Session, owner: ?provider_ids_mod.Slug) void {
        app.notifyOAuthSessionShutdown();
        app.oauth_session_guard.lockExclusive();
        defer app.oauth_session_guard.unlockExclusive();
        if (app.oauth_session) |*old| {
            old.shutdown_grace_ms = app.oauth_shutdown_grace_ms;
            old.deinit();
        }
        app.oauth_session = session;
        if (app.oauth_session) |*installed| installed.shutdown_grace_ms = app.oauth_shutdown_grace_ms;
        app.oauth_session_provider = owner;
    }

    fn dropOAuthSession(app: *App) void {
        app.installOAuthSession(null, null);
    }

    fn armProviderTokenRenewal(app: *App, built: *const provider_profile_mod.ProviderProfile) void {
        if (built.id.eqlText("metask")) return;
        const token_url = built.oauth_token_url orelse return;
        if (app.oauth_renewal_route.load(.acquire)) |armed| {
            if (armed.renews(built.id, token_url, built.oauth_client_id)) return;
        }
        for (app.retained_renewal_routes.items) |retained| {
            if (!retained.renews(built.id, token_url, built.oauth_client_id)) continue;
            app.armTokenRenewal(retained);
            return;
        }
        const route = OAuthRenewalRoute.createForm(app.allocator, built.id, token_url, built.oauth_client_id) catch |err| {
            @import("metacodes-internal").util.log.warn("provider", "'{s}' tokens are renewed only at turn boundaries ({s})", .{ built.id.slice(), @errorName(err) });
            return;
        };
        app.retained_renewal_routes.append(app.allocator, route) catch |err| {
            route.destroy(app.allocator);
            @import("metacodes-internal").util.log.warn("provider", "'{s}' tokens are renewed only at turn boundaries ({s})", .{ built.id.slice(), @errorName(err) });
            return;
        };
        app.armTokenRenewal(route);
    }

    /// Install `refreshMetaskToken` on the clients that can run the Metask
    /// sign-in's route (as `initWithOptions` does when it starts on one), and
    /// point the renewal before each request at the Metask sign-in, or take
    /// both off them.
    fn armMetaskRefresh(app: *App, armed: bool) void {
        app.armTokenRenewal(if (armed) &OAuthRenewalRoute.metask else null);
        if (armed) {
            app.api_client.setAbortableRefreshCallback(@ptrCast(app), refreshMetaskToken, refreshMetaskTokenAbortable);
            if (app.openai_client) |*client| client.setAbortableRefreshCallback(@ptrCast(app), refreshMetaskToken, refreshMetaskTokenAbortable);
            return;
        }
        app.api_client.token_refresh.disarm();
        if (app.openai_client) |*client| {
            client.token_refresh.disarm();
        }
    }

    pub fn answerSideQuery(app: *App, allocator: std.mem.Allocator, prompt: []const u8) ![]u8 {
        if (app.abort.isAborted()) return error.Aborted;
        const system = "You answer one request about a conversation that the user quotes. " ++
            "No tools are available in this request: answer from the quoted conversation alone, in plain text.";
        const messages = [_]types.ApiMessage{.{
            .role = .user,
            .content = &[_]types.ApiContent{.{ .text = prompt }},
        }};
        const stream = app.provider().sendStream(&messages, system, null, &app.abort, null, null, "") catch |err| {
            if (app.abort.isAborted()) return error.Aborted;
            return err;
        };
        defer stream.deinit();
        const stream_owner = app.allocator;
        var text: std.ArrayList(u8) = .empty;
        errdefer text.deinit(allocator);
        while (true) {
            if (app.abort.isAborted()) return error.Aborted;
            const event = stream.next() catch |err| {
                if (app.abort.isAborted()) return error.Aborted;
                return err;
            } orelse break;
            switch (event) {
                .text => |bytes| {
                    defer stream_owner.free(bytes);
                    try text.appendSlice(allocator, bytes);
                },
                .thinking, .reasoning_item, .web_search_query => |bytes| stream_owner.free(bytes),
                .tool_use_start => |tool| {
                    stream_owner.free(tool.id);
                    stream_owner.free(tool.name);
                    stream_owner.free(tool.input_json);
                },
                .web_search_result => |result| {
                    stream_owner.free(result.ui_text);
                    stream_owner.free(result.content_json);
                },
                .usage, .done => {},
            }
        }
        if (app.abort.isAborted()) return error.Aborted;
        if (stream.stopReason().isAbnormalTerminal()) return error.AnswerIncomplete;
        return try text.toOwnedSlice(allocator);
    }

    /// 组装层选 Provider:据 config.provider_kind 返回对应后端的中立 Provider。
    /// **这是整个多 Provider 重构里唯一 if(provider) 的地方**——core(agent_loop)/UI 只调
    /// `app.provider()` 拿中立 Provider,完全不知道背后是 Anthropic 还是 OpenAI。
    pub fn provider(app: *App) provider_mod.Provider {
        return switch (app.config.provider_kind) {
            .anthropic => app.api_client.provider(),
            .openai => app.openai_client.?.provider(),
            .gemini => app.gemini_client.?.provider(),
            .bedrock => app.bedrock_client.?.provider(),
        };
    }

    /// **当前活跃 model 的单一运行时真理源(U3)**:活跃 provider 的 client.model。
    /// client.model 是请求真正发送的 model(resolveMaxTokens/capability/请求体都读它),
    /// 故它是运行时真理;`config.model` 仅剩**启动快照**语义(parseArgs 设 → init 构造
    /// client/agent_jobs/system_prompt 的种子),**运行时一律读 activeModel(),不读 config.model**,
    /// 消除 switchModel"改一处漏一处"的 model 漂移。切换只更新 client,config.model 不再
    /// 跟着变。直接读活跃 client 的 .model 字段(const-safe,不走 provider() vtable——那要 *App)。
    pub fn activeModel(app: *const App) []const u8 {
        return switch (app.config.provider_kind) {
            .anthropic => app.api_client.model,
            .openai => app.openai_client.?.model,
            .gemini => app.gemini_client.?.model,
            .bedrock => app.bedrock_client.?.model,
        };
    }

    /// Why the session has no model, or null when it has one (#484). The
    /// REPL refuses every request while this is set.
    pub fn unbound(app: *const App) ?route_state_mod.Unbound {
        return switch (app.route_state) {
            .unbound => |why| why,
            .bound => null,
        };
    }

    /// The model a status line names: `not set` while unbound (#484), where
    /// `activeModel()` is only the placeholder the clients were built with.
    pub fn displayModel(app: *const App) []const u8 {
        return if (app.unbound() != null) "not set" else app.activeModel();
    }

    pub fn appendTeammateRouteArgs(app: *App, arena: std.mem.Allocator, out: *std.ArrayList([]const u8)) error{OutOfMemory}!void {
        if (app.unbound() != null) return;
        var route = app.leadRoute();
        if (app.keyForRoute(route)) |key| {
            route.base_url = app.command_line_base_url;
            if (app.config.provider_kind == .openai and app.config.openai_protocol_explicit)
                try out.appendSlice(arena, &.{ "--openai-protocol", @tagName(app.config.openai_protocol) });
            try out.appendSlice(arena, &.{ "--teammate-key-route", try arena.dupe(u8, &key.route) });
        }
        try teammate_route.appendArgs(out, arena, route);
    }

    fn appendTeammateArgs(ctx: *anyopaque, arena: std.mem.Allocator, out: *std.ArrayList([]const u8)) error{OutOfMemory}!void {
        const app: *App = @ptrCast(@alignCast(ctx));
        if (app.sessionsRoot().len > 0) {
            try out.appendSlice(arena, &.{ "--sessions-dir", try arena.dupe(u8, app.sessionsRoot()) });
        }
        return app.appendTeammateRouteArgs(arena, out);
    }

    fn handedTeammateKey(ctx: *anyopaque) ?[]const u8 {
        const app: *App = @ptrCast(@alignCast(ctx));
        return app.teammateKey();
    }

    pub fn teammateKey(app: *App) ?[]const u8 {
        if (app.unbound() != null) return null;
        const key = app.keyForRoute(app.leadRoute()) orelse return null;
        return key.secret;
    }

    fn keyForRoute(app: *const App, route: teammate_route.Route) ?HandedKey {
        const handed = app.handed_key orelse return null;
        if (handed.secret.len == 0 or handed.secret.len > @import("metacodes-internal").swarm.teammate_process.max_handed_key_bytes) return null;
        if (!std.mem.eql(u8, app.api_key, handed.secret)) return null;
        const endpoint = switch (app.config.provider_kind) {
            .anthropic => app.api_client.base_url,
            .openai => if (app.openai_client) |*client| client.base_url else null,
            .gemini => if (app.gemini_client) |*client| client.base_url else null,
            .bedrock => if (app.bedrock_client) |*client| client.base_url else null,
        };
        const current = teammate_route.keyRoute(route.provider, route.channel, endpoint) orelse return null;
        return if (std.mem.eql(u8, &current, &handed.route)) handed else null;
    }

    fn leadRoute(app: *App) teammate_route.Route {
        const effort = app.config.reasoning_effort;
        var route: teammate_route.Route = .{
            .provider = app.config.resolved_provider_id orelse app.config.provider_profile,
            .channel = if (app.config.resolved_channel_id) |*channel| channel.slice() else app.config.provider_channel,
            .model = app.activeModel(),
            .reasoning_effort = effort,
        };
        if (app.live_route) |*live| {
            route.provider = live.provider.slice();
            route.channel = if (live.channel) |*id| id.slice() else null;
            return route;
        }
        if (route.channel != null) return route;
        if (app.provider_host) |host| {
            if (host.kernel.currentOfferId()) |current| {
                const found = host.kernel.catalogSnapshot().find(current) orelse
                    (if (host.retired) |*previous| previous.find(current) else null);
                if (found) |offer| route = .ofOffer(offer, effort);
            }
        }
        return route;
    }

    /// The banner's model line: `not set — /login, or configure .env`, or the
    /// model with where its credential came from (`· from .env`, `· Metask`).
    pub fn bannerModelLine(app: *const App, buffer: []u8) []const u8 {
        return route_state_mod.modelLine(buffer, app.route_state, app.activeModel());
    }

    /// The session now runs on a route with a credential from `origin`. An
    /// unbound session gets the session directory it went without (#484), so
    /// a session-scoped choice and the first turn have somewhere to persist.
    fn adoptBoundRoute(app: *App, origin: route_state_mod.CredentialOrigin) void {
        app.route_state = .{ .bound = origin };
        if (app.transcript_writer == null and app.borrowed_session_dir == null) app.initTranscriptWriter(.create_or_open) catch |err| {
            @import("metacodes-internal").util.log.warn("transcript", "init failed: {s} (session will not persist)", .{@errorName(err)});
        };
    }

    pub fn statusReport(app: *App) reports.Status {
        const effort = app.config.reasoning_effort orelse .none;
        return .{
            .model = if (app.unbound() == null) app.activeModel() else route_state_mod.not_set_line,
            .binding = switch (app.route_state) {
                .unbound => null,
                .bound => |origin| .{
                    .provider = app.statusProvider(),
                    .credential = origin.label() orelse "unknown",
                    .reasoning = if (effort.active()) effort.name() else null,
                },
            },
            .skill_count = app.currentSkills().len(),
        };
    }

    fn statusProvider(app: *App) ?reports.Status.Provider {
        const host = app.providerHost() catch return null;
        const id = host.kernel.currentOfferId() orelse return null;
        const current = host.kernel.catalogSnapshot().find(id) orelse return null;
        const profile = host.registry.findById(current.provider_id);
        return .{
            .name = if (profile) |built| built.display_name else current.provider_id.slice(),
            .channel = current.channel_id.slice(),
            .protocol = current.protocol,
            .endpoint = current.endpoint_ref,
        };
    }

    pub fn providerLabel(app: *App) ?[]const u8 {
        if (app.unbound() != null) return null;
        const current = app.statusProvider() orelse return null;
        return current.name;
    }

    pub fn contextTokens(app: *const App) usize {
        return app.conversation.contextTokens();
    }

    /// The context size `/compact` acts past, the rule AgentCore's
    /// `session_control->compact` uses too.
    pub fn manualCompactThreshold(app: *const App) usize {
        return @import("metacodes-internal").core.conversation.manualCompactThreshold(app.api_client.resolveMaxInputTokens());
    }

    pub fn nextStepFor(app: *App, arena: std.mem.Allocator, advice: next_step.Advice, surface: next_step.Surface) !?[]u8 {
        const route = @import("next_step.zig").routeOf(app) orelse return null;
        return advice.render(arena, .{
            .route = route,
            .env_path = (try app.credentialGuide(arena)).path,
            .metask_site_url = @import("metacodes-internal").core.auth.METASK_SITE_URL,
            .metask_signed_in = app.config.metask_oauth_selected,
            .metask_sent_to_messages = app.sendsToMessages(),
        }, surface);
    }

    pub fn sendsToMessages(app: *const App) bool {
        return app.config.provider_kind == .anthropic;
    }

    pub const CredentialGuide = struct {
        path: []const u8 = @import("app/state_env.zig").file_name,
        url: []const u8 = @import("app/state_env.zig").guide_url,
    };

    pub fn credentialGuide(app: *const App, arena: std.mem.Allocator) !CredentialGuide {
        const root = app.stateRoot();
        if (root.len == 0) return .{ .path = "" };
        return .{ .path = try std.fs.path.join(arena, &.{ root, @import("app/state_env.zig").file_name }) };
    }

    pub fn writeFirstStartNotice(app: *App, w: *std.Io.Writer) !void {
        var arena_state = std.heap.ArenaAllocator.init(app.allocator);
        defer arena_state.deinit();
        const guide = try app.credentialGuide(arena_state.allocator());
        try route_state_mod.writeFirstStart(w, guide.path, guide.url);
    }

    pub fn startsUnconfigured(app: *const App) bool {
        const reason = app.unbound() orelse return false;
        return reason == .nothing_configured and app.unchosen_local_providers.len == 0;
    }

    /// The unbound reminder (#484) for this install: its `.env` (and the
    /// template beside it when an install wrote one), the provider keys the
    /// environment sets (names only), the providers `.env` names none of.
    /// Plain text, one line per `\n`; the REPL colours it.
    pub fn writeUnboundReminder(app: *App, w: *std.Io.Writer) !void {
        const reason = app.unbound() orelse return;
        const state_env = @import("app/state_env.zig");
        var arena_state = std.heap.ArenaAllocator.init(app.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const root = app.stateRoot();
        const guide = try app.credentialGuide(arena);
        const template = if (root.len == 0) false else blk: {
            const path = try std.fs.path.joinZ(arena, &.{ root, state_env.example_file_name });
            break :blk pfs.exists(path.ptr);
        };
        const host: ?*provider_host_mod.Host = app.providerHost() catch null;
        var process_env = provider_credential_mod.ProcessEnv.init(app.allocator);
        defer process_env.deinit();
        const keys: []const []const u8 = if (host) |found|
            try route_state_mod.environmentKeys(arena, found.registry.profiles.items, process_env.lookup())
        else
            &.{};
        const missing: ?route_state_mod.MissingProvider = switch (reason) {
            .missing_credential => |id| if (host) |found| try missingProvider(arena, found, id) else null,
            else => null,
        };
        try route_state_mod.writeReminder(w, .{
            .reason = reason,
            .missing = missing,
            .env_path = guide.path,
            .template = template,
            .guide_url = if (reason == .directory_unchosen or reason == .preset_unavailable) presets_mod.guide_url else guide.url,
            .environment_keys = keys,
            .unchosen_local = if (host) |found| try displayNames(arena, found, app.unchosen_local_providers) else app.unchosen_local_providers,
            .command = app.commandName(),
        });
    }

    /// `ids` as `/model` lists them: each provider's display name, the id
    /// itself for one the registry does not know. In `arena`.
    fn displayNames(arena: std.mem.Allocator, host: *provider_host_mod.Host, ids: []const []const u8) ![]const []const u8 {
        const names = try arena.alloc([]const u8, ids.len);
        for (ids, names) |id, *name| {
            name.* = if (host.registry.find(id)) |profile| profile.display_name else id;
        }
        return names;
    }

    /// The provider `id` as the reminder names it: its display name, the
    /// variables its key is read from (canonical ones), and whether `/login
    /// <id>` can store one (a key page, or a sign-in it runs).
    fn missingProvider(arena: std.mem.Allocator, host: *provider_host_mod.Host, id: provider_ids_mod.Slug) !?route_state_mod.MissingProvider {
        const profile = host.registry.findById(id) orelse return null;
        if (profile.id.eqlText("metask")) return .{ .display_name = profile.display_name, .metask = true };
        var names: std.ArrayList([]const u8) = .empty;
        for (profile.accepted_credential_kinds) |kind| {
            const name = profile.canonicalEnvAlias(kind) orelse continue;
            const seen = for (names.items) |existing| {
                if (std.mem.eql(u8, existing, name)) break true;
            } else false;
            if (!seen) try names.append(arena, name);
        }
        const login_capable = profile.api_key_setup != null or
            if (@import("metacodes-internal").api.provider_login.requireOAuthCapable(profile)) |_| true else |_| false;
        return .{
            .display_name = profile.display_name,
            .variables = names.items,
            .login_id = if (login_capable) profile.id.slice() else null,
        };
    }

    /// Where a `/model` commit's credential came from, for the banner: who
    /// bills the session from here. `oauth_token` and `stored_key` are the
    /// sign-in and the saved key the binding was offered.
    fn bindingOrigin(
        host: *provider_host_mod.Host,
        binding: provider_binding_mod.RuntimeBinding,
        oauth_token: ?[]const u8,
        stored_key: ?[]const u8,
    ) route_state_mod.CredentialOrigin {
        if (binding.provider_id.eqlText("metask")) return .metask;
        if (oauth_token) |token| if (binding.secret.ptr == token.ptr) return .sign_in;
        if (stored_key) |key| if (binding.secret.ptr == key.ptr) return .saved_key;
        return switch (binding.credential_ref.source) {
            .cli, .runtime_fd => .flag,
            // The process environment wins over `.env` for a provider's
            // aliases (`credential.resolveEnv`): any of them set there is
            // where the key came from.
            .env => blk: {
                const profile = host.registry.findById(binding.provider_id) orelse break :blk .unknown;
                for (profile.env_aliases) |alias| {
                    if (platform_paths.envIsSet(alias.name)) break :blk .environment;
                }
                break :blk .local_config;
            },
            .stored, .interactive, .unknown => .unknown,
        };
    }

    /// Where the credential of a route `judgeReadiness` bound comes from, in
    /// the terms of the picker's provider heading: the provider's own sign-in
    /// (the Metask session included), a saved key, `.env`, the shell,
    /// `--api-key`; a Metask key otherwise. `oauth` and `stored` are the
    /// sign-in and the saved key the binding was offered.
    fn noteOrigin(
        host: *provider_host_mod.Host,
        binding: provider_binding_mod.RuntimeBinding,
        oauth: ?provider_credential_mod.StoredEntry,
        stored: ?provider_credential_mod.StoredEntry,
    ) model_listing_mod.ProviderNote.Origin {
        if (oauth) |entry| if (binding.secret.ptr == entry.secret.ptr) return .signed_in;
        if (stored) |entry| if (binding.secret.ptr == entry.secret.ptr) return .saved_key;
        return switch (bindingOrigin(host, binding, null, null)) {
            .unknown => .unknown,
            // `METASK_API_KEY`, a key in `auth.json`, `--api-key` on Metask.
            .metask => .key,
            .local_config => .local_config,
            .environment => .environment,
            .saved_key => .saved_key,
            .sign_in => .signed_in,
            .flag => .flag,
        };
    }

    // ── /login and /logout (#485) ───────────────────────────────────────────

    /// What `/login` hands over once its dialog is done: the key, model and
    /// reasoning level chosen, and the gateway's `/v1/models` answer for that
    /// key (the dialog fetched it to list the models). Borrowed.
    pub const MetaskSignIn = struct {
        /// The Metask Messages endpoint the sign-in reached the account
        /// through (`auth.metaskMessagesUrl`).
        messages_url: []const u8,
        key: []const u8,
        model: []const u8,
        effort: ?types.ReasoningEffort = null,
        models_json: ?[]const u8 = null,
    };

    /// Move the session onto the Metask sign-in `/login` just stored, through
    /// the kernel's selection commit like any `/model` pick, so everything
    /// that reads the current offer (the picker, the next-step hints) names
    /// Metask from here.
    ///
    /// The sign-in becomes the session's Metask API-key route: its gateway,
    /// its key (what `metaskKeyFor` offers a Metask commit from now on,
    /// replacing any earlier key), and the account's `/v1/models` answer as
    /// the Metask inventory and the client catalog. Then the offer for the
    /// chosen model at that gateway is committed for this session; the
    /// binding authenticates it with the new key. Nothing is sent.
    ///
    /// All or nothing: any failure (no such offer, a refused commit, memory)
    /// puts back the previous key route, key, inventory, catalog and kernel
    /// selection, so the previous route keeps working, and frees only what
    /// the attempt allocated. On success the previous key is retired, not
    /// freed (`retireApiKey`): a client may still be reading it.
    pub fn bindMetaskSignIn(app: *App, sign_in: MetaskSignIn) !void {
        const origin = MetaskKeyRoute.gatewayOriginOf(sign_in.messages_url) orelse return error.UnexpectedUrl;
        const document = sign_in.models_json orelse return error.NoModelList;
        // Built first, so the inventory below is ingested into it.
        const host = try app.providerHost();

        // The attempt's material. Its errdefers end with this block: once the
        // App holds it, the restore below is what frees it.
        const attempt = blk: {
            const key = try app.allocator.dupe(u8, sign_in.key);
            errdefer {
                std.crypto.secureZero(u8, key);
                app.allocator.free(key);
            }
            const gateway = try app.allocator.dupe(u8, origin);
            errdefer app.allocator.free(gateway);
            const models_json = try app.allocator.dupe(u8, document);
            break :blk .{
                .key = key,
                .route = MetaskKeyRoute{ .gateway_origin = gateway, .startup_key = key, .models_json = models_json },
            };
        };
        var catalog = @import("metacodes-internal").api.catalog.Catalog.init(app.allocator);
        catalog.loadFromModelsListJson(document) catch |err| {
            @import("metacodes-internal").util.log.debug("catalog", "sign-in /v1/models unusable: {s}", .{@errorName(err)});
        };

        // What the attempt replaces.
        var previous_route = app.metask_key_route;
        const previous_key = app.selected_api_key_owned;
        const previous_oauth_selected = app.config.metask_oauth_selected;
        var previous_catalog = app.api_client.catalog;
        const previous_profile = host.metaskProfile();
        const previous_selection = host.kernel.sessionSelection();

        app.metask_key_route = attempt.route;
        app.selected_api_key_owned = attempt.key;
        // A device-code session is not what this sign-in authenticates with.
        app.config.metask_oauth_selected = false;
        const previous_listed_beside = app.metask_listed_beside;
        app.metask_listed_beside = false;
        // `switchModel` reads the chosen model's limits from it.
        app.api_client.catalog = catalog;
        errdefer {
            // The App points back at what it had before anything is freed.
            app.api_client.catalog.deinit();
            app.api_client.catalog = previous_catalog;
            app.config.metask_oauth_selected = previous_oauth_selected;
            app.metask_listed_beside = previous_listed_beside;
            if (app.selected_api_key_owned) |attempted| {
                std.crypto.secureZero(u8, attempted);
                app.allocator.free(attempted);
            }
            app.selected_api_key_owned = previous_key;
            if (app.metask_key_route) |*attempted| attempted.deinit(app.allocator);
            app.metask_key_route = previous_route;
            restoreMetaskOffers(host, previous_profile, previous_selection);
        }

        try host.ingestMetask(attempt.route.gateway_origin, document, .messages_and_chat);
        const offer = for (host.kernel.catalogSnapshot().items()) |*candidate| {
            if (candidate.provider_id.eqlText("metask") and
                std.mem.eql(u8, candidate.request_model_id, sign_in.model) and
                std.mem.eql(u8, candidate.protocol, "anthropic_messages") and
                std.mem.eql(u8, candidate.endpoint_ref, sign_in.messages_url)) break candidate;
        } else return error.OfferUnavailable;
        const committed = try app.commitModelSelection(.{
            .offer_id = offer.offer_id,
            .offer_revision = offer.offer_revision,
            .controls = .{},
            .scope = .session,
        });
        if (committed != .committed) return error.SelectionRefused;

        // The session is on the sign-in. What the previous route held goes;
        // its key is retired, as the clients may have borrowed it.
        previous_catalog.deinit();
        if (previous_route) |*route| route.deinit(app.allocator);
        if (previous_key) |key| app.retireApiKey(key);
        // The account's key list and the menu's place in it were the
        // previous sign-in's.
        app.resetApiKeyCatalog(.deferred);
        metask_listing_mod.rememberInMemory(app.stateRoot(), .{ .key = .{ .messages_url = sign_in.messages_url, .api_key = sign_in.api_key } }, document);
        app.refreshChildCatalogSnapshots() catch |err| {
            @import("metacodes-internal").util.log.warn("catalog", "child catalog snapshot refresh failed: {s}", .{@errorName(err)});
        };
        if (sign_in.effort) |effort| app.setReasoningEffort(effort) catch |err| {
            @import("metacodes-internal").util.log.warn("provider", "reasoning effort {s} not applied: {s}", .{ effort.name(), @errorName(err) });
        } else app.clearReasoningEffort();
    }

    /// What `/login` did with a sign-in `auth.json` already holds (#485).
    pub const SignInApplied = struct {
        /// Why this session could not move onto the sign-in (it stays as it
        /// was), or null when it did.
        switch_error: ?anyerror = null,
        /// Why the durable sign-in could not be staged or saved.
        storage_error: ?anyerror = null,
        /// A failure after staging should restore both durable files and the
        /// live route. This reports an incomplete rollback.
        rollback_error: ?anyerror = null,
        /// A stored `/model` default was forgotten.
        default_forgotten: bool = false,
        /// Why the stored default could not be forgotten: the next start
        /// may still use it.
        default_error: ?anyerror = null,
        /// What revoking the Metask session the sign-in replaced did (#560).
        replaced: metask_oauth_mod.ReplacedOutcome = .nothing_replaced,
    };

    /// `/login`, once `auth.json` holds the sign-in: move this session onto
    /// it (`bindMetaskSignIn`) and forget a stored `/model` default. The
    /// sign-in is the most recent explicit choice whether or not this
    /// session could move, and a default left stored would outrank it at
    /// the next start.
    pub fn applyMetaskSignIn(app: *App, sign_in: MetaskSignIn) SignInApplied {
        var applied: SignInApplied = .{};
        app.bindMetaskSignIn(sign_in) catch |err| {
            applied.switch_error = err;
        };
        if (app.forgetStoredDefault()) |forgotten| {
            applied.default_forgotten = forgotten;
        } else |err| {
            applied.default_error = err;
        }
        return applied;
    }

    /// What `/login` hands over once its dialog is done (#527): the gateway
    /// the Metask session it stored is for, the model and reasoning level
    /// chosen, and that gateway's `/v1/models` answer (the dialog listed the
    /// models from it). Borrowed.
    pub const MetaskSession = struct {
        /// The gateway origin the token response named (`gateway_url`).
        gateway: []const u8,
        model: []const u8,
        effort: ?types.ReasoningEffort = null,
        models_json: []const u8,
    };

    /// Move the session onto the Metask session `/login` just stored
    /// (`oauth/metask.json`), the way a start with that session binds it
    /// (#527): the gateway's inventory, its offer for the chosen model, and
    /// the session's access token as the credential, refreshed by the session
    /// rather than read from a key. Committed through the kernel's selection
    /// commit like any `/model` pick.
    ///
    /// All or nothing, as `bindMetaskSignIn`: a failure puts back the
    /// previous key route, key, inventory, catalog, kernel selection, OAuth
    /// flag and live OAuth session, so the previous route keeps working.
    /// `applyMetaskSession` owns the matching durable-file rollback.
    pub fn bindMetaskSession(app: *App, sign_in: MetaskSession) !void {
        const gateway = std.mem.trimEnd(u8, sign_in.gateway, "/");
        if (!metask_oauth_mod.isGatewayOrigin(gateway)) return error.UnexpectedUrl;
        const host = try app.providerHost();
        const messages_url = try std.fmt.allocPrint(app.allocator, "{s}/v1/messages", .{gateway});
        defer app.allocator.free(messages_url);
        var catalog = @import("metacodes-internal").api.catalog.Catalog.init(app.allocator);
        catalog.loadFromModelsListJson(sign_in.models_json) catch |err| {
            @import("metacodes-internal").util.log.debug("catalog", "sign-in /v1/models unusable: {s}", .{@errorName(err)});
        };

        // What the attempt replaces.
        var previous_route = app.metask_key_route;
        const previous_key = app.selected_api_key_owned;
        const previous_oauth_selected = app.config.metask_oauth_selected;
        var previous_catalog = app.api_client.catalog;
        const previous_profile = host.metaskProfile();
        const previous_selection = host.kernel.sessionSelection();

        app.metask_key_route = null;
        app.selected_api_key_owned = null;
        app.config.metask_oauth_selected = true;
        app.api_client.catalog = catalog;
        errdefer {
            app.api_client.catalog.deinit();
            app.api_client.catalog = previous_catalog;
            app.config.metask_oauth_selected = previous_oauth_selected;
            app.selected_api_key_owned = previous_key;
            app.metask_key_route = previous_route;
            restoreMetaskOffers(host, previous_profile, previous_selection);
        }

        // The process keeps one OAuth session object (single flight), and the
        // one it holds read its tokens before `/login` stored the new session.
        // Set aside while the route switches, so the commit's token request
        // (`bindCommittedSelection` → `oauthAccessToken`) loads the session
        // just stored and the new route is bound with its token, never with
        // the previous account's (which a different gateway must not see). A
        // failure puts the held object back, the previous route still using
        // it; a success lets it go.
        const set_aside = app.takeOAuthSession();
        var previous_oauth_session = set_aside.session;
        const previous_oauth_provider = set_aside.provider;
        errdefer app.installOAuthSession(previous_oauth_session, previous_oauth_provider);

        try host.ingestMetask(gateway, sign_in.models_json, .messages_and_chat);
        const offer = for (host.kernel.catalogSnapshot().items()) |*candidate| {
            if (candidate.provider_id.eqlText("metask") and
                std.mem.eql(u8, candidate.request_model_id, sign_in.model) and
                std.mem.eql(u8, candidate.protocol, "anthropic_messages") and
                std.mem.eql(u8, candidate.endpoint_ref, messages_url)) break candidate;
        } else return error.OfferUnavailable;
        const committed = try app.commitModelSelection(.{
            .offer_id = offer.offer_id,
            .offer_revision = offer.offer_revision,
            .controls = .{},
            .scope = .session,
        });
        if (committed != .committed) return error.SelectionRefused;

        // The route is on the new session: the object set aside goes.
        if (previous_oauth_session) |*held| held.deinit();
        previous_oauth_session = null;

        // The session is on the sign-in. What the previous route held goes;
        // its key is retired, as the clients may have borrowed it.
        previous_catalog.deinit();
        if (previous_route) |*route| route.deinit(app.allocator);
        if (previous_key) |key| app.retireApiKey(key);
        app.armMetaskRefresh(true);
        app.keepMetaskSessionList(gateway, sign_in.models_json);
        // The session has no account key list (`/models` keys are napi's).
        app.resetApiKeyCatalog(.off);
        app.refreshChildCatalogSnapshots() catch |err| {
            @import("metacodes-internal").util.log.warn("catalog", "child catalog snapshot refresh failed: {s}", .{@errorName(err)});
        };
        if (sign_in.effort) |effort| app.setReasoningEffort(effort) catch |err| {
            @import("metacodes-internal").util.log.warn("provider", "reasoning effort {s} not applied: {s}", .{ effort.name(), @errorName(err) });
        } else app.clearReasoningEffort();
    }

    pub fn adoptMetaskSignIn(app: *App, sign_in: MetaskSession, default_forgotten: bool) !void {
        try app.bindMetaskSession(sign_in);
        if (default_forgotten) app.adoptMetaskDefault();
    }

    fn keepMetaskSessionList(app: *App, gateway: []const u8, models_json: []const u8) void {
        app.metask_session_list.begin(app.allocator, gateway) catch |err| {
            @import("metacodes-internal").util.log.warn("catalog", "Metask model list refresh not set up: {s}", .{@errorName(err)});
            return;
        };
        app.metask_session_list.listedAt(@import("metacodes-internal").util.time.nowMs());
        metask_listing_mod.keep(app.allocator, app.stateRoot(), .{ .session = .{ .gateway = gateway, .bearer = "" } }, models_json);
    }

    /// `/login`'s durable and live sign-in as one transaction (#527). A
    /// failure before or during the route switch restores the previous
    /// session and `auth.json`; the default is forgotten, and the previous
    /// session revoked at Metask (#560), only after the switch commits. Thus
    /// the current process and the next start never disagree about which
    /// login the previous route should use.
    pub fn applyMetaskSession(
        app: *App,
        sign_in: MetaskSession,
        token_json: []const u8,
        diagnostic: ?*@import("metacodes-internal").api.provider_login.ImportDiagnostic,
    ) SignInApplied {
        var applied: SignInApplied = .{};
        const storage = @import("metacodes-internal").api.stored_sign_in;
        var failure: storage.Failure = .{};
        var transaction = storage.StoredSignIn.prepare(app.allocator, app.stateRoot(), sign_in.model, sign_in.effort, &failure) catch |err| {
            applied.storage_error = err;
            return applied;
        };
        defer transaction.deinit();
        transaction.commit(token_json, diagnostic, &failure) catch |err| {
            applied.storage_error = if (diagnostic) |out| out.cause orelse err else err;
            applied.rollback_error = failure.rollback_error;
            return applied;
        };
        app.bindMetaskSession(sign_in) catch |err| {
            applied.switch_error = err;
            applied.rollback_error = transaction.rollback();
            return applied;
        };
        const completion = transaction.finish(token_json) catch |err| {
            applied.storage_error = err;
            return applied;
        };
        applied.replaced = completion.replaced;
        switch (completion.default) {
            .none => app.adoptMetaskDefault(),
            .forgotten => {
                applied.default_forgotten = true;
                app.adoptMetaskDefault();
            },
            .failed, .unreadable => |err| applied.default_error = err,
        }
        return applied;
    }

    /// Undo the Metask inventory a failed `/login` ingested (#485): the
    /// previous profile, and the session selection the kernel held. Under
    /// memory pressure the catalog may not rebuild; that is logged.
    fn restoreMetaskOffers(
        host: *provider_host_mod.Host,
        profile: ?@import("metacodes-internal").provider.profile.ProviderProfile,
        selection: ?provider_selection_mod.RuntimeSelection,
    ) void {
        if (profile) |value| host.restoreMetask(value) catch |err| {
            @import("metacodes-internal").util.log.warn("catalog", "the previous Metask models were not restored: {s}", .{@errorName(err)});
        };
        if (selection) |value| host.kernel.replaceSessionSelection(value) else host.kernel.forgetSessionSelection();
    }

    /// Retire `key`, a `selected_api_key_owned` the session no longer uses
    /// (#485): it stays readable until the next one is retired.
    fn retireApiKey(app: *App, key: []u8) void {
        if (app.retired_api_key) |older| {
            std.crypto.secureZero(u8, older);
            app.allocator.free(older);
        }
        app.retired_api_key = key;
    }

    /// What `/logout` did (#485).
    pub const SignOut = struct {
        removed: sign_out_mod.Removed,
        /// What revoking the Metask session at the server did (#527).
        revoke: metask_oauth_mod.RevokeOutcome = .nothing_stored,
        /// A key `login --provider metask` stored, also Metask's.
        key_removed: bool,
        /// The stored `/model` default was Metask's and is forgotten.
        default_cleared: bool,
        session: SessionAfter,
        /// `METASK_API_KEY` in the shell signs the next start in again.
        key_in_shell: bool,
        /// So does `METASK_API_KEY` in `<state root>/.env`.
        key_in_local_config: bool,

        pub const SessionAfter = union(enum) {
            /// The session was not on Metask; it stays where it is.
            kept,
            /// On the route `.env` configures.
            switched: Switched,
            /// Nothing to fall back to: unbound (`signed_out`).
            unbound,
            missing_key: session_auth.MissingKey,
        };

        pub const Switched = struct {
            /// The provider's display name.
            name: []const u8,
            /// Where the key it runs on came from.
            origin: route_state_mod.CredentialOrigin,
            preset: ?[]const u8 = null,
        };
    };

    /// `/logout` (#485, #499 part 2): remove both Metask sign-ins (and a
    /// Metask key stored with `login --provider metask`), forget a stored
    /// default that is Metask's, and drop every Metask credential this
    /// process holds, so nothing is sent with one again. A session on Metask
    /// then moves to the route `.env` configures, or becomes unbound.
    /// Keys of other providers are not touched.
    pub fn signOutOfMetask(app: *App) !SignOut {
        const root = app.stateRoot();
        try sign_out_mod.checkMetaskSignIns(app.allocator, root);
        // At the server first (#527): the refresh token is read from the
        // file removed below. Bounded, as the REPL waits for it.
        const revoke = metask_oauth_mod.revokeStoredSession(root, metask_oauth_mod.siteUrl(), 3000);
        const removed = try sign_out_mod.removeMetaskSignIns(app.allocator, root);
        const key_removed = provider_api_key_store.remove(app.allocator, root, provider_ids_mod.Slug.lit("metask")) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.RemoveFailed,
        };
        const host = try app.providerHost();
        const cleared_revision = sign_out_mod.clearMetaskDefault(app.allocator, root, host.kernel.catalogSnapshot()) catch |err| blk: {
            @import("metacodes-internal").util.log.warn("provider", "the stored default could not be checked: {s}", .{@errorName(err)});
            break :blk null;
        };
        if (cleared_revision) |revision| {
            // As `forgetStoredDefault`: the kernel mirrors the store's revision.
            host.kernel.adoptConfigRevision(revision);
            host.kernel.forgetGlobalSelection();
        }
        const after = try app.adoptMetaskSignOut(false);
        return .{
            .removed = removed,
            .revoke = revoke,
            .key_removed = key_removed,
            .default_cleared = cleared_revision != null,
            .session = after.session,
            .key_in_shell = after.key_in_shell,
            .key_in_local_config = after.key_in_local_config,
        };
    }

    pub const MetaskSignedOut = struct {
        session: SignOut.SessionAfter,
        key_in_shell: bool,
        key_in_local_config: bool,
    };

    pub fn adoptMetaskSignOut(app: *App, default_cleared: bool) !MetaskSignedOut {
        const host = try app.providerHost();
        if (default_cleared) app.adoptMetaskDefault();
        const on_metask = switch (app.route_state) {
            .bound => |origin| origin == .metask,
            .unbound => false,
        };

        // Every Metask credential goes before the session moves, so nothing
        // it moves to can authenticate with one: not the key just signed out
        // of, not the device session (whose refresh would write its file
        // back). The clients keep the previous route's strings, which stay
        // readable, until they are moved or emptied below.
        app.forgetMetaskCredentials();
        var session: SignOut.SessionAfter = .kept;
        if (on_metask) {
            session = .unbound;
            if (app.local_route) |local| {
                if (app.bindLocalRoute(host, local)) |switched| {
                    session = .{ .switched = switched };
                } else |err| {
                    switch (local) {
                        .provider => |chosen| @import("metacodes-internal").util.log.warn("provider", "the .env provider {s} could not be used: {s}", .{ chosen.name, @errorName(err) }),
                        .preset => |preset| @import("metacodes-internal").util.log.warn("provider", "the .env preset {s} could not be used: {s}", .{ preset.name, @errorName(err) }),
                    }
                    if (err == error.MissingCredentials) {
                        if (app.missingLocalKey(host, local)) |missing| session = .{ .missing_key = missing };
                    }
                }
            }
            if (session == .unbound or session == .missing_key) app.unbindRoute(.signed_out);
        }
        return .{
            .session = session,
            .key_in_shell = platform_paths.envIsSet("METASK_API_KEY"),
            .key_in_local_config = app.localConfigHasMetaskKey(),
        };
    }

    pub fn adoptMetaskDefault(app: *App) void {
        const host = app.provider_host orelse return;
        var store = provider_config_store.Store.initHome(app.allocator, app.stateRoot()) catch return;
        defer store.deinit();
        var document = store.load() catch return;
        defer document.deinit();
        host.kernel.adoptConfigRevision(document.config_revision);
        host.kernel.forgetGlobalSelection();
    }

    /// Whether `<state root>/.env` sets `METASK_API_KEY` now (read again:
    /// the file may have changed since the start), as `metacodes logout`
    /// reports it.
    fn localConfigHasMetaskKey(app: *App) bool {
        var local = @import("app/state_env.zig").load(app.allocator, app.stateRoot(), .{
            .keys = &.{.{ .name = "METASK_API_KEY", .provider = "metask" }},
        }) catch return false;
        defer local.deinit();
        return local.get("METASK_API_KEY") != null;
    }

    /// Forget the stored `/model` default, on disk and in the kernel (`/login`,
    /// #485: the most recent explicit choice is the sign-in). True when one
    /// was stored.
    pub fn forgetStoredDefault(app: *App) !bool {
        const outcome = @import("metacodes-internal").api.stored_sign_in.forgetDefault(app.allocator, app.stateRoot());
        switch (outcome) {
            .none, .forgotten => app.adoptMetaskDefault(),
            .failed, .unreadable => |err| return err,
        }
        return outcome == .forgotten;
    }

    /// What `/logout <provider>` did (#485).
    pub const ProviderKeyForgotten = struct {
        /// `<state root>/keys/<provider>.json` was there and is gone.
        removed: bool,
        /// `<state root>/oauth/<provider>.json` (the provider's own OAuth
        /// sign-in) was there and is gone, and whether the provider ended its
        /// refresh token first (`api/oauth_revoke.zig`).
        sign_in: oauth_revoke_mod.Forgotten = .{},
        /// The session ran on that saved key or sign-in and holds no
        /// credential now.
        unbound: bool = false,
        /// One of the provider's variables `.env` sets, which still supplies
        /// a key (a name, never a value).
        local_variable: ?[]const u8 = null,
        /// One the shell sets.
        shell_variable: ?[]const u8 = null,
        /// A key the provider's site created (`ProviderProfile.key_grant`)
        /// still works there after this: the page its owner deletes it on.
        manage_url_buf: [256]u8 = undefined,
        manage_url_len: usize = 0,

        pub fn manageUrl(self: *const ProviderKeyForgotten) ?[]const u8 {
            return if (self.manage_url_len == 0) null else self.manage_url_buf[0..self.manage_url_len];
        }
    };

    /// `/logout <provider>` (#485, 第十节第 6 条): forget the key `/login
    /// <provider>` stored, as `metacodes logout --provider` does. A session
    /// running on that key keeps nothing of it. `.env` and the shell are not
    /// edited; the result names what of them still holds a key.
    pub fn forgetProviderKey(app: *App, provider_id: provider_ids_mod.Slug) !ProviderKeyForgotten {
        const host = try app.providerHost();
        // Read before the file goes: the page is named after the key in it.
        var manage_url: ?[]u8 = null;
        defer if (manage_url) |url| app.allocator.free(url);
        if (host.registry.findById(provider_id)) |found| if (found.key_grant) |grant| {
            const openrouter_login = @import("metacodes-internal").api.openrouter_login;
            manage_url = openrouter_login.storedKeyManageUrl(app.allocator, app.stateRoot(), provider_id, openrouter_login.origin(grant), grant);
        };
        const removed = try provider_api_key_store.remove(app.allocator, app.stateRoot(), provider_id);
        var result: ProviderKeyForgotten = .{ .removed = removed };
        if (removed) if (manage_url) |url| if (url.len <= result.manage_url_buf.len) {
            @memcpy(result.manage_url_buf[0..url.len], url);
            result.manage_url_len = url.len;
        };
        const profile = host.registry.findById(provider_id) orelse return result;
        // The provider's own OAuth sign-in goes too, revoked first where the
        // profile says (#499's provider half). The process-scoped session
        // holding it is dropped: a turn boundary must not refresh it back.
        result.sign_in = try oauth_revoke_mod.forgetStoredLogin(app.allocator, app.stateRoot(), profile, oauth_revoke_mod.DEFAULT_WAIT_MS);
        const after = try app.adoptProviderSignOut(provider_id.slice(), removed, result.sign_in.removed);
        result.unbound = after.unbound;
        result.local_variable = after.local_variable;
        result.shell_variable = after.shell_variable;
        return result;
    }

    pub fn adoptProviderSignOut(app: *App, provider_name: []const u8, key_removed: bool, sign_in_removed: bool) !session_auth.ProviderChange {
        const provider_id = try provider_ids_mod.Slug.parse(provider_name);
        const host = try app.providerHost();
        var result: session_auth.ProviderChange = .{};
        if (app.oauth_session_provider) |id| if (id.eql(provider_id) and !provider_id.eqlText("metask")) {
            app.dropOAuthSession();
        };
        // The session ran on what was just removed: the saved key, or the
        // sign-in.
        const ran_on_removed = switch (app.route_state) {
            .bound => |origin| (origin == .saved_key and key_removed) or (origin == .sign_in and sign_in_removed),
            .unbound => false,
        };
        if (ran_on_removed) {
            const current = if (host.kernel.currentOfferId()) |id| host.kernel.catalogSnapshot().find(id) else null;
            if (current) |offer| if (offer.provider_id.eql(provider_id)) {
                app.unbindRoute(.{ .missing_credential = provider_id });
                result.unbound = true;
            };
        }
        const profile = host.registry.findById(provider_id) orelse return result;
        for (profile.env_aliases) |alias| {
            if (platform_paths.envIsSet(alias.name)) {
                result.shell_variable = alias.name;
            } else if (app.credentialEnvFallback().get(alias.name) != null) {
                result.local_variable = alias.name;
            }
        }
        return result;
    }

    /// `/login <provider>` stored a key or a sign-in (#566): a session running
    /// on that provider moves onto it, on the same route (model, channel,
    /// scope). A commit takes its credential once (`bindCommittedSelection`),
    /// so the session kept sending the replaced one until `/model` committed
    /// again. The route is bound again the way `/model` binds it; the selection
    /// itself does not change, so it is neither validated nor stored again. A
    /// session on another provider, or on no route, is left as it is. True
    /// when the session moved; a binding that fails is logged and leaves the
    /// previous one in force.
    pub fn adoptProviderLogin(app: *App, provider_name: []const u8) bool {
        const provider_id = provider_ids_mod.Slug.parse(provider_name) catch return false;
        // Metask's sign-in moves the session itself (`applyMetaskSession`),
        // onto the gateway the new session names.
        if (provider_id.eqlText("metask")) return false;
        // The process holds one OAuth session (single flight), which read its
        // tokens before this sign-in stored new ones. It goes, so the next
        // token request (the binding below, a turn's refresh, a later
        // `/model`) loads the login just stored, not the one it replaced.
        if (app.oauth_session_provider) |id| if (id.eql(provider_id)) {
            app.dropOAuthSession();
        };
        const host = app.providerHost() catch return false;
        const selection = host.kernel.effectiveSelection() orelse return false;
        const resolution = provider_selection_mod.resolve(host.kernel.catalogSnapshot(), selection) catch return false;
        const offer = resolution.primary();
        if (!offer.provider_id.eql(provider_id)) return false;
        // Only the route the session runs on. The kernel can name another: a
        // stored default passed over at the start for want of a credential
        // (the session went on Metask), or the offer of a `--base-url` start,
        // which runs at another endpoint. Binding that would move the session
        // to another provider or endpoint, which a login must not do.
        if (!std.mem.eql(u8, offer.endpoint_ref, app.config.base_url orelse "") or
            !std.mem.eql(u8, offer.request_model_id, app.activeModel())) return false;
        app.bindCommittedSelection(host, selection) catch |err| {
            @import("metacodes-internal").util.log.warn("provider", "/login {s}: the session keeps its previous credential ({s})", .{ provider_id.slice(), @errorName(err) });
            return false;
        };
        return true;
    }

    pub const MetaskLoginAdoption = enum { not_on_metask, adopted, other_gateway };

    pub fn adoptMetaskLogin(app: *App) MetaskLoginAdoption {
        const live = app.liveRoute() orelse return .not_on_metask;
        if (!live.oauth or !live.provider.eqlText("metask")) return .not_on_metask;
        const running = std.mem.trimEnd(u8, MetaskKeyRoute.gatewayOriginOf(app.api_client.base_url) orelse return .not_on_metask, "/");
        var stored = provider_oauth_mod.Session.initHome(app.allocator, app.stateRoot(), provider_ids_mod.Slug.lit("metask")) catch return .other_gateway;
        defer stored.deinit();
        if (!(stored.load() catch false)) return .other_gateway;
        const tokens = stored.tokens orelse return .other_gateway;
        if (!std.mem.eql(u8, std.mem.trimEnd(u8, tokens.gateway_url orelse "", "/"), running)) return .other_gateway;
        if (app.oauth_session_provider) |id| if (id.eqlText("metask")) {
            app.dropOAuthSession();
        };
        return .adopted;
    }

    /// Drop the Metask material this process holds, for `/logout`: the
    /// device session, the key route and the account's key list, the key
    /// picked in `/models`, and `--api-key` when it was Metask's. From here
    /// no commit can authenticate with any of them.
    fn forgetMetaskCredentials(app: *App) void {
        if (app.oauth_session_provider) |id| if (id.eqlText("metask")) {
            app.dropOAuthSession();
        };
        app.config.metask_oauth_selected = false;
        app.metask_listed_beside = false;
        app.metask_session_list.forget(app.allocator);
        if (app.metask_key_route) |*route| route.deinit(app.allocator);
        app.metask_key_route = null;
        app.resetApiKeyCatalog(.off);
        if (app.selected_api_key_owned) |old| {
            // Retired, not freed: the clients may still borrow it until the
            // session moves.
            app.retireApiKey(old);
            app.selected_api_key_owned = null;
        }
        const flag_is_metask = if (app.config.provider_profile) |name| std.ascii.eqlIgnoreCase(name, "metask") else true;
        if (flag_is_metask) app.config.api_key = null;
    }

    /// The session holds no credential from here (#484/#485): every client
    /// gets an empty one, which the transports refuse before building a
    /// request, and the REPL refuses first.
    fn unbindRoute(app: *App, reason: route_state_mod.Unbound) void {
        // No route is in force: the kernel's current offer goes too, so
        // nothing that reads it names the provider just left.
        if (app.provider_host) |host| host.kernel.forgetSessionSelection();
        if (app.agent_jobs) |*jobs| jobs.setApiKey("") catch {};
        app.api_key = "";
        app.api_client.credential = .{ .fixed = "" };
        if (app.openai_client) |*client| client.credential = .{ .fixed = "" };
        if (app.gemini_client) |*client| client.credential = .{ .fixed = "" };
        if (app.bedrock_client) |*client| client.credential = .{ .fixed = "" };
        app.swarm.api_key = "";
        app.route_state = .{ .unbound = reason };
    }

    /// Bind the route `.env` configures for this session: its preset, as
    /// level 6 of a start applies it (#489), else its provider on its
    /// default route; the model the file names refines either. That is what a
    /// start with only that file resolves to. Returns the provider's display
    /// name and where its key came from.
    ///
    /// When that provider is Metask, the key is `.env`'s and no other
    /// (#485): the session signed out of everything else Metask's, and a
    /// key in the shell is not what `.env` configures. It becomes the
    /// session's Metask API-key route, as a start on that file has.
    fn bindLocalRoute(app: *App, host: *provider_host_mod.Host, local: LocalRoute) !SignOut.Switched {
        var arena_state = std.heap.ArenaAllocator.init(app.allocator);
        defer arena_state.deinit();
        const resolved = switch ((try presets_mod.resolveLocal(arena_state.allocator(), &host.registry, local)) orelse return error.NoRoute) {
            .resolved => |found| found,
            .model_unchosen => return error.NoRoute,
        };
        const route = resolved.route;
        const profile = host.registry.findById(route.provider_id) orelse return error.UnknownProvider;
        const offer = host.kernel.catalogSnapshot().find(route.offer_id) orelse return error.OfferUnavailable;
        const metask = profile.id.eqlText("metask");
        if (metask) {
            // `forgetMetaskCredentials` dropped the previous one.
            std.debug.assert(app.metask_key_route == null);
            const key = localMetaskKey(app.credentialEnvFallback(), profile) orelse return error.MissingCredentials;
            const gateway = MetaskKeyRoute.gatewayOriginOf(offer.endpoint_ref) orelse return error.UnexpectedUrl;
            app.metask_key_route = .{ .gateway_origin = try app.allocator.dupe(u8, gateway), .startup_key = key };
        }
        errdefer if (metask) {
            if (app.metask_key_route) |*attempted| attempted.deinit(app.allocator);
            app.metask_key_route = null;
        };
        const committed = try app.commitModelSelection(.{
            .offer_id = offer.offer_id,
            .offer_revision = offer.offer_revision,
            .controls = .{},
            .scope = .session,
        });
        if (committed != .committed) return error.SelectionRefused;
        if (resolved.reasoning_effort) |effort| app.setReasoningEffort(effort) catch |err| {
            @import("metacodes-internal").util.log.warn("provider", "reasoning effort {s} not applied: {s}", .{ effort.name(), @errorName(err) });
        };
        return .{
            .name = profile.display_name,
            // A Metask binding is labelled Metask's (`bindingOrigin`); the
            // key is `.env`'s by construction.
            .origin = if (metask) .local_config else switch (app.route_state) {
                .bound => |origin| origin,
                .unbound => .unknown,
            },
            .preset = presetName(local),
        };
    }

    fn presetName(local: LocalRoute) ?[]const u8 {
        return switch (local) {
            .preset => |preset| preset.name,
            .provider => null,
        };
    }

    fn missingLocalKey(app: *App, host: *provider_host_mod.Host, local: LocalRoute) ?session_auth.MissingKey {
        var arena_state = std.heap.ArenaAllocator.init(app.allocator);
        defer arena_state.deinit();
        const resolved = (presets_mod.resolveLocal(arena_state.allocator(), &host.registry, local) catch return null) orelse return null;
        const profile = host.registry.findById(resolved.providerId()) orelse return null;
        const setup = providerSetup(host, profile.id);
        return .{
            .preset = presetName(local),
            .name = profile.display_name,
            .provider = @import("metacodes-base").app.model_offers.Slug.parse(profile.id.slice()) catch unreachable,
            .variable = setup.variable,
            .login = setup.sign_in or profile.api_key_setup != null,
        };
    }

    /// The Metask key in `local`, the host's `.env` layer: borrowed from it,
    /// which lives for the process. Null when it holds none.
    fn localMetaskKey(local: provider_credential_mod.EnvLookup, profile: *const @import("metacodes-internal").provider.profile.ProviderProfile) ?[]const u8 {
        for (profile.env_aliases) |alias| {
            if (local.get(alias.name)) |value| if (value.len > 0) return value;
        }
        return null;
    }

    /// 当前 provider 的模型档位表(low/mid/high)。未配置 → null(档位名全 inherit)。
    /// 返回指针借用 App 生命周期的表,启动后只读——后台 worker 线程读安全。
    pub fn activeModelTiers(app: *const App) ?*const @import("metacodes-internal").api.model_tiers.ProviderTiers {
        const table = &(app.model_tiers_table orelse return null);
        return table.forKind(app.config.provider_kind);
    }

    /// 供 subagent ctx.api_client(web_search 是 Anthropic server tool,只 Anthropic 用)。
    /// 非 Anthropic provider → null(subagent 不能用 web_search,其余工具照常)。
    pub fn anthropicClientOrNull(app: *App) ?*client_mod.Client {
        return switch (app.config.provider_kind) {
            .anthropic => &app.api_client,
            else => null,
        };
    }

    pub fn deinit(app: *App) void {
        // `config.state_root` may borrow this buffer, so it goes last, after
        // `app` itself is destroyed: read both fields now, not from the freed App.
        const allocator = app.allocator;
        const state_root_default = app.state_root_default;
        defer if (state_root_default) |owned| allocator.free(owned);
        if (app.session_selection_dir) |dir| allocator.free(dir);
        const command_line_base_url = app.command_line_base_url;
        defer if (command_line_base_url) |url| allocator.free(url);
        // Every background worker stops (and is joined) before anything it
        // shares is freed; a host may already have done this (idempotent).
        app.stopBackgroundWork();
        // 最先 drain 后台 subagent：abort 全部 running → join 全部线程 → free。
        // 必须早于任何共享资源（agents/dyn_registry/skills/allocator）释放，
        // 否则在跑的后台线程会触碰已释放内存（UAF）。job 用专属 Client，不依赖 api_client。
        if (app.agent_jobs) |*aj| aj.deinit();
        // Swarm:abort+join 全 teammate → free（必须早于共享资源释放，同 agent_jobs 理由）。
        app.swarm.deinit();
        if (app.oauth_session) |*session| {
            session.shutdown_grace_ms = app.oauth_shutdown_grace_ms;
            session.deinit();
            app.oauth_session = null;
        }
        if (app.transcript_writer) |*w| {
            w.settleMeta(&app.conversation);
            w.deinit();
        }
        if (app.borrowed_session_dir) |dir| app.allocator.free(dir);
        app.borrowed_session_dir = null;
        if (app.transcript_format_unsupported) |msg| app.allocator.free(msg);
        app.transcript_format_unsupported = null;
        app.transcript_meta_error = null;
        app.handed_off_sessions.deinit(app.allocator);
        app.api_client.deinit();
        app.resetApiKeyCatalog(.off);
        app.api_key_catalog.deinit();
        // A refresh still in flight finishes (and frees itself) on its own thread.
        if (app.models_refresh) |refresh| refresh.release();
        if (app.openrouter_refresh) |refresh| refresh.release();
        app.metask_session_list.deinit(app.allocator);
        if (app.metask_live_gateway) |gw| app.allocator.free(gw);
        if (app.metask_live_previous_kept) |kept_body| app.allocator.free(kept_body);
        if (app.metask_key_route) |*route| route.deinit(app.allocator);
        for (&app.parked_login_workers) |*slot| if (slot.*) |worker| {
            worker.cancel();
            worker.join();
            app.allocator.destroy(worker);
            slot.* = null;
        };
        for (app.retained_renewal_routes.items) |route| route.destroy(app.allocator);
        app.retained_renewal_routes.deinit(app.allocator);
        if (app.provider_host) |host| host.destroy();
        app.route_strings.deinit();
        if (app.selected_api_key_owned) |k| {
            @memset(k, 0);
            app.allocator.free(k);
        }
        if (app.retired_api_key) |k| {
            std.crypto.secureZero(u8, k);
            app.allocator.free(k);
        }
        if (app.model_switch_owned) |m| app.allocator.free(m);
        if (app.model_tiers_table) |*t| t.deinit();
        if (app.model_prices) |prices| {
            if (pricing.installedConfigured().ptr == prices.ptr) pricing.installConfigured(&.{});
            pricing.freeConfigured(app.allocator, prices);
            app.allocator.free(prices);
        }
        if (app.pending_model_switch_compact) |pending| app.allocator.free(pending.previous_model);
        if (app.openai_client) |*oc| oc.deinit();
        if (app.gemini_client) |*gc| gc.deinit();
        if (app.bedrock_client) |*bc| bc.deinit();
        app.file_change_journal.deinit();
        app.conversation.deinit();
        if (app.kg) |*k| k.deinit();
        if (app.kg_autostart) |starter| starter.destroy();
        if (app.kg_projects_dir.len > 0) app.allocator.free(app.kg_projects_dir);
        if (app.kg_summary.len > 0) app.allocator.free(app.kg_summary);
        if (app.jev) |runtime| runtime.destroy(app.allocator);
        app.tool_defs_arena.deinit();
        if (app.active_skill) |*active| {
            active.deinit();
            app.active_skill = null;
            app.permission_ctx.active_skill = null;
        }
        app.skill_runtime.deinit();
        app.skills.deinit();
        for (app.skills_generations.items) |set| {
            set.deinit();
            app.allocator.destroy(set);
        }
        app.skills_generations.deinit(app.allocator);
        app.clearSkillChanged();
        app.skill_changed.deinit(app.allocator);
        app.skill_overrides.deinit();
        app.read_state.deinit();
        if (app.lsp_service) |svc| svc.shutdown(); // 关所有 language server + reaper 线程
        app.tasks.deinit();
        app.goal_state.deinit();
        if (app.mcp_hot) |startup| {
            startup.cancelAndJoin();
            app.mcp_hot = null;
        }
        for (app.mcp_relists.items) |relist| {
            relist.cancel.abort(.user_interrupt);
            relist.destroy();
        }
        app.mcp_relists.deinit(app.allocator);
        app.mcp_session_configs.deinit(app.allocator);
        // MCP：先 session（释放 binding 内存）再 client（关 transport + reap 子进程）
        for ([_]*std.ArrayList(McpSessionEntry){ &app.mcp_sessions, &app.mcp_retired }) |list| {
            for (list.items) |*entry| {
                entry.session.deinit();
                entry.client.close();
                app.allocator.destroy(entry.client);
                app.allocator.free(entry.name);
            }
            list.deinit(app.allocator);
        }
        if (app.mcp_watch) |*watch| watch.deinit();
        app.mcp_watch = null;
        freeStringKeys(app.allocator, &app.mcp_known);
        {
            var it = app.mcp_logins_tried.keyIterator();
            while (it.next()) |key| app.allocator.free(key.*);
            app.mcp_logins_tried.deinit(app.allocator);
        }
        freeStringList(app.allocator, &app.mcp_bad_sources);
        app.clearMcpEvents();
        app.mcp_events.deinit(app.allocator);
        if (app.mcp_arena) |arena_state| {
            app.mcp_report = .{};
            app.mcp_unavailable = &.{};
            arena_state.deinit();
            app.allocator.destroy(arena_state);
            app.mcp_arena = null;
        }
        for (app.mcp_hot_arenas.items) |arena_state| {
            arena_state.deinit();
            app.allocator.destroy(arena_state);
        }
        app.mcp_hot_arenas.deinit(app.allocator);
        app.dyn_registry.deinit();
        if (app.project_dir) |p| app.allocator.free(p);
        if (app.memdir_abs.len > 0) app.allocator.free(app.memdir_abs);
        app.agents.deinit();
        if (app.plugin_snapshot) |snapshot| snapshot.destroy();
        for (app.worktree_stack.items) |entry| {
            app.allocator.free(entry.worktree_path);
            app.allocator.free(entry.original_cwd);
        }
        app.worktree_stack.deinit(app.allocator);
        app.cron_registry.deinit();
        app.model_context.deinit();
        if (app.rule_set) |*r| r.deinit();
        if (app.settings) |*s| s.deinit();
        app.freeAdditionalDirs();
        if (app.snapshot_cache) |*c| c.deinit(); // U5 B1
        if (app.sandbox_settings) |*s| s.deinit();
        if (app.hooks) |*h| h.deinit();
        if (app.hook_diagnostics) |*d| d.deinit();
        if (app.cwd_abs) |c| app.allocator.free(c);
        for (app.retired_workspace_strings.items) |s| app.allocator.free(s);
        app.retired_workspace_strings.deinit(app.allocator);
        if (app.jobs) |*j| j.deinit();
        if (app.system_prompt) |s| app.allocator.free(s);
        if (app.rsi_policy) |*policy| policy.deinit();
        if (app.user_context) |u| app.allocator.free(u);
        app.provider_io.deinit();
        app.allocator.destroy(app.provider_io);
        app.allocator.destroy(app);
        // Every Run of this App has ended: send what is queued (last App only).
        @import("metacodes-internal").telemetry.telemetry.release();
    }

    /// Fill `api_key_catalog` for the `/models` key menu, once, the first time
    /// the menu is drawn. Startup does not wait for it: only that menu reads
    /// the list, and with a plain API key the account endpoint refuses the
    /// request, so fetching at startup was a failed round trip on every start
    /// (`api_keys.bearerFor`). The menu does not wait for it either: it loads
    /// on a thread of its own and the input loop takes it
    /// (`takeApiKeyCatalog`). Whatever the outcome, an empty list falls back
    /// to the key in use.
    pub fn ensureApiKeyCatalog(app: *App) void {
        if (app.api_key_catalog_load != .deferred) return;
        // The list and the sign-in that asks for it are Metask's, and the
        // request goes to the route's own address: on any other route it
        // would carry the Metask token there. The menu says the list is
        // unavailable, and loads it once the session is back.
        if (!app.onMetaskKeyRoute()) return;
        const load = api_keys_mod.Load.start(app.api_client.base_url, app.api_key, app.stateRoot()) catch |err| {
            @import("metacodes-internal").util.log.debug("auth", "api key list not started: {s}", .{@errorName(err)});
            app.api_key_catalog_load = .loaded;
            app.fallBackToCurrentApiKey();
            return;
        };
        app.api_key_catalog_load = .{ .loading = load };
    }

    pub fn accountCatalog(app: *App) @import("metacodes-base").app.account_catalog.Source {
        return @import("app/account_catalog.zig").bind(app);
    }

    pub fn activeEffortLabel(app: *const App) ?[]const u8 {
        const effort = app.config.reasoning_effort orelse return null;
        return app.api_client.catalog.effortLabelFor(app.activeModel(), effort);
    }

    pub fn modelRoutes(app: *App) @import("metacodes-base").app.model_routes.Session {
        return ModelRoutes.bind(app);
    }

    pub const CatalogChanges = @import("metacodes-base").app.model_routes.Changes;

    pub fn pollCatalogs(app: *App, now: i64) CatalogChanges {
        const router = app.takeOpenRouterRefresh(now);
        const keys = app.takeApiKeyCatalog();
        const models = app.takeModelsRefresh();
        const metask = app.takeMetaskSessionList();
        return .{ .account = keys or models or metask, .offers = router.listed or models or metask };
    }

    pub fn apiKeyCatalogLoading(app: *const App) bool {
        return app.api_key_catalog_load == .loading;
    }

    pub fn takeApiKeyCatalog(app: *App) bool {
        const load = switch (app.api_key_catalog_load) {
            .loading => |load| load,
            else => return false,
        };
        if (!load.finished()) return false;
        app.api_key_catalog_load = .loaded;
        defer load.release();
        if (load.take()) |body| {
            defer {
                std.crypto.secureZero(u8, body);
                std.heap.c_allocator.free(body);
            }
            app.api_key_catalog.loadFromJson(body) catch |err| {
                @import("metacodes-internal").util.log.debug("auth", "api key list unreadable: {s}", .{@errorName(err)});
            };
        }
        app.fallBackToCurrentApiKey();
        return true;
    }

    fn fallBackToCurrentApiKey(app: *App) void {
        if (app.api_key_catalog.entries.items.len != 0) return;
        app.api_key_catalog.addCurrentKeyFallback(app.api_key) catch |err| {
            @import("metacodes-internal").util.log.debug("auth", "current API key fallback unavailable: {s}", .{@errorName(err)});
        };
    }

    fn resetApiKeyCatalog(app: *App, next: ApiKeyCatalogLoad) void {
        switch (app.api_key_catalog_load) {
            .loading => |load| load.release(),
            else => {},
        }
        app.api_key_catalog.clear();
        app.api_key_catalog_load = next;
    }

    /// Whether the session runs on its Metask API-key route now: it has one
    /// (`metask_key_route`), it is on the Messages wire, and its requests go
    /// to a Metask gateway: a Metask offer since the last commit, else the
    /// route's own gateway. A `/model` switch to another provider moves the
    /// clients, not the record.
    pub fn onMetaskKeyRoute(app: *const App) bool {
        const route = app.metask_key_route orelse return false;
        if (app.config.provider_kind != .anthropic) return false;
        // After a commit: a Metask offer, whichever Metask gateway it is at
        // (the compiled one, or one a catalog named), with the session's key.
        if (app.live_route) |live| return live.provider.eqlText("metask");
        const origin = MetaskKeyRoute.gatewayOriginOf(app.api_client.base_url) orelse return false;
        return std.mem.eql(u8, origin, route.gateway_origin);
    }

    pub fn hasAccountKeyList(app: *const App) bool {
        if (app.api_key_catalog_load == .off or !app.onMetaskKeyRoute()) return false;
        if (api_keys_mod.endpointNamed()) return true;
        const auth = @import("metacodes-internal").core.auth;
        var stored = auth.loadDefault(app.allocator, app.stateRoot()) catch return false;
        defer stored.deinit(app.allocator);
        return stored.oauth != null;
    }

    /// Drop a loaded `/models` key list: it is the Metask account's, and the
    /// session has left the Metask route. The menu loads it again when the
    /// session is back (`ensureApiKeyCatalog`).
    fn forgetApiKeyCatalog(app: *App) void {
        if (app.api_key_catalog_load != .loaded and app.api_key_catalog_load != .loading) return;
        app.resetApiKeyCatalog(.deferred);
    }

    /// Fill `api_client.catalog` from the route's `/v1/models`. With the cache
    /// on, a fresh stored answer for this endpoint and credential answers now
    /// and a background refresh fetches the current one; on a miss the same
    /// fetch starts and init waits for it at most
    /// `models_cache.STARTUP_WAIT_MS`, after which the session starts on the
    /// local tables and takes the answer at an idle point. Without the cache
    /// the answer is fetched before init returns, within the page deadline.
    fn loadModelCatalog(app: *App, use_cache: bool, start_listing: MetaskStartListing) void {
        const log = @import("metacodes-internal").util.log;
        switch (start_listing) {
            .live => |live| return app.adoptStartModels(live.body),
            .kept => |body| {
                app.adoptStartModels(body);
                if (!use_cache or @import("metacodes-internal").platform.paths.envIsPresent("METACODES_NO_PROBE")) return;
                const auth = app.routeAuthHeader() orelse return;
                defer app.freeRouteAuthHeader(auth);
                const header: std.http.Header = .{ .name = auth.name, .value = auth.value };
                app.models_refresh = models_cache_mod.Refresh.start(models_cache_mod.Key.of(app.api_client.base_url, header), app.api_client.base_url, header, app.stateRoot()) catch |err| blk: {
                    log.debug("catalog", "background /v1/models refresh not started: {s}", .{@errorName(err)});
                    break :blk null;
                };
                return;
            },
            .failed => return,
            .not_needed => {},
        }
        if (!use_cache) return app.probeModelCatalog();
        const auth = app.routeAuthHeader() orelse return app.probeModelCatalog();
        defer app.freeRouteAuthHeader(auth);
        const header: std.http.Header = .{ .name = auth.name, .value = auth.value };
        const base_url = app.api_client.base_url;
        const key = models_cache_mod.Key.of(base_url, header);
        const now = @import("metacodes-internal").util.time.nowUnix();

        if (models_cache_mod.load(app.allocator, app.stateRoot(), key, base_url, now, models_cache_mod.TTL_SECONDS)) |body| {
            defer app.allocator.free(body);
            if (app.api_client.catalog.loadFromModelsListJson(body)) |_| {
                log.debug("catalog", "/v1/models from the cache; refreshing in the background", .{});
                app.adoptMetaskKeyModels(base_url, body);
                app.models_refresh = models_cache_mod.Refresh.start(key, base_url, header, app.stateRoot()) catch |err| blk: {
                    log.debug("catalog", "background /v1/models refresh not started: {s}", .{@errorName(err)});
                    break :blk null;
                };
                return;
            } else |err| {
                log.debug("catalog", "cached /v1/models unusable ({s}); fetching", .{@errorName(err)});
                app.api_client.catalog.deinit();
                app.api_client.catalog = @import("metacodes-internal").api.catalog.Catalog.init(app.allocator);
            }
        }

        const refresh = models_cache_mod.Refresh.start(key, base_url, header, app.stateRoot()) catch |err| {
            log.debug("catalog", "/v1/models fetch not started: {s}", .{@errorName(err)});
            return app.probeModelCatalog();
        };
        app.models_refresh = refresh;
        if (!refresh.waitFinished(models_cache_mod.STARTUP_WAIT_MS)) {
            log.debug("catalog", "/v1/models has not answered in {d}ms; starting on the local table", .{models_cache_mod.STARTUP_WAIT_MS});
            return;
        }
        app.models_refresh = null;
        defer refresh.release();
        const body = refresh.take() orelse return;
        defer std.heap.c_allocator.free(body);
        app.api_client.catalog.loadFromModelsListJson(body) catch |err| {
            log.debug("catalog", "parse /v1/models failed: {s}", .{@errorName(err)});
            return;
        };
        app.adoptMetaskKeyModels(base_url, body);
    }

    fn adoptStartModels(app: *App, body: []const u8) void {
        app.api_client.catalog.loadFromModelsListJson(body) catch |err| {
            @import("metacodes-internal").util.log.debug("catalog", "the start's /v1/models answer is no client catalog: {s}", .{@errorName(err)});
            return;
        };
        app.adoptMetaskKeyModels(app.api_client.base_url, body);
    }

    fn loadMetaskChatKeyCatalog(app: *App, io: std.Io, api_key: []const u8, use_cache: bool, start_listing: MetaskStartListing) void {
        var gw_buf: [1024]u8 = undefined;
        var msg_buf: [1024]u8 = undefined;
        const messages_url: ?[]const u8 = if (app.config.base_url) |base_url| blk: {
            const gateway = metask_listing_mod.requestGateway(&gw_buf, base_url) orelse break :blk null;
            break :blk std.fmt.bufPrint(&msg_buf, "{s}/v1/messages", .{gateway}) catch null;
        } else metask_listing_mod.keyMessagesUrl(&msg_buf, null) catch null;
        const handed: ?[]const u8 = switch (start_listing) {
            .live => |live| live.body,
            .kept => |body| body,
            .failed => return,
            .not_needed => null,
        };
        const handed_complete = switch (start_listing) {
            .live => |live| live.complete,
            else => true,
        };
        if (handed) |body| {
            app.adoptStartModels(body);
            if (messages_url) |url| if (api_key.len > 0) {
                const route: metask_listing_mod.Route = .{ .key = .{ .messages_url = url, .api_key = api_key } };
                if (handed_complete) {
                    metask_listing_mod.rememberInMemory(app.stateRoot(), route, body);
                }
            };
            app.syncClientCatalogs();
            return;
        }
        if (@import("metacodes-internal").platform.paths.envIsPresent("METACODES_NO_PROBE") or api_key.len == 0) return;
        const resolved_url = messages_url orelse return;
        const key_route: metask_listing_mod.Route = .{ .key = .{ .messages_url = resolved_url, .api_key = api_key } };
        if (use_cache) {
            if (metask_listing_mod.kept(app.allocator, app.stateRoot(), key_route)) |kept_body| {
                defer app.allocator.free(kept_body);
                if (app.api_client.catalog.loadFromModelsListJson(kept_body)) |_| {
                    metask_listing_mod.rememberInMemory(app.stateRoot(), key_route, kept_body);
                    app.syncClientCatalogs();
                    return;
                } else |_| {
                    app.api_client.catalog.deinit();
                    app.api_client.catalog = @import("metacodes-internal").api.catalog.Catalog.init(app.allocator);
                }
            }
        }
        const deadline_ms = if (use_cache) metask_listing_mod.LISTING_DEADLINE_MS else client_mod.STARTUP_PROBE_TIMEOUT_MS;
        const body, const complete = switch (metask_listing_mod.fetch(app.allocator, io, key_route, deadline_ms)) {
            .body => |b| .{ b, true },
            .truncated => |b| .{ b, false },
            .refused, .failed => return,
        };
        defer app.allocator.free(body);
        if (!complete) {
            if (metask_listing_mod.rememberedCopy(app.allocator, app.stateRoot(), key_route)) |prev| {
                defer app.allocator.free(prev);
                if (app.api_client.catalog.loadFromModelsListJson(prev)) |_| {
                    app.syncClientCatalogs();
                    return;
                } else |_| {}
            }
            if (metask_listing_mod.kept(app.allocator, app.stateRoot(), key_route)) |prev| {
                defer app.allocator.free(prev);
                if (app.api_client.catalog.loadFromModelsListJson(prev)) |_| {
                    metask_listing_mod.rememberInMemory(app.stateRoot(), key_route, prev);
                    app.syncClientCatalogs();
                    return;
                } else |_| {}
            }
            app.api_client.catalog.loadFromModelsListJson(body) catch return;
            app.syncClientCatalogs();
            return;
        }
        app.api_client.catalog.loadFromModelsListJson(body) catch return;
        if (use_cache) {
            metask_listing_mod.keep(app.allocator, app.stateRoot(), key_route, body);
        } else {
            metask_listing_mod.rememberInMemory(app.stateRoot(), key_route, body);
        }
        app.syncClientCatalogs();
    }

    /// The credential header the Anthropic client's requests carry now
    /// (owned; `freeRouteAuthHeader`). Null when it cannot build one, as the
    /// client's own requests would then fail.
    fn routeAuthHeader(app: *App) ?@import("metacodes-internal").api.auth_header.Header {
        return app.api_client.credential.header(app.allocator, app.api_client.auth_scheme) catch null;
    }

    fn freeRouteAuthHeader(app: *App, header: @import("metacodes-internal").api.auth_header.Header) void {
        std.crypto.secureZero(u8, header.value);
        app.allocator.free(header.value);
    }

    /// Take a finished background `/v1/models` refresh into the live catalog,
    /// and start the Metask sign-in's list refresh when it is due.
    /// The REPL calls it where nothing is reading the catalog: before it
    /// reads input and before a turn. An answer for a route or credential the
    /// session has since left (a key picked in `/models`, another route) is
    /// dropped; the answer it would replace was fetched for the current one.
    pub fn adoptModelCatalogRefresh(app: *App) void {
        _ = app.takeOpenRouterRefresh(@import("metacodes-internal").util.time.nowMs());
        _ = app.takeModelsRefresh();
        _ = app.takeMetaskSessionList();
        app.startMetaskSessionList();
    }

    pub fn takeMetaskSessionList(app: *App) bool {
        const refresh = app.metask_session_list.takeFinished() orelse return false;
        defer refresh.release();
        const now_ms = @import("metacodes-internal").util.time.nowMs();
        const body = refresh.take() orelse {
            app.metask_session_list.missedAt(now_ms);
            return false;
        };
        defer std.heap.c_allocator.free(body);
        const gateway = app.metaskSessionGateway() orelse return false;
        if (!std.mem.eql(u8, gateway, refresh.gateway)) return false;
        const log = @import("metacodes-internal").util.log;
        const host = app.providerHost() catch |err| {
            log.warn("catalog", "the refreshed Metask model list was not taken: {s}", .{@errorName(err)});
            app.metask_session_list.missedAt(now_ms);
            return false;
        };
        host.ingestMetask(gateway, body, .messages_and_chat) catch |err| {
            log.warn("catalog", "the refreshed Metask model list was not taken ({s}); the picker keeps the previous one", .{@errorName(err)});
            app.metask_session_list.missedAt(now_ms);
            return false;
        };
        app.metask_session_list.listedAt(now_ms);
        metask_listing_mod.keep(app.allocator, app.stateRoot(), .{ .session = .{ .gateway = refresh.gateway, .bearer = "" } }, body);
        if (!app.onMetaskSession()) return true;
        app.seedStartupSelection(host);
        var fresh = @import("metacodes-internal").api.catalog.Catalog.init(app.allocator);
        fresh.loadFromModelsListJson(body) catch |err| {
            fresh.deinit();
            log.debug("catalog", "the refreshed Metask list is no client catalog: {s}", .{@errorName(err)});
            return true;
        };
        app.api_client.catalog.deinit();
        app.api_client.catalog = fresh;
        app.refreshChildCatalogSnapshots() catch |err| {
            log.warn("catalog", "child catalog snapshot refresh failed: {s}", .{@errorName(err)});
        };
        return true;
    }

    fn startMetaskSessionList(app: *App) void {
        const now_ms = @import("metacodes-internal").util.time.nowMs();
        if (!app.metask_session_list.due(now_ms)) return;
        const gateway = app.metaskSessionGateway() orelse return;
        const bearer = app.metaskSessionToken(gateway) orelse return;
        defer {
            std.crypto.secureZero(u8, bearer);
            app.allocator.free(bearer);
        }
        const refresh = metask_session_list_mod.Refresh.start(gateway, bearer) catch |err| {
            @import("metacodes-internal").util.log.debug("catalog", "Metask model list refresh not started: {s}", .{@errorName(err)});
            app.metask_session_list.missedAt(now_ms);
            return;
        };
        app.metask_session_list.track(refresh);
    }

    fn metaskSessionGateway(app: *const App) ?[]const u8 {
        if (!app.metaskSignInListed()) return null;
        return app.metask_session_list.gateway;
    }

    fn metaskSignInListed(app: *const App) bool {
        return app.config.metask_oauth_selected or app.metask_listed_beside;
    }

    fn listMetaskBeside(app: *App) void {
        if (app.config.metask_oauth_selected or app.metask_key_route != null) return;
        const profile_name = app.config.provider_profile orelse return;
        if (std.ascii.eqlIgnoreCase(profile_name, "metask")) return;
        if (std.ascii.eqlIgnoreCase(app.config.resolved_provider_id orelse "", "metask")) return;
        const log = @import("metacodes-internal").util.log;
        var session = provider_oauth_mod.Session.initHome(app.allocator, app.stateRoot(), provider_ids_mod.Slug.lit("metask")) catch return;
        defer session.deinit();
        if (!(session.load() catch false)) return;
        const tokens = session.tokens orelse return;
        const gateway = (metask_oauth_mod.modelGateway(tokens.gateway_url) catch null) orelse return;
        app.metask_session_list.begin(app.allocator, gateway) catch |err| {
            log.warn("catalog", "Metask model list refresh not set up: {s}", .{@errorName(err)});
            return;
        };
        app.metask_session_list.missedAtStart(@import("metacodes-internal").util.time.nowMs());
        app.metask_listed_beside = true;
        const kept = metask_listing_mod.kept(app.allocator, app.stateRoot(), .{ .session = .{ .gateway = gateway, .bearer = "" } }) orelse return;
        defer app.allocator.free(kept);
        const host = app.providerHost() catch |err| {
            log.warn("catalog", "Metask provider host unavailable: {s}", .{@errorName(err)});
            return;
        };
        host.ingestMetask(gateway, kept, .messages_and_chat) catch |err| {
            log.warn("catalog", "the kept Metask model list was not taken: {s}", .{@errorName(err)});
            return;
        };
        metask_listing_mod.rememberInMemory(app.stateRoot(), .{ .session = .{ .gateway = gateway, .bearer = "" } }, kept);
    }

    fn metaskSessionToken(app: *App, gateway: []const u8) ?[]u8 {
        app.oauth_session_guard.borrowAbortable(null) catch unreachable;
        defer app.oauth_session_guard.releaseBorrow();
        const owner = app.oauth_session_provider orelse return app.storedMetaskToken(gateway);
        if (!owner.eqlText("metask")) return app.storedMetaskToken(gateway);
        const session = if (app.oauth_session) |*held| held else return null;
        session.mutex.lock();
        defer session.mutex.unlock();
        if (session.refreshing) return null;
        const tokens = session.tokens orelse return null;
        if (tokens.isExpiredAt(@import("metacodes-internal").util.time.nowUnix())) return null;
        const token_gateway = (metask_oauth_mod.modelGateway(tokens.gateway_url) catch null) orelse return null;
        if (!std.mem.eql(u8, token_gateway, gateway)) return null;
        return app.allocator.dupe(u8, tokens.access_token) catch null;
    }

    fn metaskSignInServes(app: *App, endpoint: []const u8) bool {
        app.oauth_session_guard.borrowAbortable(null) catch unreachable;
        defer app.oauth_session_guard.releaseBorrow();
        const owner = app.oauth_session_provider orelse return false;
        if (!owner.eqlText("metask")) return false;
        const session = if (app.oauth_session) |*held| held else return false;
        return metaskGatewayServes(session, endpoint);
    }

    fn metaskGatewayServes(session: *provider_oauth_mod.Session, endpoint: []const u8) bool {
        session.mutex.lock();
        defer session.mutex.unlock();
        const tokens = session.tokens orelse return false;
        const gateway = (metask_oauth_mod.modelGateway(tokens.gateway_url) catch null) orelse return false;
        return endpoint.len > gateway.len and std.mem.startsWith(u8, endpoint, gateway) and endpoint[gateway.len] == '/';
    }

    fn onMetaskRoute(app: *const App) bool {
        const live = app.liveRoute() orelse return false;
        return live.provider.eqlText("metask");
    }

    fn storedMetaskToken(app: *App, gateway: []const u8) ?[]u8 {
        if (!app.metask_listed_beside) return null;
        var session = provider_oauth_mod.Session.initHome(app.allocator, app.stateRoot(), provider_ids_mod.Slug.lit("metask")) catch return null;
        defer session.deinit();
        if (!(session.load() catch false)) return null;
        const tokens = session.tokens orelse return null;
        if (tokens.isExpiredAt(@import("metacodes-internal").util.time.nowUnix())) return null;
        const token_gateway = (metask_oauth_mod.modelGateway(tokens.gateway_url) catch null) orelse return null;
        if (!std.mem.eql(u8, token_gateway, gateway)) return null;
        return app.allocator.dupe(u8, tokens.access_token) catch null;
    }

    fn onMetaskSession(app: *const App) bool {
        const live = app.liveRoute() orelse return false;
        return live.oauth and live.provider.eqlText("metask");
    }

    pub fn modelsRefreshRunning(app: *const App) bool {
        const refresh = app.models_refresh orelse return false;
        return !refresh.finished();
    }

    pub fn takeModelsRefresh(app: *App) bool {
        const refresh = app.models_refresh orelse return false;
        if (!refresh.finished()) return false;
        app.models_refresh = null;
        const key = refresh.key;
        const body = refresh.take();
        refresh.release();
        const fresh_body = body orelse return false;
        defer std.heap.c_allocator.free(fresh_body);
        const log = @import("metacodes-internal").util.log;

        const auth = app.routeAuthHeader() orelse return false;
        defer app.freeRouteAuthHeader(auth);
        if (!key.eql(models_cache_mod.Key.of(app.api_client.base_url, .{ .name = auth.name, .value = auth.value }))) {
            log.debug("catalog", "background /v1/models answer is for another route; dropped", .{});
            return false;
        }
        var fresh = @import("metacodes-internal").api.catalog.Catalog.init(app.allocator);
        fresh.loadFromModelsListJson(fresh_body) catch |err| {
            fresh.deinit();
            log.debug("catalog", "background /v1/models answer unusable: {s}", .{@errorName(err)});
            return false;
        };
        app.api_client.catalog.deinit();
        app.api_client.catalog = fresh;
        app.adoptMetaskKeyModels(app.api_client.base_url, fresh_body);
        app.refreshChildCatalogSnapshots() catch |err| {
            log.warn("catalog", "child catalog snapshot refresh failed: {s}", .{@errorName(err)});
        };
        log.debug("catalog", "adopted the background /v1/models answer ({d} models)", .{app.api_client.catalog.entries.items.len});
        return true;
    }

    /// GET the route's `/v1/models` into the client catalog. Failure is silent:
    /// the local tables still answer.
    fn probeModelCatalog(app: *App) void {
        const body = app.api_client.fetchModelsListWithin(client_mod.STARTUP_PROBE_TIMEOUT_MS) catch |err| {
            @import("metacodes-internal").util.log.debug("catalog", "probeModels: {s} (falling back to local table)", .{@errorName(err)});
            return;
        };
        defer app.api_client.allocator.free(body);
        app.api_client.catalog.loadFromModelsListJson(body) catch |err| {
            @import("metacodes-internal").util.log.debug("catalog", "parse /v1/models failed: {s}", .{@errorName(err)});
        };
        app.adoptMetaskKeyModels(app.api_client.base_url, body);
    }

    /// Make a `/v1/models` answer from the Metask API-key route's gateway the
    /// provider host's Metask inventory.
    ///
    /// The one seam for every such answer — the startup probe (fetched,
    /// cached, or refreshed in the background) and a `/models` key switch
    /// today — so the picker cannot keep listing an inventory the
    /// client catalog has already replaced. `probed_messages_url` is the
    /// Messages endpoint the document was fetched for: an answer from any
    /// other endpoint (the session has switched provider) is not Metask's and
    /// is ignored. The document is copied.
    pub fn adoptMetaskKeyModels(app: *App, probed_messages_url: []const u8, document: []const u8) void {
        const route = if (app.metask_key_route) |*value| value else return;
        const origin = MetaskKeyRoute.gatewayOriginOf(probed_messages_url) orelse return;
        if (!std.mem.eql(u8, origin, route.gateway_origin)) return;
        const owned = app.allocator.dupe(u8, document) catch {
            @import("metacodes-internal").util.log.warn("catalog", "Metask gateway models not kept: out of memory", .{});
            return;
        };
        if (route.models_json) |previous| app.allocator.free(previous);
        route.models_json = owned;
        const key_secret = app.selected_api_key_owned orelse route.startup_key;
        if (key_secret.len > 0) {
            metask_listing_mod.rememberInMemory(
                app.stateRoot(),
                .{ .key = .{ .messages_url = probed_messages_url, .api_key = key_secret } },
                document,
            );
        }
        // A host built before this answer holds the previous inventory, and
        // a picker kept open (#220) would otherwise go on listing it.
        if (app.provider_host) |host| {
            app.applyMetaskKeyCatalog(host);
            app.seedStartupSelection(host);
        }
    }

    /// Replace the host's compiled Metask inventory with the API-key route's
    /// gateway document, when there is one. A document the host refuses
    /// leaves the previous inventory in place.
    fn applyMetaskKeyCatalog(app: *App, host: *provider_host_mod.Host) void {
        const route = app.metask_key_route orelse return;
        const document = route.models_json orelse return;
        host.ingestMetask(route.gateway_origin, document, .messages_and_chat) catch |err| {
            @import("metacodes-internal").util.log.warn("catalog", "Metask gateway models not offered ({s}); the picker keeps the previous list", .{@errorName(err)});
        };
    }

    /// The key a commit onto `provider_id` authenticates with on the Metask
    /// API-key route: the one picked in `/models`, else the one the session
    /// started with, scoped to Metask. Null for every other provider and route.
    fn metaskKeyFor(app: *const App, provider_id: provider_ids_mod.Slug) ?provider_binding_mod.ScopedSecret {
        const route = app.metask_key_route orelse return null;
        if (!provider_id.eqlText("metask")) return null;
        const secret = app.selected_api_key_owned orelse route.startup_key;
        // A session that started without a key has none to offer: resolution
        // goes on to the environment, `.env` and the stores (an empty
        // `--api-key` would stop it at MissingCredentials).
        if (secret.len == 0) return null;
        return .{ .provider_id = provider_id, .secret = secret };
    }

    // ── issue #16: the cross-UI provider control plane ──────────────────────

    /// The session's provider kernel, created on first use.
    ///
    /// Every UI reads offers and commits selections through this one object.
    /// A client that built its own registry would be a second place identity is
    /// decided, and the two would disagree the moment either refreshed.
    fn namedByStartAlias(allocator: std.mem.Allocator, named: ?[]const u8) bool {
        const name = named orelse return false;
        const host = provider_host_mod.Host.create(allocator) catch return false;
        defer host.destroy();
        const profile = host.registry.find(name) orelse return false;
        return profile.startChoiceFor(name) != profile.start_choice;
    }

    pub fn providerHost(app: *App) !*provider_host_mod.Host {
        if (app.provider_host) |host| return host;
        const host = try provider_host_mod.Host.create(app.allocator);
        errdefer host.destroy();
        // `METACODES_OPENROUTER_URL` (development, tests) moves every
        // OpenRouter address, its requests included.
        @import("metacodes-internal").api.openrouter_login.applyOriginOverride(host);
        // Seed the durable revision and any previously committed global
        // selection, so `selection.commit` compares against the number the
        // store actually holds rather than an invented one.
        var store = provider_config_store.Store.initHome(app.allocator, app.stateRoot()) catch {
            app.provider_host = host;
            return host;
        };
        defer store.deinit();
        host.adoptDurableState(&store);
        if (host.startup_warning) |why| {
            // Reported once, when the host is built. A broken section otherwise
            // surfaces much later as "unknown provider" with nothing to connect
            // it to the configuration that caused it.
            @import("metacodes-internal").util.log.warn(
                "provider",
                "part of <state root>/config.json did not apply ({s}); run `metacodes --check-providers`",
                .{why},
            );
        }
        var shadowed_buf: [256]u8 = undefined;
        if (host.shadowedNotice(&shadowed_buf)) |notice| @import("metacodes-internal").util.log.warn("provider", "{s}", .{notice});
        app.applyMetaskKeyCatalog(host);
        app.adoptOpenRouterListing(host);
        app.seedStartupSelection(host);
        app.provider_host = host;
        return host;
    }

    /// The built-in OpenRouter's models: the kept listing, whatever its age;
    /// in the REPL, with none kept or a day-old one and a key set, a fetch in
    /// the background, taken at an idle point (`takeOpenRouterRefresh`).
    fn adoptOpenRouterListing(app: *App, host: *provider_host_mod.Host) void {
        const kept = openrouter_catalog_mod.adoptKept(host, app.allocator, app.stateRoot());
        if (kept == .fresh or !app.openrouter_background or app.openrouter_refresh != null) return;
        app.startOpenRouterRefreshIn(host, kept == .none) catch |err| {
            @import("metacodes-internal").util.log.debug("catalog", "OpenRouter listing refresh not started: {s}", .{@errorName(err)});
        };
    }

    pub const OPENROUTER_STALL_MS: i64 = 60 * std.time.ms_per_s;

    pub fn startOpenRouterRefresh(app: *App, shown: bool) !void {
        return app.startOpenRouterRefreshIn(try app.providerHost(), shown);
    }

    fn startOpenRouterRefreshIn(app: *App, host: *provider_host_mod.Host, shown: bool) !void {
        const key = app.providerSecretIn(host, openrouter_profile_id) orelse return error.MissingCredentials;
        defer {
            std.crypto.secureZero(u8, key);
            app.allocator.free(key);
        }
        const refresh = try openrouter_catalog_mod.Refresh.start(key, app.stateRoot(), .{ .retry_pause_ms = app.openrouter_retry_pause_ms });
        app.dropOpenRouterRefresh();
        app.openrouter_refresh = refresh;
        app.openrouter_refresh_shown = shown;
        app.openrouter_failure = null;
        app.openrouter_progress = .{ .at_ms = @import("metacodes-internal").util.time.nowMs() };
    }

    fn dropOpenRouterRefresh(app: *App) void {
        const refresh = app.openrouter_refresh orelse return;
        app.openrouter_refresh = null;
        refresh.supersede();
        refresh.release();
    }

    pub const OpenRouterChange = struct {
        listed: bool = false,
    };

    pub fn takeOpenRouterRefresh(app: *App, now_ms: i64) OpenRouterChange {
        const refresh = app.openrouter_refresh orelse return .{};
        if (!refresh.finished()) {
            app.sampleOpenRouterProgress(now_ms);
            return .{};
        }
        app.openrouter_refresh = null;
        const kept = refresh.kept();
        const failure = refresh.failureReason();
        refresh.release();
        if (!kept) {
            if (app.openrouter_refresh_shown) app.openrouter_failure = failure;
            return .{};
        }
        app.openrouter_failure = null;
        const host = app.provider_host orelse return .{};
        if (openrouter_catalog_mod.adoptKept(host, app.allocator, app.stateRoot()) == .none) return .{};
        return .{ .listed = true };
    }

    pub fn sampleOpenRouterProgress(app: *App, now_ms: i64) void {
        const refresh = app.openrouter_refresh orelse return;
        const bytes = refresh.bytesReceived();
        if (bytes != app.openrouter_progress.bytes) app.openrouter_progress = .{ .bytes = bytes, .at_ms = now_ms };
    }

    pub fn openRouterListNote(app: *const App, now_ms: i64) ?model_listing_mod.ListNote {
        const ListNote = model_listing_mod.ListNote;
        const name = if (app.provider_host) |host|
            (if (host.registry.findById(openrouter_profile_id)) |profile| profile.display_name else "OpenRouter")
        else
            "OpenRouter";
        if (app.openrouter_refresh) |refresh| {
            if (!app.openrouter_refresh_shown) return null;
            if (now_ms - app.openrouter_progress.at_ms >= OPENROUTER_STALL_MS) {
                return ListNote.init(openrouter_profile_id, name, .{ .failed = .stalled });
            }
            return ListNote.init(openrouter_profile_id, name, .{ .downloading = refresh.bytesReceived() });
        }
        const failure = app.openrouter_failure orelse return null;
        return ListNote.init(openrouter_profile_id, name, .{ .failed = switch (failure) {
            .connection => .connection,
            .interrupted => .interrupted,
            .refused => .refused,
            .busy => .busy,
            .server_error => .server_error,
            .not_a_list => .not_a_list,
            .too_large => .too_large,
            .other => .other,
        } });
    }

    /// Fetch OpenRouter's listing now with the key OpenRouter's requests
    /// would use (a sign-in, `/providers refresh`), keep it, and take it.
    /// Returns how many models it lists; null when no key is set.
    pub fn refreshOpenRouterListing(app: *App) !?usize {
        return app.downloadOpenRouterListing(null);
    }

    fn downloadOpenRouterListing(app: *App, notice: ?provider_commands.DownloadNotice) !?usize {
        const host = try app.providerHost();
        const key = app.providerSecretIn(host, openrouter_profile_id) orelse return null;
        defer {
            std.crypto.secureZero(u8, key);
            app.allocator.free(key);
        }
        if (notice) |notify| notify();
        app.dropOpenRouterRefresh();
        const count = openrouter_catalog_mod.refresh(app.allocator, app.io, app.stateRoot(), key, host) catch |err| {
            app.openrouter_failure = openrouter_catalog_mod.Failure.of(err);
            return err;
        };
        app.openrouter_failure = null;
        return count;
    }

    const openrouter_profile_id = provider_ids_mod.Slug.lit("openrouter");

    /// The key a request to `provider_id` would carry, as startup resolves
    /// it: the environment, `<state root>/.env`, then the stored key. Owned;
    /// the caller zeroes it. Null when none is set.
    fn providerSecretIn(app: *App, host: *provider_host_mod.Host, provider_id: provider_ids_mod.Slug) ?[]u8 {
        const profile = host.registry.findById(provider_id) orelse return null;
        var stored = app.loadStoredKey(provider_id, .quiet);
        defer stored.deinit();
        var process_env = provider_credential_mod.ProcessEnv.init(app.allocator);
        defer process_env.deinit();
        var reference: [provider_ids_mod.MAX_SLUG_LEN]u8 = undefined;
        const resolved = provider_credential_mod.resolve(.{
            .provider_id = profile.id,
            .accepted_kinds = profile.accepted_credential_kinds,
            .env_aliases = profile.env_aliases,
            .stored_api_key = stored.entry(),
            .env = process_env.lookup(),
            .env_fallback = app.credentialEnvFallback(),
        }, &reference) catch return null;
        return app.allocator.dupe(u8, resolved.secret) catch null;
    }

    /// Tell the kernel which route this session actually started on.
    ///
    /// `--provider`/`--offer` and the stored global selection are resolved in
    /// `main.zig` before an `App` exists, so without this the kernel believes
    /// the session has no selection: the picker marks nothing current,
    /// `/alias pin` reports "no selected offer", `/providers` shows no `*`, and
    /// — the one that actually breaks a session — the turn-boundary OAuth
    /// refresh, which keys on the effective selection, never runs.
    fn seedStartupSelection(app: *App, host: *provider_host_mod.Host) void {
        if (app.session_follows_global) return;
        // An unbound session started on no route (#484, #485): the offer a
        // flag named lacks its credential, and seeding it would have the
        // picker and `/providers` mark as current a route nothing is sent on.
        if (app.route_state == .unbound) return;
        const snapshot = host.kernel.catalogSnapshot();
        if (app.config.selected_offer_id) |rendered| {
            const offer_id = provider_ids_mod.OfferId.parse(rendered) catch return;
            if (snapshot.find(offer_id)) |found| {
                host.kernel.seedSessionSelection(provider_selection_mod.RuntimeSelection.pinned(
                    found.offer_id,
                    found.offer_revision,
                    .session,
                ));
                return;
            }
        } else if (app.metask_key_route == null) return;
        // An ingested Metask catalog replaces the compiled profile, so its
        // offer ids legitimately change when the server supplies a model
        // display/limit record. Preserve the startup route by matching the
        // running model and wire instead of silently losing the session
        // selection after ingestion. The API-key route never had a startup
        // offer id at all: the model it runs on its gateway is the offer it is
        // on — only if it is that gateway's offer (a compiled one points at the
        // default gateway, which a `--base-url` session is not talking to) —
        // and a re-ingest after a key switch moves the mark with it.
        if (std.ascii.eqlIgnoreCase(app.config.provider_profile orelse "", "metask") or app.metask_key_route != null) {
            const protocol = if (app.config.provider_kind == .openai) "openai_chat" else "anthropic_messages";
            for (snapshot.items()) |*candidate| {
                if (candidate.provider_id.eqlText("metask") and
                    std.mem.eql(u8, candidate.request_model_id, app.activeModel()) and
                    std.mem.eql(u8, candidate.protocol, protocol) and
                    (app.metask_key_route == null or std.mem.eql(u8, candidate.endpoint_ref, app.api_client.base_url)))
                {
                    host.kernel.replaceSessionSelection(provider_selection_mod.RuntimeSelection.pinned(
                        candidate.offer_id,
                        candidate.offer_revision,
                        .session,
                    ));
                    return;
                }
            }
        }
    }

    /// Materialize the configured credential pool for the current session.
    ///
    /// The document holds only references — an id, an environment variable
    /// name, a kind, a priority — so reading it never touches a secret. The
    /// secrets are read here, from the process environment (or the host's
    /// layer below it), and borrowed for the duration of request setup.
    /// Load the configuration document, or null when there is none to read.
    /// The caller owns it — see `credentialPoolFrom` for why that matters.
    pub fn loadConfigDocument(app: *App) ?provider_config_doc.Document {
        return selection_credentials.loadConfigDocument(app.allocator, app.stateRoot());
    }

    /// The host's layer below the process environment for credential
    /// variables (`Config.credential_env_fallback`), or one that never
    /// answers when the host keeps none.
    fn credentialEnvFallback(app: *const App) provider_credential_mod.EnvLookup {
        return app.config.credential_env_fallback orelse provider_credential_mod.EnvLookup.empty();
    }

    pub const credentialPoolFrom = selection_credentials.poolFromWithEnv;

    /// The profile a selection resolves to, if it is still in the catalog.
    fn resolvedProfileFor(
        host: *provider_host_mod.Host,
        selection: provider_selection_mod.RuntimeSelection,
    ) ?*const @import("metacodes-internal").provider.profile.ProviderProfile {
        const resolution = provider_selection_mod.resolve(host.kernel.catalogSnapshot(), selection) catch
            return null;
        return host.registry.findById(resolution.primary().provider_id);
    }

    /// A live access token for a provider whose profile declares an OAuth
    /// lifecycle, refreshing through the shared single-flight session.
    ///
    /// Returns null for every profile that declares none. A provider with no
    /// token endpoint has no lifecycle to run.
    pub fn oauthAccessToken(
        app: *App,
        built: *const @import("metacodes-internal").provider.profile.ProviderProfile,
        now_seconds: i64,
    ) !?[]u8 {
        if (built.id.eqlText("metask") and !app.metaskSignInListed()) return null;
        if (!selection_credentials.servesOAuth(built)) return null;

        while (true) {
            app.oauth_session_guard.borrowAbortable(null) catch unreachable;
            const same_provider = if (app.oauth_session_provider) |id| id.eql(built.id) else false;
            if (same_provider and app.oauth_session != null) break;
            app.oauth_session_guard.releaseBorrow();

            var loaded = try provider_oauth_mod.Session.initHome(app.allocator, app.stateRoot(), built.id);
            if (!(loaded.load() catch false)) {
                loaded.deinit();
                app.dropOAuthSession();
                return null;
            }
            app.installOAuthSession(loaded, built.id);
        }
        defer app.oauth_session_guard.releaseBorrow();
        const session = if (app.oauth_session) |*held| held else return null;

        const before = session.statusSnapshot().generation;
        const token = try selection_credentials.exchangeAccessToken(session, built, app.allocator, app.provider_io.io(), now_seconds, app.oauth_exchange_timeout_ms);

        // The session is the only thing that knows this credential's expiry, so
        // it is the only thing that can warn before a turn fails. A refresh
        // that happened is also a status change a UI may want to show.
        if (app.provider_host) |host| {
            const after = session.statusSnapshot();
            if (after.expires_at) |expires_at| {
                if (expires_at - now_seconds <= provider_host_mod.Host.CREDENTIAL_EXPIRY_WARNING_SECONDS) {
                    host.kernel.noteCredentialExpiring(built.id, built.id, expires_at);
                }
            }
            if (after.generation != before) {
                host.kernel.noteAuthChanged(built.id, built.id, .active);
            }
        }
        return token;
    }

    pub const LiveRoutes = struct {
        offers: []const provider_control_plane.ModelOffer,
        current: ?*const provider_control_plane.ModelOffer,
        revision: u64,
        selector: ?[]const u8,

        pub const Route = struct {
            offer_id: provider_ids_mod.OfferId,
            offer_revision: provider_ids_mod.OfferRevision,
            provider: []const u8,
            channel: []const u8,
            protocol: []const u8,
            model: []const u8,
            account: ?[]const u8,
            context_window: ?u32,
            priced: bool,
            is_current: bool,
            affinity: enum { other, provider, channel },
        };

        pub fn next(routes: *LiveRoutes) ?Route {
            const registry = @import("metacodes-internal").provider.registry;
            while (routes.offers.len != 0) {
                const offer = &routes.offers[0];
                routes.offers = routes.offers[1..];
                if (routes.selector) |name| {
                    if (!registry.matchesSelector(offer.*, name)) continue;
                }
                const same_provider = if (routes.current) |current| current.provider_id.eql(offer.provider_id) else false;
                return .{
                    .offer_id = offer.offer_id,
                    .offer_revision = offer.offer_revision,
                    .provider = offer.provider_id.slice(),
                    .channel = offer.channel_id.slice(),
                    .protocol = offer.protocol,
                    .model = offer.request_model_id,
                    .account = if (offer.credential_ref) |*ref| ref.slice() else null,
                    .context_window = offer.limits.context_window,
                    .priced = offer.quote.priced() != null,
                    .is_current = if (routes.current) |current| current.offer_id.eql(offer.offer_id) else false,
                    .affinity = if (!same_provider) .other else if (routes.current.?.channel_id.eql(offer.channel_id)) .channel else .provider,
                };
            }
            return null;
        }
    };

    pub fn liveModelRoutes(app: *App, selector: ?[]const u8) !LiveRoutes {
        const host = try app.providerHost();
        const catalog = host.kernel.catalogSnapshot();
        const current = if (host.kernel.currentOfferId()) |id| catalog.find(id) else null;
        var routes = LiveRoutes{
            .offers = catalog.items(),
            .current = current,
            .revision = catalog.revision.value(),
            .selector = selector,
        };
        if (selector) |name| {
            const id = provider_ids_mod.OfferId.parse(name) catch return routes;
            if (catalog.find(id)) |offer| {
                routes.offers = offer[0..1];
                routes.selector = null;
            }
        }
        return routes;
    }

    pub const SelectionProvider = struct {
        setup: model_listing_mod.Setup,
        new_billing_name: ?[]const u8,
    };

    pub fn selectionProvider(app: *App, id: provider_ids_mod.OfferId) ?SelectionProvider {
        const host = app.providerHost() catch return null;
        const catalog = host.kernel.catalogSnapshot();
        const offer = catalog.find(id) orelse return null;
        const current = if (host.kernel.currentOfferId()) |active| catalog.find(active) else null;
        const changed = if (current) |before| !before.provider_id.eql(offer.provider_id) else true;
        const profile = host.registry.findById(offer.provider_id);
        return .{
            .setup = providerSetup(host, offer.provider_id),
            .new_billing_name = if (changed and profile != null) profile.?.display_name else null,
        };
    }

    pub const ModelListing = model_listing_mod.ModelListing;
    pub const ModelCommit = model_listing_mod.Commit;
    pub const ModelResult = model_listing_mod.CommitResult;

    pub const SelectorOutcome = union(enum) {
        not_in_catalog,
        ambiguous: usize,
        result: ModelResult,
    };

    pub fn useModelSelector(app: *App, selector: []const u8, candidates: [][provider_ids_mod.OFFER_ID_TEXT_LEN]u8) !SelectorOutcome {
        var routes = try app.liveModelRoutes(selector);
        var best: ?LiveRoutes.Route = null;
        var tied = false;
        var tied_metask_messages: ?LiveRoutes.Route = null;
        var tied_metask_same_channel = true;
        var tied_metask_messages_count: usize = 0;
        var total: usize = 0;
        while (routes.next()) |route| {
            if (total < candidates.len) candidates[total] = route.offer_id.render();
            total += 1;
            if (best) |previous| {
                if (route.affinity == previous.affinity) {
                    tied = true;
                    const same_metask_channel = std.mem.eql(u8, previous.provider, "metask") and
                        std.mem.eql(u8, route.provider, "metask") and
                        std.mem.eql(u8, previous.channel, route.channel);
                    if (!same_metask_channel) {
                        tied_metask_same_channel = false;
                    } else if (std.mem.eql(u8, route.protocol, "anthropic_messages")) {
                        tied_metask_messages = route;
                        tied_metask_messages_count += 1;
                    }
                    continue;
                }
                if (previous.affinity == .channel or route.affinity == .other) continue;
            }
            best = route;
            tied = false;
            tied_metask_same_channel = std.mem.eql(u8, route.provider, "metask");
            if (tied_metask_same_channel and std.mem.eql(u8, route.protocol, "anthropic_messages")) {
                tied_metask_messages = route;
                tied_metask_messages_count = 1;
            } else {
                tied_metask_messages = null;
                tied_metask_messages_count = 0;
            }
        }
        const chosen = if (tied and tied_metask_same_channel and tied_metask_messages_count == 1)
            tied_metask_messages.?
        else if (tied)
            return .{ .ambiguous = total }
        else
            best orelse return .not_in_catalog;
        return .{ .result = try app.commitModelSelection(.{
            .offer_id = chosen.offer_id,
            .offer_revision = chosen.offer_revision,
            .scope = .session,
        }) };
    }

    pub fn listModelOffers(app: *App) !ModelListing {
        const host = try app.providerHost();
        var listing: ModelListing = .{};
        errdefer listing.deinit(app.allocator);
        listing.listed = host.kernel.modelList(.{}, .{}, app.allocator, &listing.page) catch null;
        listing.current = host.kernel.currentOfferId();
        if (listing.listed != null) try app.judgeReadiness(host, &listing);
        return listing;
    }

    /// Which offers of `listing` a commit could bind now (#488): for each, the
    /// binding `bindCommittedSelection` runs, from the same credential
    /// material (`credentialSources`), without a request. The one difference
    /// is the OAuth token a commit refreshes first: here a stored login
    /// stands for it (`oauthLoginStored`). The picker does not list a
    /// provider none of whose offers is ready. Reads files (the pool's
    /// config.json, stored keys and logins), once per provider.
    fn judgeReadiness(app: *App, host: *provider_host_mod.Host, listing: *ModelListing) !void {
        const offers = listing.page.items;
        try listing.ready.resize(app.allocator, offers.len);
        @memset(listing.ready.items, false);
        const snapshot = host.kernel.catalogSnapshot();
        const now = @import("metacodes-internal").util.time.nowUnix();
        var pool: CredentialPool = .{};
        app.loadCredentialPool(&pool, null);
        defer pool.deinit();
        var process_env = provider_credential_mod.ProcessEnv.init(app.allocator);
        defer process_env.deinit();
        for (offers, 0..) |summary, first| {
            const provider_id = summary.provider_id;
            // Each provider once, from its first offer.
            const seen = for (offers[0..first]) |earlier| {
                if (earlier.provider_id.eql(provider_id)) break true;
            } else false;
            if (seen) continue;
            pool.scopeTo(provider_id, app.credentialEnvFallback());
            const profile = host.registry.findById(provider_id);
            var stored = app.loadStoredKey(provider_id, .quiet);
            defer stored.deinit();
            const oauth: ?provider_credential_mod.StoredEntry = if (profile) |built|
                (if (app.oauthLoginStored(built)) .{ .kind = oauthKindOf(built), .secret = "stored login" } else null)
            else
                null;
            const sources = app.credentialSources(provider_id, &pool, &stored, oauth, process_env.lookup(), now);
            const key_region = storedKeyRegion(profile, &stored);
            var any_ready = false;
            var origin: model_listing_mod.ProviderNote.Origin = .unknown;
            for (offers[first..], first..) |candidate, index| {
                if (!candidate.provider_id.eql(provider_id)) continue;
                const offer = snapshot.find(candidate.offer_id) orelse continue;
                var reference_buffer: [provider_ids_mod.MAX_SLUG_LEN]u8 = undefined;
                // Only a missing credential takes a route off the list. Any
                // other refusal (two names of its key that disagree, a kind
                // the provider does not take, a wire it cannot drive) is not
                // cured by setting its key, so the route stays listed and a
                // commit reports why, as before.
                if (provider_binding_mod.bindOffer(&host.registry, offer, sources, &reference_buffer, false)) |binding| {
                    if (key_region) |region| if (stored.entry()) |entry| if (binding.secret.ptr == entry.secret.ptr) {
                        if (candidate.region) |route_region| if (!std.mem.eql(u8, route_region, region)) continue;
                    };
                    // The first route that binds says where the provider's
                    // credential comes from, for its heading in the picker.
                    if (!any_ready) origin = noteOrigin(host, binding, oauth, stored.entry());
                } else |err| switch (err) {
                    error.MissingCredentials => continue,
                    else => {},
                }
                listing.ready.items[index] = true;
                any_ready = true;
            }
            if (any_ready) {
                const name = if (profile) |built| built.display_name else provider_id.slice();
                try listing.notes.append(app.allocator, model_listing_mod.ProviderNote.init(provider_id, name, origin));
            }
        }
    }

    fn storedKeyRegion(profile: ?*const provider_profile_mod.ProviderProfile, stored: *const StoredKey) ?[]const u8 {
        const built = profile orelse return null;
        const file = if (stored.file) |*found| found else return null;
        const page = built.keyPage(file.page orelse return null) orelse return null;
        return page.region;
    }

    /// Where `provider` gets its credential, for the setup the picker shows
    /// when a commit finds none (#483, #488): the variable its key is read
    /// from (the canonical alias, else the first), and, for Metask, `/login`.
    pub fn providerSetup(host: *provider_host_mod.Host, provider_id: provider_ids_mod.Slug) model_listing_mod.Setup {
        const profile = host.registry.findById(provider_id) orelse return .{ .provider = provider_id };
        const variable: ?[]const u8 = for (profile.env_aliases) |alias| {
            if (alias.canonical) break alias.name;
        } else if (profile.env_aliases.len > 0) profile.env_aliases[0].name else null;
        return .{
            .provider = profile.id,
            .variable = variable,
            // Metask, a provider whose site creates the key (OpenRouter), and
            // one that signs in with a client of its own (ChatGPT): `/login`
            // is the way in, a variable the other.
            .sign_in = profile.id.eqlText("metask") or profile.key_grant != null or
                (profile.declaresInteractiveOAuth() and profile.oauth_client_id != null),
        };
    }

    const oauthKindOf = selection_credentials.oauthKindOf;

    /// Whether a commit onto `built` would get an OAuth token from a stored
    /// login, judged without a request: `oauthAccessToken`'s conditions,
    /// with the login on disk standing for the token a refresh would give.
    fn oauthLoginStored(app: *App, built: *const @import("metacodes-internal").provider.profile.ProviderProfile) bool {
        if (built.id.eqlText("metask") and !app.metaskSignInListed()) return false;
        if (!selection_credentials.servesOAuth(built)) return false;
        var session = provider_oauth_mod.Session.initHome(app.allocator, app.stateRoot(), built.id) catch return false;
        defer session.deinit();
        return session.load() catch false;
    }

    const CredentialPool = selection_credentials.CredentialPool;
    const StoredKey = selection_credentials.StoredKey;

    fn loadStoredKey(app: *App, provider_id: ?provider_ids_mod.Slug, report: StoredKey.Report) StoredKey {
        return StoredKey.load(app.allocator, app.stateRoot(), provider_id, app.metask_key_route == null and !app.config.metask_oauth_selected, report);
    }

    fn loadCredentialPool(app: *App, pool: *CredentialPool, provider_id: ?provider_ids_mod.Slug) void {
        pool.load(app.allocator, app.stateRoot(), provider_id, app.credentialEnvFallback());
    }

    /// What a binding onto `provider` reads, other than the OAuth token the
    /// caller passes: shared by a commit and by the picker's readiness, so
    /// the list cannot offer what a commit would refuse (#488).
    fn credentialSources(
        app: *const App,
        provider_id: ?provider_ids_mod.Slug,
        pool: *const CredentialPool,
        stored: *const StoredKey,
        oauth: ?provider_credential_mod.StoredEntry,
        process_env: provider_credential_mod.EnvLookup,
        now: i64,
    ) provider_binding_mod.CredentialSources {
        return selection_credentials.sources(pool, stored, oauth, .{
            // On the Metask API-key route the session's own key — stored
            // by `metacodes login`, picked in `/models`, or `--api-key` —
            // authenticates a Metask offer, ahead of the environment, as
            // it does every turn on the historical path. Without it a
            // stored key is invisible here and the commit asks for a
            // sign-in the session does not need. Any other pick sees only
            // `--api-key`, and only for the provider the session started
            // on (`cliApiKey`).
            .cli_api_key = (if (provider_id) |id| app.metaskKeyFor(id) else null) orelse cliApiKey(app.config),
            .env = process_env,
            .env_fallback = app.credentialEnvFallback(),
            .now_seconds = now,
        });
    }

    /// Apply a picker commit: validate through the kernel, bind the winning
    /// offer to real transport parameters, and only then move the session onto
    /// it. A rejection at any step leaves the previous runtime untouched, which
    /// is why nothing is mutated until the binding exists.
    pub fn commitModelSelection(
        app: *App,
        commit: ModelCommit,
    ) !ModelResult {
        const host = try app.providerHost();
        var candidate = provider_selection_mod.RuntimeSelection.pinned(
            commit.offer_id,
            commit.offer_revision,
            commit.scope,
        );
        candidate.controls = commit.controls;

        const previous_offer = host.kernel.currentOfferId();
        const outcome = host.kernel.selectionCommit(.{
            .expected_config_revision = null,
            .expected_catalog_revision = null,
        }, candidate, commit.scope);
        const accepted = switch (outcome) {
            .conflict => return .conflict,
            .rejected => |refusal| return .{ .rejected = switch (refusal) {
                .ok => unreachable,
                .control_rejected => .controls,
                .unavailable => |why| switch (why) {
                    error.PinnedOfferUnavailable => .route_gone,
                    error.NoMatchingOffer => .no_match,
                    error.AllCandidatesRejected => .policy,
                },
            } },
            .committed => |applied| applied,
        };
        try app.bindOrRevert(host, accepted);
        const changed = if (previous_offer) |prev| !prev.eql(commit.offer_id) else true;
        app.applyCommittedReasoning(accepted.selection, changed);
        return .{ .committed = .{
            .scope = accepted.scope,
            .save_failure = app.saveModelSelection(host, accepted),
        } };
    }

    fn saveModelSelection(app: *App, host: *provider_host_mod.Host, accepted: provider_control_plane.CommitOutcome.Committed) ?ModelResult.SaveFailure {
        switch (accepted.scope) {
            .once => {},
            .session => {
                app.session_follows_global = false;
                app.persistSessionSelection(accepted.selection) catch |err| return .{ .target = .session, .reason = err };
            },
            .global => {
                app.persistGlobalSelection(host, accepted.selection) catch |err| {
                    host.kernel.replaceSessionSelection(accepted.selection);
                    if (accepted.previous) |previous| host.kernel.seedGlobalSelection(previous) else host.kernel.forgetGlobalSelection();
                    app.session_follows_global = false;
                    return .{ .target = .default, .reason = err };
                };
                host.kernel.forgetSessionSelection();
                app.session_follows_global = true;
                app.forgetPersistedSessionSelection() catch |err| return .{ .target = .resume_override, .reason = err };
            },
        }
        return null;
    }

    /// Move the session onto a selection the kernel just committed, or undo
    /// the commit. When the binding fails the session stays on its route, so
    /// the kernel's selection goes back to it, and so does the process's
    /// OAuth session, which `oauthAccessToken` may already have moved to the
    /// committed provider. Left on the commit, the next turn's token refresh
    /// (`refreshRouteCredential`), which reads both, would install that
    /// provider's token in the clients still pointed at the previous route.
    fn bindOrRevert(
        app: *App,
        host: *provider_host_mod.Host,
        accepted: provider_control_plane.CommitOutcome.Committed,
    ) !void {
        const oauth_provider = app.oauth_session_provider;
        app.bindCommittedSelection(host, accepted.selection) catch |err| {
            host.kernel.revertCommit(accepted);
            app.restoreOAuthSession(oauth_provider);
            return err;
        };
    }

    /// Make `owner`'s stored login the process's OAuth session again, or
    /// none when null, if another provider's has taken its place.
    fn restoreOAuthSession(app: *App, owner: ?provider_ids_mod.Slug) void {
        if (app.oauth_session_provider) |current| {
            if (owner) |wanted| if (current.eql(wanted)) return;
        } else if (owner == null) return;
        app.dropOAuthSession();
        const id = owner orelse return;
        var session = provider_oauth_mod.Session.initHome(app.allocator, app.stateRoot(), id) catch return;
        if (!(session.load() catch false)) {
            session.deinit();
            return;
        }
        if (id.eqlText("metask") and app.onMetaskRoute() and !metaskGatewayServes(&session, app.config.base_url orelse "")) {
            session.deinit();
            return;
        }
        app.installOAuthSession(session, id);
    }

    fn applyCommittedReasoning(app: *App, selection: provider_selection_mod.RuntimeSelection, offer_changed: bool) void {
        const value = selection.controls.get("reasoning_effort") orelse {
            if (offer_changed) app.clearReasoningEffort();
            return;
        };
        if (value != .text) return;
        const effort = types.ReasoningEffort.parse(value.text.slice()) orelse return;
        app.setReasoningEffort(effort) catch |err| {
            @import("metacodes-internal").util.log.warn("provider", "reasoning effort {s} not applied: {s}", .{ effort.name(), @errorName(err) });
        };
    }

    /// `<session_dir>/runtime-selection.json`. Null when this session has no
    /// transcript directory, which is the case for one-shot and headless runs
    /// where there is nothing to resume into.
    fn sessionSelectionStore(app: *App) !?provider_config_store.Store {
        const dir = app.session_selection_dir orelse app.sessionDir() orelse return null;
        return try provider_config_store.Store.initSessionFile(app.allocator, dir);
    }

    pub fn setSessionSelectionDir(app: *App, dir: []const u8) error{OutOfMemory}!void {
        const owned = try app.allocator.dupe(u8, dir);
        if (app.session_selection_dir) |previous| app.allocator.free(previous);
        app.session_selection_dir = owned;
    }

    fn persistSessionSelection(
        app: *App,
        selection: provider_selection_mod.RuntimeSelection,
    ) !void {
        var store = try app.sessionSelectionStore() orelse return;
        defer store.deinit();
        _ = try provider_config_store.setSessionSelection(&store, selection, null, null);
    }

    fn forgetPersistedSessionSelection(app: *App) !void {
        var store = try app.sessionSelectionStore() orelse return;
        defer store.deinit();
        var document = try store.load();
        defer document.deinit();
        if (document.session_selection == null) return;
        _ = try provider_config_store.setSessionSelection(&store, null, null, null);
    }

    /// Restore this session's own selection, if it committed one before.
    ///
    /// Ordering against the global selection is deliberate: session scope is
    /// narrower, so it wins. A resumed session continues on the route it was
    /// using, not on whatever became global in the meantime.
    pub fn restoreSessionSelection(app: *App) !bool {
        var store = try app.sessionSelectionStore() orelse return false;
        defer store.deinit();
        var document = store.load() catch return false;
        defer document.deinit();
        const selection = document.session_selection orelse return false;

        const host = try app.providerHost();
        const outcome = host.kernel.selectionCommit(.{}, selection, .session);
        switch (outcome) {
            .committed => |accepted| {
                try app.bindOrRevert(host, accepted);
                return true;
            },
            .rejected, .conflict => return app.restoreRetiredSessionSelection(host, selection),
        }
    }

    fn selectMetaskPinnedSelection(
        host: *provider_host_mod.Host,
        model_id: []const u8,
        preferred_protocol: []const u8,
    ) ?provider_selection_mod.RuntimeSelection {
        const catalog = host.kernel.catalogSnapshot();
        var fallback: ?provider_selection_mod.RuntimeSelection = null;
        for (catalog.items()) |*offer| {
            if (!offer.provider_id.eqlText("metask") or !std.mem.eql(u8, offer.request_model_id, model_id)) continue;
            const pinned = provider_selection_mod.RuntimeSelection.pinned(offer.offer_id, offer.offer_revision, .session);
            if (std.mem.eql(u8, offer.protocol, preferred_protocol)) return pinned;
            if (fallback == null) fallback = pinned;
        }
        return fallback;
    }

    fn applyRetiredBuiltInGlobalSelection(
        app: *App,
        host: *provider_host_mod.Host,
        cli_reasoning_effort_explicit: bool,
    ) void {
        if (!app.config.metask_oauth_selected or !app.metask_live_listing_complete or app.metask_custom_base_url) return;
        const profile = host.metaskProfile() orelse return;
        var scratch_state = std.heap.ArenaAllocator.init(app.allocator);
        defer scratch_state.deinit();
        const scratch = scratch_state.allocator();
        const old_model = app.config.model;
        switch (routing_mod.evaluateMetaskModelOnProfile(scratch, profile, old_model, app.config.reasoning_effort)) {
            .listed => {
                app.retired_built_in_global_checked = true;
            },
            .replaced => |rep| {
                const wanted_protocol = if (app.config.provider_kind == .openai) "openai_chat" else "anthropic_messages";
                var next = selectMetaskPinnedSelection(host, rep.model, wanted_protocol) orelse return;
                if (!cli_reasoning_effort_explicit) {
                    if (rep.effort) |eff| {
                        if (@import("metacodes-internal").provider.controls.Value.fromText(eff.name())) |val| {
                            next.controls.set("reasoning_effort", val) catch {};
                        } else |_| {}
                    }
                }
                switch (host.kernel.selectionCommit(.{}, next, .session)) {
                    .committed => |accepted| {
                        app.bindOrRevert(host, accepted) catch return;
                        app.applyCommittedReasoning(accepted.selection, !cli_reasoning_effort_explicit);
                        std.debug.print("warning: model {s} is retired; switched to {s} for this run. Use /model, --model <id>, or --provider <id> --model <id> to choose another.\n", .{ old_model, rep.model });
                        app.startup_warned_model = old_model;
                        app.retired_built_in_global_checked = true;
                        app.retired_built_in_global_switched = true;
                    },
                    .rejected, .conflict => {},
                }
            },
            .retired_no_replacement => {
                std.debug.print("warning: model {s} is retired; no same-family replacement is available. Use /model, --model <id>, or --provider <id> --model <id> to choose another.\n", .{old_model});
                app.startup_warned_model = old_model;
                app.retired_built_in_global_checked = true;
            },
        }
    }

    fn restoreRetiredSessionSelection(
        app: *App,
        host: *provider_host_mod.Host,
        selection: provider_selection_mod.RuntimeSelection,
    ) !bool {
        if (app.model_named or !app.config.metask_oauth_selected or !app.metask_live_listing_complete or app.metask_custom_base_url) {
            return error.SessionSelectionUnavailable;
        }
        const gateway = app.metask_live_gateway orelse return error.SessionSelectionUnavailable;
        if (!routing_mod.sessionGatewayMatches(if (app.oauth_session) |*s| s else null, gateway)) {
            return error.SessionSelectionUnavailable;
        }
        var scratch_state = std.heap.ArenaAllocator.init(app.allocator);
        defer scratch_state.deinit();
        const scratch = scratch_state.allocator();
        const decoded = routing_mod.decodeStoredMetaskSelection(scratch, gateway, app.metask_live_previous_kept, selection) orelse
            return error.SessionSelectionUnavailable;
        const profile = host.metaskProfile() orelse return error.SessionSelectionUnavailable;
        const already_warned = if (app.startup_warned_model) |w| std.mem.eql(u8, w, decoded.model) else false;
        switch (routing_mod.evaluateMetaskModelOnProfile(scratch, profile, decoded.model, decoded.effort)) {
            .replaced => |rep| {
                var next = selectMetaskPinnedSelection(host, rep.model, decoded.protocol) orelse return error.SessionSelectionUnavailable;
                if (rep.effort) |eff| {
                    if (@import("metacodes-internal").provider.controls.Value.fromText(eff.name())) |val| {
                        next.controls.set("reasoning_effort", val) catch {};
                    } else |_| {}
                }
                switch (host.kernel.selectionCommit(.{}, next, .session)) {
                    .committed => |accepted| {
                        try app.bindOrRevert(host, accepted);
                        app.applyCommittedReasoning(accepted.selection, true);
                        if (!already_warned) {
                            std.debug.print("warning: session model {s} is retired; switched to {s} for this resumed session.\n", .{ decoded.model, rep.model });
                        }
                        return true;
                    },
                    .rejected, .conflict => return error.SessionSelectionUnavailable,
                }
            },
            .retired_no_replacement => {
                if (!already_warned) {
                    std.debug.print("warning: session model {s} is retired; keeping the current default model.\n", .{decoded.model});
                }
                return error.SessionSelectionUnavailable;
            },
            .listed => return error.SessionSelectionUnavailable,
        }
    }

    fn persistGlobalSelection(
        app: *App,
        host: *provider_host_mod.Host,
        selection: provider_selection_mod.RuntimeSelection,
    ) !void {
        var store = try provider_config_store.Store.initHome(app.allocator, app.stateRoot());
        defer store.deinit();
        const result = try provider_config_store.setGlobalSelection(
            &store,
            selection,
            null,
            null,
        );
        // The store is the sole authority for this number; feeding it back is
        // what keeps `expected_config_revision` meaningful on the next commit.
        host.kernel.adoptConfigRevision(result.config_revision);
    }

    /// `--api-key`, labelled with the provider it was given for.
    ///
    /// The flag names no provider, so its owner is the provider the session
    /// started on: Metask on the historical path (no provider named), otherwise
    /// the route `main` resolved — `--provider`, `--offer`, or a stored global
    /// selection — which is also the scope startup resolved the flag in. Same
    /// rule as `main.selectedProfileIsMetask`, including its failure mode: a
    /// named provider without a resolved id owns nothing, so the key reaches no
    /// provider instead of falling back to Metask.
    fn cliApiKey(config: types.Config) ?provider_binding_mod.ScopedSecret {
        const secret = config.api_key orelse return null;
        return .{ .provider_id = startProvider(config) orelse return null, .secret = secret };
    }

    fn startProvider(config: types.Config) ?provider_ids_mod.Slug {
        if (config.provider_profile == null) return provider_ids_mod.Slug.lit("metask");
        return provider_ids_mod.Slug.parse(config.resolved_provider_id orelse return null) catch null;
    }

    /// Move the live session onto a committed selection.
    ///
    /// Ordering is the correctness argument. Everything that can fail happens
    /// before anything is mutated, the model mirrors move through the existing
    /// `switchModel` seam, and only infallible transport assignment follows —
    /// so there is no state in which the model is new and the endpoint is old.
    fn bindCommittedSelection(
        app: *App,
        host: *provider_host_mod.Host,
        selection: provider_selection_mod.RuntimeSelection,
    ) !void {
        var reference_buffer: [provider_ids_mod.MAX_SLUG_LEN]u8 = undefined;
        const now = @import("metacodes-internal").util.time.nowUnix();

        // An OAuth provider's live access token is obtained (and refreshed, and
        // persisted) before resolution, so the resolver sees ordinary stored
        // material and the OAuth lifecycle stays in one place.
        var oauth_token: ?[]u8 = null;
        var oauth_kind: provider_credential_mod.CredentialKind = .openai_oauth;
        defer if (oauth_token) |value| {
            std.crypto.secureZero(u8, value);
            app.allocator.free(value);
        };
        var committed_provider: ?provider_ids_mod.Slug = null;
        const committed_profile = resolvedProfileFor(host, selection);
        if (committed_profile) |built| {
            committed_provider = built.id;
            oauth_kind = oauthKindOf(built);
            oauth_token = app.oauthAccessToken(built, now) catch |err| blk: {
                // A dead login is worth saying out loud: resolution will fall
                // through to an environment key, and "it silently used a
                // different credential" is the confusing outcome.
                @import("metacodes-internal").util.log.warn(
                    "provider",
                    "OAuth token for '{s}' unavailable ({s}); falling back to other credentials",
                    .{ built.id.slice(), @errorName(err) },
                );
                break :blk null;
            };
        }

        // The credential pool, and the key the user stored for this provider
        // (`login --provider`, in that provider's own file: it can only ever
        // answer for that provider). The picker judges readiness from the
        // same material (`judgeReadiness`).
        var pool: CredentialPool = .{};
        app.loadCredentialPool(&pool, committed_provider);
        defer pool.deinit();
        var stored_key = app.loadStoredKey(committed_provider, .warn);
        defer stored_key.deinit();
        var process_env = provider_credential_mod.ProcessEnv.init(app.allocator);
        defer process_env.deinit();

        const binding = try provider_binding_mod.bind(
            &host.registry,
            host.kernel.catalogSnapshot(),
            selection,
            app.credentialSources(committed_provider, &pool, &stored_key, if (oauth_token) |value| .{
                .kind = oauth_kind,
                .secret = value,
            } else null, process_env.lookup(), now),
            &reference_buffer,
        );

        if (oauth_token) |token| if (app.metask_listed_beside and binding.provider_id.eqlText("metask") and
            std.mem.eql(u8, binding.secret, token) and !app.metaskSignInServes(binding.endpoint_url))
            return error.GatewayChanged;

        // Read while the material the binding borrows is still live.
        const origin = bindingOrigin(host, binding, oauth_token, if (stored_key.entry()) |entry| entry.secret else null);
        const endpoint = try app.allocator.dupe(u8, binding.endpoint_url);
        errdefer app.allocator.free(endpoint);
        const owned_web_search: ?route_strings_mod.RouteStrings.OwnedWebSearch = if (binding.web_search_url) |url| blk: {
            const url_owned = try app.allocator.dupe(u8, url);
            errdefer app.allocator.free(url_owned);
            break :blk .{ .url = url_owned, .model = try app.allocator.dupe(u8, binding.request_model_id) };
        } else null;
        errdefer if (owned_web_search) |value| {
            app.allocator.free(value.url);
            app.allocator.free(value.model);
        };
        const web_search: ?types.WebSearchRoute = if (owned_web_search) |value| .{ .url = value.url, .model = value.model } else null;
        const secret = try app.allocator.dupe(u8, binding.secret);
        errdefer {
            std.crypto.secureZero(u8, secret);
            app.allocator.free(secret);
        }

        // Background subagents build their own provider from the registry's
        // copy of the route. `setRoute` moves key, endpoint, transport, and
        // auth scheme together — a registry holding this provider's key while
        // still pointing at the previous provider's endpoint would send the
        // credential to the wrong vendor. It allocates before it swaps, so a
        // failure here leaves the previous route intact.
        const previous_key = app.api_key;
        const previous_url = app.config.base_url;
        const previous_web_search = app.config.web_search;
        const previous_kind = app.config.provider_kind;
        const previous_protocol = app.config.openai_protocol;
        const previous_scheme = app.config.auth_scheme;
        const previous_dialect = app.config.dialect;
        var jobs_rerouted = false;
        // Function-scoped so it also covers a failure in `switchModel` below;
        // a block-scoped errdefer would have already gone out of scope by then,
        // leaving the registry on the new route while the session is on the old.
        errdefer if (jobs_rerouted) {
            if (app.agent_jobs) |*jobs| jobs.setRoute(.{
                .credential = .{ .fixed = previous_key },
                .base_url = previous_url,
                .web_search = previous_web_search,
                .model = app.activeModel(),
                .provider_kind = previous_kind,
                .openai_protocol = previous_protocol,
                .auth_scheme = previous_scheme,
                .dialect = previous_dialect,
            }) catch {};
        };
        if (app.agent_jobs) |*jobs| {
            try jobs.setRoute(.{
                .credential = .{ .fixed = secret },
                .base_url = endpoint,
                .web_search = web_search,
                .model = binding.request_model_id,
                .provider_kind = binding.transport,
                .openai_protocol = binding.openai_protocol,
                .auth_scheme = binding.auth_scheme,
                .dialect = binding.dialect,
            });
            jobs_rerouted = true;
        }

        // The target transport must exist before the model seam runs, or the
        // new client would never receive the model.
        const io = app.api_client.http_client.io;
        // A cancel from another thread (`cancelInFlightRequest`) must see a
        // complete client whenever it sees the kind that selects it.
        var created_client = false;
        {
            app.route_mutex.lock();
            defer app.route_mutex.unlock();
            switch (binding.transport) {
                .anthropic => {},
                .openai => if (app.openai_client == null) {
                    app.openai_client = openai_mod.OpenAIClient.init(
                        app.allocator,
                        io,
                        secret,
                        binding.request_model_id,
                        endpoint,
                    );
                    app.openai_client.?.observe_io.bind(&app.openai_client.?.http_client);
                    app.openai_client.?.dialect_resolver = app.api_client.dialect_resolver;
                    app.openai_client.?.overrides = buildOverridesFromConfig(app.config);
                    app.openai_client.?.max_tokens_override = app.config.max_tokens;
                    app.openai_client.?.reasoning_effort = app.config.reasoning_effort;
                    app.openai_client.?.model_context = &app.model_context;
                    app.openai_client.?.token_refresh.setRenewal(app.tokenRenewalHook());
                    created_client = true;
                },
                .gemini => if (app.gemini_client == null) {
                    app.gemini_client = gemini_mod.GeminiClient.init(
                        app.allocator,
                        io,
                        secret,
                        binding.request_model_id,
                        endpoint,
                    );
                    app.gemini_client.?.observe_io.bind(&app.gemini_client.?.http_client);
                    app.gemini_client.?.dialect_resolver = app.api_client.dialect_resolver;
                    app.gemini_client.?.overrides = buildOverridesFromConfig(app.config);
                    app.gemini_client.?.max_tokens_override = app.config.max_tokens;
                    app.gemini_client.?.model_context = &app.model_context;
                    created_client = true;
                },
                .bedrock => if (app.bedrock_client == null) {
                    app.bedrock_client = initBedrockClient(
                        app.allocator,
                        io,
                        secret,
                        binding.request_model_id,
                        endpoint,
                        app.config,
                    );
                    app.bedrock_client.?.observe_io.bind(&app.bedrock_client.?.http_client);
                    app.bedrock_client.?.dialect_resolver = app.api_client.dialect_resolver;
                    app.bedrock_client.?.model_context = &app.model_context;
                    created_client = true;
                },
            }
        }
        if (created_client) app.syncClientCatalogs();

        try app.switchModel(binding.request_model_id);

        // From here on nothing can fail, so the switch is all-or-nothing.
        //
        // The previous endpoint and secret are *retired*, not freed: a
        // background request thread can read `Client.base_url` and `api_key` at
        // any moment, those fields carry no mutex, and a torn `{new_ptr,
        // old_len}` read of a freed buffer is out of bounds. One retained
        // generation makes the worst case a wrong-but-in-bounds string.
        app.route_strings.install(endpoint, secret);
        app.route_strings.installWebSearch(owned_web_search);

        {
            // Published under the lock that built the client it selects.
            app.route_mutex.lock();
            defer app.route_mutex.unlock();
            app.config.provider_kind = binding.transport;
        }
        app.config.openai_protocol = binding.openai_protocol;
        app.config.auth_scheme = binding.auth_scheme;
        app.config.dialect = binding.dialect;
        // `config` is the snapshot subagent and swarm workers are constructed
        // from, so it has to move with the route or a spawned worker would dial
        // the previous provider's endpoint.
        app.config.base_url = endpoint;
        app.config.web_search = web_search;
        app.api_key = secret;
        app.api_client.credential = .{ .fixed = secret };
        app.api_client.base_url = endpoint;
        app.api_client.auth_scheme = binding.auth_scheme;
        app.api_client.declared_dialect = binding.dialect;
        if (app.openai_client) |*client| {
            client.credential = .{ .fixed = secret };
            client.base_url = endpoint;
            client.web_search = web_search;
            client.protocol = binding.openai_protocol;
            client.auth_scheme = binding.auth_scheme;
            client.declared_dialect = binding.dialect;
        }
        if (app.gemini_client) |*client| {
            client.credential = .{ .fixed = secret };
            client.base_url = endpoint;
            client.declared_dialect = binding.dialect;
        }
        if (app.bedrock_client) |*client| {
            client.credential = .{ .fixed = secret };
            client.base_url = endpoint;
            client.auth_scheme = binding.auth_scheme;
            client.declared_dialect = binding.dialect;
        }
        // A client whose route answers 401 `token_expired`, `invalid_api_key`
        // or `invalid_token` asks `refreshMetaskToken` for a new token and
        // sends the request again with it. Only a route the Metask sign-in authenticates may ask: on
        // any other the answer would be the Metask token, sent to that
        // route's endpoint.
        app.armMetaskRefresh(oauth_token != null and binding.provider_id.eqlText("metask") and
            binding.credential_ref.kind == .metask_oauth);
        // What the turn-boundary refresh renews from now on: this provider's
        // OAuth token when the binding chose it, nothing otherwise.
        app.live_route = .{
            .provider = binding.provider_id,
            .channel = binding.channel_id,
            .oauth = if (oauth_token) |token| std.mem.eql(u8, binding.secret, token) else false,
        };
        if (app.live_route.?.oauth) if (committed_profile) |built| {
            if (built.id.eql(binding.provider_id)) app.armProviderTokenRenewal(built);
        };
        // The `/models` key list is the Metask account's: off the Metask route
        // it is dropped, and the menu loads it again once the session is back.
        if (!app.onMetaskKeyRoute()) app.forgetApiKeyCatalog();
        // Every out-of-process UI learns the *route*, not just the model name: a
        // visible model name can come from several providers, channels,
        // protocols, and accounts, so broadcasting only the name would announce
        // a change a Web or CLI client cannot tell apart from another.
        {
            const rendered = binding.offer_id.render();
            app.emitConfig(.{ .route = .{
                .provider_id = binding.provider_id.slice(),
                .channel_id = binding.channel_id.slice(),
                .protocol = binding.protocol.id(),
                .request_model_id = binding.request_model_id,
                .offer_id = &rendered,
                .credential_ref = if (binding.credential_ref.id.len > 0)
                    binding.credential_ref.id.slice()
                else
                    null,
                .scope = @tagName(selection.scope),
            } });
        }

        // Swarm teammates are constructed from this context when they spawn, so
        // it has to move with the route: a teammate started after a switch must
        // not dial the previous provider with this provider's credential.
        app.swarm.api_key = secret;
        app.swarm.base_url = endpoint;
        app.swarm.provider_kind = binding.transport;
        app.swarm.openai_protocol = binding.openai_protocol;
        app.swarm.auth_scheme = binding.auth_scheme;
        app.swarm.dialect = binding.dialect;
        app.adoptBoundRoute(origin);
    }

    pub fn selectApiKeyForModels(app: *App, idx: usize) !void {
        // A key of the Metask account, for the Metask route: on another
        // provider's route the clients and the `/v1/models` probe below would
        // carry it to that provider.
        if (!app.onMetaskKeyRoute()) return error.NotOnMetaskKeyRoute;
        if (idx >= app.api_key_catalog.entries.items.len) return error.InvalidApiKeySelection;
        const secret = app.api_key_catalog.entries.items[idx].secret;
        const owned = try app.allocator.dupe(u8, secret);
        {
            // The App does not hold `owned` yet: on failure nothing points at it.
            errdefer {
                std.crypto.secureZero(u8, owned);
                app.allocator.free(owned);
            }
            if (app.agent_jobs) |*aj| try aj.setApiKey(owned);
        }
        // Retired, not freed: a client may still be reading the previous key.
        if (app.selected_api_key_owned) |old| app.retireApiKey(old);
        app.selected_api_key_owned = owned;
        app.api_key = owned;
        // The route's own client. The others point at the endpoints of routes
        // the session left; a commit gives them a key with their endpoint.
        app.api_client.credential = .{ .fixed = owned };

        app.api_client.catalog.deinit();
        app.api_client.catalog = @import("metacodes-internal").api.catalog.Catalog.init(app.allocator);
        try app.refreshChildCatalogSnapshots();
        try app.startModelsRefresh();
    }

    fn startModelsRefresh(app: *App) !void {
        const auth = app.routeAuthHeader() orelse return error.MissingCredentials;
        defer app.freeRouteAuthHeader(auth);
        const header: std.http.Header = .{ .name = auth.name, .value = auth.value };
        const base_url = app.api_client.base_url;
        const refresh = try models_cache_mod.Refresh.start(models_cache_mod.Key.of(base_url, header), base_url, header, app.stateRoot());
        if (app.models_refresh) |previous| previous.release();
        app.models_refresh = refresh;
    }

    /// The OpenAI and Gemini clients keep their own copy of the parent catalog,
    /// so its image_input declarations reach their serializers and capability
    /// answers as they reach the Anthropic client's (issue #273). A failed
    /// copy keeps the previous one: the family table still answers.
    fn syncClientCatalogs(app: *App) void {
        inline for (.{ &app.openai_client, &app.gemini_client, &app.bedrock_client }) |slot| {
            if (slot.*) |*client| sync: {
                const copy = app.api_client.catalog.clone(app.allocator) catch |err| {
                    @import("metacodes-internal").util.log.warn("catalog", "client catalog copy failed: {s}", .{@errorName(err)});
                    break :sync;
                };
                if (client.catalog) |*old| old.deinit();
                client.catalog = copy;
            }
        }
    }

    /// Refresh worker-owned catalog snapshots after the mutable parent catalog changes.
    fn refreshChildCatalogSnapshots(app: *App) !void {
        app.syncClientCatalogs();
        const source = @import("metacodes-internal").api.model_limits.ModelLimitsSource{
            .catalog = &app.api_client.catalog,
            .model_context = &app.model_context,
            .max_tokens_override = app.config.max_tokens,
        };
        if (app.agent_jobs) |*jobs| try jobs.setLimits(source);
        // `app.swarm` is a plain field (undefined until App init assigns it), so this must only
        // run after init: the sole startup catalog loads happen before registry/swarm exist and
        // are covered by the initial setLimits at registry creation.
        if (app.swarm.teammates) |*teammates| try teammates.setLimits(source);
    }

    /// **U3 单一真理源写侧 seam**:把 model 同步到全部值镜像。抽成独立函数(不依赖 io/App
    /// 整体)以便 L2 锁"所有镜像同步"不变式——纯 grep 验证会漏(swarm.model 就漏过,Linus U3 抓)。
    /// 镜像清单(加/删 model 存储处必改此表 + 对应断言):
    ///   api_client / openai_client / gemini_client / bedrock_client —— 各 provider 的 client.model(请求真理源,借用)
    ///   transcript_writer.model —— meta.json 记 flush 时 model(借用)
    ///   agent_jobs —— subagent 用(内部 dupe 自持;OOM 可失败,故放最前)
    ///   swarm.model —— teammate spawn 无 override 时的 provider model(借用;U3 前漏同步→teammate 跑陈旧启动 model)
    /// **不含**:config.model(启动快照,运行时不读)/system_prompt(派生,switchModel 重建)/usage anchor(作废重建)。
    /// model 必须是调用方持有、App 生命周期稳定的串(switchModel 传 model_switch_owned)。
    fn syncModelMirrors(
        model: []const u8,
        api_client: *client_mod.Client,
        openai_client: ?*openai_mod.OpenAIClient,
        gemini_client: ?*gemini_mod.GeminiClient,
        bedrock_client: ?*bedrock_mod.BedrockClient,
        transcript_writer: ?*transcript.Writer,
        agent_jobs: ?*@import("metacodes-internal").core.agent_job_registry.AgentJobRegistry,
        swarm: *@import("metacodes-internal").swarm.context.SwarmContext,
    ) !void {
        // agent_jobs 内部 dupe，可 OOM → 最前，失败时其它镜像未动(最小一致)。
        if (agent_jobs) |aj| try aj.setModel(model);
        api_client.setModel(model); // task#13:锁内写 {ptr,len},不与后台降级路径读撕裂
        if (openai_client) |oc| oc.model = model;
        if (gemini_client) |gc| gc.model = model;
        if (bedrock_client) |bc| bc.model = model;
        if (transcript_writer) |w| w.setModel(model);
        swarm.model = model;
    }

    pub fn switchModel(app: *App, model_id: []const u8) !void {
        // U3:运行时当前 model 读 activeModel()(活跃 client),非 config.model(仅启动快照)。
        // 必须在更新 client 前读——此刻 activeModel() 返回旧 model(client 未更新)。
        app.clearSettledModelSwitchCompact();
        const queued: ?model_switch.Queued = if (app.pending_model_switch_compact) |pending| .{
            .sized_for = .{ .model = pending.previous_model, .context_window = pending.previous_context_window },
        } else null;
        const plan = model_switch.plan(
            queued,
            .{ .model = app.activeModel(), .context_window = app.api_client.resolveMaxInputTokens() },
            .{ .model = model_id, .context_window = app.api_client.resolveMaxInputTokensFor(model_id) },
            false,
        );

        const model = try app.allocator.dupe(u8, model_id);
        errdefer app.allocator.free(model);
        const replacement: ?PendingModelSwitchCompact = switch (plan) {
            .replace => |r| .{
                .previous_model = try app.allocator.dupe(u8, r.sized_for.model),
                .previous_context_window = r.sized_for.context_window,
                .current_context_window = r.current_context_window,
            },
            .clear, .keep => null,
        };
        errdefer if (replacement) |pending| app.allocator.free(pending.previous_model);

        // U3:先同步全部 model 值镜像(seam,不含 config.model=启动快照/system_prompt=派生重建/
        // usage anchor=作废重建),**再** free 旧 model_switch_owned。
        // **顺序关键(Linus U3 nitpick,消 freed-read UAF)**:旧 model_switch_owned(X)= 当前
        // api_client.model 指向的串;若先 free(X) 再由 seam 改指针,中间 HTTP 线程读 activeModel()
        // (=api_client.model)会读到**已 free 内存**(UB,非仅陈旧值)。seam 先把所有镜像刷成
        // 新 model → X 只剩 model_switch_owned 引用 → 此后 free 才安全。agent_jobs.setModel 可
        // OOM(放 seam 最前),失败时其它镜像与旧 X 都未动,errdefer 只释放新 dupe。
        try syncModelMirrors(
            model,
            &app.api_client,
            if (app.openai_client) |*oc| oc else null,
            if (app.gemini_client) |*gc| gc else null,
            if (app.bedrock_client) |*bc| bc else null,
            if (app.transcript_writer) |*w| w else null,
            if (app.agent_jobs) |*aj| aj else null,
            &app.swarm,
        );
        // 镜像已全指向新 model → 旧 X 只剩此引用,现在 free 安全(无 freed-read 窗口)。
        if (app.model_switch_owned) |old| app.allocator.free(old);
        app.model_switch_owned = model;
        // usage 锚点是旧模型 tokenizer 实计的,跨模型不可比(tokenizer 差异可达 ±20%)
        // → 作废,下一轮新模型的 usage 自动重建。
        app.conversation.invalidateUsageAnchor();

        switch (plan) {
            .clear => app.clearPendingModelSwitchCompact(),
            .keep => |window| app.pending_model_switch_compact.?.current_context_window = window,
            .replace => {
                app.clearPendingModelSwitchCompact();
                app.pending_model_switch_compact = replacement;
            },
        }

        // U4:model 单写侧 emit(syncModelMirrors 后,activeModel() 已是新值)。
        app.emitConfig(.{ .model = app.activeModel() });

        // The prompt names the switched model from here on (promptModelName).
        const sw_cwd = @import("metacodes-internal").util.fs.getCwd(app.allocator) catch "";
        defer if (sw_cwd.len > 0) app.allocator.free(sw_cwd);
        if (app.buildSystemPrompt(sw_cwd)) |sp| {
            if (app.system_prompt) |old| app.allocator.free(old);
            app.system_prompt = sp;
        } else |err| {
            @import("metacodes-internal").util.log.warn("sysprompt", "not rebuilt after the model switch: {s}", .{@errorName(err)});
        }
    }

    /// `/skills`: record `changes` in the local settings file, then bring the
    /// model-facing listings (the Skill tool description and the system
    /// prompt's skills section) up to date for the next request. The Skill
    /// Runtime enforces the new states for every caller at once; background
    /// jobs and teammates keep the listing they were started with. Runs on
    /// the REPL thread between turns.
    pub fn applySkillOverrides(app: *App, changes: []const skill_overrides_mod.Change) skill_overrides_mod.CommitError!void {
        if (changes.len == 0) return;
        try app.skill_overrides.commit(changes);
        app.refreshSkillListings();
    }

    fn refreshSkillListings(app: *App) void {
        const log = @import("metacodes-internal").util.log;
        // Descriptions live in the tool-definition arena, which outlives every
        // borrower of `tool_defs` (jobs copy them when they start).
        _ = app.skill_runtime.refreshModelTool(app.tool_defs, app.tool_defs_arena.allocator()) catch |err| {
            log.warn("skill", "Skill tool listing not refreshed: {s}", .{@errorName(err)});
        };
        if (app.buildSystemPrompt(app.cwdAbs())) |sp| {
            if (app.system_prompt) |old| app.retireWorkspaceString(old);
            app.system_prompt = sp;
        } else |err| {
            log.warn("skill", "system prompt not rebuilt after a skillOverrides change: {s}", .{@errorName(err)});
        }
    }

    /// Broadcast the active model as `config_changed{model}` without switching:
    /// the confirmation a per-message model override gets when it names the
    /// model already in force (SessionService.setTurnModel).
    pub fn announceModel(app: *App) void {
        app.emitConfig(.{ .model = app.activeModel() });
    }

    pub fn pendingModelSwitchCompact(app: *App) ?agent_loop.ModelSwitchCompact {
        app.clearSettledModelSwitchCompact();
        const pending = if (app.pending_model_switch_compact) |*pending| pending else return null;
        return .{
            .previous_model = pending.previous_model,
            .previous_context_window = pending.previous_context_window,
            .current_context_window = pending.current_context_window,
            .settled = &pending.settled,
        };
    }

    fn clearSettledModelSwitchCompact(app: *App) void {
        const pending = app.pending_model_switch_compact orelse return;
        if (pending.settled) app.clearPendingModelSwitchCompact();
    }

    pub fn clearPendingModelSwitchCompact(app: *App) void {
        if (app.pending_model_switch_compact) |pending| app.allocator.free(pending.previous_model);
        app.pending_model_switch_compact = null;
    }

    pub fn setReasoningEffort(app: *App, effort: ?types.ReasoningEffort) !void {
        try app.provider().setReasoningEffort(effort);
        app.config.reasoning_effort = effort;
        app.emitConfig(.{ .reasoning = effort }); // U4:reasoning 单写侧 emit
    }

    pub fn clearReasoningEffort(app: *App) void {
        const had_effort = app.config.reasoning_effort != null;
        app.provider().setReasoningEffort(null) catch {};
        app.config.reasoning_effort = null;
        if (had_effort) app.emitConfig(.{ .reasoning = null });
    }

    pub fn routeReasoningLevels(app: *App) ?std.EnumSet(types.ReasoningEffort) {
        const host = app.providerHost() catch return null;
        const offer_id = host.kernel.currentOfferId() orelse return null;
        const offer = host.kernel.catalogSnapshot().find(offer_id) orelse return null;
        const spec = @import("metacodes-internal").provider.controls.findSpec(offer.controls, "reasoning_effort") orelse return .initEmpty();
        if (spec.kind != .enumeration or spec.allowed_values.len == 0) return null;
        var levels: std.EnumSet(types.ReasoningEffort) = .initEmpty();
        for (spec.allowed_values) |value| {
            if (types.ReasoningEffort.parse(value)) |level| levels.insert(level);
        }
        if (levels.count() == 0) return null;
        return levels;
    }

    pub fn persistLoginSelection(app: *App) void {
        const auth_mod = @import("metacodes-internal").core.auth;
        var stored = auth_mod.loadDefault(app.allocator, app.stateRoot()) catch |err| switch (err) {
            error.NotFound, error.NoHome => auth_mod.StoredCredentials{},
            else => {
                @import("metacodes-internal").util.log.warn("auth", "load for selection persist failed: {s}", .{@errorName(err)});
                return;
            },
        };
        defer stored.deinit(app.allocator);
        if (app.selected_api_key_owned) |k| {
            if (stored.api_key) |old| {
                @memset(old, 0);
                app.allocator.free(old);
            }
            stored.api_key = app.allocator.dupe(u8, k) catch return;
        }
        if (stored.selected_model) |old| app.allocator.free(old);
        stored.selected_model = app.allocator.dupe(u8, app.activeModel()) catch return;
        for (app.api_client.catalog.entries.items) |entry| {
            if (std.ascii.eqlIgnoreCase(entry.model_id, app.activeModel())) {
                if (entry.reasoningLevels().len == 0) app.clearReasoningEffort();
                break;
            }
        }
        stored.reasoning_effort = app.config.reasoning_effort;
        auth_mod.saveDefault(app.allocator, app.stateRoot(), stored) catch |err| {
            @import("metacodes-internal").util.log.warn("auth", "persist selection failed: {s}", .{@errorName(err)});
        };
    }

    /// 前台开新空会话时轮换会话身份:新 session_id + 指向新目录的 transcript writer,
    /// 权限路由键同步(R3-1,Ctrl+B 转后台路径用)。**必须换 writer**:旧 writer 的
    /// flushed_count/seen_shrink_epoch 属于旧历史,fresh conversation(epoch=0)复用它
    /// 会在下一次 flush 把旧 transcript 整个重写成新会话的寥寥数条(历史被毁;修前则是
    /// 错位追加)。换 id + 新 writer 后旧 transcript 目录原样封存(仍可 /resume)。
    /// writer 重建失败非致命(warn,transcript 停写——与启动失败同语义)。
    pub fn rotateSessionIdentity(app: *App) void {
        // A fresh foreground session cannot inherit the old session's live
        // team. Tear down workers and their durable team directory before the
        // routing key changes; otherwise the new session sees a team it
        // cannot address (entries remain owned by the old session).
        if (app.swarm.hasTeam()) app.swarm.detachTeam();
        // Clear the old session's skill projection while its session key is
        // still current. Background jobs retain their own policy-frame
        // reference, so this cannot invalidate a child worker.
        app.clearActiveSkill();
        app.resetSessionToolState();
        app.session_id = transcript.genSessionId();
        app.permission_ctx.session = app.session_id;
        app.swarm.session = app.session_id;
        if (app.transcript_writer) |*w| w.deinit();
        app.transcript_writer = null;
        if (app.borrowed_session_dir) |dir| app.allocator.free(dir);
        app.borrowed_session_dir = null;
        app.transcript_conflict = null;
        if (app.transcript_format_unsupported) |msg| app.allocator.free(msg);
        app.transcript_format_unsupported = null;
        app.transcript_meta_error = null;
        app.publishSessionDir();
        // An unbound session opens its directory when a route binds (#484).
        if (app.route_state == .bound) app.initTranscriptWriter(.create_or_open) catch |err| {
            @import("metacodes-internal").util.log.warn("transcript", "rotate writer failed: {s}", .{@errorName(err)});
        };
        // R4-3:goal 属于被转走的旧会话——不清则旧 goal 记进新会话目录、用量记错账,
        // /resume 旧会话时又读到陈旧快照。新会话从无 goal 起步(对齐"新空会话"语义)。
        app.goal_state.clearInMemory();
    }

    /// Take ownership of a cancelled `/login` worker whose thread has not
    /// finished. With every slot taken, the oldest is waited for.
    pub fn parkLoginWorker(app: *App, worker: *login_worker.LoginWorker) void {
        worker.cancel();
        app.reapLoginWorkers();
        for (&app.parked_login_workers) |*slot| if (slot.* == null) {
            slot.* = worker;
            return;
        };
        const oldest = app.parked_login_workers[0].?;
        oldest.join();
        app.allocator.destroy(oldest);
        std.mem.copyForwards(?*login_worker.LoginWorker, app.parked_login_workers[0..3], app.parked_login_workers[1..4]);
        app.parked_login_workers[3] = worker;
    }

    /// Join and free the parked sign-ins that have settled.
    pub fn reapLoginWorkers(app: *App) void {
        for (&app.parked_login_workers) |*slot| if (slot.*) |worker| if (worker.isSettled()) {
            worker.join();
            app.allocator.destroy(worker);
            slot.* = null;
        };
    }

    /// `/clear` (Claude Code): a new foreground session with empty context.
    /// The old conversation stays on disk under its id (`/resume` finds it);
    /// what the model read or changed in it no longer counts for the new one
    /// (must-read-first table, file-change journal). Work the old session
    /// started in the background keeps running and stays in view, exactly as
    /// after a Ctrl+B hand-off.
    pub fn clearConversation(app: *App) void {
        app.persistTranscript();
        app.conversation.deinit();
        app.conversation = Conversation.init(app.allocator);
        app.read_state.clearAll();
        app.file_change_journal.reset();
        if (app.prepareHandOff()) |_| {
            app.completeHandOff();
        } else |_| {
            app.rotateSessionIdentity();
        }
    }

    /// Ctrl+B, before the background job is spawned: make room to record the
    /// hand-off, so `completeHandOff` cannot fail once a job owns the
    /// conversation (#219).
    pub fn prepareHandOff(app: *App) !void {
        try app.handed_off_sessions.ensureUnusedCapacity(app.allocator, 1);
    }

    /// Ctrl+B, after a background job took the conversation in the current
    /// session: start a fresh foreground session. The job keeps its session
    /// (invariant 8 of doc/UTF8_AND_SESSION_BOUNDARY_DESIGN.md); the new
    /// foreground keeps that session in `agentJobScope()`, so the agent tree
    /// and switcher still show it and can stop it. Requires `prepareHandOff`.
    pub fn completeHandOff(app: *App) void {
        app.handed_off_sessions.appendAssumeCapacity(app.session_id);
        app.rotateSessionIdentity();
    }

    /// Rebind a process-mode teammate to its explicitly inherited parent
    /// session. App.init creates a writer before command-line teammate mode is
    /// known, so close that writer and reopen the exact parent directory before
    /// the first turn is persisted.
    pub fn adoptSessionIdentity(app: *App, session: @import("metacodes-internal").core.session_id.SessionId) !void {
        if (std.mem.eql(u8, app.session_id.asSlice(), session.asSlice()) and app.transcript_writer == null) return;
        if (app.transcript_writer) |*w| w.deinit();
        app.transcript_writer = null;
        if (app.borrowed_session_dir) |dir| app.allocator.free(dir);
        app.borrowed_session_dir = null;
        app.transcript_conflict = null;
        if (app.transcript_format_unsupported) |msg| app.allocator.free(msg);
        app.transcript_format_unsupported = null;
        app.transcript_meta_error = null;
        app.publishSessionDir();
        app.resetSessionToolState();
        app.session_id = session;
        app.permission_ctx.session = session;
        app.swarm.session = session;
        app.initBorrowedSessionDir() catch |err| {
            @import("metacodes-internal").util.log.warn("transcript", "adopt session dir failed: {s}", .{@errorName(err)});
            return err;
        };
    }

    pub fn releaseTranscriptWriterForAbi(app: *App) void {
        if (app.transcript_writer) |*w| {
            const copied = app.allocator.dupe(u8, w.dir) catch null;
            w.deinit();
            app.transcript_writer = null;
            if (app.borrowed_session_dir) |prev| app.allocator.free(prev);
            app.borrowed_session_dir = copied;
            app.publishSessionDir();
        }
    }

    fn initBorrowedSessionDir(app: *App) !void {
        const sessions_dir = app.sessionsRoot();
        if (sessions_dir.len == 0) return error.NoHome;

        const raw_cwd = try @import("metacodes-internal").util.fs.getCwd(app.allocator);
        defer app.allocator.free(raw_cwd);
        const canon_cwd = transcript.canonicalSessionCwd(app.allocator, raw_cwd) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidCwd => null,
        };
        defer if (canon_cwd) |c| app.allocator.free(c);

        const dir = try transcript.sessionDir(app.allocator, .{ .path = sessions_dir }, canon_cwd orelse raw_cwd, app.session_id);
        errdefer app.allocator.free(dir);
        try @import("metacodes-internal").util.fs.mkdirParents(dir);
        if (app.borrowed_session_dir) |prev| app.allocator.free(prev);
        app.borrowed_session_dir = dir;
        app.publishSessionDir();
    }

    fn recordTranscriptError(app: *App, files: SessionFiles, err: anyerror) void {
        app.recordTranscriptErrorAt(files.dir, err);
    }

    fn recordTranscriptErrorAt(app: *App, dir: []const u8, err: anyerror) void {
        switch (err) {
            error.UnsupportedTranscriptFormat => {
                if (app.transcript_format_unsupported) |prev| app.allocator.free(prev);
                app.transcript_format_unsupported = SessionFiles.diagnosticAt(dir, app.allocator);
            },
            error.MetaTooLarge, error.InvalidMeta, error.OpenFailed, error.ReadFailed, error.HandoffInProgress, error.StillMarkedDeleted, error.MigrationLockBusy, error.TranscriptNotFound => app.transcript_meta_error = err,
            else => {},
        }
    }

    const TranscriptOpenMode = enum { create_or_open, resume_existing };

    fn initTranscriptWriter(app: *App, mode: TranscriptOpenMode) !void {
        app.transcript_not_opened = null;
        var tries: usize = 1;
        while (true) : (tries += 1) {
            return app.openTranscriptWriter(mode) catch |err| {
                if (@as(anyerror, err) == error.MovedMeanwhile) {
                    if (tries < 3) continue;
                    app.transcript_meta_error = error.MigrationLockBusy;
                    return error.MigrationLockBusy;
                }
                if (@as(anyerror, err) == error.NoSpace or pfs.lastErrnoIsNoSpace()) app.transcript_not_opened = .no_space;
                return err;
            };
        }
    }

    fn tellSessionsMoving() void {
        std.debug.print("Another process is moving saved sessions to the shared sessions directory; waiting for it...\n", .{});
    }

    fn openTranscriptWriter(app: *App, mode: TranscriptOpenMode) !void {
        const sessions_dir = app.sessionsRoot();
        const files = try SessionFiles.init(app.allocator, sessions_dir, app.session_id);
        defer files.deinit(app.allocator);
        var fallback_dir: ?[]u8 = null;
        defer if (fallback_dir) |d| app.allocator.free(d);
        var fallback_cwd: ?[]u8 = null;
        defer if (fallback_cwd) |c| app.allocator.free(c);
        if (!SessionFiles.hasTranscript(files.dir)) {
            const raw_cwd = try @import("metacodes-internal").util.fs.getCwd(app.allocator);
            defer app.allocator.free(raw_cwd);
            const legacy_root: ?transcript.StateRoot = if (@import("metacodes-base").util.state_root.legacySessionsRoot()) |p| .{ .path = p } else null;
            if (try transcript.resolveExistingSessionDirWithLegacyRoot(app.allocator, .{ .path = sessions_dir }, legacy_root, raw_cwd, app.session_id)) |found| {
                var free_found = true;
                defer if (free_found) found.deinit(app.allocator);
                if (found.is_legacy_root or found.is_legacy_hash) {
                    transcript.checkWritableFormat(found.path, app.allocator) catch |err| {
                        app.recordTranscriptErrorAt(found.path, err);
                        return err;
                    };
                    const canonical_hash = try transcript.sessionCwdHash(app.allocator, files.cwd);
                    const session_migrate = @import("metacodes-internal").core.session_migrate;
                    if (session_migrate.moveForResume(app.allocator, found.path, sessions_dir, canonical_hash[0..], app.session_id, .{
                        .waiting = if (app.config.prompt != null) &tellSessionsMoving else null,
                    })) |place| switch (place) {
                        .shared => {},
                        .stays => |why| {
                            @import("metacodes-internal").util.log.warn("session_migrate", "failed to migrate session {s} from '{s}' ({s}); continuing in legacy directory", .{ app.session_id.asSlice(), found.path, @errorName(why) });
                            fallback_cwd = try app.allocator.dupe(u8, raw_cwd);
                            free_found = false;
                            fallback_dir = found.path;
                        },
                    } else |err| switch (err) {
                        error.SessionLocked => {
                            var conflict_holder: @import("metacodes-internal").core.session_lock.LockHolder = .none;
                            switch (@import("metacodes-internal").core.session_lock.probe(found.path) catch .free) {
                                .free => {},
                                .held => |held_by| conflict_holder = held_by,
                            }
                            app.transcript_conflict = conflict_holder;
                            return error.SessionAlreadyOpen;
                        },
                        error.UnsupportedFormat => {
                            app.recordTranscriptErrorAt(found.path, error.UnsupportedTranscriptFormat);
                            return error.UnsupportedTranscriptFormat;
                        },
                        error.MigrationLockBusy => {
                            app.recordTranscriptErrorAt(found.path, err);
                            return err;
                        },
                        error.SessionDeleted => {
                            app.recordTranscriptErrorAt(found.path, error.TranscriptNotFound);
                            return error.TranscriptNotFound;
                        },
                        error.OutOfMemory => return error.OutOfMemory,
                    }
                }
            }
        }

        var holder: @import("metacodes-internal").core.session_lock.LockHolder = .none;
        const w = if (fallback_dir) |dir_owned| blk: {
            transcript.checkWritableFormat(dir_owned, app.allocator) catch |err| {
                app.recordTranscriptErrorAt(dir_owned, err);
                return err;
            };
            var opened = transcript.Writer.openExistingAcquiring(app.allocator, dir_owned, app.activeModel(), 0, .{ .holder_out = &holder }) catch |err| {
                if (err == error.SessionAlreadyOpen) app.transcript_conflict = holder;
                if (mode == .resume_existing and err == error.NoParentDir) {
                    app.recordTranscriptErrorAt(dir_owned, error.TranscriptNotFound);
                    return error.TranscriptNotFound;
                }
                app.recordTranscriptErrorAt(dir_owned, err);
                return err;
            };
            fallback_dir = null;
            if (mode == .resume_existing and !SessionFiles.hasTranscript(opened.dir)) {
                opened.deinit();
                app.recordTranscriptError(files, error.TranscriptNotFound);
                return error.TranscriptNotFound;
            }
            const left: @import("metacodes-internal").core.session_migrate.LeftInPlace = .{
                .sessions_root = sessions_dir,
                .shared_dir = files.dir,
                .current_dir = dir_owned,
                .raw_cwd = fallback_cwd,
                .session_id = app.session_id,
            };
            left.confirm() catch |err| {
                opened.deinit();
                if (err == error.TranscriptNotFound) {
                    app.recordTranscriptError(files, error.TranscriptNotFound);
                    return error.TranscriptNotFound;
                }
                return error.MovedMeanwhile;
            };
            break :blk opened;
        } else if (mode == .resume_existing) blk: {
            if (!SessionFiles.hasTranscript(files.dir)) {
                app.recordTranscriptError(files, error.TranscriptNotFound);
                return error.TranscriptNotFound;
            }
            files.checkWritable(app.allocator) catch |err| {
                app.recordTranscriptError(files, err);
                return err;
            };
            var dir_owned: ?[]u8 = try app.allocator.dupe(u8, files.dir);
            errdefer if (dir_owned) |d| app.allocator.free(d);
            var opened = transcript.Writer.openExistingAcquiring(app.allocator, dir_owned.?, app.activeModel(), 0, .{ .holder_out = &holder }) catch |err| {
                if (err == error.SessionAlreadyOpen) app.transcript_conflict = holder;
                if (err == error.NoParentDir) {
                    app.recordTranscriptError(files, error.TranscriptNotFound);
                    return error.TranscriptNotFound;
                }
                app.recordTranscriptError(files, err);
                return err;
            };
            dir_owned = null;
            if (!SessionFiles.hasTranscript(opened.dir)) {
                opened.deinit();
                app.recordTranscriptError(files, error.TranscriptNotFound);
                return error.TranscriptNotFound;
            }
            break :blk opened;
        } else blk: {
            files.checkWritable(app.allocator) catch |err| {
                app.recordTranscriptError(files, err);
                return err;
            };
            break :blk transcript.Writer.initWithLock(app.allocator, files.cwd, .{ .path = sessions_dir }, app.activeModel(), app.session_id, .{ .holder_out = &holder }) catch |err| {
                if (err == error.SessionAlreadyOpen) app.transcript_conflict = holder;
                app.recordTranscriptError(files, err);
                return err;
            };
        };
        if (app.borrowed_session_dir) |prev| app.allocator.free(prev);
        app.borrowed_session_dir = null;
        app.transcript_conflict = null;
        if (app.transcript_format_unsupported) |prev| app.allocator.free(prev);
        app.transcript_format_unsupported = null;
        app.transcript_meta_error = null;
        app.transcript_writer = w;
        app.transcript_writer.?.setFolderCwd(files.cwd);
        app.publishSessionDir();
    }

    pub fn describeTranscriptConflict(app: *const App, buf: []u8) []const u8 {
        return @import("metacodes-internal").core.session_lock.describeConflict(buf, app.transcript_conflict orelse .none);
    }

    /// Copy `sessionDir()` into `session_dir_cell`. Call after every change
    /// of `transcript_writer`.
    pub fn publishSessionDir(app: *App) void {
        app.session_dir_cell.set(app.sessionDir());
    }

    /// Agent loop 每轮结束后调用一次，把 conversation 新增的 message 刷到 transcript。
    pub fn persistTranscript(app: *App) void {
        _ = app.saveTranscript();
    }

    pub fn saveTranscript(app: *App) transcript.FlushOutcome {
        const writer = if (app.transcript_writer) |*w| w else return if (app.transcript_not_opened) |err| .{ .failed = err } else .written;
        return writer.flushWithOutcome(&app.conversation);
    }

    fn goalChanged(raw: *anyopaque, _: *const GoalState, _: @import("metacodes-internal").core.goal.Meter.Change) void {
        const app: *App = @ptrCast(@alignCast(raw));
        app.persistGoal();
    }

    /// Persist the current /goal state into the active session directory.
    pub fn persistGoal(app: *App) void {
        const dir = app.sessionDir() orelse return;
        app.goal_state.persistToDir(dir) catch |err| {
            @import("metacodes-internal").util.log.warn("goal", "persist failed: {s}", .{@errorName(err)});
        };
    }

    /// Load /goal state from a session directory. Missing goal.json means no active goal.
    pub fn loadGoalFromSessionDir(app: *App, dir: []const u8) void {
        app.goal_state.loadFromDir(dir) catch |err| switch (err) {
            error.NotFound => app.goal_state.clearInMemory(),
            else => {
                @import("metacodes-internal").util.log.warn("goal", "load failed: {s}", .{@errorName(err)});
                app.goal_state.clearInMemory();
            },
        };
    }

    /// Rebuild the conversation persisted under this App's own session
    /// directory, for an App built with `config.session_id` naming a session
    /// that ran before and that has not run since (#254: the daemon's
    /// `POST /sessions/create {"resume":true}`). The same steps as `/resume`:
    /// `transcript.loadTranscript`, a writer reopened past the restored
    /// messages (App.init opened one at zero, which would append them a second
    /// time), the session's goal and its own model route (`--resume`
    /// prints the result, as `/resume` does). Leaves the App unchanged on error.
    pub fn resumePersistedConversation(app: *App) !session_host.ResumedConversation {
        std.debug.assert(app.conversation.len() == 0);
        if (app.transcript_conflict != null) return error.SessionAlreadyOpen;
        if (app.transcript_format_unsupported != null) return error.UnsupportedTranscriptFormat;
        if (app.transcript_meta_error) |err| return err;
        const writer = if (app.transcript_writer) |*w| w else return error.NoSessionDir;
        if (!app.hasPersistedTranscript()) return error.TranscriptNotFound;

        var staged = Conversation.init(app.allocator);
        errdefer staged.deinit();
        try transcript.loadTranscriptForResume(&staged, writer.dir, app.allocator, &writer.session_lock);
        app.conversation.deinit();
        app.conversation = staged;
        writer.resetForResumed(app.activeModel(), app.conversation.len());
        app.loadGoalFromSessionDir(writer.dir);
        const route = app.restoreSessionRoute();
        if (route == .unavailable) {
            @import("metacodes-internal").util.log.warn("session", "stored model route of session {s} is unavailable ({s}); the current route is kept", .{ app.session_id.asSlice(), @errorName(route.unavailable) });
        }
        return .{ .messages = app.conversation.len(), .route = route };
    }

    /// Restore the route the session being resumed committed, and keep the
    /// writer's `metadata.model` on the route that will serve it (the writer
    /// was opened before the route changed).
    pub fn restoreSessionRoute(app: *App) session_host.RouteRestore {
        const restored = app.restoreSessionSelection() catch |err| return .{ .unavailable = err };
        if (!restored) return .kept;
        const model = app.activeModel();
        if (app.transcript_writer) |*writer| writer.setModel(model);
        return .{ .restored = model };
    }

    /// This session's transcript is on disk: it persisted a turn, or it was
    /// resumed. A session without one has nothing to resume.
    pub fn hasPersistedTranscript(app: *App) bool {
        const dir = app.sessionDir() orelse return false;
        return SessionFiles.hasTranscript(dir);
    }

    pub fn requestOverrides(app: *const App) request_overrides.RequestOverrides {
        return buildOverridesFromConfig(app.config);
    }

    /// Stop the work this session runs beside its driver and wait for each
    /// piece to end: background agent jobs (nested ones included), swarm
    /// teammates (in-process and process ones; the team is detached as
    /// `deinit` would), and background shell jobs. Records stay readable
    /// (`/state` rosters, TaskOutput) until `deinit`, and no new background
    /// work can start afterwards. Call it once nothing drives the App. For a
    /// host that closes a session before it can free it (#254: the
    /// multi-session daemon's destroy stops the work at once; only memory waits
    /// for the last lease). Idempotent; `deinit` calls it first.
    pub fn stopBackgroundWork(app: *App) void {
        app.cancelMcpStartup();
        app.cancelKgStartup();
        if (app.agent_jobs) |*jobs| jobs.stop();
        app.swarm.detachTeam();
        if (app.jobs) |*jobs| _ = jobs.killAll();
    }

    /// Shut down this App's in-flight provider request for `signal` (after the
    /// caller set it): the call another thread makes to wake a run blocked in a
    /// provider read. Serialized with a route switch, which may build the
    /// transport client `provider()` then selects (`route_mutex`).
    pub fn cancelInFlightRequest(app: *App, signal: *const AbortSignal) void {
        app.route_mutex.lock();
        defer app.route_mutex.unlock();
        app.provider().cancel(signal);
    }

    /// 当前 session 目录(transcript.jsonl / suspend.json 所在)。无 writer → null。
    pub fn sessionDir(app: *App) ?[]const u8 {
        if (app.transcript_writer) |*w| return w.dir;
        return app.borrowed_session_dir;
    }

    /// 计算本 session 的 memdir 绝对路径(通道 B)+ mkdir + 挂权限豁免。
    /// memdir 禁用(env)或无 home/cwd → 留空串(降级:不豁免、不注入 AutoMem)。
    fn initMemdir(app: *App) void {
        const memdir = @import("metacodes-internal").core.memory.memdir;
        if (!app.config.long_horizon_arm.usesAutoMemory(memdir.isEnabled())) return;
        app.memdir_abs = memdir.ensure(app.allocator, app.stateRoot(), app.cwdAbs()) orelse return;
        // 挂到 permission_ctx:写 memdir 子树内文件任何模式豁免(decision isAutoMemPath)。
        app.permission_ctx.memdir_abs = app.memdir_abs;
    }

    /// KG 就绪判定(kg 非 null 且 ready)。system prompt 用它决定是否声明图谱与
    /// Markdown→KG 投影；工具广告则由 long_horizon_arm 的 typed treatment 门控。
    pub fn kgReady(app: *const App) bool {
        if (app.kg) |*k| return k.ready;
        return false;
    }

    /// Default cooldown for a rate-limited credential. Long enough that the
    /// next turn does not walk straight back into the limit, short enough that
    /// a brief burst does not retire an account for the session.
    pub const CREDENTIAL_COOLDOWN_SECONDS: i64 = 5 * 60;

    /// Record a failed request against the credential that made it.
    ///
    /// The class is the provider's own classification, not a guess: profiles
    /// already own `classify_error`, and the difference between "slow down" and
    /// "this key is dead" is exactly the difference between a cooldown and an
    /// invalidation. Durable, because a limit rediscovered every run is a limit
    /// never learned.
    pub fn noteCredentialFailure(
        app: *App,
        provider_id: provider_ids_mod.Slug,
        credential_id: provider_ids_mod.Slug,
        class: provider_credential_mod.FailureClass,
    ) void {
        if (class == .transient) return;
        var store = provider_config_store.Store.initHome(app.allocator, app.stateRoot()) catch return;
        defer store.deinit();
        const result = provider_config_store.noteCredentialFailure(
            &store,
            provider_id,
            credential_id,
            class,
            @import("metacodes-internal").util.time.nowUnix(),
            CREDENTIAL_COOLDOWN_SECONDS,
            null,
        ) catch |err| {
            // Not fatal — the request already failed — but a limit that cannot
            // be recorded is a limit rediscovered by hitting it every run.
            @import("metacodes-internal").util.log.warn(
                "provider",
                "could not record the credential failure for '{s}' ({s})",
                .{ credential_id.slice(), @errorName(err) },
            );
            return;
        };
        if (app.provider_host) |host| {
            host.kernel.adoptConfigRevision(result.config_revision);
            host.kernel.noteAuthChanged(
                provider_id,
                credential_id,
                if (class == .invalid) .invalid else .active,
            );
        }
    }

    /// The route the live clients carry a credential for: the last bind's, or
    /// before any, the one the session started on. That is Metask on the
    /// historical path, else the provider startup resolved (the owner rule of
    /// `cliApiKey`), and its credential is an OAuth token on the Metask
    /// device sign-in, or when startup bound the provider's own sign-in
    /// (`route_state` says `.sign_in`); otherwise it is a key from the
    /// provider's variables, `--api-key` or its stored key.
    fn liveRoute(app: *const App) ?LiveRoute {
        if (app.live_route) |route| return route;
        const owner = if (app.config.provider_profile == null)
            provider_ids_mod.Slug.lit("metask")
        else
            provider_ids_mod.Slug.parse(app.config.resolved_provider_id orelse return null) catch return null;
        const signed_in = switch (app.route_state) {
            .bound => |origin| origin == .sign_in,
            .unbound => false,
        };
        return .{ .provider = owner, .oauth = app.config.metask_oauth_selected or signed_in };
    }

    /// Refresh this session's OAuth access token if it is near expiry, and
    /// repoint every borrower at the new one.
    ///
    /// Called at a turn boundary, not at commit time. A commit copies the token
    /// that was valid then; a session that runs past its expiry would otherwise
    /// keep presenting it and start failing with 401s that look like a broken
    /// key. The single-flight session upstream means concurrent turns still
    /// perform one exchange.
    ///
    /// Returns true when the token was replaced. Providers with no OAuth
    /// lifecycle — and API-key-only routes — are a no-op; Metask participates
    /// through its JSON refresh exchange.
    pub fn refreshRouteCredential(app: *App) !bool {
        // A session that named its provider on the command line and never
        // opened the picker has no host yet — and reading `provider_host`
        // directly meant its token was never refreshed at all, which is the
        // failure this whole path exists to prevent. Build it when the session
        // is actually on a resolved route; a plain Metask session has no offer
        // id and skips the work entirely.
        if (app.provider_host == null and app.config.selected_offer_id == null) return false;
        const host = try app.providerHost();
        // The route the clients are bound to, not the kernel's effective
        // selection, and only when that route's credential is its OAuth
        // token: a key, or another account's credential, stays as bound.
        const live = app.liveRoute() orelse return false;
        if (!live.oauth) return false;
        const built = host.registry.findById(live.provider) orelse return false;
        const token = (try app.oauthAccessToken(built, @import("metacodes-internal").util.time.nowUnix())) orelse
            return false;
        if (built.id.eqlText("metask") and !app.metaskSignInServes(app.config.base_url orelse "")) {
            @import("metacodes-internal").util.log.warn("provider", "the stored Metask sign-in is for another gateway; this route keeps its credential until Metask is signed in again", .{});
            std.crypto.secureZero(u8, token);
            app.allocator.free(token);
            return false;
        }
        errdefer {
            std.crypto.secureZero(u8, token);
            app.allocator.free(token);
        }
        app.armProviderTokenRenewal(built);

        if (app.route_strings.secret) |current| {
            if (std.mem.eql(u8, current, token)) {
                std.crypto.secureZero(u8, token);
                app.allocator.free(token);
                return false;
            }
        }

        // Background jobs get the new token through the same all-or-nothing
        // call the route switch uses; a failure here leaves everything on the
        // previous token rather than splitting the session across two.
        if (app.agent_jobs) |*jobs| {
            try jobs.setRoute(.{
                .credential = .{ .fixed = token },
                .base_url = app.config.base_url,
                .web_search = app.config.web_search,
                .model = app.activeModel(),
                .provider_kind = app.config.provider_kind,
                .openai_protocol = app.config.openai_protocol,
                .auth_scheme = app.config.auth_scheme,
                .dialect = app.config.dialect,
            });
        }

        if (app.swarm.teammates) |*teammates| _ = teammates.replaceKeyIfHeld(app.swarm.api_key, token) catch |err| blk: {
            @import("metacodes-internal").util.log.warn("provider", "teammates spawned next start with the previous token ({s})", .{@errorName(err)});
            break :blk false;
        };

        // Repoint every borrower before releasing the old bytes: a background
        // request thread can read `api_key` at any moment.
        // Same retention rule as a full route switch: the previous secret stays
        // readable for one more generation because an in-flight background
        // request may still be reading it.
        app.route_strings.installSecret(token);
        app.api_key = token;
        app.api_client.credential = .{ .fixed = token };
        if (app.openai_client) |*client| client.credential = .{ .fixed = token };
        if (app.gemini_client) |*client| client.credential = .{ .fixed = token };
        if (app.bedrock_client) |*client| client.credential = .{ .fixed = token };
        app.swarm.api_key = token;
        return true;
    }

    pub fn validProviderId(name: []const u8) bool {
        _ = provider_ids_mod.Slug.parse(name) catch return false;
        return true;
    }

    pub fn providerSettings(app: *App, name: []const u8) !ProviderSettings {
        const id = try provider_ids_mod.Slug.parse(name);
        const host = try app.providerHost();
        const live = if (app.route_state == .bound) app.liveRoute() else null;
        return .{
            .app = app,
            .host = host,
            .id = id,
            .in_use = if (live) |route| route.provider.eql(id) else false,
        };
    }

    pub const ProviderSettings = struct {
        app: *App,
        host: *provider_host_mod.Host,
        id: provider_ids_mod.Slug,
        in_use: bool,

        pub fn change(self: ProviderSettings, action: enum { enable, disable, remove }) !void {
            var store = try provider_config_store.Store.initHome(self.app.allocator, self.app.stateRoot());
            defer store.deinit();
            const result = switch (action) {
                .enable, .disable => try provider_config_store.setProviderEnabled(&store, self.id, action == .enable, null),
                .remove => try provider_config_store.removeProvider(&store, self.id, null),
            };
            try self.reapply(&store, result.config_revision);
        }

        pub fn applyRemoval(self: ProviderSettings, revision: ?u64, default_forgotten: bool) !void {
            if (revision) |value| {
                var store = try provider_config_store.Store.initHome(self.app.allocator, self.app.stateRoot());
                defer store.deinit();
                try self.reapply(&store, @enumFromInt(value));
            }
            if (default_forgotten) self.host.kernel.forgetGlobalSelection();
        }

        fn reapply(self: ProviderSettings, store: *const provider_config_store.Store, revision: provider_ids_mod.ConfigRevision) !void {
            self.host.kernel.adoptConfigRevision(revision);
            var document = try store.load();
            defer document.deinit();
            try self.host.applyProviderConfiguration(&document);
        }
    };

    /// Refresh provider catalogs named by `provider_catalogs` over the network.
    ///
    /// The config may give either files or URLs; the host already handles
    /// files, so this fills in the URLs. A refresh that fails leaves the
    /// previous catalog in place — a stale catalog is a far better answer than
    /// an empty one, and every pin stays resolvable because offer ids are
    /// derived from the stable binding.
    pub fn refreshProviderCatalogs(app: *App, notice: ?provider_commands.DownloadNotice) !provider_commands.Refresh {
        var result: provider_commands.Refresh = .{};
        if (app.downloadOpenRouterListing(notice)) |listed| {
            if (listed != null) result.count += 1;
        } else |err| {
            result.last_error = err;
        }
        try app.refreshConfiguredCatalogs(&result);
        return result;
    }

    fn refreshConfiguredCatalogs(app: *App, result: *provider_commands.Refresh) !void {
        var store = provider_config_store.Store.initHome(app.allocator, app.stateRoot()) catch return;
        defer store.deinit();
        const text = store.readText() catch return;
        defer app.allocator.free(text);

        var arena = std.heap.ArenaAllocator.init(app.allocator);
        defer arena.deinit();
        const scratch = arena.allocator();
        const root = json_depth.parseFromSliceLeaky(std.json.Value, scratch, text, .{}) catch return;
        if (root != .object) return;
        const section = root.object.get("provider_catalogs") orelse return;
        if (section != .object) return;

        const host = try app.providerHost();
        const io = app.api_client.http_client.io;

        var it = section.object.iterator();
        while (it.next()) |pair| {
            const entry = pair.value_ptr.*;
            if (entry != .object) continue;
            const models_url = stringField(entry.object.get("models_url")) orelse continue;
            const provider_id = provider_ids_mod.Slug.parse(pair.key_ptr.*) catch continue;
            // A built-in provider (OpenRouter) is not a configured catalog's
            // to replace; the host says so once (`Host.shadowedNotice`).
            if (host.isBuiltinId(provider_id)) continue;
            var process_env = provider_credential_mod.ProcessEnv.init(app.allocator);
            defer process_env.deinit();
            const bearer = if (stringField(entry.object.get("credential_env"))) |name|
                process_env.lookup().get(name) orelse app.credentialEnvFallback().get(name)
            else
                null;

            const models = @import("metacodes-internal").api.catalog_fetch.fetch(app.allocator, io, .{
                .url = models_url,
                .bearer = bearer,
            }) catch |err| {
                result.last_error = err;
                continue;
            };
            defer app.allocator.free(models.body);

            var documents: std.ArrayList([]const u8) = .empty;
            defer {
                for (documents.items) |document| app.allocator.free(@constCast(document));
                documents.deinit(app.allocator);
            }
            if (entry.object.get("endpoint_urls")) |list| {
                if (list == .array) {
                    for (list.array.items) |item| {
                        const url = stringField(item) orelse continue;
                        const document = @import("metacodes-internal").api.catalog_fetch.fetch(app.allocator, io, .{
                            .url = url,
                            .bearer = bearer,
                        }) catch |err| {
                            result.last_error = err;
                            continue;
                        };
                        // The list owns the body from here; on a failed append
                        // nothing else would ever free it.
                        documents.append(app.allocator, document.body) catch |err| {
                            app.allocator.free(document.body);
                            return err;
                        };
                    }
                }
            }

            host.ingestOpenRouter(provider_id, models.body, documents.items) catch |err| {
                result.last_error = err;
                continue;
            };
            result.count += 1;
        }
    }

    /// Project the provider control plane's new events into the TinyKG audit
    /// plane (issue #16).
    ///
    /// Called at a turn boundary, never on the request path. The audit plane is
    /// optional in the strongest sense: no route resolution, credential
    /// resolution, or request setup calls this, and a TinyKG outage is counted
    /// rather than propagated.
    ///
    /// Only *decisions* are recorded — which offer was accepted, which route a
    /// turn actually took, which selection failed and why — because the event
    /// payloads are ids and enums by construction, with no field a prompt,
    /// token, or provider body could travel in.
    pub fn auditProviderDecisions(app: *App) kg_provider_audit.Summary {
        const host = app.provider_host orelse return .{};
        const client = if (app.kg) |*value| value else return .{};
        if (!client.ready) return .{};

        var events: std.ArrayList(provider_control_plane.ControlPlaneEvent) = .empty;
        defer events.deinit(app.allocator);
        const replay = host.kernel.replayEvents(app.provider_audit_cursor, app.allocator, &events) catch
            return .{};
        if (replay.events.len == 0) return .{};

        const Bridge = struct {
            client: *@import("metacodes-internal").kg.client.KgClient,
            fn append(ctx: *anyopaque, line: []const u8, schema_type: []const u8) anyerror!u64 {
                const self: *@This() = @ptrCast(@alignCast(ctx));
                // `.decision` is what these are, and session-scoped rather than
                // global: this machine's routing choices are not shared project
                // knowledge.
                return self.client.remember(.decision, line, schema_type, false);
            }
        };
        var bridge = Bridge{ .client = client };
        const summary = kg_provider_audit.recordAll(
            .{ .ctx = @ptrCast(&bridge), .appendFn = Bridge.append },
            replay.events,
        );
        // Advance only when nothing failed. A transient TinyKG outage otherwise
        // drops a whole window of decisions silently, which is the one thing an
        // audit record must not do; the journal's own eviction bounds how long
        // an unreachable sink can keep the retry set alive.
        if (summary.failed == 0) {
            app.provider_audit_cursor = replay.events[replay.events.len - 1].stream_sequence;
        }
        return summary;
    }

    /// Versioned immutable plugin inventory for CLI/Web/embedding Hosts.
    pub fn describePlugins(app: *const App, allocator: std.mem.Allocator) ![]u8 {
        return if (app.plugin_snapshot) |snapshot|
            snapshot.describe(allocator)
        else
            plugin_mod.runtime.emptyInventory(allocator);
    }

    /// 初始化 TinyKG(设计 v3-final §1 D2、§6)。best-effort:任何步骤失败都不致命。
    fn initKg(app: *App) void {
        if (!app.config.long_horizon_arm.usesTinyKg()) return;
        const state_dir = app.stateRoot();
        const cwd = app.cwdAbs();
        if (state_dir.len == 0 or cwd.len == 0) return;

        // **domain/指针目录都锚定 git 根**(H5:同一仓库无论从哪个子目录启动都是同一
        // domain,否则记忆按 cwd 碎片化——BM25/隔离/global 全建立在"一仓一 domain"上)。
        // project_dir = findRepoRoot(沿 cwd 上溯 .git);非 git repo 退 cwd。
        // Nobody should have to remember `metacodes kgd`: the client asks this
        // host to provision and start the install's service when it needs it.
        if (app.kg_autostart == null) app.kg_autostart = @import("metacodes-internal").kg.autostart.Autostart.create(app.allocator, state_dir);
        const opened = kg_startup.open(app.allocator, .{
            .state_root = state_dir,
            .anchor = app.project_dir orelse cwd,
            .io = app.api_client.http_client.io,
            .autostart = if (app.kg_autostart) |starter| starter.hook() else null,
        }) catch |err| {
            @import("metacodes-internal").util.log.warn("kg", "knowledge graph unavailable: {s}", .{@errorName(err)});
            return;
        };
        app.kg_projects_dir = opened.projects_dir;
        app.kg_cwd = cwd;
        app.allocator.free(opened.domain);
        var client = opened.client;
        const identity = app.session_id.asSlice();
        if (app.config.kg_connect == .first_request) {
            if (kg_startup.Startup.begin(app.allocator, client, app.kg_projects_dir, identity)) |startup| {
                app.kg_startup = startup;
                return;
            } else |err| {
                @import("metacodes-internal").util.log.warn("kg", "background readiness unavailable, probing now: {s}", .{@errorName(err)});
            }
        }
        const outcome = kg_startup.prepare(app.allocator, &client, app.kg_projects_dir, identity);
        app.adoptKg(client, outcome);
    }

    fn adoptKg(app: *App, client: @import("metacodes-internal").kg.client.KgClient, outcome: kg_startup.Outcome) void {
        app.kg = client;
        const kg = &app.kg.?;
        if (kg.ready) {
            app.kg_summary = outcome.summary;
            // 跨会话重建 TaskTab 显示缓存:把 inbox 里未完成的 todo 镜像进内存 store,
            // 让上次会话建的持久任务重启后仍在面板/TaskList 可见(PM P0-A:图为真相,
            // store 为显示缓存;不重建 → 重启后面板空、跨会话连续性只在图里用户看不见)。
            applyInboxMirror(kg, outcome.inbox_rows, &app.tasks);
            return;
        }
        var unused = outcome;
        unused.deinit(app.allocator, kg);
        // KG 降级:启用 TaskStore 文件镜像,让 swarm teammate 看到 lead 的任务
        // (Bug ② 修复:KG 降级时 TaskCreate 退内存 store,而内存 store 进程隔离 →
        // teammate 永远看不到 lead 任务。mirror 文件作 KG 降级时的共享后备)。
        // 路径与 kg_projects_dir 同目录,文件名 tasks.json。
        const mirror_path = std.fmt.allocPrint(
            app.allocator,
            "{s}/tasks.json",
            .{app.kg_projects_dir},
        ) catch return;
        defer app.allocator.free(mirror_path);
        app.tasks.setMirror(mirror_path) catch |err| {
            @import("metacodes-internal").util.log.warn("kg", "degraded task mirror setup failed: {s}", .{@errorName(err)});
            return;
        };
        // 启动时重开共享 mirror；损坏时保留 mirror 配置，让后续 Task* 在写前
        // fail closed，而不是用局部状态覆盖仍可取证的坏文件。
        app.tasks.loadFromMirror() catch |err| {
            @import("metacodes-internal").util.log.warn("kg", "degraded task mirror reopen failed: {s}", .{@errorName(err)});
        };
    }

    pub fn kgCommands(app: *App) @import("metacodes-base").app.kg_commands.Session {
        return @import("app/kg_commands.zig").bind(app);
    }

    pub fn kgUnavailableReason(app: *const App) ?[]const u8 {
        if (app.kgStarting() or app.kgReady()) return null;
        return if (app.kg) |*client| @tagName(client.degradedKind() orelse .unconfigured) else "unconfigured";
    }

    pub fn kgStarting(app: *const App) bool {
        return app.kg_startup != null;
    }

    pub fn kgStartupSettled(app: *const App) bool {
        const startup = app.kg_startup orelse return true;
        return startup.settled();
    }

    pub fn joinKgStartup(app: *App) void {
        const startup = app.kg_startup orelse return;
        app.kg_startup = null;
        const result = startup.finish();
        app.adoptKg(result.client, result.outcome);
        if (app.kg_summary.len == 0) return;
        const rebuilt = app.buildUserContext() orelse return;
        if (app.user_context) |old| app.allocator.free(old);
        app.user_context = rebuilt;
    }

    fn cancelKgStartup(app: *App) void {
        const startup = app.kg_startup orelse return;
        app.kg_startup = null;
        startup.cancelAndDestroy();
    }

    /// 从 kg_inbox frontier 重建内存 store 镜像,入参显式(组件测试用真 TinyKG 直接驱动)。
    pub fn mirrorInboxFrontier(
        allocator: std.mem.Allocator,
        kg: *@import("metacodes-internal").kg.client.KgClient,
        kg_projects_dir: []const u8,
        tasks: *@import("metacodes-internal").core.task_store.TaskStore,
    ) void {
        applyInboxMirror(kg, kg_startup.readInboxFrontier(allocator, kg, kg_projects_dir), tasks);
    }

    fn applyInboxMirror(
        kg: *@import("metacodes-internal").kg.client.KgClient,
        rows: []@import("metacodes-internal").kg.client.FrontierRow,
        tasks: *@import("metacodes-internal").core.task_store.TaskStore,
    ) void {
        defer kg_startup.freeRows(kg, rows);
        for (rows) |r| {
            if (r.role == .branch) continue; // 复合节点非可执行项,镜像只收叶子
            if (r.status.isTerminal()) continue; // failed 仍在 frontier 作阻塞上下文，不镜像成 pending。
            var idbuf: [24]u8 = undefined;
            const kg_id = std.fmt.bufPrint(&idbuf, "kg-{d}", .{r.task_id}) catch continue;
            const nl = std.mem.indexOfScalar(u8, r.text, '\n');
            const subject = if (nl) |i| r.text[0..i] else r.text;
            const status: @import("metacodes-internal").core.task_store.TaskStatus = if (r.status == .claimed) .in_progress else .pending;
            // 记下真实的租约持有者:它可能是别的会话或队友,任务锚/关闭提示/溯源据此
            // 只看本 agent 认领的行(本进程的身份要到 agent_loop.run 才声明)。
            tasks.createWithIdHeldBy(kg_id, subject, r.text, status, r.claimed_by) catch {};
        }
    }

    /// 逐级建 `{home}/.metacodes/projects/<hash>`(Linus H1)。best-effort:失败静默
    /// (下游 writeIdPointer 会 log.warn;此处仅尽量把目录建出来)。
    /// Shift+Tab 的纯状态机:当前 mode → 下一个 mode。
    /// 循环档(default/acceptEdits/bypassPermissions)轮转;bypassPermissions 被 settings 禁用时跳过;非循环档(auto/dont_ask)→ default。
    /// 抽成纯函数让状态机可纯单测(不构造 App),cyclePermMode 只做副作用接线。
    pub fn nextPermMode(mode: types.PermissionMode, bypass_allowed: bool) types.PermissionMode {
        return switch (mode) {
            .default, .prompt => .accept_edits,
            .accept_edits => if (bypass_allowed) .bypass_permissions else .default,
            .bypass_permissions, .bypass => .default,
            .auto, .dont_ask => .default,
        };
    }

    /// **当前权限模式的单一运行时真理源(U2 S2)**:permission_ctx.mode(atomic load)。
    /// `config.permission_mode` 降级为**启动快照**(parseArgs 设 → init 经 createContext 播种
    /// ctx.mode),运行时一律读 permMode(),不读 config.permission_mode。套 U3 config.model 模式,
    /// 从构造上消除 config/ctx 双存储 desync——旧版靠 loop.zig sync-back hack + web 漏 sync 致
    /// /state 陈旧 bug(task#14),根因就是两份真理源。ctx.mode 是 atomic → 此读是 atomic load。
    pub fn permMode(app: *const App) types.PermissionMode {
        return app.permission_ctx.modeValue();
    }

    pub fn permissionModeRefusal(app: *const App, mode: types.PermissionMode) ?[]const u8 {
        if (app.permission_ctx.modeAllowed(mode)) return null;
        return @import("metacodes-internal").permission.mode.disabledReason(mode);
    }

    /// 设置权限模式。Shift+Tab 轮换与 `/mode` 命名设置(U11)共用此路。
    /// **只写 permission_ctx.mode(单一源,U2 S2)**;读方走 permMode()。
    pub fn setPermMode(app: *App, to: types.PermissionMode) void {
        app.permission_ctx.setMode(to);
    }

    /// Shift+Tab:循环权限模式 default → acceptEdits → bypassPermissions → default。
    pub fn cyclePermMode(app: *App) void {
        app.setPermMode(nextPermMode(app.permMode(), app.permission_ctx.modeAllowed(.bypass_permissions)));
    }

    pub fn sessionRoute(app: *const App) inputs.Route {
        const config = &app.config;
        const dialect = config.dialect;
        const protocol: inputs.Protocol, const base_url: []const u8 = switch (config.provider_kind) {
            .anthropic => .{ .anthropic, app.api_client.base_url },
            .openai => .{ if (config.openai_protocol == .responses) .openai_responses else .openai, app.openai_client.?.base_url orelse "" },
            .gemini => .{ .gemini, app.gemini_client.?.base_url },
            .bedrock => .{ .bedrock, app.bedrock_client.?.base_url },
        };
        return .{
            .protocol = protocol,
            .base_url = base_url,
            .binding = if (app.unbound() != null) null else .{
                .api_key = app.api_key,
                .model = app.activeModel(),
                .auth = if (config.auth_scheme) |scheme| switch (scheme) {
                    .bearer => .bearer,
                    .api_key_header => |name| .{ .api_key_header = name },
                    .custom_header => |header| .{ .custom_header = .{ .name = header.name, .value_prefix = header.value_prefix } },
                    .signed_adapter => |name| .{ .signed_adapter = name },
                } else null,
                .route_vendor = if (dialect.route) |vendor| @tagName(vendor) else null,
                .model_vendor = if (dialect.model) |vendor| @tagName(vendor) else null,
                .request_profile = if (dialect.request_profile) |profile| @tagName(profile) else null,
            },
            .effort = if (config.reasoning_effort) |effort| effort.name() else null,
        };
    }

    pub fn sessionWorkspace(app: *const App) inputs.Workspace {
        const project = app.project_dir_or_empty();
        return .{
            .root = if (project.len > 0) project else app.cwdAbs(),
            .home = app.homeDir(),
            .additional_dirs = app.additionalDirs(),
            .agent_teams = app.config.agent_teams,
            .effort = if (app.config.reasoning_effort) |effort| effort.name() else null,
        };
    }

    pub fn skillCommands(app: *App) @import("metacodes-base").app.skill_commands.Session {
        return @import("app/skill_command.zig").bind(app);
    }

    pub fn sessionSkills(app: *const App) inputs.Skills {
        return .{
            .cwd = app.cwdAbs(),
            .state_root = app.stateRoot(),
            .additional_dirs = app.additionalDirs(),
            .plugin_sources = if (app.plugin_snapshot) |snapshot| snapshot.skill_sources else &.{},
            .ctx = &app.skill_runtime,
            .visibility = skillVisibility,
        };
    }

    fn skillVisibility(ctx: *const anyopaque, name: []const u8) inputs.Skills.Visibility {
        const runtime: *const skill_cli_adapter.Runtime = @ptrCast(@alignCast(ctx));
        return switch (runtime.overrideState(name)) {
            .on => .on,
            .name_only => .name_only,
            .user_invocable_only => .user_invocable_only,
            .off => .off,
        };
    }

    pub fn sessionTiers(app: *const App) ?inputs.Tiers {
        const configured = app.activeModelTiers() orelse return null;
        return .{ .low = sessionTier(configured.low), .mid = sessionTier(configured.mid), .high = sessionTier(configured.high) };
    }

    fn sessionTier(spec: anytype) inputs.Tier {
        return .{ .model = spec.model, .effort = if (spec.effort) |effort| @tagName(effort) else null };
    }

    pub fn sessionPolicy(app: *const App) inputs.Policy {
        const config = &app.config;
        return .{
            .cwd = app.cwdAbs(),
            .progress_updates_observe = config.progress_updates_observe,
            .harnessmm = config.harnessmm,
            .rsi = config.rsi,
            .rsi_policy_path = config.rsi_policy_path,
            .model_tiers = app.sessionTiers(),
            .request_overrides = .{
                .temperature = config.temperature,
                .top_p = config.top_p,
                .max_tokens = config.max_tokens,
                .prompt_cache_key = config.prompt_cache_key,
                .parallel_tool_calls = config.parallel_tool_calls,
                .response_format = config.response_format,
            },
            .host_command = app.command_name,
        };
    }

    pub fn keyOverrides(app: *const App) provider_keys.Overrides {
        return .{ .ctx = app, .find = keyOverride };
    }

    fn keyOverride(ctx: *const anyopaque, arena: std.mem.Allocator, aliases: []const startup_view.KeyEnv) ?provider_keys.Override {
        const app: *const App = @ptrCast(@alignCast(ctx));
        return @import("configuration.zig").sessionOverride(arena, app.stateRoot(), app.config.credential_env_fallback, aliases);
    }

    pub fn sessionMcpDirs(app: *const App) ?[]const []const u8 {
        return if (app.config.mcp_connect == .disabled) app.additionalDirs() else null;
    }

    pub fn teammateWorktree(app: *const App) ?inputs.Worktree {
        if (!app.config.teammate_out_of_process) return null;
        const project = app.project_dir_or_empty();
        if (project.len == 0) return null;
        return .{ .state_root = app.stateRoot(), .repo_root = project };
    }

    pub fn sessionLaunch(app: *App) inputs.Launch {
        return .{
            .workspace = app.sessionWorkspace(),
            .route = app.sessionRoute(),
            .skills = app.sessionSkills(),
            .permissions = PermissionPolicy.forSession(app),
            .mode = app.permMode(),
            .policy = app.sessionPolicy(),
            .configured_mcp = app.sessionMcpDirs() != null,
            .stall_gate = stallGate(&app.config),
            .worktree = app.teammateWorktree(),
        };
    }

    pub fn sessionHost(app: *App) session_host.Session {
        return @import("app/session_host.zig").bind(app);
    }

    pub fn terminalSession(app: *App) session_host.Terminal {
        return .{
            .session = app.sessionHost(),
            .interaction = app.sessionInteraction(),
            .commands = app.sessionCommands(),
            .updates = app.sessionUpdates(),
            .graph = app.kgCommands(),
            .io = app.io,
            .startup_alert = app.startup_alert,
            .startup_notice = app.startup_notice,
        };
    }

    pub fn sessionInteraction(app: *App) session_host.Interaction {
        return @import("app/session_host.zig").interaction(app);
    }

    pub fn sessionUpdates(app: *App) inputs.Updates {
        return @import("app/session_commands.zig").updates(app);
    }

    pub fn sessionCommands(app: *App) @import("metacodes-base").app.session_commands.Commands {
        return @import("app/session_commands.zig").bind(app);
    }

    pub const CompactResult = @import("metacodes-base").app.session_commands.CompactResult;

    fn compactSaveWarning(outcome: transcript.FlushOutcome) ?[]const u8 {
        return switch (outcome) {
            .written => null,
            .meta_failed => |err| switch (err) {
                .no_space, .io_error => "compaction was not saved to disk yet; the disk may be full",
                inline else => |reason| "compaction was not saved to disk yet (" ++ @tagName(reason) ++ ")",
            },
            .failed => |err| switch (err) {
                .no_space, .io_error => "compaction was not saved to disk; the disk may be full",
                inline else => |reason| "compaction was not saved to disk (" ++ @tagName(reason) ++ ")",
            },
        };
    }

    /// 压缩上下文窗口(投影语义:原始消息不删,推进 boundary)。返回结构化结果供各 UI 渲染。
    /// U2 S1:抽出原 loop.zig /compact 与 web execCommand /compact 的**逐字重复**逻辑,两源共用。
    pub fn compactWindow(app: *App, threshold: usize) CompactResult {
        const before = app.conversation.activeMessages().len;
        const context_tokens = app.contextTokens();
        const dropped = if (context_tokens > threshold) app.conversation.compact(0) catch 0 else 0;
        const save_warning = if (dropped > 0) compactSaveWarning(app.saveTranscript()) else null;
        if (save_warning) |warning| {
            @import("metacodes-internal").util.log.warn("transcript", "{s}", .{warning});
        }
        const after = app.conversation.activeMessages().len;
        return .{
            .dropped = dropped,
            .before = before,
            .after = after,
            .context_tokens = context_tokens,
            .threshold = threshold,
            .save_warning = save_warning,
        };
    }

    /// Ctrl+X Ctrl+K:杀所有 running 后台任务,返回 killed 数。两期共用。
    pub fn killAllBackground(app: *App) usize {
        const jobs = if (app.jobs) |*j| j else return 0;
        return jobs.killAllForOwner(app.session_id);
    }

    /// 激活一个 skill 的权限态。先清旧的(如有),再装新的。
    /// 同时把 active_skill 指针挂到 permission_ctx,让 dispatch 时 decision.check 看到。
    pub fn activateSkill(
        app: *App,
        skill_name: []const u8,
        allowed_tools: []const []const u8,
        disallowed_tools: []const []const u8,
    ) !void {
        _ = skill_name;
        _ = allowed_tools;
        _ = disallowed_tools;
        // The CLI adapter owns the context-local projection. Keeping it there
        // lets fork siblings use distinct PermissionContext values without
        // turning App into a second mutable Skill runtime.
        try app.skill_runtime.projectCurrent(
            app.session_id,
            &app.permission_ctx,
        );
    }

    /// 清除激活态(loop.zig 在每条新 user message 进来时调用)。
    pub fn clearActiveSkill(app: *App) void {
        if (app.active_skill) |*as| {
            as.deinit();
            app.active_skill = null;
        }
        app.permission_ctx.active_skill = null;
        app.skill_runtime.clearContext(app.session_id);
    }

    /// Trampoline: ToolContext.activate_skill_fn 签名 — Skill 工具调用它把激活态通知到 App。
    pub fn activateSkillTrampoline(
        state: *anyopaque,
        skill_name: []const u8,
        allowed: []const []const u8,
        disallowed: []const []const u8,
    ) anyerror!void {
        const app: *App = @ptrCast(@alignCast(state));
        return app.activateSkill(skill_name, allowed, disallowed);
    }

    pub fn resetSessionToolState(app: *App) void {
        _ = app.cron_registry.clear();
    }

    /// 取 project_dir;不在 git repo 返空串(供 ${CLAUDE_PROJECT_DIR} 替换默认值)。
    pub fn project_dir_or_empty(app: *const App) []const u8 {
        return app.project_dir orelse "";
    }

    /// sandbox 配置指针(供 agent_loop opts 注入 ToolContext)。null = 未启用。
    pub fn sandboxPtr(app: *const App) ?*const @import("metacodes-internal").sandbox.config.SandboxSettings {
        if (app.sandbox_settings) |*s| return s;
        return null;
    }

    /// 后台 subagent registry 的**可变**指针(TUI 只读统计/快照用)。
    /// 关键:`|*aj|` 捕获的是 App 字段本身的地址(App 会话级稳定),不是值拷贝——
    /// 这样 snapshotJobs/runningCount 里 listLock 锁的是**真 registry 的 mutex**,
    /// 与后台线程注册新 job 时锁的是同一把,不会锁到栈副本(那是 race)。
    /// @constCast 去掉 const 是诚实的:快照只动 mutex 不改逻辑状态(同 sandboxPtr 理据)。
    pub fn agentJobsPtr(app: *const App) ?*@import("metacodes-internal").core.agent_job_registry.AgentJobRegistry {
        if (app.agent_jobs) |*aj| return @constCast(aj);
        return null;
    }

    /// The agent jobs this foreground shows and lets the user stop: its own
    /// plus those of the sessions it handed off with Ctrl+B. Borrows
    /// `handed_off_sessions`; use it within one registry call.
    pub fn agentJobScope(app: *const App) @import("metacodes-internal").core.agent_job_registry.SessionScope {
        return .{ .current = app.session_id, .handed_off = app.handed_off_sessions.items };
    }

    /// cwd 绝对路径(sandbox profile 工作目录),空串 = 未知(用 process cwd)。
    pub fn cwdAbs(app: *const App) []const u8 {
        return app.cwd_abs orelse "";
    }

    pub const RootRefresh = union(enum) {
        /// 目录还在(或本 App 没有记录根目录)。
        unchanged,
        /// 记录的路径不存在,进程 cwd 也给不出新名字:目录被删了。字符串保留原样;
        /// Bash 的 working_dir_unavailable 错误负责向模型说明。
        missing,
        /// 目录被改名了:进程 cwd 是内核句柄,改名后照样解析出新名字。已整体切到新路径
        /// (cwd_abs、project_dir、settings/permission match_ctx、系统提示词);值借自 cwd_abs。
        renamed: []const u8,
    };

    /// 每轮 run 装配前调一次。
    ///
    /// 事故 2026-09-22:agent 把自己的 cwd 改名后,记录的字符串失效,之后每次 Bash 都在
    /// 子进程里 chdir 失败,模型在 exit 127 里空转到 400 轮上限。子进程报告通道让那次失败
    /// 会说话;这里让根目录跟着改名走,失败根本不发生。
    ///
    /// 只在 App 里做:App 的 cwd_abs 就是从进程 cwd 拍的(init 与 teammate_process 两处),
    /// 所以"字符串失效而 getcwd() 成功且不同"= 同一个目录换了名字。嵌入宿主的 AgentSession
    /// 用 workspace.root,与进程 cwd 无关,不走这里。会话身份(transcript 目录、KG 项目目录)
    /// 不随之漂移:那是会话开始时的目录,改名不改变它是哪一次会话。
    pub fn refreshWorkspaceRoot(app: *App) RootRefresh {
        const current = app.cwd_abs orelse return .unchanged;
        var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
        if (current.len >= path_buf.len) return .unchanged;
        @memcpy(path_buf[0..current.len], current);
        path_buf[current.len] = 0;
        if (pfs.exists(@ptrCast(&path_buf))) return .unchanged;

        const resolved = @import("metacodes-internal").util.fs.getCwd(app.allocator) catch return .missing;
        if (std.mem.eql(u8, resolved, current)) {
            app.allocator.free(resolved);
            return .missing;
        }
        app.adoptWorkspaceRoot(resolved);
        return .{ .renamed = app.cwd_abs.? };
    }

    /// 把会话根切到 `resolved`(owned,接管所有权),并重建每个捕获过旧字符串的消费者。
    fn adoptWorkspaceRoot(app: *App, resolved: []u8) void {
        const log = @import("metacodes-internal").util.log;
        log.warn("workspace", "working directory renamed: {s} -> {s}", .{ app.cwdAbs(), resolved });
        // project_dir 沿 cwd 上溯 .git;旧值可能就在改名的目录下。
        if (app.project_dir) |old| app.retireWorkspaceString(old);
        app.project_dir = @import("metacodes-internal").util.path.findRepoRoot(app.allocator, resolved) catch null;
        const old_root = app.cwd_abs;
        app.cwd_abs = resolved;
        // permission match_ctx 借的是 cwd_abs 的切片,settings 的 project 层按 project_dir 找:
        // 与 addDirectory 同一套重建顺序(先 deinit 旧 settings,再 load)。load 失败时
        // match_ctx 仍指向旧串,下面无条件覆写,保证旧串释放后没有借用者。
        if (app.settings) |*s| s.deinit();
        app.settings = null;
        app.permission_ctx.settings = null;
        app.loadSettings() catch |err| {
            log.warn("workspace", "settings reload after working directory rename failed: {s}", .{@errorName(err)});
        };
        app.permission_ctx.match_ctx.cwd = resolved;
        app.permission_ctx.match_ctx.project_root = app.project_dir orelse resolved;
        // 系统提示词的环境段写死了 cwd;按新路径重建(与 /model 切换同一 builder)。
        if (app.buildSystemPrompt(resolved)) |sp| {
            if (app.system_prompt) |old| app.retireWorkspaceString(old);
            app.system_prompt = sp;
        } else |err| {
            log.warn("workspace", "system prompt rebuild after working directory rename failed: {s}", .{@errorName(err)});
        }
        if (old_root) |old| app.retireWorkspaceString(old);
        app.root_missing_warned = false;
    }

    /// 旧串退役:借用者(其它线程的 `cwdAbs()` 读、正在跑的 run 的 ToolContext)可能还拿着它,
    /// 所以只登记、不释放;记账本身 OOM 就任它泄漏——一个串泄漏比借用者悬垂强。
    fn retireWorkspaceString(app: *App, s: []u8) void {
        app.retired_workspace_strings.append(app.allocator, s) catch {};
    }

    /// HOME(sandbox ~/ 展开)。可移植:POSIX=$HOME,Windows=$USERPROFILE 回退(见 platform/paths.zig)。
    pub fn homeDir(app: *const App) []const u8 {
        _ = app;
        return platform_paths.homeDir() orelse "";
    }

    /// This install's state root (util/state_root.zig); "" when unresolvable,
    /// which every consumer already treats like a missing $HOME.
    pub fn stateRoot(app: *const App) []const u8 {
        return app.config.state_root;
    }

    pub fn sessionsRoot(app: *const App) []const u8 {
        return if (app.config.sessions_root.len > 0) app.config.sessions_root else app.config.state_root;
    }

    /// The configured System-One advisor, if any (address-stable for the App's lifetime).
    pub fn jevAdvisor(app: *App) ?*@import("metacodes-internal").jev.advisor.Advisor {
        const runtime = app.jev orelse return null;
        return &runtime.advisor;
    }

    /// EnterWorktree: the tool has moved the process into `wt_path` (absolute);
    /// record where it came from and make the worktree the session's working
    /// root. The stack is the App's: the paths the tool passes live in its
    /// per-call arena, gone when the call returns.
    pub fn worktreePushTrampoline(state: *anyopaque, wt_path: []const u8, original_cwd: []const u8) anyerror!void {
        const app: *App = @ptrCast(@alignCast(state));
        const worktree_path = try app.allocator.dupe(u8, wt_path);
        errdefer app.allocator.free(worktree_path);
        const original = try app.allocator.dupe(u8, original_cwd);
        errdefer app.allocator.free(original);
        try app.worktree_stack.append(app.allocator, .{ .worktree_path = worktree_path, .original_cwd = original });
        errdefer _ = app.worktree_stack.pop();
        try app.switchWorkingRoot(worktree_path, true);
    }

    /// ExitWorktree: make the top entry's original directory the working root
    /// again and hand the caller a copy of the entry in `allocator`. Nothing
    /// changes unless all of that succeeds. Null when not in a worktree.
    pub fn worktreePopTrampoline(state: *anyopaque, allocator: std.mem.Allocator) anyerror!?WorktreeEntry {
        const app: *App = @ptrCast(@alignCast(state));
        const top = if (app.worktree_stack.items.len > 0) app.worktree_stack.items[app.worktree_stack.items.len - 1] else return null;
        const copy = WorktreeEntry{
            .worktree_path = try allocator.dupe(u8, top.worktree_path),
            .original_cwd = try allocator.dupe(u8, top.original_cwd),
        };
        errdefer {
            allocator.free(copy.worktree_path);
            allocator.free(copy.original_cwd);
        }
        try app.switchWorkingRoot(top.original_cwd, app.worktree_stack.items.len > 1);
        _ = app.worktree_stack.pop();
        app.allocator.free(top.worktree_path);
        app.allocator.free(top.original_cwd);
        return copy;
    }

    /// The working root tools start each call from (`HostServices.workingRoot`).
    fn workingRootTrampoline(state: *anyopaque) []const u8 {
        const app: *App = @ptrCast(@alignCast(state));
        return app.cwdAbs();
    }

    /// Moves the session's working root to `path` (absolute) for EnterWorktree /
    /// ExitWorktree. Like `adoptWorkspaceRoot`, the old strings are retired, never
    /// freed: the running Run and other threads may still hold them. Unlike it,
    /// settings are not reloaded: a Run in flight borrows them (reloading frees
    /// what it holds), and a worktree branch's own `.metacodes/settings.json`
    /// must not widen the session's permissions behind its back. The session
    /// identity (transcript, KG project, memory) stays where the session began.
    fn switchWorkingRoot(app: *App, path: []const u8, in_worktree: bool) !void {
        const owned = try app.allocator.dupe(u8, path);
        const old_root = app.cwd_abs;
        app.cwd_abs = owned;
        app.permission_ctx.match_ctx.cwd = owned;
        // A worktree is a checkout of its own: edits anywhere in it are in the
        // working directory. Back home, the repository root applies again.
        app.permission_ctx.match_ctx.project_root = if (in_worktree) owned else app.project_dir orelse owned;
        // The prompt's environment names the working directory; the next Run
        // sees the new one (this Run keeps the prompt it was sent with).
        if (app.buildSystemPrompt(owned)) |sp| {
            if (app.system_prompt) |old| app.retireWorkspaceString(old);
            app.system_prompt = sp;
        } else |err| {
            @import("metacodes-internal").util.log.warn("workspace", "system prompt rebuild after a worktree switch failed: {s}", .{@errorName(err)});
        }
        if (old_root) |old| app.retireWorkspaceString(old);
        app.root_missing_warned = false;
    }

    fn retireQuiescentWorkspaceString(app: *App, s: []u8) void {
        app.retired_workspace_strings.append(app.allocator, s) catch app.allocator.free(s);
    }

    pub fn enterTeammateWorktree(app: *App, cwd: ?[]u8, project_dir: ?[]u8) !void {
        if (cwd) |target_cwd| {
            app.rebuildAdditionalDirsFor(platform_paths.homeDir(), target_cwd) catch |err| {
                @import("metacodes-internal").util.log.warn("permission", "additionalDirectories resolve after entering the teammate worktree failed: {s}", .{@errorName(err)});
            };
            if (app.snapshot_cache) |*cache| cache.setDirs(app.additionalDirs());
            app.permission_ctx.match_ctx.additional_dirs = app.additionalDirs();
            if (app.sandbox_settings) |*sb| {
                try sb.settleDenyRead(target_cwd, app.homeDir(), sb.deny_read);
                try @import("metacodes-internal").sandbox.exec.noteWritable(sb, target_cwd, app.homeDir(), app.additionalDirs());
            }
        }
        const old_cwd = app.cwd_abs;
        const old_project_dir = app.project_dir;
        if (cwd) |owned| {
            app.cwd_abs = owned;
            app.project_dir = project_dir;
        } else if (project_dir) |owned| {
            app.project_dir = owned;
        }
        app.permission_ctx.match_ctx.cwd = app.cwdAbs();
        app.permission_ctx.match_ctx.project_root = app.project_dir orelse app.cwdAbs();
        app.permission_ctx.match_ctx.additional_dirs = app.additionalDirs();
        if (cwd) |owned| {
            if (app.lsp_service) |svc| {
                svc.setCwd(owned) catch |err| {
                    @import("metacodes-internal").util.log.warn("lsp", "root update after entering the teammate worktree failed: {s}", .{@errorName(err)});
                };
            }
            if (old_cwd) |old| app.retireQuiescentWorkspaceString(old);
            app.root_missing_warned = false;
        }
        if (cwd != null or project_dir != null) {
            app.rebindMcpForWorkingRoot();
            const rebuilt = app.buildUserContext();
            if (app.user_context) |old| app.retireQuiescentWorkspaceString(old);
            app.user_context = rebuilt;
            if (old_project_dir) |old| app.retireQuiescentWorkspaceString(old);
        }
    }

    /// L5:把 App 提供给工具的宿主能力(Skill 激活 / Worktree push-pop 与
    /// 当前工作根)聚合成一个 HostServices——一个 ctx(=app)+ 若干 trampoline。
    pub fn backgroundSessionServices(app: *App) tools_mod.HostServices {
        return app.hostServices().withoutWorktree();
    }

    pub fn hostServices(app: *App) tools_mod.HostServices {
        return .{
            .ctx = @ptrCast(app),
            .activateSkillFn = &activateSkillTrampoline,
            .worktreePushFn = &worktreePushTrampoline,
            .worktreePopFn = &worktreePopTrampoline,
            .workingRootFn = &workingRootTrampoline,
        };
    }

    /// 加载 5 层 settings(managed/cli/project local+shared/user)+ CLI inline 规则,
    /// 挂到 permission_ctx.settings,并填 match_ctx(cwd/project_root/home)。
    fn loadSettings(app: *App) !void {
        const loader = @import("metacodes-internal").permission.loader;
        const home: ?[]const u8 = @import("metacodes-internal").platform.paths.homeDir();

        const ms = try loader.load(app.allocator, .{
            .managed = app.config.managed_settings_path,
            .cli = app.config.settings_path,
            .project_root = app.project_dir,
            .home = home,
            .cli_allow = app.config.allowed_tools,
            .cli_deny = app.config.disallowed_tools,
            .cli_dirs = app.config.add_dirs,
        });
        app.settings = ms;
        app.permission_ctx.settings = &app.settings.?;
        // additionalDirectories:收集全层 + 解析为绝对路径(owned)。旧列表先 free
        // (addDirectory 重载路径)。失败不致命:降级为空集(add-dir 语义静默失效比崩溃好,
        // 但 warn 出来)。
        app.rebuildAdditionalDirs(home) catch |e| {
            @import("metacodes-internal").util.log.warn("permission", "additionalDirectories resolve failed: {s}", .{@errorName(e)});
        };
        app.permission_ctx.match_ctx = .{
            .cwd = app.cwd_abs orelse "",
            .project_root = app.project_dir orelse (app.cwd_abs orelse ""),
            .home = home orelse "",
            .additional_dirs = app.additionalDirs(),
            // B1:路径规则匹配前 canonicalize(unescape + 折叠 ..)需要 allocator。
            .alloc = app.allocator,
        };
        @import("metacodes-internal").util.log.info("permission", "settings loaded: {d} layer(s)", .{app.settings.?.layers.len});

        // disableBypassPermissionsMode / disableAutoMode 强制:若 settings 禁用了某模式
        // 而当前正处于该模式,降级到 default + 警告(对齐官方:这两个开关是硬约束)。
        // U2 S2:读走 permMode()(单一源),降级只写 ctx。init 时 ctx 已由 createContext 播种。
        const canon = @import("metacodes-internal").permission.mode.canonical(app.permMode());
        if (!app.settings.?.allowsMode(canon)) {
            @import("metacodes-internal").util.log.warn("permission", "{s} → downgraded to default", .{@import("metacodes-internal").permission.mode.disabledReason(canon)});
            app.permission_ctx.setMode(.default);
        }

        // 解析 sandbox 段(project shared + user;managed/cli 罕见配沙箱,本期跳过)
        app.loadSandboxConfig(home) catch |e| {
            @import("metacodes-internal").util.log.debug("sandbox", "no sandbox config: {s}", .{@errorName(e)});
        };

        // 解析 hooks 段(同样从 project/user settings 收集 PreToolUse)
        app.loadHooks(home) catch |e| {
            @import("metacodes-internal").util.log.debug("hook", "no hooks: {s}", .{@errorName(e)});
        };
    }

    /// 重建 additional_dirs_abs:settings 全层 additionalDirectories → 绝对路径 owned 列表。
    /// 解析逻辑在可测 seam settings.resolveAdditionalDirs(L2 组件测试直驱)。
    fn rebuildAdditionalDirs(app: *App, home: ?[]const u8) !void {
        return app.rebuildAdditionalDirsFor(home, app.cwd_abs orelse "");
    }

    fn rebuildAdditionalDirsFor(app: *App, home: ?[]const u8, cwd: []const u8) !void {
        app.freeAdditionalDirs();
        if (app.settings == null) return;
        const raw = try app.settings.?.collectAdditionalDirs(app.allocator);
        defer app.allocator.free(raw); // 元素 borrow settings,不 free
        if (raw.len == 0) return;
        const settings_mod = @import("metacodes-internal").permission.settings;
        app.additional_dirs_abs = try settings_mod.resolveAdditionalDirs(
            app.allocator,
            raw,
            cwd,
            home orelse "",
        );
    }

    fn freeAdditionalDirs(app: *App) void {
        if (app.additional_dirs_abs) |dirs| {
            for (dirs) |d| app.allocator.free(d);
            app.allocator.free(dirs);
            app.additional_dirs_abs = null;
        }
    }

    /// 额外工作目录(绝对路径)。供 agent_loop Options / ToolContext 透传。
    pub fn additionalDirs(app: *const App) []const []const u8 {
        return app.additional_dirs_abs orelse &.{};
    }

    /// Configuration that loaded with problems, counted by the command that
    /// lists the details. The startup banner and `/doctor` show the counts, so
    /// a broken hook, Skill or agent file is noticed without knowing where to
    /// look: a malformed one does not fail, it is skipped or silently degraded.
    pub fn configProblems(app: *const App) reports.Problems {
        var problems = reports.Problems{};
        if (app.hook_diagnostics) |*diag| problems.hooks = diag.items().len;
        if (app.skill_runtime.currentSnapshot()) |snapshot| {
            problems.skills = snapshot.issues.len + snapshot.skipped_sources.len;
            for (snapshot.skills) |record| problems.skills += @intFromBool(record.definition.hasDefinitionProblem());
        }
        problems.agents = app.agents.load_failures.items.len + app.agents.missingDescriptionCount();
        return problems;
    }

    pub fn configReport(app: *const App, arena: std.mem.Allocator, section: reports.Section) error{OutOfMemory}!reports.Report {
        return @import("app/config_reports.zig").read(app, arena, section);
    }

    pub fn doctorReport(app: *App) reports.Doctor {
        return .{
            .problems = app.configProblems(),
            .transcript = app.sessionDir() != null,
            .background_jobs = app.jobs != null,
            .permission_rules = if (app.rule_set) |rules| rules.rules.items.len else 0,
        };
    }

    pub fn banner(app: *const App, buffer: []u8) reports.Banner {
        return .{
            .problems = app.configProblems(),
            .model_line = app.bannerModelLine(buffer),
            .cwd = app.cwdAbs(),
            .kg_unavailable = app.kgUnavailableReason(),
        };
    }

    pub fn subscribeConfigEvents(app: *App, sink: ?@import("metacodes-internal").core.protocol.ui_event.ConfigEventSink) void {
        app.config_event_sink = sink;
        app.permission_ctx.event_sink = sink;
    }

    /// **配置变更事件 sink 装配(U4)**:driver(TUI/web)在 session 装配时调。同步设 App 的
    /// sink(model/dirs/reasoning emit)+ permission_ctx.event_sink(mode emit),两者一致。
    /// null 清除(deinit / 无 UI)。
    pub fn setConfigEventSink(app: *App, sink: ?@import("metacodes-internal").core.protocol.ui_event.ConfigEventSink) void {
        app.subscribeConfigEvents(sink);
        // U5 B1:装配 sink 时 seed slice-safe 缓存(首个 emit 前 /state 也有值可读)。
        if (sink != null) {
            if (app.snapshot_cache == null) app.snapshot_cache = .{ .allocator = app.allocator };
            app.snapshot_cache.?.setModel(app.activeModel());
            app.snapshot_cache.?.setDirs(app.additionalDirs());
        }
    }

    /// 内部:向 config 事件 sink emit 一条(有 sink 才发)。model/dirs/reasoning 单写侧调。
    /// **U5 B1:refresh 骑 emit**——slice 轴(model/dirs)顺手刷 snapshot_cache(emit⟺refresh 一个
    /// 不变式,不手工 per-mutation refresh,零枚举债)。
    fn emitConfig(app: *App, ev: @import("metacodes-internal").core.protocol.ui_event.ConfigChange) void {
        if (app.snapshot_cache) |*c| switch (ev) {
            .model => |m| c.setModel(m),
            .dirs => c.setDirs(app.additionalDirs()), // dirs 全量刷(ev.dirs 只是新增项)
            else => {}, // mode/reasoning 标量不进 cache
        };
        if (app.config_event_sink) |s| s.emit(ev);
    }

    /// **U5 B1:/state(HTTP 线程)安全读 UAF-critical slice**。锁内 dup 出 model+dirs(caller free)。
    /// driver 的 free+reassign 被 cache mutex 挡 → 无 torn read/UAF。无 cache(未装 sink)→ 直读
    /// (单线程/无 HTTP 竞争)。
    pub fn snapshotSlices(app: *App, alloc: std.mem.Allocator) !SnapshotSlices {
        if (app.snapshot_cache) |*c| return c.readOwned(alloc);
        // 无 cache:直读(单线程场景,无竞争)
        const m = try alloc.dupe(u8, app.activeModel());
        errdefer alloc.free(m);
        const src = app.additionalDirs();
        var d = try alloc.alloc([]u8, src.len);
        var n: usize = 0;
        errdefer {
            for (d[0..n]) |x| alloc.free(x);
            alloc.free(d);
        }
        for (src) |s| {
            d[n] = try alloc.dupe(u8, s);
            n += 1;
        }
        return .{ .model = m, .dirs = d };
    }

    /// 收集 project + user settings 的 hooks(5 类事件),**跨层合并**成一个 HookSet(不再首个覆盖)。
    /// 合并语义:各层 matcher entry 全部并入(project 与 user 的 hook 并存,org 全局 hook 不被项目覆盖)。
    /// 坏配置照旧跳过,但每处跳过记进 `hook_diagnostics`(整份替换:reload 时反映文件现状),
    /// 再按 warn 打日志。`.claude/settings.local.json` 与 `--settings` 不读 hook,其中写了
    /// `hooks` 也报告,而不是静默不生效。
    fn loadHooks(app: *App, home: ?[]const u8) !void {
        const log = @import("metacodes-internal").util.log;
        const unread: []const []const u8 = if (app.config.settings_path) |path| &.{path} else &.{};
        var loaded = try @import("metacodes-internal").permission.hook_files.loadWith(app.allocator, app.project_dir, home, unread);
        for (loaded.diagnostics.items()) |problem| {
            log.warn("hook", "{s}{s}{s}: {s}", .{
                problem.source,
                if (problem.location.len != 0) " " else "",
                problem.location,
                problem.message,
            });
        }
        if (app.hook_diagnostics) |*old| old.deinit();
        app.hook_diagnostics = loaded.diagnostics;

        if (loaded.set.isEmpty()) {
            loaded.set.deinit();
            return;
        }
        app.hooks = loaded.set;
        app.permission_ctx.hooks = &app.hooks.?;
        log.info("hook", "loaded hooks: Pre={d} Post={d} Stop={d} PreCompact={d} PostCompact={d} (merged across layers)", .{ app.hooks.?.pre_tool_use.len, app.hooks.?.post_tool_use.len, app.hooks.?.stop.len, app.hooks.?.pre_compact.len, app.hooks.?.post_compact.len });
    }

    /// 读 project/.claude/settings.json + ~/.claude/settings.json 的 sandbox 段,
    /// 取第一个 enabled 的(简化:不跨层合并 filesystem 数组,本期足够)。
    fn loadSandboxConfig(app: *App, home: ?[]const u8) !void {
        const found = (try @import("sandbox_settings.zig").turnedOn(app.allocator, .{ .flag = app.config.settings_path, .project_dir = app.project_dir, .home = home })) orelse return;
        defer app.allocator.free(found.path);
        const sandbox_exec = @import("metacodes-internal").sandbox.exec;
        var sb = found.settings;
        errdefer sb.deinit();
        var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
        const root = if (app.cwdAbs().len > 0) app.cwdAbs() else pfs.getCwd(&cwd_buf) orelse "/";
        try sb.settleDenyRead(root, home orelse "", if (app.sandbox_settings) |before| before.deny_read else &.{});
        try sandbox_exec.noteWritable(&sb, root, home orelse "", app.additionalDirs());
        app.sandbox_settings = sb;
        // 权限链与 Bash 工具看同一份设置:autoAllowBashIfSandboxed 只放行
        // sandbox_exec.plan 判为 .sandboxed 的调用(不再凭"设置开着"放行)。
        app.permission_ctx.sandbox = app.sandboxPtr();
        @import("metacodes-internal").util.log.info("sandbox", "enabled (from {s})", .{found.path});
        if (sandbox_exec.presence(app.sandboxPtr()) == .unavailable)
            @import("metacodes-internal").util.log.warn("sandbox", "{s}: {s}", .{ found.path, if (sandbox_exec.runsWithoutSandbox(app.sandboxPtr())) sandbox_exec.missingSandboxNotice() else sandbox_exec.refusedRunNotice() });
    }

    /// 运行时追加一个 additionalDirectory(/add-dir 命令),重建 settings 使其立即生效。
    /// dir 开头的 ~ 按 HOME 展开,其余按工作目录解析成绝对路径,须是已存在的目录,再复制进 config.add_dirs(\x00 分隔累加),旧 settings deinit 后重 load。
    pub fn addDirectory(app: *App, dir: []const u8) !void {
        const home = app.homeDir();
        const cwd = app.cwdAbs();
        const home_tail: ?[]const u8 = if (home.len > 0 and (std.mem.eql(u8, dir, "~") or std.mem.startsWith(u8, dir, "~/")))
            std.mem.trimStart(u8, dir[1..], "/")
        else
            null;
        const absolute = std.fs.path.isAbsolute(dir);
        if (home_tail == null and !absolute and cwd.len == 0) return error.NoWorkingDirectory;
        const resolved = try std.fs.path.resolve(app.allocator, if (home_tail) |tail|
            (if (tail.len == 0) &.{home} else &.{ home, tail })
        else if (absolute)
            &.{dir}
        else
            &.{ cwd, dir });
        defer app.allocator.free(resolved);
        const resolved_z = try app.allocator.dupeZ(u8, resolved);
        defer app.allocator.free(resolved_z);
        if (!pfs.exists(resolved_z.ptr)) return error.FileNotFound;
        if (pfs.isExistingNonDir(resolved_z.ptr)) return error.NotDir;
        const new_list = if (app.config.add_dirs) |p|
            try std.fmt.allocPrint(app.allocator, "{s}\x00{s}", .{ p, resolved })
        else
            try app.allocator.dupe(u8, resolved);
        // 旧 add_dirs 若是 arena 分配则不 free(parseArgs 用 arena);这里统一不 free 旧值,
        // 改为只更新指针。new_list 用 app.allocator,deinit 时不单独释放(随 arena/进程结束)。
        app.config.add_dirs = new_list;

        // 重建 settings
        if (app.settings) |*s| s.deinit();
        app.settings = null;
        app.permission_ctx.settings = null;
        try app.loadSettings();
        // U4:dirs 单写侧 emit(resolved 是本函数的瞬态值,sink 跨线程留存须 dup——见 ConfigEventSink 契约)。
        app.emitConfig(.{ .dirs = resolved });
    }

    /// 从 <state root>/config.json 读 permission_rules 数组。失败仅 log，不影响启动。
    /// 同时把加载的 rule_set 绑到 permission_ctx.rules。
    fn loadPermissionRules(app: *App) !void {
        const state_dir = app.stateRoot();
        if (state_dir.len == 0) return error.NoHome;
        var pbuf: [std.fs.max_path_bytes + 1]u8 = undefined;
        const path = try std.fmt.bufPrint(&pbuf, "{s}/config.json\x00", .{state_dir});
        const fd = pfs.open(@ptrCast(path.ptr), .{ .ACCMODE = .RDONLY }, @as(std.c.mode_t, 0));
        if (fd < 0) return error.NotFound;
        defer _ = pfs.close(fd);

        var all = std.ArrayList(u8).empty;
        defer all.deinit(app.allocator);
        var buf: [4096]u8 = undefined;
        while (true) {
            const n = pfs.read(fd, buf[0..buf.len]);
            if (n <= 0) break;
            try all.appendSlice(app.allocator, buf[0..@intCast(n)]);
        }

        var parsed = try json_depth.parseFromSlice(std.json.Value, app.allocator, all.items, .{});
        defer parsed.deinit();
        const root = parsed.value;
        if (root != .object) return;

        const rules_v = root.object.get("permission_rules") orelse return;
        if (rules_v != .array) return;

        var rs = permission_mod.RuleSet.init(app.allocator);
        errdefer rs.deinit();

        for (rules_v.array.items) |rv| {
            if (rv != .object) continue;
            const match_v = rv.object.get("match") orelse continue;
            const dec_v = rv.object.get("decision") orelse continue;
            if (match_v != .object or dec_v != .string) continue;

            const tool_v = match_v.object.get("tool") orelse continue;
            if (tool_v != .string) continue;

            const d: permission_mod.PermissionResult = if (std.mem.eql(u8, dec_v.string, "allow"))
                .allow
            else if (std.mem.eql(u8, dec_v.string, "deny"))
                .deny
            else if (std.mem.eql(u8, dec_v.string, "ask"))
                .ask
            else
                continue;

            const cmd_prefix = if (match_v.object.get("command_prefix")) |v|
                (if (v == .string) try app.allocator.dupe(u8, v.string) else null)
            else
                null;
            const path_glob = if (match_v.object.get("path_glob")) |v|
                (if (v == .string) try app.allocator.dupe(u8, v.string) else null)
            else
                null;

            try rs.append(.{
                .tool = try app.allocator.dupe(u8, tool_v.string),
                .command_prefix = cmd_prefix,
                .path_glob = path_glob,
                .decision = d,
            });
        }

        app.rule_set = rs;
        app.permission_ctx.rules = &app.rule_set.?;
        @import("metacodes-internal").util.log.info("permission", "loaded {d} rule(s) from config", .{app.rule_set.?.rules.items.len});
    }

    /// Start connecting every MCP server the configuration sources declare
    /// (mcp/config.zig: metacodes' own `<state root>/config.json`, Claude
    /// Code's and Codex's), each on a worker thread bounded by its startup
    /// timeout. Nothing is registered here: `publishMcpServers` does that on
    /// this thread once every server has reported. Failures are recorded per
    /// server (`mcp_report`, `/mcp`) and never stop the App.
    fn defersMcpStartupToTeammateWorktree(app: *const App) bool {
        return @import("builtin").os.tag != .windows and
            !app.config.dump_prompt and
            !app.config.dump_plugins and
            app.config.teammate_name.len > 0 and
            app.config.teammate_cwd.len > 0;
    }

    fn beginMcpStartup(app: *App) void {
        if (app.config.mcp_connect == .disabled) return;
        const log = @import("metacodes-internal").util.log;
        const arena_state = app.allocator.create(std.heap.ArenaAllocator) catch |err| {
            log.warn("mcp", "no servers connected: {s}", .{@errorName(err)});
            return;
        };
        arena_state.* = std.heap.ArenaAllocator.init(app.allocator);
        if (app.mcp_arena) |previous| {
            app.mcp_hot_arenas.append(app.allocator, previous) catch {
                previous.deinit();
                app.allocator.destroy(previous);
            };
        }
        app.mcp_arena = arena_state;
        const startup = mcp_startup.Startup.begin(arena_state.allocator(), &app.mcp_status, .{
            .io = app.io,
            .state_root = app.stateRoot(),
            .home = app.homeDir(),
            .cwd = app.cwdAbs(),
            .workspace_root = app.project_dir_or_empty(),
            .codex_home = @import("metacodes-internal").platform.paths.codexHomeEnv() orelse "",
        }) catch |err| {
            log.debug("mcp", "no servers connected: {s}", .{@errorName(err)});
            return;
        };
        app.tool_surface = .{ .connecting = startup };
    }

    /// Whether `init` leaves the join to the interactive REPL: TinyKG is
    /// still coming up, or `mcp_connect = .first_request` with at least one
    /// server to wait for; otherwise `init` builds everything as before.
    fn mcpJoinDeferred(app: *const App) bool {
        if (app.kg_startup != null) return true;
        if (app.config.mcp_connect != .first_request) return false;
        return switch (app.tool_surface) {
            .connecting => |startup| startup.jobs.len != 0,
            .ready, .unbuilt => false,
        };
    }

    /// True once the provider-visible tool surface is built.
    pub fn toolSurfaceReady(app: *const App) bool {
        return app.tool_surface == .ready;
    }

    pub fn startupSettled(app: *const App) bool {
        return app.mcpStartupSettled() and app.kgStartupSettled();
    }

    /// Every MCP server has reported, so `publishMcpServers` will not block
    /// (the workers may still be exiting). True when nothing is connecting.
    pub fn mcpStartupSettled(app: *const App) bool {
        const initial = switch (app.tool_surface) {
            .connecting => |startup| startup.settled(),
            .ready, .unbuilt => true,
        };
        const hot = if (app.mcp_hot) |startup| startup.settled() else true;
        return initial and hot;
    }

    /// Join the MCP startup (blocking until every server has reported) and
    /// the TinyKG startup, register the connected servers' tools, adopt the
    /// TinyKG outcome and build the tool surface:
    /// `tool_defs`, `enabled_tool_names` and the system prompt. Idempotent.
    /// The one thread that owns the App calls it, with no Run in flight:
    /// `init` for every frontend but the interactive REPL, which calls it
    /// before it assembles its first request. Callers that must stay
    /// responsive wait for `startupSettled` first.
    pub fn publishMcpServers(app: *App) !void {
        switch (app.tool_surface) {
            .ready => return app.publishHotMcp(),
            .connecting => |startup| {
                startup.join();
                app.tool_surface = .unbuilt;
                app.registerMcpOutcomes(startup);
                app.adoptMcpConfiguration(startup.sources, startup.servers, startup.problems) catch |err| {
                    @import("metacodes-internal").util.log.warn("mcp", "configuration changes during this session will not be picked up: {s}", .{@errorName(err)});
                };
            },
            .unbuilt => {},
        }
        app.joinKgStartup();
        try app.buildToolSurface();
        app.tool_surface = .ready;
        app.mcp_status.published.store(true, .release);
    }

    /// Stop an MCP startup nobody published (teardown): the connects still in
    /// flight are interrupted and the clients that did connect are closed.
    fn cancelMcpStartup(app: *App) void {
        switch (app.tool_surface) {
            .connecting => |startup| {
                startup.cancelAndJoin();
                app.tool_surface = .unbuilt;
            },
            .ready, .unbuilt => {},
        }
    }

    pub fn beginMcpReconnect(app: *App, target: McpReconnectTarget) McpReconnectError!McpReconnectStart {
        if (app.config.mcp_connect == .disabled) return error.McpDisabled;
        if (app.tool_surface == .connecting or app.mcp_hot != null) return error.McpStartupInProgress;
        var scratch = std.heap.ArenaAllocator.init(app.allocator);
        defer scratch.deinit();
        const sa = scratch.allocator();
        const environment = try mcp_config_mod.Environment.fromProcess(sa);
        const resolved = try mcp_config_mod.load(sa, mcp_startup.Startup.loadInputs(app.mcpStartupInputs(), environment));
        var selected: std.ArrayList(mcp_config_mod.Server) = .empty;
        switch (target) {
            .server => |name| {
                for (resolved.servers) |server| {
                    if (std.mem.eql(u8, server.name, name)) try selected.append(sa, server);
                }
                if (selected.items.len == 0) {
                    for (resolved.pending) |pending| if (std.mem.eql(u8, pending.name, name))
                        return .{ .not_configured = if (pending.reason == .needs_approval) .awaiting_approval else .rejected };
                    for (resolved.disabled) |disabled| if (std.mem.eql(u8, disabled, name))
                        return .{ .not_configured = .disabled };
                    return .{ .not_configured = .unknown };
                }
            },
            .unconnected => for (resolved.servers) |server| {
                if (!app.mcpServerConnected(server.name)) try selected.append(sa, server);
            },
        }
        try app.applyMcpConfiguration(resolved, selected.items);
        if (app.mcp_hot == null or selected.items.len == 0) return .all_connected;
        const names = try app.mcpArena().alloc([]const u8, selected.items.len);
        for (selected.items, names) |server, *name| name.* = try app.mcpArena().dupe(u8, server.name);
        return .{ .connecting = names };
    }

    pub fn cancelMcpReconnect(app: *App) !void {
        const startup = app.mcp_hot orelse return;
        startup.cancelAndJoin();
        try app.publishHotMcp();
    }

    fn mcpArena(app: *App) std.mem.Allocator {
        if (app.mcp_arena == null) {
            const created = app.allocator.create(std.heap.ArenaAllocator) catch @panic("OOM");
            created.* = std.heap.ArenaAllocator.init(app.allocator);
            app.mcp_arena = created;
        }
        return app.mcp_arena.?.allocator();
    }

    fn mcpStartupInputs(app: *const App) mcp_startup.Startup.Inputs {
        return .{
            .io = app.io,
            .state_root = app.stateRoot(),
            .home = app.homeDir(),
            .cwd = app.cwdAbs(),
            .workspace_root = app.project_dir_or_empty(),
            .codex_home = @import("metacodes-internal").platform.paths.codexHomeEnv() orelse "",
        };
    }

    fn mcpServerConnected(app: *const App, name: []const u8) bool {
        for (app.mcp_sessions.items) |entry| {
            if (std.mem.eql(u8, entry.name, name)) return true;
        }
        return false;
    }

    fn retireMcpServer(app: *App, name: []const u8) void {
        _ = app.dyn_registry.retireMcpServer(name);
        _ = app.mcp_session_configs.remove(name);
        for (app.mcp_sessions.items, 0..) |entry, index| {
            if (!std.mem.eql(u8, entry.name, name)) continue;
            entry.client.retireShared();
            app.mcp_retired.append(app.allocator, entry) catch return;
            _ = app.mcp_sessions.orderedRemove(index);
            return;
        }
    }

    fn rebindMcpForWorkingRoot(app: *App) void {
        const log = @import("metacodes-internal").util.log;
        app.cancelMcpStartup();
        if (app.mcp_hot) |startup| {
            startup.cancelAndJoin();
            app.mcp_hot = null;
        }
        for (app.mcp_relists.items) |relist| {
            relist.cancel.abort(.user_interrupt);
            relist.destroy();
        }
        app.mcp_relists.clearRetainingCapacity();
        while (app.mcp_sessions.pop()) |owned_entry| {
            var entry = owned_entry;
            _ = app.dyn_registry.retireMcpServer(entry.name);
            entry.client.retireShared();
            app.mcp_retired.append(app.allocator, entry) catch {
                entry.session.deinit();
                entry.client.close();
                app.allocator.destroy(entry.client);
                app.allocator.free(entry.name);
            };
        }
        app.mcp_session_configs.clearRetainingCapacity();
        if (app.mcp_watch) |*watch| watch.deinit();
        app.mcp_watch = null;
        app.mcp_watch_dirty = false;
        app.mcp_reload_blocked = false;
        app.mcp_known_mutex.lock();
        freeStringKeys(app.allocator, &app.mcp_known);
        app.mcp_known_mutex.unlock();
        {
            var it = app.mcp_logins_tried.keyIterator();
            while (it.next()) |key| app.allocator.free(key.*);
            app.mcp_logins_tried.clearRetainingCapacity();
        }
        freeStringList(app.allocator, &app.mcp_bad_sources);
        app.clearMcpEvents();
        app.mcp_report = .{};
        app.mcp_unavailable = &.{};
        app.mcp_status.reset();
        app.tool_surface = .unbuilt;
        if (app.config.mcp_connect != .disabled) {
            app.beginMcpStartup();
        }
        if (app.mcpJoinDeferred()) {
            app.buildToolSurface() catch |err| {
                log.warn("mcp", "tool surface rebuild after entering the teammate worktree failed: {s}", .{@errorName(err)});
            };
        } else {
            app.publishMcpServers() catch |err| {
                log.warn("mcp", "server startup after entering the teammate worktree failed: {s}", .{@errorName(err)});
            };
        }
    }

    pub fn toolChangesHook(app: *App) ?tool_changes_mod.Hook {
        if (app.config.mcp_connect == .disabled) return null;
        return .{ .ctx = app, .refresh_fn = refreshToolChanges };
    }

    fn refreshToolChanges(raw: *anyopaque, allocator: std.mem.Allocator, abort: ?*const AbortSignal) tool_changes_mod.Refresh {
        const app: *App = @ptrCast(@alignCast(raw));
        if (!app.toolSurfaceReady()) return .{};
        const defs_before = app.tool_defs;
        const unavailable_before = app.mcp_unavailable;
        const skills_before = app.currentSkills();
        app.pollSkillChanges();
        app.pollMcpChanges(abort);
        var changed: std.ArrayList([]const u8) = .empty;
        for (app.skill_changed.items) |name| {
            const copy = allocator.dupe(u8, name) catch break;
            changed.append(allocator, copy) catch {
                allocator.free(copy);
                break;
            };
        }
        app.clearSkillChanged();
        var events: std.ArrayList([]const u8) = .empty;
        for (app.mcp_events.items) |line| {
            const copy = allocator.dupe(u8, line) catch break;
            events.append(allocator, copy) catch {
                allocator.free(copy);
                break;
            };
        }
        app.clearMcpEvents();
        return .{
            .tool_defs = if (app.tool_defs.ptr != defs_before.ptr or app.tool_defs.len != defs_before.len) app.tool_defs else null,
            .unavailable = if (app.mcp_unavailable.ptr != unavailable_before.ptr) app.mcp_unavailable else null,
            .events = events.toOwnedSlice(allocator) catch blk: {
                for (events.items) |line| allocator.free(line);
                events.deinit(allocator);
                break :blk &.{};
            },
            .skills = if (app.currentSkills() != skills_before) app.currentSkills() else null,
            .changed_skills = changed.toOwnedSlice(allocator) catch blk: {
                for (changed.items) |name| allocator.free(name);
                changed.deinit(allocator);
                break :blk &.{};
            },
        };
    }

    pub fn currentSkills(app: *const App) *const SkillSet {
        return app.skills_current orelse &app.skills;
    }

    fn clearSkillChanged(app: *App) void {
        for (app.skill_changed.items) |name| app.allocator.free(name);
        app.skill_changed.clearRetainingCapacity();
    }

    pub fn pollSkillChanges(app: *App) void {
        const now = util_time_mod.nowMs();
        if (now - app.skill_reload_ms < MCP_RELOAD_INTERVAL_MS) return;
        if (!app.skill_runtime.sourcesChanged()) return;
        const changed = app.reloadSkills() catch |err| {
            app.skill_reload_ms = now;
            @import("metacodes-internal").util.log.warn("skill", "Skills could not be read again: {s}", .{@errorName(err)});
            return;
        };
        if (changed) app.skill_reload_ms = now;
    }

    fn reloadSkills(app: *App) !bool {
        const cwd = app.cwd_abs orelse return false;
        const next = try app.allocator.create(SkillSet);
        next.* = SkillSet.init(app.allocator);
        var adopted = false;
        defer if (!adopted) {
            next.deinit();
            app.allocator.destroy(next);
        };
        next.overrides = &app.skill_overrides;
        try app.skills_generations.ensureUnusedCapacity(app.allocator, 1);
        var scratch = std.heap.ArenaAllocator.init(app.allocator);
        defer scratch.deinit();
        const add_dirs = cliAddDirs(scratch.allocator(), app.config.add_dirs, cwd) catch &.{};
        const changed = try app.skill_runtime.reloadDefaultWithExtraSources(
            cwd,
            @import("metacodes-internal").platform.paths.homeDir() orelse "",
            app.stateRoot(),
            add_dirs,
            if (app.plugin_snapshot != null) "plugin-generation-1" else "",
            if (app.plugin_snapshot) |snapshot| snapshot.skill_sources else &.{},
            next,
        );
        if (!changed) return false;
        const previous = app.currentSkills();
        for (next.skills.items) |skill| {
            const before = previous.find(skill.name) orelse continue;
            if (std.mem.eql(u8, before.description, skill.description) and std.mem.eql(u8, before.when_to_use, skill.when_to_use)) {
                const old_record = app.skill_runtime.findRetiredRecord(skill.name);
                const new_record = app.skill_runtime.findRecord(skill.name);
                if (old_record != null and new_record != null and std.mem.eql(u8, &old_record.?.content_revision, &new_record.?.content_revision)) continue;
            }
            const name = try app.allocator.dupe(u8, skill.name);
            app.skill_changed.append(app.allocator, name) catch app.allocator.free(name);
        }
        app.skills_generations.appendAssumeCapacity(next);
        adopted = true;
        app.skills_current = next;
        if (app.dyn_registry.find(SKILL_TOOL_NAME) == null and app.skill_runtime.hasModelInvocable()) {
            try skill_tool_mod.registerSkillTool(&app.dyn_registry, &app.skill_runtime);
            try app.publishSkillTool();
        }
        return true;
    }

    fn publishSkillTool(app: *App) !void {
        const a = app.tool_defs_arena.allocator();
        const entry = app.dyn_registry.find(SKILL_TOOL_NAME) orelse return;
        var defs = try std.ArrayList(json_mod.ToolDefinition).initCapacity(a, app.tool_defs.len + 1);
        defs.appendSliceAssumeCapacity(app.tool_defs);
        defs.appendAssumeCapacity(entry.definition());
        _ = try app.skill_runtime.refreshModelTool(defs.items, a);
        var names = try std.ArrayList([]const u8).initCapacity(a, app.enabled_tool_names.len + 1);
        names.appendSliceAssumeCapacity(app.enabled_tool_names);
        names.appendAssumeCapacity(entry.name);
        app.tool_defs = defs.items;
        app.enabled_tool_names = names.items;
    }

    const MCP_RELOAD_INTERVAL_MS: i64 = 1000;
    const MCP_HOT_WAIT_MS: i64 = 5000;
    const MCP_HOT_POLL_MS: u64 = 20;

    fn pollMcpChanges(app: *App, abort: ?*const AbortSignal) void {
        const log = @import("metacodes-internal").util.log;
        var started_here = false;
        if (app.mcp_hot == null) {
            if (app.startMcpRelists()) app.waitForMcpRelists(abort);
            app.collectMcpRelists();
            const now = util_time_mod.nowMs();
            if (now - app.mcp_reload_ms >= MCP_RELOAD_INTERVAL_MS) if (app.mcp_watch) |*watch| {
                if (watch.changed() or app.mcp_watch_dirty) {
                    app.mcp_reload_ms = now;
                    app.mcp_watch_dirty = false;
                    app.reloadMcpConfiguration() catch |err| log.warn("mcp", "configuration reload failed: {s}", .{@errorName(err)});
                    started_here = app.mcp_hot != null;
                }
            };
        }
        const startup = app.mcp_hot orelse return;
        if (started_here) {
            const deadline = util_time_mod.nowMs() + MCP_HOT_WAIT_MS;
            while (!startup.settled() and util_time_mod.nowMs() < deadline) {
                if (abort) |signal| if (signal.isAborted()) break;
                util_time_mod.sleepMs(MCP_HOT_POLL_MS);
            }
        }
        if (startup.settled()) app.publishHotMcp() catch |err| log.warn("mcp", "servers connected during this session could not be registered: {s}", .{@errorName(err)});
    }

    fn reloadMcpConfiguration(app: *App) !void {
        var scratch = std.heap.ArenaAllocator.init(app.allocator);
        defer scratch.deinit();
        const sa = scratch.allocator();
        const environment = try mcp_config_mod.Environment.fromProcess(sa);
        const resolved = try mcp_config_mod.load(sa, mcp_startup.Startup.loadInputs(app.mcpStartupInputs(), environment));
        for (resolved.problems) |problem| {
            if (problem.server.len != 0 or app.mcpSourceWasBad(problem.origin_path)) continue;
            if (!app.mcp_reload_blocked) @import("metacodes-internal").util.log.warn("mcp", "{s} cannot be read as it stands ({s}); MCP changes wait until it can", .{ problem.origin_path, problem.message });
            app.mcp_reload_blocked = true;
            app.mcp_watch_dirty = true;
            return;
        }
        app.mcp_reload_blocked = false;
        try app.applyMcpConfiguration(resolved, &.{});
    }

    fn applyMcpConfiguration(app: *App, resolved: mcp_config_mod.Resolved, forced: []const mcp_config_mod.Server) !void {
        var scratch = std.heap.ArenaAllocator.init(app.allocator);
        defer scratch.deinit();
        const sa = scratch.allocator();
        var connect: std.ArrayList(mcp_config_mod.Server) = .empty;
        var following: std.ArrayList(mcp_config_mod.Server) = .empty;
        for (resolved.servers) |server| {
            if (isForcedMcp(forced, server.name)) {
                app.retireMcpServer(server.name);
                try connect.append(sa, server);
            } else try following.append(sa, server);
        }
        var known: std.ArrayList(mcp_follow.Known) = .empty;
        var known_it = app.mcp_known.iterator();
        while (known_it.next()) |entry| {
            const name = entry.key_ptr.*;
            if (isForcedMcp(forced, name)) continue;
            try known.append(sa, .{
                .name = name,
                .key = entry.value_ptr.*,
                .connected = app.mcpServerConnected(name),
                .status = previousMcpStatus(app.mcp_report.servers, name),
                .login = app.mcp_logins_tried.get(name),
            });
        }
        var roots: [64][]const u8 = undefined;
        const plan = try mcp_follow.decide(sa, .{
            .known = known.items,
            .servers = following.items,
            .working_roots = app.mcpWorkingRoots(&roots),
            .reconnect_command = "/mcp reconnect",
            .state_root = app.stateRoot(),
        });
        for (plan.events.items) |event| try app.noteMcpEvent("{s}", .{event});
        for (following.items) |server| switch (plan.decisions.get(server.name).?) {
            .connect => |reason| {
                switch (reason) {
                    .added => {},
                    .changed => app.retireMcpServer(server.name),
                    .logged_in => |seen| app.rememberMcpLogin(server.name, seen),
                }
                try connect.append(sa, server);
            },
            .relist, .keep => {},
            .not_loaded => |detail| try app.setMcpStatus(.{
                .name = server.name,
                .origin = server.origin,
                .origin_path = server.origin_path,
                .state = .not_loaded,
                .detail = detail,
            }),
        };
        for (plan.removed.items) |name| {
            const was_connected = app.mcpServerConnected(name);
            app.retireMcpServer(name);
            app.dropMcpStatus(name);
            if (was_connected) {
                const event = try mcp_startup.removedEvent(app.allocator, name);
                errdefer app.allocator.free(event);
                try app.mcp_events.append(app.allocator, event);
            }
        }
        try app.adoptMcpConfiguration(resolved.sources, resolved.servers, resolved.problems);
        try app.adoptMcpReportLists(resolved);
        try app.publishToolGeneration();
        if (connect.items.len != 0) try app.startHotMcp(connect.items);
    }

    fn isForcedMcp(forced: []const mcp_config_mod.Server, name: []const u8) bool {
        for (forced) |chosen| {
            if (std.mem.eql(u8, chosen.name, name)) return true;
        }
        return false;
    }

    fn rememberMcpLogin(app: *App, name: []const u8, seen: mcp_hotplug.Observation) void {
        const gop = app.mcp_logins_tried.getOrPut(app.allocator, name) catch return;
        if (!gop.found_existing) gop.key_ptr.* = app.allocator.dupe(u8, name) catch {
            app.mcp_logins_tried.removeByPtr(gop.key_ptr);
            return;
        };
        gop.value_ptr.* = seen;
    }

    fn noteMcpLoginSeen(app: *App, server: mcp_config_mod.Server) void {
        const status = previousMcpStatus(app.mcp_report.servers, server.name) orelse return;
        if (status.state != .needs_auth) return;
        if (app.mcp_logins_tried.contains(server.name)) return;
        var scratch = std.heap.ArenaAllocator.init(app.allocator);
        defer scratch.deinit();
        const seen = mcp_follow.loginObservation(scratch.allocator(), server, app.stateRoot()) orelse return;
        app.rememberMcpLogin(server.name, seen);
    }

    fn mcpWorkingRoots(app: *const App, roots: *[64][]const u8) []const []const u8 {
        var count: usize = 0;
        roots[count] = app.cwdAbs();
        count += 1;
        const project_dir = app.project_dir_or_empty();
        if (project_dir.len != 0 and count < roots.len) {
            roots[count] = project_dir;
            count += 1;
        }
        for (app.additionalDirs()) |dir| {
            if (count == roots.len) break;
            roots[count] = dir;
            count += 1;
        }
        if (app.sandboxPtr()) |sandbox| for (sandbox.allow_write) |dir| {
            if (count == roots.len) break;
            roots[count] = dir;
            count += 1;
        };
        return roots[0..count];
    }

    fn mcpSourceWasBad(app: *const App, path: []const u8) bool {
        for (app.mcp_bad_sources.items) |bad| {
            if (std.mem.eql(u8, bad, path)) return true;
        }
        return false;
    }

    fn adoptMcpConfiguration(app: *App, sources: []const []const u8, servers: []const mcp_config_mod.Server, problems: []const mcp_config_mod.Problem) !void {
        if (app.config.mcp_connect == .disabled) return;
        const oauth_dir = try std.fs.path.join(app.allocator, &.{ app.stateRoot(), "mcp-oauth" });
        defer app.allocator.free(oauth_dir);
        var paths: std.ArrayList([]const u8) = .empty;
        defer paths.deinit(app.allocator);
        try paths.appendSlice(app.allocator, sources);
        try paths.append(app.allocator, oauth_dir);
        var watch = try mcp_hotplug.Watch.init(app.allocator, paths.items);
        errdefer watch.deinit();

        var known: std.StringHashMapUnmanaged(mcp_follow.Key) = .empty;
        errdefer freeStringKeys(app.allocator, &known);
        var scratch = std.heap.ArenaAllocator.init(app.allocator);
        defer scratch.deinit();
        for (servers) |server| {
            const gop = try known.getOrPut(app.allocator, server.name);
            if (gop.found_existing) continue;
            gop.key_ptr.* = app.allocator.dupe(u8, server.name) catch |err| {
                known.removeByPtr(gop.key_ptr);
                return err;
            };
            gop.value_ptr.* = try mcp_follow.configKey(scratch.allocator(), server);
        }

        var bad: std.ArrayList([]const u8) = .empty;
        errdefer freeStringList(app.allocator, &bad);
        for (problems) |problem| {
            if (problem.server.len != 0) continue;
            try bad.ensureUnusedCapacity(app.allocator, 1);
            bad.appendAssumeCapacity(try app.allocator.dupe(u8, problem.origin_path));
        }

        for (servers) |server| app.noteMcpLoginSeen(server);
        if (app.mcp_watch) |*old| old.deinit();
        app.mcp_watch = watch;
        app.mcp_known_mutex.lock();
        freeStringKeys(app.allocator, &app.mcp_known);
        app.mcp_known = known;
        app.mcp_known_mutex.unlock();
        freeStringList(app.allocator, &app.mcp_bad_sources);
        app.mcp_bad_sources = bad;
    }

    fn freeStringKeys(allocator: std.mem.Allocator, map: *std.StringHashMapUnmanaged(mcp_follow.Key)) void {
        var it = map.keyIterator();
        while (it.next()) |key| allocator.free(key.*);
        map.deinit(allocator);
        map.* = .empty;
    }

    fn freeStringList(allocator: std.mem.Allocator, list: *std.ArrayList([]const u8)) void {
        for (list.items) |item| allocator.free(item);
        list.deinit(allocator);
        list.* = .empty;
    }

    fn adoptMcpReportLists(app: *App, resolved: mcp_config_mod.Resolved) !void {
        const a = app.mcpArena();
        app.mcp_report.pending = try mcp_hotplug.deepCopy(a, []const mcp_config_mod.Pending, resolved.pending);
        app.mcp_report.disabled = try mcp_hotplug.deepCopy(a, []const []const u8, resolved.disabled);
        app.mcp_report.problems = try mcp_hotplug.deepCopy(a, []const mcp_config_mod.Problem, resolved.problems);
    }

    fn setMcpStatus(app: *App, status: McpServerStatus) !void {
        const a = app.mcpArena();
        const owned = try mcp_hotplug.deepCopy(a, McpServerStatus, status);
        var statuses = try std.ArrayList(McpServerStatus).initCapacity(a, app.mcp_report.servers.len + 1);
        var replaced = false;
        for (app.mcp_report.servers) |existing| {
            if (std.mem.eql(u8, existing.name, status.name)) {
                statuses.appendAssumeCapacity(owned);
                replaced = true;
            } else statuses.appendAssumeCapacity(existing);
        }
        if (!replaced) statuses.appendAssumeCapacity(owned);
        app.mcp_report.servers = statuses.items;
        app.mcp_unavailable = unavailableServers(a, app.mcp_report.servers);
    }

    fn dropMcpStatus(app: *App, name: []const u8) void {
        const a = app.mcpArena();
        var statuses = std.ArrayList(McpServerStatus).initCapacity(a, app.mcp_report.servers.len) catch return;
        for (app.mcp_report.servers) |existing| {
            if (!std.mem.eql(u8, existing.name, name)) statuses.appendAssumeCapacity(existing);
        }
        app.mcp_report.servers = statuses.items;
        app.mcp_unavailable = unavailableServers(a, app.mcp_report.servers);
    }

    fn noteMcpEvent(app: *App, comptime fmt: []const u8, args: anytype) !void {
        const line = try std.fmt.allocPrint(app.allocator, fmt, args);
        errdefer app.allocator.free(line);
        try app.mcp_events.append(app.allocator, line);
    }

    fn clearMcpEvents(app: *App) void {
        for (app.mcp_events.items) |line| app.allocator.free(line);
        app.mcp_events.clearRetainingCapacity();
    }

    fn startHotMcp(app: *App, servers: []const mcp_config_mod.Server) !void {
        const arena_state = try app.allocator.create(std.heap.ArenaAllocator);
        arena_state.* = std.heap.ArenaAllocator.init(app.allocator);
        var adopted = false;
        defer if (!adopted) {
            arena_state.deinit();
            app.allocator.destroy(arena_state);
        };
        try app.mcp_hot_arenas.ensureUnusedCapacity(app.allocator, 1);
        const a = arena_state.allocator();
        const copies = try mcp_hotplug.deepCopy(a, []const mcp_config_mod.Server, servers);
        const environment = try mcp_config_mod.Environment.fromProcess(a);
        const startup = try mcp_startup.Startup.prepareFrom(a, &app.mcp_status, app.mcpStartupInputs(), .{
            .servers = copies,
            .disabled = &.{},
            .pending = &.{},
            .problems = &.{},
        }, environment);
        app.mcp_hot_arenas.appendAssumeCapacity(arena_state);
        adopted = true;
        for (copies) |server| try app.setMcpStatus(.{
            .name = server.name,
            .origin = server.origin,
            .origin_path = server.origin_path,
            .state = .connecting,
        });
        app.mcp_status.reset();
        startup.start();
        app.mcp_hot = startup;
    }

    fn publishHotMcp(app: *App) !void {
        const startup = app.mcp_hot orelse return;
        startup.join();
        app.mcp_hot = null;
        for (startup.jobs) |*job| {
            if (job.result == .kept) continue;
            const status = app.settleMcpJob(job);
            try app.setMcpStatus(status);
            if (try mcp_startup.serverEvent(app.allocator, status, app.commandName())) |event| {
                errdefer app.allocator.free(event);
                try app.mcp_events.append(app.allocator, event);
            }
        }
        try app.publishToolGeneration();
        app.mcp_status.published.store(true, .release);
    }

    fn settleMcpJob(app: *App, job: *mcp_startup.Job) McpServerStatus {
        return mcp_startup.settleJob(app.mcpArena(), job, app.commandName(), app.mcpRegistrar());
    }

    fn mcpRegistrar(app: *App) mcp_startup.Registrar {
        return .{ .ctx = app, .register_fn = registerMcpServerFor };
    }

    fn registerMcpServerFor(raw: *anyopaque, server: @import("metacodes-internal").mcp.config.Server, client: *McpClient, tools_json: []const u8) anyerror!usize {
        const app: *App = @ptrCast(@alignCast(raw));
        return app.registerMcpServer(server, client, tools_json);
    }

    fn toolGenerationCurrent(app: *App) bool {
        var listed_live: usize = 0;
        for (app.tool_defs) |definition| {
            if (definition.mcp_server == null) continue;
            const entry = app.dyn_registry.find(definition.name);
            if (definition.retired != (entry == null)) return false;
            if (entry) |live| {
                if (live.name.ptr != definition.name.ptr) return false;
                listed_live += 1;
            }
        }
        var live_mcp: usize = 0;
        var index: usize = 0;
        while (app.dyn_registry.entryAt(index)) |entry| : (index += 1) {
            if (entry.isLive() and entry.mcp_server != null) live_mcp += 1;
        }
        return live_mcp == listed_live;
    }

    fn publishToolGeneration(app: *App) !void {
        if (app.toolGenerationCurrent()) return;
        const a = app.tool_defs_arena.allocator();
        var defs = try std.ArrayList(json_mod.ToolDefinition).initCapacity(a, app.tool_defs.len);
        var listed: std.StringHashMapUnmanaged(void) = .empty;
        defer listed.deinit(app.allocator);
        for (app.tool_defs) |definition| {
            var next = definition;
            if (definition.mcp_server != null) {
                if (app.dyn_registry.find(definition.name)) |entry| {
                    if (entry.name.ptr != definition.name.ptr) next = entry.definition();
                    next.retired = false;
                } else next.retired = true;
            }
            try defs.append(a, next);
            try listed.put(app.allocator, next.name, {});
        }
        var names = try std.ArrayList([]const u8).initCapacity(a, app.enabled_tool_names.len);
        names.appendSliceAssumeCapacity(app.enabled_tool_names);
        var index: usize = 0;
        while (app.dyn_registry.entryAt(index)) |entry| : (index += 1) {
            if (!entry.isLive() or entry.mcp_server == null) continue;
            if (listed.contains(entry.name)) continue;
            try defs.append(a, entry.definition());
            try names.append(a, entry.name);
            try listed.put(app.allocator, entry.name, {});
        }
        app.tool_defs = defs.items;
        app.enabled_tool_names = names.items;
    }

    fn startMcpRelists(app: *App) bool {
        var started = false;
        for (app.mcp_sessions.items) |entry| {
            if (!entry.client.tools_changed.load(.acquire)) continue;
            const already = for (app.mcp_relists.items) |relist| {
                if (std.mem.eql(u8, relist.name, entry.name)) break true;
            } else false;
            if (already) continue;
            app.mcp_relists.ensureUnusedCapacity(app.allocator, 1) catch return started;
            const relist = McpRelist.start(app.allocator, entry.name, entry.client) catch return started;
            entry.client.tools_changed.store(false, .release);
            app.mcp_relists.appendAssumeCapacity(relist);
            started = true;
        }
        return started;
    }

    fn waitForMcpRelists(app: *App, abort: ?*const AbortSignal) void {
        const deadline = util_time_mod.nowMs() + MCP_HOT_WAIT_MS;
        while (util_time_mod.nowMs() < deadline) {
            const pending = for (app.mcp_relists.items) |relist| {
                if (!relist.done.load(.acquire)) break true;
            } else false;
            if (!pending) return;
            if (abort) |signal| if (signal.isAborted()) return;
            util_time_mod.sleepMs(MCP_HOT_POLL_MS);
        }
    }

    fn collectMcpRelists(app: *App) void {
        const log = @import("metacodes-internal").util.log;
        var index: usize = 0;
        var changed = false;
        while (index < app.mcp_relists.items.len) {
            const relist = app.mcp_relists.items[index];
            if (!relist.done.load(.acquire)) {
                index += 1;
                continue;
            }
            _ = app.mcp_relists.swapRemove(index);
            defer relist.destroy();
            const tools_json = relist.tools_json orelse continue;
            for (app.mcp_sessions.items) |*entry| {
                if (entry.client != relist.client) continue;
                const server = app.mcp_session_configs.get(entry.name) orelse break;
                _ = app.dyn_registry.retireMcpServer(entry.name);
                entry.session.registerToolsFromJsonFiltered(&app.dyn_registry, entry.name, tools_json, .{
                    .enabled = server.enabled_tools,
                    .disabled = server.disabled_tools,
                    .http_param_headers = server.transport == .http,
                }) catch |err| log.warn("mcp", "server '{s}' changed its tools, but they could not be registered: {s}", .{ entry.name, @errorName(err) });
                app.noteMcpEvent("'{s}' changed its tools.", .{entry.name}) catch {};
                changed = true;
                break;
            }
        }
        if (changed) app.publishToolGeneration() catch |err| log.warn("mcp", "changed MCP tools could not be published: {s}", .{@errorName(err)});
    }

    fn previousMcpStatus(previous: []const McpServerStatus, name: []const u8) ?McpServerStatus {
        for (previous) |status| {
            if (std.mem.eql(u8, status.name, name)) return status;
        }
        return null;
    }

    /// Register every connected server's tools, in configuration order, and
    /// record each server's outcome in `mcp_report`. A client that cannot be
    /// registered is closed here; none is left without an owner.
    fn registerMcpOutcomes(app: *App, startup: *mcp_startup.Startup) void {
        const a = app.mcp_arena.?.allocator();
        const previous = app.mcp_report.servers;
        var statuses = std.ArrayList(McpServerStatus).initCapacity(a, startup.jobs.len + previous.len) catch null;
        for (startup.jobs) |*job| {
            const status = switch (job.result) {
                .pending => unreachable, // joined: every job has settled
                .kept => previousMcpStatus(previous, job.server.name) orelse McpServerStatus{
                    .name = job.server.name,
                    .origin = job.server.origin,
                    .origin_path = job.server.origin_path,
                    .detail = std.fmt.allocPrint(a, "configured after this session started; `/mcp reconnect {s}` connects it", .{job.server.name}) catch "configured after this session started",
                },
                .failed => mcp_startup.settleJob(a, job, app.commandName(), app.mcpRegistrar()),
                .connected => connected: {
                    const settled = mcp_startup.settleJob(a, job, app.commandName(), app.mcpRegistrar());
                    if (settled.state != .connected) _ = app.mcp_status.failed.fetchAdd(1, .release);
                    break :connected settled;
                },
            };
            if (statuses) |*list| list.appendAssumeCapacity(status);
        }
        for (previous) |old| {
            if (old.state != .connected) continue;
            const listed = for (startup.jobs) |*job| {
                if (std.mem.eql(u8, job.server.name, old.name)) break true;
            } else false;
            if (!listed) if (statuses) |*list| list.appendAssumeCapacity(old);
        }
        app.mcp_report = .{
            .servers = if (statuses) |list| list.items else &.{},
            .pending = startup.pending,
            .disabled = startup.disabled,
            .problems = startup.problems,
        };
        app.mcp_unavailable = unavailableServers(a, app.mcp_report.servers);
    }

    pub fn mcpLateProbe(app: *App) ?@import("metacodes-internal").core.mcp_session.McpLateProbe {
        if (app.config.mcp_connect == .disabled) return null;
        return .{ .ctx = app, .list = lateMcpServers };
    }

    fn lateMcpServers(raw: *anyopaque, arena: std.mem.Allocator) []const @import("metacodes-internal").core.mcp_session.McpLate {
        const McpLate = @import("metacodes-internal").core.mcp_session.McpLate;
        const app: *App = @ptrCast(@alignCast(raw));
        if (!app.toolSurfaceReady()) return &.{};
        const mcp_config = @import("metacodes-internal").mcp.config;
        const cwd = app.cwdAbs();
        const workspace_root = app.project_dir_or_empty();
        const resolved = mcp_config.load(arena, .{
            .state_root = app.stateRoot(),
            .home = app.homeDir(),
            .cwd = cwd,
            .workspace_root = if (workspace_root.len != 0) workspace_root else cwd,
            .codex_home = @import("metacodes-internal").platform.paths.codexHomeEnv() orelse "",
            .env = mcp_config.Environment.fromProcess(arena) catch return &.{},
        }) catch return &.{};
        var late: std.ArrayList(McpLate) = .empty;
        app.mcp_known_mutex.lock();
        defer app.mcp_known_mutex.unlock();
        for (resolved.servers) |server| {
            if (app.mcp_known.contains(server.name)) continue;
            late.append(arena, .{ .name = server.name, .change = .added }) catch return late.items;
        }
        return late.items;
    }

    fn unavailableServers(a: std.mem.Allocator, servers: []const McpServerStatus) []const @import("metacodes-internal").core.mcp_session.McpUnavailable {
        return mcp_startup.unavailableServers(a, servers);
    }

    /// The model the system prompt names. `--model-display-name` is the
    /// identity of the startup route; an explicit `/model` switch selects a
    /// new real model, and from then on the prompt names that model, through
    /// every later rebuild (`/skills`, a renamed or switched working root).
    pub fn promptModelName(app: *const App) []const u8 {
        if (app.model_switch_owned != null) return app.activeModel();
        return app.config.model_display_name orelse app.config.model;
    }

    /// The system prompt for the session as it stands, with `cwd` in its
    /// environment section: the one builder every rebuild goes through, so
    /// none can name another model (owned by `app.allocator`).
    fn buildSystemPrompt(app: *const App, cwd: []const u8) ![]u8 {
        return app.cliPromptInput(cwd).build(app.allocator);
    }

    pub fn commandName(app: *const App) []const u8 {
        return if (app.command_name.len != 0) app.command_name else default_command;
    }

    pub fn cliPromptInput(app: *const App, cwd: []const u8) system_prompt_mod.CliPromptInput {
        return .{
            .model = app.promptModelName(),
            .skills = app.currentSkills(),
            .agents = &app.agents,
            .enabled_tool_names = app.enabled_tool_names,
            .memdir_abs = app.memdir_abs,
            .kg_ready = app.kgReady(),
            .cwd = cwd,
            .tool_defs = app.tool_defs,
            .preview = app.config.preview.features(),
            .command = app.command_name,
        };
    }

    pub fn toolOffer(app: *const App) tools_mod.ToolOffer {
        return .{
            .preview = app.config.preview.features(),
            .agent_teams = app.config.agent_teams,
            .tinykg = app.config.long_horizon_arm.usesTinyKg(),
        };
    }

    pub const BuiltinTools = struct {
        offer: tools_mod.ToolOffer,
        index: usize = 0,

        pub fn next(iter: *BuiltinTools) ?*const tools_mod.ToolEntry {
            while (iter.index < tools_mod.registry.len) {
                const entry = &tools_mod.registry[iter.index];
                iter.index += 1;
                if (entry.offeredIn(iter.offer)) return entry;
            }
            return null;
        }
    };

    pub fn builtinTools(app: *const App) BuiltinTools {
        return .{ .offer = app.toolOffer() };
    }

    /// Build `tool_defs` (static + dynamic: Skill, process plugins, MCP),
    /// `enabled_tool_names` and the system prompt from the registry as it
    /// stands. Called once, by `publishMcpServers`.
    fn buildToolSurface(app: *App) !void {
        // Build once to learn every tool name (dynamic ones included), make the
        // PromptContext from them, then build again with it so core tools get
        // their context-dependent long descriptions (cc tool.prompt(ctx)). Both
        // live in tool_defs_arena; the first, temporary set goes with the App.
        // The probe pass uses the teams-aware bootstrap ctx so enabled_names
        // and the final tool_defs gate swarm tools alike (otherwise
        // `--agent-teams` would leave them out of "Using your tools").
        try app.dyn_registry.makeMcpResident(@import("metacodes-internal").tools.dynamic.RESIDENT_MCP_SCHEMA_TOKEN_BUDGET);
        const defs_allocator = app.tool_defs_arena.allocator();
        const offer = app.toolOffer();
        const probe_ctx = tools_mod.PromptContext{
            .preview = offer.preview,
            .agent_teams = offer.agent_teams,
            .tinykg_enabled = offer.tinykg,
        };
        const probe_defs = try tools_mod.toToolDefinitionsFull(defs_allocator, &app.dyn_registry, &probe_ctx);
        const enabled_names = try defs_allocator.alloc([]const u8, probe_defs.len);
        for (probe_defs, 0..) |d, i| enabled_names[i] = d.name;

        const prompt_ctx = tools_mod.PromptContext{
            .preview = offer.preview,
            .permission_mode = app.config.permission_mode,
            .enabled_tool_names = enabled_names,
            .agent_type = "", // 主对话
            .include_git = true,
            .agent_teams = offer.agent_teams,
            .tinykg_enabled = offer.tinykg,
        };
        const defs = try tools_mod.toToolDefinitionsFull(defs_allocator, &app.dyn_registry, &prompt_ctx);
        // The Skill tool's listing follows the current `skillOverrides` (a
        // `/skills` change made before an interactive REPL's first join is in
        // it; otherwise the bytes are the ones registration produced).
        _ = try app.skill_runtime.refreshModelTool(defs, defs_allocator);
        app.enabled_tool_names = enabled_names;
        app.tool_defs = defs;

        // 构造 system prompt。显式 display identity 只作用于模型自述/knowledge
        // cutoff；真实 transport model 仍独立驱动 provider、catalog、pricing 与 context。
        // 动态裁剪（对应 cc getUsingYourToolsSection(enabledTools)）。失败仅 log，保持 null。
        const cli_cwd = if (app.cwd_abs) |cwd| cwd else (@import("metacodes-internal").util.fs.getCwd(app.allocator) catch "");
        defer if (app.cwd_abs == null and cli_cwd.len > 0) app.allocator.free(cli_cwd);
        const built = app.buildSystemPrompt(cli_cwd) catch |err| blk: {
            @import("metacodes-internal").util.log.warn("sysprompt", "build failed: {s} (continuing without system prompt)", .{@errorName(err)});
            break :blk null;
        };
        // A prompt an interactive REPL rebuilt before its first join (`/model`,
        // `/skills`) listed no tools; nothing borrows it, no Run has started.
        if (app.system_prompt) |old| app.retireQuiescentWorkspaceString(old);
        app.system_prompt = built;
    }

    /// Move a connected client into App ownership and publish its tools.
    /// Returns the number of tools registered.
    fn registerMcpServer(app: *App, server: @import("metacodes-internal").mcp.config.Server, client: *McpClient, tools_json: []const u8) !usize {
        try app.mcp_session_configs.ensureUnusedCapacity(app.allocator, 1);
        const count = try mcp_startup.registerServer(app.allocator, &app.dyn_registry, &app.mcp_sessions, server, client, tools_json);
        app.mcp_session_configs.putAssumeCapacity(app.mcp_sessions.items[app.mcp_sessions.items.len - 1].name, server);
        return count;
    }

    /// 把 app.abort 绑到进程级 SIGINT handler。**只在前台(TUI N=1)会话调一次。**
    /// SIGINT 是进程级单一信号——一个进程只有一个 handler,只能指向一个 abort。这对 TUI
    /// 正确(N=1:唯一会话即前台会话)。**多 Session(GUI)不用 SIGINT 路由**:GUI 没有
    /// "Ctrl+C 打到哪个会话"的歧义,它对每个会话**直接调 `app.abort.abort(reason)`**
    /// (AbortSignal.abort 已 public,app.abort 是 per-instance,各会话独立中断,互不影响)。
    /// 故 g_abort_signal 单指针不是多 session 缺陷——它是 TUI 单终端的正确机制,GUI 旁路它。
    /// (不预包 requestStop wrapper:GUI 真来时直接调 abort.abort + 那时定确切语义,避孤儿 API。)
    pub fn installSigintHandler(app: *App) !void {
        @atomicStore(?*AbortSignal, &g_abort_signal, &app.abort, .seq_cst);
        // 可移植:POSIX=SIGINT sigaction;Windows=SetConsoleCtrlHandler(见 platform/signal.zig)。
        platform_signal.installInterrupt(onSigint);
        // A closed terminal (SIGHUP) or a `kill` (SIGTERM) would otherwise end
        // the process mid-Run by default, leaving the Run for the next process
        // to close as abandoned. Stop the Run so it closes itself, then leave.
        // A disposition inherited as ignored (`nohup`) is kept.
        platform_signal.installTerminateUnlessIgnored(onTerminate);
    }

    /// Stop SIGINT from aborting this App's run; SIGINT still requests process
    /// shutdown. For the multi-session daemon (#254), which frees the App it
    /// was started with while the process lives on (`--sessions 0`, or a
    /// destroy of the session that adopted it): a later SIGINT must not write
    /// into it. The daemon's shutdown path aborts every session itself. A
    /// no-op when another App is the target.
    pub fn detachSigintAbort(app: *App) void {
        _ = @cmpxchgStrong(?*AbortSignal, &g_abort_signal, &app.abort, null, .seq_cst, .seq_cst);
    }
};

/// The provider-visible tool surface (`tool_defs`, `enabled_tool_names`,
/// `system_prompt`) is built once from the registry with every MCP server's
/// outcome in it, never from a partial one: what a provider sees must not
/// depend on how fast a server answered (the cache contract).
pub const ToolSurface = union(enum) {
    /// Built; every request reads it.
    ready,
    /// MCP servers are connecting on worker threads (the interactive REPL's
    /// `mcp_connect = .first_request`); nothing is built yet. The REPL joins
    /// with `publishMcpServers` before it assembles a request.
    connecting: *mcp_startup.Startup,
    /// Every server's outcome is registered but the build has not happened
    /// (during `init`, or after it failed for lack of memory).
    unbuilt,
};

pub const McpReconnectTarget = union(enum) {
    unconnected,
    server: []const u8,
};

pub const McpReconnectStart = union(enum) {
    connecting: []const []const u8,
    all_connected,
    not_configured: enum { unknown, awaiting_approval, rejected, disabled },
};

pub const McpReconnectError = error{
    McpDisabled,
    McpStartupInProgress,
    OutOfMemory,
};

const McpRelist = struct {
    allocator: std.mem.Allocator,
    name: []u8,
    client: *McpClient,
    thread: ?std.Thread = null,
    tools_json: ?[]u8 = null,
    done: std.atomic.Value(bool) = .init(false),
    cancel: AbortSignal = AbortSignal.init(),

    fn start(allocator: std.mem.Allocator, name: []const u8, client: *McpClient) !*McpRelist {
        const relist = try allocator.create(McpRelist);
        errdefer allocator.destroy(relist);
        relist.* = .{ .allocator = allocator, .name = try allocator.dupe(u8, name), .client = client };
        errdefer allocator.free(relist.name);
        relist.thread = try @import("metacodes-internal").platform.thread.spawn(.full, run, .{relist});
        return relist;
    }

    fn run(relist: *McpRelist) void {
        relist.tools_json = relist.client.listToolsAbortable(&relist.cancel) catch null;
        relist.done.store(true, .release);
    }

    fn destroy(relist: *McpRelist) void {
        if (relist.thread) |thread| thread.join();
        if (relist.tools_json) |tools_json| relist.client.allocator.free(tools_json);
        relist.allocator.free(relist.name);
        relist.allocator.destroy(relist);
    }
};

pub const McpServerStatus = mcp_startup.ServerStatus;
pub const McpReport = mcp_startup.Report;

/// 从 Config 的方言字段构造 RequestOverrides(给 OpenAI/Gemini client 用)。
/// reasoning_effort 不进 overrides(它有独立 legacy 字段 + setter,保持原路径)。
/// Anthropic client 不用此函数(不支持方言字段,setRequestOverrides 留 null)。
/// prompt_cache_key 借用 config 内存(App 生命周期有效,无需 dupe)。
fn buildOverridesFromConfig(config: types.Config) request_overrides.RequestOverrides {
    const rf: ?dialect_mod.ResponseFormatRequest = if (config.response_format) |rf_str|
        .{
            .kind = if (std.mem.eql(u8, rf_str, "json_schema")) .json_schema else .json_object,
            .schema = null,
        }
    else
        null;
    return .{
        .temperature = config.temperature,
        .top_p = config.top_p,
        .prompt_cache_key = config.prompt_cache_key,
        .parallel_tool_calls = config.parallel_tool_calls,
        .response_format = rf,
    };
}

fn initBedrockClient(
    allocator: std.mem.Allocator,
    io: std.Io,
    api_key: []const u8,
    model: []const u8,
    base_url: ?[]const u8,
    config: types.Config,
) bedrock_mod.BedrockClient {
    var client = bedrock_mod.BedrockClient.init(allocator, io, api_key, model, base_url);
    client.overrides = buildOverridesFromConfig(config);
    client.max_tokens_override = config.max_tokens;
    client.reasoning_effort = config.reasoning_effort;
    return client;
}

/// 中断回调(async-signal-safe:只置原子,不分配/不锁/不 IO)。取代旧 sigintHandler(sig)。
/// **U9**:置进程级 shutdown flag(daemon 主循环 poll 它优雅关所有 session)+ 戳 g_abort_signal
/// (唤醒 N=1 宿主的 run,兼容既有行为;daemon 未绑单 session 时此指针为 null,靠 accept EINTR 醒)。
pub var interrupt_listener: ?*const fn () void = null;

fn onSigint() void {
    @import("metacodes-internal").core.shutdown.request();
    if (@atomicLoad(?*const fn () void, &interrupt_listener, .seq_cst)) |listener| listener();
    if (@atomicLoad(?*AbortSignal, &g_abort_signal, .seq_cst)) |s| {
        s.abort(.user_ctrl_c);
    }
}

/// SIGTERM / SIGHUP (Windows: console close, logoff, shutdown) arrived: the
/// interactive loop leaves at its next turn boundary, or the prompt it waits
/// at, instead of reading input.
pub fn terminateRequested() bool {
    return g_terminate_requested.load(.seq_cst);
}

var g_terminate_requested = std.atomic.Value(bool).init(false);

/// How long a requested termination may take before the process is ended
/// outright. A stopped Run with project rules re-attests its bundle before it
/// gives its lease up, and the project kernel may take up to 30 s
/// (`METACODES_LEAN_KERNEL_TIMEOUT_MS`); ending the process inside that
/// would leave the session closed. Usually the process is gone in well under
/// a second. (Windows ends a process ~5 s after its console closes.)
const terminate_grace_s: c_uint = 45;

/// A termination request stops the process as Ctrl+C does (abort the Run,
/// request shutdown) and bounds how long that may take. Only the first one
/// acts: a terminal closing under a shell delivers SIGHUP twice, milliseconds
/// apart (the shell forwards its own; the kernel sends another as the shell
/// exits), and the second must not cut the first's shutdown short — nor
/// extend its bound. async-signal-safe: atomics and `alarm`.
fn onTerminate() void {
    const is_windows = @import("builtin").os.tag == .windows;
    if (!g_terminate_requested.swap(true, .seq_cst)) {
        onSigint();
        // SIGALRM's default action ends the process should the Run not stop.
        if (!is_windows) _ = std.c.alarm(terminate_grace_s);
    }
    // The console handler runs on its own thread, and Windows ends the process
    // as soon as it returns (or, for a closed console, after about 5 s): wait
    // here while the main thread stops the Run; the process exits under it.
    if (is_windows) Sleep(terminate_grace_s * 1000);
}

extern "kernel32" fn Sleep(milliseconds: u32) callconv(.winapi) void;

/// `--add-dir` values (NUL-separated, as `parseArgs` accumulates them) as
/// absolute paths resolved against `cwd`. Claude Code loads each directory's
/// `.claude/skills`; the Skill catalog reads the same directories.
fn cliAddDirs(arena: std.mem.Allocator, raw: ?[]const u8, cwd: []const u8) ![]const []const u8 {
    const list = raw orelse return &.{};
    var out: std.ArrayList([]const u8) = .empty;
    var parts = std.mem.splitScalar(u8, list, 0);
    while (parts.next()) |part| {
        if (part.len == 0) continue;
        try out.append(arena, if (std.fs.path.isAbsolute(part))
            part
        else
            try std.fs.path.resolve(arena, &.{ cwd, part }));
    }
    return out.toOwnedSlice(arena);
}

/// 读整个文件(POSIX open/read,稳定不依赖 Io.Dir)。caller free。
fn readFileAlloc(alloc: std.mem.Allocator, path: []const u8) ![]u8 {
    var pbuf: [std.fs.max_path_bytes + 1]u8 = undefined;
    if (path.len + 1 > pbuf.len) return error.PathTooLong;
    @memcpy(pbuf[0..path.len], path);
    pbuf[path.len] = 0;
    const fd = pfs.open(@ptrCast(&pbuf), .{ .ACCMODE = .RDONLY }, @as(std.c.mode_t, 0));
    if (fd < 0) return error.FileNotFound;
    defer _ = pfs.close(fd);
    var all: std.ArrayList(u8) = .empty;
    errdefer all.deinit(alloc);
    var buf: [4096]u8 = undefined;
    while (true) {
        const n = pfs.read(fd, buf[0..buf.len]);
        if (n < 0) return error.ReadFailed;
        if (n == 0) break;
        try all.appendSlice(alloc, buf[0..@intCast(n)]);
    }
    return try all.toOwnedSlice(alloc);
}

test "tools listing follows the session offer" {
    var app: App = undefined;
    app.config = types.Config{};
    for ([_]bool{ false, true }) |enabled| {
        app.config.agent_teams = enabled;
        app.config.preview.set(.execute_code, enabled);
        var entries = app.builtinTools();
        var team_create = false;
        var execute_code = false;
        while (entries.next()) |entry| {
            if (std.mem.eql(u8, entry.name, "TeamCreate")) team_create = true;
            if (std.mem.eql(u8, entry.name, "ExecuteCode")) execute_code = true;
        }
        try std.testing.expectEqual(enabled, team_create);
        try std.testing.expectEqual(enabled, execute_code);
    }
}

test "App init/deinit" {
    // 注意：init.io 在测试环境下不易构造，这里只校验 init/deinit 签名可用。
    // 真正的初始化测试放在集成测试层。
    _ = App;
}

test "initBedrockClient wires explicit max_tokens into max_tokens_override" {
    const a = std.testing.allocator;
    var io_rt = platform_signal.threadedIo(a, .{});
    defer io_rt.deinit();

    var with_limit_cfg: types.Config = .{};
    with_limit_cfg.max_tokens = 2048;
    var with_limit = initBedrockClient(a, io_rt.io(), "sk-loopback-test-only", "us.anthropic.claude-sonnet-4-6", "http://127.0.0.1:1", with_limit_cfg);
    defer with_limit.deinit();
    try std.testing.expectEqual(@as(?u32, 2048), with_limit.max_tokens_override);

    var without_limit_cfg: types.Config = .{};
    without_limit_cfg.max_tokens = null;
    var without_limit = initBedrockClient(a, io_rt.io(), "sk-loopback-test-only", "us.anthropic.claude-sonnet-4-6", "http://127.0.0.1:1", without_limit_cfg);
    defer without_limit.deinit();
    try std.testing.expectEqual(@as(?u32, null), without_limit.max_tokens_override);
}

test "nextPermMode: Shift+Tab cycles default, acceptEdits, bypassPermissions" {
    try std.testing.expectEqual(types.PermissionMode.accept_edits, App.nextPermMode(.default, true));
    try std.testing.expectEqual(types.PermissionMode.bypass_permissions, App.nextPermMode(.accept_edits, true));
    try std.testing.expectEqual(types.PermissionMode.default, App.nextPermMode(.bypass_permissions, true));
    try std.testing.expectEqual(types.PermissionMode.accept_edits, App.nextPermMode(.prompt, true));
    try std.testing.expectEqual(types.PermissionMode.default, App.nextPermMode(.bypass, true));
    try std.testing.expectEqual(types.PermissionMode.default, App.nextPermMode(.auto, true));
    try std.testing.expectEqual(types.PermissionMode.default, App.nextPermMode(.dont_ask, true));
    try std.testing.expectEqual(
        types.PermissionMode.default,
        App.nextPermMode(App.nextPermMode(App.nextPermMode(.default, true), true), true),
    );
}

test "nextPermMode: a disabled bypassPermissions is skipped" {
    try std.testing.expectEqual(types.PermissionMode.default, App.nextPermMode(.accept_edits, false));
    try std.testing.expectEqual(types.PermissionMode.accept_edits, App.nextPermMode(.default, false));
    try std.testing.expectEqual(
        types.PermissionMode.default,
        App.nextPermMode(App.nextPermMode(.default, false), false),
    );
}

test "U4 A3: reasoning/dirs 单写侧 emit config_changed;setConfigEventSink 同步 mode sink" {
    const ui_event = @import("metacodes-internal").core.protocol.ui_event;
    const Recorder = struct {
        last: ?ui_event.ConfigChange = null,
        count: usize = 0,
        fn emit(ctx: *anyopaque, ev: ui_event.ConfigChange) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.last = ev;
            self.count += 1;
        }
    };
    var rec = Recorder{};
    const sink = ui_event.ConfigEventSink{ .ctx = @ptrCast(&rec), .emitFn = &Recorder.emit };

    // 只初始化 setConfigEventSink/setReasoningEffort/emitConfig 触及的字段(undefined App 技巧)。
    var app: App = undefined;
    app.allocator = std.testing.allocator; // U5 B1:cache seed 用 app.allocator dup
    app.config = types.Config{};
    app.config_event_sink = null;
    app.snapshot_cache = null; // U5 B1:setConfigEventSink 会 seed cache，需初始化
    app.additional_dirs_abs = null; // setConfigEventSink seed 读 additionalDirs()
    app.permission_ctx = permission_mod.createContext(.default, std.testing.allocator);
    // api_client 被 setReasoningEffort 写 reasoning_effort 字段——需真 Client。
    var io_rt = @import("metacodes-internal").platform.signal.threadedIo(std.testing.allocator, .{});
    defer io_rt.deinit();
    app.api_client = client_mod.Client.initWithBaseUrl(std.testing.allocator, io_rt.io(), "k", "m", null);
    defer app.api_client.deinit();

    // 装配 sink:App + permission_ctx 两处同步设。
    app.setConfigEventSink(sink);
    try std.testing.expect(app.permission_ctx.event_sink != null); // mode sink 同步设了

    // reasoning 单写侧 → emit .reasoning
    try app.setReasoningEffort(.high);
    try std.testing.expectEqual(types.ReasoningEffort.high, rec.last.?.reasoning.?);
    try std.testing.expectEqual(@as(usize, 1), rec.count);

    // mode 走 permission_ctx.setMode(setConfigEventSink 已同步)→ emit .mode
    app.permission_ctx.setMode(.auto);
    try std.testing.expectEqual(types.PermissionMode.auto, rec.last.?.mode);
    try std.testing.expectEqual(@as(usize, 2), rec.count);

    // 清 sink:不再 emit
    app.setConfigEventSink(null);
    try app.setReasoningEffort(.low);
    try std.testing.expectEqual(@as(usize, 2), rec.count); // 无变化

    // setConfigEventSink 已 seed cache(dup model/dirs);undefined-App 无 deinit,手动释。
    if (app.snapshot_cache) |*c| c.deinit();
}

test "U5 B1: snapshot_cache slice-safe 并发读——狂 setModel/setDirs 时另线程读+dup 无 UAF/无撕裂" {
    const a = std.testing.allocator;
    var cache = SnapshotCache{ .allocator = a };
    defer cache.deinit();
    cache.setModel("model-A");
    const d0 = [_][]const u8{"/proj"};
    cache.setDirs(&d0);

    // writer 线程:狂 setModel/setDirs(free+reassign 旧 owned)。
    const Writer = struct {
        fn run(c: *SnapshotCache) void {
            var i: usize = 0;
            while (i < 2000) : (i += 1) {
                c.setModel(if (i % 2 == 0) "claude-opus-4-8" else "claude-sonnet-5");
                const dirs = [_][]const u8{ "/a/b/c", "/d/e/f/g" };
                c.setDirs(&dirs);
            }
        }
    };
    var th = try std.Thread.spawn(.{}, Writer.run, .{&cache});

    // reader 线程(本线程):同时锁内 dup 读——每次读出的 model/dirs 必须是完整合法值(不 UAF、
    // 不半新半旧)。若 free vs 读无互斥,这里会崩(UAF)或读到垃圾长度。
    var j: usize = 0;
    while (j < 2000) : (j += 1) {
        const s = try cache.readOwned(a);
        defer {
            a.free(s.model);
            for (s.dirs) |x| a.free(x);
            a.free(s.dirs);
        }
        // model 必是两个合法值之一(完整,非撕裂)。
        try std.testing.expect(std.mem.eql(u8, s.model, "claude-opus-4-8") or
            std.mem.eql(u8, s.model, "claude-sonnet-5") or std.mem.eql(u8, s.model, "model-A"));
        // dirs 每项非空合法(要么初始 /proj，要么新的两项)。
        for (s.dirs) |dir| try std.testing.expect(dir.len > 0);
    }
    th.join();
}

test "U5 B3: 附着无缺口不变式——快照(seq,model)绝不撕出漏读的 config 事件(跨双 mutex happens-before)" {
    // ── 证的东西:附着协议的**无缺口**属性。客户端拿 /state 快照(seq=S)后订阅 `?since=S`,
    // 只会收到 journal 位置 ≥S 的事件;位置 <S 的事件必须**已反映在快照的 model 里**。若快照给出
    // (旧 model, 新 seq),客户端既没在快照里、也不会在流里拿到那次变更 → 永久陈旧(GAP)。
    //
    // ── 不变式靠两个生产排序(本测精确复刻):
    //   写侧 emitConfig(.model):**cache.setModel(m) 先于 journal.append**(app.zig:1310→1314,
    //     WebConfigSink.emit 落 journal)。刷缓存骑 emit。
    //   读侧 StateSource.snapshot:**seq=journal.count() 先于 cache 读**(session.zig:74→76)。
    //   合起来(跨两把锁,靠 journal.mutex 携带 happens-before):快照见 S 条 journal ⇒ append(S-1)
    //   已完成 ⇒ 其前的 setModel(S-1) 对读者可见 ⇒ 读者随后读 cache 得 idx ≥ S-1。故 m ≥ S-1
    //   恒成立(m 可能=S,若第 S 次刷缓存已跑但 append 未落 → 良性双应用,config 事件幂等)。
    //   唯一被禁的组合 (m<S-1) = 漏读,本测断言它永不出现。
    //   **OOM 例外(Linus review MINOR)**:setModel 的 dup OOM 时保留旧值但 emit 仍推进 seq →
    //   降级出 (旧 model, 新 seq) 缺口(同 journal.append 自身 OOM 丢行,整层 best-effort)。本测
    //   在充足内存下证不变式;OOM 路径 setModel 已 warn 记账(不静默)。
    const a = std.testing.allocator;
    const EventJournal = @import("metacodes-internal").util.event_journal.EventJournal; // test-scoped:不进 app.zig 非测试面
    const N: usize = 3000;

    var journal = EventJournal.init(a);
    defer journal.deinit();
    var cache = SnapshotCache{ .allocator = a };
    defer cache.deinit();
    cache.setModel("m0000"); // seed(seq 0 前的初值)

    // 写侧:严格复刻 emitConfig(.model) 排序——先刷缓存,再落 journal。model 名定宽 "mNNNN"
    // 使字符串序==数值序,idx 可解析。
    const Driver = struct {
        fn run(c: *SnapshotCache, j: *EventJournal, n: usize) void {
            var i: usize = 0;
            while (i < n) : (i += 1) {
                var buf: [8]u8 = undefined;
                const m = std.fmt.bufPrint(&buf, "m{d:0>4}", .{i}) catch unreachable;
                c.setModel(m); // ← emitConfig 步①:刷缓存(app.zig:1310)
                j.append(m); //   ← emitConfig 步②:落 journal(app.zig:1314 sink.emit)
            }
        }
    };
    var th = try std.Thread.spawn(.{}, Driver.run, .{ &cache, &journal, N });

    // 读侧:严格复刻 StateSource.snapshot 读序——先取 seq,再读 cache。狂读到 driver 跑完,
    // 每次断言 m ≥ S-1(无缺口)。
    while (true) {
        const seq = journal.count(); // ← snapshot 步①:先取 seq(session.zig:74)
        const s = try cache.readOwned(a); // ← snapshot 步②:后读 cache(session.zig:76)
        defer {
            a.free(s.model);
            for (s.dirs) |x| a.free(x);
            a.free(s.dirs);
        }
        // 解析 model idx("mNNNN" → NNNN)。
        try std.testing.expectEqual(@as(usize, 5), s.model.len);
        const m_idx = try std.fmt.parseInt(usize, s.model[1..], 10);
        // 无缺口:m_idx + 1 ≥ seq(即 m_idx ≥ seq-1)。seq==0 时无约束(m_idx≥0 恒真)。
        if (seq >= 1) try std.testing.expect(m_idx + 1 >= seq);
        if (seq >= N) break; // driver 跑满
    }
    th.join();

    // 终态一致:全部落定后 seq==N,cache==最后一个 model。
    try std.testing.expectEqual(N, journal.count());
    const fin = try cache.readOwned(a);
    defer {
        a.free(fin.model);
        for (fin.dirs) |x| a.free(x);
        a.free(fin.dirs);
    }
    var ebuf: [8]u8 = undefined;
    const expect_last = try std.fmt.bufPrint(&ebuf, "m{d:0>4}", .{N - 1});
    try std.testing.expectEqualStrings(expect_last, fin.model);
}

test "U5 B3(判别性): 确定性证明读序**必须** seq→cache——正序永不缺口,逆序会缺口" {
    // 上一条并发压测只证"无崩溃/无撕裂";它**不判别**读序(逆序在锁竞争+窄窗口下也几乎不缺口)。
    // 本条用**手动步进**驱动器消除竞态,确定性地证明:
    //   · 正序(seq 先) → 即便驱动器随后猛进,快照 m_idx ≥ seq-1 恒成立(无缺口)。
    //   · 逆序(cache 先) → 驱动器在两读之间步进 → 快照给出(旧 model, 新 seq)= 缺口。
    // 这是"读序 load-bearing"的真凭据,非并发运气。
    const a = std.testing.allocator;
    const EventJournal = @import("metacodes-internal").util.event_journal.EventJournal;

    var journal = EventJournal.init(a);
    defer journal.deinit();
    var cache = SnapshotCache{ .allocator = a };
    defer cache.deinit();

    // 手动步进 = emitConfig(.model) 一次:先刷缓存,再落 journal。
    const step = struct {
        fn do(c: *SnapshotCache, j: *EventJournal, i: usize) void {
            var buf: [8]u8 = undefined;
            const m = std.fmt.bufPrint(&buf, "m{d:0>4}", .{i}) catch unreachable;
            c.setModel(m);
            j.append(m);
        }
    }.do;
    const readIdx = struct {
        fn go(c: *SnapshotCache, alloc: std.mem.Allocator) usize {
            const s = c.readOwned(alloc) catch unreachable;
            defer {
                alloc.free(s.model);
                for (s.dirs) |x| alloc.free(x);
                alloc.free(s.dirs);
            }
            return std.fmt.parseInt(usize, s.model[1..], 10) catch unreachable;
        }
    }.go;

    step(&cache, &journal, 0); // cache=m0, count=1
    step(&cache, &journal, 1); // cache=m1, count=2

    // ── 正序:seq 先,cache 后。两读之间驱动器猛进 2 步 → model 只会更新,绝不缺口。
    {
        const seq = journal.count(); // =2
        step(&cache, &journal, 2); // 驱动器插进(cache=m2,count=3)
        step(&cache, &journal, 3); // (cache=m3,count=4)
        const m_idx = readIdx(&cache, a); // 读到 m3(=3)
        try std.testing.expect(m_idx + 1 >= seq); // 3+1 ≥ 2 ✓ 无缺口(model 反而超前)
    }

    // ── 逆序:cache 先,seq 后。两读之间驱动器插进 2 步 → 快照(旧 model, 新 seq)= 缺口。
    {
        const m_idx = readIdx(&cache, a); // 此刻 cache=m3 → 3
        step(&cache, &journal, 4); // 驱动器插进(count=5)
        step(&cache, &journal, 5); // (count=6)
        const seq = journal.count(); // =6
        // 逆序下 m_idx(3)+1=4 < seq(6) → 缺口成立。断言"逆序确实撕出缺口"(证读序 load-bearing)。
        try std.testing.expect(m_idx + 1 < seq);
    }
}

test "U2 S1: compactWindow 结构化返回 {dropped,before,after}(loop/web 共用)" {
    const a = std.testing.allocator;
    var app: App = undefined;
    app.conversation = Conversation.init(a);
    app.file_change_journal = @import("metacodes-internal").core.file_change.Journal.init(std.heap.c_allocator);
    defer app.conversation.deinit();
    // 空对话:compact 无可丢 → dropped=0, before=after=0(投影语义,活跃计数)
    const r = app.compactWindow(0);
    try std.testing.expectEqual(@as(usize, 0), r.dropped);
    try std.testing.expectEqual(r.before, r.after); // 空窗口不缩
}

test "compactWindow drops the older half only past the threshold it is given" {
    const a = std.testing.allocator;
    var app: App = undefined;
    app.conversation = Conversation.init(a);
    app.transcript_writer = null;
    app.transcript_not_opened = null;
    defer app.conversation.deinit();
    for (0..6) |i| try app.conversation.appendText(if (i % 2 == 0) .user else .assistant, "a message long enough to count");
    const used = app.contextTokens();
    const kept = app.compactWindow(used);
    try std.testing.expectEqual(@as(usize, 0), kept.dropped);
    try std.testing.expectEqual(used, kept.context_tokens);
    try std.testing.expectEqual(used, kept.threshold);
    try std.testing.expectEqual(@as(usize, 6), kept.after);
    const r = app.compactWindow(used - 1);
    try std.testing.expectEqual(@as(usize, 6), r.before);
    try std.testing.expectEqual(@as(usize, 3), r.dropped);
    try std.testing.expectEqual(@as(usize, 3), r.after);
}

test "compactWindow reports save_warning when transcript persistence fails" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buf);

    var app: App = undefined;
    app.conversation = Conversation.init(a);
    defer app.conversation.deinit();
    app.transcript_writer = try transcript.Writer.init(a, "/dummy/cwd", .{ .path = root_buf[0..root_len] }, "test-model", transcript.genSessionId());
    defer if (app.transcript_writer) |*w| w.deinit();
    app.transcript_not_opened = null;

    for (0..6) |i| try app.conversation.appendText(if (i % 2 == 0) .user else .assistant, "a message long enough to count");
    try std.testing.expectEqual(transcript.FlushOutcome.written, app.saveTranscript());

    const blocker = try std.fmt.allocPrintSentinel(a, "{s}/meta.json.tmp", .{app.transcript_writer.?.dir}, 0);
    defer a.free(blocker);
    try std.testing.expectEqual(@as(c_int, 0), pfs.mkdir(blocker.ptr, 0o700));
    defer _ = pfs.rmdir(blocker.ptr);

    const r = app.compactWindow(0);
    try std.testing.expectEqual(@as(usize, 3), r.dropped);
    try std.testing.expect(r.save_warning != null);
    try std.testing.expect(app.transcript_writer.?.meta_owed);

    try std.testing.expectEqual(@as(c_int, 0), pfs.rmdir(blocker.ptr));
    app.transcript_writer.?.settleMeta(&app.conversation);
    try std.testing.expect(!app.transcript_writer.?.meta_owed);

    var reopened = Conversation.init(a);
    defer reopened.deinit();
    try transcript.loadTranscript(&reopened, app.transcript_writer.?.dir, a);
    try std.testing.expectEqual(@as(usize, 3), reopened.compact_boundary);
}

test "U2 S2: permission_mode 单一源 — permMode 读 ctx,cyclePermMode 只写 ctx,工具 setMode 即时反映" {
    // cyclePermMode 只触及 permission_ctx → 用 undefined App 只初始化这一个字段
    // (其余字段永不被读,安全)。锁住"config.permission_mode 不再是运行时真理源"这个不变式。
    var app: App = undefined;
    app.permission_ctx = permission_mod.createContext(.default, std.testing.allocator);

    try std.testing.expectEqual(types.PermissionMode.default, app.permMode());
    app.cyclePermMode(); // default → accept_edits
    try std.testing.expectEqual(types.PermissionMode.accept_edits, app.permMode());
    app.cyclePermMode();
    try std.testing.expectEqual(types.PermissionMode.bypass_permissions, app.permMode());
    app.cyclePermMode();
    try std.testing.expectEqual(types.PermissionMode.default, app.permMode());

    // task#14 修复机制:直写 permission_ctx.mode 的路径,permMode()=ctx 即时反映
    // (旧版靠 loop.zig sync-back 补 config,web 漏了它致 /state 陈旧)。
    app.permission_ctx.setMode(.auto);
    try std.testing.expectEqual(types.PermissionMode.auto, app.permMode()); // web /state 现在读这个,不陈旧
}

test "cyclePermMode: a disabled bypassPermissions is skipped" {
    const settings_mod = @import("metacodes-internal").permission.settings;
    var layers = [_]settings_mod.Layer{.{ .source = .user, .allow = &.{}, .ask = &.{}, .deny = &.{}, .disable_bypass_permissions_mode = true }};
    var merged = settings_mod.MergedSettings{ .layers = &layers, .allocator = std.testing.allocator };
    var app: App = undefined;
    app.permission_ctx = permission_mod.createContext(.accept_edits, std.testing.allocator);
    app.permission_ctx.settings = &merged;
    app.cyclePermMode();
    try std.testing.expectEqual(types.PermissionMode.default, app.permMode());
    app.cyclePermMode();
    try std.testing.expectEqual(types.PermissionMode.accept_edits, app.permMode());
}

test "U3 syncModelMirrors: 所有 model 镜像同步(含 swarm.model,Linus U3 抓的第7点)" {
    const a = std.testing.allocator;
    var io_rt = @import("metacodes-internal").platform.signal.threadedIo(a, .{});
    defer io_rt.deinit();
    const io = io_rt.io();

    // client(借用镜像)+ agent_jobs(dupe 自持镜像)+ swarm(借用镜像,U3 前漏同步)。
    var client = client_mod.Client.initWithBaseUrl(a, io, "test-key", "model-A", null);
    defer client.deinit();
    var jobs = try @import("metacodes-internal").core.agent_job_registry.AgentJobRegistry.init(a, "test-key", null, "model-A", .anthropic);
    defer jobs.deinit();
    var swarm = @import("metacodes-internal").swarm.context.SwarmContext{ .allocator = a, .model = "model-A" };

    // 切到 model-B:seam 必须把全部镜像刷成 B。
    try App.syncModelMirrors("model-B", &client, null, null, null, null, &jobs, &swarm);

    try std.testing.expectEqualStrings("model-B", client.model);
    try std.testing.expectEqualStrings("model-B", jobs.model); // agent_jobs 内部 dupe
    try std.testing.expectEqualStrings("model-B", swarm.model); // 第7镜像:teammate provider 用它
}

fn stringField(value: ?std.json.Value) ?[]const u8 {
    const found = value orelse return null;
    return switch (found) {
        .string => |text| text,
        else => null,
    };
}

test "refreshConfiguredCatalogs ignores config.json nested 300 levels deep" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const deep = try json_depth.nested(a, "{\"provider_catalogs\":{\"example\":{\"models_url\":\"http://127.0.0.1:1/models\"}},\"x\":", 300, "}");
    defer a.free(deep);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "config.json", .data = deep });
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    const prev = try platform_paths.envOwnedZ(a, provider_config_store.CONFIG_PATH_ENV);
    defer {
        platform_paths.setEnvUtf8(provider_config_store.CONFIG_PATH_ENV, if (prev) |p| @as([]const u8, p) else null) catch {};
        if (prev) |p| a.free(p);
    }
    try platform_paths.setEnvUtf8(provider_config_store.CONFIG_PATH_ENV, null);

    var app: App = undefined;
    app.allocator = a;
    app.config = .{ .state_root = root };
    var result: provider_commands.Refresh = .{};
    try app.refreshConfiguredCatalogs(&result);
    try std.testing.expectEqual(@as(usize, 0), result.count);
    try std.testing.expect(result.last_error == null);
}

test "loadPermissionRules refuses config.json nested 300 levels deep" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const deep = try json_depth.nested(a, "{\"permission_rules\":[{\"match\":{\"tool\":\"Bash\"},\"decision\":\"deny\"}],\"x\":", 300, "}");
    defer a.free(deep);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "config.json", .data = deep });
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];

    var app: App = undefined;
    app.allocator = a;
    app.config = .{ .state_root = root };
    try std.testing.expectError(error.JsonNestingTooDeep, app.loadPermissionRules());
}

test "restoreSessionSelection replaces retired Metask session model without altering global config and falls back when no family exists" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    try tmp.dir.createDirPath(std.testing.io, "session-dir");
    const session_dir = try std.fs.path.join(a, &.{ root, "session-dir" });
    defer a.free(session_dir);

    const gw = "http://127.0.0.1:9";
    const old_kept = "{\"object\":\"list\",\"data\":[{\"id\":\"DeepSeek-V4.1-Flash-1017\"}]}";
    const live_with_family =
        "{\"object\":\"list\",\"data\":[{\"id\":\"DeepSeek-V4.1-Flash-1214\"," ++
        "\"capabilities\":{\"reasoning\":{\"supported\":true,\"translated\":true,\"efforts\":[\"low\",\"medium\",\"high\"],\"default_effort\":\"medium\"}}}," ++
        "{\"id\":\"glm-5\"}]}";
    const live_no_reasoning = "{\"object\":\"list\",\"data\":[{\"id\":\"DeepSeek-V4.1-Flash-1214\"},{\"id\":\"glm-5\"}]}";
    const live_without_family = "{\"object\":\"list\",\"data\":[{\"id\":\"glm-5.4\"}]}";

    const auth_before = "{\"selected_model\":\"glm-5\",\"reasoning_effort\":\"low\"}\n";
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "auth.json", .data = auth_before });
    const config_before = "{\"schema_version\":1}\n";
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "config.json", .data = config_before });

    var session = try provider_oauth_mod.Session.initHome(a, root, provider_ids_mod.Slug.lit("metask"));
    defer session.deinit();
    try session.importOutcome(.{
        .access_token = "at-resume-test",
        .refresh_token = "rt-resume-test",
        .expires_in_seconds = 3600,
        .gateway_url = gw,
    }, @import("metacodes-internal").util.time.nowUnix());

    const seed_host = try provider_host_mod.Host.create(a);
    defer seed_host.destroy();
    try seed_host.ingestMetask(gw, old_kept, .messages_and_chat);
    const old_offer = for (seed_host.kernel.catalogSnapshot().items()) |*offer| {
        if (offer.provider_id.eqlText("metask") and std.mem.eql(u8, offer.request_model_id, "DeepSeek-V4.1-Flash-1017")) break offer;
    } else return error.TestUnexpectedResult;
    var pinned = provider_selection_mod.RuntimeSelection.pinned(old_offer.offer_id, old_offer.offer_revision, .session);
    try pinned.controls.set("reasoning_effort", try @import("metacodes-internal").provider.controls.Value.fromText("xhigh"));

    var sel_store = try provider_config_store.Store.initSessionFile(a, session_dir);
    defer sel_store.deinit();
    _ = try provider_config_store.setSessionSelection(&sel_store, pinned, null, null);

    const prev_kg_autostart = try platform_paths.envOwnedZ(a, "METACODES_KG_AUTOSTART");
    defer {
        platform_paths.setEnvUtf8("METACODES_KG_AUTOSTART", if (prev_kg_autostart) |p| @as([]const u8, p) else null) catch {};
        if (prev_kg_autostart) |p| a.free(p);
    }
    try platform_paths.setEnvUtf8("METACODES_KG_AUTOSTART", "0");

    var io_rt = @import("metacodes-internal").platform.signal.threadedIo(a, .{});
    defer io_rt.deinit();

    var config = types.Config{
        .state_root = root,
        .sessions_root = root,
        .provider_profile = "metask",
        .resolved_provider_id = "metask",
        .metask_oauth_selected = true,
        .base_url = gw ++ "/v1/messages",
        .model = "glm-5",
        .model_explicit = true,
        .mcp_connect = .disabled,
        .lsp_enabled = false,
    };
    const app_ok = try App.initWithOptions(a, io_rt.io(), config, "at-resume-test", .{
        .metask_start_listing = .{ .live = .{ .body = live_with_family, .at_ms = 1, .complete = true, .previous_kept = old_kept } },
    });
    defer app_ok.deinit();
    try app_ok.setSessionSelectionDir(session_dir);
    try std.testing.expect(try app_ok.restoreSessionSelection());
    try std.testing.expectEqualStrings("DeepSeek-V4.1-Flash-1214", app_ok.activeModel());
    try std.testing.expectEqual(@as(?types.ReasoningEffort, .medium), app_ok.config.reasoning_effort);

    const auth_after = try tmp.dir.readFileAlloc(std.testing.io, "auth.json", a, .limited(4096));
    defer a.free(auth_after);
    try std.testing.expectEqualStrings(auth_before, auth_after);
    const config_after = try tmp.dir.readFileAlloc(std.testing.io, "config.json", a, .limited(4096));
    defer a.free(config_after);
    try std.testing.expectEqualStrings(config_before, config_after);

    var config_no_reason = config;
    config_no_reason.reasoning_effort = .high;
    const app_no_reason = try App.initWithOptions(a, io_rt.io(), config_no_reason, "at-resume-test", .{
        .metask_start_listing = .{ .live = .{ .body = live_no_reasoning, .at_ms = 1, .complete = true, .previous_kept = old_kept } },
    });
    defer app_no_reason.deinit();
    try app_no_reason.setSessionSelectionDir(session_dir);
    try std.testing.expect(try app_no_reason.restoreSessionSelection());
    try std.testing.expectEqualStrings("DeepSeek-V4.1-Flash-1214", app_no_reason.activeModel());
    try std.testing.expectEqual(@as(?types.ReasoningEffort, null), app_no_reason.config.reasoning_effort);

    config.model = "glm-5.4";
    const app_none = try App.initWithOptions(a, io_rt.io(), config, "at-resume-test", .{
        .metask_start_listing = .{ .live = .{ .body = live_without_family, .at_ms = 1, .complete = true, .previous_kept = old_kept } },
    });
    defer app_none.deinit();
    try app_none.setSessionSelectionDir(session_dir);
    try std.testing.expectError(error.SessionSelectionUnavailable, app_none.restoreSessionSelection());
    try std.testing.expectEqualStrings("glm-5.4", app_none.activeModel());

    var config_custom = config;
    config_custom.model = "glm-5";
    const app_custom = try App.initWithOptions(a, io_rt.io(), config_custom, "at-resume-test", .{
        .metask_start_listing = .{ .live = .{ .body = live_with_family, .at_ms = 1, .complete = true, .previous_kept = old_kept } },
        .metask_custom_base_url = true,
    });
    defer app_custom.deinit();
    try app_custom.setSessionSelectionDir(session_dir);
    try std.testing.expectError(error.SessionSelectionUnavailable, app_custom.restoreSessionSelection());
    try std.testing.expectEqualStrings("glm-5", app_custom.activeModel());

    const dual_old_kept =
        "{\"object\":\"list\",\"data\":[{\"id\":\"DeepSeek-V4.1-Flash-1017\"," ++
        "\"capabilities\":{\"endpoints\":{\"messages\":{\"supported\":true},\"chat_completions\":{\"supported\":true}}}}]}";
    const dual_live =
        "{\"object\":\"list\",\"data\":[{\"id\":\"DeepSeek-V4.1-Flash-1214\"," ++
        "\"capabilities\":{\"endpoints\":{\"messages\":{\"supported\":true},\"chat_completions\":{\"supported\":true}}}},{\"id\":\"glm-5\"}]}";
    const chat_seed_host = try provider_host_mod.Host.create(a);
    defer chat_seed_host.destroy();
    try chat_seed_host.ingestMetask(gw, dual_old_kept, .messages_and_chat);
    const old_chat_offer = for (chat_seed_host.kernel.catalogSnapshot().items()) |*offer| {
        if (offer.provider_id.eqlText("metask") and
            std.mem.eql(u8, offer.request_model_id, "DeepSeek-V4.1-Flash-1017") and
            std.mem.eql(u8, offer.protocol, "openai_chat")) break offer;
    } else return error.TestUnexpectedResult;
    const pinned_chat = provider_selection_mod.RuntimeSelection.pinned(old_chat_offer.offer_id, old_chat_offer.offer_revision, .session);
    _ = try provider_config_store.setSessionSelection(&sel_store, pinned_chat, null, null);
    var config_chat = config;
    config_chat.model = "glm-5";
    const app_chat = try App.initWithOptions(a, io_rt.io(), config_chat, "at-resume-test", .{
        .metask_start_listing = .{ .live = .{ .body = dual_live, .at_ms = 1, .complete = true, .previous_kept = dual_old_kept } },
    });
    defer app_chat.deinit();
    try app_chat.setSessionSelectionDir(session_dir);
    try std.testing.expect(try app_chat.restoreSessionSelection());
    try std.testing.expectEqualStrings("DeepSeek-V4.1-Flash-1214", app_chat.activeModel());
    try std.testing.expectEqual(types.ProviderKind.openai, app_chat.config.provider_kind);
}

test "initWithOptions switches retired built-in Metask global_selection after swarm and transcript init" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];

    const gw = "http://127.0.0.1:9";
    const live_models =
        "{\"object\":\"list\",\"data\":[{\"id\":\"claude-sonnet-4-20250929\"," ++
        "\"capabilities\":{\"reasoning\":{\"supported\":true,\"translated\":true,\"efforts\":[\"low\",\"medium\",\"high\"],\"default_effort\":\"medium\"}}}]}";

    var session = try provider_oauth_mod.Session.initHome(a, root, provider_ids_mod.Slug.lit("metask"));
    defer session.deinit();
    try session.importOutcome(.{
        .access_token = "at-builtin-test",
        .refresh_token = "rt-builtin-test",
        .expires_in_seconds = 3600,
        .gateway_url = gw,
    }, @import("metacodes-internal").util.time.nowUnix());

    const prev_kg_autostart = try platform_paths.envOwnedZ(a, "METACODES_KG_AUTOSTART");
    defer {
        platform_paths.setEnvUtf8("METACODES_KG_AUTOSTART", if (prev_kg_autostart) |p| @as([]const u8, p) else null) catch {};
        if (prev_kg_autostart) |p| a.free(p);
    }
    try platform_paths.setEnvUtf8("METACODES_KG_AUTOSTART", "0");

    var io_rt = @import("metacodes-internal").platform.signal.threadedIo(a, .{});
    defer io_rt.deinit();

    const base_cfg = types.Config{
        .state_root = root,
        .sessions_root = root,
        .provider_profile = "metask",
        .resolved_provider_id = "metask",
        .metask_oauth_selected = true,
        .base_url = gw ++ "/v1/messages",
        .model = "claude-sonnet-4-20250514",
        .model_explicit = true,
        .reasoning_effort = .xhigh,
        .mcp_connect = .disabled,
        .lsp_enabled = false,
    };

    const app = try App.initWithOptions(a, io_rt.io(), base_cfg, "at-builtin-test", .{
        .metask_start_listing = .{ .live = .{ .body = live_models, .at_ms = 1, .complete = true, .previous_kept = null } },
        .check_retired_stored_global = true,
        .cli_reasoning_effort_explicit = false,
    });
    defer app.deinit();
    try std.testing.expectEqualStrings("claude-sonnet-4-20250929", app.activeModel());
    try std.testing.expectEqualStrings("claude-sonnet-4-20250929", app.swarm.model);
    try std.testing.expectEqual(@as(?types.ReasoningEffort, .medium), app.config.reasoning_effort);
    try std.testing.expectEqual(@as(?types.ReasoningEffort, .medium), app.api_client.reasoning_effort);
    try std.testing.expect(app.transcript_conflict == null);

    const app_cli_effort = try App.initWithOptions(a, io_rt.io(), base_cfg, "at-builtin-test", .{
        .metask_start_listing = .{ .live = .{ .body = live_models, .at_ms = 1, .complete = true, .previous_kept = null } },
        .check_retired_stored_global = true,
        .cli_reasoning_effort_explicit = true,
    });
    defer app_cli_effort.deinit();
    try std.testing.expectEqualStrings("claude-sonnet-4-20250929", app_cli_effort.activeModel());
    try std.testing.expectEqualStrings("claude-sonnet-4-20250929", app_cli_effort.swarm.model);
    try std.testing.expectEqual(@as(?types.ReasoningEffort, .xhigh), app_cli_effort.config.reasoning_effort);
    try std.testing.expectEqual(@as(?types.ReasoningEffort, .xhigh), app_cli_effort.api_client.reasoning_effort);
    try std.testing.expect(app_cli_effort.transcript_conflict == null);
}
