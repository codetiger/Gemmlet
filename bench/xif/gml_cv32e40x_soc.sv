// SPDX-FileCopyrightText: 2026 Harishankar Narayanan
// SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
//
// OpenHW CV32E40X + Gemmlet CV-X-IF + OBI SoC testbench top (bench/xif/).
//
// Connects a real OpenHW Group cv32e40x_core (RV32IMC + ratified CORE-V-XIF v1.0, X_EXT = 1)
// directly to:
//   * gml_top_xif (X_ISSUE_REGISTER_SPLIT = 0, ROOT_CG = 1, T = 8, EPI_LANES = 2, WR_ACK = 1)
//     for custom-0 gml.wr / gml.rd register access and completion IRQ (wired to MEIP, irq_i[11]);
//   * gml_obi_mem (OBI_DATA_W = 32, WR_RVALID = 1) arbitrating with cv32e40x's data OBI port onto
//     a shared 256 KiB 32-bit OBI SRAM.

module gml_cv32e40x_soc #(
    parameter int MEM_WORDS = 65536   // 256 KiB unified SRAM (0x0000_0000 .. 0x0003_FFFF)
) (
    input  logic        clk_i,
    input  logic        rst_ni,
    output logic        exit_valid_o,
    output logic [31:0] exit_code_o
);
  /* verilator lint_off UNUSEDSIGNAL */
  cv32e40x_if_xif #(.X_NUM_RS(2), .X_ID_WIDTH(4)) xif ();

  // Unused XIF sub-interfaces (no compressed custom ops, no coprocessor load/store)
  assign xif.compressed_ready = 1'b0;
  assign xif.compressed_resp  = '0;
  assign xif.mem_valid        = 1'b0;
  assign xif.mem_req          = '0;
  assign xif.mem_result_valid = 1'b0;
  assign xif.mem_result       = '0;

  // CPU OBI instruction & data buses
  logic        instr_req, instr_gnt, instr_rvalid;
  logic [31:0] instr_addr, instr_rdata;
  logic        data_req, data_gnt, data_rvalid, data_we;
  logic [31:0] data_addr, data_wdata, data_rdata;
  logic [3:0]  data_be;
  logic [63:0] mcycle;
  logic        fencei_req, core_sleep;

  // Interrupts: irq_i[11] (MEIP) = Gemmlet irq_o, irq_i[7] (MTIP) = programmable countdown timer
  logic        gml_irq, timer_irq;
  logic [31:0] irq_lines;
  assign irq_lines = {20'b0, gml_irq, 3'b0, timer_irq, 7'b0};

  cv32e40x_core #(
      .RV32       (cv32e40x_pkg::RV32I),
      .M_EXT      (cv32e40x_pkg::M),
      .DEBUG      (1'b0),
      .X_EXT      (1'b1),
      .X_NUM_RS   (2),
      .X_ID_WIDTH (4)
  ) u_cpu (
      .clk_i               (clk_i),
      .rst_ni              (rst_ni),
      .scan_cg_en_i        (1'b0),
      .boot_addr_i         (32'h0000_0000),
      .dm_exception_addr_i (32'h0000_0000),
      .dm_halt_addr_i      (32'h0000_0000),
      .mhartid_i           (32'h0000_0000),
      .mimpid_patch_i      (4'h0),
      .mtvec_addr_i        (32'h0000_0100),
      .instr_req_o         (instr_req),
      .instr_gnt_i         (instr_gnt),
      .instr_rvalid_i      (instr_rvalid),
      .instr_addr_o        (instr_addr),
      .instr_memtype_o     (),
      .instr_prot_o        (),
      .instr_dbg_o         (),
      .instr_rdata_i       (instr_rdata),
      .instr_err_i         (1'b0),
      .data_req_o          (data_req),
      .data_gnt_i          (data_gnt),
      .data_rvalid_i       (data_rvalid),
      .data_addr_o         (data_addr),
      .data_be_o           (data_be),
      .data_we_o           (data_we),
      .data_wdata_o        (data_wdata),
      .data_memtype_o      (),
      .data_prot_o         (),
      .data_dbg_o          (),
      .data_atop_o         (),
      .data_rdata_i        (data_rdata),
      .data_err_i          (1'b0),
      .data_exokay_i       (1'b1),
      .mcycle_o            (mcycle),
      .time_i              (mcycle),
      .xif_compressed_if   (xif),
      .xif_issue_if        (xif),
      .xif_commit_if       (xif),
      .xif_mem_if          (xif),
      .xif_mem_result_if   (xif),
      .xif_result_if       (xif),
      .irq_i               (irq_lines),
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
      .debug_pc_valid_o    (),
      .debug_pc_o          (),
      .fetch_enable_i      (1'b1),
      .core_sleep_o        (core_sleep)
  );

  // Bridge cv32e40x_if_xif structs to gml_top_xif (X_ISSUE_REGISTER_SPLIT = 0)
  logic        x_accept, x_wb, x_reg_ready;
  logic [1:0]  x_reg_read;
  logic [3:0]  x_res_id;
  logic [31:0] x_res_data;
  logic [4:0]  x_res_rd;
  logic        x_res_we;

  always_comb begin
    xif.issue_resp           = '0;
    xif.issue_resp.accept    = x_accept;
    xif.issue_resp.writeback = x_wb;

    xif.result      = '0;
    xif.result.id   = x_res_id;
    xif.result.data = x_res_data;
    xif.result.rd   = x_res_rd;
    xif.result.we   = x_res_we;
  end

  // Gemmlet 128-bit core memory ports -> gml_obi_mem (32-bit OBI master)
  logic         gml_rd_req, gml_rd_gnt, gml_rd_rvalid;
  logic [31:0]  gml_rd_addr;
  logic [127:0] gml_rd_rdata;
  logic         gml_wr_req, gml_wr_gnt, gml_wr_done, gml_bus_err, gml_obi_pending;
  logic [31:0]  gml_wr_addr;
  logic [15:0]  gml_wr_be;
  logic [127:0] gml_wr_wdata;

  gml_top_xif #(
      .T                      (8),
      .EPI_LANES              (2),
      .WR_ACK                 (1'b1),
      .WR_OUT_MAX             (16),
      .ROOT_CG                (1'b1),
      .X_ID_WIDTH             (4),
      .X_HARTID_WIDTH         (1),
      .X_ISSUE_REGISTER_SPLIT (1'b0)
  ) u_gml (
      .clk_i                        (clk_i),
      .rst_ni                       (rst_ni),
      .test_en_i                    (1'b0),
      .x_issue_valid_i              (xif.issue_valid),
      .x_issue_ready_o              (xif.issue_ready),
      .x_issue_req_instr_i          (xif.issue_req.instr),
      .x_issue_req_hartid_i         (1'b0),
      .x_issue_req_id_i             (xif.issue_req.id),
      .x_issue_resp_accept_o        (x_accept),
      .x_issue_resp_writeback_o     (x_wb),
      .x_issue_resp_register_read_o (x_reg_read),
      .x_register_valid_i           (xif.issue_valid),
      .x_register_ready_o           (x_reg_ready),
      .x_register_hartid_i          (1'b0),
      .x_register_id_i              (xif.issue_req.id),
      .x_register_rs0_i             (xif.issue_req.rs[0]),
      .x_register_rs1_i             (xif.issue_req.rs[1]),
      .x_register_rs_valid_i        (xif.issue_req.rs_valid),
      .x_commit_valid_i             (xif.commit_valid),
      .x_commit_hartid_i            (1'b0),
      .x_commit_id_i                (xif.commit.id),
      .x_commit_kill_i              (xif.commit.commit_kill),
      .x_result_valid_o             (xif.result_valid),
      .x_result_ready_i             (xif.result_ready),
      .x_result_hartid_o            (),
      .x_result_id_o                (x_res_id),
      .x_result_data_o              (x_res_data),
      .x_result_rd_o                (x_res_rd),
      .x_result_we_o                (x_res_we),
      .irq_o                        (gml_irq),
      .flush_o                      (),
      .ext_pending_i                (gml_obi_pending),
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

  logic        gmem_req, gmem_gnt, gmem_we, gmem_rvalid;
  logic [31:0] gmem_addr, gmem_wdata, gmem_rdata;
  logic [3:0]  gmem_be;

  gml_obi_mem #(
      .W          (16),
      .OBI_DATA_W (32),
      .MEM_ADDR_W (32),
      .MAX_OUT    (16),
      .WR_RVALID  (1'b1)
  ) u_gml_obi (
      .clk_i       (clk_i),
      .rst_ni      (rst_ni),
      .rd_req_i    (gml_rd_req),
      .rd_addr_i   (gml_rd_addr),
      .rd_gnt_o    (gml_rd_gnt),
      .rd_rvalid_o (gml_rd_rvalid),
      .rd_rdata_o  (gml_rd_rdata),
      .wr_req_i    (gml_wr_req),
      .wr_addr_i   (gml_wr_addr),
      .wr_be_i     (gml_wr_be),
      .wr_wdata_i  (gml_wr_wdata),
      .wr_gnt_o    (gml_wr_gnt),
      .wr_done_o   (gml_wr_done),
      .bus_err_o   (gml_bus_err),
      .pending_o   (gml_obi_pending),
      .m_req_o     (gmem_req),
      .m_gnt_i     (gmem_gnt),
      .m_addr_o    (gmem_addr),
      .m_we_o      (gmem_we),
      .m_be_o      (gmem_be),
      .m_wdata_o   (gmem_wdata),
      .m_rvalid_i  (gmem_rvalid),
      .m_rdata_i   (gmem_rdata),
      .m_err_i     (1'b0)
  );

  // Unified 256 KiB SRAM + MMIO monitor registers
  logic [31:0] mem [0:MEM_WORDS-1];
  string hex_path;
  initial begin
    for (int i = 0; i < MEM_WORDS; i++) mem[i] = 32'h0;
    if ($value$plusargs("HEX=%s", hex_path)) begin
      $readmemh(hex_path, mem);
    end
  end

  // Instruction OBI port (1-cycle synchronous read)
  assign instr_gnt = 1'b1;
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      instr_rvalid <= 1'b0;
      instr_rdata  <= 32'h0;
    end else begin
      instr_rvalid <= instr_req && instr_gnt;
      if (instr_req && instr_gnt) begin
        instr_rdata <= mem[instr_addr[$clog2(MEM_WORDS)+1:2]];
      end
    end
  end

  // XIF hardware handshake monitors & programmable MTIP timer
  logic [31:0] xif_acc_cnt_q, xif_rej_cnt_q, xif_com_cnt_q, xif_kill_cnt_q, xif_acc_kill_cnt_q;
  logic [15:0] xif_was_acc_q;
  logic        sleep_seen_q;
  logic [7:0]  timer_cnt_q;

  assign timer_irq = (timer_cnt_q == 8'd1);

  // Round-robin OBI arbiter between CPU LSU (data_*) and Gemmlet OBI master (gmem_*)
  logic rr_gml_q, sel_gml, arb_req, arb_we;
  logic [31:0] arb_addr, arb_wdata;
  logic [3:0]  arb_be;

  assign sel_gml   = gmem_req && (!data_req || rr_gml_q);
  assign data_gnt  = data_req && !sel_gml;
  assign gmem_gnt  = gmem_req &&  sel_gml;
  assign arb_req   = data_req || gmem_req;
  assign arb_we    = sel_gml ? gmem_we    : data_we;
  assign arb_addr  = sel_gml ? gmem_addr  : data_addr;
  assign arb_be    = sel_gml ? gmem_be    : data_be;
  assign arb_wdata = sel_gml ? gmem_wdata : data_wdata;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      rr_gml_q           <= 1'b0;
      data_rvalid        <= 1'b0;
      gmem_rvalid        <= 1'b0;
      data_rdata         <= 32'h0;
      gmem_rdata         <= 32'h0;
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
      if (xif.issue_valid && xif.issue_ready) begin
        xif_was_acc_q[xif.issue_req.id] <= xif.issue_resp.accept;
        if (xif.issue_resp.accept) xif_acc_cnt_q <= xif_acc_cnt_q + 32'd1;
        else                       xif_rej_cnt_q <= xif_rej_cnt_q + 32'd1;
      end
      if (xif.commit_valid) begin
        if (xif.commit.commit_kill) begin
          xif_kill_cnt_q <= xif_kill_cnt_q + 32'd1;
          if (xif_was_acc_q[xif.commit.id]) xif_acc_kill_cnt_q <= xif_acc_kill_cnt_q + 32'd1;
        end else begin
          xif_com_cnt_q <= xif_com_cnt_q + 32'd1;
        end
        xif_was_acc_q[xif.commit.id] <= 1'b0;
      end
      if (core_sleep) sleep_seen_q <= 1'b1;
      if (timer_cnt_q > 8'd1) timer_cnt_q <= timer_cnt_q - 8'd1;

      data_rvalid <= data_gnt;
      gmem_rvalid <= gmem_gnt;
      if (arb_req) begin
        rr_gml_q <= !sel_gml;
        if (arb_addr[31:16] == 16'h1000) begin
          logic [31:0] mmio_rd;
          mmio_rd = 32'h0;
          case (arb_addr[5:2])
            4'h2: mmio_rd = xif_acc_cnt_q;
            4'h3: mmio_rd = xif_rej_cnt_q;
            4'h4: mmio_rd = xif_com_cnt_q;
            4'h5: mmio_rd = xif_kill_cnt_q;
            4'h6: mmio_rd = {31'b0, sleep_seen_q};
            4'h8: mmio_rd = xif_acc_kill_cnt_q;
            default: mmio_rd = 32'h0;
          endcase
          if (!sel_gml) data_rdata <= mmio_rd;
          if (arb_we && !sel_gml) begin
            case (arb_addr[5:2])
              4'h0: begin
                $write("%c", arb_wdata[7:0]);
                $fflush();
              end
              4'h1: begin
                exit_valid_o <= 1'b1;
                exit_code_o  <= arb_wdata;
              end
              4'h6: sleep_seen_q <= 1'b0;
              4'h7: timer_cnt_q  <= arb_wdata[7:0];
              default: ;
            endcase
          end
        end else begin
          logic [$clog2(MEM_WORDS)-1:0] widx;
          logic [31:0] cur_w;
          widx  = arb_addr[$clog2(MEM_WORDS)+1:2];
          cur_w = mem[widx];
          if (arb_we) begin
            if (arb_be[0]) cur_w[ 7: 0] = arb_wdata[ 7: 0];
            if (arb_be[1]) cur_w[15: 8] = arb_wdata[15: 8];
            if (arb_be[2]) cur_w[23:16] = arb_wdata[23:16];
            if (arb_be[3]) cur_w[31:24] = arb_wdata[31:24];
            mem[widx] <= cur_w;
          end
          if (sel_gml) gmem_rdata <= cur_w;
          else         data_rdata <= cur_w;
        end
      end
    end
  end
  /* verilator lint_on UNUSEDSIGNAL */
endmodule
