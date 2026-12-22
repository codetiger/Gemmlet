<!-- SPDX-FileCopyrightText: 2026 Harishankar Narayanan -->
<!-- SPDX-License-Identifier: Apache-2.0 -->

# Benchmarks

Summary of completed silicon, SoC, end-to-end network, and cycle-model measurements for Gemmlet. Every figure comes from scripts in this repository; the linked reports hold the full per-workload tables. Shapes come from [`bench/workloads/gemm.csv`](../bench/workloads/gemm.csv).

## 1. Silicon PPA & Same-Flow Comparisons (`T = 8` and `T = 16`)

Source: [`flow/results.md`](../flow/results.md) (OpenROAD-flow-scripts `d0e5b3c13`, typical corner, post-route STA and extracted parasitics, 0 DRC, positive setup/hold slack). Power is measured in OpenSTA from Verilator switching activity on real quantized MLPerf Tiny tensors (`dscnn_conv_real`, `resnet8_conv32_real`), synthetic post-ReLU activations, 4-bit weights (`W4A8`), and uniform-random int8 inputs. Reference queues: `FIFO_DEPTH = 4`, `MACQ_DEPTH = 3`, clock gating on. Engine only unless stated.

### Real Quantized Network Layers (2-Lane TFLite Epilogue, `t8_epi2`)

| Metric | sky130hd (100 MHz target) | ASAP7 (1 GHz target) |
| --- | --- | --- |
| Cell area / core area | 0.973 mm² / 1.554 mm² (259.2 kGE) | 14,272 µm² / 19,418 µm² (244.7 kGE) |
| Flip-flops | 10,269 | 10,269 |
| Fmax (post-route) | 100.9 MHz (+90 ps) | 1,019.8 MHz (+19 ps) |
| **ResNet-8 conv `256×32×288` (99.5% util)** | **19.2 pJ/MAC** (22.1 pJ w/ OpenRAM) | **0.77 pJ/MAC (2.59 TOPS/W)** |
| **DS-CNN conv `125×64×64` (95.4% util)** | **21.6 pJ/MAC** (24.8 pJ w/ OpenRAM) | **0.88 pJ/MAC (2.27 TOPS/W)** |
| Dense 64³ GEMM + TFLite epilogue (89.4% util) | 23.6 pJ/MAC (27.0 pJ w/ OpenRAM) | 0.94 pJ/MAC (2.13 TOPS/W) |

### Lean Engine (`t8_cpa`) and Scale-Up (`t16_cpa`)

| Metric | sky130hd, `T = 8` (100 MHz) | ASAP7, `T = 8` (1 GHz) | ASAP7, `T = 16` (741 MHz) |
| --- | --- | --- | --- |
| Cell area / core area | 0.686 mm² / 1.099 mm² (182.9 kGE) | 10,276 µm² / 13,871 µm² (176.2 kGE) | 32,348 µm² / 44,375 µm² (554.7 kGE) |
| Flip-flops | 8,666 (135/MAC) | 8,666 (135/MAC) | 25,645 (100/MAC) |
| Fmax (post-route) | 109.1 MHz (+837 ps) | 1,051.8 MHz (+49 ps) | 789.1 MHz (+83 ps) |
| Peak MACs/cycle per kGE | 0.350 | 0.363 | 0.462 |
| 64³ W4A8 (`gemm64_w4`) | 15.9 pJ/MAC | 0.63 pJ/MAC (3.16 TOPS/W) | 0.61 pJ/MAC (3.27 TOPS/W) |
| 64³ int8 (`gemm64`) | 16.3 pJ/MAC | 0.66 pJ/MAC (3.05 TOPS/W) | 0.63 pJ/MAC (3.18 TOPS/W) |
| ResNet-8 conv `256×32×288` | 16.0 pJ/MAC | 0.64 pJ/MAC (3.14 TOPS/W) | 0.60 pJ/MAC (3.34 TOPS/W) |
| MobileNetV1 pointwise `2304×16×8` | 24.0 pJ/MAC | 1.03 pJ/MAC (1.95 TOPS/W) | 1.26 pJ/MAC (1.59 TOPS/W) |
| FC-autoencoder GEMV `1×128×640` | 42.8 pJ/MAC | 2.11 pJ/MAC (0.95 TOPS/W) | 3.52 pJ/MAC (0.57 TOPS/W) |
| Geometric mean (4 uniform-random shapes) | 22.7 pJ/MAC (29.2 pJ w/ OpenRAM) | 0.98 pJ/MAC (2.05 TOPS/W) | 1.14 pJ/MAC (1.76 TOPS/W) |
| ResNet-8 conv, ReLU activations (50% zero) | 13.3 pJ/MAC | 0.55 pJ/MAC (3.63 TOPS/W) | 0.51 pJ/MAC (3.90 TOPS/W) |

