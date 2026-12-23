- A `context: fork` Skill you invoke in the interactive interface runs again
  when the project has no active project rules. It was refused with
  `ProjectRulesUnsupportedForIsolatedRun` on every saved session, whether or
  not the project had rules; 0.18.2 refused it the same way. With active rules
  it is still refused, and the message now names the rules directory; a
  location the rules lookup cannot check refuses it with that path.
- Teamwork (preview) refuses to prepare, interview or start while the project
  has active project rules, since its seats run outside the rules; the
  message names the rules directory, or the path the lookup could not check.
  This covers `/teamwork` in the interactive interface, and
  `metacodes teamwork run`, `resume` and `mcp`, which exit 1 before any model
  request; `resume` checks the saved run's repository as well as the current
  directory. `metacodes teamwork status` keeps working.
