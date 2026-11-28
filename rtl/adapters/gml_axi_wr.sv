// SPDX-FileCopyrightText: 2026 Harishankar Narayanan
// SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
//
// gml_axi_mem write channel (spec 6.3): the core's W-byte write port as AXI4 writes on the
// internal wide (W*8-bit) AXI interface; wr_done_o pulses once per completed core write, in order.
// WR_BURST_BEATS = 1: one single-beat INCR write per drain write, at most MAX_OUT in flight.
// WR_BURST_BEATS > 1: coalesced INCR bursts of up to WR_BURST_BEATS consecutive W-byte words,
// never crossing a 4 KiB boundary, flushed on a non-contiguous address, flush_i, or idle.
// WR_IDS > 0: AWID in LINES .. LINES + WR_IDS - 1, at most one transaction per ID.
module gml_axi_wr #(
    parameter int W              = 16,
    parameter int MEM_ADDR_W     = 32,
    parameter int MAX_OUT        = 16,
    parameter int WR_BURST_BEATS = 1,
    parameter int ID_W           = 1,
    parameter int LINES          = 4,
    parameter int WR_IDS         = 0,
    localparam int VB = W * 8,
    localparam int TW = $clog2(MAX_OUT + 1)
) (
    input  logic                  clk_i,
    input  logic                  rst_ni,
    input  logic                  flush_i,       // close the burst being coalesced (WR_BURST_BEATS > 1)
    // core write port
    input  logic                  wr_req_i,
    input  logic [MEM_ADDR_W-1:0] wr_addr_i,
    input  logic [W-1:0]          wr_be_i,
    input  logic [VB-1:0]         wr_wdata_i,
    output logic                  wr_gnt_o,
    output logic                  wr_done_o,
    output logic                  err_o,         // an error response to one of the core's writes
    output logic                  pend_o,        // a write held or in flight
    // AXI4 AW, W and B (W*8 bits)
    output logic [ID_W-1:0]       m_awid_o,
    output logic [MEM_ADDR_W-1:0] m_awaddr_o,
    output logic [7:0]            m_awlen_o,
    output logic                  m_awvalid_o,
    input  logic                  m_awready_i,
    output logic [VB-1:0]         m_wdata_o,
    output logic [W-1:0]          m_wstrb_o,
    output logic                  m_wlast_o,
    output logic                  m_wvalid_o,
    input  logic                  m_wready_i,
    input  logic [ID_W-1:0]       m_bid_i,
    input  logic [1:0]            m_bresp_i,
    input  logic                  m_bvalid_i
);
  if (WR_IDS == 0) begin : g_one_id
    assign m_awid_o = '0;
    /* verilator lint_off UNUSEDSIGNAL */
    logic unused_bid;
    assign unused_bid = ^m_bid_i;
    /* verilator lint_on UNUSEDSIGNAL */
  end
  if (WR_BURST_BEATS == 1) begin : g_unused_flush
    /* verilator lint_off UNUSEDSIGNAL */
    logic unused_flush;
    assign unused_flush = flush_i;
    /* verilator lint_on UNUSEDSIGNAL */
  end
  /* verilator lint_off UNUSEDSIGNAL */
  logic unused_b;
  assign unused_b = m_bresp_i[0];
  /* verilator lint_on UNUSEDSIGNAL */

