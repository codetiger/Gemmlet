// SPDX-FileCopyrightText: 2026 Harishankar Narayanan
// SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
//
// gml_axi_mem narrow-bus stage (spec 6.3, AXI_DATA_W < W*8): serializes every wide (W*8-bit) AR/R
// and AW/W beat of the read and write channels across RATIO = W*8 / AXI_DATA_W narrow AXI4 beats,
// so T = 8 connects directly to a 32- or 64-bit RISC-V system bus.
module gml_axi_narrow #(
    parameter int W          = 16,
    parameter int AXI_DATA_W = 32,
    parameter int MEM_ADDR_W = 32,
    parameter int ID_W       = 1,
    parameter int LINES      = 4,
    parameter int WR_IDS     = 0,
    localparam int VB    = W * 8,
    localparam int AB    = AXI_DATA_W / 8,
    localparam int RATIO = VB / AXI_DATA_W
) (
    input  logic                  clk_i,
    input  logic                  rst_ni,
    // wide side (W*8 bits, from gml_axi_rd and gml_axi_wr)
    input  logic [ID_W-1:0]       s_arid_i,
    input  logic [MEM_ADDR_W-1:0] s_araddr_i,
    input  logic [7:0]            s_arlen_i,
    input  logic                  s_arvalid_i,
    output logic                  s_arready_o,
    output logic [ID_W-1:0]       s_rid_o,
    output logic [VB-1:0]         s_rdata_o,
    output logic [1:0]            s_rresp_o,
    output logic                  s_rlast_o,
    output logic                  s_rvalid_o,
    input  logic [ID_W-1:0]       s_awid_i,
    input  logic [MEM_ADDR_W-1:0] s_awaddr_i,
    input  logic [7:0]            s_awlen_i,
    input  logic                  s_awvalid_i,
    output logic                  s_awready_o,
    input  logic [VB-1:0]         s_wdata_i,
    input  logic [W-1:0]          s_wstrb_i,
    input  logic                  s_wlast_i,
    input  logic                  s_wvalid_i,
    output logic                  s_wready_o,
    output logic [ID_W-1:0]       s_bid_o,
    output logic [1:0]            s_bresp_o,
    output logic                  s_bvalid_o,
    // narrow AXI4 master (AXI_DATA_W bits)
    output logic [ID_W-1:0]       m_arid_o,
    output logic [MEM_ADDR_W-1:0] m_araddr_o,
    output logic [7:0]            m_arlen_o,
    output logic                  m_arvalid_o,
    input  logic                  m_arready_i,
    input  logic [ID_W-1:0]       m_rid_i,
    input  logic [AXI_DATA_W-1:0] m_rdata_i,
    input  logic [1:0]            m_rresp_i,
    input  logic                  m_rlast_i,
    input  logic                  m_rvalid_i,
    output logic [ID_W-1:0]       m_awid_o,
    output logic [MEM_ADDR_W-1:0] m_awaddr_o,
    output logic [7:0]            m_awlen_o,
    output logic                  m_awvalid_o,
    input  logic                  m_awready_i,
    output logic [AXI_DATA_W-1:0] m_wdata_o,
    output logic [AB-1:0]         m_wstrb_o,
    output logic                  m_wlast_o,
    output logic                  m_wvalid_o,
    input  logic                  m_wready_i,
    input  logic [ID_W-1:0]       m_bid_i,
    input  logic [1:0]            m_bresp_i,
    input  logic                  m_bvalid_i
);
  /* verilator lint_off UNUSEDSIGNAL */
  logic unused_rresp0;
  assign unused_rresp0 = m_rresp_i[0];
  /* verilator lint_on UNUSEDSIGNAL */
localparam int RSW    = $clog2(RATIO);
localparam int N_RIDS = (WR_IDS > 0) ? LINES : 1;
localparam int RIW    = (N_RIDS > 1) ? $clog2(N_RIDS) : 1;

