#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 Harishankar Narayanan
# SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
"""Check that hand-written docs quote the current physical-design results.

    python3 tools/check_doc_numbers.py

`flow/results.md` is generated from `flow/records/` (CI checks that), so it is the source of truth.
This script fails when a hand-maintained file quotes a value that is no longer in it:

  1. Every flip-flop count ("N flip-flops", "N FFs", a "Flip-flops" table row) in the public docs
     and the diagram generator is one of the recorded flop counts.
  2. The accumulator-form and clock-gating paragraphs of the spec (§10.2, §10.8) and
     `docs/benchmarks.md` §5 quote the comparison rows of `flow/results.md` for both platforms.
  3. Every "N MHz post-route" clock is a recorded post-route Fmax (to the quoted precision).
  4. Every regression size ("N cases", "N configurations") is the one `verif/test_rtl.py` defines;
     a line that names `v0.3.0` quotes that release and is skipped.

Historical values (CHANGELOG, a note that names the release it was measured at) are not checked.
"""
from __future__ import annotations

import math
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
RESULTS = ROOT / "flow" / "results.md"
COUNT_FILES = ["README.md", "AGENTS.md", "docs/benchmarks.md", "docs/verification.md", "verif/README.md"]
CLOCK_FILES = ["README.md", "docs/specification.md", "docs/benchmarks.md", "docs/integration.md",
               "docs/verification.md"]
FLOP_FILES = ["README.md", "docs/specification.md", "docs/benchmarks.md", "docs/integration.md",
              "docs/verification.md", "rtl/README.md", "tools/gen_diagrams.py",
              "docs/figures/gemmlet_architecture.svg"]
PLATFORMS = ("sky130hd", "asap7")


def tables(text: str) -> dict[tuple[str, str], list[dict[str, str]]]:
    """{(platform, '### heading'): rows} for every markdown table in flow/results.md."""
    out: dict[tuple[str, str], list[dict[str, str]]] = {}
    platform = heading = ""
    header: list[str] | None = None
    for line in text.splitlines():
        if line.startswith("## "):
            platform, heading, header = line[3:].strip(), "", None
        elif line.startswith("### "):
            heading, header = line[4:].strip(), None
        elif line.startswith("|"):
            cells = [c.strip() for c in line.strip().strip("|").split("|")]
            if header is None:
                header = cells
            elif not set("".join(cells)) <= set("-: "):
                out.setdefault((platform, heading), []).append(dict(zip(header, cells)))
        else:
            header = None
    return out


def pct(cell: str) -> float:
    return abs(float(cell.rstrip("%").replace("+", "")))


def paragraph(text: str, anchor: str) -> str:
    """The paragraph or list item that contains `anchor` (up to the next blank line or item)."""
    i = text.find(anchor)
    if i < 0:
        return ""
    start = max(text.rfind("\n\n", 0, i), text.rfind("\n- ", 0, i), text.rfind("\n2. ", 0, i))
    ends = [j for j in (text.find("\n\n", i), text.find("\n- ", i)) if j >= 0]
    return text[start:min(ends) if ends else len(text)]


