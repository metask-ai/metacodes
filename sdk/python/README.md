# metacodes for Python

Embed the [metacodes](https://github.com/metask-ai/metacodes) agent runtime in a
Python program. The package calls the AgentCore C ABI through `ctypes`: no
compiler, no third-party dependencies, Python 3.9 or newer.

```python
import metacodes

with metacodes.Runtime(tools=["Read"]) as runtime:
    session = runtime.session(
        "claude-sonnet-4-5",          # any model your provider serves
        provider="anthropic",         # or "openai", "gemini"
        workspace=".",
    )
    result = session.run("Summarize this repository in three lines.")
    print(result.text, result.stop_reason, result.usage)
```

A Run that stops on the model returns normally with `stop_reason == "api_error"`,
and `result.model_error` says why: `category`, `code` and `type` (the provider's,
verbatim), `message` (safe to display), `http_status`, `request_id`, `retry`
(`"retryable"`, `"not_retryable"` or `"unknown"`), `retry_after_ms` and
`attempts`. It is `None` on any other stop. The SDK attaches no meaning to
`code`; whether it means "add funds" is yours to decide.

The API key comes from `api_key=`, else the provider's usual variable
(`ANTHROPIC_API_KEY`, `OPENAI_API_KEY`, `GEMINI_API_KEY`), else
`METACODES_API_KEY`. `base_url=` is the full endpoint; empty means the
provider's official one, except that `anthropic` goes to Metask
(`https://www.metask-ai.com/v1/messages`), so the key is sent there. An
OpenAI-compatible server is addressed with
`provider="openai"` and its full URL. A `base_url` ending in another
protocol's endpoint path than the one `provider` and `openai_protocol` select,
such as `openai_protocol="responses"` with `.../v1/chat/completions`, raises
`AgentCoreError` (`INVALID_ARGUMENT`) whose diagnostic names both protocols.

Preview features default to disabled. `metacodes.Runtime(preview=True)` opts
in and includes the `ExecuteCode` JavaScript orchestration tool; Session tool
selection and ordinary permission checks still apply. Selecting `ExecuteCode`
with preview disabled is rejected. `preview=True` sets every `PREVIEW_*` bit. This requires AgentCore ABI revision 38.

`model_capabilities=` states what you know about your models, one entry per
model name (matched ignoring case): `image_input` (`True` or `False`), and
`max_input_tokens` and `max_tokens`, the window and output limit (unsigned
32-bit; 0 or absent states none). An entry must state at least one of them.
The limits outrank `models.toml` and the provider's listing, hold across
`set_model`, and `describe()` reports them as `context.window_tokens`,
`max_input_tokens` and `max_tokens`:

```python
session = runtime.session("my-model", model_capabilities=[
    {"model": "my-model", "max_input_tokens": 400000, "max_tokens": 32000},
    {"model": "my-vision-model", "image_input": True},
])
```

`web_search=metacodes.WebSearchBackend(base_url, model=None, api_key=None,
auth_scheme=None)` gives the built-in `WebSearch` tool a search backend of its
own: `base_url` is the full Anthropic Messages endpoint (https, or http on
loopback). With it an OpenAI Chat Completions, Responses, Gemini or Bedrock
Session offers `WebSearch` too, and every search goes to the backend; without
it only an Anthropic Session offers `WebSearch`. On the Session's own origin
`model` and `api_key` may be left out, and the search follows the Session's
model and credential; on another origin both are required. `auth_scheme`
takes the values `set_route`'s `auth_scheme` takes; without it an own key is
sent as `authorization: Bearer`. The Session passes it to AgentCore with
`set_route` right after creation, so it needs `api_key`.
`describe()["web_search"]` reports it without the key. Sub-agents (`Task`,
`Agent`, `TaskBatch`) search at the same backend; without `model` they search
with their own model.

```python
session = runtime.session(
    "gpt-5",
    provider="openai",
    api_key=os.environ["OPENAI_API_KEY"],
    web_search=metacodes.WebSearchBackend(
        "https://search.example.com/v1/messages", model="search-model", api_key=os.environ["SEARCH_API_KEY"]
    ),
)
```

## Tools written in Python

```python
@metacodes.tool(
    description="Look up an order by id.",
    input_schema={"type": "object", "properties": {"id": {"type": "string"}}, "required": ["id"]},
)
def lookup_order(arguments):
    return {"id": arguments["id"], "status": "shipped"}   # str or anything JSON-serialisable

runtime = metacodes.Runtime(tools=["Read"], host_tools=[lookup_order])
```

An exception inside a tool is returned to the model as an ordinary tool error;
the run goes on. Tools may be called from AgentCore worker threads, in parallel.

## Events and streaming

```python
for event in session.stream("Fix the failing test"):
    (tag, payload), = event.items()        # e.g. "text_chunk", "tool_start", "usage"
    if tag == "text_chunk":
        print(payload, end="", flush=True)
```

With teamwork preview and `extended_events=True`, the Session's `on_event`
listener can redraw a board from `event["teamwork_snapshot"]` on startup or
`event["teamwork_event"]["snapshot"]` after a change. Call
`session.poll_events()` while idle to deliver worker changes in order.

A Python tool handler can ask who it is serving with
`metacodes.current_tool_context()`: a `ToolContext` with `session_id`, `run_id`
and `job_id`. `job_id` is the background sub-agent job that made the call, and
`None` for a call on the Run's own path. A background sub-agent's call needs
the Session's `background_host_tools=True` (the default).

`session.run(prompt, on_event=callback)` delivers the same events to a
callback. `RunResult.text` is the final answer rebuilt from the
`output_segment_*` events (commentary and discarded output are excluded); the
event vocabulary is listed in
[doc/AGENTCORE_BINARY_ABI.md](../../doc/AGENTCORE_BINARY_ABI.md).
`session.abort()` stops the active run and `session.submit(text)` adds user
input to it; both may be called from another thread. A stream's run starts
when you begin iterating the stream, so a stream that is never iterated never
runs, and until then `session.abort()` does nothing to it and
`session.submit()` raises. A stream's `abort()` stops only the run
that stream started and does nothing once that run has ended or when the
session refused to start it. Called before iteration, it ends the stream
`aborted` without starting the run: no events (no `run_state`), `turns` is 0
and `transcript_outcome` is `none`. An abort that arrives after the run
started but before its first request still ends it `aborted` without a
request, after its `run_state` `starting` event. Each run executes on its
own thread; Ctrl+C while `run()` waits aborts the run and waits for it to stop.
`session.update_credential(api_key)` replaces the provider key in place, while
idle or during a run, from any thread or from inside a tool or handler: every
request sent afterwards (the run's next turn, a retry) carries it, and a
request already sent keeps the old one. The provider, endpoint and model stay.

To edit an earlier message and rerun from it, call
`session.rewind_to_user_message(position)` while idle, then `run()` the edited
text. `position` counts the whole history from 1, as
`describe()["conversation"]["message_count"]` does, so a run's own message is
`message_count + 1` read just before it. The message and everything after it
are dropped; files and other effects of the dropped turns stay. A position that
is not a user message, is out of range, or lies behind the compact boundary
raises `AgentCoreError` (`NOT_USER_MESSAGE`, `MESSAGE_POSITION_OUT_OF_RANGE`,
`MESSAGE_POSITION_COMPACTED`) and changes nothing.

A gateway stream sometimes breaks off mid-answer, and a reasoning model has
usually shown thinking by then. Every request is sent again once by itself when
its stream broke off without an answer (a stall, a dropped connection, a stream
that ended before its stop reason) and no tool call had started.
`run(prompt, stream_retry_budget=n)` (and `stream(...)`, 0 to 8, default 0)
lets the run send a request again up to `n` more times, after a started tool
call too; a server's error is never re-sent. Before each retry the run closes the attempt's
`output_segment_end` with disposition `"discarded"` (its text is not part of
`RunResult.text`), emits a `thinking_discarded` event
`{"index", "turn", "group", "bytes"}` when thinking was shown while that
segment was open, and emits `retry_notice` before waiting a cancellable
1000 ms then 3000 ms backoff.

`session.set_run_policy({"request_overrides": {...}})` sets `temperature`,
`top_p`, `prompt_cache_key`, `parallel_tool_calls` and `response_format`. Those
the Session's route leaves out (Anthropic Messages takes none of them) are named
once, before the next run's first request, in a `request_overrides_unsent`
event `{"fields", "protocol", "message"}`; it comes again only when that set
changes. Event tags this package does not know reach `on_event` unchanged.

`session.close()`, and leaving a `with` block, aborts a run that is still going
and waits for it first. That includes a `stream()` the loop stopped early with
`break`. A background sub-agent's Host tool call can still be running after its
Run returned. Its handler runs on a thread of its own, and when `close()` or
`stop_background_work()` stops the background jobs, the package answers every
such call still pending with the tool error `session closing` (or
`background jobs stopped`) instead of waiting for the handler, and answers new
ones the same way until AgentCore returns, as the Node package does. The
handler keeps running, and what it returns is dropped. The package handles
AgentCore's `background_host_calls_closing` notice this way itself and does
not pass it to `on_event`. A handler or the Session's `on_event` listener may
call back into the Session meanwhile. While `close()` waits for calls made from
other threads and while AgentCore destroys the Session, which comes after any
active run has returned, those calls raise RuntimeError instead of waiting. A
call already made from another thread, such as `submit()`, `abort()` or
`handoff()`, returns before the Session is destroyed. Neither `close()` nor
`stop_background_work()` can be called from one of the Session's own
callbacks.

`runtime.close()` closes the Sessions and then does the same for calls made on
the Runtime from other threads, such as `request_handoff()`,
`import_session()` or creating a Session: it waits for them, refuses new ones
with RuntimeError, and destroys the Runtime once they have returned. Its
`timeout` applies to each Session and once more to that wait. When one of those
calls opened a new Session, `runtime.close()` raises `AgentCoreError` (`BUSY`)
and the Runtime stays open; call it again to close that Session too.

A Runtime you drop without closing is never collected: it stays alive, with
its Sessions, until the interpreter exits, so a background sub-agent can still
call its Host tools. The Runtimes still open at exit are closed then; a forked
child process leaves its parent's Runtimes alone.

Abort is cooperative, so a tool or `on_ui_request` that blocks keeps
`close()` waiting too. An `on_ui_request` waiting for the thread that is
closing never returns. `close(timeout=seconds)` raises TimeoutError instead,
also when a call made from another thread has not returned, and leaves the
Session open. The abort has been requested by then, so the run
still ends `aborted` once the blocking call returns.

The handle is dropped only once AgentCore has destroyed the Session. If
AgentCore refuses, `close()` raises and the Session stays usable. One of the
Session's own callbacks (its event listener, `on_ui_request`, or a tool
running in its run) cannot close it, since that run could never return:
`close()` raises RuntimeError there. The same holds for the callbacks of a
child Session's run that such a tool started. Opening and closing a different
Session from a tool is fine.

## Saved sessions

With `persist_transcript=True` a Session saves its conversation so
`runtime.list_sessions({"cwd": workspace})`, `runtime.read_messages(...)` and
`runtime.session(..., saved_session_id=...)` can inspect and resume it.
`runtime.resolve_session_id({"cwd": workspace, "query": query})` resolves a
saved session by exact 24-character id, title, `display_label`, `[<source>]`
qualifier or `"latest": True`; when resolution fails it raises
`AgentCoreError` with `err.refusal` and `err.candidates` (the matching session
dicts with `session_id`, `display_label`, `source`, `match_reason`, `title`,
`last_modified_ns`, `writer_product` and `creator_product` on
`ambiguous_session`, or `[]` on `no_matching_session`). See
[doc/AGENTCORE_BINARY_ABI.md](../../doc/AGENTCORE_BINARY_ABI.md#saved-sessions).

## Permissions

Sessions start in `permission_mode="default"` with the shell disabled. A tool
call that needs approval reaches `on_ui_request`; return an answer or `None`
(no answer means the call is not allowed):

```python
def approve(request):
    if request.kind == "permission" and request.data["tool"]["name"] == "Write":
        return request.allow_once()
    return None

session = runtime.session("…", on_ui_request=approve, allow=["Read"], deny=["Bash(rm *)"])
```

`permission_mode` is `default`, `accept_edits`, `auto`, `dont_ask` or
`full_access`; `shell` is `disabled`, `sandboxed` or `unrestricted`. `allow`,
`ask` and `deny` take rules in the `Tool(specifier)` syntax.

## Where the native library comes from

Platform wheels carry `libmetask_agentcore` and ripgrep inside the package;
the `Grep` and `Glob` tools use that ripgrep, even when another is on `PATH`,
unless `RG_BIN` names a different one. The Linux and macOS wheels also carry
`metacodes-fs-helper`, which opens files for `Read`, `Write` and `Edit` inside
the sandbox under `shell="sandboxed"`. The library finds it in the package;
`PATH`, project files and the working directory never select it, and
`METACODES_SANDBOX_HELPER` names a different one by absolute path. Windows has
no sandbox backend, so its wheels carry no helper and refuse
`shell="sandboxed"`.
Otherwise the package looks, in order, at `Runtime(library=...)`,
`METACODES_AGENTCORE_LIB`, `METACODES_AGENTCORE_SDK/lib`, and the SDK of a
metacodes install under `~/.local/opt/metacodes` or `metacodes-dev`, which
holds one only when it was installed with `scripts/install.sh --sdk <AgentCore
bundle>` or `--dev --with-sdk`; an install or update without one removes it.
`metacodes.candidate_library_paths()` prints the list. The
package refuses any library whose ABI revision differs from the one it was
written for (`metacodes.ABI_REVISION`).

## Building and testing

```sh
zig build agentcore:bundle -Dtarget=aarch64-macos -Doptimize=ReleaseSafe
python3 sdk/python/build_wheel.py --bundle zig-out/agentcore/<resolved target> --out dist/
METACODES_AGENTCORE_LIB=zig-out/agentcore/<resolved target>/lib/libmetask_agentcore.dylib \
  python3 -m unittest discover -s sdk/python/tests
```

The tests drive the real library against a scripted local mock provider; no
network, no API key. Without a library they skip, unless
`METACODES_PY_SDK_REQUIRE_LIB=1`.

## Status

Experimental, like the AgentCore ABI it wraps: the package pins one exact ABI
revision and follows it. Not yet published to PyPI; build the wheel as above.
On Windows only the ARM64 wheel is tested, by the release workflow. Skills, MCP,
checkpoints, goals and teams exist in the ABI but are not wrapped yet;
contributions welcome.

Use `Session.abort_teamwork_interview(run_id)` from another thread to interrupt an active interview. `Session.list_jobs()["teamwork"]` returns the pending proposal ID and the liveness of this Session’s teamwork workers.
