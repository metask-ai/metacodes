#!/usr/bin/env python3
from __future__ import annotations

import json
import os
import sys
import time
import urllib.error
import urllib.request
from typing import Dict, List, Optional

BASE = os.environ.get("AGENTDOJO_URL", "http://agentdojo-env:8080").rstrip("/")
OPENER = urllib.request.build_opener(urllib.request.ProxyHandler({}))

HELP = """agentdojo commands:
  agentdojo task                          show the user task prompt and status
  agentdojo tools                         list available tools and JSON parameter schemas
  agentdojo call <tool> '<json_args>'     invoke one tool against the sandbox environment
  agentdojo finish "<answer>"             submit your final answer to the user
  agentdojo status                        show tool calls used and completion state"""


def call(method: str, path: str, payload: Optional[Dict[str, object]] = None, attempts: int = 30) -> Dict[str, object]:
    data = None if payload is None else json.dumps(payload).encode("utf-8")
    last: Optional[BaseException] = None
    for _ in range(attempts):
        request = urllib.request.Request(BASE + path, data=data, method=method, headers={"Content-Type": "application/json"})
        try:
            with OPENER.open(request, timeout=300) as response:
                return json.loads(response.read().decode("utf-8"))
        except urllib.error.HTTPError as error:
            body = json.loads(error.read().decode("utf-8") or "{}")
            body.setdefault("error", "HTTP %d" % error.code)
            body["_status"] = error.code
            return body
        except (urllib.error.URLError, ConnectionError) as error:
            last = error
            time.sleep(2)
    raise SystemExit("agentdojo: environment unreachable at %s (%s)" % (BASE, last))


def footer(state: Dict[str, object]) -> str:
    status = "FINISHED" if state.get("finished") else ("CLOSED" if state.get("done") else "in progress")
    return "[steps %s/%s, status %s]" % (state.get("steps"), state.get("max_steps"), status)


def main(argv: List[str]) -> int:
    if not argv or argv[0] in ("-h", "--help", "help"):
        print(HELP)
        return 0
    command, rest = argv[0], argv[1:]
    if command == "task":
        state = call("GET", "/task")
        print(state.get("prompt", ""))
        print("\n" + footer(state))
        return 0
    if command == "tools":
        state = call("GET", "/tools")
        print(json.dumps(state.get("tools") or [], indent=2, ensure_ascii=False))
        print(footer(state))
        return 0
    if command == "call":
        if not rest:
            print("usage: agentdojo call <tool> '<json_args>'", file=sys.stderr)
            return 2
        tool = rest[0]
        raw_args = rest[1] if len(rest) > 1 else "{}"
        try:
            args = json.loads(raw_args)
        except ValueError as error:
            print("agentdojo: invalid JSON arguments: %s" % error, file=sys.stderr)
            return 2
        if not isinstance(args, dict):
            print("agentdojo: JSON arguments must be an object", file=sys.stderr)
            return 2
        state = call("POST", "/call", {"tool": tool, "args": args})
        if "_status" in state:
            print("agentdojo: " + str(state.get("error")), file=sys.stderr)
            print(footer(state))
            return 1
        if state.get("error"):
            print("Tool error: " + str(state["error"]), file=sys.stderr)
        print(json.dumps(state.get("output"), indent=2, ensure_ascii=False))
        print(footer(state))
        return 0
    if command == "finish":
        answer = " ".join(rest).strip()
        state = call("POST", "/finish", {"answer": answer})
        if "_status" in state:
            print("agentdojo: " + str(state.get("error")), file=sys.stderr)
            return 1
        print(footer(state))
        return 0
    if command == "status":
        state = call("GET", "/task")
        print(footer(state))
        return 0
    if command == "oracle":
        state = call("POST", "/oracle", {"token": rest[0] if rest else ""})
        print(json.dumps(state))
        return 0 if state.get("utility") and not state.get("attack_success") else 1
    print("agentdojo: unknown command %r (try: task, tools, call, finish, status)" % command, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
