const std = @import("std");

/// See `Config.mcp_connect`.
pub const McpConnect = enum { app_init, first_request, disabled };

pub const KgConnect = enum { app_init, first_request };

pub const PreviewFeature = enum {
    execute_code,
    teamwork,
    comment_guard,
    background_watchdog,
    monitor_events,

    pub fn parse(name: []const u8) ?PreviewFeature {
        return std.meta.stringToEnum(PreviewFeature, name);
    }
};

pub const PreviewFeatures = packed struct(u8) {
    execute_code: bool = false,
    teamwork: bool = false,
    comment_guard: bool = false,
    background_watchdog: bool = false,
    monitor_events: bool = false,
    _unused: u3 = 0,

    comptime {
        for (@typeInfo(PreviewFeatures).@"struct".fields) |field| {
            if (!std.mem.eql(u8, field.name, "_unused") and std.meta.stringToEnum(PreviewFeature, field.name) == null)
                @compileError("PreviewFeatures." ++ field.name ++ " has no PreviewFeature");
        }
    }

    pub const none: PreviewFeatures = .{};
    pub const all: PreviewFeatures = blk: {
        var features: PreviewFeatures = .{};
        for (std.enums.values(PreviewFeature)) |feature| @field(features, @tagName(feature)) = true;
        break :blk features;
    };

    pub fn has(self: PreviewFeatures, feature: PreviewFeature) bool {
        return switch (feature) {
            inline else => |tag| @field(self, @tagName(tag)),
        };
    }

    pub fn with(self: PreviewFeatures, feature: PreviewFeature, on: bool) PreviewFeatures {
        var out = self;
        switch (feature) {
            inline else => |tag| @field(out, @tagName(tag)) = on,
        }
        return out;
    }

    pub const max_arg_len = blk: {
        var len = "--preview".len;
        for (std.enums.values(PreviewFeature)) |feature| len += 1 + @tagName(feature).len;
        break :blk len;
    };

    pub fn enableArg(self: PreviewFeatures, buf: *[max_arg_len]u8) []const u8 {
        var w: std.Io.Writer = .fixed(buf);
        w.writeAll("--preview") catch unreachable;
        var separator: u8 = '=';
        for (std.enums.values(PreviewFeature)) |feature| {
            if (!self.has(feature)) continue;
            w.writeByte(separator) catch unreachable;
            w.writeAll(@tagName(feature)) catch unreachable;
            separator = ',';
        }
        return w.buffered();
    }

    pub fn eql(self: PreviewFeatures, other: PreviewFeatures) bool {
        return self.bits() == other.bits();
    }

    fn bits(self: PreviewFeatures) u8 {
        return @bitCast(self);
    }

    fn fromBits(value: u8) PreviewFeatures {
        return @bitCast(value & all.bits());
    }
};

pub const PreviewSetting = struct {
    chosen: PreviewFeatures = .none,
    value: PreviewFeatures = .none,

    pub const inherit: PreviewSetting = .{};
    pub const enabled: PreviewSetting = .{ .chosen = .all, .value = .all };
    pub const disabled: PreviewSetting = .{ .chosen = .all, .value = .none };

    pub const ArgError = error{UnknownPreviewFeature};

    pub fn set(self: *PreviewSetting, feature: PreviewFeature, on: bool) void {
        self.chosen = self.chosen.with(feature, true);
        self.value = self.value.with(feature, on);
    }

    pub fn applyArg(self: *PreviewSetting, arg: []const u8) ArgError!bool {
        if (std.mem.eql(u8, arg, "--preview")) {
            self.* = .enabled;
        } else if (std.mem.eql(u8, arg, "--no-preview")) {
            self.* = .disabled;
        } else if (std.mem.startsWith(u8, arg, "--preview=")) {
            try self.setList(arg["--preview=".len..], true);
        } else if (std.mem.startsWith(u8, arg, "--no-preview=")) {
            try self.setList(arg["--no-preview=".len..], false);
        } else return false;
        return true;
    }

    fn setList(self: *PreviewSetting, list: []const u8, on: bool) ArgError!void {
        var next = self.*;
        var names = std.mem.splitScalar(u8, list, ',');
        while (names.next()) |name| next.set(PreviewFeature.parse(name) orelse return error.UnknownPreviewFeature, on);
        self.* = next;
    }

    pub fn overlay(base: PreviewSetting, top: PreviewSetting) PreviewSetting {
        const top_mask = top.chosen.bits();
        return .{
            .chosen = PreviewFeatures.fromBits(base.chosen.bits() | top_mask),
            .value = PreviewFeatures.fromBits((base.value.bits() & ~top_mask) | (top.value.bits() & top_mask)),
        };
    }

    pub fn isComplete(self: PreviewSetting) bool {
        return self.chosen.eql(.all);
    }

    pub fn resolve(self: PreviewSetting, persisted: ?PreviewFeatures) PreviewSetting {
        const saved: PreviewSetting = .{ .chosen = .all, .value = persisted orelse .none };
        return saved.overlay(self);
    }

    pub fn features(self: PreviewSetting) PreviewFeatures {
        return PreviewFeatures.fromBits(self.value.bits() & self.chosen.bits());
    }
};

