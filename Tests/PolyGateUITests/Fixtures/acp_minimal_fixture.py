#!/usr/bin/env python3
"""最小 ACP/JSON-RPC 兼容 fixture；仅由 PolyGateAdaptersTests 启动。"""
import json
import sys


def send(obj):
    sys.stdout.write(json.dumps(obj, separators=(",", ":"), ensure_ascii=False) + "\n")
    sys.stdout.flush()


def reply(msg_id, result):
    send({"jsonrpc": "2.0", "id": msg_id, "result": result})


def reply_error(msg_id, code, message):
    send({"jsonrpc": "2.0", "id": msg_id, "error": {"code": code, "message": message}})


def send_update(session_id, update):
    send({
        "jsonrpc": "2.0",
        "method": "session/update",
        "params": {"sessionId": session_id, "update": update},
    })


def read_message():
    line = sys.stdin.readline()
    if line == "":
        return None
    line = line.strip()
    if not line:
        return {}
    try:
        return json.loads(line)
    except Exception:
        return None


def main():
    session_id = None

    while True:
        msg = read_message()
        if msg is None:
            return 0
        if not isinstance(msg, dict):
            continue
        method = msg.get("method")
        msg_id = msg.get("id")
        params = msg.get("params") or {}

        if method == "initialize":
            reply(msg_id, {
                "protocolVersion": 1,
                "agentCapabilities": {
                    "loadSession": False,
                    "mcpCapabilities": {"http": False},
                },
                "agentInfo": {"name": "ThirdPartyACP", "version": "1.0.0"},
            })
        elif method == "session/new":
            session_id = "compat-1"
            reply(msg_id, {"sessionId": session_id})
        elif method == "session/prompt":
            if session_id is None:
                session_id = (params.get("sessionId") or "compat-1")
            send_update(session_id, {
                "sessionUpdate": "agent_message_chunk",
                "content": {"type": "text", "text": "compat-ok"},
            })
            reply(msg_id, {"stopReason": "end_turn"})
        elif method == "session/cancel":
            continue
        elif method is not None and msg_id is not None:
            reply_error(msg_id, -32601, "Method not found")


if __name__ == "__main__":
    sys.exit(main())
