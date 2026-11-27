# SPDX-FileCopyrightText: 2026 Harishankar Narayanan
# SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
"""Seeded random programs (programs.fuzz_program): the model never crashes or deadlocks. Every
program ends with a halt or one of the spec's error codes (spec 6.4); the RTL regression runs the
same generator (t8_fuzz, t8_fuzz_panel_shared, t4_fuzz) and compares the two cycle for cycle."""
import numpy as np
import pytest

from gemmlet import isa
from gemmlet.core import Params, GemmletCore, build_gemm
from gemmlet.programs import fuzz_program

CONFIGS = [dict(), dict(fifo_depth=2, mac_queue_depth=2), dict(shared_port=True), dict(panel_bytes=512),
           dict(wr_ack=True, wr_resp_latency=5, wr_out_max=2), dict(mac_pipe=1, shared_port=True, panel_bytes=512),
           dict(tile=4), dict(tile=16)]
SIZES = [(20, 24, 27), (9, 17, 33), (64, 16, 40), (1, 64, 64), (37, 41, 16), (8, 8, 8), (3, 5, 7)]
CODES = {isa.ERR_NONE, isa.ERR_OPCODE, isa.ERR_CFG_REG, isa.ERR_LOOP, isa.ERR_CFG_LOOP, isa.ERR_PC,
         isa.ERR_ALIGN, isa.ERR_CFG_VAL, isa.ERR_OPERAND}


@pytest.mark.parametrize("block", range(8))
def test_fuzz_programs_always_end(block):
    seen = set()
    for seed in range(block * 300, block * 300 + 300):
        kw = CONFIGS[seed % len(CONFIGS)]
        m, n, k = SIZES[(seed // len(CONFIGS)) % len(SIZES)]
        rng = np.random.default_rng(seed)
        a = rng.integers(-128, 128, (m, k)).astype(np.int8)
        b = rng.integers(-128, 128, (k, n)).astype(np.int8)
        epi = dict(bias=rng.integers(-500, 500, n), m0=rng.integers(1 << 30, 1 << 31, n),
                   shift=rng.integers(-8, 2, n), zp=0)
        mem, _, layout = build_gemm(a, b, Params(prog_bytes=128, out_bytes=1, **kw), epi=epi)
        p = Params(prog_bytes=128, gnt_stall=0.3 if seed % 3 == 0 else 0.0, gnt_seed=seed,
                   mem_latency=1 + seed % 5, **kw)
        s = GemmletCore(mem, fuzz_program(seed, layout, 128), p).run(max_cycles=300_000)
        assert s.error in CODES, (seed, s.error)
        seen.add(s.error)
    assert isa.ERR_NONE in seen and isa.ERR_OPERAND in seen     # the generator reaches both ends
