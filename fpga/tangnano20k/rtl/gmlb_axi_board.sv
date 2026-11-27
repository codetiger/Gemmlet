// SPDX-FileCopyrightText: 2026 Harishankar Narayanan
// SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
//
// Gemmlet on the Tang Nano 20K through its AXI adapters: gml_top_axi (AXI4-Lite registers,
// gml_axi_mem as the AXI4 memory master) with the board's SDRAM as memory (gmlb_axi_sdram,
// gmlb_sdram), and the same UART bridge as gmlb_board. It is the hardware check of gml_axi_mem and
// gml_axil_regs: rtl/ is unchanged. The SDRAM's latency varies (refresh, one word in flight), so
// the host checks results, the error code and the PERF counters other than cycles
// (fpga/tangnano20k/host/gml_board.py, PING version 2).
//
// gmlb_axi_top is the pin-level top (SDRAM clock and DQ tristate); this module has the DQ split so
// that the Verilator board simulation can attach an SDRAM model (fpga/tangnano20k/sim/gmlb_sdram_model.sv).
//
// LEDs (low lights): 0 heartbeat, 1 a byte arrived (toggles), 2 memory traffic, 3 irq_o, 4 a
// frame was rejected (sticky), 5 SDRAM init done.

module gmlb_axi_board #(
    parameter int CLK_HZ      = 27_000_000,
    parameter int BAUD        = 115_200,
    parameter int T           = 4,
    parameter int BANKS       = 2,
    parameter int FIFO_DEPTH  = 4,
    parameter int MACQ_DEPTH  = 3,
    parameter int EPI_LANES   = 0,
    parameter bit LOAD_C      = 1'b1,
    parameter int MAX_OUT     = 4,
    parameter int BURST_BEATS = 1,
    parameter int LINES       = 4,
    parameter int RD_CAP      = 2
) (
    input  logic        clk_i,
    input  logic        key_i,
    input  logic        uart_rx_i,
    output logic        uart_tx_o,
    output logic [5:0]  led_no,
    output logic        sd_cke_o,
    output logic        sd_cs_no,
    output logic        sd_ras_no,
    output logic        sd_cas_no,
    output logic        sd_we_no,
    output logic [1:0]  sd_ba_o,
    output logic [10:0] sd_addr_o,
    output logic [3:0]  sd_dqm_o,
    output logic [31:0] sd_dq_o,
    output logic        sd_dq_oe_o,
    input  logic [31:0] sd_dq_i
);
  localparam int W   = 2 * T;
  localparam int VB  = 8 * W;
  localparam int DIV = (CLK_HZ + BAUD / 2) / BAUD;
  if (W != 8) begin : g_bad_w
    $error("gmlb_axi_board: the SDRAM slave is 64 bits wide (T = 4)");
  end

  logic [3:0] por_q = '0;
  logic       rst_n;
  always_ff @(posedge clk_i) if (por_q != 4'hf) por_q <= por_q + 4'd1;
  assign rst_n = (por_q == 4'hf);

  // ---------------------------------------------------------------- core with AXI adapters
  logic        s_awvalid, s_awready, s_wvalid, s_wready, s_bvalid, s_arvalid, s_arready, s_rvalid;
  logic [11:0] s_awaddr, s_araddr;
  logic [31:0] s_wdata, s_rdata;
  logic [1:0]  s_bresp, s_rresp;
  logic        irq;
  logic        m_arid, m_rid, m_awid, m_bid;
  logic [31:0] m_araddr, m_awaddr;
  logic [7:0]  m_arlen, m_awlen;
  logic [2:0]  m_arsize, m_awsize, m_arprot, m_awprot;
  logic [1:0]  m_arburst, m_awburst, m_rresp, m_bresp;
  logic [3:0]  m_arcache, m_awcache, m_arqos, m_awqos, m_arregion, m_awregion;
  logic        m_arvalid, m_arready, m_rlast, m_rvalid, m_rready, m_awvalid, m_awready;
  logic        m_wlast, m_wvalid, m_wready, m_bvalid, m_bready;
  logic [VB-1:0] m_rdata, m_wdata;
  logic [W-1:0]  m_wstrb;
  gml_top_axi #(.T(T), .BANKS(BANKS), .FIFO_DEPTH(FIFO_DEPTH), .MACQ_DEPTH(MACQ_DEPTH), .CLK_GATE(1'b0),
               .EPI_LANES(EPI_LANES), .LOAD_C(LOAD_C), .MAX_OUT(MAX_OUT), .BURST_BEATS(BURST_BEATS), .LINES(LINES)) u_gml (
      .clk_i, .rst_ni(rst_n),
      .s_awaddr_i(s_awaddr), .s_awprot_i(3'b000), .s_awvalid_i(s_awvalid), .s_awready_o(s_awready),
      .s_wdata_i(s_wdata), .s_wstrb_i(4'hf), .s_wvalid_i(s_wvalid), .s_wready_o(s_wready),
      .s_bresp_o(s_bresp), .s_bvalid_o(s_bvalid), .s_bready_i(1'b1),
      .s_araddr_i(s_araddr), .s_arprot_i(3'b000), .s_arvalid_i(s_arvalid), .s_arready_o(s_arready),
      .s_rdata_o(s_rdata), .s_rresp_o(s_rresp), .s_rvalid_o(s_rvalid), .s_rready_i(1'b1),
      .irq_o(irq),
      .m_arid_o(m_arid), .m_araddr_o(m_araddr), .m_arlen_o(m_arlen), .m_arsize_o(m_arsize),
      .m_arburst_o(m_arburst), .m_arprot_o(m_arprot), .m_arcache_o(m_arcache), .m_arqos_o(m_arqos),
      .m_arregion_o(m_arregion), .m_aruser_o(), .m_arvalid_o(m_arvalid), .m_arready_i(m_arready),
      .m_rid_i(m_rid), .m_rdata_i(m_rdata), .m_rresp_i(m_rresp), .m_rlast_i(m_rlast), .m_rvalid_i(m_rvalid),
      .m_rready_o(m_rready),
      .m_awid_o(m_awid), .m_awaddr_o(m_awaddr), .m_awlen_o(m_awlen), .m_awsize_o(m_awsize),
      .m_awburst_o(m_awburst), .m_awprot_o(m_awprot), .m_awcache_o(m_awcache), .m_awqos_o(m_awqos),
      .m_awregion_o(m_awregion), .m_awuser_o(), .m_awvalid_o(m_awvalid), .m_awready_i(m_awready),
      .m_wdata_o(m_wdata), .m_wstrb_o(m_wstrb), .m_wlast_o(m_wlast), .m_wvalid_o(m_wvalid), .m_wready_i(m_wready),
      .m_bid_i(m_bid), .m_bresp_i(m_bresp), .m_bvalid_i(m_bvalid), .m_bready_o(m_bready), .test_en_i(1'b0));

  // ---------------------------------------------------------------- SDRAM behind an AXI4 slave
  logic        h_req, h_we, h_gnt, h_rvalid, sd_req, sd_we, sd_gnt, sd_rvalid, sd_ready;
  logic [16:0] h_addr;
  logic [7:0]  h_wdata, h_rdata, sd_be;
  logic [19:0] sd_addr;
  logic [63:0] sd_wdata, sd_rdata;
  gmlb_axi_sdram #(.ID_W(1)) u_slv (
      .clk_i, .rst_ni(rst_n),
      .s_arid_i(m_arid), .s_araddr_i(m_araddr), .s_arlen_i(m_arlen), .s_arvalid_i(m_arvalid),
      .s_arready_o(m_arready), .s_rid_o(m_rid), .s_rdata_o(m_rdata), .s_rresp_o(m_rresp), .s_rlast_o(m_rlast),
      .s_rvalid_o(m_rvalid), .s_rready_i(m_rready),
      .s_awid_i(m_awid), .s_awaddr_i(m_awaddr), .s_awlen_i(m_awlen), .s_awvalid_i(m_awvalid),
      .s_awready_o(m_awready), .s_wdata_i(m_wdata), .s_wstrb_i(m_wstrb), .s_wvalid_i(m_wvalid),
      .s_wready_o(m_wready), .s_bid_o(m_bid), .s_bresp_o(m_bresp), .s_bvalid_o(m_bvalid), .s_bready_i(m_bready),
      .h_req_i(h_req), .h_we_i(h_we), .h_addr_i({6'd0, h_addr}), .h_wdata_i(h_wdata),
      .h_gnt_o(h_gnt), .h_rvalid_o(h_rvalid), .h_rdata_o(h_rdata),
      .m_req_o(sd_req), .m_we_o(sd_we), .m_addr_o(sd_addr), .m_wdata_o(sd_wdata), .m_be_o(sd_be),
      .m_gnt_i(sd_gnt), .m_rvalid_i(sd_rvalid), .m_rdata_i(sd_rdata));
  gmlb_sdram #(.CLK_HZ(CLK_HZ), .RD_CAP(RD_CAP)) u_sdram (
      .clk_i, .rst_ni(rst_n), .req_i(sd_req), .we_i(sd_we), .addr_i(sd_addr), .wdata_i(sd_wdata),
      .be_i(sd_be), .gnt_o(sd_gnt), .rvalid_o(sd_rvalid), .rdata_o(sd_rdata), .ready_o(sd_ready),
      .sd_cke_o, .sd_cs_no, .sd_ras_no, .sd_cas_no, .sd_we_no, .sd_ba_o, .sd_addr_o, .sd_dqm_o,
      .sd_dq_o, .sd_dq_oe_o, .sd_dq_i);

  // ---------------------------------------------------------------- register port: bridge -> AXI4-Lite
  // The bridge pulses reg_req for one cycle and waits for reg_rvalid on a read only; its next
  // request comes a whole UART frame later, so one transaction is in flight at a time.
  logic        reg_req, reg_we, reg_rvalid;
  logic [11:0] reg_addr;
  logic [31:0] reg_wdata, reg_rdata;
  logic        aw_q, w_q, ar_q;
  logic [11:0] ra_q;
  logic [31:0] rw_q;
  assign s_awvalid = aw_q;
  assign s_wvalid  = w_q;
  assign s_arvalid = ar_q;
  assign s_awaddr  = ra_q;
  assign s_araddr  = ra_q;
  assign s_wdata   = rw_q;
  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) begin
      aw_q <= 1'b0; w_q <= 1'b0; ar_q <= 1'b0; ra_q <= '0; rw_q <= '0; reg_rvalid <= 1'b0; reg_rdata <= '0;
    end else begin
      reg_rvalid <= 1'b0;
      if (reg_req) begin
        ra_q <= reg_addr;
        rw_q <= reg_wdata;
        if (reg_we) begin aw_q <= 1'b1; w_q <= 1'b1; end
        else ar_q <= 1'b1;
      end
      if (aw_q && s_awready) aw_q <= 1'b0;
      if (w_q && s_wready) w_q <= 1'b0;
      if (ar_q && s_arready) ar_q <= 1'b0;
      if (s_rvalid) begin
        reg_rvalid <= 1'b1;
        reg_rdata  <= s_rdata;
      end
    end
  end

  // ---------------------------------------------------------------- host link
  logic       rx_v, rx_ferr, tx_v, tx_rdy, ferr, h_req_rd;
  logic [7:0] rx_d, tx_d;
  assign h_req = h_we || h_req_rd;
  gmlb_uart_rx #(.DIV(DIV)) u_rx (.clk_i, .rst_ni(rst_n), .rx_i(uart_rx_i), .valid_o(rx_v), .data_o(rx_d),
                                  .frame_err_o(rx_ferr));
  gmlb_uart_tx #(.DIV(DIV)) u_tx (.clk_i, .rst_ni(rst_n), .valid_i(tx_v), .data_i(tx_d), .ready_o(tx_rdy),
                                  .tx_o(uart_tx_o));
  gmlb_bridge #(.CLK_HZ(CLK_HZ), .MEM_KIB(64), .MEM_ACK(1'b1), .VERSION(2)) u_br (
      .clk_i, .rst_ni(rst_n), .rx_valid_i(rx_v), .rx_data_i(rx_d), .tx_valid_o(tx_v), .tx_data_o(tx_d),
      .tx_ready_i(tx_rdy), .reg_req_o(reg_req), .reg_we_o(reg_we), .reg_addr_o(reg_addr),
      .reg_wdata_o(reg_wdata), .reg_rvalid_i(reg_rvalid), .reg_rdata_i(reg_rdata),
      .mem_we_o(h_we), .mem_re_o(h_req_rd), .mem_addr_o(h_addr), .mem_wdata_o(h_wdata), .mem_rdata_i(h_rdata),
      .mem_rvalid_i(h_rvalid), .mem_wr_busy_i(!h_gnt), .mem_rd_busy_i(!h_gnt), .frame_err_o(ferr));

  // ---------------------------------------------------------------- LEDs
  logic [24:0] hb_q;
  logic [21:0] act_q;
  logic        tog_q, ferr_q;
  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) begin
      hb_q <= '0; act_q <= '0; tog_q <= 1'b0; ferr_q <= 1'b0;
    end else begin
      hb_q <= hb_q + 25'd1;
      if (sd_req && sd_gnt) act_q <= '1;
      else if (act_q != '0) act_q <= act_q - 22'd1;
      if (rx_v) tog_q <= !tog_q;
      if (ferr || rx_ferr) ferr_q <= 1'b1;
    end
  end
  assign led_no = ~{sd_ready, ferr_q, irq, act_q != '0, tog_q, hb_q[24]};

  /* verilator lint_off UNUSEDSIGNAL */
  logic unused;
  assign unused = ^{key_i, s_bresp, s_bvalid, s_rresp, m_arsize, m_arburst, m_arprot, m_arcache, m_arqos,
                    m_arregion, m_awsize, m_awburst, m_awprot, m_awcache, m_awqos, m_awregion, m_wlast};
  /* verilator lint_on UNUSEDSIGNAL */
endmodule

// Pin-level top: the in-package SDRAM's pins have fixed names (the Gowin tools and Apicula
// place them by name, no constraints needed). The SDRAM clock is the inverted system clock.
module gmlb_axi_top #(
    parameter int BANKS       = 2,
    parameter int EPI_LANES   = 0,
    parameter bit LOAD_C      = 1'b1,
    parameter int BURST_BEATS = 1,
    parameter int LINES       = 4,
    parameter int RD_CAP      = 2
) (
    input  logic        clk_i,
    input  logic        key_i,
    input  logic        uart_rx_i,
    output logic        uart_tx_o,
    output logic [5:0]  led_no,
    output logic        O_sdram_clk,
    output logic        O_sdram_cke,
    output logic        O_sdram_cs_n,
    output logic        O_sdram_cas_n,
    output logic        O_sdram_ras_n,
    output logic        O_sdram_wen_n,
    output logic [3:0]  O_sdram_dqm,
    output logic [10:0] O_sdram_addr,
    output logic [1:0]  O_sdram_ba,
    inout  wire  [31:0] IO_sdram_dq
);
  logic [31:0] dq_o;
  logic        dq_oe;
  assign O_sdram_clk = ~clk_i;
  assign IO_sdram_dq = dq_oe ? dq_o : 32'bz;
  gmlb_axi_board #(.BANKS(BANKS), .EPI_LANES(EPI_LANES), .LOAD_C(LOAD_C),
                  .BURST_BEATS(BURST_BEATS), .LINES(LINES), .RD_CAP(RD_CAP)) u_board (
      .clk_i, .key_i, .uart_rx_i, .uart_tx_o, .led_no,
      .sd_cke_o(O_sdram_cke), .sd_cs_no(O_sdram_cs_n), .sd_ras_no(O_sdram_ras_n), .sd_cas_no(O_sdram_cas_n),
      .sd_we_no(O_sdram_wen_n), .sd_ba_o(O_sdram_ba), .sd_addr_o(O_sdram_addr), .sd_dqm_o(O_sdram_dqm),
      .sd_dq_o(dq_o), .sd_dq_oe_o(dq_oe), .sd_dq_i(IO_sdram_dq));
endmodule
