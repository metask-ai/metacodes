- A tool call that the model writes into its reasoning, with no text and no real
  tool call, no longer ends the Run with `STOP_END_TURN` and an empty answer. A
  complete call to an offered tool is dispatched like any other, permission
  requests included. An incomplete one is asked for again; the fourth in a row
  stops the Run with `STOP_API_ERROR` and `model_error` code
  `malformed_tool_call`. No C layout, status code or ABI revision change.
