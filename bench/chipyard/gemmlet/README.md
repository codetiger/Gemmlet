<!-- SPDX-FileCopyrightText: 2026 Harishankar Narayanan -->
<!-- SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary -->

# Gemmlet in a Chipyard SoC

A one-core Rocket SoC (Chipyard 1.15.0) with Gemmlet attached either via memory-mapped AXI4-Lite + PLIC interrupt (`gml_top_axi`, `GemmletRocketConfig`) or via Rocket's `custom-0` RoCC coprocessor port (`gml_top_rocc` + `gml_axi_mem`, `GemmletRoccConfig`), simulated in Verilator, running a bare-metal GEMM and three real MLPerf Tiny int8 layers through the C driver (`sw/gml.c`). It checks that the RTL, the AXI and RoCC adapters, interrupt sleep (`wfi`), and the driver work with a real RV64GC CPU, caches and TileLink interconnect, and measures both the SoC's memory path and host packing overhead.

```
bench/chipyard/gemmlet/run.sh      # GemmletRocketConfig; ~1 h the first time (runtime + simulator build), then ~10 min
CONFIGS="GemmletRocketConfig GemmletRoccConfig GemmletFbusConfig GemmletOneIdConfig" bench/chipyard/gemmlet/run.sh
```

| File | Purpose |
| --- | --- |
| `Gemmlet.scala` | Registers: either periphery bus → TileLink-to-AXI4 (`AXI4UserYanker`) → `gml_axil_regs` at `0x1004_0000` with `irq_o` routed to PLIC source 1 (`GemmletRocketConfig`, `GemmletFbusConfig`, `GemmletOneIdConfig`), or `LazyRoCC` (`OpcodeSet.custom0`) → `gml_top_rocc` with `rocc.interrupt` wired to `MIP.rocc` (`GemmletRoccConfig`). Memory: `gml_axi_mem` → AXI4-to-TileLink → `TLFIFOFixer` → system bus (16 bytes) or front bus (8 bytes), coherent with Rocket's L2. The RTL is inlined as one file in `rtl/files.f` order. |
| `vsrc/gml_chipyard.sv` | MMIO + AXI4 shim: `gml_top_axi` (`BURST_BEATS = 4`, one 64-byte line, active-high reset, AXI IDs echoed on the register port, `irq_o` output). Prints a `gmlbus:` line per run (mean AXI reads/writes in flight and mean AR-to-first-R latency). |
| `vsrc/gml_chipyard_rocc.sv` | RoCC + AXI4 shim: `gml_top_rocc` (`XLEN = 64`, `custom-0`) paired with `gml_axi_mem` (`BURST_BEATS = 4`, `WR_IDS = 4`, `FIFO_DEPTH = 8`, `MAX_OUT = 16`), driving `rocc_interrupt_o` from `irq_o` and printing `gmlbus:` bus statistics. |
| `gml_gemm_test.c` | 64×64×64 int8 GEMM: packs with `sw/gml.c` (MMIO or `-DGML_ROCC`), runs on Gemmlet, compares C with numpy's product (`gml_gemm_ref.h`), prints the hardware counters. |
| `gml_layer_test.c` | Three real int8 layers through the driver's layer API and the core's epilogue: DS-CNN op 2 (1×1 `CONV_2D`, 125×64×64, double rounding), ResNet-8 op 14 (`FULLY_CONNECTED`, 1×10×64, single rounding, `MODE[10]`), and ResNet-8 op 4 (3×3 stride-2 `CONV_2D`, 256×32×144, NHWC 32×32×16 → 16×16×32, double rounding). Compares every int8 output against TFLite, benchmarks 64-bit `transpose8` vs 32-bit `transpose4`, fused zero-buffer `gml_pack_a_conv` vs two-pass `im2col + gml_pack_a`, and `gml_set_wait_fn` `wfi` sleep (PLIC `MEIP` or `MIP.rocc`) vs spin-polling. |
| `export_gemm.py` | Writes `gml_gemm_ref.h`: numpy's int32 product of the A and B that `gml_gemm_test.c` generates (its LCG), so the simulated Rocket does not compute a reference GEMM in software (millions of simulated cycles). |
| `export_layers.py` | Writes `gml_layers.h` for `gml_layer_test.c` from `bench/e2e/*_golden.npz` (weights, NHWC patch geometry, quantization, TFLite's input and output tensors). The inputs are chosen so that the other rounding form changes outputs of each layer. |
| `run.sh` | Writes both headers (host Python with numpy), then in one Chipyard container (`bench/chipyard/setup.sh`) builds the runtime, the MMIO and `-DGML_ROCC` programs, and the simulator of each configuration in `CONFIGS` one after another, runs each configuration's test binaries (`run-binary-fast`, `TIMEOUT_CYCLES=50000000`) in parallel, and fails unless each prints `gml: PASS`. Output in `build/soc/<config>/` (`build.log`, `run-<program>.log`). |

Results: every run passes bit-exact, the GEMM against numpy and every int8 output of all three layers against TFLite's tensor, with the cycle model's beats, reads and writes (the GEMM: 4,096 beats, 4,096 reads, 1,024 writes; DS-CNN op 2: 8,192 beats plus 40 epilogue-table reads; ResNet-8 op 4: 18,432 beats plus 20 epilogue-table reads). The core reports `banks=2 epilogue=1 lanes=4 walk=1 round1=1` through `HW_CONFIG` / `HW_CONFIG2`. Core cycles (utilization of 64 MACs/cycle):

| Configuration | Host / Memory master | GEMM 64³ | DS-CNN op 2, 1×1 `CONV_2D`, 125×64×64 | ResNet-8 op 14, `FC`, 1×10×64 | ResNet-8 op 4, 3×3s2 `CONV_2D`, 256×32×144 |
| --- | --- | --- | --- | --- | --- |
| `GemmletOneIdConfig` | MMIO, front bus, one ID | 17,031 (24.0%) | 25,258 (31.6%) | 417 | – |
| (system bus, one ID) | | 11,878 (34.4%) | 17,082 (46.8%) | 355 | – |
| `GemmletFbusConfig` | MMIO, front bus, `WR_IDS = 4` | 9,346 (43.8%) | 17,738 (45.1%) | 273 | – |
| **`GemmletRocketConfig`** | **MMIO + PLIC, system bus, `WR_IDS = 4`** | **5,784 (70.8%)** | **10,401 (76.9%)** | **239** | **20,511 (89.8%)** |
| **`GemmletRoccConfig`** | **RoCC `custom-0`, system bus, `WR_IDS = 4`** | **5,855 (69.9%)** | **10,785 (74.1%)** | **250** | **21,732 (84.8%)** |
| (system bus, `WR_IDS = 8`, `LINES = 8`, `FIFO_DEPTH = 16`, `MAX_OUT = 32`) | | 5,598 (73.1%) | 9,831 (81.3%) | 232 | – |
| cycle model, fixed-latency SRAM | | 4,130 (99.2%) | 8,260 (96.9%) | 111 | 18,486 (99.7%) |

The rows in parentheses were measured with `GemmletParams` changed in a scratch copy of `Gemmlet.scala`.

What the bus statistics (`gmlbus:`, GEMM) show:

- **One AXI ID serializes in TileLink.** `AXI4ToTL` makes one TileLink client per AXI ID, reads and writes together, and asks for FIFO order; cached memory is not FIFO, so the `TLFIFOFixer` lets one transaction of that client into L2 at a time. With one ID the core's reads and writes take turns: 2,048 transactions (1,024 bursts and 1,024 writes) in 17,031 cycles, about 8.3 cycles each, and deeper FIFOs alone (`FIFO_DEPTH = 16`, `32`) cannot change that. With `WR_IDS = 4` each read line slot and each write has its own ID, so its own client: 3.2 reads and 3.7 writes in flight on average instead of 1.8 and 1.4.
- **The front bus is 8 bytes wide**, half the core's 16-byte port: with the IDs fixed it carries the 8,192 read-data beats of the GEMM in 9,346 cycles. The system bus is 16 bytes wide (`WithSystemBusWidth(128)`); there the latency from AR to the first R beat drops from 26 to 11 cycles. (Widening the front bus fails elaboration: Chipyard's serial TileLink bridge shares it.)
- With both fixed, more slots and a deeper FIFO add 3–6%: more reads are in flight, but the latency grows with them (11 → 25–29 cycles), so `FIFO_DEPTH = 8` is enough on this SoC.

