- **A PreToolUse hook that gives no complete verdict now blocks the tool call
  instead of letting it run:** when the hook runs past its time limit, when
  the call's hooks use up their shared time before it runs, when its shell
  cannot be started, when its output passes 4 KB and is cut off, or when the
  run is stopped while it runs, the call is refused as if the hook had
  blocked it. A line on screen names the hook and the cause, such as
  ``PreToolUse hook `./check.sh` timed out after 5 s; the tool call was
  blocked``, so a slow hook can be given a larger `"timeout"`. Before, each
  of these let the call through. Unlike Claude Code, a timed-out hook no
  longer lets the call through; a hook that exits with a code other than 0
  or 2 still does
  ([doc/API.md](doc/API.md#pretooluse-hooks-that-give-no-complete-verdict)).
- **The text Ctrl+G hands to `$VISUAL`/`$EDITOR` no longer goes through a
  file anyone could prepare in advance:** `metacodes-tui` wrote the draft to
  `metacodes-edit-buffer-<pid>.txt` directly in `TMPDIR` (or `/tmp`),
  following a symbolic link someone else had put at that name, so another
  account on the machine could have the draft written over any file you can
  write. The draft now goes to a new file in a new directory only you can
  open (`metacodes-edit-buffer-<pid>-<n>/buffer.txt`), created without
  following links, and the whole directory is removed when the editor exits.

- **`disableBypassPermissionsMode` turns `auto` off too, and so does a settings
  file that cannot be read or parsed:** `auto` has no classifier and runs what
  `bypassPermissions` runs, so before this `/mode auto` or `--permission auto`
  reached the same powers. An `auto` start becomes `default` and `/mode auto`
  is refused, in the Rust TUI and the Zig runtime alike
  ([#1618](https://github.com/metask-ai/metacodes/issues/1618)).
- **Another account on the same machine can no longer stop your sessions from
  starting:** background command output now goes to a private
  `metacodes-jobs-<uid>` directory directly under `TMPDIR` (or `/tmp`)
  instead of a `metacodes-jobs` folder shared by every account. Whoever
  created that shared folder first owned it, so on a machine with several
  accounts, or when `TMPDIR` is unset (cron, `env -i`, some SSH and launchd
  sessions), every other account's session with the shell tool failed with
  `error: Refused`, and any local account could cause that on purpose by
  creating the folder first. A `metacodes-jobs-<uid>` that is not your own
  private directory, such as one created by someone else or a symbolic
  link, is left alone, and the session uses a new private directory of its
  own instead. The directory is kept open while the session runs, so
  renaming it away and putting another one in its place does not redirect
  the output. On Windows every session makes a new directory that only you,
  SYSTEM and Administrators can open, also when `TEMP` and `TMP` are unset,
  and removes it when the session ends. The old `metacodes-jobs/<uid>`
  folder is no longer used and can be deleted.
- **A command that reads a stored password runs in full access with its
  output hidden, and one that writes a password to a file asks in every
  mode:** a `Bash` or `Monitor` call such as `security find-generic-password
  -w`, `secret-tool lookup` or `Get-StoredCredential` no longer asks in full
  access, and in every mode its output reaches neither the model, the screen,
  the transcript, the spans, the hooks nor the file-change report; the result
  says `Output hidden: this command read a stored password.` with the exit
  code. In `default`, `acceptEdits` and `auto` such a read still asks. A call
  that writes the password to a file or exports a keychain asks even in full
  access and cannot be allowed for the session. Sub-agents, `TaskBatch`
  workers, teammates and the `!` shell command behave the same
  ([doc/API.md](doc/API.md#stored-password-reads-and-writes)).
- **Saving settings, a secret or the install record never writes through a
  link left at the file's path:** `config.json`, a session's `goal.json`,
  sealed Skill credentials, `install.json`, and a project's
  `.claude/settings.local.json` (Skill switches and "always allow" answers)
  were written by opening `<file>.tmp`, or the file itself, and truncating
  whatever was there. A symbolic link at that path, which a cloned
  repository can carry in its `.claude` folder, had the file it pointed to
  overwritten or created, so an "always allow" answer in one project could
  land in your user-level settings. These files are now written to a new
  temporary file that replaces them, and a link at the file's path or at
  `<file>.tmp` is replaced, not followed. `auth.json` still follows a link
  you made on purpose. `metacodes update` refuses to start when
  `<prefix>/.update` or its `lock` is a link, instead of creating the file
  the link names.
- **Programs started while a sign-in or a settings file is open no longer
  inherit it:** the descriptor `metacodes` held while reading or writing
  `auth.json`, a provider's OAuth token or API key, sealed Skill
  credentials or `config.json` was passed on to any command, hook, MCP
  server or tool another thread started at that moment, which could read
  the sign-in from it or write into it. Those descriptors are now closed in
  every program `metacodes` starts, and on Windows they are not
  inheritable.
- **A protected file can no longer be written through a link with no
  target, a spelling a case-insensitive disk folds onto it, or an
  `ApplyPatch` through a link:** on macOS's default disk `.proﬁle` (with
  the `ﬁ` ligature) and `.ßh/authorized_keys` are `.profile` and
  `.ssh/authorized_keys`, so a `Write` to a new file with such a name created
  the protected file without asking; such letters (`ß`, `ẞ`, `ſ`, the Kelvin
  sign, `ﬀ` `ﬁ` `ﬂ` `ﬃ` `ﬄ` `ﬅ` `ﬆ`) now count as the ASCII letters they
  fold to on every platform. A `Write`, `Edit` or `NotebookEdit` through a
  symbolic link whose target does not exist is denied in every mode, as it
  would create whatever file the link names. `ApplyPatch` checked only the
  path written in the patch: it now refuses a patch that adds, updates or
  deletes a protected file through a link or a folded spelling, or moves a
  protected file away, in every mode
  ([doc/API.md](doc/API.md#permission-modes-at-startup)).
