# SPDX-FileCopyrightText: 2026 Harishankar Narayanan
# SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
"""Unit testbenches of single RTL blocks (verif/unit/), built with Verilator --binary.

    python3 -m pytest verif -q -k unit

tb_requant_mul: the epilogue lane's partial products (gml_requant_mul) sum to the 32 x 32 product,
which the SAT-based proof in verif/formal/gml_requant.sby cannot show in reasonable time.
"""
import shutil
import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[1]
UNITS = {"requant_mul": ("tb_requant_mul", ["rtl/core/gml_requant_mul.sv"])}


@pytest.mark.skipif(shutil.which("verilator") is None, reason="needs Verilator")
@pytest.mark.parametrize("name", sorted(UNITS))
def test_unit(name):
    top, sources = UNITS[name]
    out = ROOT / "build" / "unit" / name
    out.mkdir(parents=True, exist_ok=True)
    subprocess.run(["verilator", "--binary", "-Wall", "-Wno-fatal", "--timing", "-j", "0", "--top-module", top,
                    "-Mdir", str(out), "-o", "sim", str(ROOT / "verif" / "unit" / f"{top}.sv"),
                    *[str(ROOT / s) for s in sources]], check=True, capture_output=True, text=True)
    run = subprocess.run([str(out / "sim")], capture_output=True, text=True)
    assert run.returncode == 0 and "mismatches 0" in run.stdout, run.stdout + run.stderr
