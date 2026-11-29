// SPDX-FileCopyrightText: 2026 Harishankar Narayanan
// SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
//
// Bare-metal GEMM on Gemmlet in a Chipyard Rocket SoC (GemmletRocketConfig): runs
// C = A x B through the driver's GEMM API (sw/gml.c, gml_gemm_run: pack, program, run, unpack),
// checks C against the int32 product computed on the host (gml_gemm_ref.h, from export_gemm.py,
// for the A and B this program generates), and prints the core's performance counters. The core
// reaches A, B and C through a coherent bus, so no cache maintenance is needed.
#include <stdint.h>
#include <stdio.h>

#include "gml.h"
#include "gml_gemm_ref.h"

#ifndef GML_BASE
#define GML_BASE 0x10040000u
#endif

#define M 64
#define N 64
#define K 64
#define TILE_MAX 32

static int8_t a[M][K], b[K][N];
static int32_t c[M][N];
// workspace for packed A, packed B and the core's C (gml_gemm_workspace_bytes, any T <= TILE_MAX)
static uint8_t ws[2 * (M + TILE_MAX) * ((K + 7) / 8 * 8) + M * (4 * N + 4 * TILE_MAX) + 128]
    __attribute__((aligned(64)));

static uint32_t lcg = 12345;
static int8_t rnd(void) {
    lcg = lcg * 1103515245u + 12345u;
    return (int8_t)(lcg >> 16);
}

int main(void) {
    volatile uint32_t *gml = (volatile uint32_t *)(uintptr_t)GML_BASE;
    gml_info info;
    if (gml_probe(gml, &info) != GML_OK) {
        printf("gml: no device at %#x\n", GML_BASE);
        return 1;
    }
    printf("gml: T=%u W=%u fifo=%u macq=%u prog=%u bytes\n", (unsigned)info.tile, (unsigned)info.port_bytes,
           (unsigned)info.fifo_depth, (unsigned)info.macq_depth, (unsigned)info.prog_bytes);

    for (int i = 0; i < M; i++)
        for (int k = 0; k < K; k++) a[i][k] = rnd();
    for (int k = 0; k < K; k++)
        for (int j = 0; j < N; j++) b[k][j] = rnd();

    if (gml_gemm_workspace_bytes(M, N, K, &info, 0u) > sizeof ws) {
        printf("gml: workspace too small for T=%u\n", (unsigned)info.tile);
        return 1;
    }
    int rc = gml_gemm_run(gml, &info, ws, (uint32_t)(uintptr_t)ws, (const uint8_t *)a, K,
                         (const uint8_t *)b, N, &c[0][0], N, M, N, K, 1, 1, 0u, 0u);
    gml_perf perf;
    gml_read_perf(gml, &perf);
    printf("gml: run rc=%d cycles=%u beats=%u reads=%u writes=%u\n", rc, (unsigned)perf.cycles,
           (unsigned)perf.beats, (unsigned)perf.reads, (unsigned)perf.writes);

    int bad = 0;
    for (int i = 0; i < M; i++)
        for (int j = 0; j < N; j++) {
            int32_t v = c[i][j];
            if (v != ref[i][j] && bad++ < 5)
                printf("gml: C[%d][%d] = %d, expected %d\n", i, j, (int)v, (int)ref[i][j]);
        }
#ifdef GML_ROCC
    if (gml_rocc_irq() != 0u)
        bad++;
#endif
    unsigned macs = (unsigned)M * N * K, peak = info.tile * info.tile;
    printf("gml: %s, %d mismatches, utilization %u.%u%% of %u MACs/cycle\n", bad || rc ? "FAIL" : "PASS", bad,
           100u * macs / (peak * perf.cycles), (1000u * macs / (peak * perf.cycles)) % 10, peak);
    return bad || rc;
}
