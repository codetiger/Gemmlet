# SPDX-FileCopyrightText: 2026 Harishankar Narayanan
# SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
#
# Vicuna RVV 1.0 coprocessor (`vicuna_engine`) timing constraints for ORFS, matching
# `flow/tcl/constraint.sdc` (`gml_top`) and `bench/chipyard/gemmini/orfs/constraint.sdc`:
# clock period from GML_CLK_PERIOD, 20% I/O delay on all non-clock inputs and outputs.

current_design vicuna_engine

set clk_period $::env(GML_CLK_PERIOD)
set clk_io_pct 0.2

create_clock -name core_clock -period $clk_period [get_ports clk_i]
create_clock -name vclk -period $clk_period

set non_clock_inputs [all_inputs -no_clocks]
set_input_delay  [expr {$clk_period * $clk_io_pct}] -clock vclk $non_clock_inputs
set_output_delay [expr {$clk_period * $clk_io_pct}] -clock vclk [all_outputs]