### Host packing and `wfi` interrupt sleep (`GemmletRocketConfig` & `GemmletRoccConfig`)

Once weights and the epilogue table are packed once at model init (`gml_layer_prepare`), steady-state inference calls `gml_layer_prepare_input` (packing only `A`) and reads `C` in place (`gml_layer_output`, 21–70 cycles). Using aligned word/dword loads and stores (`ld32`/`st32`/`ld64`/`st64` fast paths in `sw/gml.c` when pointers are 4/8-byte aligned, with byte-funnel fallbacks for unaligned addresses under `-mstrict-align`), RV64GC Rocket achieves:

| Layer (`GemmletRocketConfig`) | Packed `A` bytes | Cold `prepare` / `finish` | Steady-state `A` pack (`transpose8`, 64-bit SWAR) | Steady-state `A` pack (`transpose4`, 32-bit SWAR) | Two-pass `im2col` + `gml_pack_a` |
| --- | --- | --- | --- | --- | --- |
| DS-CNN op 2 (`125×64×64` 1×1 conv) | 8,192 B | 102,235 / 47,396 (cached 42,506) | **53,430 cyc** (6.5 cyc/B) | 79,916 cyc (1.50× slower) | – |
| ResNet-8 op 14 (`1×10×64` FC) | 256 B | 11,846 / 138 (cached 100) | **1,613 cyc** | 1,474 cyc (half-panel `r = 4`) | – |
| ResNet-8 op 4 (`256×32×144` 3×3s2 conv) | 36,864 B | – | **414,380 cyc** (0 B extra RAM) | 809,673 cyc (1.95× slower) | 322,635 cyc (`88,329` + `234,306`; needs 36 KiB buffer) |

