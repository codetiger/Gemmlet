// SPDX-FileCopyrightText: 2026 Harishankar Narayanan
// SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
//
// Simulation only: the Tang Nano 20K's in-package SDRAM (2M x 32, 4 banks x 2,048 rows x 256
// columns) as seen by gmlb_sdram, for the Verilator board simulation (fpga/tangnano20k/sim/sim_board.py axi).
// Burst length 2 and CAS latency 2 from the mode register; the model stops the simulation
// ($fatal) on a command the part does not allow: a command before the init sequence, ACTIVATE to
// an open bank or before tRP / tRC, READ or WRITE to a closed bank or before tRCD, REFRESH with an
// open bank, or a refresh gap above 15.6 us. Times are in SDRAM clock cycles at 27 MHz (37 ns):
// tRCD, tRP 1 (20 ns), tRC 2 (60 ns), tRFC 2 (63 ns), tWR 2, tMRD 2.
//
// It samples on the SDRAM clock's rising edge and drives read data for the cycle after edge
// READ + 1 (access time 0), as the inverted-clock board wiring expects.

module gmlb_sdram_model #(
    parameter int REF_MAX = 421               // 15.6 us at 27 MHz
) (
    input  logic        sd_clk_i,
    input  logic        sd_cke_i,
    input  logic        sd_cs_ni,
    input  logic        sd_ras_ni,
    input  logic        sd_cas_ni,
    input  logic        sd_we_ni,
    input  logic [1:0]  sd_ba_i,
    input  logic [10:0] sd_addr_i,
    input  logic [3:0]  sd_dqm_i,
    input  logic [31:0] sd_dq_i,             // the controller's data (valid on a write)
    output logic [31:0] sd_dq_o              // the model's read data
);
  localparam logic [3:0] C_NOP = 4'b0111, C_ACT = 4'b0011, C_RD = 4'b0101, C_WR = 4'b0100,
                         C_PRE = 4'b0010, C_REF = 4'b0001, C_LMR = 4'b0000;
  logic [31:0] mem [0:(1 << 21) - 1];
  logic [3:0]  cmd;
  assign cmd = sd_cs_ni ? C_NOP : {1'b0, sd_ras_ni, sd_cas_ni, sd_we_ni};

  longint      cyc = 0, last_ref = 0;
  bit          pre_all = 0, mode_ok = 0;
  int          refs = 0;
  bit          open_q [4];
  logic [10:0] row_q [4];
  longint      act_at [4], ready_at [4], rw_ok_at [4];
  longint      any_ok_at = 0;
  bit          wr2 = 0;                      // the second column of a write comes this edge
  logic [20:0] wr2_a;
  logic [31:0] dd [3];
  bit          dv [3];

  initial begin
    for (int b = 0; b < 4; b++) begin
      open_q[b] = 0; act_at[b] = -100; ready_at[b] = 0; rw_ok_at[b] = 0;
    end
    for (int i = 0; i < 3; i++) begin dd[i] = '0; dv[i] = 0; end
  end

  function automatic logic [20:0] idx(input logic [1:0] ba, input logic [10:0] row, input logic [7:0] col);
    idx = {ba, row, col};
  endfunction

  function automatic logic [31:0] merge(input logic [31:0] old, input logic [31:0] d, input logic [3:0] m);
    for (int i = 0; i < 4; i++) merge[i*8 +: 8] = m[i] ? old[i*8 +: 8] : d[i*8 +: 8];
  endfunction

  assign sd_dq_o = dv[0] ? dd[0] : 32'hdead_beef;

  always @(posedge sd_clk_i) begin
    cyc <= cyc + 1;
    dd[0] <= dd[1]; dd[1] <= dd[2]; dd[2] <= '0;
    dv[0] <= dv[1]; dv[1] <= dv[2]; dv[2] <= 0;
    if (wr2) begin
      mem[wr2_a] <= merge(mem[wr2_a], sd_dq_i, sd_dqm_i);
      wr2 <= 0;
    end
    if (!sd_cke_i) $fatal(1, "[sdram] CKE low at cycle %0d", cyc);
    if (mode_ok && cyc - last_ref > longint'(REF_MAX)) $fatal(1, "[sdram] no refresh for %0d cycles", cyc - last_ref);
    if (cmd != C_NOP && cyc < any_ok_at) $fatal(1, "[sdram] command %b at %0d before %0d", cmd, cyc, any_ok_at);
    case (cmd)
      C_PRE: begin
        if (!sd_addr_i[10]) $fatal(1, "[sdram] single-bank PRECHARGE not used by the controller");
        for (int b = 0; b < 4; b++) begin open_q[b] <= 0; ready_at[b] <= cyc + 1; end
        pre_all <= 1;
      end
      C_REF: begin
        if (!pre_all) $fatal(1, "[sdram] REFRESH before PRECHARGE ALL");
        for (int b = 0; b < 4; b++)
          if (open_q[b] || cyc < ready_at[b]) $fatal(1, "[sdram] REFRESH with bank %0d open at %0d", b, cyc);
        refs <= refs + 1;
        last_ref <= cyc;
        any_ok_at <= cyc + 2;
      end
      C_LMR: begin
        if (refs < 2) $fatal(1, "[sdram] LOAD MODE before two refreshes");
        if (sd_addr_i != 11'b000_0010_0001 || sd_ba_i != 2'b00)
          $fatal(1, "[sdram] mode %b: the model knows CL 2, BL 2, sequential", sd_addr_i);
        mode_ok <= 1;
        last_ref <= cyc;
        any_ok_at <= cyc + 2;
      end
      C_ACT: begin
        if (!mode_ok) $fatal(1, "[sdram] ACTIVATE before LOAD MODE");
        if (open_q[sd_ba_i]) $fatal(1, "[sdram] ACTIVATE to open bank %0d", sd_ba_i);
        if (cyc < ready_at[sd_ba_i] || cyc < act_at[sd_ba_i] + 2)
          $fatal(1, "[sdram] ACTIVATE bank %0d at %0d: tRP/tRC (ready %0d)", sd_ba_i, cyc, ready_at[sd_ba_i]);
        open_q[sd_ba_i] <= 1; row_q[sd_ba_i] <= sd_addr_i; act_at[sd_ba_i] <= cyc; rw_ok_at[sd_ba_i] <= cyc + 1;
      end
      C_RD, C_WR: begin
        if (!open_q[sd_ba_i]) $fatal(1, "[sdram] %s to closed bank %0d", cmd == C_RD ? "READ" : "WRITE", sd_ba_i);
        if (cyc < rw_ok_at[sd_ba_i]) $fatal(1, "[sdram] tRCD violated on bank %0d", sd_ba_i);
        if (!sd_addr_i[10] || sd_addr_i[0]) $fatal(1, "[sdram] expected auto-precharge, even column");
        open_q[sd_ba_i] <= 0;
        if (cmd == C_RD) begin
          dd[1] <= mem[idx(sd_ba_i, row_q[sd_ba_i], sd_addr_i[7:0])];
          dd[2] <= mem[idx(sd_ba_i, row_q[sd_ba_i], sd_addr_i[7:0] | 8'd1)];
          dv[1] <= 1; dv[2] <= 1;
          ready_at[sd_ba_i] <= cyc + 3;                // burst ends at +2, then tRP
          any_ok_at <= cyc + 2;
        end else begin
          mem[idx(sd_ba_i, row_q[sd_ba_i], sd_addr_i[7:0])] <=
              merge(mem[idx(sd_ba_i, row_q[sd_ba_i], sd_addr_i[7:0])], sd_dq_i, sd_dqm_i);
          wr2 <= 1; wr2_a <= idx(sd_ba_i, row_q[sd_ba_i], sd_addr_i[7:0] | 8'd1);
          ready_at[sd_ba_i] <= cyc + 1 + 2 + 1;        // last data at +1, tWR 2, tRP 1
          any_ok_at <= cyc + 2;
        end
      end
      default: ;
    endcase
  end
endmodule

// The board design with the SDRAM model on its pins, for fpga/tangnano20k/sim/sim_board.py.
module gmlb_axi_sim #(
    parameter int CLK_HZ      = 27_000_000,
    parameter int BAUD        = 115_200,
    parameter int BANKS       = 2,
    parameter int EPI_LANES   = 0,
    parameter bit LOAD_C      = 1'b1,
    parameter int BURST_BEATS = 1,
    parameter int LINES       = 4
) (
    input  logic       clk_i,
    input  logic       key_i,
    input  logic       uart_rx_i,
    output logic       uart_tx_o,
    output logic [5:0] led_no
);
  logic        cke, cs_n, ras_n, cas_n, we_n, oe;
  logic [1:0]  ba;
  logic [10:0] addr;
  logic [3:0]  dqm;
  logic [31:0] dq_c, dq_m;
  gmlb_axi_board #(.CLK_HZ(CLK_HZ), .BAUD(BAUD), .BANKS(BANKS), .EPI_LANES(EPI_LANES), .LOAD_C(LOAD_C),
                  .BURST_BEATS(BURST_BEATS), .LINES(LINES)) u_board (
      .clk_i, .key_i, .uart_rx_i, .uart_tx_o, .led_no,
      .sd_cke_o(cke), .sd_cs_no(cs_n), .sd_ras_no(ras_n), .sd_cas_no(cas_n), .sd_we_no(we_n), .sd_ba_o(ba),
      .sd_addr_o(addr), .sd_dqm_o(dqm), .sd_dq_o(dq_c), .sd_dq_oe_o(oe), .sd_dq_i(dq_m));
  gmlb_sdram_model u_sdram (
      .sd_clk_i(!clk_i), .sd_cke_i(cke), .sd_cs_ni(cs_n), .sd_ras_ni(ras_n), .sd_cas_ni(cas_n), .sd_we_ni(we_n),
      .sd_ba_i(ba), .sd_addr_i(addr), .sd_dqm_i(dqm), .sd_dq_i(oe ? dq_c : 32'hx), .sd_dq_o(dq_m));
endmodule
