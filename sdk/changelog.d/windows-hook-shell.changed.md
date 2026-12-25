- Hooks that a Session loads with `reload_hooks` take the `shell` and `args`
  fields, and on Windows run in Git Bash, the bundled BusyBox `sh` or
  PowerShell, never cmd (`doc/API.md`, "Hook shells and exec form").
  `problems` can now report the kinds `invalid_shell`, `invalid_args`,
  `unsupported_on_failure`, `powershell_without_shell` and
  `windows_syntax_without_shell`.
