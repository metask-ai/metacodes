# TinyKG binary bundle

This directory contains the manually maintained TinyKG CLI bundle consumed by a
normal Metacodes build. It contains no TinyKG source code and no runtime store.

`manifest.json` binds every asset to its target family, executable format,
architectures, SHA-256, upstream commit, Zig version, and ReleaseSafe/strip build
profile. `deps/tinykg.json` independently pins the CLI and store contract.

The Windows x86_64 CLI and daemon carry [Authenticode signatures](../windows-signing.md).
Both `manifest.json` and the TinyKG table in `build.zig` pin the signed files.

Supported assets (each target family has a CLI and daemon artifact in a v2
manifest):

- `bin/tinykg-macos-aarch64`, `bin/tinykg-macos-x86_64`: macOS arm64, x86_64;
- `bin/tinykg-linux-x86_64`: static-musl x86_64 Linux;
- `bin/tinykg-linux-aarch64`: static-musl arm64 Linux;
- `bin/tinykg-windows-x86_64.exe`, `bin/tinykg-windows-aarch64.exe`: x86_64, arm64 Windows.
- `bin/tinykgd-macos-aarch64`, `bin/tinykgd-macos-x86_64`, `bin/tinykgd-linux-x86_64`,
  `bin/tinykgd-linux-aarch64`, `bin/tinykgd-windows-x86_64.exe` and
  `bin/tinykgd-windows-aarch64.exe`: matching
  `tinykgd` daemon assets.

The `windows-aarch64` pair is built by hand, not by `scripts/build_tinykg_bundle.py`;
see "Windows arm64" in `doc/TINYKG_INTEGRATION.md`.

The default build selects exactly one target-compatible asset, verifies the
manifest digest and executable format, and installs it as
`zig-out/vendor/tinykg/tinykg[.exe]`. A native build additionally executes the
version and fresh-store probes. See `doc/TINYKG_INTEGRATION.md` before manually
replacing any asset.
