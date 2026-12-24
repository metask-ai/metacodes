- In the interactive interface, a session that cannot be opened with `--resume`
  or from the list shown at startup brings that list back with the session's
  name, the reason in plain words and what to press next. A new session starts
  only after `Esc` in that list; `Esc` while the session is still being opened
  goes to the list too. A `--resume` title that matches no session, or several,
  opens the list the same way instead of ending the command, and so does a list
  of saved sessions that cannot be read.
- When `/resume` fails during a session, the message gives the reason in plain
  words and says that the session you had open is still the current one.
  Messages queued behind it go back to the prompt instead of being sent there.
- Without a full-screen terminal, `--resume` says in plain words why a session
  cannot be opened and exits 1 without reading its input.
- When the engine reports `session_not_found`, the interactive interface says
  that the session was not found or cannot be read, and to check permissions,
  instead of saying that it does not exist or was deleted. The engine's own
  words are left out for this reason only.
