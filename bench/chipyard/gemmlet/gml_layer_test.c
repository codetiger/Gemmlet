// SPDX-FileCopyrightText: 2026 Harishankar Narayanan
// SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
//
// Bare-metal int8 layers & host-cost benchmark on Gemmlet in a Chipyard Rocket SoC
// (GemmletRocketConfig via MMIO + PLIC, and GemmletRoccConfig via -DGML_ROCC + mip.rocc):
//   1. Runs DS-CNN op 2 (125x64x64, double rounding) and ResNet-8 op 14 (1x10x64, single rounding)
//      bit-exact against TFLite's golden tensors, timing cold prepare/finish, steady-state
//      weights-packed-once prepare_input + in-place gml_layer_output, 64-bit SWAR transpose8 vs
//      32-bit SWAR transpose4, and `wfi` interrupt sleep (gml_set_wait_fn) vs spin-polling.
//   2. Runs ResNet-8 op 4 (3x3 stride-2 SAME CONV_2D, NHWC 32x32x16 -> 16x16x32, 256x32x144),
//      measuring fused division-free gml_pack_a_conv (transpose8 and transpose4) against two-pass
//      im2col + gml_pack_a, checked bit-exact against TFLite.
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#include "gml.h"

#ifndef GML_BASE
#define GML_BASE 0x10040000u
#endif

#define PLIC_BASE    0x0C000000ul
#define PLIC_MENABLE (*(volatile uint32_t *)(PLIC_BASE + 0x002000ul))
#define PLIC_MTHRESH (*(volatile uint32_t *)(PLIC_BASE + 0x200000ul))
#define PLIC_MCLAIM  (*(volatile uint32_t *)(PLIC_BASE + 0x200004ul))

// Exact sw/gml.c 32-bit SWAR paths compiled with -DGML_FORCE_32BIT_SWAR and prefixed via objcopy
extern void swar32_gml_pack_a(uint8_t *dst, const uint8_t *a, uint32_t m, uint32_t k, size_t lda, uint32_t tile);
extern void swar32_gml_pack_a_conv(uint8_t *dst, const int8_t *x, const gml_conv *g, uint32_t tile);

typedef struct {
    const char *name;
    uint32_t m, n, k;
    const int8_t *a, *b, *gold;
    gml_requant rq;
} gml_soc_layer;

#include "gml_layers.h"

#define NLAYERS (sizeof layers / sizeof layers[0])

static uint8_t ws[96 * 1024] __attribute__((aligned(64)));
static uint8_t a_swar32[48 * 1024] __attribute__((aligned(64)));
static int8_t im2col_buf[256 * 144] __attribute__((aligned(64)));
static int8_t c[256 * 64];

static inline uint64_t rdcycle(void) {
    uint64_t x;
    __asm__ volatile("rdcycle %0" : "=r"(x));
    return x;
}

static inline uint64_t rdinstret(void) {
    uint64_t x;
    __asm__ volatile("rdinstret %0" : "=r"(x));
    return x;
}

static volatile uint32_t g_wfi_wakes = 0;

static void irq_hw_init(void) {
    // Keep mstatus.MIE = 0 so Rocket wakes from `wfi` on pending (mip & mie) without vectoring to
    // libgloss's trap handler. Enable mie.ROCC (bit 13) for RoCC or mie.MEIE (bit 11) + PLIC for MMIO.
    uintptr_t mie_dis = 0x8u;
    __asm__ volatile("csrc mstatus, %0" :: "r"(mie_dis));
#ifdef GML_ROCC
    uintptr_t mask = (uintptr_t)1u << 13;    // Rocket MIP.rocc = bit 13
    __asm__ volatile("csrs mie, %0" :: "r"(mask));
#else
    for (uint32_t id = 1; id <= 8; id++)
        *(volatile uint32_t *)(PLIC_BASE + 4ul * id) = 1u;
    PLIC_MENABLE = 0x1FEu;
    PLIC_MTHRESH = 0u;
    uintptr_t mask = (uintptr_t)1u << 11;    // MIP.meip = bit 11
    __asm__ volatile("csrs mie, %0" :: "r"(mask));
#endif
}

static int rocket_wfi_wait(void *user) {
    (void)user;
    __asm__ volatile("wfi" ::: "memory");
#ifdef GML_ROCC
    if (gml_rocc_irq())
        g_wfi_wakes++;
#else
    uint32_t id = PLIC_MCLAIM;
    if (id) {
        *(volatile uint32_t *)((uintptr_t)GML_BASE + GML_REG_IRQ_EN) = 0u;
        __asm__ volatile("fence iorw, iorw" ::: "memory");
        PLIC_MCLAIM = id;
        g_wfi_wakes++;
    }
#endif
    return 0;
}

