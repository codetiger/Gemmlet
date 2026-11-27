// SPDX-FileCopyrightText: 2026 Harishankar Narayanan
// SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
//
// gml_top with an AMBA APB3/APB4 register port (gml_apb_regs). The memory ports stay native
// (OBI-style, W bytes, spec 6.3), for tightly coupled SRAM, gml_obi_mem, or gml_axi_mem.

module gml_top_apb #(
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
    parameter bit WR_ACK      = 1'b0,
    parameter int WR_OUT_MAX  = 15,
    parameter int PANEL_BYTES = 0,
    parameter int MAC_PIPE    = 2,
    parameter bit PERF        = 1'b1,
    parameter int EPI_LANES   = 0,      // TFLite epilogue lanes, 0 = none (gml_top)
    parameter bit LOAD_C      = 1'b1,
    parameter int MEM_ADDR_W  = 32,
    parameter int ADDR_W      = 12,
    parameter bit CHECK_PROT  = 1'b0,
    localparam int W  = 2 * T * K_DEPTH,
    localparam int VB = W * 8
) (
    input  logic                  clk_i,
    input  logic                  rst_ni,
    // APB3 / APB4 slave (registers, spec 6.4)
    input  logic                  s_psel_i,
    input  logic                  s_penable_i,
    input  logic [ADDR_W-1:0]     s_paddr_i,
    input  logic                  s_pwrite_i,
    input  logic [31:0]           s_pwdata_i,
`ifndef GML_NO_PORT_DEFAULTS
    input  logic [3:0]            s_pstrb_i     = 4'hF,
    input  logic [2:0]            s_pprot_i     = 3'b001,
`else
    input  logic [3:0]            s_pstrb_i,
    input  logic [2:0]            s_pprot_i,
`endif
    output logic                  s_pready_o,
    output logic [31:0]           s_prdata_o,
    output logic                  s_pslverr_o,
    output logic                  irq_o,
    // memory read port (W bytes)
    output logic                  rd_req_o,
    output logic [MEM_ADDR_W-1:0] rd_addr_o,
    input  logic                  rd_gnt_i,
    input  logic                  rd_rvalid_i,
    input  logic [VB-1:0]         rd_rdata_i,
    // memory write port (W bytes, byte enables)
    output logic                  wr_req_o,
    output logic [MEM_ADDR_W-1:0] wr_addr_o,
    output logic [W-1:0]          wr_be_o,
    output logic [VB-1:0]         wr_wdata_o,
    input  logic                  wr_gnt_i,
    input  logic                  wr_done_i,
    input  logic                  bus_err_i,
    output logic                  flush_o,
`ifndef GML_NO_PORT_DEFAULTS  // see gml_top
    input  logic                  ext_pending_i = 1'b0,
    input  logic                  test_en_i     = 1'b0
`else
    input  logic                  ext_pending_i,
    input  logic                  test_en_i
`endif
);
  logic        reg_req, reg_gnt, reg_we, reg_rvalid;
  logic [11:0] reg_addr;
  logic [3:0]  reg_be;
  logic [31:0] reg_wdata, reg_rdata;

  gml_apb_regs #(.ADDR_W(ADDR_W), .CHECK_PROT(CHECK_PROT)) u_apb (
      .clk_i, .rst_ni,
      .s_psel_i, .s_penable_i, .s_paddr_i, .s_pwrite_i, .s_pwdata_i,
      .s_pstrb_i, .s_pprot_i, .s_pready_o, .s_prdata_o, .s_pslverr_o,
      .reg_req_o(reg_req), .reg_gnt_i(reg_gnt), .reg_addr_o(reg_addr), .reg_we_o(reg_we),
      .reg_be_o(reg_be), .reg_wdata_o(reg_wdata), .reg_rvalid_i(reg_rvalid), .reg_rdata_i(reg_rdata));

  /* verilator lint_off PINCONNECTEMPTY */
  gml_top #(.T(T), .BANKS(BANKS), .K_DEPTH(K_DEPTH), .FIFO_DEPTH(FIFO_DEPTH), .MACQ_DEPTH(MACQ_DEPTH),
           .SCMD_DEPTH(SCMD_DEPTH), .SHARED_PORT(SHARED_PORT), .PROG_BYTES(PROG_BYTES), .ACC_FORM(ACC_FORM),
           .CLK_GATE(CLK_GATE), .ROOT_CG(ROOT_CG), .WR_ACK(WR_ACK), .WR_OUT_MAX(WR_OUT_MAX),
           .PANEL_BYTES(PANEL_BYTES), .MAC_PIPE(MAC_PIPE), .PERF(PERF),
           .EPI_LANES(EPI_LANES), .LOAD_C(LOAD_C), .MEM_ADDR_W(MEM_ADDR_W)) u_gml (
      .clk_i, .rst_ni, .test_en_i,
      .reg_req_i(reg_req), .reg_gnt_o(reg_gnt), .reg_addr_i(reg_addr), .reg_we_i(reg_we),
      .reg_be_i(reg_be), .reg_wdata_i(reg_wdata), .reg_rvalid_o(reg_rvalid), .reg_rdata_o(reg_rdata),
      .irq_o,
      .rd_req_o, .rd_addr_o, .rd_gnt_i, .rd_rvalid_i, .rd_rdata_i,
      .wr_req_o, .wr_addr_o, .wr_be_o, .wr_wdata_o, .wr_gnt_i, .wr_done_i, .bus_err_i,
      .flush_o, .mem_attr_o(), .mem_user_o(), .ext_pending_i);
  /* verilator lint_on PINCONNECTEMPTY */

endmodule
