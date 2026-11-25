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

    def do_POST(self):
        n = int(self.headers.get("content-length", "0"))
        body = json.loads(self.rfile.read(n) or b"{}")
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