Interrupt-driven `wfi` sleep (`gml_set_wait_fn`, waking on PLIC external interrupt 1 in `GemmletRocketConfig` or `MIP.rocc` bit 13 in `GemmletRoccConfig`) against spin-polling `STATUS` during `gml_run` on DS-CNN op 2 (`125×64×64`):

| Configuration | Wait mode | Core cycles (`PERF_CYCLES`) | Host cycles (`mcycle`) | Host `instret` (`minstret`) | IRQ wakes |
| --- | --- | --- | --- | --- | --- |
| `GemmletRocketConfig` (MMIO + PLIC) | Spin-poll `STATUS` | 10,401 (76.9%) | 11,439 | 4,410 | – |
| **`GemmletRocketConfig` (MMIO + PLIC)** | **`wfi` (`gml_set_wait_fn`)** | **9,991 (80.1%)** | **1,075 (10.6× lower)** | **750 (5.9× lower)** | **1** |
| `GemmletRoccConfig` (`-DGML_ROCC`) | Spin-poll `gml.rd` | 10,785 (74.1%) | 11,791 | 6,499 | – |
| **`GemmletRoccConfig` (`-DGML_ROCC`)** | **`wfi` (`gml_set_wait_fn`)** | **10,195 (78.5%)** | **1,072 (11.0× lower)** | **812 (8.0× lower)** | **1** |

Sleeping the host with `wfi` cuts active CPU cycles by ~11× and retired instructions by 6–8× (the remaining ~1,075 cycles are the 60-byte program load into `PROG`, `IRQ_EN`/`CTRL.START`, trap entry/exit, and reading `STATUS`), while also trimming core cycles (`10,401 → 9,991` on DS-CNN op 2; `239 → 136` on ResNet-8 op 14) by removing host bus/register-poll traffic during the run.

On the single-ID front-bus configuration (`GemmletOneIdConfig`): the GEMM takes 17,187 cycles with 4-beat bursts and 38,686 (10.5%) with single-beat reads; `FIFO_DEPTH = 16` or `32` gives 17,181 and 17,168, and a 1 KiB panel buffer gives 14,075 (29.1%, 2,304 reads). These are integration measurements on one simulated SoC, not standalone core performance results; `docs/benchmarks.md` §6 summarizes them.

Integration notes:
- Chipyard 1.15.0 pins Verilator 5.022, which rejects default values on input ports. The RTL gives
  the optional ports `ext_pending_i` (`gml_top*`) and `flush_i` (`gml_axi_mem`) a default of `1'b0`
  unless `GML_NO_PORT_DEFAULTS` is defined; `Gemmlet.scala` defines it at the top of the inlined
  sources (`gml_top_axi` connects every such port). Verilator 5.054 accepts the RTL either way.
- Gemmini's test submodule in Chipyard 1.15.0 pulls `github.com/ibm/rocc-software`, which no longer
  exists; `bench/chipyard/setup.sh` checks Gemmini out without it (the SoC does not use it).
- `AXI4ToTL` reuses TileLink sources in order and needs responses in order per AXI ID, but the system bus only orders volatile regions. Without the `TLFIFOFixer`, cacheable DRAM answers out of order and TileLink's monitor reports a reused source.
- GCC 16's nano newlib dereferences a NULL `_on_exit_args` at exit; the program links Chipyard's `tests/atexit-workaround.c` with `-Wl,--wrap=atexit`.
- The container is Ubuntu 24.04 for `linux/arm64` (native on Apple Silicon). CIRCT publishes no Linux arm64 `firtool`, so `bench/chipyard/setup.sh` runs Chipyard's pinned `firtool` (linux-x64) under Docker Desktop's Rosetta emulation; the rest runs natively.
