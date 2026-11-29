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
// LOAD_C  (default 1; loads int32 C rows into the active bank while idle, through per-row clock gates and
//          per-row lazy-clear flags, so a loaded row's cells choose only between the load and the accumulate).
//
// Each accumulator cell holds one 32-bit value and adds its products with one carry-propagate adder
// per cycle (spec 10.2).

module gml_mac_array #(
    parameter int T        = 8,
    parameter int BANKS    = 2,          // 2: double-banked accumulator (default); 1: single-bank MCU build
    parameter int K_DEPTH  = 1,          // k-steps reduced per beat (1 default, 2 = 2*T*T MACs/cycle)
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
    // drain read port: one T-value tile row
    input  logic               rd_en_i,
    input  logic               rd_bank_i,
    input  logic [L2T-1:0]     rd_row_i,
    output logic [T*32-1:0]    rd_val_o,
    // pipeline status (drain and LOAD_C must not touch a bank with an accumulate still in flight)
    output logic               prod_valid_o,
    output logic [1:0]         bank_pend_o,
    input  logic               test_en_i
);
  localparam bit NO_LOADC = !LOAD_C;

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
    // one clock gate per quadrant plane of the product register, at every T: splitting it at
    // T >= 16 added clock-tree power for no timing gain (post-v0.3.0 cleanup)
    for (genvar pq = 0; pq < K_DEPTH * 4; pq++) begin : g_preg
      logic               gclk;
      logic [H*H*PW-1:0]  pq_reg;
      gml_cg #(.EN(CLK_GATE)) u_cg (.clk_i, .en_i(m_beat), .test_en_i, .gclk_o(gclk));
      always_ff @(posedge gclk) begin
        if (m_beat || CLK_GATE) pq_reg <= prod_d[pq*H*H*PW +: H*H*PW];
      end
      assign prod_q[pq*H*H*PW +: H*H*PW] = pq_reg;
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
  logic [T*T*32-1:0] sum0, sum1;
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

  // Clock gates and lazy-clear zero flags. Without LOAD_C: one of each per bank and quadrant, at
  // every T (see the product register above). With LOAD_C, one per bank, quadrant and row (ZR rows
  // per quadrant): a LOAD_C row write then clocks only its own row, so a cell chooses only between
  // the load and the accumulate (2:1), and the rows of a cleared quadrant that the load does not
  // write keep their zero flag instead of being written with 0. Gate/flag g = q * ZR + r.
  localparam int ZR = NO_LOADC ? 1 : H;
  localparam int NZ = 4 * ZR;
  logic [3:0]    dst;
  logic [NZ-1:0] we0, we1, zf0_q, zf1_q, zf0_n, zf1_n, gclk0, gclk1;
  for (genvar q = 0; q < 4; q++) begin : g_bank_cg
    assign dst[q] = (prf_q || q / 2 == 0) && (pcf_q || q % 2 == 0);
    for (genvar r = 0; r < ZR; r++) begin : g_row
      localparam int G = q * ZR + r;
      logic ldc_r;                                   // the LOAD_C row write is row r of quadrant q
      if (NO_LOADC) begin : g_ldc_q
        assign ldc_r = 1'b0;
      end else begin : g_ldc_r
        assign ldc_r = ldc_row_i[L2T-2:0] == (L2T - 1)'(r);
      end
      assign we0[G] = (acc0 && dst[q]) || (ldc_q0[q] && ldc_r);
      gml_cg #(.EN(CLK_GATE)) u_cg0 (.clk_i, .en_i(we0[G]), .test_en_i, .gclk_o(gclk0[G]));
      if (BANKS == 2) begin : g_b1_cg
        assign we1[G] = (acc1 && dst[q]) || (ldc_q1[q] && ldc_r);
        gml_cg #(.EN(CLK_GATE)) u_cg1 (.clk_i, .en_i(we1[G]), .test_en_i, .gclk_o(gclk1[G]));
      end else begin : g_no_b1_cg
        assign we1[G]   = 1'b0;
        assign gclk1[G] = 1'b0;
      end
    end
  end
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) zf0_q <= '1;
    else         zf0_q <= zf0_n;
  end
  assign zf0_n = (MAC_PIPE == 1) ? ((zf0_q | {NZ{clr0}}) & ~we0) : ((zf0_q & ~we0) | {NZ{clr0}});
  if (BANKS == 2) begin : g_zf1
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) zf1_q <= '1;
      else         zf1_q <= zf1_n;
    end
    assign zf1_n = (MAC_PIPE == 1) ? ((zf1_q | {NZ{clr1}}) & ~we1) : ((zf1_q & ~we1) | {NZ{clr1}});
  end else begin : g_no_zf1
    assign zf1_q = '1;
    assign zf1_n = '1;
  end

