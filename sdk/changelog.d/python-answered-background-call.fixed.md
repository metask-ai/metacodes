- Python: a background sub-agent's Host tool call that `close()` or
  `stop_background_work()` already answered no longer starts its handler, as in
  the Node package. Before, a call answered between its arrival and the start of
  its handler thread still ran the handler.
