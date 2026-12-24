- Write and Edit on a FIFO, with no Read before them, no longer hang a Run
  that has the project rule gate or a tool observer (the default for `-p`):
  the check that runs before the tool opened the target without
  `O_NONBLOCK`. It now opens without waiting and leaves a non-regular target
  unhashed, and the tool refuses it with the same message as Read. CodeMap,
  FindSymbol and the check after a successful write open files the same way.
