- Node: `Runtime.create()`, `runtime.listSessionsAsync()`,
  `runtime.resolveSessionIdAsync()`, and `runtime.migrateSessionsAsync()` run
  runtime startup and saved-session listing, resolution, and migration on a
  worker thread so they do not block the JavaScript main thread, preserving
  structured `error.refusal` payloads and refusing `runtime.close()` with
  `BUSY` while an async call is active. No C ABI change.
