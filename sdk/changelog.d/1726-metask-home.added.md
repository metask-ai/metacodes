- `METASK_HOME` names a saved-session root shared between products: when it is
  set to an absolute path, sessions go to `$METASK_HOME/sessions`. It comes
  after `RuntimeSettingsV1.sessions_dir` and `METACODES_SESSIONS_DIR` and
  before `RuntimeSettingsV1.state_dir` and `METACODES_HOME`. A relative value,
  or an unsupported Windows verbatim path, leaves no sessions root, so a call
  that needs one fails with `INVALID_STATE`; the refusal text now lists
  `METASK_HOME` among the ways to name a root.
- The model's `Write`, `Edit`, `NotebookEdit` and `ApplyPatch` calls can no
  longer write a saved session's `meta.json` or `session.lock` under
  `<sessions root>/projects/`, in every permission mode and whatever a Skill
  allows.
