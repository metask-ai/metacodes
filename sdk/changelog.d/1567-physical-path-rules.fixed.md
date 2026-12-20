- Permission path rules (`Read(...)`, `Edit(...)`, `Write(...)`) and the
  `acceptEdits` working-directory boundary now follow symbolic links and
  Windows junctions by physical path on every platform and fail closed on
  dangling links or unresolvable paths (#1567).
