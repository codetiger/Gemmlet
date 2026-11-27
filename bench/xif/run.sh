#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Harishankar Narayanan
# SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
#
# Build and run the OpenHW CV-X-IF Verilator co-simulations:
#   CORE=cv32e40x  OpenHW CV32E40X (RV32IM, X_ISSUE_REGISTER_SPLIT = 0) + gml_top_xif + gml_obi_mem
#   CORE=cva6      OpenHW CVA6 (RV64GC, X_ISSUE_REGISTER_SPLIT = 1) + gml_top_xif + gml_axi_mem
#   CORE=all       both (default)
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
cd "$ROOT"

CORE=${1:-${CORE:-all}}
PYTHON=${PYTHON:-python3}
VERILATOR=${VERILATOR:-verilator}
ORFS_HOME=${ORFS_HOME:-$HOME/Development/OpenROAD-flow-scripts}

run_cv32e40x() {
  local CV32_DIR=${CV32_DIR:-build/cv32e40x}
  local CV32_COMMIT=d952cd63bc1b4eb58cd893c28ef8283c781e345e
  local OUT_DIR=${OUT_DIR:-build/xif}

  if [ ! -f "$CV32_DIR/rtl/cv32e40x_core.sv" ]; then
    echo "[xif] cloning OpenHW cv32e40x ($CV32_COMMIT) into $CV32_DIR..."
    git clone --quiet https://github.com/openhwgroup/cv32e40x.git "$CV32_DIR"
    git -C "$CV32_DIR" checkout --quiet "$CV32_COMMIT"
  fi

  mkdir -p "$OUT_DIR"
  "$PYTHON" bench/xif/build_fw.py "$OUT_DIR" --arch cv32e40x

  local CV32_RTL="$CV32_DIR/rtl"
  local CV32_BHV="$CV32_DIR/bhv"
  local CV32_SRCS=(
    "$CV32_RTL/include/cv32e40x_pkg.sv"
    "$CV32_RTL/cv32e40x_if_c_obi.sv"
    "$CV32_RTL/cv32e40x_if_xif.sv"
    "$CV32_RTL/cv32e40x_align_check.sv"
    "$CV32_RTL/cv32e40x_if_stage.sv"
    "$CV32_RTL/cv32e40x_csr.sv"
    "$CV32_RTL/cv32e40x_debug_triggers.sv"
    "$CV32_RTL/cv32e40x_cs_registers.sv"
    "$CV32_RTL/cv32e40x_register_file.sv"
    "$CV32_RTL/cv32e40x_register_file_wrapper.sv"
    "$CV32_RTL/cv32e40x_write_buffer.sv"
    "$CV32_RTL/cv32e40x_lsu_response_filter.sv"
    "$CV32_RTL/cv32e40x_load_store_unit.sv"
    "$CV32_RTL/cv32e40x_id_stage.sv"
    "$CV32_RTL/cv32e40x_i_decoder.sv"
    "$CV32_RTL/cv32e40x_m_decoder.sv"
    "$CV32_RTL/cv32e40x_a_decoder.sv"
    "$CV32_RTL/cv32e40x_b_decoder.sv"
    "$CV32_RTL/cv32e40x_decoder.sv"
    "$CV32_RTL/cv32e40x_compressed_decoder.sv"
    "$CV32_RTL/cv32e40x_sequencer.sv"
    "$CV32_RTL/cv32e40x_alignment_buffer.sv"
    "$CV32_RTL/cv32e40x_prefetch_unit.sv"
    "$CV32_RTL/cv32e40x_mult.sv"
    "$CV32_RTL/cv32e40x_int_controller.sv"
    "$CV32_RTL/cv32e40x_clic_int_controller.sv"
    "$CV32_RTL/cv32e40x_ex_stage.sv"
    "$CV32_RTL/cv32e40x_wb_stage.sv"
    "$CV32_RTL/cv32e40x_div.sv"
    "$CV32_RTL/cv32e40x_alu.sv"
    "$CV32_RTL/cv32e40x_ff_one.sv"
    "$CV32_RTL/cv32e40x_popcnt.sv"
    "$CV32_RTL/cv32e40x_alu_b_cpop.sv"
    "$CV32_RTL/cv32e40x_controller_fsm.sv"
    "$CV32_RTL/cv32e40x_controller_bypass.sv"
    "$CV32_RTL/cv32e40x_controller.sv"
    "$CV32_RTL/cv32e40x_instr_obi_interface.sv"
    "$CV32_RTL/cv32e40x_data_obi_interface.sv"
    "$CV32_RTL/cv32e40x_prefetcher.sv"
    "$CV32_RTL/cv32e40x_sleep_unit.sv"
    "$CV32_RTL/cv32e40x_core.sv"
    "$CV32_RTL/cv32e40x_mpu.sv"
    "$CV32_RTL/cv32e40x_pma.sv"
    "$CV32_RTL/cv32e40x_pc_target.sv"
    "$CV32_RTL/cv32e40x_wpt.sv"
    "$CV32_BHV/cv32e40x_sim_clock_gate.sv"
  )

  "$VERILATOR" --cc --exe --build -j 4 -O2 -Wno-fatal \
    --Mdir "$OUT_DIR/obj_dir" \
    --top-module gml_cv32e40x_soc \
    "+incdir+$CV32_RTL/include" \
    "${CV32_SRCS[@]}" \
    -f rtl/files.f \
    bench/xif/gml_cv32e40x_soc.sv \
    bench/xif/sim_main.cpp \
    -o gml_cv32e40x_soc > "$OUT_DIR/verilator.log" 2>&1

  "$OUT_DIR/obj_dir/gml_cv32e40x_soc" "+HEX=$OUT_DIR/xif_test.hex" | tee "$OUT_DIR/run.log"
  grep -q "^gml-xif: PASS$" "$OUT_DIR/run.log"
}

