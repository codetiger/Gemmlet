# SPDX-FileCopyrightText: 2026 Harishankar Narayanan
# SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
"""Board builds for the Sipeed Tang Nano 20K (GW2AR-LV18QN88C8/I7) with the open Gowin flow:
Yosys synth_gowin, nextpnr-himbaechel, gowin_pack (Apicula), openFPGALoader.

    python3 fpga/tangnano20k/board.py build smoke        # -> build/fpga/tangnano20k/smoke/
    python3 fpga/tangnano20k/board.py load  smoke        # SRAM (volatile); never the flash
    python3 fpga/tangnano20k/board.py all   smoke
    python3 fpga/tangnano20k/board.py all   axi          # gml_top_axi + SDRAM (gml_axi_mem on hardware)

Functional and timing validation on an FPGA, not a PPA result (fpga/README.md). Tools come
from OSS_CAD_SUITE/bin, else ~/oss-cad-suite/bin, else PATH.
"""
import argparse
import json
import os
import re
import shutil
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
HERE = Path(__file__).resolve().parent
DEVICE, FAMILY, BOARD = "GW2AR-LV18QN88C8/I7", "GW2A-18C", "tangnano20k"
COMMON = ["rtl/core/gml_pkg.sv", "rtl/common/gml_icg.sv", "rtl/common/gml_cg.sv", "rtl/common/gml_fifo.sv"]

# design: (top module, sources, clock MHz for the timing check, top parameters)
CORE = [f for f in (ROOT / "rtl" / "files.f").read_text().split() if not f.startswith("rtl/adapters/")]
BOARD_SRC = ["fpga/tangnano20k/rtl/gmlb_uart.sv", "fpga/tangnano20k/rtl/gmlb_bridge.sv",
             "fpga/tangnano20k/rtl/gmlb_board.sv"]
AXI_CORE = CORE + [f"rtl/adapters/{m}.sv" for m in ("gml_axil_regs", "gml_top_axil", "gml_attr_regs", "gml_axi_rd",
                                                     "gml_axi_wr", "gml_axi_narrow", "gml_axi_mem", "gml_top_axi")]
AXI_SRC = ["fpga/tangnano20k/rtl/gmlb_uart.sv", "fpga/tangnano20k/rtl/gmlb_bridge.sv",
           "fpga/tangnano20k/rtl/gmlb_sdram.sv", "fpga/tangnano20k/rtl/gmlb_axi_sdram.sv",
           "fpga/tangnano20k/rtl/gmlb_axi_board.sv"]
DESIGNS = {
    "smoke": ("gmlb_smoke", COMMON + ["fpga/tangnano20k/rtl/gmlb_uart.sv", "fpga/tangnano20k/rtl/gmlb_smoke.sv"],
              27.0, {}),
    # gml_top T = 4 (BANKS 1, FIFO 2, MACQ 2, CLK_GATE 0, EPI_LANES 2, LOAD_C 1) + 92 KiB (46/46 BSRAMs) + LUT-RAM bridge.
    "board": ("gmlb_board", CORE + BOARD_SRC, 27.0,
              {"EPI_LANES": 2, "MEM_KIB": 92, "BANKS": 1, "FIFO_DEPTH": 2, "MACQ_DEPTH": 2}),
    # gml_top_axi T = 4 (AXI4-Lite registers, gml_axi_mem) with the in-package SDRAM behind an AXI4
    # slave: the hardware check of gml_axi_mem. Single-beat reads, and 2-beat read bursts into two
    # line slots (4 beats x 4 lines does not place: LUT4 87%, no legal placement).
    "axi": ("gmlb_axi_top", AXI_CORE + AXI_SRC, 27.0, {}),
    "axi_burst": ("gmlb_axi_top", AXI_CORE + AXI_SRC, 27.0, {"BURST_BEATS": 2, "LINES": 2}),
}

# Gowin rPLL synthesis points from the 27 MHz onboard crystal: fout = 27 * FBDIV / IDIV, VCO = fout * ODIV in [400, 1200] MHz
PLL_TABLE = {
    27.0: (0, 0, 16),
    31.5: (6, 7, 16),
    36.0: (3, 4, 16),
    40.5: (2, 3, 16),
    45.0: (3, 5, 16),
    54.0: (1, 2, 16),
}


def tool(name):
    for d in (os.environ.get("OSS_CAD_SUITE"), str(Path.home() / "oss-cad-suite")):
        if d and (p := shutil.which(name, path=f"{d}/bin")):
            return p
    if p := shutil.which(name):
        return p
    sys.exit(f"[board] {name} not found (set OSS_CAD_SUITE)")


def run(cmd, log):
    with open(log, "w") as f:
        r = subprocess.run(cmd, stdout=f, stderr=subprocess.STDOUT)
    if r.returncode:
        sys.exit(f"[board] {Path(cmd[0]).name} failed, see {log.relative_to(ROOT)}")


