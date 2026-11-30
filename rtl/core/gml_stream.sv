// SPDX-FileCopyrightText: 2026 Harishankar Narayanan
// SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
//
// Stream engine and memory-port arbitration (spec 5.1, 5.2, 6.3).
// Model: GemmletCore._read_candidate / _issue_read / step_port (model/gemmlet/core.py).
//
// Two panel walkers (A, B) share one read port, alternating round-robin. A read is issued only
// when the destination FIFO has room for it after everything already in flight ("credits"),
// so read responses never need backpressure. Responses return in order; a tag FIFO records
// which operand FIFO each one belongs to.
//
// clear (START / ABORT) can arrive with reads in flight. The memory still answers them, so the
// number outstanding is kept in drop_q: those responses are discarded, and no new read is issued
// until they are all back (found by the core-level formal check, verif/formal/gml_core.sby).
//
// OBI request stability: a request that is not granted is held unchanged until it is.
// Separate ports (spec 6.3): reads come from a request register. A read is issued (the walk,
// its credit and the round-robin order advance) in one cycle and is on the port from the next,
// from flops (rd_req_o, rd_addr_o), so no core logic reaches the read port in the same cycle; a
// new read is issued only in a cycle where the register is empty or granted, and panel loads do
// not wait for it. Shared port: the read or write is decided in its port cycle; a held read keeps
// its stream (no re-arbitration, no panel loads), and a held read or write keeps the port.
// clear (START / ABORT) drops an ungranted request, and an error stop (run_i low) withdraws it.
//
// Panel buffer (PANEL_BYTES > 0, spec 10.9; model: panel_bytes, step_panel): an A panel of at
// most PANEL_BYTES is written into the buffer as its reads return ("fill"); a later STREAM_A
// with the same address and length is replayed from it ("hit"), one vector per cycle without
// the memory port, through a registered read (two cycles to QA, model panel_latency). QA takes
// vectors in order: a replay waits until no A read is in flight, and an A read until no
// replayed vector is.

