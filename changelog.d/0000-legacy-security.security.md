- **A PreToolUse hook that gives no complete verdict blocks the tool call:**
  when the hook runs past its time limit, when the call's hooks use up their
  shared time before it runs, when its shell cannot be started, when its
  output passes 4 KB and is cut off, or when the run is stopped while it
  runs, the call is refused as if the hook had blocked it. A line on screen
  names the hook and the cause, such as
  ``PreToolUse hook `./check.sh` timed out after 5 s; the tool call was
  blocked``, so a slow hook can be given a larger `"timeout"`. Unlike Claude
  Code, a timed-out hook blocks the tool call. An exit code other than 0 or 2
  does not block it, apart from the cases listed in the Windows hook entries
  ([doc/API.md](doc/API.md#pretooluse-hooks-that-give-no-complete-verdict)).
- **The text Ctrl+G hands to `$VISUAL`/`$EDITOR` uses a private directory:**
  `metacodes-tui` writes the draft to a new file in a new directory under
  `TMPDIR` (or `/tmp`) that only you can open
  (`metacodes-edit-buffer-<pid>-<n>/buffer.txt`), created without following
  symbolic links, and removes the whole directory when the editor exits.

- **`disableBypassPermissionsMode` turns `auto` off too, and so does a settings
  file that cannot be read or parsed:** `auto` has no classifier and runs with
  the same permissions as `bypassPermissions`. When
  `disableBypassPermissionsMode` is set or the settings file cannot be read
  or parsed, an `auto` start becomes `default` and `/mode auto` is refused,
  in the Rust TUI and the Zig runtime alike
  ([#1618](https://github.com/metask-ai/metacodes/issues/1618)).
- **Background command output uses a private per-user directory:** output
  goes to a private `metacodes-jobs-<uid>` directory directly under `TMPDIR`
  (or `/tmp`), kept open while the session runs. A `metacodes-jobs-<uid>`
  that is not your own private directory, such as one created by someone
  else or a symbolic link, is left alone, and the session uses a new private
  directory of its own instead. On Windows every session makes a new
  directory that only you, SYSTEM and Administrators can open, also when
  `TEMP` and `TMP` are unset, and removes it when the session ends. The old
  `metacodes-jobs/<uid>` folder is no longer used and can be deleted.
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
- **Saving settings, a secret or the install record replaces the target
  without following symbolic links:** `config.json`, a session's `goal.json`,
  sealed Skill credentials, `install.json`, and a project's
  `.claude/settings.local.json` (Skill switches and "always allow" answers)
  are written to a new temporary file that replaces them, and a symbolic link
  at the file's path or at `<file>.tmp` is replaced, not followed.
  `auth.json` still follows a link you made on purpose. `metacodes update`
  refuses to start when `<prefix>/.update` or its `lock` is a link.
- **Descriptors for sign-in and settings files are not inherited by child
  programs:** descriptors `metacodes` holds while reading or writing
  `auth.json`, a provider's OAuth token or API key, sealed Skill credentials
  or `config.json` are closed in every program `metacodes` starts (commands,
  hooks, MCP servers and tools), and on Windows they are not inheritable.
- **Protected file checks cover folded spellings, symbolic links without a
  target, and `ApplyPatch`:** on every platform, letters that a
  case-insensitive disk treats as ASCII letters count as those ASCII
  letters. A `Write`, `Edit` or `NotebookEdit` through a symbolic link whose
  target does not exist is denied in every mode. `ApplyPatch` refuses a
  patch that adds, updates or deletes a protected file through a symbolic
  link or a folded spelling, or moves a protected file away, in every mode
  ([doc/API.md](doc/API.md#permission-modes-at-startup)).
