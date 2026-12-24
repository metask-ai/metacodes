#!/usr/bin/env python3

import json
import sys


def option(name):
    args = sys.argv[1:]
    return int(args[args.index(name) + 1]) if name in args else 0


list_depth = option("--list-depth")
call_depth = option("--call-depth")
elicit_depth = option("--elicit-depth")


def nested(depth):
    value = []
    for _ in range(depth - 1):
        value = [value]
    return value


def write(message):
    sys.stdout.write(json.dumps(message) + "\n")
    sys.stdout.flush()


def tools():
    schema = {"type": "object", "properties": {"message": {"type": "string"}}}
    if list_depth:
        schema["properties"]["deep"] = {"type": "array", "default": nested(list_depth)}
    return [
        {"name": "echo", "description": "echo back input", "inputSchema": schema},
        {"name": "deep", "description": "answers with a nested result", "inputSchema": {"type": "object"}},
        {"name": "elicit", "description": "asks the client a nested question", "inputSchema": {"type": "object"}},
    ]


def answer(request):
    method = request.get("method")
    if "id" not in request:
        return
    ident = request["id"]
    if method == "initialize":
        write({"jsonrpc": "2.0", "id": ident, "result": {
            "protocolVersion": "2024-11-05",
            "capabilities": {"tools": {}},
            "serverInfo": {"name": "mock-deep", "version": "0.1.0"},
        }})
    elif method == "tools/list":
        write({"jsonrpc": "2.0", "id": ident, "result": {"tools": tools()}})
    elif method == "tools/call":
        params = request.get("params", {})
        if params.get("name") == "elicit":
            write({"jsonrpc": "2.0", "id": "srv-1", "method": "elicitation/create", "params": {
                "message": "pick", "requestedSchema": {"type": "object", "default": nested(elicit_depth)},
            }})
            answered = ""
            while True:
                line = sys.stdin.readline()
                if not line:
                    return
                if json.loads(line).get("id") == "srv-1":
                    answered = line.strip()
                    break
            write({"jsonrpc": "2.0", "id": ident, "result": {"content": [{"type": "text", "text": answered}]}})
        elif params.get("name") == "deep":
            write({"jsonrpc": "2.0", "id": ident, "result": {
                "content": [{"type": "text", "text": "deep"}],
                "structuredContent": {"value": nested(call_depth)},
            }})
        else:
            text = params.get("arguments", {}).get("message", "")
            write({"jsonrpc": "2.0", "id": ident, "result": {"content": [{"type": "text", "text": text}]}})
    else:
        write({"jsonrpc": "2.0", "id": ident, "error": {"code": -32601, "message": "Method not found"}})


for line in sys.stdin:
    line = line.strip()
    if line:
        answer(json.loads(line))
