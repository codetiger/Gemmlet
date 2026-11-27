// SPDX-FileCopyrightText: 2026 Harishankar Narayanan
// SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
//
// TFLite epilogue lane, stage 4 of gml_drain (spec 10.1; model: requant.mbqm / requantize), from
// x = xs * M0 + nudge (gml_requant_sum). Double rounding (single_i = 0, TFLite's default):
// SaturatingRoundingDoublingHighMul is (xs * M0 + 2^30) >> 31 (floor; equal to TFLite's
// (ab + nudge) / 2^31 with its sign-dependent nudge and C++ division, for every product; sat_i:
// both operands INT32_MIN), then RoundingDivideByPOT by right_i, as the shifted value and the
// round-up bit. Single rounding (single_i = 1, TFLITE_SINGLE_ROUNDING): (xs * M0 + 2^(t-1)) >> t
// with t = 31 + right - left, as int32, no round-up bit. Both use one arithmetic right shifter
// (the double path shifts the high half placed at bit 31 by 31 + right).
// gml_requant_out adds the round-up bit and the zero point and clamps. verif/formal/gml_requant.sby
// proves gml_requant_sum + gml_requant_post + gml_requant_out against TFLite's reference code for
// every product of two int32 values. sh_o is the int32 result saturated to 11 bits: the clamp in
// gml_requant_out compares it with thresholds in [-256, 255], so values outside [-1024, 1023]
// clamp the same way, and gml_drain's stage register is 11 bits wide instead of 32.

module gml_requant_post (
    input  logic [63:0] x_i,
    input  logic        sat_i,
    input  logic        single_i,
    input  logic [4:0]  left_i,
    input  logic [4:0]  right_i,
    output logic [10:0] sh_o,
    output logic        up_o
);
  logic signed [63:0] sh_in;
  logic signed [31:0] hi;
  logic [31:0]        mask, rem, thr;
  logic [5:0]         amt;
  logic signed [31:0] sh32;
  assign hi    = sat_i ? 32'sh7fff_ffff : x_i[62:31];
  assign sh_in = single_i ? x_i : {{1{hi[31]}}, hi, 31'd0};
  assign amt   = single_i ? 6'd31 + 6'(right_i) - 6'(left_i) : 6'd31 + 6'(right_i);
  assign sh32  = 32'(sh_in >>> amt);                                 // arithmetic, as int32
  assign sh_o  = (sh32 > 32'sd1023) ? 11'h3FF : (sh32 < -32'sd1024) ? 11'h400 : sh32[10:0];
  assign mask  = (32'd1 << right_i) - 32'd1;
  assign rem   = hi & mask;
  assign thr   = (mask >> 1) + 32'(hi[31]);
  assign up_o  = !single_i && rem > thr;
endmodule
