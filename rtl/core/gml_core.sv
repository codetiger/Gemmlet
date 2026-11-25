// SPDX-FileCopyrightText: 2026 Harishankar Narayanan
// SPDX-License-Identifier: Apache-2.0 WITH SHL-2.1
//
// Gemmlet core: front end, MAC command queue, operand FIFOs, stream engine, MAC array, drain.
// Spec: docs/specification.md. Golden model: model/gemmlet/core.py.
//
// The core matches the cycle model cycle for cycle when the memory always grants and returns
// read data with a fixed latency (model mem_latency = SRAM latency + 1). The order of evaluation
// inside a cycle follows the model: memory responses land -> MAC unit -> memory port(s) -> front end,
// so later stages see the earlier stages' pops in the same cycle.
//
// Interfaces: spec 6.4 (host, via gml_regs) and 6.3 (memory: OBI-style, W = 2T bytes).

module gml_core #(
    parameter int T           = 8,     // tile: T x T, T*T multipliers (power of two, >= 4)
    parameter int BANKS       = 2,     // accumulator banks: 2 (default) or 1 (single-bank MCU build)
    parameter int FIFO_DEPTH  = 8,     // QA / QB depth in port words
    parameter int MACQ_DEPTH  = 4,     // MAC command queue
    parameter int SCMD_DEPTH  = 2,     // stream command queues
    parameter bit SHARED_PORT = 1'b0,  // drain writes share the read port
    parameter int PROG_BYTES  = 64,
    parameter int ACC_FORM    = gml_pkg::ACC_CPA,  // accumulator form (gml_mac_array, spec 10.2)
    parameter bit CLK_GATE    = 1'b1,  // clock gates on the wide register groups (gml_cg)
    parameter bit WR_ACK      = 1'b0,  // 1: a write completes at wr_done_i, not at its grant (AXI)
    parameter int WR_OUT_MAX  = 15,    // WR_ACK: most writes granted and not yet complete
    parameter int PANEL_BYTES = 0,     // A panel buffer (gml_stream, spec 10.9); 0 = none
    parameter int MAC_PIPE    = 2,     // MAC stages (gml_mac_array): 2, or 1 without the product register
    parameter bit PERF        = 1'b1,  // 1: five 32-bit performance counters; 0: tied to 0
    parameter int EPI_LANES   = 0,     // TFLite epilogue values requantized per cycle (MODE[9], gml_drain);
                                       // 0: no epilogue (MODE[9], MODE[10] reserved)
    localparam int W  = 2 * T,
    localparam int VB = W * 8
) (
    input  logic                    clk_i,
    input  logic                    rst_ni,
    // control
    input  logic                    start_i,     // ignored while busy or abort_i
    input  logic                    abort_i,
    input  logic [PROG_BYTES*8-1:0] prog_i,
    output logic                    clear_o,     // pulse on start or abort
    output logic                    busy_o,
    output logic                    pending_o,   // busy, or reads/writes/pipeline still draining
    output logic                    done_o,      // pulse when a run ends (normally or on error)
    output logic                    error_o,     // sticky until the next start
    output logic [3:0]              err_code_o,
    output logic [gml_pkg::NUM_CFG*32-1:0] cfg_o,       // configuration registers, CFG[0] in the low bits
    // performance counters (cleared at start)
    output logic [31:0]             perf_cycles_o,
    output logic [31:0]             perf_instret_o,
    output logic [31:0]             perf_beats_o,
    output logic [31:0]             perf_reads_o,
    output logic [31:0]             perf_writes_o,
    // read port
    output logic                    rd_req_o,
    output logic [31:0]             rd_addr_o,
    input  logic                    rd_gnt_i,
    input  logic                    rd_rvalid_i,
    input  logic [VB-1:0]           rd_rdata_i,
    // write port
    output logic                    wr_req_o,
    output logic [31:0]             wr_addr_o,
    output logic [W-1:0]            wr_be_o,
    output logic [VB-1:0]           wr_wdata_o,
    input  logic                    wr_gnt_i,
    input  logic                    wr_done_i,   // WR_ACK: one pulse per completed write, in order
`ifndef GML_NO_PORT_DEFAULTS
    input  logic                    test_en_i = 1'b0
`else
    input  logic                    test_en_i
`endif
);
  // ---------------------------------------------------------------- run control
  logic running_q, err_q;
  logic [3:0] err_code_q;
  logic clear, start;
  assign start   = start_i && !abort_i && !running_q;
  assign clear   = start || abort_i;
  assign clear_o = clear;

  // ---------------------------------------------------------------- front end
  logic          macq_push, scmd_a_push, scmd_b_push, macq_full, scmd_a_full, scmd_b_full;
  logic          queues_idle, scmd_idle, fe_stall;
  gml_pkg::mcmd_t macq_in;
  gml_pkg::scmd_t scmd_a_in, scmd_b_in;
  logic [31:0]   a_base, b_base, c_base, c_ld, cfg_m, cfg_n, cfg_k, mode, epi_base, epi_out;
  logic [15:0]   macq_tcol;
  logic          fence, retire, fe_err;
  logic [3:0]    fe_err_code;

  localparam bit EPI = EPI_LANES > 0;
`ifdef GML_FORMAL_EPI_LEMMA
  logic f_st_seen, f_epi_wait, f_stream_zero;
  logic [$clog2(2 * FIFO_DEPTH + gml_pkg::EPI_WORDS + 1)-1:0] f_ta, f_tb, f_te;
  logic [$clog2(FIFO_DEPTH + 1)-1:0] f_cred_a, f_cred_b;
`endif
  gml_frontend #(.T(T), .PROG_BYTES(PROG_BYTES), .CLK_GATE(CLK_GATE), .EPI(EPI)) u_fe (
      .clk_i, .rst_ni, .test_en_i, .start_i(clear), .cfg_clear_i(start), .run_i(running_q), .prog_i,
      .queues_idle_i(queues_idle),
      .macq_full_i(macq_full), .scmd_a_full_i(scmd_a_full), .scmd_b_full_i(scmd_b_full),
      .macq_push_o(macq_push), .macq_data_o(macq_in),
      .scmd_a_push_o(scmd_a_push), .scmd_a_data_o(scmd_a_in),
      .scmd_b_push_o(scmd_b_push), .scmd_b_data_o(scmd_b_in),
      .cfg_a_base_o(a_base), .cfg_b_base_o(b_base), .cfg_c_base_o(c_base), .cfg_c_ld_o(c_ld),
      .cfg_m_o(cfg_m), .cfg_n_o(cfg_n), .cfg_k_o(cfg_k), .cfg_mode_o(mode),
      .cfg_epi_base_o(epi_base), .cfg_epi_out_o(epi_out), .macq_tcol_o(macq_tcol),
      .fence_o(fence), .stall_o(fe_stall),
`ifdef GML_FORMAL_EPI_LEMMA
      .f_st_seen_o(f_st_seen),
`endif
      .retire_o(retire), .error_o(fe_err), .err_code_o(fe_err_code));

  assign cfg_o = {epi_out, epi_base, mode, cfg_n, cfg_m, cfg_k, c_ld, c_base, b_base, a_base};

  // ---------------------------------------------------------------- MAC command queue
  localparam int MCW = $clog2(MACQ_DEPTH + 1);
  gml_pkg::mcmd_t e0;
  /* verilator lint_off UNUSEDSIGNAL */
  gml_pkg::mcmd_t e1;                              // only kind and shape are used
  gml_pkg::mcmd_t n0, n1;                          // next cycle's e0, e1 (only kind and shape)
  /* verilator lint_on UNUSEDSIGNAL */
  logic [MCW-1:0] macq_cnt;
  logic [1:0]     macq_pop;

  gml_fifo #(.WIDTH(gml_pkg::MCMD_W), .DEPTH(MACQ_DEPTH), .CLK_GATE(CLK_GATE), .REG_HEADS(1'b1)) u_macq (
      .clk_i, .rst_ni, .clear_i(clear), .test_en_i,
      .push_i(macq_push), .data_i(macq_in), .pop_i(macq_pop),
      .head0_o(e0), .head1_o(e1), .next0_o(n0), .next1_o(n1), .count_o(macq_cnt));
  assign macq_full = (32'(macq_cnt) - 32'(macq_pop)) >= MACQ_DEPTH;

  // tile column of each command (used by SWAP_C: the epilogue parameters), pushed and popped with
  // the MAC command queue
  logic [15:0] e0_tcol;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [15:0] e1_tcol;
  logic [MCW-1:0] tcol_cnt;
  /* verilator lint_on UNUSEDSIGNAL */
  if (EPI) begin : g_tcol
    /* verilator lint_off PINCONNECTEMPTY */  // the next heads are for REG_HEADS users
    gml_fifo #(.WIDTH(16), .DEPTH(MACQ_DEPTH), .CLK_GATE(CLK_GATE)) u_macq_tcol (
        .clk_i, .rst_ni, .clear_i(clear), .test_en_i,
        .push_i(macq_push), .data_i(macq_tcol), .pop_i(macq_pop),
        .head0_o(e0_tcol), .next0_o(), .next1_o(), .head1_o(e1_tcol), .count_o(tcol_cnt));
    /* verilator lint_on PINCONNECTEMPTY */
  end else begin : g_no_tcol
    assign e0_tcol  = '0;
    assign e1_tcol  = '0;
    assign tcol_cnt = '0;
    /* verilator lint_off UNUSEDSIGNAL */
    logic unused_tcol;
    assign unused_tcol = ^macq_tcol;
    /* verilator lint_on UNUSEDSIGNAL */
  end

  // ---------------------------------------------------------------- operand FIFOs
  localparam int QCW = $clog2(FIFO_DEPTH + 1);
  logic          qa_push, qb_push;
  logic [VB-1:0] qa_data, qb_data, qa0, qa1, qb0, qb1;
  logic [QCW-1:0] qa_cnt, qb_cnt;
  logic [1:0]    qa_pop, qb_pop;

  /* verilator lint_off PINCONNECTEMPTY */  // the next heads are for REG_HEADS users
  gml_fifo #(.WIDTH(VB), .DEPTH(FIFO_DEPTH), .CLK_GATE(CLK_GATE)) u_qa (
      .clk_i, .rst_ni, .clear_i(clear), .test_en_i, .push_i(qa_push), .data_i(qa_data), .pop_i(qa_pop),
      .head0_o(qa0), .next0_o(), .next1_o(), .head1_o(qa1), .count_o(qa_cnt));
  /* verilator lint_on PINCONNECTEMPTY */
  /* verilator lint_off PINCONNECTEMPTY */  // the next heads are for REG_HEADS users
  gml_fifo #(.WIDTH(VB), .DEPTH(FIFO_DEPTH), .CLK_GATE(CLK_GATE)) u_qb (
      .clk_i, .rst_ni, .clear_i(clear), .test_en_i, .push_i(qb_push), .data_i(qb_data), .pop_i(qb_pop),
      .head0_o(qb0), .next0_o(), .next1_o(), .head1_o(qb1), .count_o(qb_cnt));
  /* verilator lint_on PINCONNECTEMPTY */

  // ---------------------------------------------------------------- MAC unit control
  // 4-bit B (MODE[11], spec 5.3): QB words hold two columns per byte, unpacked in front of the array
  // into the int8 layout (sign-extended with MODE[1]), which the array then extends as usual.
  // GML_FORMAL_NO_INT4 (formal only, gml_frontend): MODE[11] is reserved; b4 is then a constant, so
  // the half-word flag and the unpack fold away in the proofs that leave 4-bit B out.
`ifdef GML_FORMAL_NO_INT4
  localparam bit NO_INT4 = 1'b1;
`else
  localparam bit NO_INT4 = 1'b0;
`endif
`ifdef GML_FORMAL_NO_CHAIN
  localparam bit NO_CHAIN = 1'b1;
`else
  localparam bit NO_CHAIN = 1'b0;
`endif
  logic b4, qbh_q;
  assign b4 = !NO_INT4 && mode[gml_pkg::MODE_B_INT4];
  function automatic logic [VB-1:0] unpack4(input logic [VB/2-1:0] x, input logic sgn);
    for (int i = 0; i < VB / 8; i++) unpack4[8*i +: 8] = {{4{sgn & x[4*i+3]}}, x[4*i +: 4]};
  endfunction

  // Per cycle: finish beat 1 of the current VOUTER_MAC, or consume at most one ZERO_C/SWAP_C and
  // then start at most one VOUTER_MAC whose operands are all present (model: step_mac).
  logic          active_q;                        // bank being accumulated
  logic          b1_q, b1_rf_q, b1_cf_q, b1_bank_q;
  logic [VB-1:0] opa_q, opb_q;
  logic          drain_act, drain_act_next;

  logic               has0, has1, is_zero, is_swap, ctl0, swap_wait, zero_wait, mac_start;
  gml_pkg::mcmd_kind_e mc_kind;
  logic               mc_rf, mc_cf, mc_has, mac_ops_ok, e0_ctl, sh_rf, sh_cf, sh_rf_c, sh_cf_c;
  logic [1:0]         na, nb, nb_pop;
  logic               active_n;

  always_comb begin
    has0      = running_q && !clear && (32'(macq_cnt) >= 1);
    has1      = running_q && !clear && (32'(macq_cnt) >= 2);
    // ZERO_C clears both banks, so like SWAP_C it waits while a drain reads one
    is_zero   = !b1_q && has0 && e0.kind == gml_pkg::MC_ZERO && !drain_act;
    zero_wait = !b1_q && has0 && e0.kind == gml_pkg::MC_ZERO && drain_act;
    is_swap   = !b1_q && has0 && e0.kind == gml_pkg::MC_SWAP && !drain_act;
    swap_wait = !b1_q && has0 && e0.kind == gml_pkg::MC_SWAP && drain_act;
    ctl0      = is_zero || is_swap;
    mc_kind   = ctl0 ? e1.kind  : e0.kind;
    mc_rf     = ctl0 ? e1.rfull : e0.rfull;
    mc_cf     = ctl0 ? e1.cfull : e0.cfull;
    mc_has    = ctl0 ? has1 : has0;
    na        = mc_cf ? 2'd1 : 2'd2;              // A vectors: 2*d*r bytes / 2T
    // B vectors: 2*d*c bytes / 2T; with 4-bit B d*c bytes, so a full-row shape takes half a vector
    // (qbh_q: QB's head is half used; the next such instruction takes the rest and pops it), and a
    // half-row shape one vector, from the half-used head and the next one when qbh_q
    nb        = b4 ? ((!mc_rf && qbh_q) ? 2'd2 : 2'd1) : (mc_rf ? 2'd1 : 2'd2);
    nb_pop    = b4 ? 2'(!mc_rf || qbh_q) : nb;
    mac_ops_ok = 32'(qa_cnt) >= 32'(na) && 32'(qb_cnt) >= 32'(nb);
    mac_start  = !b1_q && !swap_wait && !(BANKS == 1 && (drain_act || is_swap))
              && mc_has && mc_kind == gml_pkg::MC_MAC && mac_ops_ok;
    macq_pop  = 2'(ctl0) + 2'(mac_start);
    qa_pop    = mac_start ? na : 2'd0;
    qb_pop    = mac_start ? nb_pop : 2'd0;
    active_n  = (BANKS == 2 && is_swap) ? !active_q : active_q;
    // Shape of a starting VOUTER_MAC for the operand select. It only matters when mac_start, and
    // then the MAC is e1 exactly when e0 is a control command, so the select needs only e0's
    // kind, not ctl0 (has0, b1_q, drain_act): this keeps ctl0 off the multiplier's input path.
    e0_ctl    = e0.kind != gml_pkg::MC_MAC;
    sh_rf_c   = e0_ctl ? e1.rfull : e0.rfull;
    sh_cf_c   = e0_ctl ? e1.cfull : e0.cfull;
  end
  // The same shape registered a cycle early from the queue's next heads, so the operand select
  // ahead of the multipliers starts from two flops instead of the heads' kind decode. The core
  // proof (GML_FORMAL_CORE) reads the combinational form; the regression checks the two equal in
  // every cycle (below).
`ifdef GML_FORMAL_CORE
  localparam bit SH_Q = 1'b0;
`else
  localparam bit SH_Q = 1'b1;
`endif
  logic sh_rf_q, sh_cf_q, sh_rf_d, sh_cf_d;
  assign sh_rf_d = (n0.kind != gml_pkg::MC_MAC) ? n1.rfull : n0.rfull;
  assign sh_cf_d = (n0.kind != gml_pkg::MC_MAC) ? n1.cfull : n0.cfull;
  always_ff @(posedge clk_i) begin
    sh_rf_q <= sh_rf_d;
    sh_cf_q <= sh_cf_d;
  end
  assign sh_rf = SH_Q ? sh_rf_q : sh_rf_c;
  assign sh_cf = SH_Q ? sh_cf_q : sh_cf_c;
  // The beat's shape (beat 1: the running MAC's, else beat 0's) registered the same way, so the
  // array's operand select does not start at b1_q's mux: next cycle b1_q is mac_start (clear and
  // reset keep mac_start 0), with b1_*_q = mc_* when it is set.
  logic bt_rf_q, bt_cf_q, bt_rf_c, bt_cf_c;
  assign bt_rf_c = b1_q ? b1_rf_q : sh_rf;
  assign bt_cf_c = b1_q ? b1_cf_q : sh_cf;
  always_ff @(posedge clk_i) begin
    bt_rf_q <= mac_start ? mc_rf : sh_rf_d;
    bt_cf_q <= mac_start ? mc_cf : sh_cf_d;
  end
`ifndef SYNTHESIS
`ifndef FORMAL
  logic sh_chk_q;                                 // a clock edge out of reset has loaded them
  always_ff @(posedge clk_i or negedge rst_ni) sh_chk_q <= rst_ni;
  always_ff @(posedge clk_i)
    if (sh_chk_q) assert (sh_rf_q == sh_rf_c && sh_cf_q == sh_cf_c)
      else $error("registered shape select differs from the MAC queue heads");
  always_ff @(posedge clk_i)
    if (sh_chk_q) assert (bt_rf_q == bt_rf_c && bt_cf_q == bt_cf_c)
      else $error("registered beat shape differs from b1_q's select");
`endif
`endif

  logic beat, beat_rf, beat_cf, beat_bank;
  logic [VB-1:0] beat_a, beat_b;
  assign beat      = (b1_q || mac_start) && running_q && !clear;
  assign beat_rf   = SH_Q ? bt_rf_q : bt_rf_c;
  assign beat_cf   = SH_Q ? bt_cf_q : bt_cf_c;
  assign beat_bank = b1_q ? b1_bank_q : active_n;
  // 4-bit B: beat 0 unpacks the head's unused half (b4_s); beat 1 the quarter after it (full-row
  // shapes) or the next half: the head's upper one, or with qbh_q the next word's lower one
  logic [VB/2-1:0] b4_s, b4_s1;
  logic [VB-1:0]   b0_b;
  assign b4_s      = qbh_q ? qb0[VB-1 : VB/2] : qb0[VB/2-1 : 0];
  assign b4_s1     = sh_rf ? {{(VB/4){1'b0}}, b4_s[VB/2-1 : VB/4]} : (qbh_q ? qb1[VB/2-1 : 0] : qb0[VB-1 : VB/2]);
  assign b0_b      = b4 ? unpack4(b4_s, mode[gml_pkg::MODE_B_SIGNED]) : qb0;
  // At T >= 16, replicate b1_q across T/2 flip-flops per operand bus (32 mux bits per flop instead
  // of 2*VB = 512) to eliminate the fanout buffer tree ahead of the multipliers.
  localparam int B1_REP = (SH_Q && T >= 16) ? (T / 2) : 1;
  if (B1_REP == 1) begin : g_b1_mux1
    assign beat_a  = b1_q ? opa_q : qa0;
    assign beat_b  = b1_q ? opb_q : b0_b;
  end else begin : g_b1_mux_rep
    localparam int B1_SW = VB / B1_REP;
    (* keep = 1 *) logic [B1_REP-1:0] b1_amux_q, b1_bmux_q;
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        b1_amux_q <= '0;
        b1_bmux_q <= '0;
      end else if (clear) begin
        b1_amux_q <= '0;
        b1_bmux_q <= '0;
      end else begin
        b1_amux_q <= {B1_REP{mac_start}};
        b1_bmux_q <= {B1_REP{mac_start}};
      end
    end
    for (genvar s = 0; s < B1_REP; s++) begin : g_s
      assign beat_a[s*B1_SW +: B1_SW] = b1_amux_q[s] ? opa_q[s*B1_SW +: B1_SW] : qa0[s*B1_SW +: B1_SW];
      assign beat_b[s*B1_SW +: B1_SW] = b1_bmux_q[s] ? opb_q[s*B1_SW +: B1_SW] : b0_b[s*B1_SW +: B1_SW];
    end
`ifndef SYNTHESIS
`ifndef FORMAL
    always_ff @(posedge clk_i)
      if (sh_chk_q) assert (b1_amux_q == {B1_REP{b1_q}} && b1_bmux_q == {B1_REP{b1_q}})
        else $error("replicated b1 mux select differs from b1_q");
`endif
`endif
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      active_q <= 1'b0; b1_q <= 1'b0; b1_rf_q <= 1'b0; b1_cf_q <= 1'b0; b1_bank_q <= 1'b0; qbh_q <= 1'b0;
    end else if (clear) begin
      active_q <= 1'b0; b1_q <= 1'b0; qbh_q <= 1'b0;
    end else begin
      active_q <= active_n;
      b1_q     <= mac_start;
      if (mac_start && b4 && mc_rf) qbh_q <= !qbh_q;
      if (mac_start) begin
        b1_rf_q   <= mc_rf;
        b1_cf_q   <= mc_cf;
        b1_bank_q <= active_n;
      end
    end
  end

  // beat-1 operands: pre-select the second beat's VB-bit slice when a VOUTER_MAC starts. The
  // upper halves feed only the quadrants of a half-width (A) or half-height (B) shape
  // (gml_mac_array g_sel*), so a full-width or full-height beat leaves them unclocked: the stale
  // value is never selected.
  logic gclk_op, gclk_opa_hi, gclk_opb_hi, opa_hi_en, opb_hi_en;
  logic [VB-1:0] opb_n;
  logic [VB/2-1:0] opa_lo_q, opa_hi_q, opb_lo_q, opb_hi_q;
  assign opa_q     = {opa_hi_q, opa_lo_q};
  assign opb_q     = {opb_hi_q, opb_lo_q};
  assign opa_hi_en = mac_start && !sh_cf;
  assign opb_hi_en = mac_start && !sh_rf;
  assign opb_n     = b4 ? unpack4(b4_s1, mode[gml_pkg::MODE_B_SIGNED])
                        : {qb1[VB-1 : VB/2], sh_rf ? qb0[VB-1 : VB/2] : qb1[VB/2-1 : 0]};
  gml_cg #(.EN(CLK_GATE)) u_cg_op (.clk_i, .en_i(mac_start), .test_en_i, .gclk_o(gclk_op));
  gml_cg #(.EN(CLK_GATE)) u_cg_opa_hi (.clk_i, .en_i(opa_hi_en), .test_en_i, .gclk_o(gclk_opa_hi));
  gml_cg #(.EN(CLK_GATE)) u_cg_opb_hi (.clk_i, .en_i(opb_hi_en), .test_en_i, .gclk_o(gclk_opb_hi));
  always_ff @(posedge gclk_op) begin
    if (mac_start || CLK_GATE) begin
      opa_lo_q <= sh_cf ? qa0[VB-1 : VB/2] : qa1[VB/2-1 : 0];
      opb_lo_q <= opb_n[VB/2-1 : 0];
    end
  end
  always_ff @(posedge gclk_opa_hi) begin
    if (opa_hi_en || CLK_GATE) opa_hi_q <= qa1[VB-1 : VB/2];
  end
  always_ff @(posedge gclk_opb_hi) begin
    if (opb_hi_en || CLK_GATE) opb_hi_q <= opb_n[VB-1 : VB/2];
  end

  // ---------------------------------------------------------------- MAC array
  logic             prod_valid, prod_bank, clear_bank, clear_bank_sel, rd_bank, rd_chain, rd_rfull;
  logic [$clog2(T)-1:0] rd_row;
  logic [$clog2(T)-2:0] rd_cw;
  logic [T*32-1:0]   rd_val, rd_sum, rd_car;
  logic [2*T*32-1:0] rd_cval, rd_csum, rd_ccar;

  gml_mac_array #(.T(T), .BANKS(BANKS), .ACC_FORM(ACC_FORM), .CLK_GATE(CLK_GATE), .MAC_PIPE(MAC_PIPE)) u_array (
      .clk_i, .rst_ni, .test_en_i,
      .beat_i(beat), .rfull_i(beat_rf), .cfull_i(beat_cf),
      .bank_i(beat_bank), .a_i(beat_a), .b_i(beat_b),
      .a_signed_i(mode[gml_pkg::MODE_A_SIGNED]), .b_signed_i(mode[gml_pkg::MODE_B_SIGNED]),
      .clear_all_i(is_zero || clear), .clear_bank_i(clear_bank), .clear_bank_sel_i(clear_bank_sel),
      .rd_bank_i(rd_bank), .rd_row_i(rd_row), .rd_val_o(rd_val), .rd_sum_o(rd_sum), .rd_car_o(rd_car),
      .rd_chain_i(rd_chain), .rd_rfull_i(rd_rfull), .rd_cw_i(rd_cw),
      .rd_cval_o(rd_cval), .rd_csum_o(rd_csum), .rd_ccar_o(rd_ccar),
      .prod_valid_o(prod_valid), .prod_bank_o(prod_bank));

  // ---------------------------------------------------------------- epilogue parameters (MODE[9])
  // A drain on a tile whose column's parameters are not loaded fetches that column's EPI_WORDS
  // port words from EPI_BASE + col * EPI_WORDS * W through the read port (gml_stream: ahead of A/B
  // reads). The request is registered, so the first read can go out next cycle. Model:
  // start_drain, _issue_read("E"), _epi_arrive.
  localparam int EW = $clog2(gml_pkg::EPI_WORDS + 1);
  logic          epi_mode, epi_start, epi_fire, epi_rvalid, par_v_q;
  logic [15:0]   par_col_q, fetch_col_q;
  logic [EW-1:0] fetch_left_q, fetch_got_q;
  logic [31:0]   fetch_addr_q, epi_col_addr;
  logic [gml_pkg::EPI_WORDS-1:0][VB-1:0] par_q;
  assign epi_mode  = EPI && mode[gml_pkg::MODE_EPI];
  assign epi_start = is_swap && epi_mode && !(par_v_q && par_col_q == e0_tcol);
  // col * EPI_WORDS * W = col * 5W = (col << log2(4W)) + (col << log2(W))
  assign epi_col_addr = epi_base + ({16'b0, e0_tcol} << ($clog2(VB / 8) + 2)) + ({16'b0, e0_tcol} << $clog2(VB / 8));
`ifdef GML_FORMAL_CORE
  // The core proof always builds the epilogue (gml_core_env: EPI_LANES = T / 2), so it reads the
  // fetch state as one flat process: the generate form below is the same logic, but PDR on the
  // split task took 3.3x as long with it (412 s -> 1,379 s), past CI's limit.
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      par_v_q <= 1'b0; par_col_q <= '0; fetch_col_q <= '0; fetch_left_q <= '0; fetch_got_q <= '0;
      fetch_addr_q <= '0;
    end else if (clear) begin
      par_v_q <= 1'b0; fetch_left_q <= '0; fetch_got_q <= '0;
    end else begin
      if (epi_start) begin
        par_v_q      <= 1'b0;
        fetch_col_q  <= e0_tcol;
        fetch_addr_q <= epi_col_addr;
        fetch_left_q <= EW'(gml_pkg::EPI_WORDS);
        fetch_got_q  <= '0;
      end else if (epi_fire) begin
        fetch_addr_q <= fetch_addr_q + 32'(VB / 8);
        fetch_left_q <= fetch_left_q - EW'(1);
      end
      if (epi_rvalid) begin
        fetch_got_q <= fetch_got_q + EW'(1);
        if (32'(fetch_got_q) == gml_pkg::EPI_WORDS - 1) begin
          par_v_q   <= 1'b1;
          par_col_q <= fetch_col_q;
        end
      end
    end
  end
`else
  if (EPI) begin : g_fetch
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        par_v_q <= 1'b0; par_col_q <= '0; fetch_col_q <= '0; fetch_left_q <= '0; fetch_got_q <= '0;
        fetch_addr_q <= '0;
      end else if (clear) begin
        par_v_q <= 1'b0; fetch_left_q <= '0; fetch_got_q <= '0;
      end else begin
        if (epi_start) begin
          par_v_q      <= 1'b0;
          fetch_col_q  <= e0_tcol;
          fetch_addr_q <= epi_col_addr;
          fetch_left_q <= EW'(gml_pkg::EPI_WORDS);
          fetch_got_q  <= '0;
        end else if (epi_fire) begin
          fetch_addr_q <= fetch_addr_q + 32'(VB / 8);
          fetch_left_q <= fetch_left_q - EW'(1);
        end
        if (epi_rvalid) begin
          fetch_got_q <= fetch_got_q + EW'(1);
          if (32'(fetch_got_q) == gml_pkg::EPI_WORDS - 1) begin
            par_v_q   <= 1'b1;
            par_col_q <= fetch_col_q;
          end
        end
      end
    end
  end else begin : g_no_fetch                // no epilogue: the fetch state is constant
    assign par_v_q      = 1'b0;
    assign par_col_q    = '0;
    assign fetch_col_q  = '0;
    assign fetch_left_q = '0;
    assign fetch_got_q  = '0;
    assign fetch_addr_q = '0;
    /* verilator lint_off UNUSEDSIGNAL */
    logic unused_fetch;
    assign unused_fetch = ^{epi_fire, epi_rvalid, fetch_col_q, fetch_got_q, epi_col_addr};
    /* verilator lint_on UNUSEDSIGNAL */
  end
`endif
  for (genvar i = 0; i < gml_pkg::EPI_WORDS; i++) begin : g_par
    if (EPI) begin : g_w
      logic          we, gclk;
      logic [VB-1:0] q;
      assign we = epi_rvalid && 32'(fetch_got_q) == i;
      gml_cg #(.EN(CLK_GATE)) u_cg (.clk_i, .en_i(we), .test_en_i, .gclk_o(gclk));
      always_ff @(posedge gclk) begin
        if (we || CLK_GATE) q <= rd_rdata_i;
      end
      assign par_q[i] = q;
    end else begin : g_none                    // no epilogue: no parameter table
      assign par_q[i] = '0;
    end
  end
  logic [gml_pkg::EPI_WORDS*VB-1:0] par_flat;
  assign par_flat = par_q;
  /* verilator lint_off UNUSEDSIGNAL */
  logic unused_par;
  assign unused_par = ^{par_flat[gml_pkg::EPI_WORDS*VB-1 : T*72], epi_out[31:24]};
  /* verilator lint_on UNUSEDSIGNAL */

  // ---------------------------------------------------------------- drain
  logic wr_pending, wr_fire, drain_align_err;
  gml_drain #(.T(T), .CLK_GATE(CLK_GATE), .EPI_LANES(EPI_LANES)) u_drain (
      .clk_i, .rst_ni, .clear_i(clear), .test_en_i,
      .start_i(is_swap), .start_bank_i(active_q), .c_addr_i(e0.c_addr),
      .rows_i(e0.rows), .cols_i(e0.cols), .c_ld_i(c_ld),
      .c_base_err_i(c_base[$clog2(T):0] != '0),
      .out_int8_i(mode[gml_pkg::MODE_OUT_INT8]),
      .out_shift_i(mode[gml_pkg::MODE_SHIFT_LSB +: 5]),
      .chain_i(!NO_CHAIN && mode[gml_pkg::MODE_CHAIN_C]),
      .epi_i(epi_mode), .single_i(mode[gml_pkg::MODE_ROUND1]), .par_valid_i(par_v_q && !epi_start),   // a starting fetch invalidates them now
      .par_bias_i(par_flat[0 +: T*32]), .par_m0_i(par_flat[T*32 +: T*32]), .par_shift_i(par_flat[T*64 +: T*8]),
      .epi_out_i(epi_out[23:0]),
      .prod_valid_i(prod_valid), .prod_bank_i(prod_bank),
      .rd_bank_o(rd_bank), .rd_row_o(rd_row), .rd_val_i(rd_val), .rd_sum_i(rd_sum), .rd_car_i(rd_car),
      .rd_chain_o(rd_chain), .rd_rfull_o(rd_rfull), .rd_cw_o(rd_cw),
      .rd_cval_i(rd_cval), .rd_csum_i(rd_csum), .rd_ccar_i(rd_ccar),
      .wr_valid_o(wr_pending), .wr_addr_o(wr_addr_o), .wr_be_o(wr_be_o), .wr_data_o(wr_wdata_o),
      .wr_fire_i(wr_fire),
      .clear_bank_o(clear_bank), .clear_bank_sel_o(clear_bank_sel),
`ifdef GML_FORMAL_EPI_LEMMA
      .f_epi_wait_o(f_epi_wait),
`endif
      .active_o(drain_act), .active_next_o(drain_act_next), .align_err_o(drain_align_err));

  // ---------------------------------------------------------------- write completion
  // With WR_ACK, a granted write stays outstanding until its wr_done_i pulse (same cycle or
  // later). FENCE waits for none outstanding, and no new write is requested while WR_OUT_MAX
  // are; a request already waiting for gnt is held (OBI). Not cleared by START / ABORT: writes
  // in flight still complete. Model: wr_ack, wr_resp_latency, wr_out_max.
  localparam int OW = $clog2(WR_OUT_MAX + 2);
  logic [OW-1:0] wr_out_q, wr_out_n;
  logic          wr_hold_q, wr_room, wr_pending_room;
  assign wr_room         = !WR_ACK || wr_hold_q || 32'(wr_out_q) < WR_OUT_MAX;
  assign wr_pending_room = wr_pending && wr_room;
  assign wr_out_n        = WR_ACK ? wr_out_q + OW'(wr_fire) - OW'(wr_done_i) : '0;
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      wr_out_q <= '0; wr_hold_q <= 1'b0;
    end else begin
      wr_out_q  <= wr_out_n;
      wr_hold_q <= wr_req_o && !wr_gnt_i;
    end
  end

  // ---------------------------------------------------------------- stream engine + ports
  // MODE[8] (column walk, spec 6.1): the panel buffer keeps B, so B goes through gml_stream's A side
  // (the buffered one) and A through its B side. MODE changes only while everything is idle (CFG
  // waits for that), so the crossover never switches with work in flight. Without a panel buffer
  // both data sides are the read data, and only the push / command / pop routing remains.
  logic          wc;
  logic          st_a_push, st_b_push, st_a_full, st_b_full, st_qa_push, st_qb_push;
  gml_pkg::scmd_t st_a_in, st_b_in;
  logic [1:0]    st_qa_npop, st_qb_npop;
  logic [VB-1:0] st_q_data, st_qa_data;
  assign wc          = mode[gml_pkg::MODE_WALK_COLS];
  assign st_a_push   = wc ? scmd_b_push : scmd_a_push;
  assign st_a_in     = wc ? scmd_b_in   : scmd_a_in;
  assign st_b_push   = wc ? scmd_a_push : scmd_b_push;
  assign st_b_in     = wc ? scmd_a_in   : scmd_b_in;
  assign scmd_a_full = wc ? st_b_full   : st_a_full;
  assign scmd_b_full = wc ? st_a_full   : st_b_full;
  assign st_qa_npop  = wc ? nb_pop      : na;
  assign st_qb_npop  = wc ? na          : nb_pop;
  assign qa_push     = wc ? st_qb_push  : st_qa_push;
  assign qa_data     = wc ? st_q_data   : st_qa_data;
  assign qb_push     = wc ? st_qa_push  : st_qb_push;
  assign qb_data     = wc ? st_qa_data  : st_q_data;

  logic stream_idle, stream_pending, drop_busy, stream_align_err, rd_fire, wr_req;
  logic st_busy_a, st_busy_b, st_quiet;
  gml_stream #(.T(T), .FIFO_DEPTH(FIFO_DEPTH), .SCMD_DEPTH(SCMD_DEPTH), .SHARED_PORT(SHARED_PORT),
              .CLK_GATE(CLK_GATE), .EPI(EPI), .PANEL_BYTES(PANEL_BYTES)) u_stream (
      .clk_i, .rst_ni, .clear_i(clear), .test_en_i, .run_i(running_q), .swap_i(wc),
      .epi_req_i(fetch_left_q != '0), .epi_addr_i(fetch_addr_q), .epi_fire_o(epi_fire), .epi_rvalid_o(epi_rvalid),
      .scmd_a_push_i(st_a_push), .scmd_a_i(st_a_in),
      .scmd_b_push_i(st_b_push), .scmd_b_i(st_b_in),
      .scmd_a_full_o(st_a_full), .scmd_b_full_o(st_b_full),
      .pop_i(mac_start), .qa_npop_i(st_qa_npop), .qb_npop_i(st_qb_npop),
      .wr_pending_i(wr_pending_room), .swap_wait_i(swap_wait || zero_wait), .wr_gnt_i, .wr_req_o(wr_req), .wr_fire_o(wr_fire),
      .rd_req_o, .rd_addr_o, .rd_gnt_i, .rd_rvalid_i, .rd_rdata_i, .rd_fire_o(rd_fire),
      .qa_push_o(st_qa_push), .qb_push_o(st_qb_push), .q_data_o(st_q_data), .qa_data_o(st_qa_data),
      .idle_o(stream_idle), .busy_a_o(st_busy_a), .busy_b_o(st_busy_b), .quiet_o(st_quiet),
      .scmd_idle_o(scmd_idle),
      .pending_o(stream_pending), .drop_busy_o(drop_busy),
`ifdef GML_FORMAL_EPI_LEMMA
      .f_ta_o(f_ta), .f_tb_o(f_tb), .f_te_o(f_te),
      .f_cred_a_o(f_cred_a), .f_cred_b_o(f_cred_b), .f_stream_zero_o(f_stream_zero),
`endif
      .align_err_o(stream_align_err));

  assign wr_req_o = wr_req;
  assign queues_idle = (32'(macq_cnt) - 32'(macq_pop) == 0) && !mac_start && scmd_idle;

  // ---------------------------------------------------------------- halt and errors
  // FENCE completes when, after this cycle's MAC and port activity, nothing is queued, streaming,
  // in flight, mid-instruction or draining (model: all_idle, evaluated in the front-end stage).
  logic mac_done, idle, halt, err_now;
  logic [3:0] err_now_code;
  assign mac_done = (32'(macq_cnt) - 32'(macq_pop) == 0) && !mac_start && !drain_act_next
                 && (wr_out_n == '0);
  assign idle     = mac_done && stream_idle && (qa_cnt == '0) && (qb_cnt == '0);
  assign halt     = running_q && fence && idle;
  // No operand can arrive by itself any more: no reads or replays in flight, and each stream idle
  // or blocked on its full FIFO (only a MAC pop frees it). With the front end stopped behind a MAC
  // that cannot start, that is a deadlock: ERR_OPERAND (model: stream_stuck / starved).
  logic qa_busy, qb_busy, stuck;
  assign qa_busy = wc ? st_busy_b : st_busy_a;
  assign qb_busy = wc ? st_busy_a : st_busy_b;
  assign stuck   = st_quiet && (!qa_busy || 32'(qa_cnt) == FIFO_DEPTH) && (!qb_busy || 32'(qb_cnt) == FIFO_DEPTH);

  always_comb begin
    err_now      = 1'b0;
    err_now_code = gml_pkg::ERR_NONE;
    if (running_q) begin
      if (fe_err) begin
        err_now = 1'b1; err_now_code = fe_err_code;
      end else if (drain_align_err || stream_align_err || (epi_start && epi_base[$clog2(T):0] != '0)) begin
        err_now = 1'b1; err_now_code = gml_pkg::ERR_ALIGN;
      end else if (fence && mac_done && !drop_busy && (!stream_idle || qa_cnt != '0 || qb_cnt != '0)) begin
        err_now = 1'b1; err_now_code = gml_pkg::ERR_OPERAND;
`ifdef GML_FORMAL_NO_DEADLOCK
      end else if ((fence || fe_stall) && stream_idle && !b1_q && !mac_start && !drain_act_next
                   && (wr_out_n == '0) && mc_has && (mc_kind == gml_pkg::MC_MAC) && !mac_ops_ok) begin
        // narrowed deadlock rule (formal only, see gml_frontend): every stream idle, at FENCE or a full MAC queue
`else
      end else if (stuck && !b1_q && !mac_start && !drain_act_next && (wr_out_n == '0)
                   && (mc_has ? ((fence || fe_stall) && mc_kind == gml_pkg::MC_MAC && !mac_ops_ok) : fe_stall)) begin
`endif
        // deadlock: the front end stopped (at FENCE, an empty MAC queue is the halt or leftover
        // case above), the MAC queue empty or its head a VOUTER_MAC without operands, and no
        // operand can arrive (model: starved)
        err_now = 1'b1; err_now_code = gml_pkg::ERR_OPERAND;
      end
    end
  end

  logic done_q;
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      running_q <= 1'b0; err_q <= 1'b0; err_code_q <= '0; done_q <= 1'b0;
    end else begin
      done_q <= 1'b0;
      if (start) begin
        running_q <= 1'b1; err_q <= 1'b0; err_code_q <= '0;
      end else if (abort_i) begin
        running_q <= 1'b0;
      end else if (running_q && (halt || err_now)) begin
        running_q <= 1'b0;
        done_q    <= 1'b1;
        if (err_now) begin
          err_q <= 1'b1; err_code_q <= err_now_code;
        end
      end
    end
  end

  assign busy_o     = running_q;
  assign pending_o  = running_q || stream_pending || prod_valid || (wr_out_q != '0);
  assign done_o     = done_q;
  assign error_o    = err_q;
  assign err_code_o = err_code_q;

  // ---------------------------------------------------------------- performance counters
  logic [31:0] pc_cyc_q, pc_ret_q, pc_beat_q, pc_rd_q, pc_wr_q;
  if (PERF) begin : g_perf
    logic gclk_perf;
    gml_cg #(.EN(CLK_GATE)) u_cg_perf (.clk_i, .en_i(start || running_q), .test_en_i, .gclk_o(gclk_perf));
    always_ff @(posedge gclk_perf or negedge rst_ni) begin
      if (!rst_ni) begin
        pc_cyc_q <= '0; pc_ret_q <= '0; pc_beat_q <= '0; pc_rd_q <= '0; pc_wr_q <= '0;
      end else if (start) begin
        pc_cyc_q <= '0; pc_ret_q <= '0; pc_beat_q <= '0; pc_rd_q <= '0; pc_wr_q <= '0;
      end else if (running_q || CLK_GATE) begin
        // the event selects a register's own increment, so a late event (retire comes from the
        // decode) drives a load enable instead of an adder's carry-in
        pc_cyc_q <= pc_cyc_q + 32'd1;
        if (retire)  pc_ret_q  <= pc_ret_q  + 32'd1;
        if (beat)    pc_beat_q <= pc_beat_q + 32'd1;
        if (rd_fire) pc_rd_q   <= pc_rd_q   + 32'd1;
        if (wr_fire) pc_wr_q   <= pc_wr_q   + 32'd1;
      end
    end
  end else begin : g_no_perf
    assign pc_cyc_q  = '0;
    assign pc_ret_q  = '0;
    assign pc_beat_q = '0;
    assign pc_rd_q   = '0;
    assign pc_wr_q   = '0;
    /* verilator lint_off UNUSEDSIGNAL */
    logic unused_perf;
    assign unused_perf = ^{retire, rd_fire};
    /* verilator lint_on UNUSEDSIGNAL */
  end
  assign perf_cycles_o  = pc_cyc_q;
  assign perf_instret_o = pc_ret_q;
  assign perf_beats_o   = pc_beat_q;
  assign perf_reads_o   = pc_rd_q;
  assign perf_writes_o  = pc_wr_q;

`ifndef SYNTHESIS
  // ---------------------------------------------------------------- simulation checks
  always_comb begin
    if (rst_ni && running_q) begin
      // an accumulate never targets the bank being drained
      assert (!(prod_valid && drain_act && prod_bank == rd_bank))
        else $error("accumulate into draining bank");
      // FENCE leaves no operands behind (model: assert in step_front)
      if (halt) assert (qa_cnt == 0 && qb_cnt == 0) else $error("operands left in FIFOs at FENCE");
      // ZERO_C only while nothing drains (model: assert in step_mac)
      if (is_zero) assert (!drain_act) else $error("ZERO_C during a drain");
    end
  end
  // write responses, checked at the clock edge (inputs may change between edges)
  /* verilator lint_off SYNCASYNCNET */
  logic sim_past_rst_q;
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) sim_past_rst_q <= 1'b0;
    else         sim_past_rst_q <= 1'b1;
  end
  always_ff @(posedge clk_i) begin
    if (rst_ni && sim_past_rst_q && WR_ACK) begin
      assert (!(wr_done_i && 32'(wr_out_q) + 32'(wr_fire) == 0)) else $error("wr_done without a write");
      assert (32'(wr_out_n) <= WR_OUT_MAX) else $error("more than WR_OUT_MAX writes outstanding");
    end
    if (rst_ni && sim_past_rst_q && !WR_ACK) begin
      assert (!wr_done_i) else $error("wr_done without WR_ACK");
    end
  end
  /* verilator lint_on SYNCASYNCNET */
`endif

`ifdef FORMAL
  // ---------------------------------------------------------------- formal (verif/formal/gml_core.sby)
  // For any program: an accumulate never targets the bank being drained.
  always_comb begin
    if (rst_ni && running_q) assert (!(prod_valid && drain_act && prod_bank == rd_bank));
  end
  // A request dropped at START / ABORT is followed by a cycle without requests, so an adapter
  // that must finish a dropped transaction (gml_axi_mem) can tell it from a new one.
  logic past_clear_q = 1'b0;
  always_ff @(posedge clk_i) past_clear_q <= rst_ni && clear;
  always_comb begin
    if (rst_ni && past_clear_q) assert (!rd_req_o && !wr_req_o);
  end
`ifdef GML_FORMAL_EPI_LEMMA
  always_comb begin
    if (rst_ni) begin
      assert (tcol_cnt == macq_cnt);
      assert ((wc ? 32'(qb_cnt) : 32'(qa_cnt)) + 32'(f_ta) == 32'(f_cred_a));
      assert ((wc ? 32'(qa_cnt) : 32'(qb_cnt)) + 32'(f_tb) == 32'(f_cred_b));
      if (!f_st_seen) assert (f_stream_zero && qa_cnt == '0 && qb_cnt == '0);
      if (fetch_left_q != '0 || f_te != '0) begin
        assert (!par_v_q && (32'(fetch_left_q) + 32'(f_te) + 32'(fetch_got_q) == gml_pkg::EPI_WORDS)
                && f_epi_wait);
      end else begin
        assert ((!par_v_q && fetch_got_q == '0) || (par_v_q && 32'(fetch_got_q) == gml_pkg::EPI_WORDS));
      end
    end
  end
`endif
`endif

endmodule
