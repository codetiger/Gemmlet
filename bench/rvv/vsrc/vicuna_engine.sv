// SPDX-FileCopyrightText: 2026 Harishankar Narayanan
// SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
//
// Thin flat-port wrapper around TU Wien's Vicuna RVV 1.0 coprocessor (vproc_core, Zve32x) so
// OpenROAD-flow-scripts places and routes standard logic pins rather than SystemVerilog interface
// ports, and the CV32E40X + Vicuna Verilator SoC (vicuna_soc.sv) instantiates the exact same
// boundary (`u_vicuna`) for windowed SAIF activity capture. Zero logic added.

module vicuna_engine #(
    parameter int unsigned XIF_ID_W   = 4,
    parameter int unsigned XIF_MEM_W  = 128
) (
    input  logic                     clk_i,
    input  logic                     rst_ni,

    // CV-X-IF issue channel
    input  logic                     xif_issue_valid_i,
    output logic                     xif_issue_ready_o,
    input  logic [31:0]              xif_issue_instr_i,
    input  logic [1:0]               xif_issue_mode_i,
    input  logic [XIF_ID_W-1:0]      xif_issue_id_i,
    input  logic [31:0]              xif_issue_rs0_i,
    input  logic [31:0]              xif_issue_rs1_i,
    input  logic [1:0]               xif_issue_rs_valid_i,
    output logic                     xif_issue_accept_o,
    output logic                     xif_issue_writeback_o,
    output logic                     xif_issue_dualwrite_o,
    output logic                     xif_issue_dualread_o,
    output logic                     xif_issue_loadstore_o,
    output logic                     xif_issue_exc_o,

    // CV-X-IF commit channel
    input  logic                     xif_commit_valid_i,
    input  logic [XIF_ID_W-1:0]      xif_commit_id_i,
    input  logic                     xif_commit_kill_i,

    // CV-X-IF vector memory request & result channels (XIF_MEM_W-bit, matching Gemmlet T=8 128-bit port)
    output logic                     xif_mem_valid_o,
    input  logic                     xif_mem_ready_i,
    output logic [XIF_ID_W-1:0]      xif_mem_id_o,
    output logic [31:0]              xif_mem_addr_o,
    output logic [1:0]               xif_mem_mode_o,
    output logic                     xif_mem_we_o,
    output logic [2:0]               xif_mem_size_o,
    output logic [XIF_MEM_W/8-1:0]   xif_mem_be_o,
    output logic [1:0]               xif_mem_attr_o,
    output logic [XIF_MEM_W-1:0]     xif_mem_wdata_o,
    output logic                     xif_mem_last_o,
    output logic                     xif_mem_spec_o,
    input  logic                     xif_mem_exc_i,
    input  logic [5:0]               xif_mem_exccode_i,
    input  logic                     xif_mem_dbg_i,

    input  logic                     xif_memres_valid_i,
    input  logic [XIF_ID_W-1:0]      xif_memres_id_i,
    input  logic [XIF_MEM_W-1:0]     xif_memres_rdata_i,
    input  logic                     xif_memres_err_i,
    input  logic                     xif_memres_dbg_i,

    // CV-X-IF result channel
    output logic                     xif_result_valid_o,
    input  logic                     xif_result_ready_i,
    output logic [XIF_ID_W-1:0]      xif_result_id_o,
    output logic [31:0]              xif_result_data_o,
    output logic [4:0]               xif_result_rd_o,
    output logic                     xif_result_we_o,
    output logic                     xif_result_exc_o,
    output logic [5:0]               xif_result_exccode_o,
    output logic                     xif_result_err_o,
    output logic                     xif_result_dbg_o,

    output logic                     pending_load_o,
    output logic                     pending_store_o,

    // Vector CSR connections
    output logic [31:0]              csr_vtype_o,
    output logic [31:0]              csr_vl_o,
    output logic [31:0]              csr_vlenb_o,
    output logic [31:0]              csr_vstart_o,
    input  logic [31:0]              csr_vstart_i,
    input  logic                     csr_vstart_set_i,
    output logic [1:0]               csr_vxrm_o,
    input  logic [1:0]               csr_vxrm_i,
    input  logic                     csr_vxrm_set_i,
    output logic                     csr_vxsat_o,
    input  logic                     csr_vxsat_i,
    input  logic                     csr_vxsat_set_i,

    output logic [31:0]              pend_vreg_wr_map_o
);
  import vproc_pkg::*;

  vproc_xif #(
      .X_NUM_RS    (2),
      .X_ID_WIDTH  (XIF_ID_W),
      .X_MEM_WIDTH (XIF_MEM_W),
      .X_RFR_WIDTH (32),
      .X_RFW_WIDTH (32),
      .X_MISA      (32'd0)
  ) xif ();

  assign xif.issue_valid        = xif_issue_valid_i;
  assign xif_issue_ready_o      = xif.issue_ready;
  assign xif.issue_req.instr    = xif_issue_instr_i;
  assign xif.issue_req.mode     = xif_issue_mode_i;
  assign xif.issue_req.id       = xif_issue_id_i;
  assign xif.issue_req.rs[0]    = xif_issue_rs0_i;
  assign xif.issue_req.rs[1]    = xif_issue_rs1_i;
  assign xif.issue_req.rs_valid = xif_issue_rs_valid_i;
  assign xif_issue_accept_o     = xif.issue_resp.accept;
  assign xif_issue_writeback_o  = xif.issue_resp.writeback;
  assign xif_issue_dualwrite_o  = xif.issue_resp.dualwrite;
  assign xif_issue_dualread_o   = xif.issue_resp.dualread;
  assign xif_issue_loadstore_o  = xif.issue_resp.loadstore;
  assign xif_issue_exc_o        = xif.issue_resp.exc;

  assign xif.commit_valid       = xif_commit_valid_i;
  assign xif.commit.id          = xif_commit_id_i;
  assign xif.commit.commit_kill = xif_commit_kill_i;

  assign xif_mem_valid_o        = xif.mem_valid;
  assign xif.mem_ready          = xif_mem_ready_i;
  assign xif_mem_id_o           = xif.mem_req.id;
  assign xif_mem_addr_o         = xif.mem_req.addr;
  assign xif_mem_mode_o         = xif.mem_req.mode;
  assign xif_mem_we_o           = xif.mem_req.we;
  assign xif_mem_size_o         = xif.mem_req.size;
  assign xif_mem_be_o           = xif.mem_req.be;
  assign xif_mem_attr_o         = xif.mem_req.attr;
  assign xif_mem_wdata_o        = xif.mem_req.wdata;
  assign xif_mem_last_o         = xif.mem_req.last;
  assign xif_mem_spec_o         = xif.mem_req.spec;
  assign xif.mem_resp.exc       = xif_mem_exc_i;
  assign xif.mem_resp.exccode   = xif_mem_exccode_i;
  assign xif.mem_resp.dbg       = xif_mem_dbg_i;

  assign xif.mem_result_valid   = xif_memres_valid_i;
  assign xif.mem_result.id      = xif_memres_id_i;
  assign xif.mem_result.rdata   = xif_memres_rdata_i;
  assign xif.mem_result.err     = xif_memres_err_i;
  assign xif.mem_result.dbg     = xif_memres_dbg_i;

  assign xif_result_valid_o     = xif.result_valid;
  assign xif.result_ready       = xif_result_ready_i;
  assign xif_result_id_o        = xif.result.id;
  assign xif_result_data_o      = xif.result.data;
  assign xif_result_rd_o        = xif.result.rd;
  assign xif_result_we_o        = xif.result.we;
  assign xif_result_exc_o       = xif.result.exc;
  assign xif_result_exccode_o   = xif.result.exccode;
  assign xif_result_err_o       = xif.result.err;
  assign xif_result_dbg_o       = xif.result.dbg;

  localparam bit [VLSU_FLAGS_W-1:0] VLSU_FLAGS = (VLSU_FLAGS_W'(1) << VLSU_ALIGNED_UNITSTRIDE);
  localparam bit [BUF_FLAGS_W-1:0]  BUF_FLAGS  = (BUF_FLAGS_W'(1) << BUF_DEQUEUE) |
                                                 (BUF_FLAGS_W'(1) << BUF_VREG_PEND);

  vproc_core #(
      .XIF_ID_W       (XIF_ID_W),
      .XIF_MEM_W      (XIF_MEM_W),
      .VLSU_FLAGS     (VLSU_FLAGS),
      .BUF_FLAGS      (BUF_FLAGS),
      .DONT_CARE_ZERO (1'b0),
      .ASYNC_RESET    (1'b0)
  ) u_vcore (
      .clk_i              (clk_i),
      .rst_ni             (rst_ni),
      .xif_issue_if       (xif),
      .xif_commit_if      (xif),
      .xif_mem_if         (xif),
      .xif_memres_if      (xif),
      .xif_result_if      (xif),
      .pending_load_o     (pending_load_o),
      .pending_store_o    (pending_store_o),
      .csr_vtype_o        (csr_vtype_o),
      .csr_vl_o           (csr_vl_o),
      .csr_vlenb_o        (csr_vlenb_o),
      .csr_vstart_o       (csr_vstart_o),
      .csr_vstart_i       (csr_vstart_i),
      .csr_vstart_set_i   (csr_vstart_set_i),
      .csr_vxrm_o         (csr_vxrm_o),
      .csr_vxrm_i         (csr_vxrm_i),
      .csr_vxrm_set_i     (csr_vxrm_set_i),
      .csr_vxsat_o        (csr_vxsat_o),
      .csr_vxsat_i        (csr_vxsat_i),
      .csr_vxsat_set_i    (csr_vxsat_set_i),
      .pend_vreg_wr_map_o (pend_vreg_wr_map_o)
  );
endmodule
