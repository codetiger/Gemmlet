// SPDX-FileCopyrightText: 2026 Harishankar Narayanan
// SPDX-License-Identifier: Apache-2.0
//
// Bare-metal driver for Gemmlet matrix core (docs/specification.md 5.3, 6.1, 6.2, 6.4).
// Freestanding C99: needs only <stdint.h> and <stddef.h>, no allocation, no libc.
//
// A GEMM C[m][n] (int32) = A[m][k] x B[k][n] (int8 or uint8) takes four steps:
//   1. gml_probe()            read ID, HW_CONFIG and HW_CONFIG2 (tile T, port width W, program
//                            buffer size, build options, features)
//   2. gml_pack_a/b()         pack A and B into the core's panel layout in its SRAM (spec 5.3)
//   3. gml_gemm_program()     build the 50-byte program: 8 CFG + the 10-byte kernel (spec 6.2)
//   4. gml_run()              load the program, START, wait for DONE (polling)
// Set GML_MODE_OUT_INT8 | GML_MODE_OUT_SHIFT(s) to write C as saturating int8 and use
// gml_c_ld_int8(). For an int8 layer with TFLite requantization (MODE[9]) use the int8
// layer API (gml_layer_*) or, low level, GML_MODE_EPI with gml_pack_epi() and gml_epi_out().
// Registers are memory-mapped at `base`; with -DGML_XIF they are reached with the CV-X-IF
// instructions gml.wr / gml.rd (rtl/adapters/gml_xif_regs.sv), and with -DGML_ROCC through
// Rocket's RoCC custom-0 interface (rtl/adapters/gml_rocc_regs.sv), ignoring `base` in both cases.
// C rows are gml_c_ld() bytes apart (padded to whole port words). The addresses given to the
// core are byte offsets in its memory port's address space; A, B and C bases and the C row
// stride must be multiples of W (the core stops with GML_ERR_ALIGN otherwise).
#ifndef GEMMLET_GML_H
#define GEMMLET_GML_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// ---- host memory barriers (override before including gml.h if needed) ----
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

// ---- register map (spec 6.4) ----
#define GML_REG_ID          0x000u
#define GML_REG_HW_CONFIG   0x004u
#define GML_REG_CTRL        0x008u
#define GML_REG_STATUS      0x00Cu
#define GML_REG_IRQ_EN      0x010u
#define GML_REG_IRQ_STATUS  0x014u
#define GML_REG_HW_CONFIG2  0x018u
#define GML_REG_ADDR_HI     0x01Cu
#define GML_REG_PERF_CYCLES 0x020u
#define GML_REG_PERF_INSTRET 0x024u
#define GML_REG_PERF_BEATS  0x028u
#define GML_REG_PERF_READS  0x02Cu
#define GML_REG_PERF_WRITES 0x030u
#define GML_REG_CFG(i)      (0x040u + 4u * (unsigned)(i))
#define GML_REG_PROG        0x100u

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
    GML_ERR_UNSUPPORTED = 22, // the core lacks a feature the call needs (HW_CONFIG2)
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

// Size of the program gml_gemm_program builds: 8 x CFG (5 bytes) + 10-byte kernel, and with
// GML_MODE_EPI 10 x CFG + kernel.
#define GML_GEMM_PROGRAM_BYTES 50u
#define GML_GEMM_EPI_PROGRAM_BYTES 60u
#define GML_EPI_WORDS 5u               // port words per tile column of the epilogue table

