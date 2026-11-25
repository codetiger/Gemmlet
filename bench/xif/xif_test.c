// SPDX-FileCopyrightText: 2026 Harishankar Narayanan
// SPDX-License-Identifier: Apache-2.0
//
// Bare-metal RV32IM firmware for OpenHW CV32E40X + Gemmlet CV-X-IF + OBI co-simulation (bench/xif/).
// Compiles freestanding with -DGML_XIF (zero libc / zero libgcc) and exercises:
//   1. gml_probe capability discovery over custom-0 gml.rd
//   2. Load-use register hazard forwarding into gml.wr / gml.rd
//   3. Taken-branch shadow speculative gml.wr squash
//   4. Rejected custom-1 instruction -> XIF commit_kill + RISC-V illegal-instruction trap (mcause=2)
//   5. Asynchronous interrupt kill in EX (commit_kill=1 on an accepted gml.wr; register untouched)
//   6. gml_set_wait_fn with RISC-V wfi sleep (core_sleep_o=1) + Gemmlet MEIP irq_o wakeup on
//      a 32x32x32 int8 GEMM and two TFLite-requantized int8 layers (double & single rounding).

#include <stddef.h>
#include <stdint.h>

// Freestanding memory primitives required by compiler / driver (no libc)
void *memcpy(void *dst, const void *src, size_t n) {
    uint8_t *d = (uint8_t *)dst;
    const uint8_t *s = (const uint8_t *)src;
    for (size_t i = 0; i < n; i++) d[i] = s[i];
    return dst;
}

void *memset(void *dst, int c, size_t n) {
    uint8_t *d = (uint8_t *)dst;
    for (size_t i = 0; i < n; i++) d[i] = (uint8_t)c;
    return dst;
}

#define GML_XIF 1
#include "../../sw/gml.c"
#include "xif_ref.h"

#define MMIO_PUTC         (*(volatile uint32_t *)0x10000000u)
#define MMIO_EXIT         (*(volatile uint32_t *)0x10000004u)
#define MMIO_XIF_ACC      (*(volatile uint32_t *)0x10000008u)
#define MMIO_XIF_REJ      (*(volatile uint32_t *)0x1000000Cu)
#define MMIO_XIF_COM      (*(volatile uint32_t *)0x10000010u)
#define MMIO_XIF_KILL     (*(volatile uint32_t *)0x10000014u)
#define MMIO_SLEEP_SEEN   (*(volatile uint32_t *)0x10000018u)
#define MMIO_TIMER_IRQ    (*(volatile uint32_t *)0x1000001Cu)
#define MMIO_XIF_ACC_KILL (*(volatile uint32_t *)0x10000020u)

static void putc_raw(char c) { MMIO_PUTC = (uint32_t)(uint8_t)c; }

static void puts_raw(const char *s) {
    while (*s) putc_raw(*s++);
}

static void put_u32(uint32_t v) {
    char buf[12];
    int i = 0;
    if (v == 0) {
        putc_raw('0');
        return;
    }
    while (v > 0) {
        buf[i++] = (char)('0' + (v % 10u));
        v /= 10u;
    }
    while (i > 0) putc_raw(buf[--i]);
}

static void put_hex32(uint32_t v) {
    puts_raw("0x");
    for (int s = 28; s >= 0; s -= 4) {
        uint32_t nib = (v >> s) & 0xFu;
        putc_raw((char)(nib < 10u ? ('0' + nib) : ('a' + nib - 10u)));
    }
}

static volatile uint32_t g_illegal_traps = 0;
static volatile uint32_t g_gml_irqs      = 0;
static volatile uint32_t g_timer_irqs    = 0;

void c_trap_handler(void) {
    uint32_t mcause, mepc;
    __asm__ volatile("csrr %0, mcause" : "=r"(mcause));
    __asm__ volatile("csrr %0, mepc" : "=r"(mepc));

    if (mcause == 2u) {
        // Illegal instruction (rejected custom-1 XIF offload)
        g_illegal_traps++;
        mepc += 4u;
        __asm__ volatile("csrw mepc, %0" : : "r"(mepc));
    } else if (mcause == 0x8000000Bu) {
        // MEIP: Gemmlet irq_o woke the CPU from wfi; mask MEIE so gml_run can clear IRQ_STATUS
        g_gml_irqs++;
        uint32_t mask = (1u << 11);
        __asm__ volatile("csrc mie, %0" : : "r"(mask));
    } else if (mcause == 0x80000007u) {
        // MTIP: countdown timer fired during pipeline EX-kill test (mepc may point to WB instruction
        // right ahead of EX's killed gml.wr, so scan mepc .. mepc+8 and skip past gml.wr)
        MMIO_TIMER_IRQ = 0u;
        g_timer_irqs++;
        for (uint32_t off = 0u; off <= 8u; off += 4u) {
            uint32_t insn = *(const uint32_t *)(mepc + off);
            if ((insn & 0x7Fu) == 0x0Bu) {
                mepc = mepc + off + 4u;
                __asm__ volatile("csrw mepc, %0" : : "r"(mepc));
                break;
            }
        }
    } else {
        puts_raw("gml-xif: unexpected trap mcause=");
        put_hex32(mcause);
        puts_raw(" mepc=");
        put_hex32(mepc);
        putc_raw('\n');
        MMIO_EXIT = 99u;
        for (;;) {}
    }
}

