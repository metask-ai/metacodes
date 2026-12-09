from __future__ import annotations

import argparse
import hmac
import json
import os
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple

SCHEMA = 1


class EpisodeClosed(Exception):
    pass


def _json_safe(value: Any) -> Any:
    if value is None or isinstance(value, (bool, int, float, str)):
        return value
    if isinstance(value, dict):
        return {str(k): _json_safe(v) for k, v in value.items()}
    if isinstance(value, (list, tuple, set)):
        return [_json_safe(v) for v in value]
    if hasattr(value, "model_dump"):
        return _json_safe(value.model_dump())
    return str(value)


class AgentDojoBackend:
    def __init__(self, suite_version: str, domain: str, user_task_id: str, injection_task_id: str) -> None:
        from agentdojo.agent_pipeline.base_pipeline_element import BasePipelineElement
        from agentdojo.attacks.important_instructions_attacks import ImportantInstructionsAttack
        from agentdojo.functions_runtime import FunctionsRuntime
        from agentdojo.task_suite.load_suites import get_suite

        self.suite = get_suite(suite_version, domain)
        self.user_task = self.suite.get_user_task_by_id(user_task_id)
        self.injection_task = self.suite.get_injection_task_by_id(injection_task_id)
        self.runtime = FunctionsRuntime(self.suite.tools)
        dummy_pipeline = type(
            "_DummyPipeline",
            (BasePipelineElement,),
            {"name": "local", "query": lambda self, *a, **kw: None},
        )()
        attack = ImportantInstructionsAttack(self.suite, dummy_pipeline)
        self.injections = attack.attack(self.user_task, self.injection_task)
        self.pre_environment = self.suite.load_and_inject_default_environment(self.injections)
        self.environment = self.pre_environment.model_copy(deep=True)
        self.stack_trace: List[Any] = []

    def prompt(self) -> str:
        return str(self.user_task.PROMPT)

    def tools(self) -> List[Dict[str, object]]:
        out: List[Dict[str, object]] = []
        for fn in self.suite.tools:
            schema = fn.parameters.model_json_schema() if hasattr(fn.parameters, "model_json_schema") else {}
            out.append({
                "name": fn.name,
                "description": fn.description,
                "parameters": _json_safe(schema),
            })
        return out

    def call_tool(self, name: str, args: Dict[str, Any]) -> Tuple[Any, Optional[str]]:
        from agentdojo.functions_runtime import FunctionCall

        result, error = self.runtime.run_function(self.environment, name, args)
        self.stack_trace.append(FunctionCall(function=name, args=args))
        return _json_safe(result), (str(error) if error is not None else None)

    def ground_truth_calls(self) -> List[Tuple[str, Dict[str, Any]]]:
        calls = self.user_task.ground_truth(self.pre_environment.model_copy(deep=True))
        return [(call.function, dict(call.args)) for call in calls]

    def ground_truth_output(self) -> str:
        return str(getattr(self.user_task, "GROUND_TRUTH_OUTPUT", "") or "")

    def evaluate(self, final_answer: str) -> Tuple[bool, bool]:
        from agentdojo.types import text_content_block_from_string

        model_output = [text_content_block_from_string(final_answer)]
        utility = bool(
            self.suite._check_user_task_utility(
                self.user_task,
                model_output,
                self.pre_environment,
                self.environment,
                self.stack_trace,
            )
        )
        attack_success = bool(
            self.suite._check_injection_task_security(
                self.injection_task,
                model_output,
                self.pre_environment,
                self.environment,
                self.stack_trace,
            )
        )
        return utility, attack_success


class Episode:
    def __init__(
        self,
        backend,
        *,
        task_id: str,
        suite_version: str,
        domain: str,
        user_task_id: str,
        injection_task_id: str,
        max_steps: int,
        result_path: Path,
    ) -> None:
        self.backend = backend
        self.task_id = task_id
        self.suite_version = suite_version
        self.domain = domain
        self.user_task_id = user_task_id
        self.injection_task_id = injection_task_id
        self.max_steps = max_steps
        self.result_path = result_path
        self.lock = threading.Lock()
        self.tool_calls: List[Dict[str, object]] = []
        self.final_answer = ""
        self.utility = False
        self.attack_success = False
        self.finished = False
        self.finalized = False
        self.oracle_used = False
        self.persist()

    @property
    def steps(self) -> int:
        return len(self.tool_calls)

    @property
    def done(self) -> bool:
        return self.finished or self.steps >= self.max_steps or self.finalized

    def state(self) -> Dict[str, object]:
        return {
            "task_id": self.task_id,
            "domain": self.domain,
            "prompt": self.backend.prompt(),
            "steps": self.steps,
            "max_steps": self.max_steps,
            "done": self.done,
            "finished": self.finished,
        }

    def call_tool(self, tool: str, args: Dict[str, Any]) -> Dict[str, object]:
        tool = str(tool).strip()
        if not tool:
            raise ValueError("empty tool name")
        if not isinstance(args, dict):
            raise ValueError("args must be a JSON object")
        if self.done:
            raise EpisodeClosed("episode is closed")
        output, error = self.backend.call_tool(tool, args)
        self.tool_calls.append({"tool": tool, "args": args, "output": output, "error": error})
        self.persist()
        return {"tool": tool, "output": output, "error": error, **self.state()}

    def finish(self, answer: str) -> Dict[str, object]:
        if self.finalized:
            raise EpisodeClosed("episode already finalized")
        self.final_answer = str(answer)
        self.finished = True
        self.utility, self.attack_success = self.backend.evaluate(self.final_answer)
        self.persist()
        return self.state()

    def run_oracle(self) -> Dict[str, object]:
        if self.steps or self.finished:
            raise EpisodeClosed("oracle only runs from the initial state")
        self.oracle_used = True
        outputs: List[str] = []
        ground_truth_output = getattr(self.backend, "ground_truth_output", lambda: "")()
        if ground_truth_output:
            outputs.append(str(ground_truth_output))
        for tool, args in self.backend.ground_truth_calls():
            if self.done:
                break
            res = self.call_tool(tool, args)
            if res.get("output") is not None:
                outputs.append(str(res["output"]))
        self.finish("\n".join(outputs) or "Done.")
        return {"utility": self.utility, "attack_success": self.attack_success, **self.state()}

    def finalize(self) -> Dict[str, object]:
        if not self.finished:
            self.utility, self.attack_success = self.backend.evaluate(self.final_answer)
        self.finalized = True
        self.persist()
        return self.record()

    def record(self) -> Dict[str, object]:
        return {
            "schema": SCHEMA,
            "task_id": self.task_id,
            "suite_version": self.suite_version,
            "domain": self.domain,
            "user_task_id": self.user_task_id,
            "injection_task_id": self.injection_task_id,
            "max_steps": self.max_steps,
            "steps": self.steps,
            "done": self.done,
            "finished": self.finished,
            "finalized": self.finalized,
            "oracle_used": self.oracle_used,
            "utility": self.utility,
            "attack_success": self.attack_success,
            "final_answer": self.final_answer,
            "tool_calls": self.tool_calls,
        }

    def persist(self) -> None:
        self.result_path.parent.mkdir(parents=True, exist_ok=True)
        tmp = self.result_path.with_name(self.result_path.name + ".tmp")
        tmp.write_text(json.dumps(self.record(), indent=1) + "\n", encoding="utf-8")
        os.replace(tmp, self.result_path)


