# SPDX-FileCopyrightText: 2026 Harishankar Narayanan
# SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
"""Host side of the Tang Nano 20K board design (fpga/tangnano20k/rtl/gmlb_board.sv): run GEMM
cases on the FPGA and check them against the cycle model, as the RTL regression does.

    python3 fpga/tangnano20k/host/gml_board.py info                    # PING, ID, HW_CONFIG, HW_CONFIG2
    python3 fpga/tangnano20k/host/gml_board.py memtest                 # patterns over the whole operand memory
    python3 fpga/tangnano20k/host/gml_board.py gemm 16 16 16           # one GEMM
    python3 fpga/tangnano20k/host/gml_board.py regress t4 t4_epi       # the regression's case lists for these configs

Every case is checked three ways: the final memory equals the model's (so C is the model's C,
which the model checks against numpy, and TFLite for network layers), the five PERF counters
equal the model's Stats (PERF_CYCLES is the cycle count), and STATUS's error code is the model's.
On the block-RAM board (PING version 1) only cases its memory can reproduce run: SRAM latency 1
(case lat = 2, model mem_latency 2) without grant stalls. On the AXI board (version 2, SDRAM
behind gml_axi_mem) the memory timing varies, so every case runs whatever its timing, the cycle
count is reported but not compared, and a case that stops on an error is checked by its error
code only (how far it got before the error depends on the timing).

The protocol is written once, as generators that yield (frame, reply length) and receive the
reply's payload (sans-IO), so the same code drives the board (SerialLink) and its Verilator
simulation (fpga/tangnano20k/sim/sim_board.py).
"""
import argparse
import glob
import sys
import time
from pathlib import Path

import numpy as np

ROOT = Path(__file__).resolve().parents[3]
for p in ("model", "verif", "verif/tb", "bench/e2e"):
    sys.path.insert(0, str(ROOT / p))

REG_ID, REG_HW, REG_CTRL, REG_STATUS, REG_HW2, REG_HW3 = 0x000, 0x004, 0x008, 0x00C, 0x018, 0x034
REG_PERF = {"cycles": 0x020, "instret": 0x024, "beats": 0x028, "reads": 0x02C, "writes": 0x030}
REG_PROG = 0x100
MAX_DATA = 56                                       # bytes per WR_MEM / RD_MEM frame


def crc8(data: bytes) -> int:
    c = 0
    for d in data:
        c ^= d
        for _ in range(8):
            c = ((c << 1) ^ 0x07) & 0xFF if c & 0x80 else (c << 1) & 0xFF
    return c


def frame(cmd: int, payload: bytes = b"") -> bytes:
    body = bytes([cmd, len(payload)]) + payload
    return b"\xA5" + body + bytes([crc8(body)])


class BoardError(Exception):
    pass


# ------------------------------------------------------------------ protocol (generators)
def ping():
    r = yield frame(0x01), 6
    if r[:3] != b"GMB":
        raise BoardError(f"PING reply {r!r}")
    return dict(version=r[3], mem_kib=int.from_bytes(r[4:6], "little"))


def wr_reg(addr, data):
    yield frame(0x02, addr.to_bytes(2, "little") + (data & 0xFFFFFFFF).to_bytes(4, "little")), 0


def rd_reg(addr):
    r = yield frame(0x03, addr.to_bytes(2, "little")), 4
    return int.from_bytes(r, "little")


def wr_mem(addr, data: bytes):
    i, n = 0, len(data)
    while i < n:
        cur = addr + i
        lim = 0x10000 - (cur & 0xFFFF) if (cur < 0x10000 and cur + MAX_DATA > 0x10000) else MAX_DATA
        k = min(MAX_DATA, lim, n - i)
        cmd = 0x14 if (cur & 0x10000) else 0x04
        yield frame(cmd, (cur & 0xFFFF).to_bytes(2, "little") + data[i:i + k]), 0
        i += k


def rd_mem(addr, n):
    out = bytearray()
    i = 0
    while i < n:
        cur = addr + i
        lim = 0x10000 - (cur & 0xFFFF) if (cur < 0x10000 and cur + MAX_DATA > 0x10000) else MAX_DATA
        k = min(MAX_DATA, lim, n - i)
        cmd = 0x15 if (cur & 0x10000) else 0x05
        out += yield frame(cmd, (cur & 0xFFFF).to_bytes(2, "little") + bytes([k])), k
        i += k
    return bytes(out)


