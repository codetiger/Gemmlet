# SPDX-FileCopyrightText: 2026 Harishankar Narayanan
# SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
"""Functional blocks of gml_top, shared by the toggle census (flow/census.py), the per-block
power split (flow/power.py), and fine-grained control / clock-subtree diagnostics:

    python3 flow/blocks.py ctl-split <power_dir> <workload>
    python3 flow/blocks.py clk-split <power_dir> <workload> [root_regs_out]

A name is an RTL hierarchical path (`u_core.u_array.g_pipe2.g_preg[0].pq[5]`): a net from the
Verilator SAIF, or a register or clock-gate cell of the flattened netlist, whose names keep the RTL
path. Combinational cells lose their names in synthesis (ABC maps them to `_1234_`); power.py
assigns each to the block of the nearest register or clock gate it drives (`attribute`). The cone
of the product register is then the operand select and the multipliers, the cone of the
accumulator banks the accumulate adders, and the cone of the drain's staging register the drain
read mux and requantization.
"""
import argparse
import re
import sys
from collections import Counter, deque
from pathlib import Path

# (block, description), in report order
BLOCKS = [
    ("array_mult", "operand select + multipliers (comb), product register (seq)"),
    ("array_acc", "accumulate adders (comb), accumulator banks (seq)"),
    ("array_ctl", "MAC array control"),
    ("drain", "array read mux, requantization, staging register"),
    ("stream", "stream engine, address generation, port arbitration"),
    ("operand_fifos", "QA / QB"),
    ("cmd_queues", "MAC and stream command queues"),
    ("frontend", "decoder, loop stack, tile walker, CFG registers"),
    ("regs", "register port, program buffer"),
    ("bus", "bus adapters of an adapter top (gml_top_axi: AXI4-Lite register slave, AXI4 master)"),
    ("core_ctl", "MAC unit control, beat-1 operands, run control, perf counters"),
    ("clock_tree", "clock buffers (CTS)"),
    ("io", "port buffers and logic driving only outputs"),
]
BLOCK_NAMES = [b for b, _ in BLOCKS]

_RULES = [
    (r"^u_core\.u_array\.(g_qi|g_s1_pipe|g_pipe2|g_pipe1|prod_)", "array_mult"),
    (r"^u_core\.u_array\.(g_i_acc|g_bank_cg|sum[01]|car[01])", "array_acc"),
    (r"^u_core\.u_array\.(rs|rc|cs|cc|rd_val|rd_cval|rd_csum|rd_ccar|base|g_drain|g_cdrain|g_c_rd|g_cmask)", "drain"),
    (r"^u_core\.u_array\.", "array_ctl"),
    (r"^u_core\.u_drain\.", "drain"),
    (r"^u_core\.u_stream\.(u_scmd_a|u_scmd_b)\.", "cmd_queues"),
    (r"^u_core\.u_stream\.", "stream"),
    (r"^u_core\.u_q[ab]\.", "operand_fifos"),
    (r"^u_core\.u_macq\.", "cmd_queues"),
    (r"^u_core\.u_fe\.", "frontend"),
    (r"^u_regs\.", "regs"),
    (r"^u_core\.", "core_ctl"),
]
_RULES = [(re.compile(p), b) for p, b in _RULES]
# An adapter top (rtl/adapters) holds gml_top as u_gml (gml_top_axil, gml_top_apb, gml_top_xif,
# gml_top_rocc) or u_gml.u_gml (gml_top_axi / gml_top_obi, through gml_top_axil); its adapters are
# the bus block.
_BUS = re.compile(r"^(u_gml\.)*(u_axil|u_apb|u_obi|u_axi|u_xif|u_rocc)\.")
_GML_PREFIX = re.compile(r"^(u_gml\.)+")
_CLOCK = re.compile(r"^(clkbuf|clkload|cts|delaybuf)|_clk|clknet", re.I)