// AR: multiply beat count by RATIO
assign m_arid_o    = s_arid_i;
assign m_araddr_o  = s_araddr_i;
assign m_arlen_o   = 8'((32'(s_arlen_i) + 1) * RATIO - 1);
assign m_arvalid_o = s_arvalid_i;
assign s_arready_o   = m_arready_i;

// R: reassemble RATIO narrow beats per read ID into one wide VB-bit beat
logic [N_RIDS*(RATIO-1)*AXI_DATA_W-1:0] rsub_data_q;
logic [N_RIDS*RSW-1:0]                  rsub_cnt_q;
logic [N_RIDS-1:0]                      rsub_err_q;
logic [RIW-1:0]                         rid_idx;
logic [RSW-1:0]                         rcnt_cur;
logic                                   rid_ok, rsub_last;

if (WR_IDS > 0) begin : g_n_rids
  assign rid_ok  = m_rid_i < ID_W'(N_RIDS);
  assign rid_idx = m_rid_i[RIW-1:0];
end else begin : g_n_one_rid
  assign rid_ok  = 1'b1;
  assign rid_idx = '0;
end
assign rcnt_cur  = rsub_cnt_q[32'(rid_idx) * RSW +: RSW];
assign rsub_last = (rcnt_cur == RSW'(RATIO - 1));

always_ff @(posedge clk_i or negedge rst_ni) begin
  if (!rst_ni) begin
    rsub_data_q <= '0;
    rsub_cnt_q  <= '0;
    rsub_err_q  <= '0;
  end else if (m_rvalid_i && rid_ok) begin
    if (rsub_last) begin
      rsub_cnt_q[32'(rid_idx) * RSW +: RSW] <= '0;
      rsub_err_q[rid_idx]                   <= 1'b0;
    end else begin
      rsub_data_q[(32'(rid_idx) * (RATIO - 1) + 32'(rcnt_cur)) * AXI_DATA_W +: AXI_DATA_W] <= m_rdata_i;
      rsub_cnt_q[32'(rid_idx) * RSW +: RSW] <= rcnt_cur + RSW'(1);
      rsub_err_q[rid_idx]                   <= rsub_err_q[rid_idx] || m_rresp_i[1];
    end
  end
end

assign s_rid_o    = m_rid_i;
assign s_rvalid_o = m_rvalid_i && (!rid_ok || rsub_last);
assign s_rdata_o  = {m_rdata_i, rsub_data_q[32'(rid_idx) * (RATIO - 1) * AXI_DATA_W +: (RATIO - 1) * AXI_DATA_W]};
assign s_rresp_o  = {(rsub_err_q[rid_idx] || m_rresp_i[1]), 1'b0};
assign s_rlast_o  = m_rlast_i;

// AW + W: multiply beat count by RATIO and slice each wide W beat across w_sub_q = 0..RATIO-1
logic [RSW-1:0] w_sub_q;
logic           w_sub_last;
assign w_sub_last  = (w_sub_q == RSW'(RATIO - 1));
assign m_awid_o    = s_awid_i;
assign m_awaddr_o  = s_awaddr_i;
assign m_awlen_o   = 8'((32'(s_awlen_i) + 1) * RATIO - 1);
assign m_awvalid_o = s_awvalid_i;
assign s_awready_o   = m_awready_i;

assign m_wvalid_o  = s_wvalid_i;
assign m_wdata_o   = s_wdata_i[32'(w_sub_q) * AXI_DATA_W +: AXI_DATA_W];
assign m_wstrb_o   = s_wstrb_i[32'(w_sub_q) * AB +: AB];
assign m_wlast_o   = s_wlast_i && w_sub_last;
assign s_wready_o    = m_wready_i && w_sub_last;

always_ff @(posedge clk_i or negedge rst_ni) begin
  if (!rst_ni) begin
    w_sub_q <= '0;
  end else if (m_wvalid_o && m_wready_i) begin
    w_sub_q <= w_sub_last ? '0 : (w_sub_q + RSW'(1));
  end
end

assign s_bid_o    = m_bid_i;
assign s_bresp_o  = m_bresp_i;
assign s_bvalid_o = m_bvalid_i;
endmodule
