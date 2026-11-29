# SPDX-FileCopyrightText: 2026 Harishankar Narayanan
# SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
"""Tests for v0.3 P0 core model extensions:
  - T3.14: LOAD_C (opcode 0xA, C += A x B and bounded-SRAM K-splitting with int32 / int8 / epilogue)
  - T3.1:  k_depth = 2 (128 MACs/cycle at T = 8, 256-bit port, including TFLite epilogue & LOAD_C)
  - T3.7b: mac_pipe = 3 (3-stage MAC pipeline timing & bit-exactness)
"""
import numpy as np
import pytest

from _helpers import rand
from gemmlet import isa, requant
from gemmlet.core import GemmletCore, Params, build_gemm, read_c, reference, run_gemm


@pytest.mark.parametrize("tile", [4, 8, 16])
@pytest.mark.parametrize("banks,shared", [(2, False), (2, True), (1, True)])
@pytest.mark.parametrize("walk_cols", [False, True])
@pytest.mark.parametrize("m,n,k", [(1, 1, 8), (5, 7, 13), (8, 8, 0), (13, 19, 25), (16, 16, 32)])
def test_load_c_int32_accumulate(tile, banks, shared, walk_cols, m, n, k):
    rng = np.random.default_rng(100 + tile + m * 7 + n * 3 + k)
    a = rand(rng, (m, k), np.int8)
    b = rand(rng, (k, n), np.int8)
    c0 = rng.integers(-50_000, 50_000, size=(m, n), dtype=np.int32)
    p = Params(tile=tile, banks=banks, shared_port=shared, walk_cols=walk_cols,
               gnt_stall=0.25 if shared else 0.0, gnt_seed=17, load_c=True)
    c, s = run_gemm(a, b, p, c_init=c0)
    assert s.error == 0
    assert s.ldc_reads > 0
    assert np.array_equal(c, reference(a, b, c_init=c0))


@pytest.mark.parametrize("rounding", ["double", "single"])
@pytest.mark.parametrize("walk_cols", [False, True])
def test_load_c_k_splitting_with_tflite_epilogue(rounding, walk_cols):
    """Split K = 53 across 3 chunks (20 + 20 + 13), accumulating int32 in chunks 0..1 and running
    the hardware MODE[9] TFLite epilogue on chunk 2: bit-exact against a single full-K run."""
    rng = np.random.default_rng(42)
    m, n, k = 19, 21, 53
    a = rand(rng, (m, k), np.int8)
    b = rand(rng, (k, n), np.int8)
    epi = dict(
        bias=rng.integers(-1000, 1000, size=n, dtype=np.int32),
        m0=rng.integers(1 << 29, (1 << 31) - 1, size=n, dtype=np.int32),
        shift=rng.integers(-10, -4, size=n, dtype=np.int32),
        zp=-12, act_min=-120, act_max=110, rounding=rounding,
    )
    p_full = Params(out_bytes=1, walk_cols=walk_cols, load_c=True)
    c_ref, s_ref = run_gemm(a, b, p_full, epi=epi)
    assert s_ref.error == 0

    # Chunked execution: chunk 0 (ZERO_C, int32), chunk 1 (LOAD_C, int32), chunk 2 (LOAD_C, MODE[9] int8)
    p_i32 = Params(out_bytes=4, walk_cols=walk_cols, load_c=True)
    acc, s0 = run_gemm(a[:, :20], b[:20, :], p_i32)
    assert s0.error == 0
    acc, s1 = run_gemm(a[:, 20:40], b[20:40, :], p_i32, c_init=acc)
    assert s1.error == 0
    c_chunked, s2 = run_gemm(a[:, 40:], b[40:, :], p_full, epi=epi, c_init=acc)
    assert s2.error == 0
    assert np.array_equal(c_chunked, c_ref)


def test_load_c_disabled_raises_err_opcode():
    rng = np.random.default_rng(5)
    a, b = rand(rng, (8, 8), np.int8), rand(rng, (8, 8), np.int8)
    c0 = np.ones((8, 8), dtype=np.int32)
    p = Params(load_c=False)
    mem, prog, _ = build_gemm(a, b, p, c_init=c0)
    s = GemmletCore(mem, prog, p).run()
    assert s.error == isa.ERR_OPCODE


