<!-- SPDX-FileCopyrightText: 2026 Harishankar Narayanan -->
<!-- SPDX-License-Identifier: Apache-2.0 WITH SHL-2.1 -->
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

`t8_cpa` is 23% of the 85F's 83,640 LUT4 and 41% of its 156 multipliers, with one `MULT18X18D` per 9×9 multiplier (flip-flops are within a few flags of the 8,571 ASIC `t8_cpa` record in `flow/results.md`, measured before the 8 lazy-clear zero flags). Carry-save costs 14,366 more LUT4 and 3,968 more flip-flops than the default adder, which is why the plain adder is the default (spec §10.2).

These are synthesis-only figures: `nextpnr-ecp5` place and route has not been run, so there is no Fmax or utilization result here yet. They are not area, power or a board result.

## Tang Nano 20K board (GW2AR-18, open tools)

`fpga/tangnano20k/` runs the core on a Sipeed Tang Nano 20K: `gml_top` at T = 4 with a 64 KiB
block-RAM operand memory and a UART command bridge to the host (`rtl/gmlb_board.sv`, `rtl/gmlb_bridge.sv`,
`rtl/gmlb_uart.sv`; pins in `board.cst`). The core's RTL is unchanged. The board's memory answers a
read the next cycle and takes a write in its grant cycle, the regression's SRAM latency 1, so the
host (`fpga/tangnano20k/host/gml_board.py`) runs the regression's own case lists (`verif/test_rtl.py`) on the
board and checks every case as the regression does: the final memory equals the cycle model's,
the five `PERF_*` counters equal the model's `Stats` (`PERF_CYCLES` is the cycle count, so the run
is cycle-exact on silicon), and `STATUS`'s error code is the model's. Cases that need grant
back-pressure or another memory latency are skipped. This is functional and timing validation on
an FPGA, not a PPA result.

```
python3 fpga/tangnano20k/board.py all board              # Yosys synth_gowin, nextpnr-himbaechel, gowin_pack, load to SRAM
python3 fpga/tangnano20k/host/gml_board.py info          # ID, HW_CONFIG, HW_CONFIG2 over the UART
python3 fpga/tangnano20k/host/gml_board.py regress t4 t4_epi  # regression case lists on the board
python3 fpga/tangnano20k/sim/sim_board.py t4             # the same host code against the board design in Verilator
```

The link is the onboard BL616 USB-UART bridge at 115,200 baud. The BL616 loses data with more
than about 64 bytes in flight (`fpga/tangnano20k/host/smoke.py` and the `smoke` design measure it: 1 MiB
echoed without error in 64-byte chunks, data lost from 96-byte chunks up), so the bridge takes
CRC-checked frames of at most 64 bytes and the host waits for each reply.

Measured with Yosys 0.71+77, nextpnr-himbaechel 0.11.1-121, Apicula
0.36.dev64 (OSS CAD Suite 20261122):

| | |
| --- | --- |
| Configuration | T = 4, `EPI_LANES = 1`, `FIFO_DEPTH = 4`, `MACQ_DEPTH = 3`, `CLK_GATE = 0`, split ports, 64 KiB memory |
| Utilization | LUT4 17,804 / 20,736 (86%), ALU 2,354, DFF 5,435 (35%), BSRAM 32 / 46, MULT9X9 16, MULT18X18 4 |
| Clock | 27 MHz crystal, no PLL; nextpnr Fmax 35.3 MHz |
| Regression lists `t4`, `t4_epi`, `t4_w4`, `t4_walk_panel`, `t4_panel`, `t4_fuzz` | **715 / 715** cases pass all three checks (143 skipped: back-pressure or other latencies) |
| Network layers (`t4_dscnn`, `t4_resnet8`, `t8_dscnn`, `t8_resnet8` lists) | **18 / 18** pass, C equal to the TFLite interpreter's tensors (5 ResNet-8 layers need more than 64 KiB: skipped) |
| 64 × 64 × 64 GEMM | 16,410 cycles, as the model (99.8% of the 16 MACs per cycle) |

