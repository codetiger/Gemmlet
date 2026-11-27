// SPDX-FileCopyrightText: 2026 Harishankar Narayanan
// SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
//
// CMSIS-NN / TFLite Micro int8 operator wrappers for Gemmlet with bit-exact scalar fallback.
// Pure 32/64-bit integer arithmetic (no division, no floating-point, zero libgcc on RV32I/IMC).
#include "gml_cmsis_nn.h"

static const gml_cmsis_device *g_cmsis_dev = NULL;

void gml_cmsis_set_device(const gml_cmsis_device *dev) {
    g_cmsis_dev = dev;
}

// 32x32 -> 64 signed multiply using only 32-bit halves so RV32I without M orRV32IMC never calls
// __muldi3 from libgcc.
static int64_t mul32x32_64(int32_t a, int32_t b) {
    uint32_t ua = a < 0 ? (0u - (uint32_t)a) : (uint32_t)a;
    uint32_t ub = b < 0 ? (0u - (uint32_t)b) : (uint32_t)b;
    uint32_t a0 = ua & 0xFFFFu, a1 = ua >> 16;
    uint32_t b0 = ub & 0xFFFFu, b1 = ub >> 16;
    uint32_t p00 = a0 * b0;
    uint32_t p01 = a0 * b1;
    uint32_t p10 = a1 * b0;
    uint32_t p11 = a1 * b1;
    uint32_t mid = (p00 >> 16) + (p01 & 0xFFFFu) + (p10 & 0xFFFFu);
    uint32_t lo = (p00 & 0xFFFFu) | (mid << 16);
    uint32_t hi = p11 + (p01 >> 16) + (p10 >> 16) + (mid >> 16);
    uint64_t mag = ((uint64_t)hi << 32) | (uint64_t)lo;
    if ((a < 0) ^ (b < 0))
        mag = 0ull - mag;
    return (int64_t)mag;
}

// Bit-exact TFLite requantize (matches model/gemmlet/requant.py & rtl/core/gml_requant.sv).
static int8_t requant_lane(int32_t acc, int32_t bias, int32_t m0, int32_t shift_raw,
                           int32_t zp_out, int32_t act_min, int32_t act_max, uint8_t rounding) {
    int32_t s = shift_raw < -31 ? -31 : (shift_raw > 30 ? 30 : shift_raw);
    int32_t x = (int32_t)((uint32_t)acc + (uint32_t)bias);
    int32_t scaled;
    if (rounding == GML_ROUND_SINGLE) {
        int32_t total_rshift = 31 - s;
        int64_t prod = mul32x32_64(x, m0);
        uint64_t round_bit = 1ull << (unsigned)(total_rshift - 1);
        int64_t nudged = (int64_t)((uint64_t)prod + round_bit);
        scaled = (int32_t)(nudged >> (unsigned)total_rshift);
    } else {
        int32_t lshift = s > 0 ? s : 0;
        int32_t rshift = s < 0 ? -s : 0;
        int32_t xs = (int32_t)((uint32_t)x << (unsigned)lshift);
        int32_t ab32;
        if (xs == (int32_t)0x80000000u && m0 == (int32_t)0x80000000u) {
            ab32 = 0x7FFFFFFF;
        } else {
            int64_t ab64 = mul32x32_64(xs, m0);
            uint64_t nudge = (ab64 >= 0) ? (1ull << 30) : ((1ull << 30) - 1ull);
            ab32 = (int32_t)((int64_t)((uint64_t)ab64 + nudge) >> 31);
        }
        if (rshift == 0) {
            scaled = ab32;
        } else {
            uint32_t mask = (1u << (unsigned)rshift) - 1u;
            uint32_t rem = (uint32_t)ab32 & mask;
            uint32_t thr = (mask >> 1) + (ab32 < 0 ? 1u : 0u);
            scaled = (ab32 >> (unsigned)rshift) + (rem > thr ? 1 : 0);
        }
    }
    int32_t y = scaled + zp_out;
    if (y < act_min)
        y = act_min;
    if (y > act_max)
        y = act_max;
    return (int8_t)y;
}

