<!-- SPDX-FileCopyrightText: 2026 Harishankar Narayanan -->
<!-- SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary -->

# Integrating the Gemmlet core into an SoC

This is the integration contract for Gemmlet. The architecture and register map are in
[`docs/specification.md`](specification.md) §6; the verification scope is in
[`docs/verification.md`](verification.md). If something here conflicts with the RTL, the RTL wins and
this page is the bug.

## 1. What you are integrating

`gml_top` contains the register port and the matrix core. It has two native memory ports and one
32-bit register port. It does not include a bus adapter, an operand SRAM, a clock/reset controller,
or a DFT wrapper.

| Top | Use |
| --- | --- |
| `gml_top` | Native memory ports, register port exposed. Pair with your own bus bridge and tightly coupled SRAM. |
| `gml_top_axil` | `gml_top` + AXI4-Lite register slave; memory ports stay native (SRAM). |
| `gml_top_apb` | `gml_top` + AMBA APB3/APB4 register slave (`PSTRB`, `PPROT`, 0 wait states); memory ports stay native (SRAM). |
| `gml_top_obi` | `gml_top` + native 32-bit OBI register slave + unified `OBI_DATA_W`-bit OBI v1.x memory master (`gml_obi_mem`, e.g. 32 or 64-bit for CV32E40P/X, Ibex, PULP). |
| `gml_top_axi` | `gml_top` + AXI4-Lite registers + AXI4 memory master (`AXI_DATA_W` = 32, 64 or `2T×8` bits; `MEM_ADDR_W` = 32..64; read line bursts and coalesced write bursts). Use for a bus-attached SoC. |
| `gml_top_xif` | `gml_top` + ratified CORE-V-XIF v1.0 register access (`X_ISSUE_REGISTER_SPLIT = 1` for CVA6, `0` for CV32E40X); memory ports native or paired with `gml_obi_mem` (`bench/xif/`). |
| `gml_top_rocc` | `gml_top` + Rocket Custom Coprocessor (`custom-0` RoCC, `XLEN = 32` or `64`, optional `CHECK_PRIV`) register access (`-DGML_ROCC`); memory ports native or paired with `gml_axi_mem` (`bench/chipyard/gemmlet/`). |

The core is a coprocessor: the host writes a 50-byte program, starts it, and waits for `DONE` or the
interrupt. Standard EDA and IP-packaging collateral ships alongside the RTL: `gemmlet.core`
(FuseSoC), `Bender.yml` (PULP/ETH Bender), `hw/gemmlet.rdl` (SystemRDL 2.0), `hw/gemmlet.svd`
(CMSIS-SVD), `hw/gemmlet_axi.xml` (IEEE 1685-2014 IP-XACT component for `gml_top_axi`), and
`hw/devicetree/` (`gemmlet,gml-1.yaml` + `gemmlet.dtsi`), cross-checked in CI by
`tools/check_packaging.py` (file lists, register offsets and bit fields, ports). Drop-in CBLAS (`sw/gml_blas.h`) and CMSIS-NN / TFLite Micro
(`sw/gml_cmsis_nn.h`) wrappers are included in `sw/`.

## 2. Clock, reset and power

- One clock domain. `clk_i` is the core clock; `rst_ni` is asynchronous and active low. Synchronize
  reset release to `clk_i` in the SoC. In `gml_top_axi` / `gml_top_obi`, the memory master must be
  reset in the same domain as the interconnect; resetting it alone while a transaction is in flight
  violates the bus handshake rules.
