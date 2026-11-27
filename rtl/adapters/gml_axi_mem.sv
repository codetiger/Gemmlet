// SPDX-FileCopyrightText: 2026 Harishankar Narayanan
// SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
//
// AXI4 master for the core's two memory ports (spec 6.3).
//   * Read channel: single-beat INCR per W-byte port word (BURST_BEATS = 1, default) or a
//     LINES-slot read line buffer issuing aligned BURST_BEATS-beat INCR bursts (BURST_BEATS > 1).
//   * Write channel: single-beat INCR per drain write (WR_BURST_BEATS = 1, default) or coalesced
//     INCR bursts of up to WR_BURST_BEATS consecutive W-byte words (WR_BURST_BEATS > 1, never
//     crossing a 4 KiB boundary, auto-flushed on non-contiguous addresses, flush_i, or idle).
//   * Data width: AXI_DATA_W defaults to W*8 (native port width); setting AXI_DATA_W < W*8 (e.g.
//     32 or 64 bits) serializes every wide AR/R and AW/W beat across RATIO = (W*8)/AXI_DATA_W
//     narrow AXI4 beats so T = 8 connects directly to 32-bit or 64-bit RISC-V system buses.
//   * Address width: MEM_ADDR_W [32, 64] (driven by ADDR_HI when > 32).
//   * IDs: WR_IDS = 0 uses ID 0 in order; WR_IDS > 0 (needs BURST_BEATS > 1) assigns ARID = slot
//     and AWID in LINES .. LINES + WR_IDS - 1 with at most one transaction per ID.

