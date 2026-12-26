- **AgentCore releases have a separate runner archive for testing and
  evaluation:** `agentcore-runner-<version>-<target>.tar.gz` (`.zip` on Windows)
  on the `agentcore-v<version>` GitHub release, for each of the six targets. It
  holds a `ReleaseSafe` `metacodes-runner` built from the same commit and in the
  same job as the AgentCore archive, and works only with that build:
  `agentcore.manifest_sha256` in its `runner-manifest.json` is the SHA-256 of the
  bundle's `manifest.json`. Unpack it over a copy of the bundle: the runner looks
  for ripgrep, TinyKG and the Lean kernel relative to its own location, and the
  copy no longer matches its `manifest.json`, so do not package from it. It is
  not published to npm. The packages are unchanged and still contain
  `bin/metacodes-runner[.exe]`.
