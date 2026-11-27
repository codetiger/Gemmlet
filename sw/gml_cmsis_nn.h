// SPDX-FileCopyrightText: 2026 Harishankar Narayanan
// SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
//
// Drop-in CMSIS-NN / TFLite Micro int8 operator wrappers for Gemmlet:
//   * CONV_2D             (`gml_cmsis_convolve_s8`)
//   * FULLY_CONNECTED     (`gml_cmsis_fully_connected_s8` & per-channel variant)
//   * DEPTHWISE_CONV_2D   (`gml_cmsis_depthwise_conv_s8`)
// Freestanding C99, zero floating-point, zero libgcc on RV32I/IMC.
//
// Follows CMSIS-NN / TFLite Micro int8 quantization conventions:
//   acc = sum_k (input[k] + input_offset) * filter[k] + bias
//   out = clamp(MultiplyByQuantizedMultiplier(acc, multiplier, shift) + output_offset, min, max)
// (Note: CMSIS-NN's `input_offset` equals `-zp_in`.)
// When a valid Gemmlet device context is registered (`gml_cmsis_set_device`) and `ctx->buf` holds
// the required scratch/SRAM workspace, operators offload GEMM + hardware MODE[9]/MODE[10]
// requantization to Gemmlet (including bounded-SRAM K-splitting via OP_LOAD_C and channel-grouped
// block-diagonal B for depthwise conv); otherwise they fall back automatically to bit-exact scalar
// RISC-V reference execution.
#ifndef GEMMLET_GML_CMSIS_NN_H
#define GEMMLET_GML_CMSIS_NN_H

#include "gml.h"

