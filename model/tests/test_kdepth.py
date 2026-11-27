# SPDX-FileCopyrightText: 2026 Harishankar Narayanan
# SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
"""k-depth D (Params.k_depth, model study E2; not in the RTL): each cell sums D products per beat.
Results stay bit-exact for every shape, port mode and walk. A full-tile beat is T*T*D MACs, and
D = 1 is the unchanged core."""
import numpy as np
import pytest

from gemmlet.core import Params, run_gemm, reference
from gemmlet.packing import kp

SHAPES = [(1, 1, 1), (5, 3, 7), (8, 8, 8), (25, 13, 37), (4, 8, 100), (16, 5, 64), (1, 32, 129)]


@pytest.mark.parametrize("depth", [2, 4, 8])
@pytest.mark.parametrize("tile", [4, 8])
@pytest.mark.parametrize("extra", [{}, dict(shared_port=True), dict(walk_cols=True)], ids=["split", "shared", "walk"])
def test_bit_exact(depth, tile, extra):
    rng = np.random.default_rng(depth * 100 + tile)
    for m, n, k in SHAPES:
        a = rng.integers(-128, 128, (m, k), dtype=np.int8)
        b = rng.integers(0, 256, (k, n), dtype=np.uint8)
        c, s = run_gemm(a, b, Params(tile=tile, k_depth=depth, **extra))
        assert s.error == 0
        assert np.array_equal(c, reference(a, b)), (m, n, k)


def test_beats_and_port():
    a = np.ones((64, 64), np.int8)
    b = np.ones((64, 64), np.int8)
    for depth in (1, 2, 4):
        p = Params(k_depth=depth)
        assert p.port_bytes == 16 * depth                 # balanced: 2*T*D bytes
        _, s = run_gemm(a, b, p)
        assert s.peak_macs == 64 * depth
        assert s.beats == 64 * 64 * 64 // (64 * depth)    # every beat a full T x T x D tile
        assert s.read_bytes == 2 * 8 * 64 * 64            # bytes per MAC do not depend on D


def test_padding_and_limits():
    assert kp(9, 1) == 16 and kp(9, 4) == 32 and kp(64, 8) == 64
    with pytest.raises(ValueError):
        Params(k_depth=3)
    with pytest.raises(ValueError):
        Params(k_depth=2, b_int4=True)
