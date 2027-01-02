"""High-level Python API over the AgentCore C ABI."""

from __future__ import annotations

import atexit
import contextlib
import ctypes
import json
import os
import queue
import threading
import time
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Callable, Dict, Iterator, List, NamedTuple, Optional, Sequence, TypedDict, Union

from . import _native as n


class _ModelCapabilityName(TypedDict):
    model: str


class ModelCapability(_ModelCapabilityName, total=False):
    image_input: bool
    max_input_tokens: int
    max_tokens: int


DEFAULT_TOOLS = ("Read",)
# The CLI agent loop's own default (packages/coding/src/core/agent_loop.zig Options.max_turns).
DEFAULT_MAX_TURNS = 400

# The AgentCore handles of the Sessions whose callbacks (event, UI request,
# host tool) are running on this thread. close() waits for the Session's
# active Run to return, which a callback of that Run would wait for in turn,
# so it refuses there instead of deadlocking. Closing any other Session from
# a callback (a tool that opens and closes a child Session) is fine. A Run's
# thread starts with the marks of the thread that started it: a child Run that
# a tool starts runs inside that tool's callback, so its callbacks cannot
# close the parent Session either.
_CALLBACK = threading.local()

_TOOL_CALLS = threading.local()

_CLOSING_NOTICES = {
    b'{"background_host_calls_closing":{"reason":"destroy"}}': "session closing",
    b'{"background_host_calls_closing":{"reason":"stop_background"}}': "background jobs stopped",
}


class _ClosingNotice(NamedTuple):
    thread: int
    reason: str


class _HostCall:
    def __init__(self, session: int) -> None:
        self.session = session
        self.status = n.HOST_FAILED
        self.data = b""
        self._done = threading.Event()
        self._lock = threading.Lock()

    def finish(self, status: int, data: bytes) -> None:
        with self._lock:
            if self._done.is_set():
                return
            self.status = status
            self.data = data
            self._done.set()

    def wait(self) -> None:
        self._done.wait()

    def answered(self) -> bool:
        return self._done.is_set()


_LIVE_RUNTIMES: Dict[int, "Runtime"] = {}
_LIVE_RUNTIMES_LOCK = threading.Lock()


def _close_live_runtimes() -> None:
    with _LIVE_RUNTIMES_LOCK:
        runtimes = [runtime for runtime in _LIVE_RUNTIMES.values() if runtime._pid == os.getpid()]
    for runtime in runtimes:
        try:
            runtime.close()
        except BaseException:
            pass


atexit.register(_close_live_runtimes)


@dataclass(frozen=True)
class ToolContext:
    session_id: str
    run_id: int
    job_id: Optional[str]


class _InToolCall:
    def __init__(self, context: Optional[ToolContext]) -> None:
        self._context = context

    def __enter__(self) -> None:
        if not hasattr(_TOOL_CALLS, "stack"):
            _TOOL_CALLS.stack = []
        _TOOL_CALLS.stack.append(self._context)

    def __exit__(self, *_: Any) -> None:
        _TOOL_CALLS.stack.pop()


def current_tool_context() -> ToolContext:
    stack = getattr(_TOOL_CALLS, "stack", ())
    if not stack or stack[-1] is None:
        raise RuntimeError("current_tool_context() is only valid inside a Python tool handler")
    return stack[-1]


class _InCallback:
    def __init__(self, handle: Optional[int]) -> None:
        self._handle = handle

    def __enter__(self) -> None:
        if not hasattr(_CALLBACK, "handles"):
            _CALLBACK.handles = []
        _CALLBACK.handles.append(self._handle)

    def __exit__(self, *_: Any) -> None:
        _CALLBACK.handles.pop()


def _in_callback_of(handle: Optional[int]) -> bool:
    return handle is not None and handle in getattr(_CALLBACK, "handles", ())


# The stack each Run executes on, the size the Node addon gives its Run
# threads. A Run needs more than some callers' threads have: on Windows the
# main thread of python.exe reserves 2 MB, and a Run that a host tool starts
# from inside another Run (a child Session) overflowed it. The overflow was a
# structured exception ctypes turned into OSError, leaving the child Session's
# Run unfinished, so it could not be closed. Each Run getting its own thread
# also makes nesting depth independent of the caller's stack.
RUN_STACK_BYTES = 8 * 1024 * 1024
# threading.stack_size() is process-wide and read when a thread starts, so it
# is set and restored around one start() under this lock. A thread that other
# code starts inside that window also gets RUN_STACK_BYTES; that is harmless.
_RUN_THREAD_START = threading.Lock()


class _RunThread:
    """One Run's native call on its own thread with ``RUN_STACK_BYTES`` of
    stack, and who closes the Run when it returns.

    The thread is not a daemon: the native call always runs to its end, as it
    did when it ran on the caller's thread, and the interpreter waits for it
    at exit. The caller waits with ``wait``. If that wait is interrupted
    (Ctrl+C raises KeyboardInterrupt out of the join), ``wait`` asks the Run to
    abort and waits for it to end before re-raising, so the Session never
    reports idle while its Run goes on. If the second wait is interrupted too,
    the Run's own thread closes the Run when the native call returns: until
    then the Session stays busy, ``abort()`` still reaches the Run, and
    ``close()`` aborts and waits for it.
    """

    def __init__(self, call: Callable[[], int], close_interrupted: Callable[[], None], keep: Any) -> None:
        self._call = call
        # The buffers the native call borrows (the prompt's arena, the option
        # and result structs): alive until the call returns, also when the
        # caller stopped waiting for it.
        self._keep = keep
        # Closes the Run when the caller stopped waiting for its result.
        self._close_interrupted = close_interrupted
        self._lock = threading.Lock()
        self._returned = False
        self._abandoned = False
        self.status: Optional[int] = None
        self.error: Optional[BaseException] = None
        # The callbacks the caller is inside, as when the Run executed on its
        # thread (a copy: each thread pushes and pops its own list).
        self._callbacks = list(getattr(_CALLBACK, "handles", ()))
        self._thread = threading.Thread(target=self._run, name="metacodes-run")

    def start(self) -> None:
        with _RUN_THREAD_START:
            previous = threading.stack_size(RUN_STACK_BYTES)
            try:
                self._thread.start()
            finally:
                threading.stack_size(previous)

    def _run(self) -> None:
        _CALLBACK.handles = self._callbacks
        try:
            self.status = self._call()
        except BaseException as error:  # the caller reports it
            self.error = error
        finally:
            with self._lock:
                self._returned = True
                abandoned = self._abandoned
            if abandoned:
                self._close_interrupted()

    def _join(self) -> None:
        self._thread.join()

    def wait(self, abort: Callable[[], None]) -> None:
        """Return once the native call has returned. On an interrupt, abort,
        wait again, close the Run and re-raise; on a second interrupt, leave
        closing to the Run's thread and re-raise."""
        try:
            self._join()
            return
        except BaseException:
            abort()
            try:
                self._join()
            except BaseException:
                with self._lock:
                    self._abandoned = not self._returned
                    abandoned = self._abandoned
                if not abandoned:
                    self._close_interrupted()
                raise
            self._close_interrupted()
            raise


class _RunAbort:
    def __init__(self) -> None:
        self.run_id = 0
        self.requested = False
        self.delivered = False
        self.ended = False


_STOP_ABORTED = next(code for code, name in n.STOP_REASONS.items() if name == "aborted")


SHELL_TOOLS = ("Bash", "BashOutput", "KillShell")
_API_KEY_ENV = {
    "anthropic": ("ANTHROPIC_API_KEY",),
    "openai": ("OPENAI_API_KEY",),
    "gemini": ("GEMINI_API_KEY", "GOOGLE_API_KEY"),
    "bedrock": ("AWS_BEARER_TOKEN_BEDROCK",),
}


@dataclass
class Tool:
    """A tool the embedding program implements in Python.

    ``handler`` receives the parsed arguments and returns the result the model
    sees: a ``str``, or any JSON-serialisable value. Raising an exception
    returns its message to the model as an ordinary tool error.
    """

    name: str
    description: str
    handler: Callable[[Dict[str, Any]], Any]
    input_schema: Dict[str, Any] = field(
        default_factory=lambda: {"type": "object", "properties": {}}
    )


def tool(
    name: Optional[str] = None,
    description: Optional[str] = None,
    input_schema: Optional[Dict[str, Any]] = None,
) -> Callable[[Callable[[Dict[str, Any]], Any]], Tool]:
    """Decorator form of :class:`Tool`; the docstring is the default description."""

    def wrap(function: Callable[[Dict[str, Any]], Any]) -> Tool:
        return Tool(
            name=name or function.__name__,
            description=description or (function.__doc__ or "").strip() or function.__name__,
            handler=function,
            input_schema=input_schema or {"type": "object", "properties": {}},
        )

    return wrap


