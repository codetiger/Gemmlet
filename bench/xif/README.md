<!-- SPDX-FileCopyrightText: 2026 Harishankar Narayanan -->
<!-- SPDX-License-Identifier: Apache-2.0 -->

# Gemmlet with OpenHW CV32E40X (CORE-V-XIF v1.0 + OBI)

Verilator co-simulation of a real OpenHW Group `cv32e40x_core` (`X_EXT = 1`, RV32IM) wired to
`gml_top_xif` (`X_ISSUE_REGISTER_SPLIT = 0`, `ROOT_CG = 1`, `T = 8`, `EPI_LANES = 2`) for custom
`gml.wr` / `gml.rd` register access and `irq_o` `wfi` sleep/wakeup, and `gml_obi_mem`
(`OBI_DATA_W = 32`, `WR_RVALID = 1`) arbitrating with the CPU's data OBI port onto a shared
256 KiB 32-bit OBI SRAM.

```sh
bash bench/xif/run.sh    # clones OpenHW cv32e40x into build/cv32e40x on first run, builds & runs (~15 s)
```

| File | Purpose |
| --- | --- |
| `gml_cv32e40x_soc.sv` | Top-level SoC: `cv32e40x_core` (`X_EXT = 1`) → `cv32e40x_if_xif` → `gml_top_xif` (`X_ISSUE_REGISTER_SPLIT = 0`), `gml_obi_mem` (`OBI_DATA_W = 32`), `irq_o` → `irq_i[11]` (`MEIP`), 2-way round-robin OBI SRAM arbiter, and XIF handshake / sleep monitors. |
| `xif_test.c` | Freestanding RV32IM C firmware compiling `sw/gml.c` (`-DGML_XIF`, zero `libgcc` / zero `libc`): verifies `gml_probe`, load-use hazard forwarding into `gml.wr`/`gml.rd`, taken-branch shadow speculative `gml.wr` squash, `custom-1` offload rejection + illegal-instruction trap (`mcause = 2`), asynchronous interrupt `commit_kill = 1` on an accepted `gml.wr` in `EX`, `gml_set_wait_fn` `wfi` sleep (`core_sleep_o = 1`) + `irq_o` wakeup, a 32×32×32 int8 GEMM, and two TFLite-requantized int8 layers (double rounding and `MODE[10]` single rounding) bit-exact against the Python reference. |
| `build_fw.py` | Generates `xif_ref.h` from `model/`, compiles `xif_test.c` with Clang (`--target=riscv32-unknown-elf -march=rv32im -ffreestanding`), asserts zero undefined symbols (`llvm-nm -u`), and links the RV32 ELF object into `xif_test.hex`. |
| `sim_main.cpp` | Verilator C++ harness. |
| `run.sh` | Fetches OpenHW `cv32e40x` (`d952cd63bc1b`) into `build/cv32e40x` if absent, builds the firmware and Verilator binary in `build/xif/`, runs the simulation, and checks `gml-xif: PASS`. |
