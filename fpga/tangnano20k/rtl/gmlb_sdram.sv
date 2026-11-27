// SPDX-FileCopyrightText: 2026 Harishankar Narayanan
// SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
//
// SDR SDRAM controller for the Tang Nano 20K's in-package SDRAM (GW2AR-18: 64 Mbit, 2M x 32, 4
// banks x 2,048 rows x 256 columns). Not part of the core: the AXI board design
// (gmlb_axi_board) puts it behind an AXI4 slave to test gml_axi_mem on hardware.
//
// One 64-bit word per request, as a burst of two 32-bit columns (burst length 2, CAS latency 2,
// low half first), one request at a time: ACTIVATE, READ or WRITE with auto-precharge, wait. A
// word takes about 7 cycles; the core's port is narrow at T = 4 and the board checks results and
// counters, not cycles, so the controller is built for margin, not bandwidth. Refresh is issued
// between requests every REF_NS.
//
// Clocking: the SDRAM clock is the inverted system clock (the board top drives it), so the SDRAM
// samples a command half a cycle after this controller registers it, and the read data of a READ
// registered at edge k is valid around edge k + 2 (CAS latency 2 counted on the SDRAM's edges
// k + 0.5 .. k + 2.5, minus its access time). RD_CAP is the edge, counted from the READ, at which
// the first column is sampled; a board memory test checks it.
//
// Word address w (byte address >> 3): column {w[6:0], 0}, bank w[8:7], row w[19:9], so
// consecutive words fill a row before moving to the next bank.

