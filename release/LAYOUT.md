# CLI release layout

The `metacodes-cli` release unit is the default install prefix sealed with a
manifest (#47 §5.2, stage 5 / #80). `zig build release:stage -Drelease-layout=true
--prefix <dir>` produces the tree; `release:manifest` writes `manifest.json`;
`release:check` validates it statically; `release:verify` (native target only)
also runs the executables. Nothing outside this tree is part of the unit, and a
file inside it that the manifest does not name fails `release:check`.

The unit is self-contained on every release target (manifest `schema_version` 2,
doc/INSTALL_DESIGN.md): the embedded TUI and the full TinyKG (CLI and daemon)
ship inside the main archive, while the Lean governance kernel
(`metacodes-lean-kernel[.exe]`) ships as a separate verified archive downloaded
on demand when project rules or formal verification need it. Keeping
`schema_version` at `2` with optional `components[].delivery` and `archive`
fields lets released `0.18.x` `metacodes update` and `install.sh` upgrade
directly (`ignore_unknown_fields`).

Documents and licences are declared in `release/documents.json`. The full
release and `zig build release:docs` share these exact copy steps.
`zig build release:docs:check --prefix <empty-directory>` checks their source
and installed bytes, versioned changelog name, exact document inventory and
generated notices without compiling an application, library or Lean kernel.
This documents-only prefix is a CI fixture, not a runnable release unit.

```
metacodes-<version>-<target-id>/
├── bin/
│   ├── metacodes[.exe]                 role=primary_executable (includes statically linked Rust TUI when build.tui="embedded")
│   ├── metacodes-fs-helper             trusted native filesystem executor (Linux and macOS units only)
│   ├── busybox[.exe]                   role=runtime_asset (fallback shell; Linux and Windows units only)
│   └── rg[.exe]                        role=runtime_asset (ripgrep, Glob/Grep)
├── vendor/tinykg/
│   ├── tinykg[.exe]                    role=runtime_asset (memory / task control plane)
│   ├── tinykg.provenance.json          staging receipt (scripts/stage_tinykg_binary.py)
│   ├── tinykgd[.exe]                   role=runtime_asset (shared TinyKG store service)
│   └── tinykgd.provenance.json         staging receipt
├── share/licenses/
│   ├── metacodes-LICENSE               the repository LICENSE (MIT)
│   ├── ripgrep-LICENSE-MIT             vendor/ripgrep/LICENSE-MIT
│   ├── busybox-LICENSE                 vendor/busybox/LICENSE (GPL-2.0-only; Linux and Windows units only)
│   ├── tinykg-LICENSE                  vendor/tinykg/LICENSE (Apache-2.0)
│   ├── metacodes-tui-NOTICES.md        apps/cli/tui-rs/scripts/notices.py (only when build.tui="embedded")
│   └── THIRD_PARTY_NOTICES.md          rendered by scripts/gen_third_party_notices.py
├── share/doc/
│   ├── README.md                       the repository README
│   └── CHANGELOG-<version>.md          this version's section of the repository CHANGELOG
└── manifest.json                       release/manifest.schema.json; not listed in its own files[]
```

Standalone Lean kernel archive (downloaded on demand, verified against compile-time pins in the main executable and `components[lean_kernel]` in `manifest.json`):

```
metacodes-lean-kernel-<version>-<target-id>/
├── libexec/metacodes/
│   ├── metacodes-lean-kernel[.exe]
│   ├── metacodes-lean-kernel[.exe].provenance.json
│   └── metacodes-lean-kernel[.exe].build-receipt.json
└── share/licenses/
    ├── lean4-LICENSE
    ├── gmp-COPYING.LESSERv3
    ├── gmp-COPYINGv3
    ├── gmp-COPYINGv2
    ├── libuv-LICENSE
    └── libuv-LICENSE-extra
```

| Path | Role | Where it comes from | Who checks it |
|---|---|---|---|
| `bin/metacodes[.exe]` | the product | `zig build` (the release executable is always `ReleaseSafe`, see `build.zig`; `-Doptimize` only affects the test binaries). With `-Dtui-lib` and `-Dtui-notices`, the Rust terminal interface is statically linked in-process (`build.tui = "embedded"`); with `-Dtui=off` (or without `-Dtui-lib`), no terminal interface is linked (`build.tui = "off"`) | `--version --json` must be a strict subset of the manifest (`release:verify`); `manifest.build.tui` is explicitly required (`"embedded"` or `"off"`) from `0.18.3` on, while `metacodes install` and `metacodes update` accept a unit older than `0.18.3` without it so `update --version 0.18.2 --allow-downgrade` works (any value other than `"embedded"` or `"off"` is refused at every version); upgrading from `0.18.x` removes any legacy `bin/metacodes-tui[.exe]` |
| `bin/metacodes-fs-helper` | native sandbox executor, Linux and macOS units only (Windows has no sandbox backend) | built stripped from the same source revision with `zig build sandbox:helper` | required by the file whitelist and digest in `files[]`; `scripts/verify_install_prefix.py` names it `unstripped` when it carries ELF `.debug_*` or `.symtab` sections or Mach-O debugging symbols, and `unexpected` in a Windows prefix; native tool L2 tests exercise the real helper |
| `share/licenses/metacodes-tui-NOTICES.md` | third-party notices for the statically linked Rust terminal interface | generated by `apps/cli/tui-rs/scripts/release-build.sh --staticlib` (via `apps/cli/tui-rs/scripts/notices.py`) and passed with `-Dtui-notices` alongside `-Dtui-lib` | required on disk and in `files[]` when `build.tui = "embedded"`, forbidden on disk and in `files[]` when `build.tui = "off"` (`release/manifest_contract.zig`, `scripts/release_manifest.zig`, `scripts/verify_release_bundle.py`, `scripts/verify_install_prefix.py`); no separate `bin/metacodes-tui[.exe]` is shipped in either layout |
| `bin/rg[.exe]` | runtime asset | `scripts/stage_ripgrep_binary.py` from `vendor/ripgrep/manifest.json` | digest in `files[]` and `components[]`; `doctor --strict` resolves it here under the release layout |
| `bin/busybox[.exe]` | runtime asset (Linux and Windows units) | `scripts/stage_busybox_binary.py` from `vendor/busybox/manifest.json` | digest in `files[]` and `components[]` (`release/manifest_contract.zig` requires it exactly on Linux and Windows); the Bash tool's shell after Git Bash on Windows and when `/bin/sh` is missing on Linux, found only beside the physical executable |
| `vendor/tinykg/tinykg[.exe]` | runtime asset | `scripts/stage_tinykg_binary.py` from `vendor/tinykg/manifest.json` | digest; `doctor --strict`; `tinykg version` equals `components[tinykg].version` (`release:verify`) |
| `vendor/tinykg/tinykg.provenance.json` | staging receipt | same script | listed in `files[]`; `components[tinykg].provenance_path` |
| `vendor/tinykg/tinykgd[.exe]` + receipt | runtime asset | the same bundle, role `daemon` | digest pinned by the executable under the release layout; `doctor --strict`; same version and source commit as `tinykg` (`release/manifest_contract.zig`) |
| `libexec/metacodes/metacodes-lean-kernel[.exe]` + sidecars (separate archive) | on-demand runtime asset (`delivery: "on_demand"`) | `zig build kernels:stage`, which runs `scripts/build-lean-kernel.sh` in one pass (axiom audit, native smoke, `check_kernel_self_contained.py`, 26-vector check; ad-hoc signed on macOS, unsigned on Windows) + `zig build lean:archive` / `scripts/release_archive.py --kind lean-kernel` | binary and archive digests pinned into the executable (`-Dlean-kernel-sha256`, `-Dlean-kernel-archive-name`, `-Dlean-kernel-archive-sha256`, `-Dlean-kernel-archive-bytes`) and recorded in `manifest.json` `components[lean_kernel]`; `verify_release_bundle.py --lean-archive` verifies contents, sidecars, strip, and macOS codesign |
| `share/licenses/*` | licence texts and notices | repository files, `THIRD_PARTY_NOTICES.md` generated | every `components[].license_path` exists and is non-empty; the notices name every runtime asset |
| `share/doc/*` | operator documentation | repository files | listed in `files[]` |
| `manifest.json` | the contract | `scripts/release_manifest.zig` | `release/manifest_contract.zig` (schema, identity, files, components, compatibility) |

The release workflow builds the Lean kernel natively on each release runner
with `zig build kernels:stage -Dlean-kernels=on -Doptimize=ReleaseSafe`, which
runs `scripts/build-lean-kernel.sh` in one pass: build, strip, axiom audit,
native smoke, `check_kernel_self_contained.py`, the 26-vector check and the
sidecars. The workflow sets no signing identity, so the macOS kernel keeps an
ad-hoc signature (`signature_mode: adhoc`, checked with `codesign --verify
--strict`) and the Windows kernel is unsigned. The script's `--no-finalize` /
`--finalize` split and its `CODESIGN_IDENTITY`, `NOTARY_PROFILE` and
`SIGNTOOL_*` hooks are for a Developer ID or Authenticode step the workflow
does not run yet. The kernel is linked self-contained (only OS libraries; the
Lean runtime, GMP and libuv are static, their licences ship inside the Lean
archive under `share/licenses/`), packaged separately, checked, pinned into
the main executable, and after the unit is installed, installed from that
archive and run against the rule vectors:

```
zig build kernels:stage -Dlean-kernels=on -Doptimize=ReleaseSafe --prefix <lean-prefix>
python3 scripts/release_archive.py --kind lean-kernel <lean-prefix> <dist> --version <version> --target-id <target-id> --os <os>
python3 scripts/verify_release_bundle.py --lean-archive <lean-archive>
zig build release:verify -Drelease-layout=true --prefix <dir> $(python3 scripts/kernel_pins.py <lean-prefix> --archive <lean-archive>)
python3 scripts/verify_lean_install.py <installed-prefix> <lean-archive>
```

`release:stage` refuses to run without both binary and archive pins, and
`release:verify` / `verify_install_prefix.py --release --doctor` fail unless
every bundled runtime asset resolves inside the unit and matches what the
executable pins (an un-downloaded Lean kernel reports `not_installed` and is
accepted).

The relative position of `bin/` and `vendor/tinykg/` is load-bearing: the
executable resolves TinyKG at `../vendor/tinykg/` from its own directory and, under
the release layout, ripgrep beside itself before `PATH` (#78, #79). "Its own
directory" is the physical one: the self-executable path is passed through
`realpath` before any adjacent lookup, so `ln -s <prefix>/bin/metacodes
~/bin/metacodes` keeps rg, an installed Lean kernel and TinyKG resolving inside
`<prefix>` rather than beside the symlink. When rg resolves there, its
directory is appended to the `PATH` of Bash tool commands, so the shell finds
the bundled tools after the user's own. On Windows the same holds for an
NTFS symlink or a junction (`mklink /J`): the executable's physical path comes
from `platform.fs.finalPath`, which resolves through a file handle
(`GetFinalPathNameByHandleW`) rather than lexically. Unpack the archive
anywhere; do not move files inside it.

## Release channels

`release.version` is the repository version (`build.zig.zon`, mirrored by
`packages/base/src/version.zig`). A version without a pre-release part is the **stable**
channel: `release.tag` is the bare `X.Y.Z` git tag (the repository's tag
convention, #47 Q1), the working tree must be clean, and `git describe --tags
--exact-match HEAD` must equal the version — `release:manifest` refuses to
write otherwise. A version with a pre-release part (`0.2.0-dev`) is the **pre**
channel: `version` gains `+<commit12>` as build metadata, `tag` is null, and a
missing `share/licenses/metacodes-LICENSE` is a warning rather than an error.

## Archives

`zig build release:archive` (after `release:verify`, or `release:check` for a
cross target) writes `metacodes-<version>-<target-id>.tar.gz` (`.zip` on
Windows) plus `<archive>.sha256` into `-Drelease-archive-dir` (default `dist/`,
never inside the prefix). On macOS and Linux it also writes
`metacodes-<version>-<target-id>.tar.xz` and its `.sha256`: the same tar,
compressed with xz `-9e` (CRC64 check). `metacodes update` and `install.sh`
take the `.tar.xz` when the release lists it and the machine can unpack it;
installed versions before it, and machines without xz, read the `.tar.gz`,
which every release keeps. The archive holds exactly the manifest's files plus
`manifest.json` under a `metacodes-<version>-<target-id>/` root; members carry
no owner, group, timestamp or host name, so two runs over the same prefix are
byte-identical — CI compares them, and re-running `release:archive` into a
directory that already holds the archive succeeds only when the bytes are the
same (it never replaces an archive). `zig build release:sums` joins every
`.sha256` under the archive directory into `metacodes-<version>-SHA256SUMS`
(`sha256sum -c` format), re-verifying each sidecar against its archive first.

On Linux, `-Drelease-symbols=true` also makes `release:archive` write
`metacodes-<version>-<target-id>-debug.tar.gz`. That archive holds the
executable's split debug symbols as `bin/metacodes.debug`, and it is refused
unless the executable names its symbol file by build ID and
`.gnu_debuglink`. It sits beside the unit's archive and is never part of it;
`doc/RELEASE_RUNNER.md`, "Debug symbols", covers how it is built and how to
read a core dump with it.

The channel gate applies at archive time too (#47 Q1/Q3): a stable version
archives only from a clean tree whose HEAD carries the bare `X.Y.Z` tag; a
pre-release (`0.x.y-dev+<commit12>`) archives from any commit but is published
only through `workflow_dispatch`, never attached to a Release automatically.
The AgentCore SDK has its own version and release rules
([doc/RELEASE_AUTOMATION_DESIGN.md](../doc/RELEASE_AUTOMATION_DESIGN.md) §2a). Its
packager (`scripts/package_agentcore.py`) shares the same
core (`scripts/release_archive.py --kind agentcore`) and archives a stable version
only from the main-project release its ledger entry names.

## Publishing

A release is cut, tagged and drafted by the four stages of
`doc/RELEASE_AUTOMATION_DESIGN.md`: a maintainer runs `python3
scripts/release_cut.py` (version derived from the Conventional-Commit types
since the last tag, `## Unreleased` becomes the release section, release PR
labelled `release`); merging that PR makes `release-tag.yml` tag the merge
commit and dispatch `release.yml`; `release.yml` (also on a hand-pushed bare
`X.Y.Z` tag) runs the whole chain per platform on GitHub-hosted runners
(`doc/RELEASE_RUNNER.md`) and leaves a *draft* GitHub Release holding every
archive, its `.sha256`, and `metacodes-<version>-SHA256SUMS`, with the
CHANGELOG section as notes; the maintainer then runs `python3
scripts/release_cut.py --reopen` and publishes the draft after verifying an
unpacked archive on a clean machine with `scripts/verify_release_bundle.py
--native`. Pre-releases are dispatched by hand and never auto-attached (#47
Q3); a bare `X.Y.Z` tag push also triggers the stable build
(`doc/RELEASE_RUNNER.md`, "Triggers").

## What is deliberately not in the unit

Debug executables, the test harness servers, evaluation shadows, the AgentCore
bundle (a separate unit with its own manifest), and anything a developer builds
into `zig-out/` that the manifest does not name.
