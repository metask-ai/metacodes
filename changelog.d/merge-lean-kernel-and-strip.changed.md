- Merge `metacodes-formal-kernel` and `metacodes-project-kernel` into a single
  `libexec/metacodes/metacodes-lean-kernel[.exe]` executable dispatched by
  explicit `formal` and `project-harness` subcommands (missing or unknown
  subcommands exit 64), retaining both axiom audits (`FormalAxiomAudit.lean`
  and `ProjectHarnessAxiomAudit.lean`) and unifying provenance into
  `metacodes-lean-kernel-artifact-v1` with a hash-bound build receipt.
- Strip the merged Lean kernel on macOS (followed by ad-hoc re-signing with
  stable identifier `metacodes-lean-kernel` and Mach-O `N_SECT` verification),
  Linux, and Windows inside `scripts/build-lean-kernel.sh`, and add
  `scripts/verify_lean_kernel_vectors.py` to check 22 protocol vectors.
- Replace `-Dformal-kernel-sha256` / `-Dproject-kernel-sha256` with a single
  `-Dlean-kernel-sha256` build option and `build/agentcore.zig`
  `lean_kernel_sha256` field; migrate runtime and test env variables to
  `METACODES_LEAN_KERNEL_{PATH,SHA256,TIMEOUT_MS}` and
  `METACODES_TEST_LEAN_KERNEL_{PATH,SHA256}`. The legacy kernel env
  variables never name the kernel any more: a legacy variable with a value is
  ignored with a one-time warning that names it and points to
  `METACODES_LEAN_KERNEL_*`. `doctor` keeps both `formal_kernel` and
  `project_kernel` checks pointing at the single binary and digest.
- Protect Windows upgrades in `install.zig` by running `removeDropped` before
  overwriting `manifest.json` and renaming locked dropped files to
  `<path>.<pid>.old` for cleanup by `update.zig`.
