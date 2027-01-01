- CI gate legs with no suite to run no longer check out the full history,
  restore caches, install Lean or build the kernels. A change confined to the
  Rust TUI takes no macOS or Windows gate runner and no pool VM; the required
  checks still report.
- Editing the Rust TUI's slash commands or English text runs `test:cli` on
  Linux instead of the CLI's unit, integration, product and release suites on
  every platform.
