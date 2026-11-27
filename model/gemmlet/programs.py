# SPDX-FileCopyrightText: 2026 Harishankar Narayanan
# SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
"""Edge-case and illegal programs, built from the GEMM program (isa.gemm_config + gemm_kernel).
Shared by the model tests (tests/test_errors.py) and the RTL regression (verif/), so both run
the same bytes.

The kernel is  ZERO_C STREAM_A STREAM_B LOOP_T(5) [STREAM_A STREAM_B LOOP_K(1) [VOUTER_MAC] SWAP_C] FENCE.
"""
from . import isa

E = isa.enc


def edge_program(name: str, cfg: bytes) -> bytes:
    """cfg: the 40 bytes of CFG instructions of a GEMM. Returns the program `name`:

    opcode            the kernel with FENCE replaced by an undefined opcode   -> ERR_OPCODE
    reserved_arg      a NOP with a non-zero argument nibble                   -> ERR_OPCODE
    reserved_vouter   a VOUTER_MAC with reserved bit arg[2] set               -> ERR_OPCODE
    reserved_zero_c, reserved_stream_a, reserved_stream_b, reserved_swap_c, reserved_fence
                      the kernel with that instruction's argument nibble = 1 -> ERR_OPCODE
                      (SWAP_C in the first tile's body, FENCE at the end)
    cfg_reg           a CFG to register 10 first                              -> ERR_CFG_REG
    cfg_loop          a CFG inside LOOP_T's body                              -> ERR_CFG_LOOP
    cfg_val_k         a CFG K above the supported range                       -> ERR_CFG_VAL
    cfg_val_m         a CFG M above 65,535 tiles                              -> ERR_CFG_VAL
    cfg_val_mode      a CFG MODE with non-zero reserved bits [31:13]          -> ERR_CFG_VAL
    chain_without_int8 a CFG MODE with MODE[12] set and MODE[2] clear         -> ERR_CFG_VAL
    cfg_val_cld       a CFG C_LD narrower than the row width                  -> ERR_CFG_VAL
    walk_after_stream a CFG MODE that flips MODE[8] after a STREAM_A          -> ERR_CFG_VAL
    walk_before_stream the same flip before any STREAM: legal, C is right (column walk)
    int4_after_stream a CFG MODE that flips MODE[11] after a STREAM_A         -> ERR_CFG_VAL
    loop_depth        three nested LOOP_K                                     -> ERR_LOOP
    loop_zero_body    a LOOP_K with a zero-byte body (arg = 0)                -> ERR_LOOP
    loop_nest_over    an inner LOOP_K whose body extends past outer LOOP_T    -> ERR_LOOP
    second_loop_t     a LOOP_T after the kernel's tile loop                   -> ERR_LOOP
    pc                the kernel without FENCE (runs into the NOP padding)    -> ERR_PC
    pc_skip_loop      a skipped LOOP_K(15) at the end of PROG_BYTES           -> ERR_PC
    operand_leftover  STREAM_A followed by FENCE with no VOUTER_MAC           -> ERR_OPERAND
    operand_starved   VOUTER_MAC followed by FENCE with no STREAM_A/B         -> ERR_OPERAND
    zero_in_drain     ZERO_C right after SWAP_C in every tile: waits for the drain, C is right
    loop_t_in_k       LOOP_T nested in a LOOP_K that runs once, both ending at the same byte: legal
                      when the first tile's LOOP_K count is 1 (a 4x4 tile, K <= 8 at T = 8); C is right
    cfg_after_swap    CFG C_BASE after SWAP_C: waits for queued work, C is right at original C_BASE
    mode_after_swap   CFG MODE (int8 output flipped) and CFG C_LD after the last SWAP_C, during its
                      drain: the drain keeps the configuration it started with, C is right
    explicit_8x8      kernel with explicit 8x8x1 VOUTER_MAC instead of AUTO   -> ok (when tiles are full)
    explicit_8x4      kernel with explicit 8x4x2 VOUTER_MAC                   -> ok (when tiles are 8x4)
    explicit_4x8      kernel with explicit 4x8x2 VOUTER_MAC                   -> ok (when tiles are 4x8)
    explicit_4x4      kernel with explicit 4x4x4 VOUTER_MAC                   -> ok (when tiles are 4x4)
    starve_full       LOOP_K body of an explicit 8x8x1 and a 4x8x2 VOUTER_MAC: the MAC queue fills
                      while its head waits for B, whose stream is done, and A's stream is blocked
                      on a full QA                                            -> ERR_OPERAND
    mixed_shapes      one tile as explicit 8x8x1, 4x4x4, 8x8x1 VOUTER_MACs: at M = N = K = 8 they take
                      the A and B panels exactly (C is not a product); with 4-bit B the 4x4x4 starts on
                      a half-used B word -> ok at 8x8x8, ERR_OPERAND (leftover) when the panels are longer
    """
    kernel = isa.gemm_kernel()
    body = kernel[:-1]                                     # without FENCE
    tile_loop = kernel[4:9]                                # STREAM_A STREAM_B LOOP_K VOUTER SWAP_C

    def explicit_kernel(r: int, c: int) -> bytes:
        return (kernel[:7] + isa.vouter((r, c), 8) + kernel[8:])

    programs = {
        "opcode": cfg + body + E(0xB),
        "reserved_arg": cfg + E(isa.NOP, 1) + kernel,
        "reserved_vouter": cfg + E(isa.ZERO_C) + E(isa.STREAM_A) + E(isa.STREAM_B) + E(isa.VOUTER_MAC, 0x4) + E(isa.FENCE),
        "reserved_zero_c": cfg + E(isa.ZERO_C, 1) + kernel[1:],
        "reserved_load_c": cfg + kernel[1:3] + E(isa.LOOP_T, 6) + E(isa.LOAD_C, 1) + tile_loop + E(isa.FENCE),
        "reserved_stream_a": cfg + kernel[:1] + E(isa.STREAM_A, 1) + kernel[2:],
        "reserved_stream_b": cfg + kernel[:2] + E(isa.STREAM_B, 1) + kernel[3:],
        "reserved_swap_c": cfg + kernel[:8] + E(isa.SWAP_C, 1) + kernel[9:],
        "reserved_fence": cfg + body + E(isa.FENCE, 1),
        "cfg_reg": E(isa.CFG, 10) + (0).to_bytes(4, "little") + cfg + kernel,
        "cfg_loop": cfg + E(isa.ZERO_C) + E(isa.LOOP_T, 5) + isa.cfg(isa.K, 8) + E(isa.FENCE),
        "cfg_val_k": cfg[:20] + isa.cfg(isa.K, 0xFFFF_FFF8) + cfg[25:] + kernel,
        "cfg_val_m": cfg[:25] + isa.cfg(isa.M, 0x10_0000) + cfg[30:] + kernel,
        "cfg_val_mode": cfg[:35] + isa.cfg(isa.MODE, 1 << isa.MODE_RESERVED_SHIFT) + kernel,
        "chain_without_int8": cfg[:35] + isa.cfg(isa.MODE, isa.MODE_CHAIN_C) + kernel,
        "load_c_chain": cfg[:35] + isa.cfg(isa.MODE, isa.mode_out_int8(0) | isa.MODE_CHAIN_C) + isa.gemm_acc_kernel(),
        "load_c_cld_int8": cfg[:15] + isa.cfg(isa.C_LD, 32) + cfg[20:35] + isa.cfg(isa.MODE, isa.mode_out_int8(0)) + isa.gemm_acc_kernel(),
        "cfg_val_cld": cfg[:15] + isa.cfg(isa.C_LD, 16) + cfg[20:] + kernel,
        "walk_after_stream": cfg + E(isa.ZERO_C) + E(isa.STREAM_A)
                             + isa.cfg(isa.MODE, int.from_bytes(cfg[36:40], "little") ^ isa.MODE_WALK_COLS)
                             + E(isa.FENCE),
        "int4_after_stream": cfg + E(isa.ZERO_C) + E(isa.STREAM_A)
                             + isa.cfg(isa.MODE, int.from_bytes(cfg[36:40], "little") ^ isa.MODE_B_INT4)
                             + E(isa.FENCE),
        "walk_before_stream": cfg + isa.cfg(isa.MODE, int.from_bytes(cfg[36:40], "little") ^ isa.MODE_WALK_COLS)
                              + kernel,
        "loop_depth": cfg + E(isa.LOOP_K, 3) + E(isa.LOOP_K, 2) + E(isa.LOOP_K, 1) + E(isa.NOP) + E(isa.FENCE),
        "loop_zero_body": cfg + E(isa.LOOP_K, 0) + E(isa.FENCE),
        "loop_nest_over": cfg + E(isa.LOOP_T, 2) + E(isa.LOOP_K, 3) + E(isa.NOP) * 3 + E(isa.FENCE),
        "second_loop_t": cfg + body + E(isa.LOOP_T, 1) + E(isa.NOP) + E(isa.FENCE),
        "pc": cfg + body,
        "pc_skip_loop": isa.cfg(isa.K, 0) + E(isa.NOP) * 58 + E(isa.LOOP_K, 15),
        "operand_leftover": cfg + E(isa.STREAM_A) + E(isa.FENCE),
        "operand_starved": cfg + E(isa.ZERO_C) + isa.vouter() + E(isa.FENCE),
        "zero_in_drain": cfg + kernel[:3] + E(isa.LOOP_T, 6) + tile_loop + E(isa.ZERO_C) + E(isa.FENCE),
        "cfg_after_swap": cfg + body + isa.cfg(isa.C_BASE, 0x1000) + E(isa.FENCE),
        "mode_after_swap": cfg + body + isa.cfg(isa.MODE, int.from_bytes(cfg[36:40], "little") ^ isa.MODE_OUT_INT8)
                           + isa.cfg(isa.C_LD, 0x1000) + E(isa.FENCE),
        "loop_t_in_k": cfg + E(isa.ZERO_C) + E(isa.LOOP_K, 5) + E(isa.LOOP_T, 4) + E(isa.STREAM_A)
                       + E(isa.STREAM_B) + isa.vouter() + E(isa.SWAP_C) + E(isa.FENCE),
        "explicit_8x8": cfg + explicit_kernel(8, 8),
        "explicit_8x4": cfg + explicit_kernel(8, 4),
        "explicit_4x8": cfg + explicit_kernel(4, 8),
        "explicit_4x4": cfg + explicit_kernel(4, 4),
        "starve_full": cfg + E(isa.ZERO_C) + E(isa.STREAM_A) + E(isa.STREAM_B) + E(isa.LOOP_T, 6)
                       + E(isa.STREAM_A) + E(isa.STREAM_B) + E(isa.LOOP_K, 2) + isa.vouter((8, 8), 8)
                       + isa.vouter((4, 8), 8) + E(isa.SWAP_C) + E(isa.FENCE),
        "mixed_shapes": cfg + E(isa.ZERO_C) + E(isa.STREAM_A) + E(isa.STREAM_B) + isa.vouter((8, 8), 8)
                        + isa.vouter((4, 4), 8) + isa.vouter((8, 8), 8) + E(isa.SWAP_C) + E(isa.FENCE),
    }
    return programs[name]


