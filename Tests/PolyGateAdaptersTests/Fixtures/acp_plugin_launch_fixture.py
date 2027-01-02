#!/usr/bin/python3
"""ACP fixture used to observe launch environment and session/new MCP servers."""

import json
import os
import sys


MARKER = sys.argv[1] if len(sys.argv) > 1 else ""


def record(event):
    if not MARKER:
        return
    with open(MARKER, "a", encoding="utf-8") as handle:
        handle.write(json.dumps(event, sort_keys=True) + "\n")


def send(message):
    sys.stdout.write(json.dumps(message) + "\n")
    sys.stdout.flush()


record({
    "kind": "launch",
    "argv": sys.argv,
    "path": os.environ.get("PATH", ""),
    "agentEnv": os.environ.get("POLYGATE_AGENT_ENV"),
    "configOnlyEnv": os.environ.get("POLYGATE_CONFIG_ONLY"),
    "planOnlyEnv": os.environ.get("POLYGATE_PLAN_ONLY"),
})


for line in sys.stdin:
    if not line.strip():
        continue
    try:
        message = json.loads(line)
    except ValueError:
        continue
    method = message.get("method")
    request_id = message.get("id")
    params = message.get("params", {})
    if method == "initialize":
        send({
            "jsonrpc": "2.0",
            "id": request_id,
            "result": {
                "protocolVersion": 1,
                "agentCapabilities": {
                    "loadSession": False,
                    "promptCapabilities": {
                        "image": False,
                        "embeddedContext": False,
                    },
                    "mcpCapabilities": {"http": True, "sse": False},
                },
                "authMethods": [],
            },
        })
    elif method == "session/new":
        record({"kind": "session_new", "params": params})
        send({"jsonrpc": "2.0", "id": request_id, "result": {"sessionId": "root"}})
    elif method == "session/prompt":
        send({"jsonrpc": "2.0", "id": request_id, "result": {"stopReason": "end_turn"}})
    elif request_id is not None:
        send({"jsonrpc": "2.0", "id": request_id, "error": {"code": -32601, "message": "method not found"}})
