// SPDX-FileCopyrightText: 2026 Harishankar Narayanan
// SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
//
// Formal environment for gml_axi_mem (verif/formal/gml_axi_mem.sby), W = 4 bytes.
// Covers native (AXI_DATA_W = 32) and downsized (AXI_DATA_W = 16) buses, single-beat and burst
// reads (BURST_BEATS), single-beat and coalesced burst writes (WR_BURST_BEATS), and single-ID vs
// multi-ID out-of-order responses (WR_IDS > 0).

module gml_axi_mem_env #(
    parameter int AXI_DATA_W     = 32,
    parameter int MAX_OUT        = 3,
    parameter int BURST_BEATS    = 1,
    parameter int WR_BURST_BEATS = 1,
    parameter bit CHECK_RDATA    = 1'b1,
    parameter int LINES          = 4,
    parameter int WR_IDS         = 0,
    localparam int AB    = AXI_DATA_W / 8,
    localparam int RATIO = 32 / AXI_DATA_W,
    localparam int IDW   = (WR_IDS > 0) ? $clog2(LINES + WR_IDS) : 1
) (
    input  logic           clk_i,
    input  logic           rst_ni,
    input  logic           flush_i,
    input  logic           rd_req_i,
    input  logic [31:0]    rd_addr_i,
    input  logic           wr_req_i,
    input  logic [31:0]    wr_addr_i,
    input  logic [3:0]     wr_be_i,
    input  logic [31:0]    wr_wdata_i,
    input  logic           m_arready_i,
    input  logic           m_rvalid_i,
    input  logic           m_rerr_i,
    input  logic           m_awready_i,
    input  logic           m_wready_i,
    input  logic           m_bvalid_i,
    input  logic           m_berr_i,
    input  logic [IDW-1:0] m_rid_i,
    input  logic [IDW-1:0] m_bid_i
);
  logic                  rd_gnt, rd_rvalid, wr_gnt, wr_done, pending, bus_err;
  logic [31:0]           rd_rdata;
  logic [31:0]           araddr, awaddr;
  logic [AXI_DATA_W-1:0] wdata, rdata;
  logic [7:0]            arlen, awlen;
  logic [2:0]            arsize, awsize;
  logic [1:0]            arburst, awburst;
  logic                  arvalid, rready, awvalid, wvalid, wlast, bready, rlast;
  logic [AB-1:0]         wstrb;
  logic [IDW-1:0]        arid, awid;

  localparam int DAW = (BURST_BEATS > 1 || RATIO > 1 || WR_BURST_BEATS > 1) ? 6 : 31;
  localparam int QW  = (BURST_BEATS > 1 || RATIO > 1) ? 1 : DAW;
  (* anyconst *) logic [DAW-1:2] sym_a;
  function automatic logic [QW-1:0] qval(input logic [DAW-1:0] a);
    if (BURST_BEATS > 1 || RATIO > 1) qval = QW'(a[DAW-1:2] == sym_a);
    else                              qval = QW'(a);
  endfunction
  function automatic logic [31:0] qdata32(input logic [QW:0] e);
    qdata32 = {e[QW], 31'(e[QW-1:0])};
  endfunction
  logic [31:0] rd_addr_c, wr_addr_c;
  assign rd_addr_c = (DAW == 6) ? {26'b0, rd_addr_i[5:0]} : rd_addr_i;
  assign wr_addr_c = (DAW == 6) ? {26'b0, wr_addr_i[5:0]} : wr_addr_i;

  (* anyconst *) logic [2:0] axprot_c;
  (* anyconst *) logic [3:0] axcache_c, axqos_c, axregion_c;
  (* anyconst *) logic [7:0] axuser_c;
  logic [2:0] arprot, awprot;
  logic [3:0] arcache, awcache, arqos, awqos, arregion, awregion;
  logic [7:0] aruser, awuser;

  gml_axi_mem #(.W(4), .AXI_DATA_W(AXI_DATA_W), .MAX_OUT(MAX_OUT), .BURST_BEATS(BURST_BEATS),
               .WR_BURST_BEATS(WR_BURST_BEATS), .ID_W(IDW), .LINES(LINES), .WR_IDS(WR_IDS), .USER_W(8)) dut (
      .clk_i, .rst_ni, .flush_i, .pending_o(pending),
      .axprot_i(axprot_c), .axcache_i(axcache_c), .axqos_i(axqos_c), .axregion_i(axregion_c), .axuser_i(axuser_c),
      .rd_req_i, .rd_addr_i(rd_addr_c), .rd_gnt_o(rd_gnt), .rd_rvalid_o(rd_rvalid), .rd_rdata_o(rd_rdata),
      .wr_req_i, .wr_addr_i(wr_addr_c), .wr_be_i, .wr_wdata_i, .wr_gnt_o(wr_gnt), .wr_done_o(wr_done), .bus_err_o(bus_err),
      .m_araddr_o(araddr), .m_arlen_o(arlen), .m_arsize_o(arsize), .m_arburst_o(arburst),
      .m_arprot_o(arprot), .m_arcache_o(arcache), .m_arqos_o(arqos), .m_arregion_o(arregion), .m_aruser_o(aruser),
      .m_arvalid_o(arvalid), .m_arready_i, .m_arid_o(arid), .m_rid_i(m_rid_i),
      .m_rdata_i(rdata), .m_rresp_i({m_rerr_i, 1'b0}), .m_rlast_i(rlast), .m_rvalid_i, .m_rready_o(rready),
      .m_awaddr_o(awaddr), .m_awlen_o(awlen), .m_awsize_o(awsize), .m_awburst_o(awburst),
      .m_awprot_o(awprot), .m_awcache_o(awcache), .m_awqos_o(awqos), .m_awregion_o(awregion), .m_awuser_o(awuser),
      .m_awvalid_o(awvalid), .m_awready_i, .m_awid_o(awid), .m_bid_i(m_bid_i),
      .m_wdata_o(wdata), .m_wstrb_o(wstrb), .m_wlast_o(wlast), .m_wvalid_o(wvalid), .m_wready_i,
      .m_bresp_i({m_berr_i, 1'b0}), .m_bvalid_i, .m_bready_o(bready));

  always_comb if (rst_ni) begin
    assert (arprot == axprot_c && awprot == axprot_c);
    assert (arcache == axcache_c && awcache == axcache_c);
    assert (arqos == axqos_c && awqos == axqos_c);
    assert (arregion == axregion_c && awregion == axregion_c);
    assert (aruser == axuser_c && awuser == axuser_c);
  end

  logic past_valid = 1'b0;
  always_ff @(posedge clk_i) past_valid <= 1'b1;
  always_comb if (!past_valid) assume (!rst_ni);
  logic run;
  assign run = past_valid && rst_ni;

  // ---------------------------------------------------------------- core side (assumptions)
  logic [31:0] p_rd_addr, p_wr_addr, p_wr_wdata;
  logic [3:0]  p_wr_be;
  logic        p_rd_wait, p_wr_wait;
  always_ff @(posedge clk_i) begin
    p_rd_wait <= rst_ni && rd_req_i && !rd_gnt;   p_rd_addr <= rd_addr_c;
    p_wr_wait <= rst_ni && wr_req_i && !wr_gnt;   p_wr_addr <= wr_addr_c;
    p_wr_wdata <= wr_wdata_i;                     p_wr_be <= wr_be_i;
  end
  always_comb begin
    assume (rd_addr_i[31] == 1'b0);
    if (DAW == 6) assume (rd_addr_i[1:0] == 2'b00 && wr_addr_i[1:0] == 2'b00
                          && rd_addr_i[31:6] == '0 && wr_addr_i[31:6] == '0);
    if (flush_i) assume (!rd_req_i && !wr_req_i);
    if (run && p_rd_wait) assume (!rd_req_i || rd_addr_c == p_rd_addr);
    if (run && p_wr_wait) assume (!wr_req_i || (wr_addr_c == p_wr_addr && wr_wdata_i == p_wr_wdata
                                                && wr_be_i == p_wr_be));
  end

  // ---------------------------------------------------------------- AXI slave (assumptions)
  localparam int RBEATS   = BURST_BEATS * RATIO;
  localparam int RQ_MAX   = ((BURST_BEATS > 1) ? LINES : MAX_OUT) * RBEATS;
  localparam int SUB_BITS = (RATIO > 1) ? $clog2(RATIO) : 0;
  logic [RQ_MAX:0][QW+SUB_BITS:0] ar_q;           // {[sub_idx,] epoch, qval(word address)}
  logic [4:0]  ar_n;
  logic [3:0]  b_n, cr_n, cw_n;
  logic        ar_fire, aw_fire, w_fire, w_pkt_done;
  logic        aw_open_q, w_open_q;
  logic [7:0]  aw_len_q, w_cnt_q;
  logic        epoch_q;
  assign ar_fire    = arvalid && m_arready_i;
  assign aw_fire    = awvalid && m_awready_i;
  assign w_fire     = wvalid && m_wready_i;
  assign w_pkt_done = w_fire && wlast;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      ar_n <= '0; b_n <= '0; aw_open_q <= 1'b0; w_open_q <= 1'b0;
      aw_len_q <= '0; w_cnt_q <= '0; epoch_q <= 1'b0;
    end else begin
      if (flush_i && !r_out && !arvalid && cr_n == 0) epoch_q <= ~epoch_q;
      if (WR_IDS == 0) begin
        for (int i = 0; i < RQ_MAX; i++)
          ar_q[i] <= (m_rvalid_i ? ar_q[i + 1] : ar_q[i]);
        if (ar_fire) begin
          for (int b = 0; b < RBEATS; b++)
            if (RATIO > 1)
              ar_q[32'(ar_n) - 32'(m_rvalid_i) + b] <= {SUB_BITS'(b % RATIO), epoch_q,
                                                         qval(araddr[DAW-1:0] + DAW'((b / RATIO) * 4))};
            else
              ar_q[32'(ar_n) - 32'(m_rvalid_i) + b] <= {epoch_q, qval(araddr[DAW-1:0] + DAW'(b * 4))};
        end
        ar_n <= ar_n + (ar_fire ? 5'(RBEATS) : 5'd0) - 5'(m_rvalid_i);
      end
      if (aw_fire) aw_len_q <= awlen;
      if (w_fire)  w_cnt_q  <= wlast ? 8'd0 : (w_cnt_q + 8'd1);
      if ((aw_fire || aw_open_q) && (w_pkt_done || w_open_q)) begin
        aw_open_q <= 1'b0; w_open_q <= 1'b0;
        b_n <= b_n + 4'd1 - 4'(m_bvalid_i);
      end else begin
        aw_open_q <= aw_open_q || aw_fire;
        w_open_q  <= w_open_q  || w_pkt_done;
        b_n <= b_n - 4'(m_bvalid_i);
      end
    end
  end

  logic [LINES-1:0]           rq_v;
  logic [LINES-1:0][DAW-1:0]  rq_addr;
  logic [LINES-1:0]           rq_ep;
  logic [LINES-1:0][4:0]      rq_beat;
  logic [WR_IDS:0]            wq_v;
  logic [IDW-1:0]             aw_id_q;
  logic                       r_out, w_out;
  logic [IDW-1:0]             w_rel, b_rel;
  assign w_rel = (WR_IDS > 0 && aw_fire) ? awid - IDW'(LINES) : aw_id_q - IDW'(LINES);
  assign b_rel = m_bid_i - IDW'(LINES);
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      rq_v <= '0; wq_v <= '0; aw_id_q <= '0;
    end else if (WR_IDS > 0) begin
      if (aw_fire) aw_id_q <= awid;
      if (m_rvalid_i) begin
        rq_beat[m_rid_i] <= rq_beat[m_rid_i] + 5'd1;
        if (32'(rq_beat[m_rid_i]) == RBEATS - 1) rq_v[m_rid_i] <= 1'b0;
      end
      if (ar_fire) begin
        rq_v[arid] <= 1'b1; rq_addr[arid] <= araddr[DAW-1:0]; rq_ep[arid] <= epoch_q; rq_beat[arid] <= '0;
      end
      if (m_bvalid_i) wq_v[b_rel] <= 1'b0;
      if ((aw_fire || aw_open_q) && (w_pkt_done || w_open_q)) wq_v[w_rel] <= 1'b1;
    end
  end
  assign r_out = (WR_IDS > 0) ? (rq_v != '0) : (ar_n != 0);
  assign w_out = (WR_IDS > 0) ? (wq_v != '0) : (b_n != 0);

  logic [QW:0]        r_ent;
  logic [31:0]        r_word32;
  assign r_ent    = (WR_IDS > 0) ? {rq_ep[m_rid_i], qval(rq_addr[m_rid_i] + DAW'((32'(rq_beat[m_rid_i]) / RATIO) * 4))}
                                 : ar_q[0][QW:0];
  assign r_word32 = qdata32(r_ent);
  if (RATIO == 1) begin : g_rdata_wide
    assign rdata = r_word32;
  end else begin : g_rdata_narrow
    logic [SUB_BITS-1:0] r_sub_idx;
    assign r_sub_idx = (WR_IDS > 0) ? SUB_BITS'(32'(rq_beat[m_rid_i]) % RATIO)
                                    : ar_q[0][QW+SUB_BITS:QW+1];
    assign rdata     = r_word32[32'(r_sub_idx) * AXI_DATA_W +: AXI_DATA_W];
  end
  assign rlast    = (WR_IDS > 0) ? (32'(rq_beat[m_rid_i]) == RBEATS - 1) : 1'b1;

  always_comb begin
    if (rst_ni) begin
      if (WR_IDS > 0) begin
        if (m_rvalid_i) assume (32'(m_rid_i) < LINES && rq_v[m_rid_i]);
        if (m_bvalid_i) assume (m_bid_i >= IDW'(LINES) && 32'(b_rel) < WR_IDS && wq_v[b_rel]);
      end else begin
        if (m_rvalid_i) assume (ar_n != 0);
        if (m_bvalid_i) assume (b_n != 0);
      end
    end
  end

  // ---------------------------------------------------------------- properties
  logic [31:0]           p_araddr, p_awaddr;
  logic [AXI_DATA_W-1:0] p_wdata;
  logic [AB-1:0]         p_wstrb;
  logic [7:0]            p_arlen, p_awlen;
  logic                  p_wlast, p_ar_wait, p_aw_wait, p_w_wait;
  logic [IDW-1:0]        p_arid, p_awid;
  always_ff @(posedge clk_i) begin
    p_ar_wait <= rst_ni && arvalid && !m_arready_i;  p_araddr <= araddr;  p_arlen <= arlen;  p_arid <= arid;
    p_aw_wait <= rst_ni && awvalid && !m_awready_i;  p_awaddr <= awaddr;  p_awlen <= awlen;  p_awid <= awid;
    p_w_wait  <= rst_ni && wvalid && !m_wready_i;    p_wdata  <= wdata;   p_wstrb <= wstrb;  p_wlast <= wlast;
  end
  always_comb begin
    if (run) begin
      if (p_ar_wait) assert (arvalid && araddr == p_araddr && arlen == p_arlen && arid == p_arid);
      if (p_aw_wait) assert (awvalid && awaddr == p_awaddr && awlen == p_awlen && awid == p_awid);
      if (WR_IDS == 0) assert (arid == '0 && awid == '0);
      if (WR_IDS > 0 && arvalid) assert (32'(arid) < LINES && !rq_v[arid]);
      if (WR_IDS > 0 && awvalid) assert (awid >= IDW'(LINES) && 32'(awid - IDW'(LINES)) < WR_IDS
                                         && !wq_v[awid - IDW'(LINES)]);
      if (p_w_wait) assert (wvalid && wdata == p_wdata && wstrb == p_wstrb && wlast == p_wlast);
      assert (rready && bready);
      assert (arlen == 8'(RBEATS - 1) && arsize == 3'($clog2(AB)) && awsize == 3'($clog2(AB))
              && arburst == 2'b01 && awburst == 2'b01);
      if (WR_BURST_BEATS == 1) begin
        assert (awlen == 8'(RATIO - 1));
      end else if (awvalid) begin
        assert (32'(awlen) + 1 <= WR_BURST_BEATS * RATIO && ((32'(awlen) + 1) % RATIO) == 0);
      end
      // WLAST matches AWLEN beat count
      if ((aw_fire || aw_open_q) && w_fire) begin
        assert (wlast == (w_cnt_q == (aw_fire ? awlen : aw_len_q)));
      end
      assert (!rd_gnt || rd_req_i);
      if (BURST_BEATS > 1 && arvalid) assert (araddr[31:DAW] == '0 && araddr % (4 * BURST_BEATS) == 0);
      assert (!wr_gnt || wr_req_i);
    end
  end

  logic [MAX_OUT:0][QW:0] cr_q;
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      cr_n <= '0; cw_n <= '0;
    end else begin
      for (int i = 0; i < MAX_OUT; i++)
        cr_q[i] <= (rd_rvalid ? cr_q[i + 1] : cr_q[i]);
      if (rd_gnt) cr_q[32'(cr_n) - 32'(rd_rvalid)] <= {epoch_q, qval(rd_addr_c[DAW-1:0])};
      cr_n <= cr_n + 4'(rd_gnt) - 4'(rd_rvalid);
      cw_n <= cw_n + 4'(wr_gnt) - 4'(wr_done);
    end
  end
  always_comb begin
    if (run) begin
      if (rd_rvalid) assert (cr_n != 0);
      if (rd_rvalid && CHECK_RDATA) assert (rd_rdata == qdata32(cr_q[0]));
      if (wr_done) assert (cw_n != 0);
      assert (32'(cw_n) <= MAX_OUT);
      assert (!bus_err || rd_rvalid || wr_done);
      if (WR_BURST_BEATS == 1 && RATIO == 1) begin
        if (wr_done && m_berr_i) assert (bus_err);
        if (BURST_BEATS == 1) assert (bus_err == ((rd_rvalid && m_rerr_i) || (wr_done && m_berr_i)));
      end
      if (cr_n != 0 || cw_n != 0 || r_out || w_out) assert (pending);
    end
  end

  logic orph_r_q, orph_w_q;
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      orph_r_q <= 1'b0; orph_w_q <= 1'b0;
    end else begin
      if (p_rd_wait && !rd_req_i) orph_r_q <= 1'b1;
      if (p_wr_wait && !wr_req_i) orph_w_q <= 1'b1;
    end
  end
  always_ff @(posedge clk_i) begin
    if (run) begin
      cover (orph_r_q && rd_rvalid);
      cover (orph_w_q && wr_done);
      cover (bus_err);
      cover (epoch_q && rd_rvalid);
      if (WR_BURST_BEATS > 1) cover (aw_fire && awlen == 8'(WR_BURST_BEATS * RATIO - 1));
      if (WR_IDS > 0) cover (m_rvalid_i && rq_v[0] && rq_v[1] && m_rid_i == IDW'(1) && rd_rvalid);
      if (WR_IDS > 1) cover (m_bvalid_i && wq_v[0] && wq_v[1] && b_rel == IDW'(1) && wr_done);
    end
  end

endmodule
