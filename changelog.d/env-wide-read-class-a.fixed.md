- On Windows, the kernel now reads path and free-text environment variables
  (`METACODES_TASK_HINT`, `METACODES_HOST_CHECK`, `METACODES_ANSWERS`,
  `METACODES_CONTEXT_CAPS_FILE`, the compact template, self-evolution and
  TinyKG paths, `SystemRoot`) and the `METASK_SITE_URL`, `METASK_GATEWAY_URL`
  and `METACODES_OPENROUTER_URL` overrides as UTF-16, so a value set while the
  process runs is seen and non-ASCII text arrives intact. The recovery notice
  handed to the terminal interface keeps a non-ASCII path.
