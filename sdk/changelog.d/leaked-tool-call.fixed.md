- A tool call written as text into reasoning (for any model, with no answer
  text and no real tool call) no longer ends the Run with `STOP_END_TURN` and
  an empty answer: a complete call to an offered tool is dispatched like any
  other, permission requests included, and an incomplete one is asked for
  again, with the fourth in a row stopping the Run with `STOP_API_ERROR` and
  `model_error` code `malformed_tool_call`. For DeepSeek models (the model name
  contains `deepseek` in any letter case, or the endpoint is DeepSeek's), a
  tool call written as text at the end of the answer (with no real tool call)
  is handled the same way instead of ending the Run with `STOP_END_TURN`;
  examples, code blocks (including indented code lines and longer code fences),
  list items, block quotes, answers quoting or explaining the syntax, and text
  that only ends a sentence with a closing `calls` or `invoke` tag end the Run
  as ordinary text, and any other model's answer is left untouched and ends the
  Run as ordinary text. The resend count and the output-limit continuation
  count do not reset each other; both reset only after a reply that is neither
  incomplete nor cut off at the output limit, and a reply whose call was
  recovered from text leaves both where they were. Text events already
  delivered are not withdrawn. No C layout, status code or ABI revision change.
