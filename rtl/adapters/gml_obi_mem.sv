// SPDX-FileCopyrightText: 2026 Harishankar Narayanan
// SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
//
// Unified OBI v1.x memory master & width downsizer for the core's two memory ports (spec 6.3).
// Bridges gml_top's W-byte read and write ports onto a single OBI master port of width
// OBI_DATA_W (power of two dividing W*8, e.g. 32 or 64 bits for CV32E40P / CV32E40X / Ibex /
// PULP crossbars, or W*8 for native-width single-master OBI).
//
//   * Arbitrates read and write requests round-robin onto one OBI master port.
//   * Serializes each W-byte transfer into RATIO = (W*8) / OBI_DATA_W narrow OBI beats.
//   * Grants the core on sub-beat 0's m_gnt_i and autonomously streams sub-beats 1..RATIO-1 from
//     internal registers, holding ungranted requests unchanged per OBI stability rules.
//   * If the core drops an ungranted sub-beat 0 request at START/ABORT, finishes that single
//     narrow beat as an orphan and discards its response without forwarding it or setting bus_err_o.
//   * WR_RVALID = 1 (OpenHW OBI v1.2+): both reads and writes produce an m_rvalid_i response;
//     wr_done_o pulses when the final sub-beat's write response arrives (use WR_ACK = 1 on gml_top).
//   * WR_RVALID = 0 (SRAM-style OBI, e.g. Ibex simple bus): only reads produce m_rvalid_i;
//     wr_done_o pulses when the final write sub-beat is granted.

