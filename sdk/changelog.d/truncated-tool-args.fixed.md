- A tool call whose arguments the provider cut at the output token limit is not
  dispatched any more (#1745). The model gets the recoverable tool error
  `invalid_args` (`detail` starts with `ToolArgumentsTruncated`); complete calls
  of the same turn, and calls of turns that ended normally, run as before. After
  four such turns in a row the Run stops with `STOP_API_ERROR` and a
  `model_error` of category `output_limit` that names the tool calls; before, it
  went on to the turn limit. No C layout, status code, category or ABI revision
  change.
- A context limit learned from a request with a large
  `request_overrides.max_tokens` follows the current value instead of staying
  (#1749), so lowering or clearing it gives the input its room back.
- A `request_overrides.max_tokens` as large as the model's window, or larger
  than the model allows, is sent as given instead of failing every Run locally,
  so `model_error` carries the provider's own message. Once the provider has
  refused a limit for filling the window, later Runs with the same limit stop
  with a `context_window` `model_error` that names the output limit, and the
  Conversation is not compacted.
