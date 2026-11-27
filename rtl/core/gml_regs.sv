// SPDX-FileCopyrightText: 2026 Harishankar Narayanan
// SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
//
// Host register port (spec 6.4). 32-bit OBI-style slave: req/gnt, response one cycle later.
//
//   0x000 ID          RO  0x474D_0001 ("GM", register-map version 1)
//   0x004 HW_CONFIG   RO  [7:0] T, [15:8] FIFO_DEPTH, [19:16] MACQ_DEPTH, [20] SHARED_PORT,
//                         [21] ADDR_HI (MEM_ADDR_W > 32), [22] SINGLE_BANK (BANKS == 1),
//                         [23] CHAIN_C (MODE[12], K_DEPTH == 1), [31:24] PROG_BYTES / 4.  W = 2*T*K_DEPTH.
//   0x008 CTRL        WO  bit 0 START, bit 1 ABORT
//   0x00C STATUS      RO  bit 0 BUSY, bit 1 DONE (sticky until START), bit 2 ERROR, bit 3 BUS_ERR
//                         (an interconnect error response since START, sticky), bit 4 PENDING
//                         (busy, or reads/writes/pipeline still draining), [11:8] error code
//   0x010 IRQ_EN      RW  bit 0 done, bit 1 error, bit 2 bus error
//   0x014 IRQ_STATUS  RW1C bit 0 done, bit 1 error, bit 2 bus error
//   0x018 HW_CONFIG2  RO  [0] column walk (MODE[8]), [1] epilogue (MODE[9]), [2] single rounding
//                         (MODE[10]), [3] 4-bit B (MODE[11], K_DEPTH == 1), [4] PERF, [5] WR_ACK,
//                         [6] carry-save (ACC_FORM), [7] MAC_PIPE == 1, [15:8] WR_OUT_MAX,
//                         [19:16] log2 EPI_LANES, [31:20] PANEL_BYTES / W
//   0x01C ADDR_HI     RW  upper physical address bits [MEM_ADDR_W-1:32] when MEM_ADDR_W > 32 (idle-writable)
//   0x020-0x030 PERF_CYCLES, PERF_INSTRET, PERF_BEATS, PERF_READS, PERF_WRITES   RO
//   0x034 HW_CONFIG3  RO  [0] LOAD_C (OP_LOAD_C 0xA), [2:1] log2 K_DEPTH, [3] MAC_PIPE == 3,
//                         [4] HAS_MEM_ATTR (0x038 writable), [10:5] USER_W (0..32 bits at 0x03C)
//   0x038 MEM_ATTR    RW  idle-writable AXI4 bus attributes when HAS_MEM_ATTR:
//                         [2:0] AxPROT, [7:4] AxCACHE, [11:8] AxQOS, [15:12] AxREGION
//   0x03C MEM_USER    RW  idle-writable AxUSER sideband [USER_W-1:0] when USER_W > 0
//   0x040-0x064 CFG[0..9]   RO  configuration registers as last written by the program
//   0x100-       PROG       WO  program buffer (PROG_BYTES bytes, byte enables honoured; ignored while BUSY)

module gml_regs #(
    parameter int T              = 8,
    parameter int BANKS          = 2,
    parameter int K_DEPTH        = 1,
    parameter int FIFO_DEPTH     = 8,
    parameter int MACQ_DEPTH     = 4,
    parameter bit SHARED_PORT    = 1'b0,
    parameter int PROG_BYTES     = 64,
    parameter bit CLK_GATE       = 1'b1,
    parameter int MEM_ADDR_W     = 32,
    parameter int ACC_FORM       = gml_pkg::ACC_CPA,
    parameter bit WR_ACK         = 1'b0,
    parameter int WR_OUT_MAX     = 15,
    parameter int PANEL_BYTES    = 0,
    parameter int MAC_PIPE       = 2,
    parameter bit PERF           = 1'b1,
    parameter int EPI_LANES      = 0,
    parameter bit LOAD_C         = 1'b1,
    parameter bit HAS_MEM_ATTR   = 1'b0,
    parameter int USER_W         = 0,
    parameter int AXPROT         = 0,
    parameter int AXCACHE        = 0,
    parameter int AXQOS          = 0,
    parameter int AXREGION       = 0,
    parameter int AXUSER         = 0,
    localparam int HI_W = (MEM_ADDR_W > 32) ? (MEM_ADDR_W - 32) : 1,
    localparam int UW   = (USER_W > 0) ? USER_W : 1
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
    // core + bus attributes
    output logic                    start_o,
    output logic                    abort_o,
    output logic [PROG_BYTES*8-1:0] prog_o,
    output logic [HI_W-1:0]         addr_hi_o,
    output logic [15:0]             mem_attr_o,   // {region[3:0], qos[3:0], cache[3:0], 1'b0, prot[2:0]}
    output logic [UW-1:0]           mem_user_o,
    input  logic                    busy_i,
    input  logic                    pending_i,
    input  logic                    done_i,
    input  logic                    error_i,
    input  logic [3:0]              err_code_i,
    input  logic                    bus_err_i,
    input  logic [gml_pkg::NUM_CFG*32-1:0] cfg_i,
    input  logic [5*32-1:0]         perf_i,
