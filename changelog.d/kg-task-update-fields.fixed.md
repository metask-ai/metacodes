- `TaskUpdate` on a persistent (`kg-*`) task now applies `subject`,
  `description`, `activeForm`, `addBlocks` and `addBlockedBy`. They were
  silently dropped when sent with a `status` and rejected without one. A bad,
  missing, self or circular dependency is an error and leaves the task status
  unchanged; a closed task refuses these fields; `owner` is reported as not
  applied, because claiming the task sets it. On Windows
  the TinyKG service cannot rewrite stored text, so changing `subject` or
  `description` there fails with `KgUpdateFailed` and leaves the task as it
  was.
