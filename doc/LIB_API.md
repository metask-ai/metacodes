# metacodes 嵌入接口

metacodes 有两条互补的嵌入路径。源码级 Zig Host 使用
`metacodes-core`；不把实现源码加入构建图的 Host 使用独立 AgentCore
二进制包。两条路径都保留同一个内核所有权：AgentLoop、Conversation、
权限/沙箱、取消、预算、Lean 判定、TinyKG CAS 与持久化不是插件能力。

插件契约见 `doc/PLUGIN_ARCHITECTURE.md`，二进制 ABI 的 normative 语义见
`doc/AGENTCORE_BINARY_ABI.md`。首方核心能力包、热替换语义和准确宿主矩阵见
`doc/CORE_PLUGIN_HOTSWAP.md`。

## 1. 源码级 Zig Host

`src/lib.zig` 导出 UI-neutral 的 `AgentRuntime` / `AgentSession`、typed
`CoreEvent` / `UiRequest`、Host tool callback 和插件 contract。它不导出
CLI、TUI 或 Web 实现。

`example/main.zig` 是独立消费 fixture：Host 注册一个 `static_trusted` 插件，把首方
核心能力从 `minimal` 热替换为 `coding`，读取两代不可变插件清单，创建 Session，
并通过 `EventSink` 消费流式事件。

### 外部 Zig 项目的 build 接线

把仓库作为 `build.zig.zon` 的 Git 或本地路径依赖后，在宿主 `build.zig` 中取得
同一个 `metacodes-core` 模块；不要重新导入 `src/` 下的内部文件，也不要手工复制
`highlight-zig`。下面的接线方式适用于 Zig 0.16：

宿主先在自己的 `build.zig.zon` 中声明依赖别名（本地开发示例）：

```zig
.dependencies = .{
    .metacodes = .{ .path = "../metacodes" },
};
```

发布构建应把同一个 `.metacodes` 别名改为固定 Git commit 的 URL/hash。

```zig
const metacodes = b.dependency("metacodes", .{
    .target = target,
    .optimize = optimize,
});
const app_mod = b.createModule(.{
    .root_source_file = b.path("apps/cli/src/main.zig"),
    .target = target,
    .optimize = optimize,
});
app_mod.addImport("metacodes-core", metacodes.module("metacodes-core"));
```

`build.zig.zon` 中的依赖必须固定到审计过的 Git commit 或组织内部的路径版本；发布
包的 URL/hash 由宿主自己的供应链策略决定，不应使用浮动分支。完成接线后，宿主代码
通过 `@import("metacodes-core")` 访问 `agent_session`、`agent_loop`、`protocol` 等
命名空间；`zig build example` 是可运行的同仓消费者 fixture。

```sh
# 无密钥也会完成 Runtime/插件组装并打印清单
env -u METACODES_API_KEY zig build example

# 可选：跑一轮真实 AgentSession
METACODES_API_KEY=sk-... zig build example
```

直接管理一个固定代 Runtime 的核心生命周期是：

1. Host 构造 `AgentRuntime`，选择首方 `core_profile`，或用非 null
   `builtin_tools` 保留显式兼容覆盖，并传入兼容 Host tools、
   `StaticPlugin` 描述符或显式 `ProcessPlugin` package source；
2. Runtime 原子验证并持有一个不可变插件 snapshot；静态插件可在依赖序 activation
   中登记由该 snapshot 所有的同步 cleanup；
3. Host 用显式 workspace、provider、权限模式和工具 allow-list 创建
   `AgentSession`；
4. `runText` 同步运行，事件回调返回 `false` 会 poison Session；另一个线程
   可以按精确 `run_id` 调用 abort，也可以用 `submitInput(run_id, input_id, text)`
   给活跃 Run 追加用户文本（#270）：它进队后在下一个回合边界作为 user 记录追加，
   发 `CoreEvent.input_adopted`；Run 结束后 `runInputReconciliation(run_id)` 给出
   accepted / adopted 两个计数（采纳总是接受顺序的前缀），语义与 AgentCore 的
   "Active-Run input" 一节相同，只是没有耐久预算（`setRunInputAdmission` 可接入）；
   Run 以 `api_error` / `max_tokens_exhausted` 结束时，`session.last_model_error` 在下一次
   run 之前保存该 Run 自己的结构化失败明细（`api_model_error.Detail`，字段与脱敏规则见
   AgentCore 的 "Model failure detail" 一节，#408）；直接调 `agent_loop.run` 的宿主传
   `Options.model_error_out`；
   任何线程（包括 Run 自己的回调里）也可以随时用 `updateCredential(bytes)` 原地替换
   provider 凭据（#336）：调用返回后才构造认证头的请求（下一回合、重试、compaction、
   Skill、工具自建的 provider）都用新凭据，已发出的请求不受影响；语义见 AgentCore 的
   "Credential updates" 一节；
5. 先销毁所有 Session，最后销毁 Runtime。活跃 Session 会使 Runtime 销毁返回
   `RuntimeBusy`；成功销毁时插件 cleanup 按注册逆序恰好执行一次。Host callback 与
   activation cleanup context 必须活到 Runtime 销毁成功。