# Programs that finish without an error but whose C is not A x B (checked against the model only)
NOT_A_PRODUCT = {"mixed_shapes"}

EXPECTED_ERROR = {
    "opcode": isa.ERR_OPCODE,
    "reserved_arg": isa.ERR_OPCODE,
    "reserved_vouter": isa.ERR_OPCODE,
    "reserved_zero_c": isa.ERR_OPCODE,
    "reserved_load_c": isa.ERR_OPCODE,
    "reserved_stream_a": isa.ERR_OPCODE,
    "reserved_stream_b": isa.ERR_OPCODE,
    "reserved_swap_c": isa.ERR_OPCODE,
    "reserved_fence": isa.ERR_OPCODE,
    "cfg_reg": isa.ERR_CFG_REG,
    "cfg_loop": isa.ERR_CFG_LOOP,
    "cfg_val_k": isa.ERR_CFG_VAL,
    "cfg_val_m": isa.ERR_CFG_VAL,
    "cfg_val_mode": isa.ERR_CFG_VAL,
    "chain_without_int8": isa.ERR_CFG_VAL,
    "load_c_chain": isa.ERR_CFG_VAL,
    "load_c_cld_int8": isa.ERR_CFG_VAL,
    "cfg_val_cld": isa.ERR_CFG_VAL,
    "walk_after_stream": isa.ERR_CFG_VAL,
    "int4_after_stream": isa.ERR_CFG_VAL,
    "walk_before_stream": 0,
    "loop_depth": isa.ERR_LOOP,
    "loop_zero_body": isa.ERR_LOOP,
    "loop_nest_over": isa.ERR_LOOP,
    "second_loop_t": isa.ERR_LOOP,
    "pc": isa.ERR_PC,
    "pc_skip_loop": isa.ERR_PC,
    "operand_leftover": isa.ERR_OPERAND,
    "operand_starved": isa.ERR_OPERAND,
    "zero_in_drain": 0,
    "cfg_after_swap": 0,
    "mode_after_swap": 0,
    "loop_t_in_k": 0,
    "explicit_8x8": 0,
    "explicit_8x4": 0,
    "explicit_4x8": 0,
    "explicit_4x4": 0,
    "mixed_shapes": isa.ERR_OPERAND,
    "starve_full": isa.ERR_OPERAND,
}


