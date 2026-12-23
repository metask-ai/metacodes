- Preview feature `task_evidence` (`--preview=task_evidence`, off by default):
  a task closes as completed only with a conclusion, its quoted basis and the
  observed evidence; a closed task is reopened only with the evidence or rule
  text that overturns the old basis; `TaskCreate` takes `objects` to create one
  task per object; and the conclusions closed in a Run are listed once before
  the final answer for comparison with the deliverables.