def unescape(name: str) -> str:
    """Netlist path to RTL path: drop Verilog/STA escapes and the Yosys cell suffix."""
    name = name.replace("\\", "")
    return re.sub(r"\$_[A-Za-z0-9_]+$", "", name)


def block_of(name: str):
    """Block of an RTL-named net or cell, or None if the name carries no RTL path."""
    name = unescape(name)
    if _BUS.search(name):
        return "bus"
    name = _GML_PREFIX.sub("", name)
    for pat, block in _RULES:
        if pat.search(name):
            return block
    return None


def attribute(cells: dict, loads: dict) -> dict:
    """Block of every cell.

    cells: name -> kind ("reg", "icg" or "comb"); loads: name -> cells driven by its outputs.
    Registers and clock gates are classified by name. A combinational cell takes the block of the
    nearest register or clock gate in its fanout (breadth-first from all of them at once, against
    the signal direction, so the closest endpoint wins). Clock buffers are their own block, and
    logic that reaches no register (output port buffers) is `io`.
    """
    out = {}
    drivers = {}
    for c, ls in loads.items():
        for l in ls:
            drivers.setdefault(l, []).append(c)
    queue = deque()
    for c, kind in cells.items():
        if kind in ("reg", "icg"):
            out[c] = block_of(c) or "core_ctl"
            queue.append(c)
        elif _CLOCK.search(c):
            out[c] = "clock_tree"
    while queue:
        c = queue.popleft()
        for d in drivers.get(c, ()):
            if d not in out and cells.get(d) == "comb":
                out[d] = out[c]
                queue.append(d)
    for c in cells:
        out.setdefault(c, "io")
    return out


_CELL_RE = re.compile(
    r'"name":\s*"((?:[^"\\]|\\.)*)",\s*"internal":\s*(\S+?),\s*"switching":\s*(\S+?),'
    r'\s*"leakage":\s*(\S+?),\s*"total":\s*([^\s}]+)'
)


def _ctl_group_name(name: str) -> str:
    n = _GML_PREFIX.sub("", unescape(name))
    n = re.sub(r"^u_core\.", "", n)
    n = re.sub(r"\[\d+\]", "", n)
    head = n.split(".")[0]
    head = re.sub(r"_reg$|_\d+$", "", head)
    return "ctl:" + head


def attribute_ctl_subgroups(cells: dict, loads: dict, blk: dict | None = None) -> dict:
    """Split `core_ctl` cells into `ctl:<reg>` subgroups by register/ICG name and fan-in BFS."""
    blk = blk if blk is not None else attribute(cells, loads)
    sub = {c: _ctl_group_name(c) for c, b in blk.items() if b == "core_ctl" and cells.get(c) in ("reg", "icg")}
    drivers = {}
    for c, ls in loads.items():
        for l in ls:
            drivers.setdefault(l, []).append(c)
    q = deque(sub)
    while q:
        c = q.popleft()
        for d in drivers.get(c, ()):
            if d not in sub and blk.get(d) == "core_ctl" and cells.get(d) == "comb":
                sub[d] = sub[c]
                q.append(d)
    return {c: (sub.get(c, "ctl:?") if b == "core_ctl" else b) for c, b in blk.items()}


def _icg_label(icg: str) -> str:
    n = _GML_PREFIX.sub("", unescape(icg))
    n = re.sub(r"\[\d+\]", "[]", n)
    return n.rsplit(".", 1)[0] if "u_cg" in n else n


