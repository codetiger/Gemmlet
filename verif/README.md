# RTL verification

```
make rtl-lint        # Verilator -Wall (19 parameter sets + 6 adapter tops + burst/narrow/user AXI + all 7 tops under GML_NO_PORT_DEFAULTS) + Yosys elaboration
make rtl-test        # cocotb + Verilator regression against the cycle model (4,266 cases in 73 configs + golden-vector $readmemh test + unit testbenches in verif/unit/, ~185 s)
make rtl-coverage    # the same with Verilator line + toggle coverage, merged per file (build/rtl-cov/summary.md, ~10 min)
make formal          # SymbiYosys: clock-gating, FIFO, AXI4-Lite/APB/CV-X-IF/RoCC/OBI proofs, AXI4 master (cover, burst BMC, unbounded prove/narrow_prove/wburst_prove/burst_prove, and ids_cover/ids/ids_prove including read data at MAX_OUT = 3), lazy clear for BANKS = 2 and 1, K_DEPTH = 2 and MAC_PIPE = 1/2/3, epilogue lane vs TFLite (gml_requant), T=4 core unbounded epi_nw/epi (k-induction) and split (PDR)
make formal-nightly  # SymbiYosys: T=4 core (int4, chain, deadlock unbounded, bank1_split, bank1, shared, ack, ack_split, panel, epi_bmc, int4_bmc, chain_bmc, loadc_bmc, deadlock_bmc) + single-ID AXI4 burst read data at MAX_OUT = 3 (burst_data)
make synth-check     # generic Yosys synthesis: no unintended latches, loops or undriven nets
python3 -m pytest verif -q -k t16    # selects t16 and t16_panel; use -k "t16 and not panel" for one
```

Tools: Verilator ≥ 5, cocotb ≥ 2.0, Yosys (with `yosys-abc`), SymbiYosys with Yices.

## Regression (`test_rtl.py`, `tb/`)

Each configuration in `test_rtl.py` builds the DUT once (in `build/rtl/<name>/`) and runs its cases in one simulation. For every case the testbench (`tb/gml_tb.py`) loads the program through the register port (or adapter), serves memory from a Python SRAM/bus model, and records every read, write and MAC start. `tb/gml_cocotb.py` runs the same GEMM in the cycle model and compares:

1. Final memory, bit-exact, and C against numpy.
2. The read and write transactions with their cycles, and the cycle and shape of every MAC start.
3. The performance counters (instructions, beats, reads, writes, cycles), error codes, and the total cycle count.

