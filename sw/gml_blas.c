// SPDX-FileCopyrightText: 2026 Harishankar Narayanan
// SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
//
// Standard integer CBLAS GEMM implementation for Gemmlet with automatic scalar RISC-V fallback.
#include "gml_blas.h"

static const gml_blas_ctx *g_blas_ctx = NULL;

void gml_blas_set_context(const gml_blas_ctx *ctx) {
    g_blas_ctx = ctx;
}

static uint32_t elem_val(const uint8_t *p, int is_signed) {
    return is_signed ? (uint32_t)(int32_t)(int8_t)*p : (uint32_t)*p;
}

static void scalar_gemm_rowmajor(GML_CBLAS_TRANSPOSE transa, GML_CBLAS_TRANSPOSE transb,
                                 GML_CBLAS_OFFSET offsetc, uint32_t m, uint32_t n, uint32_t k,
                                 int32_t alpha, const uint8_t *a, size_t lda, int32_t oa, int a_signed,
                                 const uint8_t *b, size_t ldb, int32_t ob, int b_signed,
                                 int32_t beta, int32_t *c, size_t ldc, const int32_t *oc) {
    uint32_t ualpha = (uint32_t)alpha;
    uint32_t ubeta = (uint32_t)beta;
    uint32_t uoa = (uint32_t)oa;
    uint32_t uob = (uint32_t)ob;
    for (uint32_t i = 0u; i < m; i++) {
        for (uint32_t j = 0u; j < n; j++) {
            uint32_t sum = 0u;
            if (ualpha != 0u) {
                for (uint32_t kk = 0u; kk < k; kk++) {
                    const uint8_t *pa = (transa == GmlCblasNoTrans)
                        ? (a + (size_t)i * lda + kk) : (a + (size_t)kk * lda + i);
                    const uint8_t *pb = (transb == GmlCblasNoTrans)
                        ? (b + (size_t)kk * ldb + j) : (b + (size_t)j * ldb + kk);
                    uint32_t va = elem_val(pa, a_signed) + uoa;
                    uint32_t vb = elem_val(pb, b_signed) + uob;
                    sum += va * vb;
                }
            }
            uint32_t acc = ualpha * sum;
            if (ubeta != 0u)
                acc += ubeta * (uint32_t)c[(size_t)i * ldc + j];
            if (oc) {
                uint32_t off = (offsetc == GmlCblasFixOffset) ? (uint32_t)oc[0]
                             : (offsetc == GmlCblasColOffset) ? (uint32_t)oc[i]
                                                              : (uint32_t)oc[j];
                acc += off;
            }
            c[(size_t)i * ldc + j] = (int32_t)acc;
        }
    }
}

static uint32_t pick_k_tile(uint32_t m, uint32_t n, uint32_t k, const gml_info *info, size_t ws_bytes) {
    size_t full = gml_gemm_workspace_bytes_info(m, n, k, info);
    if (full > 0u && full <= ws_bytes)
        return k;
    if (!info->load_c)
        return 0u;
    uint32_t kd = info->k_depth ? info->k_depth : 1u;
    uint32_t step = 8u * kd;
    uint32_t lo = step;
    if (gml_gemm_workspace_bytes_info(m, n, lo, info) == 0u
        || gml_gemm_workspace_bytes_info(m, n, lo, info) > ws_bytes)
        return 0u;
    uint32_t hi = k & ~(step - 1u);
    if (hi < lo)
        hi = lo;
    uint32_t best = lo;
    while (lo <= hi) {
        uint32_t mid = lo + (((hi - lo) / step) / 2u) * step;
        size_t need = gml_gemm_workspace_bytes_info(m, n, mid, info);
        if (need > 0u && need <= ws_bytes) {
            best = mid;
            if (mid > 0xFFFFFFFFu - step)
                break;
            lo = mid + step;
        } else {
            if (mid < step)
                break;
            hi = mid - step;
        }
    }
    return best;
}