static void host_im2col(int8_t *dst, const int8_t *x, const gml_conv *g) {
    size_t row_stride = (size_t)g->w * g->c;
    for (uint32_t oy = 0; oy < g->out_h; oy++) {
        for (uint32_t ox = 0; ox < g->out_w; ox++) {
            for (uint32_t ky = 0; ky < g->kh; ky++) {
                int32_t iy = (int32_t)(oy * g->stride_h + ky) - (int32_t)g->pad_top;
                for (uint32_t kx = 0; kx < g->kw; kx++) {
                    int32_t ix = (int32_t)(ox * g->stride_w + kx) - (int32_t)g->pad_left;
                    if ((uint32_t)iy < g->h && (uint32_t)ix < g->w) {
                        const int8_t *s = x + (size_t)iy * row_stride + (size_t)ix * g->c;
                        for (uint32_t ci = 0; ci < g->c; ci++)
                            *dst++ = s[ci];
                    } else {
                        for (uint32_t ci = 0; ci < g->c; ci++)
                            *dst++ = g->pad_value;
                    }
                }
            }
        }
    }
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

    // steady state: weights packed once (64-bit transpose8), spin-polled run, output in place
    uint64_t s0 = rdcycle();
    rc = gml_layer_prepare_input(&plan, ws, info, l->a, l->k, l->m, l->k);
    uint64_t s1 = rdcycle();
    uint64_t ir0 = rdinstret();
    if (rc == GML_OK) rc = gml_run(gml, info, plan.prog, plan.prog_len, 0);
    uint64_t ir1 = rdinstret();
    uint64_t s2 = rdcycle();
    const int8_t *out = rc == GML_OK ? gml_layer_output(&plan, ws) : 0;
    uint64_t s3 = rdcycle();
    for (uint32_t i = 0; out && i < l->m; i++)
        for (uint32_t j = 0; j < l->n; j++)
            if (out[(size_t)i * plan.c_ld + j] != l->gold[i * l->n + j] && bad++ < 5)
                printf("gml: %s: in place C[%u][%u] = %d, TFLite %d\n", l->name, (unsigned)i, (unsigned)j,
                       (int)out[(size_t)i * plan.c_ld + j], (int)l->gold[i * l->n + j]);
    printf("gml:   weights packed once: rc=%d, %d mismatches; host cycles: prepare_input=%u run=%u (instret=%u) output=%u\n",
           rc, bad, (unsigned)(s1 - s0), (unsigned)(s2 - s1), (unsigned)(ir1 - ir0), (unsigned)(s3 - s2));

    // compare 32-bit SWAR transpose4 against 64-bit SWAR transpose8 on the same A panels
    size_t pa_bytes = gml_packed_a_bytes(l->m, l->k, info->tile);
    if (pa_bytes <= sizeof a_swar32) {
        uint64_t p32_0 = rdcycle();
        swar32_gml_pack_a(a_swar32, (const uint8_t *)l->a, l->m, l->k, l->k, info->tile);
        uint64_t p32_1 = rdcycle();
        if (memcmp(a_swar32, ws + plan.a_off, pa_bytes) != 0)
            bad++;
        printf("gml:   pack_a SWAR: transpose8=%u transpose4=%u cycles (%u B)\n",
               (unsigned)(s1 - s0), (unsigned)(p32_1 - p32_0), (unsigned)pa_bytes);
    }

    // interrupt-driven `wfi` wait (gml_set_wait_fn) vs spin-polling
    memset(ws + plan.c_off, 0, (size_t)l->m * plan.c_ld);
    uint32_t w0 = g_wfi_wakes;
    gml_set_wait_fn(rocket_wfi_wait, 0);
    uint64_t wc0 = rdcycle(), wi0 = rdinstret();
    rc = gml_run(gml, info, plan.prog, plan.prog_len, 8);
    uint64_t wi1 = rdinstret(), wc1 = rdcycle();
    gml_set_wait_fn(0, 0);
    gml_perf wperf;
    gml_read_perf(gml, &wperf);
    out = rc == GML_OK ? gml_layer_output(&plan, ws) : 0;
    for (uint32_t i = 0; out && i < l->m; i++)
        for (uint32_t j = 0; j < l->n; j++)
            if (out[(size_t)i * plan.c_ld + j] != l->gold[i * l->n + j])
                bad++;
    if (g_wfi_wakes == w0)
        bad++;
    printf("gml:   wfi wait: rc=%d core_cycles=%u host_cycles=%u (instret=%u, wakes=%u)\n",
           rc, (unsigned)wperf.cycles, (unsigned)(wc1 - wc0), (unsigned)(wi1 - wi0),
           (unsigned)(g_wfi_wakes - w0));
    return bad || rc;
}

