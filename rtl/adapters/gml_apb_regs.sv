// SPDX-FileCopyrightText: 2026 Harishankar Narayanan
// SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
//
// AMBA APB3/APB4 slave to the Gemmlet register port (spec 6.4). 32-bit data; the low 12 address
// bits select the register.
//
// An APB transfer starts in SETUP (PSEL && !PENABLE) and finishes in ACCESS (PSEL && PENABLE &&
// PREADY). Unless rejected by CHECK_PROT (unprivileged PPROT[0] = 0 or non-secure PPROT[1] = 1,
// which answers with PSLVERR = 1 on the first ACCESS cycle without asserting reg_req_o), the
// register request is issued in SETUP and held unchanged until reg_gnt_i, then PREADY asserts on
// reg_rvalid_i (zero wait states against gml_regs, where reg_gnt_i = 1 and reg_rvalid_i arrives
// one cycle later). APB3 masters that have no PSTRB / PPROT leave them at their defaults (all
// byte lanes enabled, privileged secure).

module gml_apb_regs #(
    parameter int ADDR_W     = 12,
    parameter bit CHECK_PROT = 1'b0
) (
    input  logic              clk_i,
    input  logic              rst_ni,
    // APB3 / APB4 slave
    input  logic              s_psel_i,
    input  logic              s_penable_i,
    input  logic [ADDR_W-1:0] s_paddr_i,
    input  logic              s_pwrite_i,
    input  logic [31:0]       s_pwdata_i,
`ifndef GML_NO_PORT_DEFAULTS
    input  logic [3:0]        s_pstrb_i = 4'hF,
    input  logic [2:0]        s_pprot_i = 3'b001,
`else
    input  logic [3:0]        s_pstrb_i,
    input  logic [2:0]        s_pprot_i,
`endif
    output logic              s_pready_o,
    output logic [31:0]       s_prdata_o,
    output logic              s_pslverr_o,
    // register port (gml_top)
    output logic              reg_req_o,
    input  logic              reg_gnt_i,
    output logic [11:0]       reg_addr_o,
    output logic              reg_we_o,
    output logic [3:0]        reg_be_o,
    output logic [31:0]       reg_wdata_o,
    input  logic              reg_rvalid_i,
    input  logic [31:0]       reg_rdata_i
);
  generate
    if (ADDR_W < 12) begin : g_bad_addr_w
      $error("gml_apb_regs: ADDR_W must be at least 12");
    end
  endgenerate

  typedef enum logic [1:0] {S_IDLE, S_REQ, S_WAIT, S_ERR} state_e;
  state_e state_q;

  logic setup, prot_err;
  assign setup    = (state_q == S_IDLE) && s_psel_i && !s_penable_i;
  assign prot_err = CHECK_PROT && (!s_pprot_i[0] || s_pprot_i[1]);

  assign reg_req_o   = (setup && !prot_err) || (state_q == S_REQ);
  assign reg_we_o    = s_pwrite_i;
  assign reg_addr_o  = 12'(s_paddr_i);
  assign reg_be_o    = s_pwrite_i ? s_pstrb_i : 4'h0;
  assign reg_wdata_o = s_pwdata_i;

  assign s_pready_o  = (state_q == S_ERR) || ((state_q == S_WAIT) && reg_rvalid_i);
  assign s_pslverr_o = (state_q == S_ERR);
  assign s_prdata_o  = ((state_q == S_WAIT) && !s_pwrite_i) ? reg_rdata_i : 32'd0;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      state_q <= S_IDLE;
    end else begin
      case (state_q)
        S_IDLE: if (setup) state_q <= prot_err ? S_ERR : (reg_gnt_i ? S_WAIT : S_REQ);
        S_REQ:  if (reg_gnt_i) state_q <= S_WAIT;
        S_WAIT: if (reg_rvalid_i) state_q <= S_IDLE;
        S_ERR:  state_q <= S_IDLE;
        default: state_q <= S_IDLE;
      endcase
    end
  end

`ifdef FORMAL
  // ---- properties, proved by k-induction (verif/formal/gml_apb_regs.sby) ----
  logic past_valid = 1'b0;
  always_ff @(posedge clk_i) past_valid <= 1'b1;
  always_comb if (!past_valid) assume (!rst_ni);

  // APB master protocol assumptions:
  //   1. Out of reset or idle (!PSEL), a transfer begins in SETUP (PSEL && !PENABLE).
  //   2. After SETUP comes ACCESS (PSEL && PENABLE) with address/control/data stable.
  //   3. While ACCESS waits (!PREADY), PSEL, PENABLE and payload stay stable.
  //   4. After ACCESS completes (PSEL && PENABLE && PREADY), PENABLE drops (idle or next SETUP).
  always_ff @(posedge clk_i) begin
    if (past_valid && rst_ni) begin
      if (!$past(rst_ni) || !$past(s_psel_i)) assume (!s_penable_i);
    end
    if (past_valid && $past(rst_ni) && rst_ni) begin
      if ($past(s_psel_i && !s_penable_i)) begin
        assume (s_psel_i && s_penable_i);
        assume (s_paddr_i == $past(s_paddr_i) && s_pwrite_i == $past(s_pwrite_i)
                && s_pwdata_i == $past(s_pwdata_i) && s_pstrb_i == $past(s_pstrb_i)
                && s_pprot_i == $past(s_pprot_i));
      end
      if ($past(s_psel_i && s_penable_i && !s_pready_o)) begin
        assume (s_psel_i && s_penable_i);
        assume (s_paddr_i == $past(s_paddr_i) && s_pwrite_i == $past(s_pwrite_i)
                && s_pwdata_i == $past(s_pwdata_i) && s_pstrb_i == $past(s_pstrb_i)
                && s_pprot_i == $past(s_pprot_i));
      end
      if ($past(s_psel_i && s_penable_i && s_pready_o)) begin
        assume (!s_penable_i);
      end
    end
  end

  // register port (OBI): one response per accepted request, one or more cycles later
  logic obi_out_q;
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni)                  obi_out_q <= 1'b0;
    else if (reg_req_o && reg_gnt_i) obi_out_q <= 1'b1;
    else if (reg_rvalid_i)        obi_out_q <= 1'b0;
  end
  always_comb if (rst_ni && reg_rvalid_i) assume (obi_out_q);

  // Slave + OBI assertions
  always_ff @(posedge clk_i) begin
    if (past_valid && $past(rst_ni) && rst_ni) begin
      if ($past(reg_req_o && !reg_gnt_i))
        assert (reg_req_o && reg_we_o == $past(reg_we_o) && reg_addr_o == $past(reg_addr_o)
                && reg_be_o == $past(reg_be_o) && (!reg_we_o || reg_wdata_o == $past(reg_wdata_o)));
    end
  end
  always_comb begin
    if (rst_ni) begin
      assert (!s_pready_o  || (s_psel_i && s_penable_i));
      assert (!s_pslverr_o || (s_pready_o && CHECK_PROT && (!s_pprot_i[0] || s_pprot_i[1])));
      assert ((state_q == S_IDLE) == (!s_psel_i || !s_penable_i));
      assert (obi_out_q == (state_q == S_WAIT));
      if (CHECK_PROT) assert (!reg_req_o || (s_pprot_i[0] && !s_pprot_i[1]));
    end
  end
  always_ff @(posedge clk_i) begin
    if (past_valid && rst_ni) begin
      cover (s_psel_i && s_penable_i && s_pready_o && s_pwrite_i && !s_pslverr_o);
      cover (s_psel_i && s_penable_i && s_pready_o && !s_pwrite_i && s_prdata_o == 32'h474D_0001);
      cover (state_q == S_REQ && !reg_gnt_i);
    end
  end
`endif

  /* verilator lint_off UNUSEDSIGNAL */
  logic unused;
  assign unused = ^{s_paddr_i, s_pprot_i};
  /* verilator lint_on UNUSEDSIGNAL */

endmodule