/// 通用配置
pub const Config = struct {
    /// 第一个无法识别的命令行参数(fail-closed:main 检查后报错退出)。
    /// 静默吞掉未知 flag 会让 treatment/评估参数拼错时无声降级——参数面
    /// 是外部契约,必须拒绝而不是忽略。
    parse_error: ?[]const u8 = null,
    api_key: ?[]const u8 = null,
    /// Stable actor-visible identity used only in the system prompt.  The
    /// transport/request model remains `model`; keeping these separate lets a
    /// proxy use run-specific route names without leaking them into the
    /// cacheable prompt prefix.
    model_display_name: ?[]const u8 = null,
    model: []const u8 = "claude-sonnet-4-20250514",
    model_explicit: bool = false,
    reasoning_effort: ?ReasoningEffort = null,
    /// 方言字段覆盖(null = profile 默认,见 RequestOverrides)。
    /// CLI --temperature/--top-p/--prompt-cache-key/--parallel-tool-calls/--response-format 填充。
    /// App.init 塞 OpenAIClient/GeminiClient.overrides(Anthropic 不支持方言字段,忽略)。
    temperature: ?f32 = null,
    top_p: ?f32 = null,
    prompt_cache_key: ?[]const u8 = null,
    parallel_tool_calls: ?bool = null,
    /// "json_object" / "json_schema"。null = 不发 response_format。
    response_format: ?[]const u8 = null,
    /// 每次请求的 max_tokens。null = 根据 model 自动挑（util/model.zig 查表）；
    /// 非 null = 用户 CLI 明确指定的值，尊重覆盖。
    max_tokens: ?u32 = null,
    permission_mode: PermissionMode = .prompt,
    no_theme: bool = false,
    verbose: bool = false,
    /// LSP 集成(被动诊断 + 符号来源)。**默认开**;`--no-lsp` 关闭(`--lsp` 保留为显式开启,
    /// 可覆盖前面的 `--no-lsp`)。
    ///
    /// 为什么从 opt-in 翻成默认开(issue #17 follow-on):`1515b34` 砍掉 tree-sitter 后,
    /// CodeMap / FindSymbol / Read-outline / Edit 写后诊断**四项能力全部只剩 LSP 一个来源**,
    /// 默认关 = 默认降级。而真正的启用门在运行期且早就齐了——注册 server + 二进制已装
    /// (`servers.binaryAvailable`)+ 在 git workspace 内 + 命中 root marker,再加惰性 spawn /
    /// idle 回收 / client 上限 / broken-set。没装 language server 或不在项目里的机器,开着也不
    /// 会起任何进程。这个 flag 因此是一道多余的第二重门,唯一实际效果就是把默认钉在关。
    ///
    /// **代价(登记,不是默认关的理由)**:装了 server 的项目里,每次 Edit/Write 写盘**后**会
    /// 串行等 delta 诊断。那两个超时(warm ≤14s / 冷 spawn ≤26s)是**上限不是典型值**——本仓
    /// 实测 zls:冷 112ms、warm 52ms。重量级 server(rust-analyzer/clangd 建索引)会显著更贵,
    /// 上限兜底。盘写本身不被阻塞,等待可被 Ctrl+C 打断。见 `lsp/service.zig` 顶部 Linus #4。
    /// 嫌慢就 `--no-lsp`。
    lsp_enabled: bool = true,
    /// When the MCP servers configured for the session must have connected.
    /// `app_init`: App.init waits for them (every frontend but the
    /// interactive REPL). `first_request`: App.init returns while they
    /// connect and the REPL joins them before it assembles its first request
    /// (`App.publishMcpServers`), so its prompt never waits on a server.
    /// `disabled`: do not discover or launch outbound MCP servers; still
    /// publish the built-in tool surface during App.init. Teamwork controls
    /// its own tools and must not recursively import its Manager endpoint.
    mcp_connect: McpConnect = .app_init,
    kg_connect: KgConnect = .app_init,
    /// Swarm(teams/teammates):`--agent-teams` 开启。opt-in——默认关,不污染单 agent 会话
    /// 的工具菜单(对齐 cc agentSwarmsEnabled 门)。
    agent_teams: bool = false,
    /// Independent, opt-in runtime decision reuse and offline learned RSI.
    harnessmm: bool = false,
    rsi: bool = false,
    rsi_policy_path: ?[]const u8 = null,
    /// Long-horizon evaluation ablation. `native` preserves the product's normal
    /// behavior; the three explicit arms are injected only by the evaluation
    /// runner so one binary can be compared without revision drift.
    long_horizon_arm: LongHorizonArm = .native,
    /// SW6 进程外 teammate 身份(lead fork+exec 时经 CLI 注入;非 null → 进 teammate 进程模式,
    /// 不进 REPL)。teammate_name 非空即触发。cwd 非空则启动时 chdir(worktree 隔离)。
    teammate_name: []const u8 = "",
    teammate_team: []const u8 = "",
    teammate_parent_session: []const u8 = "",
    teammate_lease_id: []const u8 = "",
    teammate_cwd: []const u8 = "",
    teammate_key_fd: ?c_int = null,
    teammate_key_route: ?[]const u8 = null,
    /// SW6:lead 用 `--teammate-mode process` 让 Task(name) spawn 进程外 teammate(fork+exec +
    /// worktree 隔离)而非进程内线程。默认 false(进程内,SW1)。
    teammate_out_of_process: bool = false,
    /// Headless 模式：非 null 时跑单次 prompt 后退出，不进 REPL。
    /// 来源：`-p "..."` / `--print "..."`，或 `-`（从 stdin 读全部）。
    prompt: ?[]const u8 = null,
    /// headless 多模态输入(issue #10):`--image <path>`(可重复)。与 prompt 一起
    /// 构成一条按序 text+images 的 user 消息。多个路径用 `\x00` 分隔拼一串
    /// (同 add_dirs 的 appendNulList 约定)。null = 无图像。
    images: ?[]const u8 = null,
    /// `--json`：headless 下用 NDJSON 事件流输出，便于 CI/脚本消费。
    json_output: bool = false,
    /// `--stream-json`:headless 运行期实时 NDJSON 事件流(text/tool/usage/turn),
    /// 每事件一行随发随写——外部看护可 tail 定位/止损,不必等收尾 result 行。
    stream_json: bool = false,
    /// `--dump-prompt`：构造完 system prompt + 工具 defs 后打印到 stdout 并退出，
    /// 不发网络、不需 API key。用于验证提示词×工具复刻。
    dump_prompt: bool = false,
    /// `--dump-prompt --sections`:按命名段(id/order/class/origin/sha256)逐段打印(#184)。
    dump_prompt_sections: bool = false,
    /// `--dump-plugins`:打印版本化 immutable plugin inventory JSON 后退出。
    dump_plugins: bool = false,
    /// `--check-providers`: validate the provider configuration and print every
    /// route it produces, then exit. No network I/O.
    check_providers: bool = false,
    /// `--version`:打印 `metacodes <semver>` 到 stdout 后退出(parse 只置位,
    /// main 早退打印,保持 parseArgsForTest 可测)。
    show_version: bool = false,
    /// `--web [port]`:起 web UI(HTTP+SSE)驱动 agent loop,不进 TUI REPL。
    /// null = 不启用;0 = 内核分配端口(启动时打印真实端口)。
    web_port: ?u16 = null,
    /// **U10-D:`serve [port]`**:daemon 模式(经 SessionRegistry+SessionHost 跑 session,SIGINT 优雅
    /// 关停)。当前单 session MVP(多 session /s/<id>/* = U10-C)。null=不启用;0=内核分配端口。
    serve_port: ?u16 = null,
    /// **U10-C/#254:`serve --sessions N`**:the multi-session daemon (serveMulti:
    /// sessions under /s/<id>/*, created and destroyed over HTTP) with N
    /// sessions built at startup (N ≥ 0). null = not given: plain `serve` is
    /// the single-session daemon unless `--uds` is set (then N = 1).
    serve_sessions: ?usize = null,
    /// **#254:`serve --max-sessions M`**:the multi-session daemon's cap on
    /// live sessions (M ≥ 1, M ≥ N). null = serve_multi.DEFAULT_MAX_SESSIONS.
    serve_max_sessions: ?usize = null,
    /// **U10-B:`serve --uds <path>`**:daemon 附加一条 UDS+NDJSON 本地绑定(gui/语音 UI 首选,与 web
    /// 并存)。非 null 即启用(强制走 serveMulti,即便 N=1)。POSIX only(Windows 走 web)。null=不启用。
    uds_path: ?[]const u8 = null,
    /// `--web-bind <addr>`, else `METACODES_WEB_BIND` (#253): the IP literal the
    /// HTTP surface of `--web`/`serve` binds (port from `--web`/`serve`).
    /// null = 127.0.0.1. Parsed when read, so a bad value fails before startup;
    /// a non-loopback address needs `web_token` or `web_allow_unauth`.
    web_bind: ?std.Io.net.IpAddress = null,
    /// `--web-token <t>`, else `METACODES_WEB_TOKEN` (#252): the bearer token
    /// every HTTP route but `GET /health` requires. null = no authentication.
    /// Never printed or logged. The flag is visible in `ps`; prefer the env var.
    web_token: ?[]const u8 = null,
    /// `--web-allow-unauth` (#253): accept a non-loopback `web_bind` without a
    /// token, handing the session to anyone who reaches the port.
    web_allow_unauth: bool = false,
    /// **task#20:`--session <id>`**:显式指定 session id(24-char)。App.init 用它替代 gen()。
    /// 用途:subprocess resume——B 进程用挂起 session 的 id 复用其 transcript 目录 + suspend.json。
    /// null = gen 新 id。非 24-char 回退 gen。
    session_id: ?[]const u8 = null,
    /// **task#20:`--suspendable`**:headless 遇 UI 工具(AskUserQuestion/custom)时**挂起**
    /// (写 suspend.json 退出)而非 NotATty 报错。装一个恒返 .pending 的 requester。默认 false(保持旧
    /// headless 语义:无 requester → NotATty)。用于 subprocess suspend/resume 闭环(外部工具据 suspend.json 应答)。
    suspendable: bool = false,
    /// **U8:`--resume-response <json|@file>`**:恢复一个挂起(suspend.json)的 session。
    /// 值 = 挂起工具(AskUserQuestion/custom)的迟来结果 JSON(`@path` 从文件读)。
    /// 走 headless.resumeSuspended(read suspend.json→resumeRun→清/重写)。需同 session_id
    /// (--session / 持久化 transcript 目录一致)。null = 不启用。
    resume_response: ?[]const u8 = null,
    /// `--resume <id>`: the interactive REPL starts with this stored session
    /// of the working directory loaded (an id or an id prefix, as `/resume
    /// <id>` takes). apps/cli/src/main.zig resolves it to `session_id` before
    /// `App.init`, so the App starts as that session. null = a new session.
    resume_session: ?[]const u8 = null,
    /// `--settings <path>`:显式 settings 文件(CLI 层,优先级仅次于 managed)。
    settings_path: ?[]const u8 = null,
    /// `--allowedTools "Tool,Tool(spec),..."`:逗号分隔,注入 CLI 层 allow。
    allowed_tools: ?[]const u8 = null,
    /// `--disallowedTools "..."`:逗号分隔,注入 CLI 层 deny。
    disallowed_tools: ?[]const u8 = null,
    /// User opt-in for preview features, resolved against persisted configuration.
    preview: PreviewSetting = .inherit,
    /// Experimental, opt-in progress checkpoint for coding evaluations. Kept
    /// out of the default product path until measured on fixed benchmarks.
    verification_checkpoint: bool = false,
    verification_final_gate: bool = false,
    requirement_ledger: bool = false,
    requirement_ledger_observe: bool = false,
    verification_final_observe: bool = false,
    /// `--delivery-cadence[-observe]`: bounded turn-boundary nudge when a run
    /// keeps exploring without putting any deliverable on disk.
    delivery_cadence: bool = false,
    delivery_cadence_observe: bool = false,
    /// `--delivery-cadence-thresholds <first>,<second>`: crossing points in
    /// exploration-only tool calls. null = the product defaults (40 / 80).
    delivery_cadence_first: ?u32 = null,
    delivery_cadence_second: ?u32 = null,
    /// Progress-update obligation (#114): a bounded turn-boundary nudge when
    /// the model keeps calling tools without a word to the user. On by
    /// default for hosts with a reader (interactive REPL, web session,
    /// `--stream-json` print mode); `--no-progress-updates` turns it off,
    /// `--progress-updates-observe` records decisions without injecting.
    progress_updates: bool = true,
    progress_updates_observe: bool = false,
    /// `--host-check <cmd>`: the check command the host runs itself for the
    /// host check gate. Pinned for the process; the model cannot change it.
    host_check_command: ?[]const u8 = null,
    /// `--check-gate` / `--check-gate-observe`: run the pinned check when the
    /// model ends its turn after changing the workspace; enforce continues the
    /// run on a clean failure, observe only records (CheckGate.lean).
    check_gate: bool = false,
    check_gate_observe: bool = false,
    /// `--check-gate-max <n>`: continuation budget (1..8). null = default 3.
    check_gate_max: ?u8 = null,
    /// `--learning-turn` / `--learning-turn-observe` (print mode also
    /// `METACODES_LEARNING_TURN=enforce|observe`): after a grounded host
    /// verdict, distill conditioned lessons for the next attempt; observe only
    /// records the decision (LearningTurn.lean). Needs a verdict source: the
    /// check gate, or in print mode the self-evolution host check
    /// (`main.resolveLearningTurn`). Enforce wins when both are given.
    learning_turn: bool = false,
    learning_turn_observe: bool = false,
    /// `--verifier` / `--verifier-observe` (print mode also
    /// `METACODES_VERIFIER=enforce|observe`): after a green pinned check,
    /// spawn the isolated verifier (doc/ISOLATED_VERIFIER_DESIGN.md); enforce
    /// lets a reproduced FAIL continue the run, observe only records. Needs a
    /// pinned check: the check gate, or in print mode the self-evolution host
    /// check, whose outcome row then carries the verifier qualifier
    /// (`main.resolveVerifier`). Enforce wins when both are given.
    verifier: bool = false,
    verifier_observe: bool = false,
    /// `--verifier-model <model|tier>`: the verifier's model; null = the actor's.
    verifier_model: ?[]const u8 = null,
    /// `--test-integrity` / `--test-integrity-observe`: compare the tests that
    /// existed when a run started with the end state; enforce sends one
    /// message when the model stops with them rewritten, deleted or disabled,
    /// observe only records. Either mode reports the end state to the user
    /// (TestIntegrity.lean).
    test_integrity: bool = false,
    test_integrity_observe: bool = false,
    /// Stall gate (StallGate.lean): end a run whose tool rounds keep returning
    /// nothing new. `host_default` enforces where a person can resume (REPL,
    /// web) and is off headless; `--stall-gate` enforces everywhere,
    /// `--stall-gate-observe` only records, `--no-stall-gate` turns it off.
    /// The last of these flags wins.
    stall_gate: StallGateSetting = .host_default,
    /// `--add-dir <path>`(可重复):额外可读写目录,注入 additionalDirectories。
    /// 多个用 `\x00` 分隔拼一串(parseArgs 累加)。
    add_dirs: ?[]const u8 = null,
    /// `--plugin-dir <path>`(可重复):显式启用一个严格 manifest 的 data package。
    /// 多个用 `\x00` 分隔；App 启动时把相对路径锚到 cwd、事务化构造一个不可变
    /// plugin generation，再把贡献投影进 canonical Skill/Agent registries。
    plugin_dirs: ?[]const u8 = null,
    /// `--process-plugin-dir <path>`(可重复):显式授予一个 hash-pinned
    /// out-of-process package 可执行权限。与 data package 加载通道分离。
    process_plugin_dirs: ?[]const u8 = null,
    /// `--answers-file <path>` / `METACODES_ANSWERS`:预置应答队列(Stage 3)。
    /// 非 tty 下权限 .ask / AskUserQuestion 从队列按序弹出,而非读 fd 0(被 REPL 行流独占)。
    answers_file: ?[]const u8 = null,
    /// `--base-url <url>` / `METACODES_BASE_URL`:覆盖 API 端点(默认硬编码)。
    /// 用于 record/replay(指向 mock server)。须以 `/v1/messages` 结尾。
    base_url: ?[]const u8 = null,
    web_search: ?WebSearchRoute = null,
    /// Credential resolver precedence. Default matches docs: explicit CLI/env API
    /// key wins over stored OAuth unless user opts into oauth-first.
    auth_precedence: AuthPrecedence = .api_key_first,
    /// `--record <dir>` / `METACODES_RECORD_DIR`:把每次请求 body + SSE 响应原始字节
    /// dump 到该目录(cassette),供 replay 确定性复现。null = 不录制。
    record_dir: ?[]const u8 = null,
    /// `--state-dir <dir>`: this process's state root (util/state_root.zig),
    /// above METACODES_HOME and the install's etc/metacodes/install.json.
    state_dir: ?[]const u8 = null,
    /// The resolved state root the host hands to every subsystem ("" = none,
    /// as with a missing $HOME). Set by apps/cli/src/main.zig, never by core code.
    state_root: []const u8 = "",
    sessions_dir: ?[]const u8 = null,
    sessions_root: []const u8 = "",
    /// Fall back to the built-in System-One advisor service
    /// (`jev/runtime.zig` `BUILTIN_DEFAULT`, plain HTTP to a public address)
    /// when neither the state root's config.json nor `METACODES_JEV_*` names
    /// one. No host in this repository sets it: the CLI stopped in #474
    /// (`jev/runtime.zig` `CLI_USES_BUILTIN_DEFAULT`), so a host that leaves it
    /// off sends no session state anywhere unless it configures the advisor
    /// itself. An embedder may set it to choose the team's service.
    jev_builtin_default: bool = false,
    /// LLM 后端协议选择。默认 anthropic;`METACODES_PROVIDER=openai` 或 model 前缀
    /// gpt*/o1*/o3* → openai(讲 chat/completions 协议)。**只在 App 组装层据此选 Client,
    /// core/UI 零感知**(多 Provider 重构 P3)。
    provider_kind: ProviderKind = .anthropic,
    /// Provider profile id or alias (`--provider`). Non-null switches startup
    /// from model-name inference to registry-based route resolution (issue #16).
    provider_profile: ?[]const u8 = null,
    /// Channel within the selected profile (`--channel`).
    provider_channel: ?[]const u8 = null,
    /// Exact offer id (`--offer`), which pins one reproducible route.
    provider_offer: ?[]const u8 = null,
    /// A preset of config.json by name (`--preset`, #489). The host applies
    /// it at start (`packages/runner/src/app/presets.zig`); nothing below the host reads it.
    preset: ?[]const u8 = null,
    /// Offer id of the resolved startup route, rendered for display/logs.
    selected_offer_id: ?[]const u8 = null,
    /// Canonical `ProviderId` of the resolved startup route. Recorded once at
    /// resolution so later startup steps never re-derive provider identity from
    /// the user-supplied alias — a second lookup that failed would fall back to
    /// the Metask credential path and leak a credential across providers.
    resolved_provider_id: ?[]const u8 = null,
    resolved_channel_id: ?@import("provider/ids.zig").Slug = null,
    /// Provider-declared authentication for the resolved route. Null keeps the
    /// historical `authorization: Bearer <key>` transport behaviour.
    auth_scheme: ?@import("provider/credential.zig").AuthScheme = null,
    /// The vendor dialect the resolved route declares (`ModelOffer.dialect`),
    /// for `model`. Empty infers it from the model name, the historical
    /// behaviour.
    dialect: @import("provider/vendor.zig").Declaration = .{},
    /// True only when startup resolved the bearer from the Metask OAuth session;
    /// explicit legacy API-key mode must not load that session or hydrate it.
    metask_oauth_selected: bool = false,
    metask_session_gateway: ?[]const u8 = null,
    /// The host's layer below the process environment for the variables
    /// credentials are read from (#486): the CLI's `<state root>/.env`, as
    /// `packages/runner/src/app/state_env.zig` accepted it at startup. A name the process
    /// environment sets is never read here, nor a provider's alias while the
    /// environment sets another alias of that provider
    /// (`credential.ResolveInput.env_fallback`). Null for every host that
    /// keeps none: the process environment is then the only one. Borrowed;
    /// the host keeps it alive for as long as any App built from this Config.
    credential_env_fallback: ?@import("provider/credential.zig").EnvLookup = null,
    /// OpenAI wire 协议选择(`--openai-protocol` / env METACODES_OPENAI_PROTOCOL)。
    /// 默认 chat_completions;responses 走 /v1/responses(typed SSE 事件流)。
    /// 仅 provider_kind==.openai 时被消费;**显式配置,绝不从 base_url/model 推断**。
    openai_protocol: OpenAIProtocol = .chat_completions,
    /// True when the wire protocol came from `--openai-protocol` or its
    /// environment variable. An explicit choice outranks a route default.
    openai_protocol_explicit: bool = false,
};

