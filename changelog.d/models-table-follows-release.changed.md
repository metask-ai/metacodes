- **Built-in context window table follows upgrades (`models.toml`).**
  Fresh installs now read the built-in model context window table in memory
  without writing `<state root>/models.toml`. Unmodified stock `models.toml`
  files from earlier releases use the current built-in table in memory without
  modifying the file on disk. Hand-edited, empty, or unknown legacy files keep
  their replace-all behavior and emit a one-time migration notice. Adding
  `extends = "builtin"` above `[models]` checks user overrides first and falls
  back to the current built-in table (use `extends = "none"` to keep a
  standalone table without the notice). Read failures fall back to the built-in
  table in memory without modifying or truncating the file.
