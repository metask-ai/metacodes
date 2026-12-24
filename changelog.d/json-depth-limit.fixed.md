- **JSON nested more than 100 levels deep no longer aborts the process:** a
  tool call whose arguments nest that deep, including arguments a PreToolUse
  hook rewrites, gets an `ArgumentsTooDeep` tool error and the session goes on.
  Settings files, `config.json`, Host requests through the AgentCore ABI and
  the daemon's request bodies that deep are refused the way a malformed
  document is. An imported session keeps its records, with any value that deep
  replaced by an empty object or empty text, and a saved session that already
  holds such a tool call opens and continues unchanged.
