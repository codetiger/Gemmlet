// SPDX-FileCopyrightText: 2026 Harishankar Narayanan
// SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
//
// gml_top for an AXI SoC: AXI4-Lite register slave (gml_axil_regs) and an AXI4 memory master
// (gml_axi_mem) with configurable AXI_DATA_W, read bursts (BURST_BEATS), coalesced write bursts
// (WR_BURST_BEATS), multi-ID reordering (WR_IDS), 64-bit physical addressing (MEM_ADDR_W),
// commercial NoC/IOMMU sideband AxUSER (USER_W, AXUSER, 0x03C), and runtime CSR-configurable
// AxPROT/AxCACHE/AxQOS/AxREGION (0x038, resetting to AXPROT/AXCACHE/AXQOS/AXREGION).

module gml_top_axi #(
    parameter int T              = 8,
    parameter int BANKS          = 2,
    parameter int K_DEPTH        = 1,
    parameter int FIFO_DEPTH     = 8,
    parameter int MACQ_DEPTH     = 4,
    parameter bit SHARED_PORT    = 1'b0,
    parameter int PROG_BYTES     = 64,
    parameter bit CLK_GATE       = 1'b1,
    parameter bit ROOT_CG        = 1'b0,
    parameter int MAX_OUT        = 16,
    parameter int WR_OUT_MAX     = MAX_OUT,
    parameter int PANEL_BYTES    = 0,
    parameter int MAC_PIPE       = 2,
    parameter bit PERF           = 1'b1,
    parameter int EPI_LANES      = 0,
    parameter bit LOAD_C         = 1'b0,
    parameter int MEM_ADDR_W     = 32,
    parameter int AXI_DATA_W     = 2 * T * K_DEPTH * 8,
    parameter int BURST_BEATS    = 1,
    parameter int WR_BURST_BEATS = 1,
    parameter int ID_W           = 1,
    parameter int LINES          = 4,
    parameter int WR_IDS         = 0,
    parameter int USER_W         = 0,
    parameter int AXPROT         = 0,
    parameter int AXCACHE        = 0,
    parameter int AXQOS          = 0,
    parameter int AXREGION       = 0,
    parameter int AXUSER         = 0,
    parameter int ADDR_W         = 12,
    parameter bit CHECK_PROT     = 1'b0,
    localparam int W  = 2 * T * K_DEPTH,
    localparam int VB = W * 8,
    localparam int AB = AXI_DATA_W / 8,
    localparam int UW = (USER_W > 0) ? USER_W : 1
) (
    input  logic                    clk_i,
    input  logic                    rst_ni,
    // AXI4-Lite slave (registers, spec 6.4)
    input  logic [ADDR_W-1:0]       s_awaddr_i,
    input  logic [2:0]              s_awprot_i,
    input  logic                    s_awvalid_i,
    output logic                    s_awready_o,
    input  logic [31:0]             s_wdata_i,
    input  logic [3:0]              s_wstrb_i,
    input  logic                    s_wvalid_i,
    output logic                    s_wready_o,
    output logic [1:0]              s_bresp_o,
    output logic                    s_bvalid_o,
    input  logic                    s_bready_i,
    input  logic [ADDR_W-1:0]       s_araddr_i,
    input  logic [2:0]              s_arprot_i,
    input  logic                    s_arvalid_i,
    output logic                    s_arready_o,
    output logic [31:0]             s_rdata_o,
    output logic [1:0]              s_rresp_o,
    output logic                    s_rvalid_o,
    input  logic                    s_rready_i,
    output logic                    irq_o,
    // AXI4 master (memory, AXI_DATA_W bits)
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
    output logic                    m_bready_o,
`ifndef GML_NO_PORT_DEFAULTS
    input  logic                    test_en_i = 1'b0
`else
    input  logic                    test_en_i
`endif
);
  logic                  reg_req, reg_gnt, reg_we, reg_rvalid;
  logic [11:0]           reg_addr;
  logic [3:0]            reg_be;
  logic [31:0]           reg_wdata, reg_rdata, top_rdata;
  logic                  rd_req, rd_gnt, rd_rvalid, wr_req, wr_gnt, wr_done, bus_err, flush, axi_pending, idle;
  logic [MEM_ADDR_W-1:0] rd_addr, wr_addr;
  logic [VB-1:0]         rd_rdata, wr_wdata;
  logic [W-1:0]          wr_be;
  logic [15:0]           mem_attr;
  logic [UW-1:0]         mem_user;
  /* verilator lint_off UNUSEDSIGNAL */
  logic                  unused_attr_b3;
  assign unused_attr_b3 = mem_attr[3];
  /* verilator lint_on UNUSEDSIGNAL */

  gml_axil_regs #(.ADDR_W(ADDR_W), .CHECK_PROT(CHECK_PROT)) u_axil (
      .clk_i, .rst_ni,
      .s_awaddr_i, .s_awprot_i, .s_awvalid_i, .s_awready_o,
      .s_wdata_i, .s_wstrb_i, .s_wvalid_i, .s_wready_o,
      .s_bresp_o, .s_bvalid_o, .s_bready_i,
      .s_araddr_i, .s_arprot_i, .s_arvalid_i, .s_arready_o,
      .s_rdata_o, .s_rresp_o, .s_rvalid_o, .s_rready_i,
      .reg_req_o(reg_req), .reg_gnt_i(reg_gnt), .reg_addr_o(reg_addr), .reg_we_o(reg_we),
      .reg_be_o(reg_be), .reg_wdata_o(reg_wdata), .reg_rvalid_i(reg_rvalid), .reg_rdata_i(reg_rdata));

  gml_top #(.T(T), .BANKS(BANKS), .K_DEPTH(K_DEPTH), .FIFO_DEPTH(FIFO_DEPTH), .MACQ_DEPTH(MACQ_DEPTH),
            .SHARED_PORT(SHARED_PORT), .PROG_BYTES(PROG_BYTES),
            .CLK_GATE(CLK_GATE), .ROOT_CG(ROOT_CG), .WR_ACK(1'b1), .WR_OUT_MAX(WR_OUT_MAX),
            .PANEL_BYTES(PANEL_BYTES), .MAC_PIPE(MAC_PIPE), .PERF(PERF), .EPI_LANES(EPI_LANES),
            .LOAD_C(LOAD_C), .MEM_ADDR_W(MEM_ADDR_W)) u_gml (
      .clk_i, .rst_ni, .test_en_i,
      .reg_req_i(reg_req), .reg_gnt_o(reg_gnt), .reg_addr_i(reg_addr), .reg_we_i(reg_we),
      .reg_be_i(reg_be), .reg_wdata_i(reg_wdata), .reg_rvalid_o(reg_rvalid), .reg_rdata_o(top_rdata),
      .irq_o,
      .rd_req_o(rd_req), .rd_addr_o(rd_addr), .rd_gnt_i(rd_gnt), .rd_rvalid_i(rd_rvalid), .rd_rdata_i(rd_rdata),
      .wr_req_o(wr_req), .wr_addr_o(wr_addr), .wr_be_o(wr_be), .wr_wdata_o(wr_wdata), .wr_gnt_i(wr_gnt),
      .wr_done_i(wr_done), .bus_err_i(bus_err), .flush_o(flush),
      .idle_o(idle), .ext_pending_i(axi_pending));

  // MEM_ATTR (0x038), MEM_USER (0x03C) and their HW_CONFIG3 bits, beside gml_top's register port
  gml_attr_regs #(.USER_W(USER_W), .AXPROT(AXPROT), .AXCACHE(AXCACHE), .AXQOS(AXQOS),
                  .AXREGION(AXREGION), .AXUSER(AXUSER)) u_attr (
      .clk_i, .rst_ni,
      .reg_req_i(reg_req), .reg_addr_i(reg_addr), .reg_we_i(reg_we), .reg_be_i(reg_be), .reg_wdata_i(reg_wdata),
      .reg_rdata_i(top_rdata), .reg_rdata_o(reg_rdata), .idle_i(idle),
      .mem_attr_o(mem_attr), .mem_user_o(mem_user));

  gml_axi_mem #(.W(W), .AXI_DATA_W(AXI_DATA_W), .MEM_ADDR_W(MEM_ADDR_W), .MAX_OUT(MAX_OUT),
                .BURST_BEATS(BURST_BEATS), .WR_BURST_BEATS(WR_BURST_BEATS), .ID_W(ID_W),
                .LINES(LINES), .WR_IDS(WR_IDS), .USER_W(USER_W),
                .AXPROT(AXPROT), .AXCACHE(AXCACHE), .AXQOS(AXQOS), .AXREGION(AXREGION), .AXUSER(AXUSER)) u_axi (
      .clk_i, .rst_ni,
      .rd_req_i(rd_req), .rd_addr_i(rd_addr), .rd_gnt_o(rd_gnt), .rd_rvalid_o(rd_rvalid), .rd_rdata_o(rd_rdata),
      .wr_req_i(wr_req), .wr_addr_i(wr_addr), .wr_be_i(wr_be), .wr_wdata_i(wr_wdata), .wr_gnt_o(wr_gnt),
      .wr_done_o(wr_done), .bus_err_o(bus_err), .flush_i(flush),
      .axprot_i(mem_attr[2:0]), .axcache_i(mem_attr[7:4]), .axqos_i(mem_attr[11:8]),
      .axregion_i(mem_attr[15:12]), .axuser_i(mem_user), .pending_o(axi_pending),
      .m_arid_o, .m_araddr_o, .m_arlen_o, .m_arsize_o, .m_arburst_o,
      .m_arprot_o, .m_arcache_o, .m_arqos_o, .m_arregion_o, .m_aruser_o,
      .m_arvalid_o, .m_arready_i, .m_rid_i,
      .m_rdata_i, .m_rresp_i, .m_rlast_i, .m_rvalid_i, .m_rready_o,
      .m_awid_o, .m_awaddr_o, .m_awlen_o, .m_awsize_o, .m_awburst_o,
      .m_awprot_o, .m_awcache_o, .m_awqos_o, .m_awregion_o, .m_awuser_o,
      .m_awvalid_o, .m_awready_i,
      .m_wdata_o, .m_wstrb_o, .m_wlast_o, .m_wvalid_o, .m_wready_i,
      .m_bid_i, .m_bresp_i, .m_bvalid_i, .m_bready_o);

endmodule
