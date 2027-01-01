- Python wheel: the wheel installs an executable `metacodes-fs-helper` that the library can find for sandboxed `Read`, `Write` and `Edit` operations.
- Without `METACODES_SANDBOX_HELPER`, the library takes the first
  `metacodes-fs-helper` in the directory of the loaded AgentCore shared library,
  the directory of the Host executable, or `<library dir>/../bin`. A Host that
  loads the library from the bundle, the Python wheel or the Node package does
  not need to copy the helper beside its own executable. `PATH`, project
  configuration and the working directory do not select it. No C layout,
  status code or ABI revision change.
