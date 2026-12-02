#!/usr/bin/env python3
"""Run every command recipe in AGENTS.md through `zigmol --headless --script --json`.

Fenced blocks without a language tag are recipes (one command per line, `#` comments);
blocks tagged `sh`, `json`, `text` etc. are skipped. Each recipe runs in its own temporary
directory so the files it writes do not land in the repository; `tests/fixtures/...` paths
are made absolute. Exit status 1 when any recipe has a failing command.
"""
import json
import os
import re
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
EXE = os.environ.get("ZIGMOL", os.path.join(ROOT, "zig-out", "bin", "zigmol"))
DOC = sys.argv[1] if len(sys.argv) > 1 else os.path.join(ROOT, "AGENTS.md")


def recipes(text):
    for m in re.finditer(r"^```([^\n]*)\n(.*?)^```", text, re.S | re.M):
        tag, body = m.group(1).strip(), m.group(2)
        if tag:
            continue
        line_no = text.count("\n", 0, m.start()) + 1
        yield line_no, body


def main():
    text = open(DOC, encoding="utf-8").read()
    failures = 0
    n = 0
    for line_no, body in recipes(text):
        n += 1
        script = body.replace("tests/fixtures/", os.path.join(ROOT, "tests", "fixtures") + "/")
        with tempfile.TemporaryDirectory() as tmp:
            env = dict(os.environ, ZIGMOL_NO_SETTINGS="1")
            res = subprocess.run([EXE, "--headless", "--script", "-", "--json"], input=script,
                                 capture_output=True, text=True, cwd=tmp, env=env)
        bad = []
        for out in res.stdout.splitlines():
            try:
                o = json.loads(out)
            except ValueError:
                continue
            if not o.get("ok"):
                bad.append(f"    {o['command']}  ->  {o['message']}")
        status = "ok" if res.returncode == 0 and not bad else "FAIL"
        if status == "FAIL":
            failures += 1
        print(f"{status}  {os.path.basename(DOC)}:{line_no}  ({body.count(chr(10))} lines)")
        for b in bad:
            print(b)
        if res.returncode != 0 and not bad:
            print("    exit status", res.returncode)
            print("    " + res.stderr.strip().replace("\n", "\n    ")[-2000:])
    print(f"{n} recipes, {failures} failing")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
