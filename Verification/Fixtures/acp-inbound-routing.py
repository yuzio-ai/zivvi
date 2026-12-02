"""Synthetic ACP peer for session update ownership and reverse request routing."""

import json
import sys


def send(**frame):
    print(json.dumps({"jsonrpc": "2.0", **frame}), flush=True)


def send_text(text, **scope):
    send(method="session/update", params={
        **scope,
        "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": text}},
    })


def send_scoped_updates(text):
    send_text("missing")
    send_text("null", sessionId=None)
    send_text("boolean", sessionId=False)
    send_text("foreign", sessionId="another session")
    send_text(text, sessionId="")


reverse_requests = [
    ("fixture/unknown", {}),
    ("fixture/unknown", {"sessionId": ""}),
    ("fixture/unknown", {"sessionId": "another session"}),
    ("_fixture/unknown", {}),
    ("session/request_permission", {}),
]
reverse_codes = {}
prompt_id = None
for line in sys.stdin:
    frame = json.loads(line)
    method = frame.get("method")
    request_id = frame.get("id")

    if method == "initialize":
        send(id=request_id, result={
            "protocolVersion": 1,
            "agentCapabilities": {"loadSession": True, "sessionCapabilities": {"close": {}}},
        })
    elif method == "session/load":
        send_scoped_updates("replayed text")
        send(id=request_id, result={})
    elif method == "session/new":
        send(id=request_id, result={"sessionId": ""})
    elif method == "session/prompt":
        prompt = frame["params"]["prompt"]
        if prompt[0]["text"] == "Check reverse request replies":
            prompt_id = request_id
            for index, (reverse_method, params) in enumerate(reverse_requests):
                send(id=f"reverse-{index}", method=reverse_method, params=params)
        else:
            send_scoped_updates("live text")
            send(id=request_id, result={"stopReason": "end_turn"})
    elif method == "session/close":
        send(id=request_id, result={})
    elif method is None and isinstance(request_id, str) and request_id.startswith("reverse-"):
        reverse_codes[request_id] = frame.get("error", {}).get("code")
        if len(reverse_codes) == len(reverse_requests):
            codes = [reverse_codes[f"reverse-{index}"] for index in range(len(reverse_requests))]
            send_text(json.dumps(codes), sessionId="")
            send(id=prompt_id, result={"stopReason": "end_turn"})
    elif method and "id" in frame:
        send(id=request_id, error={"code": -32601, "message": "Unknown fixture method"})