static int wfi_wait_fn(void *user) {
    (void)user;
    uint32_t meie = (1u << 11);
    uint32_t mie_bit = (1u << 3);
    // RISC-V race-free WFI idiom: keep mstatus.MIE=0 while mie.MEIE=1 across check + wfi so an
    // early IRQ cannot fire the ISR and mask MEIE before wfi executes; then pulse MIE to take ISR.
    __asm__ volatile("csrc mstatus, %0" : : "r"(mie_bit));
    __asm__ volatile("csrs mie, %0" : : "r"(meie));
    if ((gml_rd(GML_REG_STATUS) & GML_STATUS_DONE) == 0u) {
        __asm__ volatile("wfi");
    }
    __asm__ volatile("csrs mstatus, %0\n\tnop\n\tnop\n\tcsrc mstatus, %0" : : "r"(mie_bit));
    __asm__ volatile("csrc mie, %0" : : "r"(meie));
    return 0;
}

static uint8_t  ws[32768] __attribute__((aligned(64)));
static int32_t  c_out[G_M * G_N];
static int8_t   l0_out[L0_M * L0_N];
static int8_t   l1_out[L1_M * L1_N];

int main(void) {
    puts_raw("gml-xif: booting OpenHW CV32E40X + gml_top_xif + gml_obi_mem\n");

    // 1. Probe Gemmlet via custom-0 gml.rd
    gml_info info;
    if (gml_probe(0, &info) != GML_OK) {
        puts_raw("gml-xif: FAIL probe\n");
        return 1;
    }
    puts_raw("gml-xif: T=");
    put_u32(info.tile);
    puts_raw(" W=");
    put_u32(info.port_bytes);
    puts_raw(" epi=");
    put_u32(info.epilogue);
    puts_raw(" lanes=");
    put_u32(info.epi_lanes);
    puts_raw(" wr_ack=");
    put_u32(info.wr_ack);
    putc_raw('\n');
    if (info.tile != 8u || !info.epilogue || info.epi_lanes != 2u || !info.wr_ack || !info.round1) {
        puts_raw("gml-xif: FAIL unexpected HW_CONFIG\n");
        return 2;
    }

    // 2. Load-use forwarding into gml.wr / gml.rd
    volatile uint32_t mem_off = GML_REG_IRQ_EN;
    volatile uint32_t mem_val = 0x5u;
    uint32_t r_back;
    __asm__ volatile(
        "lw t0, %1\n\t"
        "lw t1, %2\n\t"
        ".insn r 0x0b, 0, 0, x0, t0, t1\n\t"
        ".insn r 0x0b, 1, 0, %0, t0, x0\n\t"
        : "=r"(r_back)
        : "m"(mem_off), "m"(mem_val)
        : "t0", "t1", "memory");
    gml_wr(GML_REG_IRQ_EN, 0u);
    if (r_back != 0x5u) {
        puts_raw("gml-xif: FAIL load-use forwarding\n");
        return 3;
    }

    // 3. Taken-branch shadow speculative gml.wr (must be squashed in ID)
    __asm__ volatile(
        "li t0, %0\n\t"
        "li t1, 1\n\t"
        "beq x0, x0, 1f\n\t"
        ".insn r 0x0b, 0, 0, x0, t0, t1\n\t"
        "1:\n\t"
        :
        : "i"(GML_REG_CTRL)
        : "t0", "t1", "memory");
    if ((gml_rd(GML_REG_STATUS) & (GML_STATUS_BUSY | GML_STATUS_DONE)) != 0u) {
        puts_raw("gml-xif: FAIL branch-shadow squash\n");
        return 4;
    }

    // 4. Foreign custom-1 instruction rejected on XIF -> commit_kill=1 + illegal-instruction trap
    uint32_t rej0  = MMIO_XIF_REJ;
    uint32_t kill0 = MMIO_XIF_KILL;
    __asm__ volatile(".insn r 0x2b, 0, 0, x0, x0, x0" : : : "memory");
    if (g_illegal_traps != 1u || MMIO_XIF_REJ <= rej0 || MMIO_XIF_KILL <= kill0) {
        puts_raw("gml-xif: FAIL custom-1 rejection trap\n");
        return 5;
    }
    puts_raw("gml-xif: steps 2-4 ok\n");

    // 5. Pipeline EX-stage commit_kill=1 on an ACCEPTED gml.wr via precise timer interrupt
    uint32_t mtie = (1u << 7);
    uint32_t mie_bit = (1u << 3);
    for (uint32_t d = 1u; d <= 6u; d++) {
        gml_wr(GML_REG_IRQ_EN, 0u);
        __asm__ volatile("csrs mie, %0" : : "r"(mtie));
        __asm__ volatile(
            "li t0, %0\n\t"
            "li t1, 7\n\t"
            "li t2, 0x1000001c\n\t"
            "sw %1, 0(t2)\n\t"
            "csrsi mstatus, 8\n\t"
            "nop\n\t"
            "nop\n\t"
            ".insn r 0x0b, 0, 0, x0, t0, t1\n\t"
            "csrci mstatus, 8\n\t"
            :
            : "i"(GML_REG_IRQ_EN), "r"(d)
            : "t0", "t1", "t2", "memory");
        __asm__ volatile("csrc mstatus, %0" : : "r"(mie_bit));
        __asm__ volatile("csrc mie, %0" : : "r"(mtie));
        MMIO_TIMER_IRQ = 0u;
        if (MMIO_XIF_ACC_KILL > 0u) {
            // Once an accepted gml.wr was killed in EX and skipped by c_trap_handler, IRQ_EN must still be 0!
            if (gml_rd(GML_REG_IRQ_EN) != 0u) {
                puts_raw("gml-xif: FAIL killed gml.wr mutated IRQ_EN\n");
                return 6;
            }
            break;
        }
    }
    gml_wr(GML_REG_IRQ_EN, 0u);
    if (MMIO_XIF_ACC_KILL == 0u) {
        puts_raw("gml-xif: FAIL did not trigger EX commit_kill on accepted gml.wr\n");
        return 7;
    }
    puts_raw("gml-xif: step 5 (EX commit_kill) ok\n");

    // 6a. First verify polling GEMM over gml_top_xif + gml_obi_mem, then test wfi IRQ wakeup
    int rc = gml_gemm_run(0, &info, ws, (uint32_t)(uintptr_t)ws,
                          g_gemm_a, G_K, g_gemm_b, G_N,
                          c_out, G_N, G_M, G_N, G_K, 1, 1);
    puts_raw("gml-xif: poll GEMM rc=");
    put_u32((uint32_t)rc);
    putc_raw('\n');
    gml_set_wait_fn(wfi_wait_fn, 0);
    MMIO_SLEEP_SEEN = 0u;
    rc = gml_gemm_run(0, &info, ws, (uint32_t)(uintptr_t)ws,
                      g_gemm_a, G_K, g_gemm_b, G_N,
                      c_out, G_N, G_M, G_N, G_K, 1, 1);
    gml_perf perf;
    gml_read_perf(0, &perf);
    if (rc != GML_OK || MMIO_SLEEP_SEEN == 0u || g_gml_irqs == 0u) {
        puts_raw("gml-xif: FAIL GEMM run or wfi sleep/wakeup\n");
        return 8;
    }
    for (uint32_t i = 0; i < G_M * G_N; i++) {
        if (c_out[i] != g_gemm_ref[i]) {
            puts_raw("gml-xif: FAIL GEMM mismatch at ");
            put_u32(i);
            putc_raw('\n');
            return 9;
        }
    }
    puts_raw("gml-xif: GEMM 32x32x32 ok, core_cycles=");
    put_u32(perf.cycles);
    puts_raw(" beats=");
    put_u32(perf.beats);
    putc_raw('\n');

    // 7. Run two TFLite-requantized int8 layers (double rounding + single rounding MODE[10])
    gml_requant rq0 = {l0_bias, l0_mul, l0_shift, L0_ZP, L0_MIN, L0_MAX, GML_ROUND_DOUBLE};
    gml_gemm_plan plan;
    rc = gml_layer_prepare(&plan, ws, (uint32_t)(uintptr_t)ws, &info,
                           l0_a, L0_K, l0_b, L0_N, L0_M, L0_N, L0_K, &rq0);
    if (rc == GML_OK) rc = gml_run(0, &info, plan.prog, plan.prog_len, 0);
    if (rc == GML_OK) gml_layer_finish(&plan, ws, l0_out, L0_N, L0_M, L0_N);
    if (rc != GML_OK) {
        puts_raw("gml-xif: FAIL layer0 run\n");
        return 10;
    }
    for (uint32_t i = 0; i < L0_M * L0_N; i++) {
        if (l0_out[i] != l0_gold[i]) {
            puts_raw("gml-xif: FAIL layer0 double-rounding mismatch\n");
            return 11;
        }
    }

    gml_requant rq1 = {l1_bias, l1_mul, l1_shift, L1_ZP, L1_MIN, L1_MAX, GML_ROUND_SINGLE};
    rc = gml_layer_prepare(&plan, ws, (uint32_t)(uintptr_t)ws, &info,
                           l1_a, L1_K, l1_b, L1_N, L1_M, L1_N, L1_K, &rq1);
    if (rc == GML_OK) rc = gml_run(0, &info, plan.prog, plan.prog_len, 0);
    if (rc == GML_OK) gml_layer_finish(&plan, ws, l1_out, L1_N, L1_M, L1_N);
    if (rc != GML_OK) {
        puts_raw("gml-xif: FAIL layer1 run\n");
        return 12;
    }
    for (uint32_t i = 0; i < L1_M * L1_N; i++) {
        if (l1_out[i] != l1_gold[i]) {
            puts_raw("gml-xif: FAIL layer1 single-rounding mismatch\n");
            return 13;
        }
    }

    puts_raw("gml-xif: xif_accepted=");
    put_u32(MMIO_XIF_ACC);
    puts_raw(" rejected=");
    put_u32(MMIO_XIF_REJ);
    puts_raw(" committed=");
    put_u32(MMIO_XIF_COM);
    puts_raw(" killed=");
    put_u32(MMIO_XIF_KILL);
    puts_raw(" acc_killed=");
    put_u32(MMIO_XIF_ACC_KILL);
    puts_raw(" irqs=");
    put_u32(g_gml_irqs);
    putc_raw('\n');
    puts_raw("gml-xif: PASS\n");
    return 0;
}

