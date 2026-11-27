#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Harishankar Narayanan
# SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
#
# Build and run the CV32E40X + Vicuna RVV 1.0 (`Zve32x`, VLEN=256, VMEM_W=128) Verilator
# co-simulation on the 64x64x64 uniform int8 -> int32 GEMM (`bench/rvv/`).
# Pass `SAIF=1` to dump windowed switching activity to `build/rvv/vicuna_gemm.saif`.

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
OUT="$ROOT/build/rvv"
SAIF="${SAIF:-0}"

python3 "$ROOT/bench/rvv/engine.py"
python3 "$ROOT/bench/rvv/build_fw.py"

CV32="$ROOT/build/cv32e40x"
CV32_RTL="$CV32/rtl"
VIC="$ROOT/build/vicuna"
OBJ="$OUT/obj_saif_${SAIF}"
mkdir -p "$OBJ"

TRACE_FLAGS=()
if [[ "$SAIF" == "1" ]]; then
  TRACE_FLAGS=(--trace-saif --trace-underscore --trace-max-array 128 --trace-max-width 16384 -CFLAGS -DVM_TRACE_SAIF=1)
fi

CV32_FILES=(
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
  "$CV32/bhv/cv32e40x_sim_clock_gate.sv"
)

verilator --cc --exe --build -j 6 -O2 \
  --unroll-count 1024 \
  -Wno-fatal -Wno-lint -Wno-style -Wno-UNOPTFLAT \
  --timescale 1ps/1ps \
  "${TRACE_FLAGS[@]}" \
  -I"$CV32_RTL" -I"$CV32_RTL/include" -I"$CV32/bhv" \
  -I"$VIC/rtl" \
  --top-module vicuna_soc \
  -Mdir "$OBJ" \
  "${CV32_FILES[@]}" \
  "$VIC/rtl/vproc_pkg.sv" \
  "$OUT/vproc_config.sv" \
  "$VIC/rtl/vproc_xif.sv" \
  "$VIC/rtl/vproc_alu.sv" \
  "$VIC/rtl/vproc_decoder.sv" \
  "$VIC/rtl/vproc_dispatcher.sv" \
  "$VIC/rtl/vproc_elem.sv" \
  "$VIC/rtl/vproc_lsu.sv" \
  "$VIC/rtl/vproc_mul_block.sv" \
  "$VIC/rtl/vproc_mul.sv" \
  "$VIC/rtl/vproc_pending_wr.sv" \
  "$OUT/vproc_pipeline.sv" \
  "$OUT/vproc_pipeline_wrapper.sv" \
  "$VIC/rtl/vproc_queue.sv" \
  "$VIC/rtl/vproc_result.sv" \
  "$VIC/rtl/vproc_sld.sv" \
  "$VIC/rtl/vproc_unit_mux.sv" \
  "$VIC/rtl/vproc_unit_wrapper.sv" \
  "$VIC/rtl/vproc_vreg_wr_mux.sv" \
  "$VIC/rtl/vproc_vregfile.sv" \
  "$VIC/rtl/vproc_vregpack.sv" \
  "$VIC/rtl/vproc_vregunpack.sv" \
  "$VIC/rtl/vproc_core.sv" \
  "$ROOT/bench/rvv/vsrc/vicuna_engine.sv" \
  "$ROOT/bench/rvv/vsrc/vicuna_soc.sv" \
  "$ROOT/bench/rvv/sim_main.cpp" \
  -o "$OBJ/Vvicuna_soc"

SAIF_OUT=""
if [[ "$SAIF" == "1" ]]; then
  SAIF_OUT="$OUT/vicuna_gemm.saif"
fi

"$OBJ/Vvicuna_soc" "$OUT/rvv_gemm.bin" "$OUT/vicuna_gemm.meta.json" "$SAIF_OUT"