### Same-Flow Comparison: Gemmlet vs. Gemmini vs. Vicuna (`sky130hd`, 64³ GEMM)

All three designs were synthesized, placed, routed, and activity-power-analyzed in the same OpenROAD + OpenRAM flow ([`bench/chipyard/gemmini/`](../bench/chipyard/gemmini/), [`bench/rvv/`](../bench/rvv/), [`flow/results.md`](../flow/results.md)):

| Design (`sky130hd`, 0 DRC) | Boundary & on-core storage | Fmax (post-route) | Cell area (kGE) | Flip-flops | Engine pJ/MAC | Engine + OpenRAM pJ/MAC |
| --- | --- | --- | --- | --- | --- | --- |
| Gemmlet `t8_cpa` (int32 out) | `gml_top`, 8×8 int32 acc in flops | 109.1 MHz | 0.686 mm² (182.9) | 8,666 | 16.3 | 19.8 |
| Gemmlet `t8_epi2` (int8 out) | `gml_top`, int8 epilogue, acc in flops | 100.9 MHz | 0.973 mm² (259.2) | 10,269 | 23.6 | 27.0 |
| **Gemmlet `t8_axi` (int8 out)** | **`gml_top_axi` (AXI4-Lite + AXI4)** | **99.6 MHz** | **1.018 mm² (271.3)** | **10,649** | **24.5** | **27.9** |
| **Gemmini `8×8 leanConfig` (int8 out)** | **RoCC + TileLink DMA, 24 KB SRAM ext.** | **33.6 MHz** | **3.946 mm² (1,051.4)** | **43,971** | **100.6** | **116.2** |
| **Vicuna RVV 1.0 (128-bit, int32 out)** | **CV-X-IF + 128-bit VLSU, 1 KB VRF** | **73.8 MHz** | **1.305 mm² (347.6)** | **18,718** | **1,143.8** | **1,146.2** |

- **vs. Gemmini:** `t8_axi` is **3.9× smaller**, closes **3.0× higher Fmax**, and uses **4.2× less energy/MAC** including SRAM. Gemmini's systolic mesh is only 9.4% of its area; 45.2% is its CISC reservation station and 16.8% its FP32 scale path (which caps Fmax at 33.6 MHz).
- **vs. Vicuna:** `t8_cpa` is **1.9× smaller**, **1.48× faster in Fmax**, and **57.9× more energy-efficient** including SRAM (Vicuna runs 64³ in 140,295 cycles at 11.7% utilization).

**Measurement notes:**
- **Clock gating** (`CLK_GATE = 1` vs `0`) cuts power by 25–54%, cell area by 8.6% and energy per MAC by 38.0% on sky130hd (ASAP7: 26–47%, 10.7% and 35.4%).
- **Glitch cross-check:** gate-level SDF replay of routed sky130hd `t8_cpa` ([`flow/gl_power_check.py`](../flow/gl_power_check.py)) adds +22.6% on `gemm64` and +9.5% on `fcae_fc640_128` (mostly in the multiplier array), so RTL-activity engine power can understate dense-GEMM power by up to ~20%.
- **SRAM model:** sky130hd SRAM energy uses ORFS OpenRAM `sky130_sram_1rw1r_128x256_8` (179.1 pJ/access + leakage). ASAP7 has only placeholder SRAM models, so no SRAM line is reported there.
- **Additional profiles:** `flow/results.md` also includes `t8_d2` (`K_DEPTH = 2`), `t8_mac1`/`t8_mac3`, single-bank MCU profiles (`t4_mcu`, `t8_mcu`, `t8_mcu_mac1`), `t8_epi4`, and `t8_panel1k`.

## 2. End-to-End MLPerf Tiny Networks

Source: [`bench/e2e/results.md`](../bench/e2e/results.md). Full int8 DS-CNN (keyword spotting) and ResNet-8 (CIFAR-10) run layer-by-layer bit-exact against TFLite reference kernels in both the cycle model and RTL (`t8_dscnn`, `t4_dscnn`, `t8_resnet8`, `t4_resnet8`), as well as on a Tang Nano 20K FPGA (`T = 4`, 92 KiB BSRAM, 31.5 MHz, [`fpga/README.md`](../fpga/README.md)).

| Metric | DS-CNN (`T = 8`) | DS-CNN (`T = 4`) | ResNet-8 (`T = 8`) | ResNet-8 (`T = 4`) |
| --- | --- | --- | --- | --- |
| Core layers, MACs | 6, 2.37 M | 6, 2.37 M | 10, 12.50 M | 10, 12.50 M |
| Core cycles / inference | **38,364** | 151,073 | **197,924** | 787,293 |
| Core utilization | **96.5%** | 98.0% | **98.7%** | 99.2% |

