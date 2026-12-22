<!-- SPDX-FileCopyrightText: 2026 Harishankar Narayanan -->
<!-- SPDX-License-Identifier: Apache-2.0 -->

# Changelog

All notable changes to Gemmlet are documented in this file.
The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project adheres to [Semantic Versioning](https://semver.org/).

## [v1.0.0] - 2026-12-22

Initial public release of the Gemmlet int8/W4A8 matrix-multiply coprocessor.

### Highlights

- **Parameterized SystemVerilog RTL (`rtl/`):** Dependency-free, Yosys- and Verilator-clean outer-product matrix core (`gml_top`) supporting `T ∈ {4, 8, 16, 32}`, `K_DEPTH ∈ {1, 2}`, `MAC_PIPE ∈ {1, 2, 3}`, single- or double-banked int32 accumulators (`BANKS ∈ {1, 2}`), variable-arity edge-tile quadrant folding, optional `1RW` panel replay buffer (`PANEL_BYTES`), in-core `C += A × B` (`OP_LOAD_C`), 4-bit weights (`W4A8`, `MODE[11]`), zero-repack layer chaining (`MODE[12]`), and bit-exact TFLite per-channel int8 requantization (`MODE[9]`/`MODE[10]`, single and double rounding).
- **Bus & CPU adapters (`rtl/adapters/`):** Ready-to-integrate tops for native SRAM (`gml_top`), AXI4-Lite (`gml_top_axil`), APB3/APB4 (`gml_top_apb`), unified OBI v1.x (`gml_top_obi`), full AXI4 with bursts/multi-ID/narrow-bus/64-bit addressing/IOMMU sidebands (`gml_top_axi`), CORE-V-XIF v1.0 (`gml_top_xif`, co-simulated on CV32E40X and CVA6), and RoCC (`gml_top_rocc`, validated on Chipyard Rocket).
- **Standard IP packaging (`hw/`, `gemmlet.core`, `Bender.yml`):** SystemRDL 2.0, CMSIS-SVD, IEEE 1685-2014 IP-XACT, DeviceTree bindings, FuseSoC, and Bender manifests.
- **Freestanding C99 driver (`sw/`):** Zero-allocation bare-metal driver (`gml.h`, `gml.c`) with host panel packing, fused NHWC im2col, bounded-SRAM K-tiling, depthwise convolution offload, `Zicbom` cache maintenance, interrupt-driven `wfi` wakeup, and drop-in CBLAS (`gml_blas.h`) and CMSIS-NN / TFLite Micro (`gml_cmsis_nn.h`) shims.
- **Cycle-exact Python model (`model/`):** Bit-exact against numpy and TFLite reference kernels, plus golden-vector export (`gemmlet.vectors`).
- **Verification (`verif/`):** 4,266 cocotb + Verilator differential regression cases across 73 configurations, plus SymbiYosys formal proofs for the FIFOs, clock-gating template, lazy accumulator clear, TFLite requantization lane, all bus/CPU adapters, and the `T = 4` core control invariants.
- **Physical design & hardware validation (`flow/`, `fpga/`, `bench/`, `ui/`):** 27 post-route OpenROAD layouts on `sky130hd` and `ASAP7` (0 DRC, activity-based power) with same-flow Gemmini and Vicuna baselines, end-to-end MLPerf Tiny DS-CNN and ResNet-8 hardware runs on Tang Nano 20K FPGA and Chipyard Rocket, and an interactive browser RTL/cycle/3D-silicon viewer (`ui/`).

[v1.0.0]: https://github.com/codetiger/Gemmlet/releases/tag/v1.0.0
