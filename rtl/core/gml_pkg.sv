// SPDX-FileCopyrightText: 2026 Harishankar Narayanan
// SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
//
// Gemmlet shared definitions: opcodes, config register indices, internal command formats.
// Spec: docs/specification.md section 6.

package gml_pkg;

  // ---- opcodes (instruction byte = opcode[7:4] | arg[3:0]) ----
  localparam logic [3:0] OP_NOP      = 4'h0;
  localparam logic [3:0] OP_CFG      = 4'h1;  // followed by imm32, little-endian
  localparam logic [3:0] OP_STREAM_A = 4'h2;
  localparam logic [3:0] OP_STREAM_B = 4'h3;
  localparam logic [3:0] OP_ZERO_C   = 4'h4;
  localparam logic [3:0] OP_VOUTER   = 4'h5;  // arg[3] AUTO, else arg[1] full rows, arg[0] full cols
  localparam logic [3:0] OP_SWAP_C   = 4'h6;
  localparam logic [3:0] OP_LOOP_K   = 4'h7;
  localparam logic [3:0] OP_LOOP_T   = 4'h8;
  localparam logic [3:0] OP_FENCE    = 4'h9;
  localparam logic [3:0] OP_LOAD_C   = 4'hA;  // load tile's int32 C from (C_BASE, C_LD) into active bank

  // ---- config registers ----
  localparam int CFG_A_BASE = 0;
  localparam int CFG_B_BASE = 1;
  localparam int CFG_C_BASE = 2;
  localparam int CFG_C_LD   = 3;
  localparam int CFG_K      = 4;
  localparam int CFG_M      = 5;
  localparam int CFG_N      = 6;
  localparam int CFG_MODE   = 7;
  localparam int CFG_EPI_BASE = 8;     // epilogue parameter table (spec 10.1)
  localparam int CFG_EPI_OUT  = 9;     // {act_max, act_min, zp_out} int8, [31:24] reserved
  localparam int NUM_CFG      = 10;
  localparam int EPI_WORDS    = 5;     // port words per tile column of the parameter table

  // ---- MODE register bits (CFG_MODE, spec 6.1, 10.1) ----
  localparam int MODE_A_SIGNED  = 0;
  localparam int MODE_B_SIGNED  = 1;
  localparam int MODE_OUT_INT8  = 2;   // 1: C written as int8, clip(acc >> shift, -128, 127), T lanes
  localparam int MODE_SHIFT_LSB = 3;   // MODE[7:3]: right shift (0..31) for int8 output
  localparam int MODE_WALK_COLS = 8;   // 1: LOOP_T walks down tile columns; the panel buffer keeps B
  localparam int MODE_EPI       = 9;   // 1: TFLite int8 epilogue in the drain (needs MODE_OUT_INT8)
  localparam int MODE_ROUND1    = 10;  // 1: epilogue single rounding, TFLITE_SINGLE_ROUNDING (needs MODE_EPI)
  localparam int MODE_B_INT4    = 11;  // 1: B is 4-bit, two columns per byte (int4 with MODE_B_SIGNED, else uint4)
  localparam int MODE_CHAIN_C   = 12;  // 1: write int8 C in next layer's A-panel order (needs MODE_OUT_INT8)
  localparam int MODE_RSVD_LSB  = 13;  // MODE[31:13] reserved (ERR_CFG_VAL)

  // ---- formal-only feature cuts (gml_core FORMAL_CUT, 0 in every build) ----
  // A set bit reserves a feature in a core proof whose PDR does not converge with it live; other
  // tasks of verif/formal/gml_core.sby prove the core with it (spec 11.1).
  localparam int FCUT_WALK     = 0;   // MODE[8] reserved
  localparam int FCUT_EPI      = 1;   // MODE[9], MODE[10] reserved; read tags without parameter slots
  localparam int FCUT_INT4     = 2;   // MODE[11] reserved
  localparam int FCUT_CHAIN    = 3;   // MODE[12] reserved
  localparam int FCUT_DEADLOCK = 4;   // v1.0 error rules: ERR_OPERAND only on a full MAC queue, and
                                      // SWAP_C with M or N = 0 is not an error

  // ---- error codes (STATUS.err_code; the full list of causes is in spec 6.4) ----
  localparam logic [3:0] ERR_NONE      = 4'd0;
  localparam logic [3:0] ERR_OPCODE    = 4'd1;  // undefined opcode or non-zero reserved argument bits
  localparam logic [3:0] ERR_CFG_REG   = 4'd2;  // CFG to a register index >= NUM_CFG
  localparam logic [3:0] ERR_LOOP      = 4'd3;  // loop body or nesting rules broken, or a second LOOP_T
  localparam logic [3:0] ERR_CFG_LOOP  = 4'd4;  // CFG inside a loop body
  localparam logic [3:0] ERR_PC        = 4'd5;  // instruction or skipped loop runs past the program buffer
  localparam logic [3:0] ERR_ALIGN     = 4'd6;  // misaligned base address, C_LD or EPI_BASE
  localparam logic [3:0] ERR_CFG_VAL   = 4'd7;  // invalid CFG value or MODE combination
  localparam logic [3:0] ERR_OPERAND   = 4'd8;  // leftover operands at FENCE, or no further progress possible

  // ---- MAC command queue entry (front end -> MAC unit) ----
  typedef enum logic [1:0] {
    MC_ZERO = 2'd0,
    MC_SWAP = 2'd1,
    MC_MAC  = 2'd2,
    MC_LOAD = 2'd3
  } mcmd_kind_e;

  typedef struct packed {
    mcmd_kind_e  kind;
    logic        rfull;    // MAC: T rows (else T/2)
    logic        cfull;    // MAC: T cols (else T/2)
    logic [31:0] c_addr;   // SWAP: address of the finished tile's C[0][0]
    logic [7:0]  rows;     // SWAP: valid rows in the finished tile (1..T)
    logic [7:0]  cols;     // SWAP: valid cols in the finished tile (1..T)
  } mcmd_t;
  localparam int MCMD_W = 2 + 1 + 1 + 32 + 8 + 8;   // $bits(mcmd_t); Yosys can't take $bits of a type

  // ---- stream command queue entry (front end -> stream engine) ----
  typedef struct packed {
    logic [31:0] addr;     // first byte of the panel
    logic [31:0] vecs;     // panel length in port words
  } scmd_t;
  localparam int SCMD_W = 64;                       // $bits(scmd_t)

endpackage
