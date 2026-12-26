- Node: `runtime.session()` takes `savedSessionId` to open a saved session and go
  on with it under its own id, and `runtime.readMessages()` reads a saved
  session's messages. Before, `listSessions()` could name a session that
  nothing could open.
