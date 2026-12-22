<!-- SPDX-FileCopyrightText: 2026 Harishankar Narayanan -->
<!-- SPDX-License-Identifier: Apache-2.0 -->

# Changelog

All notable changes to the Gemmlet project. This format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/); the project uses
[Semantic Versioning](https://semver.org/).

## [Unreleased]

Changes after the first `v0.3.0` freeze (`9cd0d99`). The unpublished `v0.3.0` is re-frozen at `799864d`:
all 27 layout records in `flow/records/` (13 configurations on sky130hd, 14 on ASAP7) were placed and
routed at that commit, and `flow/LAYOUT_LOCK.json` locks them.

- **Removed (breaking, before any public release):**
  - The C driver has one function per operation (79 → 52). Every function that needs the core's geometry
    takes `const gml_info *`; the GEMM and layer calls take `GML_OPT_ACC`, `GML_OPT_B_INT4` and
    `GML_OPT_CHAIN` options instead of `_acc`, `_w4`, `_chain` and `_chain_w4` variants; every run
    call takes `max_polls`; `gml_layer_finish` also unpacks the chained layout. Gone: the `_d` / `_w`
    twins, the `*_workspace_bytes_info` twins, the `_timeout` twins, `gml_gemm_acc_program` and
    `gml_layer_finish_chain` (27 functions). The program bytes the driver emits are unchanged.
  - The carry-save accumulator: `ACC_FORM` and `gml_pkg::ACC_CSA`/`ACC_CPA`, the carry inputs of the drain
    and `gml_requant_pre`, and the `gml_info.acc_csa` field. `HW_CONFIG2[6]` is reserved and reads 0. The
    plain adder was already the default and is smaller and lower energy at the same clock (spec §10.2).
  - The `SCMD_DEPTH` parameter of `gml_top` and the adapter tops: the stream command queues are fixed at
    depth 2.
  - Model-only options: the drain-side `LOAD_C` study (`ldc_impl`, `ldc_buf`), the `stg_sim`/`epi_sim`
    debug timings, and the `cpa_latency`/`panel_latency`/`epi_latency` fields (now constants). They no
    longer appear in a golden vector's `meta.json` `params`.
  - `gml_probe`'s fallback for cores without `HW_CONFIG2`.
- **Changed:**
  - The stream engine keeps a panel length in the bits the `K` bound allows (28 at T = 8) instead of 32.
    Same results and cycles.
  - `CTRL` is registered: `START` and `ABORT` take effect the cycle after the register write, so the
    register port no longer reaches the memory request ports (`rd_addr_o`, AXI `AR`) or the core's
    clock-gate enables in the same cycle. `STATUS` reads as before (an accepted `START` reads `BUSY`
    and `PENDING` at once, an accepted `ABORT` clears `BUSY` at once). Run cycle counts are unchanged.
  - With separate ports (`SHARED_PORT = 0`) the read request comes from a register: the stream engine
    decides a read one cycle before it is on the port, and `rd_req_o`/`rd_addr_o` (and AXI `AR`)
    are driven from flops, so no core logic reaches the read port in the same cycle. A read that
    waits for `gnt` no longer holds back panel loads. Reads arrive one cycle later: +1 to +4 cycles
    per GEMM in the model benchmarks (at most 1.8%, on the 114-cycle DS-CNN classifier), and at
    `FIFO_DEPTH = 8` 89% instead of 94% at `mem_latency = 16`. The shared port is unchanged.
  - `gml_top` has a study parameter `ARITY` (default 1): `0` removes the variable-arity edge-tile scheme
    to measure its hardware cost (model `Params.arity`, regression `t8_noarity`, flow profile `t8_noarity`).
  - `LOAD_C` is opt-in: `gml_top`, the six adapter tops and the model's `Params.load_c` default to 0
    (`OP_LOAD_C` raises `ERR_OPCODE`). Set `LOAD_C = 1` for in-core `C += A × B` and K-tiling. The layout
    profiles, the Chipyard wrappers and the Tang Nano boards name it, so no record or build changes.
  - The internal modules (`rtl/core`, `rtl/common`) no longer default `test_en_i`; the tops and adapter
    building blocks keep their port defaults.
  - The model accumulates with 32-bit wrapping adds instead of 3:2 carry-save reduction (same values,
    1.3× faster), and computes all of a beat's quadrant products in one numpy operation (about 2× faster
    again; every generated result is byte-identical).
  - The `GML_FORMAL_CORE` copy of the epilogue parameter fetch is gone (every formal task builds the
    epilogue, so it was identical).
