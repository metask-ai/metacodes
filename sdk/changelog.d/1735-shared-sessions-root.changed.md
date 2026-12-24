- A Runtime that names no saved-session root (no `RuntimeSettingsV1.sessions_dir`,
  `METACODES_SESSIONS_DIR`, `METASK_HOME`, `RuntimeSettingsV1.state_dir` or
  `METACODES_HOME`) now saves sessions under `~/.metask/sessions`
  (`%USERPROFILE%\.metask\sessions` on Windows) instead of under the resolved
  state root (`~/.metacodes` or an install's state root). A Host that passes
  `state_dir`, or runs with `METACODES_HOME` set, keeps its sessions there as
  before. The first `runtime_create` under the new root copies the sessions
  from `<state root>/projects/` into it and leaves the originals in place; the
  `transcript` calls also find a session that has not been copied yet, and
  restoring such a session copies it before the first write. Opening a
  `saved_session_id` while another process is moving sessions waits up to 2
  seconds and then returns `METASK_AGENTCORE_STATUS_BUSY` with a displayable
  message, writing nothing so the call can be repeated. After taking the
  migration lock, `runtime->create` verifies write access by creating and
  removing `<sessions root>/projects/.migration-probe`; when
  `~/.metask/sessions` cannot be written or cannot hold sessions, the Runtime
  logs one warning and keeps saving under the state root. Sessions saved for a
  `cwd` spelled through a symbolic link, or with backslashes on Windows, are
  still listed and resumed under the canonical directory. No ABI layout changes
  ([doc/SAVED_SESSION_CONTRACT.md](../doc/SAVED_SESSION_CONTRACT.md)).
