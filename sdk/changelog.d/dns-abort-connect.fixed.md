- Calling `session_abort` while a model request is blocked in DNS resolution or
  cancelable connection setup now ends the active Run promptly with
  `STOP_ABORTED` on all provider routes (Anthropic, OpenAI Chat Completions and
  Responses, Gemini, and Bedrock) without waiting for the OS resolver timeout,
  triggering retries, or poisoning the Session (#1285, metask-ai/metawork#458).
  No C layout, status code, or ABI revision change.
