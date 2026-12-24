- On Windows, hooks run in Git Bash when it is installed, otherwise in the
  bundled BusyBox `sh`, and in PowerShell only when neither is there, like
  Claude Code; they no longer run in PowerShell or cmd by default. A
  `PreToolUse` hook written for bash (`echo … >&2; exit 2`) used to fail to
  parse in PowerShell and let the tool call through; it now blocks the call.
  A hook can choose its shell with `"shell": "bash"` or
  `"shell": "powershell"`, as in Claude Code.
- Hooks written for Windows and without `shell` are handled so that a guard
  never stops checking silently. One that clearly looks like PowerShell
  (`$env:`, `$LASTEXITCODE`, `[Console]::`, a `Verb-Noun` cmdlet at the start
  of a statement, a leading `& `) or starts `powershell`, `pwsh`, `cmd` or a
  `.ps1` script still runs in PowerShell. One with other Windows syntax (a
  backslash path such as `C:\hooks\guard.exe` or
  `.claude\hooks\guard.js`, or a `.bat` or `.cmd` file) runs in `sh`. For both, and for any hook that runs in
  PowerShell because neither Git Bash nor the bundled `sh` was found, a
  `PreToolUse` exit code other than 0 or 2 blocks the call, and `/hooks`
  suggests adding `"shell": "powershell"` or `"shell": "bash"`. Any other
  `PreToolUse` hook without `shell` that runs in `sh` and exits with 126 or
  127 (its command was not found) blocks the call; other exit codes keep
  Claude Code's rules.
- A hook written as `command` plus `args` (exec form, for example `node` with
  `["guard.js"]`) used to run only `command`, on every platform, so the guard
  never checked anything. metacodes now starts the program directly with
  `args` as its arguments and no shell.
- In PowerShell, a hook whose last command is a program that exits with 2 now
  blocks, where PowerShell used to turn the 2 into 1. A `PreToolUse` hook that
  PowerShell cannot parse, or whose `shell` or `args` value is invalid, now
  blocks the call instead of letting it through. `onFailure` is reported as
  unsupported in `/hooks`: a `PreToolUse` hook that cannot run, times out or
  gives no complete verdict already blocks the call.
