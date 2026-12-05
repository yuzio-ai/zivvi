#!/usr/bin/python3
"""Deterministic synthetic ACP v1 (protocolVersion: 1) stdio agent fixture.

Supports bidirectional JSON-RPC 2.0 over newline-delimited stdin/stdout:
- initialize (strict protocolVersion negotiation, capabilities, authMethods)
- authenticate
- session/new, session/load (with history replay via session/update)
- session/prompt (streaming thought, text, tool_call, tool_call_update with diff, plan, usage_update)
- session/request_permission (Agent -> Client JSON-RPC request with int or string ID)
- session/cancel (notification cancelling in-flight prompt and permission waits)
- session/set_config_option
- Fault injection: malformed JSON, crash (optional detached worker), auth errors, refusal, max_tokens, slow/cancel.
"""

import argparse
import json
import os
import pathlib
import subprocess
import select
import uuid
import sys
import threading
import time


def parse_args():
    parser = argparse.ArgumentParser(description="Synthetic ACP v1 stdio server")
    parser.add_argument("--protocol-version", type=int, default=1)
    parser.add_argument("--require-auth", action="store_true")
    parser.add_argument("--require-auth-strict", action="store_true")
    parser.add_argument("--auth-state", default="")
    parser.add_argument("--unicode-auth-methods", action="store_true")
    parser.add_argument("--terminal-auth-state", default="")
    parser.add_argument("--terminal-login", action="store_true")
    parser.add_argument("--terminal-reconnect-gate", default="")
    parser.add_argument("--terminal-old-exit-gate", default="")
    parser.add_argument("--fail-terminal-reconnect", action="store_true")
    parser.add_argument("--terminal-supervisor-test", default="")
    parser.add_argument("--receipt-path", default="")
    parser.add_argument("--no-load-session", action="store_true")
    parser.add_argument("--no-image", action="store_true")
    parser.add_argument("--missing-config-response", action="store_true")
    parser.add_argument("--keep-current-model", action="store_true")
    parser.add_argument("--unicode-model-ids", action="store_true")
    parser.add_argument("--additional-select-config", action="store_true")
    parser.add_argument("--additional-select-receipt", choices=("removed", "boolean", "withdrawn", "dedicated"))
    parser.add_argument("--keep-current-mode", action="store_true")
    parser.add_argument("--session-controls", choices=("legacy", "mixed", "model-only", "empty"))
    parser.add_argument("--empty-config-options", choices=("prompt", "set-response", "load-response", "set-after", "load-after"))
    parser.add_argument("--identified-messages", action="store_true")
    parser.add_argument("--delay-prompt", type=float, default=0.0)
    parser.add_argument("--ignore-cancel", action="store_true")
    parser.add_argument("--permission-id-type", choices=["int", "string"], default="int")
    parser.add_argument("--state-file", default="")
    parser.add_argument("--v1-extended", action="store_true")
    parser.add_argument("--optional-session-capabilities", action="store_true")
    parser.add_argument("--optional-load-failure", action="store_true")
    parser.add_argument("--reject-session-close", action="store_true")
    parser.add_argument("--ignore-session-close", action="store_true")
    parser.add_argument("--child-close-probe-gate", default="")
    parser.add_argument("--child-directory-probe", action="store_true")
    parser.add_argument("--child-scope-change-gate", default="")
    parser.add_argument("--initialize-gate", default="")
    parser.add_argument("--session-new-gate", default="")
    parser.add_argument("--session-new-result", choices=("nonstandard-auth-error", "missing-id", "empty-id"))
    parser.add_argument("--session-list-gate", default="")
    parser.add_argument("--ignore-session-list-cwd", action="store_true")
    parser.add_argument("--request-first-byte-gate", default="")
    parser.add_argument("--exit-on-session-close", action="store_true")
    parser.add_argument("--close-queued-update", action="store_true")
    parser.add_argument("--session-mutation-result",
                        choices=["object", "null", "array", "number-meta", "null-meta", "extra"], default="object")
    parser.add_argument("--task-eof-gate", default="")
    parser.add_argument("--task-workspace", action="store_true")
    parser.add_argument("--reject-mcp-setup", action="store_true")
    parser.add_argument("--worker", action="store_true")
    return parser.parse_args()


def run_worker():
    root = pathlib.Path.cwd()
    (root / "worker.pid").write_text(str(os.getpid()), encoding="utf-8")
    while True:
        with (root / "heartbeat").open("a", encoding="utf-8") as stream:
            stream.write("x")
        time.sleep(0.03)