static int run_conv_bench(volatile uint32_t *gml, const gml_info *info) {
    const gml_soc_layer *l = &conv3x3_layer;
    gml_gemm_plan plan;
    int rc = gml_layer_prepare(&plan, ws, (uint32_t)(uintptr_t)ws, info, l->a, l->k, l->b, l->n, l->m, l->n, l->k,
                              &l->rq);
    if (rc != GML_OK)
        return 1;

    // 1. Two-pass baseline: host im2col into im2col_buf, then gml_layer_prepare_input (transpose8)
    uint64_t c0 = rdcycle();
    host_im2col(im2col_buf, conv3x3_x, &conv3x3_desc);
    uint64_t c1 = rdcycle();
    rc = gml_layer_prepare_input(&plan, ws, info, im2col_buf, l->k, l->m, l->k);
    uint64_t c2 = rdcycle();

    // 2. Fused division-free gml_pack_a_conv (64-bit SWAR transpose8)
    memset(ws + plan.a_off, 0x5A, plan.b_off - plan.a_off);
    uint64_t f0 = rdcycle();
    int rc_f = gml_layer_prepare_conv_input(&plan, ws, info, conv3x3_x, &conv3x3_desc);
    uint64_t f1 = rdcycle();

    // 3. Fused division-free gml_pack_a_conv (32-bit SWAR transpose4)
    size_t pa_bytes = gml_packed_a_bytes(l->m, l->k, info->tile);
    uint64_t f32_0 = rdcycle();
    swar32_gml_pack_a_conv(a_swar32, conv3x3_x, &conv3x3_desc, info->tile);
    uint64_t f32_1 = rdcycle();

    int bad = (rc != GML_OK) || (rc_f != GML_OK) || (memcmp(a_swar32, ws + plan.a_off, pa_bytes) != 0);
    if (!bad) {
        gml_set_wait_fn(rocket_wfi_wait, 0);
        rc = gml_run(gml, info, plan.prog, plan.prog_len, 8);
        gml_set_wait_fn(0, 0);
    }
    gml_perf perf;
    gml_read_perf(gml, &perf);
    const int8_t *out = (rc == GML_OK && !bad) ? gml_layer_output(&plan, ws) : 0;
    for (uint32_t i = 0; out && i < l->m; i++)
        for (uint32_t j = 0; j < l->n; j++)
            if (out[(size_t)i * plan.c_ld + j] != l->gold[i * l->n + j])
                bad++;
    unsigned macs = l->m * l->n * l->k, peak = info->tile * info->tile;
    printf("gml: %s %ux%ux%u: rc=%d, %d mismatches; core cycles=%u (%u.%u%%)\n",
           l->name, (unsigned)l->m, (unsigned)l->n, (unsigned)l->k, rc, bad, (unsigned)perf.cycles,
           100u * macs / (peak * perf.cycles), (1000u * macs / (peak * perf.cycles)) % 10);
    printf("gml:   conv pack_a: im2col+pack_a=%u (%u+%u) fused_transpose8=%u fused_transpose4=%u cycles\n",
           (unsigned)(c2 - c0), (unsigned)(c1 - c0), (unsigned)(c2 - c1),
           (unsigned)(f1 - f0), (unsigned)(f32_1 - f32_0));
    return bad || rc;
}

int main(void) {
    volatile uint32_t *gml = (volatile uint32_t *)(uintptr_t)GML_BASE;
    gml_info info;
    if (gml_probe(gml, &info) != GML_OK) {
        printf("gml: no device at %#x\n", GML_BASE);
        return 1;
    }
    irq_hw_init();
    printf("gml: T=%u W=%u banks=%u epilogue=%u lanes=%u walk=%u round1=%u\n", (unsigned)info.tile,
           (unsigned)info.port_bytes, (unsigned)info.banks, (unsigned)info.epilogue, (unsigned)info.epi_lanes,
           (unsigned)info.walk_cols, (unsigned)info.round1);
    int fail = 0;
    for (unsigned i = 0; i < NLAYERS; i++) fail |= run_layer(gml, &info, &layers[i]);
    fail |= run_conv_bench(gml, &info);
    printf("gml: %s, %u layers\n", fail ? "FAIL" : "PASS", (unsigned)(NLAYERS + 1u));
    return fail;
}
