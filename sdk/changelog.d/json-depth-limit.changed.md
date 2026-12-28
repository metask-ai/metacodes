- **`request_json` and UI answers nested more than 100 levels deep are
  refused:** an AgentCore Host request whose JSON nests arrays and objects more
  than 100 levels deep is answered `STATUS_INVALID_ARGUMENT`, and a Host answer
  to a UI request that deep is read as unreadable. Before, a value deeper than
  256 levels could abort the process. Tool calls whose arguments nest that deep
  now end with an `ArgumentsTooDeep` tool error instead of running.
