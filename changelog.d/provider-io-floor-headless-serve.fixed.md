- **`metacodes -p` says on standard error when it retries a model request:**
  before each retry it writes one line with the attempt that failed, the
  most attempts the request may make, why it failed and how long that
  attempt waited, for example
  `model request attempt 1/10 failed after 120.6s: TransientNetwork; retrying in 0.5s`.
  A gateway that never answers no longer leaves a print-mode run silent for
  many minutes. Standard output and `--json` are unchanged.
