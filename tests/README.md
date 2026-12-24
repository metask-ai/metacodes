# tests/

分层测试体系。层级是约定(L1–L5),命令是真实存在的 build steps;两者的对应关系
如下表。所有命令在仓库根运行,`zig build --help` 列出完整 step 清单。

| 层 | 内容 | 主要命令 | 依赖 |
|---|---|---|---|
| L1 单元 | `packages/*/src/**/*.zig`、`src/*.zig` 内联 `test` 块 + `tests/unit/` spike | `zig build test:lib`、`zig build test:<包>` | std + testing.allocator |
| L2 组件 | `tests/component/*.zig`(mock HTTP / pty / 子进程);只测 cli 的在 `apps/cli/tests/component/` | `zig build test:spike`;cli 的用 `zig build test:cli` | 进程内 mock SSE server |
| L3 集成 | `tests/integration/*.zig`(真 fs、真子进程、真本地 TinyKG) | 同上,或 `zig build test:integration-monolithic` 单进程对照 | tmp 目录 + bundled TinyKG |
| L4 合约/门禁 | AgentCore ABI、TinyKG 边界、eval 框架、平台层 | `zig build agentcore:test` / `test:tinykg-binary` / `test:eval` / `test:platform` | 见下 |
| 契约快照 | `tests/contract/`:对外承诺的字节(见下方"契约快照") | `zig build test:contract` | 已安装的 CLI + 回放 mock provider,全部离线 |
| CLI PTY | `tests/cli_pty/`:在伪终端里跑 CLI 子命令、启动器、`-p`,以及登录后首次启动 `metacodes-tui` 选模型 | `scripts/ci_cli_pty.sh`(先构建本树的 AgentCore bundle、`--features kernel` 的 `metacodes-tui`,再 `zig build dev runner test:harness`,用 `METACODES_TEST_TUI_BIN` 跑全部用例);Windows 上 `python tests/cli_pty/run_cli_pty_tests.py --bin zig-out/bin/metacodes-debug.exe` | 本地 mock,全部离线;CI 的 `CLI PTY (Linux)` 和 `CLI PTY (Windows)`(ConPTY,需要 pywinpty;要 POSIX pty 的用例在 Windows 上跳过) |
| L5 E2E(可选) | `tests/e2e/` 真模型/真终端 | `tests/e2e/run_e2e.sh` | 真实 API key,不进默认 CI |

各命令的分片方式与参数见下方"常用命令"。

L2 必要条件:一条组件测试要跨 ≥3 个真实模块接线(声明=接线=测试),不 mock
被测边界本身;mock 只允许出现在进程外边界(HTTP、pty、子进程)。

## 常用命令

```bash
zig build test                   # 完整离线门:core + 聚合 L2/L3 + eval + TinyKG 合约 + 规则传感器 + 隔离根(platform/provider/picker/mcp)
zig build test:lib               # core 全图:每个包一个分片二进制加 lib.zig 的一个;coding 默认 4 个确定性、fail-closed 分片
zig build test:coding            # 只跑一个包的内联测试(base、lsp、ai、kernel、guard、jev、telemetry、coding、session、teamwork、facade、agentcore、runner、cli)
zig build test:lib -Dlib-test-shards=2   # 资源紧张机器可降低并发,不减覆盖
zig build test:lib-monolithic    # 单进程诊断/与分片基线对照
zig build test:lib-times         # 逐测试耗时、slow buckets 与 top-N
zig build test:lib-shard-harness # 分片归属与汇总器负例
zig build test:spike             # 聚合 component/integration 套件(8 分片)
zig build test:cli               # cli 包的测试:apps/cli/src 内联测试、picker 根、apps/cli/tests 组件套件(8 分片)、termios spike;属于 test:units
zig build test:integration-times # 聚合 L2/L3 逐测试耗时
zig build test:integration-monolithic # 聚合 L2/L3 单进程对照
zig build test:eval              # harness 评估框架(Python 合同测试 + 原生零付费 smoke)
zig build test:platform          # 可移植平台抽象层(fork 子进程的测试另需 METACODES_PROC_TEST=1)
zig build test:mem               # 记忆系统 L2(隔离)
zig build test:lsp               # lsp 包的内联测试;属于 test:units
zig build agentcore:test         # AgentCore 二进制 ABI v1 测试
zig build dev                    # 仅 Debug app;保存即编的最快编辑环
zig build dev:full               # Debug app + TinyKG;首次安装或 TinyKG 变更后运行

# 单测试调试:图内文件经主套件 + -Dtfilter 过滤(直接 zig test 单文件会因
# 模块内相对 import 失败);自包含的平台层文件可以单测
zig build test:lib -Dtfilter="max_turns"
METACODES_PROC_TEST=1 zig test packages/base/src/platform/process.zig -lc --test-filter "capture cwd"

# 性能基线
hyperfine --warmup 3 './zig-out/bin/metacodes --help'
```

