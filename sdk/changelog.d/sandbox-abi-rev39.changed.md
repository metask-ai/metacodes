- Bumped AgentCore Binary ABI from revision 35 to revision 39
  (`METASK_AGENTCORE_ABI_REVISION == 39`): the Runtime, Transcript and Session
  Control tables grow to 48, 104 and 192 bytes (`describe_directories`,
  `rename_session`, `set_archived`, `migrate_sessions`, `import_progress`,
  `session_occupancy`, `request_handoff`, `handoff`),
  `SessionCreateConfigV1` grows to 88 bytes (`auto_title_code`,
  `sync_gate_code`), `SessionInitializeConfigV1` replaces its offset-44
  reserved word with `sync_gate_code`, `RunContextV1` stays 56 bytes with its
  trailing 16 bytes now `job_id`, and `SESSION_HANDOFF_IN_PROGRESS` (37) is
  added.
- In a Session with a sandboxed shell, `ApplyPatch`, the files a Skill
  includes and the Git commands behind worktrees and checks run inside the
  sandbox.
- In such a Session `CodeMap` and `FindSymbol` return a tool result with the
  code `capability_unsupported`, because language servers run outside the
  sandbox.
- The diagnostic of a Session whose sandboxed shell cannot start says what is
  missing and how to mend it.
