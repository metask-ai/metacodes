- Preview feature `task_verification` (`--preview=task_verification`, off by
  default): `TaskCreate` and `TaskUpdate` take a `verification`, the criteria
  that count as passing and the command that checks them, and a task completes
  only after exactly that command has run through Bash in this session, after
  the last observed file change, and exited 0. `TaskUpdate` can replace the
  verification while the task is open.
