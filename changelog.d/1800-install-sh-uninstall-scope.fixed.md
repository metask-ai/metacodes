- `scripts/install.sh --uninstall` now delegates directly to
  `<prefix>/bin/metacodes uninstall` (preserving its output and exit code)
  whenever the installed binary is runnable and supports `uninstall`. When the
  binary is missing, broken, or older, the shell fallback classifies TinyKG by
  `ppid` parentage (so sessions mentioning `kgd` are never terminated) and
  refuses to delete prefixes overlapping `~/.metask`/`$METASK_HOME` or
  containing `project-rules` or session data.
