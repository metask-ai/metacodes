- A `model_error` may now carry `attempts` 0, together with `http_status`
  null: the Run's input was left out for its size and nothing was sent to the
  model (`message_exceeds_context_window`,
  `pending_message_exceeds_context_window`). The Zig SDK accepts it and still
  refuses `attempts` 0 with an HTTP status; a Host with its own decoder that
  required `attempts` to be at least 1 accepts 0 the same way. Do not read
  such a stop as a failed request and do not retry it: give the text back to
  the user, or rewind for the second code.
