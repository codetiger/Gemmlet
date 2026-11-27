// SPDX-FileCopyrightText: 2026 Harishankar Narayanan
// SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
//
// TFLite epilogue lane, stage 2 of gml_drain (spec 10.1): the four 16 x 17 partial products of
// xs * M0, with xs and M0 split into a signed high half and an unsigned low half; gml_requant_sum
// adds them. verif/unit/tb_requant_mul.sv checks their sum against the 32 x 32 product (a SAT proof
// of the multiplier identity does not finish).

module gml_requant_mul (
    input  logic [31:0]        xs_i,
    input  logic [31:0]        m0_i,
    output logic signed [31:0] hh_o,       // xs[31:16] * m0[31:16], both signed
    output logic signed [32:0] hl_o,       // xs[31:16] (signed) * m0[15:0] (unsigned)
    output logic signed [32:0] lh_o,       // xs[15:0] (unsigned) * m0[31:16] (signed)
    output logic [31:0]        ll_o        // xs[15:0] * m0[15:0], both unsigned
);
  logic signed [15:0] xh, mh;
  logic signed [16:0] xl, ml;              // zero-extended low halves
  assign xh   = xs_i[31:16];
  assign mh   = m0_i[31:16];
  assign xl   = {1'b0, xs_i[15:0]};
  assign ml   = {1'b0, m0_i[15:0]};
  assign hh_o = 32'(xh * mh);
  assign hl_o = 33'(xh * ml);
  assign lh_o = 33'(xl * mh);
  assign ll_o = xs_i[15:0] * m0_i[15:0];
endmodule
