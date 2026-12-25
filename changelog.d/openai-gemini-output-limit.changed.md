- **`--max-tokens` and the run policy's `request_overrides.max_tokens` now
  reach OpenAI-wire and Gemini routes that declare their vendor dialect:** the
  request carries the vendor's documented field (`max_completion_tokens`,
  `max_tokens`, `max_output_tokens` or `maxOutputTokens`), and request
  budgets count the same number. Local compaction reserves it too, up to half
  of a window that no Host declared, so a limit as large as an understated
  window does not stop the session. They were silently
  ignored there before. Without such a limit no request changes, and the
  4096 / 8192 defaults and Host-declared limits are never sent. Routes that
  declare no dialect, the Metask gateway's chat route and the ChatGPT sign-in
  still send none
  ([#1741](https://github.com/metask-ai/metacodes/issues/1741)).
