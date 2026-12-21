- Bash `file_changes` observation no longer reports `lost: true` in development
  builds when `PATH` contains no `rg` or when `RG_BIN` points to a relative
  path (#1592). `ripgrepResolution()` now resolves relative `RG_BIN`, `PATH`,
  and vendored fallback paths to absolute paths before caching so spawning `rg`
  with `.cwd` set to the session workspace succeeds. No C layout, status code,
  or ABI revision change.
