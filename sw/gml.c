// SPDX-FileCopyrightText: 2026 Harishankar Narayanan
// SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
//
// Bare-metal Gemmlet driver. Reference implementations: model/gemmlet/isa.py (program),
// model/gemmlet/packing.py (packing), verif/tb/gml_tb.py (run sequence).
#include "gml.h"

#if defined(GML_XIF) && defined(GML_ROCC)
#error "define at most one of GML_XIF and GML_ROCC"
#endif

#ifdef GML_XIF
// Registers reached with the CV-X-IF custom instructions of gml_xif_regs (spec 6.4):
// gml.wr rs1, rs2 / gml.rd rd, rs1 on custom-0. uintptr_t makes RV64 (CVA6) as safe as RV32.
static inline uint32_t gml_rd(uint32_t off) {
    uintptr_t v;
    __asm__ volatile(".insn r 0x0B, 1, 0, %0, %1, x0" : "=r"(v) : "r"((uintptr_t)(off)) : "memory");
    return (uint32_t)v;
}
static inline void gml_wr(uint32_t off, uint32_t v) {
    __asm__ volatile(".insn r 0x0B, 0, 0, x0, %0, %1" : : "r"((uintptr_t)(off)), "r"((uintptr_t)(v)) : "memory");
}
#define RD(base, off) ((void)(base), gml_rd(off))
#define WR(base, off, v) ((void)(base), gml_wr((off), (v)))
#elif defined(GML_ROCC)
// Registers reached with the RoCC custom-0 instructions of gml_rocc_regs:
// funct3 encodes Rocket's {xd, xs1, xs2}: 3 (0b011) = gml.wr rs1, rs2; 6 (0b110) = gml.rd rd, rs1.
static inline uint32_t gml_rd(uint32_t off) {
    uintptr_t v;
    __asm__ volatile(".insn r 0x0B, 6, 0, %0, %1, x0" : "=r"(v) : "r"((uintptr_t)(off)) : "memory");
    return (uint32_t)v;
}
static inline void gml_wr(uint32_t off, uint32_t v) {
    __asm__ volatile(".insn r 0x0B, 3, 0, x0, %0, %1" : : "r"((uintptr_t)(off)), "r"((uintptr_t)(v)) : "memory");
}
#define RD(base, off) ((void)(base), gml_rd(off))
#define WR(base, off, v) ((void)(base), gml_wr((off), (v)))
#else
#define RD(base, off) ((base)[(off) / 4u])
#define WR(base, off, v) ((base)[(off) / 4u] = (v))
#endif

// Ratified RISC-V Zicbom v1.0 cache-block management (MISC-MEM 0x0F, funct3 = 2, rd = x0):
//   cbo.inval 0(rs1): imm[11:0] = 0x000 ({funct7=0, rs2=x0})
//   cbo.clean 0(rs1): imm[11:0] = 0x001 ({funct7=0, rs2=x1})
// Encoded with .insn r so toolchains without -march=..._zicbom still assemble the exact instruction.
void gml_zicbom_clean(const void *ptr, size_t len) {
    if (!ptr || len == 0u)
        return;
    uintptr_t line = (uintptr_t)ptr & ~((uintptr_t)GML_CBO_BYTES - 1u);
    uintptr_t end = (uintptr_t)ptr + (uintptr_t)(len - 1u);
    for (;; line += (uintptr_t)GML_CBO_BYTES) {
#if defined(__riscv)
        __asm__ volatile(".insn r 0x0F, 2, 0, x0, %0, x1" : : "r"(line) : "memory");
#elif defined(__GNUC__) || defined(__clang__)
        __asm__ volatile("" : : "r"(line) : "memory");
#endif
        if (end - line < (uintptr_t)GML_CBO_BYTES)
            break;
    }
#if defined(__riscv)
    __asm__ volatile("fence rw, rw" ::: "memory");
#endif
}

void gml_zicbom_invalidate(const void *ptr, size_t len) {
    if (!ptr || len == 0u)
        return;
#if defined(__riscv)
    __asm__ volatile("fence rw, rw" ::: "memory");
#endif
    uintptr_t line = (uintptr_t)ptr & ~((uintptr_t)GML_CBO_BYTES - 1u);
    uintptr_t end = (uintptr_t)ptr + (uintptr_t)(len - 1u);
    for (;; line += (uintptr_t)GML_CBO_BYTES) {
#if defined(__riscv)
        __asm__ volatile(".insn r 0x0F, 2, 0, x0, %0, x0" : : "r"(line) : "memory");
#elif defined(__GNUC__) || defined(__clang__)
        __asm__ volatile("" : : "r"(line) : "memory");
#endif
        if (end - line < (uintptr_t)GML_CBO_BYTES)
            break;
    }
#if defined(__riscv)
    __asm__ volatile("fence rw, rw" ::: "memory");
#endif
}

#ifdef GML_ZICBOM
static gml_cache_op_fn g_cache_clean = gml_zicbom_clean;
static gml_cache_op_fn g_cache_invalidate = gml_zicbom_invalidate;
#else
static gml_cache_op_fn g_cache_clean = NULL;
static gml_cache_op_fn g_cache_invalidate = NULL;
#endif
static gml_wait_fn g_wait_fn = NULL;
static void *g_wait_user = NULL;

void gml_set_cache_ops(gml_cache_op_fn clean, gml_cache_op_fn invalidate) {
    g_cache_clean = clean;
    g_cache_invalidate = invalidate;
}

void gml_enable_zicbom(void) {
    g_cache_clean = gml_zicbom_clean;
    g_cache_invalidate = gml_zicbom_invalidate;
}

void gml_set_wait_fn(gml_wait_fn wait_fn, void *user) {
    g_wait_fn = wait_fn;
    g_wait_user = user;
}

static int valid_tile(uint32_t t) {
    return t >= 4u && t <= 128u && (t & (t - 1u)) == 0u;
}

static int valid_kd(uint32_t kd) {
    return kd == 1u || kd == 2u;
}

static uint32_t eff_kd(const gml_info *info) {
    return info->k_depth ? info->k_depth : 1u;
}

static unsigned tile_shift(uint32_t tile) {
    unsigned s = 0u;
    while ((1u << s) < tile)
        s++;
    return s;
}

static int valid_info(const gml_info *info) {
    if (!info || !valid_tile(info->tile))
        return 0;
    uint32_t kd = eff_kd(info);
    if (!valid_kd(kd))
        return 0;
    if (info->port_bytes != 2u * info->tile * kd || info->fifo_depth < 2u || info->fifo_depth > 255u)
        return 0;
    if (info->macq_depth < 1u || info->macq_depth > 15u)
        return 0;
    if (info->prog_bytes < GML_GEMM_PROGRAM_BYTES || info->prog_bytes > 1020u
            || (info->prog_bytes & 3u) != 0u)
        return 0;
    if (info->banks > 2u || info->user_w > 32u)
        return 0;
    return 1;
}

// ---- device access ----

int gml_probe(volatile uint32_t *base, gml_info *info) {
    if (!info)
        return GML_ERR_ARG;
    if (RD(base, GML_REG_ID) != GML_ID)
        return GML_ERR_NO_DEVICE;
    uint32_t hw = RD(base, GML_REG_HW_CONFIG);
    uint32_t hw2 = RD(base, GML_REG_HW_CONFIG2);
    uint32_t hw3 = RD(base, GML_REG_HW_CONFIG3);
    uint32_t kd_lg2 = (hw3 >> 1) & 0x3u;
    info->tile = hw & 0xFFu;
    info->k_depth = kd_lg2 <= 1u ? (1u << kd_lg2) : 0u;
    info->port_bytes = 2u * info->tile * info->k_depth;
    info->fifo_depth = (hw >> 8) & 0xFFu;
    info->macq_depth = (hw >> 16) & 0xFu;
    info->shared_port = (hw >> 20) & 0x1u;
    info->addr_hi = (hw >> 21) & 0x1u;
    info->banks = ((hw >> 22) & 0x1u) ? 1u : 2u;
    info->chain_c = (hw >> 23) & 0x1u;
    info->prog_bytes = 4u * ((hw >> 24) & 0xFFu);
    info->walk_cols = hw2 & 0x1u;
    info->epilogue = (hw2 >> 1) & 0x1u;
    info->epi_lanes = info->epilogue ? 1u << ((hw2 >> 16) & 0xFu) : 0u;
    info->perf = hw2 ? (hw2 >> 4) & 0x1u : 1u;           // fallback to 1 when HW_CONFIG2 reads 0
    info->wr_ack = (hw2 >> 5) & 0x1u;
    info->acc_csa = (hw2 >> 6) & 0x1u;
    info->mac_pipe = ((hw3 >> 3) & 0x1u) ? 3u : (((hw2 >> 7) & 0x1u) ? 1u : 2u);
    info->wr_out_max = (hw2 >> 8) & 0xFFu;
    info->panel_bytes = ((hw2 >> 20) & 0xFFFu) * info->port_bytes;
    info->round1 = (hw2 >> 2) & 0x1u;
    info->b_int4 = (hw2 >> 3) & 0x1u;
    info->load_c = hw3 & 0x1u;
    info->mem_attr = (hw3 >> 4) & 0x1u;
    info->user_w = (hw3 >> 5) & 0x3Fu;
    return valid_info(info) ? GML_OK : GML_ERR_ARG;
}

int gml_set_addr_hi(volatile uint32_t *base, const gml_info *info, uint32_t addr_hi) {
    if (!valid_info(info))
        return GML_ERR_ARG;
    if (!info->addr_hi)
        return addr_hi == 0u ? GML_OK : GML_ERR_UNSUPPORTED;
    if (RD(base, GML_REG_STATUS) & (GML_STATUS_BUSY | GML_STATUS_PENDING))
        return GML_ERR_BUSY;
    WR(base, GML_REG_ADDR_HI, addr_hi);
    return GML_OK;
}

int gml_set_ws_addr(volatile uint32_t *base, const gml_info *info, uint64_t ws_phys,
                    size_t ws_bytes, uint32_t *ws_addr_lo) {
    if (!valid_info(info) || !ws_addr_lo || (uint64_t)ws_bytes > 0x100000000ull)
        return GML_ERR_ARG;
    uint32_t lo = (uint32_t)ws_phys;
    if ((uint64_t)lo + (uint64_t)ws_bytes > 0x100000000ull)
        return GML_ERR_ARG;
    int rc = gml_set_addr_hi(base, info, (uint32_t)(ws_phys >> 32));
    if (rc == GML_OK)
        *ws_addr_lo = lo;
    return rc;
}

int gml_set_mem_attr(volatile uint32_t *base, const gml_info *info, uint32_t attr) {
    if (!valid_info(info) || (attr & ~0xFFF7u) != 0u)
        return GML_ERR_ARG;
    if (!info->mem_attr)
        return attr == 0u ? GML_OK : GML_ERR_UNSUPPORTED;
    if (RD(base, GML_REG_STATUS) & (GML_STATUS_BUSY | GML_STATUS_PENDING))
        return GML_ERR_BUSY;
    WR(base, GML_REG_MEM_ATTR, attr);
    return GML_OK;
}

