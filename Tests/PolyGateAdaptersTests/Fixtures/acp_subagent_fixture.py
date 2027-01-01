#!/usr/bin/env python3
"""Line-oriented ACP/JSON-RPC 测试 fixture；仅由 PolyGateAdaptersTests 启动。"""
import json
import sys


def send(obj):
    sys.stdout.write(json.dumps(obj, separators=(",", ":"), ensure_ascii=False) + "\n")
    sys.stdout.flush()


def reply(msg_id, result):
    send({"jsonrpc": "2.0", "id": msg_id, "result": result})


def reply_error(msg_id, code, message):
    send({"jsonrpc": "2.0", "id": msg_id, "error": {"code": code, "message": message}})


def send_update(outer_session_id, update):
    send({
        "jsonrpc": "2.0",
        "method": "session/update",
        "params": {"sessionId": outer_session_id, "update": update},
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
    mode = sys.argv[1] if len(sys.argv) > 1 else "observe"
    marker_path = sys.argv[2] if len(sys.argv) > 2 else None
    pending_prompt_id = None

    while True:
        msg = read_message()
        if msg is None:
            # stdin EOF：关闭退出
            return 0
        if not isinstance(msg, dict):
            continue
        method = msg.get("method")
        msg_id = msg.get("id")
        params = msg.get("params") or {}

        if mode == "concurrency":
            if method == "initialize":
                reply(msg_id, {"protocolVersion": 1})
            elif method == "session/new":
                reply(msg_id, {"sessionId": "root"})
            elif method == "session/prompt":
                pending_prompt_id = msg_id
                if marker_path is not None:
                    with open(marker_path, "a", encoding="utf-8") as handle:
                        handle.write("prompt\n")
            elif method == "session/set_config_option":
                reply(msg_id, {"ok": True})
                if pending_prompt_id is not None:
                    reply(pending_prompt_id, {"stopReason": "end_turn"})
                    pending_prompt_id = None
            elif isinstance(msg_id, (int, str)) and method is not None:
                reply(msg_id, {})
            continue

        if mode == "errors":
            if method == "session/prompt":
                reply_error(msg_id, -32000, "prompt failed")
            elif method == "err_protocol":
                reply_error(msg_id, -32600, "Invalid Request")
            elif method == "err_with_code":
                reply_error(msg_id, -32600, "Invalid Request")
            elif method == "unknown_then_ok":
                send({"jsonrpc": "2.0", "id": 999999, "result": {"ignored": True}})
                reply(msg_id, {"ok": True})
            elif method == "missing_result":
                send({"jsonrpc": "2.0", "id": msg_id})
            elif isinstance(msg_id, (int, str)) and method is not None:
                reply(msg_id, {"ok": True})
            continue

        # observe / cancel 共用的握手
        if method == "initialize":
            if (params.get("protocolVersion") != 1
                    or params.get("clientCapabilities") != {"subagents": {}}
                    or params.get("clientInfo") != {"name": "PolyGate", "version": "0.1.3"}):
                reply_error(msg_id, -32602, "Invalid initialize params")
            else:
                reply(msg_id, {
                    "protocolVersion": 1,
                    "agentCapabilities": {"mcpCapabilities": {"http": True}},
                    "agentInfo": {"name": "Fixture", "version": "1.0"},
                })
        elif method == "session/new":
            reply(msg_id, {"sessionId": "root"})
        elif method == "session/prompt":
            if mode == "observe":
                send_update("root", {
                    "sessionUpdate": "subagent_update",
                    "sessionId": "child-1",
                    "title": "Researcher",
                    "capabilities": {"cancel": {}},
                    "state": {"state": "running"},
                })
                send_update("child-1", {
                    "sessionUpdate": "agent_message_chunk",
                    "messageId": "cm1",
                    "content": {"type": "text", "text": "researching"},
                })
                send_update("child-1", {
                    "sessionUpdate": "agent_message_chunk",
                    "messageId": "cm1",
                    "content": {"type": "image"},
                })
                send_update("child-1", {
                    "sessionUpdate": "tool_call",
                    "toolCallId": "t1",
                    "title": "Search",
                    "name": "search",
                    "kind": "search",
                    "status": "in_progress",
                })
                send_update("child-1", {
                    "sessionUpdate": "session_message",
                    "messageId": "msg-1",
                    "senderSessionId": "root",
                    "recipientSessionId": "child-1",
                })
                send_update("child-1", {
                    "sessionUpdate": "session_message_chunk",
                    "messageId": "msg-1",
                    "content": {"type": "text", "text": "Please investigate"},
                })
                send_update("root", {
                    "sessionUpdate": "subagent_update",
                    "sessionId": "child-1",
                    "title": None,
                    "state": {"state": "idle", "stopReason": "end_turn"},
                })
                reply(msg_id, {"stopReason": "end_turn"})
            elif mode == "cancel":
                send_update("root", {
                    "sessionUpdate": "subagent_update",
                    "sessionId": "child-1",
                    "title": "Worker",
                    "capabilities": {"cancel": {}},
                    "state": {"state": "running"},
                })
                while True:
                    cancel_msg = read_message()
                    if cancel_msg is None:
                        return 0
                    if not isinstance(cancel_msg, dict):
                        continue
                    if cancel_msg.get("method") == "session/cancel":
                        cancel_session = (cancel_msg.get("params") or {}).get("sessionId")
                        if marker_path is not None:
                            with open(marker_path, "a", encoding="utf-8") as handle:
                                handle.write(str(cancel_session) + "\n")
                        if cancel_session != "child-1":
                            # 根取消不应出现；继续等待正确取消并最终由测试超时暴露。
                            continue
                        send_update("root", {
                            "sessionUpdate": "subagent_update",
                            "sessionId": "child-1",
                            "state": {"state": "idle", "stopReason": "cancelled"},
                        })
                        reply(msg_id, {"stopReason": "end_turn"})
                        break
        elif isinstance(msg_id, (int, str)) and method is not None:
            reply(msg_id, {})


if __name__ == "__main__":
    sys.exit(main())
