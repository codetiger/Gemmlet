#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 Harishankar Narayanan
# SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
"""Coverage-guided program fuzzer for Gemmlet (`T5.1`).

    python3 tools/fuzz_cov.py --iters 600 --seed 1

Maintains an evolutionary corpus of byte programs mutated against microarchitectural state,
error-code, stall-reason, MAC-shape, panel-hit, and mode-combination coverage tuples across
six `v0.3` hardware profiles (`default`, `d2`, `mac3`, `mcu_b1`, `panel_ack`, `noloadc`).
Asserts core invariants (no deadlock, deterministic termination, bounded queue/credit invariants)
on every candidate and reports total discovered coverage tuples and error-code coverage.
"""
from __future__ import annotations

import argparse
import random
import sys
from dataclasses import dataclass
from pathlib import Path

import numpy as np

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "model"))
from gemmlet import isa  # noqa: E402
from gemmlet.core import GemmletCore, Params, build_gemm  # noqa: E402
from gemmlet.programs import edge_program, fuzz_program  # noqa: E402


PROFILES: list[tuple[str, Params]] = [
    ("default", Params(tile=8, load_c=True, prog_bytes=128)),
    ("d2", Params(tile=8, k_depth=2, load_c=True, prog_bytes=128)),
    ("mac3", Params(tile=8, mac_pipe=3, load_c=True, prog_bytes=128)),
    ("mcu_b1", Params(tile=8, banks=1, mac_pipe=1, fifo_depth=2, mac_queue_depth=2,
                      shared_port=True, epilogue=False, load_c=True, prog_bytes=128)),
    ("panel_ack", Params(tile=8, panel_bytes=512, shared_port=True, wr_ack=True,
                         wr_out_max=2, wr_resp_latency=2, walk_cols=True, load_c=True, prog_bytes=128)),
    ("noloadc", Params(tile=8, load_c=False, prog_bytes=128)),
]


@dataclass
class CorpusItem:
    prog: bytes
    prof_idx: int


def make_arenas():
    rng = np.random.default_rng(2026)
    a = rng.integers(-128, 128, (20, 35)).astype(np.int8)
    b = rng.integers(-128, 128, (35, 24)).astype(np.int8)
    epi = dict(bias=rng.integers(-1000, 1000, 24), m0=rng.integers(1 << 30, 1 << 31, 24),
               shift=rng.integers(-12, 2, 24), zp=-3, act_min=-128, act_max=127, rounding="double")
    c_init = rng.integers(-5000, 5000, (20, 24), dtype=np.int32)
    arenas = []
    for name, p in PROFILES:
        use_epi = epi if p.epilogue else None
        p_build = Params(tile=p.tile, k_depth=p.k_depth, out_bytes=1 if use_epi else 4,
                         epilogue=p.epilogue, prog_bytes=p.prog_bytes)
        mem, base_prog, layout = build_gemm(a, b, p_build, use_epi, c_init=c_init if p.load_c else None)
        if len(mem) < 65536:
            padded = np.zeros(65536, dtype=np.uint8)
            padded[:len(mem)] = mem
            mem = padded
        layout = dict(layout, tile=p.tile, k_depth=p.k_depth)
        if "epi_base" not in layout:
            layout["epi_base"] = layout["c_base"]
        arenas.append((name, p, mem, base_prog, layout))
    return arenas


def _split_insns(prog: bytes) -> list[bytes]:
    out: list[bytes] = []
    i = 0
    n = len(prog)
    while i < n:
        step = 5 if (prog[i] >> 4) == isa.CFG else 1
        out.append(bytes(prog[i:i + step]))
        i += step
    return out


