// SPDX-FileCopyrightText: 2026 Harishankar Narayanan
// SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
//
// Formal environment for the clock-gating template (verif/formal/gml_cg.sby, multiclock).
// Every gated register in the RTL follows one pattern (rtl/README.md):
//
//   gml_cg #(.EN(GATE)) u_cg (.clk_i, .en_i(we), .test_en_i, .gclk_o(gclk));
//   always_ff @(posedge gclk) if (we || GATE) q <= d;
//
// The core proofs run with CLK_GATE = 0, where this is an enable flop. This proves that:
//   1. With GATE = 1, test_en_i = 0 and the real gml_icg model (latch + AND), the pattern is the
//      same register: for any write enable and data from flops on the clock, a gated register
//      always equals the enable flop, with and without async reset, through 1, 2 (program buffer,
//      CFG) and 3 (ROOT_CG -> u_cg_cfg -> g_cfg) levels whose child enables imply their parents',
//      and no gated clock ever rises without a rising edge of the clock.
//   2. With test_en_i = 1 (DFT scan mode, held stable across the clock cycle), every gated clock
//      (1-, 2- and 3-level) equals the free-running clock regardless of functional enables.

module gml_cg_env (
    input logic we_i,
    input logic d_i,
    input logic rst_ni,
    input logic re_i,              // root enable (ROOT_CG)
    input logic pe_i,              // parent enable, used as re && pe
    input logic ce_i               // child enable, used as re && pe && ce
);
  (* gclk *) logic step;                 // the solver's time step
  logic clk = 1'b0;
  always @(posedge step) clk <= !clk;    // a free-running clock, two steps per period

  // write enable and data from flops on clk (they change just after a rising edge)
  logic we_q = 1'b0, d_q = 1'b0;
  always @(posedge clk) begin
    we_q <= we_i;
    d_q  <= d_i;
  end

  logic gclk;
  gml_cg #(.EN(1'b1)) u_cg (.clk_i(clk), .en_i(we_q), .test_en_i(1'b0), .gclk_o(gclk));

  // without reset
  logic q_gated = 1'b0, q_ref = 1'b0;
  always @(posedge gclk) q_gated <= d_q;            // GATE = 1: no enable term
  always @(posedge clk) if (we_q) q_ref <= d_q;     // the enable flop it replaces

  // with an asynchronous reset (the accumulator banks, program buffer)
  logic r_gated = 1'b0, r_ref = 1'b0;
  always @(posedge gclk or negedge rst_ni) begin
    if (!rst_ni) r_gated <= 1'b0;
    else         r_gated <= d_q;
  end
  always @(posedge clk or negedge rst_ni) begin
    if (!rst_ni)   r_ref <= 1'b0;
    else if (we_q) r_ref <= d_q;
  end

  // two and three levels: root (re) -> parent (re && pe) -> child (re && pe && ce)
  logic re_q = 1'b0, pe_q = 1'b0, ce_q = 1'b0, we2, we3;
  always @(posedge clk) begin
    re_q <= re_i;
    pe_q <= pe_i;
    ce_q <= ce_i;
  end
  assign we2 = re_q && pe_q;
  assign we3 = we2 && ce_q;
  logic gclk_root, gclk2, gclk3;
  gml_cg #(.EN(1'b1)) u_cg_root (.clk_i(clk),       .en_i(re_q), .test_en_i(1'b0), .gclk_o(gclk_root));
  gml_cg #(.EN(1'b1)) u_cg_par  (.clk_i(gclk_root), .en_i(we2),  .test_en_i(1'b0), .gclk_o(gclk2));
  gml_cg #(.EN(1'b1)) u_cg_chd  (.clk_i(gclk2),     .en_i(we3),  .test_en_i(1'b0), .gclk_o(gclk3));
  logic n_gated = 1'b0, n_ref = 1'b0, m_gated = 1'b0, m_ref = 1'b0;
  always @(posedge gclk2 or negedge rst_ni) begin
    if (!rst_ni) n_gated <= 1'b0;
    else         n_gated <= d_q;
  end
  always @(posedge clk or negedge rst_ni) begin
    if (!rst_ni)  n_ref <= 1'b0;
    else if (we2) n_ref <= d_q;
  end
  always @(posedge gclk3 or negedge rst_ni) begin
    if (!rst_ni) m_gated <= 1'b0;
    else         m_gated <= d_q;
  end
  always @(posedge clk or negedge rst_ni) begin
    if (!rst_ni)  m_ref <= 1'b0;
    else if (we3) m_ref <= d_q;
  end

  // DFT scan mode (test_en_i = 1): all gated clocks pass clk through unconditionally
  logic sclk1, sclk2, sclk3;
  gml_cg #(.EN(1'b1)) u_scan1 (.clk_i(clk),   .en_i(re_q), .test_en_i(1'b1), .gclk_o(sclk1));
  gml_cg #(.EN(1'b1)) u_scan2 (.clk_i(sclk1), .en_i(we2),  .test_en_i(1'b1), .gclk_o(sclk2));
  gml_cg #(.EN(1'b1)) u_scan3 (.clk_i(sclk2), .en_i(we3),  .test_en_i(1'b1), .gclk_o(sclk3));

  logic clk_p = 1'b0, gclk_p = 1'b0, gclk2_p = 1'b0, gclk3_p = 1'b0;
  always @(posedge step) begin
    clk_p   <= clk;
    gclk_p  <= gclk;
    gclk2_p <= gclk2;
    gclk3_p <= gclk3;
  end

  always @(*) begin
    assert (q_gated == q_ref);
    assert (r_gated == r_ref);
    assert (n_gated == n_ref);
    assert (m_gated == m_ref);
    if (gclk  && !gclk_p)  assert (clk && !clk_p);  // no gated edge without a clock edge
    if (gclk2 && !gclk2_p) assert (clk && !clk_p);
    if (gclk3 && !gclk3_p) assert (clk && !clk_p);
    assert (sclk1 == clk && sclk2 == clk && sclk3 == clk);
    cover (gclk && !gclk_p);                        // a gated edge happens
    cover (q_gated && r_gated);                     // data is written through the gate
    cover (gclk2 && !gclk2_p);                      // through two levels
    cover (gclk3 && !gclk3_p);                      // and through three levels (ROOT_CG)
    cover (n_gated && m_gated);
  end
endmodule
