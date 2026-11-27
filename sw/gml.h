// SPDX-FileCopyrightText: 2026 Harishankar Narayanan
// SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
//
// Bare-metal driver for Gemmlet matrix core (docs/specification.md 5.3, 6.1, 6.2, 6.4).
// Freestanding C99: needs only <stdint.h> and <stddef.h>, no allocation, no libc.
//
// A GEMM C[m][n] (int32) = A[m][k] x B[k][n] (int8 or uint8) takes four steps:
//   1. gml_probe()            read ID, HW_CONFIG, HW_CONFIG2 and HW_CONFIG3 (tile T, k-depth D,
//                            port width W = 2*T*D, program buffer size, build options, features)
//   2. gml_pack_a/b()         pack A and B into the core's panel layout in its SRAM (spec 5.3)
//   3. gml_gemm_program()     build the 50-byte program: 8 CFG + the 10-byte kernel (spec 6.2),
//                            or gml_gemm_acc_program() for in-core C += A x B (OP_LOAD_C = 0xA)
//   4. gml_run()              load the program, START, wait for DONE (polling or IRQ wait_fn)
// Set GML_MODE_OUT_INT8 | GML_MODE_OUT_SHIFT(s) to write C as saturating int8 and use
// gml_c_ld_int8(). For an int8 layer with TFLite requantization (MODE[9]) use the int8
// layer API (gml_layer_*) or, low level, GML_MODE_EPI with gml_pack_epi() and gml_epi_out().
// Bounded-SRAM arbitrary-K GEMMs and int8 layers run in chunks via gml_gemm_run_ktiled() and
// gml_layer_run_ktiled(). Depthwise convolutions run via block-diagonal B in gml_depthwise_run().
// Registers are memory-mapped at `base`; with -DGML_XIF they are reached with the CV-X-IF
// instructions gml.wr / gml.rd (rtl/adapters/gml_xif_regs.sv), and with -DGML_ROCC through
// Rocket's RoCC custom-0 interface (rtl/adapters/gml_rocc_regs.sv), ignoring `base` in both cases.
// Compiling with -DGML_ZICBOM enables ratified RISC-V Zicbom cache maintenance (cbo.clean /
// cbo.inval) automatically for non-coherent cached AXI4 SoCs.
#ifndef GEMMLET_GML_H
#define GEMMLET_GML_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// ---- host memory barriers & Zicbom cache-block size (override before including gml.h) ----
#ifndef GML_WMB
#if defined(__riscv)
#define GML_WMB() __asm__ volatile("fence ow, ow" ::: "memory")
#elif defined(__GNUC__) || defined(__clang__)
#define GML_WMB() __asm__ volatile("" ::: "memory")
#else
#define GML_WMB() ((void)0)
#endif
#endif

#ifndef GML_RMB
#if defined(__riscv)
#define GML_RMB() __asm__ volatile("fence ir, ir" ::: "memory")
#elif defined(__GNUC__) || defined(__clang__)
#define GML_RMB() __asm__ volatile("" ::: "memory")
#else
#define GML_RMB() ((void)0)
#endif
#endif

#ifndef GML_CBO_BYTES
#define GML_CBO_BYTES 64u
#endif

// ---- register map (spec 6.4) ----
#define GML_REG_ID           0x000u
#define GML_REG_HW_CONFIG    0x004u
#define GML_REG_CTRL         0x008u
#define GML_REG_STATUS       0x00Cu
#define GML_REG_IRQ_EN       0x010u
#define GML_REG_IRQ_STATUS   0x014u
#define GML_REG_HW_CONFIG2   0x018u
#define GML_REG_ADDR_HI      0x01Cu
#define GML_REG_PERF_CYCLES  0x020u
#define GML_REG_PERF_INSTRET 0x024u
#define GML_REG_PERF_BEATS   0x028u
#define GML_REG_PERF_READS   0x02Cu
#define GML_REG_PERF_WRITES  0x030u
#define GML_REG_HW_CONFIG3   0x034u
#define GML_REG_MEM_ATTR     0x038u
#define GML_REG_MEM_USER     0x03Cu
#define GML_REG_CFG(i)       (0x040u + 4u * (unsigned)(i))
#define GML_REG_PROG         0x100u

