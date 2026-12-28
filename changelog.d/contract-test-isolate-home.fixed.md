- `zig build test:contract` no longer migrates saved sessions in the home
  directory of the person running it, and the session, runner, CLI and
  integration test targets no longer read or write `~/.metacodes` there. Each
  of these test processes now gets a home directory of its own under the build
  cache. `METASK_HOME` and `METACODES_SESSIONS_DIR` set in the shell no longer
  reach these or the AgentCore test processes.
