- When a turn does not fit on the disk, `-p` says so on stderr and the
  interactive interface shows a line. The session files go back to what they
  were before that turn, and the next save writes every turn that is missing.
  `-p` keeps its exit code, because the answer was given.
- A new `-p` session that cannot be saved because the disk is full says so.
- A session that stopped because the disk was full says so, and says to open
  it again once there is space.
- A turn that is in the session stays there when only the session's `meta.json`
  (title, counts) could not be written; `-p` and the interactive interface say
  which of the two happened.
