- **TUI prompt history recall no longer gets hijacked by autocomplete menus or
  stuck on soft-wrapped lines, and persists prompts incrementally:** recalling a
  slash command (such as `/model`) or `@path` prompt via `↑`/`↓` keeps the entry
  in history while suppressing its autocomplete popup until the user edits the
  draft, restoring any stashed draft dismissal on `↓`. Stepping through history
  now moves one entry per `↑`/`↓` press across multi-line and soft-wrapped CJK
  prompts until cursor movement or editing exits browsing mode. Queued mid-run
  prompts are recorded in history immediately, resumed sessions seed empty
  history from replayed user prompts, and both the full-screen TUI and line mode
  persist history incrementally to disk as entries are added.
- **Mid-run follow-up messages now queue on `Enter` with `Ctrl+Enter` to send
  immediately:** pressing `Enter` while a reply is streaming queues steerable
  follow-up prompts instead of steering right away, displaying each entry with a
  `Queued · ctrl+enter to send now` hint (or `Queued` behind a held command
  barrier such as `/compact`, and `Sending next turn…` once steered). Pressing
  `Ctrl+Enter` steers the next queued message (or submits and steers a non-empty
  draft in FIFO order) at the next turn boundary, and submits normally when idle.