// MEM_ATTR (0x038) packing: [2:0] AxPROT, [7:4] AxCACHE, [11:8] AxQOS, [15:12] AxREGION
#define GML_MEM_ATTR(prot, cache, qos, region) \
    (((uint32_t)(prot) & 0x7u) | (((uint32_t)(cache) & 0xFu) << 4) \
     | (((uint32_t)(qos) & 0xFu) << 8) | (((uint32_t)(region) & 0xFu) << 12))

#define GML_ID              0x474D0001u
#define GML_CTRL_START      0x1u
#define GML_CTRL_ABORT      0x2u
#define GML_STATUS_BUSY     0x1u
#define GML_STATUS_DONE     0x2u
#define GML_STATUS_ERROR    0x4u
#define GML_STATUS_BUS_ERR  0x8u   // an interconnect error response during the run (AXI SLVERR / DECERR)
#define GML_STATUS_PENDING  0x10u  // busy, or reads/writes/pipeline still draining after ABORT or error

// STATUS[11:8] error codes
enum gml_err {
    GML_OK = 0,
    GML_ERR_OPCODE = 1,     // undefined opcode or non-zero reserved argument bits
    GML_ERR_CFG_REG = 2,    // CFG to a register >= 10
    GML_ERR_LOOP = 3,       // loop stack overflow, zero body, inner past outer, or nested LOOP_T
    GML_ERR_CFG_LOOP = 4,   // CFG inside a loop body
    GML_ERR_PC = 5,         // instruction past the program buffer
    GML_ERR_ALIGN = 6,      // misaligned base or C_LD
    GML_ERR_CFG_VAL = 7,    // invalid CFG value (K, M, N, MODE or C_LD < row bytes)
    GML_ERR_OPERAND = 8,    // leftover or starved operand FIFOs
    // driver-side errors (not from the hardware)
    GML_ERR_NO_DEVICE = 16, // ID does not match
    GML_ERR_PROG_SIZE = 17, // program does not fit the program buffer
    GML_ERR_TIMEOUT = 18,   // gml_run gave up polling
    GML_ERR_ARG = 19,       // invalid argument
    GML_ERR_BUS = 20,       // the run finished, but a memory access got an error response
    GML_ERR_BUSY = 21,      // device was busy or had pending transactions at gml_run
    GML_ERR_UNSUPPORTED = 22, // the core lacks a feature the call needs (HW_CONFIG2 / HW_CONFIG3)
};

// MODE bits (CFG register 7)
#define GML_MODE_A_SIGNED     0x1u
#define GML_MODE_B_SIGNED     0x2u
#define GML_MODE_OUT_INT8     0x4u
#define GML_MODE_OUT_SHIFT(s) (((uint32_t)(s) & 0x1Fu) << 3)
#define GML_MODE_WALK_COLS    0x100u  // LOOP_T walks down tile columns (panel buffer keeps B)
#define GML_MODE_EPI          0x200u  // TFLite epilogue (needs GML_MODE_OUT_INT8; CFG 8, 9)
#define GML_MODE_ROUND1       0x400u  // epilogue single rounding, TFLITE_SINGLE_ROUNDING (needs GML_MODE_EPI)
#define GML_MODE_B_INT4       0x800u  // B is 4-bit (gml_pack_b4): int4 with GML_MODE_B_SIGNED, else uint4
#define GML_MODE_CHAIN_C      0x1000u // write int8 C in next layer's A-panel order (needs GML_MODE_OUT_INT8)

// Size of the program gml_gemm_program / gml_gemm_acc_program builds: 8 x CFG (5 bytes) + 10-byte
// kernel, and with GML_MODE_EPI 10 x CFG + kernel.
#define GML_GEMM_PROGRAM_BYTES 50u
#define GML_GEMM_EPI_PROGRAM_BYTES 60u
#define GML_EPI_WORDS 5u               // port words per tile column of the epilogue table

