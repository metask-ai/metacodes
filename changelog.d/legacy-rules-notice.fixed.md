- **The interactive interface says when it does not enforce rules in
  `config.json`:** `deny` and `ask` rules in the older `permission_rules` array
  are enforced by `metacodes -p` and are not enforced by the interactive
  interface. It warns at startup, on stderr when input is piped or
  `TERM=dumb`, with the number of rules, the file and how to rewrite them as
  `permissions` in `~/.claude/settings.json`, and `/permissions` marks each of
  them `not enforced here`.
