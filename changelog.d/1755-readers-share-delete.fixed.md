- **Saving `config.json` on Windows no longer fails while something reads the
  file:** a provider change (`add_custom`, `remove_custom`, `set_default` and
  the other `config.json` writes) answered a core error when another thread or
  process was reading `config.json` at the moment the new file was renamed into
  place.
- **Other files that are saved by writing a temporary file and renaming it no
  longer block, or get blocked by, a reader on Windows:** the stored credential
  files (`auth.json`, API keys, OAuth and sign-in records), a session's
  `meta.json` and `transcript.jsonl`, the install manifest, the Lean `current`
  pointer, permission `settings.json` files and the MCP server configuration.
  Their readers now share delete access, so the replace goes through and a
  reader keeps the complete bytes it opened.
