#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 Harishankar Narayanan
# SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
"""Resumable single-commit native ORFS PPA & activity-power batch runner.

    python3 flow/batch.py status
    python3 flow/batch.py run                          # full reference batch across sky130hd + asap7
    python3 flow/batch.py run --platform asap7         # one platform (e.g. split across two Macs)
    python3 flow/batch.py run --configs t8_cpa t8_axi  # selected configs only

Runs each `(platform, config)` in `BATCH` at one frozen `rtl/` commit:
  1. `flow/ppa.py run <platform> <config>` (skipped if `6_report.json` exists with current `config.mk`
     and synthesis newer than `rtl/`).
  2. `flow/power.py <platform> <config> <workloads...>` for every applicable workload in
     `flow/activity.WORKLOADS` (uniform random `ppa` suite, `resnet8_conv32_relu`, `gemm64_w4`, and on
     epilogue builds `gemm64_epi`, `dscnn_conv_real`, `resnet8_conv32_real`).
  3. `flow/results.py collect <platform> <config>` -> writes `flow/records/<platform>/<config>.json`
     and updates `flow/results.md`.
"""
from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "flow"))

import activity  # noqa: E402
import ppa  # noqa: E402
import results as flow_results  # noqa: E402

BATCH: dict[str, tuple[str, ...]] = {
    "sky130hd": (
        "t8_cpa", "t8_shared", "t8_cpa_nocg", "t8_mac1", "t8_mac3",
        "t8_mcu", "t8_mcu_mac1", "t4_mcu", "t8_d2", "t8_panel1k", "t8_epi2", "t8_epi4", "t8_axi",
        "t8_noarity",
    ),
    "asap7": (
        "t8_cpa", "t8_shared", "t8_cpa_nocg", "t8_mac3",
        "t8_mcu", "t8_mcu_mac1", "t4_mcu", "t8_d2", "t8_panel1k", "t8_epi2", "t8_epi4", "t8_axi", "t16_cpa", "t16_mac3", "t8_noarity",
    ),
}


def rtl_latest_mtime() -> float:
    files = [ROOT / f for f in (ROOT / "rtl" / "files.f").read_text().split()]
    return max(f.stat().st_mtime for f in files)


def expected_workloads(config: str) -> list[str]:
    return [wl for wl in activity.WORKLOADS if activity.applies(config, wl)]


def layout_status(platform: str, config: str) -> tuple[bool, str]:
    rel = ppa.work_dir(platform, config, native=True)
    run_dir = ROOT / rel
    base = f"{platform}/gml_{config}/base"
    mk_path = run_dir / "config.mk"
    rpt_path = run_dir / "logs" / base / "6_report.json"
    rt_path = run_dir / "logs" / base / "5_2_route.json"
    synth_log = run_dir / "logs" / base / "1_2_yosys.log"
    final_dir = run_dir / "results" / base
    final_files = [final_dir / f"6_final.{ext}" for ext in ("odb", "def", "v", "sdc", "spef")]
    # a filtered pull (private/pull_runs.sh) keeps logs, reports, config.mk and power results but
    # not results/: that is all `results.py collect` needs, so judge such a run by its reports
    if not (mk_path.exists() and rpt_path.exists() and rt_path.exists() and synth_log.exists()):
        return False, "missing"
    pulled = "" if all(f.exists() for f in final_files) else " (pulled)"
    exp_mk = ppa.config_mk(
        platform,
        config,
        ppa.reference_period(platform, config),
        util=ppa.reference_util(platform, config),
        native=True,
    )
    if re.sub(r"\S+(?=/(?:rtl|flow)/)", str(ROOT), mk_path.read_text()) != exp_mk:
        return False, "stale config.mk"
    if rtl_latest_mtime() > synth_log.stat().st_mtime:
        return False, "older than rtl/"
    try:
        m = json.loads(rpt_path.read_text())
        rt = json.loads(rt_path.read_text())
        setup = m["finish__timing__setup__ws"]
        hold = m["finish__timing__hold__ws"]
        drc = rt["detailedroute__route__drc_errors"]
    except (OSError, ValueError, KeyError, TypeError):
        return False, "incomplete report"
    unit_ps = 1000.0 if ppa.PLATFORMS[platform]["unit"] == "ns" else 1.0
    setup_ps = setup * unit_ps
    hold_ps = hold * unit_ps
    msg = f"S={setup_ps:+.1f}ps H={hold_ps:+.1f}ps DRC={drc}{pulled}"
    # informational: a post-CTS repair that did not converge over-sizes cells (energy), see cts_repair
    cr = flow_results.cts_repair(run_dir / "logs" / base / "4_1_cts.log")
    if cr:
        msg += " CTS repair " + ("converged" if cr["violators"] == 0
                                 else f"stuck: {cr['violators']} below margin, worst {cr['worst']}")
    return setup_ps >= 0 and hold_ps >= 0 and drc == 0, msg


def missing_power_workloads(platform: str, config: str) -> list[str]:
    rel = ppa.work_dir(platform, config, native=True)
    run_dir = ROOT / rel
    base = f"{platform}/gml_{config}/base"
    odb = run_dir / "results" / base / "6_final.odb"
    odb_mtime = odb.stat().st_mtime if odb.exists() else 0.0
    missing = []
    for wl in expected_workloads(config):
        jf = run_dir / "power" / f"{wl}.json"
        rf = jf.with_suffix(".rpt")
        if (not jf.exists() or not rf.exists() or
                (odb_mtime and min(jf.stat().st_mtime, rf.stat().st_mtime) < odb_mtime)):
            missing.append(wl)
    return missing


