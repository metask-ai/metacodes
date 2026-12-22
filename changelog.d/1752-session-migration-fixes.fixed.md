- Session migration no longer creates an empty shared session directory for a
  session it skipped (for example one still open in another process), and a
  directory an earlier build left without `meta.json` or `transcript.jsonl` is
  rebuilt at the next start or on resume, so the session opens with its full
  history instead of failing.
- Deleting a session that was migrated now also removes its original under
  `~/.metacodes/projects`, so it no longer reappears in the list or comes back
  at the next start. When the original cannot be removed, a deletion marker
  keeps it hidden and the caller is told where the original remains.
- Turns an older metacodes adds to a session after it moved are picked up at
  the next start when the shared copy has not changed since; when both copies
  changed, neither is touched and one note names the older copy's location.
- Sessions that cannot be moved (symbolic links, hard-linked files, folders
  without session files) are summed up in one note with their count and
  reasons, shown once, instead of being skipped silently.
- `METASK_HOME` now migrates and merges sessions from the state root like the
  default shared root; only an explicit `--state-dir` or `METACODES_HOME`
  keeps sessions where they are.
- Migration clones files copy-on-write where the filesystem allows, shows
  `Moving saved sessions… n/m` on stderr when it takes more than about a
  second, and records completion so later starts skip the full rescan until
  the legacy sessions change.
