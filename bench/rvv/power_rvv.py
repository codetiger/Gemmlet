#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 Harishankar Narayanan
# SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
"""Vicuna RVV 1.0 activity-based power and energy per MAC on its routed engine (`bench/rvv/`).

    python3 bench/rvv/power_rvv.py sky130hd [--run vicuna128]

Inputs: a finished `ppa_rvv.py` run, plus the `64x64x64` int8->int32 GEMM window's switching
activity (`build/rvv/vicuna_gemm.saif`, scope `TOP.vicuna_soc.u_vicuna`) and vector memory access
counts (`build/rvv/vicuna_gemm.meta.json`) produced by `bash bench/rvv/run.sh`.
Writes `build/orfs_native/<platform>/<run>/power/gemm64.{saif,regs.tcl,rpt,json}`.
"""
from __future__ import annotations

import argparse
import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "flow"))

import ppa  # noqa: E402
from power import parse_total_power  # noqa: E402
from results import sram_macro  # noqa: E402

NET_LINE = re.compile(r"^\((\S+) \(T0 (\d+)\) \(T1 (\d+)\).*\(TC (\d+)\)\)$")
TIME_FIELD = re.compile(r"\((DURATION|T0|T1|TZ|TX|TB) (\d+)\)")
REG_CELL = re.compile(
    r"^\s*(?:sky130_fd_sc_hd__(?:dfxtp|edfxtp|dfrtp|dfstp|dfbbp|sdf)\w*|DFF\w*)\s+(\\\S+|\S+)\s*\(",
    re.M,
)


def esc(name: str) -> str:
    return name.replace("[", "\\[").replace("]", "\\]").replace(".", "\\.")


def read_vicuna_saif(path: Path):
    """Extract nets under the `u_vicuna` instance in the Verilator SAIF."""
    lines = path.read_text().splitlines()
    head = next(i for i, l in enumerate(lines) if l.lstrip().startswith("(INSTANCE "))
    header, stack, nets = lines[:head], [], []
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
            path_i = [n for k, n in stack if k == "I"]
            if "u_vicuna" not in path_i:
                continue
            sub = path_i[path_i.index("u_vicuna") + 1 :]
            m = NET_LINE.match(t)
            name = t[1:].split(" ", 1)[0]
            vals = tuple(int(g) for g in m.group(2, 3, 4)) if m else (0, 0, 0)
            nets.append((sub, name, t, *vals))
    return header, nets