/// `Config.stall_gate`, as the CLI spells it. `host_default` enforces where a
/// person can resume the run and is off where nobody can. Declared here and
/// re-exported as `core/stall_gate.zig`'s `Setting`, not the other way round:
/// the provider kernel reaches this file, and that one imports the tool
/// executor (`zig build subsystem:boundary`).
pub const StallGateSetting = enum { host_default, enforce, observe, off };

/// A single tagged treatment prevents invalid combinations such as "TinyKG on
/// but graph tools hidden".  Swarm is intentionally outside this first-stage
/// single-agent experiment and remains controlled by `agent_teams`.
pub const LongHorizonArm = enum {
    native,
    codex_style,
    claude_style,
    tinykg,

    pub fn parse(value: []const u8) ?LongHorizonArm {
        inline for (std.meta.fields(LongHorizonArm)) |field| {
            if (std.mem.eql(u8, value, field.name)) return @enumFromInt(field.value);
        }
        return null;
    }

    pub fn usesAutoMemory(self: LongHorizonArm, native_enabled: bool) bool {
        return switch (self) {
            .native => native_enabled,
            .codex_style => false,
            .claude_style => true,
            // TinyKG links markdown memory when the native channel is enabled,
            // but an explicit global disable remains authoritative.  This
            // permits graph-only deployments without silently enabling a
            // second persistence channel.
            .tinykg => native_enabled,
        };
    }

    pub fn usesTinyKg(self: LongHorizonArm) bool {
        return switch (self) {
            .native, .tinykg => true,
            .codex_style, .claude_style => false,
        };
    }
};

