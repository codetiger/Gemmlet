// SPDX-FileCopyrightText: 2026 Harishankar Narayanan
// SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
//
// Rocket Custom Coprocessor (RoCC) adapter to the Gemmlet register port (spec 6.4): lets a
// Rocket / BOOM / Shuttle tile program and poll Gemmlet with custom-0 instructions without an
// MMIO periphery bus.
//
// Rocket decodes inst[14:12] as {xd, xs1, xs2} in hardware:
//   gml.wr rs1, rs2    register[rs1[11:0]] = rs2[31:0]  (funct7 = FUNCT7,     funct3 = 3'b011)
//   gml.rd rd, rs1     rd = register[rs1[11:0]]         (funct7 = FUNCT7,     funct3 = 3'b110)
//   gml.irq rd         rd = {0, irq_i}                  (funct7 = FUNCT7 ^ 1, funct3 = 3'b100)
//
// Unlike CV-X-IF, Rocket issues RoCC commands non-speculatively at commit, so no commit/kill
// channel is needed. One command is served at a time: rocc_cmd_ready_o is low and rocc_busy_o
// is high while a register access or response is in flight, dropping once the access completes
// so Rocket execution and `wfi` overlap the core's background matrix run. Any unrecognised or
// unprivileged (CHECK_PRIV = 1, U-mode prv == 0) command never touches the register port; if it
// set xd = 1, a zero response is returned on rocc_resp so Rocket's scoreboard on rd never hangs.

