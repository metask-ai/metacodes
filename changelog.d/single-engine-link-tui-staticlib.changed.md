- **Single-engine release builds now statically link `metacodes-tui` into
  `bin/metacodes[.exe]` and lock release executables to `ReleaseSafe`:**
  `-Dtui-lib` + `-Dtui-notices` links the Rust `staticlib` built with
  `METASK_AGENTCORE_LINK=external` directly into the launcher, dispatches
  interactive sessions in-process via `metacodes_tui_main` (with a private C
  header contract and fail-closed option validation), keeps `-Dtui=off` for
  headless builds, and hides `metacodes_tui_main` and
  `metask_agentcore_get_api` from exported executable symbols across ELF,
  Mach-O, and PE.
