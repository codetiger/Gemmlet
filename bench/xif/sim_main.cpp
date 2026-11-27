// SPDX-FileCopyrightText: 2026 Harishankar Narayanan
// SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
//
// Verilator C++ driver for gml_cv32e40x_soc / gml_cva6_soc (bench/xif/).
#include <cstdint>
#include <cstdio>
#ifndef TOP_HEADER
#define TOP_HEADER "Vgml_cv32e40x_soc.h"
#endif
#ifndef TOP_CLASS
#define TOP_CLASS Vgml_cv32e40x_soc
#endif
#include TOP_HEADER
#include "verilated.h"

int main(int argc, char **argv) {
    Verilated::commandArgs(argc, argv);
    TOP_CLASS top;
    top.clk_i = 0;
    top.rst_ni = 0;
    for (int i = 0; i < 8; i++) {
        top.clk_i = !top.clk_i;
        top.eval();
    }
    top.rst_ni = 1;
    const uint64_t max_cycles = 2000000ULL;
    for (uint64_t cyc = 0; cyc < max_cycles; cyc++) {
        top.clk_i = 0;
        top.eval();
        top.clk_i = 1;
        top.eval();
        if (top.exit_valid_o) {
            int rc = static_cast<int>(top.exit_code_o);
            top.final();
            return rc;
        }
    }
    std::fprintf(stderr, "gml-xif: TIMEOUT after %llu cycles\n",
                 static_cast<unsigned long long>(max_cycles));
    top.final();
    return 2;
}
