- An interactive `metacodes` start no longer exits 2 with
  `RuntimeSettingsV1.sessions_dir differs from the sessions root this process
  already resolved` when `~/.metask/sessions` exists but cannot be written
  (read-only, owned by another user, or a `.migration.lock` that cannot be
  opened or locked). The terminal interface uses the sessions root the
  startup chose, shows the same `warning: shared sessions directory … is not
  writable; falling back to …` line in its transcript, and saves new sessions
  under the state root, where `/resume` finds them.
- A shared sessions root that keeps an old `.migration.lock` but has no room
  for sessions (read-only, with no writable `projects` folder) now falls back
  the same way, instead of starting and silently not saving the session.
