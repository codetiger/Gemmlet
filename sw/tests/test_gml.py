# SPDX-FileCopyrightText: 2026 Harishankar Narayanan
# SPDX-License-Identifier: Apache-2.0
"""Checks the C driver (sw/gml.c) against the cycle model's host side, byte for byte:
program (isa.gemm_config + gemm_kernel), packing (packing.pack_a / pack_b), C row stride
(core.build_gemm), the epilogue table (core.epi_table), and the register sequence of gml_probe /
gml_run on a fake register file; the GEMM and int8 layer APIs run end to end on the cycle model.

    python3 -m pytest sw -q
"""
import ctypes
import itertools
import shutil
import subprocess
import sys
from pathlib import Path

import numpy as np
import pytest

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "model"))
from gemmlet import isa, requant  # noqa: E402
from gemmlet.core import Params, GemmletCore, build_gemm, epi_table, reference  # noqa: E402
from gemmlet.packing import kp, pack_a, pack_b, pack_b4  # noqa: E402

CC = shutil.which("cc") or shutil.which("gcc") or shutil.which("clang")
FLAGS = ["-std=c99", "-O2", "-Wall", "-Wextra", "-Werror", "-pedantic"]


class Gemm(ctypes.Structure):
    _fields_ = [(f, ctypes.c_uint32) for f in ("m", "n", "k", "a_base", "b_base", "c_base", "c_ld", "mode",
                                                "epi_base", "epi_out")]


class Info(ctypes.Structure):
    _fields_ = [(f, ctypes.c_uint32) for f in
                ("tile", "port_bytes", "fifo_depth", "macq_depth", "shared_port", "prog_bytes",
                 "walk_cols", "epilogue", "epi_lanes", "perf", "wr_ack", "wr_out_max", "acc_csa",
                 "mac_pipe", "panel_bytes", "round1", "b_int4", "addr_hi", "banks", "chain_c")]


class Requant(ctypes.Structure):
    _fields_ = [("bias", ctypes.POINTER(ctypes.c_int32)), ("m0", ctypes.POINTER(ctypes.c_int32)),
                ("shift", ctypes.POINTER(ctypes.c_int32)), ("zp_out", ctypes.c_int8),
                ("act_min", ctypes.c_int8), ("act_max", ctypes.c_int8), ("rounding", ctypes.c_uint8)]


class Plan(ctypes.Structure):
    _fields_ = [("a_off", ctypes.c_uint32), ("b_off", ctypes.c_uint32), ("c_off", ctypes.c_uint32),
                ("c_ld", ctypes.c_uint32), ("prog_len", ctypes.c_uint32), ("prog", ctypes.c_uint8 * 60),
                ("epi_off", ctypes.c_uint32), ("m", ctypes.c_uint32), ("n", ctypes.c_uint32), ("k", ctypes.c_uint32)]


@pytest.fixture(scope="module")
def lib(tmp_path_factory):
    if CC is None:
        pytest.skip("no C compiler")
    out = tmp_path_factory.mktemp("gml") / "libgml.so"
    subprocess.run([CC, *FLAGS, "-shared", "-fPIC", "-o", str(out), str(ROOT / "sw" / "gml.c")], check=True)
    so = ctypes.CDLL(str(out))
    u8p = ctypes.POINTER(ctypes.c_uint8)
    so.gml_gemm_program.restype = ctypes.c_size_t
    so.gml_gemm_program.argtypes = [u8p, ctypes.c_size_t, ctypes.POINTER(Gemm)]
    so.gml_packed_a_bytes.restype = so.gml_packed_b_bytes.restype = so.gml_packed_b4_bytes.restype = ctypes.c_size_t
    so.gml_packed_a_bytes.argtypes = so.gml_packed_b_bytes.argtypes = so.gml_packed_b4_bytes.argtypes = [ctypes.c_uint32] * 3
    so.gml_pack_a.argtypes = so.gml_pack_b.argtypes = so.gml_pack_b4.argtypes = [u8p, u8p, ctypes.c_uint32, ctypes.c_uint32,
                                                                              ctypes.c_size_t, ctypes.c_uint32]
    so.gml_kp.argtypes = [ctypes.c_uint32]
    so.gml_c_ld.argtypes = so.gml_c_ld_int8.argtypes = [ctypes.c_uint32, ctypes.c_uint32]
    so.gml_kp.restype = so.gml_c_ld.restype = so.gml_c_ld_int8.restype = ctypes.c_uint32
    so.gml_probe.argtypes = [ctypes.POINTER(ctypes.c_uint32), ctypes.POINTER(Info)]
    so.gml_run.argtypes = [ctypes.POINTER(ctypes.c_uint32), ctypes.POINTER(Info), u8p, ctypes.c_size_t,
                          ctypes.c_uint32]
    so.gml_epi_out.argtypes = [ctypes.c_int8] * 3
    so.gml_epi_out.restype = ctypes.c_uint32
    so.gml_epi_table_bytes.argtypes = [ctypes.c_uint32] * 2
    so.gml_epi_table_bytes.restype = so.gml_layer_workspace_bytes.restype = ctypes.c_size_t
    so.gml_pack_epi.argtypes = [u8p, ctypes.POINTER(Requant), ctypes.c_uint32, ctypes.c_uint32]
    i32p = ctypes.POINTER(ctypes.c_int32)
    so.gml_fold_input_zp.argtypes = [i32p, i32p, u8p, ctypes.c_size_t, ctypes.c_uint32, ctypes.c_uint32,
                                    ctypes.c_int32]
    so.gml_layer_workspace_bytes.argtypes = [ctypes.c_uint32] * 4
    so.gml_layer_prepare.argtypes = [ctypes.POINTER(Plan), u8p, ctypes.c_uint32, ctypes.POINTER(Info), u8p,
                                    ctypes.c_size_t, u8p, ctypes.c_size_t] + [ctypes.c_uint32] * 3 \
        + [ctypes.POINTER(Requant)]
    so.gml_layer_prepare_w4.argtypes = so.gml_layer_prepare.argtypes
    so.gml_layer_finish.argtypes = [ctypes.POINTER(Plan), u8p, u8p, ctypes.c_size_t, ctypes.c_uint32,
                                   ctypes.c_uint32]
    so.gml_layer_prepare_input.argtypes = [ctypes.POINTER(Plan), u8p, ctypes.POINTER(Info), u8p, ctypes.c_size_t,
                                          ctypes.c_uint32, ctypes.c_uint32]
    so.gml_layer_output.argtypes = [ctypes.POINTER(Plan), u8p]
    so.gml_layer_output.restype = ctypes.c_void_p
    return so


def ptr(x: np.ndarray):
    return x.ctypes.data_as(ctypes.POINTER(ctypes.c_uint8))


def test_freestanding_compile(tmp_path):
    if CC is None:
        pytest.skip("no C compiler")
    subprocess.run([CC, *FLAGS, "-ffreestanding", "-c", "-o", str(tmp_path / "gml.o"), str(ROOT / "sw" / "gml.c")],
                   check=True)


SHAPES = [(1, 1, 1), (3, 5, 7), (8, 8, 8), (9, 17, 33), (64, 64, 64), (20, 24, 27), (2304, 16, 8), (5, 40, 1)]