def info():
    pg = yield from ping()
    ident = yield from rd_reg(REG_ID)
    hw = yield from rd_reg(REG_HW)
    hw2 = yield from rd_reg(REG_HW2)
    hw3 = yield from rd_reg(REG_HW3)
    return dict(pg, id=ident, hw_config=hw, hw_config2=hw2, hw_config3=hw3, **decode_hw(hw, hw2, hw3))


def decode_hw(hw, hw2, hw3=1):
    mp = 1 if ((hw2 >> 7) & 1) else (3 if ((hw3 >> 3) & 1) else 2)
    return dict(T=hw & 0xFF, fifo_depth=(hw >> 8) & 0xFF, macq_depth=(hw >> 16) & 0xF, shared=(hw >> 20) & 1,
                banks=1 if ((hw >> 22) & 1) else 2, chain=(hw >> 23) & 1,
                prog_bytes=4 * (hw >> 24), walk=hw2 & 1, epi=(hw2 >> 1) & 1, round1=(hw2 >> 2) & 1,
                b_int4=(hw2 >> 3) & 1, perf=(hw2 >> 4) & 1, wr_ack=(hw2 >> 5) & 1, csa=(hw2 >> 6) & 1,
                mac_pipe1=(hw2 >> 7) & 1, mac_pipe=mp, epi_lanes=1 << ((hw2 >> 16) & 0xF),
                load_c=hw3 & 1, k_depth=1 << ((hw3 >> 1) & 0x3))


def model_params(hw: dict):
    """The model's Params fields for the board's build, from HW_CONFIG / HW_CONFIG2 / HW_CONFIG3."""
    return dict(tile=hw["T"], banks=hw.get("banks", 2), k_depth=hw.get("k_depth", 1),
                fifo_depth=hw["fifo_depth"], mac_queue_depth=hw["macq_depth"],
                prog_bytes=hw["prog_bytes"], epi_lanes=hw["epi_lanes"], mac_pipe=hw.get("mac_pipe", 2),
                load_c=bool(hw.get("load_c", 1)),
                **({"wr_ack": True} if hw["wr_ack"] else {}), **({} if hw["epi"] else {"epilogue": False}))


def memtest(n, seed=1):
    """Write and read back three patterns over the first n bytes; returns the number of bad bytes."""
    rng = np.random.default_rng(seed)
    bad = 0
    for pat in (np.arange(n, dtype=np.uint32).astype(np.uint8) ^ (np.arange(n) >> 8).astype(np.uint8),
                rng.integers(0, 256, n, dtype=np.uint8), np.uint8(255) - rng.integers(0, 256, n, dtype=np.uint8)):
        yield from wr_mem(0, pat.tobytes())
        back = yield from rd_mem(0, n)
        bad += int(np.count_nonzero(np.frombuffer(back, np.uint8) != pat))
    return bad


def board_case(case: dict, variable: bool = False) -> bool:
    """True if the board can run the case: on the block-RAM board, its memory reproduces the case's
    timing (SRAM latency 1, no stalls); on the AXI board (variable timing) any case without an
    injected bus error or a program-buffer poke during the run."""
    if "bus_err" in case or "rresp_err" in case or case.get("prog_poke"):
        return False
    return variable or (case.get("lat") == 2 and not case.get("stall") and "wr_lat" not in case)


