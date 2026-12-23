- With `RUN_CONTROL_ENFORCE_PROJECT_RULES`, a `context: fork` Skill a Host
  runs with `run_skill` now runs when the project has no active rules instead
  of failing with `ProjectRulesUnsupportedForIsolatedRun`. With active rules
  it still fails, and the error text names the rules directory; a location
  the rules lookup cannot check fails it with `ProjectRulesLookupUnavailable`
  and that path.
- On a Session that enforces project rules, `teamwork->prepare`, `interview`
  and `start` return `INVALID_STATE` while the project has active rules
  (`ProjectRulesUnsupportedForTeamwork` and the rules directory in the
  message) or while the rules lookup cannot check a location (the path in
  the message).