| Configuration | What it covers | Cases |
| --- | --- | --- |
| `t8_default` | Spec design point. Every edge shape and K padding, signedness, SRAM latency 1–13, 64³, drain-limited K, GEMV | 273 |
| `t8_shared_port` | Drain writes on the read port (`SHARED_PORT = 1`) | 45 |
| `t8_small_queues` | FIFO depth 2, MAC queue 2: maximum internal stalls; 4-bit B cases (a half-used QB word in a 2-deep FIFO) | 85 |
| `t8_backpressure` | Random `gnt` stalls (10–80%) on both ports | 53 |
| `t8_shared_backpressure` | Shared port + random `gnt` stalls | 12 |
| `t8_reference_queues` | PPA reference queues (`FIFO_DEPTH = 4`, `MACQ_DEPTH = 3`) | 42 |
| `t8_edge_cases` | Illegal programs (error codes & exact stop cycle), `ZERO_C` during drain, `K = 0`, `PROG` writes while busy, mid-run `ABORT`/error restart, a configuration change during a drain, deadlocking programs (`starve_full`), `LOOP_T` nested in a once-running `LOOP_K`, register/IRQ/W1C contract | 60 |
| `t8_edge_shared` | Illegal/edge-case programs and mid-run `ABORT`/error restart with `SHARED_PORT = 1` and `WR_ACK = 1` | 11 |
| `t8_mcu_custom` | `PERF = 0` (counters tie to 0), `PROG_BYTES = 120` (`HW_CONFIG[31:24]`, programs > 64 B) | 4 |
| `t8_mcu` | Embedded MCU profile (`T = 8`, `BANKS = 1`, `FIFO_DEPTH = 2`, `MACQ_DEPTH = 2`, `SHARED_PORT = 1`, `EPI_LANES = 0`, `PERF = 0`, `ROOT_CG = 1`) | 48 |
| `t8_mcu_mac1` | Embedded 1-stage MCU/FPGA profile (`T = 8`, `BANKS = 1`, `MAC_PIPE = 1`, `FIFO_DEPTH = 2`, `MACQ_DEPTH = 2`, `SHARED_PORT = 1`, `EPI_LANES = 0`, `PERF = 0`, `ROOT_CG = 1`) | 36 |
| `t4_mcu` | Embedded MCU profile at `T = 4` (`BANKS = 1`, `FIFO_DEPTH = 2`, `MACQ_DEPTH = 2`, `SHARED_PORT = 1`, `EPI_LANES = 0`, `PERF = 0`, `ROOT_CG = 1`) | 46 |
| `t8_bank1_epi` | Single-bank (`BANKS = 1`) with 4-lane TFLite epilogue (`MODE[9]`/`MODE[10]`) | 7 |
| `t8_panel` | `A` panel buffer (`PANEL_BYTES = 1024`, spec §10.9): replay hits, K overflow fallback, stalls, errors | 175 |
| `t8_panel_shared` | `A` panel buffer (`PANEL_BYTES = 512`) + shared port + `WR_ACK = 1` | 9 |
| `t16_panel` | `T = 16` with `PANEL_BYTES = 2048` | 77 |
| `t4_panel` | `T = 4` with `PANEL_BYTES = 256` | 149 |
| `t8_walk_cols` | Column-major tile walk (`MODE[8]`): edge shapes, latency sweep, signedness, int8 C, back-pressure | 123 |
| `t8_walk_panel` | Column walk + panel buffer keeping the B panel (`PANEL_BYTES = 1024`), back-pressure, illegal programs | 176 |
| `t8_walk_panel_shared` | Column walk + B panel buffer on a shared port with `WR_ACK = 1` | 9 |
| `t4_walk_panel` | Column walk + B panel buffer at T = 4 | 149 |
| `t8_w4` | 4-bit B (`MODE[11]`, W4A8): int4 and uint4 on the edge shapes, signedness, latency sweep (up to 20), GEMV and decode shapes, back-pressure, both walks, int8 C, the epilogue, a program whose 4×4×4 starts on a half-used B word, `MODE[11]` changed after a `STREAM` | 141 |
| `t8_w4_panel_shared` | 4-bit B with the panel buffer on a shared port with `WR_ACK = 1`, both walks | 6 |
| `t4_w4` | 4-bit B at T = 4 | 113 |
| `t8_fuzz` | Seeded random programs (`programs.fuzz_program`, valid and illegal) with `PROG_BYTES = 128`: any `MODE` combination (signedness, int8 shift, walk, epilogue, single rounding, 4-bit B, reserved bits), M/N/K shrunk, registers reordered or left out, kernels with up to three mutations; latency 1–5, back-pressure; compared with the model (C not against numpy) | 300 |
| `t8_fuzz_panel_shared` | The same with 2-deep FIFOs and MAC queue, the panel buffer, a shared port and `WR_ACK = 1` | 150 |
| `t4_fuzz` | The same at T = 4 | 150 |
| `t8_epi` | TFLite epilogue (`MODE[9]`, 4 lanes): edge shapes, latency sweep, clamp windows, back-pressure, latency 20 and 24 (parameter reads on top of a full set of A/B reads); single rounding (`MODE[10]`) on the edge shapes with every shift in [−31, 30], a clamp window, back-pressure and latency 20; C against `requant.requantize` | 157 |
| `t8_epi_walk` | Epilogue with the column walk and the B panel buffer, both roundings | 114 |
| `t8_epi_l1` / `t8_epi_l8` | Epilogue with 1 and 8 lanes (`EPI_LANES`), both roundings (and `MODE[12]` at `L = 8`) | 7 + 9 |
| `t8_chain` | `MODE[12]` chaining output layout (shift-only int8, transposed accumulation, column-packed words): edge shapes, latency sweep, `64×64×8`, `2304×16×8`, both walks, W4A8, `K = 0`, back-pressure | 119 |
| `t8_chain_epi` | `MODE[12]` + `MODE[9]` TFLite epilogue (both roundings) with shared port, `WR_ACK = 1`, and panel buffer | 28 |
| `t4_chain` | `MODE[12]` at `T = 4` (shift-only and epilogue, full and half-height 4-column word packing) | 80 |
| `t8_noepi` | `gml_top`'s default build, no epilogue (`EPI_LANES = 0`) and no `OP_LOAD_C` (`LOAD_C = 0`): plain GEMMs unchanged, `MODE[9]` / `MODE[10]` stop with `ERR_CFG_VAL`. Configurations that do not name `EPI_LANES` or `LOAD_C` build the epilogue at T/2 and `LOAD_C = 1` (`test_rtl.py` `build_params`) | 7 |
| `t8_epi_shared` | Epilogue on a shared port with `WR_ACK = 1` and back-pressure (the lanes hold while a row waits), both roundings | 10 |
| `t4_epi` | Epilogue at T = 4 (2 lanes), both roundings | 147 |
| `t8_dscnn` | Real DS-CNN layers (MLPerf Tiny, `bench/e2e`): all six engine layers of one input (im2col'd 10×4 conv, four 1×1 convs, the classifier), TFLite weights, activations and quantization; C equal to the TFLite interpreter's tensor; plus latency 3–9, back-pressure and the row walk | 10 |
| `t4_dscnn` | The same at T = 4 (Tang Nano 20K size): first conv, one 1×1 conv with back-pressure, the classifier | 3 |
| `t8_resnet8` | Real ResNet-8 layers (MLPerf Tiny): all ten engine layers of one input (3×3 convs at stride 1 and 2, 1×1 stride-2 shortcuts, the classifier, m up to 1,024 and k up to 576), C equal to TFLite's tensor (the classifier with single rounding, as TFLite's FULLY_CONNECTED); plus latency, back-pressure and the row walk | 14 |
| `t4_resnet8` | The same at T = 4: first conv (k = 27), a shortcut with back-pressure, the deepest conv, the classifier | 4 |
| `t8_mac1` | 1-stage MAC (`MAC_PIPE = 1`, no product register) | 119 |
| `t8_no_clock_gating` | `CLK_GATE = 0` (plain enable flops) | 74 |
| `t8_axil` | `gml_top_axil`: AXI4-Lite slave register adapter + host/IRQ contract | 11 |
| `t8_axil_prot` | `gml_top_axil` with `CHECK_PROT = 1`: privileged secure accesses work, unprivileged or non-secure ones get `SLVERR` and do not reach the registers | 2 |
| `t8_apb` | `gml_top_apb`: AMBA APB3/APB4 slave register adapter (`PSTRB`, 0 wait states) + host/IRQ contract | 8 |
| `t8_apb_prot` | `gml_top_apb` with `CHECK_PROT = 1`: unprivileged or non-secure `PPROT` gets `PSLVERR` | 2 |
| `t8_obi_32` | `gml_top_obi` (`OBI_DATA_W = 32`, `WR_RVALID = 1`): 4:1 narrow OBI memory master + error/orphan checks | 12 |
| `t8_obi_64_sram` | `gml_top_obi` (`OBI_DATA_W = 64`, `WR_RVALID = 0`): 2:1 narrow SRAM-style OBI memory master | 3 |
| `t8_xif` | `gml_top_xif` (`X_ISSUE_REGISTER_SPLIT = 1`): CV-X-IF coprocessor instruction adapter (speculative/killed copies, random order, batched commit/kill) | 11 |
| `t8_xif_sync` | `gml_top_xif` (`X_ISSUE_REGISTER_SPLIT = 0`): synchronized ID/EX CV-X-IF mode (`CV32E40X`) | 8 |
| `t8_rocc` | `gml_top_rocc` (`XLEN = 64`): Rocket Custom Coprocessor (`custom-0`) instruction/response adapter (`gml.wr`, `gml.rd`, `gml.irq`) + host/IRQ contract | 8 |
| `t8_rocc_priv32` | `gml_top_rocc` (`XLEN = 32`, `CHECK_PRIV = 1`): RV32 RoCC mode + user-mode (`prv == 0`) privilege guard | 2 |
| `t8_root_cg` | `gml_top` with `ROOT_CG = 1`: built-in idle root clock gate on `u_core` + `test_en_i` scan override | 12 |
| `t8_write_ack` | `WR_ACK = 1`, `WR_OUT_MAX = 2` with variable write-response latency | 30 |
| `t8_write_ack_shared` | `WR_ACK = 1`, `WR_OUT_MAX = 1`, `SHARED_PORT = 1` | 9 |
| `t8_axi` | `gml_top_axi`: AXI4-Lite registers + AXI4 memory master, ready stalls, zero-latency (`lat = 1`), `SLVERR` → `STATUS.BUS_ERR` | 29 |
| `t8_axi_burst` | `gml_top_axi` with `BURST_BEATS = 4` and `ID_W = 4`: read line buffer, aligned bursts, back-to-back address reuse, read-after-write line invalidation, eviction of a still-valid line, multi-beat `SLVERR`, orphan burst abort | 21 |
| `t8_axi_ids` | `gml_top_axi` with `BURST_BEATS = 4`, `WR_IDS = 4`, `ID_W = 3` (an ID per line slot and per write) against a slave that returns bursts and B responses of different IDs out of order with interleaved R beats, and checks that no ID gets a second transaction in flight: the `t8_axi_burst` cases plus two larger seeds, and 4-bit B cases | 26 |
| `t8_axi_ids8` | The same with `LINES = 8`, `WR_IDS = 8`, `FIFO_DEPTH = 16`, `MAX_OUT = 32`, latency up to 12 | 6 |
| `t8_axi_wburst` | `gml_top_axi` with `BURST_BEATS = 4`, `WR_BURST_BEATS = 4`, `WR_IDS = 4`, `ID_W = 3`: coalesced multi-beat INCR write bursts + out-of-order IDs | 12 |
| `t8_axi_narrow32` | `gml_top_axi` with `AXI_DATA_W = 32` (4:1 narrow bus), `BURST_BEATS = 2`, `WR_BURST_BEATS = 2` | 12 |
| `t8_axi_narrow64_ids` | `gml_top_axi` with `AXI_DATA_W = 64` (2:1 narrow bus), `BURST_BEATS = 4`, `WR_BURST_BEATS = 2`, `WR_IDS = 4`, `ID_W = 3` | 3 |
| `t8_axi_addr64` | `gml_top_axi` with `MEM_ADDR_W = 48`: `ADDR_HI` (`0x01C`) 64-bit physical address reach | 2 |
| `t8_axi_user` | `gml_top_axi` with `USER_W = 12`, `BURST_BEATS = 4`, `WR_BURST_BEATS = 2`, `WR_IDS = 4`: runtime `MEM_ATTR` (`0x038`, `AxPROT`/`AxCACHE`/`AxQOS`/`AxREGION`) and `MEM_USER` (`0x03C`, `AxUSER`) CSR overrides + `OP_LOAD_C` | 2 |
| `t8_loadc` | `OP_LOAD_C` (`0xA`, in-core `C += A × B`): edge shapes, signedness, latency sweep, back-pressure, column walk, shift int8, TFLite epilogue (both roundings), W4A8, `K = 0` | 68 |
| `t8_noloadc` | `LOAD_C = 0` (`HW_CONFIG3[0] = 0`): plain GEMMs work, `OP_LOAD_C` raises `ERR_OPCODE` | 4 |
| `t8_noarity` | Study build `ARITY = 0` (no variable-arity edge tiles: full-width panels, AUTO always `T × T × 1`): edge shapes, signedness, latency sweep, back-pressure, shift int8, epilogue, 4-bit B, `OP_LOAD_C`, column walk, cycle-exact against `Params.arity = False` | 69 |
| `t8_d2` | `K_DEPTH = 2` (`128` MACs/cycle on 256-bit `W = 32 B` port at `T = 8`, `Kp` multiple of 16): edge shapes, signedness, latency sweep, back-pressure, shift int8, TFLite epilogue, `OP_LOAD_C` | 122 |
| `t8_mac3` | 3-stage MAC (`MAC_PIPE = 3`): edge shapes, signedness, latency sweep, back-pressure, epilogue, W4A8, `MODE[12]` chaining, `OP_LOAD_C` | 67 |
| `t32` | `T = 32` (1024 MACs/cycle, 512-bit ports) | 81 |
| `t16` | `T = 16` (256 MACs/cycle, 256-bit ports), split bank/preg ICGs & replicated `b1_q`, with 4-bit B and `MODE[12]` cases | 123 |
| `t4` | `T = 4` (16 MACs/cycle, 64-bit ports) | 150 |
| **Total** | **73 configurations** (+ `test_vectors_readmemh` + `verif/unit/`) | **4,197** |

