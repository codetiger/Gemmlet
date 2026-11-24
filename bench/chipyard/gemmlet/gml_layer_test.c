// SPDX-FileCopyrightText: 2026 Harishankar Narayanan
// SPDX-License-Identifier: Apache-2.0
//
// Bare-metal int8 layers on Gemmlet in a Chipyard Rocket SoC (GemmletRocketConfig): real
// MLPerf Tiny DS-CNN layers (gml_layers.h, from export_layers.py) through the driver's int8 layer
// API (gml_layer_prepare: pack A and B and the epilogue table; gml_run; gml_layer_finish), with the
// requantization in the core's epilogue (MODE[9], and MODE[10] for the FULLY_CONNECTED layer's
// single rounding). Each output is compared with TFLite's own tensor, and the host's cycles for
// prepare and finish are printed next to the core's. Then the host cost is taken apart:
// finish once more with its lines now in the cache (the first finish's extra cost is the misses on
// the lines the core wrote), and a second inference as a network runner would do it, with the
// weights already packed (gml_layer_prepare_input packs only A) and the output read in place in the
// workspace (gml_layer_output, no copy), checked against TFLite again.
#include <stdint.h>
#include <stdio.h>

#include "gml.h"

#ifndef GML_BASE
#define GML_BASE 0x10040000u
#endif

typedef struct {
    const char *name;
    uint32_t m, n, k;
    const int8_t *a, *b, *gold;
    gml_requant rq;
} gml_soc_layer;

#include "gml_layers.h"

#define NLAYERS (sizeof layers / sizeof layers[0])

static uint8_t ws[64 * 1024] __attribute__((aligned(64)));
static int8_t c[128 * 64];

static inline uint64_t rdcycle(void) {
    uint64_t x;
    __asm__ volatile("rdcycle %0" : "=r"(x));
    return x;
}

static int run_layer(volatile uint32_t *gml, const gml_info *info, const gml_soc_layer *l) {
    if (gml_layer_workspace_bytes(l->m, l->n, l->k, info->tile) > sizeof ws || (size_t)l->m * l->n > sizeof c) {
        printf("gml: %s: buffers too small\n", l->name);
        return 1;
    }
    gml_gemm_plan plan;
    uint64_t t0 = rdcycle();
    int rc = gml_layer_prepare(&plan, ws, (uint32_t)(uintptr_t)ws, info, l->a, l->k, l->b, l->n, l->m, l->n, l->k,
                              &l->rq);
    uint64_t t1 = rdcycle();
    if (rc == GML_OK) rc = gml_run(gml, info, plan.prog, plan.prog_len, 0);
    uint64_t t2 = rdcycle();
    if (rc == GML_OK) gml_layer_finish(&plan, ws, c, l->n, l->m, l->n);
    uint64_t t3 = rdcycle();
    gml_perf perf;
    gml_read_perf(gml, &perf);
    uint64_t t4 = rdcycle();
    if (rc == GML_OK) gml_layer_finish(&plan, ws, c, l->n, l->m, l->n);   // the same copy, lines cached
    uint64_t t5 = rdcycle();

    int bad = 0;
    for (uint32_t i = 0; rc == GML_OK && i < l->m * l->n; i++)
        if (c[i] != l->gold[i] && bad++ < 5)
            printf("gml: %s: C[%u][%u] = %d, TFLite %d\n", l->name, (unsigned)(i / l->n), (unsigned)(i % l->n),
                   (int)c[i], (int)l->gold[i]);
    unsigned macs = l->m * l->n * l->k, peak = info->tile * info->tile;
    printf("gml: %s %ux%ux%u %s rounding: rc=%d, %d mismatches vs TFLite\n", l->name, (unsigned)l->m,
           (unsigned)l->n, (unsigned)l->k, l->rq.rounding == GML_ROUND_SINGLE ? "single" : "double", rc, bad);
    printf("gml:   core cycles=%u (%u.%u%% of %u MACs/cycle) beats=%u reads=%u writes=%u\n", (unsigned)perf.cycles,
           100u * macs / (peak * perf.cycles), (1000u * macs / (peak * perf.cycles)) % 10, peak,
           (unsigned)perf.beats, (unsigned)perf.reads, (unsigned)perf.writes);
    printf("gml:   host cycles: prepare=%u run=%u finish=%u (again, cached: %u)\n", (unsigned)(t1 - t0),
           (unsigned)(t2 - t1), (unsigned)(t3 - t2), (unsigned)(t5 - t4));
    if (bad || rc)
        return 1;

    // steady state: weights packed once, output in place
    uint64_t s0 = rdcycle();
    rc = gml_layer_prepare_input(&plan, ws, info, l->a, l->k, l->m, l->k);
    uint64_t s1 = rdcycle();
    if (rc == GML_OK) rc = gml_run(gml, info, plan.prog, plan.prog_len, 0);
    uint64_t s2 = rdcycle();
    const int8_t *out = rc == GML_OK ? gml_layer_output(&plan, ws) : 0;
    uint64_t s3 = rdcycle();
    for (uint32_t i = 0; out && i < l->m; i++)
        for (uint32_t j = 0; j < l->n; j++)
            if (out[(size_t)i * plan.c_ld + j] != l->gold[i * l->n + j] && bad++ < 5)
                printf("gml: %s: in place C[%u][%u] = %d, TFLite %d\n", l->name, (unsigned)i, (unsigned)j,
                       (int)out[(size_t)i * plan.c_ld + j], (int)l->gold[i * l->n + j]);
    printf("gml:   weights packed once: rc=%d, %d mismatches; host cycles: prepare_input=%u run=%u output=%u\n",
           rc, bad, (unsigned)(s1 - s0), (unsigned)(s2 - s1), (unsigned)(s3 - s2));
    return bad || rc;
}

int main(void) {
    volatile uint32_t *gml = (volatile uint32_t *)(uintptr_t)GML_BASE;
    gml_info info;
    if (gml_probe(gml, &info) != GML_OK) {
        printf("gml: no device at %#x\n", GML_BASE);
        return 1;
    }
    printf("gml: T=%u W=%u epilogue=%u lanes=%u walk=%u round1=%u\n", (unsigned)info.tile,
           (unsigned)info.port_bytes, (unsigned)info.epilogue, (unsigned)info.epi_lanes,
           (unsigned)info.walk_cols, (unsigned)info.round1);
    int fail = 0;
    for (unsigned i = 0; i < NLAYERS; i++) fail |= run_layer(gml, &info, &layers[i]);
    printf("gml: %s, %u layers\n", fail ? "FAIL" : "PASS", (unsigned)NLAYERS);
    return fail;
}
