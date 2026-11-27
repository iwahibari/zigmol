#!/usr/bin/env python3
"""Fake OpenAI-compatible chat/completions server for end-to-end tests of the chat tab.

Turn 1: replies with a tool call that shows the ligand neighbourhood as sticks.
Turn 2 (after the tool result): replies with a short text. Streams SSE like a real server.
Usage: fake_llm.py <port>
"""
import json, sys
from http.server import BaseHTTPRequestHandler, HTTPServer

PORT = int(sys.argv[1]) if len(sys.argv) > 1 else 8765

def sse(chunks):
    out = []
    for ch in chunks:
        out.append("data: " + json.dumps(ch) + "\n\n")
    out.append("data: [DONE]\n\n")
    return "".join(out).encode()

class H(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def do_GET(self):
        # GitHub Copilot: token exchange and the user profile
        if self.path.startswith("/copilot_internal/v2/token"):
            if self.headers.get("authorization") != "token gho_fake_token":
                return self.reply(401, {"message": "Bad credentials"})
            base = "http://127.0.0.1:%d" % PORT
            return self.reply(200, {"token": "tid=fake;exp=9999999999", "expires_at": 9999999999, "endpoints": {"api": base}})
        if self.path.startswith("/user"):
            return self.reply(200, {"login": "octocat"})
        # model list (Anthropic and OpenAI-compatible share the shape)
        if self.path.startswith("/v1/models"):
            return self.reply(200, {"object": "list", "data": [
                {"id": "fake-large", "object": "model", "display_name": "Fake Large"},
                {"id": "fake-small", "object": "model"}]})
        self.reply(404, {"error": "not found"})

    def reply(self, status, obj):
        data = json.dumps(obj).encode()
        self.send_response(status)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    polls = {"n": 0}

    def do_POST(self):
        n = int(self.headers.get("content-length", "0"))
        body = json.loads(self.rfile.read(n) or b"{}")
        # GitHub OAuth device flow
        if self.path.startswith("/login/device/code"):
            assert body.get("client_id"), "client_id missing"
            return self.reply(200, {"device_code": "dev-1", "user_code": "FAKE-CODE", "verification_uri": "http://127.0.0.1:%d/login/device" % PORT, "interval": 1, "expires_in": 60})
        if self.path.startswith("/login/oauth/access_token"):
            H.polls["n"] += 1
            if H.polls["n"] < 2:
                return self.reply(200, {"error": "authorization_pending"})
            return self.reply(200, {"access_token": "gho_fake_token", "token_type": "bearer"})
        if self.path.startswith("/chat/completions") and self.headers.get("copilot-integration-id") != "vscode-chat":
            return self.reply(400, {"error": {"message": "missing Copilot headers"}})
        msgs = body.get("messages", [])
        has_tool_result = any(m.get("role") == "tool" for m in msgs)
        if not has_tool_result:
            chunks = [
                {"choices": [{"delta": {"role": "assistant", "content": "Showing the ligand surroundings as sticks."}, "finish_reason": None}]},
                {"choices": [{"delta": {"tool_calls": [{"index": 0, "id": "call_1", "type": "function",
                    "function": {"name": "run_commands", "arguments": json.dumps({"commands": ["show ligand :< 5 sticks", "view ligand"]})}}]}, "finish_reason": None}]},
                {"choices": [{"delta": {}, "finish_reason": "tool_calls"}]},
            ]
        else:
            tool_msgs = [m for m in msgs if m.get("role") == "tool"]
            ok = all("\"all_ok\":true" in m.get("content", "") for m in tool_msgs)
            chunks = [
                {"choices": [{"delta": {"role": "assistant", "content": "Done: ligand neighbourhood shown as sticks." if ok else "The command failed."}, "finish_reason": None}]},
                {"choices": [{"delta": {}, "finish_reason": "stop"}]},
            ]
        data = sse(chunks)
        self.send_response(200)
        self.send_header("content-type", "text/event-stream")
        self.send_header("content-length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

HTTPServer(("127.0.0.1", PORT), H).serve_forever()
