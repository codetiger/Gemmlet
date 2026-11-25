// SPDX-FileCopyrightText: 2026 Harishankar Narayanan
// SPDX-License-Identifier: Apache-2.0 WITH SHL-2.1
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
    parameter int T = 8,
    parameter bit CLK_GATE = 1'b1,      // clock gate on the staging register (gml_cg)
    parameter int EPI_LANES = 0,        // epilogue values requantized per cycle (0 = none, else divides T)
    localparam int H   = T / 2,
    localparam int W   = 2 * T,             // port width in bytes
    localparam int L2T = $clog2(T)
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
    // epilogue (MODE[9]): this tile column's parameters and the per-tensor values
    input  logic            epi_i,
    input  logic            single_i,        // MODE[10]: single rounding (TFLITE_SINGLE_ROUNDING)
    input  logic            par_valid_i,
    input  logic [T*32-1:0] par_bias_i,
    input  logic [T*32-1:0] par_m0_i,
    input  logic [T*8-1:0]  par_shift_i,
    input  logic [23:0]     epi_out_i,       // {act_max, act_min, zp_out}
    // accumulate pipeline status
    input  logic            prod_valid_i,
    input  logic            prod_bank_i,
    // bank read port (gml_mac_array)
    output logic            rd_bank_o,
    output logic [L2T-1:0]  rd_row_o,
    input  logic [T*32-1:0] rd_val_i,
    input  logic [T*32-1:0] rd_sum_i,        // the row as (sum, carry): the epilogue lanes add
    input  logic [T*32-1:0] rd_car_i,        // the carry in gml_requant_pre (carry-save form)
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
  /* verilator lint_off UNUSEDSIGNAL */
  logic unused_rc_hi;
  assign unused_rc_hi = ^{rows_i[7:L2T], cols_i[7:RCW]};
  /* verilator lint_on UNUSEDSIGNAL */

  // drain state
  logic           act_q, bank_q, pdone_q, phalf_q, int8_q;
  logic [4:0]     shift_q;
  logic [L2T-1:0] rows_q, prow_q;
  logic [RCW-1:0] cols_q;
  logic [31:0]    c_ld_q, paddr_q;
  // staging register
  logic           stg_v_q, stg_last_q;
  logic [31:0]    stg_addr_q;
  logic [W-1:0]   stg_be_q;
  logic [W*8-1:0] stg_data_q;

  // current drain parameters (a drain starting this cycle may produce its first word at once)
  logic           bank, pdone, phalf, out_int8, src_act, stable, produce, last, cols_gt_h, split_row;
  logic [4:0]     out_shift;
  logic [L2T-1:0] rows, prow, lanes32;
  logic [RCW-1:0] cols;
  logic [31:0]    c_ld, paddr;
  assign src_act   = act_q || start_i;
  assign bank      = start_i ? start_bank_i       : bank_q;
  assign out_int8  = start_i ? out_int8_i         : int8_q;
  assign out_shift = start_i ? out_shift_i        : shift_q;
  assign rows      = start_i ? rows_i[L2T-1:0]    : rows_q;
  assign cols      = start_i ? cols_i[RCW-1:0]    : cols_q;
  assign c_ld      = start_i ? c_ld_i             : c_ld_q;
  assign prow      = start_i ? '0                 : prow_q;
  assign phalf     = start_i ? 1'b0               : phalf_q;
  assign paddr     = start_i ? c_addr_i           : paddr_q;
  assign pdone     = start_i ? 1'b0               : pdone_q;

  assign stable    = !(prod_valid_i && prod_bank_i == bank);
  logic epi;
  assign produce   = src_act && !epi && !pdone && stable && (!stg_v_q || wr_fire_i);
  assign cols_gt_h = cols > RCW'(H);
  assign split_row = !out_int8 && cols_gt_h;
  assign lanes32   = phalf ? cols[L2T-1:0] - L2T'(H) : (cols_gt_h ? L2T'(H) : cols[L2T-1:0]);
  assign last      = (prow == rows - L2T'(1)) && (phalf || !split_row);

  assign rd_bank_o = bank;
  // rd_row_o: the plain path's row, or the row whose group enters the epilogue lanes (below)

  logic [H*32-1:0] half_val;
  logic [T*8-1:0]  row_int8;
  logic [T-1:0]    be_int8;
  logic [W*8-1:0]  data32, data8, data;
  logic [W-1:0]    be32, be8, be;

  // Output-mode isolation: only the selected output path sees the bank values, so the other
  // path's shifters, clamps and lane muxes hold still. out_int8 is constant for a run, so the
  // gating adds no transitions, and `data` below selects the same path as before.
  logic [T*32-1:0] val8;
  assign val8     = rd_val_i & {(T*32){out_int8}};
  assign half_val = (phalf ? rd_val_i[H*32 +: H*32] : rd_val_i[0 +: H*32]) & {(H*32){!out_int8}};

  for (genvar l = 0; l < H; l++) begin : g_w32
    logic en;
    assign en                 = L2T'(l) < lanes32;
    assign be32[l*4 +: 4]     = {4{en}};
    assign data32[l*32 +: 32] = en ? half_val[l*32 +: 32] : 32'd0;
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

  assign data8 = paddr[L2T] ? {row_int8, {(T*8){1'b0}}} : {{(T*8){1'b0}}, row_int8};
  assign be8   = paddr[L2T] ? {be_int8,  {T{1'b0}}}     : {{T{1'b0}},     be_int8};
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
    localparam int G   = T / L;                        // groups per row
    localparam int GW  = (G > 1) ? $clog2(G) : 1;
    localparam int NS  = 4;                            // lane stages before the row buffer (S1..S4)
    logic          epi_q, edone_q, erow_v_q, elast_q;
    logic [GW-1:0] eg_q;
    logic [L2T-1:0] erow_q;
    logic [31:0]   erow_addr_q;
    logic [T*8-1:0] ebuf_q;
    logic          frz, e_enter, eg_last, erow_last;
    logic [GW-1:0] eg;
    logic [L2T-1:0] erow;
    assign epi       = start_i ? epi_i : epi_q;
    assign eg        = start_i ? '0 : eg_q;
    assign erow      = start_i ? '0 : erow_q;
    assign frz       = erow_v_q && !wr_fire_i;
    assign e_enter   = src_act && epi && !(start_i ? 1'b0 : edone_q) && stable && par_valid_i && !frz;
    assign eg_last   = (32'(eg) == G - 1);
    assign erow_last = (erow == rows - L2T'(1));
    assign rd_row_o  = epi ? erow : prow;

    // per-tensor values (EPI_OUT), latched at the drain's start like MODE[9] and MODE[10]
    logic [23:0]       eout_q;
    logic signed [7:0] zp, act_lo, act_hi;
    assign zp     = eout_q[7:0];
    assign act_lo = eout_q[15:8];
    assign act_hi = eout_q[23:16];

    // Lane pipeline: a group of L values (columns eg*L + l) enters S1 and moves one stage per cycle
    // into the row buffer; every stage holds while a finished row waits for gnt (frz), so the lanes
    // behave as a fixed delay of NS + 1 cycles (model: Params.epi_latency). The rounding form
    // (MODE[10]) is latched at the drain's start and travels with the group.
    //   S1: + bias, << left (double rounding)                 gml_requant_pre
    //   S2: the four 16 x 17 partial products of xs * M0      gml_requant_mul
    //   S3: their sum + the rounding term (64-bit)            gml_requant_sum
    //   S4: high multiply / single-rounding shift, round bit  gml_requant_post
    //   row buffer: + round bit, + zero point, clamp          gml_requant_out
    logic            single_q, single;
    assign single = start_i ? single_i : single_q;
    logic [NS-1:0]      pv_q, prl_q, pfin_q;             // per stage: valid, row's last group, tile's last
    logic [NS*GW-1:0]   pg_q;                            // per stage: group index

    // the lanes' inputs are held at zero outside the epilogue (a plain drain's rows would toggle
    // their adders and shifters); epi_i is MODE[9] (a register), epi_q the running drain's form
    logic [T*32-1:0] e_sum, e_car;
    assign e_sum = rd_sum_i & {(T*32){epi_q || epi_i}};
    assign e_car = rd_car_i & {(T*32){epi_q || epi_i}};
    logic [L*32-1:0] s1_xs_q, s1_xs_n;
    logic [L*5-1:0]  s1_left_q, s1_right_q, s1_left_n, s1_right_n;
    for (genvar l = 0; l < L; l++) begin : g_s1
      gml_requant_pre u_pre (
          .acc_i(e_sum[(32'(eg) * L + l) * 32 +: 32]),
          .car_i(e_car[(32'(eg) * L + l) * 32 +: 32]), .bias_i(par_bias_i[(32'(eg) * L + l) * 32 +: 32]),
          .shift_i(par_shift_i[(32'(eg) * L + l) * 8 +: 8]), .single_i(single), .xs_o(s1_xs_n[l*32 +: 32]),
          .left_o(s1_left_n[l*5 +: 5]), .right_o(s1_right_n[l*5 +: 5]));
    end

    logic [L*32-1:0] s2_hh_q, s2_ll_q, s2_hh_n, s2_ll_n;
    logic [L*33-1:0] s2_hl_q, s2_lh_q, s2_hl_n, s2_lh_n;
    logic [L*5-1:0]  s2_left_q, s2_right_q;
    logic [L-1:0]    s2_sat_q, s2_sat_n;
    // M0 comes straight from the parameter table by the group's index (pg_q[0]: the group in S1):
    // the table holds still for the whole drain (a new SWAP_C waits for its last write)
    for (genvar l = 0; l < L; l++) begin : g_s2
      logic [31:0] m0;
      assign m0 = par_m0_i[(32'(pg_q[0 +: GW]) * L + l) * 32 +: 32];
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
        for (int g = 0; g < G; g++)
          if (32'(pg_q[3*GW +: GW]) == g) ebuf_q[g * L * 8 +: L * 8] <= b_q8;
      end
    end

    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        epi_q <= 1'b0; edone_q <= 1'b0; pv_q <= '0; prl_q <= '0; pfin_q <= '0; pg_q <= '0;
        erow_v_q <= 1'b0; elast_q <= 1'b0; eg_q <= '0; erow_q <= '0; erow_addr_q <= '0;
      end else if (clear_i) begin
        edone_q <= 1'b0; pv_q <= '0; erow_v_q <= 1'b0; elast_q <= 1'b0;
      end else begin
        if (start_i) begin
          epi_q       <= epi_i;
          edone_q     <= 1'b0;
          eg_q        <= '0;
          erow_q      <= '0;
          erow_addr_q <= c_addr_i;
        end else if (wr_fire_i && erow_v_q) begin
          erow_addr_q <= erow_addr_q + c_ld_q;           // rows are written in order
        end
        if (e_enter) begin
          if (!eg_last) eg_q <= eg + GW'(1);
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
          pg_q   <= {pg_q[(NS-1)*GW-1:0], eg};
        end
        // a finished row is staged when its last group lands; written when granted
        if (pv_q[NS-1] && !frz && prl_q[NS-1]) begin
          erow_v_q <= 1'b1;
          elast_q  <= pfin_q[NS-1];
        end else if (wr_fire_i) begin
          erow_v_q <= 1'b0;
        end
      end
    end
    assign e_fire_last = wr_fire_i && erow_v_q && elast_q;

    // the epilogue's write word: one T-byte row, in the half of the word its address selects
    logic [T-1:0]   ebe_row;
    for (genvar l = 0; l < T; l++) begin : g_ebe
      assign ebe_row[l] = RCW'(l) < cols_q;
    end
    assign edata = erow_addr_q[L2T] ? {ebuf_q, {(T*8){1'b0}}} : {{(T*8){1'b0}}, ebuf_q};
    assign ebe   = erow_addr_q[L2T] ? {ebe_row, {T{1'b0}}}    : {{T{1'b0}},    ebe_row};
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
          assert (!stg_v_q && !erow_v_q && pv_q == '0);
        end else if (!epi_q) begin
          assert (!erow_v_q && pv_q == '0 && !(stg_v_q && stg_last_q && !pdone_q));
        end else begin
          assert (!stg_v_q);
          if (pfin_q[0]) assert (pv_q[0] && prl_q[0] && edone_q);
          if (pfin_q[1]) assert (pv_q[1] && prl_q[1] && edone_q && !pv_q[0]);
          if (pfin_q[2]) assert (pv_q[2] && prl_q[2] && edone_q && pv_q[1:0] == '0);
          if (pfin_q[3]) assert (pv_q[3] && prl_q[3] && edone_q && pv_q[2:0] == '0);
          if (erow_v_q && elast_q) assert (edone_q && pv_q == '0);
        end
      end
    end
`endif
  end else begin : g_no_epi                      // MODE[9] is reserved (gml_frontend)
    assign epi         = 1'b0;
    assign rd_row_o    = prow;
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
                          rd_sum_i, rd_car_i};
    /* verilator lint_on UNUSEDSIGNAL */
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      act_q <= 1'b0; bank_q <= 1'b0; pdone_q <= 1'b0; phalf_q <= 1'b0; int8_q <= 1'b0;
      rows_q <= '0; cols_q <= '0; prow_q <= '0;
      stg_v_q <= 1'b0; stg_last_q <= 1'b0;
    end else if (clear_i) begin
      act_q <= 1'b0; pdone_q <= 1'b0; stg_v_q <= 1'b0; stg_last_q <= 1'b0;
    end else begin
      if (start_i) begin
        act_q  <= 1'b1;
        bank_q <= start_bank_i;
        int8_q <= out_int8_i;
        rows_q <= rows_i[L2T-1:0];
        cols_q <= cols_i[RCW-1:0];
      end
      if (start_i || produce) begin
        prow_q  <= prow;
        phalf_q <= phalf;
        pdone_q <= pdone;
      end
      if (produce) begin
        stg_v_q    <= 1'b1;
        stg_last_q <= last;
        if (last) pdone_q <= 1'b1;
        else if (!phalf && split_row) phalf_q <= 1'b1;
        else begin
          phalf_q <= 1'b0;
          prow_q  <= prow + L2T'(1);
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
    end
    if (start_i || produce) paddr_q <= paddr;
    if (produce && !last && (phalf || !split_row)) paddr_q <= paddr + c_ld;
  end

  // staged word: written when a word is produced, read only while stg_v_q
  logic gclk_stg;
  gml_cg #(.EN(CLK_GATE)) u_cg_stg (.clk_i, .en_i(produce), .test_en_i, .gclk_o(gclk_stg));
  always_ff @(posedge gclk_stg) begin
    if (produce || CLK_GATE) begin
      stg_addr_q <= (paddr & ~(out_int8 ? 32'(T) : 32'd0)) + (phalf ? 32'(W) : 32'd0);
      stg_be_q   <= be;
      stg_data_q <= data;
    end
  end

  assign wr_valid_o       = stg_v_q || erow_v;
  assign wr_addr_o        = erow_v ? (erow_addr & ~32'(T)) : stg_v_q ? stg_addr_q : 32'd0;
  assign wr_be_o          = erow_v ? ebe : stg_v_q ? stg_be_q : '0;
  // The data holds the last staged word between writes (it is valid only with wr_req, spec 6.3),
  // so the W-byte bus and the SRAM's data inputs do not swing to zero and back between writes.
  assign wr_data_o        = epi_hold ? edata : stg_data_q;
  assign clear_bank_o     = (wr_fire_i && stg_v_q && stg_last_q) || e_fire_last;
  assign clear_bank_sel_o = bank_q;
  assign active_o         = act_q;
  assign active_next_o    = src_act && !((wr_fire_i && stg_v_q && stg_last_q) || e_fire_last);
  assign align_err_o      = start_i && (c_base_err_i || (c_ld_i[L2T:0] != '0));

endmodule
