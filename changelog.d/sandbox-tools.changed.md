- While the sandbox is on, ApplyPatch, the files a Skill includes, the Git
  commands behind worktrees, snapshots, checks and Teamwork, and the Git status
  a child agent starts with run inside it. They start no hook, filter or
  monitor the repository names, and leave out what `denyRead` covers.
- CodeMap and FindSymbol are refused while the sandbox is on, because language
  servers run outside it. Grep leaves out the definitions it otherwise adds,
  and edits carry no diagnostics.
- While the sandbox is on, `git` is not started from a directory sandboxed
  commands may write, and the error names the file when no other is left.
  Repositories with `--separate-git-dir` and submodules as the workspace are
  not supported for worktrees and snapshots then.
- While the sandbox is on, test integrity reports the tests it could not
  compare as `unchecked`.
- With and without the sandbox, the Git commands metacodes runs for worktrees,
  snapshots and Teamwork look for `git` in the system directories first, then
  on `PATH`, and none uses a `git` inside a workspace. Snapshots and Teamwork
  start no configured hooks and fetch no missing objects. The Git status and
  diff of checks, test integrity and a starting child agent run no file
  monitor, and a child agent outside a repository gets no Git status.
- While the sandbox is on, the file tools leave an existing file that `denyRead`
  covers as it is.
- When `denyRead`, `denyWrite` and `allowWrite` name more paths than macOS
  accepts in one set of sandbox rules (about 60 KB), a command does not run and
  the error says so.
- Zig source API: `teamwork_reviewer.workspaceTree`, `workspaceTreeWithIndex`,
  `confirmApproval` and `teamwork_merge_back.snapshot` take a `GitConfinement`;
  `sandbox_exec.WrappedCommand` and `ShellWrap` have no `profile_path`. An
  exhaustive `switch` over `TestIntegrityOutcome` needs `unchecked`.
