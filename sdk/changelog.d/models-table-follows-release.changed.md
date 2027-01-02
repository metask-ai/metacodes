- **Built-in context window table follows upgrades (`models.toml`).**
  `AgentRuntime` no longer writes `<state root>/models.toml` on a fresh state
  root. Unmodified stock `models.toml` files from earlier releases use the
  current built-in table in memory without modifying disk, read failures fall
  back in memory without truncating the file, and `extends = "builtin"` checks
  user overrides before the current built-in table.