def fuzz_program(seed: int, layout: dict, prog_bytes: int = 128) -> bytes:
    """A seeded random program for the image `layout` (build_gemm's, with an epilogue table at
    layout["epi_base"]): differential testing of the RTL against the model, valid and illegal.

    The CFG block takes the layout's addresses (so every access stays inside the image), M, N and K
    at most the layout's, any MODE combination (signedness, int8 output and its shift, column walk,
    epilogue, single rounding, 4-bit B, now and then a reserved bit), and registers in random order,
    some left out. The kernel is the reference kernel with 0-3 mutations: a byte replaced, any
    1-byte instruction (explicit shapes, reserved arguments, undefined opcodes) inserted, a byte
    deleted, a CFG MODE inserted mid-kernel, a loop body length changed. Truncated to prog_bytes.
    """
    import random
    rng = random.Random(seed)
    L = layout
    mode = rng.randrange(4)                              # A / B signedness
    epi = rng.random() < 0.35
    if rng.random() < (0.95 if epi else 0.5):           # the epilogue needs int8 output
        mode |= isa.mode_out_int8(rng.randrange(32))
    if rng.random() < 0.35:
        mode |= isa.MODE_WALK_COLS
    if epi:
        mode |= isa.MODE_EPI
    if rng.random() < (0.4 if epi else 0.03):           # single rounding needs the epilogue
        mode |= isa.MODE_ROUND1
    if rng.random() < 0.35:
        mode |= isa.MODE_B_INT4
    if rng.random() < 0.03:
        mode |= 1 << rng.randrange(isa.MODE_RESERVED_SHIFT, 32)
    shrink = lambda v: v if rng.random() < 0.7 else rng.randint(0, v)  # noqa: E731
    k_f, m_f, n_f = shrink(L["k"]), shrink(L["m"]), shrink(L["n"])
    t_f = L.get("tile", 8)
    kd_f = L.get("k_depth", 1)
    if kd_f > 1 and rng.random() > 0.08:                 # keep most K_DEPTH>1 fuzz runs off B_INT4
        mode &= ~isa.MODE_B_INT4
    c_cap = L.get("epi_base", L["c_base"]) - L["c_base"]
    chain_fits = (kd_f == 1) and (-(-m_f // t_f) * t_f * ((n_f + 7) & ~7)) <= c_cap
    if chain_fits and rng.random() < (0.30 if (mode & isa.MODE_OUT_INT8) else 0.04):
        mode |= isa.MODE_CHAIN_C
    regs = {isa.A_BASE: L["a_base"], isa.B_BASE: L["b_base"], isa.C_BASE: L["c_base"],
            isa.C_LD: L["c_ld"], isa.K: k_f, isa.M: m_f, isa.N: n_f,
            isa.MODE: mode, isa.EPI_BASE: L["epi_base"],
            isa.EPI_OUT: isa.epi_out(rng.randint(-20, 20), rng.choice((-128, -100)), rng.choice((127, 90)))}
    order = list(regs)
    rng.shuffle(order)
    cfg = b"".join(isa.cfg(r, regs[r]) for r in order if rng.random() > 0.04)
    one_byte = ([E(op) for op in (isa.NOP, isa.STREAM_A, isa.STREAM_B, isa.ZERO_C, isa.LOAD_C, isa.SWAP_C, isa.FENCE)]
                + [isa.vouter(), isa.vouter((t_f, t_f), t_f), isa.vouter((t_f, t_f // 2), t_f),
                   isa.vouter((t_f // 2, t_f), t_f), isa.vouter((t_f // 2, t_f // 2), t_f)]
                + [E(isa.LOOP_K, rng.randrange(1, 4)), E(isa.LOOP_T, rng.randrange(1, 7))]
                + [E(rng.randrange(0xB, 0x10)), E(isa.NOP, 1), E(isa.LOAD_C, 1), E(isa.VOUTER_MAC, 0x4)])
    flips = (isa.MODE_WALK_COLS, isa.MODE_B_INT4, isa.MODE_EPI, isa.MODE_OUT_INT8) \
        + ((isa.MODE_CHAIN_C,) if chain_fits else ())
    use_acc = not (mode & isa.MODE_CHAIN_C) and (L["c_ld"] >= 4 * n_f) and rng.random() < 0.25
    kernel = bytearray(isa.gemm_acc_kernel() if use_acc else isa.gemm_kernel())
    for _ in range(rng.choice((0, 0, 1, 1, 2, 3))):
        kind = rng.randrange(5)
        pos = rng.randrange(len(kernel))
        if kind == 0:
            kernel[pos] = rng.choice(one_byte)[0]
        elif kind == 1:
            kernel[pos:pos] = rng.choice(one_byte)
        elif kind == 2 and len(kernel) > 1:
            del kernel[pos]
        elif kind == 3:
            flip = rng.choice(flips)
            kernel[pos:pos] = isa.cfg(isa.MODE, mode ^ flip)
        else:
            loops = [i for i, x in enumerate(kernel) if x >> 4 in (isa.LOOP_K, isa.LOOP_T)]
            if loops:
                i = rng.choice(loops)
                kernel[i] = (kernel[i] & 0xF0) | max(0, min(15, (kernel[i] & 0xF) + rng.choice((-1, 1))))
    return bytes(cfg + kernel)[:prog_bytes]
