- With `RUN_CONTROL_ENFORCE_PROJECT_RULES`, a `context: fork` Skill the model
  invokes now runs its tool calls under the parent Run's project rules and
  records them in the parent Run's journal, as a Task child already did.
- When a Run enforces the first active rules and another location holds
  different active rules, the Host now receives a `notification` event that
  names both; it is sent once per Session for the same pair of locations.
- A Run refused with `ProjectRulesLookupUnavailable` now returns the path that
  could not be checked in its error text. A parent of the workspace whose
  `.git` cannot be checked while looking for the repository root refuses the
  Run the same way.
