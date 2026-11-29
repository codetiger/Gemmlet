# SPDX-FileCopyrightText: 2026 Harishankar Narayanan
# SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
"""RTL regression: build gml_top with Verilator for each configuration and run the cocotb cases.

    python3 -m pytest verif -q                 # all configurations
    python3 -m pytest verif -q -k t8_default   # one configuration

Each configuration is built once (build/rtl/<name>), then its cases run in one simulation.
"""
import itertools
import json
import os
import subprocess
import sys
import zlib
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[1]
SOURCES = [ROOT / line for line in (ROOT / "rtl" / "files.f").read_text().split()]
sys.path.insert(0, str(ROOT / "verif" / "tb"))     # the runner passes sys.path to the simulator


def case(m, n, k, a="s8", b="s8", seed=None, lat=2, stall=0.0):
    if seed is None:
        seed = zlib.crc32(f"{m},{n},{k},{a},{b},{lat},{stall}".encode()) % 10_000    # deterministic across runs
    return dict(m=m, n=n, k=k, a=a, b=b, seed=seed, lat=lat, stall=stall)


def edge_cases(t, ks):
    h = t // 2
    sizes = sorted({1, h, h + 1, t, t + 1, t + h + 1})
    out = []
    for i, (m, n, k) in enumerate(itertools.product(sizes, sizes, ks)):
        out.append(case(m, n, k, a="s8" if i % 3 else "u8", b="u8" if i % 4 == 1 else "s8"))
    return out


def signedness(t):
    return [case(t + 5, 2 * t + 3, 40, a, b) for a, b in itertools.product(("s8", "u8"), repeat=2)]


# bench/e2e engine layers: network -> op index -> GEMM m, n, k
LAYERS = {
    "dscnn": {0: (125, 64, 40), 2: (125, 64, 64), 4: (125, 64, 64), 6: (125, 64, 64), 8: (125, 64, 64),
              11: (1, 12, 64)},
    "resnet8": {0: (1024, 16, 27), 1: (1024, 16, 144), 2: (1024, 16, 144), 4: (256, 32, 144), 5: (256, 32, 288),
                6: (256, 32, 16), 8: (64, 64, 288), 9: (64, 64, 576), 10: (64, 64, 32), 14: (1, 10, 64)},
}


def layer(net, op, seed, t, lat=2, stall=0.0, walk=None):
    """A real network layer (TFLite weights, activations and quantization) on the epilogue; the walk is
    the driver's choice (columns with more than one tile row) unless given."""
    m, n, k = LAYERS[net][op]
    return dict(m=m, n=n, k=k, a="s8", b="s8", seed=seed, lat=lat, stall=stall, epi=True, layer=[net, op, seed],
                walk=(m > t) if walk is None else walk)


def dscnn(op, seed, t, **kw):
    return layer("dscnn", op, seed, t, **kw)


def resnet8(op, seed, t, **kw):
    return layer("resnet8", op, seed, t, **kw)


def latency_sweep(t, lats=(1, 2, 3, 5, 8, 13)):
    return [case(t + 3, 2 * t + 1, 27, lat=lat) for lat in lats]


def fuzz(t, seeds, base=0):
    """Seeded random programs (model/gemmlet/programs.py fuzz_program) on images with an
    epilogue table: any MODE combination and mutated kernels, valid and illegal, compared with the
    model cycle for cycle (C is not checked against numpy). The images hold int8-size B panels, so
    the fuzzer's MODE[11] (4-bit B, half the bytes) also stays inside them."""
    sizes = [(t + 5, 2 * t + 3, 27), (t + 1, 2 * t + 1, 33), (8 * t, 2 * t, 40), (1, 8 * t, 64),
             (37, 41, 16), (t, t, t), (3, 5, 7)]
    return [dict(case(*sizes[s % len(sizes)], b=("s8", "u8")[s % 2], seed=s, lat=1 + s % 5,
                      stall=0.3 if s % 3 == 0 else 0.0), epi=True, fuzz=s) for s in range(base, base + seeds)]


def w4(cases):
    """The same cases with 4-bit B (MODE[11]): s8 -> s4 (int4), u8 -> u4."""
    return [dict(c, b={"s8": "s4", "u8": "u4"}[c["b"]]) for c in cases]


