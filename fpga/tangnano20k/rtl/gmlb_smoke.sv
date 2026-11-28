// SPDX-FileCopyrightText: 2026 Harishankar Narayanan
// SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
//
// Phase 0 of the Tang Nano 20K bring-up (fpga/tangnano20k/host/smoke.py): the open flow end to end, the
// pins and the BL616 UART link. Every received byte is sent back unchanged through a 16-entry
// FIFO (rtl/common/gml_fifo.sv). LEDs (low lights): 0 heartbeat (~0.8 Hz at 27 MHz), 1 the key's
// raw level (lit while the pin reads 0), 2 toggles per received byte, 3 a framing error was
// seen (sticky), 4 the echo FIFO filled up (sticky), 5 off.

module gmlb_smoke #(
    parameter int CLK_HZ = 27_000_000,
    parameter int BAUD   = 115_200
) (
    input  logic       clk_i,
    input  logic       key_i,
    input  logic       uart_rx_i,
    output logic       uart_tx_o,
    output logic [5:0] led_no
);
  localparam int DIV = (CLK_HZ + BAUD / 2) / BAUD;

  // power-on reset: 16 cycles after configuration
  logic [3:0] por_q = '0;
  logic       rst_n;
  always_ff @(posedge clk_i) if (por_q != 4'hf) por_q <= por_q + 4'd1;
  assign rst_n = (por_q == 4'hf);

  logic       rx_v, rx_ferr, tx_rdy;
  logic [7:0] rx_d, tx_d;
  logic [4:0] cnt;
  gmlb_uart_rx #(.DIV(DIV)) u_rx (.clk_i, .rst_ni(rst_n), .rx_i(uart_rx_i), .valid_o(rx_v),
                                  .data_o(rx_d), .frame_err_o(rx_ferr));
  /* verilator lint_off PINCONNECTEMPTY */  // the next heads are for REG_HEADS users
  gml_fifo #(.WIDTH(8), .DEPTH(16)) u_q (
      .clk_i, .rst_ni(rst_n), .clear_i(1'b0), .test_en_i(1'b0), .push_i(rx_v && cnt != 5'd16), .data_i(rx_d),
      .pop_i({1'b0, tx_rdy && cnt != '0}), .head0_o(tx_d), .next0_o(), .next1_o(), .head1_o(), .count_o(cnt));
  /* verilator lint_on PINCONNECTEMPTY */
  gmlb_uart_tx #(.DIV(DIV)) u_tx (.clk_i, .rst_ni(rst_n), .valid_i(cnt != '0), .data_i(tx_d),
                                  .ready_o(tx_rdy), .tx_o(uart_tx_o));

  logic [24:0] hb_q;
  logic        k0_q, k1_q, tog_q, ferr_q, full_q;
  always_ff @(posedge clk_i or negedge rst_n) begin
    if (!rst_n) begin
      hb_q <= '0; k0_q <= 1'b1; k1_q <= 1'b1; tog_q <= 1'b0; ferr_q <= 1'b0; full_q <= 1'b0;
    end else begin
      hb_q <= hb_q + 25'd1;
      k0_q <= key_i;
      k1_q <= k0_q;
      if (rx_v) tog_q <= !tog_q;
      if (rx_ferr) ferr_q <= 1'b1;
      if (rx_v && cnt == 5'd16) full_q <= 1'b1;
    end
  end
  assign led_no = ~{1'b0, full_q, ferr_q, tog_q, !k1_q, hb_q[24]};
endmodule