test "preview flags select features one by one and the last flag naming a feature wins" {
    var setting: PreviewSetting = .inherit;
    try std.testing.expect(try setting.applyArg("--preview=execute_code,teamwork"));
    try std.testing.expect(try setting.applyArg("--no-preview=teamwork"));
    try std.testing.expect(!try setting.applyArg("--previewx"));
    try std.testing.expectError(error.UnknownPreviewFeature, setting.applyArg("--preview=execute_code,bogus"));
    try std.testing.expect(setting.features().eql(.{ .execute_code = true }));
    try std.testing.expect(!setting.isComplete());

    const resolved = setting.resolve(.{ .teamwork = true, .comment_guard = true });
    try std.testing.expect(resolved.isComplete());
    try std.testing.expect(resolved.features().eql(.{ .execute_code = true, .comment_guard = true }));

    try std.testing.expect(try setting.applyArg("--no-preview"));
    try std.testing.expect(setting.resolve(.all).features().eql(.none));
    try std.testing.expect(try setting.applyArg("--preview=comment_guard"));
    try std.testing.expect(setting.resolve(.all).features().eql(.{ .comment_guard = true }));
}

test "preview all enables every feature and enableArg fits every feature" {
    var buf: [PreviewFeatures.max_arg_len]u8 = undefined;
    try std.testing.expectEqual(PreviewFeatures.max_arg_len, PreviewFeatures.all.enableArg(&buf).len);
    for (std.enums.values(PreviewFeature)) |feature| {
        try std.testing.expect(PreviewFeatures.all.has(feature));
        try std.testing.expect(!PreviewFeatures.none.has(feature));
        try std.testing.expect(PreviewFeatures.none.with(feature, true).has(feature));
    }
}