static size_t align_sz(size_t x, size_t a) {
    return (x + a - 1u) & ~(a - 1u);
}

int32_t gml_cmsis_convolve_s8_get_buffer_size(const gml_cmsis_nn_dims *input_dims,
                                              const gml_cmsis_nn_dims *filter_dims,
                                              const gml_cmsis_nn_dims *output_dims) {
    if (!input_dims || !filter_dims || !output_dims)
        return 0;
    const gml_info *info = (g_cmsis_dev && g_cmsis_dev->info) ? g_cmsis_dev->info : NULL;
    uint32_t tile = info ? info->tile : 8u;
    uint32_t m = (uint32_t)output_dims->h * (uint32_t)output_dims->w;
    uint32_t n = (uint32_t)output_dims->c;
    uint32_t k = (uint32_t)filter_dims->h * (uint32_t)filter_dims->w * (uint32_t)input_dims->c;
    size_t ws = info ? gml_layer_workspace_bytes_info(m, n, k, info)
                     : gml_layer_workspace_bytes(m, n, k, tile);
    // Reserve host scratch after core workspace: transposed B (k * n) + folded int32 bias (4 * n)
    size_t host_scratch = align_sz((size_t)k * (size_t)n, 16u) + align_sz(4u * (size_t)n, 16u) + 128u;
    size_t tot = align_sz(ws, 64u) + host_scratch;
    return tot <= 0x7FFFFFFFu ? (int32_t)tot : 0;
}