- **Built-in root clock gating (`ROOT_CG = 1`).** Setting `ROOT_CG = 1` on `gml_top*` instantiates an
  internal root clock gate (`u_cg_core`) that shuts off `gml_core`'s clock once idle (`!busy &&
  !core_pending && !start && !abort && !done` plus a 5-cycle post-idle hold) while keeping `gml_regs`
  clocked for zero-latency register access. `STATUS.PENDING = 0` (`STATUS[4] = 0`) marks full core +
  adapter quiescence.
- **DFT scan-enable (`test_en_i`).** Optional `test_en_i` (defaults to `0` unless `GML_NO_PORT_DEFAULTS`
  is defined) is threaded through `gml_top*` and every `gml_cg` / `gml_icg` cell (`en_i || test_en_i`
  in simulation/generic synthesis; `.SE(test_en_i)` on `OPENROAD_CLKGATE` in ORFS). Replace
  `rtl/common/gml_icg.sv` with your foundry's technology ICG cell and connect `test_en_i` to your SoC
  scan-enable signal.
- The operand SRAM is outside `gml_top`. Its clock and power are your responsibility.

## 3. Register port

OBI-style: `reg_req_i`/`reg_gnt_o`, `reg_addr_i[11:0]`, `reg_we_i`, `reg_be_i[3:0]`,
`reg_wdata_i[31:0]`, `reg_rvalid_o`, `reg_rdata_o[31:0]`, `irq_o`. `reg_gnt_o` is always 1 and read
data returns one cycle after the request. The map is in [`docs/specification.md`](specification.md)
§6.4 and the header of `rtl/core/gml_regs.sv`.

Address decoding uses word index `reg_addr_i[11:2]` (`reg_addr_i[1:0]` is ignored). Reads of
write-only (`CTRL`) or unmapped offsets return `0` without side effects; writes to read-only or
unmapped offsets are ignored (`reg_be_i` is honored on `PROG` writes and require `reg_be_i[0]` on
control/IRQ writes). In `gml_axil_regs`, `BRESP`/`RRESP` is `OKAY` (`2'b00`) by default; setting
`CHECK_PROT = 1` rejects unprivileged (`AxPROT[0] == 0`) or non-secure (`AxPROT[1] == 1`) accesses
with `SLVERR` (`2'b10`) without forwarding `reg_req_o`.

Software sequence:

1. Read `ID` (`0x000`); expect `0x474D_0001`.
2. Read `HW_CONFIG` (`0x004`) to get T, FIFO depth, MAC queue depth, shared port and program-buffer
   size, and `HW_CONFIG2` (`0x018`) for the features and build options (below). Do not hard-code
   these.
3. Write the program to `PROG` (`0x100`). Writes while `BUSY` are ignored.
4. Write `CTRL.START` (`0x008`). `START` clears `STATUS` (and pulses `flush_o` to invalidate any
   adapter read line buffer), but does **not** clear `IRQ_STATUS`; clear stale `IRQ_STATUS` bits
   (`0x014`, W1C) before unmasking `IRQ_EN` if a previous run left them set.
5. Poll `STATUS.DONE` or wait for `irq_o` (`IRQ_EN` bit 0).
6. Read `STATUS.ERROR` and `STATUS[11:8]`; read `STATUS.BUS_ERR` separately.
7. Read C only after `DONE`, `STATUS.PENDING = 0` (`STATUS[4] = 0`), and no error/bus error. With
   `WR_ACK = 1`, `DONE` also means all core writes have their responses.

`START` while `BUSY` or `PENDING` is ignored by the C driver (`GML_ERR_BUSY`). `ABORT` clears `BUSY`
and pulses `flush_o`, but does not set `DONE`. After an error or `ABORT`, poll `STATUS.PENDING = 0`
(`STATUS[4] = 0`) so all in-flight read tags, `WR_ACK` write responses, and adapter transactions
have drained before starting a new run or reusing A/B/C memory. Performance counters (`PERF_*`,
`0x020`–`0x030`) are 32-bit wrapping counters cleared at `START`.

### Interrupts

`irq_o = |(IRQ_STATUS & IRQ_EN)`. `IRQ_STATUS` is write-1-to-clear (hardware set wins over a
same-cycle W1C on the same bit). Bits: 0 done, 1 error, 2 bus error (when `STATUS.ERROR` is set at
the end of a run, both bit 1 and bit 0 latch). A typical handler masks the CPU's interrupt enable or
clears `IRQ_STATUS` and wakes the waiting thread; `gml_set_wait_fn(wait_fn, user)` in `sw/gml.c`
automates clearing/enabling `IRQ_EN = 0x7` around `START` for `wfi` or RTOS sleep (`bench/xif/`).