typedef struct {
    uint32_t tile;          // T: T x T output tile, T*T*k_depth MACs per cycle
    uint32_t port_bytes;    // W = 2*T*k_depth: memory port width
    uint32_t fifo_depth;    // operand FIFO depth in port words
    uint32_t macq_depth;    // MAC command queue depth
    uint32_t shared_port;   // 1: drain writes share the read port
    uint32_t prog_bytes;    // program buffer size
    // HW_CONFIG2 features and synthesis build options
    uint32_t walk_cols;     // MODE[8] column-major tile walk
    uint32_t epilogue;      // MODE[9] TFLite int8 epilogue (CFG 8 EPI_BASE, CFG 9 EPI_OUT)
    uint32_t epi_lanes;     // epilogue lanes (T / lanes cycles per output row); 0 without epilogue
    uint32_t perf;          // 1: PERF_* counters count (0: they read 0)
    uint32_t wr_ack;        // 1: writes complete at their response (WR_ACK, e.g. behind AXI)
    uint32_t wr_out_max;    // outstanding writes with wr_ack
    uint32_t acc_csa;       // 1: carry-save accumulator (ACC_FORM); same results
    uint32_t mac_pipe;      // MAC pipeline stages (1, 2 or 3; same results)
    uint32_t panel_bytes;   // panel buffer size (spec 10.9), 0 = none
    uint32_t round1;        // MODE[10] epilogue single rounding (GML_ROUND_SINGLE)
    uint32_t b_int4;        // MODE[11] 4-bit B (W4A8, GML_MODE_B_INT4)
    uint32_t addr_hi;       // HW_CONFIG[21]: 1 if GML_REG_ADDR_HI extends addresses above 4 GiB
    uint32_t banks;         // accumulator banks: 2 (default) or 1 (HW_CONFIG[22] single-bank MCU build)
    uint32_t chain_c;       // HW_CONFIG[23]: MODE[12] chaining output layout (GML_MODE_CHAIN_C)
    // HW_CONFIG3 features (v0.3+; default cleanly when HW_CONFIG3 reads 0)
    uint32_t load_c;        // HW_CONFIG3[0]: OP_LOAD_C (0xA) in-core C += A * B accumulate
    uint32_t k_depth;       // 1 << HW_CONFIG3[2:1]: MAC k-depth D in {1, 2} (0 treated as 1)
    uint32_t mem_attr;      // HW_CONFIG3[4]: 1 if GML_REG_MEM_ATTR (0x038) is implemented
    uint32_t user_w;        // HW_CONFIG3[10:5]: AXI AxUSER width in [0, 32] (GML_REG_MEM_USER at 0x03C)
} gml_info;

typedef struct {
    uint32_t m, n, k;
    uint32_t a_base, b_base, c_base;   // byte addresses in the core's memory space, multiples of W
    uint32_t c_ld;                      // C row stride in bytes (gml_c_ld), a multiple of W
    uint32_t mode;                      // GML_MODE_* bits
    uint32_t epi_base;                  // with GML_MODE_EPI: table address (gml_pack_epi), a multiple of W
    uint32_t epi_out;                   // with GML_MODE_EPI: gml_epi_out(zp_out, act_min, act_max)
} gml_gemm;

// TFLite int8 requantization of each output column j (spec 10.1):
//   out = clamp(MultiplyByQuantizedMultiplier(acc + bias[j], m0[j], shift[j]) + zp_out, act_min, act_max)
#define GML_ROUND_DOUBLE 0u
#define GML_ROUND_SINGLE 1u
typedef struct {
    const int32_t *bias;    // n values, or NULL for 0
    const int32_t *m0;      // n values
    const int32_t *shift;   // n values
    int8_t zp_out, act_min, act_max;
    uint8_t rounding;       // GML_ROUND_DOUBLE or GML_ROUND_SINGLE
} gml_requant;

typedef struct {
    uint32_t cycles, instret, beats, reads, writes;
} gml_perf;

// Optional cache-maintenance callbacks for non-coherent DMA workspaces:
//   clean(ptr, len)      called at the end of gml_*_prepare on packed operands/tables
//   invalidate(ptr, len) called at the start of gml_*_finish on padded C
// Ratified RISC-V Zicbom helpers (cbo.clean / cbo.inval at GML_CBO_BYTES granularity) are
// built in and registered automatically when compiled with -DGML_ZICBOM, or at runtime via
// gml_enable_zicbom().
typedef void (*gml_cache_op_fn)(const void *ptr, size_t len);
void gml_set_cache_ops(gml_cache_op_fn clean, gml_cache_op_fn invalidate);
void gml_zicbom_clean(const void *ptr, size_t len);
void gml_zicbom_invalidate(const void *ptr, size_t len);
void gml_enable_zicbom(void);

