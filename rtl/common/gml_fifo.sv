// SPDX-FileCopyrightText: 2026 Harishankar Narayanan
// SPDX-License-Identifier: Apache-2.0 WITH SHL-2.1
//
// Ring-buffer FIFO: one push and up to two pops per cycle. The two oldest entries are visible
// combinationally. A push into a full FIFO is allowed in the same cycle as a pop (the popped
// slot is reused). The user must never pop more than `count_o` entries or overflow.
// With CLK_GATE, each entry of a FIFO at least 16 bits wide has its own clock gate (gml_cg), so a
// push clocks one entry only.
// With REG_HEADS, the two head outputs come from registers loaded with the next cycle's
// mem[rd] and mem[rd + 1] (the entry pushed this cycle included), so they hold exactly what the
// combinational read gives, without the pointer-indexed read mux in front of the user's logic
// (the MAC queue's heads select the array's operands, ahead of the multipliers). With CLK_GATE
// the head registers are clocked only in a cycle that can change them.

module gml_fifo #(
    parameter int WIDTH = 8,
    parameter int DEPTH = 4,                    // >= 1
    parameter bit CLK_GATE = 1'b0,
    parameter bit REG_HEADS = 1'b0,
    localparam int CW = $clog2(DEPTH + 1)
) (
    input  logic             clk_i,
    input  logic             rst_ni,
    input  logic             clear_i,           // synchronous flush
    input  logic             push_i,
    input  logic [WIDTH-1:0] data_i,
    input  logic [1:0]       pop_i,             // 0, 1 or 2 entries
    output logic [WIDTH-1:0] head0_o,           // oldest entry
    output logic [WIDTH-1:0] head1_o,           // second oldest entry
    // REG_HEADS: next cycle's head0/head1 (the head registers' inputs; equal to the heads while
    // they hold), for a user that registers a function of them; without REG_HEADS, the heads
    output logic [WIDTH-1:0] next0_o,
    output logic [WIDTH-1:0] next1_o,
    output logic [CW-1:0]    count_o,
`ifdef GML_FORMAL_EPI_LEMMA
    output logic [CW-1:0]    f_cnt00_o,
    output logic [CW-1:0]    f_cnt01_o,
    output logic [CW-1:0]    f_cnt10_o,
`endif
`ifndef GML_NO_PORT_DEFAULTS
    input  logic             test_en_i = 1'b0
`else
    input  logic             test_en_i
`endif
);
  localparam int PW = (DEPTH > 1) ? $clog2(DEPTH) : 1;

  logic [DEPTH-1:0][WIDTH-1:0] mem_q;
  logic [PW-1:0]    rd_q, rd1_q, wr_q;              // rd1_q = rd_q + 1 (mod DEPTH), kept as a register
  localparam logic [PW-1:0] RD1_0 = (DEPTH > 1) ? PW'(1) : '0;
  logic [CW-1:0]    count_q;

  function automatic logic [PW-1:0] wrap_add(input logic [PW-1:0] p, input logic [1:0] inc);
    logic [PW+1:0] s;
    s = {2'b00, p} + {{PW{1'b0}}, inc};
    if (s >= (PW + 2)'(DEPTH)) s = s - (PW + 2)'(DEPTH);
    wrap_add = s[PW-1:0];
  endfunction

  localparam bit GATE = CLK_GATE && WIDTH >= 16;   // entry (and head register) clock gates

  // head1 reads through its own pointer register, so the modulo increment stays off the read path
  // (the MAC queue's second entry feeds the operand select ahead of the multipliers)
  if (REG_HEADS) begin : g_regh
    // next cycle's pointers and memory, as the always_ff blocks below update them
    logic [PW-1:0]    rd_n, rd1_n;
    logic [WIDTH-1:0] h0_q, h1_q, h0_n, h1_n;
    logic             wen, hen, gclk_h;
    assign rd_n  = (!rst_ni || clear_i) ? '0    : wrap_add(rd_q, pop_i);
    assign rd1_n = (!rst_ni || clear_i) ? RD1_0 : wrap_add(rd1_q, pop_i);
    assign wen   = push_i && !clear_i;
    // The heads change only when the pointers move (pop, clear, reset) or a push lands in a head
    // slot; with no pop or clear the next pointers are the current ones, so the push test uses
    // rd_q / rd1_q and the pointer increment stays off the gate's enable.
    assign hen   = !rst_ni || clear_i || (pop_i != 2'd0) || (push_i && (wr_q == rd_q || wr_q == rd1_q));
    gml_cg #(.EN(GATE)) u_cg_h (.clk_i, .en_i(hen), .test_en_i, .gclk_o(gclk_h));
    always_ff @(posedge gclk_h) begin
      if (hen || GATE) begin
        h0_q <= h0_n;
        h1_q <= h1_n;
      end
    end
    assign h0_n    = (wen && wr_q == rd_n)  ? data_i : mem_q[rd_n];
    assign h1_n    = (wen && wr_q == rd1_n) ? data_i : mem_q[rd1_n];
    assign head0_o = h0_q;
    assign head1_o = h1_q;
    assign next0_o = h0_n;
    assign next1_o = h1_n;
`ifdef FORMAL
`ifndef GML_FORMAL_NO_HEAD_LEMMA
    // gml_core.sby turns this lemma off where PDR is faster without it (split: 11 min, > 45 with
    // it); shared needs it (6.5 min, > 60 without). gml_fifo.sby always proves it.
    logic init_q = 1'b0;
    always_ff @(posedge clk_i) init_q <= 1'b1;
    // equal outside reset (an asynchronous reset moves the pointers at once; the head registers
    // follow at the next edge, and nothing reads the heads while the core is in reset)
    always_comb if (init_q && rst_ni) assert (h0_q == mem_q[rd_q] && h1_q == mem_q[rd1_q]);
`endif
`endif
  end else begin : g_combh
    assign head0_o = mem_q[rd_q];
    assign head1_o = mem_q[rd1_q];
    assign next0_o = mem_q[rd_q];
    assign next1_o = mem_q[rd1_q];
  end
  assign count_o = count_q;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      rd_q    <= '0;
      rd1_q   <= RD1_0;
      wr_q    <= '0;
      count_q <= '0;
    end else if (clear_i) begin
      rd_q    <= '0;
      rd1_q   <= RD1_0;
      wr_q    <= '0;
      count_q <= '0;
    end else begin
      if (push_i) wr_q <= wrap_add(wr_q, 2'd1);
      rd_q    <= wrap_add(rd_q, pop_i);
      rd1_q   <= wrap_add(rd1_q, pop_i);
      count_q <= count_q + CW'(push_i) - CW'(pop_i);
    end
  end

  for (genvar i = 0; i < DEPTH; i++) begin : g_mem
    logic             we, gclk;
    logic [WIDTH-1:0] q;
    assign we = push_i && !clear_i && 32'(wr_q) == i;
    gml_cg #(.EN(GATE)) u_cg (.clk_i, .en_i(we), .test_en_i, .gclk_o(gclk));
    always_ff @(posedge gclk) begin
      if (we || GATE) q <= data_i;
    end
    assign mem_q[i] = q;
  end

  if (!REG_HEADS && !GATE) begin : g_unused_te
    /* verilator lint_off UNUSEDSIGNAL */
    logic unused_te;
    assign unused_te = test_en_i;
    /* verilator lint_on UNUSEDSIGNAL */
  end

`ifndef SYNTHESIS
`ifndef FORMAL
  always_ff @(posedge clk_i) begin
    if (rst_ni && !clear_i) begin
      assert (pop_i != 2'd3);
      assert (32'(pop_i) <= 32'(count_q));                                // no underflow
      assert (32'(count_q) - 32'(pop_i) + 32'(push_i) <= DEPTH);          // no overflow
    end
  end
`endif
`endif

`ifdef FORMAL
`ifdef GML_FORMAL_CORE
  // ---- core-level proof (verif/formal/gml_core.sby): legal use is a property of the core ----
  always_comb begin
    if (rst_ni && !clear_i) begin
      assert (pop_i != 2'd3);
      assert (32'(pop_i) <= 32'(count_q));                                // no underflow
      assert (32'(count_q) - 32'(pop_i) + 32'(push_i) <= DEPTH);          // no overflow
    end
    if (rst_ni) assert (rd1_q == wrap_add(rd_q, 2'd1));
  end
`ifdef GML_FORMAL_FIFO_INV
  logic [CW:0] f_ptr_sum;
  assign f_ptr_sum = (CW + 1)'(rd_q) + {1'b0, count_q};
  always_comb begin
    if (rst_ni) begin
      assert (32'(count_q) <= DEPTH);
      assert (32'(rd_q) < DEPTH && 32'(wr_q) < DEPTH);
      assert (((f_ptr_sum >= (CW + 1)'(DEPTH)) ? (f_ptr_sum - (CW + 1)'(DEPTH)) : f_ptr_sum)
              == (CW + 1)'(wr_q));
    end
  end
`endif
`ifdef GML_FORMAL_EPI_LEMMA
  logic [CW-1:0] f_c00, f_c01, f_c10;
  always_comb begin
    f_c00 = '0;
    f_c01 = '0;
    f_c10 = '0;
    for (int i = 0; i < DEPTH; i++) begin
      if (((i >= 32'(rd_q)) ? (i - 32'(rd_q)) : (i + DEPTH - 32'(rd_q))) < 32'(count_q)) begin
        if (2'({1'b0, mem_q[i]}) == 2'b00)      f_c00 = f_c00 + CW'(1);
        else if (2'({1'b0, mem_q[i]}) == 2'b01) f_c01 = f_c01 + CW'(1);
        else if (2'({1'b0, mem_q[i]}) == 2'b10) f_c10 = f_c10 + CW'(1);
      end
    end
  end
  assign f_cnt00_o = f_c00;
  assign f_cnt01_o = f_c01;
  assign f_cnt10_o = f_c10;
`endif
`else
  // ---- properties, proved by k-induction with SymbiYosys (verif/formal/gml_fifo.sby) ----
  logic past_valid = 1'b0;
  always_ff @(posedge clk_i) past_valid <= 1'b1;
  always_comb if (!past_valid) assume (!rst_ni);

  // environment: legal use (the core guarantees this through credits and queue-full checks)
  always_comb begin
    assume (pop_i != 2'd3);
    assume (32'(pop_i) <= 32'(count_q));
    assume (32'(count_q) - 32'(pop_i) + 32'(push_i) <= DEPTH);
  end

  // pointer / occupancy invariant
  always_comb begin
    if (rst_ni) begin
      assert (32'(count_q) <= DEPTH);
      assert (32'(rd_q) < DEPTH && 32'(wr_q) < DEPTH);
      assert ((32'(rd_q) + 32'(count_q)) % DEPTH == 32'(wr_q));
      assert (rd1_q == wrap_add(rd_q, 2'd1));
    end
  end

  // ordering and data integrity: an arbitrary entry (the track_n-th push, holding track_d) is
  // stored in the right slot and leaves as the track_n-th pop
  (* anyconst *) logic [4:0]       track_n;
  (* anyconst *) logic [WIDTH-1:0] track_d;
  logic [4:0] pushed_q, popped_q;
  always_ff @(posedge clk_i) begin
    if (!rst_ni || clear_i) begin
      pushed_q <= '0;
      popped_q <= '0;
    end else begin
      pushed_q <= pushed_q + 5'(push_i);
      popped_q <= popped_q + 5'(pop_i);
    end
  end
  always_comb begin
    assume (pushed_q < 5'd28);                              // counters never wrap
    if (rst_ni && !clear_i && push_i && pushed_q == track_n) assume (data_i == track_d);
    if (rst_ni) begin
      assert (32'(pushed_q) - 32'(popped_q) == 32'(count_q));
      if (popped_q <= track_n && track_n < pushed_q) begin
        assert (mem_q[(32'(rd_q) + 32'(track_n - popped_q)) % DEPTH] == track_d);
        if (popped_q == track_n)        assert (head0_o == track_d);
        if (popped_q + 5'd1 == track_n) assert (head1_o == track_d);
      end
    end
  end
`endif
`endif

endmodule