Stalled cases are cycle-exact too: the testbench draws its grants from the model's `GrantSource` with the case's seed (`docs/golden-vectors.md`). It also checks OBI request stability: every ungranted request reappears unchanged the next cycle (except on `ABORT` or fatal error stop).

## Formal (`formal/`)

**`gml_cg.sby`** (with `check_cg_pattern.py`) checks that every gated register in `rtl/` uses the `gml_cg` template, and proves (multiclock) that the `gml_icg` latch model is equal to an ungated enable flop with and without async reset.

**`gml_requant.sby`** (`pre`, `post`, ~1 min) proves the TFLite epilogue lane (four of its five pipeline stages in `gml_drain`) equal to TFLite's int8 output stage for every input, in both rounding forms: `gml_requant_pre` (bias add, shift clamp to [−31, 30], left and right shift; the left shift applied for double rounding, not for single) against `MultiplyByQuantizedMultiplier`'s `x * (1 << left_shift)`, and `gml_requant_sum` + `gml_requant_post` + `gml_requant_out`, for every 64-bit product of two int32 values (any partial products whose sum is in the product range) and every shift pair the pre stage gives, against `SaturatingRoundingDoublingHighMul` as written in TFLite (C++ division) followed by an independent round-half-away-from-zero divide by 2^right, or (`MODE[10]`) against `TFLITE_SINGLE_ROUNDING`'s `(x * M0 + (1 << (total_shift - 1))) >> total_shift`, then the zero point and the clamp (`gml_requant_check.sv`). It is combinational, so one SMT step is the whole proof. The remaining stage, the multiply's four partial products (`gml_requant_mul`), is a multiplier identity that SAT does not prove in reasonable time; `verif/unit/tb_requant_mul.sv` (run by `verif/test_unit.py` in `make rtl-test`) checks it for 256 corner pairs and 4M seeded random pairs.