// Optional wait callback for interrupt-driven execution (e.g. RISC-V `wfi` or RTOS semaphore).
typedef int (*gml_wait_fn)(void *user);
void gml_set_wait_fn(gml_wait_fn wait_fn, void *user);

// ---- device access (base = the register port's address in the host's address space) ----
int gml_probe(volatile uint32_t *base, gml_info *info);
int gml_set_addr_hi(volatile uint32_t *base, const gml_info *info, uint32_t addr_hi);
int gml_set_ws_addr(volatile uint32_t *base, const gml_info *info, uint64_t ws_phys,
                    size_t ws_bytes, uint32_t *ws_addr_lo);
// Programs MEM_ATTR (0x038: GML_MEM_ATTR(prot, cache, qos, region)) or MEM_USER (0x03C: AxUSER,
// e.g. RISC-V IOMMU device_id / WorldGuard WGID / SMMU StreamID) while idle.
int gml_set_mem_attr(volatile uint32_t *base, const gml_info *info, uint32_t attr);
int gml_set_mem_user(volatile uint32_t *base, const gml_info *info, uint32_t user);
int gml_run(volatile uint32_t *base, const gml_info *info, const uint8_t *prog, size_t len,
           uint32_t max_polls);
void gml_read_perf(volatile uint32_t *base, gml_perf *perf);

// ---- host-side helpers (no device access) ----
uint32_t gml_kp(uint32_t k);                                  // K padded to a multiple of 8 (D = 1)
uint32_t gml_kp_d(uint32_t k, uint32_t k_depth);              // K padded to a multiple of 8 * k_depth
uint32_t gml_c_ld(uint32_t n, uint32_t port_bytes);           // C row stride: 4n up to whole port words
uint32_t gml_c_ld_int8(uint32_t n, uint32_t port_bytes);      // int8 C row stride: n up to whole port words
size_t gml_packed_a_bytes(uint32_t m, uint32_t k, uint32_t tile);
size_t gml_packed_b_bytes(uint32_t k, uint32_t n, uint32_t tile);
size_t gml_packed_a_bytes_d(uint32_t m, uint32_t k, uint32_t tile, uint32_t k_depth);
size_t gml_packed_b_bytes_d(uint32_t k, uint32_t n, uint32_t tile, uint32_t k_depth);
size_t gml_chained_c_bytes(uint32_t m, uint32_t n, uint32_t tile);
void gml_unpack_chain_c(int8_t *dst, size_t ldc, const uint8_t *src, uint32_t m, uint32_t n, uint32_t tile);
void gml_pack_a(uint8_t *dst, const uint8_t *a, uint32_t m, uint32_t k, size_t lda, uint32_t tile);
void gml_pack_a_d(uint8_t *dst, const uint8_t *a, uint32_t m, uint32_t k, size_t lda,
                  uint32_t tile, uint32_t k_depth);

typedef struct {
    uint32_t h, w, c;                 // input height, width, channels (row stride w * c bytes)
    uint32_t kh, kw;                  // kernel
    uint32_t stride_h, stride_w;
    uint32_t pad_top, pad_left;       // TFLite SAME padding before the input (0 for VALID)
    uint32_t out_h, out_w;
    int8_t pad_value;
} gml_conv;
void gml_pack_a_conv(uint8_t *dst, const int8_t *x, const gml_conv *g, uint32_t tile);
void gml_pack_a_conv_d(uint8_t *dst, const int8_t *x, const gml_conv *g, uint32_t tile, uint32_t k_depth);
void gml_pack_b(uint8_t *dst, const uint8_t *b, uint32_t k, uint32_t n, size_t ldb, uint32_t tile);
void gml_pack_b_d(uint8_t *dst, const uint8_t *b, uint32_t k, uint32_t n, size_t ldb,
                  uint32_t tile, uint32_t k_depth);
