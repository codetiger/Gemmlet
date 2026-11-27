// SPDX-FileCopyrightText: 2026 Harishankar Narayanan
// SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
//
// Bare-metal RV32IM + Zve32x (RVV 1.0, VLEN = 256, VMEM_W = 128) 64x64x64 int8 -> int32 GEMM
// benchmark for TU Wien Vicuna (`bench/rvv/`). Holds an 8x16 int32 tile of C in v0..v15 across
// the entire K = 64 loop at fixed `e16, m1` (VL = 16, zero vsetvli flushes inside K), streaming
// 16-byte B slices via `vle8.v` + `vsext.vf2` on Pipeline 0 overlapped with 8x `vwmacc.vx` on
// Pipeline 1, then checks all 4,096 int32 outputs bit-exact against numpy's golden C.

#include <stdint.h>
#include <stddef.h>
#include "gemm_data.h"

#define MMIO_UART    (*(volatile uint32_t *)0xFF000000u)
#define MMIO_WINDOW  (*(volatile uint32_t *)0xFF000010u)
#define MMIO_EXIT    (*(volatile uint32_t *)0xFF000014u)

__asm__(
    ".section .text.init, \"ax\", @progbits\n"
    ".option norvc\n"
    ".global _start\n"
    "_start:\n"
    "  lui sp, 0x0003f\n"
    "  call main\n"
    "1: j 1b\n"
    ".section .text.trap, \"ax\", @progbits\n"
    ".option norvc\n"
    ".global _trap_entry\n"
    "_trap_entry:\n"
    "  lui t0, 0xff000\n"
    "  li  t1, 3\n"
    "  sw  t1, 0x14(t0)\n"
    "2: j 2b\n"
    ".text\n");

static void puts_uart(const char *s) {
  while (*s) MMIO_UART = (uint32_t)(uint8_t)(*s++);
}

static void put_u32(uint32_t v) {
  char buf[12];
  int i = 0;
  if (v == 0) {
    MMIO_UART = '0';
    return;
  }
  while (v > 0) {
    buf[i++] = (char)('0' + (v % 10u));
    v /= 10u;
  }
  while (i > 0) MMIO_UART = (uint32_t)(uint8_t)buf[--i];
}

static inline uint32_t rdcycle(void) {
  uint32_t c;
  __asm__ volatile("rdcycle %0" : "=r"(c));
  return c;
}

static int32_t c_out[64 * 64] __attribute__((aligned(64)));

