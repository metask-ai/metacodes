import json
import sys


def send(message: dict) -> None:
    sys.stdout.write(json.dumps({"jsonrpc": "2.0", **message}) + "\n")
    sys.stdout.flush()


def main() -> None:
    for line in sys.stdin:
        try:
            request = json.loads(line)
        except ValueError:
            continue
        if "id" not in request:
            continue
        request_id = request["id"]
        method = request.get("method")
        if method == "initialize":
            send(
                {
                    "id": request_id,
                    "result": {
                        "protocolVersion": "2024-11-05",
                        "capabilities": {"tools": {}},
                        "serverInfo": {"name": "mock-mcp-python", "version": "1"},
                    },
                }
            )
        elif method == "tools/list":
            tool = {
                "name": "echo",
                "description": "echoes its message",
                "inputSchema": {"type": "object", "properties": {"message": {"type": "string"}}},
            }
            send({"id": request_id, "result": {"tools": [tool]}})
        elif method == "tools/call":
            arguments = (request.get("params") or {}).get("arguments") or {}
            send({"id": request_id, "result": {"content": [{"type": "text", "text": arguments.get("message", "done")}]}})
        elif method == "server/discover":
            send({"id": request_id, "error": {"code": -32601, "message": "Method not found"}})
        else:
            send({"id": request_id, "result": {}})


if __name__ == "__main__":
    main()