TinyKG 相关门禁:`test:tinykg-binary`(bundled/显式二进制边界)、
`test:kg-daemon-transport`(认证共享 Store daemon L2)、`test:kg-governance`、
`test:kg-ontology-feedback`、`test:kg-experience-feedback`。发布相关门禁:
`agentcore:gate`、`windows:gate`、`http-status:gate`。规则控制面:
`test:rule-control`(传感器负例,并在已检入的树上观测 `control-plane/rules.json`
的每条规则;`zig build test` 包含它,Lean 判定与反馈回放仍只在
`zig build --build-file control-plane/build.zig rule-check`)。完整清单与语义见
`zig build --help` 与 [doc/README.md](../doc/README.md)。

`scripts/eval/tests` 中依赖已编译 Lean SDK 的用例在
`control-plane/lean/.lake/build` 缺失时显式 skip;本地先
`cd control-plane/lean && lake build` 可打开这部分覆盖(CI 由
leanprover/lean-action 构建)。

## 目录

```
tests/
├── README.md                本文件
├── _harness/                共享测试 harness(不被直接跑)
│   ├── mock_sse_server.zig  进程内 TCP SSE server
│   ├── tls_front.zig/.py    MockServer/LossyProxy 前面的 TLS 终止前端
│   ├── fixture_loader.zig
│   └── diff.zig             彩色 diff 输出
├── unit/                    独立 spike 单元(stream reader)
├── component/               组件测试(mock HTTP / pty);用到的最高一层是 cli 的在 apps/cli/tests/
├── integration/             集成测试(子进程、真 fs)
├── integration_suite.zig    聚合 L2/L3 的 inventory source of truth
├── contract/                对外契约快照(test:contract):ABI、Zig API、请求字节、事件流、落盘格式、CLI
├── agentcore_artifact_consumer/  source-free AgentCore 消费端 fixture
├── e2e/                     真模型 e2e(不进默认 CI)
├── cli_pty/                 伪终端里的 CLI 用例
├── fixtures/ helpers/       数据与辅助
```

`tests/cli_pty` 和 `apps/cli/tests` 归 TUI 所有,只改内核的 PR 以后不跑它们
([doc/REPO_SPLIT_DESIGN.md](../doc/REPO_SPLIT_DESIGN.md) 第 4 步)。交互界面的行为由 Rust TUI 自己的测试
(`apps/cli/tui-rs/tests/`)覆盖;用例里顺带验证的内核行为(凭据和配置落盘、发给 provider 的请求、
MCP/TinyKG 启动、teamwork 路由、信号收尾、账本),在 `tests/component`、`tests/integration` 或
`tests/contract` 里要有一条不经终端、行为改坏就失败的测试。

新增 component/integration 测试文件必须登记进 `tests/integration_suite.zig`;
`apps/cli/tests/component/` 下的登记进 `apps/cli/tests/suite.zig`
(build graph 会在构建期强制检查,漏登记直接失败)。

### TLS 模式

生产请求 100% 走 HTTPS,而 `MockServer`/`LossyProxy` 只说明文 HTTP。Zig 0.16 的 TLS
writer 每次只吃一个记录(约 16KB),明文本机 socket 一次吃下整个 body,所以只在 TLS 上出现的
传输语义(记录切分、close_notify、记录中间断开)在明文测试里看不到:2026-12-01 token 刷新后
重发的 body 被改写,就只在 TLS 上复现。

