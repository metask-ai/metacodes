- Project rules now gate every Run the interactive interface starts, not only
  typed prompts and Skills: `/goal` continuations, scheduled prompts, `/retry`,
  `/init`, `/commit` and `/review` wait for Lean and are refused like a typed
  prompt. A `/goal` loop now stops after any continuation that fails:
  refused, unable to start, or ended by a model service error, a tool error,
  a tool loop or the cost budget. It shows the reason and leaves the goal
  active, instead of stopping quietly or starting the next continuation.
- A `context: fork` Skill the model invokes now runs its tool calls under the
  parent Run's project rules and records them in that Run's journal, in the
  interactive interface, `serve`, AgentCore hosts and `-p`.
- `-p` refuses a Run before any request when the project has active rules and
  the session directory cannot be opened, instead of running without the rule
  checks.
- The interactive interface, `serve` and AgentCore hosts now show the note
  naming active project rules that are not enforced (once per session for the
  same locations), and the path a refused rules lookup could not check;
  before, only `-p` showed them.
- A rules lookup that cannot tell whether a parent of the working directory
  is the git repository root now refuses the Run with that path, instead of
  skipping the rules activated for the repository root.
- Windows: reading a project's active rules pointer or a rule lifecycle head
  no longer blocks another process (such as a second host sharing the
  session) from replacing it; the reader keeps the version it opened.
