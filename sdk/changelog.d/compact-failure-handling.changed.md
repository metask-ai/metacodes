- **`session_compact` no longer replaces the Conversation when it cannot make
  the summary, and says why:** a failed summary request, an answer with no
  text, or a refusal (stop reason `refusal` or `content_filtered`) used to
  return `COMPACT_DEGRADED` after dropping the older messages without a
  summary. It now returns `STATUS_OK` with `COMPACT_ABORTED` and changes
  nothing: the Conversation, the saved transcript and the compact boundary
  stay as they were, and `CompactResultV1` still reports the usage the failed
  request consumed. A durable budget refusal, already `STATUS_OK` with
  `COMPACT_ABORTED`, keeps that code. In these cases the diagnostic is written
  even though the status is `STATUS_OK`: it names the cause, never carries
  Conversation text or a credential, and is empty only for a Host cancel
  through `abort_compact`. A Host releases it whatever the status. A manual
  compact no longer returns `COMPACT_DEGRADED`; an automatic compaction that
  falls back to the degraded replacement now also sends one `notification`
  event saying so
  ([doc/AGENTCORE_BINARY_ABI.md](../doc/AGENTCORE_BINARY_ABI.md#manual-compact)).
