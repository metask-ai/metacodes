- Node SDK: `Runtime.create()`, `runtime.listSessionsAsync()`,
  `runtime.resolveSessionIdAsync()`, and `runtime.migrateSessionsAsync()` run
  off the JavaScript main thread so first-run session migration and saved
  session queries do not block the host event loop (#1800).
