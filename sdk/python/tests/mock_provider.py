"""A scripted Anthropic Messages SSE server on loopback, for tests only.

Each request pops the next step of the script:

* ``("text", "...")`` answers with one text block and ``end_turn``;
* ``("tool", name, input_dict)`` answers with one ``tool_use`` block;
* ``("echo",)`` answers with the text of the last tool_result it received,
  prefixed by ``"saw: "``, so a test can prove the result reached the model;
* ``("status", code, headers_dict, body_dict)`` answers with that non-2xx JSON;
* ``("thinking_cut", "...")`` streams one thinking delta and then ends the body
  without a stop reason, the way a dropped gateway stream looks;
* ``("wait", event, step)`` holds the answer until ``event`` is set (at most a
  minute), then answers with ``step``.

Every request body is kept in ``requests`` for assertions, and the
``authorization`` header each one carried in ``authorizations``.
"""

from __future__ import annotations

import json
import socketserver
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from typing import Any, List


class _LoopbackHTTPServer(ThreadingHTTPServer):
    def server_bind(self) -> None:
        socketserver.TCPServer.server_bind(self)
        host, port = self.server_address[:2]
        self.server_name = str(host)
        self.server_port = int(port)


def _sse(events: List[tuple]) -> bytes:
    return "".join(
        "event: %s\ndata: %s\n\n" % (name, json.dumps(data)) for name, data in events
    ).encode("utf-8")


def _start(index: int) -> tuple:
    return (
        "message_start",
        {
            "type": "message_start",
            "message": {
                "id": "msg_%d" % index,
                "type": "message",
                "role": "assistant",
                "model": "mock-model",
                "content": [],
                "stop_reason": None,
                "stop_sequence": None,
                "usage": {"input_tokens": 11, "output_tokens": 1},
            },
        },
    )


def _finish(stop_reason: str) -> List[tuple]:
    return [
        (
            "message_delta",
            {
                "type": "message_delta",
                "delta": {"stop_reason": stop_reason, "stop_sequence": None},
                "usage": {"output_tokens": 7},
            },
        ),
        ("message_stop", {"type": "message_stop"}),
    ]