`ifdef GML_FORMAL_CORE
  localparam bit BSEL_Q = 1'b0;
`else
  localparam bit BSEL_Q = MAC_PIPE >= 2;
`endif
  logic [NZ-1:0] b0, b1;                           // the accumulate adds the bank value (not 0)
  if (BSEL_Q) begin : g_bsel_q
    logic [NZ-1:0] b0_q;
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) b0_q <= '0;
      else         b0_q <= {NZ{!m_bank}} & ~zf0_n;
    end
    assign b0 = b0_q;
    if (BANKS == 2) begin : g_bsel_b1_q
      logic [NZ-1:0] b1_q;
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) b1_q <= '0;
        else         b1_q <= {NZ{ m_bank}} & ~zf1_n;
      end
      assign b1 = b1_q;
    end else begin : g_no_bsel_b1_q
      assign b1 = '0;
    end
`ifdef GML_FORMAL_ARRAY
    logic f_rst_q = 1'b0;
    always_ff @(posedge clk_i) if (!rst_ni) f_rst_q <= 1'b1;
    always_comb if (f_rst_q && rst_ni)
      assert (b0_q == ({NZ{!pbank_q}} & ~zf0_q) && (BANKS == 1 || b1 == ({NZ{pbank_q}} & ~zf1_q)));
`endif
  end else begin : g_bsel
    assign b0 = {NZ{!pbank_q}} & ~(zf0_q | {NZ{MAC_PIPE == 1 && clr0}});
    assign b1 = (BANKS == 2) ? ({NZ{ pbank_q}} & ~(zf1_q | {NZ{MAC_PIPE == 1 && clr1}})) : '0;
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
  logic [T*T*32-1:0] f_esum0, f_esum1;
`endif

  for (genvar I = 0; I < H; I++) begin : g_i_acc