if (WR_BURST_BEATS == 1) begin : g_wr_single
  // AW and W are separate handshakes; wr_gnt when both are done for the core's request.
  logic                  aw_ok_q, w_ok_q, wv_q, w_orph_q;
  logic [MEM_ADDR_W-1:0] w_addr_q, cur_addr;
  logic [W-1:0]          w_be_q, cur_be;
  logic [VB-1:0]         w_data_q, cur_data;
  logic                  wt_full, aw_fire, w_fire, wr_take, wr_all, cur_v, w_err, wt_any;

  assign cur_v     = wv_q || (wr_req_i && !wt_full);
  assign cur_addr  = wv_q ? w_addr_q : wr_addr_i;
  assign cur_be    = wv_q ? w_be_q   : wr_be_i;
  assign cur_data  = wv_q ? w_data_q : wr_wdata_i;
  assign m_awlen_o   = 8'd0;
  assign m_awvalid_o = cur_v && !aw_ok_q;
  assign m_wvalid_o  = cur_v && !w_ok_q;
  assign m_awaddr_o  = cur_addr;
  assign m_wdata_o   = cur_data;
  assign m_wstrb_o   = cur_be;
  assign m_wlast_o   = 1'b1;
  assign aw_fire   = m_awvalid_o && m_awready_i;
  assign w_fire    = m_wvalid_o  && m_wready_i;
  assign wr_all    = cur_v && (aw_ok_q || m_awready_i) && (w_ok_q || m_wready_i);
  assign wr_take   = wr_req_i && !wt_full && (!wv_q || !w_orph_q);
  assign wr_gnt_o  = wr_take && wr_all;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      aw_ok_q <= 1'b0; w_ok_q <= 1'b0; wv_q <= 1'b0; w_orph_q <= 1'b0;
      w_addr_q <= '0; w_be_q <= '0; w_data_q <= '0;
    end else if (wr_all) begin
      aw_ok_q <= 1'b0; w_ok_q <= 1'b0; wv_q <= 1'b0; w_orph_q <= 1'b0;
    end else if (cur_v) begin
      aw_ok_q  <= aw_ok_q || aw_fire;
      w_ok_q   <= w_ok_q || w_fire;
      wv_q     <= 1'b1;
      w_addr_q <= cur_addr; w_be_q <= cur_be; w_data_q <= cur_data;
      w_orph_q <= w_orph_q || !wr_req_i;
    end
  end

  logic w_tag;
  assign w_tag = !(wv_q && (w_orph_q || !wr_req_i));
  if (WR_IDS == 0) begin : g_w_fifo
    logic [TW-1:0] wt_cnt;
    logic          wt_head, unused_wt1;
    assign wt_full = 32'(wt_cnt) >= MAX_OUT;
    /* verilator lint_off PINCONNECTEMPTY */
    gml_fifo #(.WIDTH(1), .DEPTH(MAX_OUT)) u_wtag (
        .clk_i, .rst_ni, .clear_i(1'b0), .test_en_i(1'b0),
        .push_i(wr_all && !(m_bvalid_i && (wt_cnt == '0))), .data_i(w_tag),
        .pop_i({1'b0, m_bvalid_i && (wt_cnt != '0)}),
        .head0_o(wt_head), .next0_o(), .next1_o(), .head1_o(unused_wt1), .count_o(wt_cnt));
    /* verilator lint_on PINCONNECTEMPTY */
    assign wr_done_o = m_bvalid_i && ((wt_cnt != '0) ? wt_head : (wr_all && w_tag));
    assign w_err     = m_bvalid_i && (wt_cnt == '0) && !wr_all;
    assign wt_any    = wt_cnt != '0;
  end else begin : g_w_ids
    localparam int WIW = (WR_IDS > 1) ? $clog2(WR_IDS) : 1;
    logic [WR_IDS-1:0] wbusy_q, wtag_q;
    logic [WIW-1:0]    wid_q, wid_free, wid_cur, b_wid;
    logic              wid_ok, b_in, b_own, b_same;
    always_comb begin
      wid_ok   = 1'b0;
      wid_free = '0;
      for (int i = WR_IDS - 1; i >= 0; i--) begin
        if (!wbusy_q[i]) begin
          wid_ok   = 1'b1;
          wid_free = WIW'(i);
        end
      end
    end
    assign wid_cur = wv_q ? wid_q : wid_free;
    assign m_awid_o  = ID_W'(LINES) + ID_W'(wid_cur);
    assign wt_full = !wid_ok;
    if (LINES + WR_IDS < (1 << ID_W)) begin : g_b_hi
      assign b_in = (m_bid_i >= ID_W'(LINES)) && (m_bid_i < ID_W'(LINES + WR_IDS));
    end else begin : g_b_top
      assign b_in = m_bid_i >= ID_W'(LINES);
    end
    assign b_wid  = WIW'(m_bid_i - ID_W'(LINES));
    assign b_own  = b_in && wbusy_q[b_wid];
    assign b_same = b_in && wr_all && (wid_cur == b_wid);
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        wbusy_q <= '0; wtag_q <= '0; wid_q <= '0;
      end else begin
        if (cur_v && !wv_q) wid_q <= wid_free;
        for (int i = 0; i < WR_IDS; i++) begin
          if (wr_all && (wid_cur == WIW'(i)) && !(m_bvalid_i && b_same)) begin
            wbusy_q[i] <= 1'b1;
            wtag_q[i]  <= w_tag;
          end else if (m_bvalid_i && b_own && (b_wid == WIW'(i))) begin
            wbusy_q[i] <= 1'b0;
          end
        end
      end
    end
    assign wr_done_o = m_bvalid_i && (b_own ? wtag_q[b_wid] : (b_same && w_tag));
    assign w_err     = m_bvalid_i && !b_own && !b_same;
    assign wt_any    = |wbusy_q;
  end
  assign err_o  = (wr_done_o && m_bresp_i[1]) || w_err;
  assign pend_o = wv_q || wt_any;
end else begin : g_wr_burst
  // Coalesces consecutive W-byte core writes into INCR bursts of up to WR_BURST_BEATS beats
  // without crossing a 4 KiB boundary; flushes partial bursts on non-contiguous addresses,
  // flush_i, or 3 idle cycles so FENCE never waits indefinitely.
  localparam int WB  = WR_BURST_BEATS;
  localparam int WBI = $clog2(WB);
  localparam int WBW = $clog2(WB + 1);

  logic [WBW-1:0]        cbuf_cnt_q;
  logic [MEM_ADDR_W-1:0] cbuf_addr_q;
  logic [WB*VB-1:0]      cbuf_data_q;
  logic [WB*W-1:0]       cbuf_be_q;
  logic [1:0]            cbuf_idle_q;

  logic                  sbuf_v_q, sbuf_aw_done_q, sbuf_w_done_q;
  logic [WBI-1:0]        sbuf_len_q, sbuf_idx_q;
  logic [MEM_ADDR_W-1:0] sbuf_addr_q;
  logic [WB*VB-1:0]      sbuf_data_q;
  logic [WB*W-1:0]       sbuf_be_q;

  logic [TW-1:0]         w_infl_q, wdone_q;
  logic                  wt_full, wt_any, w_err, b_err_pulse;
  logic [WBW-1:0]        b_beats;
  logic                  b_ok;

  logic [MEM_ADDR_W-1:0] next_contig_addr;
  logic                  can_take_core, can_merge, seal_req, sbuf_sent, sbuf_can_load;
  logic                  load_sbuf, start_new;
  logic [WBI-1:0]        load_len;

  assign next_contig_addr = cbuf_addr_q + MEM_ADDR_W'(32'(cbuf_cnt_q) * W);
  assign can_take_core    = wr_req_i && !flush_i && (32'(w_infl_q) < MAX_OUT);
  assign can_merge        = (cbuf_cnt_q != '0) && (32'(cbuf_cnt_q) < WB)
                         && (wr_addr_i == next_contig_addr) && (wr_addr_i[11:0] != 12'd0);

  assign m_awvalid_o = sbuf_v_q && !sbuf_aw_done_q;
  assign m_awaddr_o  = sbuf_addr_q;
  assign m_awlen_o   = 8'(sbuf_len_q);
  assign m_wvalid_o  = sbuf_v_q && !sbuf_w_done_q;
  assign m_wdata_o   = sbuf_data_q[32'(sbuf_idx_q) * VB +: VB];
  assign m_wstrb_o   = sbuf_be_q[32'(sbuf_idx_q) * W +: W];
  assign m_wlast_o   = (sbuf_idx_q == sbuf_len_q);

  assign sbuf_sent     = sbuf_v_q
                      && (sbuf_aw_done_q || (m_awvalid_o && m_awready_i))
                      && (sbuf_w_done_q  || (m_wvalid_o  && m_wready_i && m_wlast_o));
  assign sbuf_can_load = (!sbuf_v_q || sbuf_sent) && !wt_full;

  assign seal_req  = (cbuf_cnt_q != '0)
                  && ((32'(cbuf_cnt_q) == WB) || flush_i || (wr_req_i && !can_merge)
                      || (!wr_req_i && cbuf_idle_q == 2'd3));
  assign load_sbuf = seal_req && sbuf_can_load;
  assign load_len  = WBI'(cbuf_cnt_q - WBW'(1));
  assign start_new = can_take_core && ((cbuf_cnt_q == '0) || load_sbuf);
  assign wr_gnt_o  = (can_take_core && can_merge) || start_new;

  if (WR_IDS == 0) begin : g_wb_fifo
    logic [TW-1:0]  wt_cnt;
    logic [WBW-1:0] wt_head, unused_wt1, sent_beats;
    assign sent_beats = WBW'(sbuf_len_q) + WBW'(1);
    assign wt_full    = 32'(wt_cnt) >= MAX_OUT;
    /* verilator lint_off PINCONNECTEMPTY */
    gml_fifo #(.WIDTH(WBW), .DEPTH(MAX_OUT)) u_wtag (
        .clk_i, .rst_ni, .clear_i(1'b0), .test_en_i(1'b0),
        .push_i(sbuf_sent && !(m_bvalid_i && (wt_cnt == '0))), .data_i(sent_beats),
        .pop_i({1'b0, m_bvalid_i && (wt_cnt != '0)}),
        .head0_o(wt_head), .next0_o(), .next1_o(), .head1_o(unused_wt1), .count_o(wt_cnt));
    /* verilator lint_on PINCONNECTEMPTY */
    assign b_ok    = m_bvalid_i && ((wt_cnt != '0) || sbuf_sent);
    assign b_beats = (wt_cnt != '0) ? wt_head : sent_beats;
    assign w_err   = m_bvalid_i && (wt_cnt == '0) && !sbuf_sent;
    assign wt_any  = wt_cnt != '0;
  end else begin : g_wb_ids
    localparam int WIW = (WR_IDS > 1) ? $clog2(WR_IDS) : 1;
    logic [WR_IDS-1:0]          walloc_q, wbusy_q;
    logic [WR_IDS*WBW-1:0]      wcnt_q;
    logic [WIW-1:0]             sbuf_wid_q, wid_free, b_wid;
    logic                       wid_ok, b_in, b_own, b_same;
    always_comb begin
      wid_ok   = 1'b0;
      wid_free = '0;
      for (int i = WR_IDS - 1; i >= 0; i--) begin
        if (!walloc_q[i]) begin
          wid_ok   = 1'b1;
          wid_free = WIW'(i);
        end
      end
    end
    assign m_awid_o  = ID_W'(LINES) + ID_W'(sbuf_wid_q);
    assign wt_full = !wid_ok;
    if (LINES + WR_IDS < (1 << ID_W)) begin : g_b_hi
      assign b_in = (m_bid_i >= ID_W'(LINES)) && (m_bid_i < ID_W'(LINES + WR_IDS));
    end else begin : g_b_top
      assign b_in = m_bid_i >= ID_W'(LINES);
    end
    assign b_wid  = WIW'(m_bid_i - ID_W'(LINES));
    assign b_own  = b_in && wbusy_q[b_wid];
    assign b_same = b_in && sbuf_sent && (sbuf_wid_q == b_wid);
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        walloc_q <= '0; wbusy_q <= '0; wcnt_q <= '0; sbuf_wid_q <= '0;
      end else begin
        if (load_sbuf) sbuf_wid_q <= wid_free;
        for (int i = 0; i < WR_IDS; i++) begin
          if (load_sbuf && (wid_free == WIW'(i))) begin
            walloc_q[i]             <= 1'b1;
            wcnt_q[i*WBW +: WBW]    <= WBW'(load_len) + WBW'(1);
          end else if (m_bvalid_i && (b_own || b_same) && (b_wid == WIW'(i))) begin
            walloc_q[i] <= 1'b0;
          end
          if (sbuf_sent && (sbuf_wid_q == WIW'(i)) && !(m_bvalid_i && b_same)) begin
            wbusy_q[i] <= 1'b1;
          end else if (m_bvalid_i && b_own && (b_wid == WIW'(i))) begin
            wbusy_q[i] <= 1'b0;
          end
        end
      end
    end
    assign b_ok    = m_bvalid_i && (b_own || b_same);
    assign b_beats = wcnt_q[32'(b_wid)*WBW +: WBW];
    assign w_err   = m_bvalid_i && !b_own && !b_same;
    assign wt_any  = |walloc_q;
  end

  assign wr_done_o   = (wdone_q != '0) || b_ok;
  assign b_err_pulse = b_ok && m_bresp_i[1];
  assign err_o      = b_err_pulse || w_err;
  assign pend_o     = (cbuf_cnt_q != '0) || sbuf_v_q || wt_any || (wdone_q != '0);

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      cbuf_cnt_q <= '0; cbuf_addr_q <= '0; cbuf_data_q <= '0; cbuf_be_q <= '0; cbuf_idle_q <= '0;
      sbuf_v_q <= 1'b0; sbuf_aw_done_q <= 1'b0; sbuf_w_done_q <= 1'b0;
      sbuf_len_q <= '0; sbuf_idx_q <= '0; sbuf_addr_q <= '0; sbuf_data_q <= '0; sbuf_be_q <= '0;
      w_infl_q <= '0; wdone_q <= '0;
    end else begin
      w_infl_q <= w_infl_q + TW'(wr_gnt_o) - TW'(wr_done_o);
      wdone_q  <= wdone_q + (b_ok ? TW'(b_beats) : '0) - TW'(wr_done_o);

      // Send buffer (AXI AW + W burst engine)
      if (load_sbuf) begin
        sbuf_v_q       <= 1'b1;
        sbuf_aw_done_q <= 1'b0;
        sbuf_w_done_q  <= 1'b0;
        sbuf_len_q     <= load_len;
        sbuf_idx_q     <= '0;
        sbuf_addr_q    <= cbuf_addr_q;
        sbuf_data_q    <= cbuf_data_q;
        sbuf_be_q      <= cbuf_be_q;
      end else if (sbuf_sent) begin
        sbuf_v_q       <= 1'b0;
        sbuf_aw_done_q <= 1'b0;
        sbuf_w_done_q  <= 1'b0;
        sbuf_idx_q     <= '0;
      end else if (sbuf_v_q) begin
        if (m_awvalid_o && m_awready_i) sbuf_aw_done_q <= 1'b1;
        if (m_wvalid_o && m_wready_i) begin
          if (m_wlast_o) sbuf_w_done_q <= 1'b1;
          else         sbuf_idx_q    <= sbuf_idx_q + WBI'(1);
        end
      end

      // Collect buffer
      if (start_new) begin
        cbuf_cnt_q            <= WBW'(1);
        cbuf_addr_q           <= wr_addr_i;
        cbuf_data_q[0 +: VB]  <= wr_wdata_i;
        cbuf_be_q[0 +: W]     <= wr_be_i;
        cbuf_idle_q           <= '0;
      end else if (load_sbuf) begin
        cbuf_cnt_q  <= '0;
        cbuf_idle_q <= '0;
      end else if (can_take_core && can_merge) begin
        cbuf_data_q[32'(cbuf_cnt_q) * VB +: VB] <= wr_wdata_i;
        cbuf_be_q[32'(cbuf_cnt_q) * W +: W]     <= wr_be_i;
        cbuf_cnt_q  <= cbuf_cnt_q + WBW'(1);
        cbuf_idle_q <= '0;
      end else if ((cbuf_cnt_q != '0) && !wr_req_i && (cbuf_idle_q != 2'd3)) begin
        cbuf_idle_q <= cbuf_idle_q + 2'd1;
      end
    end
  end
end
endmodule