def text_response(index: int, text: str) -> bytes:
    return _sse(
        [
            _start(index),
            (
                "content_block_start",
                {"type": "content_block_start", "index": 0, "content_block": {"type": "text", "text": ""}},
            ),
            (
                "content_block_delta",
                {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": text}},
            ),
            ("content_block_stop", {"type": "content_block_stop", "index": 0}),
        ]
        + _finish("end_turn")
    )


def thinking_cut_response(index: int, thinking: str) -> bytes:
    return _sse(
        [
            _start(index),
            (
                "content_block_start",
                {"type": "content_block_start", "index": 0, "content_block": {"type": "thinking", "thinking": ""}},
            ),
            (
                "content_block_delta",
                {"type": "content_block_delta", "index": 0, "delta": {"type": "thinking_delta", "thinking": thinking}},
            ),
        ]
    )


def tool_response(index: int, name: str, arguments: dict) -> bytes:
    return _sse(
        [
            _start(index),
            (
                "content_block_start",
                {
                    "type": "content_block_start",
                    "index": 0,
                    "content_block": {"type": "tool_use", "id": "toolu_%d" % index, "name": name, "input": {}},
                },
            ),
            (
                "content_block_delta",
                {
                    "type": "content_block_delta",
                    "index": 0,
                    "delta": {"type": "input_json_delta", "partial_json": json.dumps(arguments)},
                },
            ),
            ("content_block_stop", {"type": "content_block_stop", "index": 0}),
        ]
        + _finish("tool_use")
    )


def openai_text_response(text: str) -> bytes:
    """OpenAI Chat Completions SSE: one content delta, `stop`, then usage."""
    chunks = [
        {"choices": [{"index": 0, "delta": {"role": "assistant", "content": ""}}]},
        {"choices": [{"index": 0, "delta": {"content": text}}]},
        {"choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
        {"choices": [], "usage": {"prompt_tokens": 11, "completion_tokens": 7}},
    ]
    return ("".join("data: %s\n\n" % json.dumps(chunk) for chunk in chunks) + "data: [DONE]\n\n").encode("utf-8")


def openai_tool_response(name: str, arguments: dict) -> bytes:
    chunks = [
        {"choices": [{"index": 0, "delta": {"role": "assistant", "content": None, "tool_calls": [{"index": 0, "id": "call_1", "type": "function", "function": {"name": name, "arguments": ""}}]}}]},
        {"choices": [{"index": 0, "delta": {"tool_calls": [{"index": 0, "function": {"arguments": json.dumps(arguments)}}]}}]},
        {"choices": [{"index": 0, "delta": {}, "finish_reason": "tool_calls"}]},
    ]
    return ("".join("data: %s\n\n" % json.dumps(chunk) for chunk in chunks) + "data: [DONE]\n\n").encode("utf-8")


def responses_text_response(text: str) -> bytes:
    return _sse(
        [
            ("response.output_text.delta", {"type": "response.output_text.delta", "item_id": "msg_1", "output_index": 0, "delta": text}),
            ("response.completed", {"type": "response.completed", "response": {"id": "resp_1", "status": "completed", "usage": {"input_tokens": 11, "output_tokens": 7}}}),
        ]
    )


def last_tool_result(body: dict) -> str:
    for message in reversed(body.get("messages", [])):
        content = message.get("content")
        if not isinstance(content, list):
            continue
        for block in content:
            if isinstance(block, dict) and block.get("type") == "tool_result":
                value = block.get("content")
                if isinstance(value, list):
                    return "".join(part.get("text", "") for part in value if isinstance(part, dict))
                return str(value)
    return ""


class MockProvider:
    def __init__(self, script: List[tuple]) -> None:
        self.script = list(script)
        self.requests: List[dict] = []
        self.authorizations: List[str] = []
        self._lock = threading.Lock()
        provider = self

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *_: Any) -> None:
                pass

            def do_POST(self) -> None:  # noqa: N802 - http.server contract
                length = int(self.headers.get("Content-Length", "0"))
                body = json.loads(self.rfile.read(length) or b"{}")
                with provider._lock:
                    provider.requests.append(body)
                    provider.authorizations.append(self.headers.get("authorization", ""))
                    index = len(provider.requests)
                    step = provider.script.pop(0) if provider.script else ("text", "script exhausted")
                if step[0] == "wait":
                    step[1].wait(60)
                    step = step[2]
                if step[0] == "status":
                    failure = json.dumps(step[3]).encode("utf-8")
                    self.send_response(step[1])
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(len(failure)))
                    for name, value in step[2].items():
                        self.send_header(name, value)
                    self.end_headers()
                    self.wfile.write(failure)
                    return
                if self.path.endswith("/chat/completions"):
                    if step[0] == "tool":
                        payload = openai_tool_response(step[1], step[2])
                    else:
                        payload = openai_text_response(step[1] if step[0] == "text" else "unsupported step")
                elif self.path.endswith("/responses"):
                    payload = responses_text_response(step[1] if step[0] == "text" else "unsupported step")
                elif step[0] == "tool":
                    payload = tool_response(index, step[1], step[2])
                elif step[0] == "echo":
                    payload = text_response(index, "saw: " + last_tool_result(body))
                elif step[0] == "thinking_cut":
                    payload = thinking_cut_response(index, step[1])
                else:
                    payload = text_response(index, step[1])
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
                self.send_header("Content-Length", str(len(payload)))
                self.end_headers()
                self.wfile.write(payload)

        self._server = _LoopbackHTTPServer(("127.0.0.1", 0), Handler)
        self._thread = threading.Thread(
            target=self._server.serve_forever, kwargs={"poll_interval": 0.02}, daemon=True
        )

    @property
    def base_url(self) -> str:
        return "http://127.0.0.1:%d/v1/messages" % self._server.server_port

    @property
    def openai_url(self) -> str:
        return "http://127.0.0.1:%d/v1/chat/completions" % self._server.server_port

    @property
    def responses_url(self) -> str:
        return "http://127.0.0.1:%d/v1/responses" % self._server.server_port

    def __enter__(self) -> "MockProvider":
        self._thread.start()
        return self

    def __exit__(self, *_: Any) -> None:
        self._server.shutdown()
        self._server.server_close()
