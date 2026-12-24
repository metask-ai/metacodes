- Resuming a saved session while another MetaCodes process is still moving saved
  sessions to the shared directory no longer continues it in the old directory,
  where the new turns would be missing from the shared copy. `-p --resume` and
  `serve` wait up to 10 seconds, the terminal interface about 2; after that they
  say that sessions are being moved and to try again, and write nothing.