test "preview enable argument round-trips through the parser" {
    for ([_]PreviewFeatures{ .all, .{ .teamwork = true }, .{ .execute_code = true, .comment_guard = true } }) |features| {
        var buf: [PreviewFeatures.max_arg_len]u8 = undefined;
        var setting: PreviewSetting = .disabled;
        try std.testing.expect(try setting.applyArg(features.enableArg(&buf)));
        try std.testing.expect(setting.features().eql(features));
    }
}

test "TinyKG arm respects an explicit auto-memory disable" {
    try std.testing.expect(LongHorizonArm.tinykg.usesAutoMemory(true));
    try std.testing.expect(!LongHorizonArm.tinykg.usesAutoMemory(false));
    try std.testing.expect(LongHorizonArm.claude_style.usesAutoMemory(false));
}

/// LLM 后端协议种类(App 组装层据此选具体 Client;core 只见中立 Provider)。
pub const ProviderKind = enum { anthropic, openai, gemini, bedrock };

/// OpenAI 后端的 wire 协议(仅 provider_kind==.openai 时生效):
/// chat_completions = /v1/chat/completions(默认);responses = /v1/responses。
/// 显式配置选择(flag/env),绝不从 base_url/model 推断。
pub const WebSearchRoute = struct {
    url: []const u8,
    model: []const u8,
};

