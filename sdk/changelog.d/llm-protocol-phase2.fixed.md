- A Run whose provider response ends abnormally (refusal, safety or content
  filter, paused turn, context window filled mid-answer, malformed tool call or
  output, or cancelled response) now stops with `STOP_API_ERROR` and one
  `model_error` event instead of `STOP_END_TURN` with the fragment marked
  `final` (#1731, #1742). `code` is the provider's own stop identifier,
  `message` its explanation when it sent one, `http_status` 200 and `retry`
  `not_retryable`. The fragment's output segment is `partial` and nothing of the
  response enters the Conversation, so the next Run does not carry it. See
  "Model failure detail" in `doc/AGENTCORE_BINARY_ABI.md`. No C layout, status
  code, category or ABI revision change.
- A stream chunk that carries reasoning, text and tool calls together delivers
  all of them on OpenAI-compatible routes and Gemini. Gemini thought parts
  arrive as `thinking_chunk` instead of `text_chunk`, and Gemini usage includes
  thinking tokens and tool-use prompt tokens (#1742).
- After compaction, the first message of every request is a user message that
  carries the summary, separated from the next prompt (#1742). A Session restored
  from a checkpoint taken after compaction sends that same message; before, its
  first message was an assistant message. The checkpoint format is unchanged,
  and checkpoints written by earlier versions restore the same way.
- `text_chunk`, `thinking_chunk` and tool arguments no longer carry replacement
  characters where a provider split a character between two stream chunks, and
  Gemini lines over 8 KB and events over several `data:` lines are read (#1741).
- Signed and redacted thinking on Anthropic Messages and `reasoning_details` on
  OpenRouter go back to the provider on later turns, a restored Session
  included. They are stored as opaque reasoning items in transcripts and
  checkpoints and are never delivered as text (#1740).
- PLACEHOLDER for the Host-visible part of the output token limit of #1741
  (replace this item when the phase-two branches are combined).