@dataclass(frozen=True)
class WebSearchBackend:
    base_url: str
    model: Optional[str] = None
    api_key: Optional[str] = field(default=None, repr=False)
    auth_scheme: Optional[str] = None

    def _request(self) -> Dict[str, str]:
        if not isinstance(self.base_url, str) or not self.base_url:
            raise TypeError("web_search.base_url must be a non-empty string")
        request = {"base_url": self.base_url}
        for name in ("model", "api_key", "auth_scheme"):
            value = getattr(self, name)
            if value is None:
                continue
            if not isinstance(value, str) or not value:
                raise TypeError("web_search.%s must be a non-empty string" % name)
            request[name] = value
        return request


def _route_request(
    provider_code: int, protocol: int, base_url: str, api_key: str, model: str, web_search: Dict[str, str]
) -> Dict[str, Any]:
    return {
        "provider_kind_code": provider_code,
        "protocol_kind_code": protocol,
        "base_url": base_url,
        "api_key": api_key,
        "model": model,
        "web_search": web_search,
    }


@dataclass
class UiRequest:
    """A request the agent needs answered: a permission or a question."""

    kind: str
    data: Dict[str, Any]

    @property
    def reason(self) -> Optional[str]:
        return self.data.get("reason")

    @property
    def tool_server(self) -> Optional[str]:
        tool = self.data.get("tool")
        return tool.get("server") if isinstance(tool, dict) else None

    def _permission(self, choice: str) -> Dict[str, Any]:
        if self.kind != "permission":
            raise ValueError("not a permission request")
        response: Dict[str, Any] = {
            "permission": choice,
            "request_id": self.data["request_id"],
            "policy_generation": self.data["policy_generation"],
        }
        if choice.endswith("_session"):
            candidate = self.data.get("candidate")
            if not candidate:
                raise ValueError("this request offers no session-scoped answer")
            response["rule_id"] = candidate["rule_id"]
        return response

    def allow_once(self) -> Dict[str, Any]:
        return self._permission("allow_once")

    def allow_session(self) -> Dict[str, Any]:
        return self._permission("allow_session")

    def deny_once(self) -> Dict[str, Any]:
        return self._permission("deny_once")

    def deny_session(self) -> Dict[str, Any]:
        return self._permission("deny_session")

    def allow_tool(self) -> Dict[str, Any]:
        return self._permission("allow_tool")

    def deny_tool(self) -> Dict[str, Any]:
        return self._permission("deny_tool")

    def answer(self, *values: Sequence[str]) -> Dict[str, Any]:
        """Answer an ask_question request: one list of chosen labels per question."""
        if self.kind != "ask_question":
            raise ValueError("not a question request")
        return {"answers": [{"values": list(chosen)} for chosen in values]}


@dataclass
class ModelError:
    """Why a Run stopped with ``stop_reason == "api_error"``.

    ``code`` is the upstream's identifier exactly as sent; the SDK attaches no
    meaning to it. ``message`` is safe to display: redacted and bounded.
    ``retry`` is ``"retryable"``, ``"not_retryable"`` or ``"unknown"``.
    """

    category: str
    message: str
    retry: str
    attempts: int
    code: Optional[str] = None
    type: Optional[str] = None
    http_status: Optional[int] = None
    request_id: Optional[str] = None
    retry_after_ms: Optional[int] = None
    truncated: bool = False
    synthetic_message: bool = False
    elapsed_ms: int = 0


@dataclass
class RunResult:
    text: str
    stop_reason: str
    turns: int
    tool_calls: int
    usage: Dict[str, int]
    segments: List[Dict[str, Any]]
    input_accepted: int = 0
    input_adopted: int = 0
    model_error: Optional[ModelError] = None
    transcript_outcome: str = "none"
    transcript_error: Optional[str] = None


class _RunState:
    """Rebuilds the final answer from output-segment events (ABI "Visible
    assistant output"): ``final`` completes its group together with earlier
    ``continued`` segments; ``discarded`` bytes are dropped."""

    def __init__(self) -> None:
        self.open_chunks: List[str] = []
        self.pending: Dict[int, List[str]] = {}
        self.final_text = ""
        self.segments: List[Dict[str, Any]] = []
        self.model_error: Optional[ModelError] = None
        self.usage = {
            "input_tokens": 0,
            "output_tokens": 0,
            "cache_read_input_tokens": 0,
            "cache_creation_input_tokens": 0,
        }

    def observe(self, tag: str, payload: Any) -> None:
        if tag == "output_segment_begin":
            self.open_chunks = []
        elif tag == "text_chunk":
            self.open_chunks.append(payload)
        elif tag == "output_segment_end":
            text = "".join(self.open_chunks)
            self.open_chunks = []
            disposition = payload.get("disposition")
            group = payload.get("group", 0)
            self.segments.append({"disposition": disposition, "group": group, "text": text})
            if disposition == "continued":
                self.pending.setdefault(group, []).append(text)
            elif disposition == "final":
                self.final_text = "".join(self.pending.pop(group, [])) + text
        elif tag == "model_error" and isinstance(payload, dict):
            self.model_error = ModelError(
                category=payload["category"],
                message=payload["message"],
                retry=payload["retry"],
                attempts=payload["attempts"],
                code=payload.get("code"),
                type=payload.get("type"),
                http_status=payload.get("http_status"),
                request_id=payload.get("request_id"),
                retry_after_ms=payload.get("retry_after_ms"),
                truncated=bool(payload.get("truncated", False)),
                synthetic_message=bool(payload.get("synthetic_message", False)),
                elapsed_ms=int(payload.get("elapsed_ms", 0) or 0),
            )
        elif tag == "usage" and isinstance(payload, dict):
            for key in self.usage:
                self.usage[key] += int(payload.get(key, 0) or 0)


class _NativeHandle:
    _kind: str

    def _open_handle(self) -> None:
        self._handle = ctypes.c_void_p()
        self._handle_lock = threading.Lock()
        self._handle_idle = threading.Condition(self._handle_lock)
        self._handle_callers: List[int] = []
        self._closer: Optional[int] = None

    def _enter_handle(self) -> Union[ctypes.c_void_p, str]:
        with self._handle_lock:
            if self._closer is not None:
                return "the %s is closing" % self._kind
            if not self._handle:
                return "the %s is closed" % self._kind
            self._handle_callers.append(threading.get_ident())
            return self._handle

    def _leave_handle(self) -> None:
        with self._handle_lock:
            self._handle_callers.remove(threading.get_ident())
            if not self._handle_callers:
                self._handle_idle.notify_all()

    @contextlib.contextmanager
    def _borrow_handle(self) -> Iterator[ctypes.c_void_p]:
        handle = self._enter_handle()
        if isinstance(handle, str):
            raise RuntimeError(handle)
        try:
            yield handle
        finally:
            self._leave_handle()

    @contextlib.contextmanager
    def _sole_handle(self, timeout: Optional[float], deadline: Optional[float]) -> Iterator[Optional[ctypes.c_void_p]]:
        me = threading.get_ident()

        def wait_until(done: Callable[[], bool]) -> None:
            remaining = None if deadline is None else max(0.0, deadline - time.monotonic())
            if not self._handle_idle.wait_for(done, remaining):
                raise TimeoutError("a call on the %s did not return within %ss; the %s stays open" % (self._kind, timeout, self._kind))

        with self._handle_lock:
            if me == self._closer or me in self._handle_callers:
                raise RuntimeError("%s.close() cannot be called while this thread is inside another call on the %s" % (self._kind, self._kind))
        try:
            with self._handle_lock:
                wait_until(lambda: self._closer is None)
                if self._handle:
                    self._closer = me
                    wait_until(lambda: not self._handle_callers)
                handle = self._handle or None
            yield handle
        finally:
            with self._handle_lock:
                if self._closer == me:
                    self._closer = None
                    self._handle_idle.notify_all()

    def _destroy_handle(self, destroy: Callable[..., int], handle: ctypes.c_void_p, diagnostic: n.OwnedBytes) -> int:
        statuses: List[int] = []
        try:
            statuses.extend(map(destroy, (handle,), (ctypes.byref(diagnostic),)))
        finally:
            if statuses == [n.STATUS_OK]:
                self._handle = ctypes.c_void_p()
        return statuses[0]