CONFIGS = {
    # name: (RTL parameters, model Params fields, cases)
    "t8_default": (
        dict(T=8),
        dict(tile=8),
        edge_cases(8, (1, 7, 8, 9, 33)) + signedness(8) + latency_sweep(8)
        + [case(64, 64, 64), case(60, 60, 60), case(64, 64, 8), case(64, 64, 16),
           case(1, 64, 64), case(64, 1, 64), case(3, 3, 3), case(20, 24, 27, "s8", "u8")]
        + [dict(c, shift=sh) for c, sh in zip(edge_cases(8, (1, 9)), itertools.cycle((0, 1, 6, 12, 31)))]
        + [dict(case(64, 64, 8), shift=5), dict(case(64, 64, 16), shift=6), dict(case(20, 24, 27, "s8", "u8"), shift=7)],
    ),
    "t8_shared_port": (
        dict(T=8, SHARED_PORT=1),
        dict(tile=8, shared_port=True),
        edge_cases(8, (9,)) + latency_sweep(8, (1, 2, 6)) + [case(64, 64, 64), case(32, 32, 8)]
        + [dict(case(20, 24, 27, stall=0.3), prog="starve_full")]
        + [dict(case(64, 64, 64), shift=8), dict(case(20, 24, 27), shift=6), dict(case(9, 13, 9), shift=4)],
    ),
    "t8_small_queues": (
        dict(T=8, FIFO_DEPTH=2, MACQ_DEPTH=2),
        dict(tile=8, fifo_depth=2, mac_queue_depth=2, stream_queue_depth=2),
        edge_cases(8, (9, 33)) + latency_sweep(8, (1, 2, 4, 9)) + [case(40, 40, 40)]
        # 4-bit B: a half-used QB word keeps its slot in a 2-deep FIFO
        + w4(latency_sweep(8, (1, 4, 9)) + [case(40, 40, 40), case(8, 64, 33, stall=0.4), case(1, 64, 64)])
        + [dict(case(20, 24, 27), prog="starve_full"), dict(case(20, 24, 27, b="s4", lat=3), prog="starve_full")],
    ),
    "t8_backpressure": (
        dict(T=8),
        dict(tile=8),
        [dict(c, stall=s) for c in edge_cases(8, (9, 33))[::3] for s in (0.3,)]
        + [case(m, n, k, lat=lat, stall=s) for (m, n, k) in ((20, 24, 27), (33, 17, 40), (64, 64, 32))
           for lat in (1, 2, 6) for s in (0.1, 0.5, 0.8)]
        + [dict(case(20, 24, 27, lat=2, stall=0.4), shift=6), dict(case(33, 17, 16, lat=3, stall=0.5), shift=5)],
    ),
    "t8_shared_backpressure": (
        dict(T=8, SHARED_PORT=1),
        dict(tile=8, shared_port=True),
        [case(m, n, k, lat=lat, stall=s) for (m, n, k) in ((20, 24, 27), (64, 64, 32), (9, 9, 9))
         for lat in (1, 3) for s in (0.2, 0.6)],
    ),
    "t8_reference_queues": (
        dict(T=8, FIFO_DEPTH=4, MACQ_DEPTH=3),
        dict(tile=8, fifo_depth=4, mac_queue_depth=3),
        edge_cases(8, (9,)) + latency_sweep(8, (1, 2, 3, 5)) + [case(64, 64, 64), case(256, 32, 288)],
    ),
    "t8_edge_cases": (
        # illegal programs stop with the model's error code at the model's cycle; ZERO_C in a
        # drain waits; K = 0 writes C = 0; M = 0 / N = 0 are no-ops; PROG writes while busy are ignored
        dict(T=8),
        dict(tile=8),
        [dict(case(20, 24, 27), prog=pr) for pr in
         ("opcode", "reserved_arg", "reserved_vouter", "reserved_zero_c", "reserved_load_c", "reserved_stream_a",
          "reserved_stream_b", "reserved_swap_c", "reserved_fence", "cfg_reg", "cfg_loop", "loop_depth", "loop_zero_body",
          "loop_nest_over", "second_loop_t", "pc", "pc_skip_loop", "cfg_val_k", "cfg_val_m",
          "cfg_val_mode", "chain_without_int8", "load_c_chain", "load_c_cld_int8", "cfg_val_cld",
          "walk_after_stream", "walk_before_stream",
          "operand_leftover", "operand_starved", "cfg_after_swap", "mode_after_swap",
          "zero_in_drain")]
        + [dict(case(4, 4, 8), prog="loop_t_in_k"), dict(case(3, 2, 5, stall=0.3), prog="loop_t_in_k")]
        # a MAC that waits for a finished operand while the other stream is blocked on a full FIFO
        + [dict(case(m, n, k, stall=st), prog="starve_full") for m, n, k, st in
           ((20, 24, 27, 0.0), (64, 64, 64, 0.0), (8, 8, 8, 0.0), (20, 24, 27, 0.4))]
        + [dict(case(14, 15, 27), prog="explicit_8x8"),
           dict(case(8, 4, 27), prog="explicit_8x4"),
           dict(case(4, 8, 27), prog="explicit_4x8"),
           dict(case(4, 4, 27), prog="explicit_4x4")]
        + [dict(case(20, 24, 27, lat=lat, stall=0.3), prog="zero_in_drain") for lat in (1, 4)]
        + [dict(case(20, 24, 27), misalign=f) for f in ("a_base", "b_base", "c_base", "c_ld")]
        + [dict(case(20, 24, 27), misalign="c_base", shift=6), dict(case(20, 24, 27), misalign="c_ld", shift=6),
           dict(case(20, 24, 27), misalign="c_base", shift=6, chain=True),
           dict(case(20, 24, 27), misalign="c_ld", shift=6, chain=True)]
        + [case(9, 13, 0), dict(case(9, 13, 0), shift=4), case(16, 16, 0, lat=3), case(1, 1, 0),
           case(0, 8, 8), case(8, 0, 8)]
        + [dict(case(64, 64, 64), prog_poke=True), dict(case(20, 24, 27, stall=0.4), prog_poke=True)]
        + [case(20, 24, 27)],                          # a normal run after the errors
    ),
    "t8_edge_shared": (
        dict(T=8, SHARED_PORT=1, WR_ACK=1, WR_OUT_MAX=2),
        dict(tile=8, shared_port=True, wr_ack=True, wr_out_max=2),
        [dict(case(20, 24, 27, lat=2, stall=0.3), prog=pr, wr_lat=3)
         for pr in ("opcode", "second_loop_t", "pc", "operand_leftover", "operand_starved",
                    "cfg_after_swap", "zero_in_drain")]
        + [dict(case(14, 15, 27, lat=2, stall=0.3), prog="explicit_8x8", wr_lat=3)]
        + [dict(case(20, 24, 27, lat=3), misalign="c_base", wr_lat=2),
           dict(case(9, 13, 0), wr_lat=1), dict(case(0, 8, 8), wr_lat=1)],
    ),
    "t8_mcu_custom": (
        dict(T=8, PERF=0, PROG_BYTES=120, MACQ_DEPTH=1),
        dict(tile=8, prog_bytes=120, mac_queue_depth=1, perf_off=True),
        [case(16, 16, 16), case(20, 24, 27, lat=3, stall=0.3),
         dict(case(20, 24, 27), prog="zero_in_drain"), dict(case(14, 15, 27), prog="explicit_8x8")],
    ),
    "t8_mcu": (
        # Ultra-compact single-bank RV32 TCM MCU profile (BANKS = 1, minimal queues, shared port, no epilogue)
        dict(T=8, BANKS=1, FIFO_DEPTH=2, MACQ_DEPTH=2, SHARED_PORT=1, EPI_LANES=0, PERF=0, ROOT_CG=1),
        dict(tile=8, banks=1, fifo_depth=2, mac_queue_depth=2, shared_port=True, epilogue=False, perf_off=True),
        edge_cases(8, (1, 9, 33))[::3] + latency_sweep(8, (1, 2, 5))
        + [case(64, 64, 8), case(64, 64, 16), case(64, 64, 64), case(20, 24, 27, lat=3, stall=0.4)]
        + w4([case(32, 32, 16), case(20, 24, 27, "u8", "u8", lat=2, stall=0.3)])
        + [dict(case(20, 24, 27), shift=6), dict(case(20, 24, 27), walk=True, shift=5),
           dict(case(20, 24, 27, lat=2, stall=0.3), prog="zero_in_drain")],
    ),
    "t8_mcu_mac1": (
        # Single-bank 1-stage MCU/FPGA profile (BANKS = 1, MAC_PIPE = 1, shared port, minimal queues, no epilogue)
        dict(T=8, BANKS=1, MAC_PIPE=1, FIFO_DEPTH=2, MACQ_DEPTH=2, SHARED_PORT=1, EPI_LANES=0, PERF=0, ROOT_CG=1),
        dict(tile=8, banks=1, mac_pipe=1, fifo_depth=2, mac_queue_depth=2, shared_port=True, epilogue=False, perf_off=True),
        edge_cases(8, (1, 9, 33))[::4] + latency_sweep(8, (1, 2, 5))
        + [case(64, 64, 8), case(20, 24, 27, lat=3, stall=0.4)]
        + w4([case(32, 32, 16), case(20, 24, 27, "u8", "u8", lat=2, stall=0.3)])
        + [dict(case(20, 24, 27), shift=6, chain=True),
           dict(case(20, 24, 27, lat=2, stall=0.3), prog="zero_in_drain")],
    ),
    "t4_mcu": (
        # Ultra-compact T = 4 single-bank MCU profile (16 MACs/cycle, single 4x4 bank, 8-byte shared port)
        dict(T=4, BANKS=1, FIFO_DEPTH=2, MACQ_DEPTH=2, SHARED_PORT=1, EPI_LANES=0, PERF=0, ROOT_CG=1),
        dict(tile=4, banks=1, fifo_depth=2, mac_queue_depth=2, shared_port=True, epilogue=False, perf_off=True),
        edge_cases(4, (1, 8, 33))[::3] + latency_sweep(4, (1, 2, 5))
        + [case(16, 16, 8), case(16, 16, 16), case(13, 17, 25, lat=3, stall=0.4)]
        + w4([case(16, 16, 16), case(9, 13, 17, "u8", "u8", stall=0.3)])
        + [dict(case(9, 13, 8), shift=4), dict(case(9, 13, 9), prog="zero_in_drain")],
    ),
    "t8_bank1_epi": (
        # Single-bank T = 8 with TFLite epilogue (EPI_LANES = 4) and split ports
        dict(T=8, BANKS=1),
        dict(tile=8, banks=1),
        [case(32, 32, 8), case(20, 24, 27, lat=3, stall=0.4),
         dict(case(20, 24, 27, lat=2, stall=0.3), epi=True),
         dict(case(20, 24, 27, lat=2), epi=True, round1=True),
         dict(case(20, 24, 27, b="s4"), epi=True),
         dscnn(2, 1, 8), resnet8(14, 2, 8)],
    ),
    "t8_panel": (
        # A panel buffer (spec 10.9): 1 KiB holds panels up to K = 128 (8 x 128); larger K streams
        dict(T=8, PANEL_BYTES=1024),
        dict(tile=8, panel_bytes=1024),
        edge_cases(8, (1, 9, 64, 200)) + latency_sweep(8, (1, 2, 3, 6, 13))
        + [case(64, 64, 64), case(1, 256, 128), case(4, 512, 64), case(1, 64, 200), case(37, 41, 64, lat=1)]
        + [case(m, n, k, lat=lat, stall=s) for (m, n, k) in ((20, 24, 27), (33, 40, 64), (1, 128, 96))
           for lat in (1, 2, 7) for s in (0.3, 0.7)]
        + [dict(case(20, 24, 27), prog=pr) for pr in ("opcode", "zero_in_drain")] + [case(9, 13, 0)],
    ),
    "t8_panel_shared": (
        dict(T=8, PANEL_BYTES=512, SHARED_PORT=1, WR_ACK=1, WR_OUT_MAX=2),
        dict(tile=8, panel_bytes=512, shared_port=True, wr_ack=True, wr_out_max=2),
        [dict(case(m, n, k, lat=lat, stall=s), wr_lat=wl) for (m, n, k) in ((20, 24, 27), (1, 96, 64), (40, 40, 40))
         for lat, s, wl in ((1, 0.0, 0), (2, 0.4, 3), (5, 0.6, 9))],
    ),
    "t16_panel": (
        dict(T=16, PANEL_BYTES=2048),
        dict(tile=16, panel_bytes=2048),
        edge_cases(16, (9, 64)) + latency_sweep(16, (1, 2, 7)) + [case(64, 64, 64), case(1, 256, 128)],
    ),
    "t4_panel": (
        dict(T=4, PANEL_BYTES=256),
        dict(tile=4, panel_bytes=256),
        edge_cases(4, (1, 8, 64, 100)) + latency_sweep(4, (1, 2, 5)) + [case(16, 16, 16), case(1, 64, 48, stall=0.5)],
    ),
    "t8_walk_cols": (
        # MODE[8]: LOOP_T walks down tile columns (spec 6.1); C, reads and cycles as the model
        dict(T=8),
        dict(tile=8, walk_cols=True),
        edge_cases(8, (1, 9, 33)) + latency_sweep(8, (1, 2, 5)) + signedness(8)
        + [case(64, 64, 64), case(65, 65, 65), case(64, 9, 40), case(5, 64, 33),
           case(20, 24, 27, lat=3, stall=0.4), case(33, 40, 64, lat=7, stall=0.7)]
        + [dict(case(37, 41, 16), shift=6), dict(case(64, 64, 8), shift=5)],
    ),
    "t8_walk_panel": (
        # column walk + panel buffer: the buffer keeps the B panel down a tile column
        dict(T=8, PANEL_BYTES=1024),
        dict(tile=8, panel_bytes=1024, walk_cols=True),
        edge_cases(8, (1, 9, 64, 200)) + latency_sweep(8, (1, 2, 3, 6, 13))
        + [case(64, 16, 64), case(64, 64, 64), case(256, 32, 72), case(41, 9, 40), case(16, 64, 8)]
        + [case(m, n, k, lat=lat, stall=st) for (m, n, k) in ((24, 20, 27), (40, 33, 64), (128, 1, 96))
           for lat in (1, 2, 7) for st in (0.3, 0.7)]
        + [dict(case(20, 24, 27), prog=pr) for pr in ("opcode", "zero_in_drain", "starve_full")]
        + [dict(case(40, 33, 64, lat=5), prog="starve_full")],
    ),
    "t8_walk_panel_shared": (
        dict(T=8, PANEL_BYTES=512, SHARED_PORT=1, WR_ACK=1, WR_OUT_MAX=2),
        dict(tile=8, panel_bytes=512, shared_port=True, wr_ack=True, wr_out_max=2, walk_cols=True),
        [dict(case(m, n, k, lat=lat, stall=st), wr_lat=wl) for (m, n, k) in ((24, 20, 27), (96, 1, 64), (40, 40, 40))
         for lat, st, wl in ((1, 0.0, 0), (2, 0.4, 3), (5, 0.6, 9))],
    ),
    "t4_walk_panel": (
        dict(T=4, PANEL_BYTES=256),
        dict(tile=4, panel_bytes=256, walk_cols=True),
        edge_cases(4, (1, 8, 64, 100)) + latency_sweep(4, (1, 2, 5)) + [case(16, 16, 16), case(64, 1, 48, stall=0.5)],
    ),
    "t8_w4": (
        # 4-bit B (MODE[11], W4A8): half-size B panels, QB words used half at a time
        # by full-row shapes, unpacked in front of the array; int4 (s4) and uint4 (u4)
        dict(T=8),
        dict(tile=8),
        w4(edge_cases(8, (1, 9, 33)) + signedness(8) + latency_sweep(8))
        + w4([case(64, 64, 64), case(65, 65, 65), case(1, 256, 64), case(4, 128, 64), case(2, 64, 200),
              case(20, 24, 27, "u8", "u8", lat=3, stall=0.4), case(33, 40, 64, lat=7, stall=0.7),
              case(64, 24, 64, lat=20)])
        + [dict(c, walk=True) for c in w4([case(64, 64, 64), case(37, 41, 16), case(20, 24, 27, lat=3, stall=0.5)])]
        + [dict(c, shift=6) for c in w4([case(37, 41, 16), case(1, 64, 64)])]
        + [dict(c, epi=True) for c in w4([case(65, 65, 65), case(20, 24, 27, lat=3, stall=0.4)])]
        + [dict(c, epi=True, walk=True) for c in w4([case(64, 16, 64)])]
        + [dict(c, prog=pr) for c, pr in ((case(8, 8, 8, b="s4"), "mixed_shapes"), (case(8, 8, 5, b="u4"), "mixed_shapes"),
                                          (case(20, 24, 27, b="s4"), "mixed_shapes"), (case(8, 8, 8), "mixed_shapes"),
                                          (case(20, 24, 27, b="s4"), "int4_after_stream"),
                                          (case(20, 24, 27), "int4_after_stream"),
                                          (case(64, 64, 64, b="s4"), "starve_full"))],
    ),
    "t8_w4_panel_shared": (
        dict(T=8, PANEL_BYTES=512, SHARED_PORT=1, WR_ACK=1, WR_OUT_MAX=2),
        dict(tile=8, panel_bytes=512, shared_port=True, wr_ack=True, wr_out_max=2),
        [dict(c, wr_lat=wl, walk=wk) for c, wl, wk in zip(
            w4([case(24, 20, 27, lat=1), case(96, 1, 64, lat=2, stall=0.4), case(40, 40, 40, lat=5, stall=0.6),
                case(1, 128, 96, lat=2), case(64, 64, 64, lat=3, stall=0.2), case(33, 17, 40, "u8", "u8", lat=2)]),
            (0, 3, 9, 1, 2, 0), (False, False, False, True, True, True))],
    ),
    "t4_w4": (
        dict(T=4),
        dict(tile=4),
        w4(edge_cases(4, (1, 8, 64)) + latency_sweep(4, (1, 2, 5)) + [case(16, 16, 16), case(1, 64, 48, stall=0.5)]),
    ),
    "t8_fuzz": (
        dict(T=8, PROG_BYTES=128),
        dict(tile=8, prog_bytes=128),
        fuzz(8, 300),
    ),
    "t8_fuzz_panel_shared": (
        dict(T=8, PROG_BYTES=128, FIFO_DEPTH=2, MACQ_DEPTH=2, PANEL_BYTES=512, SHARED_PORT=1, WR_ACK=1, WR_OUT_MAX=2),
        dict(tile=8, prog_bytes=128, fifo_depth=2, mac_queue_depth=2, panel_bytes=512, shared_port=True,
             wr_ack=True, wr_out_max=2, wr_resp_latency=3),
        fuzz(8, 150, base=1000),
    ),
    "t4_fuzz": (
        dict(T=4, PROG_BYTES=128),
        dict(tile=4, prog_bytes=128),
        fuzz(4, 150, base=2000),
    ),
    "t8_epi": (
        # TFLite epilogue (MODE[9], spec 10.1): parameter fetch ahead of A/B, 4 lanes, both walks
        dict(T=8),
        dict(tile=8),
        [dict(c, epi=True) for c in edge_cases(8, (1, 9, 33))] + [dict(c, epi=True) for c in latency_sweep(8, (1, 2, 5))]
        + [dict(case(64, 64, 8), epi=True), dict(case(64, 64, 64), epi="clamp"), dict(case(65, 65, 65), epi=True),
           dict(case(20, 24, 27, lat=3, stall=0.4), epi=True), dict(case(33, 40, 64, lat=7, stall=0.7), epi="clamp"),
           # latency > 2 x FIFO_DEPTH: parameter reads in flight on top of a full set of A/B reads (tag FIFO depth)
           dict(case(64, 24, 64, lat=20), epi=True), dict(case(40, 33, 40, lat=24, stall=0.2), epi=True)]
        # single rounding (MODE[10]): every shift in [-31, 30] and the clamped edges
        + [dict(c, epi=True, round1=True) for c in edge_cases(8, (9,))]
        + [dict(case(65, 65, 65), epi=True, round1=True), dict(case(20, 24, 27, lat=3, stall=0.4), epi="clamp", round1=True),
           dict(case(64, 24, 64, lat=20), epi=True, round1=True)],
    ),
    "t8_epi_walk": (
        dict(T=8, PANEL_BYTES=1024),
        dict(tile=8, panel_bytes=1024, walk_cols=True),
        [dict(c, epi=True) for c in edge_cases(8, (1, 9, 64))]
        + [dict(case(64, 16, 64), epi=True), dict(case(256, 32, 72), epi="clamp"),
           dict(case(40, 33, 64, lat=2, stall=0.5), epi=True), dict(case(64, 64, 8, lat=7, stall=0.3), epi=True),
           dict(case(256, 32, 72), epi=True, round1=True), dict(case(40, 33, 64, lat=2, stall=0.5), epi=True, round1=True)],
    ),
    "t8_epi_l1": (
        dict(T=8, EPI_LANES=1),
        dict(tile=8, epi_lanes=1),
        [dict(case(m, n, k, lat=lat, stall=st), epi=True) for (m, n, k) in ((20, 24, 27), (64, 64, 8), (9, 9, 9))
         for lat, st in ((1, 0.0), (3, 0.4))] + [dict(case(20, 24, 27, lat=3, stall=0.4), epi=True, round1=True)],
    ),
    "t8_noepi": (
        # gml_top's default build (EPI_LANES = 0, LOAD_C = 0): plain GEMMs as in t8_default, and
        # MODE[9] / MODE[10] stop with ERR_CFG_VAL at the model's cycle
        dict(T=8, EPI_LANES=0, LOAD_C=0),
        dict(tile=8, epilogue=False, load_c=False),
        [case(64, 64, 64), case(20, 24, 27, lat=3, stall=0.4), dict(case(37, 41, 16), shift=5),
         dict(case(65, 65, 65), epi=True), dict(case(20, 24, 27), epi=True, round1=True),
         dict(case(20, 24, 27), prog="cfg_val_mode"), case(20, 24, 27)],
    ),
    "t8_epi_l8": (
        dict(T=8, EPI_LANES=8),
        dict(tile=8, epi_lanes=8),
        [dict(case(m, n, k, lat=lat, stall=st), epi=True) for (m, n, k) in ((20, 24, 27), (64, 64, 8), (9, 9, 9))
         for lat, st in ((1, 0.0), (3, 0.4))] + [dict(case(20, 24, 27, lat=3, stall=0.4), epi=True, round1=True),
                                                 dict(case(19, 21, 24, lat=2, stall=0.3), epi=True, chain=True),
                                                 dict(case(3, 13, 9, lat=2), epi="clamp", round1=True, chain=True)],
    ),
    "t8_chain": (
        # MODE[12] chaining output layout (shift-only int8, 1-cycle wide snapshot): full/half height & width,
        # row & column walk, W4A8, K = 0, and gnt back-pressure
        dict(T=8),
        dict(tile=8),
        [dict(c, shift=sh, chain=True) for c, sh in zip(edge_cases(8, (1, 9, 33)), itertools.cycle((0, 3, 6, 8, 15)))]
        + [dict(c, shift=6, chain=True) for c in latency_sweep(8, (1, 2, 5))]
        + [dict(case(64, 64, 8), shift=5, chain=True), dict(case(2304, 16, 8), shift=7, chain=True),
           dict(case(19, 21, 24, lat=3, stall=0.4), shift=6, chain=True),
           dict(case(3, 13, 9, lat=2, stall=0.5), shift=4, chain=True),
           dict(case(19, 21, 24, lat=2, stall=0.3), shift=6, walk=True, chain=True),
           dict(case(9, 13, 0), shift=4, chain=True)]
        + [dict(c, shift=5, chain=True) for c in w4([case(37, 41, 16), case(3, 21, 24, lat=3, stall=0.4)])],
    ),
    "t8_chain_epi": (
        # MODE[12] + MODE[9] TFLite epilogue with shared port, WR_ACK, and panel buffer
        dict(T=8, SHARED_PORT=1, WR_ACK=1, WR_OUT_MAX=2, PANEL_BYTES=512),
        dict(tile=8, shared_port=True, wr_ack=True, wr_out_max=2, panel_bytes=512),
        [dict(c, epi=True, chain=True, wr_lat=2) for c in edge_cases(8, (1, 9))[::3]]
        + [dict(case(19, 21, 24, lat=2, stall=0.3), wr_lat=3, epi="clamp", chain=True),
           dict(case(3, 13, 9, lat=3, stall=0.4), wr_lat=2, epi="clamp", round1=True, chain=True),
           dict(case(64, 16, 32, lat=2), wr_lat=1, epi=True, walk=True, chain=True),
           dict(case(37, 41, 16, b="s4", lat=2, stall=0.3), wr_lat=2, epi=True, round1=True, walk=True, chain=True)],
    ),
    "t4_chain": (
        # MODE[12] at T = 4 (shift-only and TFLite epilogue, exercising T == 4 half-height 4-col word packing)
        dict(T=4),
        dict(tile=4),
        [dict(c, shift=5, chain=True) for c in edge_cases(4, (1, 8, 33))[::2]]
        + [dict(c, epi="clamp", chain=True) for c in edge_cases(4, (1, 8))[::3]]
        + [dict(case(9, 11, 17, lat=3, stall=0.4), epi=True, round1=True, walk=True, chain=True),
           dict(case(2, 7, 9, b="s4", lat=2, stall=0.3), epi="clamp", chain=True)],
    ),
    "t8_epi_shared": (
        dict(T=8, SHARED_PORT=1, WR_ACK=1, WR_OUT_MAX=2),
        dict(tile=8, shared_port=True, wr_ack=True, wr_out_max=2, walk_cols=True),
        [dict(case(m, n, k, lat=lat, stall=st), wr_lat=wl, epi=True) for (m, n, k) in ((24, 20, 27), (64, 64, 8), (40, 40, 40))
         for lat, st, wl in ((1, 0.0, 0), (2, 0.4, 3), (5, 0.6, 9))]
        + [dict(case(40, 40, 40, lat=2, stall=0.4), wr_lat=3, epi=True, round1=True)],
    ),
    "t4_epi": (
        dict(T=4),
        dict(tile=4),
        [dict(c, epi=True) for c in edge_cases(4, (1, 8, 33))] + [dict(case(16, 16, 16), epi="clamp"),
                                                                 dict(case(17, 9, 40, lat=3, stall=0.5), epi=True)]
        + [dict(c, epi=True, round1=True) for c in edge_cases(4, (8,))]
        + [dict(case(17, 9, 40, lat=3, stall=0.5), epi=True, round1=True)],
    ),
    "t8_dscnn": (
        # DS-CNN keyword spotting (MLPerf Tiny, bench/e2e): every engine layer of one input, C equal
        # to the TFLite interpreter's tensor; then latency, back-pressure and the other walk
        dict(T=8),
        dict(tile=8),
        [dscnn(op, 1, 8) for op in LAYERS["dscnn"]]
        + [dscnn(0, 2, 8, lat=5, stall=0.3), dscnn(2, 3, 8, lat=3, stall=0.5), dscnn(4, 2, 8, walk=False),
           dscnn(11, 3, 8, lat=9)],
    ),
    "t4_dscnn": (
        # the same at T = 4 (the Tang Nano 20K size): first conv, one pointwise conv, the classifier
        dict(T=4),
        dict(tile=4),
        [dscnn(0, 1, 4), dscnn(6, 2, 4, stall=0.3), dscnn(11, 1, 4)],
    ),
    "t8_resnet8": (
        # ResNet-8 image classification (MLPerf Tiny, bench/e2e): every engine layer of input 2
        # (its classifier has the output where TFLite's FULLY_CONNECTED rounds once), then
        # latency and back-pressure on the stride-2 and 1x1 shapes
        dict(T=8),
        dict(tile=8),
        [resnet8(op, 2, 8) for op in LAYERS["resnet8"]]
        + [resnet8(4, 1, 8, lat=5, stall=0.3), resnet8(6, 3, 8, lat=3, stall=0.5), resnet8(10, 1, 8, walk=False),
           resnet8(14, 2, 8, lat=9)],
    ),
    "t4_resnet8": (
        # the same at T = 4: first conv (k = 27), a 1x1 stride-2 shortcut, the deepest conv, the classifier
        dict(T=4),
        dict(tile=4),
        [resnet8(0, 1, 4), resnet8(6, 2, 4, stall=0.3), resnet8(9, 3, 4), resnet8(14, 2, 4)],
    ),
    "t8_mac1": (
        # MAC_PIPE = 1: no product register, multiply and accumulate in the beat's cycle
        dict(T=8, MAC_PIPE=1),
        dict(tile=8, mac_pipe=1),
        edge_cases(8, (1, 9, 33)) + latency_sweep(8, (1, 2, 5)) + signedness(8)
        + [case(64, 64, 64), case(64, 64, 8), case(20, 24, 27, lat=3, stall=0.4)]
        + [dict(case(20, 24, 27), prog="zero_in_drain")],
    ),
    "t8_no_clock_gating": (
        dict(T=8, CLK_GATE=0),
        dict(tile=8),
        edge_cases(8, (1, 9)) + [case(64, 64, 64), case(20, 24, 27, lat=3, stall=0.4)],
    ),
    "t8_axil": (
        dict(T=8),
        dict(tile=8),
        edge_cases(8, (9,))[::4] + [case(64, 64, 64), case(20, 24, 27, lat=3, stall=0.4)],
    ),
    "t8_axil_prot": (
        # CHECK_PROT = 1: privileged secure accesses work, others get SLVERR (check_host_contract)
        dict(T=8, CHECK_PROT=1),
        dict(tile=8, check_prot=True),
        [case(64, 64, 64), case(20, 24, 27, lat=3, stall=0.4)],
    ),
    "t8_xif": (
        dict(T=8),
        dict(tile=8),
        edge_cases(8, (9,))[::4] + [case(64, 64, 64), case(20, 24, 27, lat=3, stall=0.4)],
    ),
    "t8_xif_sync": (
        dict(T=8, X_ISSUE_REGISTER_SPLIT=0),
        dict(tile=8),
        edge_cases(8, (9,))[::6] + [case(64, 64, 64), case(20, 24, 27, lat=3, stall=0.4)],
    ),
    "t8_rocc": (
        dict(T=8),
        dict(tile=8),
        edge_cases(8, (9,))[::6] + [case(64, 64, 64), case(20, 24, 27, lat=3, stall=0.4)],
    ),
    "t8_rocc_priv32": (
        dict(T=8, XLEN=32, CHECK_PRIV=1),
        dict(tile=8, check_prot=True),
        [case(64, 64, 64), case(20, 24, 27, lat=3, stall=0.4)],
    ),
    "t8_apb": (
        dict(T=8),
        dict(tile=8),
        edge_cases(8, (9,))[::6] + [case(64, 64, 64), case(20, 24, 27, lat=3, stall=0.4)],
    ),
    "t8_apb_prot": (
        dict(T=8, CHECK_PROT=1),
        dict(tile=8, check_prot=True),
        [case(64, 64, 64), case(20, 24, 27, lat=3, stall=0.4)],
    ),
    "t8_obi_32": (
        dict(T=8, OBI_DATA_W=32, WR_RVALID=1),
        dict(tile=8, wr_ack=True, wr_out_max=16),
        [dict(c, wr_lat=2) for c in edge_cases(8, (9,))[::6]]
        + [dict(case(32, 32, 16, lat=2), wr_lat=1),
           dict(case(20, 24, 27, lat=3, stall=0.3), wr_lat=2, shift=6),
           dict(case(20, 24, 27, lat=2), wr_lat=2, epi=True),
           dict(case(20, 24, 27, lat=2), wr_lat=2, bus_err=2),
           dict(case(20, 24, 27, lat=2), wr_lat=2, rresp_err=3),
           dict(case(9, 9, 9, lat=2), wr_lat=1)],
    ),
    "t8_obi_64_sram": (
        dict(T=8, OBI_DATA_W=64, WR_RVALID=0),
        dict(tile=8, wr_ack=True, wr_out_max=16),
        [dict(case(32, 32, 16, lat=2), wr_lat=1),
         dict(case(20, 24, 27, lat=2, stall=0.3), wr_lat=1, epi=True),
         dict(case(20, 24, 27, lat=2), wr_lat=1, rresp_err=1)],
    ),
    "t8_root_cg": (
        dict(T=8, ROOT_CG=1),
        dict(tile=8),
        edge_cases(8, (9,))[::6]
        + [case(64, 64, 64), case(20, 24, 27, lat=3, stall=0.4),
           dict(case(20, 24, 27, lat=2, stall=0.3), epi=True),
           dict(case(20, 24, 27), prog="opcode"), dict(case(20, 24, 27), prog="cfg_after_swap"),
           case(20, 24, 27)],
    ),
    "t8_write_ack": (
        dict(T=8, WR_ACK=1, WR_OUT_MAX=2),
        dict(tile=8, wr_ack=True, wr_out_max=2),
        [dict(c, wr_lat=wl) for c in edge_cases(8, (9,))[::5] for wl in (0, 1, 4)]
        + [dict(case(m, n, k, lat=lat, stall=s), wr_lat=wl) for (m, n, k) in ((20, 24, 27), (64, 64, 16))
           for lat, s, wl in ((1, 0.0, 9), (2, 0.4, 3), (3, 0.6, 12))],
    ),
    "t8_write_ack_shared": (
        dict(T=8, WR_ACK=1, WR_OUT_MAX=1, SHARED_PORT=1),
        dict(tile=8, wr_ack=True, wr_out_max=1, shared_port=True),
        [dict(case(m, n, k, lat=lat, stall=s), wr_lat=wl) for (m, n, k) in ((20, 24, 27), (9, 9, 9), (64, 64, 16))
         for lat, s, wl in ((1, 0.0, 0), (2, 0.3, 2), (3, 0.5, 7))],
    ),
    "t8_axi": (
        dict(T=8),
        dict(tile=8, wr_ack=True, wr_out_max=16),
        [dict(c, wr_lat=wl) for c in edge_cases(8, (9,))[::4] for wl in (1, 3)]
        + [dict(case(m, n, k, lat=lat, stall=s), wr_lat=wl) for (m, n, k) in ((64, 64, 64), (20, 24, 27))
           for lat, s, wl in ((2, 0.0, 1), (3, 0.5, 6), (1, 0.8, 20))]
        + [dict(case(20, 24, 27, lat=2, stall=0.3), wr_lat=3, shift=6), dict(case(64, 64, 8), wr_lat=1, shift=5)]
        # SLVERR write or read response sets STATUS.BUS_ERR, and the next START clears it
        + [dict(case(20, 24, 27), wr_lat=2, bus_err=3),
           dict(case(20, 24, 27), wr_lat=2, rresp_err=2),
           dict(case(9, 9, 9), wr_lat=1)],
    ),
    "t8_axi_burst": (
        dict(T=8, BURST_BEATS=4, ID_W=4),
        dict(tile=8, wr_ack=True, wr_out_max=16),
        [dict(c, wr_lat=2) for c in edge_cases(8, (9,))[::4]]
        + [dict(case(1, 16, 8, lat=2), wr_lat=1),
           dict(case(4, 16, 8, lat=2), wr_lat=1),
           dict(case(64, 64, 64, lat=8), wr_lat=2),
           dict(case(20, 24, 27, lat=4, stall=0.3), wr_lat=3, shift=6),
           dict(case(64, 64, 8, lat=2), wr_lat=1, shift=5),
           dict(case(12, 12, 24, lat=3), wr_lat=1), dict(case(36, 4, 8, lat=3), wr_lat=1),
           dict(case(28, 28, 24, lat=5, stall=0.3), wr_lat=2), dict(case(5, 64, 40, lat=2), wr_lat=1),
           dict(case(20, 24, 27, lat=2), wr_lat=2, bus_err=1),
           dict(case(20, 24, 27, lat=2), wr_lat=2, rresp_err=1),
           dict(case(9, 9, 9, lat=2), wr_lat=1)],
    ),
    # gml_axi_mem with an ID per line slot and per write (WR_IDS > 0): the slave returns bursts and
    # B responses of different IDs out of order, with interleaved R beats (GmlTbAxi reorder)
    "t8_axi_ids": (
        dict(T=8, BURST_BEATS=4, ID_W=3, WR_IDS=4),
        dict(tile=8, wr_ack=True, wr_out_max=16),
        [dict(c, wr_lat=2) for c in edge_cases(8, (9,))[::4]]
        + [dict(case(1, 16, 8, lat=2), wr_lat=1),
           dict(case(4, 16, 8, lat=2), wr_lat=1),
           dict(case(64, 64, 64, lat=8), wr_lat=2),
           dict(case(20, 24, 27, lat=4, stall=0.3), wr_lat=3, shift=6),
           dict(case(64, 64, 8, lat=2), wr_lat=1, shift=5),
           dict(case(12, 12, 24, lat=3), wr_lat=1), dict(case(36, 4, 8, lat=3), wr_lat=1),
           dict(case(28, 28, 24, lat=5, stall=0.3), wr_lat=2), dict(case(5, 64, 40, lat=2), wr_lat=1),
           dict(case(20, 24, 27, lat=2), wr_lat=2, bus_err=1),
           dict(case(20, 24, 27, lat=2), wr_lat=2, rresp_err=1),
           dict(case(9, 9, 9, lat=2), wr_lat=1)]
        + [dict(case(48, 40, 32, lat=6, seed=s), wr_lat=4) for s in (3, 4)]
        + [dict(c, wr_lat=2) for c in w4([case(48, 40, 32, lat=6), case(1, 64, 64, lat=4), case(20, 24, 27, lat=3, stall=0.3)])],
    ),
    "t8_axi_ids8": (
        dict(T=8, BURST_BEATS=4, ID_W=4, LINES=8, WR_IDS=8, FIFO_DEPTH=16, MAX_OUT=32),
        dict(tile=8, fifo_depth=16, wr_ack=True, wr_out_max=32),
        [dict(case(64, 64, 64, lat=12), wr_lat=6), dict(case(20, 24, 27, lat=4, stall=0.3), wr_lat=3, shift=6),
         dict(case(5, 64, 40, lat=2), wr_lat=1), dict(case(28, 28, 24, lat=9, stall=0.3), wr_lat=5),
         dict(case(20, 24, 27, lat=2), wr_lat=2, bus_err=3), dict(case(20, 24, 27, lat=2), wr_lat=2, rresp_err=5)],
    ),
    "t8_axi_wburst": (
        dict(T=8, BURST_BEATS=4, WR_BURST_BEATS=4, ID_W=3, WR_IDS=4),
        dict(tile=8, wr_ack=True, wr_out_max=16),
        [dict(c, wr_lat=2) for c in edge_cases(8, (9,))[::6]]
        + [dict(case(64, 64, 16, lat=4), wr_lat=2),
           dict(case(16, 8, 16, lat=2), wr_lat=2),
           dict(case(32, 16, 16, lat=3, stall=0.3), wr_lat=2, shift=5),
           dict(case(20, 24, 27, lat=3, stall=0.3), wr_lat=2, epi=True),
           dict(case(20, 24, 27, lat=2), wr_lat=2, bus_err=1),
           dict(case(9, 9, 9, lat=2), wr_lat=1)],
    ),
    "t8_axi_narrow32": (
        dict(T=8, AXI_DATA_W=32, BURST_BEATS=2, WR_BURST_BEATS=2),
        dict(tile=8, wr_ack=True, wr_out_max=16),
        [dict(c, wr_lat=2) for c in edge_cases(8, (9,))[::6]]
        + [dict(case(32, 16, 16, lat=2), wr_lat=1),
           dict(case(20, 24, 27, lat=3, stall=0.3), wr_lat=2, shift=6),
           dict(case(20, 24, 27, lat=2), wr_lat=2, epi=True),
           dict(case(20, 24, 27, lat=2), wr_lat=2, bus_err=1),
           dict(case(20, 24, 27, lat=2), wr_lat=2, rresp_err=2),
           dict(case(9, 9, 9, lat=2), wr_lat=1)],
    ),
    "t8_axi_narrow64_ids": (
        dict(T=8, AXI_DATA_W=64, BURST_BEATS=4, WR_BURST_BEATS=2, ID_W=3, WR_IDS=4),
        dict(tile=8, wr_ack=True, wr_out_max=16),
        [dict(case(32, 32, 16, lat=4), wr_lat=2),
         dict(case(20, 24, 27, lat=3, stall=0.3), wr_lat=2, epi=True),
         dict(case(20, 24, 27, lat=2), wr_lat=2, rresp_err=2)],
    ),
    "t8_axi_addr64": (
        dict(T=8, MEM_ADDR_W=48),
        dict(tile=8, wr_ack=True, wr_out_max=16),
        [dict(case(32, 32, 16, lat=2), wr_lat=2),
         dict(case(20, 24, 27, lat=2, stall=0.3), wr_lat=2, epi=True)],
    ),
    "t8_axi_user": (
        dict(T=8, BURST_BEATS=4, WR_BURST_BEATS=2, ID_W=3, WR_IDS=4, USER_W=12,
             AXPROT=0b010, AXCACHE=0b1111, AXQOS=0b0101, AXREGION=0b0011, AXUSER=0x5A3),
        dict(tile=8, wr_ack=True, wr_out_max=16),
        [dict(case(32, 32, 16, lat=3), wr_lat=2),
         dict(case(20, 24, 27, lat=2, stall=0.3), wr_lat=2, epi=True, c_init=True)],
    ),
    "t8_loadc": (
        dict(T=8),
        dict(tile=8),
        [dict(c, c_init=True) for c in edge_cases(8, (1, 9, 33))[::2]]
        + [dict(c, c_init=True) for c in signedness(8) + latency_sweep(8, (1, 2, 6))]
        + [dict(case(64, 64, 64), c_init=True),
           dict(case(20, 24, 27, lat=3, stall=0.4), c_init=True),
           dict(case(20, 24, 27, lat=2, stall=0.3), c_init=True, walk=True),
           dict(case(20, 24, 27, lat=2), c_init=True, shift=6),
           dict(case(20, 24, 27, lat=2, stall=0.3), c_init=True, epi="clamp"),
           dict(case(20, 24, 27, b="s4", lat=2), c_init=True, epi=True, round1=True, walk=True),
           dict(case(9, 13, 0, lat=2), c_init=True)],
    ),
    "t8_noloadc": (
        dict(T=8, LOAD_C=0),
        dict(tile=8, load_c=False),
        [case(32, 32, 16), dict(case(20, 24, 27, lat=2, stall=0.3), epi=True),
         dict(case(20, 24, 27), c_init=True), case(16, 16, 8)],
    ),
    "t8_noarity": (
        # study build without the variable-arity scheme (ARITY = 0, flow profile t8_noarity): full
        # T-wide panels, every VOUTER_MAC AUTO T x T x 1; edges, signedness, latency, back-pressure,
        # int8 shift, the epilogue, 4-bit B, OP_LOAD_C and the column walk, cycle-exact
        dict(T=8, ARITY=0),
        dict(tile=8, arity=False),
        edge_cases(8, (1, 9, 33))[::2] + signedness(8) + latency_sweep(8, (1, 2, 6))
        + [case(64, 64, 64), dict(case(20, 24, 27, lat=3, stall=0.4)), dict(case(37, 41, 16), shift=5),
           dict(case(20, 24, 27, lat=2, stall=0.3), epi=True), dict(case(20, 24, 27, b="s4", lat=2)),
           dict(case(20, 24, 27, lat=2), c_init=True), dict(case(20, 24, 27, lat=2, stall=0.3), walk=True),
           case(9, 13, 0)],
    ),
    "t8_d2": (
        dict(T=8, K_DEPTH=2),
        dict(tile=8, k_depth=2),
        edge_cases(8, (1, 8, 15, 16, 17, 49))[::2] + signedness(8) + latency_sweep(8, (1, 2, 5))
        + [case(64, 64, 64), case(20, 24, 35, lat=3, stall=0.4),
           dict(case(20, 24, 35, lat=2), shift=6),
           dict(case(20, 24, 35, lat=2, stall=0.3), walk=True, epi="clamp"),
           dict(case(64, 24, 64, lat=3), epi=True, round1=True),
           dict(case(20, 24, 35, lat=2, stall=0.3), c_init=True),
           dict(case(20, 24, 35, lat=2), c_init=True, epi=True, walk=True)],
    ),
    "t8_mac3": (
        dict(T=8, MAC_PIPE=3),
        dict(tile=8, mac_pipe=3),
        edge_cases(8, (1, 9, 33))[::2] + signedness(8) + latency_sweep(8, (1, 2, 5))
        + [case(64, 64, 64), case(64, 64, 8), case(20, 24, 27, lat=3, stall=0.4),
           dict(case(20, 24, 27, lat=2, stall=0.3), epi="clamp", walk=True),
           dict(case(19, 21, 24, b="s4", lat=2), epi=True, round1=True, chain=True),
           dict(case(20, 24, 27, lat=2, stall=0.3), c_init=True, epi=True)],
    ),
    "t32": (
        dict(T=32),
        dict(tile=32),
        edge_cases(32, (1, 40)) + signedness(32) + latency_sweep(32, (1, 4))
        + [case(64, 64, 64), case(128, 96, 72), case(40, 40, 40, stall=0.3)],
    ),
    "t16": (
        dict(T=16),
        dict(tile=16),
        edge_cases(16, (1, 9, 40)) + signedness(16) + latency_sweep(16, (1, 2, 7)) + [case(64, 64, 64)]
        + [dict(case(37, 41, 16), shift=6), dict(case(64, 64, 8), shift=5),
           dict(case(37, 41, 16, lat=2, stall=0.3), shift=6, chain=True),
           dict(case(7, 21, 24), epi="clamp", chain=True)]
        + w4([case(64, 64, 64), case(17, 33, 40, "u8", "u8", lat=3, stall=0.3), case(1, 64, 64)]),
    ),
    "t4": (
        dict(T=4),
        dict(tile=4),
        edge_cases(4, (1, 8, 9, 33)) + latency_sweep(4, (1, 2, 5)) + [case(16, 16, 16)]
        + [dict(case(9, 13, 8), shift=4), dict(case(16, 16, 8), shift=5)],
    ),
}