module gml_obi_mem #(
    parameter int W          = 16,               // core port width in bytes (2T)
    parameter int OBI_DATA_W = 32,               // OBI master data width in bits (power of two dividing W*8)
    parameter int MEM_ADDR_W = 32,               // address width [32, 64]
    parameter int MAX_OUT    = 16,               // core transactions in flight
    parameter bit WR_RVALID  = 1'b1,             // 1: OBI writes return m_rvalid_i; 0: reads only
    localparam int VB    = W * 8,
    localparam int OB    = OBI_DATA_W / 8,
    localparam int RATIO = VB / OBI_DATA_W,
    localparam int TDEPTH = MAX_OUT * RATIO,
    localparam int TCW    = $clog2(TDEPTH + 1)
) (
    input  logic                    clk_i,
    input  logic                    rst_ni,
    // core read port (W bytes)
    input  logic                    rd_req_i,
    input  logic [MEM_ADDR_W-1:0]   rd_addr_i,
    output logic                    rd_gnt_o,
    output logic                    rd_rvalid_o,
    output logic [VB-1:0]           rd_rdata_o,
    // core write port (W bytes, completion on wr_done_o)
    input  logic                    wr_req_i,
    input  logic [MEM_ADDR_W-1:0]   wr_addr_i,
    input  logic [W-1:0]            wr_be_i,
    input  logic [VB-1:0]           wr_wdata_i,
    output logic                    wr_gnt_o,
    output logic                    wr_done_o,
    output logic                    bus_err_o,
    output logic                    pending_o,
    // unified OBI master
    output logic                    m_req_o,
    input  logic                    m_gnt_i,
    output logic [MEM_ADDR_W-1:0]   m_addr_o,
    output logic                    m_we_o,
    output logic [OB-1:0]           m_be_o,
    output logic [OBI_DATA_W-1:0]   m_wdata_o,
    input  logic                    m_rvalid_i,
    input  logic [OBI_DATA_W-1:0]   m_rdata_i,
`ifndef GML_NO_PORT_DEFAULTS
    input  logic                    m_err_i = 1'b0
`else
    input  logic                    m_err_i
`endif
);
  localparam int SW = (RATIO > 1) ? $clog2(RATIO) : 1;

  generate
    if (OBI_DATA_W < 8 || (OBI_DATA_W & (OBI_DATA_W - 1)) != 0 || OBI_DATA_W > VB || (VB % OBI_DATA_W) != 0) begin : g_bad_dw
      $error("gml_obi_mem: OBI_DATA_W must be a power of two in [8, W*8] dividing W*8");
    end
    if (MAX_OUT < 1) begin : g_bad_max_out
      $error("gml_obi_mem: MAX_OUT must be at least 1");
    end
  endgenerate

  logic                  act_q, act_wr_q, orph_q, rr_wr_q;
  logic [SW-1:0]         sub_q;
  logic [MEM_ADDR_W-1:0] addr_q;
  logic [VB-1:0]         wdata_q;
  logic [W-1:0]          wbe_q;

  logic [TCW-1:0]        tag_cnt;
  logic                  tag_room, cand_rd, cand_wr, sel_wr, cur_v, cur_wr, cur_orph;
  logic [SW-1:0]         cur_sub;
  logic [MEM_ADDR_W-1:0] base_addr;
  logic [VB-1:0]         full_wdata;
  logic [W-1:0]          full_wbe;
  logic                  m_fire, sub_last, need_tag;

  // Keep room for a full RATIO-beat transfer before starting sub-beat 0
  assign tag_room   = (32'(tag_cnt) + RATIO) <= TDEPTH;
  assign cand_rd    = rd_req_i && tag_room;
  assign cand_wr    = wr_req_i && (WR_RVALID ? tag_room : 1'b1);
  assign sel_wr     = cand_wr && (!cand_rd || rr_wr_q);

  assign cur_v      = act_q || cand_rd || cand_wr;
  assign cur_wr     = act_q ? act_wr_q : sel_wr;
  assign cur_sub    = act_q ? sub_q    : '0;
  assign cur_orph   = act_q && (sub_q == '0) && (orph_q || !(act_wr_q ? wr_req_i : rd_req_i));
  assign base_addr  = act_q ? addr_q   : (sel_wr ? wr_addr_i  : rd_addr_i);
  assign full_wdata = act_q ? wdata_q  : wr_wdata_i;
  assign full_wbe   = act_q ? wbe_q    : wr_be_i;

  assign m_req_o    = cur_v;
  assign m_we_o     = cur_wr;
  assign m_addr_o   = base_addr + MEM_ADDR_W'(32'(cur_sub) * OB);
  assign m_wdata_o  = full_wdata[32'(cur_sub) * OBI_DATA_W +: OBI_DATA_W];
  assign m_be_o     = cur_wr ? full_wbe[32'(cur_sub) * OB +: OB] : {OB{1'b1}};
  assign m_fire     = m_req_o && m_gnt_i;
  assign sub_last   = cur_orph || (cur_sub == SW'(RATIO - 1));

  // Grant the core on sub-beat 0's m_gnt_i (unless dropped into an orphan while waiting)
  assign rd_gnt_o   = m_fire && (cur_sub == '0) && !cur_wr && !cur_orph;
  assign wr_gnt_o   = m_fire && (cur_sub == '0) &&  cur_wr && !cur_orph;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      act_q <= 1'b0; act_wr_q <= 1'b0; orph_q <= 1'b0; rr_wr_q <= 1'b0;
      sub_q <= '0; addr_q <= '0; wdata_q <= '0; wbe_q <= '0;
    end else begin
      if (m_fire && (cur_sub == '0) && !cur_orph) rr_wr_q <= !cur_wr;
      if (m_fire) begin
        if (sub_last) begin
          act_q  <= 1'b0;
          orph_q <= 1'b0;
          sub_q  <= '0;
        end else begin
          act_q    <= 1'b1;
          act_wr_q <= cur_wr;
          orph_q   <= 1'b0;
          sub_q    <= cur_sub + SW'(1);
          if (!act_q) begin
            addr_q  <= base_addr;
            wdata_q <= full_wdata;
            wbe_q   <= full_wbe;
          end
        end
      end else if (cur_v) begin
        if (!act_q) begin
          act_q    <= 1'b1;
          act_wr_q <= cur_wr;
          sub_q    <= '0;
          addr_q   <= base_addr;
          wdata_q  <= full_wdata;
          wbe_q    <= full_wbe;
          orph_q   <= 1'b0;
        end else if (sub_q == '0) begin
          orph_q <= orph_q || !(act_wr_q ? wr_req_i : rd_req_i);
        end
      end
    end
  end

  // Response tag FIFO: {is_wr, is_last, core_own}, with zero-latency bypass when empty
  assign need_tag = !cur_wr || WR_RVALID;
  logic [2:0] tag_in, tag_head, tag_v, unused_th1;
  logic       bypass, t_wr, t_last, t_own;
  assign tag_in = {cur_wr, sub_last, !cur_orph};
  assign bypass = (tag_cnt == '0);

  /* verilator lint_off PINCONNECTEMPTY */
  gml_fifo #(.WIDTH(3), .DEPTH(TDEPTH)) u_otag (
      .clk_i, .rst_ni, .clear_i(1'b0), .test_en_i(1'b0),
      .push_i(m_fire && need_tag && !(bypass && m_rvalid_i)),
      .data_i(tag_in),
      .pop_i({1'b0, m_rvalid_i && !bypass}),
      .head0_o(tag_head), .next0_o(), .next1_o(), .head1_o(unused_th1), .count_o(tag_cnt));
  /* verilator lint_on PINCONNECTEMPTY */

  assign tag_v = bypass ? tag_in : tag_head;
  assign {t_wr, t_last, t_own} = tag_v;

  logic sp_rvalid;
  assign sp_rvalid = m_rvalid_i && bypass && !(m_fire && need_tag);

  logic rd_beat_ok, wr_beat_ok;
  assign rd_beat_ok = m_rvalid_i && !sp_rvalid && t_own && !t_wr;
  assign wr_beat_ok = m_rvalid_i && !sp_rvalid && t_own &&  t_wr;

  logic rd_err_out, wr_err_out;
  if (RATIO == 1) begin : g_resp1
    assign rd_rvalid_o = rd_beat_ok;
    assign rd_rdata_o  = m_rdata_i;
    assign rd_err_out  = rd_beat_ok && m_err_i;
    assign wr_done_o   = WR_RVALID ? wr_beat_ok : (m_fire && cur_wr && !cur_orph);
    assign wr_err_out  = wr_beat_ok && m_err_i;
    /* verilator lint_off UNUSEDSIGNAL */
    logic unused_tlast;
    assign unused_tlast = t_last;
    /* verilator lint_on UNUSEDSIGNAL */
  end else begin : g_resp_narrow
    logic [(RATIO-1)*OBI_DATA_W-1:0] rbuf_q;
    logic [SW-1:0]                   rsub_q;
    logic                            rerr_q, werr_q;
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        rbuf_q <= '0; rsub_q <= '0; rerr_q <= 1'b0; werr_q <= 1'b0;
      end else begin
        if (rd_beat_ok) begin
          if (t_last) begin
            rsub_q <= '0;
            rerr_q <= 1'b0;
          end else begin
            rbuf_q[32'(rsub_q) * OBI_DATA_W +: OBI_DATA_W] <= m_rdata_i;
            rsub_q <= rsub_q + SW'(1);
            rerr_q <= rerr_q || m_err_i;
          end
        end
        if (wr_beat_ok) begin
          werr_q <= t_last ? 1'b0 : (werr_q || m_err_i);
        end
      end
    end
    assign rd_rvalid_o = rd_beat_ok && t_last;
    assign rd_rdata_o  = {m_rdata_i, rbuf_q};
    assign rd_err_out  = rd_rvalid_o && (rerr_q || m_err_i);
    assign wr_done_o   = WR_RVALID ? (wr_beat_ok && t_last)
                                   : (m_fire && cur_wr && sub_last && !cur_orph);
    assign wr_err_out  = (wr_beat_ok && t_last) && (werr_q || m_err_i);
  end

  assign bus_err_o = sp_rvalid || rd_err_out || wr_err_out;
  assign pending_o = act_q || (tag_cnt != '0);

endmodule
