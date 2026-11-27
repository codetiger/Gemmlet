<!-- SPDX-FileCopyrightText: 2026 Harishankar Narayanan -->
<!-- SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary -->

# Gemmlet with OpenHW CV32E40X and CVA6 (CORE-V-XIF v1.0)

Verilator co-simulations of real OpenHW Group cores wired to `gml_top_xif` across both CV-X-IF v1.0
operand-delivery modes (`X_ISSUE_REGISTER_SPLIT = 0` and `1`), both RISC-V word widths (`RV32IM` and
`RV64GC`), and both standard memory fabrics (`OBI` and `AXI4`):

- **`cv32e40x` (`RV32IM`, in-order MCU core):** `cv32e40x_core` (`X_EXT = 1`) → `gml_top_xif`
  (`X_ISSUE_REGISTER_SPLIT = 0`, `ROOT_CG = 1`, `T = 8`, `EPI_LANES = 2`) + `gml_obi_mem`
  (`OBI_DATA_W = 32`, `WR_RVALID = 1`) on a shared 256 KiB 32-bit OBI SRAM.
- **`cva6` (`RV64GC`, 64-bit application core):** `cva6` (`CVXIF_PRESENT = 1`, 4 KiB WT I$/D$ +
  uncached DMA region) → `gml_top_xif` (`X_ISSUE_REGISTER_SPLIT = 1`, `XLEN = 64`, `MEM_ADDR_W = 64`,
  `T = 8`, `EPI_LANES = 2`) + `gml_axi_mem` (`AXI_DATA_W = 64`, `BURST_BEATS = 2`, `WR_IDS = 4`)
  on a shared 64-bit AXI4 memory.

```sh
bash bench/xif/run.sh all         # runs both cv32e40x and cva6 (~25 s)
bash bench/xif/run.sh cv32e40x    # RV32IM + OBI only
bash bench/xif/run.sh cva6        # RV64GC + AXI4 only (uses $ORFS_HOME CVA6 or clones into build/cva6)
```

| File | Purpose |
| --- | --- |
| `gml_cv32e40x_soc.sv` | RV32IM SoC: `cv32e40x_core` (`X_EXT = 1`) → `gml_top_xif` (`X_ISSUE_REGISTER_SPLIT = 0`) + `gml_obi_mem` (`OBI_DATA_W = 32`), `irq_o` → `MEIP`, OBI arbiter, and XIF / `wfi` sleep monitors. |
| `gml_cva6_config_pkg.sv`, `gml_cva6_soc.sv` | RV64GC SoC: OpenHW `cva6` (`CVXIF_PRESENT = 1`) → `gml_top_xif` (`X_ISSUE_REGISTER_SPLIT = 1`, `XLEN = 64`, `ADDR_HI` 64-bit addressing) + `gml_axi_mem` (`AXI_DATA_W = 64`, `BURST_BEATS = 2`, `WR_IDS = 4`), AXI4 interconnect, `irq_o` → `irq_i[0]`, and XIF monitors. |
| `xif_test.c` | Freestanding `RV32IM` / `RV64GC` C firmware compiling `sw/gml.c` (`-DGML_XIF`, zero `libgcc` / zero `libc`): verifies `gml_probe`, load-use hazard forwarding into `gml.wr`/`gml.rd`, speculative branch squash, `custom-1` offload rejection + illegal-instruction trap (`mcause = 2`), asynchronous `MTIP` interrupt handling, `gml_set_wait_fn` `wfi` sleep + `irq_o` wakeup, a 32×32×32 int8 GEMM, and two TFLite-requantized int8 layers (double rounding and `MODE[10]` single rounding) bit-exact against the Python reference. |
| `build_fw.py` | Generates `xif_ref.h`, compiles `xif_test.c` with Clang (`--target=riscv32-unknown-elf` / `riscv64-unknown-elf -ffreestanding`), asserts zero undefined symbols (`llvm-nm -u`), and links ELF32/ELF64 relocations into `xif_test.hex` / `xif_test64.hex`. |
| `sim_main.cpp`, `run.sh` | Verilator C++ harness and build/run script checking `gml-xif: PASS` on both cores. |
