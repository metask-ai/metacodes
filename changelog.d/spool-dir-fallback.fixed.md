- **Sessions with Bash start when the temp directory cannot hold a private
  folder:** when `TEMP`/`TMP` or `TMPDIR` is on a file system that keeps no
  owner or permission information (FAT32 or exFAT, some network shares), the
  background job output folder now moves to the next place that passes the
  same owner-only check: `/tmp` and then the state root on Linux and macOS,
  `%LOCALAPPDATA%` on Windows. A warning in the log (shown with
  `METACODES_LOG=warn`) names the folder used and why the temp directory was
  refused. Where the temp directory works, nothing changes.