class Runtime(_NativeHandle):
    """An AgentCore Runtime: the tool catalog sessions select from.

    ``tools`` names the built-in tools (``Read``, ``Write``, ``Edit``,
    ``Bash``, ``BashOutput``, ``KillShell``,
    ``WebSearch``, ``WebFetch``, ``AskUserQuestion``, ``ExecuteCode``); ``host_tools`` adds
    :class:`Tool` objects implemented in Python.
    """

    _kind = "Runtime"

    def __init__(
        self,
        tools: Sequence[str] = DEFAULT_TOOLS,
        host_tools: Sequence[Tool] = (),
        library: Optional[str] = None,
        preview: bool = False,
        sessions_dir: Optional[Union[str, os.PathLike[str]]] = None,
    ) -> None:
        if not isinstance(preview, bool):
            raise TypeError("preview must be a boolean")
        resolved_sessions_dir: Optional[str] = None
        if sessions_dir is not None:
            if isinstance(sessions_dir, os.PathLike):
                sessions_dir = os.fspath(sessions_dir)
            if not isinstance(sessions_dir, str):
                raise TypeError("sessions_dir must be a string or path")
            if sessions_dir:
                resolved_sessions_dir = str(Path(sessions_dir).resolve())
        tools = tuple(dict.fromkeys((*tools, "ExecuteCode"))) if preview else tools
        unknown = [name for name in tools if name not in n.BUILTIN_TOOLS]
        if unknown:
            raise ValueError("unknown built-in tools: %s" % ", ".join(unknown))
        self._lib = n.load(library)
        self._open_handle()
        self.tools = tuple(tools)
        self.host_tools = tuple(host_tools)
        self._arena = n.ViewArena()
        self._results: Dict[int, Any] = {}
        self._results_lock = threading.Lock()
        self._pid = os.getpid()
        self._host_calls: List[_HostCall] = []
        self._closing_sessions: Dict[int, _ClosingNotice] = {}
        self._host_calls_lock = threading.Lock()
        self._release_fn = n.HostReleaseFn(self._release_result)
        tool_structs = []
        self._execute_fns = []
        for host_tool in self.host_tools:
            execute = n.HostExecuteFn(self._make_execute(host_tool))
            self._execute_fns.append(execute)
            tool_structs.append(
                n.HostTool(
                    struct_size=ctypes.sizeof(n.HostTool),
                    name=self._arena.view(host_tool.name),
                    description=self._arena.view(host_tool.description),
                    input_schema_json=self._arena.view(json.dumps(host_tool.input_schema)),
                    execute=execute,
                    release_result=self._release_fn,
                )
            )
        builtin, builtin_count = self._arena.views(self.tools)
        config = n.RuntimeConfig(struct_size=ctypes.sizeof(n.RuntimeConfig))
        config.preview = n.PREVIEW_ALL if preview else 0
        if builtin_count:
            config.builtin_tools = builtin
            config.builtin_tool_count = builtin_count
        if tool_structs:
            array = self._arena.keep((n.HostTool * len(tool_structs))(*tool_structs))
            config.host_tools = array
            config.host_tool_count = len(tool_structs)
        if resolved_sessions_dir is not None:
            settings = n.RuntimeSettings(struct_size=ctypes.sizeof(n.RuntimeSettings))
            settings.sessions_dir = self._arena.view(resolved_sessions_dir)
            config.settings = ctypes.pointer(self._arena.keep(settings))
        handle = ctypes.c_void_p()
        diagnostic = n.OwnedBytes()
        status = self._lib.api.runtime.contents.create(
            ctypes.byref(config), None, ctypes.byref(handle), ctypes.byref(diagnostic)
        )
        self._lib.check("runtime.create", status, diagnostic)
        self._handle = handle
        self._sessions: List["Session"] = []
        with _LIVE_RUNTIMES_LOCK:
            _LIVE_RUNTIMES[id(self)] = self

    def _publish(self, owned: n.OwnedBytes, data: bytes) -> None:
        if not data:
            owned.ptr = None
            owned.len = 0
            return
        buffer = ctypes.create_string_buffer(data, len(data))
        address = ctypes.addressof(buffer)
        with self._results_lock:
            self._results[address] = buffer
        owned.ptr = address
        owned.len = len(data)

    def _release_result(self, _ctx: Any, owned: Any) -> None:
        address = owned.contents.ptr
        if address:
            with self._results_lock:
                self._results.pop(address, None)

    def _close_host_calls(self, session: int, reason: str) -> None:
        with self._host_calls_lock:
            self._closing_sessions[session] = _ClosingNotice(threading.get_ident(), reason)
            pending = [call for call in self._host_calls if call.session == session]
        for call in pending:
            call.finish(n.HOST_FAILED, reason.encode("utf-8"))

    def _reopen_host_calls(self, session: int) -> None:
        with self._host_calls_lock:
            notice = self._closing_sessions.get(session)
            if notice is not None and notice.thread == threading.get_ident():
                del self._closing_sessions[session]

    def _make_execute(self, host_tool: Tool) -> Callable[..., int]:
        def execute(_ctx: Any, run: Any, arguments: n.BytesView, out: Any) -> int:
            context = None
            session = run.contents.session if run else None
            if run:
                job = n.view_bytes(run.contents.job_id)
                context = ToolContext(
                    session_id=n.view_bytes(run.contents.session_id).decode("utf-8"),
                    run_id=run.contents.run_id,
                    job_id=job.decode("utf-8") if job else None,
                )
            raw = n.view_bytes(arguments)
            if context is None or context.job_id is None:
                with _InCallback(session), _InToolCall(context):
                    status, data = run_tool(raw)
            else:
                status, data = run_in_background(session, context, raw)
            self._publish(out.contents, data)
            return status

        def run_tool(raw: bytes) -> Any:
            try:
                parsed = json.loads(raw.decode("utf-8")) if raw else {}
                value = host_tool.handler(parsed)
                text = value if isinstance(value, str) else json.dumps(value)
                return n.HOST_OK, text.encode("utf-8")
            except Exception as error:  # the model sees the message as a tool error
                return n.HOST_FAILED, ("%s: %s" % (type(error).__name__, error)).encode("utf-8")

        def run_in_background(session: int, context: ToolContext, raw: bytes) -> Any:
            call = _HostCall(session)
            with self._host_calls_lock:
                notice = self._closing_sessions.get(session)
                if notice is None:
                    self._host_calls.append(call)
            if notice is not None:
                return n.HOST_FAILED, notice.reason.encode("utf-8")

            def handle() -> None:
                if call.answered():
                    return
                result = (n.HOST_FAILED, b"the Host tool handler did not return")
                try:
                    with _InCallback(session), _InToolCall(context):
                        result = run_tool(raw)
                finally:
                    call.finish(*result)

            try:
                try:
                    threading.Thread(target=handle, name="metacodes-host-tool", daemon=True).start()
                except Exception as error:
                    call.finish(n.HOST_FAILED, ("%s: %s" % (type(error).__name__, error)).encode("utf-8"))
                call.wait()
            finally:
                with self._host_calls_lock:
                    self._host_calls.remove(call)
            return call.status, call.data

        return execute

    def session(self, model: str, **options: Any) -> "Session":
        """Create a :class:`Session`; see its constructor for ``options``."""
        return Session(self, model, **options)

    def connect_configured(self, request: Dict[str, Any]) -> Dict[str, Any]:
        arena = n.ViewArena()
        output = n.OwnedBytes()
        diagnostic = n.OwnedBytes()
        with self._borrow_handle() as handle:
            status = self._lib.api.mcp.contents.connect_configured(
                handle, arena.view(json.dumps(request)), ctypes.byref(output), ctypes.byref(diagnostic)
            )
        data = self._lib.take_bytes(output)
        self._lib.check("mcp.connect_configured", status, diagnostic)
        return json.loads(data.decode("utf-8"))

    def describe_mcp(self) -> Dict[str, Any]:
        output = n.OwnedBytes()
        diagnostic = n.OwnedBytes()
        with self._borrow_handle() as handle:
            status = self._lib.api.mcp.contents.describe(handle, ctypes.byref(output), ctypes.byref(diagnostic))
        data = self._lib.take_bytes(output)
        self._lib.check("mcp.describe", status, diagnostic)
        return json.loads(data.decode("utf-8"))

    def _transcript_call(self, operation: str, fn: Any, request: Dict[str, Any]) -> Dict[str, Any]:
        arena = n.ViewArena()
        output = n.OwnedBytes()
        diagnostic = n.OwnedBytes()
        with self._borrow_handle() as handle:
            status = fn(handle, arena.view(json.dumps(request)), ctypes.byref(output), ctypes.byref(diagnostic))
        data = self._lib.take_bytes(output)
        self._lib.check(operation, status, diagnostic, data)
        return json.loads(data.decode("utf-8"))

    def list_sessions(self, request: Dict[str, Any]) -> Dict[str, Any]:
        return self._transcript_call("transcript.list_sessions", self._lib.api.transcript.contents.list_sessions, request)

    def resolve_session_id(self, request: Dict[str, Any]) -> Dict[str, Any]:
        return self._transcript_call("transcript.resolve_session_id", self._lib.api.transcript.contents.resolve_session_id, request)

    def rename_session(self, request: Dict[str, Any]) -> Dict[str, Any]:
        return self._transcript_call("transcript.rename_session", self._lib.api.transcript.contents.rename_session, request)

    def set_archived(self, request: Dict[str, Any]) -> Dict[str, Any]:
        return self._transcript_call("transcript.set_archived", self._lib.api.transcript.contents.set_archived, request)

    def migrate_sessions(self, request: Dict[str, Any]) -> Dict[str, Any]:
        return self._transcript_call("transcript.migrate_sessions", self._lib.api.transcript.contents.migrate_sessions, request)

    def session_occupancy(self, request: Dict[str, Any]) -> Dict[str, Any]:
        return self._transcript_call("transcript.session_occupancy", self._lib.api.transcript.contents.session_occupancy, request)

    def request_handoff(self, request: Dict[str, Any]) -> Dict[str, Any]:
        return self._transcript_call("transcript.request_handoff", self._lib.api.transcript.contents.request_handoff, request)

    def delete_session(self, request: Dict[str, Any]) -> Dict[str, Any]:
        return self._transcript_call("transcript.delete_session", self._lib.api.transcript.contents.delete_session, request)

    def import_session(self, request: Dict[str, Any]) -> Dict[str, Any]:
        return self._transcript_call("transcript.import_session", self._lib.api.transcript.contents.import_session, request)

    def import_progress(self, copy_id: str) -> Dict[str, Any]:
        slot = n.optional_slot(self._lib.api.transcript.contents, "import_progress")
        if slot is None:
            raise RuntimeError("transcript.import_progress is unavailable in this library")
        return self._transcript_call("transcript.import_progress", slot, {"copy_id": copy_id})

    def describe_directories(self) -> Dict[str, Any]:
        return self._transcript_call("runtime.describe_directories", self._lib.api.runtime.contents.describe_directories, {})

    def close(self, timeout: Optional[float] = None) -> None:
        """Close every Session (see :meth:`Session.close`; ``timeout`` applies
        to each), wait (``timeout`` seconds again) for the calls other threads
        have made on the Runtime, then destroy it. New calls raise RuntimeError
        from the start of that wait. The handle is kept on a timeout and when
        AgentCore refuses, so ``close()`` can be retried."""
        if not self._handle:
            return
        for session in list(self._sessions):
            session.close(timeout)
        deadline = None if timeout is None else time.monotonic() + timeout
        with self._sole_handle(timeout, deadline) as handle:
            if handle is None:
                return
            diagnostic = n.OwnedBytes()
            status = self._destroy_handle(self._lib.api.runtime.contents.destroy, handle, diagnostic)
            if status == n.STATUS_OK:
                with _LIVE_RUNTIMES_LOCK:
                    _LIVE_RUNTIMES.pop(id(self), None)
        self._lib.check("runtime.destroy", status, diagnostic)

    def __enter__(self) -> "Runtime":
        return self

    def __exit__(self, *_: Any) -> None:
        self.close()


