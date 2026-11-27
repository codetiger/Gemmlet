// SPDX-FileCopyrightText: 2026 Harishankar Narayanan
// SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
//
// UART command bridge of the Tang Nano 20K board design (fpga/tangnano20k/host/gml_board.py is the host side):
// framed requests to the core's register port and to the board's operand memory. A frame is
// acted on only after its CRC checks, so a corrupted frame never writes a register (START).
//
//   request:  A5 cmd len payload[len] crc      crc: CRC-8 (poly 0x07, init 0) over cmd..payload
//   reply:    5A cmd len payload[len] crc      or 5A EE 01 code crc (1 bad CRC, 2 bad command/length)
//
//   01 PING                       -> "GMB" version(1) mem_kib[2]   version 1: fixed memory timing
//                                                                    2: variable (SDRAM behind AXI)
//   02 WR_REG addr[2] data[4]     -> (empty)       register port write, all byte enables
//   03 RD_REG addr[2]             -> data[4]
//   04 WR_MEM addr[2] bytes[n]    -> (empty)       n <= 56 bytes at byte address {0, addr}
//   14 WR_MEM addr[2] bytes[n]    -> (empty)       n <= 56 bytes at byte address {1, addr} (64..128 KiB)
//   05 RD_MEM addr[2] n[1]        -> bytes[n]      n <= 56 at byte address {0, addr}
//   15 RD_MEM addr[2] n[1]        -> bytes[n]      n <= 56 at byte address {1, addr} (64..128 KiB)
//
// Multi-byte fields are little-endian. Frames are at most 64 bytes in each direction: the onboard
// BL616 bridge loses data with more than about 64 bytes in flight (fpga/tangnano20k/host/smoke.py), so the host
// sends one frame and waits for its reply. A frame that stalls for ~2 ms is dropped.

