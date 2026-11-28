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
// The read channel is gml_axi_rd, the write channel gml_axi_wr and the narrow-bus stage
// gml_axi_narrow; this module holds the parameter checks, the sidebands and the port glue.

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


  // ---------------------------------------------------------------- read and write channels (wide VB)
  logic rd_err, rd_pend, wr_err, wr_pend;
  gml_axi_rd #(.W(W), .MEM_ADDR_W(MEM_ADDR_W), .MAX_OUT(MAX_OUT), .BURST_BEATS(BURST_BEATS), .ID_W(ID_W),
               .LINES(LINES), .WR_IDS(WR_IDS)) u_rd (
      .clk_i, .rst_ni, .flush_i,
      .rd_req_i, .rd_addr_i, .rd_gnt_o, .rd_rvalid_o, .rd_rdata_o, .wr_req_i, .wr_addr_i,
      .err_o(rd_err), .pend_o(rd_pend),
      .m_arid_o(w_arid), .m_araddr_o(w_araddr), .m_arlen_o(w_arlen), .m_arvalid_o(w_arvalid),
      .m_arready_i(w_arready), .m_rid_i(w_rid), .m_rdata_i(w_rdata), .m_rresp_i(w_rresp),
      .m_rlast_i(w_rlast), .m_rvalid_i(w_rvalid));
  gml_axi_wr #(.W(W), .MEM_ADDR_W(MEM_ADDR_W), .MAX_OUT(MAX_OUT), .WR_BURST_BEATS(WR_BURST_BEATS),
               .ID_W(ID_W), .LINES(LINES), .WR_IDS(WR_IDS)) u_wr (
      .clk_i, .rst_ni, .flush_i,
      .wr_req_i, .wr_addr_i, .wr_be_i, .wr_wdata_i, .wr_gnt_o, .wr_done_o,
      .err_o(wr_err), .pend_o(wr_pend),
      .m_awid_o(w_awid), .m_awaddr_o(w_awaddr), .m_awlen_o(w_awlen), .m_awvalid_o(w_awvalid),
      .m_awready_i(w_awready), .m_wdata_o(w_wdata), .m_wstrb_o(w_wstrb), .m_wlast_o(w_wlast),
      .m_wvalid_o(w_wvalid), .m_wready_i(w_wready), .m_bid_i(w_bid), .m_bresp_i(w_bresp),
      .m_bvalid_i(w_bvalid));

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
    gml_axi_narrow #(.W(W), .AXI_DATA_W(AXI_DATA_W), .MEM_ADDR_W(MEM_ADDR_W), .ID_W(ID_W), .LINES(LINES),
                     .WR_IDS(WR_IDS)) u_narrow (
        .clk_i, .rst_ni,
        .s_arid_i(w_arid), .s_araddr_i(w_araddr), .s_arlen_i(w_arlen), .s_arvalid_i(w_arvalid),
        .s_arready_o(w_arready), .s_rid_o(w_rid), .s_rdata_o(w_rdata), .s_rresp_o(w_rresp),
        .s_rlast_o(w_rlast), .s_rvalid_o(w_rvalid),
        .s_awid_i(w_awid), .s_awaddr_i(w_awaddr), .s_awlen_i(w_awlen), .s_awvalid_i(w_awvalid),
        .s_awready_o(w_awready), .s_wdata_i(w_wdata), .s_wstrb_i(w_wstrb), .s_wlast_i(w_wlast),
        .s_wvalid_i(w_wvalid), .s_wready_o(w_wready), .s_bid_o(w_bid), .s_bresp_o(w_bresp),
        .s_bvalid_o(w_bvalid),
        .m_arid_o, .m_araddr_o, .m_arlen_o, .m_arvalid_o, .m_arready_i,
        .m_rid_i, .m_rdata_i, .m_rresp_i, .m_rlast_i, .m_rvalid_i,
        .m_awid_o, .m_awaddr_o, .m_awlen_o, .m_awvalid_o, .m_awready_i,
        .m_wdata_o, .m_wstrb_o, .m_wlast_o, .m_wvalid_o, .m_wready_i,
        .m_bid_i, .m_bresp_i, .m_bvalid_i);
  end

  /* verilator lint_off UNUSEDSIGNAL */
  logic unused;
  assign unused = ^{AXPROT, AXCACHE, AXQOS, AXREGION, AXUSER};
  /* verilator lint_on UNUSEDSIGNAL */

endmodule