- **Added:** `make equiv` (`tools/netlist_equiv.py`), `make gate` (the CI jobs except the long proofs,
  run locally), `make results-check`, post-route clock and regression-size checks in
  `tools/check_doc_numbers.py`, the unbounded `gml_core.sby int4` proof in `make formal-nightly` (4-bit B; it existed but no target ran it), unbounded `chain` (`MODE[12]`) and `deadlock` (the full deadlock rules) proofs (`OP_LOAD_C` stays bounded: it did not converge in 90 minutes), and tests for `gml_gemm_run_w4`, `gml_layer_run_w4`, the K-tiled
  workspace sizes and the `K_DEPTH` packed sizes.
- **AXI sidebands out of the core (R6):** `gml_top` loses `HAS_MEM_ATTR`, `USER_W`, `AXPROT`,
  `AXCACHE`, `AXQOS`, `AXREGION`, `AXUSER` and the `mem_attr_o` / `mem_user_o` ports, and gains
  `idle_o`. `MEM_ATTR` (`0x038`), `MEM_USER` (`0x03C`) and `HW_CONFIG3[10:4]` are now implemented by
  `rtl/adapters/gml_attr_regs.sv` inside `gml_top_axi`; the register map, the driver and
  `gml_top_axi`'s ports are unchanged, and the other tops read 0 there as before.
- **No clock-gate split at T ≥ 16:** the product register and the accumulator banks keep one clock
  gate per quadrant (plane) at every T. At v0.3.0 the split doubled asap7 `t16_cpa` clock power
  (21.0 → 40.3 mW on gemm64) for +0.5% Fmax. The logic is unchanged at every T (`make equiv`). The `799864d` asap7 `t16_cpa` record measures
  0.630 pJ/MAC on gemm64 (`9cd0d99`: 0.758) and −15.4% energy per MAC (geometric mean of the six record
  workloads), back to the v0.2 level, at 789.1 MHz post-route (`9cd0d99`: 778.8 MHz).
- **Regression:** 4,266 cases in 73 configurations (`t8_acc_csa`, `t8_mac1_csa_shared` and
  `t8_d2_csa_shared` retired; `t8_chain_epi` and `t8_mac3` now build the plain adder).
