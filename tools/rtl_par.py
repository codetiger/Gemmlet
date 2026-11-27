# SPDX-FileCopyrightText: 2026 Harishankar Narayanan
# SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
"""The RTL regression with one pytest process per test, several at a time.

Each configuration builds into its own build/rtl/<config>/ directory, so the tests share no state
and the result is the same as `make rtl-test`; only the wall time changes (the longest test, not
the sum). The longest tests start first (durations of the last run, build/rtl-par/durations.json).
Logs go to build/rtl-par/<test>.log.

    python3 tools/rtl_par.py                 # every test, jobs = CPUs / 2
    python3 tools/rtl_par.py -j 8 -k epi     # tests whose id contains "epi"
"""
import argparse
import json
import os
import re
import subprocess
import sys
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
LOGS = ROOT / "build" / "rtl-par"


def collect(keyword: str | None) -> list[str]:
    cmd = [sys.executable, "-m", "pytest", "verif", "--collect-only", "-q", "-p", "no:cacheprovider"]
    if keyword:
        cmd += ["-k", keyword]
    out = subprocess.run(cmd, cwd=ROOT, capture_output=True, text=True).stdout
    return [line.strip() for line in out.splitlines() if "::" in line]


def run(node: str) -> tuple[str, bool, float]:
    name = re.sub(r"[^\w.-]+", "_", node.split("::", 1)[1])
    t0 = time.monotonic()
    with open(LOGS / f"{name}.log", "w") as log:
        rc = subprocess.run([sys.executable, "-m", "pytest", "-q", "-p", "no:cacheprovider", node],
                            cwd=ROOT, stdout=log, stderr=subprocess.STDOUT).returncode
    return node, rc == 0, time.monotonic() - t0


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("-j", "--jobs", type=int, default=max(1, (os.cpu_count() or 2) // 2))
    ap.add_argument("-k", "--keyword", help="pytest -k expression")
    args = ap.parse_args()
    nodes = collect(args.keyword)
    if not nodes:
        print("[rtl-par] no tests selected")
        return 1
    LOGS.mkdir(parents=True, exist_ok=True)
    cache = LOGS / "durations.json"
    try:
        last = json.loads(cache.read_text())
    except (OSError, ValueError):
        last = {}
    nodes.sort(key=lambda n: -last.get(n, 60.0))       # unknown tests count as a minute
    t0 = time.monotonic()
    failed = []
    with ThreadPoolExecutor(args.jobs) as pool:
        for node, ok, dt in pool.map(run, nodes):
            print(f"[rtl-par] {'pass' if ok else 'FAIL'} {dt:6.1f} s  {node}", flush=True)
            last[node] = round(dt, 1)
            if not ok:
                failed.append(node)
    cache.write_text(json.dumps(last, indent=1, sort_keys=True) + "\n")
    print(f"[rtl-par] {len(nodes) - len(failed)}/{len(nodes)} passed in {time.monotonic() - t0:.0f} s "
          f"({args.jobs} jobs; logs in {LOGS.relative_to(ROOT)})")
    for node in failed:
        print(f"[rtl-par] failed: {node}")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
