// SPDX-FileCopyrightText: 2026 Harishankar Narayanan
// SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
// Accelerate cblas_sgemm sweep (runs on AMX). Prints CSV: m,n,k,sec_per_call,macs_per_s
// Build: clang -O2 -o sgemm_sweep sgemm_sweep.c -framework Accelerate
// Single AMX unit: VECLIB_MAXIMUM_THREADS=1 ./sgemm_sweep
#define ACCELERATE_NEW_LAPACK
#include <Accelerate/Accelerate.h>
#include <mach/mach_time.h>
#include <pthread/qos.h>
#include <stdio.h>
#include <stdlib.h>

#include "workloads.h"

static double now_s(void) {
    static mach_timebase_info_data_t tb;
    if (!tb.denom) mach_timebase_info(&tb);
    return (double)mach_absolute_time() * tb.numer / tb.denom * 1e-9;
}

static float *rnd(size_t n) {
    float *p = malloc(n * sizeof(float));
    for (size_t i = 0; i < n; i++) p[i] = (float)rand() / RAND_MAX - 0.5f;
    return p;
}

static void bench(int m, int n, int k) {
    float *a = rnd((size_t)m * k), *b = rnd((size_t)k * n), *c = rnd((size_t)m * n);
    for (int i = 0; i < 3; i++)  // warm-up
        cblas_sgemm(CblasRowMajor, CblasNoTrans, CblasNoTrans, m, n, k, 1.0f, a, k, b, n, 0.0f, c, n);
    double best = 1e30;
    for (int trial = 0; trial < 5; trial++) {
        long reps = 0;
        double t0 = now_s(), t;
        do {
            cblas_sgemm(CblasRowMajor, CblasNoTrans, CblasNoTrans, m, n, k, 1.0f, a, k, b, n, 0.0f, c, n);
            reps++;
            t = now_s() - t0;
        } while (t < 0.1 || reps < 3);
        if (t / reps < best) best = t / reps;
    }
    printf("%d,%d,%d,%.6e,%.4e\n", m, n, k, best, (double)m * n * k / best);
    fflush(stdout);
    free(a); free(b); free(c);
}

int main(int argc, char **argv) {
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
    static int sizes[WORKLOADS_MAX][3];
    int count = workload_shapes(argc > 1 ? argv[1] : WORKLOADS_CSV, "amx_sgemm", sizes);
    printf("m,n,k,sec_per_call,macs_per_s\n");
    for (int i = 0; i < count; i++) bench(sizes[i][0], sizes[i][1], sizes[i][2]);
    return 0;
}
