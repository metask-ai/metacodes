# Third-party notices

This inventory supports release review; the license files in each dependency are
authoritative. The table is rendered by `scripts/gen_third_party_notices.py`
from the dependency manifests; edit the manifests or `release/notices.static.md`,
never this file (`zig build release:notices` fails when it is stale).

| Component | Form | Source | License handling |
|---|---|---|---|
| highlight-zig | checked-in Zig source snapshot | `lib/highlight-zig/SOURCE.txt` (https://github.com/shuzuan-org/highlight-zig, commit `1645c82e0300`) | retain its bundled license |
| ripgrep 16.0.0 | checked-in target-specific upstream release binaries, redistributed as the AgentCore bundle `bin/rg[.exe]` runtime asset | `vendor/ripgrep/manifest.json` (https://github.com/BurntSushi/ripgrep, revision `669cb4c755`) | MIT OR Unlicense; MIT text retained at `vendor/ripgrep/LICENSE-MIT` and shipped with the bundle notice |
| TinyKG 0.3.0 | checked-in target-specific CLI (`tinykg`) and daemon (`tinykgd`) binaries, both shipped under `vendor/tinykg/` | `vendor/tinykg/manifest.json` (https://github.com/metask-ai/tinykg, source commit `0b04014ba8d0`) | Apache-2.0; license retained at `vendor/tinykg/LICENSE` |
| BusyBox 1.37.0 (1:1.37.0-6+b9) | checked-in binary for aarch64-linux, x86_64-linux, shipped as `bin/busybox[.exe]`, the Bash tool's fallback shell | `vendor/busybox/manifest.json` (https://salsa.debian.org/installer-team/busybox; corresponding source https://deb.debian.org/debian/pool/main/b/busybox/busybox_1.37.0-6.dsc) | GPL-2.0-only; text retained at `vendor/busybox/LICENSE` and shipped as `share/licenses/busybox-LICENSE` |
| BusyBox 1.39.0.git (FRP-6354-g5f09fb446) | checked-in binary for aarch64-windows, x86_64-windows, shipped as `bin/busybox[.exe]`, the Bash tool's fallback shell | `vendor/busybox/manifest.json` (https://github.com/rmyorston/busybox-w32; corresponding source https://frippery.org/files/busybox/busybox-w32-FRP-6354-g5f09fb446.tgz) | GPL-2.0-only; text retained at `vendor/busybox/LICENSE` and shipped as `share/licenses/busybox-LICENSE` |
| Zig standard library/toolchain | build toolchain | ziglang.org | governed by Zig distribution terms |
| Lean 4 toolchain (leanprover/lean4:v4.14.0) | build toolchain for the Lean governance kernels; its runtime libraries ship inside them (rows below) | `control-plane/lean/lean-toolchain` | Apache-2.0 |
| Lean 4 runtime 4.14.0 | statically linked into the Lean governance kernel (`metacodes-lean-kernel[.exe]`), downloaded on demand as a separate verified archive (`metacodes-lean-kernel`), built from this repository's `control-plane/lean` sources and therefore relinkable by any recipient | https://github.com/leanprover/lean4 | Apache-2.0; texts retained at `vendor/lean-runtime/lean4-LICENSE` and shipped inside the Lean kernel archive under `share/licenses/` |
| GMP 6.3.0 | statically linked into the Lean governance kernel (`metacodes-lean-kernel[.exe]`), downloaded on demand as a separate verified archive (`metacodes-lean-kernel`), built from this repository's `control-plane/lean` sources and therefore relinkable by any recipient | https://gmplib.org | LGPL-3.0-or-later OR GPL-2.0-or-later; texts retained at `vendor/lean-runtime/gmp-COPYING.LESSERv3`, `vendor/lean-runtime/gmp-COPYINGv3`, `vendor/lean-runtime/gmp-COPYINGv2` and shipped inside the Lean kernel archive under `share/licenses/` |
| libuv 1.49.2 | statically linked into the Lean governance kernel (`metacodes-lean-kernel[.exe]`), downloaded on demand as a separate verified archive (`metacodes-lean-kernel`), built from this repository's `control-plane/lean` sources and therefore relinkable by any recipient | https://github.com/libuv/libuv | MIT; texts retained at `vendor/lean-runtime/libuv-LICENSE`, `vendor/lean-runtime/libuv-LICENSE-extra` and shipped inside the Lean kernel archive under `share/licenses/` |

Hangzhou Yuan Renwu Technology Co., Ltd. signs the Windows x86_64 copies of
ripgrep, BusyBox, TinyKG and TinyKGd with Authenticode.

Historical tree-sitter and TinyKG source snapshots remain in Git history but are
not part of the current source tree. Before public launch, run a complete history
and release-artifact license scan and confirm that the binary manifest, upstream
source link, and retained Apache-2.0 text satisfy the intended distribution.

## QuickJS 2025-09-13

QuickJS is checked-in MIT-licensed C source, statically linked into metacodes and
AgentCore. The official archive, its digest and every file are pinned in
`vendor/quickjs/manifest.json`; the local changes are `vendor/quickjs/patches/`
(see `vendor/quickjs/README.md`). Its notice is reproduced here and retained in
`vendor/quickjs/LICENSE`. CLI distributions include this full notice; AgentCore
bundles also ship `licenses/quickjs-LICENSE`.

```text
QuickJS Javascript Engine

Copyright (c) 2017-2021 Fabrice Bellard
Copyright (c) 2017-2021 Charlie Gordon

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in
all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL
THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN
THE SOFTWARE.
```