gml_cmsis_nn_status gml_cmsis_convolve_s8(const gml_cmsis_nn_context *ctx,
                                          const gml_cmsis_nn_conv_params *conv_params,
                                          const gml_cmsis_nn_per_channel_quant_params *quant_params,
                                          const gml_cmsis_nn_dims *input_dims, const int8_t *input_data,
                                          const gml_cmsis_nn_dims *filter_dims, const int8_t *filter_data,
                                          const gml_cmsis_nn_dims *bias_dims, const int32_t *bias_data,
                                          const gml_cmsis_nn_dims *output_dims, int8_t *output_data) {
    (void)bias_dims;
    if (!conv_params || !quant_params || !quant_params->multiplier || !quant_params->shift
        || !input_dims || !input_data || !filter_dims || !filter_data || !output_dims || !output_data)
        return GML_ARM_CMSIS_NN_ARG_ERROR;
    if (input_dims->n <= 0 || input_dims->h <= 0 || input_dims->w <= 0 || input_dims->c <= 0
        || filter_dims->h <= 0 || filter_dims->w <= 0 || output_dims->h <= 0 || output_dims->w <= 0
        || output_dims->c <= 0 || conv_params->stride.h <= 0 || conv_params->stride.w <= 0
        || conv_params->dilation.h <= 0 || conv_params->dilation.w <= 0
        || conv_params->padding.h < 0 || conv_params->padding.w < 0
        || conv_params->input_offset < -128 || conv_params->input_offset > 128)
        return GML_ARM_CMSIS_NN_ARG_ERROR;

    int32_t batches = input_dims->n;
    uint32_t ih = (uint32_t)input_dims->h, iw = (uint32_t)input_dims->w, ic = (uint32_t)input_dims->c;
    uint32_t kh = (uint32_t)filter_dims->h, kw = (uint32_t)filter_dims->w;
    uint32_t oh = (uint32_t)output_dims->h, ow = (uint32_t)output_dims->w, oc = (uint32_t)output_dims->c;
    uint32_t m = oh * ow;
    uint32_t k = kh * kw * ic;
    int32_t zp_in = -conv_params->input_offset;
    int32_t act_min = conv_params->activation.min < -128 ? -128 : conv_params->activation.min;
    int32_t act_max = conv_params->activation.max > 127 ? 127 : conv_params->activation.max;

    // Hardware path when device is registered, dilation == (1, 1), zp_in fits int8 [-128, 127], and ctx->buf fits.
    if (g_cmsis_dev && g_cmsis_dev->info && g_cmsis_dev->info->epilogue
        && conv_params->dilation.h == 1 && conv_params->dilation.w == 1
        && zp_in >= -128 && zp_in <= 127 && ctx && ctx->buf && ctx->size > 0) {
        const gml_info *info = g_cmsis_dev->info;
        uint32_t al = info->port_bytes > 64u ? info->port_bytes : 64u;
        size_t ws_need = gml_layer_workspace_bytes_info(m, oc, k, info);
        size_t b_bytes = align_sz((size_t)k * (size_t)oc, 16u);
        size_t bias_bytes = align_sz(4u * (size_t)oc, 16u);
        if (ws_need > 0u && align_sz(ws_need, al) + b_bytes + bias_bytes + al <= (size_t)ctx->size) {
            uintptr_t raw = (uintptr_t)ctx->buf;
            uintptr_t aligned = (raw + (uintptr_t)al - 1u) & ~((uintptr_t)al - 1u);
            uint32_t pad_delta = (uint32_t)(aligned - raw);
            uint8_t *ws = (uint8_t *)aligned;
            uint32_t ws_addr = g_cmsis_dev->ws_addr + pad_delta;
            int8_t *b_trans = (int8_t *)(ws + align_sz(ws_need, al));
            int32_t *folded_bias = (int32_t *)(void *)((uint8_t *)b_trans + b_bytes);

            // Transpose OHWI filter [oc][kh*kw*ic] -> k-major [k][oc] once across the batch.
            for (uint32_t co = 0u; co < oc; co++) {
                const int8_t *frow = filter_data + (size_t)co * (size_t)k;
                for (uint32_t kk = 0u; kk < k; kk++)
                    b_trans[(size_t)kk * (size_t)oc + co] = frow[kk];
            }
            gml_fold_input_zp(folded_bias, bias_data, b_trans, oc, k, oc, zp_in);
            gml_requant rq = {.bias = folded_bias, .m0 = quant_params->multiplier,
                              .shift = quant_params->shift, .zp_out = (int8_t)conv_params->output_offset,
                              .act_min = (int8_t)act_min, .act_max = (int8_t)act_max,
                              .rounding = GML_ROUND_DOUBLE};
            gml_conv gc = {.h = ih, .w = iw, .c = ic, .kh = kh, .kw = kw,
                           .stride_h = (uint32_t)conv_params->stride.h,
                           .stride_w = (uint32_t)conv_params->stride.w,
                           .pad_top = (uint32_t)conv_params->padding.h,
                           .pad_left = (uint32_t)conv_params->padding.w,
                           .out_h = oh, .out_w = ow, .pad_value = (int8_t)zp_in};
            gml_gemm_plan plan;
            // Pack B + epilogue once on batch 0, then pack A straight from NHWC via gml_layer_prepare_conv_input!
            int rc = gml_layer_prepare(&plan, ws, ws_addr, info, b_trans, k, b_trans, oc, m, oc, k, &rq);
            if (rc == GML_OK) {
                for (int32_t b = 0; b < batches; b++) {
                    const int8_t *xin = input_data + (size_t)b * ih * iw * ic;
                    int8_t *yout = output_data + (size_t)b * m * oc;
                    rc = gml_layer_prepare_conv_input(&plan, ws, info, xin, &gc);
                    if (rc != GML_OK)
                        return GML_ARM_CMSIS_NN_ARG_ERROR;
                    rc = gml_run(g_cmsis_dev->base, info, plan.prog, plan.prog_len, g_cmsis_dev->max_polls);
                    if (rc != GML_OK)
                        return GML_ARM_CMSIS_NN_ARG_ERROR;
                    gml_layer_finish(&plan, ws, yout, oc, m, oc);
                }
                return GML_ARM_CMSIS_NN_SUCCESS;
            }
        }
    }

    // Scalar RISC-V fallback (handles any dilation, zp_in = -128 / input_offset = 128, or NULL device)
    for (int32_t b = 0; b < batches; b++) {
        const int8_t *xin = input_data + (size_t)b * ih * iw * ic;
        int8_t *yout = output_data + (size_t)b * m * oc;
        for (uint32_t oy = 0u; oy < oh; oy++) {
            for (uint32_t ox = 0u; ox < ow; ox++) {
                int8_t *out_pix = yout + ((size_t)oy * ow + ox) * oc;
                for (uint32_t co = 0u; co < oc; co++) {
                    const int8_t *f = filter_data + (size_t)co * k;
                    uint32_t acc = 0u;
                    for (uint32_t ky = 0u; ky < kh; ky++) {
                        int32_t iy = (int32_t)(oy * (uint32_t)conv_params->stride.h)
                                   + (int32_t)(ky * (uint32_t)conv_params->dilation.h)
                                   - conv_params->padding.h;
                        if (iy < 0 || iy >= (int32_t)ih)
                            continue;
                        for (uint32_t kx = 0u; kx < kw; kx++) {
                            int32_t ix = (int32_t)(ox * (uint32_t)conv_params->stride.w)
                                       + (int32_t)(kx * (uint32_t)conv_params->dilation.w)
                                       - conv_params->padding.w;
                            if (ix < 0 || ix >= (int32_t)iw)
                                continue;
                            const int8_t *in_pix = xin + ((size_t)iy * iw + (size_t)ix) * ic;
                            const int8_t *fw = f + ((size_t)ky * kw + kx) * ic;
                            for (uint32_t ci = 0u; ci < ic; ci++) {
                                int32_t iv = (int32_t)in_pix[ci] + conv_params->input_offset;
                                acc += (uint32_t)(iv * (int32_t)fw[ci]);
                            }
                        }
                    }
                    out_pix[co] = requant_lane((int32_t)acc, bias_data ? bias_data[co] : 0,
                                               quant_params->multiplier[co], quant_params->shift[co],
                                               conv_params->output_offset, act_min, act_max, GML_ROUND_DOUBLE);
                }
            }
        }
    }
    return GML_ARM_CMSIS_NN_SUCCESS;
}