需要运行时更新的 Zig Host 使用 `RuntimeHost` 作为组合根。`createSession` 把会话固定
在当时的 immutable generation；`replace(new_config)` 先完整校验、投影并激活候选
Runtime，成功后才原子切换新会话入口。旧会话继续使用旧目录和 effect，最后一个旧
会话销毁时旧 Runtime 自动回收。候选构造失败不会消耗 generation，也不会改动现役
Runtime。`RuntimeHost.destroy` 停止新会话接纳，但已存在的 Session 可继续运行并在
最后释放时完成清理，因此 Session 可以安全晚于 Host owner 退出。

首方 profile 的稳定配置名是 `none`、`minimal`、`offline-coding`、`coding`、
`coding-interactive`；源码 API 对应 `agent_session.CoreProfile`。默认 `coding` 精确保留
旧默认工具面。profile 通过 `builtin_tool_bundle` 投影成原生 `ToolEntry`，不会给
Read/Write/Bash 等热路径增加 callback 或进程 hop。

自定义 `tools.ToolDispatcher` 实现者注意（breaking）：vtable 收敛为一个必填的
`metadataFn`（`fn (ctx, name) ?ToolMeta`），原 `prefetchSafeFn` / `hostSyncFn` /
`builtinFn` / `categoryFn` / `replayDeclarationFn` 五个字段已删除。一次 per-name
解析同时回答执行器身份（builtin/host/external）、权限类别、replay 声明与预取
标志，dispatch 与 metadata 因此无法接到不同的表；返回 `null` 表示该名在此目录
不可选，dispatch 必须以 UnknownTool 失败，绝不执行。派生查询方法
（`isBuiltin`/`isHostSync`/`category`/`replayDeclaration`/`prefetchSafe`）签名
不变。AgentCore C ABI 不受影响——二进制包不暴露 ToolDispatcher 结构。

Host tool 的结果带显式 `releaseFn`；Runtime 深拷贝描述符，但不拥有 callback
context。不同 Session 的 callback 可以并发，锁由 Host 自己负责。Session 内同一
时刻只允许一个 mutating/run/checkpoint 操作，非法并发返回 typed lifecycle error。
同一个 `host_tool` capability 可以通过 `StaticPlugin.tools` 提供有界 UTF-8 完成缓冲，
也可以通过 `StaticPlugin.stream_tools` 提供 byte-zero `HostStreamTool`；两者在同一
immutable snapshot 中统一命名、判重、广告、权限和 CAS 接线。顶层
`RuntimeConfig.host_sync_tools/host_stream_tools` 只是保留全局名字的 compatibility
plugin 投影，不再绕过插件目录。

`StaticPlugin.activation` 是源码级可信扩展的事务边界。回调只能通过借用的
`EffectScope.Registrar` 登记 `{label, context, CleanupFn}`，不能取得可变 AgentLoop、
Permission、Lean 或 TinyKG handle。activation 失败会回滚此前所有插件 effect，且
不会返回半初始化 Runtime；cleanup 为同步无错误函数，避免所有权释放后再打开错误
通道。当前提供的是完整 Runtime 的不可变代际替换，不提供单插件原地 HMR、任意
dylib 加载，也不把活跃 Session 的 catalog 改写为新代。

源码级静态插件还可声明 `service` capability。provider 在 activation 中调用
`Registrar.provide(T, local_name, pointer, cleanup)`，consumer 只有在 descriptor 的
`requires` 明确包含 provider 时，才能用相同 `T` 与 key 调用 `require`。解析发生在
依赖拓扑序 activation 中；consumer 把返回指针注入自己的 Host tool/context，commit
之后没有可变 service lookup。该能力不进入 AgentCore v1 revision 39 C ABI，也不暴露任何内核
service。

`advisory_hook` capability 接受一个 `StaticPlugin.advisory_policy`。它是同步、借用、
只返回布尔上限的接口：多个插件和 Host 的 per-Run policy 全部取交集。`false` 可从
provider schema 隐藏工具或在 dispatch 前拒绝具体参数；`true` 只表示继续执行原生
permission/workspace/sandbox/formal 链，绝不表示授权。callback context 与 Host tool
一样必须活到对应 Runtime generation 清理完成。v1 不允许插件在此改写输入、伪造
审批或替换工具结果。

`provider_dialect` 同样只接受 `static_trusted` 源码级扩展。Dialect callback 必须是
显式参数的确定性纯函数，不得把 generation、plugin id、时间、随机数或加载路径写进
请求；等价 Runtime replacement 因而保持 provider request 字节一致与 prefix cache 命中。

`provider_dialect` capability 接受一组 `StaticPlugin.provider_dialects`。每项用
`provider_kind + model_prefix` 把一个 `api_dialect.Dialect` 绑定到当前 immutable
Snapshot；最长前缀优先，重复 key 会使 staging 整体失败。Session 创建、model replacement
和 Session 内隔离 Provider 都使用该 Snapshot 的 Resolver，因此旧 Session 不会被新代
改写。Dialect 可以覆盖 ModelProfile、请求字段/system modifier 与响应 reasoning 提取，
但不能取得凭据、替换 HTTP/SSE transport 或绕过工具/权限/formal 管线。

`api_dialect.VisibleCapabilities` 是请求级、强类型的可见能力投影；当前包含
`skill_tool` 与至多一个 `required_first` exact route。Anthropic/OpenAI/Gemini serializer
都从真实 ToolDefinition slice 生成它，再调用 `Dialect.activateCapabilities` 和
`Dialect.routeToolChoice`。插件因此能针对某类模型调整能力调用表达，但不能虚构一个未广告
的工具。Skill frontmatter 的 `model-activation: required-first` 只有在唯一可见时才产生
`Skill(name=<invocation>)` route；冲突时回退普通选择，exact 调用的成功配对结果后才释放。
AgentLoop 会在任何 provider 方言之上拦截激活前的非 exact 工具，并对忽略 forced choice 的
网关作最多两次有界修复；方言路由不是授权，也不是唯一正确性防线。若只需要 metacodes
的稳定 Skill tool-first 文案，可复用
`api_capability_activation.injectStrictSkillToolFirst`。

