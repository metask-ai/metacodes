- In `/resume`, opening a session while it was still being renamed could show
  that session but keep sending messages to the one open before. It is now
  opened, or shown read-only until it can be opened.
- A message is not sent, and stays in the input box, when the session on screen
  is not the one that is open.
