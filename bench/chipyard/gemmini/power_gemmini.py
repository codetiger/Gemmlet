# SPDX-FileCopyrightText: 2026 Harishankar Narayanan
# SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
"""Gemmini's activity-based power and energy per MAC on its routed engine.

    python3 bench/chipyard/gemmini/power_gemmini.py sky130hd [--run gemmini8x8_p28]

Inputs: a finished ppa_gemmini.py run, and the GEMM window's switching activity from run.sh
SAIF=1 (build/gemmini/<config>/gemmini_gemm_core.saif, the `gemmini` instance). As flow/power.py
does for gml_top, the SAIF is flattened to the routed netlist's dotted names and its times are
scaled from the SoC core clock to the flow clock, then OpenSTA reads it with the routed
parasitics and every register is annotated by its cell name. Three name maps are needed beyond
gml_top's:

- The memories cut out by engine.py: a net of spad/<bank>/mem/.../<mem_ext|mem_0_ext> becomes the
  top-level port <bank>_<net> (e.g. acc_mems_0_R0_data[5]).
- Registers that Yosys pulled up out of a submodule are named after the submodule's output
  (mod.st._command_p_io_out_bits_I[2] for mod.st.command_p.io_out_bits_I[2]).
- Registers whose name Yosys lost (_123_) are left unannotated and counted.

SRAM energy (the engine + SRAM table): the same OpenRAM macro and charge as flow/results.py
(sky130_sram_1rw1r_128x256_8, 128-bit word, 4 KB): an access costs one access energy per macro
it touches, and every macro leaks for the whole window. A scratchpad bank (mem_ext, 512 x 64 bit,
4 KB) is one macro (two 64-bit words per macro word); an accumulator bank (mem_0_ext,
128 x 256 bit, 4 KB) is two macros side by side, so each of its reads and writes is two macro
accesses. Accesses are the cycles each port's enable is high (from the SAIF's T1).

Writes build/orfs_native/<platform>/<run>/power/gemm64.{saif,regs.tcl,rpt,json}.
"""
import argparse
import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "flow"))
import ppa  # noqa: E402
from power import parse_total_power  # noqa: E402
from results import sram_macro  # noqa: E402

CONFIG = "Gemmini8x8RocketConfig"
SCOPE = "gemmini"                                    # the accelerator instance in the SAIF
SRAM = {"mem_ext": dict(macros=1, ports=("RW0_en",)),                     # scratchpad bank
        "mem_0_ext": dict(macros=2, ports=("R0_en", "W0_en"))}            # accumulator bank
GEMM = dict(m=64, n=64, k=64, cycles=5472)          # README: the GEMM's own core cycles
NET_LINE = re.compile(r"^\((\S+) \(T0 (\d+)\) \(T1 (\d+)\).*\(TC (\d+)\)\)$")
TIME_FIELD = re.compile(r"\((DURATION|T0|T1|TZ|TX|TB) (\d+)\)")
REG_CELL = re.compile(r"^\s*sky130_fd_sc_hd__(?:dfxtp|edfxtp|dfrtp|dfstp|dfbbp|sdf)\w*\s+(\\\S+|\S+)\s*\(", re.M)


def esc(name):
    return name.replace("[", "\\[").replace("]", "\\]").replace(".", "\\.")


def read_saif(path):
    """Nets of the SCOPE subtree: [(instance path below SCOPE, net name, line text, T0, T1, TC)]."""
    lines = Path(path).read_text().splitlines()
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
            path = [n for k, n in stack if k == "I"]
            if path[0] != SCOPE:
                continue
            m = NET_LINE.match(t)
            name = t[1:].split(" ", 1)[0]
            vals = tuple(int(g) for g in m.group(2, 3, 4)) if m else (0, 0, 0)
            nets.append((path[1:], name, t, *vals))
    return header, nets