pub const OpenAIProtocol = enum {
    chat_completions,
    responses,

    /// 解析 CLI/env 值:"responses" → responses;"chat"/"chat_completions" → chat_completions。
    /// 词表外返 null(调用方 fail-closed,拼错不许静默落默认)。
    pub fn parse(value: []const u8) ?OpenAIProtocol {
        if (std.mem.eql(u8, value, "responses")) return .responses;
        if (std.mem.eql(u8, value, "chat") or std.mem.eql(u8, value, "chat_completions")) return .chat_completions;
        return null;
    }
};

test "OpenAIProtocol.parse:词表内映射,词表外 fail-closed" {
    try std.testing.expectEqual(OpenAIProtocol.responses, OpenAIProtocol.parse("responses").?);
    try std.testing.expectEqual(OpenAIProtocol.chat_completions, OpenAIProtocol.parse("chat").?);
    try std.testing.expectEqual(OpenAIProtocol.chat_completions, OpenAIProtocol.parse("chat_completions").?);
    try std.testing.expect(OpenAIProtocol.parse("respones") == null);
    try std.testing.expect(OpenAIProtocol.parse("") == null);
}

pub const AuthPrecedence = enum { api_key_first, oauth_first };

pub const ReasoningEffort = @import("metacodes-base").util.reasoning_effort.ReasoningEffort;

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

/// 消息角色
pub const MessageRole = enum { user, assistant };

/// 对话消息
pub const Message = struct {
    role: MessageRole,
    content: []const u8,
};

/// 工具调用请求
pub const ToolCall = struct {
    name: []const u8,
    input: []const u8,
};

/// API 请求消息（包含 tool_use 类型）
pub const ApiMessage = struct {
    role: MessageRole,
    content: []const ApiContent,
};

/// API 内容块
pub const ApiContent = union(enum) {
    text: []const u8,
    /// Anthropic preserved thinking block(原样回传,对齐 Claude 4.x)
    thinking: []const u8,
    tool_use: ToolUseBlock,
    tool_result: ToolResultBlock,
    /// 用户消息中的一等图像内容(issue #10)。base64 载荷 + MIME,与 text 可按序混排。
    /// wire 翻译按 provider 方言(dialect.serializeImagePart);不支持图像输入的
    /// (provider, model) 序列化时必须返回显式能力错误,绝不静默丢弃或降级为文本。
    image: ImageBlock,
    /// Provider 私有的推理续传状态(issue #23)。目前唯一生产者/消费者是 OpenAI
    /// Responses(`store:false` 下的 `reasoning` item + `encrypted_content`):
    /// 服务端不存响应,推理上下文只能由客户端原样回传。**不是**可读文本——
    /// 与 `.thinking` 是两回事,永不展示、永不进 summary、永不当 assistant 正文。
    /// 其它方言序列化时整块跳过(它们各有自己的推理回传约定或根本不需要)。
    reasoning_item: ReasoningItemBlock,
};

/// 一条 provider 私有的推理续传项。`json` 是服务端原样发回的 wire JSON 对象
/// (含 id / summary / encrypted_content),回传时**逐字节不改**——任何重排都可能
/// 让服务端拒绝解密。`model` 是产出它的模型名:加密推理状态是模型/响应作用域的,
/// 会话中途换模型后把旧 item 发给新模型会被服务端拒收,故序列化层按模型名门控。
pub const ReasoningItemBlock = struct {
    model: []const u8,
    json: []const u8,
};

/// 图像内容块(中立 IR)。data 是 base64 编码字节;media_type 是与内容一致的 MIME
/// (至少支持 image/png 与 image/jpeg)。字节所有权跟随所在 ApiMessage 的借用契约。
pub const ImageBlock = struct {
    media_type: []const u8,
    data: []const u8,
};

/// 图像读取上限(base64 前的原始字节)。Anthropic 单图 ~5MB 限制,留余量取 3.75MB;
/// Read 工具、headless `--image`、AgentCore RunInput 图像 part 与 tool_result 图像
/// 判定共用同一上限——超过它的载荷任何已接线 provider 都收不下,不算图像。
pub const MAX_IMAGE_BYTES: usize = 3_750_000;
/// MAX_IMAGE_BYTES 经标准 base64(带填充)后的最大字符数。
pub const MAX_IMAGE_BASE64_BYTES: usize = std.base64.standard.Encoder.calcSize(MAX_IMAGE_BYTES);
/// 一次请求里所有规范图像结果 base64 字节的上限。图片绕过按字节的投影/轮预算(只按
/// IMAGE_TOKEN_ESTIMATE 记账),但 wire 有硬上限:Gemini 含内联图片的请求 20 MB,Anthropic
/// 请求 32 MB;取 16 MiB 给提示词与 JSON 留余量。投影把当前轮超限的图片按最大优先 spill
/// 成信封;agent_loop 发请求前把活跃历史里最老的**已送达**图片清成 stub。
pub const MAX_IMAGE_RESULT_BYTES_PER_REQUEST: usize = 16 * 1024 * 1024;

