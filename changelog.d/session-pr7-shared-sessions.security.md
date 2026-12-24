- The model's file tools can no longer change any file MetaCodes keeps in a
  saved session's directory, whatever the permission mode: besides
  `meta.json` and `session.lock`, that is now the conversation itself
  (`transcript.jsonl`), the tool journal, checkpoints, the goal, the other state
  files beside them, their temporary and backup copies, and everything under
  `tool-results/`. Reading them works as before. The earlier sessions directory
  and the shared one have the same write protection, the records MetaCodes keeps
  beside the sessions included.