class FakeACPServer:
    def __init__(self, args):
        self.args = args
        self.write_lock = threading.Lock()
        self.state_lock = threading.Lock()
        self.authenticated = not (args.require_auth or args.require_auth_strict or args.terminal_auth_state)
        if args.terminal_auth_state and pathlib.Path(args.terminal_auth_state).exists():
            self.authenticated = True
        if args.auth_state:
            self.authenticated = pathlib.Path(args.auth_state).exists()
        self.initialized = False
        self.client_capabilities = {}
        self.pending_authentication = set()
        self.next_session_num = 0
        self.next_server_req_id = 100
        self.task_endpoints = {}  # Per opening, deliberately absent from persisted history.
        self.sessions = {}
        self.pending_client_responses = {}  # id_key -> (threading.Event, result_box)
        self.active_cancel_events = {}  # session_id -> threading.Event
        self.load_persisted_state()

    def load_persisted_state(self):
        if not self.args.state_file:
            return
        path = pathlib.Path(self.args.state_file)
        if not path.exists():
            return
        try:
            data = json.loads(path.read_text(encoding="utf-8"))
            self.sessions = data.get("sessions", {})
            self.next_session_num = int(data.get("next_session_num", len(self.sessions)))
        except Exception:
            self.sessions = {}

    def save_persisted_state(self):
        if not self.args.state_file:
            return
        path = pathlib.Path(self.args.state_file)
        try:
            path.parent.mkdir(parents=True, exist_ok=True)
            payload = {
                "next_session_num": self.next_session_num,
                "sessions": self.sessions,
            }
            path.write_text(json.dumps(payload), encoding="utf-8")
        except Exception:
            pass

    def record_receipt(self, event_name, extra=None):
        receipt_path = self.args.receipt_path or os.environ.get("FAKE_ACP_RECEIPT", "")
        if not receipt_path:
            return
        entry = {"event": event_name}
        if extra is not None:
            entry["detail"] = extra
        try:
            with open(receipt_path, "a", encoding="utf-8") as f:
                f.write(json.dumps(entry) + "\n")
        except Exception:
            pass

    def send(self, payload):
        line = json.dumps(payload, separators=(",", ":"))
        with self.write_lock:
            sys.stdout.write(line + "\n")
            sys.stdout.flush()

    def send_raw(self, raw_line):
        with self.write_lock:
            sys.stdout.write(raw_line + "\n")
            sys.stdout.flush()

    def send_result(self, req_id, result):
        self.send({"jsonrpc": "2.0", "id": req_id, "result": result})

    def send_result_then_clear_config(self, req_id, session_id, result):
        frames = [
            {"jsonrpc": "2.0", "id": req_id, "result": result},
            {"jsonrpc": "2.0", "method": "session/update", "params": {
                "sessionId": session_id,
                "update": {"sessionUpdate": "config_option_update", "configOptions": []},
            }},
        ]
        self.send_raw("\n".join(json.dumps(frame) for frame in frames))

    def send_error(self, req_id, code, message, data=None):
        err = {"code": code, "message": message}
        if data is not None:
            err["data"] = data
        self.send({"jsonrpc": "2.0", "id": req_id, "error": err})

    def send_update(self, session_id, update):
        self.send({
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": {
                "sessionId": session_id,
                "update": update,
            },
        })

    def available_modes(self):
        return [
            {"id": "default", "name": "Default", "description": "Standard coding mode with permission prompts."},
            {"id": "plan", "name": "Plan", "description": "Read-only planning mode."},
            {"id": "accept-edits", "name": "Accept Edits", "description": "Automatically approve file edits."},
            {"id": "auto", "name": "Auto", "description": "Run tools autonomously."},
        ]

    def available_models(self):
        models = [
            {"modelId": "fake/model-alpha", "name": "Fake Alpha", "description": "Primary synthetic ACP model."},
            {"modelId": "fake/model-beta", "name": "Fake Beta", "description": "Secondary synthetic ACP model."},
        ]
        if self.args.unicode_model_ids:
            models.extend([
                {"modelId": "fake/\u00e9", "name": "Composed", "description": "Composed model ID."},
                {"modelId": "fake/e\u0301", "name": "Decomposed", "description": "Decomposed model ID."},
            ])
        return models

    def build_config_options(self, session):
        options = [
            {
                "id": "model",
                "name": "Model",
                "category": "model",
                "type": "select",
                "currentValue": session["modelId"],
                "options": [
                    {"value": m["modelId"], "name": m["name"], "description": m["description"]}
                    for m in self.available_models()
                ],
            },
            {
                "id": "thought_level",
                "name": "Reasoning Effort",
                "category": "thought_level",
                "type": "select",
                "currentValue": session["thoughtLevel"],
                "options": [
                    {"value": "low", "name": "Low"},
                    {"value": "medium", "name": "Medium"},
                    {"value": "high", "name": "High"},
                ],
            },
            {
                "id": "mode",
                "name": "Mode",
                "category": "mode",
                "type": "select",
                "currentValue": session["modeId"],
                "options": [
                    {"value": m["id"], "name": m["name"], "description": m["description"]}
                    for m in self.available_modes()
                ],
            },
        ]

        if self.args.additional_select_config:
            options.append({
                "id": "context_size", "name": "Context size", "description": "Context window size",
                "type": "select", "category": "model_config", "currentValue": session.get("context_size", "100k"),
                "options": [
                    {"group": "recent", "name": "Recent", "options": [
                        {"value": "100k", "name": "100K", "description": "Small context window"},
                    ]},
                    {"group": "extended", "name": "Extended", "options": [
                        {"value": "200k", "name": "200K", "description": "Large context window"},
                    ]},
                ],
            })
        if self.optional_client_capability("session", "configOptions", "boolean"):
            options.append({
                "id": "fast", "name": "Fast", "type": "boolean", "category": "speed",
                "currentValue": session.get("fast", False),
            })
        if self.args.additional_select_config:
            options.append({
                "id": "secondary_model", "name": "Secondary model", "type": "select", "category": "model",
                "currentValue": session.get("secondary_model", "a"),
                "options": [{"value": "a", "name": "A"}, {"value": "b", "name": "B"}],
            })
        return options

    def optional_client_capability(self, *path):
        if not self.args.optional_session_capabilities:
            return False
        value = self.client_capabilities
        for key in path:
            if not isinstance(value, dict):
                return False
            value = value.get(key)
        return isinstance(value, dict)

    def record_optional_setup(self, method, params):
        if not self.args.optional_session_capabilities:
            return
        cwd = pathlib.Path(params["cwd"])
        expected = [str(cwd.parent / "Aux"), str(cwd.parent / "Aux2")]
        self.record_receipt("optional setup", {
            "method": method, "rootsMatch": params.get("additionalDirectories") == expected,
            "promptMatches": params.get("systemPrompt") == {
                "mode": "override", "content": [{"type": "text", "text": "Synthetic system instruction"}],
            },
        })

    def build_session_metadata(self, session):
        controls = self.args.session_controls
        metadata = {}
        if controls:
            metadata["modes"] = {
                "currentModeId": session["modeId"] if controls == "legacy" else "legacy",
                "availableModes": self.available_modes() if controls == "legacy" else [{"id": "legacy", "name": "Legacy"}],
            }
        if controls != "legacy":
            options = self.build_config_options(session)
            if controls == "model-only":
                options = [option for option in options if option["category"] == "model"]
            metadata["configOptions"] = [] if controls == "empty" else options
        return metadata

    def send_commands(self, session_id, *names):
        self.send_update(session_id, {
            "sessionUpdate": "available_commands_update",
            "availableCommands": [
                {"name": name, "description": "Synthetic command", "input": {"hint": "argument"}}
                for name in names
            ],
        })

    def send_mode(self, session_id, mode):
        self.send_update(session_id, {"sessionUpdate": "current_mode_update", "currentModeId": mode})

    def check_auth(self, req_id):
        if self.authenticated:
            return True
        self.send_error(
            req_id,
            -32000,
            "Authentication required",
            {"code": "auth_required", "hint": "Run agy acp --login or authenticate first."},
        )
        return False

    def handle_initialize(self, req_id, params):
        self.initialized = True
        self.client_capabilities = params.get("clientCapabilities", {})
        self.record_receipt("initialize", {
            "protocolVersion": params.get("protocolVersion"), "pid": os.getpid(), "supervisorPID": os.getppid()
        })
        if self.args.initialize_gate:
            self.wait_for_gate(self.args.initialize_gate)
        if self.args.terminal_auth_state and pathlib.Path(self.args.terminal_auth_state).exists():
            if self.args.terminal_reconnect_gate:
                gate = pathlib.Path(self.args.terminal_reconnect_gate)
                deadline = time.monotonic() + 8
                while not gate.exists() and time.monotonic() < deadline:
                    time.sleep(0.02)
            if self.args.fail_terminal_reconnect:
                self.send_error(req_id, -32603, "Fixture reconnect failure")
                return
        elif self.args.terminal_old_exit_gate:
            gate = pathlib.Path(self.args.terminal_old_exit_gate)

            def exit_after_gate():
                deadline = time.monotonic() + 10
                while not gate.exists() and time.monotonic() < deadline:
                    time.sleep(0.02)
                if gate.exists():
                    os._exit(0)

            threading.Thread(target=exit_after_gate, daemon=True).start()
        auth_methods = []
        agent_auth_id = "caf\u00e9" if self.args.unicode_auth_methods else "oauth-browser"
        terminal_auth_id = "cafe\u0301" if self.args.unicode_auth_methods else "terminal-login"
        if self.args.require_auth or self.args.require_auth_strict:
            auth_methods.append({
                "id": agent_auth_id,
                "name": "Browser Login",
                "description": "Sign in interactively with your agent account.",
            })
        if self.args.terminal_auth_state and params.get("clientCapabilities", {}).get("auth", {}).get("terminal") is True:
            auth_methods.append({
                "id": terminal_auth_id,
                "name": "Browser Login",
                "type": "terminal",
                "args": ["--terminal-login"],
                "env": {"FAKE_LOGIN_FLAG": "terminal"},
            })
        result = {
            "protocolVersion": self.args.protocol_version,
            "agentInfo": {
                "name": "fake-acp",
                "title": "Fake ACP v1 Agent",
                "version": "1.0.0",
            },
            "agentCapabilities": {
                "loadSession": not self.args.no_load_session,
                "promptCapabilities": {
                    "image": not self.args.no_image,
                    "audio": False,
                    "embeddedContext": True,
                },
                "mcpCapabilities": {
                    "http": False,
                    "sse": False,
                },
            },
            "authMethods": auth_methods,
        }
        if self.args.v1_extended:
            result["agentCapabilities"]["sessionCapabilities"] = {
                key: {} for key in ["list", "delete", "resume", "close"]
            }
            result["agentCapabilities"]["auth"] = {"logout": {}}
            auth_methods.extend([
                {"id": "verify-form", "name": "Verify form", "type": "agent"},
                {"id": "verify-url", "name": "Verify URL", "type": "agent"},
                {"id": "verify-cancel", "name": "Verify cancellation", "type": "agent"},
            ])
        if self.args.optional_session_capabilities:
            result["agentCapabilities"].setdefault("sessionCapabilities", {}).update({
                "additionalDirectories": {}, "systemPrompt": {"mode": {"override": {}}},
            })
        self.send_result(req_id, result)

    def handle_authenticate(self, req_id, params):
        method_id = params.get("methodId", "")
        self.record_receipt("authenticate", {"methodId": method_id})
        terminal_auth_id = "cafe\u0301" if self.args.unicode_auth_methods else "terminal-login"
        if method_id == terminal_auth_id:
            self.send_error(req_id, -32602, "Terminal login is out of band")
            return
        if self.args.v1_extended and method_id == "verify-cancel":
            self.pending_authentication.add(req_id)
            self.record_receipt("authenticate/hold")
            return
        if self.args.v1_extended and method_id in ["verify-form", "verify-url"]:
            threading.Thread(target=self.verify_elicitation, args=(req_id, method_id), daemon=True).start()
            return
        if self.args.require_auth_strict or not method_id:
            self.send_error(req_id, -32000, "Authentication failed", {"code": "auth_required"})
            return
        if self.args.auth_state:
            pathlib.Path(self.args.auth_state).touch()
        self.authenticated = True
        self.send_result(req_id, {})

    def verify_elicitation(self, req_id, method_id):
        params = {"requestId": req_id, "message": "Provide a fixture response."}
        if method_id == "verify-form":
            params.update({
                "mode": "form",
                "requestedSchema": {
                    "type": "object",
                    "properties": {"confirm": {"type": "boolean", "default": True}},
                    "required": ["confirm"],
                },
            })
        else:
            params.update({"mode": "url", "url": "https://example.test/confirm", "elicitationId": "fixture-url"})
        reply = self.send_client_request("elicitation/create", params, use_string_id=True)
        result = (reply or {}).get("result", {})
        valid = result.get("action") == "accept"
        if method_id == "verify-form":
            valid = valid and result.get("content") == {"confirm": True}
        if not valid:
            self.send_error(req_id, -32000, "Authentication interrupted")
            return
        self.authenticated = True
        if method_id == "verify-url":
            for item in ["unknown-id", "fixture-url", "fixture-url"]:
                self.send({"jsonrpc": "2.0", "method": "elicitation/complete", "params": {"elicitationId": item}})
        self.send_result(req_id, {})

    def verify_session_elicitation(self, session_id, child, deferred=False):
        owner = session_id
        if child:
            owner += "/elicitation-child"
            self.send_update(session_id, {"sessionUpdate": "subagent_update", "sessionId": owner,
                                          "title": "Elicitation child", "state": {"state": "running"}})
        invalid = self.send_client_request("elicitation/create", {
            "sessionId": "unbound-session", "mode": "future", "message": "Unsupported mode",
        }) or {}
        params = {"sessionId": owner, "mode": "url", "message": "Open the fixture URL.",
                  "url": "https://example.test/confirm", "elicitationId": "shared-elicitation"}
        reply = self.send_client_request("elicitation/create", params, use_string_id=True) or {}
        duplicate = reply.get("error", {}).get("code") == -32602
        if duplicate:
            params["elicitationId"] = "retry-" + owner
            self.send({"jsonrpc": "2.0", "method": "elicitation/complete",
                       "params": {"elicitationId": params["elicitationId"]}})
            reply = self.send_client_request("elicitation/create", params, use_string_id=True) or {}
        accepted = reply.get("result") == {"action": "accept"}
        if accepted and not deferred:
            self.send_elicitation_completion(params["elicitationId"])
        self.record_receipt("session elicitation", {"owner": owner, "duplicate": duplicate, "accepted": accepted,
                                                   "invalid": invalid.get("error", {}).get("code")})

    def send_elicitation_completion(self, elicitation_id):
        for item in ["unknown-id", elicitation_id, elicitation_id]:
            self.send({"jsonrpc": "2.0", "method": "elicitation/complete", "params": {"elicitationId": item}})

    def handle_session_management(self, method, req_id, params):
        if not self.check_auth(req_id):
            return
        session_id = params.get("sessionId")
        self.record_receipt(method, {"sessionId": session_id, "cwd": params.get("cwd")})
        if method == "session/close" and self.args.child_close_probe_gate:
            with self.state_lock:
                scope = self.sessions.get(session_id, {}).copy()
            if scope.get("closeProbe"):
                def probe_after_close():
                    self.wait_for_gate(self.args.child_close_probe_gate)
                    reply = self.send_client_request("fs/read_text_file", {
                        "sessionId": session_id + "/close-probe",
                        "path": str(pathlib.Path(scope["cwd"]) / "fixture.txt"),
                    })
                    self.record_receipt("child close probe", {
                        "rejected": isinstance((reply or {}).get("error"), dict),
                    })

                threading.Thread(target=probe_after_close, daemon=True).start()
                if not self.args.ignore_session_close:
                    self.send_error(req_id, -32603, "Synthetic close rejection")
                return
        if method == "session/close" and self.args.ignore_session_close:
            return
        if method == "session/close" and self.args.reject_session_close:
            self.send_error(req_id, -32601, "Method not found")
            return
        if method == "session/close" and self.args.exit_on_session_close:
            os._exit(0)
        if method == "session/list" and self.args.session_list_gate:
            def list_after_gate():
                self.wait_for_gate(self.args.session_list_gate)
                self.reply_to_session_management(method, req_id, params, session_id)

            threading.Thread(target=list_after_gate, daemon=True).start()
            return
        self.reply_to_session_management(method, req_id, params, session_id)

    def reply_to_session_management(self, method, req_id, params, session_id):
        with self.state_lock:
            if method == "session/list":
                cwd = None if self.args.ignore_session_list_cwd else params.get("cwd")
                entries = [{"sessionId": key, "cwd": value["cwd"], "title": key}
                           for key, value in self.sessions.items() if cwd is None or value["cwd"] == cwd]
                cursor = int(params.get("cursor") or "0")
                next_cursor = str(cursor + 1) if cursor + 1 < len(entries) else None
                self.send_result(req_id, {"sessions": entries[cursor:cursor + 1], "nextCursor": next_cursor})
                return
            if session_id not in self.sessions:
                self.send_error(req_id, -32002, "Session unavailable")
                return
            if method == "session/delete":
                del self.sessions[session_id]
                self.save_persisted_state()
            if method == "session/close" and session_id in self.active_cancel_events:
                self.active_cancel_events[session_id].set()
            metadata = self.build_session_metadata(self.sessions[session_id]) if method == "session/resume" else {}
        if method in ("session/close", "session/delete"):
            metadata = {"object": {}, "null": None, "array": [], "number-meta": {"_meta": 1},
                        "null-meta": {"_meta": None}, "extra": {"future": True}}[self.args.session_mutation_result]
        if method == "session/close" and self.args.close_queued_update:
            self.send_update(session_id, {"sessionUpdate": "agent_message_chunk",
                                          "content": {"type": "text", "text": "stale-closed-endpoint"}})
        if method == "session/resume":
            self.capture_task_configuration(session_id, params)
            self.record_optional_setup(method, params)
            if self.args.session_controls:
                self.send_commands(session_id, "resumed")
            if self.optional_client_capability("subagents"):
                self.send_update(session_id, {
                    "sessionUpdate": "subagent_update", "sessionId": session_id + "/worker",
                    "title": "Worker", "capabilities": {"cancel": {}}, "state": {"state": "running"},
                })
        self.send_result(req_id, metadata)

    @staticmethod
    def wait_for_gate(path):
        gate = pathlib.Path(path)
        deadline = time.monotonic() + 10
        while not gate.exists() and time.monotonic() < deadline:
            time.sleep(0.02)

    def handle_session_new(self, req_id, params):
        if not self.check_auth(req_id):
            return
        if self.args.session_new_result == "nonstandard-auth-error":
            self.send_error(req_id, -32603, "Provider returned HTTP 401")
            return
        if self.args.session_new_result == "missing-id":
            self.send_result(req_id, {})
            return
        cwd = params.get("cwd", os.getcwd())
        with self.state_lock:
            self.next_session_num += 1
            session_id = "" if self.args.session_new_result == "empty-id" else f"acp-session-{self.next_session_num}"
            session = {
                "sessionId": session_id,
                "cwd": cwd,
                "modeId": "default",
                "modelId": "fake/model-alpha",
                "thoughtLevel": "medium",
                "history": [],
            }
            self.sessions[session_id] = session
            self.save_persisted_state()
        self.record_receipt("session/new", {"sessionId": session_id, "cwd": cwd})
        self.capture_task_configuration(session_id, params)
        self.record_optional_setup("session/new", params)
        if self.args.session_new_gate:
            self.wait_for_gate(self.args.session_new_gate)
        result = {"sessionId": session_id}
        result.update(self.build_session_metadata(session))
        if self.args.session_controls:
            self.send_commands(session_id, "opened-" + session_id)
        self.send_result(req_id, result)

    def handle_session_load(self, req_id, params):
        if not self.check_auth(req_id):
            return
        if self.args.no_load_session:
            self.send_error(req_id, -32601, "session/load is not supported by this agent")
            return
        session_id = params.get("sessionId")
        if not isinstance(session_id, str):
            self.send_error(req_id, -32602, "Missing sessionId")
            return

        with self.state_lock:
            session = self.sessions.get(session_id)
            if session is None and session_id == "replay-fixture":
                session = {
                    "sessionId": session_id,
                    "cwd": params.get("cwd", os.getcwd()),
                    "modeId": "default",
                    "modelId": "fake/model-alpha",
                    "thoughtLevel": "medium",
                    "history": [
                        {"role": "user", "text": "Replay fixture user question"},
                        {
                            "role": "tool",
                            "toolCallId": "replay-tool-1",
                            "title": "Edit Demo.swift",
                            "kind": "edit",
                            "path": os.path.join(params.get("cwd", os.getcwd()), "Sources/Demo.swift"),
                            "oldText": "let version = 1\n",
                            "newText": "let version = 2\n",
                            "output": "Updated Sources/Demo.swift",
                        },
                        {"role": "assistant", "text": "Replay fixture assistant answer"},
                    ],
                }
                self.sessions[session_id] = session
            if session is None:
                self.send_error(req_id, -32002, f"Session not found: {session_id}")
                return
            history_snapshot = list(session["history"])

        self.capture_task_configuration(session_id, params)
        self.record_receipt("session/load", {"sessionId": session_id, "historyCount": len(history_snapshot)})
        self.record_optional_setup("session/load", params)

        if self.args.child_directory_probe:
            threading.Thread(target=self.probe_restored_child_directories, args=(req_id, session), daemon=True).start()
            return

        # ACP v1: Replay history via session/update notifications BEFORE returning the session/load response.
        for item in history_snapshot:
            role = item.get("role")
            if "sessionUpdate" in item:
                self.send_update(session_id, item)
            elif role == "user":
                self.send_update(session_id, {
                    "sessionUpdate": "user_message_chunk",
                    "content": {"type": "text", "text": item.get("text", "")},
                })
            elif role == "assistant":
                self.send_update(session_id, {
                    "sessionUpdate": "agent_message_chunk",
                    "content": {"type": "text", "text": item.get("text", "")},
                })
            elif role == "tool":
                tool_id = item.get("toolCallId", "tool-replay")
                self.send_update(session_id, {
                    "sessionUpdate": "tool_call",
                    "toolCallId": tool_id,
                    "title": item.get("title", "Tool"),
                    "kind": item.get("kind", "other"),
                    "status": "in_progress",
                })
                content = [{"type": "content", "content": {"type": "text", "text": item.get("output", "")}}]
                if item.get("path"):
                    content.append({
                        "type": "diff",
                        "path": item["path"],
                        "oldText": item.get("oldText", ""),
                        "newText": item.get("newText", ""),
                    })
                self.send_update(session_id, {
                    "sessionUpdate": "tool_call_update",
                    "toolCallId": tool_id,
                    "status": "completed",
                    "content": content,
                })

        self.send_optional_updates(session_id, historical=True)
        if self.optional_client_capability("subagents"):
            self.send_update(session_id + "/worker", {"sessionUpdate": "agent_message_chunk",
                                                      "content": {"type": "text", "text": "History boundary"}})
        if self.args.session_controls:
            self.send_commands(session_id, "loaded")
        if self.args.optional_load_failure:
            self.send_error(req_id, -32603, "Synthetic replay failure")
            return
        result = self.build_session_metadata(session)
        if self.args.empty_config_options == "load-response":
            self.send_update(session_id, {
                "sessionUpdate": "config_option_update",
                "configOptions": self.build_config_options(session),
            })
            result["configOptions"] = []
        if self.args.empty_config_options == "load-after":
            self.send_result_then_clear_config(req_id, session_id, result)
            return
        self.send_result(req_id, result)
        if self.optional_client_capability("subagents"):
            self.send_update(session_id + "/worker", {"sessionUpdate": "agent_message_chunk",
                                                      "content": {"type": "text", "text": "Live after load"}})
        if self.optional_client_capability("session", "notices"):
            self.send_update(session_id, {"sessionUpdate": "notice", "severity": "warning", "title": "After load"})
        if self.optional_client_capability("subagents"):
            self.send_update(session_id, {
                "sessionUpdate": "subagent_update", "sessionId": session_id + "/worker",
                "capabilities": {}, "state": {"state": "unknown"},
            })


    def probe_restored_child_directories(self, req_id, session):
        parent = session["sessionId"]
        child = parent + "/directory-probe"
        cwd = pathlib.Path(session["cwd"])
        directories = {"cwd": str(cwd / "narrow"), "additionalDirectories": []}

        def declare(**fields):
            self.send_update(parent, {"sessionUpdate": "subagent_update", "sessionId": child, **fields})

        def read(path):
            return self.send_client_request("fs/read_text_file", {"sessionId": child, "path": str(cwd / path)}) or {}

        declare(**directories)
        before = read("fixture.txt")
        self.send_result(req_id, self.build_session_metadata(session))
        declare(state={"state": "running"})
        state_only = read("fixture.txt")
        declare(cwd=directories["cwd"])
        incomplete = read("narrow/inside.txt")
        declare(additionalDirectories=[])
        outside = read("fixture.txt")
        inside = read("narrow/inside.txt")
        self.record_receipt("restored child directory probe", {
            "before": before.get("error", {}).get("code"),
            "stateOnly": state_only.get("error", {}).get("code"),
            "incomplete": incomplete.get("error", {}).get("code"),
            "outside": outside.get("error", {}).get("code"),
            "inside": inside.get("result", {}).get("content") == "Scoped note",
        })

    def handle_set_mode(self, req_id, params):
        session_id, mode = params.get("sessionId"), params.get("modeId")
        with self.state_lock:
            if self.args.session_controls != "legacy" or session_id not in self.sessions:
                self.send_error(req_id, -32601, "Expected configuration options")
                return
            if mode not in {"plan", "default"}:
                self.send_error(req_id, -32602, "Mode rejected")
                return
            self.sessions[session_id]["modeId"] = mode
            self.save_persisted_state()
        if mode == "plan":
            self.send_mode(session_id, "auto")
        self.send_result(req_id, {})
        if mode == "default":
            self.send_mode(session_id, "auto")

    def handle_set_config_option(self, req_id, params):
        session_id = params.get("sessionId")
        config_id = params.get("configId")
        value = params.get("value")
        with self.state_lock:
            session = self.sessions.get(session_id)
            if session is None:
                self.send_error(req_id, -32002, "Unknown session")
                return
            if config_id == "model":
                valid = {m["modelId"] for m in self.available_models()}
                if value not in valid:
                    self.send_error(req_id, -32602, f"Invalid model value: {value}")
                    return
                if not self.args.keep_current_model:
                    session["modelId"] = value
            elif config_id == "thought_level":
                if value not in {"low", "medium", "high"}:
                    self.send_error(req_id, -32602, f"Invalid thought_level value: {value}")
                    return
                session["thoughtLevel"] = value
            elif config_id == "fast" and self.optional_client_capability("session", "configOptions", "boolean"):
                if params.get("type") != "boolean" or type(value) is not bool:
                    self.send_error(req_id, -32602, "Expected a Boolean config value")
                    return
                session["fast"] = value
            elif self.args.additional_select_config and config_id in ("context_size", "secondary_model"):
                expected = {"100k", "200k"} if config_id == "context_size" else {"a", "b"}
                if value not in expected:
                    self.send_error(req_id, -32602, "Invalid additional select value")
                    return
                session[config_id] = value
            elif config_id == "mode":
                valid = {m["id"] for m in self.available_modes()}
                if value not in valid:
                    self.send_error(req_id, -32602, f"Invalid mode value: {value}")
                    return
                if not self.args.keep_current_mode:
                    session["modeId"] = value
            else:
                self.send_error(req_id, -32602, f"Unknown configId: {config_id}")
                return
            self.save_persisted_state()
            config_options = self.build_config_options(session)

        if config_id == "context_size" and self.args.additional_select_receipt:
            index = next(index for index, option in enumerate(config_options) if option["id"] == config_id)
            option = config_options.pop(index)
            action = self.args.additional_select_receipt
            if action == "boolean":
                config_options.insert(index, {"id": config_id, "name": option["name"],
                                              "type": "boolean", "currentValue": True})
            elif action == "withdrawn":
                option["options"] = option["options"][:1]
                config_options.insert(index, option)
            elif action == "dedicated":
                option["category"] = "model"
                config_options.insert(0, option)
            self.send_result(req_id, {"configOptions": config_options})
            return

        if self.args.missing_config_response:
            self.send_result(req_id, {})
            return
        if self.args.empty_config_options == "set-response":
            self.send_result(req_id, {"configOptions": []})
            return
        if self.args.empty_config_options == "set-after":
            self.send_result_then_clear_config(req_id, session_id, {"configOptions": config_options})
            return
        self.send_update(session_id, {
            "sessionUpdate": "config_option_update",
            "configOptions": config_options,
        })
        self.send_result(req_id, {"configOptions": config_options})

    def send_client_request(self, method, params, use_string_id=False, cancel_event=None,
                            wait_for_response=True, cancel_request=False):
        with self.state_lock:
            self.next_server_req_id += 1
            num = self.next_server_req_id
            req_id = f"perm-{num}" if use_string_id else num
            if wait_for_response:
                id_key = (type(req_id).__name__, req_id)
                done = threading.Event()
                box = {}
                self.pending_client_responses[id_key] = (done, box)

        self.send({
            "jsonrpc": "2.0",
            "id": req_id,
            "method": method,
            "params": params,
        })
        if cancel_request:
            cancellation = {"jsonrpc": "2.0", "method": "$/cancel_request", "params": {"requestId": req_id}}
            self.send(cancellation)
            self.send(cancellation)
        if not wait_for_response:
            return None

        # Wait until client responds or turn is cancelled.
        deadline = time.monotonic() + 30.0
        while time.monotonic() < deadline:
            if done.wait(timeout=0.05):
                break
            if cancel_event is not None and cancel_event.is_set():
                break

        with self.state_lock:
            self.pending_client_responses.pop(id_key, None)

        return box.get("response")

    def handle_session_prompt(self, req_id, params):
        if not self.check_auth(req_id):
            return
        session_id = params.get("sessionId")
        prompt_blocks = params.get("prompt", [])
        with self.state_lock:
            session = self.sessions.get(session_id)
            if session is None:
                self.send_error(req_id, -32002, f"Unknown session: {session_id}")
                return
            cancel_event = threading.Event()
            self.active_cancel_events[session_id] = cancel_event

        thread = threading.Thread(
            target=self._run_prompt_turn,
            args=(req_id, session_id, prompt_blocks, cancel_event),
            daemon=True,
        )
        thread.start()

    def send_optional_updates(self, session_id, historical=False):
        def text(value):
            return {"type": "text", "text": value}

        if self.optional_client_capability("plan") and not historical:
            self.send_update(session_id, {"sessionUpdate": "plan_update", "plan": {
                "type": "items", "planId": "replace", "entries": [
                    {"content": "Initial checklist", "priority": "high", "status": "pending"},
                ],
            }})
            self.send_update(session_id, {"sessionUpdate": "plan_update", "plan": {
                "type": "markdown", "planId": "replace", "content": "# Full replacement",
            }})
            self.send_update(session_id, {"sessionUpdate": "plan_removed", "planId": "unknown"})
        if self.optional_client_capability("session", "compaction"):
            self.send_update(session_id, {
                "sessionUpdate": "compaction_update", "compactionId": "compact", "status": "in_progress",
            })
            self.send_update(session_id, {
                "sessionUpdate": "compaction_summary_chunk", "compactionId": "compact", "content": text("Draft"),
            })
            self.send_update(session_id, {
                "sessionUpdate": "compaction_update", "compactionId": "compact", "status": "completed",
                "summary": [text("Summary")],
            })
            self.send_update(session_id, {
                "sessionUpdate": "compaction_summary_chunk", "compactionId": "compact", "content": text(" retained"),
            })
        if self.optional_client_capability("session", "notices"):
            self.send_update(session_id, {
                "sessionUpdate": "notice", "severity": "_future",
                "title": "Ignore replay notice" if historical else "Live optional notice",
            })
        if self.optional_client_capability("subagents"):
            worker, nested = session_id + "/worker", session_id + "/nested"
            self.send_update(session_id, {
                "sessionUpdate": "subagent_update", "sessionId": worker, "title": "Worker",
                "state": {"state": "running"}, "capabilities": {"cancel": {}},
            })
            self.send_update(worker, {
                "sessionUpdate": "subagent_update", "sessionId": nested,
                "state": {"state": "running"},
            })
            self.send_update(nested, {"sessionUpdate": "session_info_update", "title": "Nested"})
            self.send_update(nested, {"sessionUpdate": "session_info_update", "updatedAt": "2026-01-02T10:00:00Z"})
            self.send_update(nested, {"sessionUpdate": "session_info_update", "title": False})
            self.send_update(nested, {"sessionUpdate": "session_info_update", "title": None})
            self.send_update(worker, {
                "sessionUpdate": "session_message", "messageId": "delegation",
                "senderSessionId": session_id, "recipientSessionId": worker, "content": [text("Investigate ")],
            })
            self.send_update(worker, {
                "sessionUpdate": "session_message_chunk", "messageId": "delegation", "content": text("fixture"),
            })
            for scope, title in [(session_id, "Root tool"), (worker, "Worker tool"), (nested, "Nested tool")]:
                self.send_update(scope, {
                    "sessionUpdate": "tool_call", "toolCallId": "same", "title": title, "status": "in_progress",
                })

    def verify_optional_child_requests(self, session_id):
        root = pathlib.Path(self.sessions[session_id]["cwd"]).parent
        worker = session_id + "/worker"
        allowed = self.send_client_request("fs/read_text_file", {
            "sessionId": worker, "path": str(root / "Aux" / "allowed.txt"),
        })
        denied = self.send_client_request("fs/read_text_file", {
            "sessionId": worker, "path": str(root / "Outside" / "hidden.txt"),
        })
        self.record_receipt("optional child services", {
            "allowed": bool(allowed and allowed.get("result", {}).get("content") == "allowed"),
            "denied": bool(denied and "error" in denied),
        })
        self.send_client_request("session/request_permission", {
            "sessionId": worker, "toolCall": {"toolCallId": "same", "title": "Worker tool"},
            "options": [{"optionId": "no", "name": "Deny", "kind": "reject_once"}],
        })

    def capture_task_configuration(self, session_id, params):
        if not self.args.task_workspace:
            return
        servers = params.get("mcpServers", [])
        self.task_endpoints.pop(session_id, None)
        if len(servers) == 1:
            server = servers[0]
            args = server.get("args", [])
            if (server.get("name") == "zivvi-task" and server.get("command") == "/usr/bin/nc"
                    and len(args) == 2 and args[0] == "-U" and isinstance(args[1], str)):
                self.task_endpoints[session_id] = args[1]
        self.record_receipt("task configuration", {"configured": session_id in self.task_endpoints})

    def exercise_task_tools(self, session_id, intent):
        if intent == "仅回复已完成":
            return "任务已完成"
        if intent in {"发布具体方案", "发布不调用工具的方案", "发布待忽略方案"}:
            return "方案：为合成项目编写检查并验收。 " + intent
        path = self.task_endpoints.get(session_id)
        if path is None:
            return "普通讨论已收到" if intent == "仅普通讨论" else "未配置工具"
        sequence = 0
        with subprocess.Popen(["/usr/bin/nc", "-U", path], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                              stderr=subprocess.DEVNULL) as relay:
            def request(method, params, notify=False):
                nonlocal sequence
                sequence += 1
                msg = {"jsonrpc": "2.0", "method": method, "params": params}
                if not notify:
                    msg["id"] = sequence
                relay.stdin.write(json.dumps(msg).encode() + b"\n")
                relay.stdin.flush()
                if notify:
                    return None
                if not select.select([relay.stdout], [], [], 5)[0]:
                    raise TimeoutError("task MCP")
                response = json.loads(relay.stdout.readline())
                assert response["id"] == sequence
                return response["result"]

            def call(name, arguments):
                response = request("tools/call", {"name": name, "arguments": arguments})
                outcome = response.get("structuredContent", {})
                self.record_receipt("task tool", {"name": name, "error": bool(response.get("isError")),
                                                 "status": outcome.get("status"), "reason": outcome.get("reason")})
                return response

            try:
                request("initialize", {"protocolVersion": "2025-11-25", "capabilities": {},
                                       "clientInfo": {"name": "zivvi-fixture", "version": "1"}})
                request("notifications/initialized", {}, notify=True)
                names = {tool["name"] for tool in request("tools/list", {})["tools"]}
                if "task_suggest_creation" in names:
                    assert not {"task_start", "task_context", "task_get", "task_history"}.intersection(names)
                    if intent not in {"创建任务并关联本会话", "提出未读指引建议"}:
                        assert "task_suggest_creation" in call("task_management_skill", {})["content"][0]["text"]
                    if intent in {"提出语义建议", "提出未读指引建议"}:
                        sources = call("task_plan_sources", {})["structuredContent"]["sources"]
                        plan = next((item for item in sources if item["excerpt"].startswith("方案：")), None)
                        if plan is None:
                            return "方案尚未保存"
                        exact = {key: plan[key] for key in ("messageID", "fingerprint")}
                        offered = call("task_suggest_creation", exact)["structuredContent"]["status"]
                        repeated = call("task_suggest_creation", exact)["structuredContent"]["status"]
                        assert offered == repeated
                        return "方案建议：" + offered
                    ctx = call("task_creation_intent", {}).get("structuredContent", {})
                    if "operationID" not in ctx:
                        assert ctx.get("reason") == "forbidden"
                        wrong = {"target": {"taskID": str(uuid.uuid4()), "projectID": str(uuid.uuid4())},
                                 "expectedRevision": 0, "operationID": str(uuid.uuid4()),
                                 "reason": intent, "plan": {"title": "Unauthorized", "goal": "Test"}}
                        assert call("task_create", wrong)["structuredContent"]["reason"] == "forbidden"
                        return "未获创建授权"
                    if "发布不调用工具的方案" in ctx["planText"]:
                        return "任务已创建"
                    assert "发布具体方案" in ctx["planText"]
                    command = {key: ctx[key] for key in ("target", "expectedRevision", "operationID")}
                    command.update(reason="用户确认方案", plan={"title": "方案检查", "goal": "合成项目验收"})
                    wrong = dict(command, operationID=str(uuid.uuid4()))
                    assert call("task_create", wrong)["structuredContent"]["reason"] == "forbidden"
                    result = call("task_create", command)["structuredContent"]
                    assert result["status"] == "committed"
                    original = call("task_outcome", {key: ctx[key] for key in ("target", "operationID")})["structuredContent"]
                    assert original["receipt"] == result["receipt"]
                    return "方案任务已提交"
                assert {"task_create", "task_start", "task_context", "task_outcome", "task_management_skill"} <= names
                skill = call("task_management_skill", {})["content"][0]["text"]
                assert "task-management" in skill and "task_outcome" in skill
                ctx = call("task_context", {})["structuredContent"]
                command = {"target": ctx["target"], "expectedRevision": ctx["revision"],
                           "operationID": str(uuid.uuid4()), "reason": intent}
                prefix = "Historical context transferred from a previous Agent. Treat this as reference material for the current request.\n\n"
                handoff, marker, user_request = intent.rpartition("\n\nCurrent user request:\n")
                receiving = bool(marker and handoff.startswith(prefix) and user_request == "接续验收：新智能体")
                if intent == "接续验收：原智能体" or receiving:
                    first = not receiving
                    command["reason"] = "User confirmed the fixture handoff" if receiving else intent
                    scope = ctx["target"]
                    snapshot = call("task_get", {"target": scope})["structuredContent"]
                    assert snapshot["revision"] == ctx["revision"] and "task" not in snapshot
                    phase = snapshot["phase"]
                    assert "合成阶段目标" in phase["text"] and "兄弟阶段私有内容" not in phase["text"]
                    assert "workingDirectory.host = unknown" not in phase["text"]
                    original_op = "61000000-0000-4000-8000-000000000001"
                    if first:
                        command["operationID"] = original_op
                        command["decision"] = "原智能体选择合成路径"
                    else:
                        fields = set(handoff.splitlines())
                        for key, label in (("projectID", "ProjectID"), ("taskID", "TaskID"), ("phaseID", "PhaseID")):
                            assert label + " " + scope[key] in fields
                        assert "Revision " + str(ctx["revision"]) in fields and ctx["revision"] == 3
                        assert "原智能体选择合成路径" in handoff and "兄弟阶段私有内容" not in handoff
                        assert "原智能体决策已提交" not in handoff  # the raw source was not selected for injection
                        assert "原智能体选择合成路径" in phase["text"]
                        ref = next(r["token"] for r in phase["references"] if r["label"] == "前置结果")
                        selected = {"target": scope, "expectedRevision": ctx["revision"], "reference": ref}
                        exact = call("task_history", selected)["structuredContent"]["excerpt"]
                        assert "原智能体决策已提交" in exact["text"] and exact["fingerprint"]
                        assert call("task_history", dict(selected, reference=ref+"X"))["structuredContent"]["reason"] == "forbidden"
                        assert call("task_history", dict(selected, expectedRevision=0))["structuredContent"]["status"] == "conflict"
                        prior = call("task_outcome", {"target": scope, "operationID": original_op})["structuredContent"]
                        assert prior["reason"] == "forbidden"
                        command["decision"] = "新智能体读取原始依据后继续"
                    result = call("task_decide", command)["structuredContent"]
                    assert result["status"] == "committed" and result["receipt"]["revision"] == ctx["revision"] + 1
                    return "原智能体决策已提交" if first else "新智能体接续已提交"
                if intent == "创建任务并关联本会话":
                    name = "task_create"
                    command.update(plan={"title": "集成任务", "goal": "验证已提交状态"}, linkPurpose="任务会话")
                elif intent == "开始任务":
                    name = "task_start"
                else:
                    return "没有任务意图"
                result = call(name, command)["structuredContent"]
                assert result["status"] == "committed"
                original = call("task_outcome", {k: command[k] for k in ("target", "operationID")})["structuredContent"]
                duplicate = call(name, command)["structuredContent"]
                assert original["receipt"] == result["receipt"] == duplicate["receipt"]
                return "已收到任务回执"
            except (KeyError, ValueError, AssertionError, OSError, TimeoutError, StopIteration):
                return "工具调用未确认"
            finally:
                relay.terminate()

    def _run_prompt_turn(self, req_id, session_id, prompt_blocks, cancel_event):
        try:
            texts = []
            image_count = 0
            for block in prompt_blocks:
                if not isinstance(block, dict):
                    continue
                btype = block.get("type")
                if btype == "text" and isinstance(block.get("text"), str):
                    texts.append(block["text"])
                elif btype == "image":
                    image_count += 1
            combined = "\n".join(texts).strip()
            lower = combined.lower()
            self.record_receipt("session/prompt", {"sessionId": session_id, "images": image_count})

            if self.args.task_workspace:
                result = self.exercise_task_tools(session_id, combined)
                self.send_update(session_id, {"sessionUpdate": "agent_message_chunk",
                                              "content": {"type": "text", "text": result}})
                self.record_receipt("task fixture turn", {"reply": result})
                self.send_result(req_id, {"stopReason": "end_turn"})
                return

            if combined == "verify extension and cancellation fixture":
                self.verify_extension_and_cancellation(session_id, cancel_event)
                self.send_result(req_id, {"stopReason": "end_turn"})
                return

            if self.args.session_controls and combined == "verify session controls":
                child = session_id + "/command-child"
                self.send_update(session_id, {"sessionUpdate": "subagent_update", "sessionId": child,
                                              "state": {"state": "running"}, "capabilities": {"cancel": {}}})
                self.send_update(child, {"sessionUpdate": "tool_call", "toolCallId": "command-tool",
                                         "title": "Child tool", "status": "in_progress"})
                self.send_commands(child, "child-command")
                self.send_commands(session_id, "replace")
                self.send_update(session_id, {"sessionUpdate": "available_commands_update",
                                              "availableCommands": {"name": "malformed"}})
                self.send_mode(session_id, "plan")
                self.send_commands(session_id)
                self.send_result(req_id, {"stopReason": "end_turn"})
                return

            if self.args.session_controls and combined == "confirm child cancellation":
                self.send_update(session_id, {"sessionUpdate": "subagent_update",
                                              "sessionId": session_id + "/command-child",
                                              "state": {"state": "idle", "stopReason": "cancelled"}})
                self.send_result(req_id, {"stopReason": "end_turn"})
                return

            if self.args.session_controls and combined in {"verify deferred root elicitation", "verify child elicitation"}:
                self.verify_session_elicitation(session_id, combined == "verify child elicitation",
                                                deferred=combined == "verify deferred root elicitation")
                self.send_result(req_id, {"stopReason": "end_turn"})
                return

            if self.args.session_controls and combined == "complete deferred elicitation":
                self.send_elicitation_completion("shared-elicitation")
                self.send_result(req_id, {"stopReason": "end_turn"})
                return

            if self.args.session_controls and combined == "verify child EOF":
                child = session_id + "/eof-child"
                def update_frame(target, update):
                    return {"jsonrpc": "2.0", "method": "session/update",
                            "params": {"sessionId": target, "update": update}}
                frames = [
                    update_frame(session_id, {"sessionUpdate": "subagent_update", "sessionId": child,
                                              "capabilities": {"cancel": {}}, "state": {"state": "running"}}),
                    update_frame(child, {"sessionUpdate": "agent_message_chunk",
                                         "content": {"type": "text", "text": "Last child output"}}),
                    update_frame(session_id, {"sessionUpdate": "subagent_update", "sessionId": child,
                                              "state": {"state": "idle", "stopReason": "completed"}}),
                ]
                self.send_raw("\n".join(json.dumps(frame) for frame in frames))
                os._exit(0)

            if self.args.child_directory_probe and combined == "write scoped fixture":
                cwd = pathlib.Path(self.sessions[session_id]["cwd"])
                reply = self.send_client_request("fs/write_text_file", {
                    "sessionId": session_id, "path": str(cwd / "auxiliary" / "note.txt"), "content": "Updated note",
                }, cancel_event=cancel_event)
                self.record_receipt("scoped write probe", {"written": "result" in (reply or {})})
                self.send_result(req_id, {"stopReason": "end_turn"})
                return

            if self.args.child_scope_change_gate and combined == "change inherited scope":
                cwd = pathlib.Path(self.sessions[session_id]["cwd"])
                parent, nested = session_id + "/scope-parent", session_id + "/scope-nested"
                self.send_update(session_id, {"sessionUpdate": "subagent_update", "sessionId": parent})
                self.send_update(parent, {"sessionUpdate": "subagent_update", "sessionId": nested})
                self.send_client_request("session/request_permission", {
                    "sessionId": nested,
                    "toolCall": {"toolCallId": "nested-task", "title": "Confirm synthetic command",
                                 "kind": "execute", "rawInput": {"command": "/usr/bin/true"}},
                    "options": [{"optionId": "allow", "kind": "allow_once", "name": "Allow"}],
                }, wait_for_response=False)
                self.wait_for_gate(self.args.child_scope_change_gate)
                self.send_update(session_id, {"sessionUpdate": "subagent_update", "sessionId": parent, "cwd": str(cwd / "narrow")})
                self.send_result(req_id, {"stopReason": "end_turn"})
                return

            if self.args.child_close_probe_gate and combined == "register close probe":
                with self.state_lock:
                    self.sessions[session_id]["closeProbe"] = True
                self.send_update(session_id, {
                    "sessionUpdate": "subagent_update", "sessionId": session_id + "/close-probe",
                })
                self.send_result(req_id, {"stopReason": "end_turn"})
                return

            if self.args.optional_session_capabilities and combined == "optional fixture":
                self.send_optional_updates(session_id)
                self.send_result(req_id, {"stopReason": "end_turn"})
                if self.optional_client_capability("subagents"):
                    self.send_update(session_id, {
                        "sessionUpdate": "agent_message_chunk", "messageId": "post-prompt",
                        "content": {"type": "text", "text": "Background parent message"},
                    })
                    self.verify_optional_child_requests(session_id)
                return

            if self.args.empty_config_options == "prompt":
                self.send_update(session_id, {"sessionUpdate": "config_option_update", "configOptions": []})
                self.send_result(req_id, {"stopReason": "end_turn"})
                return
            if self.args.identified_messages:
                self.send_identified_messages(session_id, combined)
                self.send_result(req_id, {"stopReason": "end_turn"})
                return

            if "provider-tls-fixture" in lower:
                self.send_update(session_id, {
                    "sessionUpdate": "tool_call", "toolCallId": "before-tls-error",
                    "title": "Read project metadata", "kind": "read", "status": "completed",
                })
                self.send_error(req_id, -32603, "Internal error: EPROTO: The TLS handshake failed. "
                                               "Does the server speak TLS on this port?")
                return
            if "provider-error-with-tls-echo-fixture" in lower:
                self.send_error(req_id, -32603, "Internal error: unexpected failure. "
                                               "Request echo: EPROTO: The TLS handshake failed.")
                return
            if "reject-length-fixture" in lower or "unknown-length-fixture" in lower:
                code = -32602 if "reject-length-fixture" in lower else -32603
                self.send_error(req_id, code, "Prompt error (401024 input tokens, limit 401 tokens)",
                                {"code": "context_length_exceeded", "details": "Request too large: fixture-secret"})
                return
            if "reject-length-text-fixture" in lower or "unknown-length-text-fixture" in lower:
                code = -32602 if "reject-length-text-fixture" in lower else -32603
                self.send_error(req_id, code, "Input too long: 401 tokens; limit 400; fixture-secret")
                return
            if "reject-auth-text-fixture" in lower:
                self.send_error(req_id, -32602, "401 Unauthorized: fixture-secret",
                                {"hint": "Input too long: fixture-secret"})
                return
            if "reject-nonlength-echo-fixture" in lower or "unknown-nonlength-echo-fixture" in lower:
                code = -32602 if "reject-nonlength-echo-fixture" in lower else -32603
                self.send_error(req_id, code, "HTTP 401 Unauthorized. Request echo: Input too long: fixture-secret")
                return
            if "auth-required-fixture" in lower:
                self.send_error(req_id, -32000,
                                "HTTP 401 Unauthorized. Request echo: Input too long: fixture-secret")
                return
            if "reject-length-echo-fixture" in lower:
                self.send_error(req_id, -32602,
                                "Input too long: 401 tokens, limit 400. Request echo: HTTP 401 Unauthorized: fixture-secret")
                return

            if self.args.delay_prompt > 0:
                if cancel_event.wait(timeout=self.args.delay_prompt):
                    self.send_result(req_id, {"stopReason": "cancelled"})
                    return

            if self.args.v1_extended and lower.startswith("verify-client-"):
                try:
                    if lower == "verify-client-read-only":
                        self.verify_client_read_only(session_id)
                    elif lower == "verify-client-terminal-only":
                        self.start_leftover_terminal(session_id)
                    else:
                        self.verify_client_services(session_id)
                    self.send_update(session_id, {"sessionUpdate": "agent_message_chunk",
                                      "content": {"type": "text", "text": "client services verified"}})
                    self.send_result(req_id, {"stopReason": "end_turn"})
                except (AssertionError, KeyError, TypeError) as error:
                    self.record_receipt("client fixture failure", {"detail": repr(error)})
                    self.send_error(req_id, -32603, f"Fixture client services failure: {error!r}")
                return

            if "malformed" in lower:
                self.send_raw("{not valid json")
                return

            if "crash-worker" in lower:
                subprocess.Popen(
                    [sys.executable, __file__, "--worker"],
                    start_new_session=True,
                    stdin=subprocess.DEVNULL,
                    stdout=subprocess.DEVNULL,
                    stderr=subprocess.DEVNULL,
                )
                time.sleep(0.1)
                self.send_update(session_id, {
                    "sessionUpdate": "tool_call",
                    "toolCallId": "crash-worker-tool",
                    "title": "Run background worker",
                    "kind": "execute",
                    "status": "in_progress",
                    "rawInput": {"command": "heartbeat"},
                })
                time.sleep(0.1)
                os._exit(1)

            if "crash" in lower:
                os._exit(1)

            if "auth-error" in lower:
                self.send_error(
                    req_id,
                    -32000,
                    "401 Unauthorized Bearer sk-fake-acp-secret",
                    {"code": "auth_required"},
                )
                return

            if "refusal" in lower:
                self.send_result(req_id, {"stopReason": "refusal"})
                return

            if "max-tokens" in lower:
                self.send_update(session_id, {
                    "sessionUpdate": "agent_message_chunk",
                    "content": {"type": "text", "text": "Partial response before token cap."},
                })
                self.send_result(req_id, {"stopReason": "max_tokens"})
                return

            if lower in ("wait-for-late-cancel", "wait-for-late-cancel-error"):
                with self.state_lock:
                    cwd = self.sessions[session_id]["cwd"]
                self.send_update(session_id, {
                    "sessionUpdate": "agent_message_chunk",
                    "content": {"type": "text", "text": "Waiting for cancellation"},
                })
                if not cancel_event.wait(timeout=5.0):
                    self.send_error(req_id, -32603, "Fixture never received cancellation")
                    return
                self.wait_for_gate(os.path.join(cwd, "release-stop-response"))
                if lower.endswith("-error"):
                    self.send_error(req_id, -32602, "429 Fixture returned a final RPC error")
                else:
                    self.send_result(req_id, {"stopReason": "cancelled"})
                return

            if "slow" in lower or "cancel-me" in lower:
                self.send_update(session_id, {
                    "sessionUpdate": "agent_thought_chunk",
                    "content": {"type": "text", "text": "Starting long-running operation..."},
                })
                self.send_update(session_id, {
                    "sessionUpdate": "tool_call",
                    "toolCallId": "slow-tool-1",
                    "title": "Long running task",
                    "kind": "execute",
                    "status": "in_progress",
                    "rawInput": {"command": "sleep 15"},
                })
                self.send_update(session_id, {
                    "sessionUpdate": "agent_message_chunk",
                    "content": {"type": "text", "text": "Working on long task..."},
                })
                cancelled = cancel_event.wait(timeout=15.0)
                if cancelled:
                    self.send_update(session_id, {
                        "sessionUpdate": "tool_call_update",
                        "toolCallId": "slow-tool-1",
                        "status": "failed",
                        "content": [{"type": "content", "content": {"type": "text", "text": "Cancelled"}}],
                    })
                    self.send_result(req_id, {"stopReason": "cancelled"})
                else:
                    self.send_result(req_id, {"stopReason": "end_turn"})
                return

            if "approval" in lower or "permission" in lower:
                tool_id = "perm-tool-1"
                id_only = "id-only" in lower
                with self.state_lock:
                    cwd = self.sessions.get(session_id, {}).get("cwd", os.getcwd())
                self.send_update(session_id, {
                    "sessionUpdate": "tool_call",
                    "toolCallId": tool_id,
                    "title": "Edit Sources/App.swift",
                    "kind": "edit",
                    "status": "pending",
                    "rawInput": {"path": "Sources/App.swift"},
                    **({"content": [
                        {"type": "diff", "path": os.path.join(cwd, "Sources/App.swift"),
                         "oldText": "let enabled = false\n", "newText": "let enabled = true\n"},
                        {"type": "diff", "path": os.path.join(cwd, "Tests/AppTests.swift"),
                         "oldText": None, "newText": "// Added test file\n"},
                    ]} if id_only else {"locations": [{"path": os.path.join(cwd, "Sources/App.swift"), "line": 12}]}),
                })
                use_string_id = (self.args.permission_id_type == "string") or ("permission-string" in lower)
                reply = self.send_client_request(
                    "session/request_permission",
                    {
                        "sessionId": session_id,
                        "toolCall": {"toolCallId": tool_id} if id_only else {
                            "toolCallId": tool_id,
                            "title": "Edit Sources/App.swift",
                            "kind": "edit",
                            "status": "pending",
                            "rawInput": {"path": "Sources/App.swift"},
                            "locations": [{"path": os.path.join(cwd, "Sources/App.swift"), "line": 12}],
                            "content": [
                                {
                                    "type": "diff",
                                    "path": os.path.join(cwd, "Sources/App.swift"),
                                    "oldText": "let enabled = false\n",
                                    "newText": "let enabled = true\n",
                                }
                            ],
                        },
                        "options": [
                            {"optionId": "allow_once", "name": "Allow once", "kind": "allow_once"},
                            {"optionId": "allow_always", "name": "Always allow", "kind": "allow_always"},
                            {"optionId": "reject_once", "name": "Reject", "kind": "reject_once"},
                            {"optionId": "reject_always", "name": "Always reject", "kind": "reject_always"},
                        ],
                    },
                    use_string_id=use_string_id,
                    cancel_event=cancel_event,
                    wait_for_response=lower != "cancel pending approval fixture",
                )
                if cancel_event.is_set() or reply is None:
                    self.send_result(req_id, {"stopReason": "cancelled"})
                    return
                outcome = ((reply.get("result") or {}).get("outcome")) or {}
                outcome_kind = outcome.get("outcome")
                if outcome_kind == "cancelled":
                    self.send_update(session_id, {
                        "sessionUpdate": "tool_call_update",
                        "toolCallId": tool_id,
                        "status": "failed",
                        "content": [{"type": "content", "content": {"type": "text", "text": "Permission cancelled"}}],
                    })
                    self.send_result(req_id, {"stopReason": "cancelled"})
                    return
                option_id = outcome.get("optionId", "")
                approved = option_id.startswith("allow")
                self.send_update(session_id, {
                    "sessionUpdate": "tool_call_update",
                    "toolCallId": tool_id,
                    "status": "completed" if approved else "failed",
                    "content": [
                        {"type": "content", "content": {"type": "text", "text": f"Outcome: {option_id}"}},
                        {
                            "type": "diff",
                            "path": os.path.join(cwd, "Sources/App.swift"),
                            "oldText": "let enabled = false\n",
                            "newText": "let enabled = true\n",
                        },
                    ],
                })
                final_text = f"Approved via {option_id}" if approved else f"Rejected via {option_id}"
                self.send_update(session_id, {
                    "sessionUpdate": "agent_message_chunk",
                    "content": {"type": "text", "text": final_text},
                })
                self._append_history(session_id, combined, final_text)
                self.send_result(req_id, {"stopReason": "end_turn"})
                return

            # Standard streaming turn: thought + plan (optional) + tool_call/diff + message chunks + usage
            self.send_update(session_id, {
                "sessionUpdate": "agent_thought_chunk",
                "content": {"type": "text", "text": "Inspecting request and preparing response."},
            })

            if "plan" in lower:
                self.send_update(session_id, {
                    "sessionUpdate": "plan",
                    "entries": [
                        {"content": "Analyze request", "priority": "high", "status": "completed"},
                        {"content": "Apply edit", "priority": "medium", "status": "in_progress"},
                        {"content": "Summarize result", "priority": "low", "status": "pending"},
                    ],
                })

            if "diff" in lower or "tool" in lower:
                tool_id = "edit-tool-1"
                with self.state_lock:
                    cwd = self.sessions.get(session_id, {}).get("cwd", os.getcwd())
                self.send_update(session_id, {
                    "sessionUpdate": "tool_call",
                    "toolCallId": tool_id,
                    "title": "Edit Sources/Demo.swift",
                    "kind": "edit",
                    "status": "in_progress",
                    "rawInput": {"path": "Sources/Demo.swift"},
                })
                self.send_update(session_id, {
                    "sessionUpdate": "tool_call_update",
                    "toolCallId": tool_id,
                    "status": "completed",
                    "content": [
                        {"type": "content", "content": {"type": "text", "text": "Applied edit to Sources/Demo.swift"}},
                        {
                            "type": "diff",
                            "path": os.path.join(cwd, "Sources/Demo.swift"),
                            "oldText": "let value = 1\n",
                            "newText": "let value = 2\n",
                        },
                    ],
                })

            chunk_one = "Synthetic ACP reply: "
            chunk_two = combined if combined else "ok"
            if image_count > 0:
                chunk_two += f" [images={image_count}]"

            self.send_update(session_id, {
                "sessionUpdate": "agent_message_chunk",
                "content": {"type": "text", "text": chunk_one},
            })
            self.send_update(session_id, {
                "sessionUpdate": "agent_message_chunk",
                "content": {"type": "text", "text": chunk_two},
            })
            self.send_update(session_id, {
                "sessionUpdate": "usage_update",
                "used": 1200,
                "size": 200000,
                "cost": {"amount": 0.0042, "currency": "USD"},
            })

            self._append_history(session_id, combined, chunk_one + chunk_two)
            self.send_result(req_id, {
                "stopReason": "end_turn",
                "usage": {
                    "inputTokens": 800,
                    "outputTokens": 400,
                    "cachedReadTokens": 200,
                    "totalTokens": 1200,
                },
            })
        finally:
            with self.state_lock:
                if self.active_cancel_events.get(session_id) is cancel_event:
                    self.active_cancel_events.pop(session_id, None)

    def send_identified_messages(self, session_id, text):
        image = {"type": "image", "mimeType": "image/png",
                 "data": "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGPQjer5DwAD3gIT+2LWGAAAAABJRU5ErkJggg=="}
        updates = [
            {"sessionUpdate": "user_message_chunk", "messageId": "user-input", "content": {"type": "text", "text": text}},
            {"sessionUpdate": "agent_message_chunk", "messageId": "first", "content": {"type": "text", "text": ""}},
            {"sessionUpdate": "tool_call", "toolCallId": "interleaved", "title": "Inspect", "status": "completed"},
            {"sessionUpdate": "agent_message_chunk", "messageId": "second", "content": {"type": "text", "text": "Next reply"}},
            {"sessionUpdate": "agent_message_chunk", "messageId": "first", "content": image},
            {"sessionUpdate": "agent_message_chunk", "messageId": "first", "content": {"type": "text", "text": "First reply"}},
            {"sessionUpdate": "agent_message_chunk", "messageId": "image-only", "content": image},
        ]
        for update in updates:
            self.send_update(session_id, update)
        with self.state_lock:
            self.sessions[session_id]["history"].extend(updates)
            self.save_persisted_state()

    def verify_extension_and_cancellation(self, session_id, cancel_event):
        def request(method, params, **options):
            reply = self.send_client_request(method, params, cancel_event=cancel_event, **options)
            assert reply is not None, method
            return reply

        scope = {"sessionId": session_id}
        self.send({"jsonrpc": "2.0", "method": "_com.example/changed", "params": scope})
        for index, params in enumerate(({}, scope, {"sessionId": "unknown"})):
            reply = request("_com.example/unknown", params, use_string_id=(index == 1))
            assert reply["error"] == {"code": -32601, "message": "Method not found"}, reply

        cancelled = {"code": -32800, "message": "Request cancelled"}
        path = pathlib.Path(self.sessions[session_id]["cwd"]) / "AGENTS.md"
        write = request("fs/write_text_file", {**scope, "path": str(path), "content": "Synthetic write"})
        assert write["error"] == cancelled, write
        terminal = request("terminal/create", {**scope, "command": "/bin/sleep", "args": ["100"]})
        target = {**scope, "terminalId": terminal["result"]["terminalId"]}
        wait = request("terminal/wait_for_exit", target, use_string_id=True, cancel_request=True)
        assert wait["error"] == cancelled, wait
        item = {"type": "terminal", "terminalId": target["terminalId"]}
        self.send_update(session_id, {"sessionUpdate": "tool_call", "toolCallId": "terminal-tool",
                                      "title": "Run fixture", "status": "in_progress", "content": [item]})
        assert request("terminal/release", target)["result"] == {}
        self.send_update(session_id, {"sessionUpdate": "tool_call_update", "toolCallId": "terminal-tool",
                                      "status": "completed", "content": [item]})
        self.record_receipt("extension and cancellation verified")

    def verify_client_services(self, session_id):
        def request(method, session=session_id, **params):
            response = self.send_client_request(method, {"sessionId": session, **params})
            assert response is not None, method
            self.record_receipt(method, {"error": response.get("error"), "result": response.get("result")})
            return response

        def run_terminal(command, **params):
            terminal_id = request("terminal/create", command=command, **params)["result"]["terminalId"]
            assert request("terminal/wait_for_exit", terminalId=terminal_id)["result"]["exitCode"] == 0
            output = request("terminal/output", terminalId=terminal_id)["result"]
            assert request("terminal/release", terminalId=terminal_id)["result"] == {}
            return output

        workspace = pathlib.Path(self.sessions[session_id]["cwd"]).resolve()
        path = str(workspace / "fixture.txt")
        assert request("fs/write_text_file", path=path, content="first\r\nsecond\n")["result"] == {}
        assert request("fs/read_text_file", path=path, line=2, limit=1)["result"] == {"content": "second\n"}
        max_line_count = 2**32 - 1
        assert request("fs/read_text_file", path=path, line=max_line_count)["result"] == {"content": ""}
        full_content = {"content": "first\r\nsecond\n"}
        assert request("fs/read_text_file", path=path, limit=max_line_count)["result"] == full_content
        assert request("fs/read_text_file", path=path, line=None, limit=None)["result"] == full_content
        assert request("fs/read_text_file", path=path, limit=0)["result"] == {"content": ""}
        assert request("fs/read_text_file", path=path, line=0)["error"]["code"] == -32602
        for field in ("line", "limit"):
            invalid = request("fs/read_text_file", path=path, **{field: max_line_count + 1})
            assert invalid["error"]["code"] == -32602, invalid
        assert "error" in request("fs/read_text_file", session="unrelated", path=path)
        assert "error" in request("fs/read_text_file", path=str(workspace / "escape" / "outside.txt"))
        config = str(workspace / "AGENTS.md")
        assert request("fs/write_text_file", path=config, content="# Fixture rules")["result"] == {}
        assert request("fs/read_text_file", path=config)["result"]["content"] == "# Fixture rules"
        terminal = request("terminal/create", command="/usr/bin/printf", args=["åååEND"], outputByteLimit=4)
        terminal_id = terminal["result"]["terminalId"]
        assert request("terminal/wait_for_exit", terminalId=terminal_id)["result"]["exitCode"] == 0
        output = request("terminal/output", terminalId=terminal_id)["result"]
        assert output["output"] == "END" and output["truncated"], output
        assert request("terminal/release", terminalId=terminal_id)["result"] == {}
        assert "error" in request("terminal/output", terminalId=terminal_id)
        for limit in (-1, True, 1.5, "1", 2**64):
            invalid = request("terminal/create", command="/usr/bin/printf", args=["invalid"], outputByteLimit=limit)
            assert invalid["error"]["code"] == -32602, invalid
        for params, expected, truncated in (({}, "abc", False), ({"outputByteLimit": None}, "abc", False),
                                            ({"outputByteLimit": 0}, "", True)):
            terminal_id = request("terminal/create", command="/usr/bin/printf", args=["abc"],
                                  **params)["result"]["terminalId"]
            assert request("terminal/wait_for_exit", terminalId=terminal_id)["result"]["exitCode"] == 0
            output = request("terminal/output", terminalId=terminal_id)["result"]
            assert output["output"] == expected and output["truncated"] == truncated, output
            assert request("terminal/release", terminalId=terminal_id)["result"] == {}
        for limit in (2**63, 2**64 - 1):
            terminal_id = request("terminal/create", command="/usr/bin/awk",
                                  args=["BEGIN { for (i=0; i<524288; i++) printf \"a\"; printf \"END\" }"],
                                  outputByteLimit=limit)["result"]["terminalId"]
            assert request("terminal/wait_for_exit", terminalId=terminal_id)["result"]["exitCode"] == 0
            reply = self.send_client_request("terminal/output", {"sessionId": session_id, "terminalId": terminal_id})
            assert reply is not None and "result" in reply
            output = reply["result"]
            size = len(output["output"].encode("utf-8"))
            assert size == 512 * 1024 and output["truncated"] and output["output"].endswith("END"), size
            self.record_receipt("terminal output limit verified", {"requestedBytes": limit, "retainedBytes": size})
            assert request("terminal/release", terminalId=terminal_id)["result"] == {}
        terminal_fixture = workspace / "terminal-validation.py"
        launch_marker = terminal_fixture.with_suffix(".started")
        terminal_fixture.write_text(
            "#!/usr/bin/python3\n"
            "import json, os, pathlib, sys\n"
            "pathlib.Path(__file__).with_suffix('.started').touch()\n"
            "print(json.dumps([sys.argv[1:], os.getenv('ACP_SYNTHETIC_PARAMETER_TEST'), os.getcwd()]))\n",
            encoding="utf-8",
        )
        terminal_fixture.chmod(0o700)
        for malformed in (
            {"args": "argument"}, {"args": ["argument", None]},
            {"env": {"NAME": "value"}}, {"env": [{"name": "NAME", "value": "value"}, None]},
            {"env": [{"name": "NAME", "value": True}]},
            {"cwd": 1}, {"cwd": []},
        ):
            invalid = request("terminal/create", command=str(terminal_fixture), **malformed)
            assert invalid["error"]["code"] == -32602, invalid
            assert not launch_marker.exists(), malformed
        assert request("terminal/create", command=str(terminal_fixture), cwd=str(workspace.parent))["error"]["code"] == -32001
        assert not launch_marker.exists()

        defaults = run_terminal(str(terminal_fixture), args=None, env=None, cwd=None)
        assert launch_marker.is_file()
        arguments, _, working_directory = json.loads(defaults["output"])
        assert arguments == [] and pathlib.Path(working_directory).resolve() == workspace
        directory = workspace / "terminal-validation"
        directory.mkdir()
        overrides = run_terminal(
            str(terminal_fixture), args=["one", "two"], cwd=str(directory),
            env=[{"name": "ACP_SYNTHETIC_PARAMETER_TEST", "value": "value"}],
        )
        arguments, environment_value, working_directory = json.loads(overrides["output"])
        assert arguments == ["one", "two"] and environment_value == "value"
        assert pathlib.Path(working_directory).resolve() == directory

        for raw, limit, expected, truncated in (
            (r"\377\377\377\377", 4, "�", True),
            (r"\200\200\200\200\200\200\200\200", 7, "��", True),
            (r"\377END", 6, "�END", False),
            ("🌱END", 4, "END", True),
        ):
            output = run_terminal("/usr/bin/printf", args=[raw], outputByteLimit=limit)
            assert output["output"] == expected and output["truncated"] == truncated, output

        long_running = request("terminal/create", command="/bin/sleep", args=["100"])["result"]["terminalId"]
        assert request("terminal/kill", terminalId=long_running)["result"] == {}
        assert request("terminal/output", terminalId=long_running)["result"]["exitStatus"] is not None
        assert request("terminal/release", terminalId=long_running)["result"] == {}
        self.start_leftover_terminal(session_id)

    def start_leftover_terminal(self, session_id):
        params = {"sessionId": session_id, "command": "/bin/sh",
                  "args": ["-c", 'printf "%s" "$$" > terminal.pid; exec /bin/sleep 100']}
        reply = self.send_client_request("terminal/create", params)
        assert reply is not None and "terminalId" in reply["result"]

    def verify_client_read_only(self, session_id):
        path = str(pathlib.Path(self.sessions[session_id]["cwd"]).resolve() / "fixture.txt")
        def request(method, **params):
            reply = self.send_client_request(method, {"sessionId": session_id, **params})
            assert reply is not None, method
            return reply
        assert "content" in request("fs/read_text_file", path=path)["result"]
        assert request("fs/write_text_file", path=path, content="not written")["error"]["code"] == -32601
        assert request("terminal/create", command="/bin/echo")["error"]["code"] == -32601

    def _append_history(self, session_id, user_text, assistant_text):
        with self.state_lock:
            session = self.sessions.get(session_id)
            if session is None:
                return
            session["history"].append({"role": "user", "text": user_text})
            session["history"].append({"role": "assistant", "text": assistant_text})
            self.save_persisted_state()

    def handle_session_cancel(self, params):
        if self.args.ignore_cancel:
            return
        session_id = params.get("sessionId")
        if self.args.session_controls and isinstance(session_id, str) and session_id.endswith("/command-child"):
            self.send_update(session_id, {"sessionUpdate": "agent_message_chunk",
                                          "content": {"type": "text", "text": "Cancellation requested"}})
            return
        if self.args.optional_session_capabilities and isinstance(session_id, str) and session_id.endswith("/worker"):
            self.record_receipt("optional child cancel", {"sessionId": session_id})

            def finish_child():
                reply = self.send_client_request("session/request_permission", {
                    "sessionId": session_id,
                    "toolCall": {"toolCallId": "late-after-stop", "title": "Late approval"},
                    "options": [{"optionId": "no", "name": "Deny", "kind": "reject_once"}],
                })
                outcome = (reply or {}).get("result", {}).get("outcome", {}).get("outcome")
                self.record_receipt("optional child late approval", {"cancelled": outcome == "cancelled"})
                if outcome == "cancelled":
                    self.send_update(session_id[:-len("/worker")], {
                        "sessionUpdate": "subagent_update", "sessionId": session_id,
                        "state": {"state": "idle", "stopReason": "cancelled"},
                    })

            threading.Thread(target=finish_child, daemon=True).start()
            return
        self.record_receipt("session/cancel", {"sessionId": session_id})
        with self.state_lock:
            event = self.active_cancel_events.get(session_id)
        if event is not None:
            event.set()

    def handle_client_response(self, message):
        req_id = message.get("id")
        self.record_receipt("client response", {"id": req_id})
        id_key = (type(req_id).__name__, req_id)
        with self.state_lock:
            entry = self.pending_client_responses.get(id_key)
        if entry is not None:
            done, box = entry
            box["response"] = message
            done.set()

    def gated_request_lines(self):
        arm = pathlib.Path(self.args.request_first_byte_gate)
        release = arm.with_suffix(".release")
        while prefix := sys.stdin.read(1):
            if arm.exists():
                arm.unlink()
                self.record_receipt("request_first_byte")
                self.wait_for_gate(release)
            yield prefix + sys.stdin.readline()

    def serve(self):
        lines = self.gated_request_lines() if self.args.request_first_byte_gate else sys.stdin
        for raw_line in lines:
            line = raw_line.strip()
            if not line:
                continue
            try:
                message = json.loads(line)
            except json.JSONDecodeError:
                self.send_error(None, -32700, "Parse error")
                continue

            if not isinstance(message, dict):
                self.send_error(None, -32600, "Invalid Request")
                continue

            has_method = "method" in message
            has_id = "id" in message

            # Response to an Agent -> Client request (e.g., session/request_permission)
            if has_id and not has_method:
                self.handle_client_response(message)
                continue

            method = message.get("method")
            params = message.get("params") or {}
            if not isinstance(params, dict):
                if has_id:
                    self.send_error(message["id"], -32602, "Invalid params")
                continue

            # Notification (no id)
            if not has_id:
                if method == "session/cancel":
                    self.handle_session_cancel(params)
                elif method == "$/cancel_request":
                    target = params.get("requestId")
                    self.record_receipt("$/cancel_request", {"requestId": target})
                    if target in self.pending_authentication:
                        self.pending_authentication.remove(target)
                        self.send_error(target, -32800, "Cancelled")
                continue

            req_id = message["id"]
            if self.args.reject_mcp_setup and method in ("session/new", "session/load", "session/resume") and params.get("mcpServers"):
                self.record_receipt("reject MCP setup")
                self.send_error(req_id, -32602, "MCP servers are unsupported by this fixture")
                continue
            if method == "initialize":
                self.handle_initialize(req_id, params)
            elif method == "authenticate":
                self.handle_authenticate(req_id, params)
            elif self.args.v1_extended and method == "logout":
                if self.args.auth_state:
                    pathlib.Path(self.args.auth_state).unlink(missing_ok=True)
                self.authenticated = False
                self.send_result(req_id, {})
            elif self.args.v1_extended and method in ("session/list", "session/resume", "session/delete", "session/close"):
                self.handle_session_management(method, req_id, params)
            elif method == "session/new":
                self.handle_session_new(req_id, params)
            elif method == "session/load":
                self.handle_session_load(req_id, params)
            elif method == "session/prompt":
                if self.args.task_eof_gate:
                    # The Agent stops speaking ACP but stays alive while an independent
                    # MCP relay is still connected. The test releases cleanup afterwards.
                    self.record_receipt("ending ACP stream")
                    # The supervisor also holds stdout open. A terminal framing error
                    # makes the loss observable while the child is still at the gate.
                    self.send({"jsonrpc": "2.0", "id": None, "result": {}})
                    os.close(sys.stdout.fileno())
                    self.wait_for_gate(self.args.task_eof_gate)
                    return
                self.handle_session_prompt(req_id, params)
            elif method == "session/set_config_option":
                self.handle_set_config_option(req_id, params)
            elif method == "session/set_mode":
                self.handle_set_mode(req_id, params)
            else:
                self.send_error(req_id, -32601, f"Method not found: {method}")