size_t gml_packed_b4_bytes(uint32_t k, uint32_t n, uint32_t tile);
void gml_pack_b4(uint8_t *dst, const uint8_t *b, uint32_t k, uint32_t n, size_t ldb, uint32_t tile);
// Packs m x n int32 C (row stride ldc elements) into workspace C (byte row stride c_ld) for OP_LOAD_C.
void gml_pack_c(uint8_t *dst, uint32_t c_ld, const int32_t *c, size_t ldc, uint32_t m, uint32_t n);
size_t gml_gemm_program(uint8_t *out, size_t cap, const gml_gemm *g);
// In-core C += A * B accumulate program (OP_LOAD_C = 0xA inside LOOP_T; needs gml_info.load_c).
size_t gml_gemm_acc_program(uint8_t *out, size_t cap, const gml_gemm *g);
size_t gml_epi_table_bytes(uint32_t n, uint32_t tile);
size_t gml_epi_table_bytes_w(uint32_t n, uint32_t tile, uint32_t port_bytes);
void gml_pack_epi(uint8_t *dst, const gml_requant *rq, uint32_t n, uint32_t tile);
void gml_pack_epi_w(uint8_t *dst, const gml_requant *rq, uint32_t n, uint32_t tile, uint32_t port_bytes);
uint32_t gml_epi_out(int8_t zp_out, int8_t act_min, int8_t act_max);
void gml_fold_input_zp(int32_t *bias_out, const int32_t *bias, const int8_t *b, size_t ldb,
                      uint32_t k, uint32_t n, int32_t zp_in);

// ---- GEMM API: C[m][n] = A[m][k] x B[k][n] (or C += A x B) ----
typedef struct {
    uint32_t a_off, b_off, c_off;        // byte offsets in the workspace (multiples of 64)
    uint32_t c_ld;                       // the core's C row stride in bytes
    uint32_t prog_len;
    uint8_t prog[GML_GEMM_EPI_PROGRAM_BYTES];
    uint32_t epi_off;                    // int8 layer API: the epilogue table's offset
    uint32_t m, n, k;                    // the shape the plan was prepared for
} gml_gemm_plan;

size_t gml_gemm_workspace_bytes(uint32_t m, uint32_t n, uint32_t k, uint32_t tile);
size_t gml_gemm_workspace_bytes_info(uint32_t m, uint32_t n, uint32_t k, const gml_info *info);
int gml_gemm_prepare(gml_gemm_plan *plan, uint8_t *ws, uint32_t ws_addr, const gml_info *info,
                    const uint8_t *a, size_t lda, const uint8_t *b, size_t ldb,
                    uint32_t m, uint32_t n, uint32_t k, int a_signed, int b_signed);
// In-core C += A * B (OP_LOAD_C; needs gml_info.load_c): packs A, B and initial int32 C into ws.
int gml_gemm_prepare_acc(gml_gemm_plan *plan, uint8_t *ws, uint32_t ws_addr, const gml_info *info,
                         const uint8_t *a, size_t lda, const uint8_t *b, size_t ldb,
                         const int32_t *c_init, size_t ldc_init,
                         uint32_t m, uint32_t n, uint32_t k, int a_signed, int b_signed);
void gml_gemm_finish(const gml_gemm_plan *plan, const uint8_t *ws, int32_t *c, size_t ldc,
                    uint32_t m, uint32_t n);
int gml_gemm_run(volatile uint32_t *base, const gml_info *info, uint8_t *ws, uint32_t ws_addr,
            const uint8_t *a, size_t lda, const uint8_t *b, size_t ldb, int32_t *c, size_t ldc,
            uint32_t m, uint32_t n, uint32_t k, int a_signed, int b_signed);
int gml_gemm_run_timeout(volatile uint32_t *base, const gml_info *info, uint8_t *ws, uint32_t ws_addr,
            const uint8_t *a, size_t lda, const uint8_t *b, size_t ldb, int32_t *c, size_t ldc,
            uint32_t m, uint32_t n, uint32_t k, int a_signed, int b_signed, uint32_t max_polls);
int gml_gemm_run_acc(volatile uint32_t *base, const gml_info *info, uint8_t *ws, uint32_t ws_addr,
                     const uint8_t *a, size_t lda, const uint8_t *b, size_t ldb, int32_t *c, size_t ldc,
                     uint32_t m, uint32_t n, uint32_t k, int a_signed, int b_signed);
int gml_gemm_run_acc_timeout(volatile uint32_t *base, const gml_info *info, uint8_t *ws, uint32_t ws_addr,
                             const uint8_t *a, size_t lda, const uint8_t *b, size_t ldb, int32_t *c, size_t ldc,
                             uint32_t m, uint32_t n, uint32_t k, int a_signed, int b_signed, uint32_t max_polls);