- **Tooling and docs:**
  - `gml_axi_mem.sv` is split into its read channel (`gml_axi_rd.sv`), write channel (`gml_axi_wr.sv`)
    and narrow-bus stage (`gml_axi_narrow.sv`) (`gml_axi_mem` 886 → 263 lines). Logic unchanged.
  - `gml_core.sv` is split: the `OP_LOAD_C` row writer is `rtl/core/gml_ldc.sv` and the epilogue
    parameter fetch `rtl/core/gml_epi_fetch.sv` (`gml_core` 810 → 719 lines). Logic unchanged.
  - `tools/netlist_equiv.py` keeps every public wire name, so a net that a new module boundary
    renames still pairs through its old name; its v0.3.0 renames apply only against `9cd0d99`.
  - `gml_core.sby shape` (PDR, ~6 min, `make formal`) proves the registered shape selects equal to the
    selects decoded from the MAC queue heads; until now only simulation asserts checked them. The core
    proofs now build the registered form too (it is outside their cone).
  - The formal feature cuts are one formal-only `gml_core` parameter, `FORMAL_CUT` (`gml_pkg::FCUT_*`,
    0 in every build), set per task through `gml_core_env`'s `CUT_*` parameters, instead of six
    `GML_FORMAL_NO_*` defines across five modules; the `LOAD_C` cut is a `LOAD_C = 0` build. Only the
    lemma switches, which add ports, remain defines.
  - `tools/rtl_lint.py` holds the lint matrix as one table and runs it in parallel (`make rtl-lint`).
  - `flow/batch.py status` judges a pulled run (logs, reports and power, no `results/`) by its reports
    instead of calling it missing. `release_layout.py --relock` and `check_lock.py` allow a new lock at
    the same version while it is unpublished. asap7 builds repair to 90 ps setup / 5 ps hold (the
    platform's, not per configuration), and a `t16_mac3` profile targets T = 16 at 1 GHz.
  - Records keep the post-CTS repair outcome (`cts_repair`: cells resized, buffers inserted, endpoints
    left below the margin), which `batch.py status` prints. `fmax_reg2reg_hz` is now `core_clock`'s
    figure: ORFS's bare `finish__timing__fmax` is the virtual I/O clock's. `flow/results.md` notes that
    sky130hd energy per MAC varies by up to about ±5% between layouts of near-identical netlists.
  - `flow/gl_power_check.py` drives `gml_top`'s current ports (`idle_o`).
  - The 3D layout bundles (`ui/data/chip_*.js`, `detail_*.js`, 16 MB per release) are no longer tracked:
    they are generated from the routed layouts, `make dist` ships the ones present, and
    `flow/check_lock.py` checks them against `LAYOUT_LOCK.json` when present.
  - `tools/check_packaging.py` also checks every register bit field: the SystemRDL fields against the
    SVD, the RTL read layout (`gml_regs.sv`, `gml_attr_regs.sv`) and the fields the driver decodes or
    defines. Until now only register offsets were compared.
  - `tools/check_isa.py` (`make spdx-check`) checks the opcodes, `CFG` indices, error codes and `MODE`
    bits in `gml_pkg.sv`, `sw/gml.c` and `sw/gml.h` against `model/gemmlet/isa.py`.
  - `model/gemmlet/rtl_params.py` is the one mapping from RTL build parameters to the model's
    `Params`; `flow/activity.py` uses it, and `test_config_params_match_rtl` checks every regression
    configuration against it.
  - The AXI testbench's `aw_lag` mode (AWREADY one cycle after the address is offered) runs in every
    write-burst configuration, so a burst's data can complete before its address.
  - The spec names the *cycle reference* (the `gml_top` defaults) and the *PPA reference* queues; the
    error codes are a table, the long §10 design-choice paragraphs are split into labelled parts, and
    §7.1's silicon comparison points to `docs/benchmarks.md`.
- **Fixed:** `.github/workflows/nightly.yml` still ran the retired carry-save `gml_mac_array.sby csa1` task and lacked `int4`; `fpga/tangnano20k/board.py`'s AXI build listed its adapter files by hand and lacked `gml_attr_regs`; `tools/ui/build_ui_data.py` read the model's removed carry array; the T = 16 post-route clock in the spec and integration guide (779 MHz, not the v0.2 figure
  775 MHz); stale error-code comments in `gml_pkg`; the `t8_edge_cases` count in `verif/README.md`.

## [v0.3.0] — 2026-11-26

Complete RISC-V & commercial SoC GEMM release: in-core `C += A × B` (`OP_LOAD_C = 0xA`) and bounded-SRAM
`K`-tiling, parameterized `K_DEPTH ∈ {1, 2}` (`128` MACs/cycle at `T = 8`), `MAC_PIPE = 3` (`> 1.07 GHz`
on ASAP7), portable `gml_sram_1rw` 1RW SRAM macro wrapper, commercial AXI4 NoC/IOMMU sidebands
(`USER_W`, runtime `MEM_ATTR` & `MEM_USER` CSRs), APB3/APB4, OBI, RoCC, and OpenHW `CVA6` (`RV64GC`)
CV-X-IF co-simulation, zero-repack `MODE[12]` layer chaining, 100% DS-CNN offload via block-diagonal
depthwise conv, ratified RISC-V `Zicbom` cache hooks + `CBLAS` / `CMSIS-NN` / `TFLite Micro` shims,
standard EDA/IP packaging (`SystemRDL 2.0`, `CMSIS-SVD`, IEEE 1685 `IP-XACT`, `DeviceTree`, `FuseSoC`,
`Bender`), unbounded epilogue formal verification, same-flow TU Wien `Vicuna` RVV 1.0 (`Zve32x`)
physical-design comparison, Tang Nano 20K `92 KiB` BSRAM (`31.5 MHz` rPLL) full DS-CNN & ResNet-8
hardware runs, and 28 single-commit native ORFS `d0e5b3c13` post-route records (`9cd0d99`).

### Added

- **Core ISA, scaling & portable SRAM (`rtl/core/`, `rtl/common/gml_sram_1rw.sv`, `model/`):**
  - **`OP_LOAD_C = 0xA` (`LOAD_C = 1` default, `HW_CONFIG3[0]`):** streams an existing `int32` `C` tile
    from memory (`C_BASE`, `C_LD`) into the active accumulator bank prior to `VOUTER_MAC`, enabling
    native `C += A × B` (`β ∈ {0, 1}` BLAS GEMM) and arbitrary-`K` SRAM tiling with hardware `MODE[9]`
    requantization and `MODE[12]` chaining on the final `K` chunk.
  - **`K_DEPTH ∈ {1, 2}` (`HW_CONFIG3[2:1]`):** sums `D` `k`-planes per beat onto a balanced
    `W = 2·T·D`-byte port (`128` MACs/cycle on a 256-bit port at `T = 8, D = 2`, `t8_d2`).
  - **`MAC_PIPE = 3` (`HW_CONFIG3[3]`) & parallel `ACC_CSA` drain start-row read:** registers the
    per-quadrant operand-select muxes ahead of the `9×9` multipliers (`t8_mac3`, closing `> 1.08 GHz`
    post-route on ASAP7) and pre-selects row 0 of `active_q` on `SWAP_C`.
  - **`MODE[12]` zero-repack layer-chaining output (`CHAIN_C`) & single-bank `BANKS = 1` MCU profiles:**
    int8 C drained directly in the next layer's `A`-panel layout. The array accumulates `Cᵀ` in this
    mode (operands swapped at its inputs), so the ordinary row read port returns one C column per
    cycle and no second bank read port is needed (about 1k cells instead of 16k). Plus ultra-compact
    single-bank `t8_mcu`, `t8_mcu_mac1`, and `t4_mcu` profiles (`ROOT_CG`, `PERF = 0`).
  - **`LOAD_C = 0` in the lean and MCU reference builds:** the in-core `C += A × B` load port (a load
    mux on every accumulator bit, about 6k cells) stays in the inference (`t8_epi2`, `t8_epi4`) and
    AXI (`t8_axi`) builds that K-tile layers in a bounded SRAM.
  - **Portable synchronous `1RW` SRAM wrapper (`gml_sram_1rw.sv`):** maps `PANEL_BYTES > 128` cleanly
    to OpenRAM `sky130_sram_1rw1r_128x256_8` (`GML_SRAM_SKY130`), ASAP7 FakeRAM (`GML_SRAM_ASAP7`),
    inferred FPGA block RAM, or clock-gated flip-flops under `FORMAL`.
- **Commercial SoC buses, RISC-V coprocessors & EDA packaging (`rtl/adapters/`, `hw/`, `bench/xif/`):**
  - **AXI4 NoC / IOMMU sidebands & narrow/burst extensions (`gml_axi_mem`, `gml_top_axi`):**
    parameterized `USER_W` (`m_aruser_o` / `m_awuser_o` for RISC-V IOMMU `device_id`, WorldGuard, or
    SMMU StreamID), runtime `MEM_ATTR` (`0x038`) and `MEM_USER` (`0x03C`) CSRs, `32`/`64`-bit narrow
    downsizer, coalesced write bursts (`WR_BURST_BEATS`), and `32..64`-bit `ADDR_HI` (`0x034`) addressing.
  - **APB3/APB4 (`gml_apb_regs`, `gml_top_apb`), unified OBI (`gml_obi_mem`, `gml_top_obi`), and RoCC
    (`gml_rocc_regs`, `gml_top_rocc`),** plus OpenHW **`CVA6` (`RV64GC`)** and **`CV32E40X` (`RV32IM`)**
    CV-X-IF RTL co-simulations (`bench/xif/`).
  - **Standard IP packaging (`hw/`, `gemmlet.core`, `Bender.yml`):** `SystemRDL 2.0`, `CMSIS-SVD`,
    IEEE 1685-2014 `IP-XACT`, Linux/Zephyr `DeviceTree` binding + `.dtsi`, `FuseSoC`, and `Bender`
    manifests verified in CI by `tools/check_packaging.py`.
- **Software portability, shims & 100% MLPerf Tiny offload (`sw/`, `bench/e2e/`):**
  - Ratified RISC-V **`Zicbom`** (`-DGML_ZICBOM`, `cbo.clean`/`cbo.inval`) cache maintenance,
    `-DGML_ROCC` backend, `gml_set_wait_fn` IRQ sleep, `gml_gemm_run_acc` & bounded-SRAM
    `gml_*_run_ktiled`, `gml_gemm_*_w4`, zero-repack `gml_layer_*_chain*`, and `gml_depthwise_*`
    channel-grouped block-diagonal depthwise convolution (`bench/e2e/`).
  - Drop-in integer CBLAS shim (`sw/gml_blas.{h,c}`, `gml_cblas_gemm_s8`) and `CMSIS-NN` /
    `TFLite Micro` int8 operator wrappers (`sw/gml_cmsis_nn.{h,c}`) with scalar RISC-V fallback.
- **Verification, RVV 1.0 baseline, FPGA & 28 silicon records (`verif/`, `bench/rvv/`, `fpga/`, `flow/`):**
  - **4,328 cocotb regression cases across 75 configurations** (`96.3%` line / `100%` reachable line
    coverage across all 28 synthesizable RTL modules), coverage-guided fuzzer (`tools/fuzz_cov.py`),
    unbounded `k`-induction proof of `gml_core` with live epilogue (`epi_nw`/`epi`), `loadc_bmc`, and
    a routed-netlist replay (`flow/gl_power_check.py`): Icarus zero-delay and post-route SDF-derived
    per-cell output delays (an approximation, not path-specific SDF annotation), checked against the
    RTL at every cycle boundary.
  - **Same-flow TU Wien `Vicuna` RVV 1.0 (`Zve32x`, `VLEN = 256`, `VMEM_W = 128`) physical-design
    comparison (`bench/rvv/`):** placed, routed, and activity-power measured in native ORFS `d0e5b3c13`
    `sky130hd` (`vicuna128_p14`, `73.8 MHz` Fmax, `1.305 mm² / 347.6 kGE`, `18,718` flip-flops,
    `1,143.8 pJ/MAC` engine / `1,146.2 pJ/MAC` with OpenRAM on 64³ int8 GEMM).
  - **Tang Nano 20K `92 KiB` BSRAM & `31.5 MHz` rPLL bring-up (`fpga/tangnano20k/`):** full MLPerf Tiny
    DS-CNN (`201,200` core cycles) and ResNet-8 (`894,331` core cycles) bit-exact on hardware with
    `EPI_LANES = 2` and `LOAD_C = 1`.
  - **28 single-commit native ORFS `d0e5b3c13` post-route records (`flow/records/`, RTL `9cd0d99`),**
    14 on `sky130hd` and 14 on `asap7` (zero DRC errors, positive setup and hold slack on every run),
    adding `t8_d2`, `t8_mac1`, `t8_mac3`, `t8_mcu`, `t8_mcu_mac1`, `t4_mcu` and `t8_panel1k` to the
    v0.2 profiles. The lean `t8_cpa` keeps v0.2's clocks with more slack (`108.0 MHz` on sky130hd,
    `1,030.3 MHz` on ASAP7) at the same area (`0.688 mm²`, `10,298 µm²`, `+0.9%` on ASAP7) and
    `+0.7%` / `+2.0%` geometric-mean energy per MAC; the profiles with `LOAD_C = 1` (`t8_epi2`,
    `t8_epi4`, `t8_axi`) pay `10–17%` more cell area and `11–18%` more geometric-mean energy per MAC than in v0.2.
    sky130hd `t8_mac1` (13 ns), `t8_axi` (11 ns, 30%) and `t8_d2` (33%) and ASAP7 `t8_axi` (1,100 ps)
    run at the clock or utilization they close. The routed sky130hd `t8_cpa` netlist replays
    bit-exact at gate level; zero-delay gate activity is within `−0.4%` / `−4.9%` of the RTL-activity
    power, an SDF-derived glitch estimate `+21.7%` / `+11.1%` (`gemm64` / `fcae_fc640_128`).