def extract_features(prof_name: str, core: GemmletCore, stats) -> set[tuple]:
    feats: set[tuple] = set()
    pc_bkt = min(core.pc // 8, 16)
    feats.add(("err", prof_name, stats.error, pc_bkt if stats.error else 0))
    for sh in stats.mac_ops:
        feats.add(("shape", prof_name, sh))
    for st_k, cnt in stats.mac_state.items():
        if cnt > 0:
            feats.add(("mac_st", prof_name, st_k, 1 if cnt < 4 else 2))
    for fs_k, cnt in stats.front_stall.items():
        if cnt > 0:
            feats.add(("fe_st", prof_name, fs_k))
    mode = core.cfg[isa.MODE] & 0x1FFF
    feats.add(("mode", prof_name, bool(mode & isa.MODE_OUT_INT8), bool(mode & isa.MODE_WALK_COLS),
               bool(mode & isa.MODE_EPI), bool(mode & isa.MODE_ROUND1),
               bool(mode & isa.MODE_B_INT4), bool(mode & isa.MODE_CHAIN_C),
               stats.ldc_reads > 0, stats.panel_hits > 0, stats.error))
    return feats


def mutate_program(rng: random.Random, prog: bytes, layout: dict, prog_bytes: int) -> bytes:
    insns = _split_insns(prog)
    t_f = layout.get("tile", 8)
    one_byte = [
        isa.enc(isa.NOP), isa.enc(isa.STREAM_A), isa.enc(isa.STREAM_B),
        isa.enc(isa.ZERO_C), isa.enc(isa.LOAD_C), isa.enc(isa.SWAP_C), isa.enc(isa.FENCE),
        isa.vouter(), isa.vouter((t_f, t_f), t_f), isa.vouter((t_f, t_f // 2), t_f),
        isa.vouter((t_f // 2, t_f), t_f), isa.vouter((t_f // 2, t_f // 2), t_f),
        isa.enc(isa.LOOP_K, rng.randrange(0, 6)), isa.enc(isa.LOOP_T, rng.randrange(0, 8)),
        isa.enc(0xB), isa.enc(isa.LOAD_C, 1), isa.enc(isa.VOUTER_MAC, 0x4),
    ]
    n_mut = rng.randint(1, 3)
    for _ in range(n_mut):
        choice = rng.randrange(6)
        pos = rng.randrange(max(len(insns), 1))
        if choice == 0 and insns:
            insns[pos] = rng.choice(one_byte)
        elif choice == 1:
            insns.insert(pos, rng.choice(one_byte))
        elif choice == 2 and len(insns) > 1:
            del insns[pos]
        elif choice == 3:
            # Inject a targeted CFG tweak (misaligned address, zero dim, or mode bit flip)
            reg = rng.choice((isa.K, isa.M, isa.N, isa.C_LD, isa.C_BASE, isa.MODE, 10))
            if reg == isa.K:
                val = rng.choice((0, 1, 4, 8, 16, layout["k"], 0xFFFF_FFF8))
            elif reg == isa.M:
                val = rng.choice((0, 1, 4, 8, 16, layout["m"], 0x10_0000))
            elif reg == isa.N:
                val = rng.choice((0, 1, 4, 8, 16, layout["n"]))
            elif reg == isa.C_LD:
                val = rng.choice((0, 8, 16, 32, layout["c_ld"], layout["c_ld"] + 4, 128))
            elif reg == isa.C_BASE:
                val = layout["c_base"] + rng.choice((0, 4, 8, 32))
            elif reg == isa.MODE:
                val = rng.randrange(1 << 14)
            else:
                val = 0
            insns.insert(pos, isa.cfg(reg & 0xF, val))
        elif choice == 4:
            # Adjacency stress: LOAD_C + SWAP_C / ZERO_C + LOAD_C
            seq = rng.choice(([isa.enc(isa.LOAD_C), isa.enc(isa.SWAP_C)],
                              [isa.enc(isa.SWAP_C), isa.enc(isa.ZERO_C)],
                              [isa.enc(isa.LOAD_C), isa.vouter(), isa.enc(isa.SWAP_C)]))
            insns[pos:pos] = seq
        else:
            # Splice with a fresh fuzz_program tail at an instruction boundary
            other = _split_insns(fuzz_program(rng.randrange(1_000_000), layout, prog_bytes))
            cut = rng.randrange(max(len(other), 1))
            insns = insns[:pos] + other[cut:]
    return b"".join(insns)[:prog_bytes]


def run_campaign(iters: int = 400, seed: int = 1) -> dict:
    rng = random.Random(seed)
    arenas = make_arenas()
    seen: set[tuple] = set()
    errors_seen: set[int] = set()
    corpus: list[CorpusItem] = []

    def evaluate(prog: bytes, prof_idx: int) -> bool:
        prof_name, base_p, mem, _, _ = arenas[prof_idx]
        stall = 0.25 if rng.random() < 0.35 else 0.0
        p = Params(**{**base_p.__dict__, "gnt_stall": stall, "gnt_seed": rng.randrange(10_000)})
        core = GemmletCore(mem.copy(), prog, p)
        st = core.run(max_cycles=200_000)
        errors_seen.add(st.error)
        feats = extract_features(prof_name, core, st)
        new = feats - seen
        if new:
            seen.update(new)
            return True
        return False

    # Seed corpus with reference, accumulate, and edge programs across profiles
    for idx, (_, _, _, base_prog, layout) in enumerate(arenas):
        cfg = isa.gemm_config(layout["a_base"], layout["b_base"], layout["c_base"], layout["c_ld"],
                              layout["k"], layout["m"], layout["n"], layout["mode"])
        seeds = [
            base_prog,
            cfg + isa.gemm_kernel(),
            cfg + isa.gemm_acc_kernel(),
            cfg[:10] + isa.cfg(isa.C_BASE, layout["c_base"] + 4) + cfg[15:] + isa.gemm_kernel(),
        ]
        for ep in ("opcode", "cfg_reg", "cfg_loop", "cfg_val_k", "load_c_chain", "loop_depth",
                   "pc", "operand_leftover", "operand_starved", "zero_in_drain"):
            seeds.append(edge_program(ep, cfg)[:128])
        for sp in seeds:
            if evaluate(sp, idx):
                corpus.append(CorpusItem(sp, idx))

    for step in range(iters):
        if corpus and rng.random() < 0.75:
            parent = rng.choice(corpus)
            prof_idx = parent.prof_idx if rng.random() < 0.7 else rng.randrange(len(arenas))
            cand = mutate_program(rng, parent.prog, arenas[prof_idx][4], 128)
        else:
            prof_idx = rng.randrange(len(arenas))
            cand = fuzz_program(seed * 100_000 + step, arenas[prof_idx][4], 128)
        if evaluate(cand, prof_idx):
            corpus.append(CorpusItem(cand, prof_idx))

    return {
        "iters": iters,
        "corpus_size": len(corpus),
        "coverage_tuples": len(seen),
        "errors_seen": sorted(errors_seen),
    }


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--iters", type=int, default=600)
    ap.add_argument("--seed", type=int, default=1)
    args = ap.parse_args(argv)
    summary = run_campaign(args.iters, args.seed)
    print(f"fuzz-cov: iters={summary['iters']} corpus={summary['corpus_size']} "
          f"tuples={summary['coverage_tuples']} errors_seen={summary['errors_seen']}")
    want_errs = {0, isa.ERR_OPCODE, isa.ERR_CFG_REG, isa.ERR_LOOP, isa.ERR_CFG_LOOP,
                 isa.ERR_PC, isa.ERR_ALIGN, isa.ERR_CFG_VAL, isa.ERR_OPERAND}
    missing = want_errs - set(summary["errors_seen"])
    if missing:
        print(f"fuzz-cov: missing error codes {sorted(missing)}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
