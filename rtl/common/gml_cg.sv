// SPDX-FileCopyrightText: 2026 Harishankar Narayanan
// SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
//
// Clock gate for one register group. Every gated register keeps its own write condition, and
// the gate removes only the clock edges where that condition is false:
//
//   gml_cg #(.EN(GATE)) u_cg (.clk_i, .en_i(we), .test_en_i, .gclk_o(gclk));
//   always_ff @(posedge gclk) if (we || GATE) q <= d;
//
// With EN = 0 the clock passes through and the register is a plain enable flop, which is how
// the formal proofs see the design (they run with CLK_GATE = 0). With EN = 1 the enable mux is
// gone, so the result depends on the gate: it must be glitch-free and latch the enable while
// the clock is low (`test_en_i = 1` overrides the gate during DFT scan shift).
//
// gml_icg (gml_icg.sv) is the clock-gating cell itself.

module gml_cg #(
    parameter bit EN = 1'b1
) (
    input  logic clk_i,
    input  logic en_i,
`ifndef GML_NO_PORT_DEFAULTS
    input  logic test_en_i = 1'b0,
`else
    input  logic test_en_i,
`endif
    output logic gclk_o
);
  if (EN) begin : g_gate
    gml_icg u_icg (.clk_i, .en_i, .test_en_i, .gclk_o);
  end else begin : g_pass
    assign gclk_o = clk_i;
    /* verilator lint_off UNUSEDSIGNAL */
    logic unused_en;
    assign unused_en = en_i ^ test_en_i;
    /* verilator lint_on UNUSEDSIGNAL */
  end
endmodule
