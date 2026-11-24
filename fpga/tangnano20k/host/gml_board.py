# SPDX-FileCopyrightText: 2026 Harishankar Narayanan
# SPDX-License-Identifier: Apache-2.0 WITH SHL-2.1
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
for p in ("model", "verif", "verif/tb"):
    sys.path.insert(0, str(ROOT / p))

REG_ID, REG_HW, REG_CTRL, REG_STATUS, REG_HW2 = 0x000, 0x004, 0x008, 0x00C, 0x018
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
    for i in range(0, len(data), MAX_DATA):
        yield frame(0x04, (addr + i).to_bytes(2, "little") + data[i:i + MAX_DATA]), 0


def rd_mem(addr, n):
    out = bytearray()
    for i in range(0, n, MAX_DATA):
        k = min(MAX_DATA, n - i)
        out += yield frame(0x05, (addr + i).to_bytes(2, "little") + bytes([k])), k
    return bytes(out)


def info():
    pg = yield from ping()
    ident = yield from rd_reg(REG_ID)
    hw = yield from rd_reg(REG_HW)
    hw2 = yield from rd_reg(REG_HW2)
    return dict(pg, id=ident, hw_config=hw, hw_config2=hw2, **decode_hw(hw, hw2))


def decode_hw(hw, hw2):
    return dict(T=hw & 0xFF, fifo_depth=(hw >> 8) & 0xFF, macq_depth=(hw >> 16) & 0xF, shared=(hw >> 20) & 1,
                prog_bytes=4 * (hw >> 24), walk=hw2 & 1, epi=(hw2 >> 1) & 1, round1=(hw2 >> 2) & 1,
                b_int4=(hw2 >> 3) & 1, perf=(hw2 >> 4) & 1, wr_ack=(hw2 >> 5) & 1, csa=(hw2 >> 6) & 1,
                mac_pipe1=(hw2 >> 7) & 1, epi_lanes=1 << ((hw2 >> 16) & 0xF))


def model_params(hw: dict):
    """The model's Params fields for the board's build, from HW_CONFIG / HW_CONFIG2."""
    return dict(tile=hw["T"], fifo_depth=hw["fifo_depth"], mac_queue_depth=hw["macq_depth"],
                prog_bytes=hw["prog_bytes"], epi_lanes=hw["epi_lanes"], mac_pipe=1 if hw["mac_pipe1"] else 2,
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
    from gml_cocotb import case_epi, layer_gemm, model_run, operands
    from gemmlet import requant
    from gemmlet.core import Params, read_c, reference
    from gemmlet.programs import NOT_A_PRODUCT
    p = Params(**base, mem_latency=case["lat"], gnt_stall=0.0 if not variable else case.get("stall", 0.0),
               gnt_seed=case["seed"], **({"wr_resp_latency": case["wr_lat"]} if variable and "wr_lat" in case else {}),
               **({"out_bytes": 1, "out_shift": case["shift"]} if "shift" in case else {}),
               **({"out_bytes": 1} if case.get("epi") else {}),
               **({"walk_cols": case["walk"]} if "walk" in case else {}),
               **({"b_int4": True} if case["b"] in ("s4", "u4") else {}))
    a, b = operands(case)
    mem0, prog, layout, mem_model, s, _ = model_run(a, b, p, case)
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
    if e is not None:
        want = requant.requantize(reference(a, b), e["bias"], e["m0"], np.clip(e["shift"], -31, 30),
                                  e["zp"], e["act_min"], e["act_max"], e.get("rounding", "double"))
    else:
        want = (np.clip(reference(a, b) >> p.out_shift, -128, 127).astype(np.int8)
                if p.out_bytes == 1 else reference(a, b))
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
    for key in ("prog", "fuzz", "misalign", "shift", "epi", "layer", "walk", "dist", "round1"):
        if key in c:
            name += f" {key}={c[key]}"
    return name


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
    ap.add_argument("cmd", choices=("info", "memtest", "gemm", "regress"))
    ap.add_argument("args", nargs="*")
    ap.add_argument("--port")
    ap.add_argument("--baud", type=int, default=115_200)
    ap.add_argument("-k", help="run only cases whose name contains this")
    a = ap.parse_args()
    link = SerialLink(a.port, a.baud)
    hw = link.run(info())
    var = hw["version"] >= 2
    print(f"[board] {link.port}: ID {hw['id']:#010x}, T={hw['T']} FIFO {hw['fifo_depth']} MACQ {hw['macq_depth']} "
          f"PROG {hw['prog_bytes']} B, epilogue {hw['epi']} ({hw['epi_lanes']} lanes), walk {hw['walk']}, "
          f"4-bit B {hw['b_int4']}, PERF {hw['perf']}, WR_ACK {hw['wr_ack']}, memory {hw['mem_kib']} KiB "
          f"({'SDRAM via AXI, variable timing' if var else 'block RAM, fixed timing'})")
    if a.cmd == "info":
        return 0
    if a.cmd == "memtest":
        t0 = time.time()
        bad = link.run(memtest(hw["mem_kib"] * 1024))
        print(f"[board] memtest {hw['mem_kib']} KiB x 3 patterns: {bad} bad bytes ({time.time() - t0:.0f} s)")
        return 1 if bad else 0
    base = model_params(hw)
    from test_rtl import CONFIGS, case
    if a.cmd == "gemm":
        m, n, k = (int(x) for x in a.args[:3])
        cases = [("gemm", case(m, n, k, lat=2))]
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
