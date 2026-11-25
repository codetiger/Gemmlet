// SPDX-FileCopyrightText: 2026 Harishankar Narayanan
// SPDX-License-Identifier: Apache-2.0 WITH SHL-2.1
//
// Multiplier array and double-banked accumulator (spec sections 3, 4.1, 2.1).
// Model: GemmletCore.do_beat (model/gemmlet/core.py).
//
// Pipeline for a beat issued in cycle n:
//   cycle n   : per-quadrant operand select -> T*T 9x9 multiplies -> product register
//   cycle n+1 : each accumulate cell adds up to 4 products to its stored value
//   cycle n+2 : the bank holds the result (model: mac_pipe = 2)
//
// MAC_PIPE = 1 removes the product register: the multiplies feed the accumulate cells in the
// beat's own cycle, and the bank holds the result in cycle n+1 (model: mac_pipe = 1). The
// critical path then runs from the operands through the multiplier and the adder.
//
// The array is split into four (T/2 x T/2) quadrants. In the reduced-depth shapes a quadrant
// works on a different k step and its products are routed to the TL, TR or BL quadrant's cells,
// so the cells' arity is fixed by position: TL 4, TR 2, BL 2, BR 1. Destinations that can never
// occur are constant-false, so synthesis removes those inputs.
//
// ACC_FORM (spec 10.2) selects how a cell stores its running sum. Both give the same values
// mod 2^32 and the same timing:
//   gml_pkg::ACC_CPA  one 32-bit value, a carry-propagate adder in the loop, no drain CPA (default)
//   gml_pkg::ACC_CSA  carry-save (sum, carry), 3:2 compressors in the loop, CPA lanes at the drain
//
// CLK_GATE (gml_cg): the product register is clocked only on a beat, one gate per quadrant. Each
// bank has one gate per quadrant, open only for an accumulate that can reach the quadrant (a
// clear sets the quadrant's zero flag instead, see the lazy clear below): in the reduced-depth
// shapes only TL (4x4x4) or the top / left half (4xT, Tx4) receives products, so the other cells
// keep their value instead of adding zero.

