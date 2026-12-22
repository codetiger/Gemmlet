<!-- SPDX-FileCopyrightText: 2026 Harishankar Narayanan -->
<!-- SPDX-License-Identifier: Apache-2.0 -->

# Gemmlet

**A compact, dependency-free int8/W4A8 matrix-multiply (GEMM) coprocessor in SystemVerilog for RISC-V SoCs.**

Gemmlet brings the outer-product tile dataflow of Apple AMX and Arm SME to microcontroller and edge RISC-V SoCs—without Scala/Chisel generators, CPU-coupled scoreboards, or large internal scratchpad SRAMs. Two streaming operand FIFOs (`QA`, `QB`) feed a double-banked `T × T` int32 accumulator tile (`SC`), driven autonomously by a **10-byte hardware-looped program**. On edge and corner tiles, variable-arity accumulate cells fold spare multiplier quadrants onto extra `k` steps with fixed wiring and no crossbar.

<p align="center">
  <img src="docs/figures/gemmlet_architecture.svg" alt="Gemmlet Architecture Block Diagram" width="100%" />
</p>

## Headline Results (`T = 8`, 64 int8 MACs/cycle)

All silicon figures are post-route OpenROAD results with 0 DRC and activity-based power on real quantized MLPerf Tiny tensors and dense GEMMs ([`docs/benchmarks.md`](docs/benchmarks.md), [`flow/results.md`](flow/results.md)):

| Metric | Gemmlet (Lean / Epilogue / AXI) | UC Berkeley Gemmini (`8×8 leanConfig`) | TU Wien Vicuna (RVV 1.0, 128-bit) |
| --- | --- | --- | --- |
| **RTL & interfaces** | Parameterized SV (`T = 4..32`), SRAM/AXI4/OBI/APB/CV-X-IF/RoCC | Chisel/Scala, RoCC + TileLink DMA | SystemVerilog, CV-X-IF + VLSU |
| **On-core storage** | **≈ 6.5 Kbit** arch. state (8,666–10,649 FFs); uses SoC SRAM/bus | **24 KB** internal SRAM + 43,971 FFs | 1 KB VRF + 18,718 FFs |
| **sky130hd cell area** | **0.686 / 0.973 / 1.018 mm²** (183–271 kGE) | 3.946 mm² (1,051 kGE) + 5.78 mm² SRAM | 1.305 mm² (348 kGE) |
| **sky130hd Fmax** | **109.1 / 100.9 / 99.6 MHz** post-route | 33.6 MHz post-route | 73.8 MHz post-route |
| **sky130hd 64³ energy** | **19.8 / 27.0 / 27.9 pJ/MAC** (engine + OpenRAM) | 116.2 pJ/MAC (engine + OpenRAM) | 1,146.2 pJ/MAC (engine + OpenRAM) |
| **ASAP7 (7 nm) real layers** | **0.77–0.88 pJ/MAC (2.27–2.59 TOPS/W)** @ 1,019.8 MHz post-route | — | — |
| **Utilization** | **99.2%** on 64³ GEMM, **96.5%** DS-CNN, **98.7%** ResNet-8 | 74.8% (Chipyard L2, int8 out) | 11.7% (64³ int8→int32) |

<p align="center">
  <img src="docs/figures/gemmlet_silicon_ppa.svg" alt="Placed-and-Routed Silicon Die Floorplans and Post-Route PPA on ASAP7 and Sky130HD" width="100%" />
</p>

## Start Here

Pick the path that matches what you are doing:

| If you are… | Start with | What you get |
| --- | --- | --- |
| **Integrating into a RISC-V SoC** | [`docs/integration.md`](docs/integration.md) · [`rtl/README.md`](rtl/README.md) | 7 ready-to-use tops (`gml_top`, `_axil`, `_apb`, `_obi`, `_axi`, `_xif`, `_rocc`), `SystemRDL` / `SVD` / `IP-XACT` / `DeviceTree` / `FuseSoC` / `Bender` packaging |
| **Writing embedded / ML firmware** | [`sw/README.md`](sw/README.md) | Zero-allocation freestanding C99 driver (`sw/gml.h`), fused im2col, bounded-SRAM K-tiling, `Zicbom` cache ops, drop-in CBLAS and CMSIS-NN / TFLite Micro shims |
| **Evaluating architecture or PPA** | [`docs/specification.md`](docs/specification.md) · [`docs/benchmarks.md`](docs/benchmarks.md) · [`docs/verification.md`](docs/verification.md) | ISA & microarchitecture spec, reproducible OpenROAD PPA, Gemmini/Vicuna/AMX comparisons, 4,266-case cocotb regression & SymbiYosys formal proofs |
| **Exploring on FPGA or in the browser** | [`fpga/README.md`](fpga/README.md) · [`ui/README.md`](ui/README.md) · [`model/README.md`](model/README.md) | Bit-exact MLPerf Tiny DS-CNN & ResNet-8 on Tang Nano 20K FPGA, cycle-exact Python model, and interactive RTL/cycle/3D-silicon viewer |