@pytest.mark.parametrize("tile", [4, 8, 16, 32])
def test_program_and_layout(lib, tile):
    for (m, n, k), a_s, b_s in itertools.product(SHAPES, (True, False), (True, False)):
        a = np.zeros((m, k), np.int8 if a_s else np.uint8)
        b = np.zeros((k, n), np.int8 if b_s else np.uint8)
        _, prog, L = build_gemm(a, b, Params(tile=tile))
        assert lib.gml_c_ld(n, 2 * tile) == L["c_ld"]
        _, prog8, L8 = build_gemm(a, b, Params(tile=tile, out_bytes=1, out_shift=6))
        assert lib.gml_c_ld_int8(n, 2 * tile) == L8["c_ld"]
        g8 = Gemm(m, n, k, L8["a_base"], L8["b_base"], L8["c_base"], L8["c_ld"], L8["mode"])
        out8 = np.zeros(64, np.uint8)
        size8 = lib.gml_gemm_program(ptr(out8), 64, ctypes.byref(g8))
        assert bytes(out8[:size8]) == prog8
        g = Gemm(m, n, k, L["a_base"], L["b_base"], L["c_base"], L["c_ld"], L["mode"])
        out = np.zeros(64, np.uint8)
        size = lib.gml_gemm_program(ptr(out), 64, ctypes.byref(g))
        assert bytes(out[:size]) == prog
        assert lib.gml_gemm_program(ptr(out), 49, ctypes.byref(g)) == 0
        for walk in (False, True):                              # epilogue program: 10 CFG + kernel
            epi = dict(bias=np.zeros(n, np.int32), m0=np.zeros(n, np.int32), shift=np.zeros(n, np.int8),
                       zp=-3, act_min=-100, act_max=90)
            _, prog_e, Le = build_gemm(a, b, Params(tile=tile, out_bytes=1, walk_cols=walk), epi)
            ge = Gemm(m, n, k, Le["a_base"], Le["b_base"], Le["c_base"], Le["c_ld"], Le["mode"],
                      Le["epi_base"], lib.gml_epi_out(-3, -100, 90))
            size_e = lib.gml_gemm_program(ptr(out), 64, ctypes.byref(ge))
            assert size_e == 60 and bytes(out[:size_e]) == prog_e
            assert lib.gml_gemm_program(ptr(out), 59, ctypes.byref(ge)) == 0
    assert bytes(prog[-10:]) == isa.gemm_kernel()


class TqConv(ctypes.Structure):
    _fields_ = [(f, ctypes.c_uint32) for f in ("h", "w", "c", "kh", "kw", "stride_h", "stride_w",
                                                "pad_top", "pad_left", "out_h", "out_w")] + [("pad_value", ctypes.c_int8)]


def im2col(x, kh, kw, sh, sw, ph, pw, ho, wo, zp):
    """bench/e2e/tflite_ref.py's construction of a CONV_2D's A."""
    h, w, c = x.shape
    xp = np.full((h + kh + sh * ho, w + kw + sw * wo, c), zp, np.int8)
    xp[ph:ph + h, pw:pw + w] = x
    return np.stack([xp[oy * sh:oy * sh + kh, ox * sw:ox * sw + kw].reshape(-1)
                     for oy in range(ho) for ox in range(wo)])


