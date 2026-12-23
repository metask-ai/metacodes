- AgentCore restore (`saved_session_id`), `transcript->read_messages`,
  `transcript->list_sessions` and `transcript->import_session` read a saved
  session whose single message is longer than 16 MiB, up to the 128 MiB a
  saved session can hold, and a string inside a message as long as the
  message. Before, such a session failed with `TranscriptLineTooLarge`, and a
  tool result holding an image of more than about 3 MiB that the model read
  failed with `ValueTooLong`. `import_session` refuses `session_too_large`
  only past 128 MiB, no longer at 16 MiB per message. Not an ABI change: the
  request and response shapes and the ABI revision are unchanged, and a Host
  needs no migration. Hosts built on an earlier AgentCore still refuse these
  sessions.
