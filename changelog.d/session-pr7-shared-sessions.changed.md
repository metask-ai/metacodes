- Zig source API: `transcript.Writer.initWithHolder` and
  `openExistingWithHolder` are now `initWithLock` and `openExistingAcquiring`,
  which take `session_lock.AcquireOptions` instead of an optional `LockHolder`
  pointer (set its `holder_out`). `session_lock.AcquireError`,
  `transcript.MetaMutationError` and `transcript.DeleteError` gained
  `HandoffInProgress`, and `DeleteError` also `ContentChanged` and `NoSpace`;
  `transcript.Writer.init` and `initWithLock` can return `StillMarkedDeleted`.
  An exhaustive `switch` over them needs the new cases.
