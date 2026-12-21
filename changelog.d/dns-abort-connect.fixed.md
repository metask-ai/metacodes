- **Aborting a run during a stalled DNS lookup or cancelable connection setup
  now stops immediately across every provider transport:** `OpenAIClient`,
  `GeminiClient`, and `BedrockClient` now wrap `platform.name_lookup.cancelable(io)`
  alongside the Anthropic `Client`, and all four provider clients plus
  `skills/sealed` open requests through `http_connection.openRequest`, which
  races request setup against the active `AbortSignal` and cleans up any late
  connection before returning `error.Aborted` without retrying or recording a
  spurious model error. `kg/transport` also wraps `platform.name_lookup.cancelable(io)`
  so its existing `postBeforeDeadline` abort/deadline race cancels stalled DNS
  (#1285, metask-ai/metawork#458).
