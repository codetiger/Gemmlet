// SPDX-FileCopyrightText: 2026 Harishankar Narayanan
// SPDX-License-Identifier: Apache-2.0 WITH SHL-2.1
//
// Host register port (spec 6.4). 32-bit OBI-style slave: req/gnt, response one cycle later.
//
//   0x000 ID          RO  0x474D_0001 ("GM", register-map version 1)
//   0x004 HW_CONFIG   RO  [7:0] T, [15:8] FIFO_DEPTH, [19:16] MACQ_DEPTH, [20] SHARED_PORT,
//                         [21] ADDR_HI (MEM_ADDR_W > 32), [22] SINGLE_BANK (BANKS == 1),
//                         [23] CHAIN_C (MODE[12]), [31:24] PROG_BYTES / 4.  W = 2T bytes.
//   0x018 HW_CONFIG2  RO  build options and features: [0] column walk
//                         (MODE[8]), [1] epilogue (MODE[9]), [2] its single rounding (MODE[10]),
//                         [3] 4-bit B (MODE[11]), [4] PERF, [5] WR_ACK, [6] carry-save
//                         (ACC_FORM), [7] MAC_PIPE = 1, [15:8] WR_OUT_MAX, [19:16] log2 EPI_LANES,
//                         [31:20] PANEL_BYTES / W.  Other bits 0.
//   0x01C ADDR_HI     RW  upper physical address bits [MEM_ADDR_W-1:32] when MEM_ADDR_W > 32
//                         (writable while !BUSY && !PENDING; reads 0 when MEM_ADDR_W == 32)
//   0x008 CTRL        WO  bit 0 START, bit 1 ABORT
//   0x00C STATUS      RO  bit 0 BUSY, bit 1 DONE (sticky until START), bit 2 ERROR, bit 3 BUS_ERR
//                         (an interconnect error response since START, sticky), bit 4 PENDING
//                         (busy, or reads/writes/pipeline still draining), [11:8] error code
//   0x010 IRQ_EN      RW  bit 0 done, bit 1 error, bit 2 bus error
//   0x014 IRQ_STATUS  RW1C bit 0 done, bit 1 error, bit 2 bus error
//   0x020 PERF_CYCLES, 0x024 PERF_INSTRET, 0x028 PERF_BEATS, 0x02C PERF_READS, 0x030 PERF_WRITES   RO
//   0x040-0x064 CFG[0..9]   RO  configuration registers as last written by the program
//   0x100-       PROG        WO  program buffer (PROG_BYTES bytes, byte enables honoured; ignored while BUSY)