传输敏感的用例用 `harness.Endpoint` 同时跑明文和 TLS 两个变体:

```zig
var srv = try harness.MockServer.startCassette(&.{sse}, 0);
defer srv.stop();
const endpoint = try harness.Endpoint.open(transport, srv.port); // .plain 或 .tls
defer endpoint.close();
const url = try endpoint.urlOwned(a); // http(s)://127.0.0.1:<port>/v1/messages
var client = cc.client_mod.Client.initWithBaseUrl(a, io, key, model, url);
try endpoint.trust(&client.http_client); // 把前端的自签证书钉进这个 std.http.Client
```

`.tls` 起一个 `tests/_harness/tls_front.py`:python3 + openssl 生成临时 RSA 自签证书,把每个
TLS 连接转到后端端口,请求照样由 `MockServer` 记录。后端关连接时按 `TlsOptions.ending` 收尾
(`close_notify`,或断在记录中间的 `cut_record`;std 的 TLS 客户端开着
`allow_truncation_attacks`,在记录边界断开和 close_notify 对它没有区别);后端 RST 时
前端对客户端也发 RST。`TlsFront.pinnedToken` 给出 `mcpeer-<hex>.<cert>`,走
`http_connection.managerClient` 的证书钉扎路径。

只有环境确实缺 python3 或 openssl 时才 skip;前端启动后出任何错都是失败。CI 的 Linux 和
macOS 套件设 `METACODES_TEST_REQUIRE_TLS=1`,缺工具也算失败。沙箱测试(`tests/component/sandbox_bench.zig`)
同理:Linux 上没有可用的 bubblewrap 时跳过,设了 `METACODES_TEST_REQUIRE_SANDBOX=1`(CI 装好
bubblewrap 后就设)则算失败;macOS 上没有 `sandbox-exec` 一律算失败。Windows 一律 skip
(`tls_front.zig` 的 `WINDOWS_SKIP_REASON`):被测的 TLS 客户端是各平台同一份
`std.crypto.tls`,由 Linux 和 macOS 覆盖。

组件测试按「用到的最高一层」放:用到 cli 的(`cc` 里来自 `apps/cli/src` 的声明、`cli_arguments.zig`
里绑定 CLI 帮助输出的运行器参数解析器,或经 `METACODES_TEST_CLI_BIN` 只测 CLI 自身的 help、preset)放
`apps/cli/tests/component/`,其余留在 `tests/component/`。`tests/component/`、`tests/integration/`、
`tests/contract/` 和 `tests/helpers/` 用 `@import("test_core")`,根是 `tests/helpers/test_core.zig`,只经
`metacodes-internal` 导出内核侧的名字,编译不依赖 `apps/cli/`。测运行器(`packages/runner`,headless 运行、stream-json 输出、App 启动)的用例同样放 `tests/component/`,经 `@import("test_runner")`(根是 `tests/helpers/test_runner.zig`)取运行器的名字,它和 `test_core` 共用同一份 `metacodes-internal`。要看整个进程的行为(信号、启动时的拒绝、落盘的账本)时,用例经环境变量
`METACODES_TEST_RUNNER_BIN` 起 headless 运行器 `metacodes-runner`,不起 CLI;聚合套件的每个进程都有这个变量(`runner_process_test.zig`)。`apps/cli/tests/` 经
`@import("cc")`(根是 `apps/cli/src/main.zig`)只取 CLI 自己的声明,内核侧的名字同样经
`@import("test_core")` 取;这里的 `test_core` 和测试夹具直接导入的 `metacodes-runner` 共用同一份 `metacodes-internal`。
`test:launcher` 编译 `apps/metacodes/main.zig` 并运行 `test:cli`。CLI 内联测试仍从 `cc` 发现。
下面的命令列出仍经 `cc` 取内核名字的地方,应当没有输出:

```sh
python3 - <<'PY'
import os, re
main = open('apps/cli/src/main.zig').read()
hidden = set(re.findall(r'^const (\w+) = @import\("metacodes-internal"\)', main, re.M))
kernel = set(re.findall(r'^pub const (\w+) = @import\("metacodes-internal"\)', main, re.M))
kernel |= {n for n, v in re.findall(r'^pub const (\w+) = (\w+);', main, re.M) if v in hidden}
for d, _, fs in os.walk('apps/cli/tests'):
    for f in fs:
        p = os.path.join(d, f)
        for n in sorted(set(re.findall(r'(?:\bcc|@import\("cc"\))\.(\w+)', open(p).read())) & kernel):
            print(p, n)
PY
```

只给 CLI 用的 harness 放
`apps/cli/tests/_harness/`。`layers.zon` 里 `tests/` 属于 `tests` 包,`allowed_dependencies` 不含 `cli`,
由 `zig build layer:check` 强制;`apps/cli/tests/` 属于 `cli_tests` 包(可以用 `cli`、harness 和 `tests`),
只改它的 PR 由 `scripts/ci_scope.py` 算作 cli 包的改动,跑 `test:cli`。

`session_peer`(`apps/cli/tests/_harness/session_peer.zig`)是给跨进程会话测试用的小程序:从标准输入收命令,
能用当前的锁或 0.18.2 的锁占住一个会话目录,也能经 AgentCore ABI 打开会话、跑一轮、报告自己在运行还是空闲。
测试用 `apps/cli/tests/helpers/session_peer.zig` 启动它,让它退出或杀掉它;三个平台跑同一套场景
(`session_peer_process_test.zig`)。`session_lock_0_18_2.zig` 是 0.18.2 的锁代码原文,只删了测试没用到的部分,不要跟着产品代码改。
只要这个小程序、不跑测试时用 `zig build session-peer --prefix <目录>`,产物是 `<目录>/bin/session_peer`(Windows 上带 `.exe`)。
要用真实的已发布版本再跑一遍同样的场景,把可执行文件的路径写进 `METACODES_TEST_RELEASED_CLI_BINS`
(多个用系统的路径分隔符隔开)再跑 `zig build test:cli -Dtfilter="session peers"`;不设时只测刚构建的 CLI。

`apps/cli/tests/component/vterm.zig` 是 `apps/cli/tui-rs/tests/support/screen.py` 的 Zig 移植(行列网格、
光标、SGR、ED/EL、autowrap pending-wrap、DEC 2026 帧、alt-screen、宽字符、底部滚入 scrollback,外加有界的
scrollback 内容缓冲),`vterm_test.zig` 用 `tests/fixtures/vterm/screen_parity.jsonl` 钉住两者一致。

## 契约快照(tests/contract)

下游服务依赖的行为固定成快照,迁移 PR 只改依赖方向,不改这些字节。入口只有一个:
`zig build test:contract`,CI 在 Gates (Linux) 的 `checks` 腿上跑。快照有差异时,测试打印
文件名、第一处不同的行列和 diff,并失败。

