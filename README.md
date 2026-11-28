# Gemmlet: Compact SystemVerilog GEMM & Int8 Tensor Core for RISC-V

**Gemmlet** is a lightweight, Chisel-free int8/W4A8 matrix-multiply (GEMM) coprocessor in parameterized SystemVerilog for RISC-V SoCs—designed as a small, drop-in alternative to UC Berkeley's **Gemmini**, inspired by the outer-product tile dataflow of Apple AMX and Arm SME.

Where systolic-array generators require Scala/Chisel toolchains, RoCC CPU coupling, and tens to hundreds of kilobytes of dedicated scratchpad SRAM, Gemmlet strips the matrix engine down to its minimum balanced hardware: two streaming operand FIFOs (`QA`, `QB`) feeding an in-place, double-banked `T × T` int32 accumulator tile (`SC`), driven autonomously by a **10-byte hardware-looped program** (`docs/specification.md`). On edge and corner tiles where half the rows or columns would otherwise sit idle, **variable-arity accumulate cells** (`r × c × d = T²`) fold spare multiplier quadrants onto extra `k` steps in the same cycle, lifting edge-tile utilization from 50% to 67% and corner tiles from 25% to 50% with fixed quadrant wiring and no crossbar (`docs/specification.md` §4).

<p align="center">
  <img src="docs/figures/gemmlet_architecture.svg" alt="Gemmlet Architecture Block Diagram" width="100%" />
</p>

**Status:** v0.3.0. Across **4,328 regression cases in 75 configurations**, the SystemVerilog RTL matches the Python reference model cycle for cycle (in all configurations except the nine AXI burst, narrow-bus, or narrow-OBI modes, whose bus model alters memory timing) and is bit-exact against numpy and TFLite's reference int8 kernels (`bench/e2e/`). Formal proofs (SymbiYosys) verify the FIFOs, clock-gating cells, lazy accumulator clear (across `BANKS = 1/2`, `K_DEPTH = 1/2`, `MAC_PIPE = 1/2/3`), bus/CPU adapters, the TFLite requantization lane (both double and single rounding), and `T = 4` core control invariants (including unbounded `k`-induction with the epilogue live). It supports in-core `C += A × B` (`OP_LOAD_C = 0xA`) and bounded-SRAM `K`-tiling, parameterized `K_DEPTH ∈ {1, 2}` (`128` MACs/cycle on a 256-bit port at `T = 8`), `MAC_PIPE ∈ {1, 2, 3}`, portable `1RW` panel SRAM (`rtl/common/gml_sram_1rw.sv`), and integrates via native OBI-style SRAM ports, **AXI4-Lite**, **APB3/APB4**, **OBI** (`32`/`64`-bit master), **AXI4** (`32`/`64`/`128`/`256`-bit, single-beat, cache-line read bursts, coalesced write bursts, `32..64`-bit `ADDR_HI`, multi-ID out-of-order slots, and `USER_W` / runtime `MEM_ATTR` & `MEM_USER` IOMMU/NoC sidebands), **CV-X-IF** (`gml.wr` / `gml.rd`, co-simulated on both OpenHW `CV32E40X` and `CVA6`), or **RoCC** (`custom-0`, validated on Chipyard Rocket). It ships with a freestanding C99 driver (`sw/gml.h`, including zero-repack `MODE[12]` layer chaining, `Zicbom` cache maintenance, `gml_depthwise_run`, and drop-in CBLAS / CMSIS-NN shims), standard EDA/IP packaging (`SystemRDL 2.0`, `CMSIS-SVD`, `IP-XACT`, `DeviceTree`, `FuseSoC`, `Bender`), runs full MLPerf Tiny DS-CNN and ResNet-8 bit-exact on FPGA hardware (Tang Nano 20K, `92 KiB` BSRAM, `31.5 MHz` rPLL), and is verified in a Chipyard Rocket SoC (`docs/benchmarks.md` §6). The 15 Gemmlet PPA records currently in `flow/results.md` are the `v0.2.0` (`792b073`) batch locked in `flow/LAYOUT_LOCK.json`, alongside same-flow `sky130hd` baselines for UC Berkeley Gemmini (`8×8 leanConfig`) and TU Wien `Vicuna` RVV 1.0 (`Zve32x`); the `v0.3.0` single-commit PPA batch is in progress (`CHANGELOG.md`).

