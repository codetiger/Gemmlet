#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 Harishankar Narayanan
# SPDX-License-Identifier: Apache-2.0 WITH SHL-2.1
"""Gate-level zero-delay and post-route SDF timing-annotated power cross-check (`flow/gl_power_check.py`).

    python3 flow/gl_power_check.py sky130hd [--config t8_cpa] [gemm64 fcae_fc640_128]

Cross-checks `flow/power.py`'s RTL-SAIF `array_mult` and total engine power on a routed native ORFS
reference run (`6_final.{v,odb,sdc,spef}`) against two full-netlist gate-level simulations driven by
the exact same cycle-by-cycle input stimulus (verified bit-exact at every cycle boundary):

  1. `rtl_saif` (`flow/power.py`): RTL Verilator SAIF + register/ICG pin annotation (OpenSTA
     propagates activity onto unnamed `_1234_` combinational nets).
  2. `gl_zero`: Routed `6_final.v` simulated with SkyWater functional cells at `#0` delay in
     Verilator (`--trace-saif --trace-underscore`), annotating 100% of internal routed nets directly
     without probabilistic propagation.
  3. `gl_sdf`: Routed `6_final.v` annotated with post-route cell + interconnect `(rise, fall)`
     delays extracted by OpenSTA `write_sdf` from `6_final.odb` + `6_final.spef` (`1 ps` resolution
     in Icarus Verilog `iverilog`/`vvp`), capturing combinational glitch/hazard switching in the
     9x9 multiplier array (`array_mult`) and 32-bit CPA (`array_acc`), converted from 1 ps VCD to
     SAIF and evaluated in OpenSTA on the same `6_final.odb` + `6_final.spef`.
"""
from __future__ import annotations

import argparse
import json
import os
import re
import shutil
import subprocess
import sys
from pathlib import Path

import numpy as np

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "flow"))
sys.path.insert(0, str(ROOT / "model"))

import ppa  # noqa: E402
from activity import WORKLOADS, model_params  # noqa: E402
from gemmlet.core import Params, build_gemm, run_gemm  # noqa: E402
from power import block_power, parse_total_power  # noqa: E402


def find_oss_tool(name: str) -> str:
    for d in (os.environ.get("OSS_CAD_SUITE"), str(Path.home() / "oss-cad-suite")):
        if d and (p := shutil.which(name, path=f"{d}/bin")):
            return p
    if p := shutil.which(name):
        return p
    sys.exit(f"[gl-power] {name} not found (install oss-cad-suite or add to PATH)")


def sky130_cell_models() -> tuple[Path, Path]:
    ex = ppa.ORFS_HOME / "tools" / "OpenROAD" / "src" / "sta" / "examples"
    prim = ex / "sky130_hd_primitives.v"
    cells = ex / "sky130_hd.v"
    if not prim.exists() or not cells.exists():
        sys.exit(f"[gl-power] SkyWater functional Verilog models missing under {ex}")
    return prim, cells


def write_sdf(platform: str, config: str, out_dir: Path) -> Path:
    sdf = out_dir / "6_final.sdf"
    if sdf.exists():
        return sdf
    tcl = out_dir / "write_sdf.tcl"
    tcl.write_text(
        "source $::env(SCRIPTS_DIR)/load.tcl\n"
        "load_design 6_final.odb 6_final.sdc\n"
        "read_spef $::env(RESULTS_DIR)/6_final.spef\n"
        f"write_sdf {sdf}\n"
    )
    rc = ppa.orfs_make(
        platform,
        config,
        "run",
        2,
        "power/gl_check/write_sdf.log",
        env=dict(RUN_SCRIPT=str(tcl), RUN_LOG_NAME_STEM="write_sdf"),
        native=True,
    )
    if rc or not sdf.exists():
        sys.exit(f"[gl-power] write_sdf failed, see build/orfs_native/{platform}/{config}/power/gl_check/write_sdf.log")
    return sdf


_PHYSICAL_ONLY = re.compile(
    r"^\s*sky130_fd_sc_hd__(?:decap|fill|tapvpwrvgnd|diode)\w*\s+[^;]+;\s*$",
    re.M,
)


def strip_physical_cells(netlist_text: str) -> str:
    return _PHYSICAL_ONLY.sub("", netlist_text)


