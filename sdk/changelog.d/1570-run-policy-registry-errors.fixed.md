- `set_run_policy` now propagates sub-agent registry limit and override errors
  atomically instead of swallowing them: out-of-memory failures return
  `STATUS_OUT_OF_MEMORY` and calls changing `request_overrides` after
  `jobs->stop_all` closes the sub-agent registry return `STATUS_INVALID_STATE`,
  leaving both the Session policy and the sub-agent registry unchanged (#1570).