module gml_mac_array #(
    parameter int T        = 8,
    parameter int BANKS    = 2,          // 2: double-banked accumulator (default); 1: single-bank MCU build
    parameter int ACC_FORM = gml_pkg::ACC_CPA,
    parameter bit CLK_GATE = 1'b1,
    parameter int MAC_PIPE = 2,          // 2: product register (default); 1: multiply and accumulate in one cycle
    localparam int H   = T / 2,
    localparam int L2T = $clog2(T),
    localparam int VB  = 2 * T * 8          // port word (vector) width in bits
) (
    input  logic              clk_i,
    input  logic              rst_ni,
    // beat issue
    input  logic              beat_i,       // issue a beat this cycle
    input  logic              rfull_i,      // shape: T rows (else T/2)
    input  logic              cfull_i,      // shape: T cols (else T/2)
    input  logic              bank_i,       // destination bank
    input  logic [VB-1:0]     a_i,          // current beat's A slice (pre-selected in gml_core)
    input  logic [VB-1:0]     b_i,
    input  logic              a_signed_i,
    input  logic              b_signed_i,
    // bank clears (take priority over an accumulate in the same cycle)
    input  logic              clear_all_i,
    input  logic              clear_bank_i,
    input  logic              clear_bank_sel_i,
    // drain read port: one T-value tile row after the carry-propagate add
    input  logic              rd_bank_i,
    input  logic [L2T-1:0]    rd_row_i,
    output logic [T*32-1:0]   rd_val_o,
    output logic [T*32-1:0]   rd_sum_o,     // the same row as (sum, carry) before the adders,
    output logic [T*32-1:0]   rd_car_o,     // carry 0 in the CPA form (for the epilogue lanes)
    // column-group drain read port (MODE[12], chaining output layout: 2T values per W-byte word)
    input  logic              rd_chain_i,
    input  logic              rd_rfull_i,
    input  logic [L2T-2:0]    rd_cw_i,
    output logic [2*T*32-1:0] rd_cval_o,
    output logic [2*T*32-1:0] rd_csum_o,
    output logic [2*T*32-1:0] rd_ccar_o,
    // product register status (drain must not read a bank with an accumulate still pending)
    output logic              prod_valid_o,
    output logic              prod_bank_o,
`ifndef GML_NO_PORT_DEFAULTS
    input  logic              test_en_i = 1'b0
`else
    input  logic              test_en_i
`endif
);

  // ---------------------------------------------------------------- operand select + multiply
  localparam int PW = 17;                  // int8/uint8 product in [-32640, 65025] fits 17-bit signed
  logic [4*H*H*PW-1:0] prod_d, prod_q;     // quadrant q = 2*qi + qj, element i*H + j
  logic                pv_q, pbank_q, prf_q, pcf_q;   // the accumulate stage's beat (registered or not)

  logic [H*8-1:0] ac0, ac1, ac2, ac3, bc0, bc1, bc2, bc3;
  assign ac0 = a_i[0*H*8 +: H*8];
  assign ac1 = a_i[1*H*8 +: H*8];
  assign ac2 = a_i[2*H*8 +: H*8];
  assign ac3 = a_i[3*H*8 +: H*8];
  assign bc0 = b_i[0*H*8 +: H*8];
  assign bc1 = b_i[1*H*8 +: H*8];
  assign bc2 = b_i[2*H*8 +: H*8];
  assign bc3 = b_i[3*H*8 +: H*8];

  for (genvar qi = 0; qi < 2; qi++) begin : g_qi
    for (genvar qj = 0; qj < 2; qj++) begin : g_qj
      localparam int Q = 2 * qi + qj;
      logic [H*8-1:0] aq, bq;
      if (Q == 0) begin : g_sel0
        assign aq = ac0;
        assign bq = bc0;
      end else if (Q == 1) begin : g_sel1
        assign aq = cfull_i ? ac0 : (rfull_i ? ac2 : ac1);
        assign bq = bc1;
      end else if (Q == 2) begin : g_sel2
        assign aq = (!rfull_i && !cfull_i) ? ac2 : ac1;
        assign bq = rfull_i ? bc0 : bc2;
      end else begin : g_sel3
        assign aq = cfull_i ? ac1 : ac3;
        assign bq = rfull_i ? bc1 : bc3;
      end

      logic [H*7-1:0] a_inv, b_inv;
      for (genvar m = 0; m < H; m++) begin : g_inv
        assign a_inv[m*7 +: 7] = aq[m*8 +: 7] ^ {7{b_signed_i}};
        assign b_inv[m*7 +: 7] = bq[m*8 +: 7] ^ {7{a_signed_i}};
      end

      for (genvar i = 0; i < H; i++) begin : g_i
        for (genvar j = 0; j < H; j++) begin : g_j
          logic [7:0]  a, b;
          logic        na, nb;
          logic [9:0]  ca, cb, cab;
          assign a    = aq[i*8 +: 8];
          assign b    = bq[j*8 +: 8];
          assign na   = a[7] & a_signed_i;
          assign nb   = b[7] & b_signed_i;
          assign ca   = a[7] ? {{3{a_signed_i}}, b_inv[j*7 +: 7]} : 10'd0;
          assign cb   = b[7] ? {{3{b_signed_i}}, a_inv[i*7 +: 7]} : 10'd0;
          assign cab  = {(a[7] & b[7]) ? ((a_signed_i ^ b_signed_i) ? 3'b111 : 3'b001) : 3'b000,
                         5'd0, na & nb, na ^ nb};
          // one sum, so synthesis builds a single partial-product tree and one carry-propagate
          // adder (the 7x7 product plus the sign terms at bit 7)
          assign prod_d[(Q*H*H + i*H + j)*PW +: PW] = PW'(a[6:0] * b[6:0]) + {ca, 7'd0} + {cb, 7'd0}
                                                     + {cab, 7'd0};
        end
      end
    end
  end

  if (MAC_PIPE == 2) begin : g_pipe2
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        pv_q <= 1'b0; pbank_q <= 1'b0; prf_q <= 1'b0; pcf_q <= 1'b0;
      end else begin
        pv_q    <= beat_i;
        pbank_q <= bank_i;
        prf_q   <= rfull_i;
        pcf_q   <= cfull_i;
      end
    end
    localparam int PCG = (T >= 16) ? (H * H / 8) : 1;   // <= 136 FFs per product-register ICG at T >= 16
    localparam int PSW = (H * H / PCG) * PW;
    for (genvar q = 0; q < 4; q++) begin : g_preg
      if (PCG == 1) begin : g_p1
        logic               gclk;
        logic [H*H*PW-1:0]  pq;
        gml_cg #(.EN(CLK_GATE)) u_cg (.clk_i, .en_i(beat_i), .test_en_i, .gclk_o(gclk));
        always_ff @(posedge gclk) begin
          if (beat_i || CLK_GATE) pq <= prod_d[q*H*H*PW +: H*H*PW];
        end
        assign prod_q[q*H*H*PW +: H*H*PW] = pq;
      end else begin : g_psub_all
        for (genvar s = 0; s < PCG; s++) begin : g_psub
          logic            gclk;
          logic [PSW-1:0]  pq;
          gml_cg #(.EN(CLK_GATE)) u_cg (.clk_i, .en_i(beat_i), .test_en_i, .gclk_o(gclk));
          always_ff @(posedge gclk) begin
            if (beat_i || CLK_GATE) pq <= prod_d[q*H*H*PW + s*PSW +: PSW];
          end
          assign prod_q[q*H*H*PW + s*PSW +: PSW] = pq;
        end
      end
    end
  end else begin : g_pipe1                 // no product register: accumulate in the beat's cycle
    /* verilator lint_off UNUSEDSIGNAL */
    logic unused_rst;
    assign unused_rst = rst_ni;
    /* verilator lint_on UNUSEDSIGNAL */
    assign pv_q    = beat_i;
    assign pbank_q = bank_i;
    assign prf_q   = rfull_i;
    assign pcf_q   = cfull_i;
    assign prod_q  = prod_d;
  end

  assign prod_valid_o = pv_q;
  assign prod_bank_o  = pbank_q;

  // ---------------------------------------------------------------- accumulate cells
  function automatic logic [63:0] csa(input logic [31:0] a, input logic [31:0] b, input logic [31:0] c);
    csa = {a ^ b ^ c, ((a & b) | (a & c) | (b & c)) << 1};    // {sum, carry}
  endfunction

  logic [T*T*32-1:0] sum0, car0, sum1, car1;   // every cell's state, for the drain read port

  // bank write conditions and clock gates, per quadrant (QR, QC) = (q / 2, q % 2)
  logic clr0, clr1, acc0, acc1;
  assign clr0 = clear_all_i || (clear_bank_i && !clear_bank_sel_i);
  assign clr1 = clear_all_i || (clear_bank_i &&  clear_bank_sel_i);
  assign acc0 = pv_q && !pbank_q;
  assign acc1 = pv_q &&  pbank_q;
  // A clear and an accumulate of the same bank in one cycle: with MAC_PIPE = 2 the accumulate
  // is of a beat issued before the ZERO_C, which the clear drops (model: the beat's sums are
  // cleared). With MAC_PIPE = 1 it is of a beat issued in the ZERO_C's cycle, after it (the MAC
  // unit takes ZERO_C, then VOUTER_MAC): the products land on a zero bank.
  //
  // Lazy clear: a clear does not write the bank, and clear_all_i / clear_bank_i stay off the bank
  // ICG enables (we0 / we1 depend only on pv_q, pbank_q, prf_q, pcf_q). A clear sets the bank's
  // four quadrant zero flags (zf0_q / zf1_q); with MAC_PIPE = 2 a clear wins over a concurrent
  // accumulate in zf0_n / zf1_n, making any concurrent bank write unobservable. For T >= 16 each
  // quadrant's bank ICG is split into BCG sub-gates of <= 256 flip-flops to bound clock-tree skew.
  localparam int CELLS_PER_BCG = (ACC_FORM == gml_pkg::ACC_CSA) ? 4 : 8;
  localparam int BCG = (T >= 16) ? (H * H / CELLS_PER_BCG) : 1;
  logic [3:0]       dst, we0, we1, zf0_q, zf1_q, zf0_n, zf1_n;
  logic [4*BCG-1:0] gclk0, gclk1;
  for (genvar q = 0; q < 4; q++) begin : g_bank_cg
    // some source quadrant writes this one
    assign dst[q] = (prf_q || q / 2 == 0) && (pcf_q || q % 2 == 0);
    assign we0[q] = acc0 && dst[q];
    if (BCG == 1) begin : g_b0_1
      gml_cg #(.EN(CLK_GATE)) u_cg0 (.clk_i, .en_i(we0[q]), .test_en_i, .gclk_o(gclk0[q]));
    end else begin : g_b0_sub
      for (genvar s = 0; s < BCG; s++) begin : g_sub0
        gml_cg #(.EN(CLK_GATE)) u_cg0 (.clk_i, .en_i(we0[q]), .test_en_i, .gclk_o(gclk0[q*BCG + s]));
      end
    end
    if (BANKS == 2) begin : g_b1_cg
      assign we1[q] = acc1 && dst[q];
      if (BCG == 1) begin : g_b1_1
        gml_cg #(.EN(CLK_GATE)) u_cg1 (.clk_i, .en_i(we1[q]), .test_en_i, .gclk_o(gclk1[q]));
      end else begin : g_b1_sub
        for (genvar s = 0; s < BCG; s++) begin : g_sub1
          gml_cg #(.EN(CLK_GATE)) u_cg1 (.clk_i, .en_i(we1[q]), .test_en_i, .gclk_o(gclk1[q*BCG + s]));
        end
      end
    end else begin : g_no_b1_cg
      assign we1[q]               = 1'b0;
      assign gclk1[q*BCG +: BCG]  = '0;
    end
  end
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) zf0_q <= '1;
    else         zf0_q <= zf0_n;
  end
  assign zf0_n = (MAC_PIPE == 1) ? ((zf0_q | {4{clr0}}) & ~we0) : ((zf0_q & ~we0) | {4{clr0}});
  if (BANKS == 2) begin : g_zf1
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) zf1_q <= '1;
      else         zf1_q <= zf1_n;
    end
    assign zf1_n = (MAC_PIPE == 1) ? ((zf1_q | {4{clr1}}) & ~we1) : ((zf1_q & ~we1) | {4{clr1}});
  end else begin : g_no_zf1
    assign zf1_q = '1;
    assign zf1_n = '1;
  end

  // Per-quadrant accumulate base select: bank 0 (b0), bank 1 (b1), or neither (base 0: the
  // quadrant is flagged, or with MAC_PIPE = 1 cleared this cycle). With MAC_PIPE = 2 they are
  // registered from the beat's bank and next cycle's zero flags, so every cell's base mux hangs
  // off eight flops instead of pbank_q and the flags. The core proof (GML_FORMAL_CORE) reads the
  // combinational form; gml_mac_array.sby proves the registered one equal to it.
`ifdef GML_FORMAL_CORE
  localparam bit BSEL_Q = 1'b0;
`else
  localparam bit BSEL_Q = MAC_PIPE == 2;
`endif
  logic [3:0] b0, b1;
  if (BSEL_Q) begin : g_bsel_q
    logic [3:0] b0_q;
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) b0_q <= '0;
      else         b0_q <= {4{!bank_i}} & ~zf0_n;
    end
    assign b0 = b0_q;
    if (BANKS == 2) begin : g_bsel_b1_q
      logic [3:0] b1_q;
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) b1_q <= '0;
        else         b1_q <= {4{ bank_i}} & ~zf1_n;
      end
      assign b1 = b1_q;
    end else begin : g_no_bsel_b1_q
      assign b1 = '0;
    end