module gmlb_sdram #(
    parameter int CLK_HZ  = 27_000_000,
    parameter int RD_CAP  = 2,             // >= 1
    parameter int INIT_US = 200,           // power-up wait before the init sequence
    parameter int REF_NS  = 7_800          // refresh interval (4,096 per 64 ms needs 15.6 us)
) (
    input  logic        clk_i,
    input  logic        rst_ni,
    input  logic        req_i,
    input  logic        we_i,
    input  logic [19:0] addr_i,            // word address (8 MiB)
    input  logic [63:0] wdata_i,
    input  logic [7:0]  be_i,
    output logic        gnt_o,             // the request is taken this cycle
    output logic        rvalid_o,          // one pulse per read, in order
    output logic [63:0] rdata_o,
    output logic        ready_o,           // init done
    // SDRAM pins (the board top adds the tristate on DQ and the clock)
    output logic        sd_cke_o,
    output logic        sd_cs_no,
    output logic        sd_ras_no,
    output logic        sd_cas_no,
    output logic        sd_we_no,
    output logic [1:0]  sd_ba_o,
    output logic [10:0] sd_addr_o,
    output logic [3:0]  sd_dqm_o,
    output logic [31:0] sd_dq_o,
    output logic        sd_dq_oe_o,
    input  logic [31:0] sd_dq_i
);
  // ~{cs_n, ras_n, cas_n, we_n}: active high, so the flops' power-up and reset state (0) is
  // DESELECT, not LOAD MODE
  localparam logic [3:0] C_NOP = 4'b0000, C_ACT = 4'b1100, C_RD = 4'b1010, C_WR = 4'b1011,
                         C_PRE = 4'b1101, C_REF = 4'b1110, C_LMR = 4'b1111;
  localparam int INIT_CYC = CLK_HZ / 1_000_000 * INIT_US;
  localparam int REF_CYC  = CLK_HZ / 1000 * REF_NS / 1_000_000;
  // mode register: write burst = burst length, CAS latency 2, sequential, burst length 2
  localparam logic [10:0] MODE = 11'b000_0010_0001;
  localparam int T_RCD = 1;                // extra cycles from ACTIVATE to READ/WRITE (2 edges)
  localparam int T_RD  = RD_CAP + 2;       // READ to the next command, past the data and tRP
  localparam int T_WR  = 5;                // last write column to the next command (tWR + tRP)
  localparam int T_RFC = 4;                // REFRESH to the next command
  localparam int T_MRD = 3;
  localparam int TMW   = $clog2(INIT_CYC + 2);
  localparam int RW    = $clog2(REF_CYC + 1);

  typedef enum logic [2:0] {S_INIT, S_IDLE, S_RW, S_WR2, S_WAIT} st_e;
  st_e            st_q;
  logic [TMW-1:0] tmr_q;
  logic [3:0]     step_q;
  logic [RW-1:0]  ref_cnt_q;
  logic           ref_due_q, ready_q, we_q;
  logic [19:0]    a_q;
  logic [63:0]    wd_q;
  logic [7:0]     be_q;
  logic [3:0]     cmd_q;
  logic [RD_CAP:0] rp_q;                   // rp_q[i]: the READ was registered i + 1 edges ago
  logic [31:0]    dqi_q, lo_q;

  assign ready_o   = ready_q;
  assign gnt_o     = (st_q == S_IDLE) && ready_q && !ref_due_q && req_i;
  assign sd_cke_o  = 1'b1;
  assign {sd_cs_no, sd_ras_no, sd_cas_no, sd_we_no} = ~cmd_q;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      st_q <= S_INIT; tmr_q <= TMW'(INIT_CYC); step_q <= '0; ref_cnt_q <= '0; ref_due_q <= 1'b0;
      ready_q <= 1'b0; we_q <= 1'b0; a_q <= '0; wd_q <= '0; be_q <= '0; cmd_q <= C_NOP;
      sd_ba_o <= '0; sd_addr_o <= '0; sd_dqm_o <= '1; sd_dq_o <= '0; sd_dq_oe_o <= 1'b0;
      rp_q <= '0; dqi_q <= '0; lo_q <= '0; rvalid_o <= 1'b0; rdata_o <= '0;
    end else begin
      cmd_q      <= C_NOP;
      sd_dq_oe_o <= 1'b0;
      sd_dqm_o   <= '0;
      // refresh timer
      if (ready_q) begin
        if (ref_cnt_q == RW'(REF_CYC)) begin
          ref_cnt_q <= '0;
          ref_due_q <= 1'b1;
        end else ref_cnt_q <= ref_cnt_q + RW'(1);
      end
      // read data: sample every edge, the two columns of a READ at RD_CAP and RD_CAP + 1
      dqi_q    <= sd_dq_i;
      rp_q     <= {rp_q[RD_CAP-1:0], cmd_q == C_RD};
      if (rp_q[RD_CAP-1]) lo_q <= dqi_q;               // dqi_q sampled at edge READ + RD_CAP
      rvalid_o <= rp_q[RD_CAP];
      if (rp_q[RD_CAP]) rdata_o <= {dqi_q, lo_q};
      case (st_q)
        S_INIT: begin
          sd_dqm_o <= '1;
          if (tmr_q != '0) tmr_q <= tmr_q - TMW'(1);
          else begin
            step_q <= step_q + 4'd1;
            if (step_q == 4'd0) begin                        // precharge all banks
              cmd_q <= C_PRE; sd_addr_o <= 11'b100_0000_0000; tmr_q <= TMW'(T_MRD);
            end else if (step_q <= 4'd8) begin               // eight auto refreshes
              cmd_q <= C_REF; tmr_q <= TMW'(T_RFC);
            end else if (step_q == 4'd9) begin
              cmd_q <= C_LMR; sd_ba_o <= '0; sd_addr_o <= MODE; tmr_q <= TMW'(T_MRD);
            end else begin
              st_q <= S_IDLE; ready_q <= 1'b1;
            end
          end
        end
        S_IDLE: begin
          if (ready_q && ref_due_q) begin
            cmd_q <= C_REF; ref_due_q <= 1'b0; tmr_q <= TMW'(T_RFC); st_q <= S_WAIT;
          end else if (gnt_o) begin
            cmd_q <= C_ACT; sd_ba_o <= addr_i[8:7]; sd_addr_o <= addr_i[19:9];
            we_q <= we_i; a_q <= addr_i; wd_q <= wdata_i; be_q <= be_i;
            tmr_q <= TMW'(T_RCD); st_q <= S_RW;
          end
        end
        S_RW: begin
          if (tmr_q != '0) tmr_q <= tmr_q - TMW'(1);
          else begin
            sd_ba_o <= a_q[8:7]; sd_addr_o <= {3'b100, a_q[6:0], 1'b0};   // A10: auto-precharge
            if (we_q) begin
              cmd_q <= C_WR; sd_dq_o <= wd_q[31:0]; sd_dq_oe_o <= 1'b1; sd_dqm_o <= ~be_q[3:0];
              st_q <= S_WR2;
            end else begin
              cmd_q <= C_RD; tmr_q <= TMW'(T_RD); st_q <= S_WAIT;
            end
          end
        end
        S_WR2: begin
          sd_dq_o <= wd_q[63:32]; sd_dq_oe_o <= 1'b1; sd_dqm_o <= ~be_q[7:4];
          tmr_q <= TMW'(T_WR); st_q <= S_WAIT;
        end
        default: begin                                       // S_WAIT
          if (tmr_q != '0) tmr_q <= tmr_q - TMW'(1);
          else st_q <= S_IDLE;
        end
      endcase
    end
  end
endmodule
