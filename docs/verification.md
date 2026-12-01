<!-- SPDX-FileCopyrightText: 2026 Harishankar Narayanan -->
<!-- SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary -->

# Verification scope

This page states what the verification evidence covers, how to reproduce it, and what it does not cover. The
detailed commands and the per-configuration case list are in [`verif/README.md`](../verif/README.md).

## 1. Differential regression (RTL vs cycle model)

`make rtl-test` builds `gml_top` (and the adapters) with Verilator for 73 configurations and runs
**4,266 cases** (plus a standalone Verilator `$readmemh` golden-vector test and the unit testbench of the epilogue's partial products, `verif/unit/`). Each case drives a
real program through the register port, serves memory from a Python SRAM/bus model, records every
read, write and MAC start, and compares the RTL with the cycle-model run:

1. final memory and C against numpy, bit-exact;
2. read/write transactions and MAC-start cycles and shapes;
3. performance counters, error codes and total cycles.

The configurations cover T = 4/8/16/32, `K_DEPTH = 1` and `2` (`t8_d2`), shared and separate ports, double-bank (`BANKS = 2`) and single-bank (`BANKS = 1`, `t4_mcu`/`t8_mcu`/`t8_mcu_mac1`/`t8_bank1_epi`), minimal and PPA reference queues,
`MAC_PIPE = 1/2/3` (`t8_mac1`, `t8_mac3`), clock gating on/off, built-in idle root clock gating (`ROOT_CG = 1`), `PERF = 0`, `PROG_BYTES = 128`, the
panel buffer (`gml_sram_1rw.sv`), `OP_LOAD_C` (`0xA` in-core `C += A × B`, `t8_loadc` and `t8_noloadc`), 4-bit B (`MODE[11]`), chaining output layout (`MODE[12]`, `t8_chain`/`t8_chain_epi`/`t4_chain`), single-beat, read-burst, write-burst (`WR_BURST_BEATS = 4`), narrow-bus (`AXI_DATA_W = 32` and `64`), 48-bit physical address (`MEM_ADDR_W = 48` + `ADDR_HI`), and commercial NoC/IOMMU sideband (`USER_W = 12`, runtime `MEM_ATTR`/`MEM_USER`, `t8_axi_user`) AXI, AMBA APB3/APB4 (`CHECK_PROT`), unified 32/64-bit OBI (`WR_RVALID = 1` and `0`), CV-X-IF (`X_ISSUE_REGISTER_SPLIT = 1` and `0`), RoCC (`XLEN = 64` and `XLEN = 32, CHECK_PRIV = 1`), random `gnt` back-pressure (10–80%), SRAM latency
0–13, illegal programs, seeded random valid/invalid programs (`t8_fuzz`, `t8_fuzz_panel_shared`, `t4_fuzz`; compared with the model, not with numpy), mid-run `ABORT`/error
restart, and K = 0. The full matrix and the exact counts are in [`verif/README.md`](../verif/README.md).

**What this gives you:** cycle-exact agreement with the golden model, including control, addressing,
queueing and error timing, for the tested configurations. The exception is the configurations with
AXI bursts or narrow-bus serialization (`t8_axi_burst`, `t8_axi_ids`, `t8_axi_ids8`, `t8_axi_wburst`, `t8_axi_narrow32`, `t8_axi_narrow64_ids`, `t8_axi_user`, `t8_obi_32`, `t8_obi_64_sram`), where the bus adapter changes the cycle timing: they check results, each stream's read order, the writes,
MAC shapes and the counters other than cycles.

## 2. Formal (SymbiYosys)

| Proof | Scope | When |
| --- | --- | --- |
| `gml_cg.sby` + `check_cg_pattern.py` | Every gated register uses the `gml_cg` template; the ICG latch model equals an enable flop, with and without async reset, for 1-, 2-, and 3-level (`ROOT_CG`) hierarchies, and with `test_en_i = 1` scan bypass; no gated clock rises without the clock | `make formal` |
| `gml_mac_array.sby cpa2/cpa2_b1/cpa2_d2/cpa3/cpa1/cpa1_b1` | T = 4 array, any inputs: the lazy accumulator clear (with `clear` decoupled from the bank ICG enables) is the eager clear (every quadrant holds the eager value or is zero-flagged with an eager value of zero, and the drain read port returns the eager value), across `BANKS = 2` and `1`, `K_DEPTH = 1` and `2`, and `MAC_PIPE = 1, 2, 3` | `make formal` |
| `gml_requant.sby pre/post` | The TFLite epilogue lane (`gml_requant_pre`; `gml_requant_sum`, `gml_requant_post` and `gml_requant_out`: four of its five pipeline stages) equals TFLite's int8 output stage for every input, as a combinational equivalence (one SMT step is a complete proof, ~1 min), in both rounding forms: `pre` against `MultiplyByQuantizedMultiplier`'s `x * (1 << left_shift)` (int32 wrap; the unshifted sum for single rounding) and shift split, with the shift clamped to [−31, 30]; `post`, for every 64-bit product of two int32 values (any partial products whose sum is in the product range) and every shift pair `pre` gives, against `SaturatingRoundingDoublingHighMul` as TFLite writes it (C++ division by 2³¹, which the lane computes as `floor((ab + 2³⁰) / 2³¹)`) and a rounding divide by 2^right defined as round half away from zero, or with `MODE[10]` against `TFLITE_SINGLE_ROUNDING`'s `(x * M0 + (1 << (total_shift - 1))) >> total_shift`; then + zero point, `max(act_min)` then `min(act_max)`. Mutants (logical instead of arithmetic shift, wrong nudge, no negative threshold, no clamp, wrong high-half bits; for single rounding a wrong rounding constant) all fail. The multiply's partial products (`gml_requant_mul`) are not proved (SAT does not finish the multiplier identity in 30 min): `verif/unit/tb_requant_mul.sv` checks their sum against the 32 × 32 product for 256 corner pairs and 4M seeded random pairs (`verif/test_unit.py`, in `make rtl-test`), and the regression's epilogue cases check the whole lane bit-exact | `make formal` |
| `gml_fifo.sby` | Occupancy and pointer-ring invariants, no overflow/underflow under legal use, in-order data, depths 2/3/4/8/16 | `make formal` |
| `gml_axil_regs.sby`, `gml_apb_regs.sby` | AXI4-Lite and AMBA APB3/APB4 slaves: handshake rules, response stability, `CHECK_PROT` privilege/security rejection, OBI request stability | `make formal` |
| `gml_xif_regs.sby` (`prove`, `sync`, `cover`) | CV-X-IF adapter in both `X_ISSUE_REGISTER_SPLIT = 1` (`prove`) and `0` (`sync`): commit-gated register access, one result per committed instruction, killed/speculative instructions have no effect | `make formal` |
| `gml_rocc_regs.sby` (`prove`, `priv32`, `cover`) | RoCC `custom-0` adapter (`XLEN = 64` and `32`): response stability, one response per instruction with `xd = 1`, `CHECK_PRIV = 1` user-mode write rejection and zeroed reads, `busy` and `interrupt` pass-through | `make formal` |
| `gml_obi_mem.sby` (`prove`, `narrow`, `sram_wr`, `cover`) | Unified OBI v1.x memory master: OBI request stability, in-order read-data reassembly across narrow beats (`narrow`), `wr_done` credit tracking (`WR_RVALID = 1` and `0`), orphan drain | `make formal` |
| `gml_axi_mem.sby` (`cover`, `burst`, `wburst_cover`) | AXI master reachability (`cover`, `wburst_cover`) and bounded burst proof including read data at `LINES = 4` (`burst`, `W = 4`, `MAX_OUT = 3`, `BURST_BEATS = 2`, BMC depth 10) | `make formal` |
| `gml_axi_mem.sby` (`prove`, `narrow_prove`, `wburst_prove`, `wburst_ids_prove`, `burst_prove`) | Unbounded AXI master rules, response routing, narrow-bus read-data reassembly (`narrow_prove`, `AXI_DATA_W = 16`), coalesced multi-beat INCR write bursts (`wburst_prove`, `wburst_ids_prove`), orphan tracking and legal FIFO use at `W = 4`, `MAX_OUT = 3` | `make formal` |
| `gml_axi_mem.sby` (`ids_cover`, `ids`, `ids_prove`) | `WR_IDS > 0` (an ID per line slot and per write) at `LINES = 2`, `WR_IDS = 2`, `ID_W = 2`, `BURST_BEATS = 2`, `MAX_OUT = 3`, against a slave that answers any ID that has a transaction in flight, with R beats of different IDs interleaved: out-of-order responses reach the core (`ids_cover`); BMC depth 10 (`ids`) and **unbounded proof of every property including read-data equality (`ids_prove`, `CHECK_RDATA = 1`)** | `make formal` |
| `gml_axi_mem.sby burst_data` | Unbounded single-ID burst proof **including read-data equality at `BURST_BEATS = 2`, `LINES = 2`, `MAX_OUT = 3`** (`MAX_OUT > LINES`, so slot eviction, line hits, orphans, `flush_i`, and write invalidation are all unrestricted) | `make formal-nightly` |
| `gml_core.sby split`, `epi_nw`, `epi` | T = 4 core (`FIFO_DEPTH = 2`, `MACQ_DEPTH = 2`, `PROG_BYTES = 8`), any program, START/ABORT at any time, any `gnt`, any read latency: no accumulate into the draining bank, no queue overflow/underflow, OBI request stability — proved unbounded both on the split-port baseline (`split`, ABC PDR) and **with the `MODE[9]`/`MODE[10]` TFLite epilogue and parameter fetch live (`epi_nw` and `epi` with `MODE[8]` walk, 4-step `k`-induction under `GML_FORMAL_EPI_LEMMA`)** | `make formal` |
| `gml_core.sby shape` | Unbounded (PDR, ~6 min): the registered shape selects that feed the operand muxes (`sh_*_q`, `bt_*_q` in `gml_core`, taken a cycle early from the MAC queue's next heads) equal the selects decoded from the queue heads, for any program in `split`'s setup. |
| `gml_core.sby bank1_split/bank1/shared/ack/ack_split/panel` | The same unbounded core invariants for single-bank (`BANKS = 1`, both `bank1_split` and `bank1` shared port), shared port (`shared`), `WR_ACK = 1` on shared (`ack`) and split (`ack_split`) ports, and panel buffer (`panel`, `PANEL_BYTES = 32`). Every task includes the column walk (`MODE[8]`) except `ack_split`, which reserves `MODE[8]`: with the walk, PDR did not converge in 90 min. `int4`, `chain` and `deadlock` (`make formal-nightly`) prove the same invariants unbounded with 4-bit B (`MODE[11]`), the `MODE[12]` chaining layout, or the full deadlock rules live; `OP_LOAD_C` set up the same way did not converge in 90 minutes, so it is bounded only. `epi_bmc`, `int4_bmc` (`MODE[11]`), `chain_bmc` (`MODE[12]`, with `MODE[8..12]` all live), `loadc_bmc` (`OP_LOAD_C = 0xA` in-core `C += A × B`), and `deadlock_bmc` (full `ERR_OPERAND` deadlock rules and `SWAP_C` with `M` or `N` = 0) check the core invariants to depth 16 | `make formal-nightly` |

**What this does not prove:** arithmetic correctness of the GEMM. The core proof keeps only the input
cone of the structural assertions, so the multipliers and accumulators drop out. Data correctness
comes from the differential regression; the one arithmetic stage proved equal to its reference is
the epilogue lane (`gml_requant.sby`). The unbounded core proof is at T = 4; larger T values are simulation-only.
The AXI proof covers the shipped adapter (`W = 4`, `MAX_OUT = 3`, `BURST_BEATS = 1` and `2`), not a
user wrapper or larger `BURST_BEATS` values (which are covered by simulation).

## 3. Model and driver

- `make model-test`: 871 tests, including bit-exact GEMM against numpy, the real instruction bytes,
  packing, `OP_LOAD_C` (`C += A × B`), `K_DEPTH = 2`, `MAC_PIPE = 1/2/3`, single-bank (`banks = 1`),
  chaining output layout (`MODE[12]`, shift-only and epilogue 2-layer chaining), coverage-guided
  program fuzzing (`test_fuzz_cov.py`, `tools/fuzz_cov.py`), error codes, trace format, panel buffer and scaling.
- `make sw-test`: 184 tests, including byte-for-byte packing vs the model (64-bit `transpose8` and
  32-bit SWAR `transpose4`), freestanding RV32IMC and RV64IMC cross-compilation (`-DGML_XIF`,
  `-DGML_ROCC`, and `-DGML_ZICBOM` included) with zero undefined `libgcc` symbols, the program builder,
  `gml_set_wait_fn` IRQ wakeup, `ADDR_HI` 64-bit workspace placement, `MEM_ATTR`/`MEM_USER` AXI sidebands,
  error/abort/timeout/null-argument paths, in-core `C += A × B` (`gml_gemm_run` with `GML_OPT_ACC`), arbitrary-`K` SRAM
  tiling (`gml_gemm_run_ktiled`, `gml_layer_run_ktiled`), depthwise conv (`gml_depthwise_run`), integer
  CBLAS (`gml_blas.c`), and CMSIS-NN / TFLite Micro (`gml_cmsis_nn.c`) end to end at T = 4/8/16/32 and `K_DEPTH = 1/2`.
- `bash bench/xif/run.sh all`: Verilator co-simulation of both OpenHW `CV32E40X` (`RV32IM`,
  `X_ISSUE_REGISTER_SPLIT = 0` + `gml_obi_mem`) and OpenHW `CVA6` (`RV64GC`,
  `X_ISSUE_REGISTER_SPLIT = 1`) executing `sw/gml.c` (`-DGML_XIF`) wired to `gml_top_xif`, covering
  load-use hazards, taken-branch shadow squashes, `custom-1` offload rejection traps, interrupt
  `commit_kill`, `wfi` sleep/wakeup via `irq_o`, a 32³ GEMM, `OP_LOAD_C` accumulation, and
  double/single-rounding epilogue layers.
- `bash bench/rvv/run.sh`: Verilator co-simulation of OpenHW `CV32E40X` + TU Wien `Vicuna` RVV 1.0
  (`Zve32x`, `VLEN = 256`, `VMEM_W = 128`) on the `64×64×64` int8 → int32 GEMM, checked bit-for-bit
  against numpy and driving the same-flow RVV PPA & energy comparison (`bench/rvv/`).
- `bash bench/chipyard/gemmlet/run.sh`: Verilator simulation of a Chipyard RV64GC Rocket SoC in both
  MMIO + PLIC (`GemmletRocketConfig`, `gml_top_axi`) and RoCC `custom-0` (`GemmletRoccConfig`,
  `gml_top_rocc` + `gml_axi_mem`, `-DGML_ROCC`) modes across a 64³ GEMM and three MLPerf Tiny layers,
  verifying `wfi` wakeup (`MEIP` and `MIP.rocc`) and bit-exact outputs against numpy and TFLite.
- `make synth-check`: generic Yosys synthesis of both accumulator forms, no unintended latches, loops
  or undriven nets.
- `make rtl-lint`: Verilator `-Wall` for 19 parameter sets + 6 adapter tops + burst/narrow/user AXI,
  all 7 tops under `GML_NO_PORT_DEFAULTS` (every optional input port connected inside the hierarchy),
  and Yosys elaboration.

## 4. Physical design

`flow/results.md` is generated from committed records in `flow/records/` (plus the same-flow
`sky130hd` baselines in `bench/chipyard/gemmini/records/` and `bench/rvv/records/`). Each record names the RTL
baseline, ORFS commit, platform, utilization, clock, and that it was collected from a post-route run
with activity-based power. `flow/check_lock.py` verifies the records and the locked 3D layouts. All
27 Gemmlet records currently in `flow/records/` (13 configurations on sky130hd, 14 on ASAP7) come from the same RTL commit (`799864d`) and a clean checkout, and the
bundle (including the sky130hd Gemmini 8×8 and Vicuna baselines) is locked as `v0.3.0`; the gating, epilogue, bus-adapter and accumulator deltas are therefore same-RTL comparisons.
Fmax counts every setup check, clock-gating checks included. Configurations that cannot close the platform clock are recorded at one they close (`flow/results.md`, column *Clock*): on ASAP7 `t8_axi` at 909 MHz (919 MHz post-route), `t8_mac3` at 1,075 MHz, `t8_mcu_mac1` and T = 16 at 741 MHz (773 and 789 MHz post-route); on sky130hd `t8_mac1` at 77 MHz, `t8_mcu_mac1` at 83 MHz and `t8_axi` at 91 MHz. T = 32 has no PPA record.

## 5. What is not covered yet

- **Simulation coverage.** `make rtl-coverage` (the manually dispatched `nightly.yml` workflow, artifact `rtl-coverage`) reruns the
  regression with Verilator line and toggle coverage across all 73 configurations: **97.2% of line
  points (`664/683`)** and **88.1% of toggle points** under `rtl/` are hit (2026-11-28). The 19
  missed line points cannot be reached: the `CLK_GATE` arm of the `MAC_PIPE = 3` stage's gated
  register write (that build only runs with gating on), defensive `reg_gnt_i`/`reg_rvalid_i`/`default`
  arms in the APB, RoCC and CV-X-IF adapters against `gml_regs`, which always grants in one cycle,
  the `else` of `gml_drain`'s `produce_row` test inside `stg_load` (the same signal), and
  `gml_frontend`'s `cfg_live` constant function (evaluated at elaboration). Every reachable line point is hit. Coverage-guided program fuzzing (`tools/fuzz_cov.py`, `model/tests/test_fuzz_cov.py`) hits
  every opcode, error code, `MODE[8..12]`, `LOAD_C`, `K_DEPTH`, `MAC_PIPE = 1/2/3`, and `BANKS = 1/2`
  combination. Branch and expression coverage are not collected, and coverage is a report, not a gate.
- **Post-silicon ASIC.** There is no fabricated ASIC test chip (`T = 4` with `92 KiB` BSRAM,
  `EPI_LANES = 2`, `LOAD_C = 1` and `31.5 MHz` rPLL runs full MLPerf Tiny DS-CNN, ResNet-8, and seeded
  fuzz soaks bit-exact on Tang Nano 20K FPGA silicon in `fpga/README.md`, and the ECP5 out-of-context
  Yosys/nextpnr build checks FPGA resource scaling).

## 6. How to reproduce

```sh
pip install -r requirements.txt
make model-test sw-test          # no EDA tools
make rtl-lint rtl-test           # Verilator + cocotb
make rtl-coverage                # regression with line + toggle coverage, build/rtl-cov/summary.md
make formal                      # SymbiYosys; the core split proof alone takes 8–38 min (PDR runtime varies)
make synth-check                 # generic Yosys
make lock-check                  # PPA records and locked UI layouts
python3 flow/results.py >/dev/null   # regenerate flow/results.md from records
```

The full `make` target runs model, driver, SPDX, lock, lint, regression, formal and synth checks.
CI (`.github/workflows/ci.yml`) runs the model/driver tests, the results-up-to-date diff, the SPDX
check, the RTL job (lint, regression, synthesis check) and, as a separate job, `make formal` on every
push.
`nightly.yml` runs the long formal proofs on manual dispatch.
