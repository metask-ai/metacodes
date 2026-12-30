- Standard installs now also provide the `metacode` command alongside
  `metacodes` so either name starts MetaCodes. When the legacy MetaCode CLI is
  present, it stays available as `metacode-legacy` (renamed in place on macOS
  and Linux; kept untouched on Windows with `<prefix>\bin` moved ahead of it on
  the user `PATH` and a `metacode-legacy.cmd` wrapper). Users moving from the
  legacy program must sign in again because the legacy account does not work
  directly. `metacode uninstall` always refuses (use `metacodes uninstall` to
  remove MetaCodes), and on Windows scripts and other programs should call
  `metacodes` directly rather than `metacode.cmd`.
