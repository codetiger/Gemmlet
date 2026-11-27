// SPDX-FileCopyrightText: 2026 Harishankar Narayanan
// SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
//
// Standard integer CBLAS shim for Gemmlet (`cblas_gemm_s8s8s32`, `cblas_gemm_s8u8s32`, and
// `gml_blas_gemm_i8`). Freestanding C99, zero floating-point, zero libgcc on RV32I/IMC.
//
// Computes 32-bit wrapping integer GEMM:
//   C := alpha * ((op(A) + oa) * (op(B) + ob)) + beta * C + oc
// Accelerates on Gemmlet (using OP_ZERO_C for beta = 0, OP_LOAD_C for alpha = 1 / beta = 1, and
// automatic K-splitting when a large K exceeds the SRAM workspace) and falls back automatically
// to a bit-exact scalar C99 implementation when no device context is bound or workspace is absent.
#ifndef GEMMLET_GML_BLAS_H
#define GEMMLET_GML_BLAS_H

#include "gml.h"

#ifdef __cplusplus
extern "C" {
#endif

typedef enum {
    GmlCblasRowMajor = 101,
    GmlCblasColMajor = 102
} GML_CBLAS_LAYOUT;

typedef enum {
    GmlCblasNoTrans = 111,
    GmlCblasTrans = 112
} GML_CBLAS_TRANSPOSE;

typedef enum {
    GmlCblasFixOffset = 171,
    GmlCblasColOffset = 172,
    GmlCblasRowOffset = 173
} GML_CBLAS_OFFSET;

typedef struct {
    volatile uint32_t *base;   // register base (ignored for -DGML_XIF / -DGML_ROCC)
    const gml_info *info;      // probed hardware configuration
    uint8_t *ws;               // DMA/SRAM workspace pointer
    uint32_t ws_addr;          // 32-bit device address of ws
    size_t ws_bytes;           // capacity of ws in bytes
    uint32_t max_polls;        // gml_run poll limit (0 = unlimited)
} gml_blas_ctx;

// Binds the default accelerator context used by gml_cblas_gemm_* (NULL selects scalar fallback).
void gml_blas_set_context(const gml_blas_ctx *ctx);

// Explicit-context integer BLAS GEMM (int8 or uint8 A and B selected by a_signed / b_signed).
// Returns GML_OK (falling back to scalar on unsupported shapes/offsets or NULL ctx) or a gml_err
// code on invalid matrix dimensions / leading strides or hardware bus/timeout errors.
int gml_blas_gemm_i8(const gml_blas_ctx *ctx, GML_CBLAS_LAYOUT layout,
                     GML_CBLAS_TRANSPOSE transa, GML_CBLAS_TRANSPOSE transb,
                     GML_CBLAS_OFFSET offsetc, uint32_t m, uint32_t n, uint32_t k,
                     int32_t alpha, const void *a, size_t lda, int32_t oa, int a_signed,
                     const void *b, size_t ldb, int32_t ob, int b_signed,
                     int32_t beta, int32_t *c, size_t ldc, const int32_t *oc);

// Drop-in CBLAS integer GEMM entry points using the context registered via gml_blas_set_context().
int gml_cblas_gemm_s8s8s32(GML_CBLAS_LAYOUT layout,
                           GML_CBLAS_TRANSPOSE transa, GML_CBLAS_TRANSPOSE transb,
                           GML_CBLAS_OFFSET offsetc, uint32_t m, uint32_t n, uint32_t k,
                           int32_t alpha, const int8_t *a, size_t lda, int8_t oa,
                           const int8_t *b, size_t ldb, int8_t ob,
                           int32_t beta, int32_t *c, size_t ldc, const int32_t *oc);

int gml_cblas_gemm_s8u8s32(GML_CBLAS_LAYOUT layout,
                           GML_CBLAS_TRANSPOSE transa, GML_CBLAS_TRANSPOSE transb,
                           GML_CBLAS_OFFSET offsetc, uint32_t m, uint32_t n, uint32_t k,
                           int32_t alpha, const int8_t *a, size_t lda, int8_t oa,
                           const uint8_t *b, size_t ldb, uint8_t ob,
                           int32_t beta, int32_t *c, size_t ldc, const int32_t *oc);

#ifdef GML_CBLAS_ALIASES
#define CblasRowMajor GmlCblasRowMajor
#define CblasColMajor GmlCblasColMajor
#define CblasNoTrans  GmlCblasNoTrans
#define CblasTrans    GmlCblasTrans
#define CblasFixOffset GmlCblasFixOffset
#define CblasColOffset GmlCblasColOffset
#define CblasRowOffset GmlCblasRowOffset
#define cblas_gemm_s8s8s32 gml_cblas_gemm_s8s8s32
#define cblas_gemm_s8u8s32 gml_cblas_gemm_s8u8s32
#endif

#ifdef __cplusplus
}
#endif

#endif /* GEMMLET_GML_BLAS_H */
