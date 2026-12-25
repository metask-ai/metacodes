- **A Run input that by itself does not fit the model's window is left out
  of the Conversation:** before any request, a Run whose input (with the
  system prompt and tools) reaches the model's local blocking limit returns
  `STATUS_OK` with `STOP_API_ERROR` and one `model_error` with `category`
  `context_window`, `retry` `not_retryable`, `http_status` null, `attempts` 0
  and `code` `message_exceeds_context_window`. The input does not enter the
  Conversation and is not saved: `RunResultV1.transcript_outcome_code` is
  `TRANSCRIPT_OUTCOME_NONE` and `transcript.jsonl` and `meta.json` are not
  written. A Host gives the text back to the user. Before, the input was kept,
  every later Run stopped on it, and it stayed in the saved session.
- When the Conversation already holds a user message after the last
  assistant reply that by itself does not fit (a session saved by an earlier
  release), a new Run's input is left out the same way with `code`
  `pending_message_exceeds_context_window`. That message stays; rewinding to
  the first user message after the last assistant reply
  (`rewind_to_user_message`) always removes it. The `message` names its
  position, as text only.
- `submit_input` refuses an input that by itself, or together with the inputs
  accepted and not yet adopted, does not fit one request with
  `STATUS_RESOURCE_LIMIT`. Nothing changes and the Run goes on.
  ([doc/AGENTCORE_BINARY_ABI.md](../doc/AGENTCORE_BINARY_ABI.md#automatic-compaction-inside-a-run)).