| 契约面 | 快照 | 怎么得到 |
|---|---|---|
| AgentCore C ABI | `abi/agentcore_h.txt`、`abi/exports.txt` | translate-c 后的 `agentcore.h`:每个 struct 的大小、对齐、字段偏移和大小,函数和函数指针签名,常量(含 `METASK_AGENTCORE_ABI_REVISION`),头文件 sha256;共享库实际导出的符号 |
| AgentCore C 消费者 | `abi/c_consumer.txt` | 只用安装进 bundle 的 `include/metask/agentcore.h` 编译 `tests/agentcore_artifact_consumer/consumer.c`(`-DMETASK_AGENTCORE_CONSUMER_DYNAMIC=1`,不链任何源码),运行时 dlopen 同一个共享库;记退出码、stdout、stderr |
| AgentCore 运行与 checkpoint | `scenarios/abi_session/expected/*` | 用 `std.DynLib` 加载发布的共享库,经 `sdk/zig` 跑一次带工具的 Run,记 CoreEvent 和请求;再把检入的 `scenarios/abi_session/checkpoint.bin` 恢复成新 Session 并跑一次,记恢复报告、CoreEvent 和请求 |
| Zig 源码 API | `zig_api/metacodes-core.txt` | 第一行 `zig: <版本>` 记生成快照的 Zig;从 `src/lib.zig` 沿 `@import` 走源码,列出每个 pub 名字、签名、字段;别名记录目标函数的原型或目标常量的值;超过 600 字节的值记长度和摘要 |
| 发给模型的请求 | `scenarios/<场景>/expected/request-NNN.txt` | 已安装的 CLI 跑场景,回放 mock provider 收到的请求头和完整请求体 |
| 提示前缀复用(KV cache) | 无单独快照,和请求快照同一次运行 | 同一会话里后一个请求必须把前一个请求的整段提示原样当前缀:`messages` 以外的字段(`model`、`tools`、`system`、`max_tokens`……)逐字节相同,前一个请求的 `messages` 是后一个的前缀。默认逐个比较相邻请求,覆盖每个 `-p` 场景、`serve`(UDS 与 HTTP)、KG 和 AgentCore 运行;不是同一段对话的请求在场景的 `continuations` 里写明:`subagent` 只比较主 agent 的 1→3,`compaction` 的 1→3 只要求 `tools_and_system` 相同。`serve` 另跑一次同一 session 的两条消息,检查第二条用户消息的请求延续第一次 Run。同一目录下先后开两个新 session 跑同一条 `-p`,两次的第一个请求按原始字节(不做归一化)必须完全相同,所以 session id、时间戳、端口、临时路径漏进提示都会失败。规则的自测在 `test:units`(`tests/contract/prefix.zig`) |
| 事件流 | `scenarios/<场景>/expected/stream.jsonl`、`process.txt` | 同一次运行的 `--json --stream-json` 输出、退出码、stderr;所有场景(含 KG)的 `tool_result` 都先核对 `content_bytes` 和原始内容的长度,再归一化 |
| `serve` | `scenarios/daemon_session/expected/{serve,serve_http}/*` | 启动 `serve --uds` 和单 session 的 `serve <port>`,经 UDS attach 逐行、经 `GET /events` 按 SSE 帧读一次 Run 的 journal(读到 `run_done` 那一帧的终止空行;缺终止空行、一帧多行都失败),`serve_http/events.sse` 记响应头和每一帧;以及这次 Run 的请求 |
| KG 注入 | `scenarios/kg_injection/expected/*` | 用 staged TinyKG,第一次运行经 KgRemember 记一条记忆,第二次运行的请求里带上注入的 Knowledge Graph 段;测试结束停掉自己的 tinykgd |
| 落盘格式(写) | `scenarios/<场景>/expected/session-N/*`、`state-files.txt` | 运行后的 transcript.jsonl、meta.json 和 state 目录文件清单 |
| 落盘格式(读) | `state_fixture/read-back.txt` | 检入的旧 session(`state_fixture/projects/PROJECT/`)用当前代码读回,再序列化 |
| CLI 外观 | `cli/*.txt` | `--help`、子命令 help、主要错误路径的退出码和输出 |

`test:contract` 还会在编译期把 C 头文件与权威定义 `sdk/zig/types.zig` 双向核对:
整数常量必须同值,V1 结构体必须有相同的大小、对齐、字段偏移、字段大小和字段对齐。
`zig build test:agentcore-projection` 可单独运行这项检查,不生成或更新快照。
`tests/contract/agentcore_projection.zig` 的别名清单记录 C 的 `ABI_V1` 与 Zig 的
`ABI_VERSION_V1`、C 的 `namespace_` 与 Zig 的 `namespace` 之间的命名差异及原因;
`derived_constants` 另将 C 的 `ASK_CHAT_SENTINEL_BYTES` 与 Zig 的
`ASK_CHAT_SENTINEL.len` 比较:字符串以 NUL 开头,C 调用方不能用 `strlen` 获取长度。
这些别名和派生常量仍须通过数值或布局核对,没有跳过项。缺失或新增的单侧声明也会失败并报出名字。

