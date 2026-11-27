<!-- SPDX-FileCopyrightText: 2026 Harishankar Narayanan -->
<!-- SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary -->

# Gemmini baseline

Gemmini (UC Berkeley, a weight-stationary systolic array behind a RoCC interface) at the same peak as Gemmlet T = 8: an 8 × 8 int8 mesh, 64 MACs per cycle, int32 accumulation. It is the first design for the same-flow comparison: same PDK, flow version and workloads as `flow/`.

| File | Purpose |
| --- | --- |
| `Configs.scala` | `Gemmini8x8RocketConfig`: Gemmini's `leanConfig` with `meshRows = meshColumns = 8`, 16 KB scratchpad (4 banks), 8 KB accumulator (2 banks), on a one-core Rocket SoC. |
| `generate.sh` | Elaborates the config with Chipyard and copies the generated SystemVerilog to `build/gemmini/<config>/gen-collateral/` (the accelerator's top module is `Gemmini`). |
| `run.sh` | Simulates the config in Chipyard's Verilator on `gemmini_gemm_test.c`; with `SAIF=1` also the GEMM's switching activity (below). Output in `build/gemmini/<config>/`. |
| `gemmini_gemm_test.c` | The SoC bench's 64³ GEMM (`bench/chipyard/gemmlet/gml_gemm_test.c`: the same A and B) through gemmini-rocc-tests' `tiled_matmul_auto` (weight-stationary), checked against numpy's product (`export_gemm.py`). |
| `sw/rocc-software/src/xcustom.h` | The two RoCC custom-instruction macros gemmini-rocc-tests' headers use, written here from the RoCC encoding: the header they include came from `github.com/ibm/rocc-software`, which no longer exists. |
| `saif_diff.py` | The activity of a time window as the difference of two SAIF files, optionally cut to one instance's subtree. |
| `engine.py` | Gemmini's engine netlist for the same-flow comparison: the modules under `Gemmini`, flattened by Yosys with the scratchpad (`mem_ext`) and accumulator (`mem_0_ext`) banks as black boxes turned into top-level ports. |
| `ppa_gemmini.py`, `orfs/constraint.sdc` | That netlist through the reference ORFS flow with `flow/ppa.py`'s commit, platforms, clock, utilization, threads and seeds (`build/orfs_native/<platform>/gemmini8x8/`; another clock period gets `gemmini8x8_p<period>/`). |
| `power_gemmini.py`, `orfs/power.tcl` | Activity-based power of the routed engine from the GEMM window's SAIF (flattened and scaled to the flow clock as `flow/power.py` does, every register annotated by its cell name), and the SRAM energy of the banks' accesses with `flow/results.py`'s OpenRAM macro. |
| `blocks_gemmini.py` | Cell area and power of the routed engine per functional block (mesh, execute control, accumulator path, scratchpad, DMA, command and loop front end), attributed as `flow/blocks.py` does for `gml_top`. |
| `collect_gemmini.py` | Condenses a finished native Gemmini ORFS + power run into `records/<platform>.json` (verified by `flow/check_lock.py`) and updates the same-flow comparison tables in `flow/results.md`. |

`generate.sh` runs Chipyard (1.15.0, Gemmini at `8c3f992`) in an arm64 Ubuntu container set up by `bench/chipyard/setup.sh`: Chipyard ships conda environments for Linux only, and CIRCT has no Linux arm64 `firtool`, so the x64 `firtool` from Maven Central runs under Docker Desktop's Rosetta emulation. The first run takes about an hour and keeps about 12 GB in the Docker volume `gemmlet-chipyard`.

Gemmini's taped-out `chipConfig` (single-ported accumulator) does not elaborate at this commit (`AccumulatorMem` dereferences an external-memory port that exists only with shared external memory), so the base is `leanConfig`, the one Chipyard's `LeanGemminiRocketConfig` uses.

## The SRAM boundary

Gemmini keeps its operands and partial sums in 24 KB of SRAM inside the accelerator (the generated memories `mem`, `mem_0`, `mem_1`); Gemmlet's operand SRAM is outside `gml_top`, and its int32 accumulator is flops inside the engine. The comparison therefore reports two tables:

- **Engine only:** cell area, Fmax and pJ/MAC of the logic, with Gemmini's memories as black-box macros. The table states where each design keeps its accumulators, because Gemmini's partial sums are in SRAM and Gemmlet's are in flops.
- **Engine + SRAM:** each design's SRAM accesses charged with the same sky130 OpenRAM macro model that `flow/results.md` uses for Gemmlet's operand port (`sky130_sram_1rw1r_128x256_8`, tiled to the needed capacity and width).

The physical-design harness is `engine.py` + `ppa_gemmini.py`, with `power_gemmini.py`, `blocks_gemmini.py` and `collect_gemmini.py` (`records/sky130hd.json`, rendered into `flow/results.md`). Gemmini's accumulator scale unit limits sky130hd timing, so `gemmini8x8_p30` runs at 30 ns (33.3 MHz target, **33.6 MHz** post-route Fmax, +217 ps setup slack, 0 DRC), compared against Gemmlet at 10 ns (100 MHz, RTL `792b073`):

**Engine only (`sky130hd`, 64×64×64 GEMM, ORFS `d0e5b3c13`):**

| Design | Boundary & storage inside engine | Clock / Fmax | Cell area (kGE) | Flops | 64³ cycles (util) | Engine power | Engine pJ/MAC | DRC |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| Gemmlet `t8_cpa` | `gml_top` (native ports, int32 C; 8×8 int32 acc in flops) | 100 / 102.2 MHz | 0.689 mm² (183.5) | 8,646 | 4,236 (96.7%) | 101.39 mW | 16.384 | 0 |
| Gemmlet `t8_epi2` | `gml_top` (native ports, int8 epilogue; acc in flops) | 100 / 100.5 MHz | 0.868 mm² (231.2) | 10,021 | 4,576 (89.5%) | 114.84 mW | 20.047 | 0 |
| Gemmlet `t8_axi` | `gml_top_axi` (AXI4-Lite + AXI4, int8 epilogue; acc in flops) | 100 / 102.8 MHz | 0.875 mm² (233.0) | 10,384 | 4,758 (86.1%) | 113.98 mW | 20.688 | 0 |
| Gemmini `gemmini8x8_p30` | `Gemmini` (RoCC + TileLink DMA, int8 scale; 24 KB SRAM external) | 33.3 / 33.6 MHz | 3.946 mm² (1,051.4) | 43,971 | 5,472 (74.9%) | 153.56 mW | 100.611 | 0 |

**Engine + OpenRAM SRAM (`sky130_sram_1rw1r_128x256_8`, 179.1 pJ/access):**

| Design | SRAM macros (macro area) | Macro accesses (64³) | SRAM pJ/MAC | Engine pJ/MAC | Engine + SRAM pJ/MAC | TOPS/W |
| --- | --- | --- | --- | --- | --- | --- |
| Gemmlet `t8_cpa` (`gemm64`) | 1 operand port slice (0.722 mm²) | 5,120 | 3.504 | 16.384 | 19.889 | 0.101 |
| Gemmlet `t8_epi2` (`gemm64_epi`) | 1 operand port slice (0.722 mm²) | 4,928 | 3.374 | 20.047 | 23.421 | 0.085 |
| Gemmlet `t8_axi` (`gemm64_epi`) | 1 operand port slice (0.722 mm²) | 4,928 | 3.374 | 20.688 | 24.062 | 0.083 |
| Gemmini `gemmini8x8_p30` | 8 spad + acc (5.777 mm²) | 22,528 | 15.600 | 100.611 | 116.212 | 0.017 |

**Per-block breakdown of `gemmini8x8_p30` (`blocks_gemmini.py`):** `frontend` (RoCC reservation station + CISC loop FSMs + im2col) 1.783 mm² (45.2% area, 14,225 flops, 14.8% power), `accumulator` (scale/norm/adders) 0.663 mm² (16.8% area, 6,493 flops, 14.9% power), `dma` + `tlb` 0.518 mm² (13.1% area, 11,255 flops, 12.5% power), `mesh` (the 8×8 systolic array itself) 0.370 mm² (9.4% area, 5,796 flops, 10.9% power), `scratchpad` control 0.167 mm² (4.2% area, 3,563 flops, 3.8% power), `clock_tree` 0.144 mm² (3.7% area, 37.4% power), `execute_ctl` + `counters` + `top_regs` + `io` + `physical` 0.301 mm².

## Run on the SoC (Nov 21, 2026)

`bench/chipyard/gemmini/run.sh`: 64³ GEMM on `Gemmini8x8RocketConfig`, **5,472 cycles (74.8% of 64 MACs/cycle)** from the first Gemmini instruction to the fence after the last, bit-exact. Gemmini's `leanConfig` (the one Chipyard's `LeanGemminiRocketConfig` uses) has no full-width accumulator read (`acc_read_full_width = false`; its own `tiled_matmul_ws_full_C` test returns zeros), so C is int8: the accumulator times Gemmini's output scale (2⁻¹⁰ here, exact in float32), rounded half to even and clamped, checked against that function of numpy's int32 product. Gemmlet on the same SoC writes int32 C (`bench/chipyard/gemmlet`, 5,787 cycles), four times the output bytes, so the two numbers are not yet a like-for-like comparison.

**Switching activity** (`SAIF=1`, for the power comparison): `gemmini_gemm_core.saif` (the Gemmini instance, 214,991 nets) and `gemmini_gemm.saif` (the whole SoC).
- Chipyard 1.15.0's Verilator (5.022) has no SAIF output, so the debug simulator is built with Verilator 5.054, the version `flow/activity.py` uses for Gemmlet (built once into the Docker volume).
- Verilator's SAIF counts from time 0 and ignores the harness's `+dump-start` (`$dumpon`), so the program runs twice more, built to exit right after the GEMM's fence and right before its first instruction (each differs from the checked build in one data word), and `saif_diff.py` subtracts the two.
- The two runs exit from different points, so the window also holds the difference of their exit sequences: 5,725 core cycles against the GEMM's 5,472 (4.6% longer). Gemmini is idle in both, so its toggle counts subtract exactly (2 of 214,991 nets came out at −1 and were set to 0), but its registers hold other values in the two exits (before and after the GEMM), so the static probabilities (T0/T1) are approximate. An exact window needs the runs to stop at fixed cycles instead of exiting.