#ifdef __cplusplus
extern "C" {
#endif

typedef enum {
    GML_ARM_CMSIS_NN_SUCCESS = 0,
    GML_ARM_CMSIS_NN_ARG_ERROR = -1,
    GML_ARM_CMSIS_NN_NO_IMPL_ERROR = -2
} gml_cmsis_nn_status;

typedef struct {
    void *buf;         // core-visible workspace buffer (plus small host bias scratch)
    int32_t size;      // buffer size in bytes
} gml_cmsis_nn_context;

typedef struct {
    int32_t w;
    int32_t h;
} gml_cmsis_nn_tile;

typedef struct {
    int32_t n;
    int32_t h;
    int32_t w;
    int32_t c;
} gml_cmsis_nn_dims;

typedef struct {
    int32_t min;
    int32_t max;
} gml_cmsis_nn_activation;

typedef struct {
    int32_t *multiplier;
    int32_t *shift;
} gml_cmsis_nn_per_channel_quant_params;

typedef struct {
    int32_t multiplier;
    int32_t shift;
} gml_cmsis_nn_per_tensor_quant_params;

typedef struct {
    int32_t input_offset;    // -zp_in in [-127, 128]
    int32_t output_offset;   // zp_out in [-128, 127]
    gml_cmsis_nn_tile stride;
    gml_cmsis_nn_tile padding;
    gml_cmsis_nn_tile dilation;
    gml_cmsis_nn_activation activation;
} gml_cmsis_nn_conv_params;

typedef struct {
    int32_t input_offset;
    int32_t output_offset;
    int32_t ch_mult;
    gml_cmsis_nn_tile stride;
    gml_cmsis_nn_tile padding;
    gml_cmsis_nn_tile dilation;
    gml_cmsis_nn_activation activation;
} gml_cmsis_nn_dw_conv_params;

typedef struct {
    int32_t input_offset;
    int32_t filter_offset;   // 0 for symmetric int8 TFLite weights
    int32_t output_offset;
    gml_cmsis_nn_activation activation;
} gml_cmsis_nn_fc_params;

typedef struct {
    volatile uint32_t *base;
    const gml_info *info;
    uint32_t ws_addr;        // 32-bit device address of ctx->buf (or offset delta if ws_addr_is_direct = 0)
    uint32_t max_polls;
    uint8_t fc_rounding;     // GML_ROUND_DOUBLE (CMSIS-NN default) or GML_ROUND_SINGLE (LiteRT ref FC)
} gml_cmsis_device;

// Registers the active Gemmlet device (pass NULL to force pure scalar RISC-V execution).
void gml_cmsis_set_device(const gml_cmsis_device *dev);

int32_t gml_cmsis_convolve_s8_get_buffer_size(const gml_cmsis_nn_dims *input_dims,
                                              const gml_cmsis_nn_dims *filter_dims,
                                              const gml_cmsis_nn_dims *output_dims);

gml_cmsis_nn_status gml_cmsis_convolve_s8(const gml_cmsis_nn_context *ctx,
                                          const gml_cmsis_nn_conv_params *conv_params,
                                          const gml_cmsis_nn_per_channel_quant_params *quant_params,
                                          const gml_cmsis_nn_dims *input_dims, const int8_t *input_data,
                                          const gml_cmsis_nn_dims *filter_dims, const int8_t *filter_data,
                                          const gml_cmsis_nn_dims *bias_dims, const int32_t *bias_data,
                                          const gml_cmsis_nn_dims *output_dims, int8_t *output_data);

int32_t gml_cmsis_fully_connected_s8_get_buffer_size(const gml_cmsis_nn_dims *filter_dims);

gml_cmsis_nn_status gml_cmsis_fully_connected_s8(const gml_cmsis_nn_context *ctx,
                                                 const gml_cmsis_nn_fc_params *fc_params,
                                                 const gml_cmsis_nn_per_tensor_quant_params *quant_params,
                                                 const gml_cmsis_nn_dims *input_dims, const int8_t *input_data,
                                                 const gml_cmsis_nn_dims *filter_dims, const int8_t *filter_data,
                                                 const gml_cmsis_nn_dims *bias_dims, const int32_t *bias_data,
                                                 const gml_cmsis_nn_dims *output_dims, int8_t *output_data);

gml_cmsis_nn_status gml_cmsis_fully_connected_per_channel_s8(
    const gml_cmsis_nn_context *ctx,
    const gml_cmsis_nn_fc_params *fc_params,
    const gml_cmsis_nn_per_channel_quant_params *quant_params,
    const gml_cmsis_nn_dims *input_dims, const int8_t *input_data,
    const gml_cmsis_nn_dims *filter_dims, const int8_t *filter_data,
    const gml_cmsis_nn_dims *bias_dims, const int32_t *bias_data,
    const gml_cmsis_nn_dims *output_dims, int8_t *output_data);

int32_t gml_cmsis_depthwise_conv_s8_get_buffer_size(const gml_cmsis_nn_dims *input_dims,
                                                    const gml_cmsis_nn_dims *filter_dims,
                                                    const gml_cmsis_nn_dims *output_dims);

gml_cmsis_nn_status gml_cmsis_depthwise_conv_s8(const gml_cmsis_nn_context *ctx,
                                                const gml_cmsis_nn_dw_conv_params *dw_conv_params,
                                                const gml_cmsis_nn_per_channel_quant_params *quant_params,
                                                const gml_cmsis_nn_dims *input_dims, const int8_t *input_data,
                                                const gml_cmsis_nn_dims *filter_dims, const int8_t *filter_data,
                                                const gml_cmsis_nn_dims *bias_dims, const int32_t *bias_data,
                                                const gml_cmsis_nn_dims *output_dims, int8_t *output_data);

#ifdef GML_CMSIS_NN_ALIASES
typedef gml_cmsis_nn_status arm_cmsis_nn_status;
typedef gml_cmsis_nn_context cmsis_nn_context;
typedef gml_cmsis_nn_tile cmsis_nn_tile;
typedef gml_cmsis_nn_dims cmsis_nn_dims;
typedef gml_cmsis_nn_activation cmsis_nn_activation;
typedef gml_cmsis_nn_per_channel_quant_params cmsis_nn_per_channel_quant_params;
typedef gml_cmsis_nn_per_tensor_quant_params cmsis_nn_per_tensor_quant_params;
typedef gml_cmsis_nn_conv_params cmsis_nn_conv_params;
typedef gml_cmsis_nn_dw_conv_params cmsis_nn_dw_conv_params;
typedef gml_cmsis_nn_fc_params cmsis_nn_fc_params;
#define ARM_CMSIS_NN_SUCCESS GML_ARM_CMSIS_NN_SUCCESS
#define ARM_CMSIS_NN_ARG_ERROR GML_ARM_CMSIS_NN_ARG_ERROR
#define arm_convolve_wrapper_s8(ctx, cp, qp, id, ix, fd, fx, bd, bx, od, ox) \
    gml_cmsis_convolve_s8((ctx), (cp), (qp), (id), (ix), (fd), (fx), (bd), (bx), (od), (ox))
#define arm_fully_connected_s8 gml_cmsis_fully_connected_s8
#define arm_depthwise_conv_wrapper_s8 gml_cmsis_depthwise_conv_s8
#endif

#ifdef __cplusplus
}
#endif

#endif /* GEMMLET_GML_CMSIS_NN_H */
