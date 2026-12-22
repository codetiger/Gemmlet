<!-- SPDX-FileCopyrightText: 2026 Harishankar Narayanan -->
<!-- SPDX-License-Identifier: Apache-2.0 -->

# Verification Scope

Summary of what Gemmlet's verification covers, how to reproduce it, and what remains outside its scope. Detailed case lists live in [`verif/README.md`](../verif/README.md).

## 1. Differential RTL Regression

`make rtl-test` builds `gml_top` and all adapters in Verilator across **73 configurations** and runs **4,266 cases** (plus a standalone `$readmemh` golden-vector test and the epilogue multiplier unit testbench in `verif/unit/`). Each case runs a real program through the register port and checks:

1. Final memory and `C` bit-exact against numpy (and TFLite tensors on network cases);
2. Every read, write, and MAC-start cycle and shape against the Python cycle model;
3. All performance counters, error codes, and total cycles.

In all configurations except the nine with AXI bursts or narrow-bus/OBI serialization (which alter memory timing), the RTL matches the cycle model cycle for cycle. Those nine check bit-exact results, per-stream read order, writes, MAC shapes, and non-cycle counters.

Covered features: `T ∈ {4, 8, 16, 32}`, `K_DEPTH ∈ {1, 2}`, `MAC_PIPE ∈ {1, 2, 3}`, `BANKS ∈ {1, 2}`, shared/split ports, clock gating on/off + `ROOT_CG`, panel buffer (`gml_sram_1rw`), `OP_LOAD_C`, 4-bit B (`MODE[11]`), chaining output (`MODE[12]`), TFLite epilogue (both roundings), AXI4-Lite, APB3/APB4 (`CHECK_PROT`), OBI (32/64-bit), AXI4 (burst, write-burst, narrow 32/64-bit, 48-bit `ADDR_HI`, multi-ID, `USER_W`/`MEM_ATTR`), CV-X-IF, RoCC, random `gnt` stalls (10–80%), illegal programs, fuzzing, mid-run `ABORT`, and `K = 0`.

## 2. Formal Verification (SymbiYosys)

| Proof | Scope | Target |
| --- | --- | --- |
| `gml_cg.sby` + `check_cg_pattern.py` | Every gated register follows the `gml_cg` template; ICG latch model equals enable flop across 1/2/3-level hierarchies and `test_en_i` scan bypass | `make formal` |
| `gml_mac_array.sby` | `T = 4` array: lazy accumulator clear equals eager zero write across `BANKS = 1/2`, `K_DEPTH = 1/2`, `MAC_PIPE = 1/2/3` | `make formal` |
| `gml_requant.sby` | Combinational equivalence of the TFLite epilogue pipeline (4 of 5 stages) against TFLite's double and single rounding for every input (multiplier partial products checked by 4M-pair unit testbench) | `make formal` |
| `gml_fifo.sby` | Occupancy, pointer-ring, no overflow/underflow, in-order data for depths 2/3/4/8/16 | `make formal` |
| `gml_axil_regs.sby`, `gml_apb_regs.sby` | AXI4-Lite and APB3/APB4 protocol handshakes, response stability, `CHECK_PROT` | `make formal` |
| `gml_xif_regs.sby`, `gml_rocc_regs.sby` | CV-X-IF (`X_ISSUE_REGISTER_SPLIT = 0/1`, commit/kill gating) and RoCC (`XLEN = 32/64`, `CHECK_PRIV`) | `make formal` |
| `gml_obi_mem.sby` | OBI v1.x request stability, narrow-beat reassembly, write credit tracking, orphan drain | `make formal` |
| `gml_axi_mem.sby` | Unbounded AXI4 master protocol, narrow-bus reassembly, coalesced write bursts, orphan tracking, and unbounded multi-ID read-data equality (`ids_prove`) | `make formal` |
| `gml_core.sby` (`split`, `epi`, `shape`) | Unbounded `T = 4` core control invariants (no accumulate into draining bank, no queue overflow/underflow, OBI stability) with epilogue live, plus registered shape-select equivalence | `make formal` |
| Extended core & AXI proofs | Unbounded `T = 4` proofs for `BANKS = 1`, shared port, `WR_ACK`, panel buffer, 4-bit B, `MODE[12]` chaining, full deadlock rules, and single-ID burst read-data equality; depth-16 BMC for `OP_LOAD_C` | `make formal-nightly` |

**Not formally proved:** GEMM datapath arithmetic (verified via differential regression; only the epilogue lane is formally proved against TFLite) and `T > 4` core control invariants (simulation-only).

## 3. Model, Driver, Co-Simulation & Synthesis

- **`make model-test` (871 tests):** Bit-exact GEMM vs. numpy, ISA encoding/decoding, packing, all `MODE` features, coverage-guided program fuzzing, error codes, and traces.
- **`make sw-test` (184 tests):** Byte-exact packing vs. model, RV32IMC/RV64IMC freestanding cross-compilation (zero `libgcc` dependencies), K-tiling, depthwise offload, CBLAS and CMSIS-NN shims.
- **`make e2e-test`:** End-to-end MLPerf Tiny DS-CNN and ResNet-8 bit-exact against TFLite.
- **CPU Co-Simulations:** OpenHW `CV32E40X` & `CVA6` + `gml_top_xif` (`bench/xif/`), Chipyard RV64GC Rocket + `gml_top_axi`/`gml_top_rocc` (`bench/chipyard/gemmlet/`), and `CV32E40X` + Vicuna RVV baseline (`bench/rvv/`).
- **`make rtl-lint` & `make synth-check`:** Warning-free Verilator `-Wall` across 19 parameter sets + all adapter tops + `GML_NO_PORT_DEFAULTS`, plus generic Yosys synthesis (no unintended latches, loops, or undriven nets).
- **`make lock-check`:** Verifies all 27 committed post-route OpenROAD records in `flow/records/` (and same-flow Gemmini/Vicuna baselines) against [`flow/LAYOUT_LOCK.json`](../flow/LAYOUT_LOCK.json).

## 4. Coverage & Known Gaps

- **Simulation coverage (`make rtl-coverage`):** **97.2% line coverage (`664/683`)** and **88.1% toggle coverage** across `rtl/` (the 19 unhit lines are unreachable defensive arms or elaboration constants). Branch and expression coverage are not collected.
- **No fabricated ASIC:** Silicon validation is post-route OpenROAD STA/DRC/power plus live FPGA hardware runs (full DS-CNN and ResNet-8 bit-exact on Tang Nano 20K in [`fpga/README.md`](../fpga/README.md)).

## 5. Reproducing

```sh
pip install -r requirements.txt
make model-test sw-test e2e-test  # no EDA tools
make rtl-lint rtl-test            # Verilator + cocotb
make formal                       # SymbiYosys
make synth-check lock-check       # Yosys synthesis + PPA record lock
```
