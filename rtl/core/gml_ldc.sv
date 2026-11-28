// SPDX-FileCopyrightText: 2026 Harishankar Narayanan
// SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
//
// OP_LOAD_C fetch and row writer (spec 6.1, LOAD_C = 1): reads a tile's int32 C rows from
// (C_BASE, C_LD) through the read port and writes them into the active accumulator bank, one row
// (or, at K_DEPTH = 1 with more than T/2 columns, one half row) per returned word; columns past the
// tile are written as 0. At most FIFO_DEPTH reads are in flight. Built by gml_core only when
// LOAD_C = 1. Model: GemmletCore.start_load_c, _ldc_arrive (model/gemmlet/core.py).
module gml_ldc #(
    parameter int T          = 8,
    parameter int K_DEPTH    = 1,
    parameter int FIFO_DEPTH = 8,
    localparam int H   = T / 2,
    localparam int L2T = $clog2(T),
    localparam int RCW = L2T + 1,
    localparam int W   = 2 * T * K_DEPTH,
    localparam int VB  = W * 8,
    localparam int L2W = $clog2(W),
    localparam int L32 = (W / 4 < T) ? (W / 4) : T,
    localparam int QCW = $clog2(FIFO_DEPTH + 1)
) (
    input  logic               clk_i,
    input  logic               rst_ni,
    input  logic               clear_i,
    // a LOAD_C starts (the MAC queue head, popped this cycle)
    input  logic               start_i,
    input  logic               bank_i,       // the active bank
    input  logic [31:0]        c_addr_i,
    input  logic [7:0]         rows_i,
    input  logic [7:0]         cols_i,
    input  logic [L2W-1:0]     c_base_lo_i,  // C_BASE[L2W-1:0]
    input  logic [31:0]        c_ld_i,
    output logic               act_o,        // a load is in progress (blocks the MAC unit)
    output logic               busy_next_o,  // act_o next cycle
    output logic               align_err_o,  // ERR_ALIGN: C_BASE or C_LD not word-aligned
    // read port (gml_stream ldc_*)
    output logic               req_o,
    output logic [31:0]        addr_o,
    input  logic               fire_i,
    input  logic               rvalid_i,
    input  logic [VB-1:0]      rdata_i,
    // bank row write (gml_mac_array ldc_*)
    output logic               we_o,
    output logic               bank_o,
    output logic [L2T-1:0]     row_o,
    output logic               half_o,
    output logic [L32*32-1:0]  data_o
);
  logic               ldc_act_q, ldc_bank_q, iss_half_q, iss_done_q, got_half_q, ldc_split, ldc_last_got;
  logic [RCW-1:0]     ldc_rows_q, ldc_cols_q;
  logic [L2T-1:0]     iss_row_q, got_row_q;
  logic [31:0]        iss_addr_q, ldc_cld_q;
  logic [QCW-1:0]     ldc_infl_q;
  assign ldc_split    = (K_DEPTH == 1) && (ldc_cols_q > RCW'(H));
  assign req_o        = ldc_act_q && !iss_done_q && (32'(ldc_infl_q) < FIFO_DEPTH);
  assign addr_o       = iss_addr_q + (iss_half_q ? 32'(W) : 32'd0);
  assign ldc_last_got = rvalid_i && (got_half_q || !ldc_split) && (RCW'(got_row_q) + RCW'(1) == ldc_rows_q);
  assign busy_next_o  = start_i || (ldc_act_q && !ldc_last_got);
  assign align_err_o  = start_i && ((c_base_lo_i != '0) || (c_ld_i[L2W-1:0] != '0));
  assign act_o        = ldc_act_q;
  assign we_o         = rvalid_i;
  assign bank_o       = ldc_bank_q;
  assign row_o        = got_row_q;
  assign half_o       = got_half_q;
  for (genvar j = 0; j < L32; j++) begin : g_ldc_mask
    logic [RCW-1:0] col_j;
    assign col_j = (K_DEPTH == 1) ? (got_half_q ? RCW'(H + j) : RCW'(j)) : RCW'(j);
    assign data_o[j*32 +: 32] = (col_j < ldc_cols_q) ? rdata_i[j*32 +: 32] : 32'd0;
  end
  /* verilator lint_off UNUSEDSIGNAL */
  logic unused_ldc_hi;
  assign unused_ldc_hi = ^{rows_i[7:RCW], cols_i[7:RCW]};
  /* verilator lint_on UNUSEDSIGNAL */
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      ldc_act_q <= 1'b0; ldc_bank_q <= 1'b0; ldc_rows_q <= '0; ldc_cols_q <= '0; ldc_cld_q <= '0;
      iss_row_q <= '0; iss_half_q <= 1'b0; iss_addr_q <= '0; iss_done_q <= 1'b0;
      got_row_q <= '0; got_half_q <= 1'b0; ldc_infl_q <= '0;
    end else if (clear_i) begin
      ldc_act_q <= 1'b0; iss_done_q <= 1'b0; ldc_infl_q <= '0;
    end else begin
      if (start_i) begin
        ldc_act_q  <= 1'b1;
        ldc_bank_q <= bank_i;
        ldc_rows_q <= rows_i[RCW-1:0];
        ldc_cols_q <= cols_i[RCW-1:0];
        ldc_cld_q  <= c_ld_i;
        iss_row_q  <= '0;
        iss_half_q <= 1'b0;
        iss_addr_q <= c_addr_i;
        iss_done_q <= 1'b0;
        got_row_q  <= '0;
        got_half_q <= 1'b0;
        ldc_infl_q <= '0;
      end else begin
        ldc_infl_q <= ldc_infl_q + QCW'(fire_i) - QCW'(rvalid_i);
        if (fire_i) begin
          if (!iss_half_q && ldc_split) iss_half_q <= 1'b1;
          else if (RCW'(iss_row_q) + RCW'(1) == ldc_rows_q) iss_done_q <= 1'b1;
          else begin
            iss_half_q <= 1'b0;
            iss_row_q  <= iss_row_q + L2T'(1);
            iss_addr_q <= iss_addr_q + ldc_cld_q;
          end
        end
        if (rvalid_i) begin
          if (!got_half_q && ldc_split) got_half_q <= 1'b1;
          else if (RCW'(got_row_q) + RCW'(1) == ldc_rows_q) ldc_act_q <= 1'b0;
          else begin
            got_half_q <= 1'b0;
            got_row_q  <= got_row_q + L2T'(1);
          end
        end
      end
    end
  end
endmodule
