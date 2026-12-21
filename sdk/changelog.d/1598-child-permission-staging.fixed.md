- Foreground sub-agent (`depth > 0`), speculative prefetch, and internal tool
  permission checks no longer stage receipts into the parent Run's
  `staged_permission_provenance`. This prevents Session poisoning
  (`STATUS_INTERNAL_ERROR`) when a foreground sub-agent reuses a parent
  `tool_call_id`, when a fork Skill spawns a foreground `Task` grandchild, when
  one assistant message calls an unoffered tool before `Read`, or when a stream
  aborts between a speculative prefetch check and admission. Host-answered
  foreground sub-agent prompts commit directly to `permission_audit` without
  staging, and `ownsPermissionStaging()` now returns `false` when no Run thread
  is active (#1598).