`ifdef GML_FORMAL_ARRAY
    logic f_rst_q = 1'b0;
    always_ff @(posedge clk_i) if (!rst_ni) f_rst_q <= 1'b1;
    always_comb if (f_rst_q && rst_ni)
      assert (b0_q == ({4{!pbank_q}} & ~zf0_q) && (BANKS == 1 || b1 == ({4{pbank_q}} & ~zf1_q)));
`endif
  end else begin : g_bsel
    assign b0 = {4{!pbank_q}} & ~(zf0_q | {4{MAC_PIPE == 1 && clr0}});
    assign b1 = (BANKS == 2) ? ({4{ pbank_q}} & ~(zf1_q | {4{MAC_PIPE == 1 && clr1}})) : '0;
  end
`ifdef GML_FORMAL_ARRAY
  always_comb if (BANKS == 1) assume (!bank_i && !rd_bank_i && (!clear_bank_i || !clear_bank_sel_i));
  // The reference is an eager clear: banks written to zero by every clear. The
  // invariant is checked once both banks have been cleared after reset (the core's START does).
  logic f_init_q = 1'b0;
  always_ff @(posedge clk_i) f_init_q <= rst_ni && (f_init_q || clear_all_i);
  logic [3:0] f_ewe0, f_ewe1, f_eclr0, f_eclr1;    // eager writes, and whether they write zero
  for (genvar q = 0; q < 4; q++) begin : g_f_eager
    assign f_ewe0[q]  = clr0 || (acc0 && dst[q]);
    assign f_ewe1[q]  = clr1 || (acc1 && dst[q]);
    assign f_eclr0[q] = clr0 && !(MAC_PIPE == 1 && acc0 && dst[q]);
    assign f_eclr1[q] = clr1 && !(MAC_PIPE == 1 && acc1 && dst[q]);
  end
  logic [T*T*32-1:0] f_esum0, f_ecar0, f_esum1, f_ecar1;
`endif

  for (genvar I = 0; I < H; I++) begin : g_i_acc
    for (genvar J = 0; J < H; J++) begin : g_j_acc
      logic signed [PW-1:0] p0, p1, p2, p3;
      assign p0 = signed'(prod_q[(0*H*H + I*H + J)*PW +: PW]);
      assign p1 = signed'(prod_q[(1*H*H + I*H + J)*PW +: PW]);
      assign p2 = signed'(prod_q[(2*H*H + I*H + J)*PW +: PW]);
      assign p3 = signed'(prod_q[(3*H*H + I*H + J)*PW +: PW]);

      if (ACC_FORM == gml_pkg::ACC_CSA) begin : g_csa
        for (genvar QR = 0; QR < 2; QR++) begin : g_qr
          for (genvar QC = 0; QC < 2; QC++) begin : g_qc
            localparam int Q = 2 * QR + QC;
            localparam int SG = Q * BCG + (I * H + J) * BCG / (H * H);
            localparam int R = QR * H + I, C = QC * H + J;
            logic [31:0] s0_q, c0_q, s1_q, c1_q, s_cur, c_cur;
            logic [63:0] x_out;
            assign s_cur = ({32{b1[Q]}} & s1_q) | ({32{b0[Q]}} & s0_q);
            assign c_cur = ({32{b1[Q]}} & c1_q) | ({32{b0[Q]}} & c0_q);
            if (Q == 0) begin : g_q0
              logic [63:0] x0, x1, x2;
              assign x0    = csa(s_cur, c_cur, 32'(p0));
              assign x1    = csa(x0[63:32], x0[31:0], pcf_q ? 32'd0 : 32'(p1));
              assign x2    = csa(x1[63:32], x1[31:0], prf_q ? 32'd0 : 32'(p2));
              assign x_out = csa(x2[63:32], x2[31:0], (prf_q || pcf_q) ? 32'd0 : 32'(p3));
            end else if (Q == 1) begin : g_q1
              logic [63:0] x0;
              assign x0    = csa(s_cur, c_cur, 32'(p1));
              assign x_out = csa(x0[63:32], x0[31:0], prf_q ? 32'd0 : 32'(p3));
            end else if (Q == 2) begin : g_q2
              logic [63:0] x0;
              assign x0    = csa(s_cur, c_cur, 32'(p2));
              assign x_out = csa(x0[63:32], x0[31:0], pcf_q ? 32'd0 : 32'(p3));
            end else begin : g_q3
              assign x_out = csa(s_cur, c_cur, 32'(p3));
            end
            always_ff @(posedge gclk0[SG]) begin
              if (we0[Q] || CLK_GATE) begin
                s0_q <= x_out[63:32];
                c0_q <= x_out[31:0];
              end
            end
            if (BANKS == 2) begin : g_csa_b1
              always_ff @(posedge gclk1[SG]) begin
                if (we1[Q] || CLK_GATE) begin
                  s1_q <= x_out[63:32];
                  c1_q <= x_out[31:0];
                end
              end
            end else begin : g_no_csa_b1
              assign s1_q = '0;
              assign c1_q = '0;
            end
            assign sum0[(R*T + C)*32 +: 32] = s0_q;
            assign car0[(R*T + C)*32 +: 32] = c0_q;
            assign sum1[(R*T + C)*32 +: 32] = s1_q;
            assign car1[(R*T + C)*32 +: 32] = c1_q;
`ifdef GML_FORMAL_ARRAY
            // eager reference cell; its accumulate reuses x_out, which equals the eager sum
            // while the invariant holds (equal bases), so a first divergence is still caught
            logic [31:0] es0_q, ec0_q, es1_q, ec1_q;
            always_ff @(posedge clk_i) begin
              if (f_ewe0[Q]) begin
                es0_q <= f_eclr0[Q] ? '0 : x_out[63:32];
                ec0_q <= f_eclr0[Q] ? '0 : x_out[31:0];
              end
              if (BANKS == 2 && f_ewe1[Q]) begin
                es1_q <= f_eclr1[Q] ? '0 : x_out[63:32];
                ec1_q <= f_eclr1[Q] ? '0 : x_out[31:0];
              end
            end
            always_comb begin
              if (rst_ni && f_init_q) begin
                assert (zf0_q[Q] ? (es0_q == '0 && ec0_q == '0) : (s0_q == es0_q && c0_q == ec0_q));
                if (BANKS == 2)
                  assert (zf1_q[Q] ? (es1_q == '0 && ec1_q == '0) : (s1_q == es1_q && c1_q == ec1_q));
              end
            end
            assign f_esum0[(R*T + C)*32 +: 32] = es0_q;
            assign f_ecar0[(R*T + C)*32 +: 32] = ec0_q;
            assign f_esum1[(R*T + C)*32 +: 32] = es1_q;
            assign f_ecar1[(R*T + C)*32 +: 32] = ec1_q;
`endif
          end
        end
      end else begin : g_cpa
        // The products each quadrant's cell adds: TL takes p1 unless the shape is full-width,
        // p2 unless full-height and p3 unless either; TR and BL take p3 in the other shape. Each
        // cell's update is written as one sum, so synthesis builds one carry-save tree and a
        // single carry-propagate adder (no narrow pre-sums in series with the 32-bit add).
        logic [31:0] m1, m2, m3, m3r, m3c;
        assign m1  = pcf_q ? 32'd0 : 32'(p1);
        assign m2  = prf_q ? 32'd0 : 32'(p2);
        assign m3  = (prf_q || pcf_q) ? 32'd0 : 32'(p3);
        assign m3r = prf_q ? 32'd0 : 32'(p3);
        assign m3c = pcf_q ? 32'd0 : 32'(p3);

        for (genvar QR = 0; QR < 2; QR++) begin : g_qr
          for (genvar QC = 0; QC < 2; QC++) begin : g_qc
            localparam int Q = 2 * QR + QC;
            localparam int SG = Q * BCG + (I * H + J) * BCG / (H * H);
            localparam int R = QR * H + I, C = QC * H + J;
            logic [31:0] v0_q, v1_q, base, v_nxt;
            assign base = ({32{b1[Q]}} & v1_q) | ({32{b0[Q]}} & v0_q);
            if (Q == 0)      begin : g_p0 assign v_nxt = base + 32'(p0) + m1 + m2 + m3; end
            else if (Q == 1) begin : g_p1 assign v_nxt = base + 32'(p1) + m3r;          end
            else if (Q == 2) begin : g_p2 assign v_nxt = base + 32'(p2) + m3c;          end
            else             begin : g_p3 assign v_nxt = base + 32'(p3);                end
            always_ff @(posedge gclk0[SG]) begin
              if (we0[Q] || CLK_GATE) v0_q <= v_nxt;
            end
            if (BANKS == 2) begin : g_cpa_b1
              always_ff @(posedge gclk1[SG]) begin
                if (we1[Q] || CLK_GATE) v1_q <= v_nxt;
              end
            end else begin : g_no_cpa_b1
              assign v1_q = '0;
            end
            assign sum0[(R*T + C)*32 +: 32] = v0_q;
            assign sum1[(R*T + C)*32 +: 32] = v1_q;
            assign car0[(R*T + C)*32 +: 32] = 32'd0;
            assign car1[(R*T + C)*32 +: 32] = 32'd0;
`ifdef GML_FORMAL_ARRAY
            // eager reference cell (see the carry-save form)
            logic [31:0] e0_q, e1_q;
            always_ff @(posedge clk_i) begin
              if (f_ewe0[Q]) e0_q <= f_eclr0[Q] ? '0 : v_nxt;
              if (BANKS == 2 && f_ewe1[Q]) e1_q <= f_eclr1[Q] ? '0 : v_nxt;
            end
            always_comb begin
              if (rst_ni && f_init_q) begin
                assert (zf0_q[Q] ? e0_q == '0 : v0_q == e0_q);
                if (BANKS == 2) assert (zf1_q[Q] ? e1_q == '0 : v1_q == e1_q);
              end
            end
            assign f_esum0[(R*T + C)*32 +: 32] = e0_q;
            assign f_esum1[(R*T + C)*32 +: 32] = e1_q;
            assign f_ecar0[(R*T + C)*32 +: 32] = 32'd0;
            assign f_ecar1[(R*T + C)*32 +: 32] = 32'd0;
`endif
          end
        end
      end
    end
  end

  // ---------------------------------------------------------------- drain read port
  // Select one T-value tile row of (sum, carry), then T carry-propagate adders in ACC_CSA mode.
  // In the CPA form the lanes are the stored values themselves. A lane in a zero-flagged
  // quadrant reads as zero (lazy clear): a bank cleared and not yet accumulated (K = 0), or the
  // quadrants a reduced-depth shape never writes.
  localparam int BW = $clog2(T * T * 32);
  logic [BW-1:0]   base;
  logic [3:0]      rzf;
  logic [T*32-1:0] rs, rc, rmask;
  assign base = BW'(32'(rd_row_i) * T * 32);
  for (genvar l = 0; l < T; l++) begin : g_rmask
    assign rmask[l*32 +: 32] = {32{!rzf[{rd_row_i[L2T-1], 1'(l / H)}]}};
  end
  if (BANKS == 2) begin : g_rd_b2
    assign rzf = rd_bank_i ? zf1_q : zf0_q;
    assign rs  = (rd_bank_i ? sum1[base +: T * 32] : sum0[base +: T * 32]) & rmask;
    assign rc  = (rd_bank_i ? car1[base +: T * 32] : car0[base +: T * 32]) & rmask;
  end else begin : g_rd_b1
    assign rzf = zf0_q;
    assign rs  = sum0[base +: T * 32] & rmask;
    assign rc  = car0[base +: T * 32] & rmask;
    /* verilator lint_off UNUSEDSIGNAL */
    logic unused_b1;
    assign unused_b1 = ^{rd_bank_i, clr1, acc1, we1, zf1_q, zf1_n, gclk1, b1, sum1, car1};
    /* verilator lint_on UNUSEDSIGNAL */
  end
`ifdef GML_FORMAL_ARRAY
  // the drain reads exactly what the eager-clear array would hold
  logic [T*32-1:0] f_ers, f_erc, f_erd;
  assign f_ers = (BANKS == 2 && rd_bank_i) ? f_esum1[base +: T * 32] : f_esum0[base +: T * 32];
  assign f_erc = (BANKS == 2 && rd_bank_i) ? f_ecar1[base +: T * 32] : f_ecar0[base +: T * 32];
  for (genvar l = 0; l < T; l++) begin : g_f_rd
    assign f_erd[l*32 +: 32] = f_ers[l*32 +: 32] + f_erc[l*32 +: 32];
  end
  always_comb if (rst_ni && f_init_q) assert (rd_val_o == f_erd);
`endif
  assign rd_sum_o = rs;
  if (ACC_FORM == gml_pkg::ACC_CSA) begin : g_drain_cpa
    for (genvar l = 0; l < T; l++) begin : g_lane
      assign rd_val_o[l*32 +: 32] = rs[l*32 +: 32] + rc[l*32 +: 32];
    end
    assign rd_car_o = rc;
  end else begin : g_drain_direct
    assign rd_val_o = rs;
    assign rd_car_o = '0;
    /* verilator lint_off UNUSEDSIGNAL */
    logic unused_rc;
    assign unused_rc = ^rc;
    /* verilator lint_on UNUSEDSIGNAL */
  end

  // ---------------------------------------------------------------- column-group drain read port (MODE[12])
  // Selects 2T elements (2 columns of T rows when rd_rfull_i, else 4 columns of T/2 rows) for one
  // W-byte word in the next layer's A-panel order; gated to 0 when !rd_chain_i.
  logic [2*T*32-1:0] cs, cc;
  for (genvar k = 0; k < 2 * T; k++) begin : g_c_rd
    logic [L2T-1:0] cr, cc_half, cc_idx;
    logic [BW-1:0]  cbase;
    logic           m_en;
    assign cr = {rd_rfull_i && ((k % T) >= H), (L2T - 1)'(k % H)};
    if (T == 4) begin : g_ch4
      assign cc_half = L2T'(k / H);
    end else begin : g_cht
      assign cc_half = {rd_cw_i[L2T-3:0], 2'(k / H)};
    end
    assign cc_idx = rd_rfull_i ? {rd_cw_i, 1'(k / T)} : cc_half;
    assign cbase  = {cr, cc_idx, 5'd0};
    assign m_en   = rd_chain_i && !rzf[{cr[L2T-1], cc_idx[L2T-1]}];
    if (BANKS == 2) begin : g_cb2
      assign cs[k*32 +: 32] = m_en ? (rd_bank_i ? sum1[cbase +: 32] : sum0[cbase +: 32]) : 32'd0;
      assign cc[k*32 +: 32] = m_en ? (rd_bank_i ? car1[cbase +: 32] : car0[cbase +: 32]) : 32'd0;
    end else begin : g_cb1
      assign cs[k*32 +: 32] = m_en ? sum0[cbase +: 32] : 32'd0;
      assign cc[k*32 +: 32] = m_en ? car0[cbase +: 32] : 32'd0;
    end
`ifdef GML_FORMAL_ARRAY
    logic [31:0] f_ecs, f_ecc;
    assign f_ecs = rd_chain_i ? ((BANKS == 2 && rd_bank_i) ? f_esum1[cbase +: 32] : f_esum0[cbase +: 32]) : 32'd0;
    assign f_ecc = rd_chain_i ? ((BANKS == 2 && rd_bank_i) ? f_ecar1[cbase +: 32] : f_ecar0[cbase +: 32]) : 32'd0;
    always_comb if (rst_ni && f_init_q)
      assert (rd_csum_o[k*32 +: 32] == f_ecs
              && rd_ccar_o[k*32 +: 32] == f_ecc
              && rd_cval_o[k*32 +: 32] == (rd_csum_o[k*32 +: 32] + rd_ccar_o[k*32 +: 32]));
`endif
  end
  assign rd_csum_o = cs;
  if (ACC_FORM == gml_pkg::ACC_CSA) begin : g_cdrain_cpa
    for (genvar k = 0; k < 2 * T; k++) begin : g_clane
      assign rd_cval_o[k*32 +: 32] = cs[k*32 +: 32] + cc[k*32 +: 32];
    end
    assign rd_ccar_o = cc;
  end else begin : g_cdrain_direct
    assign rd_cval_o = cs;
    assign rd_ccar_o = '0;
    /* verilator lint_off UNUSEDSIGNAL */
    logic unused_cc;
    assign unused_cc = ^cc;
    /* verilator lint_on UNUSEDSIGNAL */
  end

endmodule