### Fixed

- **Synthesized `K` handling (`rtl/core/gml_frontend.sv`):** the Yosys bundled with the pinned ORFS
  reads a unary operator written directly before a size cast as part of the cast size, so
  `~32'(K_MASK)` elaborated as `32'(K_MASK)`. Synthesized netlists rejected every `K > 7` with
  `ERR_CFG_VAL` and padded `K` wrongly, while Verilator, the model and the formal proofs saw the
  intended logic. The expressions are now parenthesized (`~(32'(K_MASK))`, same RTL behaviour), and
  `make rtl-lint` rejects the construct (`tools/check_rtl_subset.py`). Found by the routed-netlist
  replay; netlists synthesized from `b1ca121` are not used for this release's records.

## [v0.2.0] — 2026-11-24

Single-commit (`792b073`) post-route PPA & real-operand power batch across all 15 Gemmlet reference
and inference profiles, same-flow UC Berkeley Gemmini (`8×8 leanConfig`) physical-design comparison,
and complete unbounded formal sign-off.

### Added

- **Expanded single-commit native ORFS & activity-power records (`flow/records/`, `flow/results.md`):**
  - 15 post-route PPA records at one frozen RTL commit (`792b073`, zero DRC errors, positive setup
    and hold slack on every run) across **sky130hd (100 MHz)** and **ASAP7 (1 GHz; 952 MHz on
    `t8_axi`, 741 MHz on `t16_cpa`)**, adding the TFLite epilogue profiles (`t8_epi2`, `t8_epi4`)
    and the AXI4-Lite + AXI4 bus-adapter top (`t8_axi`), plus real MLPerf Tiny quantized layer
    workloads (`dscnn_conv_real`, `resnet8_conv32_real`) and 4-bit weight (`gemm64_w4`, W4A8) power
    rows, managed by a resumable batch runner (`flow/batch.py`).
