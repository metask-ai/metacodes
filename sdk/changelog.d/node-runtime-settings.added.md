- Node: `new Runtime()` takes `settings` with `stateDir`, `sessionsDir`,
  `logLevel`, `logModules`, `logFile` and `logStderr`, the process-wide settings
  of `RuntimeSettingsV1`. Before, only the environment could name the state
  directory or the log. `sessionsDir` beside `settings` still works.