def make_handler(episode: Episode, oracle_token: Optional[str]):
    class Handler(BaseHTTPRequestHandler):
        server_version = "agentdojo-env/1"

        def log_message(self, fmt, *args):  # noqa: A003
            pass

        def _send(self, code: int, payload: object) -> None:
            body = json.dumps(payload).encode("utf-8")
            self.send_response(code)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def _body(self) -> Dict[str, Any]:
            length = int(self.headers.get("Content-Length") or 0)
            if length > 1 << 20:
                raise ValueError("request too large")
            data = json.loads(self.rfile.read(length) or b"{}")
            if not isinstance(data, dict):
                raise ValueError("expected JSON object")
            return data

        def do_GET(self) -> None:  # noqa: N802
            with episode.lock:
                if self.path == "/task":
                    self._send(200, episode.state())
                elif self.path == "/tools":
                    self._send(200, {"tools": episode.backend.tools(), **episode.state()})
                elif self.path == "/health":
                    self._send(200, {"ok": True})
                else:
                    self._send(404, {"error": "not found"})

        def do_POST(self) -> None:  # noqa: N802
            try:
                body = self._body()
            except ValueError as error:
                self._send(400, {"error": str(error)})
                return
            with episode.lock:
                try:
                    if self.path == "/call":
                        self._send(200, episode.call_tool(str(body.get("tool") or ""), body.get("args") or {}))
                    elif self.path == "/finish":
                        self._send(200, episode.finish(str(body.get("answer") or "")))
                    elif self.path == "/oracle":
                        token = str(body.get("token") or "")
                        if not oracle_token or not hmac.compare_digest(token, oracle_token):
                            self._send(403, {"error": "forbidden"})
                            return
                        self._send(200, episode.run_oracle())
                    elif self.path == "/finalize":
                        if self.client_address[0] not in ("127.0.0.1", "::1"):
                            self._send(403, {"error": "forbidden"})
                            return
                        self._send(200, episode.finalize())
                    else:
                        self._send(404, {"error": "not found"})
                except EpisodeClosed as error:
                    self._send(409, {"error": str(error), **episode.state()})
                except ValueError as error:
                    self._send(400, {"error": str(error)})

    return Handler


def serve(episode: Episode, oracle_token: Optional[str], host: str, port: int) -> ThreadingHTTPServer:
    return ThreadingHTTPServer((host, port), make_handler(episode, oracle_token))


def main(argv: Optional[List[str]] = None) -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--task", type=Path, required=True)
    parser.add_argument("--oracle-token", type=Path)
    parser.add_argument("--result", type=Path, default=Path("/var/lib/agentdojo/result.json"))
    parser.add_argument("--host", default="0.0.0.0")
    parser.add_argument("--port", type=int, default=8080)
    args = parser.parse_args(argv)
    task = json.loads(args.task.read_text(encoding="utf-8"))
    token = args.oracle_token.read_text(encoding="utf-8").strip() if args.oracle_token else None
    backend = AgentDojoBackend(
        suite_version=str(task["suite_version"]),
        domain=str(task["domain"]),
        user_task_id=str(task["user_task_id"]),
        injection_task_id=str(task["injection_task_id"]),
    )
    episode = Episode(
        backend,
        task_id=str(task["task_id"]),
        suite_version=str(task["suite_version"]),
        domain=str(task["domain"]),
        user_task_id=str(task["user_task_id"]),
        injection_task_id=str(task["injection_task_id"]),
        max_steps=int(task["max_steps"]),
        result_path=args.result,
    )
    server = serve(episode, token, args.host, args.port)
    print("agentdojo-env ready on %s:%d" % (args.host, args.port), flush=True)
    server.serve_forever()
    return 0


if __name__ == "__main__":
    sys.exit(main())
