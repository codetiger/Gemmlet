# SPDX-FileCopyrightText: 2026 Harishankar Narayanan
# SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
"""Coverage-guided fuzzer regression test (T5.1)."""
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "tools"))
import fuzz_cov  # noqa: E402
from gemmlet import isa  # noqa: E402


def test_coverage_guided_fuzzer_hits_all_error_codes_and_profiles():
    res = fuzz_cov.run_campaign(iters=250, seed=7)
    want_errs = {0, isa.ERR_OPCODE, isa.ERR_CFG_REG, isa.ERR_LOOP, isa.ERR_CFG_LOOP,
                 isa.ERR_PC, isa.ERR_ALIGN, isa.ERR_CFG_VAL, isa.ERR_OPERAND}
    assert want_errs.issubset(set(res["errors_seen"]))
    assert res["corpus_size"] >= 25
    assert res["coverage_tuples"] >= 120