缓存合同是 provider-visible bytes，而不是 generation：plugin inventory/id/version/path/
generation 不进入 system prompt 或 tool schema；等价配置跨 generation 生成相同请求字节。
`model_activation` 自身也不进入 tool schema，只由方言确定地投影为 system/tool-choice；
有效工具、route 或 dialect 输出实际改变时才形成新的缓存前缀。压缩隐藏旧 call/result 后，
Host 以不序列化的 `satisfied` 元数据继续携带激活态，system/tool schema 字节不变且不会重复
forced route。

`ProcessPlugin` 走另一条信任路径：Runtime 在 publish 前读取严格 manifest/process
配置、校验 entrypoint SHA-256 并完成握手；每次工具调用起一个受取消、超时和输出
上限约束的短生命周期进程。它不需要 Host callback identity，也拿不到任何内核指针。
具体 package/wire 合同见 `doc/PLUGIN_PROCESS_PROTOCOL.md`。

### Tool Result 数据面

源码级工具的统一返回类型是 `core.tool_result.ToolResultBody`：

```zig
const ToolResultBody = union(enum) {
    @"inline": InlineResult,
    artifact: ArtifactReceipt,
    structured_error: StructuredToolError,
};
```

`ToolEntry.execute` 是 `ToolExecutor` tagged union：兼容工具显式走 `legacy_inline`
adapter；需要控制峰值内存的原生工具走 `result_body`，在开始生成结果前调用
`tool_result_artifact.Capture.begin`/`Spool.begin`，分片 `write`，最后返回 typed inline、
receipt 或 bounded structured error。两种 executor 不能同时存在，也不能都缺失。
`ToolEntry.result_production` 进一步区分 `bounded_inline`、`input_derived` 与
`byte_zero_spool`，并在 comptime 禁止 byte-zero 声明接到 legacy callback。
`StructuredToolError` 只接受不超过 1 MiB 的 `{"error": {...}}` JSON 对象。

模型可见字节的额度由 `core.result_budget.Budget` 统一给出:`Budget.fromModel(max_input_tokens)`
派生 `per_result_bytes`/`per_turn_bytes`,`agent_loop` 每轮算一次并同时放进 `ToolContext.result_budget`
与 `result_projection.Config.budget`。自己做限界的工具从 `ToolContext.result_budget` 取额度
(`payloadAllowance` 扣掉信封开销,`splitPair` 在多通道间做 max-min 公平切分),不要再引入私有常量;
额度按编码后字节计,`encodedPrefixLen`/`encodedSuffixLen` 负责在 UTF-8 边界上按编码代价下刀。
嵌入者不提供 Provider 时字段保持 `.floor` 默认(8KiB/16KiB),行为等同历史下限。
`McpClient.callToolBodyAbortable` / `listResourcesBodyAbortable` / `readResourceBodyAbortable`、
`mcp_result_stream.project` 与 `mcp_runtime.Client.callToolBody` 现在都把调用方的
`result_budget.Budget` 列为必填参数,嵌入者须逐字传 `ctx.result_budget`。这是自
`010e0f9` / `7311295` 起的 breaking signature change。
所有入口共用同一个 MCP client;`mcp_runtime.Client` 的中断参数是 `?*const AbortSignal`,
模块布局与保留差异见 [MCP_ARCHITECTURE.md](MCP_ARCHITECTURE.md)。

首方 byte-zero 工具为 `CodeMap`、`FindSymbol`、`Bash`、
`ListMcpResourcesTool`、`ReadMcpResourceTool` 和 `WebFetch`。Bash 的 JobRegistry、
MCP stdio、大型 WebFetch/curl、Bash 输出都在子进程/生产者发出第一个字节前
取得私有 capture；小而完整的最终投影仍可安全降为 inline。`Write`、`Edit`、
`ApplyPatch`、`NotebookEdit` 明确归类为 `input_derived`：它们不复制一个未知外部输出流，
不能与 byte-zero 迁移缺口混为一谈。

最小宿主配置提供 `Read`。启用 `Bash` 的宿主可以通过 shell 使用 `rg` 搜索工作区。

Spool 在固定内存中增量计算 SHA-256、保存 1152-byte head 与 384-byte rolling tail，
并以 no-replace 原语原子发布到 Session 级 CAS；POSIX hard-link 发布会在 receipt
逃逸前同时持久化源/目标目录，竞争者不能覆盖同名 CAS 对象，失败路径只回滚本次精确
文件身份。单 artifact 上限 128 MiB，Session 上限 1 GiB。
`ReadArtifact` 每次最多恢复 32 KiB。结果的模型可见 envelope 是确定性的，不包含临时
路径、plugin generation、时间或随机数。

`ArtifactStoreConfig` 明确区分 `disabled`、`exact_root` 与
`session_under_workspace_home`。启用 artifact store 的 `AgentSession` 会从首方 kernel
插件自动选择 `ReadArtifact`；不会回退或放宽到其他全局 built-in。AgentCore 固定使用
`<state root>/agentcore/sessions/<logical_session_id>`（状态根：`RuntimeSettingsV1.state_dir`，否则 `METACODES_HOME`，否则 `<workspace.home|root>/.metacodes`），restore 复用
同一路径，因此模型收到的恢复指令在 Host-only、MCP 和 process-plugin 会话中都闭合。