`-p` 场景:`single_turn`、`tool_multi_turn`(Read 后 Write)、`parallel_tools`(一轮两个 Read)、
`permission_denied`(无人确认时 Write 被拒、规则禁止 Bash)、`subagent`(Task 派 Explore)、`mcp_tool`
(stdio mock MCP 的 echo)、`skill_activation`(项目 skill)、`compaction`(强制自动压缩)。
错误和取消场景:`provider_4xx`(400,不重试)、`provider_5xx_retry`(500、503 后 200,重试成功)、
`provider_529`(529 按过载重试,`CLAUDE_CODE_MAX_RETRIES=2` 下两次都是 529,用完重试次数后失败)、`provider_529_retry`(529 后 200,重试成功)、`provider_overloaded_event`(200 的流里先来 `overloaded_error` 错误帧,同一轮重发后完成)、`sse_cut`(第一次响应
只发一半 SSE 就断开,重试后完成)、`user_interrupt`(provider 每秒发一个 SSE 事件,stdout 出现第一个
`output_segment_begin` 事件后给 CLI 发 SIGINT)、`tool_abort`(Bash 跑 `touch started && sleep 30`,`started`
出现后发 SIGINT)、`interrupt_awaiting_head`(provider 收到请求后一个字节都不回,请求到达后发
SIGINT)、`interrupt_stalled_stream`(provider 发完第一段文字后不再发字节,也不关连接,stdout 出现
`text` 事件后发 SIGINT)。provider 的状态行、断流、沉默和事件间隔写在 `contract_test.zig` 的
`scenarios` 里。发 SIGINT 的场景要求 CLI 在 1 秒内退出:超时就杀掉并回收 CLI,测试失败;快照里不记耗时。
每个场景目录里放输入:`sse-NNN.txt` 是 provider 依次回的响应正文(状态行不是 200 时是 JSON 错误体),`work/` 复制到工作目录,
`state/` 复制到 state 目录(其中 `<MOCK_MCP>` 换成 mock MCP 的路径)。CLI 在 `/tmp` 下的
工作目录里用 `env -i` 跑,`TZ=UTC`;测试进程本身也设 `TZ=UTC`、`SHELL=/bin/sh`。

不稳定的值按 `tests/contract/normalize.zig` 的规则换成占位符,规则的自测在 `test:units`:
临时根目录 → `<ROOT>`,CLI、mock MCP、TinyKG 路径 → `<CLI>`、`<MOCK_MCP>`、`<TINYKG>`、
`<TINYKGD>`,mock provider 的地址 → `<PROVIDER>`,版本号 → `<VERSION>`;今天的日期 → `<DATE>`,
日期加时间 → `<TIMESTAMP>`;本机的 `Platform: <值>`、`OS Version: <uname>` 只换这个值本身,
后面的字节保留;键名以 `_ms`、`_ns`、`_at`、`_unix`、`Nano` 结尾的数字和 `content_bytes`
→ `<N>`;`trace_id` 的字符串值 → `<ID>`;UUID → `<UUID>`;16 位以上含数字的十六进制串 →
`<HEXn>`(`offer-` 后面的 offer id 是固定的,保留);日志前缀 `[... req=<十六进制请求号>]` 里的请求号 → `<ID>`,正文里的 `req=` 不动。
请求体在每个 `{`、`[`、`,` 之后和字符串里每个 `\n` 转义之后断行,去掉所有换行就是原始字节。

改动确实要改变契约时,显式更新快照,并把快照的 diff 和代码放进同一个 PR:

```bash
zig build test:contract -Dupdate-contract
```

`-Dupdate-contract` 不会重写 `checkpoint.bin` 和 `state_fixture/` 这类旧数据 fixture:它们
代表旧版本写下的数据,新代码要能读。`src/lib.zig` 的 API 快照只读源码,也在 `gate:static`
和 `test:units` 里跑。

工具链兼容和 Zig API 兼容分开定义。Zig API 快照绑定生成它的 Zig 版本:当前工具链和快照第一行
记的版本、或和 `build.zig.zon` 的 `minimum_zig_version` 不一致时,`test:contract`、`gate:static`、
`test:units` 都失败,并提示升级工具链要单独提 PR。升级工具链的 PR 只改 `build.zig.zon`、CI 的
Zig 版本、适配新标准库的代码,再用 `-Dupdate-contract` 重新生成快照;它不能和拆包、删除或改名
公开导出放在同一个 PR 里,这样快照的 diff 只能来自一个原因。

## 实际执行的测试 ID(scripts/test_ids.py)

