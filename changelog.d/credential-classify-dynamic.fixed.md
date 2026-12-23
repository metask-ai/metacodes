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
