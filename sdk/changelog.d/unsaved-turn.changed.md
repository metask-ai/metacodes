- `transcript_outcome_code` is `METASK_AGENTCORE_TRANSCRIPT_OUTCOME_WRITTEN`
  once the turn is in `transcript.jsonl`. When only `meta.json` could not be
  written, `transcript_error_code` names the reason; it was `FAILED` before,
  although the turn was kept.
