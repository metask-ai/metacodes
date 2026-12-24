- `metacodes --resume <title>` in a terminal opens a session that is in use
  elsewhere read-only instead of refusing. Without a terminal, and with `-p`,
  it is still refused, and the message now names the application that has it.
- A goal comes back paused when its session may have been continued elsewhere in
  the meantime; `/goal resume` continues it.
- A tool call saved without a result, for example after a crash, is shown as
  `no result` when a session is reopened.
