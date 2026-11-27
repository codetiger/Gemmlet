// SPDX-FileCopyrightText: 2026 Harishankar Narayanan
// SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
//
// TFLite epilogue lane, the last stage of gml_drain (spec 10.1): + the round-up bit of
// gml_requant_post and the output zero point, clamp to [act_lo, act_hi], as int8. The clamp compares
// the shifted value itself against act_lo - zp - up and act_hi - zp - up (small values from the
// latched per-tensor registers and the registered round bit), so only an 8-bit add of the result
// runs beside the compares instead of a 33-bit add in front of them.
// verif/formal/gml_requant.sby (task post) proves it with gml_requant_sum and gml_requant_post.

module gml_requant_out (
    input  logic [10:0] sh_i,        // the shifted value, saturated to 11 bits (gml_requant_post)
    input  logic        up_i,
    input  logic [7:0]  zp_i,
    input  logic [7:0]  act_lo_i,
    input  logic [7:0]  act_hi_i,
    output logic [7:0]  q_o
);
  logic signed [10:0] lo_t, hi_t;
  logic signed [10:0] sh;
  logic signed [7:0]  lo, hi, lo_eff;
  logic               below, above;
  assign sh     = sh_i;
  assign lo     = act_lo_i;
  assign hi     = act_hi_i;
  // sh + up + zp < lo  <=>  sh < lo - zp - up  (exact: all values fit 11 bits signed)
  assign lo_t   = 11'(lo) - 11'($signed(zp_i)) - 11'({1'b0, up_i});
  assign hi_t   = 11'(hi) - 11'($signed(zp_i)) - 11'({1'b0, up_i});
  assign below  = sh < lo_t;
  assign above  = sh > hi_t;
  assign lo_eff = (lo > hi) ? hi : lo;                     // max(act_lo) then min(act_hi)
  assign q_o    = below ? lo_eff : above ? hi : sh_i[7:0] + zp_i + 8'(up_i);
endmodule