At `T = 8` (64 int8 MACs/cycle), `gml_top` (and `gml_top_axi`) has been placed and routed with OpenROAD on sky130hd and ASAP7 with post-route activity-based power on both real MLPerf Tiny quantized layers (`t8_epi2`, 2-lane TFLite epilogue) and uniform-random GEMM/GEMV suites (`t8_cpa`, lean engine):
- **ASAP7 (1 GHz target, 1,012.4 MHz post-route on `t8_cpa`, 70% core util, 0 DRC):** **0.66–0.76 pJ per MAC** (**2.63–3.03 TOPS/W**) on real ResNet-8 and DS-CNN int8 layers with on-chip TFLite requantization (`t8_epi2`, 12,764 µm² / 218.9 kGE, 10,021 flip-flops, 1,013.1 MHz). The lean `t8_cpa` core is **10,210 µm²** cell area / 13,738 µm² core (**175.1 kGE**), 8,646 flip-flops, **0.62–0.99 pJ per MAC** on GEMMs/W4A8 and 2.07 pJ on GEMV (**0.96 pJ / 2.09 TOPS/W** geometric mean, up to **3.69 TOPS/W** on ReLU activations, engine only).
- **sky130hd (100 MHz target, 102.2 MHz post-route on `t8_cpa`, 55% core util, 0 DRC):** **16.0–18.3 pJ per MAC** engine-only (**18.9–21.5 pJ** with an OpenRAM operand macro) on real ResNet-8 and DS-CNN layers (`t8_epi2`, 0.868 mm² / 231.2 kGE, 100.5 MHz). The lean `t8_cpa` core is **0.689 mm²** cell area / 1.094 mm² core (**183.5 kGE**), 8,646 flip-flops, **16.0–23.9 pJ per MAC** on GEMMs/W4A8 and 42.4 pJ on GEMV (22.7 pJ geometric mean engine-only, 29.1 pJ with OpenRAM). Against UC Berkeley's **Gemmini (`8×8 leanConfig`)** in the same sky130hd OpenROAD + OpenRAM flow, `gml_top_axi` (`t8_axi`) is **4.5× smaller** in cell area (0.875 vs 3.946 mm²), closes **3.1× higher Fmax** (102.8 vs 33.6 MHz), and uses **4.8× less energy per MAC** including SRAM (24.1 vs 116.2 pJ/MAC on 64³ GEMM). Against TU Wien's **Vicuna RVV 1.0 (`Zve32x`, `VLEN = 256`, 128-bit `VMEM_W`)** in the same flow, `t8_cpa` is **1.9× smaller** (0.689 vs 1.305 mm²), closes **1.38× higher Fmax** (102.2 vs 73.8 MHz), and uses **57.6× less energy per MAC** including SRAM (19.9 vs 1,146.2 pJ/MAC on 64³ GEMM).

See [`docs/benchmarks.md`](docs/benchmarks.md) for the full utilization, end-to-end MLPerf Tiny network, SoC, Gemmini comparison, and silicon PPA results.

<p align="center">
  <img src="docs/figures/gemmlet_silicon_ppa.svg" alt="Placed-and-Routed Silicon Die Floorplans and Post-Route PPA on ASAP7 and Sky130HD" width="100%" />
</p>

## Gemmlet vs. Gemmini at a Glance

Gemmlet targets microcontroller and edge RISC-V SoCs that want dense GEMM and quantized int8/W4A8 neural-network acceleration without pulling in a Chisel SoC generator or a large internal scratchpad (`bench/chipyard/gemmini/` benchmarks both in the same Chipyard + OpenROAD flow):