class _ConstraintBridge:
    def __init__(self, session, callback):
        self.session = session
        self.callback = callback
        self.gate_fn = n.OnRequestGateFn(self._gate)
        self.retain_fn = n.ConstraintRetainFn(self._retain)
        self.release_fn = n.ConstraintReleaseFn(self._release)

    def _record_error(self, error, run_id=None):
        if run_id == self.session._active_run_id:
            if self.session._callback_error is None:
                self.session._callback_error = error
        elif self.session._idle_callback_error is None:
            self.session._idle_callback_error = error

    def _retain(self, _):
        try:
            with self.session._constraint_lock:
                self.session._constraint_contexts[id(self)] = self
            return n.STATUS_OK
        except BaseException as error:
            self._record_error(error, self.session._active_run_id)
            return n.STATUS_CALLBACK_FAILED

    def _release(self, _):
        try:
            with self.session._constraint_lock:
                self.session._constraint_contexts.pop(id(self), None)
        except BaseException as error:
            self._record_error(error)

    def _gate(self, _, context, bound):
        run_id = None
        try:
            with _InCallback(self.session._handle.value):
                identity = context.contents
                run_id = identity.run_id
                limit = bound.contents
                answer = self.callback({
                    "session_id": n.view_bytes(identity.session_id).decode("utf-8"),
                    "run_id": run_id,
                    "max_input_tokens": limit.max_input_tokens,
                    "max_output_tokens": limit.max_output_tokens,
                })
                if not isinstance(answer, bool):
                    if hasattr(answer, "close") and hasattr(answer, "__await__"):
                        answer.close()
                    raise TypeError("request_gate must return a synchronous bool")
                return int(answer)
        except BaseException as error:
            self._record_error(error, run_id)
            return 2


def _model_capabilities(arena: n.ViewArena, entries: Sequence[ModelCapability]):
    if len(entries) > n.MAX_MODEL_CAPABILITIES:
        raise ValueError("model_capabilities allows up to %d models" % n.MAX_MODEL_CAPABILITIES)
    models = arena.keep((n.ModelCapability * len(entries))())
    for target, source in zip(models, entries):
        model = source.get("model")
        if not isinstance(model, str) or not model:
            raise TypeError("model must be a non-empty string")
        target.struct_size = ctypes.sizeof(n.ModelCapability)
        target.model = arena.view(model)
        if "image_input" in source:
            if type(source["image_input"]) is not bool:
                raise TypeError("image_input must be a bool")
            target.image_input_code = n.CAPABILITY_SUPPORTED if source["image_input"] else n.CAPABILITY_UNSUPPORTED
        input_limit = source.get("max_input_tokens", 0)
        output_limit = source.get("max_tokens", 0)
        for limit in (input_limit, output_limit):
            if type(limit) is not int or not 0 <= limit < (1 << 32):
                raise ValueError("model token limits must be unsigned 32-bit integers")
        if input_limit or output_limit:
            profile = n.ModelProfile(
                struct_size=ctypes.sizeof(n.ModelProfile), max_input_tokens=input_limit, max_tokens=output_limit
            )
            target.profile = ctypes.pointer(arena.keep(profile))
        elif not target.image_input_code:
            raise ValueError("model capability requires image_input or a nonzero token limit")
    return models, len(models)