@pytest.mark.parametrize("tile", [4, 8, 16, 32])
def test_pack_a_conv(lib, tile):
    """gml_pack_a_conv (im2col straight into panels) equals pack_a of the im2col matrix, for SAME
    and VALID padding, strides 1 and 2, channel counts with and without the 8-channel fast path."""
    lib.gml_pack_a_conv.argtypes = [ctypes.POINTER(ctypes.c_uint8), ctypes.POINTER(ctypes.c_uint8),
                                   ctypes.POINTER(TqConv), ctypes.c_uint32]
    rng = np.random.default_rng(200 + tile)
    for (h, w, c, kh, kw, s, same) in ((10, 10, 8, 3, 3, 1, True), (9, 7, 16, 3, 3, 2, True), (5, 5, 3, 3, 3, 1, True),
                                       (8, 8, 8, 3, 3, 1, False), (6, 11, 32, 1, 1, 1, False), (25, 5, 8, 10, 4, 2, True),
                                       (4, 4, 24, 3, 3, 2, False)):
        if same:
            ho, wo = -(-h // s), -(-w // s)
            ph = max((ho - 1) * s + kh - h, 0) // 2
            pw = max((wo - 1) * s + kw - w, 0) // 2
        else:
            ho, wo, ph, pw = (h - kh) // s + 1, (w - kw) // s + 1, 0, 0
        x = rng.integers(-128, 128, (h, w, c)).astype(np.int8)
        zp = int(rng.integers(-128, 128))
        a = im2col(x, kh, kw, s, s, ph, pw, ho, wo, zp)
        k = kh * kw * c
        pyref = pack_a(a, kp(k), tile)
        g = TqConv(h, w, c, kh, kw, s, s, ph, pw, ho, wo, zp)
        dst = np.full(len(pyref), 0xAA, np.uint8)
        xs = np.ascontiguousarray(x).view(np.uint8)
        lib.gml_pack_a_conv(ptr(dst), ptr(xs), ctypes.byref(g), tile)
        assert np.array_equal(dst, pyref), (h, w, c, kh, kw, s, same)


@pytest.mark.parametrize("tile", [4, 8, 16, 32])
def test_pack_a_block_path(lib, tile):
    """gml_pack_a's 8 x 8 block transpose (full panels, width a multiple of 8) and its byte tail,
    against the model's packing, over full and partial panels and k around multiples of 8."""
    rng = np.random.default_rng(100 + tile)
    for m in (tile, 2 * tile, 2 * tile + tile // 2, 3 * tile + 1):
        for k in (1, 7, 8, 9, 16, 23, 64, 101):
            a = rng.integers(0, 256, (m, k)).astype(np.uint8)
            pyref = pack_a(a.view(np.int8), kp(k), tile)
            src = np.zeros((m, k + 5), np.uint8)
            src[:, :k] = a
            dst = np.full(len(pyref), 0xAA, np.uint8)
            lib.gml_pack_a(ptr(dst), ptr(src), m, k, src.shape[1], tile)
            assert np.array_equal(dst, pyref), (m, k)


@pytest.mark.parametrize("tile", [4, 8, 16, 32])
def test_packing(lib, tile):
    rng = np.random.default_rng(tile)
    for m, n, k in SHAPES:
        assert lib.gml_kp(k) == kp(k)
        a = rng.integers(-128, 128, (m, k)).astype(np.int8)
        b = rng.integers(0, 256, (k, n)).astype(np.uint8)
        for x, pack, size, pyref in ((a, lib.gml_pack_a, lib.gml_packed_a_bytes(m, k, tile), pack_a(a, kp(k), tile)),
                                     (b, lib.gml_pack_b, lib.gml_packed_b_bytes(k, n, tile), pack_b(b, kp(k), tile))):
            assert size == len(pyref)
            src = np.zeros((x.shape[0], x.shape[1] + 3), np.uint8)    # row stride != row length
            src[:, :x.shape[1]] = x.view(np.uint8)
            dst = np.full(size, 0xAA, np.uint8)
            r, c = x.shape
            pack(ptr(dst), ptr(src), r, c, src.shape[1], tile)
            assert np.array_equal(dst, pyref)
        for b4 in (rng.integers(-8, 8, (k, n)).astype(np.int8), rng.integers(0, 16, (k, n)).astype(np.uint8)):
            pyref = pack_b4(b4, kp(k), tile)
            assert lib.gml_packed_b4_bytes(k, n, tile) == len(pyref)
            src = np.zeros((k, n + 3), np.uint8)
            src[:, :n] = b4.view(np.uint8)
            dst = np.full(len(pyref), 0xAA, np.uint8)
            lib.gml_pack_b4(ptr(dst), ptr(src), k, n, src.shape[1], tile)
            assert np.array_equal(dst, pyref)


def test_probe_and_run(lib):
    regs = (ctypes.c_uint32 * 256)()
    info = Info()
    assert lib.gml_probe(regs, ctypes.byref(info)) == 16                      # no device
    regs[0] = 0x474D0001
    regs[1] = (16 << 24) | (1 << 20) | (3 << 16) | (4 << 8) | 8                # HW_CONFIG
    assert lib.gml_probe(regs, ctypes.byref(info)) == 0
    assert (info.tile, info.port_bytes, info.fifo_depth, info.macq_depth, info.shared_port, info.prog_bytes, info.banks) \
        == (8, 16, 4, 3, 1, 64, 2)
    regs[1] |= (1 << 22)                                                        # HW_CONFIG[22]: single-bank MCU build
    assert lib.gml_probe(regs, ctypes.byref(info)) == 0 and info.banks == 1 and info.chain_c == 0
    regs[1] |= (1 << 23)                                                        # HW_CONFIG[23]: MODE[12] chain_c
    assert lib.gml_probe(regs, ctypes.byref(info)) == 0 and info.chain_c == 1
    regs[1] &= ~((1 << 22) | (1 << 23))
    assert lib.gml_probe(regs, ctypes.byref(info)) == 0 and info.banks == 2 and info.chain_c == 0
    assert (info.walk_cols, info.epilogue, info.epi_lanes, info.wr_ack, info.panel_bytes) == (0, 0, 0, 0, 0)
    regs[6] = 64 << 20 | 2 << 16 | 16 << 8 | 1 << 7 | 1 << 6 | 1 << 5 | 1 << 4 | 0b1111  # HW_CONFIG2
    assert lib.gml_probe(regs, ctypes.byref(info)) == 0
    assert (info.walk_cols, info.epilogue, info.round1, info.b_int4, info.epi_lanes, info.perf, info.wr_ack,
            info.wr_out_max, info.acc_csa, info.mac_pipe, info.panel_bytes) == (1, 1, 1, 1, 4, 1, 1, 16, 1, 1, 1024)
    regs[6] = 0
    regs[1] = (16 << 24) | (1 << 20) | (3 << 16) | (4 << 8) | 3                # T = 3: not a power of two
    assert lib.gml_probe(regs, ctypes.byref(info)) == 19
    regs[1] = (12 << 24) | (1 << 20) | (3 << 16) | (4 << 8) | 8                # PROG = 48 < 50
    assert lib.gml_probe(regs, ctypes.byref(info)) == 19
    regs[1] = (16 << 24) | (1 << 20) | (3 << 16) | (4 << 8) | 8
    assert lib.gml_probe(regs, ctypes.byref(info)) == 0
    _, prog, _ = build_gemm(np.zeros((9, 9), np.int8), np.zeros((9, 9), np.int8))
    p = np.frombuffer(prog, np.uint8).copy()
    regs[0x40 + 14] = 0xDEADBEEF
    regs[0x40 + 15] = 0xCAFECAFE
    regs[3] = 0x2                                                              # STATUS: DONE
    assert lib.gml_run(regs, ctypes.byref(info), ptr(p), len(p), 10) == 0
    words = [regs[0x40 + i] for i in range(16)]                                 # PROG at 0x100 (all 64B zero-padded)
    padded = prog + bytes(64 - len(prog))
    assert words == [int.from_bytes(padded[i:i + 4], "little") for i in range(0, 64, 4)]
    assert regs[2] == 1                                                         # CTRL: START
    regs[3] = 0x2 | 0x4 | (6 << 8)                                              # DONE + ERROR(align)
    assert lib.gml_run(regs, ctypes.byref(info), ptr(p), len(p), 10) == 6
    regs[3] = 0x2 | 0x8                                                         # DONE + BUS_ERR
    assert lib.gml_run(regs, ctypes.byref(info), ptr(p), len(p), 10) == 20
    regs[3] = 0x1                                                               # BUSY at entry -> GML_ERR_BUSY (21)
    assert lib.gml_run(regs, ctypes.byref(info), ptr(p), len(p), 10) == 21
    regs[3] = 0x10                                                              # PENDING at entry -> GML_ERR_BUSY (21)
    assert lib.gml_run(regs, ctypes.byref(info), ptr(p), len(p), 10) == 21
    # Timeout when STATUS stays 0 (never DONE) -> writes ABORT and returns GML_ERR_TIMEOUT (18)
    regs[3] = 0x0
    assert lib.gml_run(regs, ctypes.byref(info), ptr(p), len(p), 10) == 18
    assert regs[2] == 2                                                         # ABORT after the timeout
    big = np.zeros(65, np.uint8)
    assert lib.gml_run(regs, ctypes.byref(info), ptr(big), 65, 10) == 17


@pytest.mark.parametrize("tile", [4, 8, 16, 32])
@pytest.mark.parametrize("m,n,k,sa,sb", [(1, 1, 1, 1, 1), (20, 24, 27, 1, 0), (64, 64, 64, 0, 1), (9, 13, 0, 1, 1),
                                         (37, 5, 100, 0, 0)])
def test_gemm_api_end_to_end(lib, tile, m, n, k, sa, sb):
    """C prepares the workspace, the cycle model runs that memory image and program, C finishes:
    the result equals numpy."""
    u8p = ctypes.POINTER(ctypes.c_uint8)
    lib.gml_gemm_workspace_bytes.restype = ctypes.c_size_t
    lib.gml_gemm_workspace_bytes.argtypes = [ctypes.c_uint32] * 4
    lib.gml_gemm_prepare.argtypes = [ctypes.POINTER(Plan), u8p, ctypes.c_uint32, ctypes.POINTER(Info), u8p,
                                    ctypes.c_size_t, u8p, ctypes.c_size_t] + [ctypes.c_uint32] * 3 + [ctypes.c_int] * 2
    lib.gml_gemm_finish.argtypes = [ctypes.POINTER(Plan), u8p, ctypes.POINTER(ctypes.c_int32), ctypes.c_size_t,
                                   ctypes.c_uint32, ctypes.c_uint32]
    rng = np.random.default_rng(m + n + k + tile)
    a = rng.integers(-128 if sa else 0, 128 if sa else 256, (m, max(k, 1))).astype(np.int8 if sa else np.uint8)[:, :k]
    b = rng.integers(-128 if sb else 0, 128 if sb else 256, (max(k, 1), n)).astype(np.int8 if sb else np.uint8)[:k]
    a, b = np.ascontiguousarray(a), np.ascontiguousarray(b)
    info = Info(tile, 2 * tile, 4, 3, 0, 64)
    ws = np.zeros(lib.gml_gemm_workspace_bytes(m, n, k, tile) + 64, np.uint8)
    plan = Plan()
    a_ptr = ptr(a) if a.size else ptr(np.zeros(1, np.uint8))
    b_ptr = ptr(b) if b.size else ptr(np.zeros(1, np.uint8))
    assert lib.gml_gemm_prepare(ctypes.byref(plan), ptr(ws), 0, ctypes.byref(info), a_ptr, max(k, 1), b_ptr,
                               n, m, n, k, sa, sb) == 0
    core = GemmletCore(ws, bytes(plan.prog[:plan.prog_len]), Params(tile=tile))
    s = core.run()
    assert s.error == 0
    ldc = n + 3
    c = np.full((m, ldc), -1, np.int32)
    lib.gml_gemm_finish(ctypes.byref(plan), ptr(core.mem), c.ctypes.data_as(ctypes.POINTER(ctypes.c_int32)), ldc, m, n)
    assert np.array_equal(c[:, :n], reference(a, b)) and np.all(c[:, n:] == -1)


def test_driver_hardening_and_cache_hooks(lib):
    """Checks B13 (zeroed/invalid gml_info), B15 (uint32 wrap and W alignment), and B16 (cache hooks)."""
    u8p = ctypes.POINTER(ctypes.c_uint8)
    lib.gml_gemm_workspace_bytes.restype = ctypes.c_size_t
    lib.gml_gemm_workspace_bytes.argtypes = [ctypes.c_uint32] * 4
    lib.gml_gemm_prepare.argtypes = [ctypes.POINTER(Plan), u8p, ctypes.c_uint32, ctypes.POINTER(Info), u8p,
                                    ctypes.c_size_t, u8p, ctypes.c_size_t] + [ctypes.c_uint32] * 3 + [ctypes.c_int] * 2
    lib.gml_gemm_finish.argtypes = [ctypes.POINTER(Plan), u8p, ctypes.POINTER(ctypes.c_int32), ctypes.c_size_t,
                                   ctypes.c_uint32, ctypes.c_uint32]
    # B13: zeroed / invalid gml_info or tile = 0 must not loop forever and must return 0 / GML_ERR_ARG (19)
    assert lib.gml_packed_a_bytes(8, 8, 0) == 0
    assert lib.gml_packed_b_bytes(8, 8, 3) == 0
    assert lib.gml_gemm_workspace_bytes(8, 8, 8, 0) == 0
    ws = np.zeros(4096, np.uint8)
    plan = Plan()
    bad_info = Info(0, 0, 0, 0, 0, 0)
    assert lib.gml_gemm_prepare(ctypes.byref(plan), ptr(ws), 0, ctypes.byref(bad_info),
                               ptr(ws), 8, ptr(ws), 8, 8, 8, 8, 1, 1) == 19
    info_bad_w = Info(8, 32, 4, 3, 0, 64)
    assert lib.gml_gemm_prepare(ctypes.byref(plan), ptr(ws), 0, ctypes.byref(info_bad_w),
                               ptr(ws), 8, ptr(ws), 8, 8, 8, 8, 1, 1) == 19

    # B15: overflow in gml_kp, gml_c_ld, gml_gemm_workspace_bytes, and ws_addr wrap / W alignment
    assert lib.gml_kp(0xFFFF_FFFC) == 0
    assert lib.gml_c_ld(1 << 30, 16) == 0
    assert lib.gml_gemm_workspace_bytes(65536, 8, 65536, 8) == 0
    info8 = Info(8, 16, 4, 3, 0, 64)
    assert lib.gml_gemm_prepare(ctypes.byref(plan), ptr(ws), 0xFFFF_FF00, ctypes.byref(info8),
                               ptr(ws), 8, ptr(ws), 8, 8, 8, 8, 1, 1) == 19
    info64 = Info(64, 128, 4, 3, 0, 64)
    assert lib.gml_gemm_prepare(ctypes.byref(plan), ptr(ws), 64, ctypes.byref(info64),
                               ptr(ws), 8, ptr(ws), 8, 8, 8, 8, 1, 1) == 19

    # B16: cache_clean and cache_invalidate hooks
    events = []
    CB = ctypes.CFUNCTYPE(None, ctypes.c_void_p, ctypes.c_size_t)
    clean_cb = CB(lambda p, n: events.append(("clean", int(n))))
    inval_cb = CB(lambda p, n: events.append(("inval", int(n))))
    lib.gml_set_cache_ops.argtypes = [CB, CB]
    lib.gml_set_cache_ops(clean_cb, inval_cb)
    try:
        c = np.zeros((8, 8), np.int32)
        assert lib.gml_gemm_prepare(ctypes.byref(plan), ptr(ws), 0, ctypes.byref(info8),
                                   ptr(ws), 8, ptr(ws), 8, 8, 8, 8, 1, 1) == 0
        lib.gml_gemm_finish(ctypes.byref(plan), ptr(ws), c.ctypes.data_as(ctypes.POINTER(ctypes.c_int32)), 8, 8, 8)
        assert events == [("clean", int(plan.c_off)), ("inval", int(8 * plan.c_ld))]
    finally:
        lib.gml_set_cache_ops(CB(0), CB(0))


def i32p(x: np.ndarray):
    return x.ctypes.data_as(ctypes.POINTER(ctypes.c_int32))


def requant_args(rng, n, clamp=False, rounding="double"):
    shift = (rng.integers(-31, 31, n) if rounding == "single" else rng.integers(-14, 3, n)).astype(np.int32)
    shift[: min(n, 3)] = [-40, 31, 0][: min(n, 3)]             # clamped to [-31, 30] by the core
    lo, hi = sorted(int(v) for v in rng.integers(-128, 128, 2)) if clamp else (-128, 127)
    return dict(bias=rng.integers(-20000, 20000, n).astype(np.int32),
                m0=rng.integers(1 << 30, 1 << 31, n).astype(np.int32), shift=shift,
                zp=int(rng.integers(-20, 21)), act_min=lo, act_max=hi, rounding=rounding)


def make_requant(e):
    keep = [np.ascontiguousarray(e[x], np.int32) for x in ("bias", "m0", "shift")]
    rq = Requant(*(k.ctypes.data_as(ctypes.POINTER(ctypes.c_int32)) for k in keep), e["zp"], e["act_min"],
                 e["act_max"], int(e.get("rounding") == "single"))
    return rq, keep


@pytest.mark.parametrize("tile", [4, 8, 16])
@pytest.mark.parametrize("n", [1, 7, 8, 9, 33])
def test_epilogue_table_and_out_word(lib, tile, n):
    rng = np.random.default_rng(tile * 100 + n)
    e = requant_args(rng, n)
    rq, _keep = make_requant(e)
    size = lib.gml_epi_table_bytes(n, tile)
    want = epi_table(e, n, tile, 2 * tile)
    assert size == len(want)
    dst = np.full(size + 8, 0xAA, np.uint8)
    lib.gml_pack_epi(ptr(dst), ctypes.byref(rq), n, tile)
    assert bytes(dst[:size]) == want and np.all(dst[size:] == 0xAA)
    rq.bias = ctypes.POINTER(ctypes.c_int32)()                 # NULL bias = 0
    lib.gml_pack_epi(ptr(dst), ctypes.byref(rq), n, tile)
    assert bytes(dst[:size]) == epi_table(dict(e, bias=np.zeros(n, np.int32)), n, tile, 2 * tile)
    for zp, lo, hi in ((0, -128, 127), (-3, -100, 90), (127, 0, 6)):
        assert lib.gml_epi_out(zp, lo, hi) == isa.epi_out(zp, lo, hi)


def test_fold_input_zp(lib):
    rng = np.random.default_rng(5)
    k, n, ldb = 37, 11, 13
    b = rng.integers(-128, 128, (k, ldb)).astype(np.int8)
    bias = rng.integers(-(1 << 31), 1 << 31, n, dtype=np.int64).astype(np.int32)
    for zp in (0, -128, 5, 127):
        out = np.zeros(n, np.int32)
        lib.gml_fold_input_zp(i32p(out), i32p(bias), ptr(b), ldb, k, n, zp)
        want = (bias.astype(np.int64) - zp * b[:, :n].astype(np.int64).sum(0) + (1 << 31)) % (1 << 32) - (1 << 31)
        assert np.array_equal(out, want.astype(np.int32))


@pytest.mark.parametrize("tile", [4, 8, 16])
@pytest.mark.parametrize("m,n,k,clamp", [(1, 24, 64, False), (20, 24, 27, True), (64, 9, 40, False),
                                         (33, 40, 16, True), (5, 1, 3, False)])
@pytest.mark.parametrize("walk", [0, 1])
@pytest.mark.parametrize("rounding", ["double", "single"])
def test_layer_api_end_to_end(lib, tile, m, n, k, clamp, walk, rounding):
    """C prepares the int8 layer workspace (A, B, the epilogue table), the cycle model runs it, C
    finishes: the result equals TFLite's requantization of the int32 GEMM, in either rounding."""
    rng = np.random.default_rng(m * 7 + n * 3 + k + tile + walk)
    a = rng.integers(-128, 128, (m, k)).astype(np.int8)
    b = rng.integers(-128, 128, (k, n)).astype(np.int8)
    e = requant_args(rng, n, clamp, rounding)
    rq, _keep = make_requant(e)
    info = Info(tile, 2 * tile, 4, 3, 0, 64, walk, 1, tile // 2, 1, 0, 0, 0, 2, 0, 1)
    ws = np.zeros(lib.gml_layer_workspace_bytes(m, n, k, tile) + 64, np.uint8)
    plan = Plan()
    assert lib.gml_layer_prepare(ctypes.byref(plan), ptr(ws), 0, ctypes.byref(info), ptr(a), k, ptr(b), n,
                                m, n, k, ctypes.byref(rq)) == 0
    prog = bytes(plan.prog[:plan.prog_len])
    mode = int.from_bytes(prog[36:40], "little")
    assert bool(mode & isa.MODE_WALK_COLS) == bool(walk and m > tile)
    assert bool(mode & isa.MODE_ROUND1) == (rounding == "single")
    if not walk:                                               # the same image and program as the model's
        mem_m, prog_m, _ = build_gemm(a, b, Params(tile=tile, out_bytes=1, out_shift=0), e)
        assert prog == prog_m and bytes(ws[:len(mem_m) - 64]) == bytes(mem_m[:len(mem_m) - 64])
    core = GemmletCore(ws, prog, Params(tile=tile))
    assert core.run().error == 0
    ldc = n + 5
    c = np.full((m, ldc), 0x55, np.uint8)
    lib.gml_layer_finish(ctypes.byref(plan), ptr(core.mem), ptr(c), ldc, m, n)
    want = requant.requantize(reference(a, b), e["bias"], e["m0"], np.clip(e["shift"], -31, 30), e["zp"],
                              e["act_min"], e["act_max"], rounding)
    assert np.array_equal(c[:, :n].view(np.int8), want) and np.all(c[:, n:] == 0x55)


@pytest.mark.parametrize("tile", [4, 8])
@pytest.mark.parametrize("m,n,k", [(1, 24, 64), (20, 24, 27), (125, 64, 64)])
@pytest.mark.parametrize("w4", [0, 1])
def test_layer_weights_once_and_output_in_place(lib, tile, m, n, k, w4):
    """Weights packed once: gml_layer_prepare (or _w4) for the first input, then only
    gml_layer_prepare_input for the next ones, with the same program. gml_layer_output reads C in
    place in the workspace (no copy), and the next layer can take it as A with lda = c_ld."""
    rng = np.random.default_rng(m + 31 * n + k + tile + w4)
    lo, hi = (-8, 8) if w4 else (-128, 128)
    b = rng.integers(lo, hi, (k, n)).astype(np.int8)
    e = requant_args(rng, n, True, "double")
    rq, _keep = make_requant(e)
    info = Info(tile, 2 * tile, 4, 3, 0, 64, 1, 1, tile // 2, 1, 0, 0, 0, 2, 0, 1, w4)
    ws = np.zeros(lib.gml_layer_workspace_bytes(m, n, k, tile) + 64, np.uint8)
    plan = Plan()
    prepare = lib.gml_layer_prepare_w4 if w4 else lib.gml_layer_prepare
    mem = ws
    for i in range(3):
        a = rng.integers(-128, 128, (m, k)).astype(np.int8)
        if i == 0:
            assert prepare(ctypes.byref(plan), ptr(mem), 0, ctypes.byref(info), ptr(a), k, ptr(b), n, m, n, k,
                           ctypes.byref(rq)) == 0
            prog = bytes(plan.prog[:plan.prog_len])
        else:
            assert lib.gml_layer_prepare_input(ctypes.byref(plan), ptr(mem), ctypes.byref(info), ptr(a), k, m, k) == 0
            assert bytes(plan.prog[:plan.prog_len]) == prog
        core = GemmletCore(mem.copy(), prog, Params(tile=tile, b_int4=bool(w4)))
        assert core.run().error == 0
        mem = core.mem
        out = lib.gml_layer_output(ctypes.byref(plan), ptr(mem))
        assert out == mem.ctypes.data + plan.c_off
        c = mem[plan.c_off:plan.c_off + m * plan.c_ld].reshape(m, plan.c_ld)[:, :n].view(np.int8)
        want = requant.requantize(reference(a, b), e["bias"], e["m0"], np.clip(e["shift"], -31, 30), e["zp"],
                                  e["act_min"], e["act_max"], "double")
        assert np.array_equal(c, want), i
    # a mismatching shape or a plan that was never prepared is refused
    assert lib.gml_layer_prepare_input(ctypes.byref(plan), ptr(mem), ctypes.byref(info), ptr(a), k, m + 1, k) != 0
    assert lib.gml_layer_prepare_input(ctypes.byref(Plan()), ptr(mem), ctypes.byref(info), ptr(a), k, m, k) != 0


@pytest.mark.parametrize("tile", [4, 8])
@pytest.mark.parametrize("m,n,k", [(1, 64, 128), (20, 24, 27), (37, 41, 16)])
@pytest.mark.parametrize("walk", [0, 1])
def test_layer_api_w4_end_to_end(lib, tile, m, n, k, walk):
    """W4A8: int4 weights packed by the C driver, run with MODE[11] on the cycle model, equal to
    TFLite's requantization of the int32 GEMM; the image and program are the model's own."""
    rng = np.random.default_rng(m * 5 + n + k + tile + walk)
    a = rng.integers(-128, 128, (m, k)).astype(np.int8)
    b = rng.integers(-8, 8, (k, n)).astype(np.int8)
    e = requant_args(rng, n, False, "double")
    rq, _keep = make_requant(e)
    info = Info(tile, 2 * tile, 4, 3, 0, 64, walk, 1, tile // 2, 1, 0, 0, 0, 2, 0, 1, 1)
    ws = np.zeros(lib.gml_layer_workspace_bytes(m, n, k, tile) + 64, np.uint8)
    plan = Plan()
    assert lib.gml_layer_prepare_w4(ctypes.byref(plan), ptr(ws), 0, ctypes.byref(info), ptr(a), k, ptr(b), n,
                                   m, n, k, ctypes.byref(rq)) == 0
    prog = bytes(plan.prog[:plan.prog_len])
    assert int.from_bytes(prog[36:40], "little") & isa.MODE_B_INT4
    if not walk:
        mem_m, prog_m, _ = build_gemm(a, b, Params(tile=tile, out_bytes=1, out_shift=0, b_int4=True), e)
        assert prog == prog_m and bytes(ws[:len(mem_m) - 64]) == bytes(mem_m[:len(mem_m) - 64])
    core = GemmletCore(ws, prog, Params(tile=tile))
    assert core.run().error == 0
    c = np.zeros((m, n), np.uint8)
    lib.gml_layer_finish(ctypes.byref(plan), ptr(core.mem), ptr(c), n, m, n)
    want = requant.requantize(reference(a, b), e["bias"], e["m0"], np.clip(e["shift"], -31, 30), e["zp"],
                              e["act_min"], e["act_max"], "double")
    assert np.array_equal(c.view(np.int8), want)


def test_layer_api_w4_checks(lib):
    rq, _keep = make_requant(requant_args(np.random.default_rng(1), 8))
    a = np.zeros((8, 8), np.int8)
    ws = np.zeros(lib.gml_layer_workspace_bytes(8, 8, 8, 8), np.uint8)
    plan = Plan()
    for b_int4, bval, rc in ((0, 0, 22), (1, 8, 19), (1, -9, 19), (1, 7, 0)):   # needs MODE[11]; int4 range
        b = np.full((8, 8), bval, np.int8)
        info = Info(8, 16, 4, 3, 0, 64, 1, 1, 4, 1, 0, 0, 0, 2, 0, 0, b_int4)
        assert lib.gml_layer_prepare_w4(ctypes.byref(plan), ptr(ws), 0, ctypes.byref(info), ptr(a), 8, ptr(b), 8,
                                       8, 8, 8, ctypes.byref(rq)) == rc


def test_layer_api_needs_the_epilogue(lib):
    rq, _keep = make_requant(requant_args(np.random.default_rng(1), 8))
    a = np.zeros((8, 8), np.int8)
    ws = np.zeros(lib.gml_layer_workspace_bytes(8, 8, 8, 8), np.uint8)
    plan = Plan()
    args = (ptr(ws), 0, None, ptr(a), 8, ptr(a), 8, 8, 8, 8, ctypes.byref(rq))
    for info, rc in ((Info(8, 16, 4, 3, 0, 64), 22),                          # EPI_LANES = 0 build: no epilogue
                     (Info(8, 16, 4, 3, 0, 56, 1, 1, 4), 17),                  # 60-byte program > 56
                     (Info(8, 16, 4, 3, 0, 64, 1, 1, 4), 0)):
        assert lib.gml_layer_prepare(ctypes.byref(plan), args[0], args[1], ctypes.byref(info), *args[3:]) == rc
    bad = Requant(rq.bias, rq.m0, rq.shift, 0, 10, -10)                       # act_min > act_max
    info = Info(8, 16, 4, 3, 0, 64, 1, 1, 4)
    assert lib.gml_layer_prepare(ctypes.byref(plan), ptr(ws), 0, ctypes.byref(info), ptr(a), 8, ptr(a), 8,
                                8, 8, 8, ctypes.byref(bad)) == 19
    single = Requant(rq.bias, rq.m0, rq.shift, 0, -128, 127, 1)
    for round1, rc in ((0, 22), (1, 0)):                                       # single rounding needs MODE[10]
        info = Info(8, 16, 4, 3, 0, 64, 1, 1, 4, 1, 0, 0, 0, 2, 0, round1)
        assert lib.gml_layer_prepare(ctypes.byref(plan), ptr(ws), 0, ctypes.byref(info), ptr(a), 8, ptr(a), 8,
                                    8, 8, 8, ctypes.byref(single)) == rc
    bad = Requant(rq.bias, rq.m0, rq.shift, 0, -128, 127, 2)                   # unknown rounding
    assert lib.gml_layer_prepare(ctypes.byref(plan), ptr(ws), 0, ctypes.byref(info), ptr(a), 8, ptr(a), 8,
                                8, 8, 8, ctypes.byref(bad)) == 19


@pytest.mark.parametrize("tile", [4, 8, 16, 32])
def test_rv32_swar32_packing_parity(tmp_path_factory, tile):
    """Force the 32-bit SWAR transpose4 path (-DGML_FORCE_32BIT_SWAR, used on RV32) across all tile
    sizes, including full/partial panels and fused im2col convolutions (c % 4 == 0 and c % 4 != 0)."""
    if CC is None:
        pytest.skip("no C compiler")
    out = tmp_path_factory.mktemp("gml32") / "libgml32.so"
    subprocess.run([CC, *FLAGS, "-DGML_FORCE_32BIT_SWAR", "-shared", "-fPIC",
                    "-o", str(out), str(ROOT / "sw" / "gml.c")], check=True)
    so32 = ctypes.CDLL(str(out))
    u8p = ctypes.POINTER(ctypes.c_uint8)
    so32.gml_pack_a.argtypes = [u8p, u8p, ctypes.c_uint32, ctypes.c_uint32, ctypes.c_size_t, ctypes.c_uint32]
    so32.gml_pack_a_conv.argtypes = [u8p, u8p, ctypes.POINTER(TqConv), ctypes.c_uint32]
    rng = np.random.default_rng(700 + tile)
    for m in (tile // 2, tile, 2 * tile, 2 * tile + tile // 2, 3 * tile + 1):
        for k in (1, 3, 4, 5, 8, 12, 19, 32):
            a = rng.integers(0, 256, (m, k)).astype(np.uint8)
            pyref = pack_a(a.view(np.int8), kp(k), tile)
            dst = np.full(len(pyref), 0xAA, np.uint8)
            so32.gml_pack_a(ptr(dst), ptr(a), m, k, k, tile)
            assert np.array_equal(dst, pyref), (tile, m, k)
    for (h, w, c, kh, kw, s) in ((7, 6, 4, 3, 3, 1), (8, 5, 12, 3, 3, 2), (6, 6, 3, 3, 3, 1), (5, 7, 8, 1, 1, 1)):
        ho, wo = -(-h // s), -(-w // s)
        ph, pw = max((ho - 1) * s + kh - h, 0) // 2, max((wo - 1) * s + kw - w, 0) // 2
        x = rng.integers(-128, 128, (h, w, c)).astype(np.int8)
        zp = int(rng.integers(-128, 128))
        pyref = pack_a(im2col(x, kh, kw, s, s, ph, pw, ho, wo, zp), kp(kh * kw * c), tile)
        g = TqConv(h, w, c, kh, kw, s, s, ph, pw, ho, wo, zp)
        dst = np.full(len(pyref), 0xAA, np.uint8)
        so32.gml_pack_a_conv(ptr(dst), ptr(np.ascontiguousarray(x).view(np.uint8)), ctypes.byref(g), tile)
        assert np.array_equal(dst, pyref), (tile, h, w, c, kh, kw, s)


def _find_rv_clang():
    for cand in (shutil.which("clang"), "/opt/homebrew/opt/llvm/bin/clang"):
        if cand and Path(cand).is_file():
            res = subprocess.run([cand, "--print-targets"], capture_output=True, text=True)
            if "riscv32" in res.stdout and "riscv64" in res.stdout:
                return cand
    return None


def test_riscv_freestanding_zero_libgcc(tmp_path):
    """Cross-compile sw/gml.c (both MMIO and -DGML_XIF) for RV32IMC and RV64IMC with -ffreestanding
    -fno-builtin and verify zero external symbol references (no __udivdi3, __umoddi3, __muldi3, or libc)."""
    rv_cc = _find_rv_clang()
    if rv_cc is None:
        pytest.skip("no clang with riscv32/riscv64 target support")
    nm = shutil.which("llvm-nm") or "/opt/homebrew/opt/llvm/bin/llvm-nm"
    if not Path(nm).is_file():
        nm = shutil.which("nm")
    for target, march, mabi in (("riscv32-unknown-elf", "rv32imc", "ilp32"),
                                ("riscv64-unknown-elf", "rv64imc", "lp64")):
        for mode_name, extra in (("", []), ("_xif", ["-DGML_XIF"]), ("_rocc", ["-DGML_ROCC"])):
            obj = tmp_path / f"gml_{march}{mode_name}.o"
            cmd = [rv_cc, f"--target={target}", f"-march={march}", f"-mabi={mabi}",
                   *FLAGS, "-ffreestanding", "-fno-builtin", *extra,
                   "-c", "-o", str(obj), str(ROOT / "sw" / "gml.c")]
            subprocess.run(cmd, check=True)
            if nm:
                undef = subprocess.check_output([nm, "-u", str(obj)], text=True).strip()
                assert undef == "", f"unexpected undefined runtime symbols in {obj.name}:\n{undef}"


@pytest.mark.parametrize("tile", [4, 8, 16, 32])
@pytest.mark.parametrize("m,n,k,sa,sb", [(1, 16, 64, 1, 1), (20, 24, 27, 1, 0), (37, 41, 16, 0, 1),
                                         (64, 64, 64, 0, 0), (9, 13, 0, 1, 1)])
def test_gemm_api_w4_end_to_end(lib, tile, m, n, k, sa, sb):
    """Standalone int32-output W4A8 GEMM API: C prepares workspace (half-size B panels) and 50-byte
    MODE[11] program, matches build_gemm(b_int4=True) byte for byte, runs on the cycle model, and
    matches numpy int32 matmul across all 4 (a_signed, b_signed) combinations."""
    u8p = ctypes.POINTER(ctypes.c_uint8)
    lib.gml_gemm_workspace_bytes_w4.restype = ctypes.c_size_t
    lib.gml_gemm_workspace_bytes_w4.argtypes = [ctypes.c_uint32] * 4
    lib.gml_gemm_prepare_w4.argtypes = [ctypes.POINTER(Plan), u8p, ctypes.c_uint32, ctypes.POINTER(Info), u8p,
                                        ctypes.c_size_t, u8p, ctypes.c_size_t] + [ctypes.c_uint32] * 3 + [ctypes.c_int] * 2
    lib.gml_gemm_prepare_input.argtypes = [ctypes.POINTER(Plan), u8p, ctypes.POINTER(Info), u8p,
                                           ctypes.c_size_t, ctypes.c_uint32, ctypes.c_uint32]
    lib.gml_gemm_finish.argtypes = [ctypes.POINTER(Plan), u8p, ctypes.POINTER(ctypes.c_int32), ctypes.c_size_t,
                                    ctypes.c_uint32, ctypes.c_uint32]
    rng = np.random.default_rng(m * 11 + n * 5 + k + tile + sa * 2 + sb)
    a = rng.integers(-128 if sa else 0, 128 if sa else 256, (m, max(k, 1))).astype(np.int8 if sa else np.uint8)[:, :k]
    b = rng.integers(-8 if sb else 0, 8 if sb else 16, (max(k, 1), n)).astype(np.int8 if sb else np.uint8)[:k]
    a, b = np.ascontiguousarray(a), np.ascontiguousarray(b)
    info = Info(tile, 2 * tile, 4, 3, 0, 64)
    info.b_int4 = 1
    ws_sz = lib.gml_gemm_workspace_bytes_w4(m, n, k, tile)
    assert ws_sz > 0
    if k > 0:
        lib.gml_gemm_workspace_bytes.restype = ctypes.c_size_t
        lib.gml_gemm_workspace_bytes.argtypes = [ctypes.c_uint32] * 4
        assert ws_sz <= lib.gml_gemm_workspace_bytes(m, n, k, tile)
    ws = np.zeros(ws_sz + 64, np.uint8)
    plan = Plan()
    a_ptr = ptr(a) if a.size else ptr(np.zeros(1, np.uint8))
    b_ptr = ptr(b) if b.size else ptr(np.zeros(1, np.uint8))
    assert lib.gml_gemm_prepare_w4(ctypes.byref(plan), ptr(ws), 0, ctypes.byref(info), a_ptr, max(k, 1),
                                   b_ptr, n, m, n, k, sa, sb) == 0
    prog = bytes(plan.prog[:plan.prog_len])
    mem_m, prog_m, _ = build_gemm(a, b, Params(tile=tile, b_int4=True))
    assert prog == prog_m and bytes(ws[:len(mem_m) - 64]) == bytes(mem_m[:len(mem_m) - 64])
    core = GemmletCore(ws.copy(), prog, Params(tile=tile))
    assert core.run().error == 0
    ldc = n + 3
    c = np.full((m, ldc), -1, np.int32)
    lib.gml_gemm_finish(ctypes.byref(plan), ptr(core.mem), c.ctypes.data_as(ctypes.POINTER(ctypes.c_int32)), ldc, m, n)
    assert np.array_equal(c[:, :n], reference(a, b)) and np.all(c[:, n:] == -1)

    # Weight reuse with gml_gemm_prepare_input on a second activation tensor
    if k > 0:
        a2 = np.ascontiguousarray(rng.integers(-128 if sa else 0, 128 if sa else 256, (m, k)).astype(a.dtype))
        assert lib.gml_gemm_prepare_input(ctypes.byref(plan), ptr(ws), ctypes.byref(info), ptr(a2), k, m, k) == 0
        core2 = GemmletCore(ws.copy(), prog, Params(tile=tile))
        assert core2.run().error == 0
        lib.gml_gemm_finish(ctypes.byref(plan), ptr(core2.mem), c.ctypes.data_as(ctypes.POINTER(ctypes.c_int32)), ldc, m, n)
        assert np.array_equal(c[:, :n], reference(a2, b))


def test_gemm_api_w4_checks(lib):
    """Checks GML_ERR_UNSUPPORTED without info.b_int4 and nibble range bounds for int4 and uint4."""
    u8p = ctypes.POINTER(ctypes.c_uint8)
    lib.gml_gemm_workspace_bytes_w4.restype = ctypes.c_size_t
    lib.gml_gemm_workspace_bytes_w4.argtypes = [ctypes.c_uint32] * 4
    lib.gml_gemm_prepare_w4.argtypes = [ctypes.POINTER(Plan), u8p, ctypes.c_uint32, ctypes.POINTER(Info), u8p,
                                        ctypes.c_size_t, u8p, ctypes.c_size_t] + [ctypes.c_uint32] * 3 + [ctypes.c_int] * 2
    a = np.zeros((8, 8), np.uint8)
    ws = np.zeros(lib.gml_gemm_workspace_bytes_w4(8, 8, 8, 8) + 64, np.uint8)
    plan = Plan()
    for b_int4, sb, bval, rc in ((0, 1, 0, 22), (1, 1, 8, 19), (1, 1, -9 & 0xFF, 19), (1, 1, -8 & 0xFF, 0),
                                 (1, 0, 16, 19), (1, 0, 255, 19), (1, 0, 15, 0)):
        b = np.full((8, 8), bval, np.uint8)
        info = Info(8, 16, 4, 3, 0, 64)
        info.b_int4 = b_int4
        assert lib.gml_gemm_prepare_w4(ctypes.byref(plan), ptr(ws), 0, ctypes.byref(info), ptr(a), 8,
                                       ptr(b), 8, 8, 8, 8, 1, sb) == rc


def test_wait_fn_and_addr_hi(lib):
    """Checks interrupt-driven wait_fn callback lifecycle and 64-bit ADDR_HI / ws_phys helpers."""
    WAIT_CB = ctypes.CFUNCTYPE(ctypes.c_int, ctypes.c_void_p)
    lib.gml_set_wait_fn.argtypes = [WAIT_CB, ctypes.c_void_p]
    lib.gml_set_addr_hi.argtypes = [ctypes.POINTER(ctypes.c_uint32), ctypes.POINTER(Info), ctypes.c_uint32]
    lib.gml_set_addr_hi.restype = ctypes.c_int
    lib.gml_set_ws_addr.argtypes = [ctypes.POINTER(ctypes.c_uint32), ctypes.POINTER(Info), ctypes.c_uint64,
                                    ctypes.c_size_t, ctypes.POINTER(ctypes.c_uint32)]
    lib.gml_set_ws_addr.restype = ctypes.c_int

    regs = (ctypes.c_uint32 * 256)()
    regs[0] = 0x474D0001
    # 32-bit-only build (HW_CONFIG[21] = 0)
    regs[1] = (16 << 24) | (3 << 16) | (4 << 8) | 8
    info = Info()
    assert lib.gml_probe(regs, ctypes.byref(info)) == 0 and info.addr_hi == 0
    assert lib.gml_set_addr_hi(regs, ctypes.byref(info), 0) == 0
    assert lib.gml_set_addr_hi(regs, ctypes.byref(info), 1) == 22              # GML_ERR_UNSUPPORTED
    lo = ctypes.c_uint32(0xDEAD)
    assert lib.gml_set_ws_addr(regs, ctypes.byref(info), 0x1_0000_0000, 4096, ctypes.byref(lo)) == 22

    # 64-bit-capable build (HW_CONFIG[21] = 1)
    regs[1] |= (1 << 21)
    assert lib.gml_probe(regs, ctypes.byref(info)) == 0 and info.addr_hi == 1
    assert lib.gml_set_ws_addr(regs, ctypes.byref(info), 0x0000_0002_8000_1000, 4096, ctypes.byref(lo)) == 0
    assert regs[0x01C // 4] == 2 and lo.value == 0x8000_1000
    # Rejects workspace crossing a 4 GiB boundary
    assert lib.gml_set_ws_addr(regs, ctypes.byref(info), 0x0000_0002_FFFF_F800, 4096, ctypes.byref(lo)) == 19
    # Rejects ADDR_HI write while BUSY
    regs[3] = 0x1
    assert lib.gml_set_addr_hi(regs, ctypes.byref(info), 5) == 21              # GML_ERR_BUSY
    regs[3] = 0x0

    # Interrupt-driven wait_fn: verifies IRQ_EN armed before START, wait_fn wakes into DONE, and IRQ cleared
    _, prog, _ = build_gemm(np.zeros((8, 8), np.int8), np.zeros((8, 8), np.int8))
    p = np.frombuffer(prog, np.uint8).copy()
    waits = []

    def on_wait(_user):
        waits.append((regs[0x010 // 4], regs[0x008 // 4]))
        regs[3] = 0x2                                                          # hardware sets STATUS.DONE
        regs[0x014 // 4] = 0x1                                                 # IRQ_STATUS.DONE
        return 0

    cb_ok = WAIT_CB(on_wait)
    cb_to = WAIT_CB(lambda _u: 1)                                              # immediate wait timeout
    try:
        lib.gml_set_wait_fn(cb_ok, None)
        assert lib.gml_run(regs, ctypes.byref(info), ptr(p), len(p), 4) == 0
        assert waits == [(0x7, 0x1)]                                           # IRQ_EN=0x7, START=1 before wait
        assert regs[0x010 // 4] == 0 and regs[0x014 // 4] == 0x7               # IRQ_EN cleared & W1C issued

        regs[3] = 0x0
        lib.gml_set_wait_fn(cb_to, None)
        assert lib.gml_run(regs, ctypes.byref(info), ptr(p), len(p), 4) == 18  # GML_ERR_TIMEOUT
        assert regs[0x008 // 4] == 0x2 and regs[0x010 // 4] == 0               # ABORT issued & IRQ_EN cleared
    finally:
        lib.gml_set_wait_fn(WAIT_CB(0), None)


@pytest.mark.parametrize("tile", [4, 8])
@pytest.mark.parametrize("m,n1,k,n2", [(19, 21, 24, 13), (3, 5, 9, 7), (32, 16, 32, 24)])
@pytest.mark.parametrize("w4", [0, 1])
def test_layer_chain_zero_repack_end_to_end(lib, tile, m, n1, k, n2, w4):
    """Chained int8 layers (MODE[12]): C prepares Layer 1 with gml_layer_prepare_chain(_w4) on a
    dirty workspace (0xAA), binds Layer 2's A_BASE directly to Layer 1's C via
    gml_layer_bind_chained_input (zero host pack_a between layers), and runs twice back to back."""
    u8p = ctypes.POINTER(ctypes.c_uint8)
    lib.gml_chained_c_bytes.restype = lib.gml_layer_workspace_bytes_chain.restype = ctypes.c_size_t
    lib.gml_chained_c_bytes.argtypes = [ctypes.c_uint32] * 3
    lib.gml_layer_workspace_bytes_chain.argtypes = [ctypes.c_uint32] * 4
    lib.gml_layer_prepare_chain.argtypes = lib.gml_layer_prepare.argtypes
    lib.gml_layer_prepare_chain_w4.argtypes = lib.gml_layer_prepare.argtypes
    lib.gml_layer_finish_chain.argtypes = [ctypes.POINTER(Plan), u8p, u8p, ctypes.c_size_t,
                                           ctypes.c_uint32, ctypes.c_uint32, ctypes.c_uint32]
    lib.gml_layer_bind_chained_input.argtypes = [ctypes.POINTER(Plan), ctypes.POINTER(Plan),
                                                 ctypes.c_uint32, ctypes.POINTER(Info)]

    rng = np.random.default_rng(tile * 100 + m * 7 + n1 * 3 + n2 + w4)
    b1 = rng.integers(-8 if w4 else -128, 8 if w4 else 128, (k, n1)).astype(np.int8)
    b2 = rng.integers(-128, 128, (n1, n2)).astype(np.int8)
    e1 = requant_args(rng, n1, True, "double")
    e2 = requant_args(rng, n2, False, "single")
    rq1, _k1 = make_requant(e1)
    rq2, _k2 = make_requant(e2)
    info = Info(tile, 2 * tile, 4, 3, 0, 64, 1, 1, tile // 2, 1, 0, 0, 0, 2, 0, 1, w4, 0, 2, 1)

    # Unsupported check when info.chain_c == 0
    info_no_chain = Info(tile, 2 * tile, 4, 3, 0, 64, 1, 1, tile // 2, 1, 0, 0, 0, 2, 0, 1, w4, 0, 2, 0)
    tmp_ws = np.zeros(lib.gml_layer_workspace_bytes_chain(m, n1, k, tile) + 64, np.uint8)
    tmp_a = np.zeros((m, k), np.int8)
    assert lib.gml_layer_prepare_chain(ctypes.byref(Plan()), ptr(tmp_ws), 0, ctypes.byref(info_no_chain),
                                       ptr(tmp_a), k, ptr(b1), n1, m, n1, k, ctypes.byref(rq1)) == 22

    ws1_sz = lib.gml_layer_workspace_bytes_chain(m, n1, k, tile)
    ws2_sz = lib.gml_layer_workspace_bytes(m, n2, n1, tile)
    al = 64
    ws2_off = -(-ws1_sz // al) * al
    mem = np.full(ws2_off + ws2_sz + 128, 0xAA, np.uint8)   # dirty memory verifies [n1, kp(n1)) tail zeroing
    plan1, plan2 = Plan(), Plan()
    prep1 = lib.gml_layer_prepare_chain_w4 if w4 else lib.gml_layer_prepare_chain
    dummy_a2 = np.zeros((m, n1), np.int8)

    for step in range(2):
        a1 = rng.integers(-128, 128, (m, k)).astype(np.int8)
        if step == 0:
            assert prep1(ctypes.byref(plan1), ptr(mem), 0, ctypes.byref(info), ptr(a1), k, ptr(b1), n1,
                         m, n1, k, ctypes.byref(rq1)) == 0
            ws2_slice = mem[ws2_off:]
            assert lib.gml_layer_prepare(ctypes.byref(plan2), ptr(ws2_slice), ws2_off, ctypes.byref(info),
                                         ptr(dummy_a2), n1, ptr(b2), n2, m, n2, n1, ctypes.byref(rq2)) == 0
            assert lib.gml_layer_bind_chained_input(ctypes.byref(plan2), ctypes.byref(plan1), 0,
                                                    ctypes.byref(info)) == 0
            # Poison plan2's unused local A buffer to prove Layer 2 reads directly from plan1's C!
            mem[ws2_off:ws2_off + plan2.b_off] = 0x5A
        else:
            assert lib.gml_layer_prepare_input(ctypes.byref(plan1), ptr(mem), ctypes.byref(info),
                                               ptr(a1), k, m, k) == 0

        s1 = GemmletCore(mem, bytes(plan1.prog[:plan1.prog_len]), Params(tile=tile)).run()
        assert s1.error == 0
        c1_out = np.full((m, n1 + 3), 0x77, np.uint8)
        lib.gml_layer_finish_chain(ctypes.byref(plan1), ptr(mem), ptr(c1_out), n1 + 3, m, n1, tile)
        want1 = requant.requantize(reference(a1, b1), e1["bias"], e1["m0"], np.clip(e1["shift"], -31, 30),
                                   e1["zp"], e1["act_min"], e1["act_max"], "double")
        assert np.array_equal(c1_out[:, :n1].view(np.int8), want1) and np.all(c1_out[:, n1:] == 0x77)

        s2 = GemmletCore(mem, bytes(plan2.prog[:plan2.prog_len]), Params(tile=tile)).run()
        assert s2.error == 0
        c2_out = np.zeros((m, n2), np.uint8)
        lib.gml_layer_finish(ctypes.byref(plan2), ptr(mem[ws2_off:]), ptr(c2_out), n2, m, n2)
        want2 = requant.requantize(reference(want1, b2), e2["bias"], e2["m0"], np.clip(e2["shift"], -31, 30),
                                   e2["zp"], e2["act_min"], e2["act_max"], "single")
        assert np.array_equal(c2_out.view(np.int8), want2)


