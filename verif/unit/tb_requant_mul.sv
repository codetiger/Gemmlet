// SPDX-FileCopyrightText: 2026 Harishankar Narayanan
// SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
//
// gml_requant_mul (the epilogue lane's partial products, spec 10.1): their sum, aligned as
// gml_requant_sum aligns them, equals the 64-bit product xs * M0, for every pair of 16 corner values
// and 4M seeded random pairs (a quarter with xs shifted toward small magnitudes, a quarter with M0
// in TFLite's normalized range [2^30, 2^31)). A SAT proof of the multiplier identity does not finish
// (30 min), so this and the regression's bit-exact epilogue cases cover it (verif/test_unit.py).

module tb_requant_mul;
  logic [31:0] xs, m0; logic signed [31:0] hh; logic signed [32:0] hl, lh; logic [31:0] ll;
  gml_requant_mul dut (.xs_i(xs), .m0_i(m0), .hh_o(hh), .hl_o(hl), .lh_o(lh), .ll_o(ll));
  logic [31:0] corner [16] = '{32'h0, 32'h1, 32'hffffffff, 32'h80000000, 32'h7fffffff, 32'h0000ffff,
      32'h00010000, 32'h00008000, 32'h00007fff, 32'hffff0000, 32'hffff8000, 32'h8000ffff, 32'h7fff0000,
      32'h0001ffff, 32'hfffe0001, 32'h55555555};
  longint errs = 0, n = 0;
  task automatic chk();
    logic [63:0] s, r;
    #1;
    s = {hh, 32'd0} + {{15{hl[32]}}, hl, 16'd0} + {{15{lh[32]}}, lh, 16'd0} + {32'd0, ll};
    r = 64'($signed(xs)) * 64'($signed(m0));
    n++; if (s != r) begin errs++; if (errs < 5) $display("MISMATCH %h * %h: %h vs %h", xs, m0, s, r); end
  endtask
  initial begin
    for (int i = 0; i < 16; i++) for (int j = 0; j < 16; j++) begin xs = corner[i]; m0 = corner[j]; chk(); end
    void'($urandom(32'd20261122));
    for (int i = 0; i < 4000000; i++) begin
      xs = $urandom; m0 = $urandom;
      if (i % 4 == 1) xs = xs >>> ($urandom % 32);
      if (i % 4 == 2) m0 = {1'b0, m0[30:0]} | 32'h40000000;    // TFLite-normalized M0 in [2^30, 2^31)
      chk();
    end
    $display("checked %0d, mismatches %0d", n, errs);
    if (errs != 0) $fatal(1, "gml_requant_mul mismatches");
    $finish;
  end
endmodule