# configurations whose top level is not gml_top (the testbench host driver follows it)
TOPS = {"t8_axil": ("gml_top_axil", "axil"), "t8_axil_prot": ("gml_top_axil", "axil"),
        "t8_apb": ("gml_top_apb", "apb"), "t8_apb_prot": ("gml_top_apb", "apb"),
        "t8_obi_32": ("gml_top_obi", "obi"), "t8_obi_64_sram": ("gml_top_obi", "obi_sram"),
        "t8_axi": ("gml_top_axi", "axi"), "t8_axi_addr64": ("gml_top_axi", "axi_addr64"),
        "t8_axi_user": ("gml_top_axi", "axi_user"),
        "t8_axi_burst": ("gml_top_axi", "axi_burst"), "t8_axi_ids": ("gml_top_axi", "axi_ids"),
        "t8_axi_ids8": ("gml_top_axi", "axi_ids"), "t8_axi_wburst": ("gml_top_axi", "axi_ids"),
        "t8_axi_narrow32": ("gml_top_axi", "axi_narrow"), "t8_axi_narrow64_ids": ("gml_top_axi", "axi_ids"),
        "t8_xif": ("gml_top_xif", "xif"), "t8_xif_sync": ("gml_top_xif", "xif_sync"),
        "t8_rocc": ("gml_top_rocc", "rocc"), "t8_rocc_priv32": ("gml_top_rocc", "rocc")}