- **Same-flow Gemmini 8×8 physical-design baseline (`bench/chipyard/gemmini/`):**
  - Placed and routed `Gemmini8x8RocketConfig` (`leanConfig`, 64 int8 MACs/cycle) through the same
    OpenROAD-flow-scripts commit (`d0e5b3c13`), sky130hd PDK, utilization, seeds, Verilator 5.054
    SAIF capture, and OpenRAM `sky130_sram_1rw1r_128x256_8` macro model (`collect_gemmini.py` →
    `bench/chipyard/gemmini/records/sky130hd.json`), publishing both engine-only and engine + SRAM
    comparison tables in `flow/results.md` and `docs/benchmarks.md`.
- **1:1 3D silicon layout & routing re-extraction (`ui/data/`, `flow/LAYOUT_LOCK.json`):**
  - Re-extracted exact 1:1 DBU cell placement (`chip_asap7.js`, `chip_sky130hd.js`, 100.00% row
    fill) and lossless routed metal/via bundles (`detail_asap7.js`, `detail_sky130hd.js`), locked
    as `v0.2.0`.

### Changed

- **Core formal proof configuration (`verif/formal/gml_core.sby`):** enabled the `u_macq` FIFO head
  lemma (proved in `gml_fifo.sby`) on `split` and `split_bmc`, converging the unbounded `split`
  proof in ~19 minutes (`17/17` `make formal` and `make formal-nightly` suites passing).

