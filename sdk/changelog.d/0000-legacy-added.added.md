- A background sub-agent (`Task` or `Agent` with `run_in_background`) can call
  the Session's Host tools, and so can one that a model-invoked Skill or a
  forked Skill starts. The Session's callback flag
  `CALLBACK_FLAG_BACKGROUND_HOST_TOOLS` (4; `CALLBACK_FLAGS_ALL` is now 7)
  turns this on. Such a call's callback runs after the Run that started the
  job may have returned, with that Run's `run_id` and the job's id in the new
  `RunContextV1.job_id`. The job ends `failed` when a Host tool returns
  `HOST_FATAL`, and the Session is poisoned. Destroying the Session or calling
  `stop_all` from such a callback returns `BUSY`.
- Python: `metacodes.current_tool_context()` returns the `ToolContext`
  (`session_id`, `run_id`, `job_id`) of the Python tool handler running on the
  thread. The Python `Session` takes `background_host_tools`, default `True`.
- Node: a tool handler gets a second argument, the context `{ sessionId,
  runId, jobId }`. The Session option `backgroundHostTools` defaults to
  `true`. `session.close()` answers the Host calls still waiting for a handler
  with `session closing` before it destroys the Session, and only once AgentCore
  has admitted the close.
- A `destroy` or `stop_all` that AgentCore admits, while a background job is
  starting or running, calls `on_event` with the null-context JSON
  `{"background_host_calls_closing":{"reason":"destroy"}}` (or
  `"stop_background"`) on the calling thread, after it aborts the background jobs
  and before it waits for their threads. A Session with no active background job,
  and a refused call, send nothing. A non-`EVENT_CONTINUE` result makes `stop_all`
  return `STATUS_CALLBACK_FAILED` and poisons the Session; `destroy` returns OK
  (see the binary ABI document, the sub-agents section).
- A Run whose Session's route leaves out some of the `set_run_policy`
  `request_overrides` delivers one `request_overrides_unsent` event (tag
  constant `EVENT_TAG_REQUEST_OVERRIDES_UNSENT`) after admission and before its
  first provider request: `{"fields":[...],"protocol":"...","message":"Not sent
  on <route>: <fields>."}`. `fields` names which of `temperature`, `top_p`,
  `prompt_cache_key`, `parallel_tool_calls` and `response_format` the requests
  go without: all five on Anthropic Messages; `response_format`,
  `prompt_cache_key` and `parallel_tool_calls` on Bedrock Converse, with
  `temperature` and `top_p` for a Claude model whose thinking cannot share a
  request with them; `prompt_cache_key` and `parallel_tool_calls` on Gemini;
  what the model's dialect does not take on OpenAI Chat Completions; none on
  OpenAI Responses. Text, multimodal, continued and Skill Runs all report it,
  and a Session reports a set again only after it changed. Before, these
  overrides were left out without a word. The Zig SDK decodes it as
  `CoreEvent.request_overrides_unsent`; Node types it on `AgentEvent`.
