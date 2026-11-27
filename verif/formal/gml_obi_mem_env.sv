// SPDX-FileCopyrightText: 2026 Harishankar Narayanan
// SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
//
// Formal environment for gml_obi_mem (verif/formal/gml_obi_mem.sby), W = 4 bytes (32-bit core
// port) over an OBI_DATA_W-bit unified OBI master (32-bit native or 16-bit 2:1 downsized), with
// WR_RVALID = 1 (OpenHW OBI v1.2+ write responses) and WR_RVALID = 0 (SRAM-style read-only
// responses). Proves OBI master request stability, exact read data reassembly in order without
// orphan leakage, exact wr_done accounting, and embedded FIFO invariants.

module gml_obi_mem_env #(
    parameter int OBI_DATA_W = 32,
    parameter int MAX_OUT    = 2,
    parameter bit WR_RVALID  = 1'b1,
    localparam int OB    = OBI_DATA_W / 8,
    localparam int RATIO = 32 / OBI_DATA_W,
    localparam int TQ    = MAX_OUT * RATIO + 2
) (
    input  logic        clk_i,
    input  logic        rst_ni,
    input  logic        rd_req_i,
    input  logic [31:0] rd_addr_i,
    input  logic        wr_req_i,
    input  logic [31:0] wr_addr_i,
    input  logic [3:0]  wr_be_i,
    input  logic [31:0] wr_wdata_i,
    input  logic        m_gnt_i,
    input  logic        m_rvalid_i,
    input  logic        m_err_i
);
  logic                  rd_gnt, rd_rvalid, wr_gnt, wr_done, bus_err, pending;
  logic [31:0]           rd_rdata;
  logic                  m_req, m_we;
  logic [31:0]           m_addr;
  logic [OB-1:0]         m_be;
  logic [OBI_DATA_W-1:0] m_wdata, m_rdata;

  gml_obi_mem #(.W(4), .OBI_DATA_W(OBI_DATA_W), .MEM_ADDR_W(32), .MAX_OUT(MAX_OUT),
                .WR_RVALID(WR_RVALID)) dut (
      .clk_i, .rst_ni,
      .rd_req_i, .rd_addr_i, .rd_gnt_o(rd_gnt), .rd_rvalid_o(rd_rvalid), .rd_rdata_o(rd_rdata),
      .wr_req_i, .wr_addr_i, .wr_be_i, .wr_wdata_i, .wr_gnt_o(wr_gnt), .wr_done_o(wr_done),
      .bus_err_o(bus_err), .pending_o(pending),
      .m_req_o(m_req), .m_gnt_i, .m_addr_o(m_addr), .m_we_o(m_we), .m_be_o(m_be), .m_wdata_o(m_wdata),
      .m_rvalid_i, .m_rdata_i(m_rdata), .m_err_i);

  logic past_valid = 1'b0;
  always_ff @(posedge clk_i) past_valid <= 1'b1;
  always_comb if (!past_valid) assume (!rst_ni);
  logic run;
  assign run = past_valid && rst_ni;

  // Core side OBI rules (waiting request is held unchanged or dropped at START/ABORT)
  logic        p_rd_wait, p_wr_wait;
  logic [31:0] p_rd_addr, p_wr_addr, p_wr_wdata;
  logic [3:0]  p_wr_be;
  always_ff @(posedge clk_i) begin
    p_rd_wait  <= rst_ni && rd_req_i && !rd_gnt;  p_rd_addr  <= rd_addr_i;
    p_wr_wait  <= rst_ni && wr_req_i && !wr_gnt;  p_wr_addr  <= wr_addr_i;
    p_wr_wdata <= wr_wdata_i;                     p_wr_be    <= wr_be_i;
  end
  always_comb begin
    assume (rd_addr_i[1:0] == 2'b00 && wr_addr_i[1:0] == 2'b00);
    // Avoid 32-bit wrap when sub-beat offsets (+OB) are added
    assume (rd_addr_i[31:16] == 16'd0 && wr_addr_i[31:16] == 16'd0);
    if (run && p_rd_wait) assume (!rd_req_i || rd_addr_i == p_rd_addr);
    if (run && p_wr_wait) assume (!wr_req_i || (wr_addr_i == p_wr_addr && wr_wdata_i == p_wr_wdata
                                                && wr_be_i == p_wr_be));
  end

  // OBI slave model: FIFO of accepted requests expecting m_rvalid_i (any latency >= 1 cycle;
  // data returned on read beat at address `a` is `a[OBI_DATA_W-1:0] ^ 16'hA500` so sub-beats differ)
  function automatic logic [OBI_DATA_W-1:0] beat_val(input logic [31:0] a);
    beat_val = OBI_DATA_W'(a) ^ OBI_DATA_W'(32'hA5A5_5A00 + a);
  endfunction

  logic [TQ-1:0][31:0] sq_addr;
  logic [3:0]          sq_n;
  logic                m_fire, resp_req;
  assign m_fire   = m_req && m_gnt_i;
  assign resp_req = m_fire && (!m_we || WR_RVALID);
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      sq_n <= '0;
    end else begin
      for (int i = 0; i < TQ - 1; i++)
        sq_addr[i] <= m_rvalid_i ? sq_addr[i + 1] : sq_addr[i];
      if (resp_req)
        sq_addr[32'(sq_n) - 32'(m_rvalid_i)] <= m_addr;
      sq_n <= sq_n + 4'(resp_req) - 4'(m_rvalid_i);
    end
  end
  always_comb begin
    if (rst_ni && m_rvalid_i) assume (sq_n != '0);   // slave answers >= 1 cycle after grant
  end
  assign m_rdata = beat_val(sq_addr[0]);

  // Master OBI stability check
  logic                  p_m_wait, p_m_we;
  logic [31:0]           p_m_addr;
  logic [OB-1:0]         p_m_be;
  logic [OBI_DATA_W-1:0] p_m_wdata;
  always_ff @(posedge clk_i) begin
    p_m_wait  <= rst_ni && m_req && !m_gnt_i;
    p_m_we    <= m_we;
    p_m_addr  <= m_addr;
    p_m_be    <= m_be;
    p_m_wdata <= m_wdata;
  end

  // Reference core read/write trackers
  logic [MAX_OUT:0][31:0] cr_addr;
  logic [2:0]             cr_n, cw_n;
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      cr_n <= '0; cw_n <= '0;
    end else begin
      for (int i = 0; i < MAX_OUT; i++)
        cr_addr[i] <= rd_rvalid ? cr_addr[i + 1] : cr_addr[i];
      if (rd_gnt) cr_addr[32'(cr_n) - 32'(rd_rvalid)] <= rd_addr_i;
      cr_n <= cr_n + 3'(rd_gnt) - 3'(rd_rvalid);
      cw_n <= cw_n + 3'(wr_gnt) - 3'(wr_done);
    end
  end

  logic [31:0] exp_rdata;
  always_comb begin
    for (int s = 0; s < RATIO; s++) begin
      exp_rdata[s * OBI_DATA_W +: OBI_DATA_W] = beat_val(cr_addr[0] + 32'(s * OB));
    end
  end

  always_comb begin
    if (run) begin
      if (p_m_wait) assert (m_req && m_we == p_m_we && m_addr == p_m_addr && m_be == p_m_be
                            && (!m_we || m_wdata == p_m_wdata));
      assert (!rd_gnt || rd_req_i);
      assert (!wr_gnt || wr_req_i);
      assert (!(rd_gnt && wr_gnt));
      if (rd_rvalid) begin
        assert (cr_n != '0);
        assert (rd_rdata == exp_rdata);
      end
      if (wr_done) assert ((cw_n != '0) || (!WR_RVALID && wr_gnt));
      assert (!bus_err || rd_rvalid || wr_done);
      if (cr_n != '0 || cw_n != '0 || sq_n != '0) assert (pending);
    end
  end

  logic orph_seen_q;
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) orph_seen_q <= 1'b0;
    else if ((p_rd_wait && !rd_req_i) || (p_wr_wait && !wr_req_i)) orph_seen_q <= 1'b1;
  end
  always_ff @(posedge clk_i) begin
    if (run) begin
      cover (orph_seen_q && rd_rvalid);
      cover (orph_seen_q && wr_done);
      cover (bus_err);
    end
  end
endmodule
