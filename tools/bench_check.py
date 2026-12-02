#!/usr/bin/env python3
"""Run `zig build bench -Doptimize=ReleaseFast` and compare with docs/bench_baseline.json
(docs/ROADMAP.md P6). Exit status 1 when a number regressed past its threshold.

    python3 tools/bench_check.py            # compare with the baseline
    python3 tools/bench_check.py --update   # (re)write the baseline from this run
    python3 tools/bench_check.py --runs 5   # best of 5 (default 3; the machine's noise is ~10 %)

Each bench line is JSON on stderr; a run is keyed by file + frames + representation.
"""
import json, os, subprocess, sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
BASELINE = os.path.join(ROOT, "docs", "bench_baseline.json")
# metric: (allowed relative increase, lower is better)
THRESHOLDS = {
    "startup_ms": 0.40,
    "open_to_frame_ms": 0.30,
    "parse_ms": 0.30,
    "bonds_ms": 0.30,
    "avg_frame_ms": 0.30,
    "rss_kb": 0.20,
}


def run_once():
    p = subprocess.run(["zig", "build", "bench", "-Doptimize=ReleaseFast"], cwd=ROOT, capture_output=True, text=True)
    out = {}
    for line in (p.stdout + p.stderr).splitlines():
        line = line.strip()
        i = line.find('{"app":"zigmol"')
        if i < 0:
            continue
        try:
            d = json.loads(line[i:])
        except json.JSONDecodeError:
            continue
        key = d["file"]
        if d.get("playback_frames", 0):
            key += f" playback{d['playback_frames']}"
        if d.get("repr", "default") != "default":
            key += f" {d['repr']}"
        out[key] = d
    if p.returncode != 0 and not out:
        sys.stderr.write(p.stderr[-2000:])
        sys.exit("bench failed")
    return out


def best_of(runs):
    merged = {}
    for r in runs:
        for k, d in r.items():
            if k not in merged:
                merged[k] = dict(d)
            else:
                for m in THRESHOLDS:
                    if m in d and d[m] is not None and merged[k].get(m) is not None:
                        merged[k][m] = min(merged[k][m], d[m])
    return merged


def main():
    update = "--update" in sys.argv
    runs = 3
    if "--runs" in sys.argv:
        runs = int(sys.argv[sys.argv.index("--runs") + 1])
    results = best_of([run_once() for _ in range(runs)])
    if update or not os.path.exists(BASELINE):
        with open(BASELINE, "w") as f:
            json.dump(results, f, indent=1, sort_keys=True)
        print(f"baseline written: {BASELINE} ({len(results)} runs)")
        return 0
    with open(BASELINE) as f:
        base = json.load(f)
    failed = []
    print(f"{'run':24} {'metric':18} {'baseline':>10} {'now':>10} {'change':>8}")
    for key in sorted(results):
        if key not in base:
            print(f"{key:24} (no baseline)")
            continue
        for m, tol in THRESHOLDS.items():
            b, n = base[key].get(m), results[key].get(m)
            if b is None or n is None or b == 0:
                continue
            rel = (n - b) / b
            # small absolute differences are machine noise (CPU boost, GPU warm-up): a 4HHB
            # upload swings between 17 and 65 ms on the same binary
            floor = 40.0 if m.endswith("_ms") else 20 * 1024
            flag = " <-- REGRESSION" if rel > tol and (n - b) > floor else ""
            if abs(rel) > 0.05 or flag:
                print(f"{key:24} {m:18} {b:10.1f} {n:10.1f} {rel * 100:+7.1f}%{flag}")
            if flag:
                failed.append((key, m))
    if failed:
        print(f"\n{len(failed)} regression(s) past the threshold")
        return 1
    print("\nno regression")
    return 0


if __name__ == "__main__":
    sys.exit(main())
