- A session whose TinyKG service started too slowly no longer stays without
  the knowledge graph for the rest of the session. When the service was not
  listening within the 20 s autostart wait, each top-level run (including the
  first) checks once before its first request, and again before the learning
  turn decision when a passed or failed verdict is ready (in-run and
  end-of-run), whether the port is listening now. A closed port returns at
  once without waiting, starting the service, or advancing backoff. A listening
  port is probed with a 2 s timeout, honors abort/ESC, suppresses autostart,
  and backs off on failure (5 s doubling to 5 min). Earlier runs are not
  backfilled and nothing already sent to the model changes. The log says when
  the session went on without the knowledge graph and when it took the service
  up (#1701).