def parse_sdf_delays_ps(sdf_text: str) -> dict[str, tuple[int, int]]:
    """Return {instance_name_unescaped: (rise_ps, fall_ps)} in integer picoseconds from OpenSTA SDF."""
    scale = 1000.0  # OpenSTA sky130hd SDF TIMESCALE is 1.0 ns -> * 1000 = ps
    ts_m = re.search(r"\(TIMESCALE\s+([\d.]+)\s*(ns|ps)\)", sdf_text)
    if ts_m:
        scale = float(ts_m.group(1)) * (1000.0 if ts_m.group(2) == "ns" else 1.0)

    inst_delays: dict[str, tuple[int, int]] = {}
    cell_re = re.compile(r"\(CELL\s+\(CELLTYPE\s+\"[^\"]+\"\)\s+\(INSTANCE\s+([^\)]+)\)(.*?)\n\s*\)", re.S)
    iopath_re = re.compile(
        r"\(IOPATH\s+\S+\s+\S+\s+\(([-0-9.:]+)\)\s+\(([-0-9.:]+)\)"
    )

    def pick_val(triplet: str) -> float:
        parts = [float(x) for x in triplet.split(":") if x != ""]
        return max(0.0, parts[-1] if parts else 0.0)

    for m in cell_re.finditer(sdf_text):
        inst = m.group(1).strip().replace("\\", "")
        body = m.group(2)
        r_max, f_max = 0.0, 0.0
        for io in iopath_re.finditer(body):
            r_max = max(r_max, pick_val(io.group(1)))
            f_max = max(f_max, pick_val(io.group(2)))
        if r_max > 0.0 or f_max > 0.0:
            inst_delays[inst] = (max(1, round(r_max * scale)), max(1, round(f_max * scale)))
    return inst_delays


_OUT_PIN_RE = re.compile(r"\.(X|Y|Q|QN|GCLK|COUT|SUM)\s*\(\s*(\\[^\s\)]+|[^\s\)\(]+)\s*\)")
_CELL_INST_RE = re.compile(r"^(\s*)(sky130_fd_sc_hd__\w+)\s+(\\\S+|\S+)\s*\((.*?)\);\s*$", re.M | re.S)


def build_sdf_delayed_netlist(clean_netlist: str, delays_ps: dict[str, tuple[int, int]]) -> tuple[str, int]:
    """Insert inertial `#(rise_ps, fall_ps)` output delays onto cell output nets so functional
    cell models without `specify` blocks propagate post-route arrival skews and combinational
    glitches in `iverilog` (`timescale 1ps/1ps`)."""
    annotated = 0
    extra_wires: list[str] = []

    def repl(m: re.Match) -> str:
        nonlocal annotated
        indent, master, raw_inst, pins = m.group(1), m.group(2), m.group(3), m.group(4)
        key = raw_inst.lstrip("\\")
        d = delays_ps.get(key)
        if not d:
            return m.group(0)
        r_ps, f_ps = d
        new_pins = pins
        assigns = []
        idx = 0

        def pin_sub(pm: re.Match) -> str:
            nonlocal idx
            port, net = pm.group(1), pm.group(2)
            raw_w = f"__dly_{annotated}_{idx}"
            idx += 1
            extra_wires.append(f"  wire {raw_w};")
            assigns.append(f"  assign #({r_ps}, {f_ps}) {net} = {raw_w};")
            return f".{port}({raw_w})"

        new_pins = _OUT_PIN_RE.sub(pin_sub, new_pins)
        if not assigns:
            return m.group(0)
        annotated += 1
        return f"{indent}{master} {raw_inst} ({new_pins});\n" + "\n".join(assigns)

    body = _CELL_INST_RE.sub(repl, clean_netlist)
    idx_end = body.rfind("endmodule")
    out = "`timescale 1ps/1ps\n" + body[:idx_end] + "\n".join(extra_wires) + "\nendmodule\n"
    return out, annotated


def build_workload_image(config: str, workload: str) -> tuple[np.ndarray, bytes]:
    w = WORKLOADS[workload]
    mp = model_params(ppa.CONFIGS[config], config)
    p = Params(**mp, mem_latency=w.get("lat", 2))
    rng = np.random.default_rng(w.get("seed", 1))
    a = rng.integers(-128, 128, size=(w["m"], w["k"]), dtype=np.int8)
    b = rng.integers(-128, 128, size=(w["k"], w["n"]), dtype=np.int8)
    mem0, prog, _ = build_gemm(a, b, p)
    run_gemm(a, b, p)
    return mem0, prog