int32_t gml_cmsis_fully_connected_s8_get_buffer_size(const gml_cmsis_nn_dims *filter_dims) {
    if (!filter_dims)
        return 0;
    const gml_info *info = (g_cmsis_dev && g_cmsis_dev->info) ? g_cmsis_dev->info : NULL;
    uint32_t tile = info ? info->tile : 8u;
    uint32_t k = (uint32_t)filter_dims->n;
    uint32_t n = (uint32_t)filter_dims->c;
    size_t ws = info ? gml_layer_workspace_bytes_info(tile, n, k, info)
                     : gml_layer_workspace_bytes(tile, n, k, tile);
    size_t host_scratch = align_sz((size_t)k * (size_t)n, 16u) + align_sz(12u * (size_t)n, 16u) + 128u;
    size_t tot = align_sz(ws, 64u) + host_scratch;
    return tot <= 0x7FFFFFFFu ? (int32_t)tot : 0;
}

static gml_cmsis_nn_status fc_impl(const gml_cmsis_nn_context *ctx,
                                   const gml_cmsis_nn_fc_params *fc_params,
                                   const int32_t *mult_arr, const int32_t *shift_arr,
                                   int32_t mult_scalar, int32_t shift_scalar,
                                   const gml_cmsis_nn_dims *input_dims, const int8_t *input_data,
                                   const gml_cmsis_nn_dims *filter_dims, const int8_t *filter_data,
                                   const int32_t *bias_data,
                                   const gml_cmsis_nn_dims *output_dims, int8_t *output_data) {
    if (!fc_params || !input_dims || !input_data || !filter_dims || !filter_data
        || !output_dims || !output_data)
        return GML_ARM_CMSIS_NN_ARG_ERROR;
    if (output_dims->n <= 0 || filter_dims->n <= 0 || output_dims->c <= 0)
        return GML_ARM_CMSIS_NN_ARG_ERROR;
    uint32_t m = (uint32_t)output_dims->n;
    uint32_t k = (uint32_t)filter_dims->n;
    uint32_t n = (uint32_t)output_dims->c;
    int32_t zp_in = -fc_params->input_offset;
    int32_t act_min = fc_params->activation.min < -128 ? -128 : fc_params->activation.min;
    int32_t act_max = fc_params->activation.max > 127 ? 127 : fc_params->activation.max;
    uint8_t rounding = g_cmsis_dev ? g_cmsis_dev->fc_rounding : GML_ROUND_DOUBLE;

    if (g_cmsis_dev && g_cmsis_dev->info && g_cmsis_dev->info->epilogue
        && (rounding == GML_ROUND_DOUBLE || g_cmsis_dev->info->round1)
        && fc_params->filter_offset == 0 && ctx && ctx->buf && ctx->size > 0) {
        const gml_info *info = g_cmsis_dev->info;
        uint32_t al = info->port_bytes > 64u ? info->port_bytes : 64u;
        size_t b_bytes = align_sz((size_t)k * (size_t)n, 16u);
        size_t q_bytes = align_sz(4u * (size_t)n, 16u) * (mult_arr ? 1u : 3u);
        size_t ws_full = gml_layer_workspace_bytes_info(m, n, k, info);
        if (ws_full > 0u && align_sz(ws_full, al) + b_bytes + q_bytes + al <= (size_t)ctx->size) {
            uintptr_t raw = (uintptr_t)ctx->buf;
            uintptr_t aligned = (raw + (uintptr_t)al - 1u) & ~((uintptr_t)al - 1u);
            uint32_t pad_delta = (uint32_t)(aligned - raw);
            uint8_t *ws = (uint8_t *)aligned;
            uint32_t ws_addr = g_cmsis_dev->ws_addr + pad_delta;
            int8_t *b_trans = (int8_t *)(ws + align_sz(ws_full, al));
            int32_t *folded_bias = (int32_t *)(void *)((uint8_t *)b_trans + b_bytes);
            const int32_t *m0_ptr = mult_arr;
            const int32_t *sh_ptr = shift_arr;
            if (!mult_arr) {
                int32_t *m0_buf = (int32_t *)(void *)((uint8_t *)folded_bias + align_sz(4u * (size_t)n, 16u));
                int32_t *sh_buf = (int32_t *)(void *)((uint8_t *)m0_buf + align_sz(4u * (size_t)n, 16u));
                for (uint32_t j = 0u; j < n; j++) {
                    m0_buf[j] = mult_scalar;
                    sh_buf[j] = shift_scalar;
                }
                m0_ptr = m0_buf;
                sh_ptr = sh_buf;
            }
            // CMSIS-NN FC filter layout is [n][k] (output_ch major) -> transpose to [k][n].
            for (uint32_t j = 0u; j < n; j++) {
                const int8_t *frow = filter_data + (size_t)j * k;
                for (uint32_t kk = 0u; kk < k; kk++)
                    b_trans[(size_t)kk * n + j] = frow[kk];
            }
            gml_fold_input_zp(folded_bias, bias_data, b_trans, n, k, n, zp_in);
            gml_requant rq = {.bias = folded_bias, .m0 = m0_ptr, .shift = sh_ptr,
                              .zp_out = (int8_t)fc_params->output_offset,
                              .act_min = (int8_t)act_min, .act_max = (int8_t)act_max,
                              .rounding = rounding};
            int rc = gml_layer_run(g_cmsis_dev->base, info, ws, ws_addr, input_data, k,
                                   b_trans, n, output_data, n, m, n, k, &rq, g_cmsis_dev->max_polls);
            if (rc == GML_OK)
                return GML_ARM_CMSIS_NN_SUCCESS;
        }
    }

    for (uint32_t i = 0u; i < m; i++) {
        const int8_t *xrow = input_data + (size_t)i * k;
        int8_t *yrow = output_data + (size_t)i * n;
        for (uint32_t j = 0u; j < n; j++) {
            const int8_t *frow = filter_data + (size_t)j * k;
            uint32_t acc = 0u;
            for (uint32_t kk = 0u; kk < k; kk++) {
                int32_t iv = (int32_t)xrow[kk] + fc_params->input_offset;
                int32_t fv = (int32_t)frow[kk] + fc_params->filter_offset;
                acc += (uint32_t)(iv * fv);
            }
            int32_t m0 = mult_arr ? mult_arr[j] : mult_scalar;
            int32_t sh = shift_arr ? shift_arr[j] : shift_scalar;
            yrow[j] = requant_lane((int32_t)acc, bias_data ? bias_data[j] : 0, m0, sh,
                                   fc_params->output_offset, act_min, act_max, rounding);
        }
    }
    return GML_ARM_CMSIS_NN_SUCCESS;
}