__attribute__((noinline))
static void rvv_gemm_64x64_s8s32(const int8_t *__restrict a,
                                 const int8_t *__restrict b,
                                 int32_t *__restrict c) {
  for (size_t i = 0; i < 64; i += 8) {
    const int8_t *a_row0 = a + i * 64;
    for (size_t j = 0; j < 64; j += 16) {
      int32_t *c_tile = c + i * 64 + j;
      const int8_t *b_ptr = b + j;
      const int8_t *a_k = a_row0;

      // Zero v0..v15 (8 rows x 16 int32 = 16 vector registers at VLEN=256)
      size_t vl_req = 16;
      __asm__ volatile(
          "vsetvli zero, %[vl], e32, m2, tu, mu\n\t"
          "vmv.v.i v0, 0\n\t"
          "vmv.v.i v2, 0\n\t"
          "vmv.v.i v4, 0\n\t"
          "vmv.v.i v6, 0\n\t"
          "vmv.v.i v8, 0\n\t"
          "vmv.v.i v10, 0\n\t"
          "vmv.v.i v12, 0\n\t"
          "vmv.v.i v14, 0\n\t"
          :
          : [vl] "r"(vl_req)
          : "memory");

      for (size_t k = 0; k < 64; k++) {
        int32_t a0 = a_k[0 * 64];
        int32_t a1 = a_k[1 * 64];
        int32_t a2 = a_k[2 * 64];
        int32_t a3 = a_k[3 * 64];
        int32_t a4 = a_k[4 * 64];
        int32_t a5 = a_k[5 * 64];
        int32_t a6 = a_k[6 * 64];
        int32_t a7 = a_k[7 * 64];
        __asm__ volatile(
            "vsetvli   zero, %[vl], e8, mf2, tu, mu\n\t"
            "vle8.v    v28, (%[bp])\n\t"
            "vwmul.vx  v16, v28, %[a0]\n\t"
            "vwmul.vx  v17, v28, %[a1]\n\t"
            "vwmul.vx  v18, v28, %[a2]\n\t"
            "vwmul.vx  v19, v28, %[a3]\n\t"
            "vwmul.vx  v20, v28, %[a4]\n\t"
            "vwmul.vx  v21, v28, %[a5]\n\t"
            "vwmul.vx  v22, v28, %[a6]\n\t"
            "vwmul.vx  v23, v28, %[a7]\n\t"
            "vsetvli   zero, %[vl], e16, m1, tu, mu\n\t"
            "vwadd.wv  v0,  v0,  v16\n\t"
            "vwadd.wv  v2,  v2,  v17\n\t"
            "vwadd.wv  v4,  v4,  v18\n\t"
            "vwadd.wv  v6,  v6,  v19\n\t"
            "vwadd.wv  v8,  v8,  v20\n\t"
            "vwadd.wv  v10, v10, v21\n\t"
            "vwadd.wv  v12, v12, v22\n\t"
            "vwadd.wv  v14, v14, v23\n\t"
            :
            : [vl] "r"(vl_req), [bp] "r"(b_ptr),
              [a0] "r"(a0), [a1] "r"(a1), [a2] "r"(a2), [a3] "r"(a3),
              [a4] "r"(a4), [a5] "r"(a5), [a6] "r"(a6), [a7] "r"(a7)
            : "memory");
        b_ptr += 64;
        a_k += 1;
      }

      int32_t *r0 = c_tile + 0 * 64;
      int32_t *r1 = c_tile + 1 * 64;
      int32_t *r2 = c_tile + 2 * 64;
      int32_t *r3 = c_tile + 3 * 64;
      int32_t *r4 = c_tile + 4 * 64;
      int32_t *r5 = c_tile + 5 * 64;
      int32_t *r6 = c_tile + 6 * 64;
      int32_t *r7 = c_tile + 7 * 64;
      __asm__ volatile(
          "vsetvli zero, %[vl], e32, m2, tu, mu\n\t"
          "vse32.v v0,  (%[r0])\n\t"
          "vse32.v v2,  (%[r1])\n\t"
          "vse32.v v4,  (%[r2])\n\t"
          "vse32.v v6,  (%[r3])\n\t"
          "vse32.v v8,  (%[r4])\n\t"
          "vse32.v v10, (%[r5])\n\t"
          "vse32.v v12, (%[r6])\n\t"
          "vse32.v v14, (%[r7])\n\t"
          :
          : [vl] "r"(vl_req),
            [r0] "r"(r0), [r1] "r"(r1), [r2] "r"(r2), [r3] "r"(r3),
            [r4] "r"(r4), [r5] "r"(r5), [r6] "r"(r6), [r7] "r"(r7)
          : "memory");
    }
  }
}

int main(void) {
  MMIO_WINDOW = 1u;
  uint32_t c0 = rdcycle();
  rvv_gemm_64x64_s8s32(g_mat_a, g_mat_b, c_out);
  // Ensure all vector stores have drained before closing the window
  __asm__ volatile("fence" ::: "memory");
  uint32_t c1 = rdcycle();
  MMIO_WINDOW = 0u;

  uint32_t bad = 0;
  for (size_t idx = 0; idx < 64 * 64; idx++) {
    if (c_out[idx] != g_mat_c_ref[idx]) {
      bad++;
    }
  }

  if (bad == 0) {
    puts_uart("gml-rvv: PASS cycles=");
    put_u32(c1 - c0);
    puts_uart("\n");
    MMIO_EXIT = 1u;
  } else {
    puts_uart("gml-rvv: FAIL bad=");
    put_u32(bad);
    puts_uart(" got0=");
    put_u32((uint32_t)c_out[0]);
    puts_uart(" exp0=");
    put_u32((uint32_t)g_mat_c_ref[0]);
    puts_uart("\n");
    MMIO_EXIT = 2u;
  }
  while (1) {}
}
