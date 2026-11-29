#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 Harishankar Narayanan
# SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
"""RTL lint matrix: Verilator -Wall and Yosys elaboration, warning-free, in parallel.

    python3 tools/rtl_lint.py            # every entry (make rtl-lint)
    python3 tools/rtl_lint.py -k axi     # entries whose label contains "axi"

One table holds every configuration; to lint another parameter set, add one line to VERILATOR or
YOSYS. Yosys runs the generic front end with -DSYNTHESIS, `hierarchy -check`, `proc` and
`check -assert`, the reading the pinned ORFS flow relies on.
"""
import argparse
import os
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
VERILATOR_BIN = os.environ.get("VERILATOR", "verilator")
YOSYS_BIN = os.environ.get("YOSYS", "yosys")
ADAPTER_TOPS = ["gml_top_axil", "gml_top_apb", "gml_top_obi", "gml_top_axi", "gml_top_xif", "gml_top_rocc"]

# (top, parameters, defines)
VERILATOR = (
    [("gml_top", p, ()) for p in (
        {}, {"CLK_GATE": 0}, {"ROOT_CG": 1}, {"BANKS": 1}, {"K_DEPTH": 2}, {"MAC_PIPE": 3}, {"LOAD_C": 1}, {"ARITY": 0, "LOAD_C": 1, "EPI_LANES": 4},
        {"MEM_ADDR_W": 64}, {"WR_ACK": 1}, {"PANEL_BYTES": 1024}, {"MAC_PIPE": 1}, {"PERF": 0},
        {"T": 4}, {"T": 16}, {"T": 32}, {"SHARED_PORT": 1}, {"FIFO_DEPTH": 2, "MACQ_DEPTH": 2},
        {"EPI_LANES": 4}, {"EPI_LANES": 2, "LOAD_C": 1})]
    + [(t, {}, ()) for t in ADAPTER_TOPS]
    + [(t, {}, ("GML_NO_PORT_DEFAULTS",)) for t in ["gml_top"] + ADAPTER_TOPS]
    + [("gml_top_rocc", {"XLEN": 32, "CHECK_PRIV": 1}, ()),
       ("gml_top_axi", {"AXI_DATA_W": 32, "WR_BURST_BEATS": 4, "MEM_ADDR_W": 48, "USER_W": 8, "LOAD_C": 1}, ()),
       ("gml_top_xif", {"X_ISSUE_REGISTER_SPLIT": 0}, ()),
       ("gml_top_obi", {"OBI_DATA_W": 64, "WR_RVALID": 0}, ()),
       ("gml_top_axi", {"BURST_BEATS": 4}, ()),
       ("gml_top_axi", {"BURST_BEATS": 4, "ID_W": 3, "WR_IDS": 4}, ()),
       ("gml_top_axi", {"BURST_BEATS": 4, "ID_W": 4, "LINES": 8, "WR_IDS": 3}, ())]
)
# (top, parameters)
YOSYS = (
    [("gml_top", {"PANEL_BYTES": 1024, "LOAD_C": 1})]
    + [(t, {}) for t in ADAPTER_TOPS]
    + [("gml_top_axi", {"AXI_DATA_W": 32, "WR_BURST_BEATS": 4, "MEM_ADDR_W": 48}),
       ("gml_top_axi", {"BURST_BEATS": 4}),
       ("gml_top_axi", {"BURST_BEATS": 4, "ID_W": 3, "WR_IDS": 4})]
)


def label(tool, top, params, defines=()):
    parts = [f"{k}={v}" for k, v in params.items()] + [f"+{d}" for d in defines]
    return f"{tool} {top}" + (" " + " ".join(parts) if parts else "")


def verilator(top, params, defines):
    cmd = [VERILATOR_BIN, "--lint-only", "-Wall", *(f"+define+{d}" for d in defines), "-f", "rtl/files.f",
           "--top-module", top, *(f"-G{k}={v}" for k, v in params.items())]
    return subprocess.run(cmd, cwd=ROOT, capture_output=True, text=True)


def yosys(top, params):
    files = " ".join((ROOT / "rtl" / "files.f").read_text().split())
    sets = " ".join(f"-set {k} {v}" for k, v in params.items())
    chparam = f"chparam {sets} {top}; " if sets else ""
    script = (f"read_verilog -sv -DSYNTHESIS {files}; {chparam}hierarchy -check -top {top}; proc; "
              "check -assert")
    return subprocess.run([YOSYS_BIN, "-q", "-p", script], cwd=ROOT, capture_output=True, text=True)


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("-k", help="only entries whose label contains this text")
    ap.add_argument("-j", type=int, default=os.cpu_count() or 4, help="parallel jobs (default: CPUs)")
    args = ap.parse_args()
    jobs = [(label("verilator", *e), verilator, e) for e in VERILATOR]
    jobs += [(label("yosys", *e), yosys, e) for e in YOSYS]
    if args.k:
        jobs = [j for j in jobs if args.k in j[0]]
    with ThreadPoolExecutor(max_workers=args.j) as pool:
        results = list(pool.map(lambda j: (j[0], j[1](*j[2])), jobs))
    failed = 0
    for name, r in results:
        out = (r.stdout + r.stderr).strip()
        noisy = [l for l in out.splitlines() if "%Warning" in l or "%Error" in l or "ERROR" in l or "Warning" in l]
        ok = r.returncode == 0 and not noisy
        print(f"[rtl-lint] {'ok  ' if ok else 'FAIL'} {name}")
        if not ok:
            failed += 1
            print("\n".join((noisy or out.splitlines())[:20]))
    print(f"[rtl-lint] {len(results) - failed}/{len(results)} clean")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
