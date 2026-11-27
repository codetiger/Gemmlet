// SPDX-FileCopyrightText: 2026 Harishankar Narayanan
// SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
//
// OpenHW CVA6 (RV64GC) + Gemmlet CV-X-IF (X_ISSUE_REGISTER_SPLIT = 1) + AXI4 SoC testbench top (bench/xif/).
//
// Connects a real OpenHW Group cva6 application core (RV64GC, CvxifEn = 1) directly to:
//   * gml_top_xif (X_ISSUE_REGISTER_SPLIT = 1, ROOT_CG = 1, T = 8, EPI_LANES = 2, WR_ACK = 1)
//     for custom-0 gml.wr / gml.rd register access and completion IRQ (wired to MEIP, irq_i[0]);
//   * gml_axi_mem (AXI_DATA_W = 64, BURST_BEATS = 2, ID_W = 4, WR_IDS = 4) arbitrating with
//     cva6's 64-bit AXI4 noc_req_o port onto a shared 256 KiB SRAM at 0x8000_0000 + MMIO at 0x1000_0000.

`include "rvfi_types.svh"
`include "cvxif_types.svh"

module gml_cva6_soc #(
    parameter int MEM_QWORDS = 32768   // 256 KiB unified 64-bit SRAM (0x8000_0000 .. 0x8003_FFFF)
) (
    input  logic        clk_i,
    input  logic        rst_ni,
    output logic        exit_valid_o,
    output logic [31:0] exit_code_o
);
  /* verilator lint_off UNUSEDSIGNAL */
  localparam config_pkg::cva6_cfg_t CVA6Cfg = build_config_pkg::build_config(cva6_config_pkg::cva6_cfg);
  localparam int X_ID_W = CVA6Cfg.X_ID_WIDTH;

  typedef `READREGFLAGS_T(CVA6Cfg) readregflags_t;
  typedef `WRITEREGFLAGS_T(CVA6Cfg) writeregflags_t;
  typedef `ID_T(CVA6Cfg) id_t;
  typedef `HARTID_T(CVA6Cfg) hartid_t;
  typedef `X_COMPRESSED_REQ_T(CVA6Cfg, hartid_t) x_compressed_req_t;
  typedef `X_COMPRESSED_RESP_T(CVA6Cfg) x_compressed_resp_t;
  typedef `X_ISSUE_REQ_T(CVA6Cfg, hartid_t, id_t) x_issue_req_t;
  typedef `X_ISSUE_RESP_T(CVA6Cfg, writeregflags_t, readregflags_t) x_issue_resp_t;
  typedef `X_REGISTER_T(CVA6Cfg, hartid_t, id_t, readregflags_t) x_register_t;
  typedef `X_COMMIT_T(CVA6Cfg, hartid_t, id_t) x_commit_t;
  typedef `X_RESULT_T(CVA6Cfg, hartid_t, id_t, writeregflags_t) x_result_t;
  typedef `CVXIF_REQ_T(CVA6Cfg, x_compressed_req_t, x_issue_req_t, x_register_t, x_commit_t) cvxif_req_t;
  typedef `CVXIF_RESP_T(CVA6Cfg, x_compressed_resp_t, x_issue_resp_t, x_result_t) cvxif_resp_t;

  typedef struct packed {
    logic [CVA6Cfg.AxiIdWidth-1:0]   id;
    logic [CVA6Cfg.AxiAddrWidth-1:0] addr;
    axi_pkg::len_t                   len;
    axi_pkg::size_t                  size;
    axi_pkg::burst_t                 burst;
    logic                            lock;
    axi_pkg::cache_t                 cache;
    axi_pkg::prot_t                  prot;
    axi_pkg::qos_t                   qos;
    axi_pkg::region_t                region;
    logic [CVA6Cfg.AxiUserWidth-1:0] user;
  } axi_ar_chan_t;

  typedef struct packed {
    logic [CVA6Cfg.AxiIdWidth-1:0]   id;
    logic [CVA6Cfg.AxiAddrWidth-1:0] addr;
    axi_pkg::len_t                   len;
    axi_pkg::size_t                  size;
    axi_pkg::burst_t                 burst;
    logic                            lock;
    axi_pkg::cache_t                 cache;
    axi_pkg::prot_t                  prot;
    axi_pkg::qos_t                   qos;
    axi_pkg::region_t                region;
    axi_pkg::atop_t                  atop;
    logic [CVA6Cfg.AxiUserWidth-1:0] user;
  } axi_aw_chan_t;

  typedef struct packed {
    logic [CVA6Cfg.AxiDataWidth-1:0]     data;
    logic [(CVA6Cfg.AxiDataWidth/8)-1:0] strb;
    logic                                last;
    logic [CVA6Cfg.AxiUserWidth-1:0]     user;
  } axi_w_chan_t;

  typedef struct packed {
    logic [CVA6Cfg.AxiIdWidth-1:0]   id;
    axi_pkg::resp_t                  resp;
    logic [CVA6Cfg.AxiUserWidth-1:0] user;
  } b_chan_t;

  typedef struct packed {
    logic [CVA6Cfg.AxiIdWidth-1:0]   id;
    logic [CVA6Cfg.AxiDataWidth-1:0] data;
    axi_pkg::resp_t                  resp;
    logic                            last;
    logic [CVA6Cfg.AxiUserWidth-1:0] user;
  } r_chan_t;

  typedef struct packed {
    axi_aw_chan_t aw;
    logic         aw_valid;
    axi_w_chan_t  w;
    logic         w_valid;
    logic         b_ready;
    axi_ar_chan_t ar;
    logic         ar_valid;
    logic         r_ready;
  } noc_req_t;

  typedef struct packed {
    logic    aw_ready;
    logic    ar_ready;
    logic    w_ready;
    logic    b_valid;
    b_chan_t b;
    logic    r_valid;
    r_chan_t r;
  } noc_resp_t;

  cvxif_req_t  cvxif_req;
  cvxif_resp_t cvxif_resp;
  noc_req_t    cpu_req;
  noc_resp_t   cpu_resp;
  logic        gml_irq, timer_irq;

  cva6 #(
      .CVA6Cfg           (CVA6Cfg),
      .readregflags_t    (readregflags_t),
      .writeregflags_t   (writeregflags_t),
      .id_t              (id_t),
      .hartid_t          (hartid_t),
      .x_compressed_req_t(x_compressed_req_t),
      .x_compressed_resp_t(x_compressed_resp_t),
      .x_issue_req_t     (x_issue_req_t),
      .x_issue_resp_t    (x_issue_resp_t),
      .x_register_t      (x_register_t),
      .x_commit_t        (x_commit_t),
      .x_result_t        (x_result_t),
      .cvxif_req_t       (cvxif_req_t),
      .cvxif_resp_t      (cvxif_resp_t),
      .axi_ar_chan_t     (axi_ar_chan_t),
      .axi_aw_chan_t     (axi_aw_chan_t),
      .axi_w_chan_t      (axi_w_chan_t),
      .b_chan_t          (b_chan_t),
      .r_chan_t          (r_chan_t),
      .noc_req_t         (noc_req_t),
      .noc_resp_t        (noc_resp_t)
  ) u_cpu (
      .clk_i         (clk_i),
      .rst_ni        (rst_ni),
      .boot_addr_i   (64'h0000_0000_8000_0000),
      .hart_id_i     (64'h0),
      .irq_i         ({1'b0, gml_irq}),
      .ipi_i         (1'b0),
      .time_irq_i    (timer_irq),
      .debug_req_i   (1'b0),
      .rvfi_probes_o (),
      .cvxif_req_o   (cvxif_req),
      .cvxif_resp_i  (cvxif_resp),
      .noc_req_o     (cpu_req),
      .noc_resp_i    (cpu_resp)
  );

  // Bridge CVA6 CV-X-IF (64-bit GPRs) to gml_top_xif (X_ISSUE_REGISTER_SPLIT = 1)
  logic                x_issue_ready, x_accept, x_wb, x_reg_ready, x_res_valid, x_res_we;
  logic [1:0]          x_reg_read;
  logic [X_ID_W-1:0]   x_res_id;
  logic [63:0]         x_res_hartid;
  logic [31:0]         x_res_data;
  logic [4:0]          x_res_rd;

  always_comb begin
    cvxif_resp                         = '0;
    cvxif_resp.issue_ready             = x_issue_ready;
    cvxif_resp.issue_resp.accept       = x_accept;
    cvxif_resp.issue_resp.writeback    = x_wb;
    cvxif_resp.issue_resp.register_read = x_reg_read;
    cvxif_resp.register_ready          = x_reg_ready;
    cvxif_resp.result_valid            = x_res_valid;
    cvxif_resp.result.hartid           = x_res_hartid;
    cvxif_resp.result.id               = x_res_id;
    cvxif_resp.result.data             = {{32{x_res_data[31]}}, x_res_data};
    cvxif_resp.result.rd               = x_res_rd;
    cvxif_resp.result.we               = x_res_we;
  end

  // Gemmlet 128-bit core memory ports -> gml_axi_mem (64-bit AXI4 master, BURST_BEATS = 2)
  logic         gml_rd_req, gml_rd_gnt, gml_rd_rvalid, gml_wr_req, gml_wr_gnt, gml_wr_done;
  logic         gml_bus_err, gml_flush, gml_axi_pending;
  logic [31:0]  gml_rd_addr, gml_wr_addr;
  logic [127:0] gml_rd_rdata, gml_wr_wdata;
  logic [15:0]  gml_wr_be;

  gml_top_xif #(
      .T                      (8),
      .EPI_LANES              (2),
      .WR_ACK                 (1'b1),
      .WR_OUT_MAX             (16),
      .ROOT_CG                (1'b1),
      .X_ID_WIDTH             (X_ID_W),
      .X_HARTID_WIDTH         (64),
      .X_ISSUE_REGISTER_SPLIT (1'b1)
  ) u_gml (
      .clk_i                        (clk_i),
      .rst_ni                       (rst_ni),
      .test_en_i                    (1'b0),
      .x_issue_valid_i              (cvxif_req.issue_valid),
      .x_issue_ready_o              (x_issue_ready),
      .x_issue_req_instr_i          (cvxif_req.issue_req.instr),
      .x_issue_req_hartid_i         (cvxif_req.issue_req.hartid),
      .x_issue_req_id_i             (cvxif_req.issue_req.id),
      .x_issue_resp_accept_o        (x_accept),
      .x_issue_resp_writeback_o     (x_wb),
      .x_issue_resp_register_read_o (x_reg_read),
      .x_register_valid_i           (cvxif_req.register_valid),
      .x_register_ready_o           (x_reg_ready),
      .x_register_hartid_i          (cvxif_req.register.hartid),
      .x_register_id_i              (cvxif_req.register.id),
      .x_register_rs0_i             (cvxif_req.register.rs[0][31:0]),
      .x_register_rs1_i             (cvxif_req.register.rs[1][31:0]),
      .x_register_rs_valid_i        (cvxif_req.register.rs_valid),
      .x_commit_valid_i             (cvxif_req.commit_valid),
      .x_commit_hartid_i            (cvxif_req.commit.hartid),
      .x_commit_id_i                (cvxif_req.commit.id),
      .x_commit_kill_i              (cvxif_req.commit.commit_kill),
      .x_result_valid_o             (x_res_valid),
      .x_result_ready_i             (cvxif_req.result_ready),
      .x_result_hartid_o            (x_res_hartid),
      .x_result_id_o                (x_res_id),
      .x_result_data_o              (x_res_data),
      .x_result_rd_o                (x_res_rd),
      .x_result_we_o                (x_res_we),
      .irq_o                        (gml_irq),
      .flush_o                      (gml_flush),
      .ext_pending_i                (gml_axi_pending),
      .rd_req_o                     (gml_rd_req),
      .rd_addr_o                    (gml_rd_addr),
      .rd_gnt_i                     (gml_rd_gnt),
      .rd_rvalid_i                  (gml_rd_rvalid),
      .rd_rdata_i                   (gml_rd_rdata),
      .wr_req_o                     (gml_wr_req),
      .wr_addr_o                    (gml_wr_addr),
      .wr_be_o                      (gml_wr_be),
      .wr_wdata_o                   (gml_wr_wdata),
      .wr_gnt_i                     (gml_wr_gnt),
      .wr_done_i                    (gml_wr_done),
      .bus_err_i                    (gml_bus_err)
  );

  logic [3:0]  gm_arid, gm_rid, gm_awid, gm_bid;
  logic [31:0] gm_araddr, gm_awaddr;
  logic [7:0]  gm_arlen, gm_awlen, gm_wstrb;
  logic [2:0]  gm_arsize, gm_awsize;
  logic [1:0]  gm_arburst, gm_awburst, gm_rresp, gm_bresp;
  logic        gm_arvalid, gm_arready, gm_rvalid, gm_rready, gm_rlast;
  logic        gm_awvalid, gm_awready, gm_wvalid, gm_wready, gm_wlast, gm_bvalid, gm_bready;
  logic [63:0] gm_rdata, gm_wdata;

  gml_axi_mem #(
      .W           (16),
      .AXI_DATA_W  (64),
      .MEM_ADDR_W  (32),
      .MAX_OUT     (16),
      .BURST_BEATS (2),
      .ID_W        (4),
      .LINES       (4),
      .WR_IDS      (4)
  ) u_gml_axi (
      .clk_i        (clk_i),
      .rst_ni       (rst_ni),
      .rd_req_i     (gml_rd_req),
      .rd_addr_i    (gml_rd_addr),
      .rd_gnt_o     (gml_rd_gnt),
      .rd_rvalid_o  (gml_rd_rvalid),
      .rd_rdata_o   (gml_rd_rdata),
      .wr_req_i     (gml_wr_req),
      .wr_addr_i    (gml_wr_addr),
      .wr_be_i      (gml_wr_be),
      .wr_wdata_i   (gml_wr_wdata),
      .wr_gnt_o     (gml_wr_gnt),
      .wr_done_o    (gml_wr_done),
      .bus_err_o    (gml_bus_err),
      .flush_i      (gml_flush),
      .axprot_i     (3'b000),
      .axcache_i    (4'b0000),
      .axqos_i      (4'b0000),
      .axregion_i   (4'b0000),
      .axuser_i     (1'b0),
      .pending_o    (gml_axi_pending),
      .m_arid_o     (gm_arid),
      .m_araddr_o   (gm_araddr),
      .m_arlen_o    (gm_arlen),
      .m_arsize_o   (gm_arsize),
      .m_arburst_o  (gm_arburst),
      .m_arprot_o   (),
      .m_arcache_o  (),
      .m_arqos_o    (),
      .m_arregion_o (),
      .m_aruser_o   (),
      .m_arvalid_o  (gm_arvalid),
      .m_arready_i  (gm_arready),
      .m_rid_i      (gm_rid),
      .m_rdata_i    (gm_rdata),
      .m_rresp_i    (gm_rresp),
      .m_rlast_i    (gm_rlast),
      .m_rvalid_i   (gm_rvalid),
      .m_rready_o   (gm_rready),
      .m_awid_o     (gm_awid),
      .m_awaddr_o   (gm_awaddr),
      .m_awlen_o    (gm_awlen),
      .m_awsize_o   (gm_awsize),
      .m_awburst_o  (gm_awburst),
      .m_awprot_o   (),
      .m_awcache_o  (),
      .m_awqos_o    (),
      .m_awregion_o (),
      .m_awuser_o   (),
      .m_awvalid_o  (gm_awvalid),
      .m_awready_i  (gm_awready),
      .m_wdata_o    (gm_wdata),
      .m_wstrb_o    (gm_wstrb),
      .m_wlast_o    (gm_wlast),
      .m_wvalid_o   (gm_wvalid),
      .m_wready_i   (gm_wready),
      .m_bid_i      (gm_bid),
      .m_bresp_i    (gm_bresp),
      .m_bvalid_i   (gm_bvalid),
      .m_bready_o   (gm_bready)
  );

  // Unified 256 KiB 64-bit SRAM (0x8000_0000 .. 0x8003_FFFF) + MMIO at 0x1000_0000
  logic [63:0] mem [0:MEM_QWORDS-1];
  string hex_path;
  initial begin
    for (int i = 0; i < MEM_QWORDS; i++) mem[i] = 64'h0;
    if ($value$plusargs("HEX=%s", hex_path)) begin
      $readmemh(hex_path, mem);
    end
  end

  // XIF hardware handshake monitors & programmable MTIP timer
  logic [31:0] xif_acc_cnt_q, xif_rej_cnt_q, xif_com_cnt_q, xif_kill_cnt_q, xif_acc_kill_cnt_q;
  logic [15:0] xif_was_acc_q;
  logic        sleep_seen_q;
  logic [7:0]  timer_cnt_q;
  assign timer_irq = (timer_cnt_q == 8'd1);

  // Arbitrated 64-bit AXI4 slave FSM serving CVA6 (cpu_req) and Gemmlet (gm_*)
  typedef enum logic [2:0] { A_IDLE, A_RDATA, A_WDATA, A_BRESP } axi_st_e;
  axi_st_e     ast_q;
  logic        asel_gml_q, rr_gml_q, ar_rlast_q;
  logic [3:0]  aid_q;
  logic [31:0] aaddr_q;
  logic [7:0]  arem_q, alen_q;
  logic [2:0]  asize_q;
  logic [1:0]  aburst_q;
  logic [63:0] ardata_q;

  function automatic logic [31:0] next_axi_addr(
      input logic [31:0] cur, input logic [2:0] sz, input logic [1:0] burst, input logic [7:0] len
  );
    logic [31:0] step, wrap_mask, inc;
    step = 32'd1 << sz;
    inc  = cur + step;
    if (burst == 2'b10) begin
      wrap_mask     = ((32'(len) + 32'd1) << sz) - 32'd1;
      next_axi_addr = (cur & ~wrap_mask) | (inc & wrap_mask);
    end else begin
      next_axi_addr = inc;
    end
  endfunction

  function automatic logic [63:0] read_word64(input logic [31:0] addr);
    logic [31:0] m0, m1;
    if (addr[31:16] == 16'h1000) begin
      m0 = 32'h0; m1 = 32'h0;
      case (addr[5:3])
        3'h1: begin m0 = xif_acc_cnt_q;      m1 = xif_rej_cnt_q;   end // 0x08, 0x0C
        3'h2: begin m0 = xif_com_cnt_q;      m1 = xif_kill_cnt_q;  end // 0x10, 0x14
        3'h3: begin m0 = {31'b0, sleep_seen_q}; m1 = 32'h0;        end // 0x18, 0x1C
        3'h4: begin m0 = xif_acc_kill_cnt_q; m1 = 32'h0;           end // 0x20, 0x24
        default: ;
      endcase
      read_word64 = {m1, m0};
    end else begin
      read_word64 = mem[addr[$clog2(MEM_QWORDS)+2:3]];
    end
  endfunction

  logic cpu_req_any, gml_req_any, pick_gml;
  assign cpu_req_any = cpu_req.ar_valid || cpu_req.aw_valid;
  assign gml_req_any = gm_arvalid || gm_awvalid;
  assign pick_gml    = gml_req_any && (!cpu_req_any || rr_gml_q);

  always_comb begin
    cpu_resp          = '0;
    gm_arready        = 1'b0;
    gm_awready        = 1'b0;
    gm_wready         = 1'b0;
    gm_rvalid         = 1'b0;
    gm_rid            = aid_q;
    gm_rdata          = ardata_q;
    gm_rresp          = 2'b00;
    gm_rlast          = ar_rlast_q;
    gm_bvalid         = 1'b0;
    gm_bid            = aid_q;
    gm_bresp          = 2'b00;

    if (ast_q == A_IDLE) begin
      if (pick_gml) begin
        if (gm_arvalid) gm_arready = 1'b1;
        else            gm_awready = 1'b1;
      end else if (cpu_req_any) begin
        if (cpu_req.ar_valid) cpu_resp.ar_ready = 1'b1;
        else                  cpu_resp.aw_ready = 1'b1;
      end
    end else if (ast_q == A_RDATA) begin
      if (asel_gml_q) begin
        gm_rvalid = 1'b1;
      end else begin
        cpu_resp.r_valid = 1'b1;
        cpu_resp.r.id    = aid_q;
        cpu_resp.r.data  = ardata_q;
        cpu_resp.r.resp  = axi_pkg::RESP_OKAY;
        cpu_resp.r.last  = ar_rlast_q;
      end
    end else if (ast_q == A_WDATA) begin
      if (asel_gml_q) gm_wready        = 1'b1;
      else            cpu_resp.w_ready = 1'b1;
    end else if (ast_q == A_BRESP) begin
      if (asel_gml_q) begin
        gm_bvalid = 1'b1;
      end else begin
        cpu_resp.b_valid = 1'b1;
        cpu_resp.b.id    = aid_q;
        cpu_resp.b.resp  = axi_pkg::RESP_OKAY;
      end
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      ast_q              <= A_IDLE;
      asel_gml_q         <= 1'b0;
      rr_gml_q           <= 1'b0;
      ar_rlast_q         <= 1'b0;
      aid_q              <= '0;
      aaddr_q            <= '0;
      arem_q             <= '0;
      alen_q             <= '0;
      asize_q            <= '0;
      aburst_q           <= '0;
      ardata_q           <= '0;
      exit_valid_o       <= 1'b0;
      exit_code_o        <= 32'h0;
      xif_acc_cnt_q      <= 32'h0;
      xif_rej_cnt_q      <= 32'h0;
      xif_com_cnt_q      <= 32'h0;
      xif_kill_cnt_q     <= 32'h0;
      xif_acc_kill_cnt_q <= 32'h0;
      xif_was_acc_q      <= 16'h0;
      sleep_seen_q       <= 1'b0;
      timer_cnt_q        <= 8'd0;
    end else begin
      if (cvxif_req.issue_valid && cvxif_resp.issue_ready) begin
        xif_was_acc_q[cvxif_req.issue_req.id] <= cvxif_resp.issue_resp.accept;
        if (cvxif_resp.issue_resp.accept) xif_acc_cnt_q <= xif_acc_cnt_q + 32'd1;
        else                              xif_rej_cnt_q <= xif_rej_cnt_q + 32'd1;
      end
      if (cvxif_req.commit_valid) begin
        if (cvxif_req.commit.commit_kill) begin
          xif_kill_cnt_q <= xif_kill_cnt_q + 32'd1;
          if (xif_was_acc_q[cvxif_req.commit.id]) xif_acc_kill_cnt_q <= xif_acc_kill_cnt_q + 32'd1;
        end else begin
          xif_com_cnt_q <= xif_com_cnt_q + 32'd1;
        end
        xif_was_acc_q[cvxif_req.commit.id] <= 1'b0;
      end
      if (u_cpu.csr_regfile_i.wfi_q) sleep_seen_q <= 1'b1;
      if (timer_cnt_q > 8'd1) timer_cnt_q <= timer_cnt_q - 8'd1;

      case (ast_q)
        A_IDLE: begin
          if (pick_gml) begin
            rr_gml_q   <= 1'b0;
            asel_gml_q <= 1'b1;
            if (gm_arvalid) begin
              aid_q      <= gm_arid;
              aaddr_q    <= gm_araddr;
              arem_q     <= gm_arlen;
              alen_q     <= gm_arlen;
              asize_q    <= gm_arsize;
              aburst_q   <= gm_arburst;
              ardata_q   <= read_word64(gm_araddr);
              ar_rlast_q <= (gm_arlen == 8'd0);
              ast_q      <= A_RDATA;
            end else begin
              aid_q    <= gm_awid;
              aaddr_q  <= gm_awaddr;
              arem_q   <= gm_awlen;
              alen_q   <= gm_awlen;
              asize_q  <= gm_awsize;
              aburst_q <= gm_awburst;
              ast_q    <= A_WDATA;
            end
          end else if (cpu_req_any) begin
            rr_gml_q   <= 1'b1;
            asel_gml_q <= 1'b0;
            if (cpu_req.ar_valid) begin
              aid_q      <= cpu_req.ar.id;
              aaddr_q    <= cpu_req.ar.addr[31:0];
              arem_q     <= cpu_req.ar.len;
              alen_q     <= cpu_req.ar.len;
              asize_q    <= cpu_req.ar.size;
              aburst_q   <= cpu_req.ar.burst;
              ardata_q   <= read_word64(cpu_req.ar.addr[31:0]);
              ar_rlast_q <= (cpu_req.ar.len == 8'd0);
              ast_q      <= A_RDATA;
            end else begin
              aid_q    <= cpu_req.aw.id;
              aaddr_q  <= cpu_req.aw.addr[31:0];
              arem_q   <= cpu_req.aw.len;
              alen_q   <= cpu_req.aw.len;
              asize_q  <= cpu_req.aw.size;
              aburst_q <= cpu_req.aw.burst;
              ast_q    <= A_WDATA;
            end
          end
        end
        A_RDATA: begin
          if (asel_gml_q ? gm_rready : cpu_req.r_ready) begin
            if (ar_rlast_q) begin
              ast_q <= A_IDLE;
            end else begin
              logic [31:0] nxt_a;
              nxt_a      = next_axi_addr(aaddr_q, asize_q, aburst_q, alen_q);
              aaddr_q    <= nxt_a;
              arem_q     <= arem_q - 8'd1;
              ardata_q   <= read_word64(nxt_a);
              ar_rlast_q <= (arem_q == 8'd1);
            end
          end
        end
        A_WDATA: begin
          logic        wv, wlast;
          logic [63:0] wdata;
          logic [7:0]  wstrb;
          wv    = asel_gml_q ? gm_wvalid : cpu_req.w_valid;
          wdata = asel_gml_q ? gm_wdata  : cpu_req.w.data;
          wstrb = asel_gml_q ? gm_wstrb  : cpu_req.w.strb;
          wlast = asel_gml_q ? gm_wlast  : cpu_req.w.last;
          if (wv) begin
            if (aaddr_q[31:16] == 16'h1000 && !asel_gml_q) begin
              if (wstrb[3:0] != 4'h0) begin
                case ({aaddr_q[5:3], 1'b0})
                  4'h0: begin $write("%c", wdata[7:0]); $fflush(); end
                  4'h6: sleep_seen_q <= 1'b0;
                  default: ;
                endcase
              end
              if (wstrb[7:4] != 4'h0) begin
                case ({aaddr_q[5:3], 1'b1})
                  4'h1: begin exit_valid_o <= 1'b1; exit_code_o <= wdata[63:32]; end
                  4'h7: timer_cnt_q <= wdata[39:32];
                  default: ;
                endcase
              end
            end else if (aaddr_q[31:28] == 4'h8) begin
              logic [$clog2(MEM_QWORDS)-1:0] qidx;
              logic [63:0] cur_q;
              qidx  = aaddr_q[$clog2(MEM_QWORDS)+2:3];
              cur_q = mem[qidx];
              for (int b = 0; b < 8; b++) begin
                if (wstrb[b]) cur_q[b*8 +: 8] = wdata[b*8 +: 8];
              end
              mem[qidx] <= cur_q;
            end
            if (wlast || arem_q == 8'd0) begin
              ast_q <= A_BRESP;
            end else begin
              aaddr_q <= next_axi_addr(aaddr_q, asize_q, aburst_q, alen_q);
              arem_q  <= arem_q - 8'd1;
            end
          end
        end
        A_BRESP: begin
          if (asel_gml_q ? gm_bready : cpu_req.b_ready) begin
            ast_q <= A_IDLE;
          end
        end
        default: ast_q <= A_IDLE;
      endcase
    end
  end
  /* verilator lint_on UNUSEDSIGNAL */
endmodule
