# SPDX-FileCopyrightText: 2026 Harishankar Narayanan
# SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
#
# Activity-based power of Gemmini's routed engine (bench/chipyard/gemmini/power_gemmini.py, run
# through ORFS `make run`). The same steps as flow/tcl/power.tcl for gml_top: SAIF nets, then every
# register's output pins from the register's cell name. Gemmini has no clock gates.
# Inputs (environment): GM_SAIF (flattened, scaled to the flow clock), GM_REGS (register bit
# activity table), GM_POWER_RPT, GM_POWER_CELLS (per-cell power, JSON).

source $::env(SCRIPTS_DIR)/load.tcl
load_design 6_final.odb 6_final.sdc
read_spef $::env(RESULTS_DIR)/6_final.spef
read_saif -scope Gemmini $::env(GM_SAIF)

source $::env(GM_REGS)
set n_reg 0
set n_pin 0
set missing {}
foreach reg [all_registers -cells] {
  incr n_reg
  set name [get_full_name $reg]
  if { ![dict exists $gm_bits $name] } {
    lappend missing $name
    continue
  }
  lassign [dict get $gm_bits $name] act duty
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
puts "GM: registers $n_reg, output pins annotated $n_pin, registers not in SAIF [llength $missing]"
foreach m [lrange $missing 0 19] {
  puts "GM:   not in SAIF: $m"
}

report_activity_annotation
report_power -digits 6 > $::env(GM_POWER_RPT)
puts "GM: power report $::env(GM_POWER_RPT)"
if { [info exists ::env(GM_POWER_CELLS)] } {
  report_power -instances [get_cells *] -format json -digits 6 > $::env(GM_POWER_CELLS)
  puts "GM: cell power $::env(GM_POWER_CELLS)"
}
