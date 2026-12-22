- Project rules now gate every Run the interactive interface starts, not only
  typed prompts and Skills: `/goal` continuations, scheduled prompts, `/retry`,
  `/init`, `/commit` and `/review` wait for Lean and are refused like a typed
  prompt. A `/goal` loop whose continuation is refused, or cannot start, stops
  with the reason and leaves the goal active instead of stopping quietly.
- A `context: fork` Skill the model invokes now runs its tool calls under the
  parent Run's project rules and records them in that Run's journal, in the
  interactive interface, `serve`, AgentCore hosts and `-p`.
- `-p` refuses a Run before any request when the project has active rules and
  the session directory cannot be opened, instead of running without the rule
  checks.