def build_params(name: str) -> tuple[dict, dict]:
    """The RTL parameters and model Params a configuration runs with. A configuration that does not
    name a feature gets the full-featured build, not gml_top's lean default: EPI_LANES = T/2 (the
    model's default lanes) and LOAD_C = 1. t8_noepi runs gml_top's defaults (neither), and
    t8_noloadc LOAD_C = 0 with the epilogue."""
    rtl, model, _ = CONFIGS[name]
    rtl, model = dict(rtl), dict(model)
    if "EPI_LANES" not in rtl and model.get("epilogue", True):
        rtl["EPI_LANES"] = rtl.get("T", 8) // 2
    if "LOAD_C" not in rtl:
        rtl["LOAD_C"] = 1
        model.setdefault("load_c", True)
    return rtl, model


def test_config_params_match_rtl():
    """Every configuration's model Params agree with its RTL build (gemmlet.rtl_params), so a
    configuration cannot compare the RTL with a differently built model. The model side may add
    run-time settings (walk, write response latency, ...) that are not build parameters."""
    sys.path.insert(0, str(ROOT / "model"))
    from gemmlet.core import Params
    from gemmlet.rtl_params import params_from_rtl
    bad = []
    for name in CONFIGS:
        top = TOPS.get(name, ("gml_top", None))[0]
        built, model = build_params(name)                           # as test_rtl builds it
        want = params_from_rtl(built, top)
        want.pop("epi_lanes", None) if want.get("epi_lanes") == built.get("T", 8) // 2 else None
        got = {k: v for k, v in model.items() if k not in ("perf_off", "check_prot")}
        for k, v in want.items():
            if k == "epilogue" and v and "epilogue" not in got:
                continue                                            # Params defaults to True
            if got.get(k, getattr(Params(), k)) != v:
                bad.append(f"{name}: {k} model {got.get(k, getattr(Params(), k))!r}, RTL {v!r}")
    assert not bad, "\n".join(bad)


