- **Absolutized relative `rg` paths during toolchain resolution:** in development
  layout, when `PATH` has no `rg` and resolution falls back to the repository's
  vendored binary (`./vendor/ripgrep/bin/rg-<os>-<arch>` or
  `vendor\ripgrep\bin\rg-windows-<arch>.exe`), or when `RG_BIN` or a `PATH`
  entry resolves to a relative path, `toolchain.ripgrepResolution()` now
  converts the path to an absolute path before caching it. Subprocesses spawned
  with a workspace `.cwd` (such as Bash `file_changes` observation snapshots)
  and callers after a working-directory change no longer fail to execute `rg`
  and report `lost: true` ([#1592](https://github.com/metask-ai/metacodes/issues/1592)).
