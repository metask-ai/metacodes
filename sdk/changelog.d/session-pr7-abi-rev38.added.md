- `transcript->session_occupancy` tells for up to 200 sessions who has them,
  whether the holder is busy, what changed, which application wrote last
  (`writer_product`) and whether a missing one was deleted (`deleted`), without
  reading a transcript or writing any file.
- `transcript->request_handoff` and `session_control->handoff` pass a saved
  session from one application to another while its holder is idle.
- `sync_gate_code` in `SessionCreateConfigV1` (offset 84) and
  `SessionInitializeConfigV1` (offset 44) opens a session that cannot change
  the conversation, and has written nothing to it, until the Host confirms with
  `handoff` `confirm_synced` the version it shows.
- `read_messages` and `describe` report a `content_id` that names the version of
  a conversation; `read_messages` accepts `include_image_data: false`.
- `runtime->describe_directories`, callable without a Runtime, names the shared
  sessions root, the one metacodes uses by default, and whether earlier
  sessions still wait to be moved. Its `metacodes_sessions_in_use` tells whether
  metacodes keeps its sessions in the configured directory or in its earlier
  one because the shared directory cannot be written.
- `transcript->import_session` with the source `metacodes` brings along the
  tool results the copied conversation refers to and reports in `tool_results`
  how many were copied, missing or failed, with the images an `image_ref` names
  counted apart in `images` when there are any; a full disk is
  `insufficient_space` and leaves no copy. `copy_id` and
  `transcript->import_progress`, an optional slot at the end of the Transcript
  table, tell another thread how far a copy is. `metask_agentcore_table_covers`
  checks an optional slot against the table's own size.
- `transcript->delete_session` takes an optional `expected_content_id` and
  refuses with `LOGICAL_SESSION_CONFLICT` (`content_changed`), changing nothing,
  when the conversation is no longer that version, or when a copy of it in the
  legacy state root is not the start of that version.
- Python and Node bindings: `delete_session` / `deleteSession`, and errors of
  the Transcript, rename and hand-over calls carry the refusal the library
  answered as `refusal`, so `content_changed` can be told from `session_open`.
  Python also has `import_session` and `import_progress`.
- `transcript->migrate_sessions` says in `outcome` whether it went through the
  whole source (`completed`), could not read part of it (`source_unreadable`),
  or moved nothing because another process was moving sessions
  (`lock_contended`) or the sessions root cannot be written
  (`target_unwritable`). A Host takes a value it does not know as not finished.