@pytest.mark.parametrize("name", list(CONFIGS))
def test_rtl(name):
    from cocotb_tools.runner import get_runner

    rtl_params, model_params = build_params(name)
    cases = CONFIGS[name][2]
    top, host = TOPS.get(name, ("gml_top", "native"))
    # GML_COVERAGE=1: line + toggle coverage builds in build/rtl-cov/ (make rtl-coverage merges them)
    coverage = os.environ.get("GML_COVERAGE") == "1"
    build_dir = ROOT / "build" / ("rtl-cov" if coverage else "rtl") / name
    runner = get_runner("verilator")
    x_mode = "unique" if name in ("t8_no_clock_gating", "t8_mcu_custom", "t8_mcu", "t8_mcu_mac1", "t4_mcu") else "fast"
    runner.build(
        sources=SOURCES,
        hdl_toplevel=top,
        parameters=rtl_params,
        build_dir=build_dir,
        build_args=["-Wno-fatal", "--assert", "-O3", "--x-assign", x_mode, "--x-initial", x_mode]
        + (["--coverage-line", "--coverage-toggle"] if coverage else []),
    )
    extra_env = {
        "GML_PARAMS": json.dumps(model_params),
        "GML_RTL_PARAMS": json.dumps(rtl_params),
        "GML_CASES": json.dumps(cases),
        "GML_HOST": host,
    }
    if "GML_CASE" in os.environ:
        extra_env["GML_CASE"] = os.environ["GML_CASE"]
    results = runner.test(
        hdl_toplevel=top,
        test_module="gml_cocotb",
        test_dir=build_dir,
        build_dir=build_dir,
        extra_env=extra_env,
    )
    from cocotb_tools.runner import get_results
    num, failed = get_results(results)
    assert num > 0 and failed == 0, f"{failed} cocotb test(s) failed, see {results}"


