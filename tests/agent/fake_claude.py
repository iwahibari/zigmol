#!/usr/bin/env python3
"""Stand-in for the Claude Code CLI (tests/CI): answers `auth status`/`auth logout`
and, for `-p`, calls zigmol's MCP server from the --mcp-config it was given
(exactly like the real CLI would) and prints stream-json events."""
import json, os, subprocess, sys

args = sys.argv[1:]
if args[:2] == ["auth", "status"]:
    print(json.dumps({"loggedIn": True, "authMethod": "claude.ai", "email": "fake@example.com"}))
    sys.exit(0)
if args[:2] == ["auth", "login"]:
    # like the real CLI: print the OAuth URL, wait for the pasted code (or the callback), then exit
    print("Opening browser to https://example.invalid/oauth/authorize?client_id=fake&state=1")
    print("Paste code here if prompted > ", end="", flush=True)
    code = sys.stdin.readline().strip()
    print("\nLogged in as fake@example.com" if code else "\nno code")
    sys.exit(0 if code else 1)
if args[:2] == ["auth", "logout"]:
    print("Logged out")
    sys.exit(0)

def opt(name, default=None):
    return args[args.index(name) + 1] if name in args else default

prompt = args[args.index("--") + 1] if "--" in args else args[-1]
mcp = json.loads(opt("--mcp-config", "{}")).get("mcpServers", {}).get("zigmol")
session = opt("--resume", "fake-session-1")

def emit(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()

emit({"type": "system", "subtype": "init", "session_id": session})
emit({"type": "stream_event", "event": {"type": "message_start"}})
for piece in ["Showing ", "the first residues as sticks."]:
    emit({"type": "stream_event", "event": {"type": "content_block_delta", "delta": {"type": "text_delta", "text": piece}}})
tool_input = {"commands": ["show :1-5 sticks", "color :1-5 orange"]}
emit({"type": "assistant", "message": {"content": [
    {"type": "text", "text": "Showing the first residues as sticks."},
    {"type": "tool_use", "name": "mcp__zigmol__run_commands", "input": tool_input}]}})
result_text = "no MCP server configured"
is_error = True
if mcp:
    env = dict(os.environ)
    env.update(mcp.get("env", {}))
    proc = subprocess.Popen([mcp["command"]] + mcp.get("args", []), stdin=subprocess.PIPE, stdout=subprocess.PIPE, env=env, text=True)
    reqs = [{"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {}},
            {"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "run_commands", "arguments": tool_input}}]
    out, _ = proc.communicate("".join(json.dumps(r) + "\n" for r in reqs), timeout=30)
    for line in out.splitlines():
        try:
            msg = json.loads(line)
        except ValueError:
            continue
        if msg.get("id") == 2:
            res = msg.get("result", {})
            content = res.get("content", [])
            result_text = "".join(c.get("text", "") for c in content if isinstance(c, dict))
            is_error = bool(res.get("isError")) or "error" in msg
emit({"type": "user", "message": {"content": [{"type": "tool_result", "content": [{"type": "text", "text": result_text}], "is_error": is_error}]}})
emit({"type": "stream_event", "event": {"type": "message_start"}})
emit({"type": "stream_event", "event": {"type": "content_block_delta", "delta": {"type": "text_delta", "text": "Done: residues 1-5 are sticks."}}})
emit({"type": "assistant", "message": {"content": [{"type": "text", "text": "Done: residues 1-5 are sticks."}]}})
emit({"type": "result", "subtype": "success", "is_error": False, "result": "Done: residues 1-5 are sticks.", "session_id": session})