**`gml_fifo.sby`** proves by k-induction (unbounded), at depths 2, 3, 4, 8 and 16: the occupancy and pointer-ring invariants, no overflow or underflow under legal use, and that every entry is stored and popped in order with its data intact. Every queue in the core is an instance of this FIFO.

**`gml_axil_regs.sby`**, **`gml_apb_regs.sby`**, **`gml_xif_regs.sby`**, **`gml_rocc_regs.sby`**, **`gml_obi_mem.sby`** and **`gml_axi_mem.sby`** prove the AXI4-Lite and APB3/APB4 register slaves, CV-X-IF and RoCC instruction adapters, unified OBI memory master, and AXI4 memory master (`gml_axi_mem.sby`, all in `make formal` except `burst_data`: `cover` and `wburst_cover`; bounded `burst` BMC depth 10 at `W = 4`, `LINES = 4`, `MAX_OUT = 3`, `BURST_BEATS = 2`, including read data; the unbounded `prove` at `BURST_BEATS = 1`, `narrow_prove` at `AXI_DATA_W = 16`, `wburst_prove` and `wburst_ids_prove` at `WR_BURST_BEATS = 2`, and `burst_prove` at `BURST_BEATS = 2, LINES = 4` without `CHECK_RDATA`; `ids_cover`, `ids` BMC depth 10, and `ids_prove` unbounded at `LINES = 2, WR_IDS = 2, ID_W = 2, MAX_OUT = 3` **including read-data equality** against an out-of-order, R-interleaving slave; and `make formal-nightly` runs `burst_data`, the unbounded single-ID burst proof **including read-data equality at `LINES = 2, MAX_OUT = 3`**. Like `gml_core.sby`, it reads `gml_fifo` with `GML_FORMAL_CORE`, so the FIFOs' legal use is asserted).

**`gml_core.sby`** proves, unbounded (ABC PDR), the core invariants of `gml_core` at T = 4 with minimal queues (`FIFO_DEPTH = 2`, `MACQ_DEPTH = 2`, `PROG_BYTES = 8`, `gml_core_env.sv`): an accumulate never targets the bank being drained, no queue (QA, QB, MAC and stream command queues, read tags) overflows or underflows, and an ungranted request stays asserted with the same address (OBI request stability). It holds for any program (the program buffer is an arbitrary constant), START and ABORT at any time, any `gnt` pattern on both ports, and any read latency including zero. Tasks `split`, `bank1_split` (`BANKS = 1`), `bank1` (`BANKS = 1, SHARED_PORT = 1`), `shared`, `ack` (`SHARED_PORT = 1, WR_ACK = 1`), `ack_split` (`SHARED_PORT = 0, WR_ACK = 1`) and `panel` (`PANEL_BYTES = 32`) cover all modes. Programs may set the column walk (`MODE[8]`) in every task but `ack_split`, which reserves `MODE[8]` (`CUT_WALK`) (with the walk, PDR did not converge in 90 min). With the TFLite epilogue (`MODE[9]`) the same invariants are checked to depth 16 (`epi_bmc`, nightly); the other tasks reserve `MODE[9]` (`CUT_EPI`). 4-bit B (`MODE[11]`) is proved unbounded by `int4` (PDR, 5–23 min, `make formal-nightly`) and to depth 16 by `int4_bmc`, and the chaining output layout (`MODE[12]`) is checked to depth 16 (`chain_bmc`, nightly); the other tasks reserve them (`CUT_INT4`, `CUT_CHAIN`: `MODE[11]` and `MODE[12]` reserved in the single-range form of the reserved-bit check, and their datapath logic constant). The full deadlock rules (`ERR_OPERAND` whenever no progress is possible; `SWAP_C` with `M` or `N` = 0) are checked to depth 16 (`deadlock_bmc`, nightly); the other tasks use `CUT_DEADLOCK` (narrowed deadlock rules for unbounded PDR convergence). `shape` (PDR, ~6 min, `make formal`) proves, in `split`'s setup, that the registered shape selects feeding the operand muxes (`sh_*_q`, `bt_*_q`, taken a cycle early from the MAC queue's next heads) equal the selects decoded from the heads; the other tasks remove those flops with the datapath. Every task but `loadc_bmc` builds `LOAD_C = 0`. The `CUT_*` parameters of `gml_core_env.sv` set `gml_core`'s formal-only `FORMAL_CUT` (`gml_pkg::FCUT_*`, 0 in every build); only the lemma switches, which add ports, remain defines. `make formal` runs `split` (8–38 min observed; PDR runtime is sensitive to netlist structure); `bank1_split`, `bank1`, `shared`, `ack`, `ack_split` and `panel` run in `make formal-nightly`. With `GML_FORMAL_CORE` defined, `gml_fifo`'s legal-use conditions become assertions instead of assumptions.

