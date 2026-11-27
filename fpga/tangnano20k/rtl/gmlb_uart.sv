// SPDX-FileCopyrightText: 2026 Harishankar Narayanan
// SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
//
// 8N1 UART for the board designs (not part of the core): a receiver that samples each bit at
// its middle after a two-flop synchronizer, and a transmitter. DIV = clock / baud, rounded
// (27 MHz / 115,200 = 234, 0.16% fast).

module gmlb_uart_rx #(
    parameter int DIV = 234
) (
    input  logic       clk_i,
    input  logic       rst_ni,
    input  logic       rx_i,
    output logic       valid_o,         // one-cycle pulse with data_o
    output logic [7:0] data_o,
    output logic       frame_err_o      // pulse: stop bit was 0
);
  localparam int CW = $clog2(DIV + 1);
  logic       s0_q, s1_q, busy_q;
  logic [CW-1:0] cnt_q;
  logic [3:0] bit_q;
  logic [7:0] sh_q;
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      s0_q <= 1'b1; s1_q <= 1'b1; busy_q <= 1'b0; cnt_q <= '0; bit_q <= '0; sh_q <= '0;
      valid_o <= 1'b0; data_o <= '0; frame_err_o <= 1'b0;
    end else begin
      s0_q <= rx_i;
      s1_q <= s0_q;
      valid_o <= 1'b0;
      frame_err_o <= 1'b0;
      if (!busy_q) begin
        if (!s1_q) begin                     // start bit edge: sample its middle first
          busy_q <= 1'b1;
          cnt_q  <= CW'(DIV / 2);
          bit_q  <= '0;
        end
      end else if (cnt_q != '0) begin
        cnt_q <= cnt_q - CW'(1);
      end else begin
        cnt_q <= CW'(DIV - 1);
        bit_q <= bit_q + 4'd1;
        if (bit_q == 4'd0) begin
          if (s1_q) busy_q <= 1'b0;          // a glitch, not a start bit
        end else if (bit_q <= 4'd8) begin
          sh_q <= {s1_q, sh_q[7:1]};         // LSB first
        end else begin                       // stop bit
          busy_q <= 1'b0;
          if (s1_q) begin
            valid_o <= 1'b1;
            data_o  <= sh_q;
          end else begin
            frame_err_o <= 1'b1;
          end
        end
      end
    end
  end
endmodule

module gmlb_uart_tx #(
    parameter int DIV = 234
) (
    input  logic       clk_i,
    input  logic       rst_ni,
    input  logic       valid_i,         // take data_i when ready_o
    input  logic [7:0] data_i,
    output logic       ready_o,
    output logic       tx_o
);
  localparam int CW = $clog2(DIV + 1);
  logic [CW-1:0] cnt_q;
  logic [3:0]    bit_q;
  logic [9:0]    sh_q;
  logic          busy_q;
  assign ready_o = !busy_q;
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      cnt_q <= '0; bit_q <= '0; sh_q <= '1; busy_q <= 1'b0; tx_o <= 1'b1;
    end else if (!busy_q) begin
      tx_o <= 1'b1;
      if (valid_i) begin
        busy_q <= 1'b1;
        sh_q   <= {1'b1, data_i, 1'b0};      // stop, data LSB first, start
        bit_q  <= '0;
        cnt_q  <= '0;
      end
    end else if (cnt_q != '0) begin
      cnt_q <= cnt_q - CW'(1);
    end else begin
      tx_o  <= sh_q[0];
      sh_q  <= {1'b1, sh_q[9:1]};
      cnt_q <= CW'(DIV - 1);
      bit_q <= bit_q + 4'd1;
      if (bit_q == 4'd10) begin
        busy_q <= 1'b0;
        tx_o   <= 1'b1;
      end
    end
  end
endmodule
