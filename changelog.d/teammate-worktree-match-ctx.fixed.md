- **A process teammate works from its worktree after it moves there:** with
  `--teammate-mode process`, permission checks after the teammate enters its
  worktree use the worktree as the working directory and project root, so
  `acceptEdits` accepts edits inside the worktree and `permissions` rules
  written relative to the working directory (`./path`) or the project root
  (`/path`) apply to it. The teammate's system prompt names the worktree as
  its working directory, and the directory strings it replaced stay valid
  until the session ends instead of being freed while still in use.