| Dimension | **Gemmlet (`T = 8` reference / `t8_axi`)** | **UC Berkeley Gemmini (`8×8 leanConfig`)** |
| --- | --- | --- |
| **RTL & toolchain** | Dependency-free parameterized SystemVerilog (`T = 4, 8, 16, 32`), Yosys & Verilator clean | Chisel / Scala generator tied to Rocket Chip & Chipyard |
| **Host & bus attachment** | Native OBI, AXI4-Lite, APB3/APB4, narrow/burst/multi-ID AXI4 (`gml_top_axi`), OBI (`gml_top_obi`), CV-X-IF (`gml_top_xif`), or RoCC (`gml_top_rocc`) | RoCC custom-instruction interface + TileLink DMA |
| **Compute dataflow** | Outer-product array (`64` 9×9 MULs) + variable-arity quadrant folding (`8×8×1`, `8×4×2`, `4×8×2`, `4×4×4`) | Weight-stationary / output-stationary 2D systolic mesh |
| **On-core storage** | **≈ 6.5 Kbit** architectural state (8,646 flip-flops in `t8_cpa`, 10,384 in `t8_axi`); uses SoC's SRAM or AXI bus | **24 KB** internal SRAM (`16 KB` scratchpad + `8 KB` accumulator; `256 KB` default) + 43,971 flip-flops |
| **Same-flow sky130hd PPA** | **0.689 mm²** (`t8_cpa`) / **0.875 mm²** (`t8_axi`), **102.2–102.8 MHz**, **19.9–24.1 pJ/MAC** (engine + OpenRAM, 64³) | **3.946 mm²** engine + 5.78 mm² SRAM, **33.6 MHz** Fmax, **116.2 pJ/MAC** (engine + OpenRAM, 64³) |
| **Execution model** | Autonomous **10-byte hardware-looped kernel** (`LOOP_T`, `LOOP_K`); host CPU sleeps (`wfi`) or runs other work | Host CPU continuously streams tiled RoCC instructions or CISC loop FSM commands |
| **Data types & quantization** | `int8`/`uint8` × `int8`/`uint8` or `int4`/`uint4` (**W4A8**), in-core `C += A × B` (`OP_LOAD_C`), `int32` / shift `int8` / bit-exact **TFLite per-channel int8 epilogue** (single & double rounding) + **`MODE[12]` A-panel output chaining** | `int8` × `int8` → `int32` with FP32/power-of-two scale & clamp (`leanConfig` outputs `int8` only) |
| **64³ GEMM utilization** | **99.2%** on local SRAM (4,130 cyc); **70.8%** over cached Chipyard TileLink L2 (`int32` out, 5,784 cyc) | **74.8%** over cached Chipyard TileLink L2 (`int8` out, 5,472 cyc, 4× fewer output bytes) |
| **Verification** | 4,328 cocotb cases in 75 configs vs. cycle-exact Python model + SymbiYosys formal proofs (core + unbounded epilogue, FIFOs, AXI, OBI, APB, X-IF, RoCC, requant) | Chisel/Verilator ISA & C tests |

## Why Gemmlet

1. **High utilization with minimal state.** Reaches 99.2% of peak on 64³ int8 GEMM, 96.5% across MLPerf Tiny DS-CNN layers, and 98.7% across ResNet-8 layers (`bench/e2e/results.md`) without a vector register file, crossbar, or scoreboard—just ~6.5 Kbit of architectural state (8,646 flip-flops post-route with the reference queues).
2. **Drop-in SoC integration.** `gml_top` has no dependency on any SoC generator, ships with thin adapters for AXI4-Lite, APB3/APB4, OBI, AXI4, CV-X-IF, and RoCC, standard IP packaging (`SystemRDL`, `SVD`, `IP-XACT`, `DeviceTree`, `FuseSoC`, `Bender`), plus a zero-allocation freestanding C99 driver (`sw/`, including CBLAS and CMSIS-NN shims), and probes hardware capabilities dynamically via `HW_CONFIG` / `HW_CONFIG2` / `HW_CONFIG3`.
3. **Fair, reproducible silicon & workload benchmarks.** Every utilization, end-to-end network, Apple AMX reference, and post-route OpenROAD figure is generated by scripts in this repository and checked in CI (`make doc-check`, `make lock-check`).