## [v0.1.0] — 2026-11-24

Initial release of **Gemmlet**, a compact, Chisel-free int8/W4A8 outer-product matrix
coprocessor in parameterized SystemVerilog for RISC-V SoCs.

### Added

- **Parameterized SystemVerilog RTL core (`rtl/core/gml_top.sv`):**
  - `T × T` int8/uint8 outer-product engine (`T = 4, 8, 16, 32`; default `T = 8` with 64 9×9
    multipliers and 128-bit OBI-style memory ports), double-banked `T × T` int32 accumulator tile
    (`SC`) with selectable plain carry-propagate (`ACC_CPA`, default) or carry-save (`ACC_CSA`)
    accumulation and lazy per-quadrant bank clearing.
  - Variable-arity accumulate cells (`r × c × d = T²`) folding idle multiplier quadrants onto extra
    `k` steps on edge and corner tiles with fixed wiring and no crossbar, 2-beat `VOUTER_MAC`,
    2-level zero-overhead hardware loops (`LOOP_T`, `LOOP_K`), autonomous **10-byte GEMM kernel**,
    column-major tile walk (`MODE[8]`), 4-bit B weight unpacking (`MODE[11]`, W4A8), optional
    on-chip panel replay buffer (`PANEL_BYTES`), selectable 1- or 2-stage MAC pipeline (`MAC_PIPE`),
    two-level integrated clock gating (`gml_cg` / `gml_icg`), and hardware capability discovery
    (`ID = 0x474D_0001`, `HW_CONFIG`, `HW_CONFIG2`, `STATUS.PENDING`, `PERF_*` counters).
  - **Output quantization paths:** shift-and-clamp int8 output (`MODE[2]`, `MODE[7:3]`) and an
    optional 5-stage TFLite-exact per-channel int8 requantization epilogue (`EPI_LANES`, `MODE[9]`,
    `CFG` 8 `EPI_BASE`, `CFG` 9 `EPI_OUT`) supporting both TFLite double rounding and
    `TFLITE_SINGLE_ROUNDING` (`MODE[10]`).