With optional on-core depthwise offload (`gml_depthwise_run`), all 10 DS-CNN MAC ops run bit-exact on the unmodified core in **71,452 cycles** at `T = 8` (228,641 at `T = 4`).

## 3. SoC Integration (Chipyard Rocket)

Source: [`bench/chipyard/gemmlet/README.md`](../bench/chipyard/gemmlet/README.md). One-core RV64GC Rocket SoC (Chipyard 1.15.0) running `sw/gml.c` over cached TileLink L2 with 4-beat read bursts, bit-exact against numpy and TFLite:

| Host / Memory Master | GEMM 64³ | DS-CNN op 2 (`125×64×64`) | ResNet-8 op 4 (`256×32×144`) |
| --- | --- | --- | --- |
| MMIO, 64-bit front bus, 1 AXI ID | 17,031 (24.0%) | 25,258 (31.6%) | – |
| **MMIO + PLIC, 128-bit system bus, `WR_IDS = 4`** | **5,784 (70.8%)** | **10,401 (76.9%)** | **20,511 (89.8%)** |
| **RoCC `custom-0`, 128-bit system bus, `WR_IDS = 4`** | **5,855 (69.9%)** | **10,785 (74.1%)** | **21,732 (84.8%)** |
| Local SRAM baseline (2-cycle latency) | 4,130 (99.2%) | 8,260 (96.9%) | 18,486 (99.7%) |

Sleeping Rocket with `wfi` via `gml_set_wait_fn` during DS-CNN op 2 cuts active host cycles by **10.6×** (MMIO) / **11.0×** (RoCC).

## 4. Cycle-Model Utilization & Scaling

Sources: [`bench/model/results.md`](../bench/model/results.md) and [`bench/model/dse.md`](../bench/model/dse.md). Default: `T = 8`, 2-cycle SRAM latency, FIFO depth 8, separate write port.

| Shape (`M×N×K`) | Cycles | Utilization | Key Behavior |
| --- | --- | --- | --- |
| `16×16×16` | 101 | 63.4% | 34-cycle fixed start/end overhead |
| `32×32×32` | 546 | 93.8% | Fixed overhead amortizing |
| `64×64×64` | 4,130 | **99.2%** | Steady state (79.8% shared port; 88.7% shared + int8 out) |
| `256×256×256` | 262,178 | **100.0%** | Peak steady state |
| `60×60×60` | 3,860 | 87.4% | Variable-arity edge tiles + K padded to 64 |
| `1×512×512` (GEMV) | 24,594 | 16.7% | 25.0% with 4-bit weights (`MODE[11]`) or panel buffer |

- **Output modes:** Shift-only int8 (`MODE[2]`) halves drain writes (`64×64×8`: 46.0% → 85.2%). Chaining layout (`MODE[12]`) writes C directly in the next layer's A-panel order, eliminating host repacking and lifting `64×64×8` to **90.0%** and `2304×16×8` to **93.6%**.
- **4-bit weights (`MODE[11]`):** Lifts batch-1 GEMV (`1×256×4096`) from 16.7% to **25.0%** and batched decode (`4×512×512`) from 66.6% to **99.8%** without a panel buffer.
- **Tile scaling (`T = 8 / 16 / 32`):** All sizes are verified cycle-exact in RTL (`t4`, `t8`, `t16`, `t32`). Larger `T` lowers bytes/MAC (`0.25 → 0.125 → 0.0625`) and state/MAC, at the cost of lower utilization on small/irregular shapes (`dse` geomean: `56.0%` / `35.4%` / `20.0%`).

## 5. Apple AMX Reference (Double-Banking Ablation)

Source: [`bench/amx/results.md`](../bench/amx/results.md) and [`bench/amx/ablation.md`](../bench/amx/ablation.md). Measured on an Apple M2 Pro (fp32 AMX) vs. Gemmlet's int8 cycle model, comparing only utilization against each engine's own peak on `64×64×K`:

| `K` | AMX (measured, 1 accumulator) | Gemmlet, 1 bank | Gemmlet, 2 banks |
| --- | --- | --- | --- |
| 8 | 16.8% | 30.5% | 46.0% |
| 16 | 39.9% | 46.7% | **91.3%** |
| 32 | 62.2% | 63.7% | **98.4%** |
| 128 | 81.5% | 87.5% | **99.6%** |
| 1024 | 90.9% | 98.2% | **99.9%** |

Double-banking the accumulator removes the per-tile drain stall (see [`docs/specification.md`](specification.md) §7.2 for why 1-cycle integer accumulation enables this).
