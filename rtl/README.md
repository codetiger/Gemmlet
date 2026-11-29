# Gemmlet RTL

Synthesizable SystemVerilog for the Gemmlet matrix core (spec: `docs/specification.md`): int8/uint8/int4/uint4 operands, int32, saturating-shift int8, or TFLite-requantized int8 results, T×T tile.

`rtl/files.f` lists the sources in compile order. The top level is `gml_top`.

## Parameters (`gml_top`)

| Parameter | Default | Meaning |
| --- | --- | --- |
| `T` | 8 | Tile size: T×T outputs, T²·D 9×9 multipliers. Power of two, ≥ 4 (checked at elaboration). Memory ports are W = 2·T·D bytes wide. |
| `K_DEPTH` | 1 | Per-beat k-reduction depth multiplier `D` (`1` or `2`, exposed at `HW_CONFIG3[2:1]`). At `D = 2, T = 8`: 128 MACs/cycle on a 256-bit (`W = 32 B`) port, `Kp` padded to a multiple of `8·D = 16`. `MODE[11]` (4-bit B) and `MODE[12]` (`CHAIN_C`) require `K_DEPTH = 1` (`HW_CONFIG[23]` and `HW_CONFIG2[3]` report `0` when `K_DEPTH > 1`). |
| `BANKS` | 2 | Accumulator banks (`2` or `1`, exposed at `HW_CONFIG[22]`). `2`: double-banked `SC` hides tile drain behind the next tile's compute. `1`: single accumulator bank for ultra-compact MCU profiles (`t4_mcu`, `t8_mcu`), stalling `VOUTER_MAC` while the bank drains. |
| `FIFO_DEPTH` | 8 | QA/QB depth in W-byte words. Hides up to `FIFO_DEPTH - 1` cycles of SRAM read latency (`L <= FIFO_DEPTH - 1`, `bench/model/dse.md` §5). |
| `MACQ_DEPTH` | 4 | MAC command queue depth (spec §5.2) |
| `SHARED_PORT` | 0 | 1: drain writes share the read port (single-port SRAM); the core never requests both in one cycle |
| `PROG_BYTES` | 64 | Program buffer size (8 `CFG` + 10-byte kernel = 50 bytes) |
| `WR_ACK` | 0 | 1: a write is complete at its `wr_done_i` pulse, not at its grant (AXI B). FENCE waits for every write response. 0: `wr_done_i` is ignored (tie it to 0 for an SRAM). |
| `PANEL_BYTES` | 0 | Panel buffer (spec §10.9): an A panel (B with the column walk, `MODE[8]`) of at most this many bytes is kept in `rtl/common/gml_sram_1rw.sv` (single-port synchronous `1RW` SRAM wrapper: maps to OpenRAM / FakeRAM / foundry `1RW` macros on ASIC, infers BRAM on FPGA, or clock-gated flops under `FORMAL` / `DEPTH <= 8`) and replayed for the tile row's (column's) later tiles without the memory port. A multiple of W; 0 = none. |
| `MAC_PIPE` | 2 | `2`: product register between multiply and accumulate (default). `1`: none (`HW_CONFIG2[7] = 1`; multiply and accumulate in one cycle for 100 MHz MCU/FPGA targets). `3`: adds a clock-gated stage-1 operand register ahead of the `9×9` multipliers (`HW_CONFIG3[3] = 1`) for `> 1.05 GHz` ASAP7 targets (`t8_mac3`). Model `mac_pipe`. |
| `LOAD_C` | 0 | `1`: enables `OP_LOAD_C` (`0xA`, exposed at `HW_CONFIG3[0]`) for in-core `C += A × B` int32 tile preload and arbitrary-`K` SRAM tiling (the driver's `gml_*_run_acc`, `gml_*_run_ktiled` and `β = 1` BLAS calls), at a load mux on every accumulator bit (about 6k cells at T = 8, `flow/ppa.py`). `0`: omits the C-preload state machine (`OP_LOAD_C` raises `ERR_OPCODE`). |
| `ARITY` | 1 | `gml_top` only, a study build: `0` removes the variable-arity edge-tile scheme (every panel T wide, every `VOUTER_MAC AUTO` the full `T × T × 1` shape, explicit shapes `ERR_OPCODE`, `MODE[12]` reserved and `HW_CONFIG[23] = 0`) so its hardware cost can be measured (flow profile `t8_noarity`, regression `t8_noarity`, model `Params.arity`). Not a product option: the driver packs for `1`. |
| `PERF` | 1 | 1: five 32-bit performance counters, clock-gated while idle. 0: counters omitted and tied to 0 for area-constrained MCUs. |
| `EPI_LANES` | 0 | TFLite int8 epilogue (`MODE[9]`, spec §10.1): values requantized per drain cycle, one 32 × 32 multiply each; divides T. The default 0 builds no epilogue (no lanes, parameter table or tile-column queue): `MODE[9]` and `MODE[10]` are reserved (`ERR_CFG_VAL`) and `HW_CONFIG2[2:1]`, `[19:16]` read 0. T/4 is the inference profile (2 lanes at T = 8; hidden behind the next tile at Kp ≥ 40), T/2 the fastest (`bench/model/dse.md` §13). Each lane is five pipeline stages: a 32-bit add and left shift, the multiply as four 16 × 17 partial products, their sum with the rounding term (one 64-bit adder), the rounding shifts (one 64-bit arithmetic right shifter, shared by the double and single forms, `MODE[10]`), and the zero point and clamp. |
| `WR_OUT_MAX` | 15 | With `WR_ACK`: most writes granted and not yet complete; the core holds back new writes at the limit. |
| `CLK_GATE` | 1 | 1: clock gates (`gml_cg`) on the wide register groups: accumulator banks (one gate per bank and quadrant at every T, open only for an accumulate that reaches the quadrant; with `LOAD_C = 1` one per bank, quadrant and row, so an `OP_LOAD_C` row write clocks only its row; `clear` is decoupled from the gate enable and sets the zero flags instead), product register (one gate per quadrant plane), beat-1 operands (the upper halves only for the half-width or half-height shapes that read them), every queue entry at least 16 bits wide (`clear` decoupled from entry `we`), the drain staging register, the front end's tile counters and its two stream walkers (open on a tile advance or a `STREAM_A` / `STREAM_B`), each program-buffer byte and each `CFG` register. The program-buffer and `CFG` gates sit behind one parent gate each (open for a program write while idle, and for a `CFG` write or clear), so their clock pins do not toggle every cycle. The exact count depends on queue depths and build options. 0: plain enable flops. Same results and cycle timing. |
| `ROOT_CG` | 0 | 1: built-in idle root clock gate (`u_cg_core` in `gml_top*`) gating `gml_core`'s clock once idle (`!busy && !core_pending && !start && !abort && !done` plus a 5-cycle post-idle hold) while keeping `gml_regs` awake for register access. |
| `MEM_ADDR_W` | 32 | Memory port physical address width (`32..64`). When `> 32`, `HW_CONFIG[21]` reads `1` and the idle-writable `ADDR_HI` register (`0x01C`) drives `rd_addr_o[MEM_ADDR_W-1:32]` and `wr_addr_o[MEM_ADDR_W-1:32]` (zero extra flops at `32`). |

`gml_top_axil`, `gml_top_apb`, `gml_top_obi`, `gml_top_axi`, `gml_top_xif` and `gml_top_rocc` add adapter-specific parameters (in addition to forwarding the core parameters above):

| Top | Parameter | Default | Meaning |
| --- | --- | --- | --- |
| `gml_top_axil`, `gml_top_apb`, `gml_top_axi` | `CHECK_PROT` | 0 | 1: reject unprivileged (`AxPROT[0] == 0` / `PPROT[0] == 0`) or non-secure (`AxPROT[1] == 1` / `PPROT[1] == 1`) register accesses with `SLVERR` / `PSLVERR` |
| `gml_top_obi` | `OBI_DATA_W` | 32 | Unified OBI master data bus width in bits (power of two dividing `2T×8`, e.g. 32 or 64 bits for RV32/RV64 OBI crossbars) |
| `gml_top_obi` | `MAX_OUT` | 16 | Core memory transactions in flight (`WR_OUT_MAX = MAX_OUT`) |
| `gml_top_obi` | `WR_RVALID` | 1 | 1: OBI v1.2+ writes return `m_rvalid_i` (`WR_ACK = 1`). 0: SRAM-style OBI where only reads return `m_rvalid_i` (`wr_done` on final sub-beat grant) |
| `gml_top_axi` | `AXI_DATA_W` | `2T × 8` | AXI4 data bus width in bits (power of two dividing `2T×8`, e.g. 32, 64, or native `2T×8`); narrower widths serialize each wide beat across `(2T×8)/AXI_DATA_W` narrow beats |
| `gml_top_axi` | `MAX_OUT` | 16 | AXI transactions in flight per direction; also forces `WR_ACK = 1` and `WR_OUT_MAX = MAX_OUT` on the core |
| `gml_top_axi` | `BURST_BEATS` | 1 | Read burst beats in W-byte words. 1: single-beat INCR per port word. >1: aligned `BURST_BEATS`-beat read bursts through a line buffer. Power of two; `BURST_BEATS × W ≤ 4 KiB` and `BURST_BEATS × ((2T×8)/AXI_DATA_W) ≤ 256` |
| `gml_top_axi` | `WR_BURST_BEATS` | 1 | Coalesced write burst beats in W-byte words. 1: single write per drain word. >1: coalesces consecutive W-byte writes into INCR bursts up to `WR_BURST_BEATS` without crossing 4 KiB (auto-flushed on non-contiguous addresses, `flush_o`, or 3 idle cycles) |
| `gml_top_axi` | `ID_W` | 1 | AXI ID width (`>= 1`; `>= clog2(LINES + WR_IDS)` if `WR_IDS > 0`) |
| `gml_top_axi` | `LINES` | 4 | Read line slots of the burst buffer (`BURST_BEATS > 1`; power of two, `>= 2`) |
| `gml_top_axi` | `WR_IDS` | 0 | 0: every transaction uses ID 0 and responses must return in order (`RID`/`BID` ignored). `> 0` (needs `BURST_BEATS > 1`): line slot `s` reads with `ARID = s` and writes use IDs `LINES .. LINES + WR_IDS - 1`, at most one transaction in flight on each, so the slave may answer IDs in any order and interleave R beats. For fabrics that serialize the transactions of one ID (Chipyard's `AXI4ToTL` + `TLFIFOFixer`, `docs/integration.md` §5) |
| `gml_top_axi` | `AXPROT` / `AXCACHE` / `AXQOS` / `AXREGION` | `3'b000` / `4'b0000` / `4'b0000` / `4'b0000` | Reset defaults of the idle-writable `MEM_ATTR` CSR (`0x038`, `HW_CONFIG3[4] = 1`) driving `m_arprot_o`/`m_awprot_o`, `m_arcache_o`/`m_awcache_o`, `m_arqos_o`/`m_awqos_o`, and `m_arregion_o`/`m_awregion_o` |
| `gml_top_axi` | `USER_W` / `AXUSER` | `0` / `0` | AXI4 `AxUSER` sideband width (`0..32`, exposed at `HW_CONFIG3[10:5]`, port width `max(USER_W, 1)`) and reset default of `MEM_USER` (`0x03C`, driving `m_aruser_o`/`m_awuser_o` for RISC-V IOMMU `device_id`, WorldGuard `WGID`, or SMMU StreamID; ties to `0` with zero flops when `USER_W = 0`) |
| `gml_top_xif` | `X_ID_WIDTH` | 4 | CV-X-IF transaction ID width (`>= 1`) |
| `gml_top_xif` | `X_HARTID_WIDTH` | 1 | CV-X-IF hart ID width (`>= 1`) |
| `gml_top_xif` | `X_ISSUE_REGISTER_SPLIT` | 1 | 1: decoupled `x_issue` and `x_register` handshakes (CVA6). 0: synchronized `x_issue` + `x_register` in one cycle and exact per-ID commit matching (CV32E40X) |
| `gml_top_xif` | `OPCODE` / `FUNCT7` | `7'b0001011` / `7'b0000000` | RISC-V custom opcode (`custom-0`) and funct7 of `gml.wr` / `gml.rd` |
| `gml_top_rocc` | `XLEN` | 64 | RoCC register width (`32` or `64`) |
| `gml_top_rocc` | `CHECK_PRIV` | 0 | 1: reject user-mode (`rocc_status_prv_i == 2'b00`) RoCC register writes and return `0` on reads |
| `gml_top_rocc` | `OPCODE` / `FUNCT7` | `7'b0001011` / `7'b0000000` | RISC-V custom opcode (`custom-0`) and funct7 of `gml.wr` / `gml.rd` (`funct7 = 1` reads `irq_o`) |

## Interfaces

**Register port** (spec §6.4): 32-bit, OBI-style. `reg_gnt_o` is always 1, and read data arrives one cycle after the request (`reg_rvalid_o`). The register map is in the header of `core/gml_regs.sv`. A run is: write the program to `PROG` (0x100), write `CTRL.START`, wait for `STATUS.DONE` or `irq_o`.

**Memory ports** (spec §6.3): OBI-style, W bytes wide.

| Port | Signals | Rules |
| --- | --- | --- |
| Read | `rd_req_o`, `rd_addr_o` → `rd_gnt_i`; `rd_rvalid_i`, `rd_rdata_i` | A request is accepted in a cycle where `req && gnt`. Responses come back in order, any number of cycles later (including the same cycle). `rvalid` has no backpressure: the core only requests when it has room for the response. |
| Write | `wr_req_o`, `wr_addr_o`, `wr_be_o`, `wr_wdata_o` → `wr_gnt_i`; `wr_done_i` | Accepted when `req && gnt`. In int32 mode byte enables are contiguous from the low byte. In int8 mode (`MODE[2]`) a write carries one T-byte tile row in the low or high half of the W-byte word, so the strobes are contiguous within that half but may start at byte T. `wr_done_i`: one pulse per completed write when `WR_ACK = 1`, else tie to 0. `bus_err_i`: a pulse per error response from an interconnect (sets `STATUS.BUS_ERR`), else tie to 0. |

Requests never depend combinationally on `gnt`, and an ungranted request stays asserted with the same address and data until granted (OBI request stability; START, ABORT or a fatal program error `STATUS.ERROR = 1` drops it). All addresses are W-aligned: the program must keep `A_BASE`, `B_BASE`, `C_BASE` and `C_LD` multiples of W, otherwise the core stops with `ERR_ALIGN`.

**`idle_o`** (`gml_top`): high while no run is active and nothing is in flight in the core or on `ext_pending_i` (`STATUS.BUSY = 0` and `PENDING = 0`). Adapters that add idle-writable registers gate their writes with it (`gml_attr_regs` in `gml_top_axi`).

**Optional input ports:** `ext_pending_i` and `test_en_i` (`gml_top*`), `flush_i` (`gml_axi_mem`), and `m_err_i` (`gml_obi_mem`) default to 0. Tools that reject input port defaults (Verilator 5.022) build with `GML_NO_PORT_DEFAULTS` defined, which drops the defaults; then connect those ports.

**Memory contract:** A, B and C must not overlap, the host must not write them while `BUSY`, and the core is not coherent with a host cache. See [`docs/integration.md`](../docs/integration.md).

**DFT:** `test_en_i` is threaded from `gml_top*` through every `gml_cg` / `gml_icg` instance (`en_i || test_en_i` in simulation/generic synthesis, and `.SE(test_en_i)` on `OPENROAD_CLKGATE` in ORFS). Replace `gml_icg` with your foundry's technology ICG cell and wire `test_en_i` to the SoC scan-enable signal.

**Timing against the model:** with an SRAM that always grants and answers L cycles after the request, the core matches the cycle model run with `mem_latency = L + 1`, cycle for cycle (`verif/`).

## Blocks

| File | Block |
| --- | --- |
| `core/gml_pkg.sv` | Opcodes, config register indices, error codes, internal command formats |
| `common/gml_icg.sv` | Clock-gating cell: latch + AND model for simulation and generic synthesis; `OPENROAD_CLKGATE` (the PDK cell) in the ORFS flow. An SoC flow replaces this file with its own library ICG cell (connecting scan/test enable `TE`/`SE` to the SoC scan-mode signal for DFT). |
| `common/gml_cg.sv` | Clock gate for one register group (`gml_icg`, or the clock itself when `EN = 0`) |
| `common/gml_sram_1rw.sv` | Portable single-port synchronous `1RW` SRAM wrapper for `PANEL_BYTES`: maps to `sky130_sram_1rw1r_128x256_8` (`GML_SRAM_SKY130`), ASAP7 FakeRAM macros (`GML_SRAM_ASAP7`), clock-gated flops (`FORMAL` / `GML_SRAM_FLOPS` / `DEPTH <= 8`), or inferred FPGA block RAM (default). |
| `common/gml_fifo.sv` | Ring-buffer FIFO, 1 push / up to 2 pops per cycle, optional per-entry clock gates, optional registered heads (`REG_HEADS`: the MAC command queue, whose heads select the array's operands). Formally proved (`verif/formal`). |
| `core/gml_frontend.sv` | Decoder, 2-level zero-overhead loop stack, tile walker, stream command counters. No multipliers: tile addresses are running offsets (halved for B panels with 4-bit B, `MODE[11]`). |
| `core/gml_stream.sv` | A/B panel walkers, round-robin read arbitration with credits, response tags, shared-port arbitration, the optional panel buffer (on its A side; with `MODE[8]` `gml_core` feeds B through that side) |
| `core/gml_mac_array.sv` | Per-quadrant operand select, T² 9×9 multipliers (each a 7×7 product plus per-operand correction rows, one partial-product tree), product register, accumulator cells (2 banks; one 32-bit carry-propagate adder per cell) |
| `core/gml_requant_pre.sv`, `gml_requant_mul.sv`, `gml_requant_sum.sv`, `gml_requant_post.sv`, `gml_requant_out.sv` | The five stages of one TFLite epilogue lane (bias add, shift clamp and left shift; the partial products of the multiply by M0; their sum with the rounding term; rounding high multiply and rounding right shift, or with `MODE[10]` the single rounding; zero point, clamp). Proved equal to TFLite's output stage in both forms (`verif/formal/gml_requant.sby`) |
| `core/gml_drain.sv` | Drain sequencer: the TFLite epilogue lanes (`MODE[9]`: five stages, `gml_requant_pre`, `_mul`, `_sum`, `_post`, `_out`, into a T-byte row buffer, all held while a row waits for `gnt`), one CPA stage, staging register, aligned writes with byte enables, bank clear |
| `core/gml_ldc.sv` | `OP_LOAD_C` row writer (`LOAD_C = 1`): reads a tile's int32 C rows from (`C_BASE`, `C_LD`), at most `FIFO_DEPTH` in flight, into the active bank, columns past the tile as 0 |
| `core/gml_epi_fetch.sv` | Epilogue parameter fetch (`EPI_LANES > 0`): a tile column's 5 port words into a T × 9-byte register, ahead of A/B reads, one clock gate per word |
| `core/gml_core.sv` | Wires the blocks together: the tile-column FIFO beside the MAC command queue (epilogue), MAC command control (at most one `ZERO_C`/`SWAP_C` plus one `VOUTER_MAC` per cycle), the 4-bit B unpack (`MODE[11]`: nibbles sign-extended per `MODE[1]` into the array's byte lanes; a full-row shape uses half a QB word, the next one the other half), halt detection, errors, performance counters |
| `core/gml_regs.sv` | Register port and program buffer |
| `core/gml_top.sv` | Registers + core |
| `adapters/gml_axil_regs.sv` | AXI4-Lite slave to the register port: one transaction at a time, reads and writes alternate when both wait, B / R after the register port's response. Formally proved (`verif/formal/gml_axil_regs.sby`). |
| `adapters/gml_apb_regs.sv`, `gml_top_apb.sv` | AMBA APB3/APB4 slave (`PSEL`/`PENABLE`/`PREADY`, `PSTRB`, `PPROT` with `CHECK_PROT`) to the register port; 0 wait states (`PREADY = 1` in the `ACCESS` phase); memory ports native. Formally proved (`verif/formal/gml_apb_regs.sby`), regression `t8_apb` and `t8_apb_prot`. |
| `adapters/gml_obi_mem.sv`, `gml_top_obi.sv` | Unified OBI v1.x memory master & width downsizer (`OBI_DATA_W` dividing `2T×8`, e.g. 32 or 64 bits; `WR_RVALID = 1` or `0`): arbitrates read and write ports round-robin onto one OBI master and serializes wide transfers across narrow beats, draining orphans cleanly. Formally proved (`verif/formal/gml_obi_mem.sby`), regression `t8_obi_32` and `t8_obi_64_sram`. |
| `adapters/gml_attr_regs.sv` | `MEM_ATTR` / `MEM_USER` bus-attribute registers for `gml_top_axi`: snoops the register port, adds its values and `HW_CONFIG3[10:4]` into `gml_top`'s read data, and drives the AXI master's `AxPROT`/`AxCACHE`/`AxQOS`/`AxREGION`/`AxUSER` |
| `adapters/gml_axi_mem.sv` | AXI4 master for the memory ports: parameter checks, the `AxPROT`..`AxUSER` sidebands, RREADY / BREADY always 1, `bus_err_o` (`STATUS.BUS_ERR`) and `pending_o`, around the three blocks below. Native or narrow `AXI_DATA_W` (32/64/`2T×8` bits), `MEM_ADDR_W` (32..64 bits). Formally proved (`verif/formal/gml_axi_mem.sby`). |
| `adapters/gml_axi_rd.sv` | Its read channel: single-beat reads with orphan drain, or the `LINES`-slot `BURST_BEATS`-beat read line buffer (hits, invalidation on a core write to a line and on `flush_i`; ARID per slot with `WR_IDS > 0`) |
| `adapters/gml_axi_wr.sv` | Its write channel: single-beat writes, or `WR_BURST_BEATS`-beat coalesced INCR write bursts (4 KiB-bounded, flushed on a non-contiguous address, `flush_i` or idle); `wr_done` from B, in order |
| `adapters/gml_axi_narrow.sv` | Its narrow-bus stage (`AXI_DATA_W < 2T×8`): each wide AR/R and AW/W beat as `RATIO` narrow AXI4 beats |
| `adapters/gml_top_axi.sv` | `gml_top` for an AXI SoC: AXI4-Lite registers + AXI4 memory master (`AXI_DATA_W`, `BURST_BEATS`, `WR_BURST_BEATS`, `MEM_ADDR_W`, `ID_W`, `LINES`, `WR_IDS`, `USER_W`, `AXPROT`, `AXCACHE`, `AXQOS`, `AXREGION`, `AXUSER`), `WR_ACK = 1`, and `gml_attr_regs` (`MEM_ATTR` `0x038`, `MEM_USER` `0x03C` and their `HW_CONFIG3` bits, beside `gml_top`'s register port, writable while `gml_top`'s `idle_o`). Regression configurations `t8_axi`, `t8_axi_burst`, `t8_axi_ids`, `t8_axi_ids8`, `t8_axi_wburst`, `t8_axi_narrow32`, `t8_axi_narrow64_ids`, `t8_axi_addr64` and `t8_axi_user`. |
| `adapters/gml_top_axil.sv` | `gml_top` with the AXI4-Lite register port; memory ports native (for tightly coupled SRAM). Regression configuration `t8_axil`. |
| `adapters/gml_xif_regs.sv` | Ratified CORE-V-XIF v1.0 coprocessor adapter to the register port: `gml.wr rs1, rs2` (`register[rs1] = rs2`) and `gml.rd rd, rs1` (`rd = register[rs1]`), R-type, `custom-0`, funct7 0, funct3 0 / 1 (`X_ID_WIDTH`, `X_HARTID_WIDTH`, `X_ISSUE_REGISTER_SPLIT = 1` for CVA6 or `0` for CV32E40X, `OPCODE`, `FUNCT7`). Commit-gated register access, one result per committed instruction. Formally proved (`verif/formal/gml_xif_regs.sby`), co-simulated with both OpenHW `CV32E40X` (`RV32IM`) and `CVA6` (`RV64GC`) RTL (`bench/xif/`). |
| `adapters/gml_top_xif.sv` | `gml_top` with CV-X-IF register access; memory ports native (or paired with `gml_obi_mem`). Regression configurations `t8_xif` and `t8_xif_sync`. |
| `adapters/gml_rocc_regs.sv`, `gml_top_rocc.sv` | Rocket Custom Coprocessor (`custom-0` RoCC, `XLEN = 32` or `64`, optional `CHECK_PRIV`) instruction/response adapter to the register port (`gml.wr`, `gml.rd`, `gml_rocc_irq`), `rocc_busy_o` from `STATUS.BUSY \| STATUS.PENDING`, `rocc_interrupt_o` from `irq_o`. Formally proved (`verif/formal/gml_rocc_regs.sby`), validated on Chipyard Rocket (`bench/chipyard/gemmlet/`), regression `t8_rocc` and `t8_rocc_priv32`. |

## Coding rules

The RTL must pass `verilator --lint-only -Wall` and Yosys `read_verilog -sv` with no warnings (`make rtl-lint`). That rules out several constructs in Yosys:

- Refer to package items with their full name (`gml_pkg::OP_CFG`). Don't use `import`.
- No `return`: assign to the function name instead.
- No `$bits()` of a type. Use the width constants in `gml_pkg`.
- No `break` or `continue`.
- No unary operator directly before a size cast: write `~(32'(x))`, not `~32'(x)`. The Yosys in the pinned ORFS reads `~32'(x)` as a cast to the size `~32` and elaborates it as `32'(x)` without a warning (`tools/check_rtl_subset.py`, part of `make rtl-lint`).

Clock-gated registers follow one pattern, so that a gate can only remove clock edges where the register would not change:

```systemverilog
gml_cg #(.EN(GATE)) u_cg (.clk_i, .en_i(we), .test_en_i, .gclk_o(gclk));
always_ff @(posedge gclk) if (we || GATE) q <= d;
```

With `GATE = 0` the clock passes through and `we` is an ordinary enable; that is the form the core proofs check (`CLK_GATE = 0`). `verif/formal/gml_cg.sby` proves the template itself (with the `gml_icg` latch model, multiclock) equal to an enable flop, with and without an asynchronous reset, and that the gated clock never rises without the clock; `verif/formal/check_cg_pattern.py` checks that every gated register uses the template. The regression runs both forms (`t8_no_clock_gating`), and fails if a gate is stuck open. Generic synthesis (`make synth-check`) keeps `gml_icg` as its own module and allows latches only there.
