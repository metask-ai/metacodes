- **`metacodes -p`, `metacodes serve` and Teamwork hosts no longer wait for
  an unreachable address before a model request starts:** the earlier fix
  for a host name whose first resolved address does not answer covered
  interactive sessions and child agents only. On a machine with two to
  four logical cores, a print-mode run, a served session or a Teamwork
  host still tried the addresses one after another and waited for the
  system connect timeout before each request. Their model clients now run
  on the same request threads as interactive sessions, so the request
  starts on the first address that answers.
- **`metacodes -p` says on standard error when it retries a model request:**
  before each retry it writes one line with the attempt that failed, the
  most attempts the request may make, why it failed and how long that
  attempt waited, for example
  `model request attempt 1/10 failed after 120.6s: TransientNetwork; retrying in 0.5s`.
  A gateway that never answers no longer leaves a print-mode run silent for
  many minutes. Standard output and `--json` are unchanged.