快照证明对外字节没变,这一项证明迁移前后**实际跑过的测试一个没少**:只比数量看不出一个测试
被换成了另一个,或者悄悄不再执行。

设置了 `METACODES_TEST_IDS_DIR` 时,测试运行器把每个跑过的测试记一行(`pass`、`skip`、`fail`
分开记),每个进程一个文件:

| 来源 | 记录方 | ID 和位置 |
|---|---|---|
| core 套件、聚合 L2/L3 套件 | `scripts/sharded_test_runner.zig` | `zig:<test 名>`,去掉命名空间前缀(`core.agent_loop.test.stops` → `zig:stops`);`decltest` 记为 `zig:decltest <名字>`,无名 `test {}` 记为 `zig:<unnamed>`。位置是完整的命名空间(`core.agent_loop`) |
| 其余所有 Zig 测试二进制(`cc-test`、各包的 `<包>-test`、`provider-test`、`mcp-test`、`lsp-test`……),以及 CI 里直接 `zig test packages/base/src/platform/platform.zig` 的原生进程测试 | `scripts/recording_test_runner.zig`:和 Zig 默认运行器一样走 build runner 的协议,`--test-timeout`、泄漏和错误日志的判定都不变;也接受 `--test-ids-dir=<目录>`。设置 `METACODES_TEST_RUNNER_TRACE=<目录>`(或传 `--trace-dir=<目录>`)时,每个进程在该目录写一个 `<二进制名>.log`(同名再出现时是 `<二进制名>.2.log`),逐行记下协议的每一步:启动、应答 metadata、等待命令、每个测试的开始和结果、退出。构建器报 `test runner failed to respond` 时不带测试名,看这个文件的最后一行:是 `exiting` 说明测试进程已跑完,是别的进程占着它的输出管道(`doc/CI_DESIGN.md` §4)。`build.zig` 里的测试二进制都经 `addRecordedTest` 创建 | 同上 |
| `scripts/tests` | `scripts/tests/__init__.py` 给 `python3 -m unittest` 换上记录用的 result | `py:<类>.<方法>`,位置是模块路径 |
| `scripts/eval/tests` | `scripts/eval/tests/run_shard.py` | 同上 |
| 旧 TTY 用例 | 已随旧界面退役,不再收集;旧基线里的 `tty:<函数名>` 只报告,不强制 | `tty:<函数名>`,位置是文件名 |

两个运行器共用 `scripts/test_id_record.zig` 写记录。`build.zig` 的 `addTestRunArtifact` 把测试根文件所在的
目录(相对仓库根)经 `METACODES_TEST_ROOT` 传给运行器,记录的第一行写上它,命名空间据此补成
相对仓库根的完整路径(`packages/base/src/platform` 根里的 `process.test.x` 是 `packages.base.src.platform.process`,
和根目录在别处的二进制记下的同一个文件对得上);没有这一行的 Zig 记录,`collect` 拒收。`test:units` 用 `scripts/test_id_fixture.zig` 端到端地
核对记录(一个通过、一个跳过、一个无名测试)。`time_test_runner.zig` 是诊断入口,不记录。

比较时一个测试的**键**:ID 在 base 和 head 里都只出现在一处(一个完整命名空间)时,键就是 ID,
搬目录、改文件名都不会改变它;同一个 ID 出现在多处时(同名测试、无名 `test {}`),键是
`<ID> @<完整命名空间>`,所以换掉同名测试里的一个,哪怕文件名相同、只是目录不同,也能看出来。
这类测试搬了目录,用一条命名空间搬迁说明整个目录(见下)。
同一个键的测试按次数计;同一个测试在几个二进制里都跑(比如 `cc-test` 和 core 套件),次数照实累加,
base 和 head 在同样的 CI 布局下比较。

本地看一次完整离线测试的 ID 集合(各来源的条数打印到 stderr,和各套件的汇总行对得上):

```bash
python3 scripts/test_ids.py run --output test-ids.tsv                 # 跑 zig build test
python3 scripts/test_ids.py run --output lib.tsv -- zig build test:lib  # 只跑某一部分
python3 scripts/test_ids.py compare --base before.tsv --head after.tsv [--since <base 提交>] [--enforce]
```

