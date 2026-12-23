- A Session's `Bash` or `Monitor` call that runs `source`, `.` or `eval` on a
  variable or a command substitution, or `bash -c`, `python3 -c` and similar
  with a script that holds one, is no longer treated as reading a stored
  password unless its text names a credential tool. Its tool result carries
  the command's output, and when it also writes a file (`> build.log`,
  `| tee`, `gcc -o`) its permission request no longer carries
  `"reason":"credential_to_file"` or `hard_to_undo` for that reason.