<p align="center">
  <img src="docs/figures/gemmlet_arity_overlap.svg" alt="Variable-Arity Quadrant Folding and Three-Way Decoupled Overlap" width="100%" />
</p>

## Scope and limitations

To keep the hardware compact and the numbers honest, several boundaries are fixed up front:

- **Integer-only (`int8`/`uint8` A, `int8`/`uint8`/`int4`/`uint4` B, `int32` or `int8` C).** There is no floating-point support; hiding tile drain behind compute with just two accumulator banks relies on 1-cycle integer accumulation (`docs/specification.md` §7.2). Per-channel TFLite int8 requantization (`EPI_LANES > 0`, `MODE[9]`/`MODE[10]`) is a synthesis option (default `EPI_LANES = 0` builds shift-only int8 output, `MODE[2]`).
- **Built for fast local SRAM (AXI4 burst bridge included for cached buses).** The operand FIFOs hide SRAM read latency (`FIFO_DEPTH - 1` cycles with zero loss), not DRAM misses. Attached to cached L2 over TileLink in a Chipyard Rocket SoC (`docs/benchmarks.md` §6), a 64³ GEMM runs bit-exact at 70.8% utilization (5,784 vs. 4,130 cycles on SRAM) using 4-beat read bursts, per-slot/per-write AXI IDs (`WR_IDS = 4`), and the 128-bit system bus (24.0% with a single AXI ID on the 64-bit front bus).
- **Pre-packed panels.** The host or DMA packs `A` into column panels and `B` into row panels before a run (`sw/gml.c` provides `gml_pack_a`, fused im2col `gml_pack_a_conv`, `gml_pack_b`, and `gml_pack_b4`; `MODE[12]` eliminates host repacking between chained int8 layers). Without the optional panel replay buffer (`PANEL_BYTES`, backed by `rtl/common/gml_sram_1rw.sv`, default 0), panels are re-read per output tile.
- **Dense GEMM & lowered convolutions.** Pooling and residual adds run on the host; depthwise convolutions run either on the host or on-core via `gml_depthwise_run` (100% MAC offload on DS-CNN in `bench/e2e/results.md`). Narrow matrix-vector (`M = 1`) shapes are capped at 25% utilization by array geometry and port bandwidth (reached directly with 4-bit weights `MODE[11]`, or 16.7% with 8-bit weights without a panel buffer).
- **Memory contract.** A, B, and C must not overlap; the core is non-coherent with host data caches (`gml_set_cache_ops`, `-DGML_ZICBOM`, and RISC-V `fence` hooks are provided in `sw/gml.h`); no host writes during a run. See [`docs/integration.md`](docs/integration.md).

## Design priorities

In order of importance:

| Priority | Metric |
| --- | --- |
| Performance per watt | Useful int8 ops per joule (TOPS/W) on real workload shapes, not peak |
| Performance per component | Useful MACs/cycle per mm² and per kGE; state bits per MAC |
| Design reusability | Parameterized core, standard interfaces, no dependency on a particular SoC generator |
| Overall efficiency | Utilization across a workload suite, including small, edge-tile and GEMV shapes |

Peak throughput is a parameter, set by tile size and port width. It is not a goal in its own right.

## Repository

