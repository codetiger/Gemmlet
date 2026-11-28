// SPDX-FileCopyrightText: 2026 Harishankar Narayanan
// SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
//
// gml_axi_mem read channel (spec 6.3): the core's W-byte read port as AXI4 reads on the internal
// wide (W*8-bit) AXI interface. BURST_BEATS = 1: one single-beat INCR read per port word, at most
// MAX_OUT in flight. BURST_BEATS > 1: a LINES-slot read line buffer issuing aligned BURST_BEATS-beat
// INCR bursts; a later read in a buffered line hits it, a core write to a line invalidates it, and
// flush_i invalidates every line. WR_IDS > 0: ARID is the line slot, and bursts return in any order.
module gml_axi_rd #(
    parameter int W           = 16,
    parameter int MEM_ADDR_W  = 32,
    parameter int MAX_OUT     = 16,
    parameter int BURST_BEATS = 1,
    parameter int ID_W        = 1,
    parameter int LINES       = 4,
    parameter int WR_IDS      = 0,
    localparam int VB = W * 8,
    localparam int TW = $clog2(MAX_OUT + 1)
) (
    input  logic                  clk_i,
    input  logic                  rst_ni,
    input  logic                  flush_i,       // invalidate the buffered lines (BURST_BEATS > 1)
    // core read port
    input  logic                  rd_req_i,
    input  logic [MEM_ADDR_W-1:0] rd_addr_i,
    output logic                  rd_gnt_o,
    output logic                  rd_rvalid_o,
    output logic [VB-1:0]         rd_rdata_o,
    // core write port requests, snooped to invalidate a buffered line (BURST_BEATS > 1)
    input  logic                  wr_req_i,
    input  logic [MEM_ADDR_W-1:0] wr_addr_i,
    output logic                  err_o,         // an error response to one of the core's reads
    output logic                  pend_o,        // a read held or in flight
    // AXI4 AR and R (W*8 bits)
    output logic [ID_W-1:0]       m_arid_o,
    output logic [MEM_ADDR_W-1:0] m_araddr_o,
    output logic [7:0]            m_arlen_o,
    output logic                  m_arvalid_o,
    input  logic                  m_arready_i,
    input  logic [ID_W-1:0]       m_rid_i,
    input  logic [VB-1:0]         m_rdata_i,
    input  logic [1:0]            m_rresp_i,
    input  logic                  m_rlast_i,
    input  logic                  m_rvalid_i
);
  if (WR_IDS == 0) begin : g_one_id
    assign m_arid_o = '0;
    /* verilator lint_off UNUSEDSIGNAL */
    logic unused_rid;
    assign unused_rid = ^m_rid_i;
    /* verilator lint_on UNUSEDSIGNAL */
  end
  if (BURST_BEATS == 1) begin : g_unused_snoop
    /* verilator lint_off UNUSEDSIGNAL */
    logic unused_snoop;
    assign unused_snoop = ^{flush_i, wr_req_i, wr_addr_i};
    /* verilator lint_on UNUSEDSIGNAL */
  end
  /* verilator lint_off UNUSEDSIGNAL */
  logic unused_r;
  assign unused_r = ^{m_rresp_i[0], m_rlast_i};
  /* verilator lint_on UNUSEDSIGNAL */

