// SPDX-FileCopyrightText: 2026 Harishankar Narayanan
// SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
//
// CV32E40X (X_EXT = 1) + Vicuna RVV 1.0 coprocessor (`vicuna_engine u_vicuna`, 128-bit vector
// memory port, 256-bit VLEN) Verilator SoC harness for the same-flow RVV 1.0 baseline (`bench/rvv/`).
// Exposes vector SRAM read/write strobes (`vmem_rd_fire_o`, `vmem_wr_fire_o`) for exact OpenRAM
// 128-bit SRAM access accounting alongside `u_vicuna` windowed SAIF capture.

module vicuna_soc #(
    parameter int unsigned VMEM_W = 128
) (
    input  logic                clk_i,
    input  logic                rst_ni,
    output logic                mem_req_o,
    output logic [31:0]         mem_addr_o,
    output logic                mem_we_o,
    output logic [VMEM_W/8-1:0] mem_be_o,
    output logic [VMEM_W-1:0]   mem_wdata_o,
    input  logic                mem_rvalid_i,
    input  logic                mem_err_i,
    input  logic [VMEM_W-1:0]   mem_rdata_i,
    output logic                vmem_rd_fire_o,
    output logic                vmem_wr_fire_o
);
  localparam int unsigned X_ID_WIDTH = 4;

  logic [3:0] rst_sync_qn;
  logic       sync_rst_n;
  always_ff @(posedge clk_i) begin
    rst_sync_qn[0] <= rst_ni;
    for (int i = 1; i < 4; i++) rst_sync_qn[i] <= rst_sync_qn[i-1];
  end
  assign sync_rst_n = rst_sync_qn[3];

  logic        instr_req, instr_gnt, instr_rvalid, instr_err;
  logic [31:0] instr_addr, instr_rdata;
  logic        sdata_req, sdata_gnt, sdata_rvalid, sdata_we, sdata_err;
  logic [31:0] sdata_addr, sdata_wdata, sdata_rdata;
  logic [3:0]  sdata_be;
  logic        fencei_req;

  cv32e40x_if_xif #(
      .X_NUM_RS    (2),
      .X_ID_WIDTH  (X_ID_WIDTH),
      .X_MEM_WIDTH (32),
      .X_RFR_WIDTH (32),
      .X_RFW_WIDTH (32),
      .X_MISA      ('0)
  ) host_xif ();

  cv32e40x_core #(
      .RV32       (cv32e40x_pkg::RV32I),
      .M_EXT      (cv32e40x_pkg::M),
      .DEBUG      (1'b0),
      .X_EXT      (1'b1),
      .X_NUM_RS   (2),
      .X_ID_WIDTH (X_ID_WIDTH)
  ) u_cpu (
      .clk_i               (clk_i),
      .rst_ni              (rst_ni),
      .scan_cg_en_i        (1'b0),
      .boot_addr_i         (32'h0000_0000),
      .dm_exception_addr_i ('0),
      .dm_halt_addr_i      ('0),
      .mhartid_i           ('0),
      .mimpid_patch_i      ('0),
      .mtvec_addr_i        (32'h0000_0100),
      .instr_req_o         (instr_req),
      .instr_gnt_i         (instr_gnt),
      .instr_rvalid_i      (instr_rvalid),
      .instr_addr_o        (instr_addr),
      .instr_memtype_o     (),
      .instr_prot_o        (),
      .instr_dbg_o         (),
      .instr_rdata_i       (instr_rdata),
      .instr_err_i         (instr_err),
      .data_req_o          (sdata_req),
      .data_gnt_i          (sdata_gnt),
      .data_rvalid_i       (sdata_rvalid),
      .data_addr_o         (sdata_addr),
      .data_be_o           (sdata_be),
      .data_we_o           (sdata_we),
      .data_wdata_o        (sdata_wdata),
      .data_memtype_o      (),
      .data_prot_o         (),
      .data_dbg_o          (),
      .data_atop_o         (),
      .data_rdata_i        (sdata_rdata),
      .data_err_i          (sdata_err),
      .data_exokay_i       (1'b0),
      .mcycle_o            (),
      .time_i              (64'd0),
      .xif_compressed_if   (host_xif),
      .xif_issue_if        (host_xif),
      .xif_commit_if       (host_xif),
      .xif_mem_if          (host_xif),
      .xif_mem_result_if   (host_xif),
      .xif_result_if       (host_xif),
      .irq_i               ('0),
      .wu_wfe_i            (1'b0),
      .clic_irq_i          (1'b0),
      .clic_irq_id_i       ('0),
      .clic_irq_level_i    ('0),
      .clic_irq_priv_i     ('0),
      .clic_irq_shv_i      (1'b0),
      .fencei_flush_req_o  (fencei_req),
      .fencei_flush_ack_i  (fencei_req),
      .debug_req_i         (1'b0),
      .debug_havereset_o   (),
      .debug_running_o     (),
      .debug_halted_o      (),
      .fetch_enable_i      (1'b1),
      .core_sleep_o        ()
  );

  assign host_xif.compressed_ready = 1'b0;
  assign host_xif.compressed_resp  = '0;
  assign host_xif.mem_valid        = 1'b0;
  assign host_xif.mem_req          = '0;

  logic                  vdata_req, vdata_gnt, vdata_rvalid, vdata_we, vdata_err;
  logic [31:0]           vdata_addr;
  logic [VMEM_W/8-1:0]   vdata_be;
  logic [VMEM_W-1:0]     vdata_wdata, vdata_rdata;
  logic [X_ID_WIDTH-1:0] vdata_req_id, vdata_res_id;
  logic                  vect_pending_load, vect_pending_store;

  vicuna_engine #(
      .XIF_ID_W  (X_ID_WIDTH),
      .XIF_MEM_W (VMEM_W)
  ) u_vicuna (
      .clk_i                 (clk_i),
      .rst_ni                (sync_rst_n),
      .xif_issue_valid_i     (host_xif.issue_valid),
      .xif_issue_ready_o     (host_xif.issue_ready),
      .xif_issue_instr_i     (host_xif.issue_req.instr),
      .xif_issue_mode_i      (host_xif.issue_req.mode),
      .xif_issue_id_i        (host_xif.issue_req.id),
      .xif_issue_rs0_i       (host_xif.issue_req.rs[0]),
      .xif_issue_rs1_i       (host_xif.issue_req.rs[1]),
      .xif_issue_rs_valid_i  (host_xif.issue_req.rs_valid),
      .xif_issue_accept_o    (host_xif.issue_resp.accept),
      .xif_issue_writeback_o (host_xif.issue_resp.writeback),
      .xif_issue_dualwrite_o (host_xif.issue_resp.dualwrite),
      .xif_issue_dualread_o  (host_xif.issue_resp.dualread),
      .xif_issue_loadstore_o (host_xif.issue_resp.loadstore),
      .xif_issue_exc_o       (host_xif.issue_resp.exc),
      .xif_commit_valid_i    (host_xif.commit_valid),
      .xif_commit_id_i       (host_xif.commit.id),
      .xif_commit_kill_i     (host_xif.commit.commit_kill),
      .xif_mem_valid_o       (vdata_req),
      .xif_mem_ready_i       (vdata_gnt),
      .xif_mem_id_o          (vdata_req_id),
      .xif_mem_addr_o        (vdata_addr),
      .xif_mem_mode_o        (),
      .xif_mem_we_o          (vdata_we),
      .xif_mem_size_o        (),
      .xif_mem_be_o          (vdata_be),
      .xif_mem_attr_o        (),
      .xif_mem_wdata_o       (vdata_wdata),
      .xif_mem_last_o        (),
      .xif_mem_spec_o        (),
      .xif_mem_exc_i         (1'b0),
      .xif_mem_exccode_i     (6'd0),
      .xif_mem_dbg_i         (1'b0),
      .xif_memres_valid_i    (vdata_rvalid),
      .xif_memres_id_i       (vdata_res_id),
      .xif_memres_rdata_i    (vdata_rdata),
      .xif_memres_err_i      (vdata_err),
      .xif_memres_dbg_i      (1'b0),
      .xif_result_valid_o    (host_xif.result_valid),
      .xif_result_ready_i    (host_xif.result_ready),
      .xif_result_id_o       (host_xif.result.id),
      .xif_result_data_o     (host_xif.result.data),
      .xif_result_rd_o       (host_xif.result.rd),
      .xif_result_we_o       (host_xif.result.we),
      .xif_result_exc_o      (host_xif.result.exc),
      .xif_result_exccode_o  (host_xif.result.exccode),
      .xif_result_err_o      (host_xif.result.err),
      .xif_result_dbg_o      (host_xif.result.dbg),
      .pending_load_o        (vect_pending_load),
      .pending_store_o       (vect_pending_store),
      .csr_vtype_o           (),
      .csr_vl_o              (),
      .csr_vlenb_o           (),
      .csr_vstart_o          (),
      .csr_vstart_i          (32'd0),
      .csr_vstart_set_i      (1'b0),
      .csr_vxrm_o            (),
      .csr_vxrm_i            (2'd0),
      .csr_vxrm_set_i        (1'b0),
      .csr_vxsat_o           (),
      .csr_vxsat_i           (1'b0),
      .csr_vxsat_set_i       (1'b0),
      .pend_vreg_wr_map_o    ()
  );

  // Data + instruction arbiter onto unified 128-bit 1-cycle SRAM (same logic as vproc_top.sv)
  logic                  sdata_hold, data_req, data_we, data_gnt, data_rvalid, data_err;
  logic [31:0]           data_addr, sdata_wait_addr;
  logic [VMEM_W/8-1:0]   data_be;
  logic [VMEM_W-1:0]     data_wdata, data_rdata;
  logic                  sdata_waiting, vdata_waiting;
  logic [X_ID_WIDTH-1:0] vdata_wait_id;

  assign sdata_hold = vdata_req | vect_pending_store | (vect_pending_load & sdata_we);
  always_comb begin
    data_req   = vdata_req | (sdata_req & ~sdata_hold);
    data_addr  = sdata_addr;
    data_we    = sdata_we;
    data_be    = {{(VMEM_W/8-4){1'b0}}, sdata_be} << (sdata_addr[$clog2(VMEM_W/8)-1:0] & {{$clog2(VMEM_W/32){1'b1}}, 2'b00});
    data_wdata = {VMEM_W/32{sdata_wdata}};
    if (vdata_req) begin
      data_addr  = vdata_addr;
      data_we    = vdata_we;
      data_be    = vdata_be;
      data_wdata = vdata_wdata;
    end
  end
  assign sdata_gnt      = data_gnt & sdata_req & ~sdata_hold;
  assign vdata_gnt      = data_gnt & vdata_req;
  assign vmem_rd_fire_o = vdata_gnt & ~vdata_we;
  assign vmem_wr_fire_o = vdata_gnt &  vdata_we;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      sdata_waiting   <= 1'b0;
      vdata_waiting   <= 1'b0;
      sdata_wait_addr <= '0;
      vdata_wait_id   <= '0;
    end else begin
      if (sdata_gnt) begin
        sdata_waiting   <= 1'b1;
        sdata_wait_addr <= sdata_addr;
      end else if (sdata_rvalid) begin
        sdata_waiting <= 1'b0;
      end
      if (vdata_gnt) begin
        vdata_waiting <= 1'b1;
        vdata_wait_id <= vdata_req_id;
      end else if (vdata_rvalid) begin
        vdata_waiting <= 1'b0;
      end
    end
  end
  assign sdata_rvalid = sdata_waiting & data_rvalid;
  assign vdata_rvalid = vdata_waiting & data_rvalid;
  assign sdata_err    = data_err;
  assign vdata_err    = data_err;
  assign sdata_rdata  = data_rdata[(sdata_wait_addr[$clog2(VMEM_W/8)-1:2])*32 +: 32];
  assign vdata_rdata  = data_rdata;
  assign vdata_res_id = vdata_wait_id;

  always_comb begin
    mem_req_o   = instr_req | data_req;
    mem_addr_o  = data_req ? data_addr : instr_addr;
    mem_we_o    = data_req ? data_we   : 1'b0;
    mem_be_o    = data_be;
    mem_wdata_o = data_wdata;
  end
  assign instr_gnt = instr_req & ~data_req;
  assign data_gnt  = data_req;

  logic        req_sources   [32];
  logic        req_write     [32];
  logic [31:0] imem_req_addr [32];
  logic [4:0]  req_count;
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      req_count <= '0;
    end else begin
      if (mem_rvalid_i) begin
        for (int i = 0; i < 31; i++) begin
          req_sources[i]   <= req_sources[i+1];
          req_write[i]     <= req_write[i+1];
          imem_req_addr[i] <= imem_req_addr[i+1];
        end
        if (~instr_gnt & ~data_gnt) begin
          req_count <= req_count - 5'd1;
        end else begin
          req_sources[req_count-1]   <= data_gnt;
          req_write[req_count-1]     <= data_we;
          imem_req_addr[req_count-1] <= instr_addr;
        end
      end else if (instr_gnt | data_gnt) begin
        req_sources[req_count]   <= data_gnt;
        req_write[req_count]     <= data_we;
        imem_req_addr[req_count] <= instr_addr;
        req_count                <= req_count + 5'd1;
      end
    end
  end
  assign instr_rvalid = mem_rvalid_i & ~req_sources[0];
  assign data_rvalid  = mem_rvalid_i &  req_sources[0];
  assign instr_err    = mem_err_i;
  assign data_err     = mem_err_i;
  assign instr_rdata  = mem_rdata_i[(imem_req_addr[0][$clog2(VMEM_W/8)-1:2])*32 +: 32];
  assign data_rdata   = mem_rdata_i;
endmodule
