// SPDX-FileCopyrightText: 2026 Harishankar Narayanan
// SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
//
// Bare-metal GEMM on Gemmini (Gemmini8x8RocketConfig): the same A x B as
// bench/chipyard/gemmlet/gml_gemm_test.c (64 x 64 x 64 int8, the same generator for A and B), through
// gemmini-rocc-tests' tiled_matmul_auto (weight-stationary, no activation). leanConfig has no
// full-width accumulator read (acc_read_full_width = false), so C is int8: Gemmini's output scale
// SCALE (2^-10, exact in float32) rounded half to even and clamped (ACC_SCALE). Checked against
// ACC_SCALE of numpy's int32 product (gml_gemm_ref.h, export_gemm.py). Prints the cycles from the
// first Gemmini instruction to the fence after the last. With TRACE_EXIT=1 it exits right there,
// and with TRACE_EXIT=2 just before t0 (the two activity runs, see trace_exit).
#include <stdint.h>
#include <stdio.h>

#include "include/gemmini.h"
#include "gml_gemm_ref.h"

#define M 64
#define N 64
#define K 64

static elem_t a[M][K] row_align(1), b[K][N] row_align(1);
static elem_t c[M][N] row_align(1);

#define SCALE (1.0f / 1024)

static uint32_t lcg = 12345;
static int8_t rnd(void) {
    lcg = lcg * 1103515245u + 12345u;
    return (int8_t)(lcg >> 16);
}

static inline uint64_t cycles(void) {
    uint64_t t;
    asm volatile("rdcycle %0" : "=r"(t));
    return t;
}

// The activity builds (run.sh SAIF=1) differ from the checked one only in this word, so all run
// the same code on the same addresses: TRACE_EXIT=1 ends the simulation right after t1, 2 right
// before t0. Verilator's SAIF counts from time 0, so the GEMM's activity is the difference of the
// two (saif_diff.py).
#ifndef TRACE_EXIT
#define TRACE_EXIT 0
#endif
static volatile int trace_exit __attribute__((section(".data"))) = TRACE_EXIT;   // .data even when 0

// Checks C and prints the counters.
static int report(uint64_t t0, uint64_t t1) {
    if (trace_exit) return 0;     // 1: the activity run ends here
    int bad = 0;
    for (int i = 0; i < M; i++)
        for (int j = 0; j < N; j++) {
            int exp = (int)ACC_SCALE(ref[i][j], SCALE);
            if (c[i][j] != exp && bad++ < 5)
                printf("gemmini: C[%d][%d] = %d, expected %d\n", i, j, (int)c[i][j], exp);
        }
    unsigned dt = (unsigned)(t1 - t0), macs = (unsigned)M * N * K, peak = DIM * DIM;
    printf("gemmini: run cycles=%u start=%llu\n", dt, (unsigned long long)t0);
    printf("gemmini: %s, %d mismatches, utilization %u.%u%% of %u MACs/cycle\n", bad ? "FAIL" : "PASS", bad,
           100u * macs / (peak * dt), (1000u * macs / (peak * dt)) % 10, peak);
    return bad;
}

int main(void) {
    for (int i = 0; i < M; i++)
        for (int k = 0; k < K; k++) a[i][k] = rnd();
    for (int k = 0; k < K; k++)
        for (int j = 0; j < N; j++) b[k][j] = rnd();
    printf("gemmini: DIM=%d spad=%d KiB acc=%d KiB\n", DIM, BANK_NUM * BANK_ROWS * DIM / 1024,
           ACC_ROWS * DIM * 4 / 1024);

    gemmini_flush(0);
    if (trace_exit == 2) return 0;
    uint64_t t0 = cycles();
    tiled_matmul_auto(M, N, K, &a[0][0], &b[0][0], NULL, &c[0][0], K, N, N, N, MVIN_SCALE_IDENTITY,
                      MVIN_SCALE_IDENTITY, MVIN_SCALE_IDENTITY, NO_ACTIVATION, SCALE, 0, false,
                      false, false, false, false, 0, WS);
    gemmini_fence();
    uint64_t t1 = cycles();
    return report(t0, t1);
}