module gml_regs #(
    parameter int T           = 8,
    parameter int BANKS       = 2,
    parameter int FIFO_DEPTH  = 8,
    parameter int MACQ_DEPTH  = 4,
    parameter bit SHARED_PORT = 1'b0,
    parameter int PROG_BYTES  = 64,
    parameter bit CLK_GATE    = 1'b1,    // one clock gate per program-buffer byte (gml_cg)
    parameter int MEM_ADDR_W  = 32,      // memory address width [32, 64]; > 32 enables ADDR_HI (0x01C)
    // reported in HW_CONFIG2 only
    parameter int ACC_FORM    = gml_pkg::ACC_CPA,
    parameter bit WR_ACK      = 1'b0,
    parameter int WR_OUT_MAX  = 15,
    parameter int PANEL_BYTES = 0,
    parameter int MAC_PIPE    = 2,
    parameter bit PERF        = 1'b1,
    parameter int EPI_LANES   = 0,
    localparam int HI_W       = (MEM_ADDR_W > 32) ? (MEM_ADDR_W - 32) : 1
) (
    input  logic                    clk_i,
    input  logic                    rst_ni,
    // register port
    input  logic                    reg_req_i,
    output logic                    reg_gnt_o,
    input  logic [11:0]             reg_addr_i,
    input  logic                    reg_we_i,
    input  logic [3:0]              reg_be_i,
    input  logic [31:0]             reg_wdata_i,
    output logic                    reg_rvalid_o,
    output logic [31:0]             reg_rdata_o,
    output logic                    irq_o,
    // core
    output logic                    start_o,
    output logic                    abort_o,
    output logic [PROG_BYTES*8-1:0] prog_o,
    output logic [HI_W-1:0]         addr_hi_o,
    input  logic                    busy_i,
    input  logic                    pending_i,
    input  logic                    done_i,
    input  logic                    error_i,
    input  logic [3:0]              err_code_i,
    input  logic                    bus_err_i,   // pulse: an error response from the interconnect
    input  logic [gml_pkg::NUM_CFG*32-1:0] cfg_i,
    input  logic [5*32-1:0]         perf_i,      // {writes, reads, beats, instret, cycles}
`ifndef GML_NO_PORT_DEFAULTS
    input  logic                    test_en_i = 1'b0
`else
    input  logic                    test_en_i
`endif
);
  localparam bit HAS_HI = MEM_ADDR_W > 32;
  localparam bit SINGLE_BANK = BANKS == 1;
  localparam logic [31:0] ID = 32'h474D_0001;
  localparam logic [31:0] HW_CONFIG = {8'(PROG_BYTES / 4), 1'b1, SINGLE_BANK, HAS_HI, SHARED_PORT,
                                       4'(MACQ_DEPTH), 8'(FIFO_DEPTH), 8'(T)};
  localparam int WR_OUT_REP = WR_OUT_MAX > 255 ? 255 : WR_OUT_MAX;
  localparam bit EPI = EPI_LANES > 0;              // EPI_LANES = 0: no epilogue, [2:1] and [19:16] read 0
  localparam logic [31:0] HW_CONFIG2 = {12'(PANEL_BYTES / (2 * T)), 4'(EPI ? $clog2(EPI_LANES) : 0),
                                        8'(WR_OUT_REP), MAC_PIPE == 1, ACC_FORM == gml_pkg::ACC_CSA,
                                        WR_ACK, PERF, 1'b1, EPI, EPI, 1'b1};   // [3] MODE[11], [2] MODE[10]

  logic [PROG_BYTES*8-1:0] prog_q;
  logic       done_q, bus_err_q;
  logic [2:0] irq_en_q, irq_st_q;
  logic       rvalid_q;
  logic [31:0] rdata_q, addr_hi_rd;

  logic        wr, rd;
  logic [11:0] addr_w;
  assign reg_gnt_o = 1'b1;
  assign wr        = reg_req_i && reg_we_i;
  assign rd        = reg_req_i && !reg_we_i;
  assign addr_w    = {reg_addr_i[11:2], 2'b00};

  if (HAS_HI) begin : g_addr_hi
    logic [HI_W-1:0] addr_hi_q;
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        addr_hi_q <= '0;
      end else if (wr && !busy_i && !pending_i && addr_w == 12'h01C) begin
        for (int b = 0; b < HI_W; b++) begin
          if (reg_be_i[b / 8]) addr_hi_q[b] <= reg_wdata_i[b];
        end
      end
    end
    assign addr_hi_o  = addr_hi_q;
    assign addr_hi_rd = 32'(addr_hi_q);
  end else begin : g_no_addr_hi
    assign addr_hi_o  = '0;
    assign addr_hi_rd = 32'd0;
  end

  assign start_o = wr && addr_w == 12'h008 && reg_be_i[0] && reg_wdata_i[0];
  assign abort_o = wr && addr_w == 12'h008 && reg_be_i[0] && reg_wdata_i[1];

  logic [31:0] rdata;
  always_comb begin
    rdata = 32'd0;
    case (addr_w)
      12'h000: rdata = ID;
      12'h004: rdata = HW_CONFIG;
      12'h00C: rdata = {20'd0, err_code_i, 3'd0, pending_i, bus_err_q, error_i, done_q, busy_i};
      12'h010: rdata = {29'd0, irq_en_q};
      12'h014: rdata = {29'd0, irq_st_q};
      12'h018: rdata = HW_CONFIG2;
      12'h01C: rdata = addr_hi_rd;
      12'h020: rdata = perf_i[0*32 +: 32];
      12'h024: rdata = perf_i[1*32 +: 32];
      12'h028: rdata = perf_i[2*32 +: 32];
      12'h02C: rdata = perf_i[3*32 +: 32];
      12'h030: rdata = perf_i[4*32 +: 32];
      default: begin
        if (addr_w >= 12'h040 && 32'(addr_w) < 32'h40 + 4 * gml_pkg::NUM_CFG)
          rdata = cfg_i[32'(addr_w[5:2]) * 32 +: 32];
      end
    endcase
  end

  logic [2:0] irq_w1c, irq_set;
  assign irq_w1c = (wr && addr_w == 12'h014 && reg_be_i[0]) ? reg_wdata_i[2:0] : 3'b000;
  assign irq_set = {bus_err_i, done_i && error_i, done_i};

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      done_q <= 1'b0; bus_err_q <= 1'b0; irq_en_q <= '0; irq_st_q <= '0;
      rvalid_q <= 1'b0; rdata_q <= '0;
    end else begin
      rvalid_q <= reg_req_i;
      if (start_o && !busy_i) begin
        done_q    <= 1'b0;
        bus_err_q <= bus_err_i;
      end else begin
        if (done_i)    done_q    <= 1'b1;
        if (bus_err_i) bus_err_q <= 1'b1;
      end
      irq_st_q <= (irq_st_q & ~irq_w1c) | irq_set;
      if (wr && addr_w == 12'h010 && reg_be_i[0]) irq_en_q <= reg_wdata_i[2:0];
      if (rd) rdata_q <= rdata;
    end
  end

  // program buffer: byte i is written by a PROG write to word i / 4 with byte enable i % 4
  logic prog_wr;
  // ignored while BUSY: the loop buffer runs from here (spec 6.4)
  assign prog_wr = wr && !busy_i;
  // Two-level gating: the per-byte gates hang off one gate that opens only for a register write
  // while idle, so their clock pins leave the always-running clock tree (each byte's enable
  // implies prog_wr, so a byte still sees exactly its own writes; verif/formal/gml_cg.sby).
  logic gclk_prog;
  gml_cg #(.EN(CLK_GATE)) u_cg_prog (.clk_i, .en_i(prog_wr), .test_en_i, .gclk_o(gclk_prog));
  for (genvar i = 0; i < PROG_BYTES; i++) begin : g_prog
    logic       we, gclk;
    logic [7:0] q;
    assign we = prog_wr && 32'(reg_addr_i[11:2]) == 32'h40 + i / 4 && reg_be_i[i % 4];
    gml_cg #(.EN(CLK_GATE)) u_cg (.clk_i(gclk_prog), .en_i(we), .test_en_i, .gclk_o(gclk));
    always_ff @(posedge gclk or negedge rst_ni) begin
      if (!rst_ni)              q <= '0;
      else if (we || CLK_GATE)  q <= reg_wdata_i[(i % 4) * 8 +: 8];
    end
    assign prog_q[i*8 +: 8] = q;
  end

  assign prog_o       = prog_q;
  assign reg_rvalid_o = rvalid_q;
  assign reg_rdata_o  = rdata_q;
  assign irq_o        = |(irq_st_q & irq_en_q);

  /* verilator lint_off UNUSEDSIGNAL */
  logic unused_addr_lo;
  assign unused_addr_lo = ^reg_addr_i[1:0];
  /* verilator lint_on UNUSEDSIGNAL */

endmodule