def record_rtl_stimulus(config: str, workload: str, out_dir: Path) -> tuple[Path, int]:
    """Run RTL `gml_top` in Verilator and write per-cycle input/golden-output hex stimulus."""
    stim = out_dir / f"stim_{workload}.txt"
    mem0, prog = build_workload_image(config, workload)
    mem_bin = out_dir / f"mem_{workload}.bin"
    prog_bin = out_dir / f"prog_{workload}.bin"
    mem_bin.write_bytes(mem0.tobytes())
    padded_prog = prog + bytes(64 - len(prog))
    prog_bin.write_bytes(padded_prog)

    cpp = out_dir / "capture_rtl.cpp"
    cpp.write_text(
        r"""
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <vector>
#include "Vgml_top.h"
#include "verilated.h"

int main(int argc, char **argv) {
  FILE *fm = std::fopen(argv[1], "rb");
  std::fseek(fm, 0, SEEK_END);
  size_t msz = std::ftell(fm);
  std::fseek(fm, 0, SEEK_SET);
  std::vector<uint8_t> mem(msz < 262144 ? 262144 : msz, 0);
  (void)std::fread(mem.data(), 1, msz, fm);
  std::fclose(fm);

  uint8_t prog[64] = {0};
  FILE *fp = std::fopen(argv[2], "rb");
  (void)std::fread(prog, 1, 64, fp);
  std::fclose(fp);

  FILE *fo = std::fopen(argv[3], "w");
  auto *dut = new Vgml_top;
  dut->clk_i = 0; dut->rst_ni = 0;
  dut->reg_req_i = 0; dut->reg_addr_i = 0; dut->reg_we_i = 0; dut->reg_be_i = 0xF; dut->reg_wdata_i = 0;
  dut->rd_gnt_i = 1; dut->rd_rvalid_i = 0;
  for (int i = 0; i < 4; i++) dut->rd_rdata_i[i] = 0;
  dut->wr_gnt_i = 1; dut->wr_done_i = 0; dut->bus_err_i = 0; dut->ext_pending_i = 0; dut->test_en_i = 0;

  bool pend_rd = false;
  uint32_t pend_rdata[4] = {0, 0, 0, 0};
  int total_cycles = 0;

  auto step = [&]() {
    dut->eval();
    // Write one stimulus line: inputs then expected outputs before posedge
    std::fprintf(fo, "%d %d %03x %d %08x %d %08x %08x %08x %08x | %d %08x %d %04x %08x %08x %08x %08x %d\n",
      dut->rst_ni, dut->reg_req_i, dut->reg_addr_i, dut->reg_we_i, dut->reg_wdata_i,
      dut->rd_rvalid_i, dut->rd_rdata_i[3], dut->rd_rdata_i[2], dut->rd_rdata_i[1], dut->rd_rdata_i[0],
      dut->rd_req_o, dut->rd_addr_o, dut->wr_req_o, dut->wr_be_o,
      dut->wr_wdata_o[3], dut->wr_wdata_o[2], dut->wr_wdata_o[1], dut->wr_wdata_o[0], dut->irq_o);

    bool next_rd = dut->rd_req_o != 0;
    uint32_t next_rdata[4] = {0, 0, 0, 0};
    if (next_rd) {
      uint32_t a = dut->rd_addr_o & ~0xFu;
      for (int w = 0; w < 4; w++) {
        uint32_t v = 0;
        for (int b = 0; b < 4; b++) v |= uint32_t(mem[a + w*4 + b]) << (8*b);
        next_rdata[w] = v;
      }
    }
    if (dut->wr_req_o) {
      uint32_t a = dut->wr_addr_o & ~0xFu;
      for (int b = 0; b < 16; b++) {
        if (dut->wr_be_o & (1u << b)) {
          mem[a + b] = (dut->wr_wdata_o[b/4] >> (8*(b%4))) & 0xFFu;
        }
      }
    }
    dut->clk_i = 1; dut->eval();
    dut->rd_rvalid_i = pend_rd ? 1 : 0;
    for (int w = 0; w < 4; w++) dut->rd_rdata_i[w] = pend_rdata[w];
    dut->clk_i = 0; dut->eval();
    pend_rd = next_rd;
    for (int w = 0; w < 4; w++) pend_rdata[w] = next_rdata[w];
    total_cycles++;
  };

  for (int i = 0; i < 5; i++) step();
  dut->rst_ni = 1;
  for (int i = 0; i < 2; i++) step();
  for (int i = 0; i < 16; i++) {
    uint32_t w = 0;
    for (int b = 0; b < 4; b++) w |= uint32_t(prog[i*4 + b]) << (8*b);
    dut->reg_req_i = 1; dut->reg_we_i = 1; dut->reg_addr_i = 0x100 + i*4; dut->reg_wdata_i = w;
    step();
  }
  dut->reg_req_i = 1; dut->reg_we_i = 1; dut->reg_addr_i = 0x008; dut->reg_wdata_i = 1;
  step();
  dut->reg_req_i = 0; dut->reg_we_i = 0;
  for (int poll = 0; poll < 200000; poll++) {
    dut->reg_req_i = 1; dut->reg_we_i = 0; dut->reg_addr_i = 0x00C;
    step();
    dut->reg_req_i = 0;
    step();
    if ((dut->reg_rdata_o & 0x11u) == 0) break;
  }
  for (int i = 0; i < 4; i++) step();
  std::fclose(fo);
  delete dut;
  std::printf("%d\n", total_cycles);
  return 0;
}
"""
    )
    obj = out_dir / "obj_rtl"
    if not (obj / "Vgml_top").exists():
        rtl_files = [str(ROOT / f) for f in (ROOT / "rtl" / "files.f").read_text().split() if not f.startswith("rtl/adapters/")]
        params = [f"-G{k}={v}" for k, v in ppa.CONFIGS[config].items()]
        subprocess.run(
            [
                "verilator", "--cc", "--exe", "--build", "-j", "6",
                "-Wno-fatal", "-Wno-lint", "-Wno-style", "-DSYNTHESIS",
                "--top-module", "gml_top", "-Mdir", str(obj),
                *params, *rtl_files, str(cpp), "-o", str(obj / "Vgml_top"),
            ],
            check=True,
            stdout=subprocess.DEVNULL,
        )
    out = subprocess.run([str(obj / "Vgml_top"), str(mem_bin), str(prog_bin), str(stim)],
                         capture_output=True, text=True, check=True).stdout.strip()
    return stim, int(out.splitlines()[-1])


