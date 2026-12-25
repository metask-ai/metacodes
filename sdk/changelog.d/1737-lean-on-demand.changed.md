- A Session that enforces project rules (`RUN_CONTROL_ENFORCE_PROJECT_RULES`)
  needs the Lean kernel in a workspace whose project rules are active, and the
  Host supplies it: AgentCore packages pin no Lean archive and do not download
  the kernel. Run `metacodes lean install` with the metacodes version that
  activated the rules, then start the Host with both
  `METACODES_LEAN_KERNEL_PATH` and `METACODES_LEAN_KERNEL_SHA256` set to the
  `path` and `sha256` that `metacodes lean status --json` prints. A kernel in
  the CLI's own install directory is not found without the two variables. A
  Run that has no usable kernel fails with `STATUS_CORE_ERROR`; it never runs
  without the rules. A workspace without active project rules needs no kernel.
  No ABI layout changes.