### 候选响应边界

`agent_loop.Options.response_observer`（源码级 host 亦可用
`AgentSession.setResponseObserver`）挂上 `core.response_candidate.Observer`，
就能观察一条 provider 响应从装配到 Conversation commit 的完整生命周期，并在 commit
前否决它。四个钩子按序：`begin`（候选打开）、`observe`（每个 canonical 增量：
text / thinking / reasoning_item / **装配完成的** tool_use，返回 `.reject` 立即停流）、
`admit`（commit 前最后一问）、`settle`（`committed` 或 `discarded`）。

`begin` 与 `settle` 严格配对——任何路径都恰好 settle 一次——所以 observer 可以把
`settle` 当作 `begin` 处预留资源的释放点。被否决的候选走与"丢弃的残段"相同的路径：
可见段以 `discarded` 收尾、不进 Conversation、尚未启动的 tool effect 不会启动，Run 以
`stop_reason=budget` 结束。observer 为 null 时行为与从前逐字节一致。

这是 AgentCore durable checkpoint 准入所站的边界（`session_budget.RunAdmission`）：
provider stream 现在边测边放行，超限时记录 outcome 并停流，由该 observer 在 commit 前
拒绝候选。checkpointability 由否决保证,不再靠扣住字节。

### Durable execution profile

源码级 `SessionConfig.run_journal` 是 tagged union：`ephemeral`（默认、零 journal
I/O）、`exact_root` 或 `session_under_workspace_home`。durable profile 使用已有
`tool_observation_journal` 作为唯一 provider/tool execution evidence，不创建第二套
Operation log。每个物理 provider attempt 和实际 tool dispatch 都形成先 intent、后
result 的闭合对；fork Skill 也通过 `RunExecutionEvidence` 进入同一边界。

工具 catalog 的 `ReplayDeclaration` 只是候选分类。内核只自动保留 `read_only`；
`idempotent`/`reobservable` 没有 invocation-bound operation key 或 receipt 时降级为
`never`。`run_recovery.Reducer` 对任意 crash prefix 给出确定性 retry/probe/interrupted
方向，但当前公开 API 只负责 durable evidence 与 fail-closed 检测，不执行 active-Run
原地恢复。journal、replay metadata 和 effect driver 都不进入 Conversation、system
prompt 或工具 schema，因此启用 durability 不改变 prompt-cache key。

**Run 租约。** 同一 session 同一时刻只有一个 Run：持有者在整个 Run 期间对 session 目录下
的 `tool-observations.lock` 持系统锁（POSIX `flock`、Windows `LockFileEx`），进程以任何
方式退出时锁随之释放；文件本身记 owner 的 pid、run id、获取时间和状态（`running` /
`publication_pending` / `released`）。`Journal.initWithOptions` 据此区分三种情况：

- 锁被占：`JournalBusy`，`OpenReport.holder` 给出 owner 的 pid。
- 锁空闲而上一个 Run 没有终止记录（owner 已死）：按 `OpenOptions.abandoned_run` 处理。
  默认 `fail_closed` 返回 `UnfinishedRun`，AgentCore 与库宿主沿用这一契约；产品会话
  （REPL、headless、web、daemon 经 `project_rule_activation.RunControl`）用
  `record_abandoned`，追加一条 `run_abandoned` 记录——带那个 Run 的 run id 和最后单调
  时间、它留下的未闭合 dispatch / provider attempt 计数、以及判定 owner 已死的依据
  `evidence`——然后开始新 Run。不重放、不合成任何工具结果；被放弃的 Run 不能成为
  `RunBinding` 证据，`validateRunBinding` / `loadRunDispatches` 一律拒绝。
- 上一个 Run 已终止但 `sealRun` 之后没走到 `releaseFinishedRun`（派生产物未发布）：
  `RunPublicationPending`，两种策略都不放行。
- 死掉的 owner 写到一半的最后一条记录（没有换行）从未被确认过——记录要整条写完并刷盘才
  算确认——所以 `record_abandoned` 下把它从 journal 末尾截掉，长度与 SHA-256 记进新 Run
  的 `run_started.discarded_tail`；截掉之前，前面的全部记录必须先通过校验，而且只在
  init 决定接手这个 Run 之后才真正截断，拒绝时 journal 原样保留。`fail_closed` 下仍是
  `PartialRecord`。