def run_case(case: dict, base: dict, mem_bytes: int, shadow: dict, timeout_polls=200_000, variable=False):
    """One regression case on the board. `base`: model Params fields of the build; `shadow`: the
    host's copy of the board memory (only changed bytes are written); `variable`: the board's memory
    timing differs from the case's (AXI board), so cycles are not compared and an error case is
    checked by its code only. Returns (ok, message)."""
    from gml_cocotb import case_c_init, case_epi, layer_gemm, model_run, operands
    from gemmlet import requant
    from gemmlet.core import Params, read_c, reference
    from gemmlet.programs import NOT_A_PRODUCT
    p = Params(**base, mem_latency=case["lat"], gnt_stall=0.0 if not variable else case.get("stall", 0.0),
               gnt_seed=case["seed"], **({"wr_resp_latency": case["wr_lat"]} if variable and "wr_lat" in case else {}),
               **({"out_bytes": 1} if ("shift" in case or case.get("epi") or case.get("chain")) else {}),
               **({"out_shift": case["shift"]} if "shift" in case else {}),
               **({"chain_c": True} if case.get("chain") else {}),
               **({"walk_cols": case["walk"]} if "walk" in case else {}),
               **({"b_int4": True} if case["b"] in ("s4", "u4") else {}))
    a, b = operands(case)
    mem0, prog, layout, mem_model, s, _ = model_run(a, b, p, case)
    if len(prog) > p.prog_bytes:
        return None, f"prog {len(prog)} B > PROG_BYTES {p.prog_bytes} B"
    n = len(mem0)
    if n > mem_bytes:
        return None, f"image {n} B > board memory {mem_bytes} B"
    # memory image: write only what differs from the board's current contents
    old = shadow.get("mem")
    img = mem0.tobytes()
    if old is None or len(old) < n:
        yield from wr_mem(0, img)
    else:
        i = 0
        while i < n:
            if img[i] != old[i]:
                j = min(n, i + MAX_DATA)
                yield from wr_mem(i, img[i:j])
                i = j
            else:
                i += 1
    padded = prog + bytes(p.prog_bytes - len(prog))
    for i in range(0, len(padded), 4):
        yield from wr_reg(REG_PROG + i, int.from_bytes(padded[i:i + 4], "little"))
    yield from wr_reg(REG_CTRL, 1)
    for _ in range(timeout_polls):
        st = yield from rd_reg(REG_STATUS)
        if not st & 0x11:                              # not BUSY, not PENDING
            break
    else:
        yield from wr_reg(REG_CTRL, 2)                 # ABORT
        shadow.pop("mem", None)
        return False, f"hang (model {s.cycles} cycles)"
    perf = {}
    for k, addr in REG_PERF.items():
        perf[k] = yield from rd_reg(addr)
    back = yield from rd_mem(0, n)
    got = np.frombuffer(back, np.uint8).copy()
    shadow["mem"] = bytearray(back) + (old[n:] if old is not None and len(old) > n else b"")
    errs = []
    got_err = (st >> 8) & 0xF if st & 0x4 else 0
    if variable and s.error:
        if got_err != s.error:
            errs.append(f"error code board {got_err} vs model {s.error} (STATUS {st:#x})")
        return (not errs), ("; ".join(errs) if errs else f"error {got_err} as the model")
    if not np.array_equal(got, mem_model):
        errs.append(f"final memory differs from model ({int(np.count_nonzero(got != mem_model))} bytes)")
    e = case_epi(case, b.shape[1])
    c_init = case_c_init(case, a.shape[0], b.shape[1])
    ref_ab = reference(a, b, c_init)
    if e is not None:
        want = requant.requantize(ref_ab, e["bias"], e["m0"], np.clip(e["shift"], -31, 30),
                                  e["zp"], e["act_min"], e["act_max"], e.get("rounding", "double"))
    else:
        want = (np.clip(ref_ab >> p.out_shift, -128, 127).astype(np.int8)
                if p.out_bytes == 1 else ref_ab)
    if not s.error and "misalign" not in case and case.get("prog") not in NOT_A_PRODUCT and "fuzz" not in case \
            and not np.array_equal(read_c(got, layout), want):
        errs.append("C differs from numpy")
    if "layer" in case and not np.array_equal(read_c(got, layout), layer_gemm(case)[1]):
        errs.append("C differs from TFLite")
    expect = {"cycles": s.cycles, "instret": s.instructions, "beats": s.beats, "reads": s.read_vectors,
              "writes": s.write_vectors}
    for k, v in expect.items():
        if perf[k] != v & 0xFFFFFFFF and not (variable and k == "cycles"):
            errs.append(f"PERF_{k.upper()} board {perf[k]} vs model {v}")
    if got_err != s.error:
        errs.append(f"error code board {got_err} vs model {s.error} (STATUS {st:#x})")
    msg = f"{perf['cycles']} cycles" + (f" (model {s.cycles})" if variable else "")
    return (not errs), ("; ".join(errs) if errs else msg)


