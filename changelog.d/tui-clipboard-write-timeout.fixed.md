- **TUI copy no longer freezes the interface when a clipboard helper hangs:**
  copying text larger than a pipe buffer to a `pbcopy`, `wl-copy`, `xclip` or
  `xsel` that neither reads its input nor exits used to block forever, because
  the 2-second limit only started after the whole text was written. The text
  is now fed on a separate thread, the limit covers the whole copy across
  every helper, and a helper still running at the limit is stopped together
  with the processes it started. The text still goes out over OSC 52, and the
  prompt warns `! The system clipboard timed out; sent N chars to the
  terminal's clipboard`; the same notice appears when another Windows program
  keeps the clipboard open past the limit.