**每 Run 控制（`SessionConfig.run_control`，#445）。** durable Session 的每个 Run 都经
`project_rule_activation.RunControl.initWithOptions` 打开 journal，与 daemon 每个 Run 打开的
是同一个控制。`abandoned_run` 选上面的策略（默认 `fail_closed`，daemon 用
`record_abandoned`）。`project_rules = .enforced` 时，`<dirname(journal 根)>/project-rules`
里针对 workspace root 的 active bundle 在 provider 请求前重新验证、经 project kernel 判定每次
工具调用，Run 结束后再验证一次并发布该 Run 的 operational observation；kernel 配置缺失或
无效、bundle 验证失败、本 Session 仍有运行中的 Bash 后台 job 或它带着 team
（`ProjectRulesRequireDetachedWorkersIdle`）时，Run 在任何 provider 请求之前失败（journal 里
以错误名关闭）。与其它失败的 Run 不同，这种拒绝只让这个 Run 失败、不 poison Session（与 daemon
报告 Run 失败后接着处理下一条消息一致）：本次输入不进入 Conversation，Session 回到 idle。被拒的
suspended Run 续跑（`resumeWithResults`）同样不 poison，答案不进入 Conversation，SessionHost 保留
挂起：`run_done` 给出错误名，同一 id 的 `ui_request` 再次写入 journal，请求按未回答记录，之后的
`respond`（重启后也可以）照常续跑。journal 打不开仍会 poison。gate 生效时，这个 Run 起的子循环
（Task、TaskBatch 的子任务、模型调用的 `context: fork` Skill）都在同一个 gate 下判定工具调用，写进
同一个 journal；会在 Run 之后继续跑的工作照旧被拒：`Task(run_in_background)`、带名字的 teammate 和
`TeamCreate` 返回 `ProjectRulesRequireSynchronousAgent`，后台 `Bash` 和 `Monitor` 返回
`ProjectRulesRequireSynchronousExecution`。默认 `.ignored` 不读 bundle。ephemeral Session 上设置
非默认值在 create 时被拒（`error.RunControlRequiresRunJournal`）；启用 project rules 的
Session 在 `runIsolated` 前先查一次激活规则（`AgentSession.activeProjectRules`）：没有激活规则就照常
运行；有激活规则就拒绝（`error.ProjectRulesUnsupportedForIsolatedRun`，`run_refusal_notice` 写明规则
目录），因为 executor 自己的 loop 不在 gate 之内；查不了的位置按
`error.ProjectRulesLookupUnavailable` 拒绝并给出路径，取不到 state root 时按
`error.ProjectRulesStateRootUnavailable` 拒绝。C ABI 的 `SessionConfigV1` 没有这个字段。

新 lease 先以 `<lock>.<run_id>.<attempt>` 写好记录再用不覆盖的 link（Windows：move）发布，所以
锁文件名下永远不会出现空文件；不支持硬链接的文件系统退回原地创建。产品宿主在 Run
被中止（Esc、Ctrl+C、SIGTERM/SIGHUP）后发布派生产物时不再沿用该中止信号，由 kernel
自身的超时兜底，否则 lease 会停在 `publication_pending`。

旧版 metacodes 留下的空标记文件不加锁、不记 owner：有任何进程仍打开着它就视为 busy
（`holder = .unnamed`），无人打开才视为 owner 已死（`evidence = legacy_lease_unheld`）。
journal 已完整时，空文件按修改时间区分：早于最后一个已结束 Run 的开始，是旧版在发布
失败后保留的标记（`RunPublicationPending`）；不早于它，是写下记录前就死掉的 owner 的
残留，不挡下一个 Run。以 Run 的开始而非结束为界，把整个 Run 的时长留作粗粒度文件时钟
的余量。
宿主用 `describeRefusal` / `describeAbandoned` 把这些结果说给用户听。

### System prompt profile

`SessionConfig.prompt_profile`（`core.prompt_sections.Profile`）按 id 编辑内核的命名
提示词段：`add` 一个 `host:*` 段、`replace` 一个可替换/可移除段的文本、`remove` 一个
可移除段；安全策略与 system 段锁定，env 段由内核生成。`AgentSession.create` 先用
`system_prompt.validateProfile` 校验（返回第一条违规的 `Diagnostic`），无效即
`error.InvalidPromptProfile`，有效则复制一份冻结在 Session 里；`setPromptProfile`
只在 idle 时替换，下一个 Run 恰好形成一次缓存边界。替换 `metacodes:identity` 时，
属于内核身份的句子（env 的产品行、doing-tasks 的定位与帮助条目）一并退出。

每个 Run 的提示词由 `system_prompt.renderSessionPrompt` 渲染，同时得到
`prompt_sections.Manifest`（各段 id/order/origin/class/sha256 与整体 sha256）：durable
journal 的 `run_started.prompt` 记下它；与上一个 Run 不同时，Run 开始、首个 provider
请求之前发 `CoreEvent.prompt_manifest`。子 agent 与 fork Skill 经
`AgentSession.renderSubagentPrompt` 继承档案（`metacodes:subagent` 可替换）。易变的
Host 事实不写进档案：`core.context_blocks` 把它们渲染成一条 `<system-reminder>`，
作为该 Run 用户记录的首段进入 Conversation。

### 日期与时区

`core.time_context`（issue #276）给模型"今天是哪天、什么时区"：`systemZone(now)` 取进程时区
（POSIX 经 libc `localtime_r`，Windows 经动态时区信息；拿不到则 UTC 并标明时区未知），
`Zone.fromHostOffset(minutes)` 用 Host 给的 UTC 偏移（±14:00 内），`today(allocator, now, &zone)`
产出 `Today's date is 2026-10-17 (Saturday). Time zone: Asia/Shanghai (UTC+08:00).`，
`label`（`currentDate`）是对应 context block 的标签。源码级 Host 用它构造每个 Run 的 block；
AgentCore 已默认这样做。CLI 的 `Announcer` 记住模型看到的日期，跨过本地午夜后的第一个 Run
追加一次"日期已变"提示（`agent_loop.Options.time_announcer`），提示离开活跃窗口后会再给。

### Session 目标