module gmlb_bridge #(
    parameter int CLK_HZ   = 27_000_000,
    parameter int MEM_KIB  = 64,
    parameter bit MEM_ACK  = 1'b0,          // 0: read byte the next cycle; 1: wait for mem_rvalid_i
    parameter int VERSION  = 1
) (
    input  logic        clk_i,
    input  logic        rst_ni,
    // UART bytes
    input  logic        rx_valid_i,
    input  logic [7:0]  rx_data_i,
    output logic        tx_valid_o,
    output logic [7:0]  tx_data_o,
    input  logic        tx_ready_i,
    // core register port (always grants; read data the next cycle)
    output logic        reg_req_o,
    output logic        reg_we_o,
    output logic [11:0] reg_addr_o,
    output logic [31:0] reg_wdata_o,
    input  logic        reg_rvalid_i,
    input  logic [31:0] reg_rdata_i,
    // operand memory, one byte at a time; the board gives the core priority (busy_i). With
    // MEM_ACK the request is held until !busy (the grant) and a read's byte comes with mem_rvalid_i
    output logic        mem_we_o,
    output logic        mem_re_o,
    output logic [16:0] mem_addr_o,
    output logic [7:0]  mem_wdata_o,
    input  logic [7:0]  mem_rdata_i,      // the byte of the read issued the cycle before (or mem_rvalid_i)
    input  logic        mem_rvalid_i,     // MEM_ACK only
    input  logic        mem_wr_busy_i,    // the core writes this cycle: wait
    input  logic        mem_rd_busy_i,    // the core reads this cycle: wait
    output logic        frame_err_o       // pulse: a frame was rejected
);
  localparam int TIMEOUT = CLK_HZ / 500;            // ~2 ms
  localparam int TW = $clog2(TIMEOUT + 1);

  function automatic logic [7:0] crc8(input logic [7:0] c, input logic [7:0] d);
    logic [7:0] x;
    x = c ^ d;
    for (int i = 0; i < 8; i++) x = x[7] ? ((x << 1) ^ 8'h07) : (x << 1);
    crc8 = x;
  endfunction

  typedef enum logic [3:0] {
    S_SYNC, S_CMD, S_LEN, S_PAY, S_CRC, S_EXEC, S_REGRD, S_MEMWR, S_MEMRD, S_MEMRD_CAP,
    S_TX_HDR, S_TX_PAY, S_TX_CRC
  } state_e;
  state_e       st_q;
  logic [7:0]   cmd_q, len_q, idx_q, crc_q, rlen_q, rcmd_q, txi_q;
  logic [7:0]   hdr_q [0:5];                        // request header bytes (b0..b5) and non-RD_MEM reply bytes
  (* ram_style = "distributed" *) logic [7:0] buf_q [0:63];  // LUT-RAM (1W + 1R): WR_MEM in, RD_MEM out
  logic [TW-1:0] idle_q;
  logic [16:0]  addr_q;

  logic [7:0] b0, b1, b2, b3, b4, b5;
  assign b0 = hdr_q[0];
  assign b1 = hdr_q[1];
  assign b2 = hdr_q[2];
  assign b3 = hdr_q[3];
  assign b4 = hdr_q[4];
  assign b5 = hdr_q[5];

  // reply header bytes: 5A, cmd, len
  logic [7:0] hdr;
  always_comb begin
    case (txi_q)
      8'd0:    hdr = 8'h5A;
      8'd1:    hdr = rcmd_q;
      default: hdr = rlen_q;
    endcase
  end

  logic len_ok;
  always_comb begin
    case (cmd_q)
      8'h01:         len_ok = len_q == 8'd0;
      8'h02:         len_ok = len_q == 8'd6;
      8'h03:         len_ok = len_q == 8'd2;
      8'h04, 8'h14:  len_ok = len_q >= 8'd3 && len_q <= 8'd58;
      8'h05, 8'h15:  len_ok = len_q == 8'd3 && b2 >= 8'd1 && b2 <= 8'd56;
      default:       len_ok = 1'b0;
    endcase
  end

  logic [5:0] buf_ra;
  logic [7:0] buf_rd, tx_pay;
  logic       buf_we, rd_cap;
  assign rd_cap     = (st_q == S_MEMRD_CAP) && (!MEM_ACK || mem_rvalid_i);
  assign buf_we     = (st_q == S_PAY && rx_valid_i) || rd_cap;
  assign buf_ra     = (st_q == S_MEMWR) ? idx_q[5:0] : txi_q[5:0];
  assign buf_rd     = buf_q[buf_ra];
  assign tx_pay     = (rcmd_q == 8'h05 || rcmd_q == 8'h15) ? buf_rd : hdr_q[txi_q[2:0]];

  assign tx_valid_o  = (st_q == S_TX_HDR) || (st_q == S_TX_PAY) || (st_q == S_TX_CRC);
  assign tx_data_o   = (st_q == S_TX_HDR) ? hdr : (st_q == S_TX_PAY) ? tx_pay : crc_q;
  assign reg_addr_o  = {b1[3:0], b0};
  assign reg_wdata_o = {b5, b4, b3, b2};
  assign mem_addr_o  = addr_q;
  assign mem_wdata_o = buf_rd;
  assign reg_req_o   = (st_q == S_EXEC) && (cmd_q == 8'h02 || cmd_q == 8'h03);
  assign reg_we_o    = (st_q == S_EXEC) && cmd_q == 8'h02;
  assign mem_we_o    = (st_q == S_MEMWR) && (MEM_ACK || !mem_wr_busy_i);
  assign mem_re_o    = (st_q == S_MEMRD) && (MEM_ACK || !mem_rd_busy_i);

  always_ff @(posedge clk_i) begin
    if (buf_we) buf_q[idx_q[5:0]] <= rd_cap ? mem_rdata_i : rx_data_i;
    if (st_q == S_PAY && rx_valid_i && idx_q < 8'd6) hdr_q[idx_q[2:0]] <= rx_data_i;
    if (st_q == S_EXEC && cmd_q == 8'h01) begin
      hdr_q[0] <= "G"; hdr_q[1] <= "M"; hdr_q[2] <= "B"; hdr_q[3] <= 8'(VERSION);
      hdr_q[4] <= 8'(MEM_KIB); hdr_q[5] <= 8'(MEM_KIB >> 8);
    end
    if (st_q == S_REGRD && reg_rvalid_i) begin
      hdr_q[0] <= reg_rdata_i[7:0];   hdr_q[1] <= reg_rdata_i[15:8];
      hdr_q[2] <= reg_rdata_i[23:16]; hdr_q[3] <= reg_rdata_i[31:24];
    end
    if (st_q == S_CRC && rx_valid_i && (rx_data_i != crc_q || !len_ok)) hdr_q[0] <= (rx_data_i != crc_q) ? 8'd1 : 8'd2;
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      st_q <= S_SYNC; cmd_q <= '0; len_q <= '0; idx_q <= '0; crc_q <= '0; rlen_q <= '0; rcmd_q <= '0;
      txi_q <= '0; idle_q <= '0; addr_q <= '0; frame_err_o <= 1'b0;
    end else begin
      frame_err_o <= 1'b0;
      // receive side: a frame that stalls is dropped
      if (st_q == S_CMD || st_q == S_LEN || st_q == S_PAY || st_q == S_CRC) begin
        if (rx_valid_i) idle_q <= '0;
        else if (idle_q == TW'(TIMEOUT)) begin
          st_q <= S_SYNC;
          frame_err_o <= 1'b1;
        end else idle_q <= idle_q + TW'(1);
      end
      case (st_q)
        S_SYNC: if (rx_valid_i && rx_data_i == 8'hA5) begin
          st_q <= S_CMD; crc_q <= '0; idle_q <= '0;
        end
        S_CMD: if (rx_valid_i) begin
          cmd_q <= rx_data_i; crc_q <= crc8(crc_q, rx_data_i); st_q <= S_LEN;
        end
        S_LEN: if (rx_valid_i) begin
          len_q <= rx_data_i; crc_q <= crc8(crc_q, rx_data_i); idx_q <= '0;
          st_q <= (rx_data_i == 8'd0) ? S_CRC : (rx_data_i > 8'd58) ? S_SYNC : S_PAY;
        end
        S_PAY: if (rx_valid_i) begin
          crc_q <= crc8(crc_q, rx_data_i);
          idx_q <= idx_q + 8'd1;
          if (idx_q + 8'd1 == len_q) st_q <= S_CRC;
        end
        S_CRC: if (rx_valid_i) begin
          if (rx_data_i == crc_q && len_ok) begin
            st_q <= S_EXEC;
          end else begin                              // reply EE with the code in buf_q[0]
            rcmd_q <= 8'hEE; rlen_q <= 8'd1; txi_q <= '0; crc_q <= '0; st_q <= S_TX_HDR;
            frame_err_o <= 1'b1;
          end
        end
        S_EXEC: begin
          rcmd_q <= cmd_q; txi_q <= '0; crc_q <= '0;
          addr_q <= {cmd_q[4], b1, b0};
          case (cmd_q)
            8'h01:         begin rlen_q <= 8'd6; st_q <= S_TX_HDR; end
            8'h02:         begin rlen_q <= 8'd0; st_q <= S_TX_HDR; end
            8'h03:         begin rlen_q <= 8'd4; st_q <= S_REGRD; end
            8'h04, 8'h14:  begin rlen_q <= 8'd0; idx_q <= 8'd2; st_q <= S_MEMWR; end
            default:       begin rlen_q <= b2; idx_q <= 8'd0; st_q <= S_MEMRD; end
          endcase
        end
        S_REGRD: if (reg_rvalid_i) st_q <= S_TX_HDR;
        S_MEMWR: if (!mem_wr_busy_i) begin
          addr_q <= addr_q + 17'd1;
          idx_q  <= idx_q + 8'd1;
          if (idx_q + 8'd1 == len_q) st_q <= S_TX_HDR;
        end
        S_MEMRD: if (!mem_rd_busy_i) st_q <= S_MEMRD_CAP;
        S_MEMRD_CAP: if (rd_cap) begin
          addr_q <= addr_q + 17'd1;
          idx_q  <= idx_q + 8'd1;
          st_q   <= (idx_q + 8'd1 == rlen_q) ? S_TX_HDR : S_MEMRD;
        end
        S_TX_HDR: if (tx_ready_i) begin
          if (txi_q != '0) crc_q <= crc8(crc_q, hdr);
          if (txi_q == 8'd2) begin
            txi_q <= '0;
            st_q  <= (rlen_q == '0) ? S_TX_CRC : S_TX_PAY;
          end else txi_q <= txi_q + 8'd1;
        end
        S_TX_PAY: if (tx_ready_i) begin
          crc_q <= crc8(crc_q, tx_pay);
          if (txi_q + 8'd1 == rlen_q) st_q <= S_TX_CRC;
          else txi_q <= txi_q + 8'd1;
        end
        S_TX_CRC: if (tx_ready_i) st_q <= S_SYNC;
        default: st_q <= S_SYNC;
      endcase
    end
  end
endmodule
