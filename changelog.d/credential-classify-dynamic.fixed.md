- **Setting up a build environment no longer counts as reading a stored
  password:** a `Bash` or `Monitor` command that runs `source`, `.` or
  `eval` on a variable or a command substitution, or `bash -c`,
  `python3 -c` and similar with a script that holds one, such as
  `source "$HOME/.cargo/env" && cargo build`, `. "$NVM_DIR/nvm.sh"`,
  `eval "$(brew shellenv)"` or `bash -c "cd $DIR && make"`, now shows its
  output and runs like any other command in every permission mode,
  also with `> build.log`, `| tee` or `gcc -o` in the same command. Before,
  its output was hidden, and with a file write it asked in every mode and
  was refused under `-p`. Such a command still counts as a read when its
  text names a credential tool anywhere, for example
  `X="security find-generic-password -s x -w"; eval "$X"`, and a direct
  call of `security`, `secret-tool` or `Get-StoredCredential` with an
  argument taken from a variable still does
  ([doc/API.md](doc/API.md#stored-password-reads-and-writes)).
- **Fewer ordinary commands count as reading a stored password:** a
  program taken from a variable counts only when its first non-option
  argument is `security`, `secret-tool`, `cmdkey` or `vaultcmd` (by name
  or absolute path), so `"$VENV/bin/pytest" tests/security` runs with its
  output. `.RetrievePassword(` and `.GetNetworkCredential(` count as calls,
  and `PasswordVault` only as a type in brackets or after `New-Object`;
  none of them counts in `rg`, `grep`, `git`, `ag`, `findstr` or
  `Select-String`, so `rg PasswordVault src` or
  `git commit -m "use PasswordVault"` runs with its output, while
  `Write-Output $cred.GetNetworkCredential().Password` is still hidden. A
  credential tool named in one part of a command counts for an interpreter
  in another part only when the interpreter reads its script from standard
  input (`echo '…' | sh`) or runs a script after that part wrote to a file
  (`printf '…' > a.sh && bash a.sh`). Any command that names a keychain
  read (`find-generic-password`, `find-internet-password`, `dump-keychain`,
  `secret-tool`, or `security` with one of those subcommands or `export`)
  counts as a keychain read, or as a write when it also writes a file.