`core.goal`（issue #277）是 Session 的一个目标：目标文本（trim 后 1..4000 个码点的 UTF-8）、
可选 token 预算、六种状态。规则只在这里：`State.apply(.pause | .activate | .complete | .block)`
按转移表执行，拒绝（`GoalNotActive` / `BudgetExhausted` / `GoalComplete`）不改任何东西；
`State.update(.{ .objective, .token_budget, .action })` 三者要么全生效要么全不生效。
`Meter` 由 `agent_loop.Options.goal_meter` 接入：Run 开始时目标为 active 才计账，按每个
provider 响应累加非缓存输入 + 输出（含自动压缩），Run 结束（无论怎么结束）累加耗时；
中途用完预算则转 `budget_limited`、发 `CoreEvent.goal_updated`，并在下一回合边界提醒模型
收尾一次，不截断 Run。`continuationPrompt(allocator, goal)` 是续跑 Run 的输入文本。

`AgentSession` 自带目标与 Meter：`setGoal(objective, budget)` / `updateGoal(changes)` /
`clearGoal()` 只在空闲时可调（运行中 `error.SessionBusy`），`currentGoal()` 在调用方保持
Session 不变更期间有效；每个 Run 自动计账，checkpoint 恢复（`RestoredSessionState.goal`）
带回同一目标与用量。AgentCore 的 `goal` 表与 `RUN_INPUT_GOAL_CONTINUATION` 就是它的封装。

### 宿主调度 team（issue #277）

`RuntimeConfig.enable_teams` 打开后，team 工具（`TeamCreate`/`TeamDelete`/
`SendMessage`/`SpawnTeammate`）进入目录，`AgentSession` 可由 `SessionConfig.team`
（`TeamConfig`，lead 或 member 角色）加入一个宿主调度的 team。lead 用
`SpawnTeammate` 不再起线程，而是在 `SwarmContext.pending_spawns` 里记一条请求，由
宿主 Host 负责创建并运行对应的 member Session；`swarm_tools.writeTeamDescription`
给出 team 名册与待处理请求，`swarm_tools.pollLeadInbox` 取 lead 收件箱的下一条输入。
team 成员由 Host 在 create/restore 时提供，不进 checkpoint。AgentCore 的 `team` 表
（`describe`/`poll`）就是它的封装。

### 定时 prompt（cron，issue #445）

`RuntimeConfig.enable_cron` 打开后，cron 工具（`CronCreate`/`CronDelete`/`CronList`/`ScheduleWakeup`）
进入目录（不能经显式 `builtin_tools` 列表进入）；选了其中任一工具的 `AgentSession`
可用 `ScheduleWakeup` 安排一次 60–3600 秒后的回访。重复安排会替换上一次回访，
`stop:true` 取消待执行的回访，独立的 cron 计划继续运行。Session
自带一个 `CronRegistry`，随 Session 生灭、不落盘、不进 checkpoint。工具只负责登记：
到期的 prompt 由 Host 在 Session 空闲时用 `takeDueCronPrompts(allocator, limit)` 取走
（运行中 `error.SessionBusy`；至多 `limit` 条，超出的仍保持到期、原样留待下次），
`cronJobCount()` 报当前登记数，`cronDueCount()` 报其中已到期的数目。`SessionHost` 的
driver 就这样做：队列空闲时至多每 `cron_poll_ms` 取一次，只取队列 `max_queued` 还
容得下的条数（#493），每条到期 prompt 成为一个
`source = "session_host"`、`kind = "cron_fired"` 的 Run。Host 不经 Run 读、删任务
（#493）：`cronJobs(allocator)` 列出 `cron_registry.JobView`（id、下次触发时间、
`.once`/`.recurring` 表达式），`cancelCronJob(id)`、`cancelAllCronJobs()` 删除，三者
都只在空闲时可用；`SessionHost` 经 `Snapshot.cron_jobs` 和
`Command.cancel_cron_job`/`cancel_all_cron_jobs` 提供它们。C ABI 不提供 cron 工具。

### 模型能力声明

`SessionConfig.model_capabilities`（`[]const core.image_capability.Declaration`，
`{model, image_input, max_input_tokens, max_tokens}`，后三项都可为 null）是 Host 对自己路由上
模型是否收图、窗口和输出上限的声明（issue #273），借用一次、复制进 Session；同一模型（忽略大小写）
出现两次时创建以 `error.DuplicateModel` 失败，一项什么都没声明时以 `error.EmptyDeclaration` 失败。
声明的窗口压过 `models.toml`、provider 目录（只有 Anthropic Messages 路由读）和默认值。
声明的输出上限在 Messages 和 Bedrock 路由上让位于 run policy 的 `request_overrides.max_tokens`；
OpenAI 兼容和 Gemini 路由上声明只进本地预算，从不外发；`request_overrides.max_tokens` 只在
`SessionConfig.dialect` 声明的厂商有对应字段时按原值外发并计入请求预算；窗口不是 Host 声明时，窗口水位的输出预留不超过窗口一半（字段见
[API.md](API.md)），其余路由不接这个覆盖值。
声明压过 provider 目录与内置家族表，对 Session 当前模型、每个 `setModel` 目标和工具用的
provider 都生效。`Provider.imageInput(model_override)` 返回 `{supported, source}`，`source`
是 `host` / `catalog` / `model_family` / `unknown`——`unknown` 表示没有任何来源说过，
按不支持拒绝，但与"已知不支持"区分开。`setModel` 重建 provider 时沿用 Session 的
`auth_scheme` 与这份声明。

