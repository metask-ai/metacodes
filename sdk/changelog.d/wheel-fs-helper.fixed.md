- Python wheel: `Read`, `Write` and `Edit` work under `shell="sandboxed"`. The
  wheel installs `metacodes-fs-helper` executable, and the library finds it in
  the package.
- Without `METACODES_SANDBOX_HELPER`, the library takes the first
  `metacodes-fs-helper` in the directory of the loaded AgentCore shared library,
  the directory of the Host executable, or `<library dir>/../bin`. A Host that
  loads the library from the bundle, the Python wheel or the Node package does
  not copy the helper beside its own executable. `PATH`, project configuration
  and the working directory never select it. No C layout, status code or ABI
  revision change.
