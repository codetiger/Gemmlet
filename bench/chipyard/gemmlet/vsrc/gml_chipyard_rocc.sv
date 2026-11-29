// SPDX-FileCopyrightText: 2026 Harishankar Narayanan
// SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
//
// gml_top_rocc + gml_axi_mem for a Chipyard Rocket SoC (GemmletRoccConfig): custom-0 RoCC
// instructions reach the register port through gml_rocc_regs, and 4-beat AXI4 bursts reach the
// coherent system bus through gml_axi_mem.

module gml_chipyard_rocc #(
    parameter int T          = 8,
    parameter int XLEN       = 64,
    parameter int MID_W      = 3,
    parameter int LINES      = 4,
    parameter int WR_IDS     = 4,
    parameter int FIFO_DEPTH = 8,
    parameter int MAX_OUT    = 16,
    parameter int EPI_LANES  = 4,
    localparam int W  = 2 * T,
    localparam int VB = W * 8
) (
    input  logic             clock,
    input  logic             reset,
    // RoCC command / response
    input  logic             rocc_cmd_valid,
    output logic             rocc_cmd_ready,
    input  logic [6:0]       rocc_cmd_inst_funct,
    input  logic [4:0]       rocc_cmd_inst_rs2,
    input  logic [4:0]       rocc_cmd_inst_rs1,
    input  logic             rocc_cmd_inst_xd,
    input  logic             rocc_cmd_inst_xs1,
    input  logic             rocc_cmd_inst_xs2,
    input  logic [4:0]       rocc_cmd_inst_rd,
    input  logic [6:0]       rocc_cmd_inst_opcode,
    input  logic [XLEN-1:0]  rocc_cmd_rs1,
    input  logic [XLEN-1:0]  rocc_cmd_rs2,
    input  logic [1:0]       rocc_cmd_status_prv,
    output logic             rocc_resp_valid,
    input  logic             rocc_resp_ready,
    output logic [4:0]       rocc_resp_rd,
    output logic [XLEN-1:0]  rocc_resp_data,
    output logic             rocc_busy,
    output logic             rocc_interrupt,
    // AXI4 master (memory), W bytes
    output logic [MID_W-1:0] m_arid,
    output logic [31:0]      m_araddr,
    output logic [7:0]       m_arlen,
    output logic [2:0]       m_arsize,
    output logic [1:0]       m_arburst,
    output logic [2:0]       m_arprot,
    output logic [3:0]       m_arcache,
    output logic [3:0]       m_arqos,
    output logic [3:0]       m_arregion,
    output logic             m_arvalid,
    input  logic             m_arready,
    input  logic [MID_W-1:0] m_rid,
    input  logic [VB-1:0]    m_rdata,
    input  logic [1:0]       m_rresp,
    input  logic             m_rlast,
    input  logic             m_rvalid,
    output logic             m_rready,
    output logic [MID_W-1:0] m_awid,
    output logic [31:0]      m_awaddr,
    output logic [7:0]       m_awlen,
    output logic [2:0]       m_awsize,
    output logic [1:0]       m_awburst,
    output logic [2:0]       m_awprot,
    output logic [3:0]       m_awcache,
    output logic [3:0]       m_awqos,
    output logic [3:0]       m_awregion,
    output logic             m_awvalid,
    input  logic             m_awready,
    output logic [VB-1:0]    m_wdata,
    output logic [W-1:0]     m_wstrb,
    output logic             m_wlast,
    output logic             m_wvalid,
    input  logic             m_wready,
    input  logic [MID_W-1:0] m_bid,
    input  logic [1:0]       m_bresp,
    input  logic             m_bvalid,
    output logic             m_bready
);
  localparam int BEATS = 4;
  logic          rd_req, rd_gnt, rd_rvalid, wr_req, wr_gnt, wr_done, bus_err, flush, axi_pending, irq_unused;
  logic [31:0]   rd_addr, wr_addr;
  logic [VB-1:0] rd_rdata, wr_wdata;
  logic [W-1:0]  wr_be;

  gml_top_rocc #(.T(T), .FIFO_DEPTH(FIFO_DEPTH), .WR_ACK(1'b1), .WR_OUT_MAX(MAX_OUT),
                .EPI_LANES(EPI_LANES), .LOAD_C(1'b1), .XLEN(XLEN)) u_gml (
      .clk_i(clock), .rst_ni(!reset), .test_en_i(1'b0),
      .rocc_cmd_valid_i(rocc_cmd_valid), .rocc_cmd_ready_o(rocc_cmd_ready),
      .rocc_cmd_inst_funct_i(rocc_cmd_inst_funct), .rocc_cmd_inst_rs2_i(rocc_cmd_inst_rs2),
      .rocc_cmd_inst_rs1_i(rocc_cmd_inst_rs1), .rocc_cmd_inst_xd_i(rocc_cmd_inst_xd),
      .rocc_cmd_inst_xs1_i(rocc_cmd_inst_xs1), .rocc_cmd_inst_xs2_i(rocc_cmd_inst_xs2),
      .rocc_cmd_inst_rd_i(rocc_cmd_inst_rd), .rocc_cmd_inst_opcode_i(rocc_cmd_inst_opcode),
      .rocc_cmd_rs1_i(rocc_cmd_rs1), .rocc_cmd_rs2_i(rocc_cmd_rs2),
      .rocc_cmd_status_prv_i(rocc_cmd_status_prv),
      .rocc_resp_valid_o(rocc_resp_valid), .rocc_resp_ready_i(rocc_resp_ready),
      .rocc_resp_rd_o(rocc_resp_rd), .rocc_resp_data_o(rocc_resp_data),
      .rocc_busy_o(rocc_busy), .rocc_interrupt_o(rocc_interrupt), .irq_o(irq_unused),
      .rd_req_o(rd_req), .rd_addr_o(rd_addr), .rd_gnt_i(rd_gnt), .rd_rvalid_i(rd_rvalid), .rd_rdata_i(rd_rdata),
      .wr_req_o(wr_req), .wr_addr_o(wr_addr), .wr_be_o(wr_be), .wr_wdata_o(wr_wdata), .wr_gnt_i(wr_gnt),
      .wr_done_i(wr_done), .bus_err_i(bus_err), .flush_o(flush), .ext_pending_i(axi_pending));

  logic m_aruser_unused, m_awuser_unused;
  gml_axi_mem #(.W(W), .MAX_OUT(MAX_OUT), .BURST_BEATS(BEATS), .ID_W(MID_W),
                .LINES(LINES), .WR_IDS(WR_IDS)) u_axi (
      .clk_i(clock), .rst_ni(!reset),
      .rd_req_i(rd_req), .rd_addr_i(rd_addr), .rd_gnt_o(rd_gnt), .rd_rvalid_o(rd_rvalid), .rd_rdata_o(rd_rdata),
      .wr_req_i(wr_req), .wr_addr_i(wr_addr), .wr_be_i(wr_be), .wr_wdata_i(wr_wdata), .wr_gnt_o(wr_gnt),
      .wr_done_o(wr_done), .bus_err_o(bus_err), .flush_i(flush),
      .axprot_i(3'b000), .axcache_i(4'b0000), .axqos_i(4'b0000), .axregion_i(4'b0000), .axuser_i(1'b0),
      .pending_o(axi_pending),
      .m_arid_o(m_arid), .m_araddr_o(m_araddr), .m_arlen_o(m_arlen), .m_arsize_o(m_arsize),
      .m_arburst_o(m_arburst), .m_arprot_o(m_arprot), .m_arcache_o(m_arcache), .m_arqos_o(m_arqos),
      .m_arregion_o(m_arregion), .m_aruser_o(m_aruser_unused),
      .m_arvalid_o(m_arvalid), .m_arready_i(m_arready), .m_rid_i(m_rid),
      .m_rdata_i(m_rdata), .m_rresp_i(m_rresp), .m_rlast_i(m_rlast), .m_rvalid_i(m_rvalid), .m_rready_o(m_rready),
      .m_awid_o(m_awid), .m_awaddr_o(m_awaddr), .m_awlen_o(m_awlen), .m_awsize_o(m_awsize),
      .m_awburst_o(m_awburst), .m_awprot_o(m_awprot), .m_awcache_o(m_awcache), .m_awqos_o(m_awqos),
      .m_awregion_o(m_awregion), .m_awuser_o(m_awuser_unused),
      .m_awvalid_o(m_awvalid), .m_awready_i(m_awready),
      .m_wdata_o(m_wdata), .m_wstrb_o(m_wstrb), .m_wlast_o(m_wlast), .m_wvalid_o(m_wvalid), .m_wready_i(m_wready),
      .m_bid_i(m_bid), .m_bresp_i(m_bresp), .m_bvalid_i(m_bvalid), .m_bready_o(m_bready));

  int unsigned st_cyc, st_ar, st_aw, st_b, st_rl, st_lat, st_idle, st_rd, st_wr, st_both, st_max;
  int unsigned rd_of, wr_of, ar_t [$];
  logic st_act;
  assign st_act = m_arvalid || m_rvalid || m_awvalid || m_wvalid || m_bvalid || rd_of != 0 || wr_of != 0;
  always_ff @(posedge clock) begin
    if (reset) begin
      st_cyc <= 0; st_ar <= 0; st_aw <= 0; st_b <= 0; st_rl <= 0; st_lat <= 0; st_idle <= 0;
      st_rd <= 0; st_wr <= 0; st_both <= 0; st_max <= 0; rd_of <= 0; wr_of <= 0;
    end else begin
      rd_of <= rd_of + (m_arvalid && m_arready) - (m_rvalid && m_rready && m_rlast);
      wr_of <= wr_of + (m_awvalid && m_awready) - (m_bvalid && m_bready);
      if (st_act) begin
        st_idle <= 0; st_cyc <= st_cyc + 1;
        st_rd <= st_rd + rd_of; st_wr <= st_wr + wr_of;
        if (rd_of != 0 && wr_of != 0) st_both <= st_both + 1;
        if (rd_of + wr_of > st_max) st_max <= rd_of + wr_of;
      end else if (st_cyc != 0) begin
        st_idle <= st_idle + 1;
        if (st_idle == 3000) begin
          $display("gmlbus: cycles=%0d ar=%0d aw=%0d b=%0d mean_rd_inflight=%0d.%02d mean_wr_inflight=%0d.%02d both=%0d max=%0d ar_to_r=%0d.%01d",
                   st_cyc, st_ar, st_aw, st_b, st_rd / st_cyc, (100 * st_rd / st_cyc) % 100, st_wr / st_cyc,
                   (100 * st_wr / st_cyc) % 100, st_both, st_max, st_lat / (st_rl == 0 ? 1 : st_rl),
                   (10 * st_lat / (st_rl == 0 ? 1 : st_rl)) % 10);
          st_cyc <= 0; st_ar <= 0; st_aw <= 0; st_b <= 0; st_rl <= 0; st_lat <= 0; st_rd <= 0; st_wr <= 0;
          st_both <= 0; st_max <= 0;
        end
      end
      if (m_arvalid && m_arready) begin st_ar <= st_ar + 1; ar_t.push_back(st_cyc); end
      if (m_awvalid && m_awready) st_aw <= st_aw + 1;
      if (m_bvalid && m_bready) st_b <= st_b + 1;
      if (m_rvalid && m_rready && m_rlast) begin
        st_rl <= st_rl + 1; st_lat <= st_lat + (st_cyc - ar_t.pop_front()) - (BEATS - 1);
      end
    end
  end

  /* verilator lint_off UNUSEDSIGNAL */
  logic unused;
  assign unused = ^{irq_unused, m_aruser_unused, m_awuser_unused};
  /* verilator lint_on UNUSEDSIGNAL */
endmodule
