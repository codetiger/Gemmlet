// SPDX-FileCopyrightText: 2026 Harishankar Narayanan
// SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
//
// Drain unit (spec 5.1, 10.1): after SWAP_C, writes the finished bank to C as aligned port words,
// T/2 int32 lanes per word (or one T-byte int8 tile row per write when out_int8_i is set) with
// byte enables, then clears the bank.
// Model: GemmletCore.start_drain / _issue_write (model/gemmlet/core.py).
//
// One carry-propagate / requantization stage feeds a one-word staging register; the write port
// takes the staged word.
//
// TFLite epilogue (MODE[9], spec 10.1; model: _epi_plan): EPI_LANES values per cycle enter a
// five-stage lane pipeline (+ bias and << left shift; the partial products of the multiply by M0;
// their sum with the rounding term; rounding high multiply and rounding right shift; + zero point
// and clamp into a T-byte row buffer); a row is written when its last group lands, and while a
// finished row waits for gnt the lanes hold. Groups enter from the first cycle
// the bank is stable and the tile column's parameters are valid. The first word is produced once the bank has no accumulate pending, so
// the first write lands at max(swap, last beat + 2) + 1 (model: ready = max(cycle, last_write) + cpa_latency).

module gml_drain #(
    parameter int T         = 8,
    parameter int K_DEPTH   = 1,
    parameter bit CLK_GATE  = 1'b1,      // clock gate on the staging register (gml_cg)
    parameter int EPI_LANES = 0,         // epilogue values requantized per cycle (0 = none, else divides T)
    localparam int H   = T / 2,
    localparam int W   = 2 * T * K_DEPTH,    // port width in bytes
    localparam int L2T = $clog2(T),
    localparam int L2W = $clog2(W)
) (
    input  logic            clk_i,
    input  logic            rst_ni,
    input  logic            clear_i,         // abort / restart
    // start (from SWAP_C)
    input  logic            start_i,
    input  logic            start_bank_i,
    input  logic [31:0]     c_addr_i,
    input  logic [7:0]      rows_i,
    input  logic [7:0]      cols_i,
    input  logic [31:0]     c_ld_i,
    input  logic            c_base_err_i,    // C_BASE not a multiple of W
    input  logic            out_int8_i,      // MODE[2]: write C as saturating int8, T lanes per write
    input  logic [4:0]      out_shift_i,     // MODE[7:3]: right shift before int8 clamp
    input  logic            chain_i,         // MODE[12]: write int8 C in next layer's A-panel order
    // epilogue (MODE[9]): this tile column's parameters and the per-tensor values
    input  logic            epi_i,
    input  logic            single_i,        // MODE[10]: single rounding (TFLITE_SINGLE_ROUNDING)
    input  logic            par_valid_i,
    input  logic [T*32-1:0] par_bias_i,
    input  logic [T*32-1:0] par_m0_i,
    input  logic [T*8-1:0]  par_shift_i,
    input  logic [23:0]     epi_out_i,       // {act_max, act_min, zp_out}
    // accumulate pipeline status (per-bank in-flight accumulate mask)
    input  logic [1:0]      bank_pend_i,
    // bank read ports (gml_mac_array)
    output logic            rd_bank_o,
    output logic [L2T-1:0]  rd_row_o,
    input  logic [T*32-1:0] rd_val_i,
    input  logic [T*32-1:0] rd_sum_i,        // the row as (sum, carry): the epilogue lanes add
    input  logic [T*32-1:0] rd_car_i,        // the carry in gml_requant_pre (carry-save form)
    output logic            rd_chain_o,
    output logic            rd_rfull_o,
    output logic [L2T-2:0]  rd_cw_o,
    input  logic [2*T*32-1:0] rd_cval_i,
    input  logic [2*T*32-1:0] rd_csum_i,
    input  logic [2*T*32-1:0] rd_ccar_i,
    // write port
    output logic            wr_valid_o,
    output logic [31:0]     wr_addr_o,
    output logic [W-1:0]    wr_be_o,
    output logic [W*8-1:0]  wr_data_o,
    input  logic            wr_fire_i,       // the staged word is written this cycle
    // status
    output logic            clear_bank_o,
    output logic            clear_bank_sel_o,
    output logic            active_o,
    output logic            active_next_o,
    output logic            align_err_o,
`ifdef GML_FORMAL_EPI_LEMMA
    output logic            f_epi_wait_o,
`endif
`ifndef GML_NO_PORT_DEFAULTS
    input  logic            test_en_i = 1'b0
`else
    input  logic            test_en_i
`endif
);
  localparam int RCW = L2T + 1;
  localparam int CWW = L2T - 1;
`ifdef GML_FORMAL_NO_CHAIN
  localparam bit NO_CHAIN = 1'b1;
`else
  localparam bit NO_CHAIN = (K_DEPTH > 1);
`endif
  /* verilator lint_off UNUSEDSIGNAL */
  logic unused_rc_hi;
  assign unused_rc_hi = ^{rows_i[7:RCW], cols_i[7:RCW]};
  /* verilator lint_on UNUSEDSIGNAL */

  // drain state
  logic           act_q, bank_q, pdone_q, phalf_q, int8_q, chain_q;
  logic [4:0]     shift_q;
  logic [RCW-1:0] rows_q, cols_q;
  logic [L2T-1:0] prow_q;
  logic [CWW-1:0] cw_q;
  logic [31:0]    c_ld_q, paddr_q;
  // MODE[12] 1-cycle wide snapshot register ahead of stg_*_q (fill = 1)
  logic           ch_v_q, ch_last_q;
  logic [31:0]    ch_addr_q;
  logic [W-1:0]   ch_be_q;
  logic [W*8-1:0] ch_data_q;
  // staging register
  logic           stg_v_q, stg_last_q;
  logic [31:0]    stg_addr_q;
  logic [W-1:0]   stg_be_q;
  logic [W*8-1:0] stg_data_q;

  // current drain parameters (a drain starting this cycle may produce its first word at once)
  logic           bank, pdone, phalf, out_int8, chain, chain_eff, rfull, src_act, stable;
  logic           produce_row, ch_move, ch_produce, ch_last, stg_load, last, cols_gt_h, split_row;
  logic [4:0]     out_shift;
  logic [RCW-1:0] rows, cols;
  logic [L2T-1:0] prow, lanes32;
  logic [CWW-1:0] cw, c_nwords_m1;
  logic [31:0]    c_ld, paddr;
  assign src_act     = act_q || start_i;
  assign bank        = start_i ? start_bank_i       : bank_q;
  assign out_int8    = start_i ? out_int8_i         : int8_q;
  assign chain_eff   = !NO_CHAIN && chain_q;
  assign chain       = !NO_CHAIN && (start_i ? chain_i : chain_q);
  assign out_shift   = start_i ? out_shift_i        : shift_q;
  assign rows        = start_i ? rows_i[RCW-1:0]    : rows_q;
  assign cols        = start_i ? cols_i[RCW-1:0]    : cols_q;
  assign c_ld        = start_i ? c_ld_i             : c_ld_q;
  assign prow        = start_i ? '0                 : prow_q;
  assign cw          = start_i ? '0                 : cw_q;
  assign phalf       = start_i ? 1'b0               : phalf_q;
  assign paddr       = start_i ? c_addr_i           : paddr_q;
  assign pdone       = start_i ? 1'b0               : pdone_q;
  assign rfull       = rows > RCW'(H);
  assign c_nwords_m1 = rfull ? CWW'((cols - RCW'(1)) >> 1) : CWW'((cols - RCW'(1)) >> 2);

  assign stable      = !bank_pend_i[bank];
  logic epi;
  assign produce_row = src_act && !epi && !chain && !pdone && stable && (!stg_v_q || wr_fire_i);
  assign ch_move     = !NO_CHAIN && ch_v_q && (!stg_v_q || wr_fire_i);
  assign ch_produce  = src_act && !epi && chain && !pdone && stable && (!ch_v_q || ch_move);
  assign ch_last     = (cw == c_nwords_m1);
  assign stg_load    = produce_row || ch_move;
  assign cols_gt_h   = cols > RCW'(H);
  assign split_row   = (K_DEPTH == 1) && !out_int8 && cols_gt_h;
  assign lanes32     = phalf ? cols[L2T-1:0] - L2T'(H) : (cols_gt_h ? L2T'(H) : cols[L2T-1:0]);
  assign last        = (RCW'(prow) + RCW'(1) == rows) && (phalf || !split_row);

  assign rd_bank_o   = bank;
  assign rd_chain_o  = src_act && chain;
  assign rd_rfull_o  = rfull;
  // rd_row_o / rd_cw_o: plain path or epilogue path (below)

  logic [T-1:0]    be_int8;
  logic [T*8-1:0]  row_int8;
  logic [W*8-1:0]  data32, data8, data, ch_data_n;
  logic [W-1:0]    be32, be8, be, ch_be_n;

  // Output-mode isolation: only the selected output path sees the bank values, so the other
  // path's shifters, clamps and lane muxes hold still. out_int8 / chain are constant for a drain.
  logic [T*32-1:0]   val8;
  logic [2*T*32-1:0] cval8;
  assign val8  = rd_val_i  & {(T*32){out_int8 && !chain && !epi}};
  assign cval8 = rd_cval_i & {(2*T*32){!epi && chain}};

  if (K_DEPTH == 1) begin : g_w32_d1
    logic [H*32-1:0] half_val;
    assign half_val = (phalf ? rd_val_i[H*32 +: H*32] : rd_val_i[0 +: H*32]) & {(H*32){!out_int8}};
    for (genvar l = 0; l < H; l++) begin : g_w32
      logic en;
      assign en                 = L2T'(l) < lanes32;
      assign be32[l*4 +: 4]     = {4{en}};
      assign data32[l*32 +: 32] = en ? half_val[l*32 +: 32] : 32'd0;
    end
  end else begin : g_w32_dd
    /* verilator lint_off UNUSEDSIGNAL */
    logic unused_lanes32;
    assign unused_lanes32 = ^lanes32;
    /* verilator lint_on UNUSEDSIGNAL */
    logic [T*32-1:0] full_val;
    assign full_val = rd_val_i & {(T*32){!out_int8}};
    always_comb begin
      be32   = '0;
      data32 = '0;
      for (int l = 0; l < T; l++) begin
        if (RCW'(l) < cols) begin
          be32[l*4 +: 4]     = 4'hF;
          data32[l*32 +: 32] = full_val[l*32 +: 32];
        end
      end
    end
  end

  for (genvar l = 0; l < T; l++) begin : g_w8
    logic signed [31:0] sh;
    logic [7:0]         q8;
    logic               en;
    assign sh                 = $signed(val8[l*32 +: 32]) >>> out_shift;
    assign q8                 = (sh[31:7] == {25{sh[31]}}) ? sh[7:0] : (sh[31] ? 8'h80 : 8'h7f);
    assign en                 = RCW'(l) < cols;
    assign be_int8[l]         = en;
    assign row_int8[l*8 +: 8] = en ? q8 : 8'd0;
  end

  if (K_DEPTH == 1) begin : g_cw8_d1
    for (genvar k = 0; k < 2 * T; k++) begin : g_cw8
      logic signed [31:0] sh;
      logic [7:0]         q8;
      logic [RCW-1:0]     rk;
      logic [L2T-1:0]     ck_half, ck;
      logic               col_ok, row_ok;
      assign sh      = $signed(cval8[k*32 +: 32]) >>> out_shift;
      assign q8      = (sh[31:7] == {25{sh[31]}}) ? sh[7:0] : (sh[31] ? 8'h80 : 8'h7f);
      assign rk      = rfull ? RCW'(k % T) : RCW'(k % H);
      if (T == 4) begin : g_ck4
        assign ck_half = L2T'(k / H);
      end else begin : g_ckt
        assign ck_half = {cw[CWW-2:0], 2'(k / H)};
      end
      assign ck      = rfull ? {cw, 1'(k / T)} : ck_half;
      assign col_ok  = RCW'(ck) < cols;
      assign row_ok  = rk < rows;
      assign ch_be_n[k]          = col_ok;
      assign ch_data_n[k*8 +: 8] = (col_ok && row_ok) ? q8 : 8'd0;
    end
  end else begin : g_no_cw8
    assign ch_be_n   = '0;
    assign ch_data_n = '0;
    /* verilator lint_off UNUSEDSIGNAL */
    logic unused_cval8;
    assign unused_cval8 = ^cval8;
    /* verilator lint_on UNUSEDSIGNAL */
  end

  always_comb begin
    data8 = '0;
    be8   = '0;
    for (int s = 0; s < 2 * K_DEPTH; s++) begin
      if (32'(paddr[L2W-1:L2T]) == s) begin
        data8[s*T*8 +: T*8] = row_int8;
        be8[s*T +: T]       = be_int8;
      end
    end
  end
  assign data  = out_int8 ? data8 : data32;
  assign be    = out_int8 ? be8   : be32;

  // ---------------------------------------------------------------- epilogue (MODE[9])
  // Built only with EPI_LANES > 0; the plain path sees it through these (all 0 without it).
  logic           epi_hold, erow_v, e_fire_last;    // the drain's latched MODE[9], a row staged, its last
  logic [31:0]    erow_addr;
  logic [W*8-1:0] edata;
  logic [W-1:0]   ebe;
  if (EPI_LANES > 0) begin : g_epi
    localparam int L   = EPI_LANES;
    localparam int G   = T / L;                        // groups per T-byte row (2*G per W-byte chain word)
    localparam int EGW = $clog2(2 * G);
    localparam int NS  = 4;                            // lane stages before the buffer (S1..S4)
    logic            epi_q, edone_q, erow_v_q, elast_q, rfull_q;
    logic [EGW-1:0]  eg_q;
    logic [L2T-1:0]  erow_q;
    logic [CWW-1:0]  wcw_q, pcw_s1_q;
    logic [31:0]     erow_addr_q;
    logic [W*8-1:0]  ebuf_q;
    logic            frz, e_enter, eg_last, erow_last;
    logic [EGW-1:0]  eg;
    logic [L2T-1:0]  erow;
    assign epi       = start_i ? epi_i : epi_q;
    assign eg        = start_i ? '0    : eg_q;
    assign erow      = start_i ? '0    : erow_q;
    assign frz       = erow_v_q && !wr_fire_i;
    assign e_enter   = src_act && epi && !(start_i ? 1'b0 : edone_q) && stable && par_valid_i && !frz;
    assign eg_last   = chain ? (32'(eg) == 2 * G - 1) : (32'(eg) == G - 1);
    assign erow_last = chain ? (erow[CWW-1:0] == c_nwords_m1) : (RCW'(erow) + RCW'(1) == rows);
    // T3.13: act_q pre-selects row 0 / bank when !act_q, keeping start_i (is_swap) off the array read mux.
    assign rd_row_o  = !act_q ? '0 : (chain ? '0 : (epi_q ? erow_q : prow_q));
    assign rd_cw_o   = !act_q ? '0 : (epi_q ? erow_q[CWW-1:0] : cw_q);

    // per-tensor values (EPI_OUT), latched at the drain's start like MODE[9] and MODE[10]
    logic [23:0]       eout_q;
    logic signed [7:0] zp, act_lo, act_hi;
    assign zp     = eout_q[7:0];
    assign act_lo = eout_q[15:8];
    assign act_hi = eout_q[23:16];

    logic            single_q, single;
    assign single = start_i ? single_i : single_q;
    logic [NS-1:0]      pv_q, prl_q, pfin_q;             // per stage: valid, word's last group, tile's last
    logic [NS*EGW-1:0]  pg_q;                            // per stage: group index

    // the lanes' inputs are held at zero outside the epilogue
    logic [T*32-1:0]   e_sum, e_car;
    logic [2*T*32-1:0] e_csum, e_ccar;
    assign e_sum  = rd_sum_i  & {(T*32){(epi_q || epi_i) && !chain}};
    assign e_car  = rd_car_i  & {(T*32){(epi_q || epi_i) && !chain}};
    assign e_csum = rd_csum_i & {(2*T*32){(epi_q || epi_i) && chain}};
    assign e_ccar = rd_ccar_i & {(2*T*32){(epi_q || epi_i) && chain}};
    logic [L*32-1:0] s1_xs_q, s1_xs_n;
    logic [L*5-1:0]  s1_left_q, s1_right_q, s1_left_n, s1_right_n;
    for (genvar l = 0; l < L; l++) begin : g_s1
      logic [L2T:0]   k_s1;
      logic [L2T-1:0] col_half, col_s1;
      logic [31:0]    acc_s1, car_s1;
      assign k_s1   = (L2T + 1)'(32'(eg) * L + l);
      if (T == 4) begin : g_es1_4
        assign col_half = k_s1[L2T : L2T-1];
      end else begin : g_es1_t
        assign col_half = {erow[CWW-2:0], k_s1[L2T : L2T-1]};
      end
      assign col_s1 = chain ? (rfull ? {erow[CWW-1:0], k_s1[L2T]} : col_half) : k_s1[L2T-1:0];
      assign acc_s1 = chain ? e_csum[32'(k_s1) * 32 +: 32] : e_sum[32'(k_s1[L2T-1:0]) * 32 +: 32];
      assign car_s1 = chain ? e_ccar[32'(k_s1) * 32 +: 32] : e_car[32'(k_s1[L2T-1:0]) * 32 +: 32];
      gml_requant_pre u_pre (
          .acc_i(acc_s1), .car_i(car_s1),
          .bias_i(par_bias_i[32'(col_s1) * 32 +: 32]),
          .shift_i(par_shift_i[32'(col_s1) * 8 +: 8]), .single_i(single), .xs_o(s1_xs_n[l*32 +: 32]),
          .left_o(s1_left_n[l*5 +: 5]), .right_o(s1_right_n[l*5 +: 5]));
    end

    logic [L*32-1:0] s2_hh_q, s2_ll_q, s2_hh_n, s2_ll_n;
    logic [L*33-1:0] s2_hl_q, s2_lh_q, s2_hl_n, s2_lh_n;
    logic [L*5-1:0]  s2_left_q, s2_right_q;
    logic [L-1:0]    s2_sat_q, s2_sat_n;
    for (genvar l = 0; l < L; l++) begin : g_s2
      logic [L2T:0]   k_s2;
      logic [L2T-1:0] col_half2, col_s2;
      logic [31:0]    m0;
      assign k_s2   = (L2T + 1)'(32'(pg_q[0 +: EGW]) * L + l);
      if (T == 4) begin : g_es2_4
        assign col_half2 = k_s2[L2T : L2T-1];
      end else begin : g_es2_t
        assign col_half2 = {pcw_s1_q[CWW-2:0], k_s2[L2T : L2T-1]};
      end
      assign col_s2 = chain_eff ? (rfull_q ? {pcw_s1_q, k_s2[L2T]} : col_half2) : k_s2[L2T-1:0];
      assign m0     = par_m0_i[32'(col_s2) * 32 +: 32];
      gml_requant_mul u_mul (
          .xs_i(s1_xs_q[l*32 +: 32]), .m0_i(m0), .hh_o(s2_hh_n[l*32 +: 32]),
          .hl_o(s2_hl_n[l*33 +: 33]), .lh_o(s2_lh_n[l*33 +: 33]), .ll_o(s2_ll_n[l*32 +: 32]));
      assign s2_sat_n[l] = (s1_xs_q[l*32 +: 32] == 32'h8000_0000) && (m0 == 32'h8000_0000);
    end

    logic [L*64-1:0] s3_x_q, s3_x_n;
    logic [L*5-1:0]  s3_left_q, s3_right_q;
    logic [L-1:0]    s3_sat_q;
    for (genvar l = 0; l < L; l++) begin : g_s3
      gml_requant_sum u_sum (
          .hh_i(s2_hh_q[l*32 +: 32]), .hl_i(s2_hl_q[l*33 +: 33]), .lh_i(s2_lh_q[l*33 +: 33]),
          .ll_i(s2_ll_q[l*32 +: 32]), .single_i(single_q), .left_i(s2_left_q[l*5 +: 5]),
          .right_i(s2_right_q[l*5 +: 5]), .x_o(s3_x_n[l*64 +: 64]));
    end

    logic [L*11-1:0] s4_sh_q, s4_sh_n;
    logic [L-1:0]    s4_up_q, s4_up_n;
    for (genvar l = 0; l < L; l++) begin : g_s4
      gml_requant_post u_post (
          .x_i(s3_x_q[l*64 +: 64]), .sat_i(s3_sat_q[l]), .single_i(single_q), .left_i(s3_left_q[l*5 +: 5]),
          .right_i(s3_right_q[l*5 +: 5]), .sh_o(s4_sh_n[l*11 +: 11]), .up_o(s4_up_n[l]));
    end

    logic [L*8-1:0] b_q8;
    for (genvar l = 0; l < L; l++) begin : g_out
      gml_requant_out u_out (
          .sh_i(s4_sh_q[l*11 +: 11]), .up_i(s4_up_q[l]), .zp_i(zp), .act_lo_i(act_lo), .act_hi_i(act_hi),
          .q_o(b_q8[l*8 +: 8]));
    end

    logic gclk_e1, gclk_e2, gclk_e3, gclk_e4, gclk_eb;
    gml_cg #(.EN(CLK_GATE)) u_cg_e1 (.clk_i, .en_i(e_enter), .test_en_i, .gclk_o(gclk_e1));
    always_ff @(posedge gclk_e1) begin
      if (e_enter || CLK_GATE) begin
        s1_xs_q     <= s1_xs_n;
        s1_left_q   <= s1_left_n;
        s1_right_q  <= s1_right_n;
      end
    end
    gml_cg #(.EN(CLK_GATE)) u_cg_e2 (.clk_i, .en_i(pv_q[0] && !frz), .test_en_i, .gclk_o(gclk_e2));
    always_ff @(posedge gclk_e2) begin
      if ((pv_q[0] && !frz) || CLK_GATE) begin
        s2_hh_q     <= s2_hh_n;
        s2_hl_q     <= s2_hl_n;
        s2_lh_q     <= s2_lh_n;
        s2_ll_q     <= s2_ll_n;
        s2_sat_q    <= s2_sat_n;
        s2_left_q   <= s1_left_q;
        s2_right_q  <= s1_right_q;
      end
    end
    gml_cg #(.EN(CLK_GATE)) u_cg_e3 (.clk_i, .en_i(pv_q[1] && !frz), .test_en_i, .gclk_o(gclk_e3));
    always_ff @(posedge gclk_e3) begin
      if ((pv_q[1] && !frz) || CLK_GATE) begin
        s3_x_q      <= s3_x_n;
        s3_sat_q    <= s2_sat_q;
        s3_left_q   <= s2_left_q;
        s3_right_q  <= s2_right_q;
      end
    end
    gml_cg #(.EN(CLK_GATE)) u_cg_e4 (.clk_i, .en_i(pv_q[2] && !frz), .test_en_i, .gclk_o(gclk_e4));
    always_ff @(posedge gclk_e4) begin
      if ((pv_q[2] && !frz) || CLK_GATE) begin
        s4_sh_q <= s4_sh_n;
        s4_up_q <= s4_up_n;
      end
    end
    gml_cg #(.EN(CLK_GATE)) u_cg_eb (.clk_i, .en_i(pv_q[3] && !frz), .test_en_i, .gclk_o(gclk_eb));
    always_ff @(posedge gclk_eb) begin
      if ((pv_q[3] && !frz) || CLK_GATE) begin
        for (int g = 0; g < 2 * G; g++)
          if (32'(pg_q[3*EGW +: EGW]) == g) ebuf_q[g * L * 8 +: L * 8] <= b_q8;
      end
    end

    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        epi_q <= 1'b0; edone_q <= 1'b0; pv_q <= '0; prl_q <= '0; pfin_q <= '0; pg_q <= '0;
        erow_v_q <= 1'b0; elast_q <= 1'b0; rfull_q <= 1'b0;
        eg_q <= '0; erow_q <= '0; wcw_q <= '0; pcw_s1_q <= '0; erow_addr_q <= '0;
      end else if (clear_i) begin
        edone_q <= 1'b0; pv_q <= '0; erow_v_q <= 1'b0; elast_q <= 1'b0;
      end else begin
        if (start_i) begin
          epi_q       <= epi_i;
          rfull_q     <= rows_i[RCW-1:0] > RCW'(H);
          edone_q     <= 1'b0;
          eg_q        <= '0;
          erow_q      <= '0;
          wcw_q       <= '0;
          erow_addr_q <= c_addr_i;
        end else if (wr_fire_i && erow_v_q) begin
          erow_addr_q <= erow_addr_q + (chain_eff ? 32'(W) : c_ld_q);
          wcw_q       <= wcw_q + CWW'(1);
        end
        if (e_enter) begin
          pcw_s1_q <= erow[CWW-1:0];
          if (!eg_last) eg_q <= eg + EGW'(1);
          else begin
            eg_q <= '0;
            if (erow_last) edone_q <= 1'b1;
            else erow_q <= erow + L2T'(1);
          end
        end
        if (!frz) begin
          pv_q   <= {pv_q[NS-2:0], e_enter};
          prl_q  <= {prl_q[NS-2:0], e_enter && eg_last};
          pfin_q <= {pfin_q[NS-2:0], e_enter && eg_last && erow_last};
          pg_q   <= {pg_q[(NS-1)*EGW-1:0], eg};
        end
        if (pv_q[NS-1] && !frz && prl_q[NS-1]) begin
          erow_v_q <= 1'b1;
          elast_q  <= pfin_q[NS-1];
        end else if (wr_fire_i) begin
          erow_v_q <= 1'b0;
        end
      end
    end
    assign e_fire_last = wr_fire_i && erow_v_q && elast_q;

    // the epilogue's write word: one T-byte row, or in MODE[12] one W-byte column group
    logic [T-1:0]   ebe_row;
    logic [W*8-1:0] edata_row, edata_chain;
    logic [W-1:0]   ebe_row_w, ebe_chain;
    for (genvar l = 0; l < T; l++) begin : g_ebe
      assign ebe_row[l] = RCW'(l) < cols_q;
    end
    always_comb begin
      edata_row = '0;
      ebe_row_w = '0;
      for (int s = 0; s < 2 * K_DEPTH; s++) begin
        if (32'(erow_addr_q[L2W-1:L2T]) == s) begin
          edata_row[s*T*8 +: T*8] = ebuf_q[0 +: T*8];
          ebe_row_w[s*T +: T]     = ebe_row;
        end
      end
    end
    if (K_DEPTH == 1) begin : g_echain_d1
      for (genvar k = 0; k < 2 * T; k++) begin : g_echain
        logic [RCW-1:0] rk;
        logic [L2T-1:0] ck_half, ck;
        logic           col_ok, row_ok;
        assign rk = rfull_q ? RCW'(k % T) : RCW'(k % H);
        if (T == 4) begin : g_eck4
          assign ck_half = L2T'(k / H);
        end else begin : g_eckt
          assign ck_half = {wcw_q[CWW-2:0], 2'(k / H)};
        end
        assign ck     = rfull_q ? {wcw_q, 1'(k / T)} : ck_half;
        assign col_ok = RCW'(ck) < cols_q;
        assign row_ok = rk < rows_q;
        assign ebe_chain[k]            = col_ok;
        assign edata_chain[k*8 +: 8]   = (col_ok && row_ok) ? ebuf_q[k*8 +: 8] : 8'd0;
      end
    end else begin : g_no_echain
      assign ebe_chain   = '0;
      assign edata_chain = '0;
      /* verilator lint_off UNUSEDSIGNAL */
      logic unused_ech;
      assign unused_ech = ^{wcw_q, rfull_q, rows_q, ebuf_q[W*8-1 : T*8]};
      /* verilator lint_on UNUSEDSIGNAL */
    end
    assign edata = chain_eff ? edata_chain : edata_row;
    assign ebe   = chain_eff ? ebe_chain   : ebe_row_w;
    assign epi_hold  = epi_q;
    assign erow_v    = erow_v_q;
    assign erow_addr = erow_addr_q;
    always_ff @(posedge clk_i) begin
      if (start_i) begin
        single_q <= single_i;
        eout_q   <= epi_out_i;
      end
    end
`ifdef GML_FORMAL_EPI_LEMMA
    assign f_epi_wait_o = act_q && epi_q && !edone_q && (pv_q == '0) && !erow_v_q && !stg_v_q;
    always_comb begin
      if (rst_ni) begin
        if (!act_q) begin
          assert (!stg_v_q && !ch_v_q && !erow_v_q && pv_q == '0);
        end else if (!epi_q) begin
          assert (!erow_v_q && pv_q == '0 && !(stg_v_q && stg_last_q && !pdone_q));
        end else begin
          assert (!stg_v_q && !ch_v_q);
          if (pv_q[0] && pfin_q[0]) assert (prl_q[0] && edone_q);
          if (pv_q[1] && pfin_q[1]) assert (prl_q[1] && edone_q && !pv_q[0]);
          if (pv_q[2] && pfin_q[2]) assert (prl_q[2] && edone_q && pv_q[1:0] == '0);
          if (pv_q[3] && pfin_q[3]) assert (prl_q[3] && edone_q && pv_q[2:0] == '0);
          if (erow_v_q && elast_q) assert (edone_q && pv_q == '0);
        end
      end
    end
`endif
  end else begin : g_no_epi                      // MODE[9] is reserved (gml_frontend)
    assign epi         = 1'b0;
    assign rd_row_o    = (!act_q || chain) ? '0 : prow_q;
    assign rd_cw_o     = !act_q ? '0 : cw_q;
    assign epi_hold    = 1'b0;
    assign erow_v      = 1'b0;
    assign e_fire_last = 1'b0;
    assign erow_addr   = '0;
    assign edata       = '0;
    assign ebe         = '0;
`ifdef GML_FORMAL_EPI_LEMMA
    assign f_epi_wait_o = 1'b0;
`endif
    /* verilator lint_off UNUSEDSIGNAL */
    logic unused_epi;
    assign unused_epi = ^{epi_i, single_i, par_valid_i, par_bias_i, par_m0_i, par_shift_i, epi_out_i,
                          rd_sum_i, rd_car_i, rd_csum_i, rd_ccar_i};
    /* verilator lint_on UNUSEDSIGNAL */
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      act_q <= 1'b0; bank_q <= 1'b0; pdone_q <= 1'b0; phalf_q <= 1'b0; int8_q <= 1'b0; chain_q <= 1'b0;
      rows_q <= '0; cols_q <= '0; prow_q <= '0; cw_q <= '0;
      ch_v_q <= 1'b0; ch_last_q <= 1'b0; stg_v_q <= 1'b0; stg_last_q <= 1'b0;
    end else if (clear_i) begin
      act_q <= 1'b0; pdone_q <= 1'b0; ch_v_q <= 1'b0; ch_last_q <= 1'b0; stg_v_q <= 1'b0; stg_last_q <= 1'b0;
    end else begin
      if (start_i) begin
        act_q   <= 1'b1;
        bank_q  <= start_bank_i;
        int8_q  <= out_int8_i;
        chain_q <= chain_i;
        rows_q  <= rows_i[RCW-1:0];
        cols_q  <= cols_i[RCW-1:0];
        prow_q  <= '0;
        cw_q    <= '0;
        phalf_q <= 1'b0;
        pdone_q <= 1'b0;
        ch_v_q  <= 1'b0;
      end
      if (ch_produce) begin
        ch_v_q    <= 1'b1;
        ch_last_q <= ch_last;
        if (ch_last) pdone_q <= 1'b1;
        else cw_q <= cw + CWW'(1);
      end else if (ch_move) begin
        ch_v_q <= 1'b0;
      end
      if (stg_load) begin
        stg_v_q    <= 1'b1;
        stg_last_q <= ch_move ? ch_last_q : last;
        if (produce_row) begin
          if (last) pdone_q <= 1'b1;
          else if (!phalf && split_row) phalf_q <= 1'b1;
          else begin
            phalf_q <= 1'b0;
            prow_q  <= prow + L2T'(1);
          end
        end
      end else if (wr_fire_i) begin
        stg_v_q <= 1'b0;
      end
      if ((wr_fire_i && stg_last_q && stg_v_q) || e_fire_last) act_q <= 1'b0;
    end
  end

  always_ff @(posedge clk_i) begin
    if (start_i) begin
      c_ld_q   <= c_ld_i;
      shift_q  <= out_shift_i;
      paddr_q  <= c_addr_i;
    end
    if (ch_produce && !ch_last) paddr_q <= paddr + 32'(W);
    else if (produce_row) begin
      if (!last && (phalf || !split_row)) paddr_q <= paddr + c_ld;
      else paddr_q <= paddr;
    end
  end

  // MODE[12] wide snapshot stage (gated on ch_produce)
  logic gclk_ch;
  gml_cg #(.EN(CLK_GATE)) u_cg_ch (.clk_i, .en_i(ch_produce), .test_en_i, .gclk_o(gclk_ch));
  always_ff @(posedge gclk_ch) begin
    if (ch_produce || CLK_GATE) begin
      ch_addr_q <= paddr;
      ch_be_q   <= ch_be_n;
      ch_data_q <= ch_data_n;
    end
  end

  // staged word: written when a word is produced (or moved from ch_*_q), read only while stg_v_q
  logic gclk_stg;
  gml_cg #(.EN(CLK_GATE)) u_cg_stg (.clk_i, .en_i(stg_load), .test_en_i, .gclk_o(gclk_stg));
  localparam logic [31:0] INT8_SLOT_MASK = 32'((2 * K_DEPTH - 1) * T);
  always_ff @(posedge gclk_stg) begin
    if (stg_load || CLK_GATE) begin
      stg_addr_q <= ch_move ? ch_addr_q : ((paddr & ~(out_int8 ? INT8_SLOT_MASK : 32'd0)) + (phalf ? 32'(W) : 32'd0));
      stg_be_q   <= ch_move ? ch_be_q   : be;
      stg_data_q <= ch_move ? ch_data_q : data;
    end
  end

  assign wr_valid_o       = stg_v_q || erow_v;
  assign wr_addr_o        = erow_v ? (erow_addr & ~(chain_eff ? 32'd0 : INT8_SLOT_MASK)) : stg_v_q ? stg_addr_q : 32'd0;
  assign wr_be_o          = erow_v ? ebe : stg_v_q ? stg_be_q : '0;
  // The data holds the last staged word between writes (it is valid only with wr_req, spec 6.3),
  // so the W-byte bus and the SRAM's data inputs do not swing to zero and back between writes.
  assign wr_data_o        = epi_hold ? edata : stg_data_q;
  assign clear_bank_o     = (wr_fire_i && stg_v_q && stg_last_q) || e_fire_last;
  assign clear_bank_sel_o = bank_q;
  assign active_o         = act_q;
  assign active_next_o    = src_act && !((wr_fire_i && stg_v_q && stg_last_q) || e_fire_last);
  assign align_err_o      = start_i && (c_base_err_i || ((!chain_i || NO_CHAIN) && (c_ld_i[L2W-1:0] != '0)));

endmodule