if (BURST_BEATS == 1) begin : g_rd_single
  logic                  ar_q, ar_orph_q;
  logic [MEM_ADDR_W-1:0] ar_addr_q;
  logic [TW-1:0]         rt_cnt;
  logic                  rt_full, ar_fire, rd_take;
  assign m_arlen_o   = 8'd0;
  assign rt_full   = 32'(rt_cnt) >= MAX_OUT;
  assign m_arvalid_o = ar_q || (rd_req_i && !rt_full);
  assign m_araddr_o  = ar_q ? ar_addr_q : rd_addr_i;
  assign ar_fire   = m_arvalid_o && m_arready_i;
  assign rd_take   = rd_req_i && !rt_full && (!ar_q || !ar_orph_q);
  assign rd_gnt_o  = rd_take && m_arready_i;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      ar_q <= 1'b0; ar_orph_q <= 1'b0; ar_addr_q <= '0;
    end else if (ar_fire) begin
      ar_q <= 1'b0; ar_orph_q <= 1'b0;
    end else if (m_arvalid_o) begin
      ar_q      <= 1'b1;
      ar_addr_q <= m_araddr_o;
      ar_orph_q <= ar_orph_q || !rd_req_i;
    end
  end

  logic rt_head, ar_tag;
  logic unused_rt1;
  assign ar_tag = !(ar_q && (ar_orph_q || !rd_req_i));
  /* verilator lint_off PINCONNECTEMPTY */
  gml_fifo #(.WIDTH(1), .DEPTH(MAX_OUT)) u_rtag (
      .clk_i, .rst_ni, .clear_i(1'b0), .test_en_i(1'b0),
      .push_i(ar_fire && !(m_rvalid_i && (rt_cnt == '0))), .data_i(ar_tag),
      .pop_i({1'b0, m_rvalid_i && (rt_cnt != '0)}),
      .head0_o(rt_head), .next0_o(), .next1_o(), .head1_o(unused_rt1), .count_o(rt_cnt));
  /* verilator lint_on PINCONNECTEMPTY */
  assign rd_rvalid_o = m_rvalid_i && ((rt_cnt != '0) ? rt_head : (ar_fire && ar_tag));
  assign rd_rdata_o  = m_rdata_i;
  assign err_o      = (rd_rvalid_o && m_rresp_i[1]) || (m_rvalid_i && (rt_cnt == '0) && !ar_fire);
  assign pend_o     = ar_q || (rt_cnt != '0);
end else begin : g_rd_burst
  localparam int NSLOTS = LINES;
  localparam int SW     = $clog2(NSLOTS);
  localparam int LBW    = $clog2(BURST_BEATS);
  localparam int WLOG   = $clog2(W);
  localparam int LSW    = WLOG + LBW;
  localparam int TAGW   = MEM_ADDR_W - LSW;

  localparam int CW     = LBW + 1;
  localparam int LDATAW = BURST_BEATS * VB;

  logic [TAGW-1:0]                req_tag;
  logic [LBW-1:0]                 req_idx, ord_idx, r_idx;
  logic [NSLOTS-1:0]              lv_q, l_fill_q, lmatch, lfree;
  logic [NSLOTS*TAGW-1:0]         ltag_q;
  logic [NSLOTS*CW-1:0]           lcnt_q;
  logic [NSLOTS*TW-1:0]           lref_q;
  logic [NSLOTS*BURST_BEATS-1:0]  lerr_q;
  logic [NSLOTS*LDATAW-1:0]       ldata_q;
  logic [SW-1:0]                  hit_slot, vic, ar_vic_q, alloc_slot, rr_vic_q;
  logic [SW-1:0]                  r_slot, rf_head, ord_slot, gnt_slot, unused_rf1;
  logic                           r_ok;
  logic [SW+LBW-1:0]              ord_head, unused_ord1;
  logic [$clog2(NSLOTS+1)-1:0]    rf_cnt;
  logic [TW-1:0]                  ord_cnt;
  logic                           hit, has_free, ord_full, ar_q, ar_orph_q, ar_fire;
  logic                           hit_gnt, miss_req, miss_take, r_last, ord_ready;
  logic                           p_rd_wait_q, drop_rd;
  logic [MEM_ADDR_W-1:0]          ar_addr_q, req_line_addr;

  assign req_tag       = rd_addr_i[MEM_ADDR_W-1:LSW];
  assign req_idx       = rd_addr_i[LSW-1:WLOG];
  assign req_line_addr = {req_tag, {LSW{1'b0}}};
  assign drop_rd       = p_rd_wait_q && !rd_req_i;

  for (genvar s = 0; s < NSLOTS; s++) begin : g_slot
    assign lmatch[s] = lv_q[s] && (ltag_q[s*TAGW +: TAGW] == req_tag);
    assign lfree[s]  = !l_fill_q[s] && (lref_q[s*TW +: TW] == '0);
  end

  always_comb begin
    hit      = 1'b0;
    hit_slot = '0;
    for (int s = 0; s < NSLOTS; s++) begin
      if (lmatch[s]) begin
        hit      = 1'b1;
        hit_slot = SW'(s);
      end
    end
    has_free = 1'b0;
    vic      = rr_vic_q;
    for (int i = 0; i < NSLOTS; i++) begin
      logic [SW-1:0] idx;
      idx = rr_vic_q + SW'(i);
      if (!has_free && lfree[idx] && !lv_q[idx]) begin
        has_free = 1'b1;
        vic      = idx;
      end
    end
    for (int i = 0; i < NSLOTS; i++) begin
      logic [SW-1:0] idx;
      idx = rr_vic_q + SW'(i);
      if (!has_free && lfree[idx]) begin
        has_free = 1'b1;
        vic      = idx;
      end
    end
  end

  assign ord_full  = 32'(ord_cnt) >= MAX_OUT;
  assign hit_gnt   = rd_req_i && hit && !ord_full && !ar_q;
  assign miss_req  = rd_req_i && !hit && has_free && !ord_full && (32'(rf_cnt) < NSLOTS);
  assign alloc_slot = ar_q ? ar_vic_q : vic;
  assign m_arlen_o   = 8'(BURST_BEATS - 1);
  assign m_arvalid_o = ar_q || miss_req;
  assign m_araddr_o  = ar_q ? ar_addr_q : req_line_addr;
  assign ar_fire   = m_arvalid_o && m_arready_i;
  if (WR_IDS == 0) begin : g_r_fifo
    assign r_slot = rf_head;
    assign r_ok   = rf_cnt != '0;
  end else begin : g_r_ids
    assign m_arid_o = ID_W'(alloc_slot);
    assign r_slot = m_rid_i[SW-1:0];
    assign r_ok   = l_fill_q[r_slot] && (m_rid_i < ID_W'(NSLOTS));
    /* verilator lint_off UNUSEDSIGNAL */
    logic unused_rf_head;
    assign unused_rf_head = ^rf_head;
    /* verilator lint_on UNUSEDSIGNAL */
  end
  assign miss_take = (ar_q ? (!ar_orph_q && rd_req_i) : miss_req) && m_arready_i;
  assign rd_gnt_o  = hit_gnt || miss_take;
  assign gnt_slot  = hit_gnt ? hit_slot : alloc_slot;

  logic [CW-1:0] ord_slot_cnt;
  assign ord_slot_cnt = lcnt_q[32'(ord_slot) * CW +: CW];
  assign r_idx        = lcnt_q[32'(r_slot) * CW +: LBW];
  assign r_last       = (r_idx == LBW'(BURST_BEATS - 1));

  /* verilator lint_off PINCONNECTEMPTY */
  gml_fifo #(.WIDTH(SW), .DEPTH(NSLOTS)) u_rfifo (
      .clk_i, .rst_ni, .clear_i(1'b0), .test_en_i(1'b0),
      .push_i(ar_fire), .data_i(alloc_slot),
      .pop_i({1'b0, m_rvalid_i && r_ok && r_last}),
      .head0_o(rf_head), .next0_o(), .next1_o(), .head1_o(unused_rf1), .count_o(rf_cnt));
  /* verilator lint_on PINCONNECTEMPTY */

  /* verilator lint_off PINCONNECTEMPTY */
  gml_fifo #(.WIDTH(SW + LBW), .DEPTH(MAX_OUT)) u_rord (
      .clk_i, .rst_ni, .clear_i(1'b0), .test_en_i(1'b0),
      .push_i(rd_gnt_o), .data_i({gnt_slot, req_idx}),
      .pop_i({1'b0, ord_ready}),
      .head0_o(ord_head), .next0_o(), .next1_o(), .head1_o(unused_ord1), .count_o(ord_cnt));
  /* verilator lint_on PINCONNECTEMPTY */

  assign {ord_slot, ord_idx} = ord_head;
  assign ord_ready   = (ord_cnt != '0) && (ord_slot_cnt > {1'b0, ord_idx});
  assign rd_rvalid_o = ord_ready;
  assign rd_rdata_o  = ldata_q[(32'(ord_slot) * BURST_BEATS + 32'(ord_idx)) * VB +: VB];
  assign err_o      = (ord_ready && lerr_q[32'(ord_slot) * BURST_BEATS + 32'(ord_idx)])
                    || (m_rvalid_i && !r_ok);
  assign pend_o     = ar_q || (rf_cnt != '0) || (ord_cnt != '0);

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      lv_q <= '0; l_fill_q <= '0; ltag_q <= '0; lcnt_q <= '0;
      lref_q <= '0; lerr_q <= '0; ldata_q <= '0;
      ar_vic_q <= '0; rr_vic_q <= '0; ar_q <= 1'b0; ar_orph_q <= 1'b0;
      p_rd_wait_q <= 1'b0; ar_addr_q <= '0;
    end else begin
      p_rd_wait_q <= rd_req_i && !rd_gnt_o;

      if (ar_fire) begin
        ar_q      <= 1'b0;
        ar_orph_q <= 1'b0;
        rr_vic_q  <= alloc_slot + SW'(1);
      end else if (m_arvalid_o) begin
        if (!ar_q) ar_vic_q <= vic;
        ar_q      <= 1'b1;
        ar_addr_q <= m_araddr_o;
        ar_orph_q <= ar_orph_q || !rd_req_i;
      end

      for (int s = 0; s < NSLOTS; s++) begin
        logic inc_ref, dec_ref;
        inc_ref = rd_gnt_o && (gnt_slot == SW'(s));
        dec_ref = ord_ready && (ord_slot == SW'(s));
        lref_q[s*TW +: TW] <= lref_q[s*TW +: TW] + TW'(inc_ref) - TW'(dec_ref);

        if (ar_fire && (alloc_slot == SW'(s))) begin
          l_fill_q[s]            <= 1'b1;
          ltag_q[s*TAGW +: TAGW] <= ar_q ? ar_addr_q[MEM_ADDR_W-1:LSW] : req_tag;
          lcnt_q[s*CW +: CW]     <= '0;
          lerr_q[s*BURST_BEATS +: BURST_BEATS] <= '0;
        end else if (m_rvalid_i && r_ok && (r_slot == SW'(s))) begin
          ldata_q[(s*BURST_BEATS + 32'(r_idx))*VB +: VB] <= m_rdata_i;
          lerr_q[s*BURST_BEATS + 32'(r_idx)]             <= m_rresp_i[1];
          lcnt_q[s*CW +: CW]                             <= lcnt_q[s*CW +: CW] + 1'b1;
          if (r_last) l_fill_q[s] <= 1'b0;
        end

        if (drop_rd || flush_i) begin
          lv_q[s] <= 1'b0;
        end else if (ar_fire && (alloc_slot == SW'(s))) begin
          lv_q[s] <= miss_take && (req_idx != LBW'(BURST_BEATS - 1));
        end else begin
          if (wr_req_i && (ltag_q[s*TAGW +: TAGW] == wr_addr_i[MEM_ADDR_W-1:LSW])) lv_q[s] <= 1'b0;
          if (hit_gnt && (hit_slot == SW'(s)) && (req_idx == LBW'(BURST_BEATS - 1))) begin
            lv_q[s] <= 1'b0;
          end
        end
      end
    end
  end

`ifdef FORMAL
  logic [(MAX_OUT+1)*SW-1:0]    f_ord_s;
  logic [(NSLOTS+1)*SW-1:0]     f_rf_s;
  logic                         f_rf_pop;
  logic [TW:0]                  f_ref_n;
  logic [$clog2(NSLOTS+1):0]    f_fill_n;
  assign f_rf_pop = m_rvalid_i && r_ok && r_last;
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      f_ord_s <= '0;
      f_rf_s  <= '0;
    end else begin
      for (int i = 0; i < MAX_OUT; i++)
        f_ord_s[i*SW +: SW] <= ord_ready ? f_ord_s[(i + 1)*SW +: SW] : f_ord_s[i*SW +: SW];
      if (rd_gnt_o) f_ord_s[(32'(ord_cnt) - 32'(ord_ready))*SW +: SW] <= gnt_slot;

      if (WR_IDS == 0) begin
        for (int i = 0; i < NSLOTS; i++)
          f_rf_s[i*SW +: SW] <= f_rf_pop ? f_rf_s[(i + 1)*SW +: SW] : f_rf_s[i*SW +: SW];
        if (ar_fire) f_rf_s[(32'(rf_cnt) - 32'(f_rf_pop))*SW +: SW] <= alloc_slot;
      end
    end
  end
  always_comb begin
    f_ref_n  = '0;
    f_fill_n = '0;
    if (rst_ni) begin
      if (ar_q) begin
        assert (32'(ord_cnt) < MAX_OUT && 32'(rf_cnt) < NSLOTS && lfree[ar_vic_q]);
        for (int s = 0; s < NSLOTS; s++)
          assert (!(lv_q[s] && ltag_q[s*TAGW +: TAGW] == ar_addr_q[MEM_ADDR_W-1:LSW]));
      end
      if (ord_cnt != '0) assert (ord_slot == f_ord_s[0 +: SW]);
      if (32'(ord_cnt) >= 2) assert (unused_ord1[SW+LBW-1:LBW] == f_ord_s[SW +: SW]);
      for (int s = 0; s < NSLOTS; s++) begin
        f_ref_n = '0;
        for (int i = 0; i < MAX_OUT; i++)
          if (i < 32'(ord_cnt) && f_ord_s[i*SW +: SW] == SW'(s)) f_ref_n = f_ref_n + (TW + 1)'(1);
        assert ({1'b0, lref_q[s*TW +: TW]} == f_ref_n);
        assert (32'(lcnt_q[s*CW +: CW]) <= BURST_BEATS);
        if (l_fill_q[s]) assert (32'(lcnt_q[s*CW +: CW]) < BURST_BEATS);
        else if (lv_q[s] || lref_q[s*TW +: TW] != '0) assert (32'(lcnt_q[s*CW +: CW]) == BURST_BEATS);
        for (int s2 = s + 1; s2 < NSLOTS; s2++)
          assert (!(lv_q[s] && lv_q[s2] && ltag_q[s*TAGW +: TAGW] == ltag_q[s2*TAGW +: TAGW]));
      end
      if (WR_IDS == 0) begin
        if (rf_cnt != '0) assert (rf_head == f_rf_s[0 +: SW]);
        if (32'(rf_cnt) >= 2) assert (unused_rf1 == f_rf_s[SW +: SW]);
        for (int s = 0; s < NSLOTS; s++) begin
          f_fill_n = '0;
          for (int i = 0; i < NSLOTS; i++)
            if (i < 32'(rf_cnt) && f_rf_s[i*SW +: SW] == SW'(s)) f_fill_n = f_fill_n + ($clog2(NSLOTS+1) + 1)'(1);
          assert (32'(f_fill_n) == 32'(l_fill_q[s]));
        end
        for (int i = 1; i < NSLOTS; i++)
          if (i < 32'(rf_cnt)) assert (lcnt_q[32'(f_rf_s[i*SW +: SW])*CW +: CW] == '0);
      end
    end
  end
`endif

  /* verilator lint_off UNUSEDSIGNAL */
  logic unused_low;
  assign unused_low = ^{rd_addr_i[WLOG-1:0], wr_addr_i[LSW-1:0]};
  /* verilator lint_on UNUSEDSIGNAL */
end
endmodule