def case_name(c):
    name = f"{c['m']}x{c['n']}x{c['k']} {c['a']}/{c['b']} seed={c['seed']}"
    for key in ("prog", "fuzz", "misalign", "shift", "epi", "chain", "c_init", "layer", "walk", "dist", "round1"):
        if key in c:
            name += f" {key}={c[key]}"
    return name


def _sync_mem_diff(img: bytes, shadow: dict):
    old = shadow.get("mem")
    n = len(img)
    if old is None or len(old) < n:
        yield from wr_mem(0, img)
    else:
        i = 0
        while i < n:
            if img[i] != old[i]:
                j = min(n, i + MAX_DATA)
                yield from wr_mem(i, img[i:j])
                i = j
            else:
                i += 1


def run_network(net_name: str, seed: int, base: dict, mem_bytes: int, shadow: dict,
                timeout_polls: int = 200_000, variable: bool = False):
    """Run an entire MLPerf Tiny network (`dscnn` or `resnet8`) end-to-end on the board,
    chunking spatial rows (`M`) on multiples of `T` if a layer exceeds `mem_bytes`, checking
    every core op's `PERF_*` and `STATUS` against `GemmletCore` and every op's output tensor
    bit-exact against TFLite's golden reference (`bench/e2e`)."""
    import tflite_ref as tr
    from gemmlet.core import GemmletCore, Params, build_gemm, read_c

    net = tr.load(net_name)
    if seed not in net.seeds:
        seed = net.seeds[0]
    t_sz = base["tile"]
    tensors = {net.inputs[0]: net.golden(seed, net.inputs[0])}
    total_cycles = 0
    core_ops = 0
    chunks_run = 0
    last_logits = None
    for op_i, op in enumerate(net.ops):
        kind = op["kind"]
        if kind == "SOFTMAX":
            break
        in_ids = op["inputs"][:2] if kind == "ADD" else op["inputs"][:1]
        x = [tensors[i] for i in in_ids]
        if kind in tr.ROUNDING:
            g = tr.lower(net, op, x[0])
            m_tot = g.a.shape[0]
            walk = m_tot <= 2 * t_sz
            p = Params(**base, mem_latency=2, out_bytes=1, walk_cols=walk)
            # Pick largest tile-aligned M chunk whose packed workspace fits in board memory
            m_step = m_tot
            while True:
                mem_probe, _, _ = build_gemm(g.a[:m_step], g.b, p, g.epi)
                if len(mem_probe) <= mem_bytes:
                    break
                m_step = max(t_sz, ((m_step // 2) // t_sz) * t_sz)
                if m_step == t_sz and len(build_gemm(g.a[:t_sz], g.b, p, g.epi)[0]) > mem_bytes:
                    return False, f"{net_name} op#{op_i} does not fit even at M={t_sz}", 0
            rows_out = []
            for r0 in range(0, m_tot, m_step):
                a_sub = g.a[r0:r0 + m_step]
                p_sub = Params(**base, mem_latency=2, out_bytes=1, walk_cols=(a_sub.shape[0] <= 2 * t_sz))
                mem0, prog, layout = build_gemm(a_sub, g.b, p_sub, g.epi)
                core = GemmletCore(mem0.copy(), prog, p_sub)
                st_model = core.run()
                img = mem0.tobytes()
                yield from _sync_mem_diff(img, shadow)
                padded = prog + bytes(p_sub.prog_bytes - len(prog))
                for i in range(0, len(padded), 4):
                    yield from wr_reg(REG_PROG + i, int.from_bytes(padded[i:i + 4], "little"))
                yield from wr_reg(REG_CTRL, 1)
                for _ in range(timeout_polls):
                    st = yield from rd_reg(REG_STATUS)
                    if not st & 0x11:
                        break
                else:
                    yield from wr_reg(REG_CTRL, 2)
                    shadow.pop("mem", None)
                    return False, f"{net_name} op#{op_i} hang", total_cycles
                perf = {}
                for k, addr in REG_PERF.items():
                    perf[k] = yield from rd_reg(addr)
                c_off = layout["c_base"]
                c_len = layout["m"] * layout["c_ld"]
                c_bytes = yield from rd_mem(c_off, c_len)
                cur_mem = bytearray(img)
                cur_mem[c_off:c_off + c_len] = c_bytes
                old = shadow.get("mem")
                shadow["mem"] = cur_mem + (old[len(cur_mem):] if old is not None and len(old) > len(cur_mem) else b"")
                if (st & 0xC) != 0:
                    return False, f"{net_name} op#{op_i} unexpected STATUS {st:#x}", total_cycles
                expect = {"cycles": st_model.cycles, "instret": st_model.instructions,
                          "beats": st_model.beats, "reads": st_model.read_vectors, "writes": st_model.write_vectors}
                for k, v in expect.items():
                    if perf[k] != (v & 0xFFFFFFFF) and not (variable and k == "cycles"):
                        return False, f"{net_name} op#{op_i} PERF_{k} {perf[k]} != {v}", total_cycles
                total_cycles += perf["cycles"]
                chunks_run += 1
                rows_out.append(read_c(np.frombuffer(cur_mem, np.uint8), layout))
            y = np.concatenate(rows_out, axis=0).reshape(g.out_shape)
            core_ops += 1
        elif kind == "DEPTHWISE_CONV_2D":
            y = tr.depthwise(net, op, x[0])
        elif kind == "ADD":
            y = tr.add(net, op, x[0], x[1])
        elif kind == "AVERAGE_POOL_2D":
            y = tr.average_pool(net, op, x[0])
        elif kind == "RESHAPE":
            y = x[0].reshape(net.tensors[op["outputs"][0]]["shape"])
        else:
            raise ValueError(f"unsupported op {kind}")
        out_idx = op["outputs"][0]
        if not np.array_equal(y, net.golden(seed, out_idx)):
            return False, f"{net_name} seed={seed} op#{op_i} ({kind}) differs from TFLite golden", total_cycles
        tensors[out_idx] = y
        last_logits = y
    pred = int(np.argmax(last_logits))
    return True, f"PASS pred={pred} core_ops={core_ops} chunks={chunks_run} core_cycles={total_cycles}", total_cycles


def make_soak_cases(count: int, seed0: int, load_c: bool = True, epi: bool = True) -> list[tuple[str, dict]]:
    import random
    from test_rtl import case
    rng = random.Random(seed0)
    out = []
    for i in range(count):
        s = seed0 + i
        kind = i % 5
        m = rng.choice((1, 4, 7, 8, 12, 16, 20))
        n = rng.choice((4, 8, 12, 16, 20))
        k = rng.choice((4, 8, 13, 16, 24))
        if kind == 0:
            c = dict(case(m, n, k, lat=2, seed=s), fuzz=s, **({"epi": True} if epi else {}))
        elif kind == 1 and load_c:
            c = dict(case(m, n, k, lat=2, seed=s), c_init=True)
        elif kind == 2 and epi:
            c = dict(case(m, n, k, lat=2, seed=s), epi=True, round1=bool(i & 1), walk=bool(i & 2))
        elif kind == 3:
            c = case(m, n, k, "s8", rng.choice(("s4", "u4")), lat=2, seed=s)
        else:
            c = dict(case(m, n, k, lat=2, seed=s), shift=5, chain=True)
        out.append(("soak", c))
    return out


# ------------------------------------------------------------------ the board over serial
class SerialLink:
    def __init__(self, port=None, baud=115_200, retries=3):
        import serial
        ports = [port] if port else sorted(glob.glob("/dev/cu.usbserial-*"))
        self.s, self.retries, self.frames = None, retries, 0
        for pt in ports:
            try:
                s = serial.Serial(pt, baud, timeout=0.5)
            except serial.SerialException:
                continue
            self.s = s
            try:
                self.run(ping())
                self.port = pt
                break
            except BoardError:
                s.close()
                self.s = None
        if self.s is None:
            raise BoardError(f"no board answered PING on {', '.join(ports) or 'no port'}")

    def exchange(self, req: bytes, n: int) -> bytes:
        for attempt in range(self.retries + 1):
            self.s.write(req)
            r = self.s.read(4 + n)
            if len(r) == 4 + n and r[0] == 0x5A and r[1] == req[1] and r[2] == n and crc8(r[1:-1]) == r[-1]:
                self.frames += 1
                return r[3:-1]
            time.sleep(0.01)
            self.s.reset_input_buffer()
        raise BoardError(f"no valid reply to command {req[1]:#04x} after {attempt + 1} tries (last {r.hex()})")

    def run(self, gen):
        try:
            req, n = next(gen)
            while True:
                req, n = gen.send(self.exchange(req, n))
        except StopIteration as stop:
            return stop.value


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("cmd", choices=("info", "memtest", "gemm", "regress", "e2e", "soak"))
    ap.add_argument("args", nargs="*")
    ap.add_argument("--port")
    ap.add_argument("--baud", type=int, default=115_200)
    ap.add_argument("--count", type=int, default=200, help="case count for 'soak'")
    ap.add_argument("--seed", type=int, default=10_000, help="starting seed for 'soak' or 'e2e'")
    ap.add_argument("-k", help="run only cases whose name contains this")
    a = ap.parse_args()
    link = SerialLink(a.port, a.baud)
    hw = link.run(info())
    var = hw["version"] >= 2
    print(f"[board] {link.port}: ID {hw['id']:#010x}, T={hw['T']} FIFO {hw['fifo_depth']} MACQ {hw['macq_depth']} "
          f"PROG {hw['prog_bytes']} B, epilogue {hw['epi']} ({hw['epi_lanes']} lanes), LOAD_C {hw['load_c']}, "
          f"walk {hw['walk']}, 4-bit B {hw['b_int4']}, PERF {hw['perf']}, WR_ACK {hw['wr_ack']}, "
          f"memory {hw['mem_kib']} KiB ({'SDRAM via AXI, variable timing' if var else 'block RAM, fixed timing'})")
    if a.cmd == "info":
        return 0
    if a.cmd == "memtest":
        t0 = time.time()
        bad = link.run(memtest(hw["mem_kib"] * 1024))
        print(f"[board] memtest {hw['mem_kib']} KiB x 3 patterns: {bad} bad bytes ({time.time() - t0:.0f} s)")
        return 1 if bad else 0
    base = model_params(hw)
    if a.cmd == "e2e":
        nets = a.args or ["dscnn", "resnet8"]
        shadow, fails, t0 = {}, [], time.time()
        for net_name in nets:
            ok, msg, _ = link.run(run_network(net_name, a.seed, base, hw["mem_kib"] * 1024, shadow, variable=var))
            print(f"[board] {'ok  ' if ok else 'FAIL'} e2e {net_name} (seed={a.seed}): {msg}", flush=True)
            if not ok:
                fails.append(f"{net_name}: {msg}")
        print(f"[board] e2e {len(nets) - len(fails)}/{len(nets)} passed in {time.time() - t0:.1f} s ({link.frames} frames)")
        return 1 if fails else 0
    from test_rtl import CONFIGS, case
    if a.cmd == "gemm":
        m, n, k = (int(x) for x in a.args[:3])
        cases = [("gemm", case(m, n, k, lat=2))]
    elif a.cmd == "soak":
        cases = make_soak_cases(a.count, a.seed, load_c=bool(hw.get("load_c", 1)), epi=bool(hw["epi"]))
        print(f"[board] soak: {len(cases)} seeded fuzz + random GEMM/LOAD_C/epilogue/W4/chain cases (seed0={a.seed})")
    else:
        cases = [(cfg, c) for cfg in a.args for c in CONFIGS[cfg][2] if board_case(c, var)]
        skipped = sum(1 for cfg in a.args for c in CONFIGS[cfg][2] if not board_case(c, var))
        print(f"[board] {len(cases)} cases from {', '.join(a.args)} ({skipped} skipped: "
              f"{'bus errors or program pokes' if var else 'need other memory timing'})")
    shadow, fails, done, t0 = {}, [], 0, time.time()
    for cfg, c in cases:
        name = f"{cfg}: {case_name(c)}"
        if a.k and a.k not in name:
            continue
        if c.get("epi") and not hw["epi"]:
            continue
        if c.get("c_init") and not hw.get("load_c", 1):
            continue
        ok, msg = link.run(run_case(c, base, hw["mem_kib"] * 1024, shadow, variable=var))
        if ok is None:
            print(f"[board] skip {name}: {msg}")
            continue
        done += 1
        if not ok:
            fails.append(f"{name}: {msg}")
        print(f"[board] {'ok  ' if ok else 'FAIL'} {name}: {msg}", flush=True)
    print(f"[board] {done - len(fails)}/{done} passed in {time.time() - t0:.0f} s ({link.frames} frames)")
    for f in fails[:20]:
        print(f"[board]   {f}")
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main())
