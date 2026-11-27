// SPDX-FileCopyrightText: 2026 Harishankar Narayanan
// SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
//
// Verilator C++ harness for `vicuna_soc` (`bench/rvv/`): 256 KiB 128-bit 1-cycle SRAM (matching
// Gemmlet's reference SRAM latency 1 = model `mem_latency = 2`), MMIO window markers around the
// 64x64x64 int8->int32 GEMM (`0xFF000010`) for exact windowed SAIF dumping (`VerilatedSaifC`,
// 1 ps timescale, 1000 ps period = 500 ps half-period, rescaled by `power_rvv.py` to the flow
// clock) and exact vector SRAM read/write transaction counting (`vmem_rd_fire_o`/`vmem_wr_fire_o`).

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <vector>

#include "Vvicuna_soc.h"
#include "verilated.h"
#ifdef VM_TRACE_SAIF
#include "verilated_saif_c.h"
#endif

static constexpr uint32_t MEM_BYTES = 256 * 1024;
static constexpr uint64_t HALF_PS   = 500; // 1000 ps period in testbench, 1 ps SAIF timescale

int main(int argc, char **argv) {
  if (argc < 3) {
    std::fprintf(stderr, "usage: %s <fw.bin> <meta.json> [out.saif]\n", argv[0]);
    return 2;
  }
  Verilated::commandArgs(argc, argv);

  std::vector<uint8_t> mem(MEM_BYTES, 0);
  FILE *fp = std::fopen(argv[1], "rb");
  if (!fp) {
    std::perror("fopen fw.bin");
    return 2;
  }
  std::size_t nread = std::fread(mem.data(), 1, mem.size(), fp);
  std::fclose(fp);
  (void)nread;

  auto *top = new Vvicuna_soc;
#ifdef VM_TRACE_SAIF
  VerilatedSaifC *tfp = nullptr;
  if (argc >= 4 && argv[3][0] != '\0') {
    Verilated::traceEverOn(true);
    tfp = new VerilatedSaifC;
    top->trace(tfp, 99);
    tfp->open(argv[3]);
  }
#endif

  uint64_t sim_ps = 0;
  auto step_half = [&](int clk, bool trace_en) {
    top->clk_i = clk;
    top->eval();
#ifdef VM_TRACE_SAIF
    if (tfp && trace_en) {
      tfp->dump(sim_ps);
    }
#else
    (void)trace_en;
#endif
    sim_ps += HALF_PS;
  };

  top->rst_ni = 0;
  top->mem_rvalid_i = 0;
  top->mem_err_i = 0;
  for (int i = 0; i < 4; i++) top->mem_rdata_i[i] = 0;

  for (int i = 0; i < 10; i++) {
    step_half(1, false);
    step_half(0, false);
  }
  top->rst_ni = 1;

  bool in_window = false;
  uint64_t win_cycles = 0;
  uint64_t vmem_reads = 0;
  uint64_t vmem_writes = 0;
  int exit_code = 0;

  const uint64_t max_cycles = 2000000;
  for (uint64_t cyc = 0; cyc < max_cycles && exit_code == 0; cyc++) {
    // Evaluate combinational request before rising edge
    top->eval();
    bool req = top->mem_req_o != 0;
    uint32_t addr = top->mem_addr_o;
    uint32_t aligned = addr & ~0xFu;
    bool we = top->mem_we_o != 0;
    uint16_t be = top->mem_be_o;

    bool next_valid = false;
    bool next_err = false;
    uint32_t next_rdata[4] = {0, 0, 0, 0};

    if (req) {
      if (addr < MEM_BYTES) {
        next_valid = true;
        if (we) {
          for (int b = 0; b < 16; b++) {
            if (be & (1u << b)) {
              uint32_t w = top->mem_wdata_o[b / 4];
              mem[aligned + b] = static_cast<uint8_t>((w >> (8 * (b % 4))) & 0xFFu);
            }
          }
        }
        for (int w = 0; w < 4; w++) {
          uint32_t v = 0;
          for (int b = 0; b < 4; b++) {
            v |= static_cast<uint32_t>(mem[aligned + w * 4 + b]) << (8 * b);
          }
          next_rdata[w] = v;
        }
      } else {
        next_valid = true;
        uint32_t word_off = (addr & 0xFu) >> 2;
        uint32_t wval = top->mem_wdata_o[word_off];
        if (we && addr == 0xFF000000u) {
          std::putchar(static_cast<int>(wval & 0xFFu));
          std::fflush(stdout);
        } else if (we && addr == 0xFF000010u) {
          in_window = (wval != 0);
        } else if (we && addr == 0xFF000014u) {
          exit_code = static_cast<int>(wval);
        }
      }
    }

    if (in_window) {
      win_cycles++;
      if (top->vmem_rd_fire_o) vmem_reads++;
      if (top->vmem_wr_fire_o) vmem_writes++;
    }

    // Rising edge: sample request, then present 1-cycle SRAM response for the next cycle
    top->clk_i = 1;
    top->eval();
    top->mem_rvalid_i = next_valid ? 1 : 0;
    top->mem_err_i = next_err ? 1 : 0;
    for (int w = 0; w < 4; w++) top->mem_rdata_i[w] = next_rdata[w];
    top->eval();
#ifdef VM_TRACE_SAIF
    if (tfp && in_window) tfp->dump(sim_ps);
#endif
    sim_ps += HALF_PS;

    // Falling edge
    step_half(0, in_window);
  }

#ifdef VM_TRACE_SAIF
  if (tfp) {
    tfp->close();
    delete tfp;
  }
#endif
  delete top;

  if (exit_code != 1) {
    std::fprintf(stderr, "[rvv-sim] failed or timed out (exit_code=%d)\n", exit_code);
    return 1;
  }

  FILE *mf = std::fopen(argv[2], "w");
  if (!mf) {
    std::perror("fopen meta.json");
    return 2;
  }
  std::fprintf(
      mf,
      "{\n"
      "  \"m\": 64,\n"
      "  \"n\": 64,\n"
      "  \"k\": 64,\n"
      "  \"gemm_cycles\": %llu,\n"
      "  \"peak_macs_per_cycle\": 16,\n"
      "  \"peak_int32_macs_per_cycle\": 4,\n"
      "  \"vmem_reads\": %llu,\n"
      "  \"vmem_writes\": %llu\n"
      "}\n",
      static_cast<unsigned long long>(win_cycles),
      static_cast<unsigned long long>(vmem_reads),
      static_cast<unsigned long long>(vmem_writes));
  std::fclose(mf);
  std::printf("[rvv-sim] window_cycles=%llu vmem_reads=%llu vmem_writes=%llu\n",
              static_cast<unsigned long long>(win_cycles),
              static_cast<unsigned long long>(vmem_reads),
              static_cast<unsigned long long>(vmem_writes));
  return 0;
}
