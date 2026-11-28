// SPDX-FileCopyrightText: 2026 Harishankar Narayanan
// SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
//
// AXI4 bus attribute registers for gml_top_axi (spec 6.4): MEM_ATTR (0x038) and MEM_USER (0x03C),
// plus their capability bits HAS_MEM_ATTR and USER_W in HW_CONFIG3 (0x034, [4] and [10:5]).
//
// The registers sit beside gml_top on its register port: requests go to gml_top unchanged (it reads
// 0 at 0x038/0x03C and ignores writes there), and this block adds its values into gml_top's read
// data, which follows a request by one cycle. Both registers are idle-writable, like ADDR_HI: a
// write lands only while idle_i (gml_top idle_o: no run and nothing in flight). Byte enables apply
// per byte. MEM_ATTR is {AxREGION[15:12], AxQOS[11:8], AxCACHE[7:4], 0, AxPROT[2:0]} and resets to
// the AXPROT/AXCACHE/AXQOS/AXREGION parameters; MEM_USER holds USER_W bits and resets to AXUSER
// (no flops, reads 0, when USER_W = 0).

module gml_attr_regs #(
    parameter int USER_W   = 0,         // AxUSER width [0, 32]
    parameter int AXPROT   = 0,
    parameter int AXCACHE  = 0,
    parameter int AXQOS    = 0,
    parameter int AXREGION = 0,
    parameter int AXUSER   = 0,
    localparam int UW = (USER_W > 0) ? USER_W : 1
) (
    input  logic          clk_i,
    input  logic          rst_ni,
    // register port requests (the same signals that go to gml_top)
    input  logic          reg_req_i,
    input  logic [11:0]   reg_addr_i,
    input  logic          reg_we_i,
    input  logic [3:0]    reg_be_i,
    input  logic [31:0]   reg_wdata_i,
    // gml_top's read data, and the read data with these registers added
    input  logic [31:0]   reg_rdata_i,
    output logic [31:0]   reg_rdata_o,
    input  logic          idle_i,
    // to the AXI4 master
    output logic [15:0]   mem_attr_o,
    output logic [UW-1:0] mem_user_o
);
  localparam logic [15:0] ATTR_RST = {4'(AXREGION), 4'(AXQOS), 4'(AXCACHE), 1'b0, 3'(AXPROT)};
  localparam logic [15:0] ATTR_MSK = 16'hFFF7;
  localparam logic [31:0] CFG3_BITS = {21'd0, 6'(USER_W), 1'b1, 4'd0};

  logic [11:0] addr_w;
  logic        wr;
  assign addr_w = {reg_addr_i[11:2], 2'b00};
  assign wr     = reg_req_i && reg_we_i && idle_i;

  logic [15:0] attr_q;
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      attr_q <= ATTR_RST;
    end else if (wr && addr_w == 12'h038) begin
      if (reg_be_i[0]) attr_q[7:0]  <= reg_wdata_i[7:0]  & ATTR_MSK[7:0];
      if (reg_be_i[1]) attr_q[15:8] <= reg_wdata_i[15:8] & ATTR_MSK[15:8];
    end
  end
  assign mem_attr_o = attr_q;

  logic [31:0] user_rd;
  if (USER_W > 0) begin : g_user
    localparam logic [31:0] AXUSER_BITS = 32'(AXUSER);
    logic [UW-1:0] user_q;
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        user_q <= AXUSER_BITS[UW-1:0];
      end else if (wr && addr_w == 12'h03C) begin
        for (int b = 0; b < UW; b++) begin
          if (reg_be_i[b / 8]) user_q[b] <= reg_wdata_i[b];
        end
      end
    end
    assign mem_user_o = user_q;
    assign user_rd    = 32'(user_q);
  end else begin : g_no_user
    assign mem_user_o = '0;
    assign user_rd    = 32'd0;
  end

  // which of this block's values the response to the last read request carries (held like
  // gml_regs' read data until the next read)
  logic cfg3_q, attr_rd_q, user_rd_q;
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      cfg3_q <= 1'b0; attr_rd_q <= 1'b0; user_rd_q <= 1'b0;
    end else if (reg_req_i && !reg_we_i) begin
      cfg3_q    <= addr_w == 12'h034;
      attr_rd_q <= addr_w == 12'h038;
      user_rd_q <= addr_w == 12'h03C;
    end
  end
  assign reg_rdata_o = reg_rdata_i | ({32{cfg3_q}} & CFG3_BITS) | ({32{attr_rd_q}} & {16'd0, attr_q})
                     | ({32{user_rd_q}} & user_rd);

  /* verilator lint_off UNUSEDSIGNAL */
  logic unused_addr_lo;
  assign unused_addr_lo = ^{reg_addr_i[1:0], reg_be_i[3:2], reg_wdata_i[31:16]};
  /* verilator lint_on UNUSEDSIGNAL */

  if (USER_W < 0 || USER_W > 32) begin : g_bad_userw
    $error("gml_attr_regs: USER_W must be in [0, 32]");
  end
endmodule
