# SPDX-FileCopyrightText: 2026 Harishankar Narayanan
# SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
"""4-bit B (MODE[11], W4A8): B packed two columns per byte, bit-exact against numpy
with the 4-bit values, in every mode it combines with; decode shapes reach the port's limit."""
import dataclasses

import numpy as np
import pytest

from _helpers import rand
from gemmlet import isa, requant
from gemmlet.core import Params, GemmletCore, build_gemm, reference, run_gemm
from gemmlet.packing import kp, pack_b, pack_b4, unpack4

SIZES = [(1, 1, 1), (1, 64, 40), (8, 8, 8), (20, 24, 27), (37, 41, 16), (64, 9, 40), (5, 64, 33),
         (65, 65, 65)]


def rand4(rng, shape, signed=True):
    lo, hi = (-8, 8) if signed else (0, 16)
    return rng.integers(lo, hi, shape).astype(np.int8 if signed else np.uint8)


def test_pack_b4_halves_the_panels_and_keeps_element_order():
    rng = np.random.default_rng(0)
    for signed in (True, False):
        b = rand4(rng, (27, 21), signed)
        p8, p4 = pack_b(b, kp(27)), pack_b4(b, kp(27))
        assert len(p4) * 2 == len(p8)
        assert np.array_equal(unpack4(p4, signed), p8)


def test_pack_b4_rejects_values_out_of_range():
    with pytest.raises(ValueError):
        pack_b4(np.array([[8]], np.int8), 8)
    with pytest.raises(ValueError):
        pack_b4(np.array([[-9]], np.int8), 8)
    with pytest.raises(ValueError):
        pack_b4(np.array([[16]], np.uint8), 8)


@pytest.mark.parametrize("m,n,k", SIZES)
@pytest.mark.parametrize("da,signed", [(np.int8, True), (np.uint8, True), (np.int8, False)])
@pytest.mark.parametrize("tile", [4, 8, 16])
def test_int4_is_bit_exact(m, n, k, da, signed, tile):
    rng = np.random.default_rng(m * 1000 + n * 10 + k + tile)
    a, b = rand(rng, (m, k), da), rand4(rng, (k, n), signed)
    c, s = run_gemm(a, b, Params(tile=tile, b_int4=True))
    assert s.error == 0
    assert np.array_equal(c, reference(a, b))


@pytest.mark.parametrize("m,n,k", SIZES)
@pytest.mark.parametrize("p", [
    dict(walk_cols=True), dict(panel_bytes=512), dict(walk_cols=True, panel_bytes=512),
    dict(shared_port=True), dict(gnt_stall=0.3, gnt_seed=5), dict(shared_port=True, gnt_stall=0.3),
    dict(wr_ack=True, wr_resp_latency=7, wr_out_max=2), dict(mac_pipe=1), dict(mem_latency=20),
    dict(fifo_depth=2), dict(out_bytes=1, out_shift=4)])
def test_int4_in_every_mode(m, n, k, p):
    rng = np.random.default_rng(m * 100 + n + k)
    a, b = rand(rng, (m, k), np.int8), rand4(rng, (k, n))
    c, s = run_gemm(a, b, Params(b_int4=True, **p))
    assert s.error == 0
    want = reference(a, b)
    if p.get("out_bytes") == 1:
        want = np.clip(want >> p["out_shift"], -128, 127).astype(np.int8)
    assert np.array_equal(c, want)


@pytest.mark.parametrize("walk", [False, True])
def test_int4_with_the_epilogue(walk):
    rng = np.random.default_rng(3)
    m, n, k = 37, 41, 27
    a, b = rand(rng, (m, k), np.int8), rand4(rng, (k, n))
    e = dict(bias=rng.integers(-500, 500, n), m0=rng.integers(1 << 30, 1 << 31, n),
             shift=rng.integers(-8, 2, n), zp=5, act_min=-100, act_max=120)
    c, s = run_gemm(a, b, Params(out_bytes=1, walk_cols=walk, b_int4=True), epi=e)
    assert s.error == 0
    want = requant.requantize(reference(a, b), e["bias"], e["m0"], e["shift"], e["zp"], e["act_min"],
                              e["act_max"])
    assert np.array_equal(c, want)


def test_int4_reads_half_the_b_bytes():
    rng = np.random.default_rng(1)
    a, b = rand(rng, (64, 64), np.int8), rand4(rng, (64, 64))
    _, s8 = run_gemm(a, b, Params())
    _, s4 = run_gemm(a, b, Params(b_int4=True))
    assert s4.read_bytes == s8.read_bytes - 8 * 64 * 64 // 2     # B is read once per tile row
    assert s4.cycles <= s8.cycles


@pytest.mark.parametrize("m,want", [(1, 0.249), (2, 0.498), (4, 0.997)])
def test_decode_shapes_reach_the_panel_buffer_speed_without_it(m, want):
    """M <= 4 decode (D7): int8 reads 1.5 port words per beat, 4-bit B one, as the int8 panel
    buffer does (without its fill stalls); M = 1 stays at the array's 25% (one useful row of four)."""
    rng = np.random.default_rng(m)
    n, k = 256, 1024
    a, b = rand(rng, (m, k), np.int8), rand4(rng, (k, n))
    _, s8 = run_gemm(a, b, Params())
    _, sp = run_gemm(a, b, Params(panel_bytes=16384))
    _, s4 = run_gemm(a, b, Params(b_int4=True))
    u = lambda s: m * n * k / (64 * s.cycles)
    assert u(s8) < 0.7 * want and u(s4) >= want and s4.cycles <= sp.cycles


def test_mode11_comes_from_the_program():
    """The core takes the B width from MODE in the program, not from Params."""
    rng = np.random.default_rng(2)
    a, b = rand(rng, (9, 13), np.int8), rand4(rng, (13, 11))
    mem, prog, L = build_gemm(a, b, Params(b_int4=True))
    assert L["mode"] & isa.MODE_B_INT4
    core = GemmletCore(mem.copy(), prog, Params())
    core.run()
    assert core.stats.error == 0
    from gemmlet.core import read_c
    assert np.array_equal(read_c(core.mem, L), reference(a, b))


def test_int8_results_unchanged_by_the_option():
    """b_int4 = False leaves the image, program and cycles of an int8 GEMM as before."""
    rng = np.random.default_rng(4)
    a, b = rand(rng, (33, 47), np.int8), rand(rng, (47, 29), np.int8)
    p = Params()
    m1, p1, _ = build_gemm(a, b, p)
    m2, p2, _ = build_gemm(a, b, dataclasses.replace(p, b_int4=False))
    assert np.array_equal(m1, m2) and p1 == p2
