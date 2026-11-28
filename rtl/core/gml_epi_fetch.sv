// SPDX-FileCopyrightText: 2026 Harishankar Narayanan
// SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
//
// Epilogue parameter fetch (spec 10.1, MODE[9]): when a drain starts on a tile column whose
// parameters are not loaded, reads that column's EPI_WORDS port words from the parameter table
// through the read port (gml_stream epi_*, ahead of A/B reads) into a T x 9-byte register:
// bias (T x int32), M0 (T x int32), shift (T x int8). Built by gml_core only when EPI_LANES > 0.
// Model: GemmletCore._epi_arrive, _epi_plan (model/gemmlet/core.py).
module gml_epi_fetch #(
    parameter int T        = 8,
    parameter int K_DEPTH  = 1,
    parameter bit CLK_GATE = 1'b1,     // one clock gate per parameter word (gml_cg)
    localparam int W  = 2 * T * K_DEPTH,
    localparam int VB = W * 8,
    localparam int EW = $clog2(gml_pkg::EPI_WORDS + 1)
) (
    input  logic                           clk_i,
    input  logic                           rst_ni,
    input  logic                           clear_i,
    input  logic                           test_en_i,
    // a drain starts on tile column col_i, whose parameters are not loaded
    input  logic                           start_i,
    input  logic [15:0]                    col_i,
    input  logic [31:0]                    addr_i,      // the column's first parameter word
    output logic                           valid_o,     // par_o holds the parameters of col_o
    output logic [15:0]                    col_o,
    // read port (gml_stream epi_*)
    output logic [EW-1:0]                  left_o,      // words still to request (non-zero: a request)
    output logic [31:0]                    req_addr_o,
    input  logic                           fire_i,
    input  logic                           rvalid_i,
    input  logic [VB-1:0]                  rdata_i,
`ifdef GML_FORMAL_EPI_LEMMA
    output logic [EW-1:0]                  f_got_o,     // words returned so far (gml_core's lemma)
`endif
    output logic [gml_pkg::EPI_WORDS*VB-1:0] par_o
);
  logic          par_v_q;
  logic [15:0]   par_col_q, fetch_col_q;
  logic [EW-1:0] fetch_left_q, fetch_got_q;
  logic [31:0]   fetch_addr_q;
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      par_v_q <= 1'b0; par_col_q <= '0; fetch_col_q <= '0; fetch_left_q <= '0; fetch_got_q <= '0;
      fetch_addr_q <= '0;
    end else if (clear_i) begin
      par_v_q <= 1'b0; fetch_left_q <= '0; fetch_got_q <= '0;
    end else begin
      if (start_i) begin
        par_v_q      <= 1'b0;
        fetch_col_q  <= col_i;
        fetch_addr_q <= addr_i;
        fetch_left_q <= EW'(gml_pkg::EPI_WORDS);
        fetch_got_q  <= '0;
      end else if (fire_i) begin
        fetch_addr_q <= fetch_addr_q + 32'(W);
        fetch_left_q <= fetch_left_q - EW'(1);
      end
      if (rvalid_i) begin
        fetch_got_q <= fetch_got_q + EW'(1);
        if (32'(fetch_got_q) == gml_pkg::EPI_WORDS - 1) begin
          par_v_q   <= 1'b1;
          par_col_q <= fetch_col_q;
        end
      end
    end
  end
  assign valid_o    = par_v_q;
  assign col_o      = par_col_q;
  assign left_o     = fetch_left_q;
  assign req_addr_o = fetch_addr_q;
`ifdef GML_FORMAL_EPI_LEMMA
  assign f_got_o    = fetch_got_q;
`endif

  for (genvar i = 0; i < gml_pkg::EPI_WORDS; i++) begin : g_par
    logic          we, gclk;
    logic [VB-1:0] q;
    assign we = rvalid_i && 32'(fetch_got_q) == i;
    gml_cg #(.EN(CLK_GATE)) u_cg (.clk_i, .en_i(we), .test_en_i, .gclk_o(gclk));
    always_ff @(posedge gclk) begin
      if (we || CLK_GATE) q <= rdata_i;
    end
    assign par_o[i*VB +: VB] = q;
  end
endmodule
