- **The permission box names the file a write really reaches:** when the file
  a Write or Edit would open differs from the path the model gave (a link,
  for example), the box adds `Actual file: <path>`, and
  `Actual file (outside the workspace): <path>` when that file is outside the
  workspace, so the answer is given knowing where the write lands.
- **`/resume` shows `Could not list saved sessions: <reason>` in the error
  style** when a session is already open.
- **A Windows paste whose escape codes arrive as Esc key presses leaves no
  color codes in the draft:** an Esc inside the paste, or right before it, is
  filtered from the draft with the sequence that follows it, so `[31m` and
  similar fragments no longer reach the input box or the model. An Esc that
  opens a paste still acts as a key press as well.
- **`/goal run` prints the remaining count only for a continuation that
  starts:** when a scheduled wakeup holds the loop back, no stale
  `[loop continuation: N remaining]` line is left behind.
- **The cost budget stop counts cache tokens:** when the session read or
  wrote cached input, the message names those counts next to the input and
  output tokens.
- **The mouse wheel moves the selection in the `/resume` picker.**
- **Queued permission answers (`METACODES_ANSWERS`) name a sensitive
  request:** the log line for a request that writes a stored password to a
  file or exports a keychain says so.
- **The TUI banner and `/status` word an unchosen Metask model the same way
  as the documentation:** `not set — /model chooses one`.
