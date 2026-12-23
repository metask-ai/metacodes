- **A background subagent or in-process teammate no longer writes one checkout's
  file into another after the main loop enters or leaves a worktree:** in
  `metacodes -p`, a subagent started before `EnterWorktree` (or inside a
  worktree before `ExitWorktree`) read a relative path from the new process
  directory but wrote it in the directory it was started in, so `Edit` could
  replace a file in the original checkout with the worktree's copy. `Read`,
  `Edit`, `Write`, `NotebookEdit` and `ApplyPatch` now read and write a relative
  path in the same directory, the one the agent was started in, and `Glob` and
  `Grep` search there too (`-p` offers them only when the Bash tool is
  PowerShell or cmd and ripgrep is available, that is, on Windows). Before it
  writes, `Edit` also checks that the file is still the one it read, by file
  ID or, on volumes without file IDs (exFAT, FAT32, some network shares), by
  the file's physical path, and refuses when they differ or the file is gone.
- **`CodeMap` and `FindSymbol` read and search the Session's working directory:**
  when the host process runs in another directory (an embedding Host, or the
  terminal interface after `EnterWorktree`), a relative path, a `CodeMap` glob
  and `FindSymbol`'s default search were resolved against the host's directory,
  so they missed the workspace's files or scanned files outside it.
