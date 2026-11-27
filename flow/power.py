# SPDX-FileCopyrightText: 2026 Harishankar Narayanan
# SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
"""Activity-based power and energy per workload on a routed gml_top.

    python3 flow/power.py sky130hd t8_csa gemm64
    python3 flow/power.py --docker sky130hd t8_csa gemm64     # a Docker run (flow/ppa.py --docker)

Needs a finished flow (flow/ppa.py run <platform> <config>), native unless --docker. Runs flow/activity.py for the
workload if its SAIF or source-hash sidecar is missing/stale, rescales the SAIF from the testbench
clock to the flow clock, runs OpenSTA (flow/tcl/power.tcl) on the routed design with its extracted
parasitics, and writes build/orfs_native/<platform>/<config>/power/<workload>.json
(or build/orfs_docker/... with --docker).

Energy covers the whole SAIF window (see flow/activity.py) and is charged to the workload's
useful MACs (M x N x K), as defined in flow/README.md. Engine only: the SRAM is outside gml_top.
"""
import json
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "flow"))
from activity import TB_PERIOD_PS, WORKLOADS, applies, saif_source_digest  # noqa: E402
from ppa import CONFIGS, PLATFORMS, TOPS, base, orfs_make, work_dir  # noqa: E402

TIME_FIELD = re.compile(r"\((DURATION|T0|T1|TZ|TX|TB) (\d+)\)")


def flow_period_ps(platform, config, native):
    mk = (ROOT / work_dir(platform, config, native) / "config.mk").read_text()
    period = float(re.search(r"GML_CLK_PERIOD\s*=\s*(\S+)", mk).group(1))
    return period * (1000 if PLATFORMS[platform]["unit"] == "ns" else 1)


def esc(name: str) -> str:
    """SAIF escaping for an identifier part (Verilator already escapes net names)."""
    return name.replace("[", "\\[").replace("]", "\\]").replace(".", "\\.")


NET_LINE = re.compile(r"^\((\S+) \(T0 (\d+)\) \(T1 (\d+)\).*\(TC (\d+)\)\)$")


def flatten_saif(text: str, top: str = "gml_top"):
    """Rewrite Verilator's nested SAIF as one top instance (gml_top, or an adapter top) with dotted net names.

    The routed netlist is flat (Yosys flattens), so a register bit gml_top/u_core/u_array/x[3]
    is the net \\u_core.u_array.x[3] there. OpenSTA reads one top-level instance only, so the
    $rootio and gml_pkg instances Verilator also writes are dropped (gml_top has its own ports).

    Also returns {plain dotted name: (T0, T1, TC)} for every bit, which power.tcl uses to
    annotate register output pins directly (see register_activity).
    """
    lines = text.splitlines()
    head = next(i for i, l in enumerate(lines) if l.lstrip().startswith("(INSTANCE "))
    out, stack, nets, bits = lines[:head], [], [], {}
    for line in lines[head:]:
        t = line.strip()
        if t.startswith("(INSTANCE "):
            stack.append(("I", t[len("(INSTANCE "):].strip()))
        elif t == "(NET":
            stack.append(("N", None))
        elif t == ")":
            if stack:
                stack.pop()
        elif t.startswith("(") and stack and stack[-1][0] == "N":
            path = [n for k, n in stack if k == "I"]
            if path[0] != top:
                continue
            prefix = "".join(esc(n) + "\\." for n in path[1:])
            nets.append("   (" + prefix + t[1:])
            m = NET_LINE.match(t)
            if m:
                plain = ".".join(path[1:] + [m.group(1).replace("\\", "")])
                bits[plain] = tuple(int(g) for g in m.group(2, 3, 4))
    out += [f" (INSTANCE {top}", "  (NET", *nets, "  )", " )", ")"]
    return "\n".join(out) + "\n", bits