def main() -> int:
    res = tables(RESULTS.read_text())
    errors: list[str] = []

    # 1. flip-flop counts
    num = r"(\d{1,3}(?:,\d{3})+)"
    flops = {row["Flops"] for rows in res.values() for row in rows if re.fullmatch(num, row.get("Flops", ""))}
    # the retired carry-save form's own count (flow/records/retired/) is quoted where the docs describe it
    import json
    flops |= {f"{json.loads(f.read_text())['flops']:,}" for f in (ROOT / "flow" / "records" / "retired").glob("*/t8_csa.json")}
    for rel in FLOP_FILES:
        text = (ROOT / rel).read_text()
        found = re.findall(num + r"\**\s+(?:flip-flops|FFs)\b", text)
        for row in re.findall(r"^\|\s*Flip-flops[^|]*\|(.*)$", text, flags=re.M):
            found += re.findall(num, row)
        for n in found:
            if n not in flops:
                errors.append(f"{rel}: {n} flip-flops is not a recorded flop count "
                              f"({', '.join(sorted(flops))}, flow/results.md)")

    # 2. comparison paragraphs
    spec = (ROOT / "docs" / "specification.md").read_text()
    bench = (ROOT / "docs" / "benchmarks.md").read_text()
    want: dict[str, list[str]] = {"acc": [], "cg": []}
    for p in PLATFORMS:
        acc = res.get((p, "Accumulator form: plain adder (cpa) against carry-save (csa)"), [])
        cg = res.get((p, "Clock gating: gated against ungated (CLK_GATE = 0)"), [])
        acc8 = next((r for r in acc if r.get("T") == "8"), None)
        cg8 = next((r for r in cg if r.get("Config") == "t8_cpa"), None)
        if not acc8 or not cg8:
            errors.append(f"flow/results.md: no T = 8 comparison rows for {p}")
            continue
        want["acc"] += [f"{pct(acc8[k]):.1f}%" for k in ("Cell area", "Flops", "Energy per MAC (geometric mean)")]
        powers = [pct(v) for k, v in cg8.items() if k.startswith("Power, ")]
        lo, hi = min(powers), max(powers)
        want["cg"].append({f"{a}–{b}%" for a in (math.floor(lo), round(lo)) for b in (math.floor(hi), round(hi))})
        want["cg"] += [f"{pct(cg8[k]):.1f}%" for k in ("Cell area", "Energy per MAC (geometric mean)")]
    # §10.2 quotes both forms' ASAP7 Fmax from the retired pair (flow/records/retired/, one RTL commit)
    retired = {f.stem: json.loads(f.read_text()) for f in (ROOT / "flow" / "records" / "retired" / "asap7").glob("*.json")}
    want["acc_spec"] = [f"{retired[c]['fmax_hz'] / 1e6:,.1f} MHz" if c in retired else "?" for c in ("t8_cpa", "t8_csa")]

    checks = [
        ("docs/specification.md §10.2", paragraph(spec, "**Accumulator form (settled"), want["acc"] + want["acc_spec"]),
        ("docs/specification.md §10.8", paragraph(spec, "**Clock gating (settled"), want["cg"]),
        ("docs/benchmarks.md §5 accumulator form", paragraph(bench, "**Accumulator form:**"), want["acc"]),
        ("docs/benchmarks.md §5 clock gating", paragraph(bench, "**Clock gating**"), want["cg"]),
    ]
    for where, para, needles in checks:
        if not para:
            errors.append(f"{where}: paragraph not found (update tools/check_doc_numbers.py)")
            continue
        for n in needles:
            options = n if isinstance(n, set) else {n}
            if not any(o in para for o in options):
                errors.append(f"{where}: does not quote {' or '.join(sorted(options))} (flow/results.md)")

    # 3. post-route clocks
    fmaxes = [row["Fmax (post-route)"] for rows in res.values() for row in rows if "Fmax (post-route)" in row]
    values = {float(f.split()[0].replace(",", "")) for f in fmaxes if f.endswith("MHz")}
    for rel in CLOCK_FILES:
        for q in re.findall(r"(\d[\d,]*(?:\.\d)?) MHz post-route", (ROOT / rel).read_text()):
            v, digits = float(q.replace(",", "")), (len(q.split(".")[1]) if "." in q else 0)
            if not any(round(f, digits) == v for f in values):
                errors.append(f"{rel}: {q} MHz post-route is not a recorded post-route Fmax (flow/results.md)")

    # 4. regression size
    sys.path[:0] = [str(ROOT / "verif"), str(ROOT / "model")]
    import test_rtl  # noqa: E402
    n_cfg = len(test_rtl.CONFIGS)
    n_case = sum(len(c[2]) for c in test_rtl.CONFIGS.values())
    for rel in COUNT_FILES:
        for line in (ROOT / rel).read_text().splitlines():
            if "v0.3.0" in line:
                continue
            for q in re.findall(r"(\d[\d,]*)\**\s+(?:regression |cocotb )?cases\b", line):
                if int(q.replace(",", "")) != n_case:
                    errors.append(f"{rel}: {q} cases, verif/test_rtl.py defines {n_case:,}")

        # the configuration count where it is paired with the case count
        text = "\n".join(l for l in (ROOT / rel).read_text().splitlines() if "v0.3.0" not in l)
        for pat in (r"cases\** in \**(\d+)\**\s+config", r"(\d+) configurations and runs\s+\**[\d,]+ cases",
                    r"\((\d+) configurations, [\d,]+ cases", r"\*\*(\d+) configurations\*\* \(\+"):
            for q in re.findall(pat, text):
                if int(q) != n_cfg:
                    errors.append(f"{rel}: {q} configurations, verif/test_rtl.py defines {n_cfg}")

    for e in errors:
        print(f"doc-check: {e}", file=sys.stderr)
    if not errors:
        print("doc-check: flop counts, comparison figures, post-route clocks and regression size are current")
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main())
