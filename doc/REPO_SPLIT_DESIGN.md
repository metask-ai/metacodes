# 拆成内核、呈现态、bench 三个仓库：方案、TUI 引用归类和 ABI 缺口

状态：方案已确认，第 0 步（本文档）与第 1 步（`bench/` 独立为 [metask-ai/metacodes-bench](https://github.com/metask-ai/metacodes-bench) 仓库并从主仓移除）已完成；其余步骤按 §8 的分解推进。

内置 Zig 界面 `apps/cli/src/repl/` 已删除，交互会话只由 `metacodes-tui` 承担；下文对 `repl/` 文件的引用是写作时的盘点，不再对应现有文件。

metacodes 现在是一个仓库，里面耦合着三样东西：内核（agent 运行时和对外的 C
ABI）、呈现态（TUI、web）和 bench（评测工作台）。目标是拆成三个仓库：内核有自己的版本和发布节奏，TUI
锁定一个内核版本构建，升级内核时由 TUI 自己解决冲突；内核改动不再跑 TUI 的测试。

做法是先在现有仓库里立边界，边界成立后再拆仓库。难点在 TUI：它现在不经 C ABI，而是通过
`metacodes-internal`（`src/internal.zig`，对内核各包的源码级转出）直接引用内核 488
个内部条目。本文逐条给出这些条目的去向（§5）、C ABI 要补的接口（§6）、两条运行路径的差异（§7）、`base`
的全局状态（§4.3），以及第 2、3 步的任务分解（§8）。

除特别注明外，所有数字基于 main `4e673974`（2026-12-02）。每个数字后面给出统计命令，在仓库根目录执行即可复算。

## 1. 已确认的决定

1. **内核只通过两样东西对外**：C ABI 发布包（`packages/agentcore`、`sdk/`），以及 headless
   运行器的命令行和 stream-json 输出。
2. **headless 运行器留在内核仓库。** bench 和 `scripts/eval` 只依赖运行器，不依赖 TUI。
3. **登录、provider 配置、模型列表的实现留在 `packages/ai`**，通过 C ABI 新增的表提供给 TUI 和 MetaWork。
4. **`base`（`platform`、`util`）作为带版本的 Zig 包单独提供给 TUI。**
5. **内核有自己的版本和发布节奏。**
   - 版本沿用 `sdk/VERSION` 的 SemVer（现在是 `0.18.1-dev`），各版本对应的 ABI revision 记在
     `sdk/agentcore-releases.json`。
   - 每次合并到 main 都产出一个按 commit 标识的开发版发布包，可以被 lock 文件锁定。
   - patch 版本不改 ABI revision；minor 版本可以改，必须带迁移说明。
   - ABI 在 experimental 期间保持精确匹配（库只接受 `abi_revision` 完全相等，见
     [AgentCore binary ABI](AGENTCORE_BINARY_ABI.md)）。
   - 使用方锁定的 minor 用 `release/X.Y` 分支提供 patch 修复。这一条替换
     [发布设计](RELEASE_AUTOMATION_DESIGN.md) §4 的“1.0 之前不需要维护分支”。
6. **TUI 用 lock 文件锁定一个内核版本**（构建时锁定，不做运行时切换），升级时自己解决冲突。TUI
   的测试（`apps/cli/tui-rs/tests`、`tests/cli_pty`、`apps/cli/tests`）由 TUI 负责，内核改动不再跑它们。
7. **步骤**：0 文档和归类；1 bench 自成一体；2 运行器和启动代码移到内核侧，内核侧测试不再以 CLI
   为根；3 给 ABI 补表，TUI 改成只用 ABI 和 `base` 包；4 TUI 按内核发布包构建，CI 规则切换；5 拆仓库。

第 1 步和第 2、3 步互不依赖。第 2 到 4 步都在现有仓库里做，每步都能单独回退。

## 2. 三个仓库各放什么

| 仓库 | 目录 | 测试 |
|---|---|---|
| 内核 | `packages/*`（含 C ABI 的 `packages/agentcore`）、`src/`（`metacodes-internal` 转出，拆完后只剩内核内部使用）、`sdk/`、headless 运行器（§8 新建的包）、`lib/`、`vendor/`、`deps/`、`evals/`、`scripts/eval`、`control-plane/`、`example/`、`examples/`、`release/`（内核发布包部分） | 包内单测、`tests/component`、`tests/integration`、`tests/contract`、`tests/agentcore_*`、ABI 契约测试、运行器契约测试 |
| 呈现态 | `apps/cli`（TUI、REPL、斜杠命令、web、daemon、安装和更新），发行包里带上内核发布包中的运行器 | `apps/cli/tui-rs/tests`、`tests/cli_pty`、`apps/cli/tests`、`tests/e2e` 中驱动 TUI 的部分 |
| bench | `bench/`、WorkBuddy overlay、工作台部署 | `bench/tests` |

`build.zig`、`build/`、`scripts/`（CI、lint、发布、门禁）和 `doc/` 按上面的归属分成三份，在第 5 步完成。

## 3. 仓库之间的三种依赖

1. **TUI → 内核 C ABI 发布包。** 照 MetaWork 的做法：lock 文件写明内核版本、平台和哈希。
2. **TUI → `base` 包。** `platform` 和 `util` 作为带版本的 Zig 包发布，TUI 用 `build.zig.zon`
   依赖它。
3. **bench → headless 运行器的命令行和输出格式。** bench 现在用到的是 `--provider`、`--model`、
   `--permission bypassPermissions`、`--no-theme`、`--preview=<feature>`、从标准输入读提示并加
   `--json --stream-json`、`--version`，以及 `--preview=teamwork teamwork run --request-file … --approve`
   （`bench/harbor/command.py`、`bench/harbor/metacodes_agent.py`）。这些成为内核的对外约定，由运行器契约测试保护。

bench 和呈现态之间没有依赖。用户平时用的 `metacodes -p` 保持不变，由 TUI 发行包带上运行器实现。

## 4. 每一步做什么、做到什么算完

| 步骤 | 做什么 | 完成标准 |
|---|---|---|
| 0 | 本文档 | 合入 main；`python3 scripts/check_doc_links.py`、`python3 scripts/check_doc_facts.py` 通过 |
| 1 | bench 不再嵌入 CLI，成为可独立安装运行的 Python 包 | 只有 bench 包和一个 metacodes bundle、没有源码树的目录里能启动工作台并跑通 CLI smoke；`bench/` 外没有文件嵌入或 import bench |
| 2 | 运行器、启动代码和内核自有的子命令移到 `cli` 之下的新包；内核侧测试换根；`apps/cli/tests` 里直接测内核模块的用例归位 | `zig build layer:check` 证明运行器、新包和内核侧测试都不依赖 `cli`；bench smoke 用运行器跑通；`metacodes` 的 stream-json 输出逐字节不变 |
| 3 | 给 ABI 补表；TUI、web、daemon 从 `agent_loop.run` 换到 Session；TUI 只用 ABI 和 `base` | `apps/cli/src` 对 `metacodes-internal` 的引用从 1331 降到 0，`layers.zon` 里 `cli` 的 `allowed_dependencies` 只剩 `base` 和 ABI SDK |
| 4 | TUI 按内核发布包构建，CI 规则切换 | 只改内核的 PR 不跑 TTY 和 CLI 套件；改 lock 的 PR 全跑 |
| 5 | 拆仓库，保留历史 | 三个仓库各自 CI 通过并能独立发版 |

### 4.1 风险

- **内核失去 TUI 测试这层保护。** TUI 的测试和 product 套件现在顺带验证内核行为。切换前要把其中验证内核行为的用例（MCP、provider、TinyKG、teamwork）在内核侧用运行器补上等价测试，否则这类回归要到 TUI 升级时才发现。
- **跨边界的改动变成三步。** 拆开以后，同时改 TUI 和内核的功能要走“内核 PR、内核出开发版、TUI 升级 lock”三步。每次合并都产出开发版（决定 5）就是为了让这一步不必等正式发版。
- **ABI revision 会涨得更快。** experimental 期间每次加表都是一次硬切，MetaWork 也要跟着升级。§8 建议把新表合并进少数几个 revision。
- **`release/X.Y` 与现有发布分支同前缀。** 发版流程已经用 `release/<version>`（如 `release/0.18.1`）承载发版 PR（[发布设计](RELEASE_AUTOMATION_DESIGN.md) §3 Stage A）。维护分支的命名和分支保护规则要在定发布规则时一并处理，避免两类分支混淆。
- **二进制体积。** TUI 静态链接内核库以后，标准库和 `base` 可能各带一份，要实测。

### 4.2 运行路径

TUI、web、daemon 和 `main.zig` 的 `-p` 模式直接调 `agent_loop.run`，C ABI 包的是 `AgentSession`
（`packages/session/src/core/agent_session.zig`），两者装配的运行参数不同，差异见 §7。第 3 步要把 TUI 换到 Session 上；第 2 步的运行器保持现状，不在这一步换路径。

### 4.3 `base` 的全局状态

`base` 会在内核库和 TUI 里各编译一份。两份各有自己的文件级变量：TUI 改自己那份，内核那份不受影响。`packages/base/src` 里有 11 个文件带文件级可变状态：

```sh
grep -rlE '^(pub )?(threadlocal )?var ' packages/base/src | grep -v _test | sort    # 11 个文件
```

| 文件 | 状态 | 谁在设置 | 是否必须经 ABI 运行时配置传给内核 |
|---|---|---|---|
| `util/log.zig` | 日志级别、模块过滤、日志文件 fd、是否写 stderr | CLI 启动时 `initFromEnv`、`--verbose` 调 `enableVerbose`、TUI 运行时 `setStderrEnabled(false)` | **是。** 内核库的日志要写到 TUI 指定的同一个文件、同样的级别，TUI 运行时不能让内核往 stderr 写（会画花屏幕）。ABI 运行时配置要能给出级别、模块过滤、日志文件和“禁止写 stderr” |
| `util/state_root.zig` | `--state-dir` 覆盖和解析缓存 | `main.zig` 解析 `--state-dir` 后调 `setFlagOverride` | **是。** ABI 的 Session 配置现在只有 `workspace_root` 和 `workspace_home`，没有状态目录；不传的话内核按环境变量自己解析，`--state-dir` 对内核无效 |
| `util/pricing.zig` | 用户配置的模型价格表 | App 启动时 `installConfigured` | **是**，或者由内核在创建 Runtime 时自己读状态目录里的 `config.json`（拿到状态目录后即可） |
| `util/toolchain.zig` | 安装布局（开发/发布）、ripgrep 和形式化内核可执行文件的路径缓存 | `main.zig` 调 `setLayout` | **是**，至少要传布局；路径缓存是各自进程内的惰性缓存，不需要传 |
| `platform/signal.zig` | “SIGPIPE 恒忽略”的声明 | CLI 启动时 `ignoreBrokenPipe` | **是。** 内核自己也创建 `std.Io.Threaded`（如 `packages/ai/src/api/provider_factory.zig` 经 `platform.signal.threadedIo`），std 的 init 会把进程级 SIGPIPE 换成处理器，只有本份的 `g_keep_broken_pipe_ignored` 为真时才立刻改回 SIG_IGN。TUI 只设置自己那份的话，内核一建 provider 的 I/O 就丢掉“恒忽略”，向已关闭 socket 的写会让其他线程阻塞中的网络调用返回 EINTR（`signal.zig` 里 `threadedIo` 的注释记录了这类回归）。宿主要经 ABI 声明信号策略，内核创建 I/O 时遵守它 |
| `platform/process.zig` | Windows 的 spawn 串行锁、POSIX 的 fork 串行锁、管道命名计数、最近一次 spawn 失败（threadlocal）、一个测试开关 | 模块内部 | **否，但要处理。** 两份锁互不知道对方：TUI 和内核在不同线程同时 fork 时，一边打开的管道可能漏进另一边的子进程，读端等不到 EOF（锁的注释描述的正是这种挂死）。需要让 TUI 的子进程创建走内核那份的锁（ABI 暴露 `fork_serial_lock/unlock`，或 TUI 经 ABI 让内核代为 spawn），在 §8 列为单独任务 |
| `platform/terminal.zig` | Windows 控制台代码页、按键解码、输入回放缓冲、退出时恢复终端的模式 | TUI | **否。** 只有 TUI 用终端 |
| `platform/paths.zig` | Windows 上 home、temp、状态目录、codex home、launcher、git bash 的 UTF-8 缓存 | 首次读取时惰性填充 | **否。** 只是环境变量的缓存，两份读到的值相同 |
| `platform/net.zig` | Windows 上 `WSAStartup` 是否已调用 | 首次用网络时 | **否。** 每份各调一次，`WSAStartup` 允许重复调用 |
| `highlight/hl_adapter.zig` | 高亮规则表的互斥锁 | 模块内部 | **否。** 两份各管自己的规则表 |
| `tools/test_tmp.zig` | 测试临时目录是否已建 | 测试 | **否。** 只在测试里用 |

需要经 ABI 传给内核的是五项：日志、状态目录、价格表、安装布局和信号策略。它们可以放进一个“运行时配置”结构，在创建 Runtime 时传入（§6.6）。`platform/process.zig` 的锁需要单独设计。

`packages/coding/src/core/context_caps.zig` 的 `configureStateRoot` 不在 `base` 里，但性质相同：CLI 启动时设置状态目录，内核侧的上下文上限从这里读。它也要经同一个运行时配置传入。

## 5. TUI 对内核的引用：逐条归类

### 5.1 统计口径

```sh
grep -rho 'metacodes-internal' apps/cli/src | wc -l                                    # 1331
grep -rhoE '@import\("metacodes-internal"\)(\.[a-zA-Z_][a-zA-Z0-9_]*){1,3}' apps/cli/src | wc -l   # 1329
grep -rhoE '@import\("metacodes-internal"\)(\.[a-zA-Z_][a-zA-Z0-9_]*){1,3}' apps/cli/src | sort -u | wc -l   # 488
```

1331 和 1329 之差是两处整体 import（`const internal = @import("metacodes-internal");`）：

- `apps/cli/src/app/metask_session_list.zig:2`：经 `internal` 用了 `platform`、`api.catalog_fetch`、`api.models_cache`、`util.time`、`util.log`，都已在 488 条里。这个文件只被 `app.zig` 引用，随 `app.zig` 移到内核侧。
- `apps/cli/src/repl/loop.zig:6572`：一个测试夹具，经 `internal` 用了 `util.fs.testing`、`util.fs.mkdirParents`、`tools.context.ToolContext` 和 `swarm.tools.executeTeamCreate`。前两项属于 `base`；后两项随 §6.7 的团队接口一起改成经 ABI 建团队。

“条目”是 `metacodes-internal` 之后最多三段的名字，例如 `core.agent_loop` 和 `core.agent_loop.Options`
算两条。每条的引用数用下面的命令得到，附录列出的数字就是它的输出：

```sh
grep -rhoE '@import\("metacodes-internal"\)(\.[a-zA-Z_][a-zA-Z0-9_]*){1,3}' apps/cli/src \
  | sed 's/@import("metacodes-internal")\.//' | sort | uniq -c
```

每类的“引用数”是该类条目在 `apps/cli/src` 里的全部引用（包括在运行器侧文件里的），所以五类加起来等于 1329。

### 5.2 怎么判断一条引用在第 2 步之后还在不在 TUI

**第 2 步移到内核侧的文件**（它们里面的引用随文件走）：

- `repl/headless.zig`、`repl/stream_json_backend.zig`（headless 运行器本体）；
- `app.zig`（TUI 和 headless 共用的启动代码。终端相关的部分留在 TUI，但它们对内核的引用不比 `base` 多，归类时按整文件移走计）；
- `app/` 下的启动代码：`mcp_startup.zig`、`kg_startup.zig`、`kg_autostart.zig`、`presets.zig`、`state_env.zig`、`route_state.zig`、`teammate_route.zig`、`mcp_hotplug.zig`、`metask_session_list.zig`；
- `app/sealed_cli.zig`（`metacodes sealed`，见下一条）。

**内核自有、不需要交互的子命令随运行器走**：`doctor`、`kg`、`kgd`、`ledger`、`sealed`、`teamwork run|status|resume`
和 teamwork 的 MCP 服务。它们只读写内核状态、输出文本或 JSON。TUI 发行包已经带运行器（§3），`metacodes doctor`
等命令由 TUI 转给运行器执行。这是本文的判断，第 2 步的任务分解（§8）把它列为单独一项。

**`main.zig` 按函数分。** `main.zig` 有 347 处引用，分三种：

- **只给测试用的转出，239 处。** 形如 `pub const X = @import("metacodes-internal")…;`，在 `main.zig` 里（去掉注释和字符串后）没有再用到 `X`。它们存在只是因为 `tests/component` 等以 `main.zig` 为根模块编译、经 `cc.X` 访问内核模块。第 2 步内核侧测试换根、`apps/cli/tests` 里直接测内核的用例归位后就可以删掉。
- **运行器侧函数里的引用**：参数解析之后的启动配置（`applyStartupOutcome`、`applyProviderRoute`、`resolveStoredSelection`、`storedDefaultOn`、`applyDecidedPreset`、`presetFacts`、`inferProviderKind` 等）、`-p` 模式的运行（`main` 里的 `agent_loop.run`）、teammate 子进程的启动、上面列出的内核子命令（`runDoctor`、`runKg`、`runKgd`、`maybePrepareTeamwork`、`serveTeamworkMcp`）。
- **留在 TUI 的函数**：登录和登出（`maybeRunAuthCommand` 中的 `login`/`logout`、`runMetaskDeviceLogin`、`runProviderKeyLogin`、`runProviderKeyGrantLogin`、`runProviderOAuthLogin`、`finishMetaskSignIn`、`printLoginStatus` 等 30 个）、`install`/`update`、`printHelp`、参数解析（`parseArgs`、`parseArgsInto`、`parsePermMode`）、`interactiveRepl`、web 入口（`webSurface`、`resolveWebSurface`），以及 `main` 里的终端、信号、日志、版本号。

测试转出的统计方法（去掉 `//` 注释、字符串和 `\\` 多行字符串后，数每个转出名在声明之外出现的次数）：

```sh
python3 - <<'EOF'
import re
src = open('apps/cli/src/main.zig').read()
keep = lambda m: m.group(0) if m.group(0) == '"metacodes-internal"' else '""'
s = '\n'.join('' if l.lstrip().startswith('\\\\') else re.sub(r'"(?:\\.|[^"\\])*"', keep, l).split('//')[0]
              for l in src.split('\n'))
pub = re.findall(r'^pub const (\w+) = @import\("metacodes-internal"\)', s, re.M)
print(len(pub), sum(1 for a in pub if len(re.findall(r'(?<![\w.@])' + a + r'\b', s)) == 1))   # 275 239
EOF
```

剩下的 162 条在第 2 步后仍被 TUI 用到，按下面的顺序归类：属于 `base` 包（`metacodes-base` 和
`platform`）的归第 3 类；纯显示用的归第 4 类；需要内核数据或行为的归第 2 类；不属于这三种的归第 5 类并逐条说明。

### 5.3 结果

| 类 | 条目数 | 引用数 | 说明 |
|---|---:|---:|---|
| 1. 运行器和启动代码移走后 TUI 不再需要 | 274 | 374 | 134 条（134 处）只出现在测试转出里；115 条（189 处）只出现在移走的文件里（含测试转出）；25 条（51 处）还出现在 `main.zig` 的运行器侧函数里 |
| 2. 需要 C ABI 新接口 | 153 | 522 | 按功能分 9 组，见 §6 |
| 3. 属于 `base`，走 `base` 包 | 51 | 413 | `platform` 26 条 166 处，`util` 19 条 235 处，`version` 和 `version_info` 2 条 6 处，`highlight` 2 条 2 处，`api.model_name` 1 条 2 处，`tools.test_tmp` 1 条 2 处（后三者在 `metacodes-base` 里） |
| 4. 呈现逻辑，搬到 TUI | 4 | 10 | 见 §5.4 |
| 5. 其他 | 6 | 10 | 见 §5.5 |
| 合计 | 488 | 1329 | |

全部 488 条的归属见附录 A。

第 3 类的引用数大，是因为日志、时间、文件系统这些基础工具到处在用；它们不需要改调用点，只需要换依赖。真正的工作量在第 2 类和第 1 类背后的代码移动。

第 3 类已经换完：`cli` 的模块直接接 `metacodes-base` 和 `platform`，`apps/cli/src` 里经 `metacodes-internal` 引用 `base` 条目的地方为 0（规则见 [AGENTS.md](../AGENTS.md)）。

### 5.4 第 4 类：呈现逻辑

| 条目 | 引用数 | TUI 调用点 | 处理 |
|---|---:|---|---|
| `core.edit_hl_cache.EditHlCache` | 4 | `repl/tui/tui_backend.zig`、`repl/tui/widget/tool_card.zig` | 编辑卡片的语法高亮缓存。现在由内核在 Edit 工具执行时填，TUI 渲染时读。高亮只服务显示，改为 TUI 收到编辑事件后用 `base` 的 `highlight` 自己算，内核不再持有这份缓存（`agent_loop.Options.edit_hl_cache` 随之删除） |
| `api.catalog.effortLabel` | 1 | `repl/tui/render_region.zig` | 推理强度的显示文字。挪到 TUI；强度的取值从 §6.3 的模型列表接口拿 |
| `teamwork.progress` | 4 | `repl/teamwork.zig`、`repl/tui/render_region.zig`、`repl/tui/widget/agent_tree.zig` | 只迁走显示用的 `Board` 缓存。`Snapshot` 和事件类型还被 `packages/teamwork/src/runtime.zig` 用来构造事件，并由 `command.zig` 编码成运行器的 `teamwork.snapshot` / `teamwork.event` 输出，留在内核。TUI 从 §6.7 的团队接口拿数据，构造自己的显示模型 |
| `api.metask_oauth.replacedNote` | 1 | `repl/loop.zig` | 换登录后提示“原来的登录被替换”的一句文字。挪到 TUI；是否替换由 §6.1 的登录接口返回 |

### 5.5 第 5 类：其他

| 条目 | 引用数 | TUI 调用点 | 说明和处理 |
|---|---:|---|---|
| `provider.oauth.writeAtomicPrivate` | 1 | `app/mcp_config_edit.zig` | 通用的“原子写入私有文件”，放错了包。下沉到 `base` 的 `util.fs` |
| `tools.common.spawnCaptureStdoutAbortableTimed` | 1 | `repl/loop.zig` | 启动时取 git 信息生成提示用的通用子进程捕获。下沉到 `base` 的 `platform.process` |
| `skills.skill.findRepoRoot` | 5 | `app/mcp_cli.zig` | 通用的找仓库根目录。下沉到 `base` 的 `util.path` |
| `tools_root.registry` | 1 | `repl/tui/widget/tool_card.zig` 的一个测试 | 测试断言“除少数例外，所有注册工具在卡片上可见”。工具清单改从 ABI 的 Runtime 描述里拿，或者把这个测试移到内核侧 |
| `provider.metask_ledger.read` | 1 | `main.zig` 的 `maybeRunAuthCommand`（`metacodes ledger metask`） | 内核自有的只读子命令，按 §5.2 随运行器走，TUI 只转发 |
| `version` | 1 | `app/bench_cli.zig` | 第 1 步删除 `bench_cli.zig` 后消失 |

## 6. ABI 缺口清单

现有 ABI 是 7 张表：`runtime`、`session`、`session_control`、`skill`、`mcp`、`goal`、`team`，表里共 31
个函数。加上根结构里的 `buffer_release` 和导出入口 `metask_agentcore_get_api`，头文件里共有 50
个函数指针类型（包括宿主实现的回调）加 1 个导出函数，即 51 个函数：

```sh
sed -n '/typedef struct metask_agentcore_runtime_api_v1/,/} metask_agentcore_api_v1;/p' sdk/metask/agentcore.h \
  | grep -cE '^\s+metask_agentcore_[a-z0-9_]+_fn_v1 [a-z_]+;'                              # 32（31 + buffer_release）
grep -cE 'typedef [a-z0-9_ ]+\(\*metask_agentcore_[a-z0-9_]+_fn_v1\)' sdk/metask/agentcore.h   # 50
grep -c '^const void \*metask_agentcore_get_api' sdk/metask/agentcore.h                       # 1
```

第 2 类的 153 条按功能分 9 组。每组的“引用数”同 §5.1 口径；“TUI 调用点”只列第 2 步之后仍留在 TUI 的文件。

| 组 | 条目数 | 引用数 | 现有 ABI 覆盖到哪里 |
|---|---:|---:|---|
| 6.1 登录与凭据 | 18 | 62 | 只有 `session.update_credential`（换一个已拿到的凭据） |
| 6.2 provider 配置 | 20 | 90 | 无；Session 创建时只收 `provider_kind_code`、`api_key`、`base_url` |
| 6.3 模型列表与选择 | 22 | 50 | `session_control.set_model`（换模型），没有列表和能力查询 |
| 6.4 会话运行、事件与交互 | 48 | 145 | `session.run_input`、`abort`、`submit_input`，`on_event`/`on_ui_request` 回调，`goal` 表；缺 §7 的运行参数 |
| 6.5 会话记录 | 7 | 58 | `session_control.restore`、`export_checkpoint`、`rewind_to_user_message`；没有列出和读取历史会话 |
| 6.6 运行时配置 | 7 | 23 | `runtime.create` 只收工具、MCP、团队开关和 preview |
| 6.7 后台任务、子 agent 与团队 | 17 | 48 | `team.describe`、`team.poll`；没有后台任务和 teamwork |
| 6.8 MCP、Skill 和自定义 agent 的管理 | 8 | 22 | `mcp` 表（应用配置、刷新、描述、选择）、`skill` 表（查目录、绑定）；没有改配置文件、MCP OAuth、Skill 开关、agent 列表 |
| 6.9 知识图谱（KG） | 6 | 24 | 无 |
| 合计 | 153 | 522 | |

下面每组写明建议新增的表或函数、现有 Zig 实现所在的文件、TUI 里的调用点。函数名是建议，定稿时按 [AgentCore binary ABI](AGENTCORE_BINARY_ABI.md) 的命名和所有权规则调整。各组条目的完整列表见附录 B。

### 6.1 登录与凭据（18 条，62 处）

- **建议新增 `auth` 表**：`status`（各 provider 的登录状态和凭据来源，供 `metacodes login --status`）、`begin_login`（浏览器 PKCE、设备码、粘贴 key 三种方式，返回要展示给用户的 URL 或代码）、`complete_login`（提交回调或用户输入，返回结果和“是否替换了原登录”）、`cancel_login`、`logout`（Metask 或指定 provider，含撤销）、`import_token_response`。登录过程需要等待用户时用异步句柄加轮询，不在 ABI 调用里阻塞。
- **实现**：`packages/ai/src/core/auth.zig`、`packages/ai/src/api/{metask_oauth,metask_sign_in,oauth_login,oauth_exchange,oauth_revoke,openrouter_login,provider_login,login_worker,api_keys}.zig`、`packages/ai/src/provider/{oauth,credential,api_key_store}.zig`、`packages/ai/src/client.zig`。
- **TUI 调用点**：`main.zig` 的 30 个登录相关函数（110 处，§5.2），`repl/loop.zig`、`repl/dialogs.zig`（`/login` 对话框）、`repl/next_step.zig`、`repl/tui/render_region.zig`、`app/providers_cli.zig`、`app/sign_out.zig`、`app/mcp_cli.zig`、`app/terminal_prompt.zig`。

### 6.2 provider 配置（20 条，90 处）

- **建议新增 `provider` 表**：`list_profiles`（内置和自定义 provider、别名、vendor、协议方言）、`describe_profile`、`add_custom` / `remove_custom`、`set_default`（写入状态目录里的配置文档）、`probe`（`metacodes providers probe`）。返回 JSON 文档，由 ABI 定 schema。
- **实现**：`packages/ai/src/provider/{config_doc,config_store,custom_provider,profile,registry,ids,alias,host,vendor}.zig`、`packages/ai/src/provider/profiles/{openrouter,zai_coding_plan}.zig`、`packages/ai/src/api/{dialect,model_adapter,model_probe,provider}.zig`、`packages/ai/src/api/dialects/registry.zig`。
- **TUI 调用点**：`main.zig`（14 处，登录后写默认 provider、`printProviderCredentialHelp`、`runInstall`）、`repl/loop.zig`、`repl/dialogs.zig`、`app/providers_cli.zig`（`metacodes providers` 整个子命令）、`repl/next_step.zig`、`repl/picker_host.zig`、`app/sign_out.zig`、`repl/model_picker.zig`、`repl/model_picker_view.zig`、`repl/model_command.zig`。

### 6.3 模型列表与选择（22 条，50 处）

- **建议新增 `models` 表**：`list_offers`（某 provider 可用的模型、价格档、上下文、能力、推理强度选项；可选强制刷新远端目录）、`validate_selection`（选中的模型和强度是否可用，不可用时给原因）、`resolve_selection`（把用户输入的模型名解析成 offer，含子 agent 的模型选择规则）、`usage_quota`（Codex 等 provider 的额度）。会话中途换模型继续用已有的 `session_control.set_model`。
- **实现**：`packages/ai/src/api/{catalog,catalog_fetch,models_cache,model_availability,capability,codex_usage,request_overrides}.zig`、`packages/ai/src/provider/{control_plane,controls,offer,selection,model_listing}.zig`、`packages/ai/src/types.zig`（`ReasoningEffort`）、`packages/coding/src/tools/agent.zig`（`resolveModelSelection`）。
- **TUI 调用点**：`main.zig`（`promptModelAndEffort`、`fetchMetaskListing`、`finishMetaskSignIn`）、`repl/loop.zig`、`repl/model_picker.zig`、`repl/model_picker_view.zig`、`repl/picker_host.zig`、`repl/model_command.zig`、`app/providers_cli.zig`、`repl/tui/render_region.zig`、`app/sign_out.zig`、`repl/dialogs.zig`、`session_service.zig`、`repl/next_step.zig`。

### 6.4 会话运行、事件与交互（48 条，145 处）

这一组的大部分不是“缺一个函数”，而是 TUI 走的是另一条运行路径（§7）。

- **先在 Zig 层把 TUI、web、daemon 换到 `AgentSession`**，补齐 §7 列出的运行参数。换完以后，`agent_loop`、`ui_backend`、`tee_backend`、`writer_backend`、`diagnostics_backend`、`evaluation_backend`、`tools_root`、`permission_root.createContext` 等装配类条目在 TUI 里自然消失。
- **然后补 ABI**：
  - `session_control.set_run_policy`：过程门和评估门（`check_gate`、`isolated_verifier`、`learning_turn`、`test_integrity`、`stall_gate`、`delivery_cadence`、`progress_updates`）和成本上限。
  - `session.run_input` 的选项增加“有待处理输入”探测和“转后台”请求（对应 `pending_input`、`background_request`）。
  - `on_event` 的事件补齐 TUI 现在从 `ui_event`、`usage`、`model_error`、`last_error`、`stream` 拿到的内容：用量、模型错误详情、流式状态、工具进度心跳（`spawn_tick_fn`）。
  - `on_ui_request` 的权限请求附带内核判断的“难以撤销”标记（替代 TUI 里直接调用 `permission.bash_parser`），问答请求的上限和“改为聊天”的约定值（`tools.ask_user.MAX_QUESTIONS`、`chat_sentinel`）写进头文件常量。
  - `session.run_shell`：`!cmd` 执行并把输出追加到会话（`tools.bash`、`tools.context`）。
  - `session_control.reload_hooks`（`permission.hooks`）、`session_control.describe` 补充项目规则激活状态（`project_rule_activation`）。
  - `goal` 表补 `continuation_prompt`（`core.goal` 的续跑提示，TUI 现在自己生成）。
  - `runtime.shutdown`（`core.shutdown`）、挂起状态查询（`suspend_state`）。
  - web 和 daemon 的事件日志（`event_journal`、`tool_observation_journal`、`host_queue`、`wire`、`frontend_capabilities`）：web 和 daemon 是另一种呈现。它们现在直接读写内核的事件日志，改成订阅 `on_event` 后由呈现态自己落盘，或者由内核提供 `session_control.read_journal`。
  - 遥测（`telemetry.store`、`telemetry.telemetry`）：按会话开关和 span 存储位置并入 §6.6 的运行时配置。
- **实现**：`packages/coding/src/core/{agent_loop,check_gate,isolated_verifier,learning_turn,test_integrity,stall_gate,delivery_cadence,project_rule_activation,suspend_state,usage,event_journal,tee_backend,writer_backend,diagnostics_backend,evaluation_backend}.zig`、`packages/coding/src/core/protocol/{wire,frontend_capabilities,chat_sentinel}.zig`、`packages/guard/src/core/protocol/{ui_backend,ui_event,ui_request,permission_choice}.zig`、`packages/guard/src/core/{goal,shutdown,tool_observation_journal}.zig`、`packages/guard/src/permission/{bash_parser,hooks}.zig`、`packages/guard/src/permission.zig`、`packages/coding/src/tools.zig`、`packages/coding/src/tools/{context,bash,ask_user}.zig`、`packages/coding/src/skills/cli_adapter.zig`、`packages/session/src/core/host_queue.zig`、`packages/ai/src/api/{stream,model_error,last_error}.zig`、`packages/ai/src/client.zig`、`packages/telemetry/src/{store,telemetry}.zig`。
- **TUI 调用点**：`repl/loop.zig`（24 处）、`web/session.zig`、`web/backend.zig`、`session_service.zig`、`daemon/app_driver.zig`、`repl/tui/tui_backend.zig`、`main.zig`（`parseArgsInto`、`printNextStep`）、`web/server.zig`、`repl/tui/dialog/{ask_question,permission,hard_to_undo}.zig`、`daemon/{serve_multi,registry,serve,uds}.zig`、`repl/{replay,next_step,input}.zig`、`web/submission.zig`。

### 6.5 会话记录（7 条，58 处）

- **建议新增 `transcript` 表**：`list_sessions`（按工作目录列出历史会话，供 `--resume` 和会话选择器）、`read_messages`（按页读出消息，标出宿主注入的文本，供转录查看器和回放）、`resolve_session_id`。会话 ID 在 ABI 上用字节串，不暴露 `SessionId` 结构。恢复会话继续用 `session_control.restore`。
- **实现**：`packages/kernel/src/{conversation,message,session_id}.zig`、`packages/coding/src/core/{transcript,host_injection_meter}.zig`。
- **TUI 调用点**：`session_service.zig`、`repl/loop.zig`、`repl/transcript_viewer.zig`、`repl/replay.zig`、`daemon/serve_multi.zig`、`repl/tui/render_region.zig`、`web/server.zig`、`daemon/registry.zig`、`daemon/app_driver.zig`、`web/session.zig`。

### 6.6 运行时配置（7 条，23 处）

- **建议扩展 `metask_agentcore_runtime_config_v1`**（或新增一个 `runtime_settings` 结构）：状态目录、日志（级别、模块过滤、日志文件、禁止写 stderr）、价格表、安装布局、信号策略、遥测开关，即 §4.3 要传的全部设置；Session 配置补默认权限模式和 preview 特性集。TUI 不再构造内核的 `types.Config`，改为把命令行参数映射到这两个结构。权限模式的名字和解析规则写进头文件的枚举，TUI 用同一份取值（`permission.mode.parse` / `parseStrict` / `canonical`）。
- **实现**：`packages/ai/src/types.zig`（`Config`）、`packages/guard/src/permission/mode.zig`、`packages/coding/src/core/context_caps.zig`，以及 §4.3 列出的 `base` 文件。
- **TUI 调用点**：`main.zig`（22 处：`parseArgsInto`、`parseArgs`、`parsePermMode`、`main`、`interactiveRepl`、`webSurface` 等）、`session_service.zig`、`web/submission.zig`、`repl/loop.zig`、`repl/model_command.zig`、`repl/dialogs.zig`、`repl/tui/{ui_state,render_region,event}.zig`、`repl/tui/widget/status_bar.zig`、`daemon/serve_multi.zig`、`web/session.zig`。

### 6.7 后台任务、子 agent 与团队（17 条，48 处）

- **建议新增 `jobs` 表**：`list`（后台 Bash、子 agent 和计划任务，含状态和输出摘要）、`describe`、`cancel`、`subscribe`（变化通知，或者并入 `on_event`）。**扩展 `team` 表**：`deliver_message`、`read_inbox`、`poll_lead_inbox`（现在 TUI 在空闲时直接读写团队邮箱文件）。**新增 `teamwork` 表**：`prepare`、`start`、`snapshot`（席位和候选的快照）、`interview`（交互式需求访谈）。
- **实现**：`packages/coding/src/core/{agent_job_registry,task_store,subagent}.zig`、`packages/coding/src/swarm/{context,mailbox,team,tools}.zig`、`packages/teamwork/src/{command,interview,runtime,types}.zig`。
- **TUI 调用点**：`repl/loop.zig`、`repl/tui/widget/agent_tree.zig`、`web/session.zig`、`repl/teamwork.zig`、`repl/tui/render_region.zig`、`daemon/app_driver.zig`、`repl/tui/ui.zig`、`session_service.zig`、`main.zig`（`panicAfterPendingOutput`）。

### 6.8 MCP、Skill 和自定义 agent 的管理（8 条，22 处）

- **扩展 `mcp` 表**：`edit_configuration`（`metacodes mcp add|remove` 写配置文件）、`begin_oauth` / `complete_oauth`（MCP 服务的 OAuth）；工具名里 MCP 前缀的约定写进头文件常量（`mcp.naming`）。**扩展 `skill` 表**：`set_enabled`（Skill 开关，`skills.overrides`）、补全用的 Skill 列表（`skills.runtime.catalog`、`definition`）可以复用现有 `resolve_catalog`，需要确认返回内容够补全用。**新增 `agents.list`**：自定义 agent 列表和来源（`agents.set`、`agents.def.Origin`）。
- **实现**：`packages/coding/src/mcp/{config,oauth}.zig`、`packages/guard/src/mcp/naming.zig`、`packages/coding/src/skills/overrides.zig`、`packages/coding/src/skills/runtime/{catalog,definition}.zig`、`packages/coding/src/agents/{set,def}.zig`。
- **TUI 调用点**：`repl/loop.zig`、`repl/dialogs.zig`、`app/mcp_cli.zig`、`repl/complete.zig`、`app/mcp_config_edit.zig`、`repl/tui/widget/tool_card.zig`。

### 6.9 知识图谱（6 条，24 处）

- **建议新增 `kg` 表**：`status`（连接和降级状态）、`scoped_recall`（给一次输入构造召回上下文，web 和 daemon 在运行前调用）、`plan_view`（渲染计划视图的 Markdown）、`sync`（自动同步）。召回注入如果随 §6.4 换到 Session 路径由内核内部完成，`scoped_recall` 和 `inject` 就不必暴露。
- **实现**：`packages/coding/src/kg/{client,inject,scoped_recall,autosync,plan_view}.zig`。
- **TUI 调用点**：`repl/loop.zig`、`web/session.zig`、`daemon/app_driver.zig`。

## 7. 两条运行路径的差异

TUI 的运行参数由 `apps/cli/src/session_service.zig` 的 `buildRunOptions` 统一装配，REPL 在
`apps/cli/src/repl/loop.zig` 的主 run 前再补宿主专属字段；web 和 daemon 用 `web/session.zig` 的
`buildWebOptions`，它没有在 `buildRunOptions` 之外再加字段。Session 路径的参数在
`packages/session/src/core/agent_session.zig` 构造 `run_options` 的那一段。

`agent_loop.Options`（`packages/coding/src/core/agent_loop.zig`）有 107 个字段。TUI 设置的字段里有 46
个是 Session 路径不设置的：

| 种类 | 字段 |
|---|---|
| 宿主持有的对象（20） | `edit_hl_cache`、`lsp`、`agent_jobs`、`job_notifications`、`tasks`、`kg`、`jev`、`dyn_registry`、`host_services`、`agents`、`skills_set`、`mcp_sessions`、`mcp_unavailable`、`file_change_journal`、`api_client`、`time_announcer`、`telemetry`、`model_tiers`、`model_switch_compact`、`rsi_policy` |
| 配置值（10） | `harnessmm`、`rsi`、`verbose`、`hide_deferred_tools`、`inject_user_context`、`kg_projects_dir`、`memdir_abs`、`metask_ledger_protocol`、`cost_budget_usd`、`synthetic_user_input` |
| 过程门和评估门（10） | `check_gate`、`isolated_verifier`、`learning_turn`、`test_integrity`、`stall_gate`、`delivery_cadence`、`delivery_cadence_observe`、`delivery_cadence_thresholds`、`progress_updates`、`progress_updates_observe` |
| 回调和信号（6） | `pending_input`（是否有待处理输入）、`spawn_tick_fn`（工具进度心跳）、`background_request`（转后台请求）、`request_gate`（评估时的请求闸门）、`tool_changes`（工具集变化）、`mcp_late`（迟到的 MCP 服务探测） |

反过来，Session 设置而 TUI 不设置的有 11 个：`agent_ident`、`colorize`、`compaction_control`、`host_run`、`provider_factory`、`resolve_relative_paths`、`response_observer`、`retractable_stream_retries`、`run_inputs`、`session_id`、`tool_dispatcher`。

回调之外，两条路径的输出也不同：TUI、web 和 daemon 各自实现 `core.protocol.ui_backend` 的 `emit` 和
`poll`（`repl/tui/tui_backend.zig`、`web/backend.zig`），直接收内核事件；Session 路径把事件翻译后经 ABI 的
`on_event` 和 `on_ui_request` 交给宿主。第 3 步换路径时，TUI 的后端改成消费 ABI 事件。

统计方法：取 `Options` 结构体的字段名，再分别在三段装配代码里找 `.字段 =`：

```sh
python3 - <<'EOF'
import re
def body(path, start, end):
    t = open(path).read(); a = t.index(start); return t[a:t.index(end, a)]
opts = body('packages/coding/src/core/agent_loop.zig', 'pub const Options = struct', '\n};')
fields = re.findall(r'^    (\w+): ', opts, re.M)
def sets(text): return {f for f in fields if re.search(r'(?<!\w)\.' + f + r'\s*=(?!=)', text)}
sess = sets(body('packages/session/src/core/agent_session.zig', 'const run_options: agent_loop.Options = .{', 'const run_provider'))
tui = sets(body('apps/cli/src/session_service.zig', 'pub fn buildRunOptions', '\n}\n')) | \
      sets(body('apps/cli/src/repl/loop.zig', 'var run_opts = session_service.buildRunOptions', 'const result = agent_loop.run(').replace('run_opts.', '.'))
print(len(fields), len(tui - sess), len(sess - tui))   # 107 46 11
EOF
```

`apps/cli/tests/component/session_api_parity_test.zig` 已经锁住了两条路径的一部分等价关系（[API overview](API.md)），第 3 步换路径时以它为起点扩充。

### 7.1 三个宿主的运行路径（任务 3.2、3.12）

TUI、Web 和 daemon 都经 AgentCore 的 ABI Session 运行。三个宿主在
`apps/cli/src/` 中只使用 Zig SDK 和 `base` 提供的接口。账号、配置、模型路由和启动策略
由共享产品运行层组装。终端通过 `base.app.session_host.Terminal` 取得会话操作，
Web 和 daemon 通过 `base.app.startup.Service` 接收单个会话或会话池。

`apps/metacodes/main.zig` 将终端前端与运行层装配为 `metacodes`。CLI 先处理交接、
目录参数和命令转发，再由 `startup.start` 使用前端回调执行命令或启动会话。
`packages/runner/src/runner_main.zig` 继续独立构建 `metacodes-runner`。
组件测试可以直接构造真实的 App。生产和测试的依赖边界见 §8.2。

**迁移记录。** 以下是任务 3.2 完成时的中间状态和当时的统计命令。

TUI、web 和 daemon 不再直接调 `agent_loop.run`，而是经 `App.hosted`（`HostedSession`，
`packages/session/src/core/hosted_session.zig`）运行。宿主交给它的是一份分组的运行参数
`hosted_session.RunOptions`，由 `session_service.buildHostedOptions` 统一装配，web 和 daemon 用
`web/session.zig` 的 `webHostedOptions`，REPL 在主 run 前补本节表里“过程门”“运行控制”“信号”三组。
`hosted_session.loopOptions` 是把这份参数映射成 `agent_loop.Options` 的唯一位置；事件经
`EventSink`（带 run id）交给宿主，生成期的输入经 `HostInput` 取。

`HostedSession` 与 `AgentSession` 并列，而不是给 `AgentSession` 加一种模式：`AgentSession` 自己持有
对话、provider、权限上下文和工具集，ABI 宿主经它创建和修改这些状态；TUI 的 `App` 也各持有一份，
`apps/cli/src` 里引用 `.conversation` 110 处、`permission_ctx` 96 处。`HostedSession` 每次运行借用宿主
的这几样对象，Session 一侧负责参数装配、运行身份和事件路由。下表的分组就是任务 3.6 到 3.10 补 ABI
时的单位：值类的组（提示和设置、过程门、运行控制）可以原样成为 ABI 的运行策略，对象类的组要先改成
由 Session 自己持有。

TUI 设置而 `HostedSession` 不设置的字段数为 0（106 是 `Options` 当前的字段数，69 是 TUI 设置的字段数）：

```sh
python3 - <<'EOF2'
import re
def body(path, start, end):
    t = open(path).read(); a = t.index(start); return t[a:t.index(end, a)]
opts = body('packages/coding/src/core/agent_loop.zig', 'pub const Options = struct', '\n};')
fields = re.findall(r'^    (\w+): ', opts, re.M)
def sets(text): return {f for f in fields if re.search(r'(?<!\w)\.' + f + r'\s*=(?!=)', text)}
hosted = sets(body('packages/session/src/core/hosted_session.zig', 'pub fn loopOptions', '\n}\n'))
repl = body('apps/cli/src/repl/loop.zig', 'var run_opts = session_service.buildHostedOptions', 'session_service.runHosted(')
for group in ('signals', 'control', 'gates'): repl = repl.replace('run_opts.' + group + '.', '.')
tui = sets(body('apps/cli/src/session_service.zig', 'pub fn buildHostedOptions', '\n}\n')) | sets(repl.replace('run_opts.', '.'))
print(len(fields), len(tui), len(tui - hosted))   # 106 69 0
EOF2
```

§7 的 46 个字段在 main `2347c8cf` 上还剩 44 个（`edit_hl_cache` 已不在 `Options` 里，`progress_updates`
已由 Session 路径设置）的去向：

| 组（`hosted_session.RunOptions` 的字段） | 字段 | 现在 | 之后进 ABI |
|---|---|---|---|
| `objects`：宿主持有的对象（18） | `agent_jobs`、`agents`、`api_client`、`dyn_registry`、`file_change_journal`、`host_services`、`jev`、`job_notifications`、`kg`、`kg_projects_dir`、`lsp`、`mcp_sessions`、`mcp_unavailable`、`memdir_abs`、`skills_set`、`tasks`、`telemetry`、`time_announcer` | 宿主经 Session 的运行参数借给它 | 改由 Session 自己持有：后台任务和团队 3.8，MCP、Skill、自定义 agent 3.9，知识图谱 3.10，遥测随 §6.6 的运行时配置 |
| `prompt`：提示和设置（10） | `harnessmm`、`hide_deferred_tools`、`inject_user_context`、`metask_ledger_protocol`、`model_switch_compact`、`model_tiers`、`rsi`、`rsi_policy`、`synthetic_user_input`、`verbose` | 宿主传值 | 值随 Session 配置或运行选项传入（3.6），模型分级和换模型压缩随模型列表（3.5） |
| `gates`：过程门和评估门（9） | `check_gate`、`delivery_cadence`、`delivery_cadence_observe`、`delivery_cadence_thresholds`、`isolated_verifier`、`learning_turn`、`progress_updates_observe`、`stall_gate`、`test_integrity` | 宿主传值，默认关；REPL 主 run 和 web、daemon 自己打开 | `session_control.set_run_policy`（3.6） |
| `control`：运行控制（2） | `cost_budget_usd`、`request_gate` | 宿主传值 | 成本上限进 `set_run_policy`；评估请求闸门留在评估宿主（3.6） |
| `signals`：回调和信号（5） | `background_request`、`mcp_late`、`pending_input`、`spawn_tick_fn`、`tool_changes` | 宿主传回调 | “有待处理输入”和“转后台”进 `session.run_input` 的选项，工具进度心跳进 `on_event`（3.6）；MCP 迟到探测和工具集变化随 MCP 管理（3.9） |

没有字段需要留在 TUI。Session 设置而 `HostedSession` 不设置的 11 个字段（§7 末尾）保持 TUI 原来的
取值：它们是 ABI 宿主的约定（Run 身份、宿主工具、Skill 目录、候选回复观察、流式重试次数、按工作区
解析相对路径、不着色），TUI 设了会改变发给 provider 的字节或终端显示。

**历史引用清单（任务 3.12）。** 下表记录从 `e4c714a59` 开始整理的迁移项和当时的接口可用性。
盘点时 `apps/cli/src` 有 162 处 `metacodes-internal` 和 55 处 `metacodes-runner`。
现在两项均为 0。执行 `zig build layer:check` 可复核源码计数和构建接线。

| 组 | 引用（处数） | 主要文件 | 改走 | main 上有没有 |
|---|---|---|---|---|
| 会话记录的回看 | `core.conversation`、`core.message`、`core.host_injection_meter`、`core.session_id` 中回放和查看器的部分（约 11） | `repl/replay.zig`、`repl/transcript_viewer.zig` | `transcript` 表的 `read_messages`、`resolve_session_id` | 有（Runtime 级）；留到切 Session：回放的是 `App` 已载入的对话，现在改读 `transcript` 表要另写一套消息模型 |
| 知识图谱命令 | `kg.client`、`kg.plan_view`、`kg.autosync`（3） | `repl/loop.zig` | `kg` 表的 `status`、`plan_view`、`sync` | 有（Runtime 级）；留到切 Session：`/kg` 的 `mem`、`projects`、`gc`、`merge`、`forget`、`refs` 用 `App.kg`，表里没有对应的槽 |
| 内核自有子命令 | `headless`、`startup`、`login_status`、`key_sign_in`、`app.*` 启动项（约 13，runner） | `main.zig`、`app/` | 转给运行器可执行文件（见下文“子命令转发”）或 `auth`、`provider` 表 | `doctor`、`feedback`、`import`、`kg`、`kgd`、`ledger`、`sealed` 已转发；`feedback reproduce` 由运行器恢复、TUI 打开，恢复逻辑在 core（`session_bundle.restore`，ABI 为 `transcript->import_session` 的 `metacodes` 来源） |
| 呈现逻辑和值类型 | `types`（12）、`api.catalog`、`core.usage`（4）、`api.model_error`（4）、`core.shutdown`（3） | 各处 | 搬进 TUI 或 `base`（任务 3.11）；用量和模型错误走 `on_event` 的 `usage` 和模型失败详情 | 不需要新表；`usage` 事件有，随 ABI Session 消费；关停标志不加 ABI：TUI 自己的标志在信号处理里置位，退出时对每个 Session 调 `abort`；`types` 是 `App` 字段的类型，留到切 Session |
| 权限对话 | `permission.bash_parser`、`tools.ask_user`、`tools.context`、`core.protocol` 中对话的部分 | `repl/tui/dialog/` | `on_ui_request`，权限请求带“难以撤销”标记 | 标记归 META-367 的 c、d，内核算好放进权限请求；合入前不动 `repl/tui/dialog/hard_to_undo.zig` |
| 事件和 UI 后端 | `core.protocol`（17）、`api.stream`、`core.*_backend`（4） | `repl/tui/tui_backend.zig`、`web/backend.zig`、`daemon/` | `on_event`、`on_ui_request` | 有，但要 Session |
| 运行策略 | `core.check_gate`、`isolated_verifier`、`learning_turn`、`test_integrity`、`delivery_cadence`、`stall_gate`（7） | `repl/loop.zig`、`web/session.zig` | `session_control.set_run_policy` | 有（#1096），要 Session |
| 后台任务和子 agent | `core.agent_job_registry`（8）、`core.task_store`（3）、`core.subagent` | `repl/tui/`、`web/session.zig` | `jobs` 表 | 有（#1117、#1119），要 Session |
| 事件日志和运行记录 | `core.event_journal`（5）、`core.tool_observation_journal`（3）、`core.project_rule_activation`（3）、`core.transcript`（2） | `web/`、`daemon/` | 订阅事件后宿主自己落盘；`describe` 的 `run_control` | 不加 ABI：`event_journal.zig` 只依赖 `std` 和 `base`，挪进 `base`，web、daemon 经 `metacodes-base` 用，事件来自 `on_event`；放在切 web、daemon 的 PR 里 |
| 团队和 teamwork | `teamwork.*`（13）、`swarm.*`（9）、`teamwork_host` | `repl/teamwork*.zig`、`repl/tui/widget/agent_tree.zig`、`repl/loop.zig` | `team`、`teamwork` 表 | `snapshot` 有，`prepare`/`start`/`interview` 等 META-367 a2 |
| 知识图谱召回 | `kg.inject`、`kg.scoped_recall`（6） | `repl/loop.zig`、`web/session.zig`、`daemon/app_driver.zig` | 在 Session 的 Run 内召回 | 等 META-367 b |
| 运行环境 | `telemetry.*`（3）、`client`、`api.last_error` | `web/`、`session_service.zig` | Session 持有，遥测开关进运行时配置 | 等 META-367 c |
| 扩展、工具和权限对象 | `app.mcp_startup`（5）、`skills.cli_adapter`、`tools_root`、`tools.bash`、`permission_root`、`permission.mode`、`permission.hooks`、`core.hosted_session`、`core.agent_loop` | `session_service.zig`、`repl/loop.zig` | Session 持有，和 `mcp`、`skill` 表对齐 | 等 META-367 d |
| `App` 和模型选择器 | `app_root`（17）、`model_picker`（9）、`app.*` 其余、`feedback*`、`next_step` | 几乎每个宿主文件 | 宿主持有 ABI Session；选择器经 `models` 表和 Session 取数据 | 要 Session |

HTTP 宿主的地址、令牌校验、暴露限制及环境变量优先级已移到 `base.util.http_surface`。
TUI 的 server 和启动装配直接使用它；运行器的旧模块转发到同一份实现，不再由 TUI 引用运行器的 `web_surface` 源码。

HTTP `/spans` 的读取和 OTLP/JSON 包装已移到 `base.util.span_store`，内核仍负责记录 span。
ABI 路径通过 `transcript.list_sessions` 返回的 `project_dir` 和已发布的 Session ID 找到存储目录，
不再借用 `App` 的目录；从项目子目录启动时也读取实际内核会话的追踪。读取器保留 32 MiB 尾部、
完整行及原 OTLP 编码规则。遥测开关通过 Runtime 设置下发；公共启动和 `App` 生命周期由运行层管理。

宿主停止后台工作后仍保留 ABI Session 给已有 lease 读取；最终 destroy 成功后才释放回调后端、
日志和包装器。初始化失败或销毁被拒绝时，这些资源保留到重试成功，Runtime 也不会提前销毁。
web、单会话 daemon 的回调上下文由 Session 接管，多会话 daemon 的回收器保留完整关闭中的 slot。

**子命令转发。** 发行包里 `bin/metacodes` 旁边有 `bin/metacodes-runner`。`metacodes doctor`、`import`、`kg`、
`kgd`、`ledger`、`sealed` 在 `cli.prepare` 中交给它（`apps/cli/src/runner_forward.zig`）：按
`platform.paths.selfExeRealPath` 找到同目录的运行器，参数原样传，`METACODES_INVOKED_COMMAND` 带上 TUI 算好的
命令名（运行器的提示用它，如 `import` 的 `--resume`）。转发在 `initializeProcess` 和 `startup.start` 之前。POSIX 用
`execve` 换掉本进程；Windows 起子进程，只继承三个标准句柄，放进随本进程关闭而结束的 Job Object，本进程忽略
Ctrl+C、等它结束并带回退出码（`platform.process.execReplacing`）。运行器缺失时报出期望的路径和修复办法，
不回退到进程内；`install`、`update` 仍在 TUI 进程内，坏掉的安装还能靠它们修。

迁移时对各组转发方式的评估如下。

| 组 | 能否转发 |
|---|---|
| `teamwork run`、`status`、`resume` 和 teamwork MCP 服务 | 能，运行器已接受同样的参数；等 META-367 a2 合入后做 |
| 打印模式（`-p`、`-`、`--resume-response`） | 能，运行器就是为它写的（`doc/HEADLESS_RUNNER.md`） |
| `feedback reproduce` | 已做：运行器下载、解包并恢复（恢复逻辑在 core，ABI 为 `transcript->import_session`，来源 `metacodes`），用 `--restored-json <文件>` 报告会话；TUI 在同一进程组里等它结束后打开 |
| `/feedback`、`/bug` 和报错上报 | 两种终端都由运行器组装报告、按目标站点选择登录凭据、上传和导出 ZIP。Rust TUI 经 `transcript->export_session` 准备脱敏文件，调用 `feedback send` 和 `feedback export`。Zig 终端与同目录的同版运行器通过 `feedback --draft-stdio` 管道交互，保留预览里的脱敏行号。运行器在内存里保留预览过的附件，确认后才上传，失败时可用原报告和同一提交标识导出。取消或关闭预览会释放草稿。自动报错只传模型和服务商标签及诊断字段。没有新增反馈 ABI。 |
| 交互会话、`serve` 和其余各组 | 不能，它们是 TUI 自己的运行路径，要经 ABI Session |

## 8. 第 2、3 步的任务分解

规模按改动量估：S 是一个 PR、几百行以内；M 是两三个 PR 或一两千行；L 是五个以上 PR 或跨多个大文件的移动。估计基于上面的归类，没有试做。

### 8.1 第 2 步：运行器和启动代码移到内核侧

| 编号 | 任务 | 依赖 | 规模 | 现有 issue |
|---|---|---|---|---|
| 2.1 | 内核侧测试（`tests/component`、`tests/integration`、`tests/contract` 共 145 个文件，其中 135 个 `@import("cc")`）换到内核侧根模块；`layers.zon` 把内核侧测试和 CLI 测试分成两个包 | 无 | M | META-322 |
| 2.2 | 在 `cli` 之下新建启动和运行器包；拆 `app.zig`，把非终端部分和 §5.2 列出的 9 个 `app/` 启动文件、`headless.zig`、`stream_json_backend.zig` 移进去；新增运行器可执行文件和契约测试；bundle 带上运行器 | 分层 PR 先合 | L | META-323 |
| 2.3 | 内核自有子命令（`doctor`、`kg`、`kgd`、`ledger`、`sealed`、`teamwork run|status|resume` 和 teamwork MCP 服务）移到运行器，`metacodes` 里对应子命令改为转给运行器 | 2.2 的新包 | M | 待建 |
| 2.4 | `apps/cli/tests` 里直接测内核模块的用例归位：85 个文件 `@import("cc")`，用到 `main.zig` 的 134 个测试转出，其中 40 个只有这里在用（统计命令见下）。测内核行为的移到内核侧测试或改成测运行器，测 TUI 的留下 | 2.1 | M | 待建 |
| 2.5 | 删除 `main.zig` 里 239 处只给测试用的转出 | 2.1、2.4 | S | 待建 |
| 2.6 | `base` 成为可单独依赖的 Zig 包 | 无 | M | META-325 |
| 2.7 | 内核每个 commit 产出可锁定的开发版发布包，定下兼容和维护规则（含 §4.1 的分支命名） | 无 | M | META-324 |

```sh
python3 - <<'EOF'
import os, re
pub = re.findall(r'^pub const (\w+) = @import\("metacodes-internal"\)', open('apps/cli/src/main.zig').read(), re.M)
def used(roots):
    out = set()
    for root in roots:
        for d, _, fs in os.walk(root):
            for f in fs:
                if f.endswith('.zig'):
                    t = open(os.path.join(d, f)).read()
                    out |= {a for a in pub if re.search(r'\bcc\.' + a + r'\b', t)}
    return out
cli = used(['apps/cli/tests']); kern = used(['tests'])
print(len(pub), len(cli), len(cli - kern))   # 275 134 40
EOF
grep -rl '@import("cc")' apps/cli/tests | wc -l                                         # 85
```

可以并行的：2.1、2.2、2.6、2.7 互不依赖，现在都已开工。2.3 等 2.2 的新包合入；2.4 等 2.1；2.5 最后做。2.2 和 2.3 都改 `main.zig` 和 `app.zig`，同一时间只让一个 PR 动同一块，合并前 rebase。

### 8.2 第 3 步：给 ABI 补表，TUI 只用 ABI 和 `base`

任务 3.12 的依赖收紧已落实。`layers.zon` 中 `cli` 只允许依赖 `base` 和 `agentcore`。
生产模块通过 `agentcore-sdk` 调用内核，`launcher` 负责链接 ABI 实现，并且是唯一同时装配
`cc` 和 `metacodes-runner` 的产品入口。测试的 `cli_tests` 路径优先匹配
`apps/cli/tests/`，测试夹具单独接入运行器和内部模块。独立运行器不依赖终端。

下表保留原计划。产品功能通过共享运行层提供，任务 3.12 没有为宿主增加专属 ABI。

| 编号 | 任务 | 对应 | 依赖 | 规模 |
|---|---|---|---|---|
| 3.0 | 在 `layer:check` 里把 `apps/cli/src` 对 `metacodes-internal` 和 `metacodes-runner` 的引用数设成只减不增（开始时 1331，`metacodes-runner` 后来加入，当时 56）：和 PR 的 base 比，`cli-internal-growth` 标签放行紧急修复（`doc/CI_DESIGN.md` §2） | — | 无 | S |
| 3.1 | 运行时配置：扩展 Runtime 和 Session 配置，传入 §4.3 的设置（含宿主声明的信号策略，内核创建 I/O 时遵守）；解决 `platform/process.zig` 两份 fork 锁的问题 | §4.3、§6.6 | 2.6 | M |
| 3.2 | TUI、web、daemon 在 Zig 层换到 `AgentSession`，补齐 §7 的 46 个字段 | §6.4、§7 | 2.2 | L |
| 3.3 | ABI：登录与凭据 | §6.1 | 3.1 | M |
| 3.4 | ABI：provider 配置 | §6.2 | 3.1 | M |
| 3.5 | ABI：模型列表与选择 | §6.3 | 3.4 | M |
| 3.6 | ABI：会话运行的参数、事件和交互补齐 | §6.4 | 3.2 | L |
| 3.7 | ABI：会话记录 | §6.5 | 3.2 | M |
| 3.8 | ABI：后台任务、子 agent、团队和 teamwork | §6.7 | 3.2 | M |
| 3.9 | ABI：MCP、Skill 和自定义 agent 的管理 | §6.8 | 3.1 | M |
| 3.10 | ABI：KG | §6.9 | 3.2 | S |
| 3.11 | 第 4、5 类：呈现逻辑搬到 TUI（`teamwork.progress` 只迁 `Board` 显示缓存），三个通用函数下沉到 `base` | §5.4、§5.5 | 2.6 | S |
| 3.12 | 已完成。三个宿主仅依赖 ABI SDK 和 `base`，两项内部引用归零 | — | 3.3 到 3.11 | M |

可以并行的：3.0 立刻可做。3.1 之后，3.3、3.4、3.9 可以同时开工（都在 `packages/ai` 或 `packages/coding`，但各自是独立的表）；3.5 依赖 3.4 的 provider 标识。3.2 是第 3 步的主路径，3.6、3.7、3.8、3.10 都等它。3.11 只依赖 `base` 包，随时可做。

**ABI revision 的安排。** experimental 期间每加一张表就是一次 revision 硬切，MetaWork 也要跟着升。建议把 3.3、3.4、3.5 合成一个 revision（登录、provider、模型是 MetaWork 也要的一组），3.6 到 3.10 合成第二个，3.1 跟第一个一起。新表在合入前都按 [AgentCore binary ABI](AGENTCORE_BINARY_ABI.md) 的规则补契约测试、更新 `sdk/` 的绑定和 `release/doc_facts.json` 登记的事实。

**规模合计。** 第 2 步：L 一项、M 四项、S 一项，加上已在做的两项 M。第 3 步：L 两项、M 七项、S 三项。第 3 步的工作量主要在 3.2 和 3.6，即运行路径的切换，其余各表是在已有 Zig 实现外面加 ABI 外壳。

## 附录 A：488 个条目的归属

格式：`条目` 引用数。第 2 类按 §6 的组列在附录 B。

### A.1 第 1 类：运行器和启动代码移走后 TUI 不再需要（274 条，374 处）

- **agents**（5 条，5 处）：`agents.def` 1, `agents.filter` 1, `agents.isolation` 1, `agents.preload` 1, `agents.set.AgentSet` 1
- **api**（29 条，43 处）：`api.auth_header` 1, `api.auth_header.Header` 2, `api.aws_event_stream` 1, `api.bedrock_client` 2, `api.cache` 1, `api.capability_activation` 1, `api.catalog.Catalog` 6, `api.catalog_fetch.fetch` 2, `api.connection_gate` 1, `api.credential_cell` 1, `api.gemini_client` 2, `api.http_connection` 1, `api.http_status` 1, `api.image_capability` 1, `api.model_adapter` 1, `api.model_context.ModelContext` 2, `api.model_limits.ModelLimitsSource` 2, `api.model_tiers` 1, `api.model_tiers.ProviderTiers` 1, `api.model_tiers.TierTable` 1, `api.model_tiers.loadFromHome` 1, `api.openai_client` 2, `api.openrouter_catalog` 3, `api.openrouter_login.applyOriginOverride` 1, `api.provider_factory` 1, `api.provider_login.ImportDiagnostic` 1, `api.provider_login.importTokenResponse` 1, `api.provider_login.requireOAuthCapable` 1, `api.request` 1
- **core**（89 条，116 处）：`core.agent_job_registry.SessionScope` 1, `core.agent_session` 1, `core.answer_queue` 1, `core.cache_break` 1, `core.compact_summary` 1, `core.compaction_control` 1, `core.context_caps` 1, `core.context_pressure` 1, `core.cron_registry.CronRegistry` 1, `core.doctor` 1, `core.edit_hl_cache` 1, `core.execution_effect` 1, `core.execution_effect.Boundary` 1, `core.file_change` 2, `core.file_change.Journal` 5, `core.file_config.resolvePreview` 2, `core.file_reference` 1, `core.goal.Meter` 2, `core.goal.State` 1, `core.harnessmm` 1, `core.headless_backend` 1, `core.host_check` 2, `core.job_registry` 1, `core.job_registry.JobRegistry` 1, `core.learning_end_of_run` 2, `core.mcp_session` 1, `core.mcp_session.McpLate` 2, `core.mcp_session.McpLateProbe` 1, `core.mcp_session.McpSessionEntry` 1, `core.mcp_session.McpUnavailable` 4, `core.memory.memdir` 3, `core.memory.user_context` 2, `core.message.Message` 1, `core.message_repair` 1, `core.obligation_gate` 2, `core.obligation_gate.writeTelemetry` 1, `core.ontology_rule_projection` 1, `core.output_semantics` 2, `core.progress_updates` 1, `core.project_rule_bundle` 1, `core.project_rule_evolution` 1, `core.project_rule_gate` 1, `core.project_rule_spec` 1, `core.prompt_sections` 1, `core.read_state` 1, `core.read_state.ReadState` 1, `core.recorder` 1, `core.request_gate` 1, `core.requirement_ledger` 1, `core.response_candidate` 1, `core.result_budget` 1, `core.result_projection` 1, `core.rule_author` 1, `core.rule_build_bundle` 1, `core.rule_candidate` 1, `core.rule_evaluation` 1, `core.rule_impact_aggregate_receipt` 1, `core.rule_impact_evidence` 1, `core.rule_impact_operational_observation` 1, `core.rule_impact_receipt` 1, `core.rule_impact_stats` 1, `core.rule_lifecycle` 1, `core.rule_source_receipt` 1, `core.run_input` 1, `core.run_recovery` 1, `core.self_evolution` 2, `core.session_host` 1, `core.session_id.gen` 2, `core.shell` 1, `core.shutdown.request` 1, `core.skill_changes` 1, `core.system_prompt` 2, `core.task_store.TaskStatus` 1, `core.time_context` 3, `core.time_context.Announcer` 1, `core.tool_catalog` 1, `core.tool_catalog.IsolatedTool` 1, `core.tool_changes` 2, `core.tool_error` 1, `core.tool_exec` 1, `core.tool_result` 1, `core.tool_result.ToolResultBody` 3, `core.tool_result_artifact` 1, `core.tool_result_metrics` 1, `core.tool_result_metrics.Metrics` 1, `core.transcript.hashCwd` 2, `core.ui_request_store` 1, `core.verdict` 1, `core.workspace_policy` 1
- **formal**（8 条，8 处）：`formal.artifact_store` 1, `formal.artifact_verification` 1, `formal.memory_migration` 1, `formal.project_harness_runtime` 1, `formal.provenance` 1, `formal.runtime` 1, `formal.task_audit` 1, `formal.test_kernel` 1
- **jev**（10 条，11 处）：`jev.advisor` 1, `jev.advisor.Advisor` 1, `jev.client` 1, `jev.client.validOrigin` 1, `jev.excerpt` 1, `jev.question` 1, `jev.runtime` 2, `jev.runtime.CLI_USES_BUILTIN_DEFAULT` 1, `jev.runtime.Runtime` 1, `jev.runtime.load` 1
- **json**（2 条，3 处）：`json` 2, `json.extractImageResult` 1
- **kg**（15 条，19 处）：`kg.client` 2, `kg.client.DegradedKind` 1, `kg.client.FrontierRow` 1, `kg.kgd.install` 2, `kg.kgd.runtime` 2, `kg.kgd.server` 1, `kg.lesson` 1, `kg.lexical_query_plan` 1, `kg.memory_migration_adapter` 1, `kg.ontology_rule_snapshot_adapter` 1, `kg.plan_commit` 1, `kg.plan_view` 1, `kg.provider_audit` 2, `kg.task_projection` 1, `kg.transport` 1
- **lsp**（3 条，4 处）：`lsp.lsp` 1, `lsp.service.Service` 2, `lsp.transport.AbortCheck` 1
- **mcp**（16 条，20 处）：`mcp.client` 1, `mcp.client.ConnectOptions` 1, `mcp.client.McpClient` 2, `mcp.config.Origin` 1, `mcp.config.Pending` 1, `mcp.config.Problem` 1, `mcp.config.Server` 1, `mcp.launch` 2, `mcp.oauth.storePath` 2, `mcp.protocol` 1, `mcp.registry_bridge` 1, `mcp.registry_bridge.McpSession` 1, `mcp.transport` 2, `mcp.transport_http` 1, `mcp.transport_sse` 1, `mcp.url` 1
- **permission**（9 条，10 处）：`permission.bash_readonly` 1, `permission.decision` 1, `permission.hooks.Diagnostics` 1, `permission.hooks.HookSet` 1, `permission.loader` 1, `permission.rule_spec` 1, `permission.session_rules` 1, `permission.session_rules.SessionRules` 1, `permission.settings` 2
- **permission_root**（1 条，3 处）：`permission_root` 3
- **platform**（6 条，9 处）：`platform.fs.chdir` 1, `platform.fs.getCwd` 1, `platform.paths.codexHomeEnv` 3, `platform.sync.Mutex` 1, `platform.terminal.isatty` 2, `platform.test_support` 1
- **plugin**（1 条，2 处）：`plugin.root` 2
- **provider**（6 条，12 处）：`provider.controls.Value` 3, `provider.metask_catalog` 1, `provider.metask_ledger` 1, `provider.offer.ModelOffer` 1, `provider.runtime_binding` 2, `provider.startup` 4
- **sandbox**（5 条，7 处）：`sandbox.config` 2, `sandbox.config.SandboxSettings` 2, `sandbox.exec` 1, `sandbox.exec.hostSupported` 1, `sandbox.profile` 1
- **skills**（20 条，28 处）：`skills.active` 1, `skills.active.ActiveSkillState` 1, `skills.discovery` 1, `skills.render` 1, `skills.rsi` 1, `skills.rsi.Loaded` 2, `skills.runtime.model_tool` 1, `skills.runtime.root` 1, `skills.sealed.credentials` 2, `skills.sealed.disclosure` 1, `skills.sealed.gateway` 2, `skills.sealed.ledger` 2, `skills.sealed.pin` 2, `skills.sealed.protocol` 2, `skills.sealed.provider` 1, `skills.sealed.provider_pool` 1, `skills.sealed.transport` 2, `skills.skill` 1, `skills.skill.SkillSet` 1, `skills.tool` 2
- **swarm**（6 条，7 处）：`swarm.context` 1, `swarm.mailbox` 1, `swarm.team` 1, `swarm.teammate` 1, `swarm.teammate_process` 1, `swarm.teammate_process.max_handed_key_bytes` 2
- **teamwork**（3 条，3 处）：`teamwork.config` 1, `teamwork.mcp_server` 1, `teamwork.runtime.Run` 1
- **telemetry**（3 条，3 处）：`telemetry.store.DirCell` 1, `telemetry.telemetry.acquire` 1, `telemetry.telemetry.release` 1
- **tools**（26 条，30 处）：`tools.bash_output` 1, `tools.code_map` 1, `tools.common` 2, `tools.context.ProjectRuleGate` 1, `tools.context.ToolContext` 3, `tools.context.ToolObservationSink` 1, `tools.dynamic` 1, `tools.dynamic.DynRegistry` 1, `tools.dynamic.RESIDENT_MCP_SCHEMA_TOKEN_BUDGET` 1, `tools.edit` 1, `tools.find_symbol` 1, `tools.glob` 1, `tools.grep` 1, `tools.kg_tools` 1, `tools.project_rule_gate` 1, `tools.prompt_context` 1, `tools.read` 2, `tools.read_artifact` 1, `tools.result_spool` 1, `tools.symbol_provider` 1, `tools.task_batch` 1, `tools.task_output` 1, `tools.task_tools` 1, `tools.test_tmp.dir` 1, `tools.worktree.WorktreeEntry` 1, `tools.write` 1
- **util**（11 条，31 处）：`util.fs.getCwd` 9, `util.log.info` 6, `util.path` 1, `util.pricing` 1, `util.pricing.ModelPrice` 1, `util.state_root.legacyDefault` 1, `util.state_root.resolve` 2, `util.time.nowMs` 6, `util.time.nowWallNs` 2, `util.toolchain` 1, `util.toolchain.setLayout` 1

### A.2 第 3 类：属于 `base`（51 条，413 处）

- **api**（1 条，2 处）：`api.model_name` 2
- **highlight**（2 条，2 处）：`highlight.highlight` 1, `highlight.hl_adapter` 1
- **platform**（26 条，166 处）：`platform` 7, `platform.dir` 3, `platform.fs` 37, `platform.fs.isSymlink` 3, `platform.fs.mkdir` 1, `platform.net` 3, `platform.paths` 11, `platform.paths.homeDir` 6, `platform.paths.launcherEnv` 1, `platform.paths.launcher_env_name` 1, `platform.paths.null_device` 2, `platform.paths.selfExeRealPath` 4, `platform.process` 6, `platform.process.buildWindowsCmdline` 1, `platform.process_scan` 1, `platform.signal` 4, `platform.signal.threadedIo` 8, `platform.sync` 13, `platform.sync.sleepMs` 15, `platform.terminal` 12, `platform.terminal.console_reflows` 1, `platform.test_support.PrivateConsole` 6, `platform.test_support.symlinkOrSkip` 5, `platform.thread` 1, `platform.thread.spawn` 13, `platform.win32_input` 1
- **tools**（1 条，2 处）：`tools.test_tmp` 2
- **util**（19 条，235 处）：`util.abort` 8, `util.abort.AbortSignal` 4, `util.file_lock` 2, `util.fs` 9, `util.fs.mkdirParents` 6, `util.fs.testing` 15, `util.http` 1, `util.json` 10, `util.json_merge` 1, `util.log` 27, `util.log.debug` 22, `util.log.err` 2, `util.log.warn` 69, `util.state_root` 7, `util.state_root.prefixOf` 3, `util.time` 32, `util.time.nowUnix` 14, `util.time.sleepMs` 1, `util.utf8.prefixEnd` 2
- **version**（1 条，5 处）：`version.semver` 5
- **version_info**（1 条，1 处）：`version_info` 1

### A.3 第 4 类：呈现逻辑（4 条，10 处）

`api.catalog.effortLabel` 1, `api.metask_oauth.replacedNote` 1, `core.edit_hl_cache.EditHlCache` 4, `teamwork.progress` 4。处理见 §5.4。

### A.4 第 5 类：其他（6 条，10 处）

`provider.metask_ledger.read` 1, `provider.oauth.writeAtomicPrivate` 1, `skills.skill.findRepoRoot` 5, `tools.common.spawnCaptureStdoutAbortableTimed` 1, `tools_root.registry` 1, `version` 1。处理见 §5.5。

## 附录 B：第 2 类按组列出（153 条，522 处）

### B.6.1 登录与凭据（18 条，62 处）

`api.api_keys` 2, `api.api_keys.API_KEYS_URL_ENV` 1, `api.login_worker` 3, `api.metask_oauth` 3, `api.metask_sign_in` 2, `api.oauth_exchange` 3, `api.oauth_login` 3, `api.oauth_revoke` 3, `api.oauth_revoke.DEFAULT_WAIT_MS` 1, `api.openrouter_login` 5, `api.provider_login` 5, `client` 2, `core.auth` 11, `core.auth.StoredCredentials` 3, `core.auth.openBrowser` 1, `provider.api_key_store` 4, `provider.credential` 5, `provider.oauth` 5

### B.6.2 provider 配置（20 条，90 处）

`api.dialect` 3, `api.dialects.registry` 1, `api.model_adapter.ProviderKind` 1, `api.model_probe` 1, `api.provider` 3, `provider.alias` 4, `provider.config_doc` 6, `provider.config_store` 5, `provider.config_store.Store` 1, `provider.custom_provider` 2, `provider.host` 5, `provider.host.Host` 3, `provider.ids` 9, `provider.ids.Slug` 13, `provider.profile` 7, `provider.profile.ProviderProfile` 12, `provider.profiles.openrouter` 1, `provider.profiles.zai_coding_plan` 3, `provider.registry` 9, `provider.vendor.Vendor` 1

### B.6.3 模型列表与选择（22 条，50 处）

`api.capability` 2, `api.catalog` 3, `api.catalog.ReasoningOptions` 3, `api.catalog.reasoningOptions` 3, `api.catalog_fetch` 1, `api.catalog_fetch.fetchModelPages` 2, `api.codex_usage` 1, `api.model_availability` 3, `api.models_cache` 2, `api.request_overrides` 3, `provider.control_plane` 4, `provider.control_plane.OfferSummary` 1, `provider.control_plane.ValidationOutcome` 1, `provider.controls` 3, `provider.model_listing` 1, `provider.offer` 3, `provider.selection` 6, `provider.selection.Selector` 1, `tools.agent` 2, `tools.agent.resolveModelSelection` 1, `types.ReasoningEffort` 3, `types.ReasoningEffort.parse` 1

### B.6.4 会话运行、事件与交互（48 条，145 处）

`api.last_error` 2, `api.model_error` 3, `api.model_error.Detail` 4, `api.stream` 3, `client.Client.initWithBaseUrl` 1, `core.agent_loop` 8, `core.check_gate` 3, `core.delivery_cadence` 3, `core.diagnostics_backend` 2, `core.evaluation_backend` 3, `core.event_journal` 4, `core.event_journal.EventJournal` 4, `core.goal` 2, `core.host_queue` 1, `core.isolated_verifier` 3, `core.learning_turn` 3, `core.project_rule_activation` 5, `core.protocol.chat_sentinel` 1, `core.protocol.frontend_capabilities` 2, `core.protocol.permission_choice` 2, `core.protocol.ui_backend` 7, `core.protocol.ui_event` 8, `core.protocol.ui_request` 4, `core.protocol.wire` 5, `core.shutdown` 5, `core.stall_gate` 3, `core.stall_gate.modeFor` 1, `core.suspend_state` 4, `core.tee_backend` 4, `core.test_integrity` 3, `core.tool_observation_journal` 5, `core.usage` 2, `core.usage.UsageTotals` 4, `core.writer_backend` 4, `permission.bash_parser` 1, `permission.hooks` 3, `permission_root.createContext` 3, `skills.cli_adapter` 3, `skills.cli_adapter.Runtime` 1, `telemetry.store` 1, `telemetry.telemetry` 2, `telemetry.telemetry.forSession` 2, `tools.ask_user.MAX_QUESTIONS` 1, `tools.bash` 2, `tools.context` 3, `tools_root` 3, `tools_root.ToolContext` 1, `tools_root.ToolExecutionPolicy` 1

### B.6.5 会话记录（7 条，58 处）

`core.conversation` 3, `core.conversation.Conversation` 12, `core.host_injection_meter` 3, `core.message` 6, `core.session_id` 3, `core.session_id.SessionId` 26, `core.transcript` 5

### B.6.6 运行时配置（7 条，23 处）

`core.context_caps.configureStateRoot` 2, `permission.mode` 2, `permission.mode.canonical` 2, `permission.mode.parse` 1, `permission.mode.parseStrict` 1, `types` 13, `types.Config` 2

### B.6.7 后台任务、子 agent 与团队（17 条，48 处）

`core.agent_job_registry` 5, `core.agent_job_registry.AgentJobRegistry` 9, `core.subagent` 2, `core.task_store` 3, `core.task_store.TaskStore` 5, `swarm.context.SwarmContext` 5, `swarm.mailbox.deliverWithIdentity` 1, `swarm.mailbox.readUnread` 1, `swarm.team.inboxPath` 2, `swarm.tools` 2, `swarm.tools.pollLeadInbox` 2, `teamwork.command` 2, `teamwork.interview` 1, `teamwork.runtime` 2, `teamwork.runtime.CandidateSnapshot` 1, `teamwork.runtime.SeatSnapshot` 2, `teamwork.types` 3

### B.6.8 MCP、Skill 和自定义 agent 的管理（8 条，22 处）

`agents.def.Origin` 1, `agents.set` 2, `mcp.config` 7, `mcp.naming` 2, `mcp.oauth` 3, `skills.overrides` 3, `skills.runtime.catalog` 2, `skills.runtime.definition` 2

### B.6.9 知识图谱（6 条，24 处）

`kg.autosync` 1, `kg.client.KgClient` 11, `kg.inject` 5, `kg.plan_view.render` 1, `kg.scoped_recall` 4, `kg.scoped_recall.build` 2