class Session(_NativeHandle):
    """One agent conversation. Runs are synchronous and one at a time.

    ``provider`` is ``anthropic``, ``openai``, ``gemini`` or ``bedrock``. ``base_url`` is the
    full endpoint (empty means the provider's official one, or Metask's for
    ``anthropic``); ``api_key``
    defaults to the provider's usual environment variable, then
    ``METACODES_API_KEY``. ``tools`` selects from the Runtime's tools (default:
    all of them, minus shell tools when ``shell`` is ``disabled``).
    ``permission_mode`` is ``default``, ``accept_edits``, ``auto``,
    ``dont_ask`` or ``full_access``; ``shell`` is ``disabled``, ``sandboxed``
    or ``unrestricted``. ``on_ui_request`` receives a :class:`UiRequest` and
    returns its answer (for example ``request.allow_once()``), or ``None``
    when no answer is available.
    """

    _kind = "Session"

    def __init__(
        self,
        runtime: Runtime,
        model: str,
        *,
        provider: str = "anthropic",
        api_key: Optional[str] = None,
        base_url: Optional[str] = None,
        workspace: str = ".",
        workspace_home: Optional[str] = None,
        new_session_id: str = "",
        initial_goal_json: str = "",
        persist_transcript: bool = False,
        auto_title: Optional[bool] = None,
        sync_gate: bool = False,
        diagnostic_events: bool = False,
        extended_events: bool = False,
        background_host_tools: bool = True,
        has_pending_input: Optional[Callable[[Dict[str, Any]], bool]] = None,
        tools: Optional[Sequence[str]] = None,
        permission_mode: str = "default",
        shell: str = "disabled",
        openai_protocol: Optional[str] = None,
        allow: Sequence[str] = (),
        ask: Sequence[str] = (),
        deny: Sequence[str] = (),
        model_capabilities: Sequence[ModelCapability] = (),
        web_search: Optional[WebSearchBackend] = None,
        on_event: Optional[Callable[[Dict[str, Any]], None]] = None,
        on_ui_request: Optional[Callable[[UiRequest], Optional[Dict[str, Any]]]] = None,
    ) -> None:
        if not isinstance(persist_transcript, bool):
            raise TypeError("persist_transcript must be a boolean")
        if not isinstance(sync_gate, bool):
            raise TypeError("sync_gate must be a boolean")
        if auto_title is not None and not isinstance(auto_title, bool):
            raise TypeError("auto_title must be a boolean or None")
        if not isinstance(diagnostic_events, bool) or not isinstance(extended_events, bool):
            raise TypeError("diagnostic_events and extended_events must be booleans")
        if not isinstance(background_host_tools, bool):
            raise TypeError("background_host_tools must be a boolean")
        if has_pending_input is not None and not callable(has_pending_input):
            raise TypeError("has_pending_input must be callable")
        if provider not in n.PROVIDERS:
            raise ValueError("provider must be one of %s" % ", ".join(n.PROVIDERS))
        permission_code = n.permission_mode_code(permission_mode)
        if permission_code is None:
            raise ValueError("permission_mode must be one of %s" % ", ".join(n.PERMISSION_MODES))
        if shell not in n.SHELL_POLICIES:
            raise ValueError("shell must be one of %s" % ", ".join(n.SHELL_POLICIES))
        protocol = n.PROTOCOL_DEFAULT
        if openai_protocol not in (None, "chat_completions", "responses"):
            raise ValueError("openai_protocol must be chat_completions or responses")
        if openai_protocol == "responses":
            if provider != "openai":
                raise ValueError("openai_protocol applies to provider='openai' only")
            protocol = n.OPENAI_PROTOCOL_RESPONSES
        if web_search is not None and not isinstance(web_search, WebSearchBackend):
            raise TypeError("web_search must be a WebSearchBackend")
        search_request = web_search._request() if web_search is not None else None
        if api_key is None:
            for name in _API_KEY_ENV[provider] + ("METACODES_API_KEY",):
                if os.environ.get(name):
                    api_key = os.environ[name]
                    break
        if search_request is not None and not api_key:
            raise ValueError("web_search needs the Session's api_key")
        if tools is None:
            tools = list(runtime.tools) + [host_tool.name for host_tool in runtime.host_tools]
            if shell == "disabled":
                tools = [name for name in tools if name not in SHELL_TOOLS]
        self._runtime = runtime
        self._lib = runtime._lib
        self.model = model
        self._on_event = on_event
        self._on_ui_request = on_ui_request
        self._run_lock = threading.Lock()
        self._open_handle()
        self._next_run_id = 1
        self._active_run_id = 0
        self._active_run: Optional[_RunAbort] = None
        self._abort_lock = threading.Lock()
        self._next_input_id = 1
        self._state: Optional[_RunState] = None
        self._run_on_event: Optional[Callable[[Dict[str, Any]], None]] = None
        self._callback_error: Optional[BaseException] = None
        self._idle_callback_error: Optional[BaseException] = None
        self._has_pending_input = has_pending_input
        self._constraint_lock = threading.Lock()
        self._constraint_contexts = {}
        self._responses: Dict[int, Any] = {}
        self._responses_lock = threading.Lock()

        arena = n.ViewArena()
        host = n.SessionHostConfig(struct_size=ctypes.sizeof(n.SessionHostConfig))
        host.provider_kind_code = n.PROVIDERS[provider]
        host.protocol_kind_code = protocol
        host.permission_mode_code = permission_code
        host.shell_policy_code = n.SHELL_POLICIES[shell]
        host.api_key = arena.view(api_key or "")
        host.base_url = arena.view(base_url or "")
        host.workspace_root = arena.view(str(Path(workspace).resolve()))
        host.workspace_home = arena.view(str(Path(workspace_home).resolve()) if workspace_home else "")
        selected, selected_count = arena.views(tools)
        if selected_count:
            host.allowed_tools = selected
            host.allowed_tool_count = selected_count
        if allow or ask or deny:
            rules = n.PermissionRuleSet(struct_size=ctypes.sizeof(n.PermissionRuleSet))
            rules.allow, rules.allow_count = arena.views(allow)
            rules.ask, rules.ask_count = arena.views(ask)
            rules.deny, rules.deny_count = arena.views(deny)
            host.permission_rules = ctypes.pointer(arena.keep(rules))
        if model_capabilities:
            host.model_capabilities, host.model_capability_count = _model_capabilities(arena, model_capabilities)
        config = n.SessionCreateConfig(struct_size=ctypes.sizeof(n.SessionCreateConfig))
        config.host = ctypes.pointer(host)
        config.model = arena.view(model)
        config.new_session_id = arena.view(new_session_id)
        config.persist_transcript = 1 if persist_transcript else 0
        if auto_title is None:
            config.auto_title_code = n.AUTO_TITLE_DEFAULT
        else:
            config.auto_title_code = n.AUTO_TITLE_ON if auto_title else n.AUTO_TITLE_OFF
        config.sync_gate_code = n.SYNC_GATE_ON if sync_gate else n.SYNC_GATE_OFF

        self._event_fn = n.OnEventFn(self._event)
        self._ui_fn = n.OnUiRequestFn(self._ui_request)
        self._release_fn = n.ReleaseResponseFn(self._release_response)
        callbacks = n.SessionCallbacks(struct_size=ctypes.sizeof(n.SessionCallbacks))
        callbacks.on_event = self._event_fn
        callbacks.on_ui_request = self._ui_fn
        callbacks.release_response = self._release_fn
        self._pending_fn = n.OnPendingInputFn(self._pending_input) if has_pending_input is not None else None
        if self._pending_fn is not None:
            callbacks.on_pending_input = self._pending_fn
        callbacks.flags = (
            (n.CALLBACK_FLAG_DIAGNOSTIC_EVENTS if diagnostic_events else 0)
            | (n.CALLBACK_FLAG_EXTENDED_EVENTS if extended_events else 0)
            | (n.CALLBACK_FLAG_BACKGROUND_HOST_TOOLS if background_host_tools else 0)
        )
        handle = ctypes.c_void_p()
        diagnostic = n.OwnedBytes()
        if initial_goal_json:
            control = self._lib.api.session_control.contents
            if n.optional_slot(control, "initialize") is None:
                raise RuntimeError("Session initialization is unavailable in this library")
            initialize = n.SessionInitializeConfig(struct_size=ctypes.sizeof(n.SessionInitializeConfig))
            initialize.create_config = ctypes.pointer(config)
            initialize.initial_goal_json = arena.view(initial_goal_json)
            with runtime._borrow_handle() as runtime_handle:
                status = control.initialize(runtime_handle, ctypes.byref(initialize), ctypes.byref(callbacks), ctypes.byref(handle), None, ctypes.byref(diagnostic))
        else:
            with runtime._borrow_handle() as runtime_handle:
                status = self._lib.api.session.contents.create(
                    runtime_handle,
                    ctypes.byref(config),
                    ctypes.byref(callbacks),
                    ctypes.byref(handle),
                    ctypes.byref(diagnostic),
                )
        self._lib.check("session.create", status, diagnostic)
        self._handle = handle
        if search_request is not None:
            try:
                self._set_route(_route_request(n.PROVIDERS[provider], protocol, base_url or "", api_key, model, search_request))
            except BaseException:
                destroyed = n.OwnedBytes()
                self._lib.api.session.contents.destroy(self._handle, ctypes.byref(destroyed))
                self._lib.take_diagnostic(destroyed)
                self._handle = ctypes.c_void_p()
                raise
        runtime._sessions.append(self)

    def _set_route(self, route: Dict[str, Any]) -> Dict[str, Any]:
        arena = n.ViewArena()
        output = n.OwnedBytes()
        diagnostic = n.OwnedBytes()
        with self._borrow_handle() as handle:
            status = self._lib.api.session_control.contents.set_route(
                handle, arena.view(json.dumps(route)), ctypes.byref(output), ctypes.byref(diagnostic)
            )
        data = self._lib.take_bytes(output)
        self._lib.check("session.set_route", status, diagnostic)
        return json.loads(data.decode("utf-8"))

    # Callbacks run on AgentCore threads; ctypes takes the GIL for them.

    def _event(self, _ctx: Any, _run: Any, view: n.BytesView) -> int:
        if not _run:
            reason = _CLOSING_NOTICES.get(n.view_bytes(view))
            if reason is not None:
                self._runtime._close_host_calls(self._handle.value, reason)
                return n.EVENT_CONTINUE
        with _InCallback(self._handle.value):
            if _run:
                self._resend_abort(_run.contents)
            return self._dispatch_event(view, bool(_run))

    def _resend_abort(self, run: Any) -> None:
        with self._abort_lock:
            record = self._active_run
            if (record is None or not record.requested or record.delivered or record.run_id != run.run_id
                    or run.session != self._handle.value):
                return
            record.delivered = True
        self._send_abort(run.run_id)

    def _dispatch_event(self, view: n.BytesView, is_run_event: bool = True) -> int:
        try:
            event = json.loads(n.view_bytes(view).decode("utf-8"))
            if isinstance(event, dict) and len(event) == 1:
                tag, payload = next(iter(event.items()))
                if is_run_event and self._state is not None:
                    self._state.observe(tag, payload)
            for listener in (self._on_event, self._run_on_event if is_run_event else None):
                if listener is not None:
                    listener(event)
        except BaseException as error:
            # A broken listener must not poison the Session: stop the Run and
            # re-raise from run() once AgentCore has returned.
            if is_run_event:
                if self._callback_error is None:
                    self._callback_error = error
                self._abort_active()
            elif self._idle_callback_error is None:
                self._idle_callback_error = error
        return n.EVENT_CONTINUE

    def _pending_input(self, _ctx: Any, run: Any) -> int:
        with _InCallback(self._handle.value):
            try:
                identity = run.contents
                pending = self._has_pending_input({
                    "session_id": n.view_bytes(identity.session_id).decode("utf-8"),
                    "run_id": identity.run_id,
                })
                if not isinstance(pending, bool):
                    raise TypeError("has_pending_input must return a bool")
                return int(pending)
            except BaseException as error:
                if self._callback_error is None:
                    self._callback_error = error
                return 2

    def _raise_idle_callback_error(self) -> None:
        error, self._idle_callback_error = self._idle_callback_error, None
        if error is not None:
            raise error

    def _ui_request(self, _ctx: Any, _run: Any, view: n.BytesView, out: Any) -> int:
        with _InCallback(self._handle.value):
            return self._answer_ui_request(view, out)

    def _answer_ui_request(self, view: n.BytesView, out: Any) -> int:
        out.contents.ptr = None
        out.contents.len = 0
        if self._on_ui_request is None:
            return n.UI_UNAVAILABLE
        try:
            data = json.loads(n.view_bytes(view).decode("utf-8"))
            if "ask_question" in data:
                request = UiRequest("ask_question", {"questions": data["ask_question"]})
            else:
                request = UiRequest("permission", data.get("permission", data))
            answer = self._on_ui_request(request)
            if answer is None:
                return n.UI_UNAVAILABLE
            encoded = json.dumps(answer).encode("utf-8")
            buffer = ctypes.create_string_buffer(encoded, len(encoded))
            address = ctypes.addressof(buffer)
            with self._responses_lock:
                self._responses[address] = buffer
            out.contents.ptr = address
            out.contents.len = len(encoded)
            return n.UI_ANSWERED
        except BaseException as error:
            if self._callback_error is None:
                self._callback_error = error
            return n.UI_UNAVAILABLE

    def _release_response(self, _ctx: Any, owned: Any) -> None:
        address = owned.contents.ptr
        if address:
            with self._responses_lock:
                self._responses.pop(address, None)

    def _abort_active(self) -> None:
        self._abort_run(self._active_run)

    def _abort_run(self, record: Optional[_RunAbort]) -> None:
        if record is None:
            return
        with self._abort_lock:
            if record.ended or record.delivered:
                return
            record.requested = True
            run_id = record.run_id
        if run_id and n.STATUS_NAMES.get(self._send_abort(run_id)) in ("OK", "TOO_LATE"):
            with self._abort_lock:
                record.delivered = True

    def _send_abort(self, run_id: int) -> Optional[int]:
        handle = self._enter_handle()
        if isinstance(handle, str):
            return None
        try:
            diagnostic = n.OwnedBytes()
            status = self._lib.api.session.contents.abort(
                handle, run_id, n.ABORT_USER_REQUEST, ctypes.byref(diagnostic)
            )
        finally:
            self._leave_handle()
        self._lib.take_diagnostic(diagnostic)
        return status

    def _finish_run(self) -> None:
        """End the active Run's bookkeeping and free the Session for the next
        Run or close(). Called exactly once per Run, after its native call
        returned."""
        with self._abort_lock:
            if self._active_run is not None:
                self._active_run.ended = True
            self._active_run = None
        self._active_run_id = 0
        self._run_on_event = None
        self._state = None
        self._callback_error = None
        self._run_lock.release()

    def run(
        self,
        prompt: str,
        *,
        max_turns: Optional[int] = None,
        stream_retry_budget: int = 0,
        on_event: Optional[Callable[[Dict[str, Any]], None]] = None,
        constraints: Optional[Dict[str, Any]] = None,
        request_gate: Optional[Callable[[Dict[str, Any]], bool]] = None,
    ) -> RunResult:
        """Run one prompt to completion and return the final answer.

        Every request is sent once more by itself when its stream breaks off
        without an answer (a stall, a dropped connection, a stream that ended
        early) before any tool call started. ``stream_retry_budget`` (0 to 8,
        default 0) is how many more times the Run may send a request again
        after that, a started tool call included. Each retry is announced: the
        attempt's segment ends ``discarded``, a ``thinking_discarded`` event
        takes back any thinking that was shown, and a ``retry_notice`` follows
        before a cancellable 1000 ms then 3000 ms backoff.

        The Run executes on its own thread (``RUN_STACK_BYTES`` of stack);
        this call waits for it. An interrupt while waiting (Ctrl+C) aborts the
        Run and waits for it to end before it propagates; a second interrupt
        stops the wait, and the Session stays busy until the Run ends.
        """
        return self._run_input(prompt, n.RUN_INPUT_TEXT, max_turns, stream_retry_budget, on_event, constraints, request_gate)

    def continue_history(
        self, *, max_turns: Optional[int] = None, stream_retry_budget: int = 0,
        on_event: Optional[Callable[[Dict[str, Any]], None]] = None,
        constraints: Optional[dict] = None, request_gate: Optional[Callable] = None,
    ) -> RunResult:
        return self._run_input(None, n.RUN_INPUT_CONTINUE_HISTORY, max_turns, stream_retry_budget, on_event, constraints, request_gate)

    def _run_input(self, prompt, kind_code, max_turns, stream_retry_budget, on_event, constraints=None, request_gate=None, run=None) -> RunResult:
        record = _RunAbort() if run is None else run
        if not self._handle:
            raise RuntimeError("session is closed")
        if not self._run_lock.acquire(blocking=False):
            raise RuntimeError("a Run is already active on this session")
        started = False
        try:
            arena = n.ViewArena()
            run_input = n.RunInput(struct_size=ctypes.sizeof(n.RunInput), kind_code=kind_code)
            if kind_code == n.RUN_INPUT_TEXT:
                run_input.text = arena.view(prompt)
            options = n.RunOptions(struct_size=ctypes.sizeof(n.RunOptions))
            turns = DEFAULT_MAX_TURNS if max_turns is None else int(max_turns)
            if not 1 <= turns <= n.MAX_TURNS:
                raise ValueError("max_turns must be between 1 and %d" % n.MAX_TURNS)
            options.max_turns = turns
            budget = int(stream_retry_budget)
            if not 0 <= budget <= n.MAX_STREAM_RETRY_BUDGET:
                raise ValueError("stream_retry_budget must be between 0 and %d" % n.MAX_STREAM_RETRY_BUDGET)
            options.stream_retry_budget = budget
            descriptor = None
            bridge = None
            if constraints is not None or request_gate is not None:
                table = self._lib.api.session.contents
                if n.optional_slot(table, "run_input_constrained") is None:
                    raise RuntimeError("the AgentCore library has no per-Run constraints extension")
                if constraints is not None and not isinstance(constraints, dict):
                    raise TypeError("constraints must be a dict")
                descriptor = n.RunConstraints(struct_size=ctypes.sizeof(n.RunConstraints))
                descriptor.policy_json = arena.view(json.dumps(constraints or {}))
                if request_gate is not None:
                    if not callable(request_gate):
                        raise TypeError("request_gate must be callable")
                    bridge = _ConstraintBridge(self, request_gate)
                    descriptor.on_request = bridge.gate_fn
                    descriptor.retain = bridge.retain_fn
                    descriptor.release = bridge.release_fn
            result = n.RunResult(struct_size=ctypes.sizeof(n.RunResult))
            diagnostic = n.OwnedBytes()
            run_id = self._next_run_id
            self._next_run_id += 1
            self._state = _RunState()
            self._run_on_event = on_event
            self._callback_error = None
            self._active_run_id = run_id
            with self._abort_lock:
                record.run_id = run_id
                self._active_run = record
            handle = self._handle

            def close_interrupted() -> None:
                self._lib.take_diagnostic(diagnostic)  # nobody reads this Run's result
                self._finish_run()

            def invoke():
                with self._abort_lock:
                    if record.requested:
                        result.stop_reason_code = _STOP_ABORTED
                        return n.STATUS_OK
                args = (handle, run_id, ctypes.byref(run_input), ctypes.byref(options))
                tail = (ctypes.byref(result), ctypes.byref(diagnostic))
                if descriptor is None:
                    return self._lib.api.session.contents.run_input(*args, *tail)
                return self._lib.api.session.contents.run_input_constrained(*args, ctypes.byref(descriptor), *tail)

            call = _RunThread(
                invoke, close_interrupted,
                keep=(arena, run_input, options, descriptor, bridge, result, diagnostic),
            )
            call.start()
            started = True
        finally:
            if not started:
                self._finish_run()
        # From here the Run is closed exactly once: by _RunThread on an
        # interrupt, otherwise below.
        call.wait(lambda: self._abort_run(record))
        try:
            state = self._state
            callback_error = self._callback_error
        finally:
            self._finish_run()
        if call.error is not None:
            self._lib.take_diagnostic(diagnostic)
            raise call.error
        if callback_error is not None:
            self._lib.take_diagnostic(diagnostic)
            raise callback_error
        self._lib.check("session.run_input", call.status, diagnostic)
        return RunResult(
            text=state.final_text,
            stop_reason=n.STOP_REASONS.get(result.stop_reason_code, str(result.stop_reason_code)),
            turns=result.turns,
            tool_calls=result.tool_calls,
            usage=state.usage,
            segments=state.segments,
            input_accepted=result.input_accepted_count,
            input_adopted=result.input_adopted_count,
            model_error=state.model_error,
            transcript_outcome=n.TRANSCRIPT_OUTCOMES.get(result.transcript_outcome_code, str(result.transcript_outcome_code)),
            transcript_error=n.TRANSCRIPT_ERRORS.get(result.transcript_error_code, str(result.transcript_error_code)),
        )

    def stream(
        self, prompt: str, *, max_turns: Optional[int] = None, stream_retry_budget: int = 0,
        constraints: Optional[dict] = None, request_gate: Optional[Callable] = None,
    ) -> "EventStream":
        """Run ``prompt`` on a background thread and iterate over its events.

        The Run starts when iteration begins, so a stream that is never
        iterated never runs, and until then :meth:`abort` on the Session does
        nothing to it and :meth:`submit` raises. Iterating yields each event
        dict as it arrives; afterwards ``stream.result`` holds the
        :class:`RunResult`.
        ``stream.abort()`` before iteration ends the stream ``aborted`` without
        starting the Run. ``stream_retry_budget`` is :meth:`run`'s.
        """
        return EventStream(self, prompt, max_turns, stream_retry_budget, constraints, request_gate)

    def abort(self) -> None:
        """Ask the active Run to stop; it returns with stop_reason 'aborted'."""
        self._abort_active()

    def abort_shell(self, operation_id: int) -> None:
        table = self._lib.api.session.contents
        if n.optional_slot(table, "abort_shell") is None:
            raise RuntimeError("the AgentCore library has no shell abort extension")
        diagnostic = n.OwnedBytes()
        with self._borrow_handle() as handle:
            status = table.abort_shell(handle, int(operation_id), ctypes.byref(diagnostic))
        self._lib.check("session.abort_shell", status, diagnostic)

    def submit(self, text: str) -> int:
        """Hand the active Run more user text; returns its acceptance sequence."""
        run_id = self._active_run_id
        if not run_id:
            raise RuntimeError("no active Run")
        arena = n.ViewArena()
        submitted = n.SubmittedInput(struct_size=ctypes.sizeof(n.SubmittedInput))
        submitted.input_id = self._next_input_id
        self._next_input_id += 1
        submitted.text = arena.view(text)
        receipt = n.InputReceipt(struct_size=ctypes.sizeof(n.InputReceipt))
        diagnostic = n.OwnedBytes()
        with self._borrow_handle() as handle:
            status = self._lib.api.session.contents.submit_input(
                handle, run_id, ctypes.byref(submitted), ctypes.byref(receipt), ctypes.byref(diagnostic)
            )
        self._lib.check("session.submit_input", status, diagnostic)
        return receipt.sequence

    def update_credential(self, api_key: str) -> None:
        """Replace the provider credential in place (AgentCore Revision 25).

        Every request sent after this returns uses ``api_key``: the next turn
        of a Run already going, a retry, a compaction, a Skill, a request
        still waiting for a connection. A request already sent keeps the old
        key and is not interrupted. Safe from any thread and from this Session's own
        callbacks (a host tool, ``on_event``, ``on_ui_request``); while
        :meth:`close` is destroying the Session it raises RuntimeError. The provider,
        endpoint and model stay. ``api_key`` is 1 to 16384 bytes of printable
        ASCII; anything else raises AgentCoreError and keeps the previous key.
        """
        arena = n.ViewArena()
        diagnostic = n.OwnedBytes()
        with self._borrow_handle() as handle:
            status = self._lib.api.session.contents.update_credential(
                handle, arena.view(api_key), ctypes.byref(diagnostic)
            )
        self._lib.check("session.update_credential", status, diagnostic)

    def describe(self) -> Dict[str, Any]:
        """The Session's description as AgentCore reports it (JSON)."""
        output = n.OwnedBytes()
        diagnostic = n.OwnedBytes()
        with self._borrow_handle() as handle:
            status = self._lib.api.session_control.contents.describe(
                handle, ctypes.byref(output), ctypes.byref(diagnostic)
            )
        if status != n.STATUS_OK:
            self._lib.take_bytes(output)
        self._lib.check("session.describe", status, diagnostic)
        return json.loads(self._lib.take_bytes(output).decode("utf-8"))

    def rename_session(self, custom_title: str) -> Dict[str, Any]:
        if not isinstance(custom_title, str):
            raise TypeError("custom_title must be a string")
        control = self._lib.api.session_control.contents
        if n.optional_slot(control, "rename_session") is None:
            raise RuntimeError("session.rename_session is unavailable in this library")
        arena = n.ViewArena()
        output = n.OwnedBytes()
        diagnostic = n.OwnedBytes()
        with self._borrow_handle() as handle:
            status = control.rename_session(
                handle, arena.view(json.dumps({"custom_title": custom_title})), ctypes.byref(output), ctypes.byref(diagnostic)
            )
        data = self._lib.take_bytes(output)
        self._lib.check("session.rename_session", status, diagnostic, data)
        return json.loads(data.decode("utf-8"))

    def handoff(self, request: Dict[str, Any]) -> Dict[str, Any]:
        control = self._lib.api.session_control.contents
        if n.optional_slot(control, "handoff") is None:
            raise RuntimeError("session.handoff is unavailable in this library")
        arena = n.ViewArena()
        output = n.OwnedBytes()
        diagnostic = n.OwnedBytes()
        with self._borrow_handle() as handle:
            status = control.handoff(
                handle, arena.view(json.dumps(request)), ctypes.byref(output), ctypes.byref(diagnostic)
            )
        data = self._lib.take_bytes(output)
        self._lib.check("session.handoff", status, diagnostic, data)
        return json.loads(data.decode("utf-8"))

    def set_run_policy(self, policy: Dict[str, Any]) -> Dict[str, Any]:
        arena = n.ViewArena()
        output = n.OwnedBytes()
        diagnostic = n.OwnedBytes()
        with self._borrow_handle() as handle:
            status = self._lib.api.session_control.contents.set_run_policy(
                handle, arena.view(json.dumps(policy)), ctypes.byref(output), ctypes.byref(diagnostic)
            )
        data = self._lib.take_bytes(output)
        self._lib.check("session.set_run_policy", status, diagnostic)
        return json.loads(data.decode("utf-8"))

    def set_model(self, model: str) -> None:
        arena = n.ViewArena()
        diagnostic = n.OwnedBytes()
        with self._borrow_handle() as handle:
            status = self._lib.api.session_control.contents.set_model(
                handle, arena.view(model), ctypes.byref(diagnostic)
            )
        self._lib.check("session.set_model", status, diagnostic)
        self.model = model

    def poll_events(self) -> None:
        diagnostic = n.OwnedBytes()
        with self._borrow_handle() as handle:
            status = self._lib.api.session_control.contents.poll_events(handle, ctypes.byref(diagnostic))
        self._lib.check("session.poll_events", status, diagnostic)
        self._raise_idle_callback_error()

    def append_input(self, value) -> None:
        arena = n.ViewArena()
        record = n.RunInput(struct_size=ctypes.sizeof(n.RunInput))
        if isinstance(value, str):
            record.kind_code = n.RUN_INPUT_TEXT
            record.text = arena.view(value)
        else:
            if not isinstance(value, (list, tuple)) or not 1 <= len(value) <= 64:
                raise ValueError("input must be text or 1..64 ordered parts")
            record.kind_code = 3
            parts = (n.RunInputPart * len(value))()
            for target, source in zip(parts, value):
                target.struct_size = ctypes.sizeof(n.RunInputPart)
                kind = source.get("kind")
                if kind == "text":
                    target.kind_code = 1
                    target.text = arena.view(source["text"])
                elif kind == "image":
                    target.kind_code = 2
                    target.media_type = arena.view(source["media_type"])
                    target.data = arena.view(source["data"])
                else:
                    raise ValueError("input part kind must be text or image")
            record.parts = ctypes.cast(parts, ctypes.c_void_p)
            record.part_count = len(parts)
        diagnostic = n.OwnedBytes()
        with self._borrow_handle() as handle:
            status = self._lib.api.session_control.contents.append_input(
                handle, ctypes.byref(record), ctypes.byref(diagnostic)
            )
        self._lib.check("session.append_input", status, diagnostic)

    def stop_background_work(self) -> None:
        if self._handle and _in_callback_of(self._handle.value):
            raise RuntimeError("Session.stop_background_work() cannot be called from one of the Session's own callbacks")
        diagnostic = n.OwnedBytes()
        with self._borrow_handle() as handle:
            try:
                status = self._lib.api.jobs.contents.stop_all(handle, ctypes.byref(diagnostic))
            finally:
                self._runtime._reopen_host_calls(handle.value)
        self._lib.check("jobs.stop_all", status, diagnostic)

    def list_tasks(self) -> Dict[str, Any]:
        return self._session_json("jobs.list_tasks", self._lib.api.jobs.contents.list_tasks, {})

    def list_jobs(self) -> Dict[str, Any]:
        return self._session_json("jobs.list", self._lib.api.jobs.contents.list, {})

    def abort_teamwork_interview(self, run_id: str) -> None:
        self._session_json("teamwork.abort_interview", self._lib.api.teamwork.contents.abort_interview, {"run_id": run_id})

    def _session_json(self, operation: str, call: Any, request: Dict[str, Any]) -> Dict[str, Any]:
        arena = n.ViewArena()
        output = n.OwnedBytes()
        diagnostic = n.OwnedBytes()
        with self._borrow_handle() as handle:
            status = call(handle, arena.view(json.dumps(request)), ctypes.byref(output), ctypes.byref(diagnostic))
        data = self._lib.take_bytes(output)
        self._lib.check(operation, status, diagnostic, data)
        return json.loads(data.decode("utf-8"))

    def set_permission_mode(self, mode: str) -> None:
        permission_code = n.permission_mode_code(mode)
        if permission_code is None:
            raise ValueError("permission_mode must be one of %s" % ", ".join(n.PERMISSION_MODES))
        diagnostic = n.OwnedBytes()
        with self._borrow_handle() as handle:
            status = self._lib.api.session_control.contents.update_permission_mode(
                handle, permission_code, ctypes.byref(diagnostic)
            )
        self._lib.check("session.update_permission_mode", status, diagnostic)
        self._raise_idle_callback_error()

    def rewind_to_user_message(self, position: int) -> None:
        """Drop the user message at ``position`` and everything after it.

        Edit-and-rerun's history change (AgentCore Revision 27): the next
        :meth:`run` takes the dropped message's place, after exactly the
        context that preceded it. ``position`` counts the full history from 1,
        the way ``describe()["conversation"]["message_count"]`` counts, so a
        Run's own message is ``message_count + 1`` read just before it. Only
        the Conversation changes; files and other effects of the dropped turns
        stay. A position that is not a user message, is out of range, or lies
        behind the compact boundary raises :class:`AgentCoreError`
        (``NOT_USER_MESSAGE``, ``MESSAGE_POSITION_OUT_OF_RANGE``,
        ``MESSAGE_POSITION_COMPACTED``) and changes nothing.
        """
        if isinstance(position, bool) or not isinstance(position, int) or position < 1:
            raise ValueError("position must be a positive int")
        if position >= 1 << 64:
            raise ValueError("position must fit in 64 bits")
        diagnostic = n.OwnedBytes()
        with self._borrow_handle() as handle:
            status = self._lib.api.session_control.contents.rewind_to_user_message(
                handle, position, ctypes.byref(diagnostic)
            )
        self._lib.check("session.rewind_to_user_message", status, diagnostic)

    def close(self, timeout: Optional[float] = None) -> None:
        """Destroy the Session.

        A Run still going (a :meth:`stream` the caller stopped iterating, or a
        :meth:`run` on another thread) is aborted and waited for first, since
        AgentCore refuses to destroy a Session with an active Run. Abort is
        cooperative: a host tool or ``on_ui_request`` that blocks keeps the
        Run, and so ``close()``, waiting. Calls on the Session already made
        from other threads are waited for next; from the start of that wait
        until AgentCore has answered, new calls raise RuntimeError. A
        background sub-agent's Host tool call still pending when AgentCore
        stops the background jobs is answered ``session closing`` without
        waiting for its handler. With ``timeout`` (seconds) a Run or call
        that has not returned by then raises TimeoutError and the Session
        stays open; the abort stays requested, so that Run still ends
        ``aborted``. The handle is dropped only once AgentCore has destroyed
        the Session; on a refusal it is kept, so the Session stays usable and
        ``close()`` can be retried. Calling it from one of this Session's own
        callbacks, or from a callback of a child Session's Run that one of
        them started, raises RuntimeError: that callback's Run could never
        return.
        """
        if not self._handle:
            return
        if _in_callback_of(self._handle.value):
            raise RuntimeError("Session.close() cannot be called from one of the Session's own callbacks")
        deadline = None if timeout is None else time.monotonic() + timeout
        # Abort until the active run() returns and releases the lock: a Run
        # started on another thread in between is aborted too.
        while not self._run_lock.acquire(timeout=0.05):
            self._abort_active()
            if deadline is not None and time.monotonic() >= deadline:
                raise TimeoutError("the active Run did not return within %ss; the Session stays open" % timeout)
        try:
            with self._sole_handle(timeout, deadline) as handle:
                if handle is None:
                    return
                diagnostic = n.OwnedBytes()
                try:
                    status = self._destroy_handle(self._lib.api.session.contents.destroy, handle, diagnostic)
                finally:
                    self._runtime._reopen_host_calls(handle.value)
            if status == n.STATUS_OK:
                if self in self._runtime._sessions:
                    self._runtime._sessions.remove(self)
            self._lib.check("session.destroy", status, diagnostic)
        finally:
            self._run_lock.release()

    def __enter__(self) -> "Session":
        return self

    def __exit__(self, *_: Any) -> None:
        self.close()