### Capability discovery

`HW_CONFIG` reports `T`, `FIFO_DEPTH`, `MACQ_DEPTH`, `SHARED_PORT`, `ADDR_HI` (`[21]`, 1 when
`MEM_ADDR_W > 32`), `SINGLE_BANK` (`[22]`, 1 when `BANKS = 1`; `info.banks` = 1 or 2), `CHAIN_C`
(`[23]`, 1 when `MODE[12]` chaining output layout is supported; `info.chain_c` = 1), and `PROG_BYTES`. On RV64 systems with `MEM_ADDR_W > 32`, write the upper physical
address bits `[MEM_ADDR_W-1:32]` to `ADDR_HI` (`0x01C`, idle-writable) via `gml_set_addr_hi` or
`gml_set_ws_addr` before `START`. `HW_CONFIG2`
reports the features (`[0]` column-major walk, `MODE[8]`; `[1]` TFLite epilogue, `MODE[9]`;
`[2]` the epilogue's single rounding, `MODE[10]`; `[3]` 4-bit B, `MODE[11]`)
and the build options `PERF` (`[4]`), `WR_ACK` (`[5]`), `[6]` reserved (0),
`MAC_PIPE = 1` (`[7]`), `WR_OUT_MAX` (`[15:8]`), log2 `EPI_LANES` (`[19:16]`; 0 with `[2:1]` in a build without the epilogue, `EPI_LANES = 0`) and `PANEL_BYTES / W`
(`[31:20]`). `HW_CONFIG3` (`0x034`) reports `LOAD_C` (`[0]`, `OP_LOAD_C = 0xA` in-core `C += A × B`; the tops build without it unless `LOAD_C = 1`),
log2 `K_DEPTH` (`[2:1]`, `D = 1 << [2:1]`, giving `W = 2·T·D`), `MAC_PIPE = 3` (`[3]`),
`HAS_MEM_ATTR` (`[4]`, `1` when `MEM_ATTR` `0x038` is writable on `gml_top_axi`), and `USER_W`
(`[10:5]`, width `0..32` of `MEM_USER` `0x03C`). Int8 output (`MODE[2]`, with shift `MODE[7:3]`) is always present and is
selected per run in the program's `MODE` register. `gml_probe` decodes all three registers into
`gml_info`. Still record the exact git tag/commit and synthesis parameter set in your SoC ROM or
device tree, since `CLK_GATE` and the adapter parameters are not readable (the stream command
queues are fixed at depth 2).

## 4. Memory ports

Both ports are W = 2·T·K_DEPTH bytes wide (16 bytes at T = 8, K_DEPTH = 1). They are OBI-style: a request is accepted when
`req && gnt`, an ungranted request stays asserted unchanged (except when `CTRL.ABORT` or a fatal
program error `STATUS.ERROR = 1` terminates the run, which drops an ungranted request on the next
clock edge), and responses return in order.

| Port | Required behavior |
| --- | --- |
| Read | Return `rd_rvalid_i`/`rd_rdata_i` in order, any number of cycles later (including the request cycle). The core never back-pressures `rvalid`; it only requests when the destination FIFO has room. |
| Write | Accept `wr_req_o`/`wr_addr_o`/`wr_be_o`/`wr_wdata_o` when `gnt`. With `WR_ACK = 1`, return one `wr_done_i` per accepted write, in order. Byte enables must be honored. |

`SHARED_PORT = 1` makes the core never request both ports in the same cycle, so a single-port SRAM
can serve both. The cost is drain writes taking read cycles; 64³ drops from 99.2% to 79.8% in the
model (88.7% with int8 output).

### Address and layout rules

- `A_BASE`, `B_BASE`, `C_BASE` and `C_LD` must be multiples of W. The core stops with `ERR_ALIGN`
  otherwise.
- C rows are padded to whole W-byte words. The host-side helpers are `gml_c_ld(n, info)` for int32 and
  `gml_c_ld_int8(n, info)` for int8 (`info` from `gml_probe`).
- int32 C tile `(ti, tj)` starts at `C_BASE + T*ti*C_LD + 4*T*tj`. int8 starts at
  `C_BASE + T*ti*C_LD + T*tj`.
- In int8 row mode (`MODE[2]`, `MODE[12] = 0`) a write is one W-byte word carrying one T-byte tile row
  in the low or high half. Odd tile columns use the high half. The SRAM or bus bridge must honor
  `wr_be_o` starting at byte 0 or byte T; it cannot assume strobes always start at the low byte.
- With the chaining output layout (`MODE[12]`, `GML_MODE_CHAIN_C`; needs `MODE[2]`), tile `(ti, tj)`
  starts at `C_BASE + T*ti*kp(N) + T*tj*w` (`w = panel_width(rows, T)`, `C_LD` unused), writing `W/w`
  columns per `W`-byte word directly in the next layer's A-panel order (`gml_layer_prepare_chain`,
  `gml_layer_bind_chained_input`).
