# vendored ripgrep(manifest-pinned 跨平台二进制)

- 上游:https://github.com/BurntSushi/ripgrep
- 版本:16.0.0 (rev 669cb4c755)(`rg --version` 可验)
- 许可:双许可 MIT OR Unlicense,见同目录 `LICENSE-MIT`(再分发所需)。
- 清单:`manifest.json`(`metacodes.ripgrep-bundle/v1`)按 target 钉每个二进制的
  SHA-256;`scripts/verify_ripgrep_binary.py` 做 fail-closed 校验(哈希、格式
  magic、`bin/` 目录清单与 manifest 严格一致——未声明的可执行文件即失败)。

## 二进制来源

| bin/ 文件 | 上游资产(release 16.0.0) | 资产 SHA256 |
|---|---|---|
| `rg-macos-aarch64` | `ripgrep-16.0.0-aarch64-apple-darwin.tar.gz` | `5a145656d5067144001bfce6648767fd3254599aa736f1ffdb7fb907760b8ca1` |
| `rg-macos-x86_64` | `ripgrep-16.0.0-x86_64-apple-darwin.tar.gz` | `aa9183b0e0bfac03c5818895ad18b75001c402d230063898abfe5a58cd413caa` |
| `rg-linux-x86_64` | `ripgrep-16.0.0-x86_64-unknown-linux-musl.tar.gz`(static-pie) | `54268ab4643c00a290a29b0086066d64b3f56236dd805ec64629a86f9bd29fd0` |
| `rg-linux-aarch64` | `ripgrep-16.0.0-aarch64-unknown-linux-musl.tar.gz`(静态链接) | `374f1886be881e8e8683d7107278f7af1b6017fda75eb97de71f5783f42b0110` |
| `rg-windows-x86_64.exe` | `ripgrep-16.0.0-x86_64-pc-windows-msvc.zip` | `f418ae83e63046a94a7b5f3a44bf3a169f66e689164856ecee02547131c73931` |
| `rg-windows-aarch64.exe` | `ripgrep-16.0.0-aarch64-pc-windows-msvc.zip` | `3302ede09745d33ca2b287bf3c6434c54cb35c3b408a7d3a265939961add5a1a` |

资产 SHA256 逐一对照上游 release 的 `.sha256` 伴随文件与 GitHub Releases API 公布的 digest 核验后落库;二进制本体的
SHA-256 钉在 `manifest.json`。我们为解压后的 Windows x86_64 版添加了
[Authenticode 签名](../windows-signing.md)。上表保留上游压缩包摘要，
`manifest.json` 记录签名后的 EXE 摘要。其他目标沿用上游原件。

两个 Windows 二进制都静态链接 C 运行库,不依赖 Visual C++ Redistributable(`VCRUNTIME140.dll`)。
上游从 15.0.0 起就发布 `aarch64-pc-windows-msvc`,但 15.x 的这个包动态链接 C 运行库,
在没装运行库的 Windows 上起不来;16.0.0 修正了这一点(BurntSushi/ripgrep#3607)。

## 用途

1. **AgentCore bundle 运行期资产**:`zig build agentcore:bundle` 经
   `scripts/stage_ripgrep_binary.py` 按 target 校验 SHA-256 后把对应二进制
   staging 为 bundle 内 `bin/rg[.exe]`,并进入 bundle manifest 的 `files`
   allowlist 与 `runtime_assets` 声明——命令行搜索程序随包分发,
   宿主部署时放到自身可执行文件旁(或以 `RG_BIN` 指向)即可。
2. **开发/CI fallback**:`packages/base/src/util/toolchain.zig` 的 fallback 路径按编译
   target 指向本目录对应二进制——机器无系统 rg 时 依赖 rg 的测试
   仍可用。

## 更新流程

下载新版官方 release 资产 → 用上游 `.sha256` 核验 → 解压并为 Windows x86_64 版签名 → 放入 `bin/`
(命名 `rg-<os>-<arch>[.exe]`)→ 更新 `manifest.json` 的 SHA-256 与版本字段、
本文件的来源表 → `python3 scripts/verify_ripgrep_binary.py` 通过后提交。
