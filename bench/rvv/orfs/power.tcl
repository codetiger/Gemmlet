# SPDX-FileCopyrightText: 2026 Harishankar Narayanan
# SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
#
# Activity-based power of the routed Vicuna RVV 1.0 coprocessor (`bench/rvv/power_rvv.py`),
# identical to `flow/tcl/power.tcl` (`gml_top`) and `bench/chipyard/gemmini/orfs/power.tcl`.

source $::env(SCRIPTS_DIR)/load.tcl
load_design 6_final.odb 6_final.sdc
read_spef $::env(RESULTS_DIR)/6_final.spef
read_saif -scope vicuna_engine $::env(RVV_SAIF)

source $::env(RVV_REGS)
set n_reg 0
set n_pin 0
set missing {}
foreach reg [all_registers -cells] {
  incr n_reg
  set name [get_full_name $reg]
  if { ![dict exists $rvv_bits $name] } {
    lappend missing $name
    continue
  }
  lassign [dict get $rvv_bits $name] act duty
  foreach pin [get_pins -of_objects $reg -filter "direction==output"] {
    set port [lindex [split [get_full_name $pin] /] end]
    if { $port eq "QN" || $port eq "Q_N" } {
      set_power_activity -pins $pin -activity $act -duty [expr { 1.0 - $duty }]
    } else {
      set_power_activity -pins $pin -activity $act -duty $duty
    }
    incr n_pin
  }
}
puts "RVV: registers $n_reg, output pins annotated $n_pin, registers not in SAIF [llength $missing]"
foreach m [lrange $missing 0 19] {
  puts "RVV:   not in SAIF: $m"
}

report_activity_annotation
report_power -digits 6 > $::env(RVV_POWER_RPT)
puts "RVV: power report $::env(RVV_POWER_RPT)"
if { [info exists ::env(RVV_POWER_CELLS)] } {
  report_power -instances [get_cells *] -format json -digits 6 > $::env(RVV_POWER_CELLS)
  puts "RVV: cell power $::env(RVV_POWER_CELLS)"
}