输出每行 `<ID>\t<位置>\t<pass|skip|listed>\t<次数>`,排好序。

CI:Gates (Linux) 的 `units`、`product`、`checks` 三条腿在跑测试时顺手记录并上传,不多跑测试;
`Test IDs (Linux)` 汇总成 `test-ids` artifact(保留 90 天),再和 base 比较,结果写进 job summary。
必需检查 `Gates (Linux)` 等这个 job,它失败,`Gates (Linux)` 也失败。

比较的规则:

- base 跑过的测试,head 里次数变少,或者从 `pass` 变成 `skip`,都算**消失**;新增的测试允许。
- 消失的键要在**本 PR 新增或改动的**说明里列出:`tests/test_ids/renamed.tsv`(`<旧键>\t<新键>`,
  新键在 head 里多出来的次数抵掉旧键少掉的;或者 `@<旧命名空间前缀>\t@<新命名空间前缀>`,说明整个
  目录搬了家,比如 `@src.platform\t@src.base.platform`;搬迁后的次数和留在原处的次数相加)或 `tests/test_ids/removed.tsv`(`<键>\t<删除原因>`)。
  base 里已有的条目不算数,旧理由不能替新的删除放行。两个文件的格式由 `scripts/test_ids.py check`
  检查,它在 `gate:static` 里;自测 `scripts.tests.test_test_ids` 和 `test-id-record` 在 `test:units`。
- PR 带 `migration` 标签时强制执行:未说明的消失让 `Test IDs (Linux)`、进而让 `Gates (Linux)` 失败,
  并列出键。其他 PR 只出报告。
- base 的 ID 集合取合并出 base 提交的那个 PR 的 CI 产物,或者 main 上该提交的 nightly、手动触发
  的 CI 产物,都要求树和 base 相同。找不到时,普通 PR 退而用 main 最近一次的产物出报告;
  migration PR 在三个独立的 Linux 作业里运行第一父提交的测试，并按该版本的
  `tests/test_ids/linux-sources.tsv` 核对来源和分片后比较。缺分片、基准运行失败或测试范围不全时门禁失败。
- CI 在 PR 的标签变化时(`labeled`、`unlabeled`)也会重跑,比较时读的是当时的标签,所以先跑完 CI
  再加 `migration` 标签,也会得到强制模式的 `Gates (Linux)`。

## 已知执行覆盖缺口(登记非沉默)

以下工具无法在纯 L2 自动化里做执行冒烟,只有 schema 覆盖
(`tool_schema_coverage_test`),执行路径依赖 L5/人工验证:

- WebFetch(需真实网络)
- Cron(需时钟推进)
- PushNotification(发真实系统通知)
- AskUserQuestion(需 TTY 交互)
- Monitor(长驻进程)
- Worktree(改 cwd + 真实 git 状态)
- MCP 工具族(需外部 server;mock server 只覆盖协议层)

变更这些工具的执行语义时,用 `tests/e2e/` 真实路径验证,
不要以 schema 测试通过冒充执行覆盖。来源:`tests/component/tool_smoke_test.zig`
头注释;新增缺口时同步更新两处。

## 性能实验纪律

构建/测试性能实验必须同时记录 `compile wall`、测试执行 critical path、
完整 wall/CPU/max RSS、测试 pass/skip/fail/leak 数、shard 数、目标平台、
Zig 版本和 cache 状态。冷缓存与暖缓存是两个实验条件,不能混作同一组比较;
分片测试虽把 stdout 捕获成报告,但 build graph 强制每次重新执行,缓存命中只能
省编译,不能拿旧测试结果冒充本轮反馈;
默认 `zig build dev` 是不重编 TinyKG/ReleaseSmall 的编辑热路径,首次安装或
TinyKG 变化时用 `zig build dev:full`;`zig build test` 是完整门,三者不互相替代。
`python3 scripts/rule_control.py check` 的
`build.test-throughput-integrity.l2` 规则会用 Lean 固定五项覆盖/失败语义,
并以真实分片、单体和负例反馈重观测,耗时下降但规则缺失时仍 fail closed。
