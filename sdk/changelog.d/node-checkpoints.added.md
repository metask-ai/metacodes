- Node: `session.exportCheckpoint()` and `session.exportState()` return a session
  as bytes, and `runtime.restoreSession()` opens one from them, with the
  library's restore report as `session.restoreReport`.