- With 4-bit B (`MODE[11]`, W4A8) the B panels are half the bytes (`gml_pack_b4`,
  `gml_packed_b4_bytes`): two columns per byte, the even column in the low nibble. `B_BASE` and the
  program do not change.
- A, B and C must not overlap. The core assumes the host does not write them while `BUSY`.

### Cache coherency and memory ordering

The core is **not** coherent with a host data cache. Before `START`, flush the packed A/B/workspace
from the host cache to the memory the core sees (or use uncached/TCM memory). After `DONE`, invalidate
the C region before the host reads it. The C driver (`sw/gml.h`, `sw/gml.c`) provides two mechanisms:

- **Memory barriers (`GML_WMB()` / `GML_RMB()`):** `gml_run()` issues `GML_WMB()` after loading `PROG`
  and before writing `CTRL.START`, and `GML_RMB()` after observing `STATUS.DONE`. On RISC-V these
  default to `fence ow, ow` and `fence ir, ir`; override them at compile time if your platform needs
  specific bus fences.
- **Cache maintenance hooks (`gml_set_cache_ops(clean_fn, inv_fn)` and `-DGML_ZICBOM`):** register
  platform callbacks once at init, or compile with `-DGML_ZICBOM` (or call `gml_enable_zicbom()`) on
  RVA22/RVA23 RISC-V systems to bind ratified `Zicbom` `cbo.clean` / `cbo.inval` (`GML_CBO_BYTES =
  64` default) automatically; `gml_gemm_prepare()` then cleans the packed A/B/C/epilogue buffers
  before `gml_run()`, and `gml_gemm_finish()` invalidates the C buffer after `gml_run()` completes.

On Chipyard, the tested path uses the AXI periphery/front bus; check the cacheability attributes of
your address map.

### Latency and FIFO sizing

The operand FIFOs hide SRAM read latency, not cache misses. A FIFO of depth `FIFO_DEPTH` hides up to
`L = FIFO_DEPTH - 1` cycles of SRAM read latency (`FIFO_DEPTH >= L + 1`, where model `mem_latency =
L + 1` includes the 1-cycle operand FIFO write); depth 4 hides up to `L = 3`, depth 8 hides up to
`L = 7`, and depth 16 hides up to `L = 15`. Choose `FIFO_DEPTH` from the memory's read latency plus
the adapter's latency.

