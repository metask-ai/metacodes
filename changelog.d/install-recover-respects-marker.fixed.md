- An install whose 0.17.0 or 0.18.0 installer moved its state to `~/.metacodes`
  and left the earlier copy in `<prefix>/state` no longer gets that copy back
  on every rerun of `install.sh` or `metacodes update`. Signing out, or
  deleting a key file, instructions or a session, used to be undone by the next
  install: `auth.json`, `.env`, `CLAUDE.md` and deleted sessions came back from
  `<prefix>/state`. The installer now recovers from there only once, as a start
  already did, and `metacodes logout` marks the earlier copy as handled, so a
  recovery that never finished cannot bring a sign-in back after a sign-out.
- `metacodes logout` names the earlier copy of the sign-in and keys that an
  older install left in `<prefix>/state`, so it can be deleted there; nothing
  there is deleted automatically.
- `metacodes update` without `--verbose` now prints the installer's line naming
  what it recovered from `<prefix>/state`, which it used to hide.
