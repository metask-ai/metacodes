- More provider stop identifiers end a Run with `STOP_API_ERROR` and `model_error`
  instead of `STOP_END_TURN`; "Why a model turn failed" in `doc/API.md` lists
  them. `message` now also carries Anthropic's `stop_details.explanation` and
  Gemini's `finishMessage` or `blockReasonMessage`. An identifier AgentCore does
  not recognize still counts as a finished answer, unless a tool call's
  arguments are not valid JSON: that Run stops with `malformed_tool_call` and
  runs no tool.
- A Chat Completions endpoint that finishes with `insufficient_system_resource`,
  `aborted`, `network_error` or `error` is a failure inside the stream with that
  `code`, under the usual retry rules, instead of a finished answer.
- The compaction summary is separated from the prompt that follows it. A Session
  restored from a checkpoint taken after compaction sends the same leading user
  message as the live one; before, its first message was an assistant message.
  The checkpoint format is unchanged, and checkpoints written by earlier versions
  restore the same way.
- `text_chunk`, `thinking_chunk` and tool arguments no longer carry replacement
  characters where a provider split a character between two stream chunks, and
  Gemini lines over 8 KB and events over several `data:` lines are read (#1741).
- Signed and redacted thinking on Anthropic Messages and `reasoning_details` on
  OpenRouter go back to the provider on later turns, a restored Session
  included. They are stored as opaque reasoning items in transcripts and
  checkpoints and are never delivered as text (#1740).
