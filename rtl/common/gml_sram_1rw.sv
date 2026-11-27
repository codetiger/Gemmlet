// SPDX-FileCopyrightText: 2026 Harishankar Narayanan
// SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
//
// Portable single-port synchronous 1RW SRAM wrapper for the stream panel buffer (spec 10.9).
//
// Protocol:
//   * Single read/write port (gml_stream guarantees writes and replay reads never coincide).
//   * When req_i && we_i, wdata_i is written to addr_i on posedge clk_i.
//   * When req_i && !we_i, rdata_o presents mem[addr_i] after posedge clk_i (1-cycle read latency).
//
// Targets:
//   * GML_SRAM_SKY130 : SkyWater 130 nm OpenRAM sky130_sram_1rw1r_128x256_8 (port 1 tied off).
//   * GML_SRAM_ASAP7  : ASAP7 7 nm FakeRAM single-port macros (fakeram7_128x64, fakeram_256x128,
//                       fakeram7_64x256, fakeram7_256x256).
//   * FORMAL / GML_SRAM_FLOPS / DEPTH <= 8 : clock-gated register array (gml_cg).
//   * Default         : behavioral synchronous 1RW RAM (infers FPGA Block RAM on ECP5 / Gowin).

module gml_sram_1rw #(
    parameter int DEPTH    = 64,
    parameter int WIDTH    = 128,
    parameter bit CLK_GATE = 1'b1,
    localparam int AW      = (DEPTH > 1) ? $clog2(DEPTH) : 1
) (
    input  logic             clk_i,
    input  logic             req_i,
    input  logic             we_i,
    input  logic [AW-1:0]    addr_i,
    input  logic [WIDTH-1:0] wdata_i,
    output logic [WIDTH-1:0] rdata_o,
`ifndef GML_NO_PORT_DEFAULTS
    input  logic             test_en_i = 1'b0
`else
    input  logic             test_en_i
`endif
);

`ifdef GML_SRAM_SKY130
  /* verilator lint_off UNUSEDSIGNAL */
  logic unused_sky_cg;
  assign unused_sky_cg = ^{CLK_GATE, test_en_i};
  /* verilator lint_on UNUSEDSIGNAL */
  localparam int BANKS_W = WIDTH / 128;
  generate
    if ((WIDTH % 128) != 0 || DEPTH > 256) begin : g_bad_sky130
      $error("gml_sram_1rw: GML_SRAM_SKY130 supports WIDTH = 128*k and DEPTH <= 256");
    end
  endgenerate
  logic [7:0] sram_addr;
  assign sram_addr = 8'(addr_i);
  for (genvar b = 0; b < BANKS_W; b++) begin : g_sky_bank
    /* verilator lint_off PINCONNECTEMPTY */
    sky130_sram_1rw1r_128x256_8 u_sram (
        .clk0   (clk_i),
        .csb0   (!req_i),
        .web0   (!we_i),
        .wmask0 (16'hFFFF),
        .addr0  (sram_addr),
        .din0   (wdata_i[b*128 +: 128]),
        .dout0  (rdata_o[b*128 +: 128]),
        .clk1   (1'b0),
        .csb1   (1'b1),
        .addr1  (8'd0),
        .dout1  ()
    );
    /* verilator lint_on PINCONNECTEMPTY */
  end

`elsif GML_SRAM_ASAP7
  /* verilator lint_off UNUSEDSIGNAL */
  logic unused_asap_cg;
  assign unused_asap_cg = ^{CLK_GATE, test_en_i};
  /* verilator lint_on UNUSEDSIGNAL */
  generate
    if (WIDTH == 128 && DEPTH <= 128) begin : g_asap_128x128
      logic [6:0] a7;
      assign a7 = 7'(addr_i);
      for (genvar b = 0; b < 2; b++) begin : g_half
        fakeram7_128x64 u_sram (
            .rd_out  (rdata_o[b*64 +: 64]),
            .addr_in (a7),
            .we_in   (we_i),
            .wd_in   (wdata_i[b*64 +: 64]),
            .clk     (clk_i),
            .ce_in   (req_i)
        );
      end
    end else if (WIDTH == 128 && DEPTH <= 256) begin : g_asap_256x128
      logic [7:0] a8;
      assign a8 = 8'(addr_i);
      fakeram_256x128 u_sram (
          .rd_out  (rdata_o),
          .addr_in (a8),
          .we_in   (we_i),
          .wd_in   (wdata_i),
          .clk     (clk_i),
          .ce_in   (req_i)
      );
    end else if (WIDTH == 256 && DEPTH <= 64) begin : g_asap_64x256
      logic [5:0] a6;
      assign a6 = 6'(addr_i);
      fakeram7_64x256 u_sram (
          .rd_out  (rdata_o),
          .addr_in (a6),
          .we_in   (we_i),
          .wd_in   (wdata_i),
          .clk     (clk_i),
          .ce_in   (req_i)
      );
    end else if (WIDTH == 256 && DEPTH <= 256) begin : g_asap_256x256
      logic [7:0] a8;
      assign a8 = 8'(addr_i);
      fakeram7_256x256 u_sram (
          .rd_out  (rdata_o),
          .addr_in (a8),
          .we_in   (we_i),
          .wd_in   (wdata_i),
          .clk     (clk_i),
          .ce_in   (req_i)
      );
    end else begin : g_bad_asap7
      $error("gml_sram_1rw: unsupported (WIDTH, DEPTH) for GML_SRAM_ASAP7");
    end
  endgenerate

`elsif FORMAL
  logic [DEPTH-1:0][WIDTH-1:0] mem_q;
  logic [WIDTH-1:0]            rdata_q;
  logic                        rd_en, gclk_rd;
  for (genvar i = 0; i < DEPTH; i++) begin : g_f_e
    logic             we, gclk;
    logic [WIDTH-1:0] q;
    assign we = req_i && we_i && (32'(addr_i) == i);
    gml_cg #(.EN(CLK_GATE)) u_cg (.clk_i, .en_i(we), .test_en_i, .gclk_o(gclk));
    always_ff @(posedge gclk) begin
      if (we || CLK_GATE) q <= wdata_i;
    end
    assign mem_q[i] = q;
  end
  assign rd_en = req_i && !we_i;
  gml_cg #(.EN(CLK_GATE)) u_cg_rd (.clk_i, .en_i(rd_en), .test_en_i, .gclk_o(gclk_rd));
  always_ff @(posedge gclk_rd) begin
    if (rd_en || CLK_GATE) rdata_q <= mem_q[addr_i];
  end
  assign rdata_o = rdata_q;

`elsif GML_SRAM_FLOPS
  logic [DEPTH-1:0][WIDTH-1:0] mem_q;
  logic [WIDTH-1:0]            rdata_q;
  logic                        rd_en, gclk_rd;
  for (genvar i = 0; i < DEPTH; i++) begin : g_fl_e
    logic             we, gclk;
    logic [WIDTH-1:0] q;
    assign we = req_i && we_i && (32'(addr_i) == i);
    gml_cg #(.EN(CLK_GATE)) u_cg (.clk_i, .en_i(we), .test_en_i, .gclk_o(gclk));
    always_ff @(posedge gclk) begin
      if (we || CLK_GATE) q <= wdata_i;
    end
    assign mem_q[i] = q;
  end
  assign rd_en = req_i && !we_i;
  gml_cg #(.EN(CLK_GATE)) u_cg_rd (.clk_i, .en_i(rd_en), .test_en_i, .gclk_o(gclk_rd));
  always_ff @(posedge gclk_rd) begin
    if (rd_en || CLK_GATE) rdata_q <= mem_q[addr_i];
  end
  assign rdata_o = rdata_q;

`else
  if (DEPTH <= 8) begin : g_small_flops
    logic [DEPTH-1:0][WIDTH-1:0] mem_q;
    logic [WIDTH-1:0]            rdata_q;
    logic                        rd_en, gclk_rd;
    for (genvar i = 0; i < DEPTH; i++) begin : g_e
      logic             we, gclk;
      logic [WIDTH-1:0] q;
      assign we = req_i && we_i && (32'(addr_i) == i);
      gml_cg #(.EN(CLK_GATE)) u_cg (.clk_i, .en_i(we), .test_en_i, .gclk_o(gclk));
      always_ff @(posedge gclk) begin
        if (we || CLK_GATE) q <= wdata_i;
      end
      assign mem_q[i] = q;
    end
    assign rd_en = req_i && !we_i;
    gml_cg #(.EN(CLK_GATE)) u_cg_rd (.clk_i, .en_i(rd_en), .test_en_i, .gclk_o(gclk_rd));
    always_ff @(posedge gclk_rd) begin
      if (rd_en || CLK_GATE) rdata_q <= mem_q[addr_i];
    end
    assign rdata_o = rdata_q;
  end else begin : g_bram
    /* verilator lint_off UNUSEDSIGNAL */
    logic unused_bram;
    assign unused_bram = ^{CLK_GATE, test_en_i};
    /* verilator lint_on UNUSEDSIGNAL */
    logic [WIDTH-1:0] mem [0:DEPTH-1];
    logic [WIDTH-1:0] rdata_q;
    always_ff @(posedge clk_i) begin
      if (req_i) begin
        if (we_i) mem[addr_i] <= wdata_i;
        else      rdata_q     <= mem[addr_i];
      end
    end
    assign rdata_o = rdata_q;
  end
`endif

endmodule
