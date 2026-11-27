// SPDX-FileCopyrightText: 2026 Harishankar Narayanan
// SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
//
// gml_top for a pure-OBI RISC-V SoC (CV32E40P, CV32E40X, Ibex, PULP): 32-bit OBI register slave
// and a single unified OBI_DATA_W-bit OBI memory master (gml_obi_mem, default 32-bit). Builds the
// core with WR_ACK = 1 so FENCE waits for every write completion.

module gml_top_obi #(
    parameter int T           = 8,
    parameter int BANKS       = 2,
    parameter int K_DEPTH     = 1,
    parameter int FIFO_DEPTH  = 8,
    parameter int MACQ_DEPTH  = 4,
    parameter int SCMD_DEPTH  = 2,
    parameter bit SHARED_PORT = 1'b0,
    parameter int PROG_BYTES  = 64,
    parameter int ACC_FORM    = gml_pkg::ACC_CPA,
    parameter bit CLK_GATE    = 1'b1,
    parameter bit ROOT_CG     = 1'b0,
    parameter int MAX_OUT     = 16,
    parameter int WR_OUT_MAX  = MAX_OUT,
    parameter int PANEL_BYTES = 0,
    parameter int MAC_PIPE    = 2,
    parameter bit PERF        = 1'b1,
    parameter int EPI_LANES   = 0,
    parameter bit LOAD_C      = 1'b1,
    parameter int MEM_ADDR_W  = 32,
    parameter int OBI_DATA_W  = 32,      // OBI master data width (32, 64, ..., 2T*K_DEPTH*8)
    parameter bit WR_RVALID   = 1'b1,    // 1: OBI writes return m_rvalid_i; 0: reads only
    localparam int W  = 2 * T * K_DEPTH,
    localparam int VB = W * 8,
    localparam int OB = OBI_DATA_W / 8
) (
    input  logic                    clk_i,
    input  logic                    rst_ni,
    // 32-bit OBI slave (registers, spec 6.4)
    input  logic                    reg_req_i,
    output logic                    reg_gnt_o,
    input  logic [11:0]             reg_addr_i,
    input  logic                    reg_we_i,
    input  logic [3:0]              reg_be_i,
    input  logic [31:0]             reg_wdata_i,
    output logic                    reg_rvalid_o,
    output logic [31:0]             reg_rdata_o,
    output logic                    irq_o,
    // unified OBI master (memory)
    output logic                    m_req_o,
    input  logic                    m_gnt_i,
    output logic [MEM_ADDR_W-1:0]   m_addr_o,
    output logic                    m_we_o,
    output logic [OB-1:0]           m_be_o,
    output logic [OBI_DATA_W-1:0]   m_wdata_o,
    input  logic                    m_rvalid_i,
    input  logic [OBI_DATA_W-1:0]   m_rdata_i,
`ifndef GML_NO_PORT_DEFAULTS
    input  logic                    m_err_i   = 1'b0,
    input  logic                    test_en_i = 1'b0
`else
    input  logic                    m_err_i,
    input  logic                    test_en_i
`endif
);
  logic                  rd_req, rd_gnt, rd_rvalid, wr_req, wr_gnt, wr_done, bus_err, flush_unused, obi_pending;
  logic [MEM_ADDR_W-1:0] rd_addr, wr_addr;
  logic [VB-1:0]         rd_rdata, wr_wdata;
  logic [W-1:0]          wr_be;

  /* verilator lint_off PINCONNECTEMPTY */
  gml_top #(.T(T), .BANKS(BANKS), .K_DEPTH(K_DEPTH), .FIFO_DEPTH(FIFO_DEPTH), .MACQ_DEPTH(MACQ_DEPTH),
           .SCMD_DEPTH(SCMD_DEPTH), .SHARED_PORT(SHARED_PORT), .PROG_BYTES(PROG_BYTES), .ACC_FORM(ACC_FORM),
           .CLK_GATE(CLK_GATE), .ROOT_CG(ROOT_CG), .WR_ACK(1'b1), .WR_OUT_MAX(WR_OUT_MAX),
           .PANEL_BYTES(PANEL_BYTES), .MAC_PIPE(MAC_PIPE), .PERF(PERF),
           .EPI_LANES(EPI_LANES), .LOAD_C(LOAD_C), .MEM_ADDR_W(MEM_ADDR_W)) u_gml (
      .clk_i, .rst_ni, .test_en_i,
      .reg_req_i, .reg_gnt_o, .reg_addr_i, .reg_we_i, .reg_be_i, .reg_wdata_i,
      .reg_rvalid_o, .reg_rdata_o, .irq_o,
      .rd_req_o(rd_req), .rd_addr_o(rd_addr), .rd_gnt_i(rd_gnt), .rd_rvalid_i(rd_rvalid), .rd_rdata_i(rd_rdata),
      .wr_req_o(wr_req), .wr_addr_o(wr_addr), .wr_be_o(wr_be), .wr_wdata_o(wr_wdata), .wr_gnt_i(wr_gnt),
      .wr_done_i(wr_done), .bus_err_i(bus_err), .flush_o(flush_unused),
      .mem_attr_o(), .mem_user_o(), .ext_pending_i(obi_pending));
  /* verilator lint_on PINCONNECTEMPTY */

  gml_obi_mem #(.W(W), .OBI_DATA_W(OBI_DATA_W), .MEM_ADDR_W(MEM_ADDR_W), .MAX_OUT(MAX_OUT),
                .WR_RVALID(WR_RVALID)) u_obi (
      .clk_i, .rst_ni,
      .rd_req_i(rd_req), .rd_addr_i(rd_addr), .rd_gnt_o(rd_gnt), .rd_rvalid_o(rd_rvalid), .rd_rdata_o(rd_rdata),
      .wr_req_i(wr_req), .wr_addr_i(wr_addr), .wr_be_i(wr_be), .wr_wdata_i(wr_wdata), .wr_gnt_o(wr_gnt),
      .wr_done_o(wr_done), .bus_err_o(bus_err), .pending_o(obi_pending),
      .m_req_o, .m_gnt_i, .m_addr_o, .m_we_o, .m_be_o, .m_wdata_o, .m_rvalid_i, .m_rdata_i, .m_err_i);

  /* verilator lint_off UNUSEDSIGNAL */
  logic unused_fl;
  assign unused_fl = flush_unused;
  /* verilator lint_on UNUSEDSIGNAL */

endmodule
