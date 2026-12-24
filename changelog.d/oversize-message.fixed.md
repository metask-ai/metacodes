- **A message too large for the model's context window no longer makes the
  conversation unusable:** a message that by itself does not fit in one
  request is no longer sent, kept in the conversation or saved. The TUI puts
  the text back in the input box and says how large it is and how much the
  model takes; `-p` prints the same sizes on stderr and exits non-zero. A
  follow-up typed while a reply runs that does not fit is refused the same
  way and goes back to the input box. A saved session already stuck on such
  a message says so and points to `/rewind` and `/clear` instead of `/retry`
  and `/compact`, which could not help. A large history with a small new
  message is still compacted as before.
