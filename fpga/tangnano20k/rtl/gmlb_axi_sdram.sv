// SPDX-FileCopyrightText: 2026 Harishankar Narayanan
// SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
//
// AXI4 slave (64-bit data) on the board's SDRAM (gmlb_sdram), plus a byte port for the host bridge.
// Not part of the core: it is the memory gml_axi_mem talks to in the AXI board design.
//
// One transaction at a time, beat by beat: INCR bursts of any length (AxLEN + 1 beats, word
// addresses increment; FIXED and WRAP are treated as INCR, which gml_axi_mem never sends), R and
// B in order, every response OKAY, IDs echoed. Between transactions the slave alternates between
// a waiting read and a waiting write, so neither channel starves; the host port is served only
// when neither is waiting. Addresses wrap at 8 MiB.

module gmlb_axi_sdram #(
    parameter int ID_W = 1
) (
    input  logic            clk_i,
    input  logic            rst_ni,
    // AXI4 slave
    input  logic [ID_W-1:0] s_arid_i,
    input  logic [31:0]     s_araddr_i,
    input  logic [7:0]      s_arlen_i,
    input  logic            s_arvalid_i,
    output logic            s_arready_o,
    output logic [ID_W-1:0] s_rid_o,
    output logic [63:0]     s_rdata_o,
    output logic [1:0]      s_rresp_o,
    output logic            s_rlast_o,
    output logic            s_rvalid_o,
    input  logic            s_rready_i,
    input  logic [ID_W-1:0] s_awid_i,
    input  logic [31:0]     s_awaddr_i,
    input  logic [7:0]      s_awlen_i,
    input  logic            s_awvalid_i,
    output logic            s_awready_o,
    input  logic [63:0]     s_wdata_i,
    input  logic [7:0]      s_wstrb_i,
    input  logic            s_wvalid_i,
    output logic            s_wready_o,
    output logic [ID_W-1:0] s_bid_o,
    output logic [1:0]      s_bresp_o,
    output logic            s_bvalid_o,
    input  logic            s_bready_i,
    // host byte port: a request is held until granted; a read's byte comes with h_rvalid_o
    input  logic            h_req_i,
    input  logic            h_we_i,
    input  logic [22:0]     h_addr_i,
    input  logic [7:0]      h_wdata_i,
    output logic            h_gnt_o,
    output logic            h_rvalid_o,
    output logic [7:0]      h_rdata_o,
    // SDRAM controller
    output logic            m_req_o,
    output logic            m_we_o,
    output logic [19:0]     m_addr_o,
    output logic [63:0]     m_wdata_o,
    output logic [7:0]      m_be_o,
    input  logic            m_gnt_i,
    input  logic            m_rvalid_i,
    input  logic [63:0]     m_rdata_i
);
  typedef enum logic [2:0] {S_IDLE, S_RD, S_RWAIT, S_RRESP, S_WR, S_B, S_HOST} st_e;
  st_e             st_q;
  logic [ID_W-1:0] id_q;
  logic [19:0]     a_q;
  logic [7:0]      left_q;
  logic [63:0]     rd_q;
  logic [2:0]      lane_q;
  logic            wr_first_q;                       // the next arbitration prefers a write
  logic            take_ar, take_aw, take_h;

  assign take_ar = (st_q == S_IDLE) && s_arvalid_i && (!s_awvalid_i || !wr_first_q);
  assign take_aw = (st_q == S_IDLE) && s_awvalid_i && !take_ar;
  assign take_h  = (st_q == S_IDLE) && !s_arvalid_i && !s_awvalid_i && h_req_i;

  assign s_arready_o = take_ar;
  assign s_awready_o = take_aw;
  assign s_rid_o     = id_q;
  assign s_rdata_o   = rd_q;
  assign s_rresp_o   = 2'b00;
  assign s_rlast_o   = (left_q == '0);
  assign s_rvalid_o  = (st_q == S_RRESP);
  assign s_bid_o     = id_q;
  assign s_bresp_o   = 2'b00;
  assign s_bvalid_o  = (st_q == S_B);
  assign s_wready_o  = (st_q == S_WR) && m_gnt_i;

  always_comb begin
    m_req_o   = 1'b0;
    m_we_o    = 1'b0;
    m_addr_o  = a_q;
    m_wdata_o = s_wdata_i;
    m_be_o    = s_wstrb_i;
    case (st_q)
      S_RD: m_req_o = 1'b1;
      S_WR: begin
        m_req_o = s_wvalid_i;
        m_we_o  = 1'b1;
      end
      S_IDLE: if (take_h) begin
        m_req_o   = 1'b1;
        m_we_o    = h_we_i;
        m_addr_o  = h_addr_i[22:3];
        m_wdata_o = {8{h_wdata_i}};
        m_be_o    = 8'b1 << h_addr_i[2:0];
      end
      default: ;
    endcase
  end
  assign h_gnt_o    = take_h && m_gnt_i;
  assign h_rvalid_o = (st_q == S_HOST) && m_rvalid_i;
  assign h_rdata_o  = m_rdata_i[lane_q*8 +: 8];

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      st_q <= S_IDLE; id_q <= '0; a_q <= '0; left_q <= '0; rd_q <= '0; lane_q <= '0; wr_first_q <= 1'b0;
    end else begin
      case (st_q)
        S_IDLE: begin
          if (take_ar) begin
            id_q <= s_arid_i; a_q <= s_araddr_i[22:3]; left_q <= s_arlen_i; wr_first_q <= 1'b1;
            st_q <= S_RD;
          end else if (take_aw) begin
            id_q <= s_awid_i; a_q <= s_awaddr_i[22:3]; left_q <= s_awlen_i; wr_first_q <= 1'b0;
            st_q <= S_WR;
          end else if (h_gnt_o && !h_we_i) begin
            lane_q <= h_addr_i[2:0];
            st_q   <= S_HOST;
          end
        end
        S_RD:    if (m_gnt_i) st_q <= S_RWAIT;
        S_RWAIT: if (m_rvalid_i) begin
          rd_q <= m_rdata_i;
          st_q <= S_RRESP;
        end
        S_RRESP: if (s_rready_i) begin
          if (left_q == '0) st_q <= S_IDLE;
          else begin
            left_q <= left_q - 8'd1;
            a_q    <= a_q + 20'd1;
            st_q   <= S_RD;
          end
        end
        S_WR: if (s_wvalid_i && m_gnt_i) begin
          if (left_q == '0) st_q <= S_B;
          else begin
            left_q <= left_q - 8'd1;
            a_q    <= a_q + 20'd1;
          end
        end
        S_B:    if (s_bready_i) st_q <= S_IDLE;
        default: if (m_rvalid_i) st_q <= S_IDLE;     // S_HOST
      endcase
    end
  end
endmodule
