- Node: `session.abort()` and a stream's `abort()` end a Run whose tool handler
  or `onUiRequest` handler has not answered. Before, such a Run went on until
  the handler settled, and `close()` and `closeAsync()` returned `BUSY` for as
  long. A waiting tool call now fails with a text that says its outcome is
  unknown and its effects may have happened, a waiting prompt is cancelled, and
  a handler that has not been called yet is not called. What a handler returns
  or throws after the abort is ignored. A background sub-agent's tool calls keep
  waiting. No ABI change.
