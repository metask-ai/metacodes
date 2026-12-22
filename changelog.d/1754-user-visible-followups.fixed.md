- **A provider endpoint with a query string, such as `?api-version=...`,
  reaches the right path:** the route suffix (`/chat/completions`,
  `/responses`, `/v1/messages`) now goes before the query and fragment instead
  of after them, and `--openai-protocol` moves such an endpoint to the other
  OpenAI path while keeping its query. Addresses without a query are built as
  before.
- **`--verbose` and the route log name the protocol the request uses:** after
  `--openai-protocol` moves a route to the other OpenAI wire, they show that
  wire instead of the offer's own.
- **An empty `METACODES_CONFIG_FILE` is the same as not setting it:** the
  `config.json` in the state root is used, as with the other path variables,
  and the variable is read as UTF-16 on Windows.
- **A Tab in the TUI input box is visible:** it is drawn four columns wide, the
  cursor and line wrapping count those columns, and the draft and a mouse
  selection over it still hold the Tab itself.
- **The Rust TUI's terminal title drops U+FFFD,** as the session title
  sanitizer already did; the shared sanitize vectors cover it.
