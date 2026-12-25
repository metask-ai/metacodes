- **`/compact` no longer drops older messages when the summary cannot be
  made:** when the summary request fails (for example an HTTP 400), the model
  refuses to write it, or the checkpoint budget does not allow it, the
  conversation stays exactly as it was and `metacodes-tui` says why:
  `Compaction failed: <reason>; history was not changed.`, followed by
  `Run /compact to try again.` unless the budget is the reason. It used to
  fall back to dropping the older messages from the model's context without
  a summary and report success. Cancelling a compaction now reads
  `Compaction cancelled; history was not changed.` `serve` answers the
  `compact` command with `"ok":false` and the reason as `message`, and the
  daemon with `"ok":false` and `error_name` `CompactSummaryFailed`.
- **An automatic compaction that could not write its summary now says so:**
  when the context is full and the summary request fails or is refused, the
  session still drops the older messages from the model's context so it can
  continue, and shows one line: `Older messages were dropped from the model's
  context without a summary (<reason>). Their full text is still in the
  session transcript.` The saved transcript keeps every message.