def _norm_key(s: str) -> str:
    return re.sub(r"[^A-Za-z0-9]", "_", s).strip("_")


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("platform", choices=sorted(ppa.PLATFORMS))
    ap.add_argument("--run", default="vicuna128", help="ORFS work directory name")
    ap.add_argument("--saif", default=str(ROOT / "build" / "rvv" / "vicuna_gemm.saif"))
    ap.add_argument("--meta", default=str(ROOT / "build" / "rvv" / "vicuna_gemm.meta.json"))
    args = ap.parse_args()

    rel = ppa.work_dir(args.platform, args.run, native=True)
    res = ROOT / rel / "results" / args.platform / f"gml_{args.run}" / "base"
    mk = (ROOT / rel / "config.mk").read_text()
    period_ps = float(re.search(r"GML_CLK_PERIOD\s*=\s*(\S+)", mk).group(1)) * (
        1000.0 if ppa.PLATFORMS[args.platform]["unit"] == "ns" else 1.0
    )
    out = ROOT / rel / "power"
    out.mkdir(exist_ok=True)

    meta = json.loads(Path(args.meta).read_text())
    header, nets = read_vicuna_saif(Path(args.saif))
    text = "\n".join(header)
    duration = int(re.search(r"\(DURATION (\d+)\)", text).group(1))
    clk_net = next(n for n in nets if n[0] == [] and n[1] == "clk_i")
    core_ps = 2.0 * duration / clk_net[5]
    cycles = round(duration / core_ps)
    scale = period_ps / core_ps

    flat = []
    bits: dict[str, tuple[int, int, int]] = {}
    norm_bits: dict[str, tuple[int, int, int]] = {}
    for sub, name, line, t0, t1, tc in nets:
        flat.append("   (" + "".join(esc(p) + "\\." for p in sub) + line[1:])
        plain = ".".join(sub + [name.replace("\\", "")])
        bits[plain] = (t0, t1, tc)
        norm_bits[_norm_key(plain)] = (t0, t1, tc)

    saif_dst = out / "gemm64.saif"
    body = header + [" (INSTANCE vicuna_engine", "  (NET", *flat, "  )", " )", ")"]
    saif_dst.write_text(
        TIME_FIELD.sub(lambda m: "(%s %d)" % (m.group(1), round(int(m.group(2)) * scale)), "\n".join(body) + "\n")
    )

    cells = [c.lstrip("\\") for c in REG_CELL.findall((res / "6_final.v").read_text())]
    rows, unnamed, missing = [], 0, []
    for cell in cells:
        bit = re.sub(r"(\$_\w+_|_reg)$", "", cell)
        hit = bits.get(bit) or norm_bits.get(_norm_key(bit))
        if hit is None:
            # slang/Yosys unpacked array flattening: ram[0][3] or g_0.x -> normalized lookup
            b2 = re.sub(r"\$_[A-Za-z0-9_]+$", "", cell)
            hit = bits.get(b2) or norm_bits.get(_norm_key(b2))
        if hit is None:
            if re.fullmatch(r"_\d+_", cell):
                unnamed += 1
            else:
                missing.append(cell)
            continue
        t0, t1, tc = hit
        rows.append(f"  {{{cell}}} {{{tc / cycles:.9g} {t1 / max(t0 + t1, 1):.9g}}}")
    (out / "gemm64.regs.tcl").write_text("set rvv_bits [dict create \\\n" + " \\\n".join(rows) + "\n]\n")
    print(f"[rvv-power] {len(cells)} registers: {len(rows)} annotated, {unnamed} unnamed, {len(missing)} not found",
          flush=True)
    for m in missing[:10]:
        print(f"[rvv-power]   not found: {m}")

    rpt = out / "gemm64.rpt"
    work = ppa.base(True)
    rc = ppa.orfs_make(
        args.platform,
        args.run,
        "run",
        4,
        "power/gemm64.log",
        env=dict(
            RUN_SCRIPT=f"{ROOT}/bench/rvv/orfs/power.tcl",
            RUN_LOG_NAME_STEM="power_gemm64",
            RVV_SAIF=f"{work}/{rel}/power/gemm64.saif",
            RVV_REGS=f"{work}/{rel}/power/gemm64.regs.tcl",
            RVV_POWER_RPT=f"{work}/{rel}/power/gemm64.rpt",
            RVV_POWER_CELLS=f"{work}/{rel}/power/gemm64.cells.json",
        ),
        native=True,
    )
    if rc or not rpt.exists():
        sys.exit(f"[rvv-power] OpenSTA failed, see {rel}/power/gemm64.log")

    p = parse_total_power(rpt.read_text())
    macs = meta["m"] * meta["n"] * meta["k"]
    time_s = cycles * period_ps * 1e-12
    energy = p["total"] * time_s
    peak_macs_per_cycle = meta["peak_macs_per_cycle"]

    sram = sram_macro(args.platform)
    sram_doc = None
    total_pj = energy / macs * 1e12
    if sram:
        # 128-bit vector memory port = 1 macro per port word (`sky130_sram_1rw1r_128x256_8`)
        macro_accesses = meta["vmem_reads"] + meta["vmem_writes"]
        sram_j = macro_accesses * sram["access_pj"] * 1e-12 + 1 * sram["leakage_w"] * time_s
        sram_doc = dict(
            cell=sram["cell"],
            macros=1,
            reads=meta["vmem_reads"],
            writes=meta["vmem_writes"],
            macro_accesses=macro_accesses,
            energy_j=sram_j,
            pj_per_mac=sram_j / macs * 1e12,
        )
        total_pj += sram_doc["pj_per_mac"]

    log = (ROOT / rel / "power" / "gemm64.log").read_text()
    annot = re.search(r"RVV: registers (\d+), output pins annotated (\d+), registers not in SAIF (\d+)", log)
    doc = dict(
        design="Vicuna RVV 1.0 (Zve32x, VLEN=256, VMEM_W=128, dual-128) coprocessor",
        platform=args.platform,
        run=args.run,
        period_ps=period_ps,
        saif=str(Path(args.saif).relative_to(ROOT)),
        core_period_ps=core_ps,
        window_cycles=cycles,
        gemm_cycles=meta["gemm_cycles"],
        useful_macs=macs,
        peak_macs_per_cycle=peak_macs_per_cycle,
        utilization_gemm=macs / (peak_macs_per_cycle * meta["gemm_cycles"]),
        registers=len(cells),
        registers_annotated=len(rows),
        registers_unnamed=unnamed,
        registers_missing=len(missing),
        sta_registers_not_in_saif=int(annot.group(3)) if annot else None,
        power_w=p,
        energy_j=energy,
        pj_per_mac=energy / macs * 1e12,
        sram=sram_doc,
        engine_plus_sram_pj_per_mac=total_pj,
    )
    (out / "gemm64.json").write_text(json.dumps(doc, indent=2) + "\n")
    sram_msg = (
        f", SRAM {sram_doc['pj_per_mac']:.3f} pJ/MAC ({sram_doc['macro_accesses']} accesses), "
        f"engine + SRAM {total_pj:.3f} pJ/MAC"
        if sram_doc
        else ""
    )
    print(
        f"[rvv-power] {args.platform} {args.run}: {p['total'] * 1e3:.2f} mW at {1e6 / period_ps:.0f} MHz, "
        f"{cycles} cycles, engine {doc['pj_per_mac']:.3f} pJ/MAC{sram_msg}",
        flush=True,
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
