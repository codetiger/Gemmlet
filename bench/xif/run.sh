#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Harishankar Narayanan
# SPDX-License-Identifier: Apache-2.0
#
# Build and run the OpenHW CV32E40X + Gemmlet CV-X-IF + OBI Verilator co-simulation.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
cd "$ROOT"

CV32_DIR=${CV32_DIR:-build/cv32e40x}
CV32_COMMIT=d952cd63bc1b4eb58cd893c28ef8283c781e345e
OUT_DIR=${OUT_DIR:-build/xif}
PYTHON=${PYTHON:-python3}
VERILATOR=${VERILATOR:-verilator}

if [ ! -f "$CV32_DIR/rtl/cv32e40x_core.sv" ]; then
  echo "[xif] cloning OpenHW cv32e40x ($CV32_COMMIT) into $CV32_DIR..."
  git clone --quiet https://github.com/openhwgroup/cv32e40x.git "$CV32_DIR"
  git -C "$CV32_DIR" checkout --quiet "$CV32_COMMIT"
fi

mkdir -p "$OUT_DIR"
"$PYTHON" bench/xif/build_fw.py "$OUT_DIR"

CV32_RTL="$CV32_DIR/rtl"
CV32_BHV="$CV32_DIR/bhv"
CV32_SRCS=(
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
