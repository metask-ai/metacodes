- **The CLI release unit now ships one `bin/metacodes[.exe]` executable instead
  of both `bin/metacodes[.exe]` and `bin/metacodes-runner[.exe]`:** the kernel
  subcommands (`doctor`, `feedback`, `import`, `kg`, `kgd`, `ledger`, `sealed`)
  and strict headless mode (`metacodes runner ...`) now run inside
  `bin/metacodes[.exe]`, eliminating the duplicate core binary from CLI
  archives and speeding up upgrades. `feedback reproduce` restores the session
  in-process without spawning a child runner or writing a temporary handoff
  file. `metacodes runner --help` and its error messages now use the
  `metacodes runner` prefix. The AgentCore SDK bundle continues to ship a
  standalone `bin/metacodes-runner[.exe]`. On Windows, upgrading from an older
  release whose `bin/metacodes-runner.exe` is still held open renames it to
  `bin/metacodes-runner.exe.<pid>.old` instead of failing mid-upgrade, and
  later updates remove it.