## Quick Start

Python 3.12+ and a C compiler are enough for the cycle model, C driver, and end-to-end TFLite network tests. RTL simulation and formal proofs also use Verilator 5, Yosys, SymbiYosys, and Yices:

```sh
git clone https://github.com/codetiger/Gemmlet.git && cd Gemmlet
pip install -r requirements.txt

make model-test sw-test e2e-test  # Python model + C driver + TFLite e2e tests (~35 s, no EDA tools)
make -C sw                        # build freestanding C driver (libgml.a)
make rtl-lint rtl-test            # Verilator + Yosys lint and 4,266-case RTL regression
make ui-serve                     # interactive RTL & cycle explorer at http://localhost:8080
```

## Scope and Limitations

- **Integer-only (`int8`/`uint8` × `int8`/`uint8`/`int4`/`uint4` → `int32` or `int8`).** No floating point. Shift-only int8 output (`MODE[2]`) is always included; bit-exact per-channel TFLite requantization (`MODE[9]`/`MODE[10]`) is a synthesis option (`EPI_LANES > 0`).
- **Built for local SRAM (AXI4 burst bridge included for cached buses).** Operand FIFOs hide SRAM read latency with zero loss; over cached Chipyard TileLink L2, `gml_top_axi` reaches 70.8% utilization on 64³ GEMM using 4-beat bursts and multi-ID slots.
- **Pre-packed panels.** `sw/gml.c` provides host packing (`gml_pack_a`, fused im2col `gml_pack_a_conv`, `gml_pack_b`, `gml_pack_b4`). Hardware output chaining (`MODE[12]`) removes repacking between consecutive int8 layers.
- **Dense GEMM & lowered convolutions.** Pooling and residual adds stay on the host; depthwise convolutions can run on-core via `gml_depthwise_run`. Batch-1 GEMV (`M = 1`) is capped at 25% utilization by array geometry and port bandwidth (reached with 4-bit weights `MODE[11]`).
- **Non-coherent memory contract.** `A`, `B`, and `C` must not overlap and must be cache-cleaned/invalidated around runs (`sw/gml.h` provides `Zicbom` and callback hooks). See [`docs/integration.md`](docs/integration.md).

## Repository Layout

| Path | Contents |
| --- | --- |
| [`docs/`](docs/specification.md) | Architecture spec, integration contract, benchmarks summary, verification scope, golden-vector format |
| [`rtl/`](rtl/README.md) | Parameterized SystemVerilog core (`gml_top`) and bus/CPU adapters |
| [`hw/`](hw/) | Standard IP packaging (`SystemRDL`, `SVD`, `IP-XACT`, `DeviceTree`; plus `gemmlet.core`, `Bender.yml`) |
| [`sw/`](sw/README.md) | Freestanding C99 driver, CBLAS and CMSIS-NN / TFLite Micro shims |
| [`model/`](model/README.md) | Cycle-exact Python golden model (`gemmlet`) |
| [`verif/`](verif/README.md) | cocotb + Verilator differential regression (4,266 cases in 73 configurations) and SymbiYosys formal proofs |
| [`flow/`](flow/README.md) | OpenROAD physical design flow, activity-based power, and locked post-route records |
| [`fpga/`](fpga/README.md) | ECP5 synthesis check and Tang Nano 20K FPGA bring-up (end-to-end DS-CNN & ResNet-8) |
| [`bench/`](bench/model/README.md) | Cycle-model DSE, TFLite e2e, Apple AMX, Chipyard Rocket/Gemmini, Vicuna RVV, and CV32E40X/CVA6 co-sim |
| [`ui/`](ui/README.md) | Interactive browser viewer for RTL schematic, cycle dataflow, and 3D silicon layout |

## License

Copyright 2026 Harishankar Narayanan. Hardware (`rtl/`, `verif/`, `flow/`, `fpga/`) is licensed under the [Solderpad Hardware License 2.1](LICENSE.hardware). Everything else is licensed under the [Apache License 2.0](LICENSE). See [`NOTICE`](NOTICE) and [`CITATION.cff`](CITATION.cff) for attribution and citation metadata.