Behind an interconnect, check what limits the transactions in flight before deepening the FIFOs.
On the Chipyard Rocket SoC (`docs/benchmarks.md` §6) a 64³ GEMM ran at 24.0% with 4-beat
read bursts, and deeper FIFOs changed nothing: with one AXI ID, rocket-chip let one transaction at a
time into L2 (section 5, IDs), and the 8-byte front bus carried half the port's width. With an ID per
line slot and per write (`WR_IDS = 4`) and the master on the 16-byte system bus it runs at 70.8%
(DS-CNN's first 1×1 convolution at 76.9%), with 2–4 transactions in flight per direction and 11
cycles from AR to the first R beat; `FIFO_DEPTH = 16` with 8 line slots then adds 3–6%. For a
cached-memory SoC: read bursts of a cache line, `WR_IDS > 0` if the fabric serializes one ID, a bus
at least as wide as the port (2T bytes) and, if A is reused across a tile row, the panel buffer.

## 5. AXI4 and OBI memory masters (`gml_top_axi`, `gml_top_obi`)

`gml_axi_mem` (`gml_top_axi`) is a parameterized AXI4 master supporting native (`2T×8`) or narrower
(`AXI_DATA_W` = 32 or 64-bit) data buses and 32..64-bit physical addresses (`MEM_ADDR_W`):

- **Narrow-bus serialization (`AXI_DATA_W < 2T×8`):** each wide port word is serialized across
  `RATIO = (2T×8) / AXI_DATA_W` narrow AXI4 beats (`ARLEN` and `AWLEN` scaled by `RATIO`, read beats
  reassembled per ID, write strobes sliced per beat), allowing `T = 8` (128-bit port) to drop directly
  onto 32-bit or 64-bit RISC-V system buses without external width converters.
- **Reads (`BURST_BEATS`):** one aligned `BURST_BEATS`-word INCR burst per line when `BURST_BEATS > 1`,
  or one `RATIO`-beat INCR per port word when `BURST_BEATS = 1` (default). `gml_axi_mem` checks at
  elaboration that `BURST_BEATS × W ≤ 4 KiB` and `BURST_BEATS × RATIO ≤ 256`.
- **Burst over-read (`BURST_BEATS > 1`):** because bursts are aligned to `BURST_BEATS × W` bytes and
  always fetch a full line, the last burst of an A or B panel can read up to
  `(BURST_BEATS - 1) × W` bytes past the end of the packed operand buffer (or before its start if a
  panel is not line-aligned). Ensure at least `(BURST_BEATS - 1) × W` bytes before and after the
  operand buffers are mapped to normal readable memory (never a read-sensitive MMIO peripheral or an
  unmapped decode hole that returns `DECERR`/`SLVERR`).
- **Writes (`WR_BURST_BEATS`):** single-word INCR (`WR_BURST_BEATS = 1`, default) or coalesced INCR
  bursts of up to `WR_BURST_BEATS` consecutive W-byte words (`WR_BURST_BEATS > 1`, never crossing a
  4 KiB boundary, auto-flushed on non-contiguous addresses, `flush_o`, or 3 idle cycles).
- `RREADY` and `BREADY` are always 1; the core never back-pressures a response.
- `ARREADY`, `AWREADY`/`WREADY` act as the core's `gnt`.
- **Unified OBI master (`gml_obi_mem`, `gml_top_obi`):** for pure-OBI RV32/RV64 cores (CV32E40P,
  CV32E40X, Ibex, PULP), `gml_obi_mem` arbitrates reads and writes round-robin onto one `OBI_DATA_W`-bit
  OBI v1.x master (`WR_RVALID = 1` when writes return `m_rvalid_i`, `0` for SRAM-style read-only
  `m_rvalid_i`).

**Signals and IOMMU / NoC sidebands.** On `gml_top_axi`, `m_arprot_o`/`m_awprot_o`,
`m_arcache_o`/`m_awcache_o`, `m_arqos_o`/`m_awqos_o` and `m_arregion_o`/`m_awregion_o` reset to the
synthesis parameters `AXPROT`, `AXCACHE`, `AXQOS` and `AXREGION`, and can be updated at runtime while
idle (`!BUSY && !PENDING`) via `MEM_ATTR` (`0x038`, `gml_set_mem_attr`). When `USER_W > 0` (`1..32`),
`m_aruser_o[USER_W-1:0]` and `m_awuser_o[USER_W-1:0]` reset to `AXUSER` and can be updated while idle
via `MEM_USER` (`0x03C`, `gml_set_mem_user`) for RISC-V IOMMU v1.0 `device_id`, SiFive WorldGuard
`WGID`, or Arm SMMU StreamID (`USER_W = 0` ties `m_aruser_o`/`m_awuser_o` to `1'b0` with zero flops).

**IDs (`WR_IDS`).** With `WR_IDS = 0` (default) `ARID` = `AWID` = 0, `RID`/`BID` are ignored, and the
slave must return R and B in order, as AXI requires for one ID. With `WR_IDS > 0` (needs
`BURST_BEATS > 1`, `ID_W ≥ clog2(LINES + WR_IDS)`), read line slot `s` (of `LINES`) uses `ARID = s` and
each write takes a free ID among `LINES .. LINES + WR_IDS - 1`, with at most one transaction in flight
on any ID. The slave may then answer IDs in any order and interleave R beats of different IDs; the
adapter routes each beat by `RID` to its line slot and still hands the core its reads in order. Writes
on different IDs may complete in any order; the core does not write the same bytes twice in a run, and
`FENCE` (and `DONE`) waits for every B. Use it where the fabric serializes the transactions of one
ID. Chipyard/rocket-chip is such a fabric: `AXI4ToTL` makes one TileLink client per AXI ID, reads and
writes together, and asks for FIFO order, and the `TLFIFOFixer` that cached memory needs for that
order lets one transaction of the client into L2 at a time. With one ID Gemmlet's reads and
writes then take turns (`bench/chipyard/gemmlet`, section 4 above). Each ID also needs a TileLink source
(`maxFlight = 1` per ID in `bench/chipyard/gemmlet/Gemmlet.scala`).

**Errors, ordering and reset.** An `RRESP`/`BRESP` error on a live core transaction sets
`STATUS.BUS_ERR` and the run continues (orphan responses from an aborted run are drained without
setting `BUS_ERR`). C must then be treated as invalid. The read line buffer (`BURST_BEATS > 1`) is
automatically invalidated on `START` and `ABORT` (via `gml_top.flush_o`) and whenever the core issues
a write to the same line, so back-to-back runs reusing the same buffer addresses never hit stale
data; however, it is not coherent with concurrent writes from another master during a run. Reset
`gml_axi_mem` in the same reset domain as the AXI interconnect.

## 6. Parameter profiles and adapter parameters

These are starting points, not measured PPA records. The reference PPA is the `t8_cpa` profile with
`FIFO_DEPTH = 4`, `MACQ_DEPTH = 3`, `CLK_GATE = 1`, `PANEL_BYTES = 0`.

| Profile | Target | Suggested parameters | Notes |
| --- | --- | --- | --- |
| Ultra-compact RV32 MCU (`t4_mcu` / `t8_mcu`) | smallest area, single-port TCM | `T=4` or `8`, `BANKS=1`, `FIFO_DEPTH=2`, `MACQ_DEPTH=2`, `SHARED_PORT=1`, `EPI_LANES=0`, `PERF=0`, `ROOT_CG=1` | Single accumulator bank halves `SC` flop storage (exposes the inter-tile drain); `FIFO_DEPTH=2` hides 1-cycle TCM latency (`L=1`). |
| MCU / tightly coupled SRAM | balanced area, full drain overlap | `T=8`, `BANKS=2`, `FIFO_DEPTH=4`, `MACQ_DEPTH=3`, `SHARED_PORT=1` if the SRAM has one port, `PANEL_BYTES=0`, `PERF=0` if counters are not needed | Reference PPA (`t8_cpa`) is close to this; shared port costs drain cycles. |
| SoC / AXI, latency-tolerant | hide bus latency | `T=8`, `FIFO_DEPTH=8` or `16`, `MACQ_DEPTH=4`, `BURST_BEATS=4` (one 64-byte line), `WR_IDS=4` with `ID_W=3` where the fabric serializes one ID, `PANEL_BYTES=0`, `MAX_OUT=16` | Single-beat `t8_axi` (`EPI_LANES=2`, `FIFO_DEPTH=4`) is recorded in `flow/results.md` (1.023 mm² @ 100.9 MHz on sky130hd, 14,707 µm² @ 914.0 MHz on ASAP7). Measured on Chipyard: 70.8% (`GemmletRocketConfig`, MMIO) / 69.9% (`GemmletRoccConfig`, RoCC) on a 64³ GEMM with burst/multi-ID settings on the system bus (section 4). |
| Throughput / area (`t8_d2` or `t16_cpa`) | 128–256 MACs/cycle on 256-bit port | `T=8, K_DEPTH=2` (`t8_d2`, 128 MACs/cycle, 256-bit port, keeps `8×8` tile utilization and > 1 GHz ASAP7 Fmax) or `T=16, K_DEPTH=1` (256 MACs/cycle, 0.125 B/MAC) | Prefer `T=8, K_DEPTH=2` on 256-bit buses when irregular/edge shapes or 1 GHz closure matter (`MODE[11]`/`MODE[12]` require `K_DEPTH=1`). |
| High-frequency (`t8_mac3`) | `> 1.05 GHz` ASAP7 application SoC | `T=8`, `MAC_PIPE=3` | Adds stage-1 operand registers ahead of the `9×9` multipliers, closing `1,075 MHz` (`> 1.10 GHz` reg-to-reg) on ASAP7 at +1 cycle/tile. |
| Panel SRAM (`t8_panel1k`) | GEMV / shared-bus read reduction | `PANEL_BYTES=1024` (`rtl/common/gml_sram_1rw.sv`) | Maps to synchronous `1RW` SRAM macros (`GML_SRAM_SKY130` / `GML_SRAM_ASAP7`) or FPGA BRAM; cuts A/B panel reads by 44–48% when `T × Kp ≤ PANEL_BYTES`. |

For every profile, regenerate the model results and record the PPA with `flow/ppa.py`; do not quote a
profile's energy or area from a different configuration.

**Adapter top parameters** (in addition to the core parameters `T`, `BANKS`, `K_DEPTH`, `FIFO_DEPTH`,
`MACQ_DEPTH`, `SHARED_PORT`, `CLK_GATE`, `ROOT_CG`, `PERF`, `MAC_PIPE`, `EPI_LANES`,
`LOAD_C`, `PROG_BYTES`, `PANEL_BYTES`, `WR_ACK`, `WR_OUT_MAX`):

| Top | Adapter-specific parameters | Notes |
| --- | --- | --- |
| `gml_top_axil` | `ADDR_W = 12`, `CHECK_PROT = 0`, `MEM_ADDR_W = 32` | Set `CHECK_PROT = 1` to reject unprivileged/non-secure AXI4-Lite accesses with `SLVERR`. |
| `gml_top_apb` | `ADDR_W = 12`, `CHECK_PROT = 0`, `MEM_ADDR_W = 32` | Zero-wait-state AMBA APB3/APB4 slave (`PSTRB`, `PPROT`; `CHECK_PROT = 1` rejects unprivileged/non-secure accesses with `PSLVERR`). |
| `gml_top_obi` | `OBI_DATA_W = 32`, `MEM_ADDR_W = 32`, `MAX_OUT = 16`, `WR_RVALID = 1` | Native 32-bit OBI register slave + unified `OBI_DATA_W`-bit OBI memory master (`WR_RVALID = 0` for SRAM-style read-only `rvalid`). |
| `gml_top_axi` | `AXI_DATA_W = 2T*K_DEPTH*8`, `MEM_ADDR_W = 32`, `BURST_BEATS = 1`, `WR_BURST_BEATS = 1`, `MAX_OUT = 16`, `ID_W = 1`, `LINES = 4`, `WR_IDS = 0`, `USER_W = 0`, `AXPROT = 3'b000`, `AXCACHE = 4'b0000`, `AXQOS = 4'b0000`, `AXREGION = 4'b0000`, `AXUSER = 0`, `CHECK_PROT = 0` | Forces `WR_ACK = 1`, `WR_OUT_MAX = MAX_OUT` and `HAS_MEM_ATTR = 1` on `gml_top`. `LINES`, `WR_IDS` and `USER_W`: section 5. |
| `gml_top_xif` | `X_ID_WIDTH = 4`, `X_HARTID_WIDTH = 1`, `X_ISSUE_REGISTER_SPLIT = 1`, `OPCODE = 7'b0001011` (`custom-0`), `FUNCT7 = 7'b0000000`, `MEM_ADDR_W = 32` | Ratified CORE-V-XIF v1.0: set `X_ISSUE_REGISTER_SPLIT = 1` for decoupled issue/register pipelines (`CVA6`) and `0` for synchronized ID/EX pipelines (`CV32E40X`; both co-simulated in `bench/xif/`). |
| `gml_top_rocc` | `XLEN = 64`, `OPCODE = 7'b0001011` (`custom-0`), `FUNCT7 = 7'b0000000`, `CHECK_PRIV = 0`, `MEM_ADDR_W = 32` | Rocket Custom Coprocessor (`gml.wr`, `gml.rd`, `gml_rocc_irq` via `-DGML_ROCC`; `CHECK_PRIV = 1` ignores user-mode `rocc_status_prv_i == 2'b00` writes and returns `0` on reads; reference SoC in `bench/chipyard/gemmlet/`). |

## 7. Verification and bring-up

- Run `make rtl-test` for the shipped parameters; add your configuration to `verif/test_rtl.py`.
- Run the C driver's `gml_probe` and a small GEMM before a full workload.
- Check `STATUS` for `ERROR`, `BUS_ERR` and the error code after every run.
- Compare `PERF_READS`, `PERF_WRITES`, `PERF_BEATS` and `PERF_CYCLES` against the cycle model; they
  are the cheapest bring-up signal.
- If you add a bus adapter or change the ICG, add a formal or simulation test for it; the existing
  proofs cover the shipped adapters, not your wrapper.

## 8. Known limitations

- int8 output is either shift-only (`MODE[9] = 0`) or TFLite's int8 output stage (`MODE[9]`:
  per-channel bias, `M0` and shift, zero point and clamp, with TFLite's double rounding or, with
  `MODE[10]`, single rounding). Other activations (sigmoid, tanh, ...) and per-tensor float scales are
  left to the host.
