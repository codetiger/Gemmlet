<!-- SPDX-FileCopyrightText: 2026 Harishankar Narayanan -->
<!-- SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary -->
# FPGA build (ECP5, open tools)

An out-of-context build of `gml_top` on a Lattice ECP5-85F (`LFE5U-85F`, CABGA381, speed 6: the ULX3S / OrangeCrab part) with Yosys `synth_ecp5` (and optional `nextpnr-ecp5` place and route). Only the synthesis-only resource sanity check has been run (`nextpnr-ecp5` place and route is optional). It is **not** a PPA result: FPGA numbers never go into `flow/records/` or `flow/results.md`.

- Configurations are the ASIC ones in `flow/ppa.py` (`CONFIGS`, reference queues), with `CLK_GATE = 0` (FPGA clocks are not gated with latches; the enable flops are used instead).
- Out of context: no IO pads, because the memory ports (2 × 128 bits at T = 8) are wider than any ECP5 package. A board build wraps the core with an SoC (`rtl/adapters/gml_top_axi`) and on-chip RAM.

```
python3 fpga/ecp5/fpga.py synth t8_cpa              # build/fpga/t8_cpa/: gml_top.json, synth_stat.txt
python3 fpga/ecp5/fpga.py pnr   t8_cpa --freq 50    # place and route, prints Fmax and utilization
python3 fpga/ecp5/fpga.py all   t8_cpa
```