// Bounded-SRAM arbitrary-K GEMM: splits K into chunks of at most k_tile, accumulating in-place in
// SRAM via OP_LOAD_C (needs gml_info.load_c when k > k_tile) with zero host readback between chunks.
size_t gml_gemm_ktiled_workspace_bytes(uint32_t m, uint32_t n, uint32_t k_tile, uint32_t tile);
int gml_gemm_run_ktiled(volatile uint32_t *base, const gml_info *info, uint8_t *ws, uint32_t ws_addr,
                        const uint8_t *a, size_t lda, const uint8_t *b, size_t ldb, int32_t *c, size_t ldc,
                        uint32_t m, uint32_t n, uint32_t k, uint32_t k_tile,
                        int a_signed, int b_signed, uint32_t max_polls);
int gml_gemm_prepare_input(const gml_gemm_plan *plan, uint8_t *ws, const gml_info *info,
                           const uint8_t *a, size_t lda, uint32_t m, uint32_t k);
size_t gml_gemm_workspace_bytes_w4(uint32_t m, uint32_t n, uint32_t k, uint32_t tile);
int gml_gemm_prepare_w4(gml_gemm_plan *plan, uint8_t *ws, uint32_t ws_addr, const gml_info *info,
                        const uint8_t *a, size_t lda, const uint8_t *b, size_t ldb,
                        uint32_t m, uint32_t n, uint32_t k, int a_signed, int b_signed);
int gml_gemm_run_w4(volatile uint32_t *base, const gml_info *info, uint8_t *ws, uint32_t ws_addr,
                    const uint8_t *a, size_t lda, const uint8_t *b, size_t ldb, int32_t *c, size_t ldc,
                    uint32_t m, uint32_t n, uint32_t k, int a_signed, int b_signed);
int gml_gemm_run_w4_timeout(volatile uint32_t *base, const gml_info *info, uint8_t *ws, uint32_t ws_addr,
                            const uint8_t *a, size_t lda, const uint8_t *b, size_t ldb, int32_t *c, size_t ldc,
                            uint32_t m, uint32_t n, uint32_t k, int a_signed, int b_signed, uint32_t max_polls);

#if defined(GML_ROCC) && defined(__riscv)
// Direct 1-cycle RoCC status query (funct7 = 1, funct3 = 4 on custom-0): returns gml_top.irq_o.
static inline uint32_t gml_rocc_irq(void) {
    uintptr_t v;
    __asm__ volatile(".insn r 0x0B, 4, 1, %0, x0, x0" : "=r"(v) : : "memory");
    return (uint32_t)v;
}
#endif

// ---- int8 layer API: C[m][n] (int8) = requant(A[m][k] x B[k][n]), A and B int8 ----
size_t gml_layer_workspace_bytes(uint32_t m, uint32_t n, uint32_t k, uint32_t tile);
size_t gml_layer_workspace_bytes_info(uint32_t m, uint32_t n, uint32_t k, const gml_info *info);
int gml_layer_prepare(gml_gemm_plan *plan, uint8_t *ws, uint32_t ws_addr, const gml_info *info,
                     const int8_t *a, size_t lda, const int8_t *b, size_t ldb,
                     uint32_t m, uint32_t n, uint32_t k, const gml_requant *rq);
void gml_layer_finish(const gml_gemm_plan *plan, const uint8_t *ws, int8_t *c, size_t ldc,
                     uint32_t m, uint32_t n);
int gml_layer_prepare_input(const gml_gemm_plan *plan, uint8_t *ws, const gml_info *info,
                           const int8_t *a, size_t lda, uint32_t m, uint32_t k);
int gml_layer_prepare_conv_input(const gml_gemm_plan *plan, uint8_t *ws, const gml_info *info,
                                const int8_t *x, const gml_conv *g);
const int8_t *gml_layer_output(const gml_gemm_plan *plan, const uint8_t *ws);
int gml_layer_run(volatile uint32_t *base, const gml_info *info, uint8_t *ws, uint32_t ws_addr,
                 const int8_t *a, size_t lda, const int8_t *b, size_t ldb, int8_t *c, size_t ldc,
                 uint32_t m, uint32_t n, uint32_t k, const gml_requant *rq, uint32_t max_polls);
