# AGENTS.md

This file provides shared guidance to AI coding agents when working with code in this repository. It is the common reference for all agents; keep it publication-ready (nothing from `private/`) and up to date with the release.

## Project intent

The goal is a **simple, efficient RTL matrix coprocessor for RISC-V**, inspired by Apple AMX, Arm SME, and Gemmini, that is easy to integrate into larger SoCs and is benchmarked fairly against other open designs. In priority order: performance per watt, performance per component (area, kGE, state bits per MAC), design reusability (parameterized, interface-agnostic core with thin adapters), and overall efficiency (utilization across a workload suite). Peak throughput is a size parameter, not a goal.

- `README.md` covers the goals. `docs/` is written for eventual publication and holds only the final design: the spec (`docs/specification.md`), its golden-vector/trace contract (`docs/golden-vectors.md`), the SoC integration contract (`docs/integration.md`), the verification scope (`docs/verification.md`), and `docs/benchmarks.md` (a summary of completed results; update it when a generated result it quotes changes). Benchmark results live next to the scripts that generate them (`bench/model/results.md`, `bench/model/dse.md`, `bench/e2e/results.md`, `flow/results.md`, `bench/amx/*.md`).
- Planning material is private and gitignored, in `private/` (only present in the author's checkout): `tracker.md` (the single open-work checklist, by phase and priority, each item validated against the RTL and the release evidence), `decisions/` (decision records) and `studies/` (the evidence behind them). Completed items are removed from the tracker, completed trackers and superseded specs are deleted rather than archived; decision history stays in `decisions/`. Keep progress tracking and decision history there, never in tracked files. Tracked docs must not link to `private/`. When a decision is made, record it in `private/decisions/` and put the resulting final design in the spec.
- Efficiency claims are only valid once RTL has been through synthesis and place-and-route. Until then only utilization is known. Don't present model numbers or generic Yosys gate counts as power or area results.

## Current state

RTL v0.3.0 exists and matches the model cycle for cycle. **Gemmlet** is an int8 outer-product engine with a T×T int32 accumulator tile (double-banked or single-bank `BANKS = 1`, plain 32-bit adder (the carry-save form was retired after v0.3.0), `OP_LOAD_C = 0xA` in-core `C += A × B`), T²·D 9×9 multipliers (`K_DEPTH = 1` default, `2` selectable; `MAC_PIPE = 1, 2, 3`) and one 2·T·D-byte SRAM read port (plus optional `PANEL_BYTES` via `rtl/common/gml_sram_1rw.sv`). T is a parameter; the spec's design point and all spec figures are T = 8, D = 1 (64 MACs, 128-bit port).

- `docs/specification.md`: the spec and the source of truth, including the memory (§6.3) and host (§6.4) interfaces and the design choices (§10). `docs/golden-vectors.md` is the golden-vector and trace contract between the model and the RTL testbenches.
- `model/`: a cycle-level Python model of the spec that runs the real instruction bytes and checks every result bit-exact against numpy. It is the golden reference for the RTL.
- `rtl/`: SystemVerilog, top `gml_top`, sources in compile order in `rtl/files.f`. `rtl/README.md` covers parameters, the register and memory port contracts, the block map and the Yosys-compatible coding rules.
- `hw/`, `gemmlet.core`, `Bender.yml`: standard EDA/IP packaging (`SystemRDL 2.0`, `CMSIS-SVD`, IEEE 1685 `IP-XACT`, `DeviceTree`, `FuseSoC`, `Bender`, verified by `tools/check_packaging.py`).
- `verif/`: cocotb + Verilator regression against the model (`test_rtl.py` holds the configurations and cases; `tb/` the testbench), plus SymbiYosys proofs in `formal/`.
- `flow/`: physical design with OpenROAD-flow-scripts (`flow/README.md`). The reference is a native ORFS build pinned to `ORFS_COMMIT` in `flow/ppa.py`; never mix its numbers with the `--docker` flow's. `ppa.py run` (RTL to routed layout), `power.py` (activity-based power per workload), `gl_power_check.py` (gate-level timing-annotated glitch cross-check), `results.py collect` (records a run in `flow/records/`, committed). `flow/results.md` is generated from the records only, and CI checks it.
- `rtl/adapters/`: bus and CPU adapters. `gml_axil_regs` (AXI4-Lite to the register port), `gml_apb_regs` (AMBA APB3/APB4 to the register port, 0 wait states), `gml_obi_mem` (unified `OBI_DATA_W`-bit OBI v1.x master and width downsizer for the memory ports, `WR_RVALID = 1` or `0`), `gml_axi_mem` (AXI4 master for the memory ports, built from `gml_axi_rd`, `gml_axi_wr` and `gml_axi_narrow`, with `AXI_DATA_W` = 32/64/`2T×D×8`, `MEM_ADDR_W` = 32..64, read bursts `BURST_BEATS`, coalesced write bursts `WR_BURST_BEATS`, multi-ID `WR_IDS` for fabrics that serialize one ID such as Chipyard's `AXI4ToTL` + `TLFIFOFixer`, and `USER_W` / AXPROT..AXUSER sidebands), `gml_attr_regs` (the runtime `MEM_ATTR` `0x038` & `MEM_USER` `0x03C` registers inside `gml_top_axi`), `gml_xif_regs` (CORE-V-XIF v1.0 custom instructions `gml.wr` / `gml.rd` to the register port, `X_ISSUE_REGISTER_SPLIT = 1` for CVA6 or `0` for CV32E40X, only after commit), `gml_rocc_regs` (Rocket Custom Coprocessor `custom-0` `gml.wr` / `gml.rd` / `gml.irq`, `XLEN = 32` or `64`), and the tops `gml_top_axil`, `gml_top_apb`, `gml_top_obi`, `gml_top_axi`, `gml_top_xif` and `gml_top_rocc`.
- `sw/`: freestanding C driver (`gml.h`, `gml.c`, plus `gml_blas.{h,c}` CBLAS shim and `gml_cmsis_nn.{h,c}` CMSIS-NN / TFLite Micro int8 wrappers; zero `libgcc` on RV32I/IMC, aligned-SWAR 32-bit `transpose4` + 64-bit `transpose8`, `-DGML_XIF`, `-DGML_ROCC` and `-DGML_ZICBOM` backends, `OP_LOAD_C` `gml_gemm_run_acc` & bounded-SRAM `gml_*_run_ktiled`, `gml_depthwise_run`, `gml_gemm_*_w4` int32 W4A8 helpers, `gml_layer_*_chain*` / `gml_layer_bind_chained_input` zero-repack `MODE[12]` layer chaining, `gml_set_wait_fn` IRQ sleep, `ADDR_HI` 64-bit workspace & `MEM_ATTR`/`MEM_USER` helpers), tested against the model (`make sw-test`).
- `bench/e2e/`: end-to-end int8 networks (MLPerf Tiny DS-CNN and ResNet-8, including optional 100% core offload of depthwise conv via `gml_depthwise_run`) run layer by layer on the model and checked bit-exact against the TFLite interpreter's reference kernels through checked-in golden files (`dscnn_golden.npz`, `resnet8_golden.npz`, regenerated only with `export.py` and `ai-edge-litert`); `network.py` writes `results.md` (CI checks it is current), and `t8_dscnn` / `t4_dscnn` / `t8_resnet8` / `t4_resnet8` run the same layers in RTL. TFLite's reference `FULLY_CONNECTED` rounds once and its `CONV_2D` twice; `tflite_ref.ROUNDING` maps each kernel to its form, and the core runs it with that form (`MODE[10]` for single rounding).
- `bench/workloads/gemm.csv`: the single list of GEMM shapes. Benchmarks select rows by tag (`model`, `amx`, `dse`, `layers`, `layerpath`). Add shapes there, never hard-coded in a script.
- `bench/model/`: cycle-level architecture benchmarks (`bench.py` → `results.md`) and tile-size design-space sweep (`dse.py` → `dse.md`).
- `bench/amx/`: real-hardware Apple AMX (M2 Pro) measurements and scripts comparing them with the model.
- `bench/chipyard/`: Chipyard Rocket SoC integration (`gemmlet/`, both MMIO `GemmletRocketConfig` and RoCC `GemmletRoccConfig`) and UC Berkeley Gemmini comparison harness (`gemmini/`).
- `bench/rvv/`: Same-flow TU Wien `Vicuna` RVV 1.0 (`Zve32x`, `VLEN = 256`, `VMEM_W = 128`) synthesis, place-and-route, and activity-power comparison (`bench/rvv/run.sh`, `ppa_rvv.py`, `power_rvv.py`, `collect_rvv.py`).
- `bench/xif/`: OpenHW `CV32E40X` (`RV32IM`) and `CVA6` (`RV64GC`) + `gml_top_xif` Verilator co-simulations (`bash bench/xif/run.sh all`).
- `fpga/`: ECP5 out-of-context synthesis flow (`fpga/ecp5/`) and Sipeed Tang Nano 20K hardware bring-up (`fpga/tangnano20k/`, `92 KiB` BSRAM, `EPI_LANES = 2`, `LOAD_C = 1`, `31.5 MHz` rPLL, full DS-CNN & ResNet-8).

The spec's performance numbers come from the model. If you change the model or the spec's claims, keep them in sync: regenerate `bench/model/results.md` and `bench/model/dse.md` and update the matching spec sections (§6 ISA, §7 performance, §7.3 scaling). CI fails if either committed file differs from a fresh `bench/model/bench.py` / `bench/model/dse.py` run, or if `flow/results.md` differs from `python3 flow/results.py` (regenerated from the records; the flow itself is too slow for CI). Any model change must leave the T = 8 results byte-identical unless the change is intended to move them.

**The RTL and the model must stay cycle-exact.** The RTL's per-cycle evaluation order mirrors the model's (memory responses → MAC unit → ports → front end): later stages see earlier stages' pops in the same cycle, and halt detection uses this cycle's post-update state, like the model's `all_idle`. An SRAM latency of L in the testbench corresponds to model `mem_latency = L + 1`. A behaviour change goes into the model first (spec + tests), then the RTL. `make rtl-test` must stay green, with exact cycle counts, in every configuration. The spec rules that keep the hardware simple are enforced by the model too: at most one `ZERO_C`/`SWAP_C` per MAC cycle, and loop bodies contain only 1-byte instructions.

Every source file starts with an SPDX header: `SPDX-FileCopyrightText` and `SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary` (all rights reserved, `LICENSE`). `make spdx-check` (`tools/check_spdx.py`) enforces this in CI.

## Commands

Setup: `pip install -r requirements.txt` (Python 3.12+). RTL work also needs Verilator ≥ 5, Yosys, SymbiYosys and Yices (`brew install verilator yosys sby yices2`).

From the repo root:

```
make                  # model-test, sw-test, e2e-test, spdx-check, lock-check, doc-check, rtl-lint, rtl-test, formal, synth-check
make model-test       # model pytest suite
make sw-test          # C driver against the model
make e2e-test         # DS-CNN and ResNet-8 end to end on the model, bit-exact against TFLite (bench/e2e, ~20 s)
make spdx-check       # every checked-in source/config file has an SPDX header, synced version & IP packaging, ISA constants in gml_pkg.sv / gml.c / gml.h equal isa.py (tools/check_isa.py)
make model-results    # regenerate bench/model/results.md, bench/model/dse.md and bench/e2e/results.md
make rtl-lint         # the Yosys subset check, then tools/rtl_lint.py: verilator -Wall in 19 configurations + 6 adapter tops + burst/narrow/user AXI + all 7 tops under `GML_NO_PORT_DEFAULTS` + Yosys elaboration, in parallel (all must be warning-free; one table, `-k` to select)
make rtl-test         # cocotb regression, 4,197 cases in 72 configurations (~320 s); builds go to build/rtl/<config>/
make rtl-test-par     # the same regression, one test per process in parallel (tools/rtl_par.py; wall time = the longest test)
make quick            # while RTL changes: lint, CG pattern, rtl-test-par, the seconds-long block proofs, gml_core.sby epi + split_bmc (depth 16); make formal + flows stay the gate before a freeze; split_bmc cannot see PDR slowdowns, so run the unbounded `gml_core.sby split` after any edit in the core proof's cone, even one that only restructures equal logic
make gate             # the local gate (CI does not run while the repository is private): model, driver, e2e, SPDX, lock, doc and results checks, `make quick`, synth-check
make equiv            # proves the RTL equal to the v0.3.0 freeze (9cd0d99) on t8_cpa/t8_epi2/t8_mcu/t8_d2/t16_cpa, so a cleanup keeps its layout records (tools/netlist_equiv.py, ~15 min)
python3 -m pytest verif -q -k t8_default    # one RTL configuration
make rtl-coverage     # regression with Verilator line + toggle coverage (build/rtl-cov/, tools/rtl_coverage.py; manual nightly.yml workflow)
make formal           # SymbiYosys: clock-gating template (check_cg_pattern.py + gml_cg.sby), FIFO (gml_fifo.sby), AXI4-Lite/APB/CV-X-IF/RoCC/OBI adapters, AXI4 master (gml_axi_mem.sby cover/burst/prove/narrow_prove/wburst_prove/burst_prove, and ids_cover/ids/ids_prove including read data at MAX_OUT = 3; ~2.5 min), lazy accumulator clear across BANKS = 1/2, K_DEPTH = 1/2, MAC_PIPE = 1/2/3 (gml_mac_array.sby cpa2/cpa2_b1/cpa2_d2/cpa3/cpa1/cpa1_b1), epilogue lane equal to TFLite's output stage in both roundings (gml_requant.sby pre/post, ~1 min), unbounded core proofs with epilogue live (gml_core.sby epi_nw/epi, k-induction) split port (gml_core.sby split, PDR), registered shape selects equal to the queue-head decode (gml_core.sby shape, PDR)
make formal-nightly   # unbounded 4-bit B (gml_core.sby int4), core proofs for single-bank, shared port, WR_ACK and panel buffer (gml_core.sby bank1_split/bank1/shared/ack/ack_split/panel), single-ID AXI4 master burst read data at MAX_OUT = 3 (gml_axi_mem.sby burst_data), epilogue, 4-bit B, MODE[12] chaining, OP_LOAD_C and the full deadlock rules to depth 16 (gml_core.sby epi_bmc, int4_bmc, chain_bmc, loadc_bmc, deadlock_bmc); 3–30 min each
make flow-results     # rewrite flow/results.md from flow/records/ (no flow run)
make doc-check        # hand-written docs quote flow/results.md's flop counts and comparison figures (tools/check_doc_numbers.py)
make synth-check      # generic Yosys synthesis: no latches, loops or undriven nets (stats in build/synth/)
make fpga             # ECP5 out-of-context synth + nextpnr (fpga/ecp5/; needs nextpnr-ecp5, not part of make)
make clean            # removes build/, dist/, SymbiYosys work dirs, and temporary caches (tools/clean.sh)
```

RTL regression configurations (names for `-k`): `t8_default`, `t8_shared_port`, `t8_small_queues`, `t8_backpressure`, `t8_shared_backpressure`, `t8_no_clock_gating`, `t8_root_cg`, `t8_reference_queues`, `t8_axil`, `t8_axil_prot`, `t8_apb`, `t8_apb_prot`, `t8_obi_32`, `t8_obi_64_sram`, `t8_axi`, `t8_axi_burst`, `t8_axi_ids`, `t8_axi_ids8`, `t8_axi_wburst`, `t8_axi_narrow32`, `t8_axi_narrow64_ids`, `t8_axi_addr64`, `t8_axi_user`, `t8_xif`, `t8_xif_sync`, `t8_rocc`, `t8_rocc_priv32`, `t8_write_ack`, `t8_write_ack_shared`, `t8_edge_cases`, `t8_edge_shared`, `t8_mcu_custom`, `t8_mcu`, `t8_mcu_mac1`, `t4_mcu`, `t8_bank1_epi`, `t8_panel`, `t8_panel_shared`, `t16_panel`, `t4_panel`, `t8_walk_cols`, `t8_walk_panel`, `t8_walk_panel_shared`, `t4_walk_panel`, `t8_w4`, `t8_w4_panel_shared`, `t4_w4`, `t8_fuzz`, `t8_fuzz_panel_shared`, `t4_fuzz`, `t8_epi`, `t8_epi_walk`, `t8_epi_l1`, `t8_epi_l8`, `t8_chain`, `t8_chain_epi`, `t4_chain`, `t8_noepi`, `t8_epi_shared`, `t4_epi`, `t8_dscnn`, `t4_dscnn`, `t8_resnet8`, `t4_resnet8`, `t8_mac1`, `t8_loadc`, `t8_noloadc`, `t8_d2`, `t8_mac3`, `t32`, `t16`, `t4` (72 configurations, 4,197 cases, plus `test_vectors_readmemh` and the unit testbenches in `verif/unit/`, `-k unit`). CI (`.github/workflows/ci.yml`) runs five jobs on every push: model tests on Python 3.12/3.13, SPDX headers, the results-up-to-date diff (plus `tools/check_doc_numbers.py`), rtl-lint/rtl-test/synth-check, and `make formal` on its own (120 min limit, so a slow PDR run never holds up the regression). `.github/workflows/nightly.yml` runs the `make formal-nightly` proofs and `make rtl-coverage` on manual dispatch only (no schedule).

Run model commands from `model/` (`pytest.ini` sets `pythonpath = .`, so imports are `from gemmlet...`):

```
cd model
python3 -m pytest -q                                          # all tests (~14 s)
python3 -m pytest -q tests/test_core.py::test_random_sizes    # single test
python3 -m pytest -q -k signedness                            # by name
python3 -m gemmlet.vectors --m 16 --n 16 --k 16 -o ../build/vectors/x   # golden vectors (build/ is gitignored)
```

Cycle-model benchmark sweeps (from repo root):

```
python3 bench/model/bench.py                                  # ~70 s, rewrites bench/model/results.md
python3 bench/model/dse.py                                    # ~10 min, rewrites bench/model/dse.md (T = 8/16/32)
```

AMX benchmarks (macOS on Apple Silicon only; run from `bench/amx/`):

```
clang -O2 -o amx_peak amx_peak.c
clang -O2 -o amx_gemm amx_gemm.c
clang -O2 -o sgemm_sweep sgemm_sweep.c -framework Accelerate
./amx_peak 50000000 > peak.csv
./amx_gemm > amx_gemm.csv
VECLIB_MAXIMUM_THREADS=1 ./sgemm_sweep > sgemm_1t.csv
./sgemm_sweep > sgemm_mt.csv
python3 compare.py     # reads the CSVs, runs the model, writes results.md (~20 s)
python3 ablation.py    # writes ablation.md (~40 s)
```

`compare.py`, `ablation.py` and `bench/model/bench.py` find `model/` and `bench/workloads/` through `sys.path` entries computed relative to their own file location. The checked-in CSVs are M2 Pro measurements; re-running on other hardware overwrites them. `amx_gemm` and `sgemm_sweep` read their shapes from `gemm.csv` (tags `amx_hand`, `amx_sgemm`; optional path argument, default `../workloads/gemm.csv`) through `workloads.h`. AMX encodings are undocumented and come from corsix/amx.

## Model architecture (`model/gemmlet/`)

- `isa.py`: the ISA. One byte per instruction (`opcode[7:4] | arg[3:0]`); only `CFG` is multi-byte (1 + 32-bit LE immediate). Defines opcodes, the 8 config registers (`A_BASE, B_BASE, C_BASE, C_LD, K, M, N, MODE`), the encoder, `decode`/`disassemble`, and `gemm_kernel()`, the 10-byte reference kernel from spec §6.2.
- `packing.py`: host-side panel packing (spec §5.3). A becomes column panels and B row panels, k-major, T wide (T/2 wide for a final panel with ≤T/2 left), K padded to `kp(k)` (multiple of 8 for every T). `auto_shape` picks the per-tile `(r, c, d)` with `r·c·d = T²`, giving four shapes (at T = 8: 8x8x1, 8x4x2, 4x8x2, 4x4x4). The ISA encodes shapes as full/half, so it's independent of T.
- `core.py`: `GemmletCore`, plus `build_gemm` (packs and builds the memory image and program), `run_gemm(a, b, params, trace=None)` (returns `(C, Stats)`), `read_c` and `reference(a, b)` (numpy int32 GEMM). Each cycle runs in a fixed order: memory responses land → MAC unit → memory port(s) → front end. `Params` holds the size parameters (`tile` T, `port_bytes` W, which defaults to 2T) and the tunable microarchitecture knobs (memory latency, FIFO depth in W-byte vectors, queue depths, `shared_port`, `banks`, `gnt_stall`/`gnt_seed`, `wr_ack`/`wr_resp_latency`/`wr_out_max`, `mac_pipe`, `panel_bytes`, `out_bytes`/`out_shift`/`drain_lanes`, `chain_c` (`MODE[12]` chaining output layout), and the `chain_impl="snapshot"` / `chain_snapshot=False` model studies). `Stats` records cycles, instruction count, per-shape MAC counts, MAC stall reasons (`mac_state`), front-end stall reasons, read/write transactions and bytes, and `gnt` stalls per port (`port_stall`). Passing a list as `trace` collects the event lines defined in `docs/golden-vectors.md`; tracing must never change timing.
- `vectors.py`: the golden-vector exporter for RTL (`python3 -m gemmlet.vectors`).

Properties the model enforces and the tests check:
- Arithmetic is done the hardware way: 9×9 multiplies with sign extension per `MODE`, per-quadrant products summed into 32-bit wrapping accumulators (`do_beat`), as the RTL's carry-propagate adder. Don't replace this with a plain numpy matmul inside the core; the tests compare against `reference()`.
- Per-quadrant arity limits (`HW_CELL_ARITY`: TL 4, TR 2, BL 2, BR 1) are asserted, so a shape/operand-selection bug fails loudly.
- Illegal programs stop with the RTL's error codes at the RTL's cycle (`Stats.error`); `gemmlet/programs.py` holds the edge-case programs shared with the RTL regression (`t8_edge_cases`).
- `build_gemm` asserts that `A_BASE`, `B_BASE`, `C_BASE` and `C_LD` are multiples of W, while `GemmletCore` checks alignment at run time and reports `ERR_ALIGN` on a misaligned address or stride. C rows are padded to whole words, so `C_LD` is not always `4·N` (or `N` for int8 output); use `read_c` to extract C.
- The modelling assumptions are listed in both `model/README.md` and the `core.py` docstring: 1 instruction decoded per cycle, zero-overhead loops, `ZERO_C`/`SWAP_C` take no MAC cycle, `VOUTER_MAC` waits for all its operand bytes, pipelined SRAM reads with fixed latency, ports always granted unless `gnt_stall` > 0 (seeded random `gnt` back-pressure that the RTL testbench reproduces through the shared `GrantSource`; an ungranted request is held unchanged until granted, except on error stop), writes complete at their grant unless `wr_ack` (then after `wr_resp_latency`, FENCE waits for them), no bank conflicts. If you change an assumption, update both places.

`bench/model/bench.py` writes `bench/model/results.md` section by section and labels each spec claim ✅/❌ against the simulated value. When you add a claim to the spec, add a row for it there.

## RTL architecture (`rtl/core/`)

`gml_top` = `gml_regs` (register port, program buffer, perf counters) + `gml_core`. Inside `gml_core`: `gml_frontend` (decoder, 2-level loop stack, tile walker; tile addresses are kept as running offsets, so there are no multipliers outside the array) pushes into the MAC command queue and two stream command queues. `gml_stream` turns stream commands into W-byte reads (round-robin A/B, credit-based so responses never back-pressure, a tag FIFO routes in-order responses to QA/QB). The MAC control in `gml_core` pops operands for a beat; `gml_mac_array` does per-quadrant operand select, T² 9×9 multiplies into a product register, then accumulation into one of two banks the next cycle (one 32-bit carry-propagate adder per cell). `gml_ldc` runs `OP_LOAD_C` (reads a C tile into the active bank) and `gml_epi_fetch` loads a tile column's epilogue parameters, both through the stream engine's read port. `gml_drain` drains the idle bank through a staging register into aligned writes, then clears it (a lazy clear: per bank-quadrant zero flags in `gml_mac_array`, not a write of the bank; `gml_mac_array.sby` proves it equal to writing zeros under `GML_FORMAL_ARRAY`, kept out of the core proof's cone). With `CLK_GATE = 1` (default) the wide register groups are clock-gated through `rtl/common/gml_cg.sv` / `gml_icg.sv` (pattern and rules in `rtl/README.md`); the core proofs run with `CLK_GATE = 0`, and `gml_cg.sby` proves the gating template itself equivalent. All queues use the shared `rtl/common/gml_fifo.sv`, which is proved on its own (`gml_fifo.sby`); `gml_core.sby` proves the whole core (T = 4, any program) with the FIFOs' legal use as assertions (`GML_FORMAL_CORE`). When you add a source file, add it to `rtl/files.f` in compile order (`gml_pkg` first). The Makefile, lint and the cocotb runner all read that list.

Yosys-compatible SV subset (Verilator accepts more, so lint with both): no `import`, so write `gml_pkg::NAME`; no `return`, so assign to the function name; no `$bits(type)`, so use the widths in `gml_pkg` (`MCMD_W`, `SCMD_W`); no `break`; no unary operator directly before a size cast, so write `~(32'(x))` (the pinned ORFS Yosys silently drops the `~` in `~32'(x)`; `tools/check_rtl_subset.py`). Packed structs, enums and packed 2-D arrays are fine. Simulation-only assertions go under `ifndef SYNTHESIS`, and formal properties under `ifdef FORMAL`. Formal environments can't use hierarchical references (Yosys turns `dut.x` into a new free wire), so put properties and covers inside the RTL module.

cocotb (2.x) can't see fields of packed structs through VPI. Monitor flat signals instead (e.g. `u_core.beat_rf`, not `mc.rfull`). The runner passes `sys.path` of the pytest process to the simulator as `PYTHONPATH`, so `verif/test_rtl.py` adds `verif/tb` to `sys.path`.
