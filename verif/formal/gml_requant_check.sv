// SPDX-FileCopyrightText: 2026 Harishankar Narayanan
// SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
//
// Equivalence of the epilogue lane (gml_requant_pre, gml_requant_sum, gml_requant_post,
// gml_requant_out: four of the five stages of gml_drain, spec 10.1) with TFLite's int8 output stage,
// for every input (gml_requant.sby; the inputs of this module are free). The multiply's partial
// products (gml_requant_mul, stage 2) are tested by verif/unit/tb_requant_mul.sv:
//   pre:  with double rounding (single = 0) (acc + bias) << left, against
//         MultiplyByQuantizedMultiplier's x * (1 << left_shift) (int32 wrap); with single rounding
//         acc + bias; and the left and right shifts, with shift clamped to [-31, 30];
//   post: gml_requant_sum, gml_requant_post and gml_requant_out, for every 64-bit product of two
//         int32 values (any partial products whose sum is in the product range) and every
//         (left, right) the pre stage gives; double rounding: SaturatingRoundingDoublingHighMul as
//         written in TFLite ((ab + nudge) / 2^31, C++ division), then rounding divide by 2^right defined
//         independently (round half away from zero); single rounding: TFLITE_SINGLE_ROUNDING's
//         (x * M0 + (1 << (total_shift - 1))) >> total_shift with total_shift = 31 - shift,
//         cast to int32; then + zero point, max(act_min) then min(act_max), as int8.

module gml_requant_check (
    input logic [31:0] acc,
    input logic [31:0] car,          // any split of acc into the (sum, carry) pair
    input logic [31:0] bias,
    input logic [7:0]  shift,
    input logic        single,
    input logic [31:0] hh,
    input logic [32:0] hl,
    input logic [32:0] lh,
    input logic [31:0] ll,
    input logic        sat,
    input logic [4:0]  left,
    input logic [4:0]  right,
    input logic [7:0]  zp,
    input logic [7:0]  act_lo,
    input logic [7:0]  act_hi
);
`ifdef GML_REQUANT_PRE
  logic [31:0] xs;
  logic [4:0]  l, r;
  gml_requant_pre dut (.acc_i(acc - car), .car_i(car), .bias_i(bias), .shift_i(shift), .single_i(single), .xs_o(xs),
                      .left_o(l), .right_o(r));

  logic signed [31:0] sh, left_ref, right_ref, x, a_ref;
  always_comb begin
    sh        = 32'($signed(shift));
    sh        = (sh < -32'sd31) ? -32'sd31 : (sh > 32'sd30) ? 32'sd30 : sh;
    left_ref  = sh > 0 ? sh : 32'sd0;
    right_ref = sh > 0 ? 32'sd0 : -sh;
    x         = $signed(acc) + $signed(bias);
    a_ref     = x * (32'sd1 <<< left_ref);
    assert (xs == (single ? x : a_ref));
    assert (32'(l) == left_ref);
    assert (32'(r) == right_ref);
  end
`endif

`ifdef GML_REQUANT_POST
  logic [7:0]  q;
  logic [63:0] x, prod;
  logic [10:0] sh;
  logic        up;
  gml_requant_sum  u_sum (.hh_i(hh), .hl_i(hl), .lh_i(lh), .ll_i(ll), .single_i(single), .left_i(left),
                         .right_i(right), .x_o(x));
  gml_requant_post u_post (.x_i(x), .sat_i(sat), .single_i(single), .left_i(left), .right_i(right),
                          .sh_o(sh), .up_o(up));
  gml_requant_out  u_out (.sh_i(sh), .up_i(up), .zp_i(zp), .act_lo_i(act_lo), .act_hi_i(act_hi), .q_o(q));
  assign prod = {hh, 32'd0} + {{15{hl[32]}}, hl, 16'd0} + {{15{lh[32]}}, lh, 16'd0} + {32'd0, ll};

  localparam logic signed [63:0] P_MAX = 64'sh4000_0000_0000_0000;            //  2^62 = MIN * MIN
  localparam logic signed [63:0] P_MIN = -64'sh4000_0000_0000_0000 + 64'sh8000_0000;  // MIN * MAX
  logic signed [63:0] ab, nudge, v, rnd1, v1;
  logic signed [31:0] hi, r1, shift_ref, total;
  logic signed [33:0] h, half, mag, rq;
  logic signed [33:0] o;
  logic signed [7:0]  q_ref;
  always_comb begin
    assume ($signed(prod) >= P_MIN && $signed(prod) <= P_MAX);
    assume (sat == ($signed(prod) == P_MAX));                // both operands INT32_MIN
    assume (left <= 5'd30 && (left == 5'd0 || right == 5'd0));  // what gml_requant_pre gives
    ab    = $signed(prod);
    nudge = ab >= 0 ? 64'sd1073741824 : 64'sd1 - 64'sd1073741824;
    v     = ab + nudge;
    hi    = sat ? 32'sh7fff_ffff : 32'(v / 64'sh8000_0000);    // C++ / truncates toward zero
    h     = 34'(hi);
    half  = right == 5'd0 ? 34'sd0 : (34'sd1 <<< (right - 5'd1));
    mag   = (h < 0 ? -h : h) + half;
    rq    = h < 0 ? -(mag >>> right) : (mag >>> right);         // round half away from zero
    // TFLITE_SINGLE_ROUNDING MultiplyByQuantizedMultiplier
    shift_ref = 32'(left) - 32'(right);
    total     = 32'sd31 - shift_ref;
    rnd1      = 64'sd1 <<< (total - 32'sd1);
    v1        = ab + rnd1;
    r1        = 32'(v1 >>> total);                              // static_cast<int32_t>
    o     = (single ? 34'(r1) : rq) + 34'($signed(zp));
    o     = o < 34'($signed(act_lo)) ? 34'($signed(act_lo)) : o;
    o     = o > 34'($signed(act_hi)) ? 34'($signed(act_hi)) : o;
    q_ref = o[7:0];
    assert (q == q_ref);
  end
`endif
endmodule