def register_activity(bits, cycles, dst: Path):
    """Tcl dict: RTL bit name -> {toggles per clock cycle, fraction of time at 1}.

    Net names alone miss register outputs whose net was renamed or absorbed: on asap7 every
    flop has only QN, and ABC folds the inverter into the next gate, so the register's named
    net does not exist. power.tcl looks registers up by cell name instead (the cell keeps the
    RTL bit name plus a Yosys suffix such as $_DFFE_PN0P_) and sets QN to the inverted duty.
    """
    rows = [f"  {{{name}}} {{{tc / cycles:.9g} {t1 / max(t0 + t1, 1):.9g}}}"
            for name, (t0, t1, tc) in bits.items()]
    dst.write_text("set gml_bits [dict create \\\n" + " \\\n".join(rows) + "\n]\n")


def rescale_saif(src: Path, dst: Path, period_ps: float, top: str = "gml_top"):
    """Flatten the SAIF and scale all times so that the testbench clock period (TB_PERIOD_PS)
    becomes period_ps. Writes the register activity table next to it. Returns cycles."""
    text = src.read_text()
    assert "(TIMESCALE 1ps)" in text, "expected a 1 ps SAIF timescale"
    duration = int(re.search(r"\(DURATION (\d+)\)", text).group(1))
    cycles = round(duration / TB_PERIOD_PS)
    f = period_ps / TB_PERIOD_PS
    flat, bits = flatten_saif(text, top)
    text = TIME_FIELD.sub(lambda m: "(%s %d)" % (m.group(1), round(int(m.group(2)) * f)), flat)
    dst.parent.mkdir(parents=True, exist_ok=True)
    dst.write_text(text)
    register_activity(bits, duration / TB_PERIOD_PS, dst.with_suffix(".regs.tcl"))
    return cycles


def parse_total_power(rpt: str):
    """Total power (W) and its split from OpenSTA's report_power 'Total' row."""
    for line in rpt.splitlines():
        cols = line.split()
        if cols and cols[0] == "Total" and len(cols) >= 5:
            internal, switching, leakage, total = map(float, cols[1:5])
            return dict(internal=internal, switching=switching, leakage=leakage, total=total)
    raise ValueError("no Total row in the power report")


_CELL = re.compile(r'"name":\s*"((?:[^"\\]|\\.)*)",\s*"internal":\s*(\S+?),\s*"switching":\s*(\S+?),'
                   r'\s*"leakage":\s*(\S+?),\s*"total":\s*([^\s}]+)')


def block_power(cells_json: str, conn: str):
    """Power (W) per block (flow/blocks.py) and cell kind: {block: {reg, icg, comb}}.

    The cell report is parsed with a regex: OpenSTA writes escaped netlist names (`\\[`) that are
    not valid JSON escapes.
    """
    from blocks import BLOCK_NAMES, attribute
    key = lambda n: n.replace("\\", "")                       # noqa: E731
    kinds, loads = {}, {}
    for line in conn.splitlines():
        name, kind, rest = (line.split("\t") + ["", ""])[:3]
        kinds[key(name)] = kind
        loads[key(name)] = [key(n) for n in rest.split()]
    block = attribute(kinds, loads)
    out = {b: dict(reg=0.0, icg=0.0, comb=0.0) for b in BLOCK_NAMES}
    for m in _CELL.finditer(cells_json):
        n = key(m.group(1))
        out[block.get(n, "io")][kinds.get(n, "comb")] += float(m.group(5))
    return {b: v for b, v in out.items() if any(v.values())}


def _saif_fresh(saif: Path, config: str, workload: str) -> bool:
    meta = saif.with_suffix(".saif.meta.json")
    if not saif.exists() or not meta.exists():
        return False
    try:
        doc = json.loads(meta.read_text())
    except (OSError, ValueError):
        return False
    return doc.get("source_sha256") == saif_source_digest(config, workload)