module gml_stream #(
    parameter int T           = 8,
    parameter int K_DEPTH     = 1,
    parameter int FIFO_DEPTH  = 8,
    parameter int SCMD_DEPTH  = 2,
    parameter bit SHARED_PORT = 1'b0,
    parameter bit CLK_GATE    = 1'b1,
    parameter bit EPI         = 1'b1,     // the epilogue is built: parameter reads (epi_*) exist
    parameter bit LOAD_C      = 1'b1,     // LOAD_C int32 tile reads (ldc_*) exist
    parameter int PANEL_BYTES = 0,     // A panel buffer; 0 = none (a multiple of 2T*K_DEPTH)
    parameter bit [4:0] FORMAL_CUT = 5'b0,  // formal only (gml_core): with FCUT_EPI MODE[9] is reserved, so no
                                            // parameter read is issued and the in-flight bound is the A/B one
                                            // (a smaller tag FIFO keeps those core proofs tractable)
    localparam int W   = 2 * T * K_DEPTH,
    localparam int VB  = W * 8,
    localparam int L2W = $clog2(W),
    // panel length in port words: ERR_CFG_VAL bounds K so that Kp < 2^(32 - log2 T), and a panel
    // is at most Kp / (2 * K_DEPTH) words, so the length needs 31 - log2 T - log2 K_DEPTH bits
    localparam int VW  = 31 - $clog2(T) - $clog2(K_DEPTH),
    localparam int CRW = $clog2(FIFO_DEPTH + 1),
    // reads in flight: A/B are capped by the FIFO credits (2 x FIFO_DEPTH); epilogue parameter
    // reads come on top (EPI_WORDS), and LOAD_C reads are capped at FIFO_DEPTH in flight.
    localparam int EPI_INF = (EPI && !FORMAL_CUT[gml_pkg::FCUT_EPI]) ? gml_pkg::EPI_WORDS : 0,
    localparam int LDC_INF = LOAD_C ? FIFO_DEPTH : 0,
    localparam int MAXINF  = 2 * FIFO_DEPTH + EPI_INF + LDC_INF,
    localparam int IFW = $clog2(MAXINF + 1),
    localparam bit PB  = PANEL_BYTES > 0,
    localparam int PV  = PB ? PANEL_BYTES / W : 1,     // buffer entries (W-byte vectors)
    localparam int PIW = $clog2(PV + 1),
    localparam int PAW = (PV > 1) ? $clog2(PV) : 1
) (
    input  logic          clk_i,
    input  logic          rst_ni,
    input  logic          clear_i,
    input  logic          run_i,           // 0: no new requests (stopped by an error until START)
    // MODE[8] (column walk): gml_core feeds B on this module's A side (the buffered stream) and A on
    // its B side; the round-robin order and the panel key stay in terms of the real operands
    input  logic          swap_i,
    // epilogue parameter reads (MODE[9]): ahead of A/B reads, after a read already held for gnt
    input  logic          epi_req_i,
    input  logic [31:0]   epi_addr_i,
    output logic          epi_fire_o,
    output logic          epi_rvalid_o,    // a parameter word on rd_rdata_i this cycle
    // LOAD_C int32 tile reads (OP_LOAD_C): after epilogue reads, ahead of A/B reads
    input  logic          ldc_req_i,
    input  logic [31:0]   ldc_addr_i,
    output logic          ldc_fire_o,
    output logic          ldc_rvalid_o,
    // stream commands from the front end
    input  logic          scmd_a_push_i,
    input  gml_pkg::scmd_t scmd_a_i,
    input  logic          scmd_b_push_i,
    input  gml_pkg::scmd_t scmd_b_i,
    output logic          scmd_a_full_o,   // no room after this cycle's pop
    output logic          scmd_b_full_o,
    // operand FIFO pops by the MAC unit this cycle: qa_npop_i / qb_npop_i vectors if pop_i (a
    // VOUTER_MAC starts), else none. pop_i comes late, so it only selects between read choices
    // made for both outcomes.
    input  logic          pop_i,
    input  logic [1:0]    qa_npop_i,
    input  logic [1:0]    qb_npop_i,
    // drain write request (shared-port arbitration)
    input  logic          wr_pending_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic          swap_wait_i,     // SWAP_C is waiting for the drain: writes win (shared port)
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic          wr_gnt_i,
    output logic          wr_req_o,        // drain write request after arbitration (never depends on gnt)
    output logic          wr_fire_o,
    // read port
    output logic          rd_req_o,
    output logic [31:0]   rd_addr_o,
    input  logic          rd_gnt_i,
    input  logic          rd_rvalid_i,
    input  logic [VB-1:0] rd_rdata_i,
    output logic          rd_fire_o,
    // operand FIFO pushes
    output logic          qa_push_o,
    output logic          qb_push_o,
    output logic [VB-1:0] q_data_o,        // QB data (and QA data from memory)
    output logic [VB-1:0] qa_data_o,       // QA data: memory, or a replayed panel vector
    // status
    output logic          idle_o,          // no commands, panels or reads outstanding after this cycle
    output logic          busy_a_o,        // side A has a command or panel left after this cycle
    output logic          busy_b_o,        // side B likewise
    output logic          quiet_o,         // no reads in flight or replay pending after this cycle
    output logic          scmd_idle_o,     // stream command queues empty after this cycle's pops
    output logic          pending_o,       // reads in flight, stale reads dropping, or panel replay valid
    output logic          drop_busy_o,     // waiting for stale reads from a prior aborted run
    output logic          align_err_o,
`ifdef GML_FORMAL_EPI_LEMMA
    output logic [IFW-1:0] f_ta_o,
    output logic [IFW-1:0] f_tb_o,
    output logic [IFW-1:0] f_te_o,
    output logic [CRW-1:0] f_cred_a_o,
    output logic [CRW-1:0] f_cred_b_o,
    output logic          f_stream_zero_o,
    output logic [5:0]    f_outs_o,
`endif
    input  logic          test_en_i
);
  // ---------------------------------------------------------------- command queues
  gml_pkg::scmd_t ha, hb, unused_a1, unused_b1;
  logic [$clog2(SCMD_DEPTH+1)-1:0] cnt_a, cnt_b;
  logic load_a, load_b;

  /* verilator lint_off PINCONNECTEMPTY */  // the next heads are for REG_HEADS users
  gml_fifo #(.WIDTH(gml_pkg::SCMD_W), .DEPTH(SCMD_DEPTH), .CLK_GATE(CLK_GATE)) u_scmd_a (
      .clk_i, .rst_ni, .clear_i, .test_en_i,
      .push_i(scmd_a_push_i), .data_i(scmd_a_i), .pop_i({1'b0, load_a}),
      .head0_o(ha), .next0_o(), .next1_o(), .head1_o(unused_a1), .count_o(cnt_a));
  /* verilator lint_on PINCONNECTEMPTY */
  /* verilator lint_off PINCONNECTEMPTY */  // the next heads are for REG_HEADS users
  gml_fifo #(.WIDTH(gml_pkg::SCMD_W), .DEPTH(SCMD_DEPTH), .CLK_GATE(CLK_GATE)) u_scmd_b (
      .clk_i, .rst_ni, .clear_i, .test_en_i,
      .push_i(scmd_b_push_i), .data_i(scmd_b_i), .pop_i({1'b0, load_b}),
      .head0_o(hb), .next0_o(), .next1_o(), .head1_o(unused_b1), .count_o(cnt_b));
  /* verilator lint_on PINCONNECTEMPTY */

  assign scmd_a_full_o = (32'(cnt_a) - 32'(load_a)) >= SCMD_DEPTH;
  assign scmd_b_full_o = (32'(cnt_b) - 32'(load_b)) >= SCMD_DEPTH;

  // ---------------------------------------------------------------- panel walkers
  logic        act_a_q, act_b_q, rr_q;               // rr_q: 0 = real A first, 1 = real B first
  logic        rr;                                   // 1 = this module's B side first
  assign rr = rr_q ^ swap_i;
  logic [31:0]    addr_a_q, addr_b_q;
  logic [VW-1:0]  vecs_a_q, vecs_b_q;
  logic [VW-1:0]  vecs_ha, vecs_hb;                  // the queue heads' panel lengths
  assign vecs_ha = ha.vecs[VW-1:0];
  assign vecs_hb = hb.vecs[VW-1:0];
  /* verilator lint_off UNUSEDSIGNAL */
  logic           unused_vecs_hi;                    // always 0 (the K bound above)
  assign unused_vecs_hi = ^{ha.vecs[31:VW], hb.vecs[31:VW]};
  /* verilator lint_on UNUSEDSIGNAL */
  logic [CRW-1:0] cred_a_q, cred_b_q;                // FIFO occupancy + reads in flight
  logic [IFW-1:0] infl_q, drop_q;                   // reads in flight; stale reads to discard
  logic           drop;
  assign drop = rd_rvalid_i && (drop_q != 0);
  localparam bit  RQ = !SHARED_PORT;                 // separate ports: the read request register
  logic           rq_v_q;                            // the request register holds a read (RQ)
  /* verilator lint_off UNUSEDSIGNAL */
  logic [31:0]    rq_addr_q;                         // (read only with separate ports)
  /* verilator lint_on UNUSEDSIGNAL */
  logic           iss;                               // a read is issued this cycle
  logic           rd_hold_q, rd_hold_b_q, rd_hold_e_q, rd_hold_c_q; // shared port: a read held for gnt, and its stream
  /* verilator lint_off UNUSEDSIGNAL */
  logic           wr_hold_q;                         // shared port: a write held for gnt
  /* verilator lint_on UNUSEDSIGNAL */

  // panel buffer state (constant 0 without a buffer)
  logic           pk_v_q, a_fill_q, a_buf_q, pb_v_q;  // key valid; active A is a fill / a replay; replay read
  logic           pk_sw_q;                            // the buffered panel's operand (swap_i at its fill)
  logic           a_first_q;                          // the active fill has issued no read yet
  logic [31:0]    pk_addr_q;
  logic [VW-1:0]  pk_vecs_q;
  logic [IFW-1:0] infl_a_q;                           // A reads in flight (memory)
  logic           hit_h, fill_h;                      // the A command at the head would be a hit / a fill
  logic           a_buf;                              // the A stream this cycle (active, or loaded now)
  /* verilator lint_off UNUSEDSIGNAL */
  logic           a_fill;                             // (used only with a buffer)
  /* verilator lint_on UNUSEDSIGNAL */
  assign fill_h  = PB && vecs_ha != 0 && 32'(vecs_ha) <= PV;
  assign hit_h   = fill_h && pk_v_q && pk_sw_q == swap_i && ha.addr == pk_addr_q && vecs_ha == pk_vecs_q;

  logic avail_a, avail_b, cand_a, cand_b, xa, xb;
  /* verilator lint_off UNUSEDSIGNAL */
  logic space_a;                                      // (used only with a buffer)
  /* verilator lint_on UNUSEDSIGNAL */
  logic [1:0] qa_pop, qb_pop;
  assign qa_pop = pop_i ? qa_npop_i : 2'd0;
  assign qb_pop = pop_i ? qb_npop_i : 2'd0;
  // a zero-length panel (K = 0) is loaded and completes at once, without a read
  assign avail_a = act_a_q || (cnt_a != 0 && vecs_ha != 0);
  assign avail_b = act_b_q || (cnt_b != 0 && vecs_hb != 0);
  // space = (cred - pop) < FIFO_DEPTH, with the compare done for each pop count from the credit
  // register alone, so this cycle's pop (late: it comes from the MAC control) only selects
  function automatic logic space(input logic [CRW-1:0] cred, input logic [1:0] pop);
    logic [3:0] s;
    for (int p = 0; p < 4; p++) s[p] = 32'(cred) >= p && 32'(cred) - p < FIFO_DEPTH;
    space = s[pop];
  endfunction
  assign a_buf   = act_a_q ? a_buf_q  : hit_h;
  assign a_fill  = act_a_q ? a_fill_q : fill_h && !hit_h;
  // a replayed A panel is not a read; an A read waits for replayed vectors still in flight
  assign space_a = space(cred_a_q, qa_pop);                 // the panel replay's check
  assign xa      = avail_a && (drop_q == 0) && !a_buf && !pb_v_q;
  assign xb      = avail_b && (drop_q == 0);

  // the first stream in round-robin order is always evaluated; the second only if the first
  // is not a candidate (model: the loop in _read_candidate returns early). A pending epilogue
  // parameter read takes the port instead, and then no panel is loaded (model: step_port).
  // The choice is made twice, [0] without this cycle's pops and [1] with them; pop_i selects.
  logic sel_valid, sel_b, sel_e, sel_c, cand_first, e_take, c_take, c_ok, meta_req;
  logic [1:0] ca, cb, sb;
  assign c_ok       = (LDC_INF > 0) && ldc_req_i;
  assign e_take     = EPI && !rd_hold_q && epi_req_i && (drop_q == 0);
  assign c_take     = (LDC_INF > 0) && !rd_hold_q && !(EPI && epi_req_i) && c_ok && (drop_q == 0);
  assign meta_req   = (EPI && epi_req_i) || c_ok;
  assign ca         = {xa && space(cred_a_q, qa_npop_i), xa && space(cred_a_q, 2'd0)};
  assign cb         = {xb && space(cred_b_q, qb_npop_i), xb && space(cred_b_q, 2'd0)};
  for (genvar k = 0; k < 2; k++) begin : g_choice
    assign sb[k] = rd_hold_q ? rd_hold_b_q : (!e_take && !c_take && (rr ? cb[k] : !ca[k]));
  end
  assign cand_a     = pop_i ? ca[1] : ca[0];
  assign cand_b     = pop_i ? cb[1] : cb[0];
  assign cand_first = rr ? cand_b : cand_a;
  assign sel_valid  = rd_hold_q || e_take || c_take || (!meta_req && (cand_a || cand_b));
  assign sel_e      = rd_hold_q ? rd_hold_e_q : e_take;
  assign sel_c      = (LDC_INF > 0) ? (rd_hold_q ? rd_hold_c_q : c_take) : 1'b0;
  assign sel_b      = rd_hold_q ? rd_hold_b_q : (!e_take && !c_take && (rr ? cand_b : !cand_a));
  assign load_a     = !rd_hold_q && !meta_req && !act_a_q && (cnt_a != 0) && (!rr || !cand_first);
  assign load_b     = !rd_hold_q && !meta_req && !act_b_q && (cnt_b != 0) && ( rr || !cand_first);

  logic [31:0]   cur_addr_a, cur_addr_b;
  logic [VW-1:0] cur_vecs_a, cur_vecs_b;
  assign cur_addr_a = act_a_q ? addr_a_q : ha.addr;
  assign cur_vecs_a = act_a_q ? vecs_a_q : vecs_ha;
  assign cur_addr_b = act_b_q ? addr_b_q : hb.addr;
  assign cur_vecs_b = act_b_q ? vecs_b_q : vecs_hb;

  // ---------------------------------------------------------------- port arbitration
  // the issued read's address
  logic [31:0] iss_addr;
  assign iss_addr = sel_e ? epi_addr_i : sel_c ? ldc_addr_i
                          : pop_i ? (sb[1] ? cur_addr_b : cur_addr_a)
                                  : (sb[0] ? cur_addr_b : cur_addr_a);
  // Shared port: the drain write wins when SWAP_C waits on it or no read is ready (model: step_port);
  // a read is issued when granted. Separate ports: a read is issued into the request register when
  // it is empty or granted this cycle, and the port carries the register.
  if (SHARED_PORT) begin : g_shared
    logic rd_want;
    assign wr_req_o  = run_i && wr_pending_i && (wr_hold_q || (!rd_hold_q && (swap_wait_i || !sel_valid)));
    assign rd_want   = run_i && sel_valid && !wr_req_o;
    assign rd_req_o  = rd_want;
    // rd_addr_o is only defined while rd_req_o, so it is not masked with rd_want (off its path)
    assign rd_addr_o = iss_addr;
    assign iss       = rd_want && rd_gnt_i;
    assign rd_fire_o = iss;
  end else begin : g_split
    assign wr_req_o  = run_i && wr_pending_i;
    assign iss       = run_i && sel_valid && (!rq_v_q || rd_gnt_i);
    assign rd_req_o  = rq_v_q && run_i;
    assign rd_addr_o = rq_addr_q;
    assign rd_fire_o = rd_req_o && rd_gnt_i;
  end
  assign wr_fire_o = wr_req_o && wr_gnt_i;

  logic fire_a, fire_b;                                  // issued A / B reads (walks and credits)
  assign fire_a     = iss && !sel_b && !sel_e && !sel_c;
  assign fire_b     = iss && sel_b;
  assign epi_fire_o = iss && sel_e;
  assign ldc_fire_o = iss && sel_c;
  if (LDC_INF == 0) begin : g_unused_ldc_st
    /* verilator lint_off UNUSEDSIGNAL */
    logic unused_ldc_st;
    assign unused_ldc_st = ^{ldc_req_i, ldc_addr_i};
    /* verilator lint_on UNUSEDSIGNAL */
  end

  // ---------------------------------------------------------------- response routing
  // A zero-latency memory answers in the request cycle: the response then bypasses the tag FIFO.
  // With a buffer the tag also says whether an A response belongs to a fill, and whether it is
  // the fill's first vector (later responses of an earlier panel can still be in flight).
  localparam int TGW_BASE = PB ? 4 : 2;
  localparam int TGW      = TGW_BASE + ((LDC_INF > 0) ? 1 : 0);
  logic [TGW-1:0]      tag_in, tag_iss, rq_tag_q, tag_v, tag_head, unused_tag1;
  logic [TGW_BASE-1:0] tag_base;
  logic                tag, tag_e, tag_c, bypass;
  /* verilator lint_off UNUSEDSIGNAL */
  logic fill_first;                                      // (used only with a buffer)
  /* verilator lint_on UNUSEDSIGNAL */
  logic [$clog2(MAXINF+1)-1:0] tag_cnt;
  assign fill_first = act_a_q ? a_first_q : 1'b1;        // this read is the fill's first
  if (PB) begin : g_tag3
    assign tag_base = {sel_e, fire_a && a_fill && fill_first, fire_a && a_fill, sel_b};
  end else begin : g_tag1
    assign tag_base = {sel_e, sel_b};
  end
  if (LDC_INF > 0) begin : g_tag_ldc
    assign tag_iss = {sel_c, tag_base};
  end else begin : g_tag_noldc
    assign tag_iss = tag_base;
  end
  assign tag_in = RQ ? rq_tag_q : tag_iss;               // the granted read's tag
  assign bypass = (tag_cnt == 0) && (drop_q == 0);
  assign tag_v  = bypass ? tag_in : tag_head;
  assign tag    = tag_v[0];
  assign tag_e  = tag_v[TGW_BASE-1];
  assign tag_c  = (LDC_INF > 0) ? tag_v[TGW-1] : 1'b0;
`ifdef GML_FORMAL_EPI_LEMMA
  // the lemma's per-operand counts: reads granted (tag FIFO) plus an issued one in the request
  // register, whose credit is already taken
  logic [IFW-1:0] f_ta_t, f_tb_t, f_te_t;
  logic [1:0]     f_rq_tag;
  assign f_rq_tag = 2'({1'b0, rq_tag_q});
  assign f_ta_o   = f_ta_t + IFW'(rq_v_q && f_rq_tag == 2'b00);
  assign f_tb_o   = f_tb_t + IFW'(rq_v_q && f_rq_tag == 2'b01);
  assign f_te_o   = f_te_t + IFW'(rq_v_q && f_rq_tag == 2'b10);
`endif
  /* verilator lint_off PINCONNECTEMPTY */  // the next heads are for REG_HEADS users
  gml_fifo #(.WIDTH(TGW), .DEPTH(MAXINF)) u_tag (
      .clk_i, .rst_ni, .clear_i, .test_en_i,
      .push_i(rd_fire_o && !(bypass && rd_rvalid_i)), .data_i(tag_in),
      .pop_i({1'b0, rd_rvalid_i && !bypass && !drop}),
`ifdef GML_FORMAL_EPI_LEMMA
      .f_cnt00_o(f_ta_t), .f_cnt01_o(f_tb_t), .f_cnt10_o(f_te_t),
`endif
      .head0_o(tag_head), .next0_o(), .next1_o(), .head1_o(unused_tag1), .count_o(tag_cnt));
  /* verilator lint_on PINCONNECTEMPTY */

  logic             a_resp;                              // an A memory response this cycle
  logic [VB-1:0]    pb_data_q;
  assign a_resp       = rd_rvalid_i && !drop && !tag && !tag_e && !tag_c;
  assign qa_push_o    = a_resp || pb_v_q;
  assign qb_push_o    = rd_rvalid_i && !drop && tag && !tag_e && !tag_c;
  assign epi_rvalid_o = EPI && rd_rvalid_i && !drop && tag_e;
  assign ldc_rvalid_o = (LDC_INF > 0) && rd_rvalid_i && !drop && tag_c;
  assign q_data_o     = rd_rdata_i;
  assign qa_data_o    = pb_v_q ? pb_data_q : rd_rdata_i;

  // ---------------------------------------------------------------- panel buffer (gml_sram_1rw)
  logic           pb_fire;                               // replay one vector this cycle
  logic [PIW-1:0] pwr_idx_q, prd_idx_q, pwr_idx;
  if (PB) begin : g_panel
    logic           wr_en;
    logic [PAW-1:0] pb_addr, rd_idx;
    // the replay of a loaded (or now loading) buffered panel, once no A read is in flight
    assign pb_fire = run_i && (act_a_q ? a_buf_q : (load_a && hit_h)) && (infl_a_q == 0) && space_a
                  && (drop_q == 0);
    assign wr_en   = a_resp && tag_v[1];
    assign pwr_idx = tag_v[2] ? '0 : pwr_idx_q;
    assign rd_idx  = act_a_q ? prd_idx_q[PAW-1:0] : '0;
    assign pb_addr = wr_en ? pwr_idx[PAW-1:0] : rd_idx;
    /* verilator lint_off UNUSEDSIGNAL */
    logic unused_piw_hi;
    assign unused_piw_hi = ^{pwr_idx[PIW-1], prd_idx_q[PIW-1]};
    /* verilator lint_on UNUSEDSIGNAL */
    gml_sram_1rw #(.DEPTH(PV), .WIDTH(VB), .CLK_GATE(CLK_GATE)) u_panel_sram (
        .clk_i, .test_en_i,
        .req_i   (wr_en || pb_fire),
        .we_i    (wr_en),
        .addr_i  (pb_addr),
        .wdata_i (rd_rdata_i),
        .rdata_o (pb_data_q)
    );
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        pwr_idx_q <= '0; prd_idx_q <= '0;
      end else begin
        if (wr_en) pwr_idx_q <= pwr_idx + PIW'(1);
        if (load_a)       prd_idx_q <= pb_fire ? PIW'(1) : '0;
        else if (pb_fire) prd_idx_q <= prd_idx_q + PIW'(1);
      end
    end
  end else begin : g_no_panel
    assign pb_fire   = 1'b0;
    assign pb_data_q = '0;
    assign pwr_idx   = '0;
    assign pwr_idx_q = '0;
    assign prd_idx_q = '0;
    /* verilator lint_off UNUSEDSIGNAL */
    logic unused_pb;
    assign unused_pb = ^{pwr_idx, pwr_idx_q, prd_idx_q};
    /* verilator lint_on UNUSEDSIGNAL */
  end

  // ---------------------------------------------------------------- state update
  logic act_a_n, act_b_n;
  always_comb begin
    act_a_n = act_a_q || (load_a && vecs_ha != 0);
    act_b_n = act_b_q || (load_b && vecs_hb != 0);
    if ((fire_a || pb_fire) && cur_vecs_a == VW'(1)) act_a_n = 1'b0;
    if (fire_b && cur_vecs_b == VW'(1)) act_b_n = 1'b0;
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      act_a_q <= 1'b0; act_b_q <= 1'b0; rr_q <= 1'b0;
      addr_a_q <= '0; addr_b_q <= '0; vecs_a_q <= '0; vecs_b_q <= '0;
      cred_a_q <= '0; cred_b_q <= '0; infl_q <= '0; drop_q <= '0;
      rq_v_q <= 1'b0; rq_addr_q <= '0; rq_tag_q <= '0;
      rd_hold_q <= 1'b0; rd_hold_b_q <= 1'b0; rd_hold_e_q <= 1'b0; rd_hold_c_q <= 1'b0; wr_hold_q <= 1'b0;
      pk_v_q <= 1'b0; pk_sw_q <= 1'b0; pk_addr_q <= '0; pk_vecs_q <= '0; a_fill_q <= 1'b0; a_buf_q <= 1'b0;
      pb_v_q <= 1'b0; infl_a_q <= '0; a_first_q <= 1'b0;
    end else if (clear_i) begin
      act_a_q <= 1'b0; act_b_q <= 1'b0; rr_q <= 1'b0;
      rq_v_q <= 1'b0; rd_hold_q <= 1'b0; wr_hold_q <= 1'b0;
      cred_a_q <= '0; cred_b_q <= '0; infl_q <= '0;
      pk_v_q <= 1'b0; a_fill_q <= 1'b0; a_buf_q <= 1'b0; pb_v_q <= 1'b0; infl_a_q <= '0;
      // everything still outstanding after this cycle (reads are blocked while drop_q != 0, so
      // drop_q and infl_q are never both non-zero)
      drop_q <= drop_q + infl_q + IFW'(rd_fire_o) - IFW'(rd_rvalid_i);
    end else begin
      act_a_q <= act_a_n;
      act_b_q <= act_b_n;
      if (load_a || fire_a || pb_fire) begin
        addr_a_q <= (fire_a || pb_fire) ? cur_addr_a + 32'(W) : cur_addr_a;
        vecs_a_q <= (fire_a || pb_fire) ? cur_vecs_a - VW'(1) : cur_vecs_a;
      end
      if (load_a) begin
        a_buf_q  <= hit_h;
        a_fill_q <= fill_h && !hit_h;
        a_first_q <= !fire_a;
        if (fill_h && !hit_h) begin                      // this panel becomes the buffered one
          pk_v_q <= 1'b1; pk_sw_q <= swap_i; pk_addr_q <= ha.addr; pk_vecs_q <= vecs_ha;
        end
      end
      if (!load_a && fire_a) a_first_q <= 1'b0;
      pb_v_q   <= pb_fire;
      infl_a_q <= infl_a_q + IFW'(fire_a) - IFW'(a_resp);
      if (load_b || fire_b) begin
        addr_b_q <= fire_b ? cur_addr_b + 32'(W) : cur_addr_b;
        vecs_b_q <= fire_b ? cur_vecs_b - VW'(1) : cur_vecs_b;
      end
      if (iss && !sel_e && !sel_c) rr_q <= !sel_b ^ swap_i;
      if (RQ) begin
        // held until granted; after an error stop (run_i low) it stays, off the port, until START
        rq_v_q <= iss || (rq_v_q && !rd_fire_o);
        if (iss) begin
          rq_addr_q <= iss_addr;
          rq_tag_q  <= tag_iss;
        end
      end else begin
        rd_hold_q   <= rd_req_o && !rd_gnt_i;
        rd_hold_b_q <= sel_b;
        rd_hold_e_q <= sel_e;
        rd_hold_c_q <= sel_c;
        wr_hold_q   <= wr_req_o && !wr_gnt_i;
      end
      cred_a_q <= cred_a_q - CRW'(qa_pop) + CRW'(fire_a) + CRW'(pb_fire);
      cred_b_q <= cred_b_q - CRW'(qb_pop) + CRW'(fire_b);
      infl_q   <= infl_q + IFW'(rd_fire_o) - IFW'(rd_rvalid_i && !drop);
      drop_q   <= drop_q - IFW'(drop);
    end
  end

  assign scmd_idle_o = (32'(cnt_a) - 32'(load_a) == 0) && (32'(cnt_b) - 32'(load_b) == 0);
  assign pending_o   = (infl_q != 0) || (drop_q != 0) || pb_v_q || (RQ && rd_req_o);
  assign drop_busy_o = (drop_q != 0);
  logic rq_n;                                            // a read in the request register after this cycle
  assign rq_n        = RQ && (iss || (rq_v_q && !rd_fire_o));
  assign idle_o      = scmd_idle_o && !act_a_n && !act_b_n && (infl_q == 0) && (drop_q == 0)
                    && !rd_fire_o && !rq_n && !pb_v_q && !pb_fire;
  // for the starvation check (gml_core): a side with work left can still deliver unless its FIFO is
  // full, and nothing lands in the FIFOs while quiet
  assign busy_a_o    = (32'(cnt_a) - 32'(load_a) != 0) || act_a_n;
  assign busy_b_o    = (32'(cnt_b) - 32'(load_b) != 0) || act_b_n;
  assign quiet_o     = (infl_q == 0) && (drop_q == 0) && !rd_fire_o && !rq_n && !pb_v_q && !pb_fire;
`ifdef FORMAL
  // OBI: a request without gnt stays asserted with the same address next cycle (unless cleared,
  // or the run stopped on an error)
  logic past_ok_q, past_rd_q, past_wr_q;
  logic [31:0] past_addr_q;
  always_ff @(posedge clk_i) begin
    past_ok_q   <= rst_ni && !clear_i;
    past_rd_q   <= rd_req_o && !rd_gnt_i;
    past_wr_q   <= wr_req_o && !wr_gnt_i;
    past_addr_q <= rd_addr_o;
  end
  always_comb begin
    if (rst_ni && !clear_i && run_i && past_ok_q) begin
      if (past_rd_q) assert (rd_req_o && rd_addr_o == past_addr_q);
      if (past_wr_q) assert (wr_req_o);
    end
  end
`ifdef GML_FORMAL_EPI_LEMMA
  assign f_cred_a_o      = cred_a_q;
  assign f_cred_b_o      = cred_b_q;
  assign f_stream_zero_o = (cnt_a == '0) && (cnt_b == '0) && !act_a_q && !act_b_q
                        && (cred_a_q == '0) && (cred_b_q == '0);
  assign f_outs_o        = 6'(infl_q) + 6'(drop_q);
  always_comb begin
    if (rst_ni) begin
      assert (32'(infl_q) == 32'(tag_cnt));
      assert (32'(f_ta_o) + 32'(f_tb_o) + 32'(f_te_o) == 32'(tag_cnt) + 32'(rq_v_q));
      assert (32'(infl_q) + 32'(drop_q) <= MAXINF);
      assert (32'(cred_a_q) <= FIFO_DEPTH && 32'(cred_b_q) <= FIFO_DEPTH);
      if (drop_q != '0) begin
        assert (infl_q == '0 && tag_cnt == '0 && !rq_v_q && !rd_hold_q && cred_a_q == '0 && cred_b_q == '0);
      end
      if (!RQ) assert (!rq_v_q);
      if (RQ) assert (!rd_hold_q);
      if (rq_v_q) assert (!(rq_tag_q[TGW_BASE-1] && rq_tag_q[0]));
      if (rd_hold_q) begin
        assert (drop_q == '0 && !(rd_hold_e_q && rd_hold_b_q) && (!rd_hold_e_q || epi_req_i));
        if (!rd_hold_e_q && !rd_hold_b_q) assert (act_a_q && !a_buf_q && 32'(cred_a_q) < FIFO_DEPTH);
        if (!rd_hold_e_q &&  rd_hold_b_q) assert (act_b_q && 32'(cred_b_q) < FIFO_DEPTH);
      end
      if (act_a_q) assert (vecs_a_q != '0);
      if (act_b_q) assert (vecs_b_q != '0);
      if (!PB) assert (!a_buf_q && !pb_v_q);
      if (past_ok_q) begin
        if (RQ && past_rd_q) assert (rq_v_q && rd_addr_o == past_addr_q);
        if (!RQ) assert (past_rd_q == rd_hold_q);
        if (!RQ && past_rd_q) assert (past_addr_q == (rd_hold_e_q ? epi_addr_i : (rd_hold_b_q ? addr_b_q : addr_a_q)));
        if (past_wr_q) assert (wr_pending_i && (!SHARED_PORT || wr_hold_q));
      end
    end
  end
`endif
`endif

`ifndef SYNTHESIS
  logic sim_past_ok_q, sim_past_rd_q, sim_past_wr_q;
  logic [31:0] sim_past_addr_q;
  /* verilator lint_off SYNCASYNCNET */
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      sim_past_ok_q   <= 1'b0;
      sim_past_rd_q   <= 1'b0;
      sim_past_wr_q   <= 1'b0;
      sim_past_addr_q <= '0;
    end else begin
      sim_past_ok_q   <= !clear_i;
      sim_past_rd_q   <= rd_req_o && !rd_gnt_i;
      sim_past_wr_q   <= wr_req_o && !wr_gnt_i;
      sim_past_addr_q <= rd_addr_o;
      assert (!$isunknown({rd_req_o, rd_gnt_i, rd_rvalid_i, wr_req_o, wr_gnt_i}))
        else $error("gml_stream: X on memory port handshake");
      assert (!(rd_rvalid_i && (32'(infl_q) + 32'(drop_q) + 32'(rd_fire_o) == 0)))
        else $error("gml_stream: rd_rvalid_i without an outstanding read");
      assert (!((cnt_a != 0 && ha.vecs[31:VW] != '0) || (cnt_b != 0 && hb.vecs[31:VW] != '0)))
        else $error("gml_stream: panel length beyond the K bound (front end K check)");
      if (!clear_i && run_i && sim_past_ok_q) begin
        if (sim_past_rd_q) assert (rd_req_o && rd_addr_o == sim_past_addr_q)
          else $error("gml_stream: held read request changed before gnt");
        if (sim_past_wr_q) assert (wr_req_o)
          else $error("gml_stream: held write request dropped before gnt");
      end
    end
  end
  /* verilator lint_on SYNCASYNCNET */
`endif

  assign align_err_o = (load_a && ha.addr[L2W-1:0] != '0) || (load_b && hb.addr[L2W-1:0] != '0);

endmodule
