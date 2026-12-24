- A tool call that the model writes into its answer as text, with no real tool
  call, no longer ends the Run with `STOP_END_TURN`. A complete call to an offered
  tool at the end of the answer is dispatched like any other, permission requests
  included; an incomplete one is asked for again under the same limit as a call
  written into the reasoning. Text events already delivered are not withdrawn. No
  C layout, status code or ABI revision change.
