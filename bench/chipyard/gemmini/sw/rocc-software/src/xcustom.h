// SPDX-FileCopyrightText: 2026 Harishankar Narayanan
// SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
//
// RoCC custom-instruction macros, written for this repository from the RoCC encoding (an R-type
// instruction on major opcode custom-0..3; funct3 = {xd, xs1, xs2}; funct7 = the accelerator's
// function). It stands in for rocc-software/src/xcustom.h, which gemmini-rocc-tests includes but
// whose repository (github.com/ibm/rocc-software) no longer exists. Only the macros Gemmini's
// headers use are provided.
#ifndef GML_XCUSTOM_H
#define GML_XCUSTOM_H

#include <stdint.h>

#define XCUSTOM_OPCODE(x) ((x) == 0 ? 0x0b : (x) == 1 ? 0x2b : (x) == 2 ? 0x5b : 0x7b)

// Both macros expand to a block (Gemmini's headers use them with and without a semicolon).

// rs1 and rs2 read, no result (funct3 = 0b011, rd = x0).
#define ROCC_INSTRUCTION_0_R_R(x, rs1, rs2, funct)                                          \
    {                                                                                        \
        asm volatile(".insn r %0, 3, %1, x0, %2, %3" ::"i"(XCUSTOM_OPCODE(x)), "i"(funct),  \
                     "r"((uint64_t)(rs1)), "r"((uint64_t)(rs2))                              \
                     : "memory");                                                            \
    }

// rs1 and rs2 read, result in rd (funct3 = 0b111).
#define ROCC_INSTRUCTION(x, rd, rs1, rs2, funct)                                            \
    {                                                                                        \
        asm volatile(".insn r %1, 7, %2, %0, %3, %4"                                        \
                     : "=r"(rd)                                                              \
                     : "i"(XCUSTOM_OPCODE(x)), "i"(funct), "r"((uint64_t)(rs1)),            \
                       "r"((uint64_t)(rs2))                                                  \
                     : "memory");                                                            \
    }

#endif
