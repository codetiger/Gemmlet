#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 Harishankar Narayanan
# SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
"""Prove that the RTL in the working tree elaborates to the same logic as the RTL of a base commit.

    python3 tools/netlist_equiv.py                       # base 799864d (v0.3.0 freeze), default profiles
    python3 tools/netlist_equiv.py --base HEAD t8_cpa    # one profile against the last commit

A cleanup that passes here leaves the layout records of the base commit valid for the new RTL, so
it needs no new PPA batch. For each profile of flow/ppa.py, both trees are read with the generic
Yosys front end (-DSYNTHESIS, the profile's parameters on its top), elaborated and flattened
(`prep -flatten`, keeping every public wire name, so a net renamed by a new module boundary still
pairs through its old name), and compared with equiv_make / equiv_simple / equiv_induct. Each tree uses its
own rtl/files.f. A profile parameter that a tree's top does not have is left out for that tree
(a parameter removed with its default behaviour kept). Hierarchy scopes renamed since the base
(RENAMES and CHANGED_PORTS, which hold for the first v0.3.0 freeze 9cd0d99 only, or --rename OLD=NEW) are renamed in the base
netlist's names before the comparison, so its flops pair with the new ones by name; only names
change, never logic.
"""
import argparse
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "flow"))
from ppa import CONFIGS, TOPS  # noqa: E402

DEFAULT_BASE = "799864d"   # v0.3.0, re-frozen; its 27 layout records were placed and routed at it
DEFAULT_PROFILES = ["t8_cpa", "t8_epi2", "t8_mcu", "t8_d2", "t16_cpa", "t8_axi"]
# The first v0.3.0 freeze. Against it t8_axi does not prove: since MEM_ATTR moved into gml_attr_regs,
# its internal register read data (gml_top -> gml_axil_regs) differs from 9cd0d99's between read
# responses (the old gml_regs held the last MEM_ATTR value, the new block reads the live register).
# gml_axil_regs samples it only with reg_rvalid, so the ports behave the same, but equiv_induct cannot
# pair that held state.
OLD_BASE = "9cd0d99"
# Generate scopes renamed since 9cd0d99: the accumulator cell lost its `g_cpa` block when the
# carry-save form was retired, and the product-register and bank clock gates their `g_p1`,
# `g_b0_1`, `g_b1_1` blocks when the T >= 16 gate split was dropped (both after v0.3.0).
RENAMES = [(".g_cpa.", "."), (".g_p1.", "."), (".g_b0_1.", "."), (".g_b1_1.", "."),
           # MEM_ATTR moved from gml_regs into gml_attr_regs (gml_top_axi)
           ("u_gml.u_regs.g_mem_attr.attr_q", "u_attr.attr_q"),
           # the LOAD_C row writer and the epilogue parameter fetch moved out of gml_core into
           # gml_ldc (g_ldc.u_ldc) and gml_epi_fetch (g_fetch.u_fetch); flops that gml_core still
           # names through a port keep their gml_core name as an alias
           (".g_ldc.", ".g_ldc.u_ldc."), ("u_core.g_par[", "u_core.g_fetch.u_fetch.g_par["), ("].g_w.", "]."),
           ("u_core.fetch_col_q", "u_core.g_fetch.u_fetch.fetch_col_q"),
           ("u_core.fetch_got_q", "u_core.g_fetch.u_fetch.fetch_got_q")]
# Output ports added or removed since 9cd0d99 (gml_top's AXI sidebands moved into gml_top_axi and
# idle_o took their place). They are left out of the comparison on both sides; every other port is
# compared.
CHANGED_PORTS = ["mem_attr_o", "mem_user_o", "idle_o"]



def top_params(tree: Path, top: str) -> set[str]:
    """Parameter names of `top` in `tree` (from the module header)."""
    for f in (tree / "rtl" / "files.f").read_text().split():
        text = (tree / f).read_text()
        if f"module {top} " in text or f"module {top}#" in text or f"module {top}\n" in text:
            head = text[text.index(f"module {top}"):]
            head = head[:head.index(");")]
            return {w.split("=")[0].split()[-1] for w in head.split("parameter")[1:]}
    raise SystemExit(f"[equiv] module {top} not found in {tree}")


def elaborate(tree: Path, top: str, params: dict, out: Path, name: str) -> None:
    files = " ".join(str(tree / f) for f in (tree / "rtl" / "files.f").read_text().split())
    known = top_params(tree, top)
    sets = " ".join(f"-set {k} {v}" for k, v in params.items() if k in known)
    chparam = f"chparam {sets} {top}; " if sets else ""
    script = (f"read_verilog -sv -DSYNTHESIS {files}; {chparam}hierarchy -check -top {top}; "
              f"prep -flatten -top {top}; async2sync; opt_clean; rename {top} {name}; "
              f"write_rtlil {out}")
    subprocess.run(["yosys", "-q", "-p", script], check=True)


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("profiles", nargs="*", default=DEFAULT_PROFILES)
    ap.add_argument("--base", default=DEFAULT_BASE, help="commit to compare against (default %(default)s)")
    ap.add_argument("--set", action="append", default=[], metavar="PARAM=VALUE",
                    help="override a profile parameter on both sides, e.g. CLK_GATE=0 to compare the logic of "
                         "a build whose clock-gate structure changed (repeatable)")
    ap.add_argument("--rename", action="append", default=[], metavar="OLD=NEW",
                    help="extra name substitution in the base netlist (repeatable)")
    args = ap.parse_args()
    def rev(c):
        return subprocess.run(["git", "-C", str(ROOT), "rev-parse", c], check=True,
                              capture_output=True, text=True).stdout.strip()
    # RENAMES and CHANGED_PORTS describe the changes since OLD_BASE; a later base has the new names
    old = rev(args.base) == rev(OLD_BASE)
    renames = (RENAMES if old else []) + [tuple(r.split("=", 1)) for r in args.rename]
    changed_ports = CHANGED_PORTS if old else []
    failed = []
    with tempfile.TemporaryDirectory(prefix="gml_equiv_") as tmp:
        tmp = Path(tmp)
        base = tmp / "base"
        base.mkdir()
        archive = subprocess.run(["git", "-C", str(ROOT), "archive", args.base, "rtl"],
                                 check=True, capture_output=True).stdout
        subprocess.run(["tar", "-x", "-C", str(base)], input=archive, check=True)
        for prof in args.profiles:
            params = dict(CONFIGS[prof], **{k: int(v) for k, v in (x.split("=", 1) for x in args.set)})
            top = TOPS.get(prof, "gml_top")
            gold, gate = tmp / f"{prof}_gold.il", tmp / f"{prof}_gate.il"
            elaborate(base, top, params, gold, "gold")
            text = gold.read_text()
            for old, new in renames:
                text = text.replace(old, new)
            gold.write_text(text)
            unport = "".join(f"delete -port {m}/w:{p}; " for m in ("gold", "gate") for p in changed_ports)
            elaborate(ROOT, top, params, gate, "gate")
            r = subprocess.run(["yosys", "-q", "-p",
                                f"read_rtlil {gold}; read_rtlil {gate}; {unport}equiv_make gold gate eq; "
                                "hierarchy -top eq; equiv_simple -seq 2; equiv_induct -seq 2; "
                                "equiv_status -assert"], capture_output=True, text=True)
            ok = r.returncode == 0
            print(f"[equiv] {prof:10s} ({top}) vs {args.base}: {'EQUIVALENT' if ok else 'NOT PROVED'}")
            if not ok:
                failed.append(prof)
                print("\n".join((r.stdout + r.stderr).strip().splitlines()[-8:]))
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