def attribute_clock_subtrees(cells: dict, loads: dict) -> tuple[dict, Counter]:
    """Trace each CTS clock buffer up to its root (`icg <path>` or `root clock`) and count sinks."""
    drivers = {}
    for c, ls in loads.items():
        for l in ls:
            drivers.setdefault(l, []).append(c)
    is_clk = lambda c: cells.get(c) == "comb" and bool(_CLOCK.search(c))  # noqa: E731

    def find_root(c: str) -> str:
        seen = set()
        while True:
            ds = [x for x in drivers.get(c, ()) if x not in seen]
            ic = [x for x in ds if cells.get(x) == "icg"]
            if ic:
                return "icg " + _icg_label(ic[0])
            cl = [x for x in ds if is_clk(x)]
            if not cl:
                return "root clock"
            seen.add(c)
            c = cl[0]

    roots = {}
    sinks = Counter()
    for c in cells:
        if is_clk(c):
            r = find_root(c)
            roots[c] = r
            sinks[r] += sum(1 for l in loads.get(c, ()) if cells.get(l) in ("reg", "icg"))
    return roots, sinks


def _load_power_dir(power_dir: Path, workload: str) -> tuple[dict, dict, str]:
    key = lambda n: n.replace("\\", "")  # noqa: E731
    kinds, loads = {}, {}
    for line in (power_dir / "cells.conn").read_text().splitlines():
        name, kind, rest = (line.split("\t") + ["", ""])[:3]
        kinds[key(name)] = kind
        loads[key(name)] = [key(n) for n in rest.split()]
    cells_json = (power_dir / f"{workload}.cells.json").read_text()
    return kinds, loads, cells_json


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    p_ctl = sub.add_parser("ctl-split", help="split core_ctl power by register/ICG subgroup")
    p_ctl.add_argument("power_dir", type=Path)
    p_ctl.add_argument("workload")
    p_clk = sub.add_parser("clk-split", help="split clock_tree power by ICG / root-clock subtree")
    p_clk.add_argument("power_dir", type=Path)
    p_clk.add_argument("workload")
    p_clk.add_argument("root_regs_out", nargs="?", type=Path, help="optional path to dump ungated root-clock flops")
    args = ap.parse_args(argv)

    key = lambda n: n.replace("\\", "")  # noqa: E731
    kinds, loads, cells_json = _load_power_dir(args.power_dir, args.workload)
    if args.cmd == "ctl-split":
        grp = attribute_ctl_subgroups(kinds, loads)
        out = {}
        for m in _CELL_RE.finditer(cells_json):
            n = key(m.group(1))
            b = grp.get(n, "io")
            kd = kinds.get(n, "comb")
            out.setdefault(b, {"reg": 0.0, "icg": 0.0, "comb": 0.0})[kd] += float(m.group(5))
        tot = sum(sum(v.values()) for v in out.values())
        for b, v in sorted(out.items(), key=lambda kv: -sum(kv[1].values())):
            s = sum(v.values())
            if s * 1e3 >= 0.05:
                print(f"{b:28s} {s * 1e3:8.3f} mW  reg {v['reg'] * 1e3:7.3f}  "
                      f"icg {v['icg'] * 1e3:6.3f}  comb {v['comb'] * 1e3:7.3f}")
        print(f"{'total':28s} {tot * 1e3:8.3f} mW")
        return 0

    roots, sinks = attribute_clock_subtrees(kinds, loads)
    pw = {key(m.group(1)): float(m.group(5)) for m in _CELL_RE.finditer(cells_json)}
    out_clk = Counter()
    for c, r in roots.items():
        out_clk[r] += pw.get(c, 0.0)
    tot = sum(out_clk.values())
    for r, p in out_clk.most_common(25):
        print(f"{p * 1e3:7.3f} mW  {sinks[r]:5d} sinks  {r}")
    print(f"{tot * 1e3:7.3f} mW total clock buffers")
    if args.root_regs_out is not None:
        names = Counter()
        for c, r in roots.items():
            if r == "root clock":
                for l in loads.get(c, ()):
                    if kinds.get(l) == "reg":
                        n = _GML_PREFIX.sub("", unescape(l))
                        names[re.sub(r"\[\d+\]", "", re.sub(r"(_reg|\$_DFF.*)$", "", n))] += 1
        args.root_regs_out.write_text("".join(f"{v} {k}\n" for k, v in sorted(names.items())))
    return 0


if __name__ == "__main__":
    sys.exit(main())