def run_one(platform, config, workload, native):
    rel = work_dir(platform, config, native)
    WORK = base(native)
    saif = ROOT / "build" / "activity" / config / f"{workload}.saif"
    if not _saif_fresh(saif, config, workload):
        rc = subprocess.run([sys.executable, str(ROOT / "flow" / "activity.py"), config, workload]).returncode
        if rc:
            return rc
    period_ps = flow_period_ps(platform, config, native)
    scaled = ROOT / rel / "power" / f"{workload}.saif"
    top = TOPS.get(config, "gml_top")
    cycles = rescale_saif(saif, scaled, period_ps, top)
    rpt = ROOT / rel / "power" / f"{workload}.rpt"
    cells = ROOT / rel / "power" / f"{workload}.cells.json"
    conn = ROOT / rel / "power" / "cells.conn"                # per routed design, shared by workloads
    odb = ROOT / rel / "results" / platform / f"gml_{config}" / "base" / "6_final.odb"
    if conn.exists() and odb.exists() and conn.stat().st_mtime < odb.stat().st_mtime:
        conn.unlink()                                         # from an earlier layout
    rc = orfs_make(platform, config, "run", 4, f"power/{workload}.log", env=dict(
        RUN_SCRIPT=f"{WORK}/flow/tcl/power.tcl", RUN_LOG_NAME_STEM=f"power_{workload}", GML_SCOPE=top,
        GML_SAIF=f"{WORK}/{rel}/power/{workload}.saif",
        GML_REGS=f"{WORK}/{rel}/power/{workload}.regs.tcl", GML_POWER_RPT=f"{WORK}/{rel}/power/{workload}.rpt",
        GML_POWER_CELLS=f"{WORK}/{rel}/power/{workload}.cells.json",
        GML_CELL_CONN=f"{WORK}/{rel}/power/cells.conn"),
        native=native)
    if rc or not rpt.exists():
        print(f"[power] {platform} {config} {workload}: failed, see {rel}/power/{workload}.log")
        return rc or 1
    log = (ROOT / rel / "power" / f"{workload}.log").read_text()
    miss = [int(x) for x in re.findall(r"(?:registers|clock-gate enables annotated \d+,) not in SAIF (\d+)", log)]
    if not miss or any(miss):
        # the netlist and the simulation disagree (other parameters or RTL): the numbers are void
        print(f"[power] {platform} {config} {workload}: registers or gate enables missing from the SAIF "
              f"({miss}), see {rel}/power/{workload}.log")
        return 1
    p = parse_total_power(rpt.read_text())
    w = WORKLOADS[workload]
    macs = w["m"] * w["n"] * w["k"]
    time_s = cycles * period_ps * 1e-12
    energy = p["total"] * time_s
    t = CONFIGS[config]["T"]
    d = CONFIGS[config].get("K_DEPTH", 1)
    out = dict(flow="native" if native else "docker", platform=platform, config=config, workload=workload, period_ps=period_ps,
               cycles=cycles, useful_macs=macs, utilization=macs / (t * t * d * cycles),
               power_w=p, energy_j=energy, pj_per_mac=energy / macs * 1e12,
               tops_per_w=2 * macs / energy / 1e12)
    if cells.exists() and conn.exists():
        blocks = block_power(cells.read_text(), conn.read_text())
        split = sum(sum(v.values()) for v in blocks.values())
        if abs(split - p["total"]) > 1e-3 * p["total"]:
            print(f"[power] {platform} {config} {workload}: block split {split * 1e3:.3f} mW does not add up "
                  f"to the total {p['total'] * 1e3:.3f} mW; not recorded")
        else:
            out["power_blocks_w"] = blocks
    (ROOT / rel / "power" / f"{workload}.json").write_text(json.dumps(out, indent=2) + "\n")
    print(f"[power] {platform} {config} {workload}: {p['total'] * 1e3:.2f} mW at "
          f"{1e6 / period_ps:.0f} MHz, {cycles} cycles, {out['pj_per_mac']:.3f} pJ/MAC, "
          f"{out['tops_per_w']:.2f} TOPS/W (engine only)", flush=True)
    return 0


def main():
    args = sys.argv[1:]
    native = "--docker" not in args
    args = [a for a in args if a != "--docker"]
    if len(args) < 3 or args[0] not in PLATFORMS or args[1] not in CONFIGS or any(w not in WORKLOADS for w in args[2:]):
        print(__doc__)
        return 2
    platform, config = args[0], args[1]
    for workload in args[2:]:
        if not applies(config, workload):
            print(f"[power] {config} {workload}: an epilogue workload on a build without the epilogue (EPI_LANES = 0), skipped")
            continue
        rc = run_one(platform, config, workload, native)
        if rc:
            return rc
    return 0


if __name__ == "__main__":
    sys.exit(main())
