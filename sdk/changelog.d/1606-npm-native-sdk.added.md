- Ship the matching native AgentCore SDK under `bundle/` in the
  `@metask-labs/agentcore-<os>-<cpu>` npm packages so Node and C, Zig, and Rust
  hosts share one shared library, and export `resolve({ platform, arch })` from
  `@metask-labs/agentcore` to locate the installed bundle without loading
  native code (#1606).