- The panel buffer (`PANEL_BYTES > 0`) instantiates `rtl/common/gml_sram_1rw.sv`: for ASIC tapeout on
  a foundry PDK other than `sky130hd` (`GML_SRAM_SKY130`) or `asap7` (`GML_SRAM_ASAP7`), map
  `gml_sram_1rw.sv` to your foundry's synchronous `1RW` SRAM macro (`WIDTH = 2T*K_DEPTH*8`, `DEPTH =
  PANEL_BYTES / W`).
- `rtl/common/gml_icg.sv` is a simulation/generic-synthesis model (`OPENROAD_CLKGATE` in ORFS) with
  `test_en_i` wired across `gml_top*`; replace `gml_icg.sv` with your foundry's technology ICG cell
  for ASIC tapeout (§2).
- Cached memory is supported for correctness; its speed depends on the SoC: on the Chipyard Rocket
  SoC a 64³ GEMM runs at 70.8% with `WR_IDS = 4` on the system bus and 24.0% with one ID on the front
  bus (section 4).
- The optional input ports `ext_pending_i` and `test_en_i` (`gml_top*`), `flush_i` (`gml_axi_mem`),
  and `m_err_i` (`gml_obi_mem`) have a default value (`= 1'b0`) in their declarations. Some tools
  reject input port defaults (Verilator 5.022, Chipyard 1.15.0's; Verilator 5.054 accepts them). For
  those, define `GML_NO_PORT_DEFAULTS` (`+define+GML_NO_PORT_DEFAULTS`, or `` `define `` ahead of the
  sources) and connect the ports (tie them to 0 if unused); the RTL is otherwise unchanged. Lint with
  the define flags a port left unconnected (`PINMISSING`). `bench/chipyard/gemmlet/Gemmlet.scala` uses it.
- T=16 closes at 741 MHz on ASAP7 (779 MHz post-route); T=32 has no PPA record.
- There is no compiler; the host packs operands and writes the program.
