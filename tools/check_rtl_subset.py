#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 Harishankar Narayanan
# SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
"""Reject RTL constructs that Yosys versions in use parse differently from Verilator.

    python3 tools/check_rtl_subset.py          # part of make rtl-lint

A unary operator written directly before a size cast (`~32'(x)`, `-8'(x)`, `!4'(x)`, `&8'(x)`) is
parsed by the Yosys bundled with the pinned ORFS (0.68) as a cast to the size `~32`, `-8`, ...:
most widths stop with "Static cast with zero or negative size", but `~32'(x)` elaborates silently
as `32'(x)`. Verilator and newer Yosys read it as intended, so neither lint nor the regression
sees the difference; only the synthesized netlist does. Write `~(32'(x))` instead. Binary
operators before a cast (`a - 8'(b)`, `a && 32'(b)`) are parsed correctly.
"""
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
# `~` and `!` are always unary; `-`, `&`, `|`, `^` are unary when they follow an operator, an
# opening bracket, `=`, `,`, `?`, `:` or the start of the line (`&&`/`||` are binary and excluded).
UNARY_CAST = re.compile(
    r"(?:[~!]|(?:^|[(\[{=,?:+*/%<>]|&&|\|\|)\s*(?<![&|])[-&|^](?![&|]))\s*[A-Za-z0-9_]+'\("
)


def strip_comments(text: str) -> str:
    text = re.sub(r"/\*.*?\*/", lambda m: "\n" * m.group(0).count("\n"), text, flags=re.S)
    return re.sub(r"//[^\n]*", "", text)


def main() -> int:
    bad = []
    for f in sorted((ROOT / "rtl").rglob("*.sv")):
        for n, line in enumerate(strip_comments(f.read_text()).splitlines(), 1):
            if UNARY_CAST.search(line):
                bad.append(f"{f.relative_to(ROOT)}:{n}: unary operator before a size cast, "
                           f"write ~(N'(x)): {line.strip()}")
    for b in bad:
        print(b)
    if bad:
        return 1
    print("[rtl-subset] no unary operator before a size cast")
    return 0


if __name__ == "__main__":
    sys.exit(main())