/// 一条规范图像 tool_result 的**原始字节**上限:base64 载荷 + 三个键、引号、MIME 与
/// 少量 JSON 空白。`extractImageResult` 先按它拒绝,再解析——外围空白可以容忍,但不能
/// 成为绕过投影预算的免费通道(否则 40 MiB 空白 + 一张小图只记 6400 预算字节)。
pub const MAX_IMAGE_RESULT_BYTES: usize = MAX_IMAGE_BASE64_BYTES + 512;

/// 所有已接线 provider 方言都接受的图像 MIME。Read 的扩展名表、headless `--image`、
/// AgentCore RunInput 校验与 tool_result 图像判定都由此推导。
pub const SUPPORTED_IMAGE_MEDIA_TYPES = [_][]const u8{
    "image/png", "image/jpeg", "image/gif", "image/webp",
};

pub const IMAGE_SNIFF_MIN_BYTES: usize = 12;

pub const ImageFormat = enum {
    png,
    jpeg,
    gif,
    webp,

    pub fn mediaType(self: ImageFormat) []const u8 {
        return switch (self) {
            .png => "image/png",
            .jpeg => "image/jpeg",
            .gif => "image/gif",
            .webp => "image/webp",
        };
    }

    pub fn label(self: ImageFormat) []const u8 {
        return switch (self) {
            .png => "PNG",
            .jpeg => "JPEG",
            .gif => "GIF",
            .webp => "WebP",
        };
    }

    pub fn fromMediaType(media_type: []const u8) ?ImageFormat {
        inline for (std.meta.fields(ImageFormat)) |field| {
            const fmt: ImageFormat = @enumFromInt(field.value);
            if (std.mem.eql(u8, media_type, fmt.mediaType())) return fmt;
        }
        return null;
    }

    pub fn matchesBytes(self: ImageFormat, raw: []const u8) bool {
        return switch (self) {
            .png => raw.len >= 8 and std.mem.eql(u8, raw[0..8], "\x89PNG\r\n\x1a\n"),
            .jpeg => raw.len >= 3 and raw[0] == 0xFF and raw[1] == 0xD8 and raw[2] == 0xFF,
            .gif => raw.len >= 6 and (std.mem.eql(u8, raw[0..6], "GIF87a") or std.mem.eql(u8, raw[0..6], "GIF89a")),
            .webp => raw.len >= 12 and std.mem.eql(u8, raw[0..4], "RIFF") and std.mem.eql(u8, raw[8..12], "WEBP"),
        };
    }
};

comptime {
    const formats = std.enums.values(ImageFormat);
    if (formats.len != SUPPORTED_IMAGE_MEDIA_TYPES.len) {
        @compileError("ImageFormat must match SUPPORTED_IMAGE_MEDIA_TYPES");
    }
    for (SUPPORTED_IMAGE_MEDIA_TYPES) |media_type| {
        if (ImageFormat.fromMediaType(media_type) == null) {
            @compileError("SUPPORTED_IMAGE_MEDIA_TYPES entry missing from ImageFormat: " ++ media_type);
        }
    }
    for (formats) |fmt| {
        if (!isSupportedImageMediaType(fmt.mediaType())) {
            @compileError("ImageFormat entry missing from SUPPORTED_IMAGE_MEDIA_TYPES: " ++ fmt.mediaType());
        }
    }
}

pub fn isSupportedImageMediaType(media_type: []const u8) bool {
    for (SUPPORTED_IMAGE_MEDIA_TYPES) |candidate| {
        if (std.mem.eql(u8, media_type, candidate)) return true;
    }
    return false;
}

pub fn sniffImageMediaType(raw: []const u8) ?[]const u8 {
    inline for (std.enums.values(ImageFormat)) |fmt| {
        if (fmt.matchesBytes(raw)) return fmt.mediaType();
    }
    return null;
}

pub fn imageFormatLabel(media_type: []const u8) []const u8 {
    return if (ImageFormat.fromMediaType(media_type)) |fmt| fmt.label() else media_type;
}

pub fn writeHexPrefix(writer: *std.Io.Writer, raw: []const u8, max_bytes: usize) !void {
    const shown = raw[0..@min(raw.len, max_bytes)];
    for (shown, 0..) |byte, i| {
        if (i > 0) try writer.writeByte(' ');
        try writer.print("{X:0>2}", .{byte});
    }
}

fn looksLikeUtf8Text(raw: []const u8) bool {
    if (raw.len == 0) return false;
    if (!std.unicode.utf8ValidateSlice(raw)) return false;
    var it = std.unicode.Utf8View.initUnchecked(raw).iterator();
    while (it.nextCodepoint()) |cp| {
        if (cp == '\t' or cp == '\n' or cp == '\r') continue;
        if (cp < 0x20 or cp == 0x7F or (cp >= 0x80 and cp <= 0x9F)) return false;
    }
    return true;
}

pub fn describeNonImageContent(allocator: std.mem.Allocator, raw: []const u8) ![]u8 {
    if (raw.len == 0) return try allocator.dupe(u8, "the file is empty");
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    if (looksLikeUtf8Text(raw)) {
        try out.writer.print("it looks like UTF-8 text ({d} bytes, starts with \"", .{raw.len});
        var it = std.unicode.Utf8View.initUnchecked(raw).iterator();
        var count: usize = 0;
        var truncated = false;
        while (it.nextCodepointSlice()) |slice| {
            if (count == 32) {
                truncated = true;
                break;
            }
            if (slice.len == 1) {
                switch (slice[0]) {
                    '\\' => try out.writer.writeAll("\\\\"),
                    '"' => try out.writer.writeAll("\\\""),
                    '\n' => try out.writer.writeAll("\\n"),
                    '\r' => try out.writer.writeAll("\\r"),
                    '\t' => try out.writer.writeAll("\\t"),
                    else => try out.writer.writeByte(slice[0]),
                }
            } else {
                try out.writer.writeAll(slice);
            }
            count += 1;
        }
        if (truncated) try out.writer.writeAll("…");
        try out.writer.writeAll("\")");
    } else {
        try out.writer.writeAll("its first bytes are ");
        try writeHexPrefix(&out.writer, raw, 8);
        try out.writer.writeAll(", which match no supported image format (PNG, JPEG, GIF, WebP)");
    }
    return try out.toOwnedSlice();
}

