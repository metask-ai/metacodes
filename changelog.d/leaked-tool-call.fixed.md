- A tool call written as text into reasoning (for any model, with no answer
  text and no real tool call) no longer ends the run as an empty reply: a
  complete call runs through the normal permission checks, and an incomplete
  one is asked for again, stopping on the fourth in a row (up to three retries)
  with a `malformed_tool_call` error. For DeepSeek models (the model name
  contains `deepseek` in any letter case, or the endpoint is DeepSeek's), a
  tool call written as text at the end of the answer (with no real tool call)
  is handled the same way; examples, code blocks (including indented code lines
  and longer code fences), list items, block quotes, answers that quote or
  explain the syntax, and text that only ends a sentence with a closing `calls`
  or `invoke` tag are left as ordinary text, and any other model's answer is
  left untouched as ordinary text. The incomplete written-call count and the
  output-limit truncation count do not reset each other; both reset only after
  a reply that is neither, and a reply whose call was recovered from text
  leaves both where they were.
