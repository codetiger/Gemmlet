#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 Harishankar Narayanan
# SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
"""Check that the ISA constants in the RTL and the C driver equal the model's (`model/gemmlet/isa.py`).

`isa.py` is the source. Checked copies:
  1. `rtl/core/gml_pkg.sv`: `OP_*`, `CFG_*`, `ERR_*` and the `MODE_*` bit positions
  2. `sw/gml.c`: the private opcode enum (`OP_*`) and `VOUTER_AUTO`
  3. `sw/gml.h`: `GML_MODE_*` and the hardware `GML_ERR_*` codes

The regression already catches a wrong value that a test uses (sw-test compares the driver's program
bytes with the model's, and the RTL runs the model's bytes); this also catches a copy nothing uses.
"""
from __future__ import annotations

import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "model"))

from gemmlet import isa  # noqa: E402

NUM = r"(?:0x[0-9A-Fa-f]+|\d+'[dhb][0-9A-Fa-f]+|\d+)u?"


def to_int(s: str) -> int:
    s = s.rstrip("u")
    if "'" in s:
        base = {"d": 10, "h": 16, "b": 2}[s.split("'")[1][0]]
        return int(s.split("'")[1][1:], base)
    return int(s, 0)


def grab(text: str, pattern: str) -> dict[str, int]:
    return {m.group(1): to_int(m.group(2)) for m in re.finditer(pattern, text)}


def main() -> int:
    errors: list[str] = []
    ops = {n: getattr(isa, n) for n in isa.MNEMONIC.values() if n != "VOUTER_MAC"}
    ops["VOUTER"] = isa.VOUTER_MAC
    cfgs = {n: getattr(isa, n) for n in ("A_BASE", "B_BASE", "C_BASE", "C_LD", "K", "M", "N", "MODE",
                                          "EPI_BASE", "EPI_OUT")}
    errs = {n: getattr(isa, n) for n in dir(isa) if n.startswith("ERR_")}
    mode_bits = {"A_SIGNED": isa.MODE_A_SIGNED, "B_SIGNED": isa.MODE_B_SIGNED,
                 "OUT_INT8": isa.MODE_OUT_INT8, "WALK_COLS": isa.MODE_WALK_COLS, "EPI": isa.MODE_EPI,
                 "ROUND1": isa.MODE_ROUND1, "B_INT4": isa.MODE_B_INT4, "CHAIN_C": isa.MODE_CHAIN_C}

    def same(where: str, want: dict[str, int], got: dict[str, int], optional: tuple[str, ...] = ()):
        for name, value in want.items():
            if name not in got:
                if name not in optional:
                    errors.append(f"{where}: {name} missing")
            elif got[name] != value:
                errors.append(f"{where}: {name} = {got[name]:#x}, isa.py has {value:#x}")

    pkg = (ROOT / "rtl/core/gml_pkg.sv").read_text()
    same("gml_pkg.sv OP_", ops, grab(pkg, rf"localparam logic \[3:0\] OP_(\w+)\s*=\s*({NUM});"))
    same("gml_pkg.sv CFG_", cfgs, grab(pkg, rf"localparam int CFG_(\w+)\s*=\s*({NUM});"))
    same("gml_pkg.sv ERR_", {k[4:]: v for k, v in errs.items()},
         grab(pkg, rf"localparam logic \[3:0\] ERR_(\w+)\s*=\s*({NUM});"))
    pkg_mode = grab(pkg, rf"localparam int MODE_(\w+)\s*=\s*({NUM});")
    same("gml_pkg.sv MODE_ (bit)", {k: v.bit_length() - 1 for k, v in mode_bits.items()}, pkg_mode)
    same("gml_pkg.sv MODE_", {"SHIFT_LSB": isa.MODE_OUT_SHIFT, "RSVD_LSB": isa.MODE_RESERVED_SHIFT},
         pkg_mode)

    c_src = (ROOT / "sw/gml.c").read_text()
    enum = re.search(r"enum \{\s*(OP_CFG[^}]*)\}", c_src)
    if not enum:
        errors.append("gml.c: opcode enum not found")
    else:
        same("gml.c OP_", ops, grab(enum.group(1), rf"OP_(\w+)\s*=\s*({NUM})"), optional=("NOP",))
    same("gml.c", {"VOUTER_AUTO": isa.AUTO}, grab(c_src, rf"#define (VOUTER_AUTO)\s+({NUM})"))

    h_src = (ROOT / "sw/gml.h").read_text()
    same("gml.h GML_MODE_", mode_bits, grab(h_src, rf"#define GML_MODE_(\w+)\s+({NUM})"))
    shift = re.search(r"#define GML_MODE_OUT_SHIFT\(s\).*<<\s*(\d+)\)", h_src)
    if not shift or int(shift.group(1)) != isa.MODE_OUT_SHIFT:
        errors.append(f"gml.h: GML_MODE_OUT_SHIFT does not shift by {isa.MODE_OUT_SHIFT}")
    same("gml.h GML_ERR_", {k[4:]: v for k, v in errs.items() if k != "ERR_NONE"},
         grab(h_src, rf"GML_ERR_(\w+)\s*=\s*({NUM}),"))

    for e in errors:
        print(f"isa-check: {e}", file=sys.stderr)
    if not errors:
        print("isa-check: gml_pkg.sv, gml.c and gml.h match isa.py")
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main())
