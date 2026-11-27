#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 Harishankar Narayanan
# SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
"""Switching activity of a time window as the difference of two SAIF files.

    python3 saif_diff.py [--scope NAME] longer.saif shorter.saif out.saif

Verilator writes SAIF from time 0 to the end of the simulation and ignores $dumpon, so a window
[t0, t1] is measured as two runs of the same simulation that end at t1 and at t0: every net's
T0, T1, TZ, TX, TB and TC and the DURATION are the first file's minus the second's. Both files
must have the same hierarchy (the same simulator and the same program up to t0; run.sh builds the
programs to differ in one data word). Nets of the top instance itself that differ (the harness's
plusarg and file-name registers, such as TestDriver's vcdfile) are dropped.

The difference is exact only if both runs end the same way, and they do not: each exits through
HTIF from its own point, so the window also holds the difference of the two exit sequences. For a
block that is idle in both (Gemmini) the toggle counts subtract exactly, but its registers hold
other values in the two exits (before vs after the GEMM), so T0 / T1 (static probability) are
approximate, and the window is the two durations' difference. Negative differences are set to 0
and counted (T1 then bounded by the window and T0 = DURATION - T1 - TZ - TX); with --strict a
negative toggle count inside the output is an error. --scope NAME writes only the first instance called NAME
(its subtree, e.g. gemmini, the accelerator inside Chipyard's TestHarness) as the top instance.
"""
import argparse
import re
import sys

FIELD = re.compile(r"\((T0|T1|TZ|TX|TB|TC) (\d+)\)")
NET = re.compile(r"^(\s*)\((\S+) ((?:\((?:T0|T1|TZ|TX|TB|TC|IG) \d+\) ?)+)\)\s*$")


def walk(path):
    """Yield (line, instance path, net match or None). An INSTANCE opens at some indentation and
    closes with a line ")" at the same indentation; its NET block is one level deeper."""
    stack = []                                       # (name, indentation)
    with open(path) as f:
        for line in f:
            t = line.strip()
            ind = len(line) - len(line.lstrip(" "))
            if t.startswith("(INSTANCE "):
                stack.append((t[10:].strip(), ind))
            m = NET.match(line)
            yield line, "/".join(n for n, _ in stack), m, stack
            if t == ")" and stack and ind == stack[-1][1]:
                stack.pop()


def fields(m):
    return dict((k, int(v)) for k, v in FIELD.findall(m.group(3)))


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--scope", help="keep only the first instance with this name (as the top)")
    ap.add_argument("--strict", action="store_true", help="a negative toggle count inside the output is an error")
    ap.add_argument("longer")
    ap.add_argument("shorter")
    ap.add_argument("out")
    args = ap.parse_args()

    sub, dur_b = {}, 0
    for line, path, m, _ in walk(args.shorter):
        if m:
            sub[(path, m.group(2))] = fields(m)
        elif line.strip().startswith("(DURATION "):
            dur_b = int(line.strip()[10:-1])

    head, body, dur, missing, nets, dropped, neg_t, neg_tc = [], [], None, 0, 0, 0, 0, 0
    scope = None                                     # (depth in stack, indentation) once found
    done = False
    for line, path, m, stack in walk(args.longer):
        t = line.strip()
        if t.startswith("(DURATION "):
            dur = int(t[10:-1]) - dur_b
            line = f"(DURATION {dur})\n"
        if not stack and not t.startswith(")"):
            head.append(line)                        # header lines before the first INSTANCE
            continue
        if args.scope and scope is None and t.startswith("(INSTANCE ") and stack[-1][0] == args.scope:
            scope = (len(stack), stack[-1][1])
        inside = args.scope is None or (scope is not None and not done and len(stack) >= scope[0])
        if m:
            a, b = fields(m), sub.get((path, m.group(2)))
            if b is None:
                missing += 1
                b = {}
            d = {k: a[k] - b.get(k, 0) for k in a}
            if min(d.values()) < 0:
                if len(stack) == 1:                  # the harness's own registers (plusargs, file names)
                    dropped += 1
                    continue
                if inside and args.strict and d.get("TC", 0) < 0:
                    sys.exit(f"saif_diff: {path}/{m.group(2)} toggles less in the longer run ({b} -> {a})")
                neg_tc += inside and d.get("TC", 0) < 0
                neg_t += inside and min(d.get(k, 0) for k in ("T0", "T1")) < 0
                d = {k: max(v, 0) for k, v in d.items()}
            if dur is not None and "T1" in d:
                d["T1"] = min(d["T1"], dur)
                d["T0"] = dur - d["T1"] - d.get("TZ", 0) - d.get("TX", 0)
            line = f"{m.group(1)}({m.group(2)} " + " ".join(f"({k} {v})" for k, v in d.items()) + ")\n"
            nets += inside
        if inside:
            if args.scope:                           # re-indent the subtree as the top instance
                line = line[scope[1] - 1:] if line.startswith(" " * (scope[1] - 1)) else line
            body.append(line)
            if args.scope and t == ")" and len(stack) == scope[0] and line.startswith(" )"):
                done = True
    if missing:
        sys.exit(f"saif_diff: {missing} nets of {args.longer} are not in {args.shorter}")
    if args.scope:
        if scope is None:
            sys.exit(f"saif_diff: no instance {args.scope}")
        body.append(")\n")
    with open(args.out, "w") as f:
        f.writelines(head + body)
    print(f"[saif_diff] {args.out}: window {dur} ps, {nets} nets"
          + (f", {dropped} nets of the top instance dropped" if dropped else "")
          + (f"; set to 0: T0/T1 of {neg_t} nets, toggles of {neg_tc}" if neg_t or neg_tc else ""))


if __name__ == "__main__":
    main()
