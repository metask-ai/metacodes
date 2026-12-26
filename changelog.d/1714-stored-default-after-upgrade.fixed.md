- The TUI no longer passes over the default model chosen with `/model` without
  a word when no model list on this machine has it, as after an upgrade from
  0.17.0 (#1714). The start fetches Metask's model list once with the sign-in
  and uses the default when the list has it; when the list cannot be fetched or
  does not have it, the TUI says so, names the model this session uses
  instead, and leaves `global_selection` in `config.json` as it is, so a later
  start uses the default again.