typedef struct {
    uint32_t tile;          // T: T x T output tile, T*T MACs per cycle
    uint32_t port_bytes;    // W = 2T: memory port width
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
    uint32_t mac_pipe;      // MAC pipeline stages (1 or 2; same results)
    uint32_t panel_bytes;   // panel buffer size (spec 10.9), 0 = none
    uint32_t round1;        // MODE[10] epilogue single rounding (GML_ROUND_SINGLE)
    uint32_t b_int4;        // MODE[11] 4-bit B (W4A8, GML_MODE_B_INT4)
    uint32_t addr_hi;       // HW_CONFIG[21]: 1 if GML_REG_ADDR_HI extends addresses above 4 GiB
    uint32_t banks;         // accumulator banks: 2 (default) or 1 (HW_CONFIG[22] single-bank MCU build)
    uint32_t chain_c;       // HW_CONFIG[23]: MODE[12] chaining output layout (GML_MODE_CHAIN_C)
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
// m0 / shift are TFLite's per-channel output_multiplier / output_shift (> 0 left); the core clamps
// shift to [-31, 30]. Fold the input zero point into bias with gml_fold_input_zp.
// rounding: GML_ROUND_DOUBLE is TFLite's default MultiplyByQuantizedMultiplier (CMSIS-NN, TFLite
// Micro, TFLite's reference CONV_2D); GML_ROUND_SINGLE is the TFLITE_SINGLE_ROUNDING form (MODE[10],
// gml_info.round1), which LiteRT's reference int8 FULLY_CONNECTED uses. Match the kernel to be
// bit-exact with.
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
//   clean(ptr, len)      called at the end of gml_gemm_prepare on packed A and B
//   invalidate(ptr, len) called at the start of gml_gemm_finish on padded C
typedef void (*gml_cache_op_fn)(const void *ptr, size_t len);
void gml_set_cache_ops(gml_cache_op_fn clean, gml_cache_op_fn invalidate);

// Optional wait callback for interrupt-driven execution (e.g. RISC-V `wfi` or RTOS semaphore):
// when set, gml_run clears stale IRQ_STATUS, enables IRQ_EN (DONE | ERROR | BUS_ERR) before START,
// and calls wait_fn(user) before checking STATUS instead of spin-polling over the bus. Return 0
// when woken to inspect STATUS, or non-zero to abort with GML_ERR_TIMEOUT.
typedef int (*gml_wait_fn)(void *user);
void gml_set_wait_fn(gml_wait_fn wait_fn, void *user);

// ---- device access (base = the register port's address in the host's address space) ----
int gml_probe(volatile uint32_t *base, gml_info *info);
// Programs ADDR_HI (upper 32 physical address bits when gml_info.addr_hi == 1). Returns GML_OK,
// GML_ERR_BUSY if busy/pending, or GML_ERR_UNSUPPORTED if addr_hi != 0 on a 32-bit-only build.
int gml_set_addr_hi(volatile uint32_t *base, const gml_info *info, uint32_t addr_hi);
// Splits a 64-bit physical workspace address `ws_phys` (spanning `ws_bytes`) into ADDR_HI and the
// 32-bit `ws_addr_lo` passed to gml_*_prepare/run; rejects a workspace crossing a 4 GiB boundary.
int gml_set_ws_addr(volatile uint32_t *base, const gml_info *info, uint64_t ws_phys,
                    size_t ws_bytes, uint32_t *ws_addr_lo);
// Loads `prog` (len bytes), starts it and polls STATUS until DONE. max_polls = 0 polls forever.
// Returns GML_OK or a gml_err code: the core's error code first, else GML_ERR_BUS for a bus error.
int gml_run(volatile uint32_t *base, const gml_info *info, const uint8_t *prog, size_t len,
           uint32_t max_polls);
void gml_read_perf(volatile uint32_t *base, gml_perf *perf);

// ---- host-side helpers (no device access) ----
uint32_t gml_kp(uint32_t k);                                  // K padded to a multiple of 8
uint32_t gml_c_ld(uint32_t n, uint32_t port_bytes);           // C row stride: 4n up to whole port words
uint32_t gml_c_ld_int8(uint32_t n, uint32_t port_bytes);      // int8 C row stride: n up to whole port words
size_t gml_packed_a_bytes(uint32_t m, uint32_t k, uint32_t tile);
size_t gml_packed_b_bytes(uint32_t k, uint32_t n, uint32_t tile);
// Chaining output layout (GML_MODE_CHAIN_C, MODE[12]): C covers ceil(m / tile) * tile * gml_kp(n)
// bytes, written directly in the next layer's A-panel order; gml_unpack_chain_c extracts m x n int8 C.
size_t gml_chained_c_bytes(uint32_t m, uint32_t n, uint32_t tile);
void gml_unpack_chain_c(int8_t *dst, size_t ldc, const uint8_t *src, uint32_t m, uint32_t n, uint32_t tile);
// A (m x k, row stride lda bytes) -> column panels, B (k x n, row stride ldb bytes) -> row panels.
// int8 and uint8 pack the same way (bytes); dst must hold gml_packed_*_bytes().
void gml_pack_a(uint8_t *dst, const uint8_t *a, uint32_t m, uint32_t k, size_t lda, uint32_t tile);

// A 2-D convolution's input as the GEMM's A (TFLite CONV_2D, NHWC, one image, no dilation): row
// oy * out_w + ox, column (ky * kw + kx) * c + ci holds x[oy * stride_h + ky - pad_top]
// [ox * stride_w + kx - pad_left][ci], or pad_value (the input zero point) outside the input. The
// weights [cout][kh][kw][c] are then B = w.reshape(cout, kh * kw * c)^T, as for gml_layer_prepare.
typedef struct {
    uint32_t h, w, c;                 // input height, width, channels (row stride w * c bytes)
    uint32_t kh, kw;                  // kernel
    uint32_t stride_h, stride_w;
    uint32_t pad_top, pad_left;       // TFLite SAME padding before the input (0 for VALID)
    uint32_t out_h, out_w;
    int8_t pad_value;
} gml_conv;
// Packs that A (m = out_h * out_w, k = kh * kw * c) straight from x into the panel layout of
// gml_pack_a, without building the im2col matrix: the host writes each A byte once.
void gml_pack_a_conv(uint8_t *dst, const int8_t *x, const gml_conv *g, uint32_t tile);
void gml_pack_b(uint8_t *dst, const uint8_t *b, uint32_t k, uint32_t n, size_t ldb, uint32_t tile);
// 4-bit B (GML_MODE_B_INT4): one value per byte in b (int4 in [-8, 7] or uint4 in [0, 15]; the
// low nibble is used), packed as gml_pack_b's panels with two columns per byte, the even column in
// the low nibble: half the bytes. The B panel stride in the program does not change (the core halves
// it). dst must hold gml_packed_b4_bytes().
size_t gml_packed_b4_bytes(uint32_t k, uint32_t n, uint32_t tile);
void gml_pack_b4(uint8_t *dst, const uint8_t *b, uint32_t k, uint32_t n, size_t ldb, uint32_t tile);
// Writes the GEMM program into out (cap bytes). Returns its size, or 0 if cap is too small.
// With GML_MODE_EPI it also writes CFG 8 (epi_base) and 9 (epi_out): GML_GEMM_EPI_PROGRAM_BYTES.
size_t gml_gemm_program(uint8_t *out, size_t cap, const gml_gemm *g);
// Epilogue: the parameter table for n output columns (per tile column: T x int32 bias,
// T x int32 m0, T x int8 shift, zero-padded to GML_EPI_WORDS port words), and the EPI_OUT word.
size_t gml_epi_table_bytes(uint32_t n, uint32_t tile);
void gml_pack_epi(uint8_t *dst, const gml_requant *rq, uint32_t n, uint32_t tile);
uint32_t gml_epi_out(int8_t zp_out, int8_t act_min, int8_t act_max);
// bias_out[j] = bias[j] - zp_in * sum_k B[k][j] (int32, wrapping): TFLite's input offset folded into
// the bias, since the core multiplies the raw int8 A. bias may be NULL (0); bias_out may alias bias.
void gml_fold_input_zp(int32_t *bias_out, const int32_t *bias, const int8_t *b, size_t ldb,
                      uint32_t k, uint32_t n, int32_t zp_in);


// ---- GEMM API: C[m][n] = A[m][k] x B[k][n] in one call ----
// The workspace is core-visible memory (the core's memory port reaches it at ws_addr, the host at
// ws) holding packed A, packed B and the core's padded C. Size: gml_gemm_workspace_bytes().
typedef struct {
    uint32_t a_off, b_off, c_off;        // byte offsets in the workspace (multiples of 64)
    uint32_t c_ld;                       // the core's C row stride in bytes
    uint32_t prog_len;
    uint8_t prog[GML_GEMM_EPI_PROGRAM_BYTES];
    uint32_t epi_off;                    // int8 layer API: the epilogue table's offset
    uint32_t m, n, k;                    // the shape the plan was prepared for
} gml_gemm_plan;

size_t gml_gemm_workspace_bytes(uint32_t m, uint32_t n, uint32_t k, uint32_t tile);
// Packs A (row stride lda bytes) and B (ldb) into the workspace and builds the program.
// a_signed / b_signed: int8 (1) or uint8 (0). Returns GML_OK or GML_ERR_ARG.
int gml_gemm_prepare(gml_gemm_plan *plan, uint8_t *ws, uint32_t ws_addr, const gml_info *info,
                    const uint8_t *a, size_t lda, const uint8_t *b, size_t ldb,
                    uint32_t m, uint32_t n, uint32_t k, int a_signed, int b_signed);
// Copies C from the workspace to c (row stride ldc int32 elements).
void gml_gemm_finish(const gml_gemm_plan *plan, const uint8_t *ws, int32_t *c, size_t ldc,
                    uint32_t m, uint32_t n);
// gml_gemm_run: prepare + gml_run + finish. Returns GML_OK or a gml_err code.
// gml_gemm_run_timeout: the same, with gml_run's max_polls (0 = poll forever).
int gml_gemm_run(volatile uint32_t *base, const gml_info *info, uint8_t *ws, uint32_t ws_addr,
            const uint8_t *a, size_t lda, const uint8_t *b, size_t ldb, int32_t *c, size_t ldc,
            uint32_t m, uint32_t n, uint32_t k, int a_signed, int b_signed);
int gml_gemm_run_timeout(volatile uint32_t *base, const gml_info *info, uint8_t *ws, uint32_t ws_addr,
            const uint8_t *a, size_t lda, const uint8_t *b, size_t ldb, int32_t *c, size_t ldc,
            uint32_t m, uint32_t n, uint32_t k, int a_signed, int b_signed, uint32_t max_polls);
// Weight-reuse helper for int32 / W4A8 GEMM plans: repacks only A for a prepared plan on `ws`.
int gml_gemm_prepare_input(const gml_gemm_plan *plan, uint8_t *ws, const gml_info *info,
                           const uint8_t *a, size_t lda, uint32_t m, uint32_t k);
// W4A8 int32-output GEMM (GML_MODE_B_INT4): 8-bit A (int8 if a_signed, else uint8) x 4-bit B (one
// value per byte of b: int4 in [-8, 7] if b_signed, else uint4 in [0, 15]; GML_ERR_ARG outside),
// packed two columns per byte (gml_pack_b4) into half-size B panels and accumulated to int32 C.
// Needs gml_info.b_int4 (else GML_ERR_UNSUPPORTED); gml_gemm_finish unpacks C as for int8 GEMM.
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
// Needs a core with the epilogue (gml_info.epilogue, and gml_info.round1 for GML_ROUND_SINGLE, else
// GML_ERR_UNSUPPORTED) and a program buffer
// of at least GML_GEMM_EPI_PROGRAM_BYTES. The workspace holds packed A, packed B, int8 C and the
// epilogue table. The tile walk is by columns (each column's parameters read once) when the core
// has it and A has more than one tile row; otherwise by rows (a GEMV keeps reusing its A panel).
size_t gml_layer_workspace_bytes(uint32_t m, uint32_t n, uint32_t k, uint32_t tile);
int gml_layer_prepare(gml_gemm_plan *plan, uint8_t *ws, uint32_t ws_addr, const gml_info *info,
                     const int8_t *a, size_t lda, const int8_t *b, size_t ldb,
                     uint32_t m, uint32_t n, uint32_t k, const gml_requant *rq);
// Copies the int8 C from the workspace to c (row stride ldc bytes).
void gml_layer_finish(const gml_gemm_plan *plan, const uint8_t *ws, int8_t *c, size_t ldc,
                     uint32_t m, uint32_t n);
// Per-inference input for a layer whose weights are already in the workspace: packs only A (row
// stride lda bytes) for a plan from gml_layer_prepare or gml_layer_prepare_w4 on the same workspace,
// and leaves packed B, the epilogue table and the program as they are, so a network packs its weights
// once per model. m and k must be the plan's (GML_ERR_ARG otherwise). Then gml_run with plan->prog.
int gml_layer_prepare_input(const gml_gemm_plan *plan, uint8_t *ws, const gml_info *info,
                           const int8_t *a, size_t lda, uint32_t m, uint32_t k);
// The same for a convolution layer: packs A straight from the NHWC input (gml_pack_a_conv) for a
// plan with m = out_h * out_w and k = kh * kw * c (GML_ERR_ARG otherwise).
int gml_layer_prepare_conv_input(const gml_gemm_plan *plan, uint8_t *ws, const gml_info *info,
                                const int8_t *x, const gml_conv *g);
// The int8 C in place in the workspace after gml_run, row stride plan->c_ld bytes, without copying
// it (the read barrier and the cache invalidate hook as gml_layer_finish). The next layer can read it
// as its A with lda = plan->c_ld, as long as this workspace is not prepared again before that.
const int8_t *gml_layer_output(const gml_gemm_plan *plan, const uint8_t *ws);
// prepare + gml_run (max_polls, 0 = poll forever) + finish.
int gml_layer_run(volatile uint32_t *base, const gml_info *info, uint8_t *ws, uint32_t ws_addr,
                 const int8_t *a, size_t lda, const int8_t *b, size_t ldb, int8_t *c, size_t ldc,
                 uint32_t m, uint32_t n, uint32_t k, const gml_requant *rq, uint32_t max_polls);
// W4A8: the same with int4 weights, one value in [-8, 7] per byte of b (GML_ERR_ARG outside),
// packed two per byte (gml_pack_b4) and run with GML_MODE_B_INT4. Needs gml_info.b_int4, else
// GML_ERR_UNSUPPORTED. gml_layer_finish and gml_layer_workspace_bytes (an upper bound here) are those
// of the int8 call.
int gml_layer_prepare_w4(gml_gemm_plan *plan, uint8_t *ws, uint32_t ws_addr, const gml_info *info,
                        const int8_t *a, size_t lda, const int8_t *b, size_t ldb,
                        uint32_t m, uint32_t n, uint32_t k, const gml_requant *rq);
int gml_layer_run_w4(volatile uint32_t *base, const gml_info *info, uint8_t *ws, uint32_t ws_addr,
                    const int8_t *a, size_t lda, const int8_t *b, size_t ldb, int8_t *c, size_t ldc,
                    uint32_t m, uint32_t n, uint32_t k, const gml_requant *rq, uint32_t max_polls);
// Chained int8 layers (GML_MODE_CHAIN_C, MODE[12]; needs gml_info.chain_c): writes C directly in
// the next layer's A-panel layout (halving full-height or quartering half-height write transactions
// and skipping host gml_pack_a). gml_layer_bind_chained_input repoints dst_plan's A_BASE to
// src_ws_addr + src_plan->c_off (src m == dst m, src n == dst k) so dst runs directly on src's output.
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

#ifdef __cplusplus
}
#endif

#endif /* GEMMLET_GML_H */