module gml_rocc_regs #(
    parameter int         XLEN       = 64,          // CPU XLEN: 32 or 64
    parameter logic [6:0] OPCODE     = 7'b0001011,  // custom-0
    parameter logic [6:0] FUNCT7     = 7'b0000000,
    parameter bit         CHECK_PRIV = 1'b0         // 1: reject U-mode (status.prv == 2'b00)
) (
    input  logic            clk_i,
    input  logic            rst_ni,
    // RoCC command (non-speculative, from Rocket WB)
    input  logic            rocc_cmd_valid_i,
    output logic            rocc_cmd_ready_o,
    input  logic [6:0]      rocc_cmd_inst_funct_i,
    input  logic [4:0]      rocc_cmd_inst_rs2_i,
    input  logic [4:0]      rocc_cmd_inst_rs1_i,
    input  logic            rocc_cmd_inst_xd_i,
    input  logic            rocc_cmd_inst_xs1_i,
    input  logic            rocc_cmd_inst_xs2_i,
    input  logic [4:0]      rocc_cmd_inst_rd_i,
    input  logic [6:0]      rocc_cmd_inst_opcode_i,
    input  logic [XLEN-1:0] rocc_cmd_rs1_i,
    input  logic [XLEN-1:0] rocc_cmd_rs2_i,
`ifndef GML_NO_PORT_DEFAULTS
    input  logic [1:0]      rocc_cmd_status_prv_i = 2'b11,
    input  logic            irq_i                 = 1'b0,
`else
    input  logic [1:0]      rocc_cmd_status_prv_i,
    input  logic            irq_i,
`endif
    // RoCC response (only for commands with xd = 1)
    output logic            rocc_resp_valid_o,
    input  logic            rocc_resp_ready_i,
    output logic [4:0]      rocc_resp_rd_o,
    output logic [XLEN-1:0] rocc_resp_data_o,
    output logic            rocc_busy_o,
    output logic            rocc_interrupt_o,
    // register port (gml_top)
    output logic            reg_req_o,
    input  logic            reg_gnt_i,
    output logic [11:0]     reg_addr_o,
    output logic            reg_we_o,
    output logic [3:0]      reg_be_o,
    output logic [31:0]     reg_wdata_o,
    input  logic            reg_rvalid_i,
    input  logic [31:0]     reg_rdata_i
);
  generate
    if (XLEN != 32 && XLEN != 64) begin : g_bad_xlen
      $error("gml_rocc_regs: XLEN must be 32 or 64");
    end
  endgenerate

  typedef enum logic [1:0] {S_IDLE, S_REQ, S_WAIT_RVALID, S_RESP} state_e;
  state_e state_q;

  logic            we_q, xd_q;
  logic [4:0]      rdst_q;
  logic [11:0]     addr_q;
  logic [31:0]     wdata_q;
  logic [XLEN-1:0] rdata_q;

  logic       priv_ok, op_ok, is_wr, is_rd, is_irq, cmd_fire;
  logic [2:0] xflags;
  assign xflags   = {rocc_cmd_inst_xd_i, rocc_cmd_inst_xs1_i, rocc_cmd_inst_xs2_i};
  assign priv_ok  = !CHECK_PRIV || (rocc_cmd_status_prv_i != 2'b00);
  assign op_ok    = (rocc_cmd_inst_opcode_i == OPCODE) && priv_ok;
  assign is_wr    = op_ok && (rocc_cmd_inst_funct_i == FUNCT7) && (xflags == 3'b011);
  assign is_rd    = op_ok && (rocc_cmd_inst_funct_i == FUNCT7) && (xflags == 3'b110);
  assign is_irq   = op_ok && (rocc_cmd_inst_funct_i == (FUNCT7 ^ 7'd1)) && (xflags == 3'b100);

  assign rocc_cmd_ready_o = (state_q == S_IDLE);
  assign cmd_fire         = rocc_cmd_valid_i && rocc_cmd_ready_o;

  assign reg_req_o   = (state_q == S_REQ);
  assign reg_we_o    = we_q;
  assign reg_addr_o  = addr_q;
  assign reg_be_o    = we_q ? 4'hF : 4'h0;
  assign reg_wdata_o = wdata_q;

  assign rocc_resp_valid_o = (state_q == S_RESP);
  assign rocc_resp_rd_o    = rdst_q;
  assign rocc_resp_data_o  = rdata_q;
  assign rocc_busy_o       = (state_q != S_IDLE);
  assign rocc_interrupt_o  = irq_i;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      state_q <= S_IDLE;
      we_q <= 1'b0; xd_q <= 1'b0; rdst_q <= '0;
      addr_q <= '0; wdata_q <= '0; rdata_q <= '0;
    end else begin
      case (state_q)
        S_IDLE: begin
          if (cmd_fire) begin
            xd_q   <= rocc_cmd_inst_xd_i;
            rdst_q <= rocc_cmd_inst_rd_i;
            if (is_wr || is_rd) begin
              we_q    <= is_wr;
              addr_q  <= rocc_cmd_rs1_i[11:0];
              wdata_q <= rocc_cmd_rs2_i[31:0];
              state_q <= S_REQ;
            end else if (rocc_cmd_inst_xd_i) begin
              rdata_q <= is_irq ? XLEN'(irq_i) : '0;
              state_q <= S_RESP;
            end
          end
        end
        S_REQ: begin
          if (reg_gnt_i) state_q <= S_WAIT_RVALID;
        end
        S_WAIT_RVALID: begin
          if (reg_rvalid_i) begin
            if (xd_q) begin
              rdata_q <= XLEN'(reg_rdata_i);
              state_q <= S_RESP;
            end else begin
              state_q <= S_IDLE;
            end
          end
        end
        S_RESP: begin
          if (rocc_resp_ready_i) state_q <= S_IDLE;
        end
        default: state_q <= S_IDLE;
      endcase
    end
  end

`ifdef FORMAL
  // ---- properties, proved by k-induction (verif/formal/gml_rocc_regs.sby) ----
  logic past_valid = 1'b0;
  always_ff @(posedge clk_i) past_valid <= 1'b1;
  always_comb if (!past_valid) assume (!rst_ni);

  // OBI slave contract on gml_top's register port: one rvalid per granted request
  logic obi_out_q;
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni)                     obi_out_q <= 1'b0;
    else if (reg_req_o && reg_gnt_i) obi_out_q <= 1'b1;
    else if (reg_rvalid_i)           obi_out_q <= 1'b0;
  end
  always_comb if (rst_ni && reg_rvalid_i) assume (obi_out_q);

  // RoCC command channel holds valid and payload until ready
  always_ff @(posedge clk_i) begin
    if (past_valid && $past(rst_ni) && rst_ni) begin
      if ($past(rocc_cmd_valid_i && !rocc_cmd_ready_o)) begin
        assume (rocc_cmd_valid_i
                && rocc_cmd_inst_funct_i  == $past(rocc_cmd_inst_funct_i)
                && rocc_cmd_inst_xd_i     == $past(rocc_cmd_inst_xd_i)
                && rocc_cmd_inst_xs1_i    == $past(rocc_cmd_inst_xs1_i)
                && rocc_cmd_inst_xs2_i    == $past(rocc_cmd_inst_xs2_i)
                && rocc_cmd_inst_rd_i     == $past(rocc_cmd_inst_rd_i)
                && rocc_cmd_inst_opcode_i == $past(rocc_cmd_inst_opcode_i)
                && rocc_cmd_rs1_i         == $past(rocc_cmd_rs1_i)
                && rocc_cmd_rs2_i         == $past(rocc_cmd_rs2_i)
                && rocc_cmd_status_prv_i  == $past(rocc_cmd_status_prv_i));
      end
      // RoCC response holds valid and payload until ready
      if ($past(rocc_resp_valid_o && !rocc_resp_ready_i)) begin
        assert (rocc_resp_valid_o
                && rocc_resp_rd_o   == $past(rocc_resp_rd_o)
                && rocc_resp_data_o == $past(rocc_resp_data_o));
      end
      // OBI register request holds unchanged until granted
      if ($past(reg_req_o && !reg_gnt_i)) begin
        assert (reg_req_o
                && reg_we_o    == $past(reg_we_o)
                && reg_be_o    == $past(reg_be_o)
                && reg_addr_o  == $past(reg_addr_o)
                && reg_wdata_o == $past(reg_wdata_o));
      end
    end
  end

  // Independent scoreboard tracker
  logic        f_open_q, f_xd_q, f_reg_ok_q, f_we_q, f_bad_xd_q;
  logic [4:0]  f_rd_q;
  logic [11:0] f_addr_q;
  logic [31:0] f_wdata_q;
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      f_open_q <= 1'b0; f_xd_q <= 1'b0; f_reg_ok_q <= 1'b0; f_we_q <= 1'b0;
      f_bad_xd_q <= 1'b0; f_rd_q <= '0; f_addr_q <= '0; f_wdata_q <= '0;
    end else if (cmd_fire) begin
      f_xd_q     <= rocc_cmd_inst_xd_i;
      f_rd_q     <= rocc_cmd_inst_rd_i;
      f_reg_ok_q <= is_wr || is_rd;
      f_we_q     <= is_wr;
      f_bad_xd_q <= rocc_cmd_inst_xd_i && !is_rd && !is_irq;
      f_addr_q   <= rocc_cmd_rs1_i[11:0];
      f_wdata_q  <= rocc_cmd_rs2_i[31:0];
      f_open_q   <= is_wr || is_rd || rocc_cmd_inst_xd_i;
    end else if ((state_q == S_WAIT_RVALID && reg_rvalid_i && !xd_q)
                 || (rocc_resp_valid_o && rocc_resp_ready_i)) begin
      f_open_q   <= 1'b0;
      f_reg_ok_q <= 1'b0;
      f_bad_xd_q <= 1'b0;
    end
  end

  always_comb begin
    if (rst_ni) begin
      assert (f_open_q == (state_q != S_IDLE));
      assert (rocc_cmd_ready_o == !f_open_q);
      assert (rocc_busy_o == f_open_q);
      assert (obi_out_q == (state_q == S_WAIT_RVALID));
      // Only valid privileged gml.wr / gml.rd ever reach the register port
      assert (!reg_req_o || (f_open_q && f_reg_ok_q && reg_we_o == f_we_q
                             && reg_addr_o == f_addr_q && (!reg_we_o || reg_wdata_o == f_wdata_q)));
      assert (!(f_reg_ok_q && f_bad_xd_q));
      assert (!(state_q == S_REQ || state_q == S_WAIT_RVALID)
              || (f_reg_ok_q && !f_bad_xd_q && we_q == f_we_q && xd_q == !f_we_q
                  && addr_q == f_addr_q && wdata_q == f_wdata_q));
      // Responses only occur for commands with xd == 1, with matching rd
      assert (!f_open_q || (xd_q == f_xd_q && rdst_q == f_rd_q));
      assert (!rocc_resp_valid_o || (f_open_q && f_xd_q && rocc_resp_rd_o == f_rd_q));
      assert (!(rocc_resp_valid_o && f_bad_xd_q) || rocc_resp_data_o == '0);
      if (XLEN > 32) assert (!rocc_resp_valid_o || rocc_resp_data_o[XLEN-1:32] == '0);
    end
  end

  always_ff @(posedge clk_i) begin
    if (past_valid && rst_ni) begin
      cover (rocc_resp_valid_o && rocc_resp_ready_i && rocc_resp_data_o[31:0] == 32'h474D_0001);
      cover (state_q == S_WAIT_RVALID && reg_rvalid_i && !xd_q);
      cover (cmd_fire && is_irq && irq_i);
      cover (rocc_resp_valid_o && rocc_resp_ready_i && f_bad_xd_q);
    end
  end
`endif

  /* verilator lint_off UNUSEDSIGNAL */
  logic unused_rocc;
  if (XLEN > 32) begin : g_unused64
    assign unused_rocc = ^{rocc_cmd_inst_rs1_i, rocc_cmd_inst_rs2_i,
                           rocc_cmd_rs1_i[XLEN-1:12], rocc_cmd_rs2_i[XLEN-1:32],
                           rocc_cmd_status_prv_i};
  end else begin : g_unused32
    assign unused_rocc = ^{rocc_cmd_inst_rs1_i, rocc_cmd_inst_rs2_i,
                           rocc_cmd_rs1_i[31:12], rocc_cmd_status_prv_i};
  end
  /* verilator lint_on UNUSEDSIGNAL */

endmodule
