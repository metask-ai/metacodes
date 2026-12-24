- Rebuild against the revision 39 headers or bindings. `sync_gate_code` occupies
  offset 84 of `SessionCreateConfigV1` and offset 44 (formerly `reserved1`) of
  `SessionInitializeConfigV1`; zero keeps the earlier behaviour.
- When `initialize` returns `CHECKPOINT_SUPERSEDED`, open the conversation with
  `saved_session_id`. Checkpoints exported by prior releases (revision 35 and
  earlier) carry no content id, so this is the normal way back for them once
  the conversation is on disk.
- Full-state checkpoints of saved sessions use compatibility marker 12.
  Libraries from prior releases (revision 35 and earlier) refuse them as
  `CHECKPOINT_INCOMPATIBLE`; going back to an earlier library needs the
  conversation on disk.
- Before you restore a checkpoint of a saved session that carries no content id
  or `none`, ask `transcript->session_occupancy` whether the session was
  deleted, and do not restore it when `deleted` is true: the restore would write
  the deleted conversation back for every application that shares the sessions
  root.
- `transcript_error_code` can now be set with
  `METASK_AGENTCORE_TRANSCRIPT_OUTCOME_WRITTEN` too. The turn is saved then, and
  only the session's title and other details are not up to date yet. Do not tell
  the user that it was not saved, and do not treat the pair as a broken library.
- Treat `SESSION_HANDOFF_IN_PROGRESS` (37), and any status the Host does not
  know, like a session that is in use: show it, do not retry the write.
