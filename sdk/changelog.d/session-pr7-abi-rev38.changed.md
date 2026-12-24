- Bumped AgentCore Binary ABI from revision 37 to revision 38, an
  intermediate step (this release has revision 39): the Runtime, Transcript and Session
  Control tables are 48, 104 and 192 bytes.
- `session_control->initialize` with `restore_transcript = 1` compares the
  content id the checkpoint carries with the saved conversation. Anything
  written elsewhere since, including a rewind, and a conversation that was
  deleted, is `CHECKPOINT_SUPERSEDED`; so is a checkpoint without an id when a
  conversation is on disk. A turn or compaction the Host itself failed to save
  comes back from the checkpoint.
- Opening, renaming, archiving and deleting a saved session wait up to 200 ms
  for its lock, and the diagnostic for a session in use names the application.
- `session->destroy` saves a turn once more when the last attempt failed.
- `runtime->destroy` returns `BUSY` while `transcript->import_session` runs on
  another thread; destroy the Runtime once it has returned. `import_session`
  now uses the Runtime it is given, where it only refused a null one before: a
  Runtime that is being destroyed is `INVALID_STATE`, and a handle that was
  destroyed may no longer be passed.
- `transcript->delete_session` always leaves a marker under
  `<sessions root>/.deleted-sessions/`, so a legacy original in the state root of
  another Host does not bring the session back. It deletes nothing when the
  marker cannot be written.
