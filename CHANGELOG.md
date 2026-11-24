<!-- SPDX-FileCopyrightText: 2026 Harishankar Narayanan -->
<!-- SPDX-License-Identifier: Apache-2.0 -->

# Changelog

All notable changes to the Gemmlet project. This format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/); the project uses
[Semantic Versioning](https://semver.org/).

## [Unreleased]

## [v0.1.0] — 2026-11-24

Initial open-source release of **Gemmlet**, a compact, Chisel-free int8/W4A8 outer-product matrix
coprocessor in parameterized SystemVerilog for RISC-V SoCs.

### Added

- **Parameterized SystemVerilog RTL core (`rtl/core/gml_top.sv`):**
  - `T × T` int8/uint8 outer-product engine (`T = 4, 8, 16, 32`; default `T = 8` with 64 9×9
    multipliers and 128-bit OBI-style memory ports), double-banked `T × T` int32 accumulator tile
    (`SC`) with selectable plain carry-propagate (`ACC_CPA`, default) or carry-save (`ACC_CSA`)
    accumulation and lazy per-quadrant bank clearing.
  - Variable-arity accumulate cells (`r × c × d = T²`) folding idle multiplier quadrants onto extra
    `k` steps on edge and corner tiles with fixed wiring and no crossbar, 2-beat `VOUTER_MAC`,
    2-level zero-overhead hardware loops (`LOOP_T`, `LOOP_K`), autonomous **10-byte GEMM kernel**,
    column-major tile walk (`MODE[8]`), 4-bit B weight unpacking (`MODE[11]`, W4A8), optional
    on-chip panel replay buffer (`PANEL_BYTES`), selectable 1- or 2-stage MAC pipeline (`MAC_PIPE`),
    two-level integrated clock gating (`gml_cg` / `gml_icg`), and hardware capability discovery
    (`ID = 0x474D_0001`, `HW_CONFIG`, `HW_CONFIG2`, `STATUS.PENDING`, `PERF_*` counters).
  - **Output quantization paths:** shift-and-clamp int8 output (`MODE[2]`, `MODE[7:3]`) and an
    optional 5-stage TFLite-exact per-channel int8 requantization epilogue (`EPI_LANES`, `MODE[9]`,
    `CFG` 8 `EPI_BASE`, `CFG` 9 `EPI_OUT`) supporting both TFLite double rounding and
    `TFLITE_SINGLE_ROUNDING` (`MODE[10]`).
- **Standard SoC & CPU bus adapters (`rtl/adapters/`):**
  - `gml_axil_regs` (AXI4-Lite slave with optional `CHECK_PROT`), `gml_axi_mem` (AXI4 memory master
    with single-beat INCR, cache-line read burst buffer `BURST_BEATS`, and multi-ID out-of-order
    read/write slots `WR_IDS` / `LINES`), `gml_xif_regs` (commit-gated OpenHW CV-X-IF `gml.wr` /
    `gml.rd` coprocessor adapter), and top wrappers `gml_top_axil`, `gml_top_axi`, `gml_top_xif`
    (with `GML_NO_PORT_DEFAULTS` support for strict SystemVerilog toolchains).
- **Cycle-exact Python reference model (`model/gemmlet/`):**
  - Executes real instruction bytes bit-exact against numpy and TFLite reference kernels, enforces
    hardware arity and alignment/deadlock error rules, and exports golden vectors and cycle traces
    (`python3 -m gemmlet.vectors`).
- **Freestanding C99 driver (`sw/gml.h`, `sw/gml.c`, `libgml.a`):**
  - Zero-allocation, libc-free driver providing dynamic capability probing (`gml_probe`), A/B/int4
    panel packing and fused NHWC `im2col` (`gml_pack_a_conv`), input zero-point folding, epilogue
    table packing, memory barriers and cache-maintenance hooks, and one-call int32 GEMM and
    TFLite-quantized int8/W4A8 layer APIs (memory-mapped or `-DGML_XIF`).
- **Verification & formal proofs (`verif/`):**
  - **3,603 cocotb + Verilator differential regression cases across 50 configurations** (including
    seeded random program fuzzing, random OBI back-pressure, multi-ID out-of-order AXI, CV-X-IF, and
    real MLPerf Tiny layers), standalone `$readmemh` golden-vector and multiplier partial-product
    unit tests, and Verilator line/toggle coverage (`make rtl-coverage`).
  - **SymbiYosys formal verification (`make formal`, `make formal-nightly`):** unbounded proofs for
    clock-gating equivalence (`gml_cg.sby`), ring FIFOs (`gml_fifo.sby`), lazy accumulator clear
    (`gml_mac_array.sby`), AXI4-Lite / AXI4 / CV-X-IF adapters, combinational equivalence of the
    epilogue lane against TFLite in both roundings (`gml_requant.sby`), and `T = 4` core invariants
    (`gml_core.sby`).
- **Benchmarks, SoC & FPGA validation (`bench/`, `fpga/`):**
  - Cycle-model architecture benchmarks and tile-size DSE (`bench/model/results.md`,
    `bench/model/dse.md`), end-to-end int8 MLPerf Tiny DS-CNN and ResNet-8 inference bit-exact against
    TFLite (`bench/e2e/`), Apple AMX (M2 Pro) outer-product silicon reference (`bench/amx/`),
    Chipyard Rocket SoC integration (`GemmletRocketConfig`, `bench/chipyard/gemmlet/`) and UC Berkeley
    Gemmini comparison harness (`bench/chipyard/gemmini/`), ECP5 synthesis resource flow (`fpga/ecp5/`),
    and Sipeed Tang Nano 20K (GW2AR-18) hardware validation over block RAM and SDRAM
    (`fpga/tangnano20k/`).
- **Physical design & interactive 3D explorer (`flow/`, `ui/`, `docs/`):**
  - Reproducible OpenROAD-flow-scripts (`ORFS`) synthesis, place-and-route, and post-route
    activity-based power flow with locked records (`flow/records/`, `flow/LAYOUT_LOCK.json`) on
    **ASAP7 (7 nm, 1 GHz)** and **sky130hd (130 nm, 100 MHz)**, complete specification and SoC
    integration documentation (`docs/`), and a browser-based RTL schematic, cycle dataflow, and
    1:1 WebGL 2.0 3D routed silicon explorer (`ui/`).

[Unreleased]: https://github.com/codetiger/Gemmlet/compare/v0.1.0...HEAD
[v0.1.0]: https://github.com/codetiger/Gemmlet/releases/tag/v0.1.0
