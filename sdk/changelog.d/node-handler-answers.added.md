- Node: a tool handler can throw `ToolError` to give the model its text without
  the `Name: ` prefix of an ordinary error.
- Node: `onUiRequest` can return `UI_CANCELLED` or `UI_UNRENDERABLE`, and the
  model is told that the prompt was cancelled or could not be shown.
- Node: a tool handler's `context.signal` and a prompt's `request.signal` abort
  when the call stops waiting for an answer: its Run was aborted, or, for a
  background sub-agent's call, the Session closed or its background work was
  stopped.