| Path | Contents |
| --- | --- |
| [`docs/specification.md`](docs/specification.md) | Architecture specification, ISA, interfaces and design trade-offs |
| [`docs/integration.md`](docs/integration.md) | SoC integration contract: clocks, reset, buses, memory, DFT, parameter profiles and limitations |
| [`docs/verification.md`](docs/verification.md) | Regression matrix, formal scope, coverage gaps and how to reproduce the evidence |
| [`docs/benchmarks.md`](docs/benchmarks.md) | Summary of completed benchmarks, with links to the generated reports |
| [`docs/golden-vectors.md`](docs/golden-vectors.md) | Golden test-vector and trace contract between the model and RTL testbenches |
| [`model/`](model/README.md) | Cycle-level Python model (`gemmlet`): runs the real instruction bytes, bit-exact against numpy |
| [`rtl/`](rtl/README.md) | SystemVerilog RTL (`gml_top`) and the AXI4-Lite, APB, OBI, AXI4, CV-X-IF and RoCC adapters |
| [`hw/`](hw/) | Standard EDA/IP packaging: `SystemRDL 2.0`, `CMSIS-SVD`, `IP-XACT`, `DeviceTree` (plus `gemmlet.core`, `Bender.yml`) |
| [`sw/`](sw/README.md) | Freestanding C99 driver (`gml.h`, `gml.c`, `gml_blas.h`, `gml_cmsis_nn.h`): packing, fused im2col, K-tiling, depthwise offload, `Zicbom` |
| [`verif/`](verif/README.md) | cocotb + Verilator regression against the model, and SymbiYosys formal proofs |
| [`flow/`](flow/README.md) | OpenROAD physical design flow, activity-based power and locked post-route records |
| [`fpga/`](fpga/README.md) | ECP5 out-of-context synthesis flow and Sipeed Tang Nano 20K hardware bring-up |
| [`bench/model/`](bench/model/README.md) | Cycle-level architecture benchmarks (`results.md`) and tile-size design-space sweep (`dse.md`) |
| [`bench/e2e/`](bench/e2e/README.md) | End-to-end int8 MLPerf Tiny DS-CNN and ResNet-8 bit-exact against TFLite |
| [`bench/workloads/`](bench/workloads/README.md) | Shared list of synthetic and real-network GEMM shapes (`gemm.csv`) |
| [`bench/amx/`](bench/amx/README.md) | Apple AMX (M2 Pro) measurements used as a real-silicon outer-product reference |
| [`bench/chipyard/`](bench/chipyard/gemmlet/README.md) | Chipyard Rocket SoC integration (`gemmlet/`, MMIO & RoCC) and UC Berkeley Gemmini baseline (`gemmini/`) |
| [`bench/rvv/`](bench/rvv/README.md) | Same-flow TU Wien `Vicuna` RVV 1.0 (`Zve32x`) synthesis, P&R, and activity-power comparison |
| [`bench/xif/`](bench/xif/README.md) | OpenHW `CV32E40X` (`RV32IM`) and `CVA6` (`RV64GC`) + `gml_top_xif` Verilator co-simulations |
| [`ui/`](ui/README.md) | Browser visualizer for the RTL schematic, cycle dataflow and 3D routed silicon layout |
| [`tools/`](tools/) | SPDX/version/doc-number checks, parallel regression runner, and UI data extractors |
| [`CHANGELOG.md`](CHANGELOG.md) | Release history |
| [`CITATION.cff`](CITATION.cff) | How to cite the project |
| [`AGENTS.md`](AGENTS.md) | Shared guidance for AI coding agents working in this repository |

## Quick start

Python 3.12+ and a C compiler are enough to run the cycle model, C driver, and end-to-end TFLite network tests. RTL targets also need Verilator 5, Yosys, SymbiYosys and Yices:

```sh
git clone https://github.com/codetiger/Gemmlet.git && cd Gemmlet
pip install -r requirements.txt

make model-test sw-test e2e-test  # Python model + C driver + TFLite e2e tests (~35 s, no EDA tools)
make                              # full gate: model, driver, e2e, SPDX, lock, doc, lint, RTL, formal, synth
make -C sw                        # build the C driver as libgml.a
make dist                         # release tarball, golden-vector set and SHA256SUMS
make ui-serve                     # open the interactive RTL & 3D silicon explorer at http://localhost:8080
```

## License

Copyright 2026 Harishankar Narayanan. All rights reserved; see [LICENSE](LICENSE).