int gml_set_mem_user(volatile uint32_t *base, const gml_info *info, uint32_t user) {
    if (!valid_info(info))
        return GML_ERR_ARG;
    if (info->user_w == 0u)
        return user == 0u ? GML_OK : GML_ERR_UNSUPPORTED;
    if (info->user_w < 32u && (user >> info->user_w) != 0u)
        return GML_ERR_ARG;
    if (RD(base, GML_REG_STATUS) & (GML_STATUS_BUSY | GML_STATUS_PENDING))
        return GML_ERR_BUSY;
    WR(base, GML_REG_MEM_USER, user);
    return GML_OK;
}

int gml_run(volatile uint32_t *base, const gml_info *info, const uint8_t *prog, size_t len,
           uint32_t max_polls) {
    if (!valid_info(info) || (!prog && len > 0u))
        return GML_ERR_ARG;
    if (len > info->prog_bytes)
        return GML_ERR_PROG_SIZE;
    if (RD(base, GML_REG_STATUS) & (GML_STATUS_BUSY | GML_STATUS_PENDING))
        return GML_ERR_BUSY;
    gml_wait_fn wait_fn = g_wait_fn;
    void *wait_user = g_wait_user;
    if (wait_fn) {
        WR(base, GML_REG_IRQ_STATUS, 0x7u);
        WR(base, GML_REG_IRQ_EN, 0x7u);
    }
    for (size_t i = 0; i < info->prog_bytes; i += 4) { // whole buffer, little-endian, NOP-padded
        uint32_t w = 0;
        for (size_t j = 0; j < 4 && i + j < len; j++)
            w |= (uint32_t)prog[i + j] << (8u * j);
        WR(base, GML_REG_PROG + i, w);
    }
    GML_WMB();
    WR(base, GML_REG_CTRL, GML_CTRL_START);
    int saw_done = 0;
    for (uint32_t n = 0; max_polls == 0 || n < max_polls; n++) {
        if (wait_fn && !saw_done && wait_fn(wait_user) != 0)
            break;
        uint32_t st = RD(base, GML_REG_STATUS);
        if (st & GML_STATUS_DONE)
            saw_done = 1;
        if ((st & GML_STATUS_DONE) && !(st & (GML_STATUS_BUSY | GML_STATUS_PENDING))) {
            if (wait_fn) {
                WR(base, GML_REG_IRQ_EN, 0u);
                WR(base, GML_REG_IRQ_STATUS, 0x7u);
            }
            GML_RMB();
            if (st & GML_STATUS_ERROR)
                return (int)((st >> 8) & 0xFu);
            return (st & GML_STATUS_BUS_ERR) ? GML_ERR_BUS : GML_OK;
        }
    }
    WR(base, GML_REG_CTRL, GML_CTRL_ABORT);
    uint32_t abort_polls = max_polls > 64u ? max_polls : 64u;
    for (uint32_t n = 0; n < abort_polls; n++) {
        if (!(RD(base, GML_REG_STATUS) & (GML_STATUS_BUSY | GML_STATUS_PENDING)))
            break;
    }
    if (wait_fn) {
        WR(base, GML_REG_IRQ_EN, 0u);
        WR(base, GML_REG_IRQ_STATUS, 0x7u);
    }
    return GML_ERR_TIMEOUT;
}

void gml_read_perf(volatile uint32_t *base, gml_perf *perf) {
    perf->cycles = RD(base, GML_REG_PERF_CYCLES);
    perf->instret = RD(base, GML_REG_PERF_INSTRET);
    perf->beats = RD(base, GML_REG_PERF_BEATS);
    perf->reads = RD(base, GML_REG_PERF_READS);
    perf->writes = RD(base, GML_REG_PERF_WRITES);
}

// ---- packing (spec 5.3) ----

uint32_t gml_kp_d(uint32_t k, uint32_t k_depth) {
    if (!valid_kd(k_depth))
        return 0u;
    uint32_t step = 8u * k_depth;
    if (k > (0xFFFFFFFFu & ~(step - 1u)))
        return 0u;
    return (k + step - 1u) & ~(step - 1u);
}

uint32_t gml_kp(uint32_t k) {
    return gml_kp_d(k, 1u);
}

uint32_t gml_c_ld(uint32_t n, uint32_t port_bytes) {
    if (port_bytes == 0u || (port_bytes & (port_bytes - 1u)) != 0u)
        return 0u;
    uint64_t mask = (uint64_t)port_bytes - 1ull;
    uint64_t b = (4ull * (uint64_t)n + mask) & ~mask;
    return b <= 0xFFFFFFFFull ? (uint32_t)b : 0u;
}

uint32_t gml_c_ld_int8(uint32_t n, uint32_t port_bytes) {
    if (port_bytes == 0u || (port_bytes & (port_bytes - 1u)) != 0u)
        return 0u;
    uint64_t mask = (uint64_t)port_bytes - 1ull;
    uint64_t b = ((uint64_t)n + mask) & ~mask;
    return b <= 0xFFFFFFFFull ? (uint32_t)b : 0u;
}

static uint32_t panel_width(uint32_t left, uint32_t tile) { return left <= tile / 2u ? tile / 2u : tile; }

static uint64_t packed_bytes_u64_d(uint32_t len, uint32_t k, uint32_t tile, uint32_t kd) {
    if (!valid_tile(tile) || !valid_kd(kd))
        return UINT64_MAX;
    uint32_t max_k = 0xFFFFFFFFu & ~(8u * kd - 1u);
    if (k > max_k)
        return UINT64_MAX;
    if (len == 0u || k == 0u)
        return 0ull;
    uint32_t base = (len - 1u) & ~(tile - 1u);
    uint32_t w_last = panel_width(len - base, tile);
    uint32_t kpad = gml_kp_d(k, kd);
    if (base > 0xFFFFFFFFu - w_last)
        return (uint64_t)kpad << 32;
    return (uint64_t)(base + w_last) * (uint64_t)kpad;
}

static size_t packed_bytes_d(uint32_t len, uint32_t k, uint32_t tile, uint32_t kd) {
    uint64_t total = packed_bytes_u64_d(len, k, tile, kd);
    if (total == UINT64_MAX || total > (uint64_t)SIZE_MAX)
        return 0u;
    return (size_t)total;
}

size_t gml_packed_a_bytes_d(uint32_t m, uint32_t k, uint32_t tile, uint32_t k_depth) {
    return packed_bytes_d(m, k, tile, k_depth);
}
size_t gml_packed_b_bytes_d(uint32_t k, uint32_t n, uint32_t tile, uint32_t k_depth) {
    return packed_bytes_d(n, k, tile, k_depth);
}
size_t gml_packed_a_bytes(uint32_t m, uint32_t k, uint32_t tile) { return packed_bytes_d(m, k, tile, 1u); }
size_t gml_packed_b_bytes(uint32_t k, uint32_t n, uint32_t tile) { return packed_bytes_d(n, k, tile, 1u); }

static uint64_t chained_c_bytes_u64(uint32_t m, uint32_t n, uint32_t tile) {
    if (!valid_tile(tile) || n > 0xFFFFFFF8u)
        return UINT64_MAX;
    if (m == 0u || n == 0u)
        return 0ull;
    uint32_t base = (m - 1u) & ~(tile - 1u);
    uint32_t kpad = gml_kp(n);
    if (base > 0xFFFFFFFFu - tile)
        return (uint64_t)kpad << 32;
    return (uint64_t)(base + tile) * (uint64_t)kpad;
}

size_t gml_chained_c_bytes(uint32_t m, uint32_t n, uint32_t tile) {
    uint64_t total = chained_c_bytes_u64(m, n, tile);
    if (total == UINT64_MAX || total > (uint64_t)SIZE_MAX)
        return 0u;
    return (size_t)total;
}

void gml_unpack_chain_c(int8_t *dst, size_t ldc, const uint8_t *src, uint32_t m, uint32_t n, uint32_t tile) {
    if (!dst || (!src && m > 0u && n > 0u) || !valid_tile(tile) || n > 0xFFFFFFF8u)
        return;
    size_t npad = (size_t)gml_kp(n);
    size_t row_stride = (size_t)tile * npad;
    for (uint64_t p = 0; p < (uint64_t)m; p += tile, src += row_stride) {
        uint32_t left = (uint32_t)((uint64_t)m - p);
        uint32_t rows = left < tile ? left : tile;
        uint32_t w = panel_width(rows, tile);
        for (uint32_t i = 0; i < rows; i++, dst += ldc) {
            const uint8_t *col = src + i;
            for (uint32_t j = 0; j < n; j++, col += w)
                dst[j] = (int8_t)*col;
        }
    }
}

#if (defined(__GNUC__) || defined(__clang__)) && defined(__BYTE_ORDER__) && (__BYTE_ORDER__ == __ORDER_LITTLE_ENDIAN__)
typedef uint32_t gml_u32_a __attribute__((__may_alias__, __aligned__(4)));
typedef uint64_t gml_u64_a __attribute__((__may_alias__, __aligned__(8)));
#define GML_FAST_ALIGNED_MEM 1
#else
#define GML_FAST_ALIGNED_MEM 0
#endif