`ifdef GML_FORMAL_ARRAY
    logic ldc_hit_r;                                 // the LOAD_C row write is row I (eager model)
    assign ldc_hit_r = (ldc_row_i[L2T-2:0] == (L2T - 1)'(I));
`endif
    for (genvar J = 0; J < H; J++) begin : g_j_acc
      logic [K_DEPTH*32-1:0] p0, p1, p2, p3;
      for (genvar dd = 0; dd < K_DEPTH; dd++) begin : g_p_ext
        assign p0[dd*32 +: 32] = 32'(signed'(prod_q[((dd*4 + 0)*H*H + I*H + J)*PW +: PW]));
        assign p1[dd*32 +: 32] = 32'(signed'(prod_q[((dd*4 + 1)*H*H + I*H + J)*PW +: PW]));
        assign p2[dd*32 +: 32] = 32'(signed'(prod_q[((dd*4 + 2)*H*H + I*H + J)*PW +: PW]));
        assign p3[dd*32 +: 32] = 32'(signed'(prod_q[((dd*4 + 3)*H*H + I*H + J)*PW +: PW]));
      end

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
          localparam int R  = QR * H + I, C = QC * H + J;
          localparam int G  = Q * ZR + ((ZR > 1) ? I : 0);   // its clock gate and zero flag
          logic [31:0] v0_q, v1_q, base, v_nxt, ldc_val;
          if (K_DEPTH == 1) begin : g_lv_cpa1
            assign ldc_val = ldc_data_i[J*32 +: 32];
          end else begin : g_lv_cpad
            assign ldc_val = ldc_data_i[C*32 +: 32];
          end
          assign base    = ({32{b1[G]}} & v1_q) | ({32{b0[G]}} & v0_q);
          if (Q == 0)      begin : g_p0 assign v_nxt = base + sp0 + sm1 + sm2 + sm3; end
          else if (Q == 1) begin : g_p1 assign v_nxt = base + sp1 + sm3r;            end
          else if (Q == 2) begin : g_p2 assign v_nxt = base + sp2 + sm3c;            end
          else             begin : g_p3 assign v_nxt = base + sp3;                   end
          // a LOAD_C opens only its row's gate (G), so a clocked cell either loads or accumulates
          always_ff @(posedge gclk0[G]) begin
            if (we0[G] || CLK_GATE)
              v0_q <= ldc_q0[Q] ? ldc_val : v_nxt;
          end
          if (BANKS == 2) begin : g_cpa_b1
            always_ff @(posedge gclk1[G]) begin
              if (we1[G] || CLK_GATE)
                v1_q <= ldc_q1[Q] ? ldc_val : v_nxt;
            end
          end else begin : g_no_cpa_b1
            assign v1_q = '0;
          end
          assign sum0[(R*T + C)*32 +: 32] = v0_q;
          assign sum1[(R*T + C)*32 +: 32] = v1_q;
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
              assert (zf0_q[G] ? e0_q == '0 : v0_q == e0_q);
              if (BANKS == 2) assert (zf1_q[G] ? e1_q == '0 : v1_q == e1_q);
            end
          end
          assign f_esum0[(R*T + C)*32 +: 32] = e0_q;
          assign f_esum1[(R*T + C)*32 +: 32] = e1_q;
`endif
        end
      end
    end
  end

  // ---------------------------------------------------------------- drain read port
  localparam int BW = $clog2(T * T * 32);
  logic [BW-1:0]   base;
  logic [NZ-1:0]   rzf;
  logic [T*32-1:0] rs, rmask;
  assign base = BW'(32'(rd_row_i) * T * 32);
  for (genvar l = 0; l < T; l++) begin : g_rmask
    logic [1:0] rq;                                  // the quadrant of row rd_row_i, lane l
    assign rq = {rd_row_i[L2T-1], 1'(l / H)};
    if (ZR > 1) begin : g_rz_row
      assign rmask[l*32 +: 32] = {32{rd_en_i && !rzf[{rq, rd_row_i[L2T-2:0]}]}};   // q * ZR + r
    end else begin : g_rz_q
      assign rmask[l*32 +: 32] = {32{rd_en_i && !rzf[rq]}};
    end
  end
  if (BANKS == 2) begin : g_rd_b2
    assign rzf = rd_bank_i ? zf1_q : zf0_q;
    assign rs  = (rd_bank_i ? sum1[base +: T * 32] : sum0[base +: T * 32]) & rmask;
  end else begin : g_rd_b1
    assign rzf = zf0_q;
    assign rs  = sum0[base +: T * 32] & rmask;
    /* verilator lint_off UNUSEDSIGNAL */
    logic unused_b1;
    assign unused_b1 = ^{rd_bank_i, clr1, acc1, we1, zf1_q, zf1_n, gclk1, b1, sum1, ldc_q1};
    /* verilator lint_on UNUSEDSIGNAL */
  end
`ifdef GML_FORMAL_ARRAY
  logic [T*32-1:0] f_erd;
  assign f_erd = rd_en_i ? ((BANKS == 2 && rd_bank_i) ? f_esum1[base +: T * 32] : f_esum0[base +: T * 32]) : '0;
  always_comb if (rst_ni && f_init_q) assert (rd_val_o == f_erd);
`endif
  assign rd_val_o = rs;

endmodule
