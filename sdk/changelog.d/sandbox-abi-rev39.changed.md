- Bumped AgentCore Binary ABI from revision 38 to revision 39
  (`METASK_AGENTCORE_ABI_REVISION == 39`). No table, layout or status code
  changes.
- In a Session with a sandboxed shell, `ApplyPatch`, the files a Skill
  includes and the Git commands behind worktrees and checks run inside the
  sandbox.
- In such a Session `CodeMap` and `FindSymbol` return a tool result with the
  code `capability_unsupported`, because language servers run outside the
  sandbox.
- The diagnostic of a Session whose sandboxed shell cannot start says what is
  missing and how to mend it.