def test_load_c_misaligned_c_base_or_cld_is_err_align():
    rng = np.random.default_rng(6)
    a, b = rand(rng, (8, 8), np.int8), rand(rng, (8, 8), np.int8)
    c0 = np.ones((8, 8), dtype=np.int32)
    p = Params(load_c=True)
    mem, _, L = build_gemm(a, b, p, c_init=c0)
    bad_prog = isa.gemm_config(L["a_base"], L["b_base"], L["c_base"] + 4, L["c_ld"], 8, 8, 8, L["mode"]) + isa.gemm_acc_kernel()
    assert GemmletCore(mem.copy(), bad_prog, p).run().error == isa.ERR_ALIGN


@pytest.mark.parametrize("tile", [4, 8])
@pytest.mark.parametrize("m,n,k", [(1, 8, 16), (5, 9, 17), (16, 16, 32), (13, 21, 33)])
def test_k_depth_2_with_epilogue_and_load_c(tile, m, n, k):
    rng = np.random.default_rng(200 + tile + m * 5 + n * 3 + k)
    a = rand(rng, (m, k), np.int8)
    b = rand(rng, (k, n), np.int8)
    c0 = rng.integers(-10_000, 10_000, size=(m, n), dtype=np.int32)
    p_i32 = Params(tile=tile, k_depth=2, panel_bytes=4 * tile * 16, load_c=True)
    c, s = run_gemm(a, b, p_i32, c_init=c0)
    assert s.error == 0
    assert np.array_equal(c, reference(a, b, c_init=c0))

    epi = dict(
        bias=rng.integers(-500, 500, size=n, dtype=np.int32),
        m0=rng.integers(1 << 29, (1 << 31) - 1, size=n, dtype=np.int32),
        shift=rng.integers(-9, -4, size=n, dtype=np.int32),
        zp=5, act_min=-128, act_max=127, rounding="double",
    )
    p_epi = Params(tile=tile, k_depth=2, out_bytes=1, walk_cols=True, load_c=True)
    ce, se = run_gemm(a, b, p_epi, epi=epi, c_init=c0)
    assert se.error == 0
    ref_epi = requant.requantize(reference(a, b, c_init=c0).astype(np.int64),
                                 epi["bias"], epi["m0"], epi["shift"], 5, -128, 127, "double")
    assert np.array_equal(ce, ref_epi)


def test_k_depth_2_rejects_int4_and_chain_in_mode():
    rng = np.random.default_rng(9)
    a, b = rand(rng, (8, 16), np.int8), rand(rng, (16, 8), np.int8)
    p = Params(k_depth=2)
    mem, _, L = build_gemm(a, b, p)
    for bad_bit in (isa.MODE_B_INT4, isa.MODE_OUT_INT8 | isa.MODE_CHAIN_C):
        prog = isa.gemm_config(L["a_base"], L["b_base"], L["c_base"], L["c_ld"], 16, 8, 8, bad_bit) + isa.gemm_kernel()
        assert GemmletCore(mem.copy(), prog, p).run().error == isa.ERR_CFG_VAL


@pytest.mark.parametrize("m,n,k", [(8, 8, 8), (8, 8, 32), (16, 16, 16), (13, 15, 21)])
def test_mac_pipe_3_matches_reference_and_pipeline_timing(m, n, k):
    rng = np.random.default_rng(300 + m + n + k)
    a, b = rand(rng, (m, k), np.int8), rand(rng, (k, n), np.int8)
    c2, s2 = run_gemm(a, b, Params(mac_pipe=2))
    c3, s3 = run_gemm(a, b, Params(mac_pipe=3))
    assert s3.error == 0
    assert np.array_equal(c3, reference(a, b))
    assert np.array_equal(c3, c2)
    # Last tile's drain waits 1 extra cycle for the 3-stage MAC pipeline
    assert s3.cycles >= s2.cycles and s3.cycles <= s2.cycles + 4