Before solving, the script keeps only the input cone of the assertions and assumptions, so the multipliers and accumulators drop out (and the accumulator form doesn't matter). The environment isn't vacuous: with the reference kernel (`KERNEL = 1`) a cover of accumulate-during-drain is reached at step 20. The proof found that START or ABORT with reads in flight let the stale responses overflow an operand FIFO; `gml_stream` now discards them.

## What is not covered yet

- **Branch/expression coverage.** `make rtl-coverage` collects Verilator line (`97.2%`; every reachable line hit) and toggle (`88.1%`) coverage in the manually dispatched `nightly.yml` workflow (`docs/verification.md` §5), alongside coverage-guided instruction/CSR fuzzing (`tools/fuzz_cov.py`, `model/tests/test_fuzz_cov.py`), as a report rather than a gate; branch and expression coverage are not collected.
- **Data correctness in formal.** `gml_core.sby` proves structural invariants (including unbounded `k`-induction for `epi_nw` and `epi` with `MODE[9]` live, unbounded PDR for `split`/`int4`/`chain`/`deadlock`/`shared`/`bank1*`/`ack*`/`panel`, and depth-16 BMC for `int4_bmc`/`chain_bmc`/`loadc_bmc`/`deadlock_bmc`; `OP_LOAD_C` is bounded only), not the GEMM arithmetic result; data correctness comes from the cycle-exact differential regression. The exception is the epilogue lane (`gml_requant.sby`).
- **T > 4 formal.** The unbounded core proof is at T = 4; T = 8/16/32 are covered by simulation only.
- **Post-silicon ASIC.** `gml_top_xif` is co-simulated against both OpenHW `CV32E40X` (`RV32IM`) and `CVA6` (`RV64GC`) RTL (`bench/xif/`), `gml_top_axi`/`gml_top_rocc` on Chipyard Rocket (`bench/chipyard/gemmlet/`), and `T = 4` (`92 KiB` BSRAM, `EPI_LANES = 2`, `LOAD_C = 1`, `31.5 MHz` rPLL) on Tang Nano 20K FPGA silicon (`fpga/README.md`), but there is no fabricated ASIC test chip.

## Adding a case

Add it to a configuration's case list in `test_rtl.py`. Shapes that matter for benchmarking belong in `bench/workloads/gemm.csv` as well.