gml_cmsis_nn_status gml_cmsis_fully_connected_s8(const gml_cmsis_nn_context *ctx,
                                                 const gml_cmsis_nn_fc_params *fc_params,
                                                 const gml_cmsis_nn_per_tensor_quant_params *quant_params,
                                                 const gml_cmsis_nn_dims *input_dims, const int8_t *input_data,
                                                 const gml_cmsis_nn_dims *filter_dims, const int8_t *filter_data,
                                                 const gml_cmsis_nn_dims *bias_dims, const int32_t *bias_data,
                                                 const gml_cmsis_nn_dims *output_dims, int8_t *output_data) {
    (void)bias_dims;
    if (!quant_params)
        return GML_ARM_CMSIS_NN_ARG_ERROR;
    return fc_impl(ctx, fc_params, NULL, NULL, quant_params->multiplier, quant_params->shift,
                   input_dims, input_data, filter_dims, filter_data, bias_data, output_dims, output_data);
}

gml_cmsis_nn_status gml_cmsis_fully_connected_per_channel_s8(
    const gml_cmsis_nn_context *ctx,
    const gml_cmsis_nn_fc_params *fc_params,
    const gml_cmsis_nn_per_channel_quant_params *quant_params,
    const gml_cmsis_nn_dims *input_dims, const int8_t *input_data,
    const gml_cmsis_nn_dims *filter_dims, const int8_t *filter_data,
    const gml_cmsis_nn_dims *bias_dims, const int32_t *bias_data,
    const gml_cmsis_nn_dims *output_dims, int8_t *output_data) {
    (void)bias_dims;
    if (!quant_params || !quant_params->multiplier || !quant_params->shift)
        return GML_ARM_CMSIS_NN_ARG_ERROR;
    return fc_impl(ctx, fc_params, quant_params->multiplier, quant_params->shift, 0, 0,
                   input_dims, input_data, filter_dims, filter_data, bias_data, output_dims, output_data);
}