def record_status(platform: str, config: str, head_rtl: str) -> str:
    rec_f = ROOT / "flow" / "records" / platform / f"{config}.json"
    if not rec_f.exists():
        return "none"
    rec = json.loads(rec_f.read_text())
    wls = set(rec.get("power", {}))
    want = set(expected_workloads(config))
    commit = rec.get("rtl_commit", "?")
    if commit == head_rtl and want <= wls:
        return f"CURRENT ({commit}, {len(wls)} wls)"
    return f"old ({commit}, {len(wls)}/{len(want)} wls)"


def print_status(platforms: list[str], configs_filter: set[str] | None) -> int:
    head_rtl = subprocess.run(
        ["git", "-C", str(ROOT), "log", "-1", "--format=%h", "--", "rtl"],
        capture_output=True,
        text=True,
    ).stdout.strip() or "uncommitted"
    print(f"[batch] Current rtl/ commit: {head_rtl}")
    print(f"{'Platform':10s} {'Config':12s} {'Layout':24s} {'Power Workloads':16s} {'Committed Record'}")
    print("-" * 86)
    for plat in platforms:
        for cfg in BATCH[plat]:
            if configs_filter and cfg not in configs_filter:
                continue
            ok_lay, lay_msg = layout_status(plat, cfg)
            want = expected_workloads(cfg)
            miss = missing_power_workloads(plat, cfg) if ok_lay else want
            pwr_msg = f"{len(want) - len(miss)}/{len(want)} done"
            rec_msg = record_status(plat, cfg, head_rtl)
            print(f"{plat:10s} {cfg:12s} {lay_msg:24s} {pwr_msg:16s} {rec_msg}")
    return 0


def run_batch(
    platforms: list[str],
    configs_filter: set[str] | None,
    force_collect: bool = False,
    no_collect: bool = False,
    keep_going: bool = False,
) -> int:
    head_rtl = (
        flow_results.sh("git", "-C", str(ROOT), "log", "-1", "--format=%h", "--", "rtl")
        if not no_collect
        else "skip"
    )

    def one(plat: str, cfg: str) -> int:
        t0 = time.time()
        ok_lay, lay_msg = layout_status(plat, cfg)
        if not ok_lay:
            print(f"\n[batch] === {plat} {cfg}: running ORFS layout ({lay_msg}) ===", flush=True)
            rc = subprocess.run([sys.executable, str(ROOT / "flow" / "ppa.py"), "run", plat, cfg]).returncode
            if rc != 0:
                print(f"[batch] FAILED: ppa.py run {plat} {cfg} (exit {rc})", file=sys.stderr)
                return rc
            ok_lay, lay_msg = layout_status(plat, cfg)
            if not ok_lay:
                print(f"[batch] FAILED: {plat} {cfg} layout is not release-ready ({lay_msg})", file=sys.stderr)
                return 1
        print(f"[batch] {plat} {cfg}: layout ready ({lay_msg})", flush=True)

        miss = missing_power_workloads(plat, cfg)
        if miss:
            print(f"[batch] {plat} {cfg}: running power on {len(miss)} workload(s): {' '.join(miss)}", flush=True)
            rc = subprocess.run([sys.executable, str(ROOT / "flow" / "power.py"), plat, cfg, *miss]).returncode
            if rc != 0:
                print(f"[batch] FAILED: power.py {plat} {cfg} (exit {rc})", file=sys.stderr)
                return rc

        if not no_collect:
            rec_state = record_status(plat, cfg, head_rtl)
            if not rec_state.startswith("CURRENT"):
                cmd = [sys.executable, str(ROOT / "flow" / "results.py"), "collect", plat, cfg]
                if force_collect:
                    cmd.append("--force")
                rc = subprocess.run(cmd).returncode
                if rc != 0:
                    print(f"[batch] FAILED: results.py collect {plat} {cfg} (exit {rc})", file=sys.stderr)
                    return rc
        dt = time.time() - t0
        print(f"[batch] {plat} {cfg}: complete in {dt:.1f}s", flush=True)
        return 0

    failed: list[str] = []
    for plat in platforms:
        for cfg in BATCH[plat]:
            if configs_filter and cfg not in configs_filter:
                continue
            rc = one(plat, cfg)
            if rc:
                if not keep_going:
                    return rc
                failed.append(f"{plat} {cfg}")
    if failed:
        print(f"[batch] done with {len(failed)} failure(s): {', '.join(failed)}", file=sys.stderr, flush=True)
        return 1
    return 0


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("cmd", choices=("status", "run"))
    ap.add_argument("--platform", choices=sorted(BATCH), help="restrict to one platform")
    ap.add_argument("--configs", nargs="+", help="restrict to specific config names")
    ap.add_argument("--force", action="store_true", help="pass --force to results.py collect")
    ap.add_argument("--no-collect", action="store_true", help="run layout and power only (collect on primary host)")
    ap.add_argument("--keep-going", action="store_true",
                    help="after a failed config, continue with the next one; exit 1 at the end if any failed")
    args = ap.parse_args()

    platforms = [args.platform] if args.platform else list(BATCH)
    cfg_filter = set(args.configs) if args.configs else None
    if args.cmd == "status":
        return print_status(platforms, cfg_filter)
    return run_batch(platforms, cfg_filter, force_collect=args.force, no_collect=args.no_collect,
                     keep_going=args.keep_going)


if __name__ == "__main__":
    sys.exit(main())
