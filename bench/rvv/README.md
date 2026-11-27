<!-- SPDX-FileCopyrightText: 2026 Harishankar Narayanan -->
<!-- SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary -->
# Same-flow RVV 1.0 baseline (`Vicuna` `Zve32x`)

Apples-to-apples synthesis, place-and-route, and activity-based workload energy comparison of an
open-source RISC-V Vector 1.0 (`Zve32x`) coprocessor against Gemmlet (`gml_top` `t8_cpa`) and
Gemmini (`bench/chipyard/gemmini/`) on the exact same native OpenROAD-flow-scripts commit
(`d0e5b3c13`), `sky130hd` PDK, floorplan utilization (`55%`), random seeds, NAND2 gate equivalent,
and OpenRAM `sky130_sram_1rw1r_128x256_8` 128-bit SRAM model. Like Gemmini (`80 MHz`, `81.9 MHz`
Fmax), `vicuna_engine` (`347.6 kGE`) cannot close `100 MHz` on `sky130hd` and is recorded at a
clock it closes cleanly (`14 ns = 71.4 MHz`, `+454 ps` setup slack, `73.8 MHz` Fmax, `0` DRC).

## Design and boundary (`vicuna_engine`)

- **RTL:** [TU Wien Vicuna](https://github.com/vproc/vicuna) (`vproc_core`, commit `debfb03a7`,
  `Apache-2.0 WITH SHL-2.1`), wrapped with zero added logic in `vsrc/vicuna_engine.sv` so top-level
  ports are standard flat signals rather than SystemVerilog interfaces.
- **Configuration (`engine.py` -> `build/rvv/vproc_config.sv`):** Vicuna's dual-pipeline 128-bit
  memory-port configuration (`VREG_W = 256` bits = 1 KiB VRF, `VMEM_W = 128` bits — matching
  Gemmlet `T = 8`'s exact 128-bit SRAM port width):
  - **Pipeline 0 (128-bit):** `VLSU | VALU | VELEM` (128-bit unit-stride vector loads/stores and
    128-bit vector ALU).
  - **Pipeline 1 (128-bit):** `VMUL | VSLD` (`16` `17×17` multiplier blocks: `16` int8 MACs/cycle
    at `SEW = 8`, `8` widening int8→int16 MACs/cycle, or `4` widening int16→int32 MACs/cycle).
- **Boundary:** Like `gml_top` (`t8_cpa`) and `Gemmini` (`engine.py`), the scalar host core
  (`CV32E40X`) and the external SRAM sit outside the placed-and-routed engine. Vector SRAM traffic
  (`vmem_reads` + `vmem_writes` on the 128-bit `xif_mem` port) is accounted separately with the
  same `sky130_sram_1rw1r_128x256_8` Liberty energy model in the `Engine + SRAM` table of
  `flow/results.md`.

## Workload and activity capture

`sw/rvv_gemm_test.c` runs an idiomatic RVV 1.0 `64 × 64 × 64` uniform random `int8 × int8 -> int32`
GEMM (`seed = 1`) on `CV32E40X + vicuna_engine` (`vsrc/vicuna_soc.sv`):
- Holds an `8 × 16` `int32` tile of `C` (`v0..v15`, `16` vector registers at `VLEN = 256`) across
  the full `K = 64` inner loop (`VL = 16`), streaming 16-byte `B` slices via `vle8.v` (`1` 128-bit
  read per 8 rows) into `8 × vwmul.vx` (`int8 × int8 -> int16`, 8 products/cycle on Pipeline 1) and
  `8 × vwadd.wv` (`int32 += int16`, 4 widening adds/cycle on Pipeline 0), then checks all `4,096`
  `int32` outputs bit-for-bit against `numpy` (`140,292` core cycles, `2,048` vector reads, `1,024`
  vector writes).
- Windowed SAIF (`VerilatedSaifC`) is captured strictly across the `64 × 64 × 64` GEMM execution
  window (`MMIO_WINDOW`) on `vicuna_soc.u_vicuna`.

## Reproduction

```bash
SAIF=1 bash bench/rvv/run.sh                                      # build & verify 64x64x64 GEMM + dump SAIF
python3 bench/rvv/ppa_rvv.py sky130hd --period 14                 # native ORFS synth -> finish (vicuna128_p14)
python3 bench/rvv/power_rvv.py sky130hd --run vicuna128_p14       # OpenSTA SPEF + SAIF + register power
python3 bench/rvv/collect_rvv.py sky130hd --run vicuna128_p14     # write records/sky130hd.json & flow/results.md
```