- **Standard SoC & CPU bus adapters (`rtl/adapters/`):**
  - `gml_axil_regs` (AXI4-Lite slave with optional `CHECK_PROT`), `gml_axi_mem` (AXI4 memory master
    with single-beat INCR, cache-line read burst buffer `BURST_BEATS`, and multi-ID out-of-order
    read/write slots `WR_IDS` / `LINES`), `gml_xif_regs` (commit-gated OpenHW CV-X-IF `gml.wr` /
    `gml.rd` coprocessor adapter), and top wrappers `gml_top_axil`, `gml_top_axi`, `gml_top_xif`
    (with `GML_NO_PORT_DEFAULTS` support for strict SystemVerilog toolchains).
- **Cycle-exact Python reference model (`model/gemmlet/`):**
  - Executes real instruction bytes bit-exact against numpy and TFLite reference kernels, enforces
    hardware arity and alignment/deadlock error rules, and exports golden vectors and cycle traces
    (`python3 -m gemmlet.vectors`).
- **Freestanding C99 driver (`sw/gml.h`, `sw/gml.c`, `libgml.a`):**
  - Zero-allocation, libc-free driver providing dynamic capability probing (`gml_probe`), A/B/int4
    panel packing and fused NHWC `im2col` (`gml_pack_a_conv`), input zero-point folding, epilogue
    table packing, memory barriers and cache-maintenance hooks, and one-call int32 GEMM and
    TFLite-quantized int8/W4A8 layer APIs (memory-mapped or `-DGML_XIF`).
- **Verification & formal proofs (`verif/`):**
  - **3,603 cocotb + Verilator differential regression cases across 50 configurations** (including
    seeded random program fuzzing, random OBI back-pressure, multi-ID out-of-order AXI, CV-X-IF, and
    real MLPerf Tiny layers), standalone `$readmemh` golden-vector and multiplier partial-product
    unit tests, and Verilator line/toggle coverage (`make rtl-coverage`).
  - **SymbiYosys formal verification (`make formal`, `make formal-nightly`):** unbounded proofs for
    clock-gating equivalence (`gml_cg.sby`), ring FIFOs (`gml_fifo.sby`), lazy accumulator clear
    (`gml_mac_array.sby`), AXI4-Lite / AXI4 / CV-X-IF adapters, combinational equivalence of the
    epilogue lane against TFLite in both roundings (`gml_requant.sby`), and `T = 4` core invariants
    (`gml_core.sby`).
- **Benchmarks, SoC & FPGA validation (`bench/`, `fpga/`):**
  - Cycle-model architecture benchmarks and tile-size DSE (`bench/model/results.md`,
    `bench/model/dse.md`), end-to-end int8 MLPerf Tiny DS-CNN and ResNet-8 inference bit-exact against
    TFLite (`bench/e2e/`), Apple AMX (M2 Pro) outer-product silicon reference (`bench/amx/`),
    Chipyard Rocket SoC integration (`GemmletRocketConfig`, `bench/chipyard/gemmlet/`) and UC Berkeley
    Gemmini comparison harness (`bench/chipyard/gemmini/`), ECP5 synthesis resource flow (`fpga/ecp5/`),
    and Sipeed Tang Nano 20K (GW2AR-18) hardware validation over block RAM and SDRAM
    (`fpga/tangnano20k/`).
- **Physical design & interactive 3D explorer (`flow/`, `ui/`, `docs/`):**
  - Reproducible OpenROAD-flow-scripts (`ORFS`) synthesis, place-and-route, and post-route
    activity-based power flow with locked records (`flow/records/`, `flow/LAYOUT_LOCK.json`) on
    **ASAP7 (7 nm, 1 GHz)** and **sky130hd (130 nm, 100 MHz)**, complete specification and SoC
    integration documentation (`docs/`), and a browser-based RTL schematic, cycle dataflow, and
    1:1 WebGL 2.0 3D routed silicon explorer (`ui/`).

[Unreleased]: https://github.com/codetiger/Gemmlet/compare/v0.3.0...HEAD
[v0.3.0]: https://github.com/codetiger/Gemmlet/compare/v0.2.0...v0.3.0
[v0.2.0]: https://github.com/codetiger/Gemmlet/compare/v0.1.0...v0.2.0
[v0.1.0]: https://github.com/codetiger/Gemmlet/releases/tag/v0.1.0
