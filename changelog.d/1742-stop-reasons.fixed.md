- **A refused, filtered or otherwise abnormally stopped answer is no longer
  shown as a finished one:** when the provider ends a response with a refusal, a
  safety or content filter, a paused turn, a full context window, a malformed
  tool call or a cancellation, the turn now ends with an error. The screen shows
  `API request failed; the turn stopped.` and under it the provider's own
  explanation, or `The model stopped before completing an answer (<code>).` with
  the provider's stop code, such as `refusal` or `SAFETY`. It used to show an
  empty or half answer and nothing else. Text already on the screen stays there
  but is not kept in the conversation, and none of the answer's tool calls is
  committed. This covers Anthropic Messages, OpenAI Chat Completions and
  Responses, Gemini and Bedrock Converse
  ([#1731](https://github.com/metask-ai/metacodes/issues/1731),
  [#1742](https://github.com/metask-ai/metacodes/pull/1742)).
- **Scripts that use `-p` see these stops as API errors:** the exit code is 1
  instead of 0, and the `--json` result says `"stop_reason":"api_error"` instead
  of `"end_turn"`. Text that arrived before the stop is still written to stdout,
  with `"text_kind":"partial"` under `--json` (#1742).
- The refusal text OpenAI sends in its dedicated refusal fields, which used to be
  dropped, is shown as that explanation (#1742).
- **Gemini usage now counts thinking tokens and tool-use prompt tokens**, so the
  usage and cost shown for Gemini are higher than before. They used to be
  under-counted (#1742).
- **A stream chunk that carries reasoning, text and tool calls together no
  longer loses any of them** on OpenAI-compatible endpoints and Gemini. Gemini's
  thought parts are shown as thinking instead of as part of the answer, and an
  argument called `name` no longer replaces the tool's name (#1742).
- DeepSeek and Kimi no longer reject the next request after a tool call that came
  without reasoning (#1742).
- After compaction, requests start with a user message, which Anthropic and
  Bedrock require (#1742).
