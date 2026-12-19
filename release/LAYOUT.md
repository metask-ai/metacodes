# CLI release layout

The `metacodes-cli` release unit is the default install prefix sealed with a
manifest (#47 §5.2, stage 5 / #80). `zig build release:stage -Drelease-layout=true
--prefix <dir>` produces the tree; `release:manifest` writes `manifest.json`;
`release:check` validates it statically; `release:verify` (native target only)
also runs the executables. Nothing outside this tree is part of the unit, and a
file inside it that the manifest does not name fails `release:check`.

The unit is complete on every release target (manifest `schema_version` 2,
doc/INSTALL_DESIGN.md): the TUI, the full TinyKG (CLI and daemon) and both Lean
governance kernels, with nothing to install beside it.

Documents and licences are declared in `release/documents.json`. The full
release and `zig build release:docs` share these exact copy steps.
`zig build release:docs:check --prefix <empty-directory>` checks their source
and installed bytes, versioned changelog name, exact document inventory and
generated notices without compiling an application, library or Lean kernel.
This documents-only prefix is a CI fixture, not a runnable release unit.

```
metacodes-<version>-<target-id>/
├── bin/
│   ├── metacodes[.exe]                 role=primary_executable
│   ├── metacodes-fs-helper             trusted native filesystem executor (Linux and macOS units only)
│   ├── busybox[.exe]                   role=runtime_asset (fallback shell; Linux and Windows units only)
│   ├── metacodes-runner[.exe]          headless runner (doc/HEADLESS_RUNNER.md)
│   ├── metacodes-tui[.exe]             terminal interface in Rust (release workflow units, install.sh --dev with cargo)
│   └── rg[.exe]                        role=runtime_asset (ripgrep, Glob/Grep)
├── libexec/metacodes/
│   ├── metacodes-formal-kernel[.exe]   role=runtime_asset (formal_kernel)
│   │   + .provenance.json, .build-receipt.json
│   └── metacodes-project-kernel[.exe]  role=runtime_asset (project_kernel)
│       + .provenance.json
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
│   ├── metacodes-tui-NOTICES.md        apps/cli/tui-rs/scripts/notices.py (with bin/metacodes-tui)
│   ├── lean4-LICENSE, gmp-COPYING.LESSERv3, gmp-COPYINGv3, gmp-COPYINGv2,
│   │   libuv-LICENSE, libuv-LICENSE-extra   vendor/lean-runtime/ (runtime linked into the kernels)
│   └── THIRD_PARTY_NOTICES.md          rendered by scripts/gen_third_party_notices.py
├── share/doc/
│   ├── README.md                       the repository README
│   └── CHANGELOG-<version>.md          this version's section of the repository CHANGELOG
└── manifest.json                       release/manifest.schema.json; not listed in its own files[]
```

| Path | Role | Where it comes from | Who checks it |
|---|---|---|---|
| `bin/metacodes[.exe]` | the product | `zig build` (the executable is always `ReleaseSmall`, see `build.zig`; `-Doptimize` only affects the test binaries) | `--version --json` must be a strict subset of the manifest (`release:verify`) |
| `bin/metacodes-fs-helper` | native sandbox executor, Linux and macOS units only (Windows has no sandbox backend) | built stripped from the same source revision with `zig build sandbox:helper` | required by the file whitelist and digest in `files[]`; `scripts/verify_install_prefix.py` names it `unstripped` when it carries ELF `.debug_*` or `.symtab` sections or Mach-O debugging symbols, and `unexpected` in a Windows prefix; native tool L2 tests exercise the real helper |
| `bin/metacodes-runner[.exe]` | headless runner: print mode without the terminal UI ([HEADLESS_RUNNER.md](../doc/HEADLESS_RUNNER.md)) | `zig build`, from the same source revision and with the same build options as `bin/metacodes` | digest in `files[]`; `--version --json` prints the same bytes as `bin/metacodes` (`release:verify`) |
| `bin/metacodes-tui[.exe]` + `share/licenses/metacodes-tui-NOTICES.md` | the terminal interface: `bin/metacodes` hands every interactive session to it | the release workflow builds `apps/cli/tui-rs` with `cargo build --release --locked --features kernel` against the AgentCore bundle of the same revision and passes it to `release:stage` with `-Dtui-bin` and `-Dtui-notices`, and `scripts/install.sh --dev` does the same through `apps/cli/tui-rs/scripts/release-build.sh` and stops when `cargo` is missing or that build fails; units built without them carry neither file | listed in `files[]` with its notices when present (`release/manifest_contract.zig`); `scripts/release_manifest.zig` refuses a stable release without it, and without it `bin/metacodes` refuses an interactive start with exit 2 (`-p`, `serve` and the subcommands still run) |
| `bin/rg[.exe]` | runtime asset | `scripts/stage_ripgrep_binary.py` from `vendor/ripgrep/manifest.json` | digest in `files[]` and `components[]`; `doctor --strict` resolves it here under the release layout |
| `bin/busybox[.exe]` | runtime asset (Linux and Windows units) | `scripts/stage_busybox_binary.py` from `vendor/busybox/manifest.json` | digest in `files[]` and `components[]` (`release/manifest_contract.zig` requires it exactly on Linux and Windows); the Bash tool's shell after Git Bash on Windows and when `/bin/sh` is missing on Linux, found only beside the physical executable |
| `vendor/tinykg/tinykg[.exe]` | runtime asset | `scripts/stage_tinykg_binary.py` from `vendor/tinykg/manifest.json` | digest; `doctor --strict`; `tinykg version` equals `components[tinykg].version` (`release:verify`) |
| `vendor/tinykg/tinykg.provenance.json` | staging receipt | same script | listed in `files[]`; `components[tinykg].provenance_path` |
| `vendor/tinykg/tinykgd[.exe]` + receipt | runtime asset | the same bundle, role `daemon` | digest pinned by the executable under the release layout; `doctor --strict`; same version and source commit as `tinykg` (`release/manifest_contract.zig`) |
| `libexec/metacodes/metacodes-{formal,project}-kernel[.exe]` + sidecars | runtime assets | `zig build kernels:stage` (scripts/build-{formal,project-harness}-kernel.sh: axiom audit, native smoke, `check_kernel_self_contained.py`) | digest pinned by the executable (`-D{formal,project}-kernel-sha256`); `doctor --strict` resolves each adjacent and its own loader accepts the sidecar |
| `share/licenses/*` | licence texts and notices | repository files, `THIRD_PARTY_NOTICES.md` generated | every `components[].license_path` exists and is non-empty; the notices name every runtime asset |
| `share/doc/*` | operator documentation | repository files | listed in `files[]` |
| `manifest.json` | the contract | `scripts/release_manifest.zig` | `release/manifest_contract.zig` (schema, identity, files, components, compatibility) |

The Lean kernels are built natively on each release runner, linked
self-contained (only OS libraries; the Lean runtime, GMP and libuv are static,
their licences ship under `share/licenses/`), and pinned into the executable,
so a release build is two invocations:

```
zig build kernels:stage --prefix <dir>
zig build release:verify -Drelease-layout=true --prefix <dir> $(python3 scripts/kernel_pins.py <dir>)
```

`release:stage` refuses to run without both pins, and `release:verify` /
`verify_install_prefix.py --release --doctor` fail unless every runtime asset
resolves inside the unit and matches what the executable pins.

The relative position of `bin/` and `vendor/tinykg/` is load-bearing: the
executable resolves TinyKG at `../vendor/tinykg/` from its own directory and, under
the release layout, ripgrep beside itself before `PATH` (#78, #79). "Its own
directory" is the physical one: the self-executable path is passed through
`realpath` before any adjacent lookup, so `ln -s <prefix>/bin/metacodes
~/bin/metacodes` keeps rg, both Lean kernels and TinyKG resolving inside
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
executables' split debug symbols as `bin/metacodes.debug` and
`bin/metacodes-runner.debug`, and it is refused
unless each executable names its own symbol file by build ID and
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
