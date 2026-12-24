- Opening a saved session (`saved_session_id`) that another process is still
  moving to the shared sessions directory no longer continues it in the legacy
  directory. The call waits up to 2 seconds and then returns
  `METASK_AGENTCORE_STATUS_BUSY` with a message to show; nothing is written and
  the call can be repeated. The ABI revision does not change.
