// SPDX-FileCopyrightText: 2026 Harishankar Narayanan
// SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
//
// gml_top attached to a Rocket / BOOM / Shuttle tile through RoCC (gml_rocc_regs): registers are
// reached with custom-0 gml.wr / gml.rd / gml.irq instructions. The memory ports stay native
// (OBI-style, W bytes, spec 6.3), for tightly coupled SRAM, gml_obi_mem, or gml_axi_mem.

module gml_top_rocc #(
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
    parameter int EPI_LANES   = 0,
    parameter bit LOAD_C      = 1'b1,
    parameter int MEM_ADDR_W  = 32,
    parameter int XLEN        = 64,
    parameter logic [6:0] OPCODE = 7'b0001011,
    parameter logic [6:0] FUNCT7 = 7'b0000000,
    parameter bit CHECK_PRIV  = 1'b0,
    localparam int W  = 2 * T * K_DEPTH,
    localparam int VB = W * 8
) (
    input  logic                  clk_i,
    input  logic                  rst_ni,
    // RoCC command / response (gml_rocc_regs)
    input  logic                  rocc_cmd_valid_i,
    output logic                  rocc_cmd_ready_o,
    input  logic [6:0]            rocc_cmd_inst_funct_i,
    input  logic [4:0]            rocc_cmd_inst_rs2_i,
    input  logic [4:0]            rocc_cmd_inst_rs1_i,
    input  logic                  rocc_cmd_inst_xd_i,
    input  logic                  rocc_cmd_inst_xs1_i,
    input  logic                  rocc_cmd_inst_xs2_i,
    input  logic [4:0]            rocc_cmd_inst_rd_i,
    input  logic [6:0]            rocc_cmd_inst_opcode_i,
    input  logic [XLEN-1:0]       rocc_cmd_rs1_i,
    input  logic [XLEN-1:0]       rocc_cmd_rs2_i,
`ifndef GML_NO_PORT_DEFAULTS
    input  logic [1:0]            rocc_cmd_status_prv_i = 2'b11,
`else
    input  logic [1:0]            rocc_cmd_status_prv_i,
`endif
    output logic                  rocc_resp_valid_o,
    input  logic                  rocc_resp_ready_i,
    output logic [4:0]            rocc_resp_rd_o,
    output logic [XLEN-1:0]       rocc_resp_data_o,
    output logic                  rocc_busy_o,
    output logic                  rocc_interrupt_o,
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
`ifndef GML_NO_PORT_DEFAULTS
    input  logic                  ext_pending_i = 1'b0,
    input  logic                  test_en_i     = 1'b0
`else
    input  logic                  ext_pending_i,
    input  logic                  test_en_i
`endif
);
  logic        reg_req, reg_gnt, reg_we, reg_rvalid, gml_irq;
  logic [11:0] reg_addr;
  logic [3:0]  reg_be;
  logic [31:0] reg_wdata, reg_rdata;

  assign irq_o = gml_irq;

  gml_rocc_regs #(.XLEN(XLEN), .OPCODE(OPCODE), .FUNCT7(FUNCT7), .CHECK_PRIV(CHECK_PRIV)) u_rocc (
      .clk_i, .rst_ni,
      .rocc_cmd_valid_i, .rocc_cmd_ready_o,
      .rocc_cmd_inst_funct_i, .rocc_cmd_inst_rs2_i, .rocc_cmd_inst_rs1_i,
      .rocc_cmd_inst_xd_i, .rocc_cmd_inst_xs1_i, .rocc_cmd_inst_xs2_i,
      .rocc_cmd_inst_rd_i, .rocc_cmd_inst_opcode_i,
      .rocc_cmd_rs1_i, .rocc_cmd_rs2_i, .rocc_cmd_status_prv_i,
      .irq_i(gml_irq),
      .rocc_resp_valid_o, .rocc_resp_ready_i, .rocc_resp_rd_o, .rocc_resp_data_o,
      .rocc_busy_o, .rocc_interrupt_o,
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
      .irq_o(gml_irq),
      .rd_req_o, .rd_addr_o, .rd_gnt_i, .rd_rvalid_i, .rd_rdata_i,
      .wr_req_o, .wr_addr_o, .wr_be_o, .wr_wdata_o, .wr_gnt_i, .wr_done_i, .bus_err_i,
      .flush_o, .mem_attr_o(), .mem_user_o(), .ext_pending_i);
  /* verilator lint_on PINCONNECTEMPTY */

endmodule
