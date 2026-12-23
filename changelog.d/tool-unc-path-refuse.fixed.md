- **On Windows, a file tool given a network share or device path is
  refused instead of writing to the wrong place:** a `Read`, `Write`,
  `Edit`, `NotebookEdit`, `Glob`, `Grep`, `CodeMap`, `FindSymbol`,
  `EnterWorktree` or `ApplyPatch` path that starts with `\\server\share`,
  `//server/share`, `\\?\UNC\…` or `\\.\…` was folded into a path on the
  current drive (`C:\server\share\…`), and a write created those folders
  there. Such a call is now refused before any permission prompt, in every
  mode, without creating anything, and the model is told to use the drive
  letter the share is mapped to, or a path relative to the working
  directory. `\\?\C:\…` is read as `C:\…`. A working directory on a network
  share keeps working with relative paths.