run_cva6() {
  local CVA6_DIR=${CVA6_DIR:-$ORFS_HOME/flow/designs/src/cva6}
  local OUT_DIR=${OUT_DIR_CVA6:-build/xif_cva6}
  if [ ! -f "$CVA6_DIR/core/cva6.sv" ]; then
    CVA6_DIR=build/cva6
    if [ ! -f "$CVA6_DIR/core/cva6.sv" ]; then
      echo "[xif] cloning OpenHW cva6 into $CVA6_DIR..."
      git clone --depth 1 --recurse-submodules --quiet https://github.com/openhwgroup/cva6.git "$CVA6_DIR"
    fi
  fi

  mkdir -p "$OUT_DIR"
  "$PYTHON" bench/xif/build_fw.py "$OUT_DIR" --arch cva6

  local CVA6_SRCS=()
  for f in "$CVA6_DIR"/common/local/util/*.sv; do CVA6_SRCS+=("$f"); done
  CVA6_SRCS+=(
    "$CVA6_DIR/core/include/config_pkg.sv"
    "bench/xif/gml_cva6_config_pkg.sv"
    "$CVA6_DIR/core/include/riscv_pkg.sv"
    "$CVA6_DIR/core/include/ariane_pkg.sv"
    "$CVA6_DIR/core/include/build_config_pkg.sv"
    "$CVA6_DIR/core/include/std_cache_pkg.sv"
    "$CVA6_DIR/core/include/wt_cache_pkg.sv"
  )
  for f in "$CVA6_DIR"/vendor/pulp-platform/common_cells/src/*.sv; do CVA6_SRCS+=("$f"); done
  CVA6_SRCS+=("$CVA6_DIR/core/cvfpu/src/fpnew_pkg.sv")
  for f in "$CVA6_DIR"/vendor/pulp-platform/axi/src/*.sv; do CVA6_SRCS+=("$f"); done
  CVA6_SRCS+=(
    "$CVA6_DIR/core/cvfpu/src/fpnew_cast_multi.sv"
    "$CVA6_DIR/core/cvfpu/src/fpnew_classifier.sv"
    "$CVA6_DIR/core/cvfpu/src/fpnew_divsqrt_multi.sv"
    "$CVA6_DIR/core/cvfpu/src/fpnew_fma.sv"
    "$CVA6_DIR/core/cvfpu/src/fpnew_fma_multi.sv"
    "$CVA6_DIR/core/cvfpu/src/fpnew_noncomp.sv"
    "$CVA6_DIR/core/cvfpu/src/fpnew_opgroup_block.sv"
    "$CVA6_DIR/core/cvfpu/src/fpnew_opgroup_fmt_slice.sv"
    "$CVA6_DIR/core/cvfpu/src/fpnew_opgroup_multifmt_slice.sv"
    "$CVA6_DIR/core/cvfpu/src/fpnew_rounding.sv"
    "$CVA6_DIR/core/cvfpu/src/fpnew_top.sv"
  )
  for f in "$CVA6_DIR"/core/*.sv; do CVA6_SRCS+=("$f"); done
  for f in "$CVA6_DIR"/core/pmp/src/*.sv; do CVA6_SRCS+=("$f"); done
  CVA6_SRCS+=(
    "$CVA6_DIR/core/cache_subsystem/hpdcache/rtl/src/hpdcache_pkg.sv"
    "$CVA6_DIR/core/cache_subsystem/hpdcache/rtl/src/hpdcache.sv"
    "$CVA6_DIR/core/cache_subsystem/hpdcache/rtl/src/hpdcache_amo.sv"
    "$CVA6_DIR/core/cache_subsystem/hpdcache/rtl/src/hpdcache_cmo.sv"
    "$CVA6_DIR/core/cache_subsystem/hpdcache/rtl/src/hpdcache_core_arbiter.sv"
    "$CVA6_DIR/core/cache_subsystem/hpdcache/rtl/src/hpdcache_ctrl.sv"
    "$CVA6_DIR/core/cache_subsystem/hpdcache/rtl/src/hpdcache_ctrl_pe.sv"
    "$CVA6_DIR/core/cache_subsystem/hpdcache/rtl/src/hpdcache_flush.sv"
    "$CVA6_DIR/core/cache_subsystem/hpdcache/rtl/src/hpdcache_memctrl.sv"
    "$CVA6_DIR/core/cache_subsystem/hpdcache/rtl/src/hpdcache_miss_handler.sv"
    "$CVA6_DIR/core/cache_subsystem/hpdcache/rtl/src/hpdcache_mshr.sv"
    "$CVA6_DIR/core/cache_subsystem/hpdcache/rtl/src/hpdcache_rtab.sv"
    "$CVA6_DIR/core/cache_subsystem/hpdcache/rtl/src/hpdcache_uncached.sv"
    "$CVA6_DIR/core/cache_subsystem/hpdcache/rtl/src/hpdcache_victim_plru.sv"
    "$CVA6_DIR/core/cache_subsystem/hpdcache/rtl/src/hpdcache_victim_random.sv"
    "$CVA6_DIR/core/cache_subsystem/hpdcache/rtl/src/hpdcache_victim_sel.sv"
    "$CVA6_DIR/core/cache_subsystem/hpdcache/rtl/src/hpdcache_wbuf.sv"
    "$CVA6_DIR/core/cache_subsystem/hpdcache/rtl/src/hwpf_stride/hwpf_stride_pkg.sv"
    "$CVA6_DIR/core/cache_subsystem/hpdcache/rtl/src/hwpf_stride/hwpf_stride.sv"
    "$CVA6_DIR/core/cache_subsystem/hpdcache/rtl/src/hwpf_stride/hwpf_stride_arb.sv"
    "$CVA6_DIR/core/cache_subsystem/hpdcache/rtl/src/hwpf_stride/hwpf_stride_wrapper.sv"
  )
  for f in "$CVA6_DIR"/core/cache_subsystem/*.sv; do CVA6_SRCS+=("$f"); done
  for f in "$CVA6_DIR"/core/cache_subsystem/hpdcache/rtl/src/common/*.sv; do CVA6_SRCS+=("$f"); done
  for f in "$CVA6_DIR"/core/cache_subsystem/hpdcache/rtl/src/common/macros/behav/*.sv; do
    [ -f "$f" ] && CVA6_SRCS+=("$f")
  done
  for f in "$CVA6_DIR"/core/cache_subsystem/hpdcache/rtl/src/utils/*.sv; do CVA6_SRCS+=("$f"); done
  for f in "$CVA6_DIR"/core/cva6_mmu/*.sv; do CVA6_SRCS+=("$f"); done
  CVA6_SRCS+=(
    "$CVA6_DIR/core/cvfpu/src/fpu_div_sqrt_mvp/hdl/defs_div_sqrt_mvp.sv"
    "$CVA6_DIR/core/cvfpu/src/fpu_div_sqrt_mvp/hdl/control_mvp.sv"
    "$CVA6_DIR/core/cvfpu/src/fpu_div_sqrt_mvp/hdl/div_sqrt_top_mvp.sv"
    "$CVA6_DIR/core/cvfpu/src/fpu_div_sqrt_mvp/hdl/iteration_div_sqrt_mvp.sv"
    "$CVA6_DIR/core/cvfpu/src/fpu_div_sqrt_mvp/hdl/norm_div_sqrt_mvp.sv"
    "$CVA6_DIR/core/cvfpu/src/fpu_div_sqrt_mvp/hdl/nrbd_nrsc_mvp.sv"
    "$CVA6_DIR/core/cvfpu/src/fpu_div_sqrt_mvp/hdl/preprocess_mvp.sv"
    "$CVA6_DIR/core/cvxif_example/include/cvxif_instr_pkg.sv"
  )
  for f in "$CVA6_DIR"/core/frontend/*.sv; do CVA6_SRCS+=("$f"); done
  CVA6_SRCS+=("$CVA6_DIR/vendor/pulp-platform/tech_cells_generic/src/rtl/tc_sram.sv")

  "$VERILATOR" --cc --exe --build -j 4 -O2 -Wno-fatal \
    --Mdir "$OUT_DIR/obj_dir" \
    --top-module gml_cva6_soc \
    "+define+HPDCACHE_ASSERT_OFF" \
    "+incdir+$CVA6_DIR/core/include" \
    "+incdir+$CVA6_DIR/vendor/pulp-platform/common_cells/include" \
    "+incdir+$CVA6_DIR/vendor/pulp-platform/axi/include" \
    "+incdir+$CVA6_DIR/core/cvfpu/src/common_cells/include" \
    "+incdir+$CVA6_DIR/core/cache_subsystem/hpdcache/rtl/include" \
    -CFLAGS "-DTOP_HEADER=\\\"Vgml_cva6_soc.h\\\" -DTOP_CLASS=Vgml_cva6_soc" \
    "${CVA6_SRCS[@]}" \
    -f rtl/files.f \
    bench/xif/gml_cva6_soc.sv \
    bench/xif/sim_main.cpp \
    -o gml_cva6_soc > "$OUT_DIR/verilator.log" 2>&1

  "$OUT_DIR/obj_dir/gml_cva6_soc" "+HEX=$OUT_DIR/xif_test64.hex" | tee "$OUT_DIR/run.log"
  grep -q "^gml-xif: PASS$" "$OUT_DIR/run.log"
}

case "$CORE" in
  cv32e40x) run_cv32e40x ;;
  cva6)     run_cva6 ;;
  all)      run_cv32e40x; run_cva6 ;;
  *)        echo "Usage: $0 [cv32e40x|cva6|all]" >&2; exit 2 ;;
esac
