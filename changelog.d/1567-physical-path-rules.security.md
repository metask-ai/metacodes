- Permission path rules (`Read(...)`, `Edit(...)`, `Write(...)`) and the
  `acceptEdits` working-directory boundary now resolve physical targets through
  symbolic links and Windows junctions on every platform, including new files
  under linked directories, and fail closed on dangling links or unresolvable
  paths (#1567).