def build(name, out, mhz_override=None):
    top, srcs, mhz, params = DESIGNS[name]
    params = dict(params)
    if mhz_override is not None:
        if name != "board" and mhz_override != 27.0:
            sys.exit(f"[board] --mhz is supported on the 'board' design only (got {name})")
        if mhz_override not in PLL_TABLE:
            sys.exit(f"[board] unsupported --mhz {mhz_override}; supported rPLL points: {sorted(PLL_TABLE)}")
        mhz = mhz_override
        idiv, fbdiv, odiv = PLL_TABLE[mhz]
        params.update(CLK_HZ=round(mhz * 1_000_000), PLL_IDIV=idiv, PLL_FBDIV=fbdiv, PLL_ODIV=odiv)
    out.mkdir(parents=True, exist_ok=True)
    chp = (f"chparam {' '.join(f'-set {k} {v}' for k, v in params.items())} {top}; " if params else "")
    run([tool("yosys"), "-p", f"read_verilog -sv -DSYNTHESIS {' '.join(str(ROOT / s) for s in srcs)}; {chp}"
         f"synth_gowin -family gw2a -abc9 -nowidelut -top {top} -json {out}/synth.json; tee -o {out}/synth_stat.txt stat"],
        out / "synth.log")
    run([tool("nextpnr-himbaechel"), "--json", str(out / "synth.json"), "--write", str(out / "pnr.json"),
         "--device", DEVICE, "--vopt", f"family={FAMILY}", "--vopt", f"cst={HERE / 'board.cst'}",
         "--freq", str(mhz), "--report", str(out / "report.json"), "--seed", "1"], out / "pnr.log")
    run([tool("gowin_pack"), "-d", FAMILY, "-o", str(out / f"{name}.fs"), str(out / "pnr.json")], out / "pack.log")
    summary(name, out, mhz)


def summary(name, out, mhz):
    r = json.loads((out / "report.json").read_text())
    fmax = {k: round(v["achieved"], 1) for k, v in r.get("fmax", {}).items()}
    util = {k: f"{v['used']}/{v['available']}" for k, v in r.get("utilization", {}).items() if v["used"]}
    ok = all(v >= mhz for v in fmax.values())
    print(f"[board] {name}: fmax {fmax} MHz (target {mhz}: {'met' if ok else 'NOT met'})")
    print(f"[board] utilization: {util}")
    print(f"[board] bitstream {(out / f'{name}.fs').relative_to(ROOT)}")


def load(name, out, jtag_hz=None, cable=None):
    fs = out / f"{name}.fs"
    if not fs.exists():
        sys.exit(f"[board] {fs.relative_to(ROOT)} missing: build it first")
    loader = tool("openFPGALoader")
    target = ["-c", cable] if cable else ["-b", BOARD]
    freq = ["--freq", str(jtag_hz)] if jtag_hz else []
    # Pre-flight 5 s JTAG detect: catches a hung onboard BL616 immediately instead of blocking 180 s
    try:
        det = subprocess.run([loader, *target, *freq, "--detect"], capture_output=True, text=True, timeout=5)
    except subprocess.TimeoutExpired:
        sys.exit("[board] JTAG detect timed out in 5 s (BL616 bridge hung after prior load): "
                 "replug USB, flash BL616 >= 20250123 / bl616_dirtyjtag, or pass --cable dirtyJtag")
    if det.returncode or "0xffffff" in (det.stdout + det.stderr).lower():
        sys.exit("[board] JTAG bridge did not return GW2AR IDCODE (BL616 second-load lockup): "
                 "replug USB, try --jtag-hz 1000000, or pass --cable dirtyJtag\n"
                 + (det.stdout + det.stderr).strip())
    try:
        r = subprocess.run([loader, *target, *freq, str(fs)], capture_output=True, text=True, timeout=60)
    except subprocess.TimeoutExpired:
        sys.exit("[board] openFPGALoader timed out during SRAM load: replug the board or use --cable dirtyJtag")
    tail = [l for l in (r.stdout + r.stderr).splitlines() if re.search(r"Done|DONE|rror|Load SRAM|success", l)]
    print("\n".join(f"[board] {l.strip()}" for l in tail[-4:]))
    if r.returncode:
        sys.exit(f"[board] openFPGALoader failed:\n{r.stdout}{r.stderr}")


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("step", choices=("build", "load", "all"))
    ap.add_argument("design", choices=sorted(DESIGNS))
    ap.add_argument("--mhz", type=float, help=f"core clock via Gowin rPLL on 'board' ({sorted(PLL_TABLE)})")
    ap.add_argument("--jtag-hz", type=int, help="JTAG clock for load (e.g. 1000000; openFPGALoader default 6 MHz)")
    ap.add_argument("--cable", help="external JTAG cable name for openFPGALoader (e.g. dirtyJtag to bypass BL616)")
    a = ap.parse_args()
    tag = f"{a.design}_{a.mhz:g}mhz" if a.mhz and a.mhz != 27.0 else a.design
    out = ROOT / "build" / "fpga" / "tangnano20k" / tag
    if a.step in ("build", "all"):
        build(a.design, out, a.mhz)
    if a.step in ("load", "all"):
        load(a.design, out, a.jtag_hz, a.cable)


if __name__ == "__main__":
    main()
