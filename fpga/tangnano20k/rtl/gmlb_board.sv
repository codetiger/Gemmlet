// SPDX-FileCopyrightText: 2026 Harishankar Narayanan
// SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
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
    parameter int MEM_KIB     = 92,
    parameter int T           = 4,
    parameter int BANKS       = 2,
    parameter int FIFO_DEPTH  = 4,
    parameter int MACQ_DEPTH  = 3,
    parameter int PROG_BYTES  = 64,
    parameter int EPI_LANES   = 2,
    parameter bit LOAD_C      = 1'b1,
    parameter int PLL_IDIV    = 0,                          // 0: bypass 27 MHz crystal; > 0: Gowin rPLL
    parameter int PLL_FBDIV   = 0,
    parameter int PLL_ODIV    = 16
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

  // optional Gowin rPLL clock synthesis + power-on reset
  logic       sys_clk, pll_lock;
  if (PLL_IDIV > 0) begin : g_pll
    /* verilator lint_off UNUSEDSIGNAL */
    logic clkoutp, clkoutd, clkoutd3;
    /* verilator lint_on UNUSEDSIGNAL */
    rPLL #(
        .FCLKIN    ("27"),
        .IDIV_SEL  (PLL_IDIV - 1),
        .FBDIV_SEL (PLL_FBDIV - 1),
        .ODIV_SEL  (PLL_ODIV)
    ) u_pll (
        .CLKOUT(sys_clk), .LOCK(pll_lock), .CLKOUTP(clkoutp), .CLKOUTD(clkoutd), .CLKOUTD3(clkoutd3),
        .RESET(1'b0), .RESET_P(1'b0), .CLKIN(clk_i), .CLKFB(1'b0),
        .FBDSEL(6'b0), .IDSEL(6'b0), .ODSEL(6'b0), .PSDA(4'b0), .DUTYDA(4'b0), .FDLY(4'b0));
  end else begin : g_no_pll
    assign sys_clk  = clk_i;
    assign pll_lock = 1'b1;
  end

  logic [3:0] por_q = '0;
  logic       rst_n;
  always_ff @(posedge sys_clk) begin
    if (!pll_lock) por_q <= '0;
    else if (por_q != 4'hf) por_q <= por_q + 4'd1;
  end
  assign rst_n = (por_q == 4'hf);

  // ---------------------------------------------------------------- core
  logic          reg_req, reg_we, reg_gnt, reg_rvalid, irq;
  logic [11:0]   reg_addr;
  logic [31:0]   reg_wdata, reg_rdata;
  logic          rd_req, rd_rvalid_q, wr_req, flush;
  logic [31:0]   rd_addr, wr_addr;
  logic [W*8-1:0] rd_rdata, wr_wdata;
  logic [W-1:0]  wr_be;
  gml_top #(.T(T), .BANKS(BANKS), .FIFO_DEPTH(FIFO_DEPTH), .MACQ_DEPTH(MACQ_DEPTH), .PROG_BYTES(PROG_BYTES),
           .CLK_GATE(1'b0), .EPI_LANES(EPI_LANES), .LOAD_C(LOAD_C)) u_gml (
      .clk_i(sys_clk), .rst_ni(rst_n),
      .reg_req_i(reg_req), .reg_gnt_o(reg_gnt), .reg_addr_i(reg_addr), .reg_we_i(reg_we),
      .reg_be_i(4'hf), .reg_wdata_i(reg_wdata), .reg_rvalid_o(reg_rvalid), .reg_rdata_o(reg_rdata),
      .irq_o(irq),
      .rd_req_o(rd_req), .rd_addr_o(rd_addr), .rd_gnt_i(1'b1), .rd_rvalid_i(rd_rvalid_q),
      .rd_rdata_i(rd_rdata),
      .wr_req_o(wr_req), .wr_addr_o(wr_addr), .wr_be_o(wr_be), .wr_wdata_o(wr_wdata),
      .wr_gnt_i(1'b1), .wr_done_i(1'b0), .bus_err_i(1'b0), .flush_o(flush),
      .mem_attr_o(), .mem_user_o(), .ext_pending_i(1'b0), .test_en_i(1'b0));

  // ---------------------------------------------------------------- operand memory
  logic        h_we, h_re;
  logic [16:0] h_addr;
  logic [7:0]  h_wdata, h_rdata;
  logic [AW-1:0] ra, wa;
  logic [LW-1:0] h_lane_q;
  assign ra = rd_req ? rd_addr[LW +: AW] : h_addr[LW +: AW];
  assign wa = wr_req ? wr_addr[LW +: AW] : h_addr[LW +: AW];

  if (MEM_KIB == 92 && W == 8) begin : g_mem92
    // Exact 46/46 GW2AR-18 BSRAM decomposition (64 + 16 + 8 + 4 = 92 KiB = 11,776 64-bit words):
    //   0..8191     (64 KiB): 8 x (8192 x 8)  = 32 DPB
    //   8192..10239 (16 KiB): 8 x (2048 x 8)  =  8 DPX9B
    //   10240..11263 (8 KiB): 4 x (1024 x 16) =  4 DPX9B
    //   11264..11775 (4 KiB): 2 x ( 512 x 32) =  2 SDPX9B
    logic [7:0]  wbe;
    logic [63:0] wd, q0, q1, q2, q3;
    logic [1:0]  sel_q;
    logic        ws0, ws1, ws2, ws3;
    assign ws0 = !wa[13];
    assign ws1 = (wa[13:11] == 3'b100);
    assign ws2 = (wa[13:10] == 4'b1010);
    assign ws3 = (wa[13:9]  == 5'b10110);
    for (genvar k = 0; k < 8; k++) begin : g_wbe
      assign wbe[k]        = wr_req ? wr_be[k] : (h_we && h_addr[2:0] == 3'(k));
      assign wd[k*8 +: 8]  = wr_req ? wr_wdata[k*8 +: 8] : h_wdata;
    end
    always_ff @(posedge sys_clk) begin
      sel_q <= !ra[13] ? 2'd0 : !ra[11] ? 2'd1 : !ra[10] ? 2'd2 : 2'd3;
    end
    for (genvar k = 0; k < 8; k++) begin : g_b0
      logic [7:0] m0 [0:8191];
      always_ff @(posedge sys_clk) begin
        if (wbe[k] && ws0) m0[wa[12:0]] <= wd[k*8 +: 8];
        q0[k*8 +: 8] <= m0[ra[12:0]];
      end
    end
    for (genvar k = 0; k < 8; k++) begin : g_b1
      logic [7:0] m1 [0:2047];
      always_ff @(posedge sys_clk) begin
        if (wbe[k] && ws1) m1[wa[10:0]] <= wd[k*8 +: 8];
        q1[k*8 +: 8] <= m1[ra[10:0]];
      end
    end
    for (genvar k = 0; k < 4; k++) begin : g_b2
      logic [15:0] m2 [0:1023];
      always_ff @(posedge sys_clk) begin
        if (ws2) begin
          if (wbe[2*k])   m2[wa[9:0]][7:0]  <= wd[16*k +: 8];
          if (wbe[2*k+1]) m2[wa[9:0]][15:8] <= wd[16*k+8 +: 8];
        end
        q2[16*k +: 16] <= m2[ra[9:0]];
      end
    end
    for (genvar k = 0; k < 2; k++) begin : g_b3
      logic [31:0] m3 [0:511];
      always_ff @(posedge sys_clk) begin
        if (ws3) begin
          if (wbe[4*k])   m3[wa[8:0]][7:0]   <= wd[32*k +: 8];
          if (wbe[4*k+1]) m3[wa[8:0]][15:8]  <= wd[32*k+8 +: 8];
          if (wbe[4*k+2]) m3[wa[8:0]][23:16] <= wd[32*k+16 +: 8];
          if (wbe[4*k+3]) m3[wa[8:0]][31:24] <= wd[32*k+24 +: 8];
        end
        q3[32*k +: 32] <= m3[ra[8:0]];
      end
    end
    assign rd_rdata = (sel_q == 2'd0) ? q0 : (sel_q == 2'd1) ? q1 : (sel_q == 2'd2) ? q2 : q3;
  end else begin : g_mem_gen
    for (genvar k = 0; k < W; k++) begin : g_lane
      logic [7:0] mem [0:WORDS-1];
      logic [7:0] q;
      logic       we;
      assign we = wr_req ? wr_be[k] : (h_we && h_addr[LW-1:0] == LW'(k));
      always_ff @(posedge sys_clk) begin
        if (we) mem[wa] <= wr_req ? wr_wdata[k*8 +: 8] : h_wdata;
        q <= mem[ra];
      end
      assign rd_rdata[k*8 +: 8] = q;
    end
  end
  always_ff @(posedge sys_clk or negedge rst_n) begin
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
  gmlb_uart_rx #(.DIV(DIV)) u_rx (.clk_i(sys_clk), .rst_ni(rst_n), .rx_i(uart_rx_i), .valid_o(rx_v), .data_o(rx_d),
                                  .frame_err_o(rx_ferr));
  gmlb_uart_tx #(.DIV(DIV)) u_tx (.clk_i(sys_clk), .rst_ni(rst_n), .valid_i(tx_v), .data_i(tx_d), .ready_o(tx_rdy),
                                  .tx_o(uart_tx_o));
  gmlb_bridge #(.CLK_HZ(CLK_HZ), .MEM_KIB(MEM_KIB)) u_br (
      .clk_i(sys_clk), .rst_ni(rst_n), .rx_valid_i(rx_v), .rx_data_i(rx_d), .tx_valid_o(tx_v), .tx_data_o(tx_d),
      .tx_ready_i(tx_rdy), .reg_req_o(reg_req), .reg_we_o(reg_we), .reg_addr_o(reg_addr),
      .reg_wdata_o(reg_wdata), .reg_rvalid_i(reg_rvalid), .reg_rdata_i(reg_rdata),
      .mem_we_o(h_we), .mem_re_o(h_re), .mem_addr_o(h_addr), .mem_wdata_o(h_wdata), .mem_rdata_i(h_rdata), .mem_rvalid_i(1'b0),
      .mem_wr_busy_i(wr_req), .mem_rd_busy_i(rd_req), .frame_err_o(ferr));

  // ---------------------------------------------------------------- LEDs
  logic [24:0] hb_q;
  logic [21:0] act_q;
  logic        tog_q, ferr_q, rxe_q;
  always_ff @(posedge sys_clk or negedge rst_n) begin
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
  assign unused = ^{key_i, reg_gnt, flush, rd_addr, wr_addr, h_addr[16]};
  /* verilator lint_on UNUSEDSIGNAL */
endmodule