### 联网搜索后端

`SessionConfig.web_search` 与 `Route.web_search`（`?agent_session.WebSearchBackend`，
`{base_url, model, api_key, auth_scheme}`）给内置 `WebSearch` 一个自己的搜索后端（#1551）：
`base_url` 是完整的 Anthropic Messages 端点，须为 https 或只指向本机的 http。配了后端，任何
provider 的 Session（OpenAI Chat Completions、Responses、Gemini、Bedrock 以及 Anthropic）都
提供 `WebSearch`，搜索请求发到后端；没配时 Anthropic Session 在自己的路由上搜索，其他 provider
的 Session 照旧不提供它。后端与路由同源（scheme 与 host 不区分大小写，写出的默认端口等于不写；
没有 `base_url` 的路由按它实际使用的端点算）时，`model` 可省略，跟随 Session 当前模型（含
`setModel`）；`api_key` 可省略，复用路由凭据和路由的 `auth_scheme`，随 `updateCredential` 一起更新。
不同源时两者都必须给出，否则创建或 `setRoute` 以 `error.WebSearchCredentialRequired` /
`error.WebSearchModelRequired` 失败，Session 保持原状；其余校验失败是
`error.InvalidWebSearchEndpoint`、`error.InvalidWebSearchModel`（`model` 为空、不是 UTF-8 或超过 1 MiB，与 C ABI 的 `MAX_METADATA_STRING_BYTES_V1` 相同）、`error.InvalidWebSearchCredential`，
`checkWebSearchBackend` 可在调用前做同样的检查。`setRoute` 的错误集
`RouteMutationError` 因此并入了 `WebSearchBackendError`（上面五个错误，只增不减）：对它做穷尽
`switch` 的嵌入方要为这五个错误补分支，用 `else` 分支的不受影响；C ABI 不变。自带 key 而不写 `auth_scheme` 时，按 Messages
client 的缺省方式（`authorization: Bearer`）发送。后端随路由一起替换：不带 `web_search` 的
`setRoute` 会清除它，自带的 key 在替换和销毁时清零；`webSearchBackend()` 返回当前配置（借用）。
后端不进 checkpoint 和 transcript。子代理（`Task`、`Agent`、`TaskBatch`，前台和后台）用同一个后端：
配了后端时，任何路由上的子代理都提供 `WebSearch`，搜索发到后端，用后端的 key，后端没有 key 时用路由的凭据；
后端没写 `model` 时用子代理自己的模型（有 `model` 覆盖时用覆盖的模型，否则用 Session 的）。子代理在启动时取当时的后端；
有子代理在跑时 `setRoute` 返回 `error.SessionBusy`，不带 `web_search` 的 `setRoute` 之后启动的子代理没有后端。
`SessionHost` 经 `InheritLead` 打开的成员随 lead 的路由（`TeammateSpawn.lead_route`）一起拿到 lead 的后端；lead 的路由没有后端时，成员也没有。

### Session 范围的权限与 transcript 持久化

