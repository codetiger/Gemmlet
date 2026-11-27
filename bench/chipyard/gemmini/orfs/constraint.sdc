# SPDX-FileCopyrightText: 2026 Harishankar Narayanan
# SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
#
# Gemmini engine (bench/chipyard/gemmini/engine.py) timing constraints for ORFS, the same as
# flow/tcl/constraint.sdc for gml_top: clock period from GML_CLK_PERIOD (platform time unit), 20% of
# the period as I/O delay on each side. Gemmini's reset is synchronous (Chisel), so it is timed
# like any input. The SRAM clock outputs (*_clk, the clock routed to the removed memories) are
# clock, not data, and get no output delay.

current_design Gemmini

set clk_period $::env(GML_CLK_PERIOD)
set clk_io_pct 0.2

create_clock -name core_clock -period $clk_period [get_ports clock]
create_clock -name vclk -period $clk_period

set non_clock_inputs [all_inputs -no_clocks]
set data_outputs [list]
foreach p [get_ports -quiet *] {
  if {[get_property $p direction] == "output" && ![string match *_clk [get_name $p]]} {
    lappend data_outputs $p
  }
}
set_input_delay  [expr {$clk_period * $clk_io_pct}] -clock vclk $non_clock_inputs
set_output_delay [expr {$clk_period * $clk_io_pct}] -clock vclk $data_outputs