Tools come from `PATH`, or from `$OSS_CAD_SUITE/bin` (YosysHQ [oss-cad-suite](https://github.com/YosysHQ/oss-cad-suite-build)).

Synthesis at T = 8 (`EPI_LANES = 0` baseline, Yosys 0.70+post):

| Config | Parameters | LUT4 | Flip-flops | CCU2C | MULT18X18D |
| --- | --- | --- | --- | --- | --- |
| `t8_cpa` | `ACC_FORM=1` (plain 32-bit adder) | 18,948 | 8,563 | 2,341 | 64 |
| `t8_shared` | `ACC_FORM=1`, `SHARED_PORT=1` | 18,423 | 8,564 | 2,340 | 64 |
| `t8_csa` | `ACC_FORM=0` (carry-save) | 33,314 | 12,531 | 853 | 64 |

`t8_cpa` is 23% of the 85F's 83,640 LUT4 and 41% of its 156 multipliers, with one `MULT18X18D` per 9×9 multiplier (historical v0.1 synthesis check). Carry-save costs 14,366 more LUT4 and 3,968 more flip-flops than the default adder, which is why the plain adder is the default (spec §10.2).

These are synthesis-only figures: `nextpnr-ecp5` place and route has not been run, so there is no Fmax or utilization result here yet. They are not area, power or a board result.

## Tang Nano 20K board (GW2AR-18, open tools)

`fpga/tangnano20k/` runs the core on a Sipeed Tang Nano 20K: `gml_top` at T = 4 (`EPI_LANES = 2`,
`LOAD_C = 1`, `BANKS = 1`, `FIFO_DEPTH = 2`, `MACQ_DEPTH = 2`, `CLK_GATE = 0`) with a **92 KiB**
block-RAM operand memory (all 46 / 46 GW2AR-18 BSRAMs: `32 DPB + 12 DPX9B + 2 SDPX9B` spanning
`0x00000..0x16FFF`) and a LUT-RAM (`8 RAM16SDP4`) UART command bridge to the host
(`rtl/gmlb_board.sv`, `rtl/gmlb_bridge.sv`, `rtl/gmlb_uart.sv`; pins in `board.cst`). The core's
`rtl/` is unchanged. Moving the bridge's 64-byte frame buffer from flip-flops to `RAM16SDP4` SSRAM
and synthesising with `-nowidelut` frees ~5,400 LUT4 slots, fitting the full `EPI_LANES = T / 2 = 2`
TFLite epilogue, `LOAD_C = 1` in-core `C += A × B` accumulate, and 92 KiB BSRAM at 81.9% LUT4.

The board's memory answers a read the next cycle and takes a write in its grant cycle (the
regression's SRAM latency 1, model `mem_latency = 2`), so the host (`fpga/tangnano20k/host/gml_board.py`)
runs the regression's case lists, full end-to-end MLPerf Tiny DS-CNN and ResNet-8 inferences
(`e2e`), and long seeded fuzz soaks (`soak`), checking every run three ways: final memory bit-exact
against `GemmletCore` (and TFLite's golden tensors on `e2e`), all five `PERF_*` counters equal to
`Stats` (`PERF_CYCLES` is cycle-exact), and `STATUS` error codes equal to the model's.

```
python3 fpga/tangnano20k/board.py all board                  # synth_gowin -nowidelut, nextpnr-himbaechel, gowin_pack, load
python3 fpga/tangnano20k/board.py all board --mhz 31.5       # synthesize core clock above 27 MHz via Gowin rPLL
python3 fpga/tangnano20k/host/gml_board.py info              # ID, HW_CONFIG, HW_CONFIG2, HW_CONFIG3 over UART
python3 fpga/tangnano20k/host/gml_board.py e2e dscnn resnet8 # full MLPerf Tiny DS-CNN & ResNet-8 end-to-end
python3 fpga/tangnano20k/host/gml_board.py soak --count 200  # seeded fuzz + LOAD_C + epilogue + W4 + chaining soak
python3 fpga/tangnano20k/host/gml_board.py regress t4 t4_epi # regression case lists on the board
python3 fpga/tangnano20k/sim/sim_board.py e2e:dscnn e2e:resnet8 soak:15  # exact bit-level UART board co-sim in Verilator
```

The link is the onboard BL616 USB-UART bridge at 115,200 baud (CRC-8 frames up to 64 bytes; commands
`0x04`/`0x05` address `0..64 KiB` and `0x14`/`0x15` address `64..92 KiB`).

Measured with OSS CAD Suite (`synth_gowin -abc9 -nowidelut`, `nextpnr-himbaechel`, `gowin_pack`):

| | |
| --- | --- |
| Configuration | T = 4, `EPI_LANES = 2`, `LOAD_C = 1`, `BANKS = 1`, `FIFO_DEPTH = 2`, `MACQ_DEPTH = 2`, `CLK_GATE = 0`, split ports, **92 KiB** memory |
| Utilization (`27.0 MHz`) | LUT4 16,982 / 20,736 (81.9%), ALU 2,828, DFF 4,674 (30%), BSRAM **46 / 46 (100%)**, RAM16SDP4 8 / 648, MULT9X9 16, MULT18X18 8 |
| Clock & rPLL sweep | 27.0 MHz crystal bypass: nextpnr Fmax **34.9 MHz**; `--mhz 31.5` (`rPLL` `27 × 7 / 6`, `rPLL 1 / 2`, LUT4 17,120 = 82.6%): Fmax **34.1 MHz** (timing met) |
| MLPerf Tiny DS-CNN (`e2e dscnn`) | **PASS** bit-exact against TFLite across all layers (6 core ops, 6 unsplit runs, **201,200** exact core cycles = 7.45 ms core time at 27 MHz, 6.39 ms at 31.5 MHz) |
| MLPerf Tiny ResNet-8 (`e2e resnet8`) | **PASS** bit-exact against TFLite across all 10 core ops in 92 KiB (ops 5 & 9 run unsplit > 64 KiB; ops 1 & 2 tile `M = 1024` as `2 × 512`; 12 core dispatches, **894,331** exact core cycles = 33.12 ms core time at 27 MHz) |
| Fuzz & feature soak (`soak`) | Seeded fuzz + `LOAD_C` (`c_init`) + `MODE[9]`/`MODE[10]` epilogue + 4-bit B + `MODE[12]` chaining verified cycle-exact against `GemmletCore` |

**JTAG second-load note (BL616 bridge):** Early Tang Nano 20K onboard BL616 USB-JTAG firmware
locks up its JTAG state machine after the first SRAM load of a USB session (`openFPGALoader --detect`
either times out or returns `0xFFFFFF`). `board.py load` runs a 5-second pre-flight `--detect`
check so a locked BL616 fails immediately with actionable recovery guidance instead of hanging for
180 s, and accepts `--jtag-hz 1000000` (slower TCK) or `--cable dirtyJtag` (an external RP2040
DirtyJTAG probe wired to the header JTAG pins, or updating the onboard BL616 to Sipeed firmware
`>= 20250123` / `bl616_dirtyjtag`) for unlimited back-to-back reloads without USB replugging.

### AXI board: `gml_axi_mem` on the in-package SDRAM

The `axi` design (`gmlb_axi_board.sv`) is the hardware check of the AXI adapters: `gml_top_axi`
at T = 4 (`BANKS = 2`, `LOAD_C = 1`, `EPI_LANES = 0`) with its registers on AXI4-Lite
(`gml_axil_regs`) and both memory ports through `gml_axi_mem` (AXI4, 64-bit data, `WR_ACK = 1`)
driving the GW2AR-18's in-package 64 Mbit SDRAM (`gmlb_axi_sdram.sv` + `gmlb_sdram.sv`).

```
python3 fpga/tangnano20k/board.py all axi
python3 fpga/tangnano20k/board.py all axi_burst
python3 fpga/tangnano20k/sim/sim_board.py axi              # Verilator co-sim with timing-checked SDRAM model
```

| | |
| --- | --- |
| `axi` (`BURST_BEATS = 1`, `BANKS = 2`, `LOAD_C = 1`) | LUT4 15,835 / 20,736 (76.4%), ALU 2,318, DFF 5,073 (33%), RAM16SDP4 8 / 648, MULT9X9 16, Fmax **33.7 MHz** |
| `axi_burst` (`BURST_BEATS = 2`, `LINES = 2`, `LOAD_C = 1`) | LUT4 16,796 / 20,736 (81.0%), ALU 2,452, DFF 5,594 (36%), RAM16SDP4 8 / 648, MULT9X9 16, Fmax **31.0 MHz** |