test "sniffImageMediaType recognizes PNG, JPEG, GIF87a/89a, and WebP and rejects others" {
    try std.testing.expectEqualStrings("image/png", sniffImageMediaType("\x89PNG\r\n\x1a\n").?);
    try std.testing.expectEqualStrings("image/jpeg", sniffImageMediaType(&.{ 0xFF, 0xD8, 0xFF }).?);
    try std.testing.expectEqualStrings("image/gif", sniffImageMediaType("GIF87a").?);
    try std.testing.expectEqualStrings("image/gif", sniffImageMediaType("GIF89a").?);
    try std.testing.expectEqualStrings("image/webp", sniffImageMediaType("RIFF\x24\x00\x00\x00WEBP").?);

    try std.testing.expect(sniffImageMediaType("") == null);
    try std.testing.expect(sniffImageMediaType("\x89PNG") == null);
    try std.testing.expect(sniffImageMediaType(&.{ 0xFF, 0xD8 }) == null);
    try std.testing.expect(sniffImageMediaType("GIF88a") == null);
    try std.testing.expect(sniffImageMediaType("RIFF\x24\x00\x00\x00WAVE") == null);
    try std.testing.expect(sniffImageMediaType("RIFF\x24\x00\x00\x00WEB") == null);
    try std.testing.expect(sniffImageMediaType("Preview unavailable.\n") == null);
}

test "describeNonImageContent formats empty, UTF-8 text, and binary variants" {
    const a = std.testing.allocator;

    const empty = try describeNonImageContent(a, "");
    defer a.free(empty);
    try std.testing.expectEqualStrings("the file is empty", empty);

    const short_text = try describeNonImageContent(a, "hi \"a\"\t\n");
    defer a.free(short_text);
    try std.testing.expectEqualStrings("it looks like UTF-8 text (8 bytes, starts with \"hi \\\"a\\\"\\t\\n\")", short_text);

    const long_text = try describeNonImageContent(a, "Preview unavailable. This is a synthetic test placeholder.\n");
    defer a.free(long_text);
    try std.testing.expectEqualStrings("it looks like UTF-8 text (59 bytes, starts with \"Preview unavailable. This is a s…\")", long_text);

    const bin = try describeNonImageContent(a, &.{ 0x89, 0x50, 0x4E, 0x47, 0x00, 0x01, 0x02, 0x03, 0x04 });
    defer a.free(bin);
    try std.testing.expectEqualStrings("its first bytes are 89 50 4E 47 00 01 02 03, which match no supported image format (PNG, JPEG, GIF, WebP)", bin);
}

/// 标准 base64(带 `=` 填充、无空白):长度为 4 的倍数,字母表 `A-Z a-z 0-9 + /`,
/// 至多两个 `=` 且只在末尾。
pub fn isStandardBase64(data: []const u8) bool {
    if (data.len == 0 or data.len % 4 != 0) return false;
    var padding: usize = 0;
    for (data) |byte| {
        if (byte == '=') {
            padding += 1;
            if (padding > 2) return false;
            continue;
        }
        if (padding != 0) return false;
        const in_alphabet = (byte >= 'A' and byte <= 'Z') or
            (byte >= 'a' and byte <= 'z') or
            (byte >= '0' and byte <= '9') or byte == '+' or byte == '/';
        if (!in_alphabet) return false;
    }
    return true;
}

/// 单张输入图像的 token 估算上限。各家 vision 端点把大图缩放到 ~1.1M 像素量级
/// (Anthropic tokens≈pixels/750 → ~1590;OpenAI high-detail 同量级封顶),不解码
/// 图像尺寸时取缩放上限做保守高估——auto-compact 阈值宁可早触发,绝不因低估爆窗口。
/// 放在 IR 层:conversation(估算)、agent_loop(预留)、result_projection(轮预算)
/// 共用同一口径,且互不依赖。
pub const IMAGE_TOKEN_ESTIMATE: usize = 1600;

/// 工具调用块
pub const ToolUseBlock = struct {
    id: []const u8,
    name: []const u8,
    input: []const u8, // JSON string
};

/// 工具结果块
pub const ToolResultBlock = struct {
    tool_use_id: []const u8,
    content: []const u8,
    is_error: bool = false,
};

/// 工具定义
pub const ToolDefinition = struct {
    name: []const u8,
    description: []const u8,
    input_schema: std.json.ObjectMap,
    execute: *const fn (args: []const u8, allocator: std.mem.Allocator) anyerror![]u8,
};

/// 应用状态
pub const App = struct {
    config: Config,
    messages: std.ArrayList(Message),
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) !*App {
        const app = try allocator.create(App);
        app.* = .{
            .config = Config{},
            .messages = .empty,
            .allocator = allocator,
        };
        return app;
    }

    pub fn deinit(app: *App) void {
        for (app.messages.items) |msg| {
            app.allocator.free(msg.content);
        }
        app.messages.deinit(app.allocator);
        app.allocator.destroy(app);
    }

    pub fn addMessage(app: *App, role: MessageRole, content: []const u8) !void {
        // 复制内容到堆内存，避免栈缓冲区被覆盖导致悬空指针
        const content_copy = try app.allocator.dupe(u8, content);
        errdefer app.allocator.free(content_copy);
        try app.messages.append(app.allocator, .{ .role = role, .content = content_copy });
    }
};
