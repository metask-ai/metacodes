- **`install.sh` shows a progress bar while it downloads a release:** curl's
  progress bar (or `wget --show-progress` where wget has it) for the release
  and SDK archives when stderr is a terminal. The `SHA256SUMS` download and
  runs with stderr redirected stay quiet, and `--verbose` prints the same
  lines as before. When a standard install takes over a `~/.metacodes` it did
  not write, the installer says so in one line, `using the settings and
  sign-in already in <root>`; `--verbose` adds the reused files and the
  `--state-dir` alternative.
