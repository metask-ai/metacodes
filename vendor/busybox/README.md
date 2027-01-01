# vendored BusyBox (manifest-pinned fallback shell)

- Purpose: the Bash tool's shell when the host has no usable one. Windows uses
  it after Git Bash and before PowerShell/cmd; Linux uses it when `/bin/sh` is
  missing (distroless and other minimal images). macOS always has `/bin/sh`
  and ships no BusyBox (upstream BusyBox does not support Darwin).
- Licence: GPL-2.0-only, full text in `LICENSE` (taken from the busybox-w32
  source tarball listed below; identical upstream text). Shipped as
  `share/licenses/busybox-LICENSE`.
- Manifest: `manifest.json` (`metacodes.busybox-bundle/v1`) pins each binary's
  SHA-256 per target together with the package it was extracted from and the
  corresponding source. `scripts/verify_busybox_binary.py` fails closed on a
  hash, format or inventory mismatch.

## Why these builds

Both builds prefer their own applets to `PATH` executables
(`CONFIG_FEATURE_PREFER_APPLETS=y`, `CONFIG_FEATURE_SH_STANDALONE=y`), so
`sh -c 'find …'` runs BusyBox `find` even when `PATH` is empty or names
another `find`. This matters twice: a Linux host without `/bin/sh` usually has
no `grep`/`sed`/`ls` either, and on Windows `find`/`sort` must not resolve to
`C:\Windows\System32\find.exe`/`sort.exe`, which the read-only classifier
(`packages/guard/src/permission/bash_readonly.zig`) does not describe.
busybox-w32 lets `BB_OVERRIDE_APPLETS` switch that preference off, so the
shell is started as `busybox env -u BB_OVERRIDE_APPLETS sh -c <command>`.

Alpine's `busybox-static` was considered and rejected: it is built without
`FEATURE_SH_STANDALONE`, so its `sh` finds no applet unless a link for it is on
`PATH`.

## Binary sources

| bin/ file | Package | Package SHA-256 | Binary SHA-256 |
|---|---|---|---|
| `busybox-linux-x86_64` | Debian 13 (trixie) `busybox-static_1.37.0-6+b9_amd64.deb`, `usr/bin/busybox` | `598a3fd92bdafc34cd81196b2952ad36e910e47a4ecf162f8ce5e8e262598e53` | `7ae95c260622412ceba6eb9f45d68f616cdc091a1d71d6c0a08b5875bb2c31dd` |
| `busybox-linux-aarch64` | Debian 13 (trixie) `busybox-static_1.37.0-6+b9_arm64.deb`, `usr/bin/busybox` | `c833be48abfa16bc19c4966ec93e289ff1ce5d2f1476cad3a57bd105378cd15c` | `7d93682be37cf6ed46699f6fff546b80bf133cf8ec342c2d04bc23387f78bc34` |
| `busybox-windows-x86_64.exe` | busybox-w32 `busybox-w64u-FRP-6354-g5f09fb446.exe` (64-bit, Unicode) | `36b266923fc5765b42f5f981319f39568498fba60b53ccf26e8fc1e575e2a9a9` | `24888139b2d1dc755d4dab3ad40beacebdc94c5097d1965e8c6aeb0b3a428832` |

Verification performed when the binaries were added:

- Debian: `dists/trixie/InRelease` verified with the Debian archive keys for
  trixie and bookworm (ftp-master.debian.org/keys); the `Packages.xz` digests
  match `InRelease`, and both `.deb` files match `Packages`.
- busybox-w32: `SHA256SUM` and the binary's own `.sig` verified with Ron
  Yorston's key `B43E244B92A81389CAAAA171690E10A0513DA84B`
  (github.com/rmyorston.gpg). The upstream EXE matches `SHA256SUM`. The
  checked-in copy also carries our [Authenticode signature](../windows-signing.md).

Windows on ARM uses this same x86_64 executable through x64 emulation.

## Corresponding source

- Linux: Debian source package `busybox 1:1.37.0-6`
  (`https://deb.debian.org/debian/pool/main/b/busybox/busybox_1.37.0-6.dsc`):
  `busybox_1.37.0.orig.tar.bz2` SHA-256
  `3311dff32e746499f4df0d5df04d7eb396382d7e108bb9250e7b519b837043a4`,
  `busybox_1.37.0-6.debian.tar.xz` SHA-256
  `10b2cd64b41c26ae134e1cd6135b68575bbe79356c20985f35e32f32a1746c34`
  (build configuration `debian/config/pkg/static`). The static binary links
  glibc `2.41-12+deb13u4` (Debian `Built-Using`), source in the same archive.
- Windows: `https://frippery.org/files/busybox/busybox-w32-FRP-6354-g5f09fb446.tgz`
  SHA-256 `950d2c73e979e54c65c7723668406d1d6e740fc474f41516a82ddae805fbf24b`
  (configuration `configs/mingw64u_defconfig`), tag `FRP-6354-g5f09fb446` of
  `https://github.com/rmyorston/busybox-w32`.

## Update procedure

Download the new package and its signed index, verify the signature chain as
above, then sign the Windows EXE and retain the upstream digest in
`package_sha256`. Put the binary in `bin/` (`busybox-<os>-<arch>[.exe]`;
the name must start with `busybox` so the multi-call binary runs as BusyBox),
update `manifest.json` and this table, check that the build still prefers
applets, then run `python3 scripts/verify_busybox_binary.py`.
