# SPDX-FileCopyrightText: 2026 Harishankar Narayanan
# SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
"""Gemmini's routed engine split into functional blocks: cell area and, after power_gemmini.py,
power.

    python3 bench/chipyard/gemmini/blocks_gemmini.py sky130hd [--run gemmini8x8]

The same attribution as flow/blocks.py for gml_top: registers by their hierarchical cell name,
every unnamed combinational cell to the block of the nearest register it drives (breadth-first
against the signal direction from all registers at once), clock buffers and inverters to the
clock tree, and logic that reaches no register (output port drivers) to `io`. Tap cells are not
in the netlist; they are added from the flow's metrics as `physical`, so the total equals the
record's standard-cell area.

Writes build/orfs_native/<platform>/<run>/power/blocks.json and prints a table.
"""
import argparse
import json
import re
import sys
from collections import deque
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "flow"))
import ppa  # noqa: E402

# (block, name prefixes); the first match wins, so the mesh comes before the rest of ex_controller
BLOCKS = [
    ("mesh", ("ex_controller.mesh.",)),
    ("execute_ctl", ("ex_controller.",)),
    ("accumulator", ("spad.acc_mems_", "spad.acc_adders", "spad.acc_scale_unit", "spad.vsm",
                     "spad.write_norm_q", "spad.write_scale_q", "spad.norm_unit")),
    ("scratchpad", ("spad.spad_mems_", "spad.ex_read_pipe", "spad.dma_read_pipe", "spad.xbar",
                    "spad.read_issue_q", "spad.write_issue_q", "spad.write_dispatch")),
    ("dma", ("spad.reader", "spad.writer", "spad.buffer", "spad.zero_writer", "spad.mvin_scale",
             "spad.", "tlb.")),
    ("frontend", ("reservation_station.", "mod.", "mod_1.", "raw_cmd_q.", "unrolled_cmd_q.", "im2col.",
                  "load_controller.", "store_controller.")),
    ("counters", ("counters.",)),
]
NAMES = [b for b, _ in BLOCKS] + ["top_regs", "clock_tree", "io", "physical"]
INST = re.compile(r"^\s*(sky130_fd_sc_hd__\w+)\s+(\\\S+|\S+)\s*\((.*?)\);", re.M | re.S)
PIN = re.compile(r"\.(\w+)\(\s*([^()]*?)\s*\)")
SEQ = re.compile(r"^sky130_fd_sc_hd__(dfxtp|edfxtp|dfrtp|dfstp|dfbbp|sdf|dlxtp|dlrtp)")
CLK = re.compile(r"^sky130_fd_sc_hd__clk(buf|inv|invlp|dlybuf)")


def liberty(path):
    """cell -> (area, set of output pins)."""
    text = Path(path).read_text()
    out = {}
    for m in re.finditer(r'\n\s*cell\s*\(\s*"?(\w+)"?\s*\)\s*\{', text):
        end = text.find('\n    cell (', m.end())
        body = text[m.end(): end if end > 0 else len(text)]
        area = float(re.search(r"\barea\s*:\s*([\d.]+)", body).group(1))
        outs = set(re.findall(r'pin\s*\(\s*"?(\w+)"?\s*\)\s*\{[^{}]*?direction\s*:\s*"?output', body))
        out[m.group(1)] = (area, outs)
    return out