int gml_blas_gemm_i8(const gml_blas_ctx *ctx, GML_CBLAS_LAYOUT layout,
                     GML_CBLAS_TRANSPOSE transa, GML_CBLAS_TRANSPOSE transb,
                     GML_CBLAS_OFFSET offsetc, uint32_t m, uint32_t n, uint32_t k,
                     int32_t alpha, const void *a, size_t lda, int32_t oa, int a_signed,
                     const void *b, size_t ldb, int32_t ob, int b_signed,
                     int32_t beta, int32_t *c, size_t ldc, const int32_t *oc) {
    if ((layout != GmlCblasRowMajor && layout != GmlCblasColMajor)
        || (transa != GmlCblasNoTrans && transa != GmlCblasTrans)
        || (transb != GmlCblasNoTrans && transb != GmlCblasTrans)
        || (offsetc != GmlCblasFixOffset && offsetc != GmlCblasColOffset && offsetc != GmlCblasRowOffset))
        return GML_ERR_ARG;
    if (m == 0u || n == 0u)
        return GML_OK;
    if (!c || (k > 0u && alpha != 0 && (!a || !b)))
        return GML_ERR_ARG;

    // Normalize ColMajor(M, N, K, A, B, C) -> RowMajor(N, M, K, B, A, C) with swapped col/row offsets.
    if (layout == GmlCblasColMajor) {
        GML_CBLAS_OFFSET swapped_off = (offsetc == GmlCblasColOffset) ? GmlCblasRowOffset
                                     : (offsetc == GmlCblasRowOffset) ? GmlCblasColOffset
                                                                      : GmlCblasFixOffset;
        return gml_blas_gemm_i8(ctx, GmlCblasRowMajor, transb, transa, swapped_off, n, m, k,
                                alpha, b, ldb, ob, b_signed, a, lda, oa, a_signed, beta, c, ldc, oc);
    }

    size_t min_lda = (transa == GmlCblasNoTrans) ? (size_t)k : (size_t)m;
    size_t min_ldb = (transb == GmlCblasNoTrans) ? (size_t)n : (size_t)k;
    if ((k > 0u && alpha != 0 && (lda < min_lda || ldb < min_ldb)) || ldc < (size_t)n)
        return GML_ERR_ARG;

    // Hardware fast path: NoTrans A & B, oa == 0, ob == 0, alpha != 0, k > 0, valid accelerator ctx.
    if (ctx && ctx->info && ctx->ws && ctx->ws_bytes > 0u
        && transa == GmlCblasNoTrans && transb == GmlCblasNoTrans
        && oa == 0 && ob == 0 && alpha != 0 && k > 0u) {
        uint32_t kt = pick_k_tile(m, n, k, ctx->info, ctx->ws_bytes);
        if (kt > 0u) {
            if (alpha == 1 && beta == 0 && !oc) {
                return gml_gemm_run_ktiled(ctx->base, ctx->info, ctx->ws, ctx->ws_addr,
                                           (const uint8_t *)a, lda, (const uint8_t *)b, ldb,
                                           c, ldc, m, n, k, kt, a_signed, b_signed, ctx->max_polls);
            }
            if (alpha == 1 && beta == 1 && !oc && kt == k && ctx->info->load_c) {
                return gml_gemm_run_acc_timeout(ctx->base, ctx->info, ctx->ws, ctx->ws_addr,
                                                (const uint8_t *)a, lda, (const uint8_t *)b, ldb,
                                                c, ldc, m, n, k, a_signed, b_signed, ctx->max_polls);
            }
            // General (alpha, beta, oc): compute P = A * B on Gemmlet into workspace C, then combine
            // C[i, j] = alpha * P[i, j] + beta * C[i, j] + oc on the host in O(M * N).
            if (kt == k) {
                gml_gemm_plan plan;
                int rc = gml_gemm_prepare(&plan, ctx->ws, ctx->ws_addr, ctx->info,
                                          (const uint8_t *)a, lda, (const uint8_t *)b, ldb,
                                          m, n, k, a_signed, b_signed);
                if (rc == GML_OK) {
                    rc = gml_run(ctx->base, ctx->info, plan.prog, plan.prog_len, ctx->max_polls);
                    if (rc != GML_OK)
                        return rc;
                    GML_RMB();
                    uint32_t ualpha = (uint32_t)alpha, ubeta = (uint32_t)beta;
                    const uint8_t *prow = ctx->ws + plan.c_off;
                    for (uint32_t i = 0u; i < m; i++, prow += plan.c_ld) {
                        for (uint32_t j = 0u; j < n; j++) {
                            const uint8_t *e = prow + 4u * j;
                            uint32_t pij = (uint32_t)e[0] | ((uint32_t)e[1] << 8)
                                         | ((uint32_t)e[2] << 16) | ((uint32_t)e[3] << 24);
                            uint32_t acc = ualpha * pij + (ubeta ? ubeta * (uint32_t)c[(size_t)i * ldc + j] : 0u);
                            if (oc) {
                                uint32_t off = (offsetc == GmlCblasFixOffset) ? (uint32_t)oc[0]
                                             : (offsetc == GmlCblasColOffset) ? (uint32_t)oc[i]
                                                                              : (uint32_t)oc[j];
                                acc += off;
                            }
                            c[(size_t)i * ldc + j] = (int32_t)acc;
                        }
                    }
                    return GML_OK;
                }
            }
        }
    }

    scalar_gemm_rowmajor(transa, transb, offsetc, m, n, k,
                         alpha, (const uint8_t *)a, lda, oa, a_signed,
                         (const uint8_t *)b, ldb, ob, b_signed,
                         beta, c, ldc, oc);
    return GML_OK;
}

int gml_cblas_gemm_s8s8s32(GML_CBLAS_LAYOUT layout,
                           GML_CBLAS_TRANSPOSE transa, GML_CBLAS_TRANSPOSE transb,
                           GML_CBLAS_OFFSET offsetc, uint32_t m, uint32_t n, uint32_t k,
                           int32_t alpha, const int8_t *a, size_t lda, int8_t oa,
                           const int8_t *b, size_t ldb, int8_t ob,
                           int32_t beta, int32_t *c, size_t ldc, const int32_t *oc) {
    return gml_blas_gemm_i8(g_blas_ctx, layout, transa, transb, offsetc, m, n, k,
                            alpha, a, lda, (int32_t)oa, 1, b, ldb, (int32_t)ob, 1, beta, c, ldc, oc);
}

int gml_cblas_gemm_s8u8s32(GML_CBLAS_LAYOUT layout,
                           GML_CBLAS_TRANSPOSE transa, GML_CBLAS_TRANSPOSE transb,
                           GML_CBLAS_OFFSET offsetc, uint32_t m, uint32_t n, uint32_t k,
                           int32_t alpha, const int8_t *a, size_t lda, int8_t oa,
                           const uint8_t *b, size_t ldb, uint8_t ob,
                           int32_t beta, int32_t *c, size_t ldc, const int32_t *oc) {
    return gml_blas_gemm_i8(g_blas_ctx, layout, transa, transb, offsetc, m, n, k,
                            alpha, a, lda, (int32_t)oa, 1, b, ldb, (int32_t)ob, 0, beta, c, ldc, oc);
}
