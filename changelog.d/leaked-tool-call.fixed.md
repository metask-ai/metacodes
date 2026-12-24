- For DeepSeek models (the model name contains `deepseek`, or the endpoint is
  DeepSeek's), a tool call written as text into reasoning or at the end of the
  answer no longer ends the run as an empty or plain reply: a complete call
  runs through the normal permission checks, and an incomplete one is asked for
  again, stopping on the fourth in a row (up to three retries) with a
  `malformed_tool_call` error. The incomplete written-call count and the
  output-limit truncation count do not reset each other; both reset only after
  a reply that is neither, and a reply whose call was recovered from text
  leaves both where they were. Examples, code blocks (including indented code
  lines and longer code fences), list items, block quotes, answers that quote
  or explain the syntax, text that only ends a sentence with a closing `calls`
  or `invoke` tag, and text from any other model are left as ordinary text.