module gml_axi_mem #(
    parameter int W              = 16,          // core port width in bytes (2T)
    parameter int AXI_DATA_W     = W * 8,       // AXI data bus width in bits (power of two dividing W*8)
    parameter int MEM_ADDR_W     = 32,          // AXI address width [32, 64]
    parameter int MAX_OUT        = 16,          // transactions in flight per direction
    parameter int BURST_BEATS    = 1,           // read burst beats in W-byte words (power of two, >= 1)
    parameter int WR_BURST_BEATS = 1,           // max coalesced write burst beats in W-byte words (power of two, >= 1)
    parameter int ID_W           = 1,           // AXI ID width (>= clog2(LINES + WR_IDS) if WR_IDS > 0)
    parameter int LINES          = 4,           // read burst line slots (BURST_BEATS > 1; power of two)
    parameter int WR_IDS         = 0,           // 0: one ID, in order; > 0: an ID per line slot and WR_IDS write IDs
    parameter int USER_W         = 0,           // AxUSER sideband width [0, 32] (0 = 1-bit tied to 0)
    parameter int AXPROT         = 0,
    parameter int AXCACHE        = 0,
    parameter int AXQOS          = 0,
    parameter int AXREGION       = 0,
    parameter int AXUSER         = 0,
    localparam int VB    = W * 8,
    localparam int AB    = AXI_DATA_W / 8,
    localparam int RATIO = VB / AXI_DATA_W,
    localparam int TW    = $clog2(MAX_OUT + 1),
    localparam int UW    = (USER_W > 0) ? USER_W : 1
) (
    input  logic                    clk_i,
    input  logic                    rst_ni,
    // core read port (OBI-style, W bytes)
    input  logic                    rd_req_i,
    input  logic [MEM_ADDR_W-1:0]   rd_addr_i,
    output logic                    rd_gnt_o,
    output logic                    rd_rvalid_o,
    output logic [VB-1:0]           rd_rdata_o,
    // core write port (OBI-style, W bytes, completion on wr_done_o)
    input  logic                    wr_req_i,
    input  logic [MEM_ADDR_W-1:0]   wr_addr_i,
    input  logic [W-1:0]            wr_be_i,
    input  logic [VB-1:0]           wr_wdata_i,
    output logic                    wr_gnt_o,
    output logic                    wr_done_o,
    output logic                    bus_err_o,     // an error response to one of the core's transactions
    // pulse on START/ABORT: invalidates buffered read burst lines (default 0 as in gml_top)
`ifndef GML_NO_PORT_DEFAULTS
    input  logic                    flush_i    = 1'b0,
    input  logic [2:0]              axprot_i   = 3'(AXPROT),
    input  logic [3:0]              axcache_i  = 4'(AXCACHE),
    input  logic [3:0]              axqos_i    = 4'(AXQOS),
    input  logic [3:0]              axregion_i = 4'(AXREGION),
    input  logic [UW-1:0]           axuser_i   = UW'(AXUSER),
`else
    input  logic                    flush_i,
    input  logic [2:0]              axprot_i,
    input  logic [3:0]              axcache_i,
    input  logic [3:0]              axqos_i,
    input  logic [3:0]              axregion_i,
    input  logic [UW-1:0]           axuser_i,
`endif
    output logic                    pending_o,     // any AXI read or write transaction held or in flight
    // AXI4 master (AXI_DATA_W bits)
    output logic [ID_W-1:0]         m_arid_o,
    output logic [MEM_ADDR_W-1:0]   m_araddr_o,
    output logic [7:0]              m_arlen_o,
    output logic [2:0]              m_arsize_o,
    output logic [1:0]              m_arburst_o,
    output logic [2:0]              m_arprot_o,
    output logic [3:0]              m_arcache_o,
    output logic [3:0]              m_arqos_o,
    output logic [3:0]              m_arregion_o,
    output logic [UW-1:0]           m_aruser_o,
    output logic                    m_arvalid_o,
    input  logic                    m_arready_i,
    input  logic [ID_W-1:0]         m_rid_i,
    input  logic [AXI_DATA_W-1:0]   m_rdata_i,
    input  logic [1:0]              m_rresp_i,
    input  logic                    m_rlast_i,
    input  logic                    m_rvalid_i,
    output logic                    m_rready_o,
    output logic [ID_W-1:0]         m_awid_o,
    output logic [MEM_ADDR_W-1:0]   m_awaddr_o,
    output logic [7:0]              m_awlen_o,
    output logic [2:0]              m_awsize_o,
    output logic [1:0]              m_awburst_o,
    output logic [2:0]              m_awprot_o,
    output logic [3:0]              m_awcache_o,
    output logic [3:0]              m_awqos_o,
    output logic [3:0]              m_awregion_o,
    output logic [UW-1:0]           m_awuser_o,
    output logic                    m_awvalid_o,
    input  logic                    m_awready_i,
    output logic [AXI_DATA_W-1:0]   m_wdata_o,
    output logic [AB-1:0]           m_wstrb_o,
    output logic                    m_wlast_o,
    output logic                    m_wvalid_o,
    input  logic                    m_wready_i,
    input  logic [ID_W-1:0]         m_bid_i,
    input  logic [1:0]              m_bresp_i,
    input  logic                    m_bvalid_i,
    output logic                    m_bready_o
);
  localparam logic [2:0] ASIZE = 3'($clog2(AB));

  generate
    if (ID_W < 1) begin : g_bad_id_w
      $error("gml_axi_mem: ID_W must be at least 1");
    end
    if (AXI_DATA_W < 8 || (AXI_DATA_W & (AXI_DATA_W - 1)) != 0 || AXI_DATA_W > VB || (VB % AXI_DATA_W) != 0) begin : g_bad_dw
      $error("gml_axi_mem: AXI_DATA_W must be a power of two in [8, W*8] dividing W*8");
    end
    if (MEM_ADDR_W < 32 || MEM_ADDR_W > 64) begin : g_bad_maddr
      $error("gml_axi_mem: MEM_ADDR_W must be in [32, 64]");
    end
    if (BURST_BEATS < 1 || (BURST_BEATS & (BURST_BEATS - 1)) != 0) begin : g_bad_burst
      $error("gml_axi_mem: BURST_BEATS must be a power of two, at least 1");
    end
    if (WR_BURST_BEATS < 1 || (WR_BURST_BEATS & (WR_BURST_BEATS - 1)) != 0) begin : g_bad_wburst
      $error("gml_axi_mem: WR_BURST_BEATS must be a power of two, at least 1");
    end
    if (BURST_BEATS * W > 4096 || WR_BURST_BEATS * W > 4096) begin : g_bad_burst_4k
      $error("gml_axi_mem: burst bytes must not exceed the 4 KiB AXI boundary");
    end
    if (BURST_BEATS * RATIO > 256 || WR_BURST_BEATS * RATIO > 256) begin : g_bad_burst_len
      $error("gml_axi_mem: burst * (W*8 / AXI_DATA_W) must not exceed 256 AXI4 beats");
    end
    if (BURST_BEATS > 1 && (LINES < 2 || (LINES & (LINES - 1)) != 0)) begin : g_bad_lines
      $error("gml_axi_mem: LINES must be a power of two, at least 2");
    end
    if (WR_IDS < 0 || (WR_IDS > 0 && (BURST_BEATS == 1 || ID_W < $clog2(LINES + WR_IDS)))) begin : g_bad_ids
      $error("gml_axi_mem: WR_IDS > 0 needs BURST_BEATS > 1 and ID_W >= clog2(LINES + WR_IDS)");
    end
    if (MAX_OUT < 1) begin : g_bad_max_out
      $error("gml_axi_mem: MAX_OUT must be at least 1");
    end
    if (USER_W < 0 || USER_W > 32) begin : g_bad_user_w
      $error("gml_axi_mem: USER_W must be in [0, 32]");
    end
  endgenerate

  // Internal wide (VB-bit) AXI stream before optional narrow-bus serialization
  logic [ID_W-1:0]       w_arid, w_rid, w_awid, w_bid;
  logic [MEM_ADDR_W-1:0] w_araddr, w_awaddr;
  logic [7:0]            w_arlen, w_awlen;
  logic                  w_arvalid, w_arready, w_rvalid, w_rlast;
  logic [VB-1:0]         w_rdata, w_wdata;
  logic [1:0]            w_rresp, w_bresp;
  logic                  w_awvalid, w_awready, w_wvalid, w_wready, w_wlast, w_bvalid;
  logic [W-1:0]          w_wstrb;

  assign m_arprot_o   = axprot_i;
  assign m_awprot_o   = axprot_i;
  assign m_arcache_o  = axcache_i;
  assign m_awcache_o  = axcache_i;
  assign m_arqos_o    = axqos_i;
  assign m_awqos_o    = axqos_i;
  assign m_arregion_o = axregion_i;
  assign m_awregion_o = axregion_i;
  assign m_aruser_o   = (USER_W > 0) ? axuser_i : '0;
  assign m_awuser_o   = (USER_W > 0) ? axuser_i : '0;
  if (USER_W == 0) begin : g_unused_axu
    /* verilator lint_off UNUSEDSIGNAL */
    logic unused_axu;
    assign unused_axu = ^{axuser_i, AXUSER};
    /* verilator lint_on UNUSEDSIGNAL */
  end else if (USER_W < 32) begin : g_unused_axu_hi
    /* verilator lint_off UNUSEDSIGNAL */
    logic unused_axu_hi;
    assign unused_axu_hi = ^AXUSER[31:USER_W];
    /* verilator lint_on UNUSEDSIGNAL */
  end
  assign m_arsize_o   = ASIZE;
  assign m_awsize_o   = ASIZE;
  assign m_arburst_o  = 2'b01;
  assign m_awburst_o  = 2'b01;
  assign m_rready_o   = 1'b1;
  assign m_bready_o   = 1'b1;

  if (WR_IDS == 0) begin : g_one_id
    assign w_arid = '0;
    assign w_awid = '0;
    /* verilator lint_off UNUSEDSIGNAL */
    logic unused_axi_id;
    assign unused_axi_id = ^{w_rid, w_bid};
    /* verilator lint_on UNUSEDSIGNAL */
  end

  // ---------------------------------------------------------------- read channel (wide VB)
  logic rd_err, rd_pend;
  if (BURST_BEATS == 1) begin : g_rd_single
    logic                  ar_q, ar_orph_q;
    logic [MEM_ADDR_W-1:0] ar_addr_q;
    logic [TW-1:0]         rt_cnt;
    logic                  rt_full, ar_fire, rd_take;
    assign w_arlen   = 8'd0;
    assign rt_full   = 32'(rt_cnt) >= MAX_OUT;
    assign w_arvalid = ar_q || (rd_req_i && !rt_full);
    assign w_araddr  = ar_q ? ar_addr_q : rd_addr_i;
    assign ar_fire   = w_arvalid && w_arready;
    assign rd_take   = rd_req_i && !rt_full && (!ar_q || !ar_orph_q);
    assign rd_gnt_o  = rd_take && w_arready;

    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        ar_q <= 1'b0; ar_orph_q <= 1'b0; ar_addr_q <= '0;
      end else if (ar_fire) begin
        ar_q <= 1'b0; ar_orph_q <= 1'b0;
      end else if (w_arvalid) begin
        ar_q      <= 1'b1;
        ar_addr_q <= w_araddr;
        ar_orph_q <= ar_orph_q || !rd_req_i;
      end
    end

    logic rt_head, ar_tag;
    logic unused_rt1;
    assign ar_tag = !(ar_q && (ar_orph_q || !rd_req_i));
    /* verilator lint_off PINCONNECTEMPTY */
    gml_fifo #(.WIDTH(1), .DEPTH(MAX_OUT)) u_rtag (
        .clk_i, .rst_ni, .clear_i(1'b0), .test_en_i(1'b0),
        .push_i(ar_fire && !(w_rvalid && (rt_cnt == '0))), .data_i(ar_tag),
        .pop_i({1'b0, w_rvalid && (rt_cnt != '0)}),
        .head0_o(rt_head), .next0_o(), .next1_o(), .head1_o(unused_rt1), .count_o(rt_cnt));
    /* verilator lint_on PINCONNECTEMPTY */
    assign rd_rvalid_o = w_rvalid && ((rt_cnt != '0) ? rt_head : (ar_fire && ar_tag));
    assign rd_rdata_o  = w_rdata;
    assign rd_err      = (rd_rvalid_o && w_rresp[1]) || (w_rvalid && (rt_cnt == '0) && !ar_fire);
    assign rd_pend     = ar_q || (rt_cnt != '0);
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
    assign w_arlen   = 8'(BURST_BEATS - 1);
    assign w_arvalid = ar_q || miss_req;
    assign w_araddr  = ar_q ? ar_addr_q : req_line_addr;
    assign ar_fire   = w_arvalid && w_arready;
    if (WR_IDS == 0) begin : g_r_fifo
      assign r_slot = rf_head;
      assign r_ok   = rf_cnt != '0;
    end else begin : g_r_ids
      assign w_arid = ID_W'(alloc_slot);
      assign r_slot = w_rid[SW-1:0];
      assign r_ok   = l_fill_q[r_slot] && (w_rid < ID_W'(NSLOTS));
      /* verilator lint_off UNUSEDSIGNAL */
      logic unused_rf_head;
      assign unused_rf_head = ^rf_head;
      /* verilator lint_on UNUSEDSIGNAL */
    end
    assign miss_take = (ar_q ? (!ar_orph_q && rd_req_i) : miss_req) && w_arready;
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
        .pop_i({1'b0, w_rvalid && r_ok && r_last}),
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
    assign rd_err      = (ord_ready && lerr_q[32'(ord_slot) * BURST_BEATS + 32'(ord_idx)])
                      || (w_rvalid && !r_ok);
    assign rd_pend     = ar_q || (rf_cnt != '0) || (ord_cnt != '0);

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
        end else if (w_arvalid) begin
          if (!ar_q) ar_vic_q <= vic;
          ar_q      <= 1'b1;
          ar_addr_q <= w_araddr;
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
          end else if (w_rvalid && r_ok && (r_slot == SW'(s))) begin
            ldata_q[(s*BURST_BEATS + 32'(r_idx))*VB +: VB] <= w_rdata;
            lerr_q[s*BURST_BEATS + 32'(r_idx)]             <= w_rresp[1];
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
    assign f_rf_pop = w_rvalid && r_ok && r_last;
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

  // ---------------------------------------------------------------- write channel (wide VB)
  logic wr_err, wr_pend;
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
    assign w_awlen   = 8'd0;
    assign w_awvalid = cur_v && !aw_ok_q;
    assign w_wvalid  = cur_v && !w_ok_q;
    assign w_awaddr  = cur_addr;
    assign w_wdata   = cur_data;
    assign w_wstrb   = cur_be;
    assign w_wlast   = 1'b1;
    assign aw_fire   = w_awvalid && w_awready;
    assign w_fire    = w_wvalid  && w_wready;
    assign wr_all    = cur_v && (aw_ok_q || w_awready) && (w_ok_q || w_wready);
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
          .push_i(wr_all && !(w_bvalid && (wt_cnt == '0))), .data_i(w_tag),
          .pop_i({1'b0, w_bvalid && (wt_cnt != '0)}),
          .head0_o(wt_head), .next0_o(), .next1_o(), .head1_o(unused_wt1), .count_o(wt_cnt));
      /* verilator lint_on PINCONNECTEMPTY */
      assign wr_done_o = w_bvalid && ((wt_cnt != '0) ? wt_head : (wr_all && w_tag));
      assign w_err     = w_bvalid && (wt_cnt == '0) && !wr_all;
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
      assign w_awid  = ID_W'(LINES) + ID_W'(wid_cur);
      assign wt_full = !wid_ok;
      if (LINES + WR_IDS < (1 << ID_W)) begin : g_b_hi
        assign b_in = (w_bid >= ID_W'(LINES)) && (w_bid < ID_W'(LINES + WR_IDS));
      end else begin : g_b_top
        assign b_in = w_bid >= ID_W'(LINES);
      end
      assign b_wid  = WIW'(w_bid - ID_W'(LINES));
      assign b_own  = b_in && wbusy_q[b_wid];
      assign b_same = b_in && wr_all && (wid_cur == b_wid);
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          wbusy_q <= '0; wtag_q <= '0; wid_q <= '0;
        end else begin
          if (cur_v && !wv_q) wid_q <= wid_free;
          for (int i = 0; i < WR_IDS; i++) begin
            if (wr_all && (wid_cur == WIW'(i)) && !(w_bvalid && b_same)) begin
              wbusy_q[i] <= 1'b1;
              wtag_q[i]  <= w_tag;
            end else if (w_bvalid && b_own && (b_wid == WIW'(i))) begin
              wbusy_q[i] <= 1'b0;
            end
          end
        end
      end
      assign wr_done_o = w_bvalid && (b_own ? wtag_q[b_wid] : (b_same && w_tag));
      assign w_err     = w_bvalid && !b_own && !b_same;
      assign wt_any    = |wbusy_q;
    end
    assign wr_err  = (wr_done_o && w_bresp[1]) || w_err;
    assign wr_pend = wv_q || wt_any;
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

    assign w_awvalid = sbuf_v_q && !sbuf_aw_done_q;
    assign w_awaddr  = sbuf_addr_q;
    assign w_awlen   = 8'(sbuf_len_q);
    assign w_wvalid  = sbuf_v_q && !sbuf_w_done_q;
    assign w_wdata   = sbuf_data_q[32'(sbuf_idx_q) * VB +: VB];
    assign w_wstrb   = sbuf_be_q[32'(sbuf_idx_q) * W +: W];
    assign w_wlast   = (sbuf_idx_q == sbuf_len_q);

    assign sbuf_sent     = sbuf_v_q
                        && (sbuf_aw_done_q || (w_awvalid && w_awready))
                        && (sbuf_w_done_q  || (w_wvalid  && w_wready && w_wlast));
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
          .push_i(sbuf_sent && !(w_bvalid && (wt_cnt == '0))), .data_i(sent_beats),
          .pop_i({1'b0, w_bvalid && (wt_cnt != '0)}),
          .head0_o(wt_head), .next0_o(), .next1_o(), .head1_o(unused_wt1), .count_o(wt_cnt));
      /* verilator lint_on PINCONNECTEMPTY */
      assign b_ok    = w_bvalid && ((wt_cnt != '0) || sbuf_sent);
      assign b_beats = (wt_cnt != '0) ? wt_head : sent_beats;
      assign w_err   = w_bvalid && (wt_cnt == '0) && !sbuf_sent;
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
      assign w_awid  = ID_W'(LINES) + ID_W'(sbuf_wid_q);
      assign wt_full = !wid_ok;
      if (LINES + WR_IDS < (1 << ID_W)) begin : g_b_hi
        assign b_in = (w_bid >= ID_W'(LINES)) && (w_bid < ID_W'(LINES + WR_IDS));
      end else begin : g_b_top
        assign b_in = w_bid >= ID_W'(LINES);
      end
      assign b_wid  = WIW'(w_bid - ID_W'(LINES));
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
            end else if (w_bvalid && (b_own || b_same) && (b_wid == WIW'(i))) begin
              walloc_q[i] <= 1'b0;
            end
            if (sbuf_sent && (sbuf_wid_q == WIW'(i)) && !(w_bvalid && b_same)) begin
              wbusy_q[i] <= 1'b1;
            end else if (w_bvalid && b_own && (b_wid == WIW'(i))) begin
              wbusy_q[i] <= 1'b0;
            end
          end
        end
      end
      assign b_ok    = w_bvalid && (b_own || b_same);
      assign b_beats = wcnt_q[32'(b_wid)*WBW +: WBW];
      assign w_err   = w_bvalid && !b_own && !b_same;
      assign wt_any  = |walloc_q;
    end

    assign wr_done_o   = (wdone_q != '0) || b_ok;
    assign b_err_pulse = b_ok && w_bresp[1];
    assign wr_err      = b_err_pulse || w_err;
    assign wr_pend     = (cbuf_cnt_q != '0) || sbuf_v_q || wt_any || (wdone_q != '0);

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
          if (w_awvalid && w_awready) sbuf_aw_done_q <= 1'b1;
          if (w_wvalid && w_wready) begin
            if (w_wlast) sbuf_w_done_q <= 1'b1;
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

  assign bus_err_o = rd_err || wr_err;
  assign pending_o = rd_pend || wr_pend;

  // ---------------------------------------------------------------- optional narrow AXI_DATA_W stage
  if (RATIO == 1) begin : g_axi_wide
    assign m_arid_o    = w_arid;
    assign m_araddr_o  = w_araddr;
    assign m_arlen_o   = w_arlen;
    assign m_arvalid_o = w_arvalid;
    assign w_arready   = m_arready_i;
    assign w_rid       = m_rid_i;
    assign w_rdata     = m_rdata_i;
    assign w_rresp     = m_rresp_i;
    assign w_rlast     = m_rlast_i;
    assign w_rvalid    = m_rvalid_i;

    assign m_awid_o    = w_awid;
    assign m_awaddr_o  = w_awaddr;
    assign m_awlen_o   = w_awlen;
    assign m_awvalid_o = w_awvalid;
    assign w_awready   = m_awready_i;
    assign m_wdata_o   = w_wdata;
    assign m_wstrb_o   = w_wstrb;
    assign m_wlast_o   = w_wlast;
    assign m_wvalid_o  = w_wvalid;
    assign w_wready    = m_wready_i;
    assign w_bid       = m_bid_i;
    assign w_bresp     = m_bresp_i;
    assign w_bvalid    = m_bvalid_i;
  end else begin : g_axi_narrow
    localparam int RSW    = $clog2(RATIO);
    localparam int N_RIDS = (WR_IDS > 0) ? LINES : 1;
    localparam int RIW    = (N_RIDS > 1) ? $clog2(N_RIDS) : 1;

    // AR: multiply beat count by RATIO
    assign m_arid_o    = w_arid;
    assign m_araddr_o  = w_araddr;
    assign m_arlen_o   = 8'((32'(w_arlen) + 1) * RATIO - 1);
    assign m_arvalid_o = w_arvalid;
    assign w_arready   = m_arready_i;

    // R: reassemble RATIO narrow beats per read ID into one wide VB-bit beat
    logic [N_RIDS*(RATIO-1)*AXI_DATA_W-1:0] rsub_data_q;
    logic [N_RIDS*RSW-1:0]                  rsub_cnt_q;
    logic [N_RIDS-1:0]                      rsub_err_q;
    logic [RIW-1:0]                         rid_idx;
    logic [RSW-1:0]                         rcnt_cur;
    logic                                   rid_ok, rsub_last;

    if (WR_IDS > 0) begin : g_n_rids
      assign rid_ok  = m_rid_i < ID_W'(N_RIDS);
      assign rid_idx = m_rid_i[RIW-1:0];
    end else begin : g_n_one_rid
      assign rid_ok  = 1'b1;
      assign rid_idx = '0;
    end
    assign rcnt_cur  = rsub_cnt_q[32'(rid_idx) * RSW +: RSW];
    assign rsub_last = (rcnt_cur == RSW'(RATIO - 1));

    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        rsub_data_q <= '0;
        rsub_cnt_q  <= '0;
        rsub_err_q  <= '0;
      end else if (m_rvalid_i && rid_ok) begin
        if (rsub_last) begin
          rsub_cnt_q[32'(rid_idx) * RSW +: RSW] <= '0;
          rsub_err_q[rid_idx]                   <= 1'b0;
        end else begin
          rsub_data_q[(32'(rid_idx) * (RATIO - 1) + 32'(rcnt_cur)) * AXI_DATA_W +: AXI_DATA_W] <= m_rdata_i;
          rsub_cnt_q[32'(rid_idx) * RSW +: RSW] <= rcnt_cur + RSW'(1);
          rsub_err_q[rid_idx]                   <= rsub_err_q[rid_idx] || m_rresp_i[1];
        end
      end
    end

    assign w_rid    = m_rid_i;
    assign w_rvalid = m_rvalid_i && (!rid_ok || rsub_last);
    assign w_rdata  = {m_rdata_i, rsub_data_q[32'(rid_idx) * (RATIO - 1) * AXI_DATA_W +: (RATIO - 1) * AXI_DATA_W]};
    assign w_rresp  = {(rsub_err_q[rid_idx] || m_rresp_i[1]), 1'b0};
    assign w_rlast  = m_rlast_i;

    // AW + W: multiply beat count by RATIO and slice each wide W beat across w_sub_q = 0..RATIO-1
    logic [RSW-1:0] w_sub_q;
    logic           w_sub_last;
    assign w_sub_last  = (w_sub_q == RSW'(RATIO - 1));
    assign m_awid_o    = w_awid;
    assign m_awaddr_o  = w_awaddr;
    assign m_awlen_o   = 8'((32'(w_awlen) + 1) * RATIO - 1);
    assign m_awvalid_o = w_awvalid;
    assign w_awready   = m_awready_i;

    assign m_wvalid_o  = w_wvalid;
    assign m_wdata_o   = w_wdata[32'(w_sub_q) * AXI_DATA_W +: AXI_DATA_W];
    assign m_wstrb_o   = w_wstrb[32'(w_sub_q) * AB +: AB];
    assign m_wlast_o   = w_wlast && w_sub_last;
    assign w_wready    = m_wready_i && w_sub_last;

    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        w_sub_q <= '0;
      end else if (m_wvalid_o && m_wready_i) begin
        w_sub_q <= w_sub_last ? '0 : (w_sub_q + RSW'(1));
      end
    end

    assign w_bid    = m_bid_i;
    assign w_bresp  = m_bresp_i;
    assign w_bvalid = m_bvalid_i;
  end

  /* verilator lint_off UNUSEDSIGNAL */
  logic unused;
  assign unused = ^{w_rresp[0], w_rlast, w_bresp[0], m_rresp_i[0], m_rlast_i, m_bresp_i[0], flush_i,
                    AXPROT, AXCACHE, AXQOS, AXREGION, AXUSER};
  /* verilator lint_on UNUSEDSIGNAL */

endmodule
