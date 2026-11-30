// SPDX-FileCopyrightText: 2026 Harishankar Narayanan
// SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
//
// Gemmlet top level: register port + core. This is the unit an SoC integrates, through an
// adapter for its bus (spec 6.4) and its memory (spec 6.3).

module gml_top #(
    parameter int T              = 8,
    parameter int BANKS          = 2,
    parameter int K_DEPTH        = 1,
    parameter int FIFO_DEPTH     = 8,
    parameter int MACQ_DEPTH     = 4,
    parameter bit SHARED_PORT    = 1'b0,
    parameter int PROG_BYTES     = 64,
    parameter bit CLK_GATE       = 1'b1,
    parameter bit ROOT_CG        = 1'b0,
    parameter bit WR_ACK         = 1'b0,
    parameter int WR_OUT_MAX     = 15,
    parameter int PANEL_BYTES    = 0,
    parameter int MAC_PIPE       = 2,
    parameter bit PERF           = 1'b1,
    parameter int EPI_LANES      = 0,
    parameter bit LOAD_C         = 1'b0,
    // Study build only (the no-arity cost baseline, flow profile t8_noarity): 0 removes the
    // variable-arity edge-tile scheme (full-width panels, every VOUTER_MAC AUTO T x T x 1,
    // explicit shapes ERR_OPCODE, MODE[12] reserved). Not a product option; the driver packs for 1.
    parameter bit ARITY          = 1'b1,
    parameter int MEM_ADDR_W     = 32,
    localparam int W    = 2 * T * K_DEPTH,
    localparam int VB   = W * 8,
    localparam int HI_W = (MEM_ADDR_W > 32) ? (MEM_ADDR_W - 32) : 1
) (
    input  logic                  clk_i,
    input  logic                  rst_ni,
    // register port (32-bit)
    input  logic                  reg_req_i,
    output logic                  reg_gnt_o,
    input  logic [11:0]           reg_addr_i,
    input  logic                  reg_we_i,
    input  logic [3:0]            reg_be_i,
    input  logic [31:0]           reg_wdata_i,
    output logic                  reg_rvalid_o,
    output logic [31:0]           reg_rdata_o,
    output logic                  irq_o,
    // memory read port (W bytes)
    output logic                  rd_req_o,
    output logic [MEM_ADDR_W-1:0] rd_addr_o,
    input  logic                  rd_gnt_i,
    input  logic                  rd_rvalid_i,
    input  logic [VB-1:0]         rd_rdata_i,
    // memory write port (W bytes, byte enables)
    output logic                  wr_req_o,
    output logic [MEM_ADDR_W-1:0] wr_addr_o,
    output logic [W-1:0]          wr_be_o,
    output logic [VB-1:0]         wr_wdata_o,
    input  logic                  wr_gnt_i,
    input  logic                  wr_done_i,
    input  logic                  bus_err_i,
    output logic                  flush_o,
    output logic                  idle_o,         // no run, and nothing in flight in the core or ext_pending_i
`ifndef GML_NO_PORT_DEFAULTS
    input  logic                  ext_pending_i = 1'b0,
    input  logic                  test_en_i     = 1'b0
`else
    input  logic                  ext_pending_i,
    input  logic                  test_en_i
`endif
);
  logic                    start, abort, busy, core_pending, done, error, core_clk;
  logic [3:0]              err_code;
  logic [PROG_BYTES*8-1:0] prog;
  logic [HI_W-1:0]         addr_hi;
  logic [31:0]             core_rd_addr, core_wr_addr;
  logic [gml_pkg::NUM_CFG*32-1:0] cfg;
  logic [31:0]             p_cyc, p_ret, p_beat, p_rd, p_wr;

  if (ROOT_CG) begin : g_root_cg
    logic [2:0] hold_q;
    logic       core_active, core_en;
    assign core_active = start || abort || busy || core_pending || done;
    assign core_en     = !rst_ni || core_active || (hold_q != 3'd0);
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni)          hold_q <= 3'd5;
      else if (core_active) hold_q <= 3'd5;
      else if (hold_q != 0) hold_q <= hold_q - 3'd1;
    end
    gml_cg #(.EN(CLK_GATE)) u_cg_core (.clk_i, .en_i(core_en), .test_en_i, .gclk_o(core_clk));
  end else begin : g_no_root_cg
    assign core_clk = clk_i;
  end

  gml_regs #(.T(T), .BANKS(BANKS), .K_DEPTH(K_DEPTH), .FIFO_DEPTH(FIFO_DEPTH), .MACQ_DEPTH(MACQ_DEPTH),
             .SHARED_PORT(SHARED_PORT), .PROG_BYTES(PROG_BYTES), .CLK_GATE(CLK_GATE),
             .MEM_ADDR_W(MEM_ADDR_W), .WR_ACK(WR_ACK),
             .WR_OUT_MAX(WR_OUT_MAX), .PANEL_BYTES(PANEL_BYTES), .MAC_PIPE(MAC_PIPE), .PERF(PERF),
             .EPI_LANES(EPI_LANES), .LOAD_C(LOAD_C), .ARITY(ARITY)) u_regs (
      .clk_i, .rst_ni, .test_en_i,
      .reg_req_i, .reg_gnt_o, .reg_addr_i, .reg_we_i, .reg_be_i, .reg_wdata_i,
      .reg_rvalid_o, .reg_rdata_o, .irq_o,
      .start_o(start), .abort_o(abort), .prog_o(prog), .addr_hi_o(addr_hi),
      .busy_i(busy), .pending_i(core_pending || ext_pending_i),
      .done_i(done), .error_i(error), .err_code_i(err_code), .bus_err_i, .cfg_i(cfg),
      .perf_i({p_wr, p_rd, p_beat, p_ret, p_cyc}));

  gml_core #(.T(T), .BANKS(BANKS), .K_DEPTH(K_DEPTH), .FIFO_DEPTH(FIFO_DEPTH), .MACQ_DEPTH(MACQ_DEPTH),
             .SHARED_PORT(SHARED_PORT), .PROG_BYTES(PROG_BYTES),
             .CLK_GATE(CLK_GATE), .WR_ACK(WR_ACK), .WR_OUT_MAX(WR_OUT_MAX),
             .PANEL_BYTES(PANEL_BYTES), .MAC_PIPE(MAC_PIPE), .PERF(PERF),
             .EPI_LANES(EPI_LANES), .LOAD_C(LOAD_C), .ARITY(ARITY)) u_core (
      .clk_i(core_clk), .rst_ni, .test_en_i,
      .start_i(start), .abort_i(abort), .prog_i(prog),
      .clear_o(flush_o), .busy_o(busy), .pending_o(core_pending),
      .done_o(done), .error_o(error), .err_code_o(err_code), .cfg_o(cfg),
      .perf_cycles_o(p_cyc), .perf_instret_o(p_ret), .perf_beats_o(p_beat),
      .perf_reads_o(p_rd), .perf_writes_o(p_wr),
      .rd_req_o, .rd_addr_o(core_rd_addr), .rd_gnt_i, .rd_rvalid_i, .rd_rdata_i,
      .wr_req_o, .wr_addr_o(core_wr_addr), .wr_be_o, .wr_wdata_o, .wr_gnt_i, .wr_done_i);

  assign idle_o = !busy && !core_pending && !ext_pending_i && !start;   // start: registered CTRL (gml_regs)

  if (MEM_ADDR_W > 32) begin : g_ext_addr
    assign rd_addr_o = {addr_hi, core_rd_addr};
    assign wr_addr_o = {addr_hi, core_wr_addr};
  end else begin : g_addr32
    assign rd_addr_o = core_rd_addr;
    assign wr_addr_o = core_wr_addr;
    /* verilator lint_off UNUSEDSIGNAL */
    logic unused_addr_hi;
    assign unused_addr_hi = ^addr_hi;
    /* verilator lint_on UNUSEDSIGNAL */
  end

  generate
    if (T < 4 || T > 128 || (T & (T - 1)) != 0) begin : g_bad_t
      $error("gml_top: T must be a power of two in [4, 128]");
    end
    if (K_DEPTH != 1 && K_DEPTH != 2) begin : g_bad_kdepth
      $error("gml_top: K_DEPTH must be 1 or 2");
    end
    if (FIFO_DEPTH < 2 || FIFO_DEPTH > 255) begin : g_bad_fifo
      $error("gml_top: FIFO_DEPTH must be in [2, 255]");
    end
    if (MACQ_DEPTH < 1 || MACQ_DEPTH > 15) begin : g_bad_macq
      $error("gml_top: MACQ_DEPTH must be in [1, 15]");
    end
    if (PROG_BYTES < 50 || PROG_BYTES > 1020 || (PROG_BYTES % 4) != 0) begin : g_bad_prog
      $error("gml_top: PROG_BYTES must be in [50, 1020] and a multiple of 4");
    end
    if (PANEL_BYTES < 0 || (PANEL_BYTES % W) != 0) begin : g_bad_panel
      $error("gml_top: PANEL_BYTES must be a non-negative multiple of 2*T*K_DEPTH");
    end
    if (WR_OUT_MAX < 1) begin : g_bad_wrout
      $error("gml_top: WR_OUT_MAX must be at least 1");
    end
    if (PANEL_BYTES / W > 4095) begin : g_bad_panel_rep
      $error("gml_top: PANEL_BYTES / W must fit HW_CONFIG2[31:20] (at most 4095)");
    end
    if (MAC_PIPE != 1 && MAC_PIPE != 2 && MAC_PIPE != 3) begin : g_bad_macpipe
      $error("gml_top: MAC_PIPE must be 1, 2 or 3");
    end
    if (EPI_LANES < 0 || (EPI_LANES > 0 && (EPI_LANES > T || (EPI_LANES & (EPI_LANES - 1)) != 0))) begin : g_bad_epi
      $error("gml_top: EPI_LANES must be 0 or a power of two in [1, T]");
    end
    if (MEM_ADDR_W < 32 || MEM_ADDR_W > 64) begin : g_bad_maddr
      $error("gml_top: MEM_ADDR_W must be in [32, 64]");
    end
    if (BANKS != 1 && BANKS != 2) begin : g_bad_banks
      $error("gml_top: BANKS must be 1 or 2");
    end
  endgenerate

endmodule
