- Bundle the single stripped `libexec/metacodes/metacodes-lean-kernel[.exe]`
  binary and its `.provenance.json` / `.build-receipt.json` sidecars in
  AgentCore bundles (`-Dlean-kernel-sha256`, `Inputs.lean_kernel_sha256`),
  replacing the separate formal and project kernel binaries and pin options.
