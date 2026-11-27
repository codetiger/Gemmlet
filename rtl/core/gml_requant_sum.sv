// SPDX-FileCopyrightText: 2026 Harishankar Narayanan
// SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
//
// TFLite epilogue lane, stage 3 of gml_drain (spec 10.1): the sum of gml_requant_mul's partial products
// with the rounding term, x = xs * M0 + nudge (64 bits; one carry-save tree and one adder): 2^30 for
// double rounding, 2^(t-1) with t = 31 + right - left for single rounding. gml_requant_post takes x.
// verif/formal/gml_requant.sby (task post) proves this with gml_requant_post and gml_requant_out
// against TFLite for every product.

module gml_requant_sum (
    input  logic signed [31:0] hh_i,
    input  logic signed [32:0] hl_i,
    input  logic signed [32:0] lh_i,
    input  logic [31:0]        ll_i,
    input  logic               single_i,   // MODE[10]
    input  logic [4:0]         left_i,
    input  logic [4:0]         right_i,
    output logic [63:0]        x_o         // xs * M0 + nudge
);
  logic [5:0]  t;
  logic [63:0] nudge, hh, hl, lh;
  assign t     = 6'd31 + 6'(right_i) - 6'(left_i);               // 1..62 (left or right is 0)
  assign nudge = single_i ? (64'd1 << (t - 6'd1)) : 64'd1073741824;
  assign hh    = {hh_i, 32'd0};
  assign hl    = {{15{hl_i[32]}}, hl_i, 16'd0};
  assign lh    = {{15{lh_i[32]}}, lh_i, 16'd0};
  assign x_o   = hh + hl + lh + {32'd0, ll_i} + nudge;           // one carry-save tree, one adder
endmodule