_DONE = object()


class EventStream:
    """Iterator over one Run's events; ``result`` is set when it ends."""

    def __init__(
        self, session: Session, prompt: str, max_turns: Optional[int], stream_retry_budget: int = 0,
        constraints: Optional[dict] = None, request_gate: Optional[Callable] = None,
    ) -> None:
        self.result: Optional[RunResult] = None
        self._queue: "queue.Queue[Any]" = queue.Queue()
        self._error: Optional[BaseException] = None
        self._session = session
        self._run = _RunAbort()

        def work() -> None:
            try:
                self.result = session._run_input(
                    prompt, n.RUN_INPUT_TEXT, max_turns, stream_retry_budget, self._queue.put,
                    constraints, request_gate, run=self._run,
                )
            except BaseException as error:
                self._error = error
            finally:
                self._queue.put(_DONE)

        self._thread = threading.Thread(target=work, name="metacodes-run", daemon=True)
        self._start_lock = threading.Lock()
        self._started = False

    def _start(self) -> bool:
        with self._start_lock:
            if self._started:
                return False
            self._started = True
        return True

    def __iter__(self) -> Iterator[Dict[str, Any]]:
        if self._start():
            self._thread.start()
        return self._events()

    def _events(self) -> Iterator[Dict[str, Any]]:
        while True:
            item = self._queue.get()
            if item is _DONE:
                break
            yield item
        if self._thread.ident is not None:
            self._thread.join()
        if self._error is not None:
            raise self._error

    def abort(self) -> None:
        if self._start():
            self._run.requested = True
            self._run.ended = True
            self.result = RunResult(text="", stop_reason="aborted", turns=0, tool_calls=0, usage=_RunState().usage, segments=[])
            self._queue.put(_DONE)
            return
        self._session._abort_run(self._run)