权限与工作区跟着 Session 走：`SessionConfig` 的 `workspace`（root/home/state_root/
shell）、`permission_mode`、`permission_rules`（Host 导入的规则层）和
`ui_requester` 都是每个 Session 一份；"本会话总是允许/拒绝"记在 Session 内存的
`session_rules` 里。`AgentSession` 不读任何 settings 文件。运行中只在 idle 边界修改：
`setModel`、`setPermissionMode`、`updatePermissionRules`、`setPromptProfile`、
`setReasoningEffort`、`setAdditionalDirectories`，忙时返回 `SessionBusy`。凭据例外：
`updateCredential` 不等 Run，空闲和 Run 进行中都可调用，只拒绝 poisoned Session 和非法输入。哪些设置
idle 可改、哪些要换 Runtime 代际、哪些只能新建 Session，见
[API.md 的配置分类表](API.md#session-configuration-classes)。`setPermissionMode`
对 settings 禁用的模式返回 `PermissionModeDisabled`；Session 的 settings 只有
Host 导入的规则层，禁用不了模式，所以给用户开放哪些模式由 Host 决定，见
[API.md](API.md#permission-modes-the-settings-disable)。

用户在 Host 的权限框里选 `allow_always`，库路径只把该工具记进这个 Session 的
`session_rules`：同一 Runtime、同一工作区的另一个 Session 仍会询问，磁盘上什么也不写。
需要跨 Session 记住的 Host 在自己的 requester 里已经看到了这个选择和工具名，由它
存进自己的权限存储，下次用 `permission_rules` 创建或用 `updatePermissionRules` 导入。
只有 CLI/TUI/Web 这类 App 产品（`permission.AlwaysAllowScope.settings_file`）会追加
`.claude/settings.local.json`，因为它的 settings loader 会在下次启动时读回。

swarm 成员可以借用 lead 的权限（#445）：`member.inheritPermissions(lead)`（只在 member
空闲时、只一次）之后，member 每次工具调用都按 lead **当时**的导入规则层和 additional
directories 判定，"总是允许/拒绝"记进并读自 lead 的 `session_rules`；lead 之后
`updatePermissionRules`/`setAdditionalDirectories` 或在权限框里选的 always，从 member 的
下一次工具调用起生效。member 自己的 `updatePermissionRules`/`setAdditionalDirectories`
返回 `PermissionsInherited`；权限模式、工具、工作区根和 shell 沙箱仍是 member 自己的。
锁规则：member 的每次判定全程持有 lead 的 `lent_permissions.mutex`（不跨权限询问），
lead 在同一把锁下替换规则/目录、释放锁后才 free 旧值；lead 的 `destroy` 等所有借用者
destroy 完才继续，所以先销毁 member。`SessionHost` 的 `InheritLead` 工厂
（`TeammatePermissions.lead`）自动这样打开成员，见 [API.md](API.md)。

Host 自己持久化 transcript 时，路径只从一处推导，不要手写布局：

```zig
// 运行中：用 Session 自己解析出的 root 与 state root。
var writer = try mc.transcript.Writer.init(gpa, session.workspace.root,
    session.workspace.stateRoot(), model, session.session_id);
var lease = try session.snapshotCommitted();
defer lease.deinit();
writer.flush(lease.conversation);

// 重启后恢复：同一份 WorkspaceConfig 解析出同一个目录。
var policy = try mc.workspace_policy.WorkspacePolicy.init(gpa, config.workspace);
defer policy.deinit();
const dir = try mc.transcript.sessionDir(gpa, policy.stateRoot(), policy.root, sid);
try mc.transcript.loadTranscript(&conversation, dir, gpa);
```

`Writer.init`、`sessionDir`、`listSessions` 的状态根参数是 `util_state_root.StateRoot`，
不是 `[]const u8`：home 和它下面的 state root 都是绝对路径，以前把 home 直接传进去会悄悄
错一层目录，现在裸路径编译不过。但手写 `.{ .path = home }` 仍能编译、仍是错的——类型只让
这一步显式，管不了它对不对，所以一律从 `WorkspacePolicy.stateRoot()` 取。
`WorkspaceConfig.state_root` 为空时 state root 是 `<home>/.metacodes`，与旧布局一致。

## 2. 插件清单协议

同一份只读 JSON 可从三种 Host 入口获取：

- Zig：`AgentRuntime.describePlugins(allocator)`；
- CLI：`metacodes --dump-plugins [--plugin-dir <root> ...] [--process-plugin-dir <root> ...]`；
- Web：`GET /state` 的 `plugin_inventory` 字段。

CLI 清单模式不要求登录、不消耗 runtime credential，也不发网络请求。Schema
标识为 `metacodes.plugin-inventory/v1`，包含 contract version、generation、
插件 id/version/form/layer/lifecycle、capabilities、贡献数和数据包来源根目录。
它只暴露不可变 provenance/configuration，不暴露凭据、callback 指针、权限状态、
Conversation、Lean 或 TinyKG handle。

CLI 与 Web 复用 App 的同一个 snapshot；Zig Host 复用 AgentRuntime 的同一个
snapshot。清单可审计和持久化，但不是可变插件 handle，也不能用于绕过 native
admission。

## 3. AgentCore 二进制包

AgentCore 面向不把 metacodes 源码加入构建图的原生 Host(C11 / C++17 / Zig /
Rust:同一 C Header + 静态库 + bindings)。消费入口只有
`metask_agentcore_get_api(uint32_t requested_abi)`。
当前是实验性的 ABI v1 revision 39。Host 必须同时校验 abi version、精确
revision、144 字节根表、十五张必选 typed 子表、reserved fields 和 manifest hash;
不存在静默降级或旧 revision shim。
revision 39 只有一个 `runtime->create`;它的 nullable `plugins` 参数、Host 流式
工具、MCP 流式响应、journal profile,以及全部 ownership、回调重入、Session
poison、并发与持久化语义,只以同 revision 的 Header 与
[`AGENTCORE_BINARY_ABI.md`](AGENTCORE_BINARY_ABI.md)(Contract 一节及其子节)
为准,本文不再复述。

## 4. Bundle 与门禁

Bundle 只有一个坐标根:Header、目标静态库、Zig/Rust bindings、README 与带
SHA-256 白名单的 manifest;消费端拒绝未知/缺失/重复文件、hash 或 target 不匹配。
构建 bundle(`zig build agentcore:bundle`)与原生消费 gate(`zig build
agentcore:gate`)的命令、库文件名与按 target 的发布状态矩阵,见
[`sdk/README.md`](../sdk/README.md) 与
[`AGENTCORE_BINARY_ABI.md`](AGENTCORE_BINARY_ABI.md)(Build and verify 一节)。

## 5. Host 选择

| 场景 | 推荐入口 |
|---|---|
| metacodes 同仓/同工具链的 Zig 产品 | `metacodes-core` + `AgentRuntime` |
| 审计当前数据插件组合 | plugin inventory JSON |
| 浏览器/桌面壳 | Web HTTP + SSE + typed request 回填；跨进程的行格式用 `protocol.wire` |
| 按 id 动态开关多个 Session 的网络宿主(云端、多标签 GUI) | `session_host.SessionHost`(见 API.md "SessionHost") + 宿主自己的传输与认证 |
| 不带源码的 C/C++/Zig/Rust 原生产品 | 精确 pinned AgentCore bundle |
| 显式信任的可执行工具插件 | `--process-plugin-dir`、Zig `RuntimeConfig.process_plugins`，或 AgentCore v1 revision 39 `runtime->create(..., plugins, ...)`；见 `PLUGIN_PROCESS_PROTOCOL.md` |
| 不可信/多租户可执行插件 | 暂不支持；process v1 是故障/资源边界，不是 OS sandbox |

这些入口改变的是 Host 表达和扩展组合，不是 agent loop 的因果所有权。
