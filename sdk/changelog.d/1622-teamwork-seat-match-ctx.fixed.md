- Teamwork seats and the completion auditor now evaluate explicit path rules and
  file-target grants against each seat's own worktree `cwd` (and never against
  the parent Session's live mutable `match_ctx` or `workingRoot`), never inherit
  a lead Session's `additional_dirs`, never stage root-Run provenance receipts,
  and never prompt interactive Host UI. Live fallback `match_ctx` reads use the
  atomic `workingRoot()` snapshot with `additional_dirs` cleared to prevent torn
  slices and dangling pointers across concurrent `EnterWorktree`/`ExitWorktree`
  and `set_additional_directories` calls (#1622).
