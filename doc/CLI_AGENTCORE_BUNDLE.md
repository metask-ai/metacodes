# CLI 使用锁定的 AgentCore 发布包

状态：独立准备，尚未切换 `zig build` 或生产 CI。宿主对内核源码的依赖归零后，才接入下述构建和发行路径。当前开发仍使用原来的构建命令。

内核、CLI 和 bench 留在同一 monorepo。发布包是边界：同一个 PR 同时改内核和 CLI，CLI 也只使用 lock 指定的内核。让 CLI 使用新行为的顺序是内核合入、开发版包发布、CLI 升级 lock 并通过自己的测试。本地联调使用显式覆盖。

## 已有发布包与需要补齐的内容

`agentcore-dev.yml` 为 main 和 `release/X.Y` 的开发提交发布 Linux x86_64、macOS ARM64、Windows x86_64 GNU 包。文件名含 `sdk/VERSION`、commit 的前 12 位和 target；包内 `source.commit` 是完整 commit。GitHub artifact 保留 90 天，长期使用改锁正式版本。

已有清单包含静态库、共享库、C 头、Zig/Rust SDK、ripgrep、文件系统 helper 和许可证。当前 AgentCore 清单**不包含 `metacodes-runner`**；不能用另一个提交的 runner 或工作树产物填补它。最终切换前需要把同次构建的 runner 纳入 AgentCore 的 manifest 和归档，再发布新的可锁定包。

[`scripts/cli_agentcore.py`](../scripts/cli_agentcore.py) 复用 `agentcore_release.py` 的下载、归档 SHA-256、commit/版本/target/ABI 检查、安全解包和包内文件哈希校验。`prepare` 另检查 CLI 需要的静态库、完整 Zig SDK 和三个运行文件；缺 runner 的旧包会明确失败。

## 锁文件与准备脚本

计划的提交路径为 `apps/cli/agentcore.lock.json`，schema 为 `metacodes.cli-agentcore-lock/v1`。`bundles` 数组的每项直接使用已有的 `metacodes.agentcore-lock/v1` 格式，包含 repository、commit 或正式 version、target、abi_revision、sha256。所有平台必须使用同一来源和 ABI revision，各自保留归档哈希；重复 target、混用提交和未列入的 target 都拒绝。

本阶段不提交指向缺 runner 旧包的生产 lock，也不填虚构哈希。准备可用包后生成：

```sh
python3 scripts/cli_agentcore.py lock --commit <full-40-hex-commit> --out apps/cli/agentcore.lock.json
python3 scripts/cli_agentcore.py lock --version <X.Y.Z> --out apps/cli/agentcore.lock.json
```

默认锁三个开发包平台；其他正式发行平台用重复的 `--target` 明确列出。也可先用已有 `agentcore_release.py lock` 取得每个平台的条目，再离线合并：

```sh
python3 scripts/cli_agentcore.py lock --entry linux.lock.json --entry macos.lock.json --entry windows.lock.json --out apps/cli/agentcore.lock.json
```

所有条目验证成功后才原子替换 lock；任何平台缺包或校验失败都保留原文件。`gh auth login` 或 `GH_TOKEN` 提供 artifact 下载认证，脚本不保存凭据。

准备某个平台的构建输入，`--abi-revision` 必须是 CLI 当前支持的 revision：

```sh
python3 scripts/cli_agentcore.py prepare --lock apps/cli/agentcore.lock.json --target aarch64-macos --abi-revision <host-revision> --out .zig-cache/cli-agentcore
```

输出 JSON 明确列出 bundle、source、静态库、SDK、runner 和运行文件路径。脚本只准备输入，不编译或安装 CLI。当前脚本拒绝 ABI 不一致的 fixture；真实链接后的启动拒绝仍待验证。

本地联调用同一命令加 `--bundle <bundle-root>`，指向包含 `manifest.json` 的目录。它允许另一个 commit 或 dirty 开发包，不改 lock、不下载、不自动退回源码构建；target、ABI、清单哈希和必需文件检查仍执行。准备结果的 `local_override=true` 和 source 明确标识覆盖。路径错误直接失败。此开关不能用于正式发行。

## 接入构建与发行的顺序

1. 核对宿主源码引用为零、分层门禁通过；合入宿主切换成果后再改构建图。
2. AgentCore bundle 同时打包 runner 并更新清单、归档检查和测试；按提交发布三个平台，取得真实 lock。
3. CLI 只从准备结果导入 bundle 内 Zig SDK、链接静态库；`base` 用独立包依赖。构建图不能给 CLI 注入内核源码模块。固定 SDK 与 CLI 的支持 revision，并在编译和启动两处验证精确匹配。
4. CLI 的普通安装、开发运行和发行 staging 都复制同一 bundle 的 runner、ripgrep、helper 及许可证；CLI 不再从当前源码另编 runner。核对 `-p`、转发子命令和自更新后的安装布局。
5. 本地覆盖从显式构建选项传入 `prepare --bundle`，构建和打包共用准备结果；发行路径拒绝覆盖。
6. 保留内核侧等价测试，最后才切生产 CI。先前准备的 fixture replay 不能代替这一步验收。

## CI 与验收

[`scripts/tests/test_cli_bundle_scope.py`](../scripts/tests/test_cli_bundle_scope.py) 创建临时 Git 仓库，通过真实 `ci_scope` replay 比较五种情况：隔离后的内核 Zig 改动不选 CLI/TTY；lock 改动和 CLI/内核混改选 CLI integration、product 和全部 TTY；共享 base 改动全跑；保留源码依赖时仍选 CLI/TTY。这些测试不修改实际 `layers.zon`、构建图或 CI 规则。

最终切换还需覆盖内核非 Zig 数据文件、删除/移动、测试文件、ABI SDK、构建脚本、未知输入和错误退回全跑的场景。当前范围判定对非 Zig 和删除路径仍保守，不能仅删依赖边就声称所有内核改动都已隔离。

内核失去 TTY 保护的等价测试已经由 [PR #1110](https://github.com/metask-ai/metacodes/pull/1110) 合入。对照表是 `tests/tty/kernel_equivalents.json`，其登记与测试存在性由 `test:tty-kernel-equivalents` 检查。最终 replay 必须同时证明这些内核测试仍被选中，不能只看 TTY 数量下降。

轻量离线验证：

```sh
python3 -m unittest scripts.tests.test_cli_agentcore scripts.tests.test_cli_bundle_scope
```

最终交付再验证：

- 三个平台使用真实锁定包；升级到第二个可用内核开发包后构建并通过 CLI 测试。
- 不同 ABI revision 在真实构建或启动时明确拒绝；本地覆盖也不能绕过。
- `metacodes -p` 和转发子命令使用锁定 runner，发行包离开源码树后可运行。
- 对最终构建图执行 scope replay：内核改动保持内核测试，lock/CLI 改动运行完整 CLI/TTY。
- 同平台、同 optimize/strip 选项测源码链接与发布包静态链接的 `metacodes` 字节数，记录两个提交、锁定提交及差值。当前未测，不填写估计数字。
- `gate:static`、`test:affected`、点名用例和 `gate:pr`。共享机器每个检出一次只跑一个构建，使用 `-j2`；不足 15 GiB 不启动全量构建。
