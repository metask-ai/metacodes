- **A refused, filtered or otherwise abnormally stopped answer is no longer
  shown as a finished one:** when the provider ends a response with a refusal, a
  safety or content filter, a paused turn, a full context window, a malformed
  tool call or output, or a cancellation, the run now ends as a model failure
  that names the provider's own stop code. The fragment is not kept in the
  conversation and none of its tool calls is committed. This covers Anthropic
  Messages, OpenAI Chat Completions and Responses, Gemini and Bedrock Converse
  ([#1731](https://github.com/metask-ai/metacodes/issues/1731),
  [#1742](https://github.com/metask-ai/metacodes/pull/1742)).
- The provider's explanation of a refusal is shown with that failure: the text
  OpenAI sends in its refusal fields, which used to be dropped, Anthropic's
  `stop_details.explanation`, and Gemini's `finishMessage` and
  `blockReasonMessage`.
- **A tool call with broken arguments is no longer repaired and run after a stop
  reason metacodes does not know:** the run stops instead. Calls the provider
  finished normally are still repaired as before.
- Chat endpoints that finish with `insufficient_system_resource`, `aborted` or
  `error` now count as a provider failure inside the stream, which is retried
  where a dropped stream is, instead of as a finished answer.
- **A stream chunk that carries reasoning, text and tool calls together no
  longer loses any of them** on OpenAI-compatible endpoints and Gemini. Gemini's
  thought parts are shown as thinking instead of as part of the answer, and an
  argument called `name` no longer replaces the tool's name (#1742).
- Gemini usage now counts thinking tokens and tool-use prompt tokens, and
  DeepSeek and Kimi no longer reject the next request after a tool call that
  came without reasoning (#1742).
- After compaction, requests always start with a user message, the summary is
  separated from the next prompt, and a compaction summary cut at the output
  token limit is kept with a note instead of being dropped (#1742).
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
- PLACEHOLDER for the output token limit of #1741 (replace this item when the phase-two branches are combined).
