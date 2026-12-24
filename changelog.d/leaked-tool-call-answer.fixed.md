- A tool call that DeepSeek writes into its answer as text is handled like one
  written into its reasoning: a complete call at the end of the answer is run
  through the normal permission checks, and an incomplete one is asked for again.
  An answer that quotes or explains the syntax is left as it is.