With `EPI_LANES = T / 2 = 2` the design does not place (LUT4 79% plus ALU 19%: nextpnr
finds no legal placement), so the board build uses one lane; the host reads the lane count from
`HW_CONFIG2` and the model predicts the cycles for it. T = 8 needs about 160% of the device's
logic and does not fit.

The onboard BL616 also carries JTAG, and it sometimes stops answering after the first SRAM load
of a session (`openFPGALoader --detect` then finds no device) until the board is replugged.
`board.py load` gives up after 180 s instead of hanging; `--jtag-hz` lowers the JTAG clock.

### AXI board: `gml_axi_mem` on the in-package SDRAM

The `axi` design (`gmlb_axi_board.sv`) is the hardware check of the AXI adapters: `gml_top_axi`
at T = 4 with its registers on AXI4-Lite (`gml_axil_regs`) and both memory ports through
`gml_axi_mem` (AXI4, 64-bit data, `WR_ACK = 1`), whose slave is the GW2AR-18's in-package SDRAM
(64 Mbit, 2M × 32): `gmlb_axi_sdram.sv` (AXI4 slave: INCR bursts beat by beat, R and B in
order, IDs echoed, reads and writes alternate, plus a byte port for the host) on
`gmlb_sdram.sv` (SDR controller: one 64-bit word per request as a burst of two columns, CAS
latency 2, auto-precharge, refresh every 7.8 µs; the SDRAM clock is the inverted system clock).
The open tools place the SDRAM's pins by name (`O_sdram_*`, `IO_sdram_dq`), with no constraints.
The bridge is the same, with a handshake for the slower memory, and answers PING with version 2.

The SDRAM's latency varies (refresh, one word in flight), so the host cannot expect the model's
cycle count: on this board it runs every case of a list whatever timing the case was written
for (grant stalls, write-response latencies), checks the final memory, C, `STATUS`'s error code
and four PERF counters (instructions, MAC beats, reads, writes) against the model, and prints the
cycle count next to the model's. A case that stops on an error is checked by its error code only,
since how far it got depends on the timing. The build has no epilogue (`EPI_LANES = 0`, the
default), so epilogue cases are skipped.

```
python3 fpga/tangnano20k/board.py all axi
python3 fpga/tangnano20k/host/gml_board.py memtest
python3 fpga/tangnano20k/host/gml_board.py regress t4 t4_w4 t4_walk_panel t4_panel t4_fuzz
python3 fpga/tangnano20k/sim/sim_board.py axi t4         # the same in Verilator, with an SDRAM model
```

`fpga/tangnano20k/sim/sim_board.py axi` runs the design against `fpga/tangnano20k/sim/gmlb_sdram_model.sv`, which
stops the simulation on any command or timing the SDRAM does not allow (init order, bank state,
tRCD, tRP, tRC, tWR, tRFC, the refresh interval).

Measured with the same open Gowin toolchain:

| | |
| --- | --- |
| Configuration | `gml_top_axi` T = 4, `EPI_LANES = 0`, `FIFO_DEPTH = 4`, `MACQ_DEPTH = 3`, `MAX_OUT = 4`, `CLK_GATE = 0`, single-beat reads |
| Utilization | LUT4 16,555 / 20,736 (80%), ALU 2,060, DFF 5,320 (34%), MULT9X9 16, IOB 33 + 32 bidirectional |
| Clock | 27 MHz; nextpnr Fmax 32.9 MHz |
| SDRAM memory test | 64 KiB × 3 patterns, 0 bad bytes |
| Regression lists `t4`, `t4_w4`, `t4_walk_panel`, `t4_panel`, `t4_fuzz` | **561 / 561** pass (150 epilogue cases skipped); 2.2–14× the model's cycles (median 7.2×) |
| `axi_burst` (read bursts: `BURST_BEATS = 2`, `LINES = 2`) | LUT4 17,228 (83%), DFF 5,814, Fmax 28.9 MHz; memory test clean, the same lists **561 / 561** (median 6.9× the model's cycles). 4-beat bursts into 4 line slots do not place (LUT4 87%, no legal placement) |