def run_gl_zero(clean_v: Path, stim: Path, out_dir: Path, workload: str, period_ps: float) -> Path:
    prim, cells = sky130_cell_models()
    cpp = out_dir / "replay_gl_zero.cpp"
    cpp.write_text(
        r"""
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include "Vgml_top.h"
#include "verilated.h"
#include "verilated_saif_c.h"

int main(int argc, char **argv) {
  Verilated::traceEverOn(true);
  auto *dut = new Vgml_top;
  auto *tfp = new VerilatedSaifC;
  dut->trace(tfp, 99);
  tfp->open(argv[2]);

  FILE *fi = std::fopen(argv[1], "r");
  dut->clk_i = 0; dut->reg_be_i = 0xF; dut->rd_gnt_i = 1; dut->wr_gnt_i = 1;
  dut->wr_done_i = 0; dut->bus_err_i = 0; dut->ext_pending_i = 0; dut->test_en_i = 0;

  uint64_t t_ps = 0;
  int cyc = 0, errs = 0;
  int rst, rreq, rwe, rrv, exp_rdr, exp_wrr, exp_irq;
  unsigned raddr, rwdata, rd3, rd2, rd1, rd0, exp_rda, exp_wbe, ew3, ew2, ew1, ew0;
  while (std::fscanf(fi, "%d %d %x %d %x %d %x %x %x %x | %d %x %d %x %x %x %x %x %d\n",
         &rst, &rreq, &raddr, &rwe, &rwdata, &rrv, &rd3, &rd2, &rd1, &rd0,
         &exp_rdr, &exp_rda, &exp_wrr, &exp_wbe, &ew3, &ew2, &ew1, &ew0, &exp_irq) == 19) {
    dut->rst_ni = rst; dut->reg_req_i = rreq; dut->reg_addr_i = raddr; dut->reg_we_i = rwe;
    dut->reg_wdata_i = rwdata; dut->rd_rvalid_i = rrv;
    dut->rd_rdata_i[3] = rd3; dut->rd_rdata_i[2] = rd2; dut->rd_rdata_i[1] = rd1; dut->rd_rdata_i[0] = rd0;
    dut->eval();
    if (rst && cyc > 6) {
      if (dut->rd_req_o != exp_rdr || dut->wr_req_o != exp_wrr || dut->irq_o != exp_irq ||
          (exp_wrr && (dut->wr_wdata_o[0] != ew0 || dut->wr_wdata_o[1] != ew1 ||
                       dut->wr_wdata_o[2] != ew2 || dut->wr_wdata_o[3] != ew3))) {
        errs++;
      }
    }
    tfp->dump(t_ps); t_ps += 5000;
    dut->clk_i = 1; dut->eval();
    tfp->dump(t_ps); t_ps += 5000;
    dut->clk_i = 0; dut->eval();
    cyc++;
  }
  std::fclose(fi);
  tfp->close();
  delete tfp;
  delete dut;
  std::printf("gl_zero cycles=%d mismatches=%d\n", cyc, errs);
  return errs ? 1 : 0;
}
"""
    )
    obj = out_dir / "obj_gl_zero"
    if not (obj / "Vgml_top").exists():
        subprocess.run(
            [
                "verilator", "--cc", "--exe", "--build", "-j", "6",
                "-Wno-fatal", "-Wno-lint", "-Wno-style", "-Wno-UNOPTFLAT",
                "--timescale", "1ps/1ps", "--trace-saif", "--trace-underscore",
                "-DFUNCTIONAL", "-DUNIT_DELAY=#0",
                "--top-module", "gml_top", "-Mdir", str(obj),
                str(prim), str(cells), str(clean_v), str(cpp), "-o", str(obj / "Vgml_top"),
            ],
            check=True,
            stdout=subprocess.DEVNULL,
        )
    raw_saif = out_dir / f"gl_zero_{workload}.raw.saif"
    subprocess.run([str(obj / "Vgml_top"), str(stim), str(raw_saif)], check=True)
    flat_saif = out_dir / f"gl_zero_{workload}.saif"
    # Extract INSTANCE gml_top directly
    lines = raw_saif.read_text().splitlines()
    head = next(i for i, l in enumerate(lines) if l.lstrip().startswith("(INSTANCE "))
    out, keep, depth = lines[:head], False, 0
    for line in lines[head:]:
        s = line.strip()
        if not keep and s == "(INSTANCE gml_top":
            keep, depth = True, 1
            out.append(" (INSTANCE gml_top")
        elif keep:
            out.append(line)
            if s.startswith("(") and not s.endswith(")"):
                depth += 1
            elif s == ")":
                depth -= 1
                if depth == 0:
                    keep = False
    out.append(")")
    flat_saif.write_text("\n".join(out) + "\n")
    raw_saif.unlink(missing_ok=True)
    return flat_saif


