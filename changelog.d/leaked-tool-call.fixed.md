- A tool call that DeepSeek writes into its reasoning no longer ends the run as
  an empty reply. A complete call is run through the normal permission checks;
  an incomplete one is asked for again, up to three times in a row, after which
  the run stops with a `malformed_tool_call` error.
