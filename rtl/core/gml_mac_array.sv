// SPDX-FileCopyrightText: 2026 Harishankar Narayanan
// SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
//
// Multiplier array and double-banked accumulator (spec sections 3, 4.1, 2.1).
// Model: GemmletCore.do_beat (model/gemmlet/core.py).
//
// Pipeline for a beat issued in cycle n:
//   MAC_PIPE = 1 : operand select -> 9x9 multiply -> accumulate in cycle n (bank holds in n+1)
//   MAC_PIPE = 2 : operand select -> 9x9 multiply -> prod_q in cycle n; accumulate in n+1 (bank holds in n+2, default)
//   MAC_PIPE = 3 : operand select -> aq_q/bq_q in cycle n; multiply -> prod_q in n+1; accumulate in n+2 (bank holds in n+3)
//
// K_DEPTH (default 1; 2 sums two consecutive k-steps per beat into one accumulator update, 2T*D-byte port).
// LOAD_C  (default 1; loads int32 C rows into the active bank while idle, reusing quadrant ICGs and lazy-clear flags).

module gml_mac_array #(
    parameter int T        = 8,
    parameter int BANKS    = 2,          // 2: double-banked accumulator (default); 1: single-bank MCU build
    parameter int K_DEPTH  = 1,          // k-steps reduced per beat (1 default, 2 = 2*T*T MACs/cycle)
    parameter int ACC_FORM = gml_pkg::ACC_CPA,
    parameter bit CLK_GATE = 1'b1,
    parameter int MAC_PIPE = 2,          // 1, 2 (default), or 3 stages
    parameter bit LOAD_C   = 1'b1,       // 1: LOAD_C int32 row load port enabled
    localparam int H   = T / 2,
    localparam int L2T = $clog2(T),
    localparam int W   = 2 * T * K_DEPTH,
    localparam int VB  = W * 8,
    localparam int L32 = (W / 4 < T) ? (W / 4) : T
) (
    input  logic               clk_i,
    input  logic               rst_ni,
    // beat issue
    input  logic               beat_i,       // issue a beat this cycle
    input  logic               rfull_i,      // shape: T rows (else T/2)
    input  logic               cfull_i,      // shape: T cols (else T/2)
    input  logic               bank_i,       // destination bank
    input  logic [VB-1:0]      a_i,          // current beat's A slice (pre-selected in gml_core)
    input  logic [VB-1:0]      b_i,
    input  logic               a_signed_i,
    input  logic               b_signed_i,
    // LOAD_C row write port (never coincides with an accumulate or clear)
    input  logic               ldc_we_i,
    input  logic               ldc_bank_i,
    input  logic [L2T-1:0]     ldc_row_i,
    input  logic               ldc_half_i,
    input  logic [L32*32-1:0]  ldc_data_i,
    // bank clears (take priority over an accumulate in the same cycle)
    input  logic               clear_all_i,
    input  logic               clear_bank_i,
    input  logic               clear_bank_sel_i,
    // drain read port: one T-value tile row after the carry-propagate add
    input  logic               rd_en_i,
    input  logic               rd_bank_i,
    input  logic [L2T-1:0]     rd_row_i,
    output logic [T*32-1:0]    rd_val_o,
    output logic [T*32-1:0]    rd_sum_o,     // the same row as (sum, carry) before the adders,
    output logic [T*32-1:0]    rd_car_o,     // carry 0 in the CPA form (for the epilogue lanes)
    // column-group drain read port (MODE[12], chaining output layout: 2T values per W-byte word)
    input  logic               rd_chain_i,
    input  logic               rd_rfull_i,
    input  logic [L2T-2:0]     rd_cw_i,
    output logic [2*T*32-1:0]  rd_cval_o,
    output logic [2*T*32-1:0]  rd_csum_o,
    output logic [2*T*32-1:0]  rd_ccar_o,
    // pipeline status (drain and LOAD_C must not touch a bank with an accumulate still in flight)
    output logic               prod_valid_o,
    output logic [1:0]         bank_pend_o,
`ifndef GML_NO_PORT_DEFAULTS
    input  logic               test_en_i = 1'b0
`else
    input  logic               test_en_i
`endif
);
`ifdef GML_FORMAL_NO_LOADC
  localparam bit NO_LOADC = 1'b1;
`else
  localparam bit NO_LOADC = !LOAD_C;
`endif

  // ---------------------------------------------------------------- bank clear signals
  logic clr0, clr1;
  assign clr0 = clear_all_i || (clear_bank_i && !clear_bank_sel_i);
  assign clr1 = clear_all_i || (clear_bank_i &&  clear_bank_sel_i);

  // ---------------------------------------------------------------- operand select (+ optional stage 1) + multiply
  localparam int PW    = 17;                  // int8/uint8 product in [-32640, 65025] fits 17-bit signed
  localparam int NPROD = K_DEPTH * 4 * H * H;
  localparam int QOPW  = K_DEPTH * 4 * H * 8;
  logic [QOPW-1:0]       aq_sel, bq_sel, aq_m, bq_m;
  logic [NPROD*PW-1:0]   prod_d, prod_q;
  logic                  s1_v_q, s1_bank_q, s1_rf_q, s1_cf_q, s1_asgn_q, s1_bsgn_q;
  logic                  m_beat, m_bank, m_rf, m_cf, m_asgn, m_bsgn;
  logic                  pv_q, pbank_q, prf_q, pcf_q;

  for (genvar dd = 0; dd < K_DEPTH; dd++) begin : g_plane_sel
    logic [H*8-1:0] ac0, ac1, ac2, ac3, bc0, bc1, bc2, bc3;
    if (dd == 0) begin : g_d0
      assign ac0 = a_i[0*H*8 +: H*8];
      assign ac1 = a_i[1*H*8 +: H*8];
      assign ac2 = a_i[2*H*8 +: H*8];
      assign ac3 = a_i[3*H*8 +: H*8];
      assign bc0 = b_i[0*H*8 +: H*8];
      assign bc1 = b_i[1*H*8 +: H*8];
      assign bc2 = b_i[2*H*8 +: H*8];
      assign bc3 = b_i[3*H*8 +: H*8];
    end else begin : g_dd
      assign ac0 = cfull_i ? a_i[(2*dd + 0)*H*8 +: H*8] : a_i[(4*dd + 0)*H*8 +: H*8];
      assign ac1 = cfull_i ? a_i[(2*dd + 1)*H*8 +: H*8] : a_i[(4*dd + 1)*H*8 +: H*8];
      assign ac2 = a_i[(4*dd + 2)*H*8 +: H*8];
      assign ac3 = a_i[(4*dd + 3)*H*8 +: H*8];
      assign bc0 = rfull_i ? b_i[(2*dd + 0)*H*8 +: H*8] : b_i[(4*dd + 0)*H*8 +: H*8];
      assign bc1 = rfull_i ? b_i[(2*dd + 1)*H*8 +: H*8] : b_i[(4*dd + 1)*H*8 +: H*8];
      assign bc2 = b_i[(4*dd + 2)*H*8 +: H*8];
      assign bc3 = b_i[(4*dd + 3)*H*8 +: H*8];
    end
    for (genvar qi = 0; qi < 2; qi++) begin : g_qi
      for (genvar qj = 0; qj < 2; qj++) begin : g_qj
        localparam int Q  = 2 * qi + qj;
        localparam int PQ = dd * 4 + Q;
        if (Q == 0) begin : g_sel0
          assign aq_sel[PQ*H*8 +: H*8] = ac0;
          assign bq_sel[PQ*H*8 +: H*8] = bc0;
        end else if (Q == 1) begin : g_sel1
          assign aq_sel[PQ*H*8 +: H*8] = cfull_i ? ac0 : (rfull_i ? ac2 : ac1);
          assign bq_sel[PQ*H*8 +: H*8] = bc1;
        end else if (Q == 2) begin : g_sel2
          assign aq_sel[PQ*H*8 +: H*8] = (!rfull_i && !cfull_i) ? ac2 : ac1;
          assign bq_sel[PQ*H*8 +: H*8] = rfull_i ? bc0 : bc2;
        end else begin : g_sel3
          assign aq_sel[PQ*H*8 +: H*8] = cfull_i ? ac1 : ac3;
          assign bq_sel[PQ*H*8 +: H*8] = rfull_i ? bc1 : bc3;
        end
      end
    end
  end

  if (MAC_PIPE == 3) begin : g_s1_pipe
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        s1_v_q <= 1'b0; s1_bank_q <= 1'b0; s1_rf_q <= 1'b0; s1_cf_q <= 1'b0;
        s1_asgn_q <= 1'b0; s1_bsgn_q <= 1'b0;
      end else begin
        s1_v_q    <= beat_i;
        s1_bank_q <= bank_i;
        s1_rf_q   <= rfull_i;
        s1_cf_q   <= cfull_i;
        s1_asgn_q <= a_signed_i;
        s1_bsgn_q <= b_signed_i;
      end
    end
    for (genvar pq = 0; pq < K_DEPTH * 4; pq++) begin : g_s1_reg
      logic             gclk;
      logic [H*8-1:0]   qa, qb;
      gml_cg #(.EN(CLK_GATE)) u_cg (.clk_i, .en_i(beat_i), .test_en_i, .gclk_o(gclk));
      always_ff @(posedge gclk) begin
        if (beat_i || CLK_GATE) begin
          qa <= aq_sel[pq*H*8 +: H*8];
          qb <= bq_sel[pq*H*8 +: H*8];
        end
      end
      assign aq_m[pq*H*8 +: H*8] = qa;
      assign bq_m[pq*H*8 +: H*8] = qb;
    end
    // A ZERO_C or bank clear drops any beat already sitting in stage 1 for that bank
    assign m_beat = s1_v_q && !(s1_bank_q ? clr1 : clr0);
    assign m_bank = s1_bank_q;
    assign m_rf   = s1_rf_q;
    assign m_cf   = s1_cf_q;
    assign m_asgn = s1_asgn_q;
    assign m_bsgn = s1_bsgn_q;
  end else begin : g_no_s1
    assign s1_v_q    = 1'b0;
    assign s1_bank_q = 1'b0;
    assign s1_rf_q   = 1'b0;
    assign s1_cf_q   = 1'b0;
    assign s1_asgn_q = 1'b0;
    assign s1_bsgn_q = 1'b0;
    assign aq_m      = aq_sel;
    assign bq_m      = bq_sel;
    assign m_beat    = beat_i;
    assign m_bank    = bank_i;
    assign m_rf      = rfull_i;
    assign m_cf      = cfull_i;
    assign m_asgn    = a_signed_i;
    assign m_bsgn    = b_signed_i;
    /* verilator lint_off UNUSEDSIGNAL */
    logic unused_s1;
    assign unused_s1 = ^{s1_rf_q, s1_cf_q, s1_asgn_q, s1_bsgn_q};
    /* verilator lint_on UNUSEDSIGNAL */
  end

  for (genvar pq = 0; pq < K_DEPTH * 4; pq++) begin : g_mul_pq
    logic [H*8-1:0] aq, bq;
    logic [H*7-1:0] a_inv, b_inv;
    assign aq = aq_m[pq*H*8 +: H*8];
    assign bq = bq_m[pq*H*8 +: H*8];
    for (genvar m = 0; m < H; m++) begin : g_inv
      assign a_inv[m*7 +: 7] = aq[m*8 +: 7] ^ {7{m_bsgn}};
      assign b_inv[m*7 +: 7] = bq[m*8 +: 7] ^ {7{m_asgn}};
    end
    for (genvar i = 0; i < H; i++) begin : g_i
      for (genvar j = 0; j < H; j++) begin : g_j
        logic [7:0] a, b;
        logic       na, nb;
        logic [9:0] ca, cb, cab;
        assign a   = aq[i*8 +: 8];
        assign b   = bq[j*8 +: 8];
        assign na  = a[7] & m_asgn;
        assign nb  = b[7] & m_bsgn;
        assign ca  = a[7] ? {{3{m_asgn}}, b_inv[j*7 +: 7]} : 10'd0;
        assign cb  = b[7] ? {{3{m_bsgn}}, a_inv[i*7 +: 7]} : 10'd0;
        assign cab = {(a[7] & b[7]) ? ((m_asgn ^ m_bsgn) ? 3'b111 : 3'b001) : 3'b000,
                      5'd0, na & nb, na ^ nb};
        assign prod_d[(pq*H*H + i*H + j)*PW +: PW] = PW'(a[6:0] * b[6:0]) + {ca, 7'd0} + {cb, 7'd0}
                                                   + {cab, 7'd0};
      end
    end
  end

  if (MAC_PIPE >= 2) begin : g_pipe2
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        pv_q <= 1'b0; pbank_q <= 1'b0; prf_q <= 1'b0; pcf_q <= 1'b0;
      end else begin
        pv_q    <= m_beat;
        pbank_q <= m_bank;
        prf_q   <= m_rf;
        pcf_q   <= m_cf;
      end
    end
    localparam int PCG = (T >= 16) ? (H * H / 8) : 1;   // <= 136 FFs per product-register ICG at T >= 16
    localparam int PSW = (H * H / PCG) * PW;
    for (genvar pq = 0; pq < K_DEPTH * 4; pq++) begin : g_preg
      if (PCG == 1) begin : g_p1
        logic               gclk;
        logic [H*H*PW-1:0]  pq_reg;
        gml_cg #(.EN(CLK_GATE)) u_cg (.clk_i, .en_i(m_beat), .test_en_i, .gclk_o(gclk));
        always_ff @(posedge gclk) begin
          if (m_beat || CLK_GATE) pq_reg <= prod_d[pq*H*H*PW +: H*H*PW];
        end
        assign prod_q[pq*H*H*PW +: H*H*PW] = pq_reg;
      end else begin : g_psub_all
        for (genvar s = 0; s < PCG; s++) begin : g_psub
          logic            gclk;
          logic [PSW-1:0]  pq_reg;
          gml_cg #(.EN(CLK_GATE)) u_cg (.clk_i, .en_i(m_beat), .test_en_i, .gclk_o(gclk));
          always_ff @(posedge gclk) begin
            if (m_beat || CLK_GATE) pq_reg <= prod_d[pq*H*H*PW + s*PSW +: PSW];
          end
          assign prod_q[pq*H*H*PW + s*PSW +: PSW] = pq_reg;
        end
      end
    end
  end else begin : g_pipe1                 // no product register: accumulate in the beat's cycle
    /* verilator lint_off UNUSEDSIGNAL */
    logic unused_rst;
    assign unused_rst = rst_ni;
    /* verilator lint_on UNUSEDSIGNAL */
    assign pv_q    = m_beat;
    assign pbank_q = m_bank;
    assign prf_q   = m_rf;
    assign pcf_q   = m_cf;
    assign prod_q  = prod_d;
  end

  assign bank_pend_o[0] = (s1_v_q && !s1_bank_q) || (pv_q && !pbank_q);
  assign bank_pend_o[1] = (BANKS == 2) && ((s1_v_q && s1_bank_q) || (pv_q && pbank_q));
  assign prod_valid_o   = |bank_pend_o;

  // ---------------------------------------------------------------- accumulate cells + LOAD_C
  function automatic logic [63:0] csa(input logic [31:0] a, input logic [31:0] b, input logic [31:0] c);
    csa = {a ^ b ^ c, ((a & b) | (a & c) | (b & c)) << 1};    // {sum, carry}
  endfunction

  logic [T*T*32-1:0] sum0, car0, sum1, car1;
  logic              acc0, acc1, ldc_en;
  logic [3:0]        ldc_q, ldc_q0, ldc_q1;
  assign acc0   = pv_q && !pbank_q;
  assign acc1   = pv_q &&  pbank_q;
  assign ldc_en = !NO_LOADC && ldc_we_i;
  for (genvar q = 0; q < 4; q++) begin : g_ldc_q
    if (K_DEPTH == 1) begin : g_ldc_d1
      assign ldc_q[q] = ldc_en && (ldc_row_i[L2T-1] == 1'(q / 2)) && (ldc_half_i == 1'(q % 2));
    end else begin : g_ldc_dd
      assign ldc_q[q] = ldc_en && (ldc_row_i[L2T-1] == 1'(q / 2));
    end
    assign ldc_q0[q] = !ldc_bank_i && ldc_q[q];
    assign ldc_q1[q] = (BANKS == 2) && ldc_bank_i && ldc_q[q];
  end
  if (NO_LOADC || K_DEPTH > 1) begin : g_unused_ldc
    /* verilator lint_off UNUSEDSIGNAL */
    logic unused_ldc;
    assign unused_ldc = ^{ldc_we_i, ldc_bank_i, ldc_row_i, ldc_half_i, ldc_data_i};
    /* verilator lint_on UNUSEDSIGNAL */
  end

  localparam int CELLS_PER_BCG = (ACC_FORM == gml_pkg::ACC_CSA) ? 4 : 8;
  localparam int BCG = (T >= 16) ? (H * H / CELLS_PER_BCG) : 1;
  logic [3:0]       dst, we0, we1, zf0_q, zf1_q, zf0_n, zf1_n;
  logic [4*BCG-1:0] gclk0, gclk1;
  for (genvar q = 0; q < 4; q++) begin : g_bank_cg
    assign dst[q] = (prf_q || q / 2 == 0) && (pcf_q || q % 2 == 0);
    assign we0[q] = (acc0 && dst[q]) || ldc_q0[q];
    if (BCG == 1) begin : g_b0_1
      gml_cg #(.EN(CLK_GATE)) u_cg0 (.clk_i, .en_i(we0[q]), .test_en_i, .gclk_o(gclk0[q]));
    end else begin : g_b0_sub
      for (genvar s = 0; s < BCG; s++) begin : g_sub0
        gml_cg #(.EN(CLK_GATE)) u_cg0 (.clk_i, .en_i(we0[q]), .test_en_i, .gclk_o(gclk0[q*BCG + s]));
      end
    end
    if (BANKS == 2) begin : g_b1_cg
      assign we1[q] = (acc1 && dst[q]) || ldc_q1[q];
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

`ifdef GML_FORMAL_CORE
  localparam bit BSEL_Q = 1'b0;
`else
  localparam bit BSEL_Q = MAC_PIPE >= 2;
`endif
  logic [3:0] b0, b1;
  if (BSEL_Q) begin : g_bsel_q
    logic [3:0] b0_q;
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) b0_q <= '0;
      else         b0_q <= {4{!m_bank}} & ~zf0_n;
    end
    assign b0 = b0_q;
    if (BANKS == 2) begin : g_bsel_b1_q
      logic [3:0] b1_q;
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) b1_q <= '0;
        else         b1_q <= {4{ m_bank}} & ~zf1_n;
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
  always_comb begin
    if (BANKS == 1) assume (!bank_i && !rd_bank_i && (!clear_bank_i || !clear_bank_sel_i) && !ldc_bank_i);
    assume (!(ldc_en && (pv_q || s1_v_q || (MAC_PIPE == 1 && beat_i) || clear_all_i || clear_bank_i)));
  end
  logic f_init_q = 1'b0;
  always_ff @(posedge clk_i) f_init_q <= rst_ni && (f_init_q || clear_all_i);
  logic [3:0] f_ewe0, f_ewe1, f_eclr0, f_eclr1;
  for (genvar q = 0; q < 4; q++) begin : g_f_eager
    assign f_ewe0[q]  = clr0 || (acc0 && dst[q]);
    assign f_ewe1[q]  = clr1 || (acc1 && dst[q]);
    assign f_eclr0[q] = clr0 && !(MAC_PIPE == 1 && acc0 && dst[q]);
    assign f_eclr1[q] = clr1 && !(MAC_PIPE == 1 && acc1 && dst[q]);
  end
  logic [T*T*32-1:0] f_esum0, f_ecar0, f_esum1, f_ecar1;
`endif

  for (genvar I = 0; I < H; I++) begin : g_i_acc
    logic ldc_hit_r;
    assign ldc_hit_r = (ldc_row_i[L2T-2:0] == (L2T - 1)'(I));
    for (genvar J = 0; J < H; J++) begin : g_j_acc
      logic [K_DEPTH*32-1:0] p0, p1, p2, p3;
      for (genvar dd = 0; dd < K_DEPTH; dd++) begin : g_p_ext
        assign p0[dd*32 +: 32] = 32'(signed'(prod_q[((dd*4 + 0)*H*H + I*H + J)*PW +: PW]));
        assign p1[dd*32 +: 32] = 32'(signed'(prod_q[((dd*4 + 1)*H*H + I*H + J)*PW +: PW]));
        assign p2[dd*32 +: 32] = 32'(signed'(prod_q[((dd*4 + 2)*H*H + I*H + J)*PW +: PW]));
        assign p3[dd*32 +: 32] = 32'(signed'(prod_q[((dd*4 + 3)*H*H + I*H + J)*PW +: PW]));
      end

      if (ACC_FORM == gml_pkg::ACC_CSA) begin : g_csa
        for (genvar QR = 0; QR < 2; QR++) begin : g_qr
          for (genvar QC = 0; QC < 2; QC++) begin : g_qc
            localparam int Q  = 2 * QR + QC;
            localparam int SG = Q * BCG + (I * H + J) * BCG / (H * H);
            localparam int R  = QR * H + I, C = QC * H + J;
            logic [31:0] s0_q, c0_q, s1_q, c1_q, s_cur, c_cur, ldc_val;
            logic [63:0] x_out;
            if (K_DEPTH == 1) begin : g_lv_csa1
              assign ldc_val = ldc_data_i[J*32 +: 32];
            end else begin : g_lv_csad
              assign ldc_val = ldc_data_i[C*32 +: 32];
            end
            assign s_cur   = ({32{b1[Q]}} & s1_q) | ({32{b0[Q]}} & s0_q);
            assign c_cur   = ({32{b1[Q]}} & c1_q) | ({32{b0[Q]}} & c0_q);
            always_comb begin
              x_out = {s_cur, c_cur};
              for (int dd = 0; dd < K_DEPTH; dd++) begin
                if (Q == 0) begin
                  x_out = csa(x_out[63:32], x_out[31:0], p0[dd*32 +: 32]);
                  x_out = csa(x_out[63:32], x_out[31:0], pcf_q ? 32'd0 : p1[dd*32 +: 32]);
                  x_out = csa(x_out[63:32], x_out[31:0], prf_q ? 32'd0 : p2[dd*32 +: 32]);
                  x_out = csa(x_out[63:32], x_out[31:0], (prf_q || pcf_q) ? 32'd0 : p3[dd*32 +: 32]);
                end else if (Q == 1) begin
                  x_out = csa(x_out[63:32], x_out[31:0], p1[dd*32 +: 32]);
                  x_out = csa(x_out[63:32], x_out[31:0], prf_q ? 32'd0 : p3[dd*32 +: 32]);
                end else if (Q == 2) begin
                  x_out = csa(x_out[63:32], x_out[31:0], p2[dd*32 +: 32]);
                  x_out = csa(x_out[63:32], x_out[31:0], pcf_q ? 32'd0 : p3[dd*32 +: 32]);
                end else begin
                  x_out = csa(x_out[63:32], x_out[31:0], p3[dd*32 +: 32]);
                end
              end
            end
            always_ff @(posedge gclk0[SG]) begin
              if (we0[Q] || CLK_GATE) begin
                s0_q <= ldc_q0[Q] ? (ldc_hit_r ? ldc_val : (zf0_q[Q] ? 32'd0 : s0_q)) : x_out[63:32];
                c0_q <= ldc_q0[Q] ? (ldc_hit_r ? 32'd0   : (zf0_q[Q] ? 32'd0 : c0_q)) : x_out[31:0];
              end
            end
            if (BANKS == 2) begin : g_csa_b1
              always_ff @(posedge gclk1[SG]) begin
                if (we1[Q] || CLK_GATE) begin
                  s1_q <= ldc_q1[Q] ? (ldc_hit_r ? ldc_val : (zf1_q[Q] ? 32'd0 : s1_q)) : x_out[63:32];
                  c1_q <= ldc_q1[Q] ? (ldc_hit_r ? 32'd0   : (zf1_q[Q] ? 32'd0 : c1_q)) : x_out[31:0];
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
            logic [31:0] es0_q, ec0_q, es1_q, ec1_q;
            always_ff @(posedge clk_i) begin
              if (ldc_q0[Q] && ldc_hit_r) begin
                es0_q <= ldc_val;
                ec0_q <= '0;
              end else if (f_ewe0[Q]) begin
                es0_q <= f_eclr0[Q] ? '0 : x_out[63:32];
                ec0_q <= f_eclr0[Q] ? '0 : x_out[31:0];
              end
              if (BANKS == 2) begin
                if (ldc_q1[Q] && ldc_hit_r) begin
                  es1_q <= ldc_val;
                  ec1_q <= '0;
                end else if (f_ewe1[Q]) begin
                  es1_q <= f_eclr1[Q] ? '0 : x_out[63:32];
                  ec1_q <= f_eclr1[Q] ? '0 : x_out[31:0];
                end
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
        logic [31:0] sp0, sp1, sp2, sp3, sm1, sm2, sm3, sm3r, sm3c;
        always_comb begin
          sp0 = '0; sp1 = '0; sp2 = '0; sp3 = '0;
          sm1 = '0; sm2 = '0; sm3 = '0; sm3r = '0; sm3c = '0;
          for (int dd = 0; dd < K_DEPTH; dd++) begin
            sp0  = sp0  + p0[dd*32 +: 32];
            sp1  = sp1  + p1[dd*32 +: 32];
            sp2  = sp2  + p2[dd*32 +: 32];
            sp3  = sp3  + p3[dd*32 +: 32];
            sm1  = sm1  + (pcf_q ? 32'd0 : p1[dd*32 +: 32]);
            sm2  = sm2  + (prf_q ? 32'd0 : p2[dd*32 +: 32]);
            sm3  = sm3  + ((prf_q || pcf_q) ? 32'd0 : p3[dd*32 +: 32]);
            sm3r = sm3r + (prf_q ? 32'd0 : p3[dd*32 +: 32]);
            sm3c = sm3c + (pcf_q ? 32'd0 : p3[dd*32 +: 32]);
          end
        end

        for (genvar QR = 0; QR < 2; QR++) begin : g_qr
          for (genvar QC = 0; QC < 2; QC++) begin : g_qc
            localparam int Q  = 2 * QR + QC;
            localparam int SG = Q * BCG + (I * H + J) * BCG / (H * H);
            localparam int R  = QR * H + I, C = QC * H + J;
            logic [31:0] v0_q, v1_q, base, v_nxt, ldc_val;
            if (K_DEPTH == 1) begin : g_lv_cpa1
              assign ldc_val = ldc_data_i[J*32 +: 32];
            end else begin : g_lv_cpad
              assign ldc_val = ldc_data_i[C*32 +: 32];
            end
            assign base    = ({32{b1[Q]}} & v1_q) | ({32{b0[Q]}} & v0_q);
            if (Q == 0)      begin : g_p0 assign v_nxt = base + sp0 + sm1 + sm2 + sm3; end
            else if (Q == 1) begin : g_p1 assign v_nxt = base + sp1 + sm3r;            end
            else if (Q == 2) begin : g_p2 assign v_nxt = base + sp2 + sm3c;            end
            else             begin : g_p3 assign v_nxt = base + sp3;                   end
            always_ff @(posedge gclk0[SG]) begin
              if (we0[Q] || CLK_GATE)
                v0_q <= ldc_q0[Q] ? (ldc_hit_r ? ldc_val : (zf0_q[Q] ? 32'd0 : v0_q)) : v_nxt;
            end
            if (BANKS == 2) begin : g_cpa_b1
              always_ff @(posedge gclk1[SG]) begin
                if (we1[Q] || CLK_GATE)
                  v1_q <= ldc_q1[Q] ? (ldc_hit_r ? ldc_val : (zf1_q[Q] ? 32'd0 : v1_q)) : v_nxt;
              end
            end else begin : g_no_cpa_b1
              assign v1_q = '0;
            end
            assign sum0[(R*T + C)*32 +: 32] = v0_q;
            assign sum1[(R*T + C)*32 +: 32] = v1_q;
            assign car0[(R*T + C)*32 +: 32] = 32'd0;
            assign car1[(R*T + C)*32 +: 32] = 32'd0;
`ifdef GML_FORMAL_ARRAY
            logic [31:0] e0_q, e1_q;
            always_ff @(posedge clk_i) begin
              if (ldc_q0[Q] && ldc_hit_r) e0_q <= ldc_val;
              else if (f_ewe0[Q])         e0_q <= f_eclr0[Q] ? '0 : v_nxt;
              if (BANKS == 2) begin
                if (ldc_q1[Q] && ldc_hit_r) e1_q <= ldc_val;
                else if (f_ewe1[Q])         e1_q <= f_eclr1[Q] ? '0 : v_nxt;
              end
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
  localparam int BW = $clog2(T * T * 32);
  logic [BW-1:0]   base;
  logic [3:0]      rzf;
  logic [T*32-1:0] rs, rc, rmask;
  assign base = BW'(32'(rd_row_i) * T * 32);
  for (genvar l = 0; l < T; l++) begin : g_rmask
    assign rmask[l*32 +: 32] = {32{rd_en_i && !rzf[{rd_row_i[L2T-1], 1'(l / H)}]}};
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
    assign unused_b1 = ^{rd_bank_i, clr1, acc1, we1, zf1_q, zf1_n, gclk1, b1, sum1, car1, ldc_q1};
    /* verilator lint_on UNUSEDSIGNAL */
  end
`ifdef GML_FORMAL_ARRAY
  logic [T*32-1:0] f_ers, f_erc, f_erd;
  assign f_ers = rd_en_i ? ((BANKS == 2 && rd_bank_i) ? f_esum1[base +: T * 32] : f_esum0[base +: T * 32]) : '0;
  assign f_erc = rd_en_i ? ((BANKS == 2 && rd_bank_i) ? f_ecar1[base +: T * 32] : f_ecar0[base +: T * 32]) : '0;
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