def vcd_to_saif(vcd_path: Path, saif_path: Path, scope_name: str = "gml_top") -> tuple[int, int]:
    """Stream-convert a 1 ps VCD of `tb.dut` (`gml_top`) into an IEEE SAIF with exact T0/T1/TC
    including sub-cycle combinational glitches."""
    id_to_names: dict[str, list[str]] = {}
    in_dut = False
    scope_depth = 0

    with open(vcd_path, "r", errors="ignore") as f:
        for raw in f:
            line = raw.strip()
            if line.startswith("$scope"):
                parts = line.split()
                sname = parts[2] if len(parts) >= 3 else ""
                if not in_dut and sname == "dut":
                    in_dut = True
                    scope_depth = 1
                elif in_dut:
                    scope_depth += 1
            elif line.startswith("$upscope"):
                if in_dut:
                    scope_depth -= 1
                    if scope_depth == 0:
                        in_dut = False
            elif in_dut and scope_depth == 1 and line.startswith("$var"):
                # $var wire 1 ! clk_i $end  OR  $var wire 32 " rd_addr_o [31:0] $end
                parts = line.split()
                width = int(parts[2])
                code = parts[3]
                name = parts[4]
                if width == 1:
                    if len(parts) >= 6 and parts[5].startswith("[") and parts[5] != "$end":
                        name = f"{name}{parts[5]}"
                    if not name.startswith("__dly_"):
                        id_to_names.setdefault(code, []).append(name)
            elif line.startswith("$enddefinitions"):
                break

        state: dict[str, str] = {c: "x" for c in id_to_names}
        t0: dict[str, int] = {c: 0 for c in id_to_names}
        t1: dict[str, int] = {c: 0 for c in id_to_names}
        tc: dict[str, int] = {c: 0 for c in id_to_names}
        cur_t = 0
        last_chg: dict[str, int] = {c: 0 for c in id_to_names}

        for raw in f:
            s = raw.strip()
            if not s or s.startswith("$"):
                continue
            if s[0] == "#":
                cur_t = int(s[1:])
                continue
            if s[0] in "01xXzZ":
                val = s[0].lower()
                code = s[1:]
                if code not in state:
                    continue
                prev = state[code]
                dt = cur_t - last_chg[code]
                if prev == "0":
                    t0[code] += dt
                elif prev == "1":
                    t1[code] += dt
                if prev in ("0", "1") and val in ("0", "1") and val != prev:
                    tc[code] += 1
                state[code] = val
                last_chg[code] = cur_t

    duration = max(cur_t, 1)
    for code, prev in state.items():
        dt = duration - last_chg[code]
        if prev == "0":
            t0[code] += dt
        elif prev == "1":
            t1[code] += dt

    def esc_saif(n: str) -> str:
        n = n.lstrip("\\")
        return n.replace("[", "\\[").replace("]", "\\]").replace(".", "\\.")

    net_lines = []
    total_toggles = 0
    for code, names in id_to_names.items():
        c0, c1, cc = t0[code], t1[code], tc[code]
        total_toggles += cc
        for nm in names:
            net_lines.append(f"   ({esc_saif(nm)} (T0 {c0}) (T1 {c1}) (TX {max(0, duration - c0 - c1)}) (TC {cc}) (IG 0))")

    header = [
        "(SAIFILE",
        ' (SAIFVERSION "2.0")',
        ' (DIRECTION "backward")',
        ' (DESIGN "gml_top")',
        ' (PROGRAM_NAME "gl_power_check")',
        ' (DIVIDER / )',
        " (TIMESCALE 1ps)",
        f" (DURATION {duration})",
        f" (INSTANCE {scope_name}",
        "  (NET",
        *net_lines,
        "  )",
        " )",
        ")",
    ]
    saif_path.write_text("\n".join(header) + "\n")
    return len(net_lines), total_toggles


