#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 Harishankar Narayanan
# SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
"""Condense a finished native Gemmini ORFS + power run into bench/chipyard/gemmini/records/<platform>.json.

    python3 bench/chipyard/gemmini/collect_gemmini.py sky130hd [--run gemmini8x8_p30] [--force]

Reads `build/orfs_native/<platform>/<run>/` (produced by `ppa_gemmini.py`, `power_gemmini.py`, and
optionally `blocks_gemmini.py`), verifies DRC = 0 and post-route setup/hold closure (unless `--force`),
writes `bench/chipyard/gemmini/records/<platform>.json`, and regenerates `flow/results.md`.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "flow"))

import ppa  # noqa: E402
import results as flow_results  # noqa: E402

OUT_DIR = ROOT / "bench" / "chipyard" / "gemmini" / "records"


def collect_gemmini(platform: str, run_name: str, force: bool = False) -> Path:
    rel = ppa.work_dir(platform, run_name, native=True)
    run = ROOT / rel
    base = f"{platform}/gml_{run_name}/base"
    rpt_path = run / "logs" / base / "6_report.json"
    rt_path = run / "logs" / base / "5_2_route.json"
    pwr_path = run / "power" / "gemm64.json"
    if not rpt_path.exists() or not rt_path.exists():
        sys.exit(f"[collect-gemmini] {rpt_path.relative_to(ROOT)} missing; run ppa_gemmini.py first")
    if not pwr_path.exists():
        sys.exit(f"[collect-gemmini] {pwr_path.relative_to(ROOT)} missing; run power_gemmini.py first")

    m = json.loads(rpt_path.read_text())
    rt = json.loads(rt_path.read_text())
    pwr = json.loads(pwr_path.read_text())
    mk = (run / "config.mk").read_text()

    period = float(re.search(r"GML_CLK_PERIOD\s*=\s*(\S+)", mk).group(1))
    util = int(re.search(r"CORE_UTILIZATION\s*=\s*(\S+)", mk).group(1))
    unit_ps = 1000.0 if ppa.PLATFORMS[platform]["unit"] == "ns" else 1.0
    setup_ws_ps = m["finish__timing__setup__ws"] * unit_ps
    hold_ws_ps = m["finish__timing__hold__ws"] * unit_ps
    drc = rt["detailedroute__route__drc_errors"]

    problems = []
    if drc != 0:
        problems.append(f"drc_errors={drc}")
    if setup_ws_ps < 0:
        problems.append(f"negative setup slack ({setup_ws_ps:.1f} ps)")
    if hold_ws_ps < 0:
        problems.append(f"negative hold slack ({hold_ws_ps:.1f} ps)")
    if problems and not force:
        sys.exit(f"[collect-gemmini] {platform} {run_name}: " + "; ".join(problems) + " (sweep a slower period or --force)")

    cls = lambda c: m.get(f"finish__design__instance__area__class:{c}", 0.0)  # noqa: E731
    area_split = {g: round(sum(cls(c) for c in cs), 3) for g, cs in flow_results.AREA_GROUPS.items()}
    openroad, yosys = flow_results.tool_versions(run, base)
    sram = flow_results.sram_macro(platform)

    rec = dict(
        flow="native",
        orfs_commit=ppa.ORFS_COMMIT,
        openroad=openroad,
        yosys=yosys,
        host=flow_results.host(),
        design="Gemmini8x8RocketConfig (leanConfig, 8x8 int8 mesh)",
        config=run_name,
        platform=platform,
        config_mk_sha256=hashlib.sha256(mk.encode()).hexdigest(),
        jobs=ppa.PLATFORMS[platform]["jobs"],
        clock_period_ps=period * unit_ps,
        core_utilization_pct=util,
        cell_area_um2=round(m["finish__design__instance__area__stdcell"], 3),
        area_split_um2=area_split,
        core_area_um2=m["finish__design__core__area"],
        placement_density=m["finish__design__instance__utilization"],
        cells=m["finish__design__instance__count__stdcell"],
        flops=m.get("finish__design__instance__count__class:sequential_cell", 0),
        nand2_cell=flow_results.NAND2_UM2[platform][0],
        nand2_um2=flow_results.NAND2_UM2[platform][1],
        setup_ws_ps=setup_ws_ps,
        setup_tns_ps=m["finish__timing__setup__tns"] * unit_ps,
        hold_ws_ps=hold_ws_ps,
        fmax_hz=round(1e12 / (period * unit_ps - setup_ws_ps), 1),
        fmax_reg2reg_hz=m["finish__timing__fmax"],
        drc_errors=drc,
        power={"gemm64": pwr},
        sram=sram,
    )
    blocks_path = run / "power" / "blocks.json"
    if blocks_path.exists():
        rec["blocks"] = json.loads(blocks_path.read_text()).get("blocks")

    OUT_DIR.mkdir(parents=True, exist_ok=True)
    dst = OUT_DIR / f"{platform}.json"
    dst.write_text(json.dumps(rec, indent=2) + "\n")
    print(f"[collect-gemmini] wrote {dst.relative_to(ROOT)}")
    flow_results.write_results()
    return dst


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("platform", choices=sorted(ppa.PLATFORMS))
    ap.add_argument("--run", default="gemmini8x8", help="ORFS work directory name (e.g. gemmini8x8_p30)")
    ap.add_argument("--force", action="store_true", help="allow negative timing slack")
    args = ap.parse_args()
    collect_gemmini(args.platform, args.run, force=args.force)
    return 0


if __name__ == "__main__":
    sys.exit(main())
