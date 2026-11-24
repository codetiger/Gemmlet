# Gemmlet RTL

Synthesizable SystemVerilog for the Gemmlet matrix core (spec: `docs/specification.md`): int8/uint8/int4/uint4 operands, int32, saturating-shift int8, or TFLite-requantized int8 results, T×T tile.

`rtl/files.f` lists the sources in compile order. The top level is `gml_top`.

## Parameters (`gml_top`)

| Parameter | Default | Meaning |
| --- | --- | --- |
| `T` | 8 | Tile size: T×T outputs, T² 9×9 multipliers. Power of two, ≥ 4 (checked at elaboration). Memory ports are W = 2T bytes wide. |
| `FIFO_DEPTH` | 8 | QA/QB depth in W-byte words. Hides up to `FIFO_DEPTH - 1` cycles of SRAM read latency (`L <= FIFO_DEPTH - 1`, `bench/model/dse.md` §5). |
| `MACQ_DEPTH` | 4 | MAC command queue depth (spec §5.2) |
| `SCMD_DEPTH` | 2 | Stream command queue depth |
| `SHARED_PORT` | 0 | 1: drain writes share the read port (single-port SRAM); the core never requests both in one cycle |
| `PROG_BYTES` | 64 | Program buffer size (8 `CFG` + 10-byte kernel = 50 bytes) |
| `WR_ACK` | 0 | 1: a write is complete at its `wr_done_i` pulse, not at its grant (AXI B). FENCE waits for every write response. 0: `wr_done_i` is ignored (tie it to 0 for an SRAM). |
| `PANEL_BYTES` | 0 | Panel buffer (spec §10.9): an A panel (B with the column walk, `MODE[8]`) of at most this many bytes is kept as it is read and replayed for the tile row's (column's) later tiles without the memory port. A multiple of 2T; 0 = none. Flops for now (about `8 × PANEL_BYTES` of them; the regression covers up to 2048 bytes); same results, fewer reads, and cycles change only where the port was the limit. |
| `MAC_PIPE` | 2 | 2: product register between multiply and accumulate. 1: none (the 64 × 17-bit register at T = 8 goes); multiply and accumulate in one cycle, a longer critical path. Model `mac_pipe`. |
| `PERF` | 1 | 1: five 32-bit performance counters, clock-gated while idle. 0: counters omitted and tied to 0 for area-constrained MCUs. |
| `EPI_LANES` | 0 | TFLite int8 epilogue (`MODE[9]`, spec §10.1): values requantized per drain cycle, one 32 × 32 multiply each; divides T. The default 0 builds no epilogue (no lanes, parameter table or tile-column queue): `MODE[9]` and `MODE[10]` are reserved (`ERR_CFG_VAL`) and `HW_CONFIG2[2:1]`, `[19:16]` read 0. T/4 is the inference profile (2 lanes at T = 8; hidden behind the next tile at Kp ≥ 40), T/2 the fastest (`bench/model/dse.md` §13). Each lane is five pipeline stages: a 32-bit add and left shift, the multiply as four 16 × 17 partial products, their sum with the rounding term (one 64-bit adder), the rounding shifts (one 64-bit arithmetic right shifter, shared by the double and single forms, `MODE[10]`), and the zero point and clamp. |
| `WR_OUT_MAX` | 15 | With `WR_ACK`: most writes granted and not yet complete; the core holds back new writes at the limit. |
| `CLK_GATE` | 1 | 1: clock gates (`gml_cg`) on the wide register groups: accumulator banks (one gate per bank and quadrant, open only for an accumulate that reaches the quadrant; a clear sets the quadrant's zero flag instead of writing the bank), product register, beat-1 operands (the upper halves only for the half-width or half-height shapes that read them), every queue entry at least 16 bits wide, drain staging register, each program-buffer byte and each `CFG` register. The program-buffer and `CFG` gates sit behind one parent gate each (open for a program write while idle, and for a `CFG` write or clear), so their clock pins do not toggle every cycle. The exact count depends on queue depths and build options. 0: plain enable flops. Same results and cycle timing. |
| `ACC_FORM` | `gml_pkg::ACC_CPA` | Accumulator cell (spec §10.2): `ACC_CPA` one 32-bit value with a carry-propagate adder in the loop (the default: smaller and lower energy after place and route), or `ACC_CSA` carry-save (sum, carry) with T CPA lanes at the drain (twice the accumulator state). Same results and cycle timing. |

`gml_top_axil`, `gml_top_axi` and `gml_top_xif` add adapter-specific parameters (in addition to forwarding the core parameters above):

| Top | Parameter | Default | Meaning |
| --- | --- | --- | --- |
| `gml_top_axil`, `gml_top_axi` | `CHECK_PROT` | 0 | 1: reject unprivileged (`AxPROT[0] == 0`) or non-secure (`AxPROT[1] == 1`) AXI4-Lite accesses with `SLVERR` (`2'b10`) |
| `gml_top_axi` | `MAX_OUT` | 16 | AXI transactions in flight per direction; also forces `WR_ACK = 1` and `WR_OUT_MAX = MAX_OUT` on the core |
| `gml_top_axi` | `BURST_BEATS` | 1 | Read burst beats. 1: single-beat INCR per port word. >1: aligned `BURST_BEATS`-beat read bursts through a line buffer. Power of two; `BURST_BEATS × W` must not cross a 4 KiB boundary |
| `gml_top_axi` | `ID_W` | 1 | AXI ID width (`>= 1`; `>= clog2(LINES + WR_IDS)` if `WR_IDS > 0`) |
| `gml_top_axi` | `LINES` | 4 | Read line slots of the burst buffer (`BURST_BEATS > 1`; power of two, `>= 2`) |
| `gml_top_axi` | `WR_IDS` | 0 | 0: every transaction uses ID 0 and responses must return in order (`RID`/`BID` ignored). `> 0` (needs `BURST_BEATS > 1`): line slot `s` reads with `ARID = s` and writes use IDs `LINES .. LINES + WR_IDS - 1`, at most one transaction in flight on each, so the slave may answer IDs in any order and interleave R beats. For fabrics that serialize the transactions of one ID (Chipyard's `AXI4ToTL` + `TLFIFOFixer`, `docs/integration.md` §5) |
| `gml_top_axi` | `AXPROT` / `AXCACHE` / `AXQOS` | `3'b000` / `4'b0000` / `4'b0000` | Constant `AxPROT`, `AxCACHE`, `AxQOS` values; `AxREGION` is tied to 0 |
| `gml_top_xif` | `X_ID_WIDTH` | 4 | CV-X-IF transaction ID width (`>= 1`) |
| `gml_top_xif` | `OPCODE` / `FUNCT7` | `7'b0001011` / `7'b0000000` | RISC-V custom opcode (`custom-0`) and funct7 of `gml.wr` / `gml.rd` |
| `gml_top_xif` | `X_HARTID_WIDTH` | 1 | CV-X-IF hart ID width (`>= 1`) |

## Interfaces

**Register port** (spec §6.4): 32-bit, OBI-style. `reg_gnt_o` is always 1, and read data arrives one cycle after the request (`reg_rvalid_o`). The register map is in the header of `core/gml_regs.sv`. A run is: write the program to `PROG` (0x100), write `CTRL.START`, wait for `STATUS.DONE` or `irq_o`.

**Memory ports** (spec §6.3): OBI-style, W bytes wide.

| Port | Signals | Rules |
| --- | --- | --- |
| Read | `rd_req_o`, `rd_addr_o` → `rd_gnt_i`; `rd_rvalid_i`, `rd_rdata_i` | A request is accepted in a cycle where `req && gnt`. Responses come back in order, any number of cycles later (including the same cycle). `rvalid` has no backpressure: the core only requests when it has room for the response. |
| Write | `wr_req_o`, `wr_addr_o`, `wr_be_o`, `wr_wdata_o` → `wr_gnt_i`; `wr_done_i` | Accepted when `req && gnt`. In int32 mode byte enables are contiguous from the low byte. In int8 mode (`MODE[2]`) a write carries one T-byte tile row in the low or high half of the W-byte word, so the strobes are contiguous within that half but may start at byte T. `wr_done_i`: one pulse per completed write when `WR_ACK = 1`, else tie to 0. `bus_err_i`: a pulse per error response from an interconnect (sets `STATUS.BUS_ERR`), else tie to 0. |

Requests never depend combinationally on `gnt`, and an ungranted request stays asserted with the same address and data until granted (OBI request stability; START, ABORT or a fatal program error `STATUS.ERROR = 1` drops it). All addresses are W-aligned: the program must keep `A_BASE`, `B_BASE`, `C_BASE` and `C_LD` multiples of W, otherwise the core stops with `ERR_ALIGN`.

**Optional input ports:** `ext_pending_i` (`gml_top*`) and `flush_i` (`gml_axi_mem`) default to 0. Tools that reject input port defaults (Verilator 5.022) build with `GML_NO_PORT_DEFAULTS` defined, which drops the defaults; then connect those ports.

**Memory contract:** A, B and C must not overlap, the host must not write them while `BUSY`, and the core is not coherent with a host cache. See [`docs/integration.md`](../docs/integration.md).

**DFT:** `gml_icg` is a simulation/generic-synthesis model with no test enable. For scan, replace it with the target library's ICG cell and connect its test enable to the SoC scan-mode signal. `gml_cg` then needs the same port added; the pattern check in `verif/formal/check_cg_pattern.py` must be kept in sync.

**Timing against the model:** with an SRAM that always grants and answers L cycles after the request, the core matches the cycle model run with `mem_latency = L + 1`, cycle for cycle (`verif/`).

## Blocks

| File | Block |
| --- | --- |
| `core/gml_pkg.sv` | Opcodes, config register indices, error codes, internal command formats |
| `common/gml_icg.sv` | Clock-gating cell: latch + AND model for simulation and generic synthesis; `OPENROAD_CLKGATE` (the PDK cell) in the ORFS flow. An SoC flow replaces this file with its own library ICG cell (connecting scan/test enable `TE`/`SE` to the SoC scan-mode signal for DFT). |
| `common/gml_cg.sv` | Clock gate for one register group (`gml_icg`, or the clock itself when `EN = 0`) |
| `common/gml_fifo.sv` | Ring-buffer FIFO, 1 push / up to 2 pops per cycle, optional per-entry clock gates, optional registered heads (`REG_HEADS`: the MAC command queue, whose heads select the array's operands). Formally proved (`verif/formal`). |
| `core/gml_frontend.sv` | Decoder, 2-level zero-overhead loop stack, tile walker, stream command counters. No multipliers: tile addresses are running offsets (halved for B panels with 4-bit B, `MODE[11]`). |
| `core/gml_stream.sv` | A/B panel walkers, round-robin read arbitration with credits, response tags, shared-port arbitration, the optional panel buffer (on its A side; with `MODE[8]` `gml_core` feeds B through that side) |
| `core/gml_mac_array.sv` | Per-quadrant operand select, T² 9×9 multipliers (each a 7×7 product plus per-operand correction rows, one partial-product tree), product register, accumulator cells (2 banks; 32-bit adders, or carry-save with T CPA lanes on the drain read port) |
| `core/gml_requant_pre.sv`, `gml_requant_mul.sv`, `gml_requant_sum.sv`, `gml_requant_post.sv`, `gml_requant_out.sv` | The five stages of one TFLite epilogue lane (bias add, shift clamp and left shift; the partial products of the multiply by M0; their sum with the rounding term; rounding high multiply and rounding right shift, or with `MODE[10]` the single rounding; zero point, clamp). Proved equal to TFLite's output stage in both forms (`verif/formal/gml_requant.sby`) |
| `core/gml_drain.sv` | Drain sequencer: the TFLite epilogue lanes (`MODE[9]`: five stages, `gml_requant_pre`, `_mul`, `_sum`, `_post`, `_out`, into a T-byte row buffer, all held while a row waits for `gnt`), one CPA stage, staging register, aligned writes with byte enables, bank clear |
| `core/gml_core.sv` | Epilogue parameter fetch (a tile column's 5 port words into a T × 9-byte register, ahead of A/B reads; a tile-column FIFO beside the MAC command queue), MAC command control (at most one `ZERO_C`/`SWAP_C` plus one `VOUTER_MAC` per cycle), the 4-bit B unpack (`MODE[11]`: nibbles sign-extended per `MODE[1]` into the array's byte lanes; a full-row shape uses half a QB word, the next one the other half), halt detection, errors, performance counters |
| `core/gml_regs.sv` | Register port and program buffer |
| `core/gml_top.sv` | Registers + core |
| `adapters/gml_axil_regs.sv` | AXI4-Lite slave to the register port: one transaction at a time, reads and writes alternate when both wait, B / R after the register port's response. Formally proved (`verif/formal/gml_axil_regs.sby`). |
| `adapters/gml_axi_mem.sv` | AXI4 master for the memory ports: single-beat INCR per port word (`BURST_BEATS = 1`, default) or a 2-stream read line buffer issuing aligned `BURST_BEATS`-beat INCR bursts (`BURST_BEATS > 1`, invalidated on `flush_i` at START/ABORT and on core writes to the same line), RREADY / BREADY always 1, `wr_done` from B. Finishes and discards a request the core drops at START / ABORT / error. An error response to a live core transaction pulses `bus_err_o` (`STATUS.BUS_ERR`). Formally proved (`verif/formal/gml_axi_mem.sby` at `W = 4`, `MAX_OUT = 3`: unbounded at `BURST_BEATS = 1`; at `BURST_BEATS = 2` unbounded except read data, which is unbounded at `MAX_OUT = 1` and checked to BMC depth 10 at `MAX_OUT = 3`). |
| `adapters/gml_top_axi.sv` | `gml_top` for an AXI SoC: AXI4-Lite registers + AXI4 memory master, `WR_ACK = 1`. The master exposes `AxPROT`/`AxCACHE`/`AxQOS`/`AxREGION` with constant values, and `AxID` = 0 unless `WR_IDS > 0` (an ID per read line slot and per write); configure them with `ID_W`/`LINES`/`WR_IDS`/`AXPROT`/`AXCACHE`/`AXQOS`. Regression configurations `t8_axi`, with `BURST_BEATS = 4` `t8_axi_burst`, and with `WR_IDS > 0` against an out-of-order slave `t8_axi_ids` and `t8_axi_ids8`. |
| `adapters/gml_top_axil.sv` | `gml_top` with the AXI4-Lite register port; memory ports native (for tightly coupled SRAM). Regression configuration `t8_axil`. |
| `adapters/gml_xif_regs.sv` | CV-X-IF coprocessor adapter (`core-v-xif` commit `8a46f9a` subset) to the register port: `gml.wr rs1, rs2` (register[rs1] = rs2) and `gml.rd rd, rs1` (rd = register[rs1]), R-type, custom-0, funct7 0, funct3 0 / 1 (`X_ID_WIDTH`, `X_HARTID_WIDTH`, `OPCODE`, `FUNCT7` parameters). One instruction at a time; the register access happens only after commit, so killed instructions have no effect; one result per committed instruction, after the register port's response. Issue / register / commit / result fields flattened (connect the core's x-interface structs). Formally proved (`verif/formal/gml_xif_regs.sby`). |
| `adapters/gml_top_xif.sv` | `gml_top` with the CV-X-IF register access; memory ports native. Regression configuration `t8_xif` (operand and commit transactions in random order and delay, a killed speculative copy and a foreign instruction before every write). |

## Coding rules

The RTL must pass `verilator --lint-only -Wall` and Yosys `read_verilog -sv` with no warnings (`make rtl-lint`). That rules out several constructs in Yosys:

- Refer to package items with their full name (`gml_pkg::OP_CFG`). Don't use `import`.
- No `return`: assign to the function name instead.
- No `$bits()` of a type. Use the width constants in `gml_pkg`.
- No `break` or `continue`.

Clock-gated registers follow one pattern, so that a gate can only remove clock edges where the register would not change:

```systemverilog
gml_cg #(.EN(GATE)) u_cg (.clk_i, .en_i(we), .gclk_o(gclk));
always_ff @(posedge gclk) if (we || GATE) q <= d;
```

With `GATE = 0` the clock passes through and `we` is an ordinary enable; that is the form the core proofs check (`CLK_GATE = 0`). `verif/formal/gml_cg.sby` proves the template itself (with the `gml_icg` latch model, multiclock) equal to an enable flop, with and without an asynchronous reset, and that the gated clock never rises without the clock; `verif/formal/check_cg_pattern.py` checks that every gated register uses the template. The regression runs both forms (`t8_no_clock_gating`), and fails if a gate is stuck open. Generic synthesis (`make synth-check`) keeps `gml_icg` as its own module and allows latches only there.