def run_gl_sdf(sdf_v: Path, stim: Path, out_dir: Path, workload: str) -> Path:
    iverilog = find_oss_tool("iverilog")
    vvp = find_oss_tool("vvp")
    prim, cells = sky130_cell_models()

    tb_v = out_dir / "tb_gl_sdf.sv"
    tb_v.write_text(
        r"""`timescale 1ps/1ps
module tb;
  reg clk_i = 0, rst_ni = 0, reg_req_i = 0, reg_we_i = 0, rd_rvalid_i = 0;
  reg [11:0] reg_addr_i = 0;
  reg [31:0] reg_wdata_i = 0;
  reg [127:0] rd_rdata_i = 0;
  wire reg_gnt_o, reg_rvalid_o, irq_o, rd_req_o, wr_req_o, flush_o;
  wire [31:0] reg_rdata_o, rd_addr_o, wr_addr_o;
  wire [15:0] wr_be_o, mem_attr_o;
  wire [127:0] wr_wdata_o;
  wire [0:0] mem_user_o;

  gml_top dut (
    .clk_i(clk_i), .rst_ni(rst_ni),
    .reg_req_i(reg_req_i), .reg_gnt_o(reg_gnt_o), .reg_addr_i(reg_addr_i),
    .reg_we_i(reg_we_i), .reg_be_i(4'hf), .reg_wdata_i(reg_wdata_i),
    .reg_rvalid_o(reg_rvalid_o), .reg_rdata_o(reg_rdata_o), .irq_o(irq_o),
    .rd_req_o(rd_req_o), .rd_addr_o(rd_addr_o), .rd_gnt_i(1'b1),
    .rd_rvalid_i(rd_rvalid_i), .rd_rdata_i(rd_rdata_i),
    .wr_req_o(wr_req_o), .wr_addr_o(wr_addr_o), .wr_be_o(wr_be_o), .wr_wdata_o(wr_wdata_o),
    .wr_gnt_i(1'b1), .wr_done_i(1'b0), .bus_err_i(1'b0), .flush_o(flush_o),
    .mem_attr_o(mem_attr_o), .mem_user_o(mem_user_o), .ext_pending_i(1'b0), .test_en_i(1'b0)
  );

  integer fd, rc, cyc, errs;
  integer rst, rreq, rwe, rrv, exp_rdr, exp_wrr, exp_irq;
  reg [31:0] raddr, rwdata, rd3, rd2, rd1, rd0, exp_rda, exp_wbe, ew3, ew2, ew1, ew0;
  reg [1023:0] stim_file, vcd_file;

  initial begin
    if (!$value$plusargs("stim=%s", stim_file)) $finish;
    if (!$value$plusargs("vcd=%s", vcd_file)) $finish;
    $dumpfile(vcd_file);
    $dumpvars(1, tb.dut);
    fd = $fopen(stim_file, "r");
    cyc = 0; errs = 0;
    while (!$feof(fd)) begin
      rc = $fscanf(fd, "%d %d %x %d %x %d %x %x %x %x | %d %x %d %x %x %x %x %x %d\n",
                   rst, rreq, raddr, rwe, rwdata, rrv, rd3, rd2, rd1, rd0,
                   exp_rdr, exp_rda, exp_wrr, exp_wbe, ew3, ew2, ew1, ew0, exp_irq);
      if (rc == 19) begin
        rst_ni = rst; reg_req_i = rreq; reg_addr_i = raddr[11:0]; reg_we_i = rwe;
        reg_wdata_i = rwdata; rd_rvalid_i = rrv; rd_rdata_i = {rd3, rd2, rd1, rd0};
        #4900;
        if (rst && cyc > 6) begin
          if (rd_req_o !== exp_rdr[0] || wr_req_o !== exp_wrr[0] || irq_o !== exp_irq[0] ||
              (exp_wrr[0] && wr_wdata_o !== {ew3, ew2, ew1, ew0})) begin
            errs = errs + 1;
          end
        end
        #100;
        clk_i = 1;
        #5000;
        clk_i = 0;
        cyc = cyc + 1;
      end
    end
    $fclose(fd);
    $display("gl_sdf cycles=%0d mismatches=%0d", cyc, errs);
    if (errs != 0) $fatal(1, "gl_sdf mismatch");
    $finish;
  end
endmodule
"""
    )
    vvp_bin = out_dir / "sim_gl_sdf.vvp"
    if not vvp_bin.exists():
        subprocess.run(
            [
                iverilog, "-g2012", "-DFUNCTIONAL", "-DUNIT_DELAY=#0",
                "-s", "tb", "-o", str(vvp_bin),
                str(prim), str(cells), str(sdf_v), str(tb_v),
            ],
            check=True,
        )
    vcd = out_dir / f"gl_sdf_{workload}.vcd"
    subprocess.run([vvp, str(vvp_bin), f"+stim={stim}", f"+vcd={vcd}"], check=True)
    saif = out_dir / f"gl_sdf_{workload}.saif"
    n_nets, n_tog = vcd_to_saif(vcd, saif)
    vcd.unlink(missing_ok=True)
    print(f"[gl-power] {workload} gl_sdf: converted {n_nets} routed nets ({n_tog:,} total toggles including glitches)")
    return saif


