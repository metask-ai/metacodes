- More of the stop codes that end an answer early are recognized: Bedrock's
  `malformed_tool_use` and `malformed_model_output`, Mistral's `model_length`,
  GLM's `sensitive`, and Gemini's `MALFORMED_RESPONSE`,
  `MISSING_THOUGHT_SIGNATURE`, `ESCALATION`,
  `PUP_LIMITED_DISABLED`, `IMAGE_PROHIBITED_CONTENT`, `IMAGE_RECITATION`,
  `IMAGE_OTHER` and `NO_IMAGE`. They used to pass for a finished answer.
- The explanation Anthropic (`stop_details.explanation`) or Gemini
  (`finishMessage`, `blockReasonMessage`) sends with a refused or filtered
  answer is shown with the failure.
- **A tool call with broken arguments is no longer repaired and run after a stop
  reason metacodes does not know:** the run stops instead. Calls the provider
  finished normally are still repaired as before.
- Chat endpoints that finish with `insufficient_system_resource`, `aborted`,
  `error` or GLM's `network_error` now count as a provider failure inside the
  stream instead of as a finished answer. The first is retried like an
  overloaded service, the others where any failed stream is, as with `-p`.
- The compaction summary is separated from the prompt that follows it, a restored
  session sends it as a user message too, and a summary cut at the output token
  limit is kept with a note instead of being dropped.
- `WebSearch` reports a search the service refused or stopped early as
  incomplete instead of "No search results found".
- **Emoji and other characters split between two stream chunks arrive whole**
  instead of as replacement characters, in answers, thinking and the arguments
  of tool calls such as `Write`, on Anthropic Messages, OpenAI Chat Completions
  and Responses, and Gemini (#1741).
- Gemini responses with a single stream line over 8 KB, such as a large file
  passed to `Write`, no longer fail with `StreamTooLong` (#1741).
- Stream events written over several `data:` lines are read on all three
  interfaces, and an event cut off at the end of the stream counts as an
  interrupted answer (#1741).
- A tool call still incomplete when the answer is refused or filtered is no
  longer started, and such a refusal is no longer reported as an interrupted
  stream (#1741).
- A chat endpoint that streams `message` instead of `delta` shows its answer
  again (#1741).
- On Anthropic Messages, a `"stop_reason": null` sent in the middle of an answer
  no longer counts as its end, so a stream that breaks off after it is an
  interrupted answer (#1741).
