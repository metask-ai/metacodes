- A session whose TinyKG service started too slowly can pick it up at the
  start of any top-level run (including the first) or before a learning turn
  decision when a passed or failed verdict is ready (in-run and end-of-run).
  A closed port returns at once without waiting or starting the service; a
  listening port is probed with a 2 s timeout, honors abort, suppresses
  autostart, and backs off on failure (5 s doubling to 5 min). No ABI change
  (#1701).
