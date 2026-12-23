- In the interactive interface, a session that cannot be opened with `--resume`
  or from the list shown at startup brings that list back with the session's
  name, the reason in plain words and what to press next. A new session starts
  only after `Esc` in that list. A `--resume` title that matches no session, or
  several, opens the list the same way instead of ending the command.
- When `/resume` fails during a session, the message gives the reason in plain
  words and says that the session you had open is still the current one.
- Without a full-screen terminal, `--resume` says in plain words why a session
  cannot be opened and exits 1 without reading its input.
