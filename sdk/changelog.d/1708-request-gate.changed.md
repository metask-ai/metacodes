- Clarified the request-gate contract in `doc/AGENTCORE_BINARY_ABI.md` (#1568):
  each semantic provider request of a Run (and each compaction summary request)
  asks `on_request` / `requestGate` / `request_gate` once; its connection
  retries (including connect-phase HTTP 503/529 retries), token-refresh replay
  and `cache_control` fallback resend do not ask again, while same-turn
  re-issues that restart the request (compaction, context recovery,
  rejected-image, mid-stream (including overload) and stream-turn retries) do.
  Built-in `WebSearch` is the documented exception: it asks before every
  physical attempt, connection retries included (though a token-refresh replay
  or `cache_control` fallback within a single attempt still does not), and its
  bounds exclude server-injected search results and per-search charges. No
  runtime behavior changed.