def block_of(name):
    for b, prefixes in BLOCKS:
        if name.startswith(prefixes):
            return b
    return "top_regs"


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("platform", choices=["sky130hd"])
    ap.add_argument("--run", default="gemmini8x8")
    args = ap.parse_args()
    rel = ppa.work_dir(args.platform, args.run, native=True)
    res = ROOT / rel / "results" / args.platform / f"gml_{args.run}" / "base"
    lib = liberty(ppa.ORFS_HOME / "flow" / "platforms" / "sky130hd" / "lib" / "sky130_fd_sc_hd__tt_025C_1v80.lib")

    kinds, area, drivers_of_net = {}, {}, {}
    net_loads = {}
    for ctype, name, pins in INST.findall((res / "6_final.v").read_text()):
        name = name.lstrip("\\")
        a, outs = lib[ctype]
        area[name] = a
        kinds[name] = "reg" if SEQ.match(ctype) else "clk" if CLK.match(ctype) else "comb"
        for pin, net in PIN.findall(pins):
            if not net:
                continue
            if pin in outs:
                drivers_of_net.setdefault(net, []).append(name)
            else:
                net_loads.setdefault(net, []).append(name)
    drivers = {}                                           # cell -> cells driving its inputs
    for net, ls in net_loads.items():
        for l in ls:
            drivers.setdefault(l, []).extend(drivers_of_net.get(net, ()))

    block = {}
    queue = deque()
    for c, k in kinds.items():
        if k == "reg":
            block[c] = block_of(re.sub(r"\$_[A-Za-z0-9_]+$", "", c))
            queue.append(c)
        elif k == "clk":
            block[c] = "clock_tree"
    while queue:
        c = queue.popleft()
        for d in drivers.get(c, ()):
            if d not in block and kinds.get(d) == "comb":
                block[d] = block[c]
                queue.append(d)
    for c in kinds:
        block.setdefault(c, "io")

    metrics = json.loads((ROOT / rel / "logs" / args.platform / f"gml_{args.run}" / "base" / "6_report.json").read_text())
    split = {b: dict(area_um2=0.0, cells=0, regs=0) for b in NAMES}
    for c, b in block.items():
        split[b]["area_um2"] += area[c]
        split[b]["cells"] += 1
        split[b]["regs"] += kinds[c] == "reg"
    # tap and antenna cells are not in 6_final.v; their area comes from the flow's metrics
    split["physical"]["area_um2"] = sum(metrics.get(f"finish__design__instance__area__class:{c}", 0.0)
                                        for c in ("tap_cell", "antenna_cell"))
    total = sum(v["area_um2"] for v in split.values())
    stdcell = metrics["finish__design__instance__area__stdcell"]

    cells_json = ROOT / rel / "power" / "gemm64.cells.json"
    if cells_json.exists():
        cell_re = re.compile(r'"name":\s*"((?:[^"\\]|\\.)*)",\s*"internal":\s*(\S+?),\s*"switching":\s*(\S+?),'
                             r'\s*"leakage":\s*(\S+?),\s*"total":\s*([^\s}]+)')
        for b in split.values():
            b["power_w"] = 0.0
        for m in cell_re.finditer(cells_json.read_text()):
            n = m.group(1).replace("\\", "")
            split[block.get(n, "physical")]["power_w"] += float(m.group(5))
        rpt = ROOT / rel / "power" / "gemm64.rpt"
        total_w = next(float(l.split()[4]) for l in rpt.read_text().splitlines() if l.startswith("Total"))
        got = sum(b["power_w"] for b in split.values())
        if abs(got - total_w) > 1e-3 * total_w:
            sys.exit(f"[gemmini-blocks] block power {got * 1e3:.3f} mW does not add up to the report's "
                     f"{total_w * 1e3:.3f} mW (is the power run still writing {cells_json.name}?)")
    doc = dict(run=args.run, platform=args.platform, stdcell_area_um2=stdcell, split_area_um2=total, blocks=split)
    (ROOT / rel / "power").mkdir(exist_ok=True)
    (ROOT / rel / "power" / "blocks.json").write_text(json.dumps(doc, indent=2) + "\n")
    ptot = sum(v.get("power_w", 0.0) for v in split.values())
    print("| Block | Cell area (mm²) | Share | Registers | Power share |\n|---|---|---|---|---|")
    for b in NAMES:
        v = split[b]
        pw = f"{v['power_w'] / ptot * 100:.1f}%" if ptot else "–"
        print(f"| {b} | {v['area_um2'] / 1e6:.3f} | {v['area_um2'] / total * 100:.1f}% | {v['regs']:,} | {pw} |")
    print(f"| total | {total / 1e6:.3f} (flow stdcell {stdcell / 1e6:.3f}) | | {sum(v['regs'] for v in split.values()):,} | |")


if __name__ == "__main__":
    main()
