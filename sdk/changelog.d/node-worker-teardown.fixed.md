- Node: terminating a Worker aborts its active Runs and releases threads waiting
  for JavaScript handlers, including host tools, UI requests and MCP callbacks.
  The process and Sessions in other Workers remain usable. No ABI change.