static uint32_t ld32(const uint8_t *p) {
#if GML_FAST_ALIGNED_MEM
    if (((uintptr_t)p & 3u) == 0u)
        return *(const gml_u32_a *)(const void *)p;
#endif
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

static void st32(uint8_t *p, uint32_t v) {
#if GML_FAST_ALIGNED_MEM
    if (((uintptr_t)p & 3u) == 0u) {
        *(gml_u32_a *)(void *)p = v;
        return;
    }
#endif
    p[0] = (uint8_t)v;
    p[1] = (uint8_t)(v >> 8);
    p[2] = (uint8_t)(v >> 16);
    p[3] = (uint8_t)(v >> 24);
}

static void transpose4(uint32_t r[4]) {
    for (int i = 0; i < 2; i++) {
        uint32_t t = ((r[i] >> 16) ^ r[i + 2]) & 0x0000FFFFu;
        r[i] ^= t << 16;
        r[i + 2] ^= t;
    }
    for (int i = 0; i < 4; i += 2) {
        uint32_t t = ((r[i] >> 8) ^ r[i + 1]) & 0x00FF00FFu;
        r[i] ^= t << 8;
        r[i + 1] ^= t;
    }
}

#if !defined(GML_FORCE_32BIT_SWAR) && (UINTPTR_MAX > 0xFFFFFFFFu)
#define GML_HAS_SWAR64 1
static uint64_t ld64(const uint8_t *p) {
#if GML_FAST_ALIGNED_MEM
    if (((uintptr_t)p & 7u) == 0u)
        return *(const gml_u64_a *)(const void *)p;
#endif
    return (uint64_t)ld32(p) | ((uint64_t)ld32(p + 4) << 32);
}

static void st64(uint8_t *p, uint64_t v) {
#if GML_FAST_ALIGNED_MEM
    if (((uintptr_t)p & 7u) == 0u) {
        *(gml_u64_a *)(void *)p = v;
        return;
    }
#endif
    st32(p, (uint32_t)v);
    st32(p + 4, (uint32_t)(v >> 32));
}

static void transpose8(uint64_t r[8]) {
    for (int i = 0; i < 4; i++) {
        uint64_t t = ((r[i] >> 32) ^ r[i + 4]) & 0x00000000FFFFFFFFull;
        r[i] ^= t << 32;
        r[i + 4] ^= t;
    }
    for (int i = 0; i < 8; i += (i & 1) ? 3 : 1) {           // 0, 1, 4, 5
        uint64_t t = ((r[i] >> 16) ^ r[i + 2]) & 0x0000FFFF0000FFFFull;
        r[i] ^= t << 16;
        r[i + 2] ^= t;
    }
    for (int i = 0; i < 8; i += 2) {
        uint64_t t = ((r[i] >> 8) ^ r[i + 1]) & 0x00FF00FF00FF00FFull;
        r[i] ^= t << 8;
        r[i + 1] ^= t;
    }
}
#else
#define GML_HAS_SWAR64 0
#endif

void gml_pack_a_d(uint8_t *dst, const uint8_t *a, uint32_t m, uint32_t k, size_t lda,
                  uint32_t tile, uint32_t k_depth) {
    if (!dst || (!a && m > 0u && k > 0u) || !valid_tile(tile) || !valid_kd(k_depth))
        return;
    uint32_t kpad = gml_kp_d(k, k_depth);
    if (k > 0u && kpad == 0u)
        return;
    for (uint64_t p = 0; p < (uint64_t)m; p += tile) {
        uint32_t left = (uint32_t)((uint64_t)m - p);
        uint32_t w = panel_width(left, tile);
        uint32_t rows = left < w ? left : w;
        uint32_t kfast = 0u;
#if GML_HAS_SWAR64
        if (rows == w && (w & 7u) == 0u) {
            kfast = k & ~7u;
            for (uint32_t i0 = 0; i0 < (kfast ? w : 0u); i0 += 8u) {
                for (uint32_t k0 = 0; k0 < kfast; k0 += 8u) {
                    uint64_t r[8];
                    for (int i = 0; i < 8; i++)
                        r[i] = ld64(a + (size_t)(p + i0 + (uint32_t)i) * lda + k0);
                    transpose8(r);
                    for (int j = 0; j < 8; j++)
                        st64(dst + (size_t)(k0 + (uint32_t)j) * w + i0, r[j]);
                }
            }
        } else
#endif
        if (rows == w && (w & 3u) == 0u) {
            kfast = k & ~3u;
            for (uint32_t i0 = 0; i0 < (kfast ? w : 0u); i0 += 4u) {
                for (uint32_t k0 = 0; k0 < kfast; k0 += 4u) {
                    uint32_t r[4];
                    for (int i = 0; i < 4; i++)
                        r[i] = ld32(a + (size_t)(p + i0 + (uint32_t)i) * lda + k0);
                    transpose4(r);
                    for (int j = 0; j < 4; j++)
                        st32(dst + (size_t)(k0 + (uint32_t)j) * w + i0, r[j]);
                }
            }
        }
        for (uint32_t i = 0; i < w; i++) {
            uint8_t *d = dst + (size_t)kfast * w + i;
            uint32_t kk = kfast;
            if (i < rows) {
                const uint8_t *src = a + (size_t)(p + i) * lda;
                for (; kk < k; kk++, d += w)
                    *d = src[kk];
            }
            for (; kk < kpad; kk++, d += w)
                *d = 0u;
        }
        dst += (size_t)w * kpad;
    }
}

void gml_pack_a(uint8_t *dst, const uint8_t *a, uint32_t m, uint32_t k, size_t lda, uint32_t tile) {
    gml_pack_a_d(dst, a, m, k, lda, tile, 1u);
}

void gml_pack_a_conv_d(uint8_t *dst, const int8_t *xs, const gml_conv *g, uint32_t tile, uint32_t k_depth) {
    if (!dst || !g || !valid_tile(tile) || !valid_kd(k_depth) || !g->c || !g->kh || !g->kw || !g->out_w)
        return;
    const uint8_t *x = (const uint8_t *)xs;
    uint64_t m = (uint64_t)g->out_h * (uint64_t)g->out_w;
    uint64_t khw = (uint64_t)g->kh * (uint64_t)g->kw;
    if (!x || khw > 0xFFFFFFFFull)
        return;
    uint64_t k64 = (uint64_t)(uint32_t)khw * (uint64_t)g->c;
    uint32_t max_k = 0xFFFFFFFFu & ~(8u * k_depth - 1u);
    if (k64 > (uint64_t)max_k)
        return;
    uint32_t k = (uint32_t)k64, kpad = gml_kp_d(k, k_depth);
    uint32_t pad4 = 0x01010101u * (uint32_t)(uint8_t)g->pad_value;
#if GML_HAS_SWAR64
    uint64_t pad8 = 0x0101010101010101ull * (uint8_t)g->pad_value;
#endif
    uint32_t oy_p = 0u, ox_p = 0u;
    for (uint64_t p = 0; p < m; p += tile) {
        uint32_t left = m - p > (uint64_t)tile ? tile : (uint32_t)(m - p);
        uint32_t w = panel_width(left, tile);
        uint32_t rows = left < w ? left : w;
#if GML_HAS_SWAR64
        if (rows == w && (w & 7u) == 0u && (g->c & 7u) == 0u) {
            uint32_t oy0 = oy_p, ox0 = ox_p;
            for (uint32_t i0 = 0; i0 < w; i0 += 8u) {
                uint32_t ky = 0u, kx = 0u, ci = 0u;
                for (uint32_t k0 = 0; k0 < k; k0 += 8u) {
                    uint64_t r[8];
                    uint32_t oy = oy0, ox = ox0;
                    for (int i = 0; i < 8; i++) {
                        int64_t iy = (int64_t)((uint64_t)oy * (uint64_t)g->stride_h + ky) - (int64_t)g->pad_top;
                        int64_t ix = (int64_t)((uint64_t)ox * (uint64_t)g->stride_w + kx) - (int64_t)g->pad_left;
                        r[i] = (iy < 0 || ix < 0 || iy >= (int64_t)g->h || ix >= (int64_t)g->w) ? pad8
                             : ld64(x + ((size_t)iy * g->w + (size_t)ix) * g->c + ci);
                        if (++ox == g->out_w) {
                            ox = 0u;
                            oy++;
                        }
                    }
                    transpose8(r);
                    for (int j = 0; j < 8; j++)
                        st64(dst + (size_t)(k0 + (uint32_t)j) * w + i0, r[j]);
                    ci += 8u;
                    if (ci == g->c) {
                        ci = 0u;
                        if (++kx == g->kw) {
                            kx = 0u;
                            ky++;
                        }
                    }
                }
                for (int s = 0; s < 8; s++) {
                    if (++ox0 == g->out_w) {
                        ox0 = 0u;
                        oy0++;
                    }
                }
            }
            for (uint32_t kk = k; kk < kpad; kk++)
                for (uint32_t i = 0; i < w; i++)
                    dst[(size_t)kk * w + i] = 0u;
        } else
#endif
        if (rows == w && (w & 3u) == 0u && (g->c & 3u) == 0u) {
            uint32_t oy0 = oy_p, ox0 = ox_p;
            for (uint32_t i0 = 0; i0 < w; i0 += 4u) {
                uint32_t ky = 0u, kx = 0u, ci = 0u;
                for (uint32_t k0 = 0; k0 < k; k0 += 4u) {
                    uint32_t r[4];
                    uint32_t oy = oy0, ox = ox0;
                    for (int i = 0; i < 4; i++) {
                        int64_t iy = (int64_t)((uint64_t)oy * (uint64_t)g->stride_h + ky) - (int64_t)g->pad_top;
                        int64_t ix = (int64_t)((uint64_t)ox * (uint64_t)g->stride_w + kx) - (int64_t)g->pad_left;
                        r[i] = (iy < 0 || ix < 0 || iy >= (int64_t)g->h || ix >= (int64_t)g->w) ? pad4
                             : ld32(x + ((size_t)iy * g->w + (size_t)ix) * g->c + ci);
                        if (++ox == g->out_w) {
                            ox = 0u;
                            oy++;
                        }
                    }
                    transpose4(r);
                    for (int j = 0; j < 4; j++)
                        st32(dst + (size_t)(k0 + (uint32_t)j) * w + i0, r[j]);
                    ci += 4u;
                    if (ci == g->c) {
                        ci = 0u;
                        if (++kx == g->kw) {
                            kx = 0u;
                            ky++;
                        }
                    }
                }
                for (int s = 0; s < 4; s++) {
                    if (++ox0 == g->out_w) {
                        ox0 = 0u;
                        oy0++;
                    }
                }
            }
            for (uint32_t kk = k; kk < kpad; kk++)
                for (uint32_t i = 0; i < w; i++)
                    dst[(size_t)kk * w + i] = 0u;
        } else {
            uint32_t oy = oy_p, ox = ox_p;
            for (uint32_t i = 0; i < w; i++) {
                uint8_t *d = dst + i;
                uint32_t kk = 0u;
                if (i < rows) {
                    uint32_t ky = 0u, kx = 0u, ci = 0u;
                    int64_t by = (int64_t)((uint64_t)oy * (uint64_t)g->stride_h) - (int64_t)g->pad_top;
                    int64_t bx = (int64_t)((uint64_t)ox * (uint64_t)g->stride_w) - (int64_t)g->pad_left;
                    for (; kk < k; kk++, d += w) {
                        int64_t iy = by + (int64_t)ky;
                        int64_t ix = bx + (int64_t)kx;
                        *d = (iy < 0 || ix < 0 || iy >= (int64_t)g->h || ix >= (int64_t)g->w)
                           ? (uint8_t)g->pad_value
                           : x[((size_t)iy * g->w + (size_t)ix) * g->c + ci];
                        if (++ci == g->c) {
                            ci = 0u;
                            if (++kx == g->kw) {
                                kx = 0u;
                                ky++;
                            }
                        }
                    }
                    if (++ox == g->out_w) {
                        ox = 0u;
                        oy++;
                    }
                }
                for (; kk < kpad; kk++, d += w)
                    *d = 0u;
            }
        }
        for (uint32_t s = 0; s < left; s++) {
            if (++ox_p == g->out_w) {
                ox_p = 0u;
                oy_p++;
            }
        }
        dst += (size_t)w * kpad;
    }
}

void gml_pack_a_conv(uint8_t *dst, const int8_t *xs, const gml_conv *g, uint32_t tile) {
    gml_pack_a_conv_d(dst, xs, g, tile, 1u);
}

void gml_pack_b_d(uint8_t *dst, const uint8_t *b, uint32_t k, uint32_t n, size_t ldb,
                  uint32_t tile, uint32_t k_depth) {
    if (!dst || (!b && k > 0u && n > 0u) || !valid_tile(tile) || !valid_kd(k_depth))
        return;
    uint32_t kpad = gml_kp_d(k, k_depth);
    if (k > 0u && kpad == 0u)
        return;
    for (uint64_t p = 0; p < (uint64_t)n; p += tile) {
        uint32_t w = panel_width((uint32_t)((uint64_t)n - p), tile);
        uint32_t cols = (uint64_t)n - p < w ? (uint32_t)((uint64_t)n - p) : w;
        const uint8_t *src = b ? b + (size_t)p : b;
        for (uint32_t kk = 0; kk < kpad; kk++, src += kk <= k ? ldb : 0u) {
            uint32_t j = 0;
            if (kk < k)
                for (; j < cols; j++)
                    *dst++ = src[j];
            for (; j < w; j++)
                *dst++ = 0u;
        }
    }
}

void gml_pack_b(uint8_t *dst, const uint8_t *b, uint32_t k, uint32_t n, size_t ldb, uint32_t tile) {
    gml_pack_b_d(dst, b, k, n, ldb, tile, 1u);
}

size_t gml_packed_b4_bytes(uint32_t k, uint32_t n, uint32_t tile) { return packed_bytes_d(n, k, tile, 1u) / 2u; }

void gml_pack_b4(uint8_t *dst, const uint8_t *b, uint32_t k, uint32_t n, size_t ldb, uint32_t tile) {
    if (!dst || (!b && k > 0u && n > 0u) || !valid_tile(tile) || k > 0xFFFFFFF8u)
        return;
    uint32_t kpad = gml_kp(k);
    for (uint64_t p = 0; p < (uint64_t)n; p += tile) {
        uint32_t w = panel_width((uint32_t)((uint64_t)n - p), tile);
        uint32_t cols = (uint64_t)n - p < w ? (uint32_t)((uint64_t)n - p) : w;
        const uint8_t *src = b ? b + (size_t)p : b;
        for (uint32_t kk = 0; kk < kpad; kk++, src += kk <= k ? ldb : 0u)
            for (uint32_t j = 0; j < w; j += 2u) {
                uint8_t lo = kk < k && j < cols ? src[j] & 0xFu : 0u;
                uint8_t hi = kk < k && j + 1u < cols ? src[j + 1u] & 0xFu : 0u;
                *dst++ = (uint8_t)(lo | (hi << 4));
            }
    }
}

static void put32(uint8_t *p, uint32_t v) {
    for (uint32_t i = 0; i < 4u; i++)
        p[i] = (uint8_t)(v >> (8u * i));
}

void gml_pack_c(uint8_t *dst, uint32_t c_ld, const int32_t *c, size_t ldc, uint32_t m, uint32_t n) {
    if (!dst || (!c && m > 0u && n > 0u) || (uint64_t)c_ld < 4ull * (uint64_t)n)
        return;
    for (uint32_t i = 0; i < m; i++, dst += c_ld, c += ldc) {
        for (uint32_t j = 0; j < n; j++)
            put32(dst + 4u * j, (uint32_t)c[j]);
        for (uint32_t b = 4u * n; b < c_ld; b++)
            dst[b] = 0u;
    }
}

// ---- program (spec 6.1, 6.2) ----

enum { OP_CFG = 0x1, OP_STREAM_A = 0x2, OP_STREAM_B = 0x3, OP_ZERO_C = 0x4, OP_VOUTER = 0x5,
       OP_SWAP_C = 0x6, OP_LOOP_K = 0x7, OP_LOOP_T = 0x8, OP_FENCE = 0x9, OP_LOAD_C = 0xA };
#define ENC(op, arg) ((uint8_t)(((op) << 4) | (arg)))
#define VOUTER_AUTO 0x8

static size_t emit_program(uint8_t *out, size_t cap, const gml_gemm *g, const uint8_t kernel[10]) {
    if (!out || !g)
        return 0;
    const uint32_t cfg[10] = {g->a_base, g->b_base, g->c_base, g->c_ld, g->k, g->m, g->n, g->mode,
                              g->epi_base, g->epi_out};
    const uint32_t ncfg = (g->mode & GML_MODE_EPI) ? 10u : 8u;
    if (cap < 5u * ncfg + 10u)
        return 0;
    size_t pc = 0;
    for (uint32_t r = 0; r < ncfg; r++) {
        out[pc++] = ENC(OP_CFG, r);
        for (uint32_t b = 0; b < 4; b++)
            out[pc++] = (uint8_t)(cfg[r] >> (8u * b));
    }
    for (size_t i = 0; i < 10u; i++)
        out[pc++] = kernel[i];
    return pc;
}

size_t gml_gemm_program(uint8_t *out, size_t cap, const gml_gemm *g) {
    static const uint8_t kernel[10] = {
        ENC(OP_ZERO_C, 0),
        ENC(OP_STREAM_A, 0), ENC(OP_STREAM_B, 0),   // prime: tile 0 panels
        ENC(OP_LOOP_T, 5),                          // for each output tile (5-byte body):
        ENC(OP_STREAM_A, 0), ENC(OP_STREAM_B, 0),   //   prefetch the next tile's panels
        ENC(OP_LOOP_K, 1),                          //   Kp / 2d times:
        ENC(OP_VOUTER, VOUTER_AUTO),                //     VOUTER_MAC AUTO
        ENC(OP_SWAP_C, 0),                          //   drain the finished tile in the background
        ENC(OP_FENCE, 0),
    };
    return emit_program(out, cap, g, kernel);
}

size_t gml_gemm_acc_program(uint8_t *out, size_t cap, const gml_gemm *g) {
    static const uint8_t acc_kernel[10] = {
        ENC(OP_STREAM_A, 0), ENC(OP_STREAM_B, 0),   // prime: tile 0 panels
        ENC(OP_LOOP_T, 6),                          // for each output tile (6-byte body):
        ENC(OP_LOAD_C, 0),                          //   load current tile's int32 C into active bank
        ENC(OP_STREAM_A, 0), ENC(OP_STREAM_B, 0),   //   prefetch the next tile's panels
        ENC(OP_LOOP_K, 1),                          //   Kp / 2d times:
        ENC(OP_VOUTER, VOUTER_AUTO),                //     VOUTER_MAC AUTO
        ENC(OP_SWAP_C, 0),                          //   drain the finished tile in the background
        ENC(OP_FENCE, 0),
    };
    return emit_program(out, cap, g, acc_kernel);
}

// ---- epilogue (spec 10.1) ----

size_t gml_epi_table_bytes_w(uint32_t n, uint32_t tile, uint32_t port_bytes) {
    if (!valid_tile(tile) || port_bytes < 2u * tile || (port_bytes & (port_bytes - 1u)) != 0u)
        return 0u;
    unsigned s = tile_shift(tile);
    uint32_t ntiles = (uint32_t)(((uint64_t)n + tile - 1u) >> s);
    uint64_t b = (uint64_t)ntiles * (uint64_t)(GML_EPI_WORDS * port_bytes);
    return b <= 0xFFFFFFFFull && b <= (uint64_t)SIZE_MAX ? (size_t)b : 0u;
}

size_t gml_epi_table_bytes(uint32_t n, uint32_t tile) {
    return gml_epi_table_bytes_w(n, tile, 2u * tile);
}

void gml_pack_epi_w(uint8_t *dst, const gml_requant *rq, uint32_t n, uint32_t tile, uint32_t port_bytes) {
    if (!dst || !rq || (n > 0u && (!rq->m0 || !rq->shift)) || !valid_tile(tile)
        || port_bytes < 2u * tile || (port_bytes & (port_bytes - 1u)) != 0u)
        return;
    uint32_t stride = GML_EPI_WORDS * port_bytes;
    for (uint64_t c0 = 0; c0 < (uint64_t)n; c0 += tile) {
        for (uint32_t i = 0; i < tile; i++) {
            uint64_t j = c0 + i;
            int in = j < (uint64_t)n;
            int32_t s = in ? rq->shift[j] : 0;
            put32(dst + 4u * i, in && rq->bias ? (uint32_t)rq->bias[j] : 0u);
            put32(dst + 4u * (tile + i), in ? (uint32_t)rq->m0[j] : 0u);
            dst[8u * tile + i] = (uint8_t)(int8_t)(s < -128 ? -128 : s > 127 ? 127 : s);
        }
        for (uint32_t i = 9u * tile; i < stride; i++)
            dst[i] = 0u;
        dst += stride;
    }
}

void gml_pack_epi(uint8_t *dst, const gml_requant *rq, uint32_t n, uint32_t tile) {
    gml_pack_epi_w(dst, rq, n, tile, 2u * tile);
}

uint32_t gml_epi_out(int8_t zp_out, int8_t act_min, int8_t act_max) {
    return (uint32_t)(uint8_t)zp_out | (uint32_t)(uint8_t)act_min << 8 | (uint32_t)(uint8_t)act_max << 16;
}

void gml_fold_input_zp(int32_t *bias_out, const int32_t *bias, const int8_t *b, size_t ldb,
                      uint32_t k, uint32_t n, int32_t zp_in) {
    if (!bias_out || (!b && k > 0u))
        return;
    for (uint32_t j = 0; j < n; j++) {
        uint32_t sum = 0u;                                  // wrapping int32 arithmetic
        for (uint32_t kk = 0; kk < k; kk++)
            sum += (uint32_t)(int32_t)b[(size_t)kk * ldb + j];
        bias_out[j] = (int32_t)((bias ? (uint32_t)bias[j] : 0u) - (uint32_t)zp_in * sum);
    }
}

// ---- GEMM API ----

static uint64_t align_up(uint64_t x, uint32_t a) {
    return (x + (uint64_t)a - 1ull) & ~((uint64_t)a - 1ull);
}

// int8 = 0: packed A, packed B, int32 C. int8 = 1: packed A, packed B, int8 C, epilogue table.
// c_int32_stride = 1 (with int8 = 1): reserve int32 C row stride (4*n aligned to W) for K-splitting.
static int workspace_layout_ex(uint32_t m, uint32_t n, uint32_t k, uint32_t tile, uint32_t kd,
                               int int8, int w4, int chain, int c_int32_stride,
                               uint64_t *pa_out, uint64_t *pb_out, uint32_t *cld_out, uint64_t *cb_out,
                               uint64_t *tot_out) {
    if (!valid_tile(tile) || !valid_kd(kd) || m == 0u || n == 0u)
        return 0;
    if (kd > 1u && (w4 || chain))
        return 0;
    unsigned s = tile_shift(tile);
    uint32_t max_mn = 0xFFFFu << s;
    uint32_t max_k  = (0xFFFFFFFFu >> s) & ~(8u * kd - 1u);
    if (m > max_mn || n > max_mn || k > max_k || (chain && (!int8 || n > max_k)))
        return 0;
    uint32_t w = 2u * tile * kd;
    uint32_t al = w > 64u ? w : 64u;
    uint64_t pa_raw = packed_bytes_u64_d(m, k, tile, kd);
    uint64_t pb_raw = packed_bytes_u64_d(n, k, tile, kd);
    uint32_t c_ld = chain ? gml_kp(n)
                  : ((int8 && !c_int32_stride) ? gml_c_ld_int8(n, w) : gml_c_ld(n, w));
    if (pa_raw == UINT64_MAX || pb_raw == UINT64_MAX || c_ld == 0u)
        return 0;
    if (w4)
        pb_raw >>= 1;
    uint64_t pa = align_up(pa_raw, al);
    uint64_t pb = align_up(pb_raw, al);
    uint64_t cb = chain ? chained_c_bytes_u64(m, n, tile) : (uint64_t)m * (uint64_t)c_ld;
    if (cb == UINT64_MAX)
        return 0;
    uint64_t tot = pa + pb + (int8 ? align_up(cb, al) + gml_epi_table_bytes_w(n, tile, w) : cb);
    if (tot > 0xFFFFFFFFull || tot > (uint64_t)SIZE_MAX)
        return 0;
    *pa_out = pa;
    *pb_out = pb;
    *cld_out = c_ld;
    *cb_out = cb;
    *tot_out = tot;
    return 1;
}

size_t gml_gemm_workspace_bytes(uint32_t m, uint32_t n, uint32_t k, uint32_t tile) {
    uint64_t pa, pb, cb, tot;
    uint32_t c_ld;
    if (!workspace_layout_ex(m, n, k, tile, 1u, 0, 0, 0, 0, &pa, &pb, &c_ld, &cb, &tot))
        return 0u;
    return (size_t)tot;
}

size_t gml_gemm_workspace_bytes_info(uint32_t m, uint32_t n, uint32_t k, const gml_info *info) {
    if (!valid_info(info))
        return 0u;
    uint64_t pa, pb, cb, tot;
    uint32_t c_ld;
    if (!workspace_layout_ex(m, n, k, info->tile, eff_kd(info), 0, 0, 0, 0, &pa, &pb, &c_ld, &cb, &tot))
        return 0u;
    return (size_t)tot;
}

size_t gml_gemm_workspace_bytes_w4(uint32_t m, uint32_t n, uint32_t k, uint32_t tile) {
    uint64_t pa, pb, cb, tot;
    uint32_t c_ld;
    if (!workspace_layout_ex(m, n, k, tile, 1u, 0, 1, 0, 0, &pa, &pb, &c_ld, &cb, &tot))
        return 0u;
    return (size_t)tot;
}

static int gemm_prepare_impl(gml_gemm_plan *plan, uint8_t *ws, uint32_t ws_addr, const gml_info *info,
                             const uint8_t *a, size_t lda, const uint8_t *b, size_t ldb,
                             const int32_t *c_init, size_t ldc_init, int acc,
                             uint32_t m, uint32_t n, uint32_t k, int a_signed, int b_signed, int w4) {
    if (!plan || !ws || !valid_info(info))
        return GML_ERR_ARG;
    uint32_t kd = eff_kd(info);
    if ((w4 && (!info->b_int4 || kd > 1u)) || (acc && !info->load_c))
        return GML_ERR_UNSUPPORTED;
    if (k > 0u && (!a || !b || lda < (size_t)k || ldb < (size_t)n))
        return GML_ERR_ARG;
    if (acc && (!c_init || ldc_init < (size_t)n))
        return GML_ERR_ARG;
    if (w4) {
        for (uint32_t kk = 0; kk < k; kk++) {
            const uint8_t *row = b + (size_t)kk * ldb;
            for (uint32_t j = 0; j < n; j++) {
                if (b_signed) {
                    int8_t v = (int8_t)row[j];
                    if (v < -8 || v > 7)
                        return GML_ERR_ARG;
                } else if (row[j] > 15u) {
                    return GML_ERR_ARG;
                }
            }
        }
    }
    uint32_t al = info->port_bytes > 64u ? info->port_bytes : 64u;
    if ((ws_addr & (al - 1u)) != 0u)
        return GML_ERR_ARG;
    uint64_t pa, pb, cb, tot;
    uint32_t c_ld;
    if (!workspace_layout_ex(m, n, k, info->tile, kd, 0, w4, 0, 0, &pa, &pb, &c_ld, &cb, &tot))
        return GML_ERR_ARG;
    if ((uint64_t)ws_addr + tot > 0x100000000ull)
        return GML_ERR_ARG;
    uint32_t t = info->tile;
    plan->epi_off = 0u;
    plan->a_off = 0u;
    plan->b_off = (uint32_t)pa;
    plan->c_off = (uint32_t)(pa + pb);
    plan->c_ld = c_ld;
    plan->m = m;
    plan->n = n;
    plan->k = k;
    gml_pack_a_d(ws + plan->a_off, a, m, k, lda, t, kd);
    if (w4)
        gml_pack_b4(ws + plan->b_off, b, k, n, ldb, t);
    else
        gml_pack_b_d(ws + plan->b_off, b, k, n, ldb, t, kd);
    if (acc)
        gml_pack_c(ws + plan->c_off, plan->c_ld, c_init, ldc_init, m, n);
    if (g_cache_clean) {
        size_t clean_len = acc ? (size_t)tot : (size_t)plan->c_off;
        if (clean_len > 0u)
            g_cache_clean(ws, clean_len);
    }
    GML_WMB();
    gml_gemm g = {.m = m, .n = n, .k = k, .a_base = ws_addr + plan->a_off, .b_base = ws_addr + plan->b_off,
                 .c_base = ws_addr + plan->c_off, .c_ld = plan->c_ld,
                 .mode = (a_signed ? GML_MODE_A_SIGNED : 0u) | (b_signed ? GML_MODE_B_SIGNED : 0u)
                         | (w4 ? GML_MODE_B_INT4 : 0u)};
    plan->prog_len = (uint32_t)(acc ? gml_gemm_acc_program(plan->prog, sizeof plan->prog, &g)
                                    : gml_gemm_program(plan->prog, sizeof plan->prog, &g));
    return plan->prog_len ? GML_OK : GML_ERR_ARG;
}

int gml_gemm_prepare(gml_gemm_plan *plan, uint8_t *ws, uint32_t ws_addr, const gml_info *info,
                    const uint8_t *a, size_t lda, const uint8_t *b, size_t ldb,
                    uint32_t m, uint32_t n, uint32_t k, int a_signed, int b_signed) {
    return gemm_prepare_impl(plan, ws, ws_addr, info, a, lda, b, ldb, NULL, 0u, 0, m, n, k, a_signed, b_signed, 0);
}

int gml_gemm_prepare_acc(gml_gemm_plan *plan, uint8_t *ws, uint32_t ws_addr, const gml_info *info,
                         const uint8_t *a, size_t lda, const uint8_t *b, size_t ldb,
                         const int32_t *c_init, size_t ldc_init,
                         uint32_t m, uint32_t n, uint32_t k, int a_signed, int b_signed) {
    return gemm_prepare_impl(plan, ws, ws_addr, info, a, lda, b, ldb, c_init, ldc_init, 1,
                             m, n, k, a_signed, b_signed, 0);
}

int gml_gemm_prepare_w4(gml_gemm_plan *plan, uint8_t *ws, uint32_t ws_addr, const gml_info *info,
                        const uint8_t *a, size_t lda, const uint8_t *b, size_t ldb,
                        uint32_t m, uint32_t n, uint32_t k, int a_signed, int b_signed) {
    return gemm_prepare_impl(plan, ws, ws_addr, info, a, lda, b, ldb, NULL, 0u, 0, m, n, k, a_signed, b_signed, 1);
}

int gml_gemm_prepare_input(const gml_gemm_plan *plan, uint8_t *ws, const gml_info *info,
                           const uint8_t *a, size_t lda, uint32_t m, uint32_t k) {
    if (!plan || !ws || !valid_info(info) || m != plan->m || k != plan->k || !plan->prog_len)
        return GML_ERR_ARG;
    if (k > 0u && (!a || lda < (size_t)k))
        return GML_ERR_ARG;
    gml_pack_a_d(ws + plan->a_off, a, m, k, lda, info->tile, eff_kd(info));
    if (g_cache_clean && plan->b_off > plan->a_off)
        g_cache_clean(ws + plan->a_off, plan->b_off - plan->a_off);
    GML_WMB();
    return GML_OK;
}

void gml_gemm_finish(const gml_gemm_plan *plan, const uint8_t *ws, int32_t *c, size_t ldc,
                    uint32_t m, uint32_t n) {
    if (!plan || !ws || !c)
        return;
    GML_RMB();
    if (g_cache_invalidate && m > 0u && n > 0u)
        g_cache_invalidate(ws + plan->c_off, (size_t)m * plan->c_ld);
    const uint8_t *row = ws + plan->c_off;           // locals: the byte reads may alias *plan
    size_t c_ld = plan->c_ld;
    for (uint32_t i = 0; i < m; i++, row += c_ld, c += ldc) {
        const uint8_t *e = row;
        for (uint32_t j = 0; j < n; j++, e += 4)     // little-endian int32
            c[j] = (int32_t)((uint32_t)e[0] | (uint32_t)e[1] << 8 | (uint32_t)e[2] << 16 | (uint32_t)e[3] << 24);
    }
}

int gml_gemm_run_timeout(volatile uint32_t *base, const gml_info *info, uint8_t *ws, uint32_t ws_addr,
            const uint8_t *a, size_t lda, const uint8_t *b, size_t ldb, int32_t *c, size_t ldc,
            uint32_t m, uint32_t n, uint32_t k, int a_signed, int b_signed, uint32_t max_polls) {
    gml_gemm_plan plan;
    int rc = gml_gemm_prepare(&plan, ws, ws_addr, info, a, lda, b, ldb, m, n, k, a_signed, b_signed);
    if (rc != GML_OK)
        return rc;
    rc = gml_run(base, info, plan.prog, plan.prog_len, max_polls);
    if (rc == GML_OK)
        gml_gemm_finish(&plan, ws, c, ldc, m, n);
    return rc;
}

int gml_gemm_run(volatile uint32_t *base, const gml_info *info, uint8_t *ws, uint32_t ws_addr,
            const uint8_t *a, size_t lda, const uint8_t *b, size_t ldb, int32_t *c, size_t ldc,
            uint32_t m, uint32_t n, uint32_t k, int a_signed, int b_signed) {
    return gml_gemm_run_timeout(base, info, ws, ws_addr, a, lda, b, ldb, c, ldc,
                               m, n, k, a_signed, b_signed, 0);
}

int gml_gemm_run_acc_timeout(volatile uint32_t *base, const gml_info *info, uint8_t *ws, uint32_t ws_addr,
                             const uint8_t *a, size_t lda, const uint8_t *b, size_t ldb, int32_t *c, size_t ldc,
                             uint32_t m, uint32_t n, uint32_t k, int a_signed, int b_signed, uint32_t max_polls) {
    gml_gemm_plan plan;
    int rc = gml_gemm_prepare_acc(&plan, ws, ws_addr, info, a, lda, b, ldb, c, ldc,
                                  m, n, k, a_signed, b_signed);
    if (rc != GML_OK)
        return rc;
    rc = gml_run(base, info, plan.prog, plan.prog_len, max_polls);
    if (rc == GML_OK)
        gml_gemm_finish(&plan, ws, c, ldc, m, n);
    return rc;
}

int gml_gemm_run_acc(volatile uint32_t *base, const gml_info *info, uint8_t *ws, uint32_t ws_addr,
                     const uint8_t *a, size_t lda, const uint8_t *b, size_t ldb, int32_t *c, size_t ldc,
                     uint32_t m, uint32_t n, uint32_t k, int a_signed, int b_signed) {
    return gml_gemm_run_acc_timeout(base, info, ws, ws_addr, a, lda, b, ldb, c, ldc,
                                    m, n, k, a_signed, b_signed, 0);
}

size_t gml_gemm_ktiled_workspace_bytes(uint32_t m, uint32_t n, uint32_t k_tile, uint32_t tile) {
    return gml_gemm_workspace_bytes(m, n, k_tile, tile);
}

int gml_gemm_run_ktiled(volatile uint32_t *base, const gml_info *info, uint8_t *ws, uint32_t ws_addr,
                        const uint8_t *a, size_t lda, const uint8_t *b, size_t ldb, int32_t *c, size_t ldc,
                        uint32_t m, uint32_t n, uint32_t k, uint32_t k_tile,
                        int a_signed, int b_signed, uint32_t max_polls) {
    if (!ws || !c || !valid_info(info) || k_tile == 0u || ldc < (size_t)n)
        return GML_ERR_ARG;
    if (k > 0u && (!a || !b || lda < (size_t)k || ldb < (size_t)n))
        return GML_ERR_ARG;
    if (k <= k_tile)
        return gml_gemm_run_timeout(base, info, ws, ws_addr, a, lda, b, ldb, c, ldc,
                                    m, n, k, a_signed, b_signed, max_polls);
    if (!info->load_c)
        return GML_ERR_UNSUPPORTED;
    uint32_t kd = eff_kd(info);
    uint32_t al = info->port_bytes > 64u ? info->port_bytes : 64u;
    if ((ws_addr & (al - 1u)) != 0u)
        return GML_ERR_ARG;
    uint32_t k_step = k_tile >= 8u * kd ? (k_tile & ~(8u * kd - 1u)) : k_tile;
    uint64_t pa, pb, cb, tot;
    uint32_t c_ld;
    if (!workspace_layout_ex(m, n, k_tile, info->tile, kd, 0, 0, 0, 0, &pa, &pb, &c_ld, &cb, &tot))
        return GML_ERR_ARG;
    if ((uint64_t)ws_addr + tot > 0x100000000ull)
        return GML_ERR_ARG;
    gml_gemm_plan plan;
    plan.a_off = 0u;
    plan.b_off = (uint32_t)pa;
    plan.c_off = (uint32_t)(pa + pb);
    plan.c_ld = c_ld;
    plan.epi_off = 0u;
    plan.prog_len = 0u;
    plan.m = m;
    plan.n = n;
    plan.k = k_step;
    uint32_t mode = (a_signed ? GML_MODE_A_SIGNED : 0u) | (b_signed ? GML_MODE_B_SIGNED : 0u)
                    | (info->walk_cols && m > info->tile ? GML_MODE_WALK_COLS : 0u);
    for (uint32_t k0 = 0u; k0 < k; k0 += k_step) {
        uint32_t kc = k - k0 < k_step ? k - k0 : k_step;
        gml_pack_a_d(ws + plan.a_off, a + k0, m, kc, lda, info->tile, kd);
        gml_pack_b_d(ws + plan.b_off, b + (size_t)k0 * ldb, kc, n, ldb, info->tile, kd);
        if (g_cache_clean && plan.c_off > 0u)
            g_cache_clean(ws, plan.c_off);
        GML_WMB();
        gml_gemm g = {.m = m, .n = n, .k = kc, .a_base = ws_addr + plan.a_off,
                      .b_base = ws_addr + plan.b_off, .c_base = ws_addr + plan.c_off,
                      .c_ld = plan.c_ld, .mode = mode};
        size_t plen = k0 == 0u ? gml_gemm_program(plan.prog, sizeof plan.prog, &g)
                               : gml_gemm_acc_program(plan.prog, sizeof plan.prog, &g);
        if (!plen)
            return GML_ERR_ARG;
        int rc = gml_run(base, info, plan.prog, plen, max_polls);
        if (rc != GML_OK)
            return rc;
    }
    gml_gemm_finish(&plan, ws, c, ldc, m, n);
    return GML_OK;
}

int gml_gemm_run_w4_timeout(volatile uint32_t *base, const gml_info *info, uint8_t *ws, uint32_t ws_addr,
                            const uint8_t *a, size_t lda, const uint8_t *b, size_t ldb, int32_t *c, size_t ldc,
                            uint32_t m, uint32_t n, uint32_t k, int a_signed, int b_signed, uint32_t max_polls) {
    gml_gemm_plan plan;
    int rc = gml_gemm_prepare_w4(&plan, ws, ws_addr, info, a, lda, b, ldb, m, n, k, a_signed, b_signed);
    if (rc != GML_OK)
        return rc;
    rc = gml_run(base, info, plan.prog, plan.prog_len, max_polls);
    if (rc == GML_OK)
        gml_gemm_finish(&plan, ws, c, ldc, m, n);
    return rc;
}

int gml_gemm_run_w4(volatile uint32_t *base, const gml_info *info, uint8_t *ws, uint32_t ws_addr,
                    const uint8_t *a, size_t lda, const uint8_t *b, size_t ldb, int32_t *c, size_t ldc,
                    uint32_t m, uint32_t n, uint32_t k, int a_signed, int b_signed) {
    return gml_gemm_run_w4_timeout(base, info, ws, ws_addr, a, lda, b, ldb, c, ldc,
                                   m, n, k, a_signed, b_signed, 0);
}

// ---- int8 layer API ----

size_t gml_layer_workspace_bytes(uint32_t m, uint32_t n, uint32_t k, uint32_t tile) {
    uint64_t pa, pb, cb, tot;
    uint32_t c_ld;
    if (!workspace_layout_ex(m, n, k, tile, 1u, 1, 0, 0, 0, &pa, &pb, &c_ld, &cb, &tot))
        return 0u;
    return (size_t)tot;
}

size_t gml_layer_workspace_bytes_info(uint32_t m, uint32_t n, uint32_t k, const gml_info *info) {
    if (!valid_info(info))
        return 0u;
    uint64_t pa, pb, cb, tot;
    uint32_t c_ld;
    if (!workspace_layout_ex(m, n, k, info->tile, eff_kd(info), 1, 0, 0, 0, &pa, &pb, &c_ld, &cb, &tot))
        return 0u;
    return (size_t)tot;
}

size_t gml_layer_workspace_bytes_chain(uint32_t m, uint32_t n, uint32_t k, uint32_t tile) {
    uint64_t pa, pb, cb, tot;
    uint32_t c_ld;
    if (!workspace_layout_ex(m, n, k, tile, 1u, 1, 0, 1, 0, &pa, &pb, &c_ld, &cb, &tot))
        return 0u;
    return (size_t)tot;
}

static int layer_prepare(gml_gemm_plan *plan, uint8_t *ws, uint32_t ws_addr, const gml_info *info,
                         const int8_t *a, size_t lda, const int8_t *b, size_t ldb,
                         uint32_t m, uint32_t n, uint32_t k, const gml_requant *rq, int b4, int chain) {
    if (!plan || !ws || !valid_info(info) || !rq || !rq->m0 || !rq->shift || rq->act_min > rq->act_max
        || rq->rounding > GML_ROUND_SINGLE)
        return GML_ERR_ARG;
    uint32_t kd = eff_kd(info);
    if (!info->epilogue || (rq->rounding == GML_ROUND_SINGLE && !info->round1)
        || (b4 && (!info->b_int4 || kd > 1u)) || (chain && (!info->chain_c || kd > 1u)))
        return GML_ERR_UNSUPPORTED;
    if (info->prog_bytes < GML_GEMM_EPI_PROGRAM_BYTES)
        return GML_ERR_PROG_SIZE;
    if (k > 0u && (!a || !b || lda < (size_t)k || ldb < (size_t)n))
        return GML_ERR_ARG;
    if (b4)
        for (uint32_t kk = 0; kk < k; kk++)
            for (uint32_t j = 0; j < n; j++)
                if (b[(size_t)kk * ldb + j] < -8 || b[(size_t)kk * ldb + j] > 7)
                    return GML_ERR_ARG;
    uint32_t al = info->port_bytes > 64u ? info->port_bytes : 64u;
    if ((ws_addr & (al - 1u)) != 0u)
        return GML_ERR_ARG;
    uint64_t pa, pb, cb, tot;
    uint32_t c_ld;
    if (!workspace_layout_ex(m, n, k, info->tile, kd, 1, b4, chain, 0, &pa, &pb, &c_ld, &cb, &tot))
        return GML_ERR_ARG;
    if ((uint64_t)ws_addr + tot > 0x100000000ull)
        return GML_ERR_ARG;
    uint32_t t = info->tile;
    plan->a_off = 0u;
    plan->b_off = (uint32_t)pa;
    plan->c_off = (uint32_t)(pa + pb);
    plan->c_ld = c_ld;
    plan->epi_off = (uint32_t)(pa + pb + align_up(cb, al));
    plan->m = m;
    plan->n = n;
    plan->k = k;
    gml_pack_a_d(ws + plan->a_off, (const uint8_t *)a, m, k, lda, t, kd);
    if (b4)
        gml_pack_b4(ws + plan->b_off, (const uint8_t *)b, k, n, ldb, t);
    else
        gml_pack_b_d(ws + plan->b_off, (const uint8_t *)b, k, n, ldb, t, kd);
    if (chain && n < c_ld) {
        uint8_t *crow = ws + plan->c_off;
        size_t row_stride = (size_t)t * (size_t)c_ld;
        for (uint64_t p = 0; p < (uint64_t)m; p += t, crow += row_stride) {
            uint32_t left = (uint32_t)((uint64_t)m - p);
            uint32_t w = panel_width(left < t ? left : t, t);
            size_t z_off = (size_t)n * (size_t)w;
            size_t z_len = (size_t)(c_ld - n) * (size_t)w;
            for (size_t z = 0; z < z_len; z++)
                crow[z_off + z] = 0u;
        }
    }
    gml_pack_epi_w(ws + plan->epi_off, rq, n, t, info->port_bytes);
    if (g_cache_clean) {
        if (plan->c_off > 0u)
            g_cache_clean(ws, plan->c_off);
        if (chain && n < c_ld)
            g_cache_clean(ws + plan->c_off, (size_t)cb);
        g_cache_clean(ws + plan->epi_off, gml_epi_table_bytes_w(n, t, info->port_bytes));
    }
    GML_WMB();
    int cols = info->walk_cols && m > t;
    gml_gemm g = {.m = m, .n = n, .k = k, .a_base = ws_addr + plan->a_off, .b_base = ws_addr + plan->b_off,
                 .c_base = ws_addr + plan->c_off, .c_ld = plan->c_ld,
                 .mode = GML_MODE_A_SIGNED | GML_MODE_B_SIGNED | GML_MODE_OUT_INT8 | GML_MODE_EPI
                         | (cols ? GML_MODE_WALK_COLS : 0u)
                         | (rq->rounding == GML_ROUND_SINGLE ? GML_MODE_ROUND1 : 0u)
                         | (b4 ? GML_MODE_B_INT4 : 0u)
                         | (chain ? GML_MODE_CHAIN_C : 0u),
                 .epi_base = ws_addr + plan->epi_off,
                 .epi_out = gml_epi_out(rq->zp_out, rq->act_min, rq->act_max)};
    plan->prog_len = (uint32_t)gml_gemm_program(plan->prog, sizeof plan->prog, &g);
    return plan->prog_len ? GML_OK : GML_ERR_ARG;
}

int gml_layer_prepare(gml_gemm_plan *plan, uint8_t *ws, uint32_t ws_addr, const gml_info *info,
                     const int8_t *a, size_t lda, const int8_t *b, size_t ldb,
                     uint32_t m, uint32_t n, uint32_t k, const gml_requant *rq) {
    return layer_prepare(plan, ws, ws_addr, info, a, lda, b, ldb, m, n, k, rq, 0, 0);
}

int gml_layer_prepare_w4(gml_gemm_plan *plan, uint8_t *ws, uint32_t ws_addr, const gml_info *info,
                        const int8_t *a, size_t lda, const int8_t *b, size_t ldb,
                        uint32_t m, uint32_t n, uint32_t k, const gml_requant *rq) {
    return layer_prepare(plan, ws, ws_addr, info, a, lda, b, ldb, m, n, k, rq, 1, 0);
}

int gml_layer_prepare_chain(gml_gemm_plan *plan, uint8_t *ws, uint32_t ws_addr, const gml_info *info,
                           const int8_t *a, size_t lda, const int8_t *b, size_t ldb,
                           uint32_t m, uint32_t n, uint32_t k, const gml_requant *rq) {
    return layer_prepare(plan, ws, ws_addr, info, a, lda, b, ldb, m, n, k, rq, 0, 1);
}

int gml_layer_prepare_chain_w4(gml_gemm_plan *plan, uint8_t *ws, uint32_t ws_addr, const gml_info *info,
                              const int8_t *a, size_t lda, const int8_t *b, size_t ldb,
                              uint32_t m, uint32_t n, uint32_t k, const gml_requant *rq) {
    return layer_prepare(plan, ws, ws_addr, info, a, lda, b, ldb, m, n, k, rq, 1, 1);
}

int gml_layer_prepare_input(const gml_gemm_plan *plan, uint8_t *ws, const gml_info *info,
                           const int8_t *a, size_t lda, uint32_t m, uint32_t k) {
    return gml_gemm_prepare_input(plan, ws, info, (const uint8_t *)a, lda, m, k);
}

int gml_layer_prepare_conv_input(const gml_gemm_plan *plan, uint8_t *ws, const gml_info *info,
                                const int8_t *x, const gml_conv *g) {
    if (!plan || !ws || !valid_info(info) || !g || !plan->prog_len || !g->c || !g->kh || !g->kw)
        return GML_ERR_ARG;
    uint64_t khw = (uint64_t)g->kh * (uint64_t)g->kw;
    if (khw > 0xFFFFFFFFull
        || (uint64_t)g->out_h * (uint64_t)g->out_w != plan->m
        || (uint64_t)(uint32_t)khw * (uint64_t)g->c != plan->k)
        return GML_ERR_ARG;
    if (plan->k > 0u && plan->m > 0u && !x)
        return GML_ERR_ARG;
    gml_pack_a_conv_d(ws + plan->a_off, x, g, info->tile, eff_kd(info));
    if (g_cache_clean && plan->b_off > plan->a_off)
        g_cache_clean(ws + plan->a_off, plan->b_off - plan->a_off);
    GML_WMB();
    return GML_OK;
}

const int8_t *gml_layer_output(const gml_gemm_plan *plan, const uint8_t *ws) {
    if (!plan || !ws)
        return 0;
    GML_RMB();
    if (g_cache_invalidate && plan->m > 0u && plan->n > 0u)
        g_cache_invalidate(ws + plan->c_off, (size_t)plan->m * plan->c_ld);
    return (const int8_t *)(ws + plan->c_off);
}

void gml_layer_finish(const gml_gemm_plan *plan, const uint8_t *ws, int8_t *c, size_t ldc,
                     uint32_t m, uint32_t n) {
    if (!plan || !ws || !c)
        return;
    GML_RMB();
    if (g_cache_invalidate && m > 0u && n > 0u)
        g_cache_invalidate(ws + plan->c_off, (size_t)m * plan->c_ld);
    const uint8_t *row = ws + plan->c_off;           // locals: the int8 stores may alias *plan
    size_t c_ld = plan->c_ld;
    for (uint32_t i = 0; i < m; i++, row += c_ld, c += ldc)
        for (uint32_t j = 0; j < n; j++)
            c[j] = (int8_t)row[j];
}

int gml_layer_run(volatile uint32_t *base, const gml_info *info, uint8_t *ws, uint32_t ws_addr,
                 const int8_t *a, size_t lda, const int8_t *b, size_t ldb, int8_t *c, size_t ldc,
                 uint32_t m, uint32_t n, uint32_t k, const gml_requant *rq, uint32_t max_polls) {
    gml_gemm_plan plan;
    int rc = gml_layer_prepare(&plan, ws, ws_addr, info, a, lda, b, ldb, m, n, k, rq);
    if (rc != GML_OK)
        return rc;
    rc = gml_run(base, info, plan.prog, plan.prog_len, max_polls);
    if (rc == GML_OK)
        gml_layer_finish(&plan, ws, c, ldc, m, n);
    return rc;
}

size_t gml_layer_ktiled_workspace_bytes(uint32_t m, uint32_t n, uint32_t k_tile, uint32_t tile) {
    uint64_t pa, pb, cb, tot;
    uint32_t c_ld;
    if (!workspace_layout_ex(m, n, k_tile, tile, 1u, 1, 0, 0, 1, &pa, &pb, &c_ld, &cb, &tot))
        return 0u;
    return (size_t)tot;
}

size_t gml_layer_ktiled_workspace_bytes_info(uint32_t m, uint32_t n, uint32_t k_tile, const gml_info *info) {
    if (!valid_info(info))
        return 0u;
    uint64_t pa, pb, cb, tot;
    uint32_t c_ld;
    if (!workspace_layout_ex(m, n, k_tile, info->tile, eff_kd(info), 1, 0, 0, 1, &pa, &pb, &c_ld, &cb, &tot))
        return 0u;
    return (size_t)tot;
}

int gml_layer_run_ktiled(volatile uint32_t *base, const gml_info *info, uint8_t *ws, uint32_t ws_addr,
                         const int8_t *a, size_t lda, const int8_t *b, size_t ldb, int8_t *c, size_t ldc,
                         uint32_t m, uint32_t n, uint32_t k, uint32_t k_tile,
                         const gml_requant *rq, uint32_t max_polls) {
    if (!ws || !c || !valid_info(info) || !rq || !rq->m0 || !rq->shift || rq->act_min > rq->act_max
        || rq->rounding > GML_ROUND_SINGLE || k_tile == 0u || ldc < (size_t)n)
        return GML_ERR_ARG;
    if (!info->epilogue || (rq->rounding == GML_ROUND_SINGLE && !info->round1))
        return GML_ERR_UNSUPPORTED;
    if (info->prog_bytes < GML_GEMM_EPI_PROGRAM_BYTES)
        return GML_ERR_PROG_SIZE;
    if (k > 0u && (!a || !b || lda < (size_t)k || ldb < (size_t)n))
        return GML_ERR_ARG;
    if (k <= k_tile)
        return gml_layer_run(base, info, ws, ws_addr, a, lda, b, ldb, c, ldc, m, n, k, rq, max_polls);
    if (!info->load_c)
        return GML_ERR_UNSUPPORTED;
    uint32_t kd = eff_kd(info);
    uint32_t al = info->port_bytes > 64u ? info->port_bytes : 64u;
    if ((ws_addr & (al - 1u)) != 0u)
        return GML_ERR_ARG;
    uint32_t k_step = k_tile >= 8u * kd ? (k_tile & ~(8u * kd - 1u)) : k_tile;
    uint64_t pa, pb, cb, tot;
    uint32_t c_ld;
    if (!workspace_layout_ex(m, n, k_tile, info->tile, kd, 1, 0, 0, 1, &pa, &pb, &c_ld, &cb, &tot))
        return GML_ERR_ARG;
    if ((uint64_t)ws_addr + tot > 0x100000000ull)
        return GML_ERR_ARG;
    uint32_t t = info->tile;
    gml_gemm_plan plan;
    plan.a_off = 0u;
    plan.b_off = (uint32_t)pa;
    plan.c_off = (uint32_t)(pa + pb);
    plan.c_ld = c_ld;
    plan.epi_off = (uint32_t)(pa + pb + align_up(cb, al));
    plan.prog_len = 0u;
    plan.m = m;
    plan.n = n;
    plan.k = k_step;
    gml_pack_epi_w(ws + plan.epi_off, rq, n, t, info->port_bytes);
    if (g_cache_clean)
        g_cache_clean(ws + plan.epi_off, gml_epi_table_bytes_w(n, t, info->port_bytes));
    uint32_t walk = info->walk_cols && m > t ? GML_MODE_WALK_COLS : 0u;
    uint32_t base_mode = GML_MODE_A_SIGNED | GML_MODE_B_SIGNED | walk;
    uint32_t epi_mode = base_mode | GML_MODE_OUT_INT8 | GML_MODE_EPI
                        | (rq->rounding == GML_ROUND_SINGLE ? GML_MODE_ROUND1 : 0u);
    uint32_t eout = gml_epi_out(rq->zp_out, rq->act_min, rq->act_max);
    for (uint32_t k0 = 0u; k0 < k; k0 += k_step) {
        uint32_t kc = k - k0 < k_step ? k - k0 : k_step;
        int is_last = (k0 + kc >= k);
        gml_pack_a_d(ws + plan.a_off, (const uint8_t *)(a + k0), m, kc, lda, t, kd);
        gml_pack_b_d(ws + plan.b_off, (const uint8_t *)(b + (size_t)k0 * ldb), kc, n, ldb, t, kd);
        if (g_cache_clean && plan.c_off > 0u)
            g_cache_clean(ws, plan.c_off);
        GML_WMB();
        gml_gemm g = {.m = m, .n = n, .k = kc, .a_base = ws_addr + plan.a_off,
                      .b_base = ws_addr + plan.b_off, .c_base = ws_addr + plan.c_off,
                      .c_ld = plan.c_ld, .mode = is_last ? epi_mode : base_mode,
                      .epi_base = ws_addr + plan.epi_off, .epi_out = eout};
        size_t plen = k0 == 0u ? gml_gemm_program(plan.prog, sizeof plan.prog, &g)
                               : gml_gemm_acc_program(plan.prog, sizeof plan.prog, &g);
        if (!plen)
            return GML_ERR_ARG;
        int rc = gml_run(base, info, plan.prog, plen, max_polls);
        if (rc != GML_OK)
            return rc;
    }
    gml_layer_finish(&plan, ws, c, ldc, m, n);
    return GML_OK;
}

int gml_layer_run_w4(volatile uint32_t *base, const gml_info *info, uint8_t *ws, uint32_t ws_addr,
                    const int8_t *a, size_t lda, const int8_t *b, size_t ldb, int8_t *c, size_t ldc,
                    uint32_t m, uint32_t n, uint32_t k, const gml_requant *rq, uint32_t max_polls) {
    gml_gemm_plan plan;
    int rc = gml_layer_prepare_w4(&plan, ws, ws_addr, info, a, lda, b, ldb, m, n, k, rq);
    if (rc != GML_OK)
        return rc;
    rc = gml_run(base, info, plan.prog, plan.prog_len, max_polls);
    if (rc == GML_OK)
        gml_layer_finish(&plan, ws, c, ldc, m, n);
    return rc;
}

void gml_layer_finish_chain(const gml_gemm_plan *plan, const uint8_t *ws, int8_t *c, size_t ldc,
                           uint32_t m, uint32_t n, uint32_t tile) {
    if (!plan || !ws || !c || !valid_tile(tile))
        return;
    GML_RMB();
    size_t cb = gml_chained_c_bytes(m, n, tile);
    if (g_cache_invalidate && cb > 0u)
        g_cache_invalidate(ws + plan->c_off, cb);
    gml_unpack_chain_c(c, ldc, ws + plan->c_off, m, n, tile);
}

int gml_layer_bind_chained_input(gml_gemm_plan *dst_plan, const gml_gemm_plan *src_plan,
                                uint32_t src_ws_addr, const gml_info *info) {
    if (!dst_plan || !src_plan || !valid_info(info))
        return GML_ERR_ARG;
    if (dst_plan->prog_len < GML_GEMM_PROGRAM_BYTES || !src_plan->prog_len
        || dst_plan->prog[0] != ENC(OP_CFG, 0))
        return GML_ERR_ARG;
    if (src_plan->m != dst_plan->m || src_plan->n != dst_plan->k)
        return GML_ERR_ARG;
    uint64_t a_addr64 = (uint64_t)src_ws_addr + (uint64_t)src_plan->c_off;
    if (a_addr64 > 0xFFFFFFFFull || ((uint32_t)a_addr64 & (info->port_bytes - 1u)) != 0u)
        return GML_ERR_ARG;
    put32(dst_plan->prog + 1, (uint32_t)a_addr64);
    return GML_OK;
}

// ---- depthwise 2-D convolution via channel-grouped block-diagonal B ----

size_t gml_depthwise_workspace_bytes_info(uint32_t out_h, uint32_t out_w, uint32_t kh, uint32_t kw,
                                          const gml_info *info) {
    if (!valid_info(info) || !out_h || !out_w || !kh || !kw)
        return 0u;
    uint64_t m64 = (uint64_t)out_h * (uint64_t)out_w;
    uint64_t khw = (uint64_t)kh * (uint64_t)kw;
    uint32_t grp = info->tile / 2u;
    if (m64 > 0xFFFFFFFFull || khw > 0xFFFFFFFFull / (uint64_t)grp)
        return 0u;
    return gml_layer_workspace_bytes_info((uint32_t)m64, grp, (uint32_t)(khw * grp), info);
}

size_t gml_depthwise_workspace_bytes(uint32_t out_h, uint32_t out_w, uint32_t kh, uint32_t kw, uint32_t tile) {
    if (!valid_tile(tile) || !out_h || !out_w || !kh || !kw)
        return 0u;
    uint64_t m64 = (uint64_t)out_h * (uint64_t)out_w;
    uint64_t khw = (uint64_t)kh * (uint64_t)kw;
    uint32_t grp = tile / 2u;
    if (m64 > 0xFFFFFFFFull || khw > 0xFFFFFFFFull / (uint64_t)grp)
        return 0u;
    return gml_layer_workspace_bytes((uint32_t)m64, grp, (uint32_t)(khw * grp), tile);
}

void gml_pack_a_dw(uint8_t *dst, const int8_t *xs, const gml_conv *g, uint32_t c0, uint32_t g_ch,
                   uint32_t tile, uint32_t k_depth) {
    if (!dst || !xs || !g || !valid_tile(tile) || !valid_kd(k_depth) || !g_ch || g_ch > tile / 2u
        || c0 + g_ch > g->c || !g->kh || !g->kw || !g->out_w)
        return;
    const uint8_t *x = (const uint8_t *)xs;
    uint64_t m = (uint64_t)g->out_h * (uint64_t)g->out_w;
    uint64_t khw = (uint64_t)g->kh * (uint64_t)g->kw;
    if (khw > 0xFFFFFFFFull / (uint64_t)g_ch)
        return;
    uint32_t k = (uint32_t)(khw * (uint64_t)g_ch);
    uint32_t kpad = gml_kp_d(k, k_depth);
    if (kpad == 0u)
        return;
    uint32_t oy_p = 0u, ox_p = 0u;
    for (uint64_t p = 0; p < m; p += tile) {
        uint32_t left = m - p > (uint64_t)tile ? tile : (uint32_t)(m - p);
        uint32_t w = panel_width(left, tile);
        uint32_t rows = left < w ? left : w;
        uint32_t oy = oy_p, ox = ox_p;
        for (uint32_t i = 0; i < w; i++) {
            uint8_t *d = dst + i;
            uint32_t kk = 0u;
            if (i < rows) {
                int64_t by = (int64_t)((uint64_t)oy * (uint64_t)g->stride_h) - (int64_t)g->pad_top;
                int64_t bx = (int64_t)((uint64_t)ox * (uint64_t)g->stride_w) - (int64_t)g->pad_left;
                for (uint32_t ky = 0u; ky < g->kh; ky++) {
                    int64_t iy = by + (int64_t)ky;
                    for (uint32_t kx = 0u; kx < g->kw; kx++) {
                        int64_t ix = bx + (int64_t)kx;
                        int in = (iy >= 0 && ix >= 0 && iy < (int64_t)g->h && ix < (int64_t)g->w);
                        const uint8_t *pix = in ? x + ((size_t)iy * g->w + (size_t)ix) * g->c + c0 : NULL;
                        for (uint32_t ch = 0u; ch < g_ch; ch++, kk++, d += w)
                            *d = in ? pix[ch] : (uint8_t)g->pad_value;
                    }
                }
                if (++ox == g->out_w) {
                    ox = 0u;
                    oy++;
                }
            }
            for (; kk < kpad; kk++, d += w)
                *d = 0u;
        }
        for (uint32_t s = 0; s < left; s++) {
            if (++ox_p == g->out_w) {
                ox_p = 0u;
                oy_p++;
            }
        }
        dst += (size_t)w * kpad;
    }
}

void gml_pack_b_dw(uint8_t *dst, const int8_t *w, size_t ldw, uint32_t kh_kw, uint32_t c0, uint32_t g_ch,
                   uint32_t tile, uint32_t k_depth) {
    if (!dst || !w || !valid_tile(tile) || !valid_kd(k_depth) || !g_ch || g_ch > tile / 2u || !kh_kw)
        return;
    uint64_t k64 = (uint64_t)kh_kw * (uint64_t)g_ch;
    if (k64 > 0xFFFFFFF0ull)
        return;
    uint32_t k = (uint32_t)k64;
    uint32_t kpad = gml_kp_d(k, k_depth);
    uint32_t pw = tile / 2u;                         // g_ch <= tile / 2: single half-width B panel
    uint32_t tap = 0u, ch = 0u;
    for (uint32_t kk = 0u; kk < kpad; kk++) {
        uint8_t wv = (kk < k) ? (uint8_t)w[(size_t)tap * ldw + c0 + ch] : 0u;
        for (uint32_t j = 0u; j < pw; j++)
            *dst++ = (kk < k && j == ch) ? wv : 0u;
        if (kk < k && ++ch == g_ch) {
            ch = 0u;
            tap++;
        }
    }
}

int gml_depthwise_run(volatile uint32_t *base, const gml_info *info, uint8_t *ws, uint32_t ws_addr,
                      const int8_t *x, const gml_conv *g, const int8_t *w, size_t ldw,
                      int8_t *y, size_t ldy, const gml_requant *rq, uint32_t max_polls) {
    if (!ws || !x || !g || !w || !y || !valid_info(info) || !rq || !rq->m0 || !rq->shift
        || rq->act_min > rq->act_max || rq->rounding > GML_ROUND_SINGLE)
        return GML_ERR_ARG;
    if (!g->c || !g->kh || !g->kw || !g->out_h || !g->out_w || ldw < (size_t)g->c || ldy < (size_t)g->c)
        return GML_ERR_ARG;
    if (!info->epilogue || (rq->rounding == GML_ROUND_SINGLE && !info->round1))
        return GML_ERR_UNSUPPORTED;
    if (info->prog_bytes < GML_GEMM_EPI_PROGRAM_BYTES)
        return GML_ERR_PROG_SIZE;
    uint32_t t = info->tile;
    uint32_t kd = eff_kd(info);
    uint32_t grp = t / 2u;
    uint64_t m64 = (uint64_t)g->out_h * (uint64_t)g->out_w;
    uint64_t khw64 = (uint64_t)g->kh * (uint64_t)g->kw;
    if (m64 > 0xFFFFFFFFull || khw64 > 0xFFFFFFFFull / (uint64_t)grp)
        return GML_ERR_ARG;
    uint32_t m = (uint32_t)m64;
    uint32_t kh_kw = (uint32_t)khw64;
    uint32_t al = info->port_bytes > 64u ? info->port_bytes : 64u;
    if ((ws_addr & (al - 1u)) != 0u)
        return GML_ERR_ARG;
    uint64_t pa, pb, cb, tot;
    uint32_t c_ld;
    if (!workspace_layout_ex(m, grp, kh_kw * grp, t, kd, 1, 0, 0, 0, &pa, &pb, &c_ld, &cb, &tot))
        return GML_ERR_ARG;
    if ((uint64_t)ws_addr + tot > 0x100000000ull)
        return GML_ERR_ARG;
    uint32_t a_off = 0u;
    uint32_t b_off = (uint32_t)pa;
    uint32_t c_off = (uint32_t)(pa + pb);
    uint32_t epi_off = (uint32_t)(pa + pb + align_up(cb, al));
    uint32_t mode = GML_MODE_A_SIGNED | GML_MODE_B_SIGNED | GML_MODE_OUT_INT8 | GML_MODE_EPI
                    | (info->walk_cols && m > t ? GML_MODE_WALK_COLS : 0u)
                    | (rq->rounding == GML_ROUND_SINGLE ? GML_MODE_ROUND1 : 0u);
    uint32_t eout = gml_epi_out(rq->zp_out, rq->act_min, rq->act_max);
    size_t epi_sz = gml_epi_table_bytes_w(grp, t, info->port_bytes);
    uint8_t prog[GML_GEMM_EPI_PROGRAM_BYTES];

    for (uint32_t c0 = 0u; c0 < g->c; c0 += grp) {
        uint32_t g_ch = g->c - c0 < grp ? g->c - c0 : grp;
        uint32_t k_grp = kh_kw * g_ch;
        gml_pack_a_dw(ws + a_off, x, g, c0, g_ch, t, kd);
        gml_pack_b_dw(ws + b_off, w, ldw, kh_kw, c0, g_ch, t, kd);
        gml_requant grq = {.bias = rq->bias ? rq->bias + c0 : NULL, .m0 = rq->m0 + c0,
                           .shift = rq->shift + c0, .zp_out = rq->zp_out,
                           .act_min = rq->act_min, .act_max = rq->act_max, .rounding = rq->rounding};
        gml_pack_epi_w(ws + epi_off, &grq, g_ch, t, info->port_bytes);
        if (g_cache_clean) {
            if (c_off > 0u)
                g_cache_clean(ws, c_off);
            g_cache_clean(ws + epi_off, epi_sz);
        }
        GML_WMB();
        gml_gemm gm = {.m = m, .n = g_ch, .k = k_grp, .a_base = ws_addr + a_off,
                       .b_base = ws_addr + b_off, .c_base = ws_addr + c_off, .c_ld = c_ld,
                       .mode = mode, .epi_base = ws_addr + epi_off, .epi_out = eout};
        size_t plen = gml_gemm_program(prog, sizeof prog, &gm);
        if (!plen)
            return GML_ERR_ARG;
        int rc = gml_run(base, info, prog, plen, max_polls);
        if (rc != GML_OK)
            return rc;
        GML_RMB();
        if (g_cache_invalidate)
            g_cache_invalidate(ws + c_off, (size_t)m * c_ld);
        const uint8_t *row = ws + c_off;
        int8_t *dst = y + c0;
        for (uint32_t i = 0u; i < m; i++, row += c_ld, dst += ldy)
            for (uint32_t j = 0u; j < g_ch; j++)
                dst[j] = (int8_t)row[j];
    }
    return GML_OK;
}
