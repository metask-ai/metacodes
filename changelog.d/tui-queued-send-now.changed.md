- **Mid-run follow-up messages now queue on `Enter` for after the reply, with
  `Ctrl+Enter` (`Tab` fallback) to send now:** pressing `Enter` while a reply is
  streaming queues steerable follow-up prompts to run when the reply ends instead
  of steering immediately. The first unsent steerable item ahead of any held
  command barrier displays `Queued · ctrl+enter to send now` (or `Queued · tab to
  send now` in terminals that do not distinguish `Ctrl+Enter` from `Enter`),
  subsequent queued items display `Queued`, and steered items display
  `Sending next turn…`. Pressing `Ctrl+Enter` at an empty prompt (or `Tab` when
  `Ctrl+Enter` is not distinct) steers the next queued message into the running
  turn at the next turn boundary, while `Ctrl+Enter` in a non-empty draft keeps
  inserting a newline.
