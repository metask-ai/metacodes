- `runtime->create` falls back to the state root, with the same warning, when
  the default shared sessions root still holds a `.migration.lock` from an
  earlier run but has no room for sessions (read-only, with no writable
  `projects` folder). Before, the runtime kept that root and creating a
  persisted Session then failed with `MkdirFailed`. After taking the
  migration lock, the runtime now creates and removes
  `<sessions root>/projects/.migration-probe` to check it can hold sessions.