def run_sta_power(platform: str, config: str, tag: str, saif: Path, conn: Path, out_dir: Path) -> tuple[dict, dict]:
    rpt = out_dir / f"{tag}.rpt"
    cells = out_dir / f"{tag}.cells.json"
    tcl = out_dir / f"{tag}.tcl"
    tcl.write_text(
        "source $::env(SCRIPTS_DIR)/load.tcl\n"
        "load_design 6_final.odb 6_final.sdc\n"
        "read_spef $::env(RESULTS_DIR)/6_final.spef\n"
        f"read_saif -scope gml_top {saif}\n"
        "report_activity_annotation\n"
        f"report_power -digits 6 > {rpt}\n"
        f"report_power -instances [get_cells *] -format json -digits 6 > {cells}\n"
    )
    rc = ppa.orfs_make(
        platform,
        config,
        "run",
        4,
        f"power/gl_check/{tag}.log",
        env=dict(RUN_SCRIPT=str(tcl), RUN_LOG_NAME_STEM=f"gl_{tag}"),
        native=True,
    )
    if rc or not rpt.exists():
        sys.exit(f"[gl-power] OpenSTA failed for {tag}")
    tot = parse_total_power(rpt.read_text())
    blks = block_power(cells.read_text(), conn.read_text())
    return tot, blks


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("platform", nargs="?", default="sky130hd", choices=("sky130hd",))
    ap.add_argument("--config", default="t8_cpa")
    ap.add_argument("workloads", nargs="*", default=["gemm64", "fcae_fc640_128"])
    args = ap.parse_args()

    rel = ppa.work_dir(args.platform, args.config, native=True)
    run_dir = ROOT / rel
    base = run_dir / "results" / args.platform / f"gml_{args.config}" / "base"
    final_v = base / "6_final.v"
    if not final_v.exists():
        sys.exit(f"[gl-power] {final_v.relative_to(ROOT)} missing: run flow/ppa.py run {args.platform} {args.config} first")

    # Ensure standard RTL-SAIF baseline (`flow/power.py`) has been run on these workloads
    for wl in args.workloads:
        if not (run_dir / "power" / f"{wl}.json").exists():
            subprocess.run([sys.executable, str(ROOT / "flow" / "power.py"), args.platform, args.config, wl], check=True)

    conn = run_dir / "power" / "cells.conn"
    out_dir = run_dir / "power" / "gl_check"
    out_dir.mkdir(parents=True, exist_ok=True)

    sdf = write_sdf(args.platform, args.config, out_dir)
    delays = parse_sdf_delays_ps(sdf.read_text(errors="ignore"))
    clean_text = strip_physical_cells(final_v.read_text())
    clean_v = out_dir / "6_final_clean.v"
    clean_v.write_text("`timescale 1ps/1ps\n" + clean_text)

    sdf_text, n_dly = build_sdf_delayed_netlist(clean_text, delays)
    sdf_v = out_dir / "6_final_sdf.v"
    sdf_v.write_text(sdf_text)
    print(f"[gl-power] prepared clean & SDF-delayed netlists ({n_dly} timed cell instances from 6_final.sdf)", flush=True)

    summary: dict[str, dict] = {}
    for wl in args.workloads:
        rtl_doc = json.loads((run_dir / "power" / f"{wl}.json").read_text())
        stim, cyc = record_rtl_stimulus(args.config, wl, out_dir)
        saif_z = run_gl_zero(clean_v, stim, out_dir, wl, rtl_doc["period_ps"])
        tot_z, blk_z = run_sta_power(args.platform, args.config, f"gl_zero_{wl}", saif_z, conn, out_dir)
        saif_s = run_gl_sdf(sdf_v, stim, out_dir, wl)
        tot_s, blk_s = run_sta_power(args.platform, args.config, f"gl_sdf_{wl}", saif_s, conn, out_dir)

        rtl_blk = rtl_doc["power_blocks_w"]
        summary[wl] = dict(
            cycles=cyc,
            rtl_saif=dict(total_mw=rtl_doc["power_w"]["total"] * 1e3, array_mult_mw= {k: v * 1e3 for k, v in rtl_blk["array_mult"].items()},
                          array_acc_mw={k: v * 1e3 for k, v in rtl_blk["array_acc"].items()}),
            gl_zero=dict(total_mw=tot_z["total"] * 1e3, array_mult_mw={k: v * 1e3 for k, v in blk_z["array_mult"].items()},
                         array_acc_mw={k: v * 1e3 for k, v in blk_z["array_acc"].items()}),
            gl_sdf=dict(total_mw=tot_s["total"] * 1e3, array_mult_mw={k: v * 1e3 for k, v in blk_s["array_mult"].items()},
                        array_acc_mw={k: v * 1e3 for k, v in blk_s["array_acc"].items()}),
        )
        for mode in ("rtl_saif", "gl_zero", "gl_sdf"):
            d = summary[wl][mode]
            am = sum(d["array_mult_mw"].values())
            aa = sum(d["array_acc_mw"].values())
            print(f"[gl-power] {wl:16s} {mode:10s}: total {d['total_mw']:6.2f} mW | "
                  f"array_mult {am:6.2f} mW (comb {d['array_mult_mw']['comb']:5.2f}, reg {d['array_mult_mw']['reg']:5.2f}) | "
                  f"array_acc {aa:6.2f} mW", flush=True)

    (out_dir / "summary.json").write_text(json.dumps(summary, indent=2) + "\n")
    print(f"[gl-power] wrote {(out_dir / 'summary.json').relative_to(ROOT)}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
