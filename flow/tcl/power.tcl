# SPDX-FileCopyrightText: 2026 Harishankar Narayanan
# SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
#
# Activity-based power of the routed design. Run by flow/power.py through ORFS `make run`.
# Inputs (environment): GML_SAIF (flattened, scaled to the flow clock), GML_REGS (register bit
# activity table from power.py), GML_POWER_RPT (report file).

source $::env(SCRIPTS_DIR)/load.tcl
load_design 6_final.odb 6_final.sdc
if { [file exists $::env(RESULTS_DIR)/6_final.spef] } {
  read_spef $::env(RESULTS_DIR)/6_final.spef
} else {
  puts "GML: no 6_final.spef, using placement parasitics estimate"
  estimate_parasitics -placement
}
# the SAIF's top instance: gml_top, or an adapter top (flow/ppa.py TOPS)
read_saif -scope [expr { [info exists ::env(GML_SCOPE)] ? $::env(GML_SCOPE) : "gml_top" }] $::env(GML_SAIF)

# Register outputs from the register's cell name (RTL bit name + Yosys suffix), so that they
# are annotated even where the named net is gone (QN-only flops, renamed nets). Q_N/QN outputs
# get the inverted duty; the toggle rate is the same.
source $::env(GML_REGS)
# Hard macros (SRAM) have no RTL register bits. ODB escapes brackets in instance names
# (`g_sky_bank\[0\]`) where STA does not, so compare without the backslashes.
set macro_insts [dict create]
foreach inst [[ord::get_db_block] getInsts] {
  if { [[$inst getMaster] isBlock] } {
    dict set macro_insts [string map {\\ ""} [$inst getName]] 1
  }
}
set n_reg 0
set n_pin 0
set missing {}
foreach reg [all_registers -cells] {
  if { [dict exists $macro_insts [string map {\\ ""} [get_full_name $reg]]] } {
    continue
  }
  incr n_reg
  set bit [regsub {\$_[A-Za-z0-9_]+$} [get_full_name $reg] ""]
  if { ![dict exists $gml_bits $bit] } {
    lappend missing [get_full_name $reg]
    continue
  }
  lassign [dict get $gml_bits $bit] act duty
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
puts "GML: registers $n_reg, output pins annotated $n_pin, registers not in SAIF [llength $missing]"
foreach m [lrange $missing 0 9] {
  puts "GML:   not in SAIF: $m"
}

# Clock-gate enables, from the gml_cg instance's en_i bit: OpenSTA scales the gated clock's
# activity by the enable's duty, so the enable pin must carry the simulated duty.
set n_cg 0
set cg_missing {}
foreach cell [get_cells -hierarchical *.u_icg.u_cell.*] {
  # the resizer may clone a gate for fanout (clone_<n>_<name>): the copy has the same enable
  set name [regsub {^clone_[0-9]+_} [get_full_name $cell] {}]
  set bit "[regsub {\.g_gate\.u_icg\.u_cell\..*$} $name {}].en_i"
  if { ![dict exists $gml_bits $bit] } {
    lappend cg_missing $bit
    continue
  }
  lassign [dict get $gml_bits $bit] act duty
  foreach pin [get_pins -of_objects $cell -filter "direction==input"] {
    set port [lindex [split [get_full_name $pin] /] end]
    if { $port in {GATE ENA E} } {
      set_power_activity -pins $pin -activity $act -duty $duty
      incr n_cg
    }
  }
}
puts "GML: clock-gate enables annotated $n_cg, not in SAIF [llength $cg_missing]"
foreach m [lrange $cg_missing 0 9] {
  puts "GML:   not in SAIF: $m"
}

report_activity_annotation
set rpt $::env(GML_POWER_RPT)
report_power -digits 6 > $rpt
puts "GML: power report $rpt"

# Per-block split (flow/blocks.py): the power of every cell, and once per routed design the
# netlist's connectivity (cell, kind, cells driven by its outputs), from which power.py assigns
# each unnamed combinational cell to the block of the register or clock gate it drives.
if { [info exists ::env(GML_POWER_CELLS)] } {
  report_power -instances [get_cells *] -format json -digits 6 > $::env(GML_POWER_CELLS)
  puts "GML: cell power $::env(GML_POWER_CELLS)"
}
if { [info exists ::env(GML_CELL_CONN)] && ![file exists $::env(GML_CELL_CONN)] } {
  set tmp "$::env(GML_CELL_CONN).tmp"
  set fh [open $tmp w]
  foreach inst [[ord::get_db_block] getInsts] {
    set name [$inst getName]
    if { [string match {*.u_icg.u_cell*} $name] } {
      set kind icg
    } elseif { [[$inst getMaster] isSequential] || [[$inst getMaster] isBlock] } {
      set kind reg
    } else {
      set kind comb
    }
    set loads {}
    foreach it [$inst getITerms] {
      if { ![$it isOutputSignal] } { continue }
      set net [$it getNet]
      if { $net eq "NULL" } { continue }
      foreach lt [$net getITerms] {
        if { [$lt isInputSignal] } { lappend loads [[$lt getInst] getName] }
      }
    }
    puts $fh "$name\t$kind\t[join $loads { }]"
  }
  close $fh
  file rename -force $tmp $::env(GML_CELL_CONN)
  puts "GML: cell connectivity $::env(GML_CELL_CONN)"
}
