// SPDX-FileCopyrightText: 2026 Harishankar Narayanan
// SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
//
// Integrated clock-gating cell, used by gml_cg. The model (a latch transparent while the clock
// is low, then an AND) is for simulation and generic synthesis. Physical design maps it to the
// PDK's cell: the ORFS flow (flow/ppa.py) defines OPENROAD_CLKGATE, and ORFS provides an
// OPENROAD_CLKGATE module for each platform. `test_en_i` forces every gated clock on during DFT
// scan shift; an SoC flow with a dedicated scan-ICG pin (`TE` / `SE`) wires `test_en_i` directly
// to that cell pin here without touching any core file.

module gml_icg (
    input  logic clk_i,
    input  logic en_i,
`ifndef GML_NO_PORT_DEFAULTS
    input  logic test_en_i = 1'b0,
`else
    input  logic test_en_i,
`endif
    output logic gclk_o
);
`ifdef OPENROAD_CLKGATE
  OPENROAD_CLKGATE u_cell (.CK(clk_i), .E(en_i | test_en_i), .GCK(gclk_o));
`else
  logic en_l;
  always_latch begin
    if (!clk_i) en_l = en_i | test_en_i;
  end
  assign gclk_o = clk_i & en_l;
`endif
endmodule
