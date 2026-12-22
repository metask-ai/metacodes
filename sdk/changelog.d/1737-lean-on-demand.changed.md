- A Session that enforces project rules (`RUN_CONTROL_ENFORCE_PROJECT_RULES`)
  in a workspace whose project rules are active now makes sure the Lean kernel
  is installed: opening the Session starts a silent background download when
  the kernel is missing, and a Run waits for it at most 60 seconds. When the
  kernel cannot be made ready (`lean_kernel.auto_download` is `false` or
  `METACODES_LEAN_KERNEL_AUTO_DOWNLOAD=0`, the download fails, times out or is
  cancelled, or the build pins no Lean archive), the Run fails with
  `STATUS_CORE_ERROR` and an error text that names `metacodes lean install`;
  it never runs without the rules. A workspace without active project rules
  makes no request. No ABI layout changes.