__attribute__((section(".text.init"), naked)) void _start(void) {
    __asm__ volatile(
        "li sp, 0x00040000\n\t"
        "li t0, 0x00000100\n\t"
        "csrw mtvec, t0\n\t"
        "call main\n\t"
        "li t0, 0x10000004\n\t"
        "sw a0, 0(t0)\n\t"
        "1: j 1b\n\t");
}

__attribute__((section(".text.trap"), naked)) void _trap_entry(void) {
    __asm__ volatile(
        "addi sp, sp, -64\n\t"
        "sw ra,  0(sp)\n\t"
        "sw t0,  4(sp)\n\t"
        "sw t1,  8(sp)\n\t"
        "sw t2, 12(sp)\n\t"
        "sw t3, 16(sp)\n\t"
        "sw t4, 20(sp)\n\t"
        "sw t5, 24(sp)\n\t"
        "sw t6, 28(sp)\n\t"
        "sw a0, 32(sp)\n\t"
        "sw a1, 36(sp)\n\t"
        "sw a2, 40(sp)\n\t"
        "sw a3, 44(sp)\n\t"
        "sw a4, 48(sp)\n\t"
        "sw a5, 52(sp)\n\t"
        "sw a6, 56(sp)\n\t"
        "sw a7, 60(sp)\n\t"
        "call c_trap_handler\n\t"
        "lw ra,  0(sp)\n\t"
        "lw t0,  4(sp)\n\t"
        "lw t1,  8(sp)\n\t"
        "lw t2, 12(sp)\n\t"
        "lw t3, 16(sp)\n\t"
        "lw t4, 20(sp)\n\t"
        "lw t5, 24(sp)\n\t"
        "lw t6, 28(sp)\n\t"
        "lw a0, 32(sp)\n\t"
        "lw a1, 36(sp)\n\t"
        "lw a2, 40(sp)\n\t"
        "lw a3, 44(sp)\n\t"
        "lw a4, 48(sp)\n\t"
        "lw a5, 52(sp)\n\t"
        "lw a6, 56(sp)\n\t"
        "lw a7, 60(sp)\n\t"
        "addi sp, sp, 64\n\t"
        "mret\n\t");
}