def sram_port(path):
    """spad/<bank>/mem/.../<mem_ext|mem_0_ext> -> (bank, module), else None."""
    if len(path) >= 3 and path[0] == "spad" and path[-1] in SRAM and all(p == "mem" for p in path[2:-1]):
        return path[1], path[-1]
    return None


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("platform", choices=sorted(ppa.PLATFORMS))
    ap.add_argument("--run", default="gemmini8x8", help="work directory name (ppa_gemmini.py)")
    ap.add_argument("--saif", default=str(ROOT / "build" / "gemmini" / CONFIG / "gemmini_gemm_core.saif"))
    args = ap.parse_args()
    rel = ppa.work_dir(args.platform, args.run, native=True)
    res = ROOT / rel / "results" / args.platform / f"gml_{args.run}" / "base"
    mk = (ROOT / rel / "config.mk").read_text()
    period_ps = float(re.search(r"GML_CLK_PERIOD\s*=\s*(\S+)", mk).group(1)) * (
        1000 if ppa.PLATFORMS[args.platform]["unit"] == "ns" else 1)
    out = ROOT / rel / "power"
    out.mkdir(exist_ok=True)

    header, nets = read_saif(args.saif)
    text = "\n".join(header)
    duration = int(re.search(r"\(DURATION (\d+)\)", text).group(1))
    clock = next(n for n in nets if n[0] == [] and n[1] == "clock")
    core_ps = 2 * duration / clock[5]
    cycles = round(duration / core_ps)
    scale = period_ps / core_ps

    # flattened SAIF, register bit table and SRAM enables
    flat, bits, enables = [], {}, {}
    for path, name, line, t0, t1, tc in nets:
        port = sram_port(path)
        if port:
            bank, mod = port
            flat.append("   (" + esc(f"{bank}_") + line[1:])        # the top-level port engine.py made
            if name in SRAM[mod]["ports"]:
                enables[(bank, mod, name)] = t1 / core_ps
            continue
        if any(p in SRAM for p in path):
            continue                                             # inside a memory model: not in the netlist
        flat.append("   (" + "".join(esc(p) + "\\." for p in path) + line[1:])
        bits[".".join(path + [name.replace("\\", "")])] = (t0, t1, tc)
    saif = out / "gemm64.saif"
    body = header + [" (INSTANCE Gemmini", "  (NET", *flat, "  )", " )", ")"]
    saif.write_text(TIME_FIELD.sub(lambda m: "(%s %d)" % (m.group(1), round(int(m.group(2)) * scale)),
                                   "\n".join(body) + "\n"))

    cells = [c.lstrip("\\") for c in REG_CELL.findall((res / "6_final.v").read_text())]
    rows, hoisted, unnamed, missing = [], 0, 0, []
    for cell in cells:
        bit = re.sub(r"\$_[A-Za-z0-9_]+$", "", cell)
        hit = bits.get(bit)
        if hit is None:
            # mod.st._command_p_io_out_bits_I[2] -> mod.st.command_p.io_out_bits_I[2]
            m = re.match(r"^(.*?)(?:^|\.)_([A-Za-z0-9_]+(?:\[\d+\])*)$", bit)
            if m:
                pre, rest = (m.group(1) + "." if m.group(1) else ""), m.group(2)
                for i in [j for j, ch in enumerate(rest) if ch == "_"]:
                    hit = bits.get(f"{pre}{rest[:i]}.{rest[i + 1:]}")
                    if hit:
                        hoisted += 1
                        break
        if hit is None:
            if re.fullmatch(r"_\d+_", cell):
                unnamed += 1
            else:
                missing.append(cell)
            continue
        t0, t1, tc = hit
        rows.append(f"  {{{cell}}} {{{tc / cycles:.9g} {t1 / max(t0 + t1, 1):.9g}}}")
    (out / "gemm64.regs.tcl").write_text("set gm_bits [dict create \\\n" + " \\\n".join(rows) + "\n]\n")
    print(f"[gemmini-power] {len(cells)} registers: {len(rows)} annotated ({hoisted} through a hoisted "
          f"submodule name), {unnamed} unnamed, {len(missing)} not found", flush=True)
    for m in missing[:10]:
        print(f"[gemmini-power]   not found: {m}")

    rpt = out / "gemm64.rpt"
    work = ppa.base(True)
    rc = ppa.orfs_make(args.platform, args.run, "run", 4, "power/gemm64.log", env=dict(
        RUN_SCRIPT=f"{ROOT}/bench/chipyard/gemmini/orfs/power.tcl", RUN_LOG_NAME_STEM="power_gemm64",
        GM_SAIF=f"{work}/{rel}/power/gemm64.saif", GM_REGS=f"{work}/{rel}/power/gemm64.regs.tcl",
        GM_POWER_RPT=f"{work}/{rel}/power/gemm64.rpt", GM_POWER_CELLS=f"{work}/{rel}/power/gemm64.cells.json"),
        native=True)
    if rc or not rpt.exists():
        sys.exit(f"[gemmini-power] OpenSTA failed, see {rel}/power/gemm64.log")
    p = parse_total_power(rpt.read_text())
    macs = GEMM["m"] * GEMM["n"] * GEMM["k"]
    time_s = cycles * period_ps * 1e-12
    energy = p["total"] * time_s

    sram = sram_macro(args.platform)
    accesses = {f"{b}.{port}": round(v) for (b, mod, port), v in sorted(enables.items())}
    macro_accesses = sum(v * SRAM[mod]["macros"] for (b, mod, port), v in enables.items())
    n_macros = sum(SRAM[mod]["macros"] for b, mod in {(b, mod) for b, mod, _ in enables})
    sram_j = macro_accesses * sram["access_pj"] * 1e-12 + n_macros * sram["leakage_w"] * time_s
    log = (ROOT / rel / "power" / "gemm64.log").read_text()
    annot = re.search(r"GM: registers (\d+), output pins annotated (\d+), registers not in SAIF (\d+)", log)
    doc = dict(design="Gemmini8x8 (leanConfig) engine", platform=args.platform, run=args.run, period_ps=period_ps,
               saif=str(Path(args.saif).relative_to(ROOT)), core_period_ps=core_ps, window_cycles=cycles,
               gemm_cycles=GEMM["cycles"], useful_macs=macs, utilization_gemm=macs / (64 * GEMM["cycles"]),
               registers=len(cells), registers_annotated=len(rows), registers_unnamed=unnamed,
               registers_missing=len(missing), sta_registers_not_in_saif=int(annot.group(3)) if annot else None,
               power_w=p, energy_j=energy, pj_per_mac=energy / macs * 1e12,
               sram=dict(cell=sram["cell"], macros=n_macros, port_accesses=accesses,
                         macro_accesses=round(macro_accesses), energy_j=sram_j,
                         pj_per_mac=sram_j / macs * 1e12),
               engine_plus_sram_pj_per_mac=(energy + sram_j) / macs * 1e12)
    (out / "gemm64.json").write_text(json.dumps(doc, indent=2) + "\n")
    print(f"[gemmini-power] {args.platform} {args.run}: {p['total'] * 1e3:.2f} mW at {1e6 / period_ps:.0f} MHz, "
          f"{cycles} window cycles, engine {doc['pj_per_mac']:.3f} pJ/MAC, SRAM {doc['sram']['pj_per_mac']:.3f} "
          f"pJ/MAC ({round(macro_accesses)} macro accesses), engine + SRAM "
          f"{doc['engine_plus_sram_pj_per_mac']:.3f} pJ/MAC", flush=True)


if __name__ == "__main__":
    main()
