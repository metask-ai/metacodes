- **The terminal interface starts on Windows when the first folder after the
  drive letter has a name that starts with a non-ASCII character:** working
  in a folder such as `D:\工作\repo`, installing metacodes under a folder
  such as `D:\软件\`, or listing such a folder under `directory_presets` in
  `config.json` made the interface stop with exit code 2 as soon as it
  started. The check that removes the `\\?\` prefix Windows adds to resolved
  paths, and the check for reserved names such as `COM1`, cut the path text
  at a fixed byte count, which can fall inside a character. Both now compare
  bytes, so names such as `工作`, `é`, `😀` or `COé1` are handled.