`ifndef GML_NO_PORT_DEFAULTS
    input  logic                    test_en_i = 1'b0
`else
    input  logic                    test_en_i
`endif
);
  localparam int W           = 2 * T * K_DEPTH;
  localparam bit HAS_HI      = MEM_ADDR_W > 32;
  localparam bit SINGLE_BANK = BANKS == 1;
  localparam bit CHAIN_SUP   = K_DEPTH == 1;
  localparam bit INT4_SUP    = K_DEPTH == 1;
  localparam logic [31:0] ID = 32'h474D_0001;
  localparam logic [31:0] HW_CONFIG = {8'(PROG_BYTES / 4), CHAIN_SUP, SINGLE_BANK, HAS_HI, SHARED_PORT,
                                       4'(MACQ_DEPTH), 8'(FIFO_DEPTH), 8'(T)};
  localparam int WR_OUT_REP = WR_OUT_MAX > 255 ? 255 : WR_OUT_MAX;
  localparam bit EPI = EPI_LANES > 0;
  localparam logic [31:0] HW_CONFIG2 = {12'(PANEL_BYTES / W), 4'(EPI ? $clog2(EPI_LANES) : 0),
                                        8'(WR_OUT_REP), MAC_PIPE == 1, ACC_FORM == gml_pkg::ACC_CSA,
                                        WR_ACK, PERF, INT4_SUP, EPI, EPI, 1'b1};
  localparam logic [31:0] HW_CONFIG3 = {21'd0, 6'(USER_W), HAS_MEM_ATTR, MAC_PIPE == 3,
                                        2'($clog2(K_DEPTH)), LOAD_C};

  logic [PROG_BYTES*8-1:0] prog_q;
  logic       done_q, bus_err_q;
  logic [2:0] irq_en_q, irq_st_q;
  logic       rvalid_q;
  logic [31:0] rdata_q, addr_hi_rd, mem_attr_rd, mem_user_rd;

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

  localparam logic [15:0] ATTR_RST = {4'(AXREGION), 4'(AXQOS), 4'(AXCACHE), 1'b0, 3'(AXPROT)};
  if (HAS_MEM_ATTR) begin : g_mem_attr
    localparam logic [15:0] ATTR_MSK = 16'hFFF7;
    logic [15:0] attr_q;
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        attr_q <= ATTR_RST;
      end else if (wr && !busy_i && !pending_i && addr_w == 12'h038) begin
        if (reg_be_i[0]) attr_q[7:0]  <= reg_wdata_i[7:0]  & ATTR_MSK[7:0];
        if (reg_be_i[1]) attr_q[15:8] <= reg_wdata_i[15:8] & ATTR_MSK[15:8];
      end
    end
    assign mem_attr_o  = attr_q;
    assign mem_attr_rd = {16'd0, attr_q};
  end else begin : g_no_mem_attr
    assign mem_attr_o  = ATTR_RST;
    assign mem_attr_rd = 32'd0;
  end

  if (USER_W > 0) begin : g_mem_user
    localparam logic [31:0] AXUSER_BITS = 32'(AXUSER);
    logic [UW-1:0] user_q;
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        user_q <= AXUSER_BITS[UW-1:0];
      end else if (wr && !busy_i && !pending_i && addr_w == 12'h03C) begin
        for (int b = 0; b < UW; b++) begin
          if (reg_be_i[b / 8]) user_q[b] <= reg_wdata_i[b];
        end
      end
    end
    assign mem_user_o  = user_q;
    assign mem_user_rd = 32'(user_q);
  end else begin : g_no_mem_user
    assign mem_user_o  = '0;
    assign mem_user_rd = 32'd0;
  end

  logic prog_wr, gclk_prog;
  assign prog_wr = wr && !busy_i && addr_w >= 12'h100 && 32'(addr_w) < (32'h100 + PROG_BYTES);
  gml_cg #(.EN(CLK_GATE)) u_cg_prog (.clk_i, .en_i(prog_wr), .test_en_i, .gclk_o(gclk_prog));
  for (genvar k = 0; k < PROG_BYTES; k++) begin : g_prog
    logic       we, gclk;
    logic [7:0] q;
    assign we = prog_wr && 32'(addr_w) == (32'h100 + (k & ~3)) && reg_be_i[k[1:0]];
    gml_cg #(.EN(CLK_GATE)) u_cg (.clk_i(gclk_prog), .en_i(we), .test_en_i, .gclk_o(gclk));
    always_ff @(posedge gclk) begin
      if (we || CLK_GATE) q <= reg_wdata_i[8 * k[1:0] +: 8];
    end
    assign prog_q[8*k +: 8] = q;
  end

  assign start_o = wr && reg_be_i[0] && addr_w == 12'h008 && reg_wdata_i[0] && !reg_wdata_i[1] && !busy_i;
  assign abort_o = wr && reg_be_i[0] && addr_w == 12'h008 && reg_wdata_i[1];
  assign prog_o  = prog_q;

  logic [2:0] irq_set, irq_clr;
  assign irq_set = {bus_err_i, done_i && error_i, done_i};
  assign irq_clr = (wr && reg_be_i[0] && addr_w == 12'h014) ? reg_wdata_i[2:0] : 3'b0;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      done_q <= 1'b0; bus_err_q <= 1'b0; irq_en_q <= '0; irq_st_q <= '0; rvalid_q <= 1'b0; rdata_q <= '0;
    end else begin
      if (start_o || abort_o) done_q <= 1'b0;
      else if (done_i)        done_q <= 1'b1;
      if (start_o)            bus_err_q <= 1'b0;
      else if (bus_err_i)     bus_err_q <= 1'b1;
      if (wr && reg_be_i[0] && addr_w == 12'h010) irq_en_q <= reg_wdata_i[2:0];
      irq_st_q <= (irq_st_q & ~irq_clr) | irq_set;

      rvalid_q <= reg_req_i;
      if (rd) begin
        rdata_q <= 32'd0;
        case (addr_w)
          12'h000: rdata_q <= ID;
          12'h004: rdata_q <= HW_CONFIG;
          12'h00C: rdata_q <= {20'd0, err_code_i, 3'd0, pending_i, bus_err_q, error_i, done_q, busy_i};
          12'h010: rdata_q <= {29'd0, irq_en_q};
          12'h014: rdata_q <= {29'd0, irq_st_q};
          12'h018: rdata_q <= HW_CONFIG2;
          12'h01C: rdata_q <= addr_hi_rd;
          12'h020: rdata_q <= perf_i[0*32 +: 32];
          12'h024: rdata_q <= perf_i[1*32 +: 32];
          12'h028: rdata_q <= perf_i[2*32 +: 32];
          12'h02C: rdata_q <= perf_i[3*32 +: 32];
          12'h030: rdata_q <= perf_i[4*32 +: 32];
          12'h034: rdata_q <= HW_CONFIG3;
          12'h038: rdata_q <= mem_attr_rd;
          12'h03C: rdata_q <= mem_user_rd;
          default: begin
            if (addr_w >= 12'h040 && 32'(addr_w) < 32'h040 + 4 * gml_pkg::NUM_CFG)
              rdata_q <= cfg_i[32'(addr_w[5:2]) * 32 +: 32];
          end
        endcase
      end
    end
  end

  assign reg_rvalid_o = rvalid_q;
  assign reg_rdata_o  = rdata_q;
  assign irq_o        = |(irq_st_q & irq_en_q);

  /* verilator lint_off UNUSEDSIGNAL */
  logic unused_addr_lo;
  assign unused_addr_lo = ^reg_addr_i[1:0];
  /* verilator lint_on UNUSEDSIGNAL */

endmodule
