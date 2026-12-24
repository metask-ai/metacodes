- `-p` says at every run when the settings turn on a sandbox this machine does
  not have: commands are not sandboxed, or are refused with
  `failIfUnavailable`; whether bubblewrap is missing or is installed and cannot
  create a sandbox; and what to do. The refusal of a command names the same
  cause.
- The result line that `--json` prints, alone or with `--stream-json`, has a
  `sandbox` field, `on` or `unavailable`, when the settings turn the sandbox on.
