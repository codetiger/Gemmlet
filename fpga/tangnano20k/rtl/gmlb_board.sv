// SPDX-FileCopyrightText: 2026 Harishankar Narayanan
// SPDX-License-Identifier: Apache-2.0 WITH SHL-2.1
//
// Gemmlet on the Sipeed Tang Nano 20K: gml_top (T = 4 by default) with an on-chip operand memory
// and a UART command bridge to the host (gmlb_bridge; fpga/tangnano20k/host/gml_board.py). Not part of the
// core: rtl/ is unchanged and the core runs exactly as in the regression.
//
// Memory: MEM_KIB of block RAM as W byte lanes, one W-byte word per address. The core's read
// port (port A) and write port (port B) are always granted; a read returns its word the next
// cycle (the regression's SRAM latency 1, model mem_latency 2) and a write lands in its grant
// cycle. The host reaches the same ports, one byte at a time, only in cycles the core does not
// use them.
//
// LEDs (low lights): 0 heartbeat, 1 a byte arrived (toggles), 2 memory traffic, 3 irq_o, 4 a
// frame was rejected (sticky), 5 a UART framing error (sticky).

module gmlb_board #(
    parameter int CLK_HZ      = 27_000_000,
    parameter int BAUD        = 115_200,
    parameter int MEM_KIB     = 64,
    parameter int T           = 4,
    parameter int FIFO_DEPTH  = 4,
    parameter int MACQ_DEPTH  = 3,
    parameter int EPI_LANES   = 0
) (
    input  logic       clk_i,
    input  logic       key_i,
    input  logic       uart_rx_i,
    output logic       uart_tx_o,
    output logic [5:0] led_no
);
  localparam int W     = 2 * T;                           // port width in bytes
  localparam int LW    = $clog2(W);
  localparam int WORDS = MEM_KIB * 1024 / W;
  localparam int AW    = $clog2(WORDS);
  localparam int DIV   = (CLK_HZ + BAUD / 2) / BAUD;

  // power-on reset
  logic [3:0] por_q = '0;
  logic       rst_n;
  always_ff @(posedge clk_i) if (por_q != 4'hf) por_q <= por_q + 4'd1;
  assign rst_n = (por_q == 4'hf);

  // ---------------------------------------------------------------- core
  logic          reg_req, reg_we, reg_gnt, reg_rvalid, irq;
  logic [11:0]   reg_addr;
  logic [31:0]   reg_wdata, reg_rdata;
  logic          rd_req, rd_rvalid_q, wr_req, flush;
  logic [31:0]   rd_addr, wr_addr;
  logic [W*8-1:0] rd_rdata, wr_wdata;
  logic [W-1:0]  wr_be;
  gml_top #(.T(T), .FIFO_DEPTH(FIFO_DEPTH), .MACQ_DEPTH(MACQ_DEPTH), .CLK_GATE(1'b0),
           .EPI_LANES(EPI_LANES)) u_gml (
      .clk_i, .rst_ni(rst_n),
      .reg_req_i(reg_req), .reg_gnt_o(reg_gnt), .reg_addr_i(reg_addr), .reg_we_i(reg_we),
      .reg_be_i(4'hf), .reg_wdata_i(reg_wdata), .reg_rvalid_o(reg_rvalid), .reg_rdata_o(reg_rdata),
      .irq_o(irq),
      .rd_req_o(rd_req), .rd_addr_o(rd_addr), .rd_gnt_i(1'b1), .rd_rvalid_i(rd_rvalid_q),
      .rd_rdata_i(rd_rdata),
      .wr_req_o(wr_req), .wr_addr_o(wr_addr), .wr_be_o(wr_be), .wr_wdata_o(wr_wdata),
      .wr_gnt_i(1'b1), .wr_done_i(1'b0), .bus_err_i(1'b0), .flush_o(flush), .ext_pending_i(1'b0));

  // ---------------------------------------------------------------- operand memory
  logic        h_we, h_re;
  logic [15:0] h_addr;
  logic [7:0]  h_wdata, h_rdata;
  logic [AW-1:0] ra, wa;
  logic [LW-1:0] h_lane_q;
  assign ra = rd_req ? rd_addr[LW +: AW] : h_addr[LW +: AW];
  assign wa = wr_req ? wr_addr[LW +: AW] : h_addr[LW +: AW];
  for (genvar k = 0; k < W; k++) begin : g_lane
    logic [7:0] mem [0:WORDS-1];
    logic [7:0] q;
    logic       we;
    assign we = wr_req ? wr_be[k] : (h_we && h_addr[LW-1:0] == LW'(k));
    always_ff @(posedge clk_i) begin
      if (we) mem[wa] <= wr_req ? wr_wdata[k*8 +: 8] : h_wdata;
      q <= mem[ra];
    end
    assign rd_rdata[k*8 +: 8] = q;
  end
  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) begin
      rd_rvalid_q <= 1'b0;
      h_lane_q    <= '0;
    end else begin
      rd_rvalid_q <= rd_req;
      if (h_re) h_lane_q <= h_addr[LW-1:0];
    end
  end
  assign h_rdata = rd_rdata[h_lane_q*8 +: 8];

  // ---------------------------------------------------------------- host link
  logic       rx_v, rx_ferr, tx_v, tx_rdy, ferr;
  logic [7:0] rx_d, tx_d;
  gmlb_uart_rx #(.DIV(DIV)) u_rx (.clk_i, .rst_ni(rst_n), .rx_i(uart_rx_i), .valid_o(rx_v), .data_o(rx_d),
                                  .frame_err_o(rx_ferr));
  gmlb_uart_tx #(.DIV(DIV)) u_tx (.clk_i, .rst_ni(rst_n), .valid_i(tx_v), .data_i(tx_d), .ready_o(tx_rdy),
                                  .tx_o(uart_tx_o));
  gmlb_bridge #(.CLK_HZ(CLK_HZ), .MEM_KIB(MEM_KIB)) u_br (
      .clk_i, .rst_ni(rst_n), .rx_valid_i(rx_v), .rx_data_i(rx_d), .tx_valid_o(tx_v), .tx_data_o(tx_d),
      .tx_ready_i(tx_rdy), .reg_req_o(reg_req), .reg_we_o(reg_we), .reg_addr_o(reg_addr),
      .reg_wdata_o(reg_wdata), .reg_rvalid_i(reg_rvalid), .reg_rdata_i(reg_rdata),
      .mem_we_o(h_we), .mem_re_o(h_re), .mem_addr_o(h_addr), .mem_wdata_o(h_wdata), .mem_rdata_i(h_rdata), .mem_rvalid_i(1'b0),
      .mem_wr_busy_i(wr_req), .mem_rd_busy_i(rd_req), .frame_err_o(ferr));

  // ---------------------------------------------------------------- LEDs
  logic [24:0] hb_q;
  logic [21:0] act_q;
  logic        tog_q, ferr_q, rxe_q;
  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) begin
      hb_q <= '0; act_q <= '0; tog_q <= 1'b0; ferr_q <= 1'b0; rxe_q <= 1'b0;
    end else begin
      hb_q <= hb_q + 25'd1;
      if (rd_req || wr_req) act_q <= '1;
      else if (act_q != '0) act_q <= act_q - 22'd1;
      if (rx_v) tog_q <= !tog_q;
      if (ferr) ferr_q <= 1'b1;
      if (rx_ferr) rxe_q <= 1'b1;
    end
  end
  assign led_no = ~{rxe_q, ferr_q, irq, act_q != '0, tog_q, hb_q[24]};

  /* verilator lint_off UNUSEDSIGNAL */
  logic unused;
  assign unused = ^{key_i, reg_gnt, flush, rd_addr, wr_addr};
  /* verilator lint_on UNUSEDSIGNAL */
endmodule