// Bounded-SRAM arbitrary-K int8 layer: splits K into chunks of at most k_tile, accumulating int32
// partial sums in-place via OP_LOAD_C and running the hardware MODE[9]/MODE[10] epilogue on the
// final chunk (zero host int32 readback or software requantization).
size_t gml_layer_ktiled_workspace_bytes(uint32_t m, uint32_t n, uint32_t k_tile, uint32_t tile);
size_t gml_layer_ktiled_workspace_bytes_info(uint32_t m, uint32_t n, uint32_t k_tile, const gml_info *info);
int gml_layer_run_ktiled(volatile uint32_t *base, const gml_info *info, uint8_t *ws, uint32_t ws_addr,
                         const int8_t *a, size_t lda, const int8_t *b, size_t ldb, int8_t *c, size_t ldc,
                         uint32_t m, uint32_t n, uint32_t k, uint32_t k_tile,
                         const gml_requant *rq, uint32_t max_polls);
int gml_layer_prepare_w4(gml_gemm_plan *plan, uint8_t *ws, uint32_t ws_addr, const gml_info *info,
                        const int8_t *a, size_t lda, const int8_t *b, size_t ldb,
                        uint32_t m, uint32_t n, uint32_t k, const gml_requant *rq);
int gml_layer_run_w4(volatile uint32_t *base, const gml_info *info, uint8_t *ws, uint32_t ws_addr,
                    const int8_t *a, size_t lda, const int8_t *b, size_t ldb, int8_t *c, size_t ldc,
                    uint32_t m, uint32_t n, uint32_t k, const gml_requant *rq, uint32_t max_polls);
size_t gml_layer_workspace_bytes_chain(uint32_t m, uint32_t n, uint32_t k, uint32_t tile);
int gml_layer_prepare_chain(gml_gemm_plan *plan, uint8_t *ws, uint32_t ws_addr, const gml_info *info,
                           const int8_t *a, size_t lda, const int8_t *b, size_t ldb,
                           uint32_t m, uint32_t n, uint32_t k, const gml_requant *rq);
int gml_layer_prepare_chain_w4(gml_gemm_plan *plan, uint8_t *ws, uint32_t ws_addr, const gml_info *info,
                              const int8_t *a, size_t lda, const int8_t *b, size_t ldb,
                              uint32_t m, uint32_t n, uint32_t k, const gml_requant *rq);
void gml_layer_finish_chain(const gml_gemm_plan *plan, const uint8_t *ws, int8_t *c, size_t ldc,
                           uint32_t m, uint32_t n, uint32_t tile);
int gml_layer_bind_chained_input(gml_gemm_plan *dst_plan, const gml_gemm_plan *src_plan,
                                uint32_t src_ws_addr, const gml_info *info);

// ---- depthwise 2-D convolution on the core via channel-grouped block-diagonal B ----
// Runs TFLite DEPTHWISE_CONV_2D (depth_multiplier = 1, NHWC input x[h][w][c], weights
// w[kh*kw][c] with row stride ldw >= c, folded bias via gml_fold_input_zp(bias_out, bias, w, ldw,
// kh*kw, c, zp_in)) bit-exact on the core + hardware MODE[9] epilogue in groups of T/2 channels
// (using the T x (T/2) x 2*D half-column outer-product shape).
size_t gml_depthwise_workspace_bytes(uint32_t out_h, uint32_t out_w, uint32_t kh, uint32_t kw, uint32_t tile);
size_t gml_depthwise_workspace_bytes_info(uint32_t out_h, uint32_t out_w, uint32_t kh, uint32_t kw,
                                          const gml_info *info);
void gml_pack_a_dw(uint8_t *dst, const int8_t *x, const gml_conv *g, uint32_t c0, uint32_t g_ch,
                   uint32_t tile, uint32_t k_depth);
void gml_pack_b_dw(uint8_t *dst, const int8_t *w, size_t ldw, uint32_t kh_kw, uint32_t c0, uint32_t g_ch,
                   uint32_t tile, uint32_t k_depth);
int gml_depthwise_run(volatile uint32_t *base, const gml_info *info, uint8_t *ws, uint32_t ws_addr,
                      const int8_t *x, const gml_conv *g, const int8_t *w, size_t ldw,
                      int8_t *y, size_t ldy, const gml_requant *rq, uint32_t max_polls);

#ifdef __cplusplus
}
#endif

#endif /* GEMMLET_GML_H */
