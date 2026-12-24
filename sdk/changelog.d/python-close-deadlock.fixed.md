- Python: `Session.close()` and `stop_background_work()` no longer hang when an
  `on_event` listener or a background sub-agent's Host tool calls back into the
  Session (`list_jobs()`, `update_credential()` and the like) while they run.
  They call AgentCore's `destroy` and `stop_all` without holding the lock the
  other methods take, and `close()` waits for calls already made from other
  threads, `submit()`, `abort()` and `handoff()` included, before the Session is
  destroyed. While `close()` waits for those calls and while AgentCore destroys
  the Session, which comes after any active run has returned, the Session's
  methods raise `RuntimeError`; every method that reaches AgentCore also raises
  `RuntimeError` once the Session is closed. `close(timeout=...)` bounds the
  wait for those calls too. Neither `close()` nor `stop_background_work()` can
  be called from one of the Session's own callbacks.
- Python: `Runtime.close()` waits for calls other threads have made on the
  Runtime (`request_handoff()`, `import_session()`, `list_sessions()` and the
  like) before it destroys the Runtime, instead of raising `BUSY` or, when the
  call had not reached AgentCore yet, letting it use the destroyed Runtime. Its
  `timeout` bounds that wait as well. When such a call opened a new Session,
  `Runtime.close()` still raises `BUSY`; a second call closes that Session too.
- Python: Ctrl+C while AgentCore destroys a Session or Runtime no longer leaves
  the destroyed handle in place for the next `close()` to destroy again.
- Python: a background sub-agent's Host tool handler runs on a thread of its
  own. On AgentCore's `background_host_calls_closing` notice the package
  answers every pending call of that Session with the tool error
  `session closing` (or `background jobs stopped`) and answers new ones the
  same way until `destroy` or `stop_all` returns, as the Node package does; the
  handler keeps running and its result is dropped. So `close()`, and the
  interpreter's exit, no longer wait for a handler that never returns. The
  notice is not passed to `on_event`.
- Python: a `Runtime` dropped without `close()` is never collected: it stays
  alive, with its Sessions and the callbacks AgentCore holds, until the
  interpreter exits, so a background sub-agent that calls a Host tool later no
  longer crashes the process. Runtimes still open at exit are closed then; a
  forked child process leaves its parent's Runtimes alone.
