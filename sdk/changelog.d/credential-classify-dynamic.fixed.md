- A Session's `Bash` or `Monitor` call that runs `source`, `.` or `eval` on a
  variable or a command substitution, or `bash -c`, `python3 -c` and similar
  with a script that holds one, is no longer treated as reading a stored
  password unless its text names a credential tool. Its tool result carries
  the command's output, and when it also writes a file (`> build.log`,
  `| tee`, `gcc -o`) its permission request no longer carries
  `"reason":"credential_to_file"` or `hard_to_undo` for that reason.
- Fewer `Bash` and `Monitor` calls are treated as reading a stored
  password: a program taken from a variable counts only when its first
  non-option argument is a credential tool; `.RetrievePassword(` and
  `.GetNetworkCredential(` count as calls and `PasswordVault` only as a
  bracketed type or after `New-Object`, never in `rg`, `grep`, `git`, `ag`,
  `findstr` or `Select-String`; a credential tool named in another part of
  the command counts for an interpreter only when it reads its script from
  standard input or runs a script after that part wrote to a file. Any
  command that names a keychain read (`find-generic-password`,
  `find-internet-password`, `dump-keychain`, `secret-tool`, or `security`
  with one of those subcommands, `export`, `-i` or `-p`) is treated as a
  keychain read (including attribute lookups), or as a write when it also
  writes a file.