def test_vectors_readmemh(tmp_path):
    """Export golden vectors and consume prog.hex / mem_init.hex / mem_final.hex with $readmemh in SV."""
    sys.path.insert(0, str(ROOT / "model"))
    from gemmlet.vectors import main as vectors_main

    vectors_main(["--m", "16", "--n", "16", "--k", "16", "--seed", "7", "-o", str(tmp_path)])
    meta = json.loads((tmp_path / "meta.json").read_text())
    mem_words = meta["mem_bytes"] // 16
    tb_sv = tmp_path / "tb_vectors.sv"
    tb_sv.write_text(f"""\
module tb_vectors;
  localparam int MEM_WORDS = {mem_words};
  logic clk = 1'b0;
  logic rst_n = 1'b0;
  always #5 clk = ~clk;

  logic [7:0]   prog [0:63];
  logic [127:0] mem  [0:MEM_WORDS-1];
  logic [127:0] exp  [0:MEM_WORDS-1];

  logic         reg_req = 1'b0, reg_we = 1'b0, reg_gnt, reg_rvalid;
  logic [11:0]  reg_addr = '0;
  logic [3:0]   reg_be = 4'hF;
  logic [31:0]  reg_wdata = '0, reg_rdata;
  logic         rd_req, rd_rvalid = 1'b0, wr_req, irq, flush;
  logic [31:0]  rd_addr, wr_addr;
  logic [127:0] rd_rdata = '0, wr_wdata;
  logic [15:0]  wr_be;

  gml_top #(.T(8)) dut (
    .clk_i(clk), .rst_ni(rst_n),
    .reg_req_i(reg_req), .reg_we_i(reg_we), .reg_addr_i(reg_addr),
    .reg_be_i(reg_be), .reg_wdata_i(reg_wdata),
    .reg_gnt_o(reg_gnt), .reg_rvalid_o(reg_rvalid), .reg_rdata_o(reg_rdata),
    .rd_req_o(rd_req), .rd_addr_o(rd_addr), .rd_gnt_i(1'b1),
    .rd_rvalid_i(rd_rvalid), .rd_rdata_i(rd_rdata),
    .wr_req_o(wr_req), .wr_addr_o(wr_addr), .wr_be_o(wr_be), .wr_wdata_o(wr_wdata),
    .wr_gnt_i(1'b1), .wr_done_i(1'b0), .bus_err_i(1'b0),
    .irq_o(irq), .flush_o(flush), .ext_pending_i(1'b0)
  );

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      rd_rvalid <= 1'b0;
      rd_rdata  <= '0;
    end else begin
      rd_rvalid <= rd_req;
      rd_rdata  <= rd_req ? mem[rd_addr >> 4] : '0;
      if (wr_req) begin
        for (int b = 0; b < 16; b++)
          if (wr_be[b]) mem[wr_addr >> 4][8*b +: 8] <= wr_wdata[8*b +: 8];
      end
    end
  end

  initial begin
    for (int i = 0; i < 64; i++) prog[i] = 8'h00;
    $readmemh("prog.hex", prog);
    $readmemh("mem_init.hex", mem);
    $readmemh("mem_final.hex", exp);
    repeat (3) @(posedge clk);
    @(negedge clk) rst_n = 1'b1;
    for (int i = 0; i < 64; i += 4) begin
      @(negedge clk);
      reg_req = 1'b1; reg_we = 1'b1; reg_addr = 12'h100 + 12'(i);
      reg_wdata = {{prog[i+3], prog[i+2], prog[i+1], prog[i]}};
    end
    @(negedge clk);
    reg_req = 1'b1; reg_we = 1'b1; reg_addr = 12'h008; reg_wdata = 32'd1;
    @(negedge clk);
    reg_req = 1'b0; reg_we = 1'b0;
    for (int c = 0; c < 10000; c++) begin
      @(negedge clk);
      reg_req = 1'b1; reg_we = 1'b0; reg_addr = 12'h00C;
      if (reg_rvalid && reg_rdata[1]) break;
    end
    for (int w = 0; w < MEM_WORDS; w++) begin
      if (mem[w] !== exp[w]) begin
        $display("FAIL word %0d: got %h want %h", w, mem[w], exp[w]);
        $fatal(1);
      end
    end
    $display("PASS");
    $finish;
  end
endmodule
""")
    obj_dir = tmp_path / "obj"
    cmd = ["verilator", "--binary", "-Wno-fatal", "--top-module", "tb_vectors",
           "-Mdir", str(obj_dir), *(str(s) for s in SOURCES), str(tb_sv)]
    subprocess.run(cmd, check=True, cwd=tmp_path)
    res = subprocess.run([str(obj_dir / "Vtb_vectors")], check=True, cwd=tmp_path, capture_output=True, text=True)
    assert "PASS" in res.stdout
