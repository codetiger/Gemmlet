<!-- SPDX-FileCopyrightText: 2026 Harishankar Narayanan -->
<!-- SPDX-License-Identifier: Apache-2.0 -->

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

The physical-design harness is `engine.py` + `ppa_gemmini.py`, with `power_gemmini.py` and `blocks_gemmini.py` for power and the per-block split. The comparison tables follow once Gemmini has a run at a clock it closes (it misses sky130hd's 10 ns by 16.5 ns, in the accumulator scale unit) and `gml_top_axi` (`flow/ppa.py` configuration `t8_axi`) has its run for the bus-to-bus boundary.

## Run on the SoC (Nov 21, 2026)

`bench/chipyard/gemmini/run.sh`: 64³ GEMM on `Gemmini8x8RocketConfig`, **5,472 cycles (74.8% of 64 MACs/cycle)** from the first Gemmini instruction to the fence after the last, bit-exact. Gemmini's `leanConfig` (the one Chipyard's `LeanGemminiRocketConfig` uses) has no full-width accumulator read (`acc_read_full_width = false`; its own `tiled_matmul_ws_full_C` test returns zeros), so C is int8: the accumulator times Gemmini's output scale (2⁻¹⁰ here, exact in float32), rounded half to even and clamped, checked against that function of numpy's int32 product. Gemmlet on the same SoC writes int32 C (`bench/chipyard/gemmlet`, 5,787 cycles), four times the output bytes, so the two numbers are not yet a like-for-like comparison.

**Switching activity** (`SAIF=1`, for the power comparison): `gemmini_gemm_core.saif` (the Gemmini instance, 214,991 nets) and `gemmini_gemm.saif` (the whole SoC).
- Chipyard 1.15.0's Verilator (5.022) has no SAIF output, so the debug simulator is built with Verilator 5.054, the version `flow/activity.py` uses for Gemmlet (built once into the Docker volume).
- Verilator's SAIF counts from time 0 and ignores the harness's `+dump-start` (`$dumpon`), so the program runs twice more, built to exit right after the GEMM's fence and right before its first instruction (each differs from the checked build in one data word), and `saif_diff.py` subtracts the two.
- The two runs exit from different points, so the window also holds the difference of their exit sequences: 5,725 core cycles against the GEMM's 5,472 (4.6% longer). Gemmini is idle in both, so its toggle counts subtract exactly (2 of 214,991 nets came out at −1 and were set to 0), but its registers hold other values in the two exits (before and after the GEMM), so the static probabilities (T0/T1) are approximate. An exact window needs the runs to stop at fixed cycles instead of exiting.

