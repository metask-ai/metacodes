- AgentCore restore (`saved_session_id`), `transcript->read_messages` and
  `transcript->import_session` read a saved session whose single message is
  longer than 16 MiB, up to the 128 MiB a saved session can hold, and a
  string inside it that passes 4 MiB once escaped. Before, restore and
  `read_messages` failed on such a session with `TranscriptLineTooLarge`, or
  with `ValueTooLong` on a tool result holding an image of more than about
  3 MiB that the model read; `import_session` refused it as
  `session_too_large`. One string is still bounded by the 16 MiB a Session
  checkpoint holds: restore refuses a saved session with a longer one with
  `STATUS_RESOURCE_LIMIT` and leaves it unchanged, and `import_session`
  refuses another tool's session with one as `session_too_large`, as before.
  Not an ABI change: the request and response shapes and the ABI revision are
  unchanged, and a Host needs no migration. Hosts built on an earlier
  AgentCore still refuse these sessions.
