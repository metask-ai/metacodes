- **TUI prompt history recall no longer gets hijacked by autocomplete menus or
  stuck on soft-wrapped lines, and persists prompts incrementally:** recalling a
  slash command (such as `/model`) or `@path` prompt via `↑`/`↓` keeps the entry
  in history while suppressing its autocomplete popup until the user edits the
  draft, restoring any stashed draft dismissal on `↓`. Stepping through history
  now moves one entry per `↑`/`↓` press across multi-line and soft-wrapped CJK
  prompts until cursor movement or editing exits browsing mode. Queued mid-run
  prompts are recorded in history once when submitted (without duplicates on
  adoption or merged entries on run end), resumed sessions seed empty history
  from replayed user prompts, and the interactive TUI persists history
  incrementally via atomic rename.
