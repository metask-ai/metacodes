- For DeepSeek models (the model name contains `deepseek`, or the endpoint is
  DeepSeek's), a tool call written as text into reasoning or at the end of the
  answer, with no real tool call, no longer ends the Run with `STOP_END_TURN`
  and an empty or plain answer. A complete call to an offered tool is
  dispatched like any other, permission requests included; an incomplete one is
  asked for again, and the fourth in a row stops the Run with `STOP_API_ERROR`
  and `model_error` code `malformed_tool_call`. The resend count and the
  output-limit continuation count reset only after a reply that is neither
  incomplete nor cut off at the output limit; a reply whose call was recovered
  from text leaves both where they were. Examples, code blocks (including
  indented code lines and longer code fences), list items, block quotes,
  answers quoting or explaining the syntax, text that only ends a sentence with
  a closing `calls` or `invoke` tag, and text from any other model end the Run
  as ordinary text. Text events already delivered are not withdrawn. No C
  layout, status code or ABI revision change.