int32_t gml_cmsis_depthwise_conv_s8_get_buffer_size(const gml_cmsis_nn_dims *input_dims,
                                                    const gml_cmsis_nn_dims *filter_dims,
                                                    const gml_cmsis_nn_dims *output_dims) {
    if (!input_dims || !filter_dims || !output_dims)
        return 0;
    const gml_info *info = (g_cmsis_dev && g_cmsis_dev->info) ? g_cmsis_dev->info : NULL;
    uint32_t tile = info ? info->tile : 8u;
    size_t ws = info ? gml_depthwise_workspace_bytes_info((uint32_t)output_dims->h, (uint32_t)output_dims->w,
                                                          (uint32_t)filter_dims->h, (uint32_t)filter_dims->w, info)
                     : gml_depthwise_workspace_bytes((uint32_t)output_dims->h, (uint32_t)output_dims->w,
                                                     (uint32_t)filter_dims->h, (uint32_t)filter_dims->w, tile);
    size_t tot = align_sz(ws, 64u) + align_sz(4u * (size_t)output_dims->c, 16u) + 128u;
    return tot <= 0x7FFFFFFFu ? (int32_t)tot : 0;
}

gml_cmsis_nn_status gml_cmsis_depthwise_conv_s8(const gml_cmsis_nn_context *ctx,
                                                const gml_cmsis_nn_dw_conv_params *dw_conv_params,
                                                const gml_cmsis_nn_per_channel_quant_params *quant_params,
                                                const gml_cmsis_nn_dims *input_dims, const int8_t *input_data,
                                                const gml_cmsis_nn_dims *filter_dims, const int8_t *filter_data,
                                                const gml_cmsis_nn_dims *bias_dims, const int32_t *bias_data,
                                                const gml_cmsis_nn_dims *output_dims, int8_t *output_data) {
    (void)bias_dims;
    if (!dw_conv_params || !quant_params || !quant_params->multiplier || !quant_params->shift
        || !input_dims || !input_data || !filter_dims || !filter_data || !output_dims || !output_data)
        return GML_ARM_CMSIS_NN_ARG_ERROR;
    if (input_dims->n <= 0 || input_dims->h <= 0 || input_dims->w <= 0 || input_dims->c <= 0
        || filter_dims->h <= 0 || filter_dims->w <= 0 || output_dims->h <= 0 || output_dims->w <= 0
        || output_dims->c <= 0 || dw_conv_params->ch_mult <= 0
        || dw_conv_params->stride.h <= 0 || dw_conv_params->stride.w <= 0
        || dw_conv_params->dilation.h <= 0 || dw_conv_params->dilation.w <= 0)
        return GML_ARM_CMSIS_NN_ARG_ERROR;

    int32_t batches = input_dims->n;
    uint32_t ih = (uint32_t)input_dims->h, iw = (uint32_t)input_dims->w, ic = (uint32_t)input_dims->c;
    uint32_t kh = (uint32_t)filter_dims->h, kw = (uint32_t)filter_dims->w;
    uint32_t oh = (uint32_t)output_dims->h, ow = (uint32_t)output_dims->w, oc = (uint32_t)output_dims->c;
    uint32_t ch_mult = (uint32_t)dw_conv_params->ch_mult;
    int32_t zp_in = -dw_conv_params->input_offset;
    int32_t act_min = dw_conv_params->activation.min < -128 ? -128 : dw_conv_params->activation.min;
    int32_t act_max = dw_conv_params->activation.max > 127 ? 127 : dw_conv_params->activation.max;

    if (g_cmsis_dev && g_cmsis_dev->info && g_cmsis_dev->info->epilogue
        && ch_mult == 1u && oc == ic && dw_conv_params->dilation.h == 1 && dw_conv_params->dilation.w == 1
        && zp_in >= -128 && zp_in <= 127 && ctx && ctx->buf && ctx->size > 0) {
        const gml_info *info = g_cmsis_dev->info;
        uint32_t al = info->port_bytes > 64u ? info->port_bytes : 64u;
        size_t ws_need = gml_depthwise_workspace_bytes_info(oh, ow, kh, kw, info);
        size_t bias_bytes = align_sz(4u * (size_t)oc, 16u);
        if (ws_need > 0u && align_sz(ws_need, al) + bias_bytes + al <= (size_t)ctx->size) {
            uintptr_t raw = (uintptr_t)ctx->buf;
            uintptr_t aligned = (raw + (uintptr_t)al - 1u) & ~((uintptr_t)al - 1u);
            uint32_t pad_delta = (uint32_t)(aligned - raw);
            uint8_t *ws = (uint8_t *)aligned;
            uint32_t ws_addr = g_cmsis_dev->ws_addr + pad_delta;
            int32_t *folded_bias = (int32_t *)(void *)(ws + align_sz(ws_need, al));
            gml_fold_input_zp(folded_bias, bias_data, filter_data, oc, kh * kw, oc, zp_in);
            gml_requant rq = {.bias = folded_bias, .m0 = quant_params->multiplier,
                              .shift = quant_params->shift, .zp_out = (int8_t)dw_conv_params->output_offset,
                              .act_min = (int8_t)act_min, .act_max = (int8_t)act_max,
                              .rounding = GML_ROUND_DOUBLE};
            gml_conv gc = {.h = ih, .w = iw, .c = ic, .kh = kh, .kw = kw,
                           .stride_h = (uint32_t)dw_conv_params->stride.h,
                           .stride_w = (uint32_t)dw_conv_params->stride.w,
                           .pad_top = (uint32_t)dw_conv_params->padding.h,
                           .pad_left = (uint32_t)dw_conv_params->padding.w,
                           .out_h = oh, .out_w = ow, .pad_value = (int8_t)zp_in};
            for (int32_t b = 0; b < batches; b++) {
                const int8_t *xin = input_data + (size_t)b * ih * iw * ic;
                int8_t *yout = output_data + (size_t)b * oh * ow * oc;
                int rc = gml_depthwise_run(g_cmsis_dev->base, info, ws, ws_addr, xin, &gc,
                                           filter_data, oc, yout, oc, &rq, g_cmsis_dev->max_polls);
                if (rc != GML_OK)
                    return GML_ARM_CMSIS_NN_ARG_ERROR;
            }
            return GML_ARM_CMSIS_NN_SUCCESS;
        }
    }

    for (int32_t b = 0; b < batches; b++) {
        const int8_t *xin = input_data + (size_t)b * ih * iw * ic;
        int8_t *yout = output_data + (size_t)b * oh * ow * oc;
        for (uint32_t oy = 0u; oy < oh; oy++) {
            for (uint32_t ox = 0u; ox < ow; ox++) {
                int8_t *out_pix = yout + ((size_t)oy * ow + ox) * oc;
                for (uint32_t ci = 0u; ci < ic; ci++) {
                    for (uint32_t m_idx = 0u; m_idx < ch_mult; m_idx++) {
                        uint32_t co = ci * ch_mult + m_idx;
                        uint32_t acc = 0u;
                        for (uint32_t ky = 0u; ky < kh; ky++) {
                            int32_t iy = (int32_t)(oy * (uint32_t)dw_conv_params->stride.h)
                                       + (int32_t)(ky * (uint32_t)dw_conv_params->dilation.h)
                                       - dw_conv_params->padding.h;
                            if (iy < 0 || iy >= (int32_t)ih)
                                continue;
                            for (uint32_t kx = 0u; kx < kw; kx++) {
                                int32_t ix = (int32_t)(ox * (uint32_t)dw_conv_params->stride.w)
                                           + (int32_t)(kx * (uint32_t)dw_conv_params->dilation.w)
                                           - dw_conv_params->padding.w;
                                if (ix < 0 || ix >= (int32_t)iw)
                                    continue;
                                int32_t iv = (int32_t)xin[((size_t)iy * iw + (size_t)ix) * ic + ci]
                                           + dw_conv_params->input_offset;
                                int32_t fv = (int32_t)filter_data[((size_t)ky * kw + kx) * oc + co];
                                acc += (uint32_t)(iv * fv);
                            }
                        }
                        out_pix[co] = requant_lane((int32_t)acc, bias_data ? bias_data[co] : 0,
                                                   quant_params->multiplier[co], quant_params->shift[co],
                                                   dw_conv_params->output_offset, act_min, act_max,
                                                   GML_ROUND_DOUBLE);
                    }
                }
            }
        }
    }
    return GML_ARM_CMSIS_NN_SUCCESS;
}