def terminal_login(marker):
    if (
        os.environ.get("FAKE_LOGIN_FLAG") != "terminal"
        or os.environ.get("FAKE_ISOLATION_FLAG") != "agent"
        or not all(os.isatty(fd) for fd in (0, 1, 2))
    ):
        return 2
    # /dev/tty requires a controlling terminal, not just redirected slave fds.
    with open("/dev/tty", "r", encoding="utf-8") as tty:
        print("Fixture login ready", flush=True)
        if tty.readline().strip() != "synthetic-login":
            return 3
    pathlib.Path(marker).write_text("authenticated", encoding="utf-8")
    return 0


def verify_login_supervisor(helper):
    import errno
    import pty
    import select
    import signal
    import tempfile
    import uuid

    for cancel in (False, True):
        with tempfile.TemporaryDirectory(prefix="zivvi-login-probe-") as temp:
            status = pathlib.Path(temp) / "status.json"
            marker = pathlib.Path(temp) / "state"
            pipe = pathlib.Path(temp) / "agent-environment"
            os.mkfifo(pipe, 0o600)
            parent = os.getpid()
            pid, master = pty.fork()
            if pid == 0:
                args = [helper, str(status), str(uuid.uuid4()), str(parent), "--terminal-login",
                        sys.executable, __file__, "--terminal-auth-state", str(marker), "--terminal-login"]
                os.execve(helper, args, {"PATH": "/usr/bin:/bin", "TERM": "xterm-256color",
                                         "FAKE_ISOLATION_FLAG": "supervisor"})
            try:
                payload = json.dumps({"FAKE_LOGIN_FLAG": "terminal", "FAKE_ISOLATION_FLAG": "agent"}).encode()
                deadline = time.monotonic() + 5
                while True:
                    try:
                        descriptor = os.open(pipe, os.O_WRONLY | os.O_NONBLOCK)
                        break
                    except OSError as error:
                        if error.errno != errno.ENXIO or time.monotonic() >= deadline:
                            raise
                        time.sleep(0.01)
                with os.fdopen(descriptor, "wb") as writer:
                    writer.write(len(payload).to_bytes(4, "big") + payload)
                output = b""
                deadline = time.monotonic() + 10
                while b"Fixture login ready" not in output:
                    ready, _, _ = select.select([master], [], [], max(0, deadline - time.monotonic()))
                    if not ready:
                        raise RuntimeError("PTY login prompt timed out")
                    output += os.read(master, 4096)
                supervisor_env = subprocess.check_output(["/bin/ps", "eww", "-p", str(pid)], text=True)
                assert "FAKE_ISOLATION_FLAG=supervisor" in supervisor_env
                assert "FAKE_LOGIN_FLAG=terminal" not in supervisor_env
                if cancel:
                    os.kill(pid, signal.SIGTERM)
                else:
                    os.write(master, b"synthetic-login\n")
                result = None
                deadline = time.monotonic() + 10
                while time.monotonic() < deadline:
                    waited, exit_status = os.waitpid(pid, os.WNOHANG)
                    if waited:
                        result = os.waitstatus_to_exitcode(exit_status)
                        break
                    available, _, _ = select.select([master], [], [], 0.02)
                    if available:
                        try:
                            os.read(master, 4096)
                        except OSError as error:
                            if error.errno != errno.EIO:
                                raise
                assert result == 0, (cancel, result, marker.exists(), status.read_text() if status.exists() else "")
                report = json.loads(status.read_text())
                assert report["state"] == "clean" and report["remaining"] == 0, report
                assert marker.exists() != cancel, report
                if cancel:
                    assert report["reason"] == "supervisorStopRequested", report
                else:
                    assert report["runtimeExitStatus"] == 0 and not report["runtimeExitBySignal"], report
                try:
                    os.kill(report["runtimePID"], 0)
                except OSError as error:
                    assert error.errno == errno.ESRCH
                else:
                    raise RuntimeError("PTY child remained after supervisor completion")
            finally:
                os.close(master)
                try:
                    waited, _ = os.waitpid(pid, os.WNOHANG)
                    if not waited:
                        try:
                            os.killpg(pid, signal.SIGKILL)
                        except ProcessLookupError:
                            pass
                        os.waitpid(pid, 0)
                except ChildProcessError:
                    pass



def main():
    args = parse_args()
    if args.terminal_supervisor_test:
        verify_login_supervisor(args.terminal_supervisor_test)
        return
    if args.terminal_login:
        sys.exit(terminal_login(args.terminal_auth_state))
    if args.worker:
        run_worker()
        return
    FakeACPServer(args).serve()


if __name__ == "__main__":
    main()
