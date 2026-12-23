- Python: `Session.close()` and `stop_background_work()` no longer hang when an
  `on_event` listener or a background sub-agent's Host tool calls back into the
  Session (`list_jobs()`, `update_credential()` and the like) while they run.
  The package keeps the `background_host_calls_closing` notice from its
  listeners, calls AgentCore's `destroy` and `stop_all` without holding the lock
  its other methods take, and waits for calls already made from other threads,
  `submit()` and `abort()` included, before it destroys the Session. Once
  `close()` has begun, the Session's methods raise `RuntimeError`, and every
  method that reaches AgentCore raises `RuntimeError` after the Session is
  closed. `close(timeout=...)` also bounds the wait for those calls.
- Python: a `Runtime` dropped without `close()` stays alive, with its Sessions
  and the callbacks AgentCore holds, until it is closed, so a background
  sub-agent that calls a Host tool later no longer crashes the process. Runtimes
  still open when the interpreter exits are closed then.
