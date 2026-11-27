# SPDX-FileCopyrightText: 2026 Harishankar Narayanan
# SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
"""Cycle-level model of Gemmlet int8 matrix core (spec rev 5, docs/specification.md).

The simulator executes the real instruction bytes. The arithmetic is done the way the hardware
does it: 9x9 multiplies, per-quadrant operand selection for the k-depth arity modes, and
carry-save (sum, carry) accumulation in 32 bits. C therefore comes out of the same model that
produces the cycle count.

Size parameters: tile T (T x T output tile, T*T multipliers; the spec's design point is T = 8) and
port width W bytes (default 2T, which balances the read port against the multiplier array).

Per-cycle order: memory responses land -> MAC unit -> memory port(s) -> front end.

Modelling assumptions (stated in model/README.md):
  * Front end decodes 1 instruction/cycle; loops are zero-overhead (loop buffer).
  * CFG waits until the MAC and stream command queues are empty so queued work always sees the
    configuration under which it was issued.
  * ZERO_C and SWAP_C are bank-pointer operations that take no MAC cycle. Per cycle the MAC unit
    consumes at most one of them, followed by at most one VOUTER_MAC.
  * Loop bodies contain only 1-byte instructions (a CFG reached inside a loop is ERR_CFG_LOOP).
  * Errors (spec 6.4) stop the core at the end of the cycle that finds them, with the RTL's
    error code (Stats.error): the front end checks the instruction it executes (opcode and
    reserved argument bits, CFG register and value ranges, CFG in a loop, loop depth / non-zero
    body / inner loop within outer / a second LOOP_T, running past the PROG_BYTES program
    buffer, which is NOP-padded), the stream engine checks a panel base when it loads it,
    the MAC unit checks a tile's C address and C_LD when its drain starts (ERR_ALIGN), and FENCE
    or a full MAC queue checks for leftover or starved operands (ERR_OPERAND: also a head that
    waits for an operand whose stream is done while the other stream is blocked on a full FIFO).
  * VOUTER_MAC needs all of its operand bytes present when it starts, and pops them at the start.
  * SRAM reads are fully pipelined with a fixed latency, one W-byte read per cycle.
  * Port grants come from GrantSource: always granted by default, or seeded random OBI `gnt`
    back-pressure (gnt_stall, gnt_seed) that the RTL testbench reproduces draw for draw.
    A request that is not granted is held unchanged until it is (OBI/AXI request stability):
    no re-arbitration of the read stream, and on a shared port no read/write swap.
  * No SRAM bank conflicts.
  * A panel buffer (panel_bytes > 0, spec 10.9): an A panel no larger than the buffer is kept as
    it is read; a later STREAM_A of the same panel (the next tiles of the tile row) is replayed
    from the buffer, one W-byte vector per cycle without using the memory port. QA receives its
    vectors in order: a replay waits until no A read is in flight, and an A read waits until no
    replayed vector is.
  * Output requantization (MODE_OUT_INT8, spec 6.1, 10.1): C as int8 =
    clip(acc >> out_shift, -128, 127), T values per drain write by default (drain_lanes overrides).
  * Chaining output layout (MODE[12], MODE_CHAIN_C, int8 output, spec 10.5; Params.chain_c sets it
    in build_gemm): C is written in the next layer's A-panel order, column-major with
    w = panel_width(rows) bytes per column and W/w columns per W-byte write, so it is already
    packed as the next layer's A with half (full-height) or a quarter (half-height) of the int8
    row-layout write transactions. Padding rows within w are written as zero; C_LD is unused.
    The array accumulates C^T in this mode (operands, shape and signs swapped at its inputs), so
    the drain's row port reads one C column per cycle: shift-only int8 (MODE[2]) packs W/w columns
    into a staged word, written with its last column, and the bank is free once its last column is
    read (the word leaves staging ahead of the next drain's first); the TFLite epilogue
    (MODE[9]/MODE[10]) takes W/min(epi_lanes, w) cycles per W-byte word. Works with MODE[8] and
    MODE[11]. Params.chain_impl = "snapshot" models the v0.3 column-group port study (a 1-cycle wide
    snapshot of 2T values; chain_snapshot = False its T-1-cycle row-serial variant).
  * TFLite int8 epilogue (MODE[9], spec 10.1; run_gemm(..., epi=...)): the drain requantizes
    with per-column (bias, M0, shift) from the table at CFG EPI_BASE, loaded (5 port words) through
    the read port ahead of A/B reads when the tile column changes, epi_lanes values per cycle, a
    row written G = T / epi_lanes cycles apart (epi_latency before the first), the lanes held
    while a row's write waits for gnt. MODE[10] (MODE_ROUND1) selects TFLITE_SINGLE_ROUNDING
    instead of TFLite's default double rounding (requant.mbqm).
  * A column-major tile walk (MODE[8], MODE_WALK_COLS; Params.walk_cols sets it in build_gemm;
    bench/model/dse.md section 12): LOOP_T walks down tile columns, so consecutive tiles share the B panel; the
    panel buffer then keeps B instead of A.
  * 4-bit B (MODE[11], MODE_B_INT4; Params.b_int4 sets it in build_gemm): B panels
    hold two columns per byte (packing.pack_b4), so a B panel and its tile-column stride are half
    the bytes; a VOUTER_MAC pops c*d bytes of B (half a W-byte vector for full-row shapes, which
    the next one finishes) and unpacks them in front of the array (packing.unpack4), sign-extended
    with MODE_B_SIGNED. MODE[11] may change only before the run's first STREAM, as MODE[8].
  * Write completion: by default a write is complete when granted (SRAM). With wr_ack (an
    interconnect such as AXI, where a write completes at its B response) each granted write
    completes wr_resp_latency cycles later, FENCE waits until none is outstanding, and no new
    write is requested while wr_out_max are outstanding.
"""
import math
from collections import deque, defaultdict
from dataclasses import dataclass, field

import numpy as np

from . import isa, requant
from .packing import kp, auto_shape, panel_width, unpack4

# Max products an accumulate cell in each (T/2 x T/2) quadrant may sum per cycle (spec section 4.1).
HW_CELL_ARITY = {(0, 0): 4, (0, 1): 2, (1, 0): 2, (1, 1): 1}


class _AutoPort(int):
    """Marker int subclass so dataclasses.replace(Params(), tile=16) recomputes port_bytes = 2*tile."""


@dataclass
class Params:
    tile: int = 8                # T: output tile is T x T, the array has T*T multipliers
    port_bytes: int = 0          # W: read port (and write port) width in bytes; 0 -> 2*T (balanced)
    mem_latency: int = 2         # cycles from read issue to data in FIFO
    fifo_depth: int = 8          # QA / QB depth, in W-byte vectors
    mac_queue_depth: int = 4     # VOUTER_MAC / SWAP_C / ZERO_C command queue
    stream_queue_depth: int = 2  # STREAM_A / STREAM_B command queues
    mac_pipe: int = 2            # MUL + ACC stages: a beat's result is in SC this many cycles later
    cpa_latency: int = 1         # drain: carry-propagate before the first write
    shared_port: bool = False    # True: drain writes share the single read port
    banks: int = 2               # 1: ablation - compute must wait while the only SC bank drains
    gnt_stall: float = 0.0       # probability that a port's gnt is withheld in a cycle (OBI back-pressure)
    gnt_seed: int = 0            # seed of the grant generator (see GrantSource)
    wr_ack: bool = False         # writes complete at a response (wr_done), not at the grant
    wr_resp_latency: int = 0     # with wr_ack: cycles from a write's grant to its response (0: same cycle)
    wr_out_max: int = 15         # with wr_ack: most writes granted and not yet complete
    prog_bytes: int = 64         # program buffer (PROG_BYTES); the program is NOP-padded to it
    panel_bytes: int = 0         # A panel buffer (spec 10.9): 0 = none; else replays an A panel that fits
    panel_latency: int = 2       # panel buffer read -> data in QA (a 1-cycle buffer + the FIFO write)
    # Output requantization (spec 6.1, 10.1): out_bytes = 1 sets MODE_OUT_INT8 with out_shift in
    # build_gemm, writing C as int8 = clip(acc >> out_shift, -128, 127); drain_lanes overrides the
    # values the drain reads per cycle (0: RTL default, W/4 for int32 and T for int8).
    out_bytes: int = 4
    out_shift: int = 8
    drain_lanes: int = 0
    # Chaining output layout (MODE[12], spec 10.5): int8 C only (needs out_bytes = 1). build_gemm
    # sets MODE_CHAIN_C; the drain writes each tile as contiguous bytes in the next layer's A-panel
    # order (column-major, W/w columns per word), so C is already packed as the next layer's A.
    # chain_snapshot (chain_impl "snapshot" only): None/True a 1-cycle wide 2T-value snapshot,
    # False a row-serial T-1-cycle study.
    chain_c: bool = False
    chain_snapshot: bool | None = None
    # Column-major tile walk (MODE[8], spec 6.1): build_gemm sets MODE_WALK_COLS. LOOP_T walks down
    # tile columns instead of along tile rows, so consecutive tiles share the B panel (and
    # per-column epilogue parameters); the panel buffer then keeps the B panel instead of the A one.
    walk_cols: bool = False
    # TFLite int8 epilogue (MODE[9], spec 10.1): epi_lanes values requantized per drain cycle
    # (0: T/2, the RTL default when enabled), epi_latency cycles from a row's last group to its write
    # (the RTL lane's five pipeline stages).
    epi_lanes: int = 0
    epi_latency: int = 5
    # A build without the epilogue (RTL EPI_LANES = 0, spec 10.1): MODE[9] and MODE[10] are
    # reserved (ERR_CFG_VAL), HW_CONFIG2[1], [2] and [19:16] read 0.
    epilogue: bool = True
    # 4-bit B (MODE[11], spec 5.3): build_gemm packs B two values per byte
    # (packing.pack_b4) and sets MODE_B_INT4. B must hold int4 ([-8, 7], int8) or uint4 ([0, 15]).
    b_int4: bool = False
    # In-core C += A x B (LOAD_C, opcode 0xA): loads each tile's int32 C from (C_BASE, C_LD)
    # into the active accumulator bank before VOUTER_MAC; when False (RTL LOAD_C = 0), 0xA raises ERR_OPCODE.
    load_c: bool = True
    # Implementation studies (bench/model/dse.md): chain_impl "snapshot" reads a 2T-value column group
    # of the bank per cycle (v0.3 RTL); "transpose" accumulates C^T for MODE[12] runs (operands
    # swapped at the array), so the row read port drains one C column per cycle and cpw rows pack
    # into a word. ldc_impl "bank" loads C into the bank before the MACs (v0.3 RTL); "drain" makes
    # LOAD_C a ZERO_C that marks the bank, and the drain reads C and adds it (acc + C).
    chain_impl: str = "transpose"
    ldc_impl: str = "bank"
    ldc_buf: int = 2             # ldc_impl "drain": C words buffered or in flight (RTL LDC_BUF)
    # Debug: time every plain (stg_sim) / non-chaining epilogue (epi_sim) drain with the explicit
    # per-cycle staging / lane simulation that LOAD_C drains use (must equal the closed form).
    stg_sim: bool = False
    epi_sim: bool = False
    # k-depth D (K_DEPTH in RTL for D in {1, 2}; model also covers 4, 8 in dse.md section 16):
    # every array cell sums D products per beat (D consecutive k steps of the D = 1 beat) into one
    # accumulator update, so a beat is T*T*D MACs and the balanced port is 2*T*D bytes. Every shape's
    # depth is D times the D = 1 one, Kp is a multiple of 8*D, and the per-quadrant arity limits scale
    # by D. Supports int32, int8 shift, LOAD_C, and (at D <= 2) the TFLite epilogue; no 4-bit B or chaining.
    k_depth: int = 1

    def _auto_port(self):
        return _AutoPort(2 * self.tile * getattr(self, "k_depth", 1))

    def __setattr__(self, name, value):
        super().__setattr__(name, value)
        if name in ("tile", "k_depth") and isinstance(getattr(self, "port_bytes", 0), _AutoPort):
            super().__setattr__("port_bytes", self._auto_port())

    def __post_init__(self):
        if not self.port_bytes or isinstance(self.port_bytes, _AutoPort):
            super().__setattr__("port_bytes", self._auto_port())
        self.validate()

    def validate(self):
        if self.tile < 4 or (self.tile & (self.tile - 1)) != 0 or self.tile > 128:
            raise ValueError("tile must be a power of two in [4, 128]")
        if not self.port_bytes or isinstance(self.port_bytes, _AutoPort):
            super().__setattr__("port_bytes", self._auto_port())
        if self.k_depth not in (1, 2, 4, 8):
            raise ValueError("k_depth must be 1, 2, 4 or 8")
        if self.k_depth > 1 and (self.b_int4 or self.chain_c):
            raise ValueError("k_depth > 1 does not support 4-bit B or chaining layout")
        if self.port_bytes < 4 or self.port_bytes % 4 != 0:
            raise ValueError("port must hold whole int32 lanes (multiple of 4 >= 4)")
        if self.mem_latency < 1:
            raise ValueError("mem_latency must be >= 1")
        if self.fifo_depth < 2 or self.fifo_depth > 255:
            raise ValueError("fifo_depth must be in [2, 255]")
        if self.mac_queue_depth < 1 or self.mac_queue_depth > 15:
            raise ValueError("mac_queue_depth must be in [1, 15]")
        if self.stream_queue_depth < 1:
            raise ValueError("stream_queue_depth must be >= 1")
        if self.mac_pipe not in (1, 2, 3):
            raise ValueError("mac_pipe must be 1, 2 or 3")
        if self.cpa_latency < 0:
            raise ValueError("cpa_latency must be >= 0")
        if self.banks not in (1, 2):
            raise ValueError("banks must be 1 or 2")
        if not (0.0 <= self.gnt_stall < 1.0):
            raise ValueError("gnt_stall must be in [0, 1)")
        if self.wr_resp_latency < 0 or self.wr_out_max < 1:
            raise ValueError("wr_resp_latency must be >= 0 and wr_out_max >= 1")
        if self.prog_bytes < 50 or self.prog_bytes > 1020 or self.prog_bytes % 4 != 0:
            raise ValueError("prog_bytes must be a multiple of 4 in [50, 1020]")
        if self.panel_bytes < 0 or self.panel_bytes % (2 * self.tile * self.k_depth) != 0:
            raise ValueError("panel_bytes must be >= 0 and a multiple of 2*tile*k_depth")
        if self.panel_latency < 1:
            raise ValueError("panel_latency must be >= 1")
        if self.out_bytes not in (1, 4) or not (0 <= self.out_shift < 32) or self.drain_lanes < 0:
            raise ValueError("out_bytes must be 1 or 4, 0 <= out_shift < 32, drain_lanes >= 0")
        if self.chain_c and self.out_bytes != 1:
            raise ValueError("chain_c needs int8 output")
        if self.chain_c and self.port_bytes != 2 * self.tile:
            raise ValueError("chain_c needs the balanced port (port_bytes = 2*tile)")
        if self.chain_snapshot is not None and (not self.chain_c or self.chain_impl != "snapshot"):
            raise ValueError("chain_snapshot needs chain_c and chain_impl = snapshot")
        if self.chain_impl not in ("snapshot", "transpose") or self.ldc_impl not in ("bank", "drain"):
            raise ValueError("chain_impl must be snapshot or transpose, ldc_impl bank or drain")
        lanes = self.epi_lanes or max(1, self.tile // 2)
        if self.epi_lanes < 0 or self.tile % lanes or self.epi_latency < 1:
            raise ValueError("epi_lanes must divide tile (0 = tile/2) and epi_latency >= 1")


@dataclass
class Stats:
    peak_macs: int = 64          # MACs per cycle of this configuration (T*T)
    cycles: int = 0
    instructions: int = 0
    program_bytes: int = 0
    beats: int = 0
    mac_ops: dict = field(default_factory=lambda: defaultdict(int))     # shape -> VOUTER count
    mac_state: dict = field(default_factory=lambda: defaultdict(int))   # per-cycle MAC state
    front_stall: dict = field(default_factory=lambda: defaultdict(int))
    read_vectors: int = 0        # read-port transactions
    read_bytes: int = 0
    write_vectors: int = 0       # write transactions (drain)
    write_bytes: int = 0
    port_stall: dict = field(default_factory=lambda: defaultdict(int))  # "rd"/"wr": requests not granted
    max_cell_arity: dict = field(default_factory=lambda: defaultdict(int))
    useful_macs: int = 0
    error: int = 0               # STATUS error code (isa.ERR_*); 0 for a normal FENCE
    panel_hits: int = 0          # A panels replayed from the panel buffer instead of read
    panel_vectors: int = 0       # W-byte vectors replayed from the panel buffer
    epi_reads: int = 0           # epilogue parameter words read (MODE[9])
    ldc_reads: int = 0           # int32 C words read (LOAD_C)

    @property
    def ideal_cycles(self):
        return -(-self.useful_macs // self.peak_macs)

    @property
    def utilization(self):
        return 0.0 if self.cycles == 0 else self.useful_macs / (self.peak_macs * self.cycles)


def _csa_reduce(ops):
    """3:2 carry-save compression (32-bit, wrapping) until two rows remain."""
    ops = list(ops)
    one = np.uint32(1)
    while len(ops) > 2:
        a, b, c = ops.pop(), ops.pop(), ops.pop()
        ops.append(a ^ b ^ c)
        ops.append(((a & b) | (a & c) | (b & c)) << one)
    return ops[0], ops[1]


class GrantSource:
    """Per-cycle `gnt` for the read and write ports (docs/golden-vectors.md, "Back-pressure").

    Every cycle from model cycle 0, both grants are drawn, read first, whether or not a port
    requests: gnt = rng.random() >= stall, with rng = numpy.random.default_rng(seed). The RTL
    testbench uses this class, so a stalled run is cycle-exact with the model.
    """

    def __init__(self, stall: float = 0.0, seed: int = 0):
        self.stall = stall
        self.rng = np.random.default_rng(seed) if stall else None

    def next(self) -> tuple[bool, bool]:
        if self.rng is None:
            return True, True
        return bool(self.rng.random() >= self.stall), bool(self.rng.random() >= self.stall)


class ByteFifo:
    """QA / QB operand FIFO. The port pushes W-byte reads; VOUTER_MAC pops whatever its shape needs."""

    def __init__(self):
        self.chunks = deque()
        self.n = 0

    def push(self, data: np.ndarray):
        self.chunks.append(data)
        self.n += len(data)

    def pop(self, nbytes: int) -> np.ndarray:
        assert nbytes <= self.n
        out = []
        while nbytes:
            c = self.chunks[0]
            if len(c) <= nbytes:
                out.append(self.chunks.popleft())
                nbytes -= len(c)
            else:
                out.append(c[:nbytes])
                self.chunks[0] = c[nbytes:]
                nbytes = 0
        res = np.concatenate(out)
        self.n -= len(res)
        return res


class GemmletCore:
    def __init__(self, mem: np.ndarray, program: bytes, params: Params | None = None, trace=None):
        """trace: None, or a list that receives one text line per event (see docs/golden-vectors.md)."""
        self.p = params or Params()
        self.p.validate()
        if len(program) > self.p.prog_bytes:
            raise ValueError("program larger than the program buffer")
        # the buffer reads as NOP (0) beyond the program, and beyond PROG_BYTES (decode lookahead + skipped loop)
        self.mem, self.prog = mem, bytes(program) + bytes(self.p.prog_bytes + 16 - len(program))
        self.T, self.W = self.p.tile, int(self.p.port_bytes)
        self.h = self.T // 2
        self.D = self.p.k_depth
        self.trace = trace
        self.cfg = [0] * isa.NUM_CFG
        self.cycle = 0
        self.stats = Stats(peak_macs=self.T * self.T * self.D, program_bytes=len(program))
        # front end
        self.pc = 0
        self.loops = []          # frames: [kind, start, end, remaining, iteration]
        self.fence = False
        self.halted = False
        self.loop_t_seen = False # one LOOP_T per program (spec 6.1)
        self.err_align = False   # an alignment error found this cycle (stream or drain stage)
        # command queues
        self.macq = deque()
        self.scmd = {"A": deque(), "B": deque()}
        self.scmd_issued = {"A": 0, "B": 0}
        # stream engine + operand FIFOs
        self.stream = {"A": None, "B": None}  # [addr, bytes_left]
        self.fifo = {"A": ByteFifo(), "B": ByteFifo()}
        self.inflight = deque()                 # (arrive_cycle, which, data)
        self.inflight_n = {"A": 0, "B": 0}      # bytes in flight (memory and panel buffer)
        self.pinflight = deque()                # panel-buffer reads: (arrive_cycle, data)
        self.panel_key = None                   # (operand, addr, bytes) of the panel in the buffer
        self.panel_data = np.zeros(self.p.panel_bytes, np.uint8)
        self.rr = "A"
        # MAC + accumulator banks
        self.cur = None
        self.beat_ran = False
        self.active = 0
        self.sum = np.zeros((2, self.T, self.T), np.uint32)
        self.carry = np.zeros((2, self.T, self.T), np.uint32)
        self.last_write = [-1, -1]
        self.drain = None        # dict(bank, tile, ready, writes: deque)
        self.ldc = None          # dict(bank, tile, cols, lanes, addrs: deque, pend, infl, from)
        self.ldc_tile = [None, None]  # ldc_impl "drain": the LOAD_C tile marked on each bank
        self.dc = None           # ldc_impl "drain": C reads of the draining tile (addrs, infl, arr, from)
        self.drain_tail = None   # chain_impl "transpose": a released drain's last word, still to write
        self.swap_wait = False
        self.gnt = GrantSource(self.p.gnt_stall, self.p.gnt_seed)
        self.rd_pend = None             # stream of a read request held for gnt
        self.wr_pend = False            # a write request held for gnt
        self.wr_out = 0                 # writes granted and not yet complete (wr_ack)
        self.wr_done_at = deque()       # completion cycles of those writes
        self._no_progress = 0
        # epilogue: the tile column whose parameters are loaded, and a fetch in progress
        self.epi_col = None
        self.epi_par = None             # (bias, m0, shift) int64 arrays of length T
        self.epi_fetch = None           # dict(col, addr, left, pend, data)
        self.epi_lanes = self.p.epi_lanes or max(1, self.T // 2)

    def ev(self, unit, event, **kv):
        if self.trace is not None:
            args = "".join(f" {k}={v}" for k, v in kv.items())
            self.trace.append(f"{self.cycle} {unit} {event}{args}")

    # ---- derived configuration ------------------------------------------------------------
    @property
    def dims(self):
        m, n, k = self.cfg[isa.M], self.cfg[isa.N], self.cfg[isa.K]
        return m, n, k, kp(k, self.D), -(-m // self.T), -(-n // self.T)

    @property
    def walk_cols(self):
        return bool(self.cfg[isa.MODE] & isa.MODE_WALK_COLS)

    @property
    def b_int4(self):
        return bool(self.cfg[isa.MODE] & isa.MODE_B_INT4)

    @property
    def chain_c(self):
        return bool(self.cfg[isa.MODE] & isa.MODE_CHAIN_C)

    @property
    def ps(self):
        """The operand the panel buffer keeps: A in the row walk, B in the column walk."""
        return "B" if self.walk_cols else "A"

    def tile_coords(self, t):
        *_, ntm, ntn = self.dims
        if not ntn or not ntm:
            return (0, 0)
        if self.walk_cols:
            tj, ti = divmod(t, ntm)
            return ti, tj
        return divmod(t, ntn)

    def tile_shape(self, t):
        m, n, *_ = self.dims
        ti, tj = self.tile_coords(t)
        r, c, d = auto_shape(m - self.T * ti, n - self.T * tj, self.T)
        return r, c, d * self.D

    def front_tile(self):
        for f in reversed(self.loops):
            if f[0] == "T":
                return f[4]
        return 0

    # ---- front end ------------------------------------------------------------------------
    def _front_error(self, op, arg, imm, size):
        """Error code of executing the instruction at pc (RTL gml_frontend; a later check overrides
        ERR_PC, as there). A loop with a zero count is skipped before its checks."""
        err = isa.ERR_PC if self.pc + size > self.p.prog_bytes else isa.ERR_NONE
        l2t = self.T.bit_length() - 1
        if op == isa.NOP:
            if arg != 0:
                err = isa.ERR_OPCODE
        elif op == isa.CFG:
            if arg >= isa.NUM_CFG:
                err = isa.ERR_CFG_REG
            elif self.loops:
                err = isa.ERR_CFG_LOOP
            elif (arg == isa.K and imm > ((0xFFFF_FFFF >> l2t) & ~(8 * self.D - 1))) \
                    or (arg in (isa.M, isa.N) and imm > (0xFFFF << l2t)) \
                    or (arg == isa.MODE and (imm >> isa.MODE_RESERVED_SHIFT) != 0) \
                    or (arg == isa.MODE and imm & isa.MODE_EPI and not imm & isa.MODE_OUT_INT8) \
                    or (arg == isa.MODE and imm & isa.MODE_ROUND1 and not imm & isa.MODE_EPI) \
                    or (arg == isa.MODE and imm & isa.MODE_CHAIN_C and not imm & isa.MODE_OUT_INT8) \
                    or (arg == isa.MODE and (not self.p.epilogue or self.D > 2) and imm & (isa.MODE_EPI | isa.MODE_ROUND1)) \
                    or (arg == isa.MODE and self.D > 1 and imm & (isa.MODE_B_INT4 | isa.MODE_CHAIN_C)) \
                    or (arg == isa.EPI_OUT and (imm >> 24) != 0) \
                    or (arg == isa.MODE and (imm ^ self.cfg[isa.MODE]) & (isa.MODE_WALK_COLS | isa.MODE_B_INT4)
                        and (self.scmd_issued["A"] or self.scmd_issued["B"])):
                # MODE[8] and MODE[11] may change only before the run's first STREAM_A / STREAM_B:
                # the stream engine's state (panels, reads in flight, FIFO credits) belongs to one
                # walk order and one B width
                err = isa.ERR_CFG_VAL
        elif op in (isa.STREAM_A, isa.STREAM_B, isa.ZERO_C, isa.FENCE):
            if arg != 0:
                err = isa.ERR_OPCODE
        elif op == isa.VOUTER_MAC:
            if (arg & isa.AUTO and (arg & 0x7) != 0) or (not (arg & isa.AUTO) and (arg & 0x4) != 0):
                err = isa.ERR_OPCODE
        elif op == isa.SWAP_C:
            if arg != 0:
                err = isa.ERR_OPCODE
            elif not (self.cfg[isa.M] and self.cfg[isa.N]):
                err = isa.ERR_CFG_VAL                     # no tile to drain (M = 0 or N = 0)
            elif not self.chain_c:
                row_b = self.cfg[isa.N] * (1 if (self.cfg[isa.MODE] & isa.MODE_OUT_INT8) else 4)
                if self.cfg[isa.C_LD] < row_b:
                    err = isa.ERR_CFG_VAL
        elif op == isa.LOAD_C:
            if not self.p.load_c or arg != 0:
                err = isa.ERR_OPCODE
            elif not (self.cfg[isa.M] and self.cfg[isa.N]) or self.chain_c or self.cfg[isa.C_LD] < 4 * self.cfg[isa.N]:
                err = isa.ERR_CFG_VAL
        elif op in (isa.LOOP_K, isa.LOOP_T):
            if op == isa.LOOP_T:
                count = self.dims[4] * self.dims[5]
            else:
                count = self.dims[3] // (2 * self.tile_shape(self.front_tile())[2])
            if count and (arg == 0 or len(self.loops) == 2
                          or (op == isa.LOOP_T and self.loop_t_seen)
                          or (len(self.loops) == 1 and self.pc + 1 + arg > self.loops[0][2])):
                err = isa.ERR_LOOP
        else:
            err = isa.ERR_OPCODE
        return err

    def stop(self, err):
        """Stop at the end of this cycle with an error code (STATUS.ERROR)."""
        self.stats.error = err
        self.halted = True
        self.ev("fe", "error", code=err)

    def queues_idle(self):
        return not self.macq and self.cur is None and self.ldc is None and not self.scmd["A"] and not self.scmd["B"]

    def stream_idle(self):
        return (not self.scmd["A"] and not self.scmd["B"]
                and self.stream["A"] is None and self.stream["B"] is None
                and not self.inflight and not self.pinflight and self.epi_fetch is None
                and self.ldc is None)

    def all_idle(self):
        return (not self.macq and self.cur is None and self.stream_idle()
                and self.drain is None and self.drain_tail is None and self.wr_out == 0)

    def stream_stuck(self):
        """No stream can deliver anything more by itself: no reads or replays in flight, and each
        stream is idle or has a full FIFO (which only a MAC pop frees)."""
        if self.inflight or self.pinflight or self.epi_fetch is not None or self.ldc is not None:
            return False
        cap = self.p.fifo_depth * self.W
        return all(not (self.scmd[s] or self.stream[s] is not None) or self.fifo[s].n + self.W > cap
                   for s in ("A", "B"))

    def starved(self):
        """With the front end stopped (FENCE, or a stall on a full MAC or stream command queue or
        on a CFG waiting for idle queues), nothing can happen any more: no beat, drain or write, the
        streams stuck (stream_stuck), and the MAC queue empty or its head a VOUTER_MAC whose
        operands are missing. A real deadlock, so ERR_OPERAND (spec 6.4); legal programs never
        get here."""
        if not (not self.beat_ran and self.cur is None and self.ldc is None and self.stream_stuck()
                and self.drain is None and self.drain_tail is None and self.wr_out == 0):
            return False
        if not self.macq:
            return True
        cmd = self.macq[0]
        if cmd[0] != "MAC":
            return False
        _, r, c, d = cmd
        return self.fifo["A"].n < 2 * d * r or self.fifo["B"].n < (d * c if self.b_int4 else 2 * d * c)

    def step_front(self):
        if self.halted:
            return
        if self.fence:
            if (not self.macq and self.cur is None and self.ldc is None and self.drain is None
                    and self.drain_tail is None and self.wr_out == 0):
                if self.stream_idle() and not self.fifo["A"].n and not self.fifo["B"].n:
                    self.halted = True
                    self.ev("fe", "halt")
                else:
                    self.stop(isa.ERR_OPERAND)
            elif self.starved():
                self.stop(isa.ERR_OPERAND)
            return
        op, arg, imm, size = isa.decode(self.prog, self.pc)

        if op == isa.CFG and not self.queues_idle():
            self.stats.front_stall["cfg_wait"] += 1
            if self.starved():
                self.stop(isa.ERR_OPERAND)
            return
        if op in (isa.VOUTER_MAC, isa.SWAP_C, isa.ZERO_C, isa.LOAD_C) and len(self.macq) >= self.p.mac_queue_depth:
            self.stats.front_stall["mac_queue_full"] += 1
            if self.starved():
                self.stop(isa.ERR_OPERAND)
            return
        if op in (isa.STREAM_A, isa.STREAM_B):
            s = "A" if op == isa.STREAM_A else "B"
            if len(self.scmd[s]) >= self.p.stream_queue_depth:
                self.stats.front_stall["stream_queue_full"] += 1
                if self.starved():
                    self.stop(isa.ERR_OPERAND)
                return

        err = self._front_error(op, arg, imm, size)
        if err:
            self.stop(err)
            return
        if op == isa.CFG:
            self.ev("fe", "issue", pc=self.pc, op=isa.MNEMONIC[op], arg=arg, imm=imm)
        else:
            self.ev("fe", "issue", pc=self.pc, op=isa.MNEMONIC.get(op, f"OP{op:X}"), arg=arg)
        next_pc = self.pc + size
        if op == isa.CFG:
            self.cfg[arg] = imm
        elif op in (isa.STREAM_A, isa.STREAM_B):
            s = "A" if op == isa.STREAM_A else "B"
            t = self.scmd_issued[s]
            self.scmd_issued[s] += 1
            if t < self.dims[4] * self.dims[5]:     # commands past the last tile are ignored
                self.scmd[s].append(t)
        elif op == isa.ZERO_C:
            self.macq.append(("ZERO",))
        elif op == isa.VOUTER_MAC:
            if arg & isa.AUTO:
                r, c, d = self.tile_shape(self.front_tile())
            else:
                r, c = (self.T if arg & 2 else self.h), (self.T if arg & 1 else self.h)
                d = self.T * self.T // (r * c) * self.D
            self.macq.append(("MAC", r, c, d))
        elif op == isa.SWAP_C:
            self.macq.append(("SWAP", self.front_tile()))
        elif op == isa.LOAD_C:
            self.macq.append(("LOAD", self.front_tile()))
        elif op in (isa.LOOP_K, isa.LOOP_T):
            if op == isa.LOOP_T:
                count, kind = self.dims[4] * self.dims[5], "T"
            else:
                d = self.tile_shape(self.front_tile())[2]
                count, kind = self.dims[3] // (2 * d), "K"
            end = next_pc + arg                  # bodies hold 1-byte instructions
            if count == 0:
                next_pc = end
            else:
                self.loops.append([kind, next_pc, end, count, 0])
                self.loop_t_seen |= kind == "T"
        elif op == isa.FENCE:
            self.fence = True

        self.stats.instructions += 1
        self.pc = next_pc
        while self.loops and self.pc == self.loops[-1][2]:   # zero-overhead loop-back
            f = self.loops[-1]
            f[3] -= 1
            if f[3] > 0:
                f[4] += 1
                self.pc = f[1]
                break
            self.loops.pop()

    # ---- MAC unit -------------------------------------------------------------------------
    def _ext(self, raw: np.ndarray, signed: bool) -> np.ndarray:
        return (raw.view(np.int8) if signed else raw).astype(np.int64)  # 9-bit extended operand

    def do_beat(self):
        cur = self.cur
        r, c, d, h, T = cur["r"], cur["c"], cur["d"], self.h, self.T
        mode = self.cfg[isa.MODE]
        a = self._ext(cur["a"], bool(mode & isa.MODE_A_SIGNED))
        b_raw = unpack4(cur["b"], bool(mode & isa.MODE_B_SIGNED)) if self.b_int4 else cur["b"]
        b = self._ext(b_raw, bool(mode & isa.MODE_B_SIGNED))
        base = cur["beat"] * d
        d1 = d // self.D                       # the D = 1 depth of this shape
        dest = defaultdict(list)
        for dd in range(self.D):               # k-depth D: D consecutive D = 1 beats, one update
            for qi in (0, 1):
                for qj in (0, 1):
                    rb = qi if r == T else 0
                    cb = qj if c == T else 0
                    off = (qi if r == h else 0) * (2 if c == h else 1) + (qj if c == h else 0)
                    kk = base + dd * d1 + off
                    ah = a[kk * r + h * rb: kk * r + h * rb + h]       # quadrant's T/2 A bytes
                    bh = b[kk * c + h * cb: kk * c + h * cb + h]       # quadrant's T/2 B bytes
                    prod = np.outer(ah, bh)
                    assert np.all(np.abs(prod) < (1 << 17)), "product exceeds 17-bit signed"
                    dest[(rb, cb)].append((prod & 0xFFFFFFFF).astype(np.uint32))
        bank = self.active
        for (rb, cb), prods in dest.items():
            assert len(prods) <= HW_CELL_ARITY[(rb, cb)] * self.D, f"cell arity exceeded in quadrant {(rb, cb)}"
            self.stats.max_cell_arity[(rb, cb)] = max(self.stats.max_cell_arity[(rb, cb)], len(prods))
            sl = (bank, slice(h * rb, h * rb + h), slice(h * cb, h * cb + h))
            s, cy = _csa_reduce([self.sum[sl], self.carry[sl], *prods])
            self.sum[sl], self.carry[sl] = s, cy
        self.last_write[bank] = self.cycle + self.p.mac_pipe
        self.stats.beats += 1
        self.ev("mac", "beat", bank=bank, beat=cur["beat"])
        cur["beat"] += 1
        if cur["beat"] == 2:
            self.cur = None

    def start_drain(self, bank, tile):
        m, n, *_ = self.dims
        mode = self.cfg[isa.MODE]
        int8_mode = bool(mode & isa.MODE_OUT_INT8)
        chain = self.chain_c
        T = self.T
        # the output format comes from MODE alone, as in the RTL (Params.out_bytes / out_shift /
        # chain_c only tell build_gemm what to program)
        ob = 1 if int8_mode else 4
        shift = (mode >> isa.MODE_OUT_SHIFT) & 0x1F
        default_lanes = T if ob == 1 else self.W // 4
        # values per drain write: what fits a port word, limited by the drain's read lanes
        lanes_per_write = min(self.W // ob, self.p.drain_lanes or default_lanes)
        ti, tj = self.tile_coords(tile)
        rows, cols = min(T, m - T * ti), min(T, n - T * tj)
        vals = (self.sum[bank] + self.carry[bank]).view(np.int32)  # CPA, wraps mod 2^32
        addc = self.p.ldc_impl == "drain" and self.ldc_tile[bank] is not None
        if addc:
            vals = self._drain_add_c(bank, vals, min(T, m - T * ti), min(T, n - T * tj))
        base = self.cfg[isa.C_BASE] + T * ti * self.cfg[isa.C_LD] + ob * T * tj
        npad, w = kp(n), panel_width(rows, T)
        cpw = self.W // w                                 # columns per W-byte word in chain_c
        tbase = self.cfg[isa.C_BASE] + T * ti * npad + T * tj * w
        # RTL: C_BASE and C_LD are W-aligned. The chaining layout never reads C_LD; every address
        # it forms starts on a whole word as long as C_BASE does (npad and w are multiples of T/2).
        if self.cfg[isa.C_BASE] % self.W or (not chain and self.cfg[isa.C_LD] % self.W):
            self.err_align = True                # ERR_ALIGN at the end of this cycle
        writes = deque()
        if mode & isa.MODE_EPI:
            # TFLite epilogue (spec 10.1): rows (or column-group words with MODE[12]) are
            # requantized L values per cycle with the tile column's (bias, M0, shift), loaded
            # through the read port when the column changes
            base_ready = max(self.cycle, self.last_write[bank]) + self.p.cpa_latency
            nwrites = -(-cols // cpw) if chain else rows
            self.drain = {"bank": bank, "tile": tile, "ready": None, "writes": writes, "epi": True,
                          "chain": chain, "tbase": tbase, "w": w, "cpw": cpw,
                          "vals": vals[:rows, :cols].astype(np.int64), "base": base, "base_ready": base_ready,
                          "rounding": "single" if mode & isa.MODE_ROUND1 else "double",
                          "epi_out": self.cfg[isa.EPI_OUT]}           # latched at the start, as MODE
            if addc or (self.p.epi_sim and not chain):
                self.drain["lanes_sim"] = True
            if self.epi_col == tj:
                self._epi_plan(self.cycle)
            else:
                if self.cfg[isa.EPI_BASE] % self.W:
                    self.err_align = True
                self.epi_col, self.epi_par = None, None
                # the fetch request is registered: its first read can go out next cycle
                self.epi_fetch = {"col": tj, "addr": self.cfg[isa.EPI_BASE] + tj * isa.EPI_WORDS * self.W,
                                  "left": isa.EPI_WORDS, "pend": isa.EPI_WORDS, "data": [],
                                  "from": self.cycle + 1}
            self.ev("mac", "drain_start", bank=bank, tile=tile, writes=nwrites)
            return
        if chain:
            # Next layer's A panels: column-major, w = panel_width(rows) bytes per column (the
            # same tail compaction pack_a uses), W/w columns per word. Padding rows within w are
            # forced to zero so partial tiles match pack_a regardless of bank contents; the final
            # word of the last column block is simply a short write (byte-enable masked).
            q = np.clip(vals >> shift, -128, 127).astype(np.int8)
            qp = np.zeros((w, cols), np.int8)
            qp[:rows, :cols] = q[:rows, :cols]
            for cw in range(-(-cols // cpw)):
                lo = cw * cpw
                chunk = b"".join(qp[:, c].tobytes() for c in range(lo, min(lo + cpw, cols)))
                writes.append((tbase + cw * self.W, chunk))
            # RTL wide snapshot stages a W-byte column group 1 cycle after the bank is stable;
            # chain_snapshot = False models the T-1-cycle row-serial study (dse.md section 10).
            fill = T - 1 if self.p.chain_snapshot is False else 1
            ready = max(self.cycle, self.last_write[bank]) + self.p.cpa_latency + fill
            if self.p.chain_impl == "transpose":
                # C^T in the bank: one bank row (a C column) per cycle into the staging word, a
                # word written with its last row (cpw rows; the final word may hold fewer)
                # one staging register: a word's rows are produced from the cycle the previous word
                # is written (or the drain's first produce cycle t0 - 1), one per cycle
                t0 = max(self.cycle, self.last_write[bank]) + self.p.cpa_latency
                wn = deque(min(cpw, cols - i * cpw) for i in range(len(writes)))
                wr_at = deque([t0 + wn[0] - 1])
                self.drain = {"bank": bank, "tile": tile, "ready": wr_at[0], "writes": writes,
                              "wr_at": wr_at, "wn": wn}
                self.ev("mac", "drain_start", bank=bank, tile=tile, writes=len(writes))
                return
        else:
            wn = deque()                                    # C words each write consumes (LOAD_C)
            wpr = -(-cols // min(T, self.W // 4))
            for rr in range(rows):
                for v in range(-(-cols // lanes_per_write)):
                    lo = lanes_per_write * v
                    lanes = min(lanes_per_write, cols - lo)
                    v = vals[rr, lo:lo + lanes]
                    data = (np.clip(v >> shift, -128, 127).astype(np.int8).tobytes() if ob == 1
                            else v.astype("<i4").tobytes())
                    writes.append((base + rr * self.cfg[isa.C_LD] + ob * lo, data))
                    wn.append((wpr if ob == 1 else 1) if addc else 0)
            ready = max(self.cycle, self.last_write[bank]) + self.p.cpa_latency
        self.drain = {"bank": bank, "tile": tile, "ready": ready, "writes": writes}
        if not chain and (addc or self.p.stg_sim):
            # explicit staging: a word is produced (its C words popped) when staging is free, the
            # bank is stable and its C words are buffered; it is written from the next cycle
            self.drain.update(stg_sim=True, ready=None, wn=wn, prod=0, nprod=len(writes),
                              stg=None, t_first=ready - 1)
        self.ev("mac", "drain_start", bank=bank, tile=tile, writes=len(writes))

    def _drain_add_c(self, bank, vals, rows, cols):
        """ldc_impl "drain": add int32 C to the drained values. C is read at the address the LOAD_C
        marked (its tile's C[0][0]), C_LD apart, with the drained tile's rows and cols: for each row
        ceil(cols / (W/4)) aligned words (the bank load's read pattern). Queues the reads."""
        T = self.T
        base = self.ldc_tile[bank]
        self.ldc_tile[bank] = None
        lpw = min(T, self.W // 4)
        addrs = deque()
        cmat = np.zeros((T, T), np.int64)
        for rr in range(rows):
            for v in range(-(-cols // lpw)):
                a = base + rr * self.cfg[isa.C_LD] + v * self.W
                if a < 0 or a + self.W > len(self.mem):
                    raise ValueError(f"bus error: read out of bounds at 0x{a:x} ({self.W} bytes, mem size 0x{len(self.mem):x})")
                nl = min(lpw, cols - v * lpw)
                cmat[rr, v * lpw:v * lpw + nl] = self.mem[a:a + 4 * nl].view("<i4")
                addrs.append(a)
        out = ((vals.astype(np.int64) + cmat + (1 << 31)) % (1 << 32) - (1 << 31)).astype(np.int32)
        self.dc = {"addrs": addrs, "infl": 0, "got": 0, "consumed": 0, "from": self.cycle + 1,
                   "wpr": -(-cols // lpw)}
        self.ev("mac", "load_start", bank=bank, reads=len(addrs))
        return out

    def _drain_step(self, fired):
        """After this cycle's write decision (fired: this drain's word was written): advance the
        explicit staging (stg_sim) or epilogue lanes (lanes_sim), as the RTL drain does."""
        d = self.drain
        if d is None:
            return
        dc = self.dc
        avail = (dc["got"] - dc["consumed"]) if dc is not None else 0
        if d.get("stg_sim"):
            if d["stg"] is None and d["prod"] < d["nprod"] and self.cycle >= d["t_first"]:
                need = d["wn"][d["prod"]]
                if avail >= need:
                    if need:
                        dc["consumed"] += need
                    d["stg"] = self.cycle + 1
                    d["prod"] += 1
        elif d.get("ls") is not None:
            ls = d["ls"]
            frz = ls["erow_v"] and not fired
            if frz:
                return
            new_v = False
            if ls["pv"][-1] is not None and ls["pv"][-1]:
                new_v = True                               # a row's last group leaves the lanes
            enter = None
            if (not ls["edone"] and self.cycle >= ls["from"]
                    and (dc is None or avail >= dc["wpr"])):
                last_g = ls["g"] == ls["G"] - 1
                enter = last_g
                if last_g:
                    if dc is not None:
                        dc["consumed"] += dc["wpr"]
                    ls["g"] = 0
                    ls["row"] += 1
                    ls["edone"] = ls["row"] == ls["rows"]
                else:
                    ls["g"] += 1
            ls["pv"] = [enter] + ls["pv"][:-1]
            ls["erow_v"] = new_v

    def _release_rows_done(self):
        """chain_impl "transpose": once a drain has read its last bank row (the cycle before its
        last word's write), the bank is free; the word waits in staging and is written ahead of
        the next drain's first word (drain_tail)."""
        d = self.drain
        if (d is None or not d.get("wr_at") or len(d["writes"]) != 1 or self.drain_tail is not None
                or self.cycle < d["wr_at"][0]):
            return
        self.drain_tail = d["writes"].popleft()
        bank = d["bank"]
        self.sum[bank] = 0
        self.carry[bank] = 0
        self.ev("mac", "drain_done", bank=bank, tile=d["tile"])
        self.drain = None

    def _epi_arrive(self, data):
        """An epilogue parameter word arrived; with the last one the tile column's parameters are
        loaded (T x int32 bias, T x int32 M0, T x int8 shift, clamped to [-31, 30])."""
        f = self.epi_fetch
        f["data"].append(bytes(data))
        f["pend"] -= 1
        if f["pend"]:
            return
        raw, T = b"".join(f["data"]), self.T
        bias = np.frombuffer(raw[:4 * T], "<i4").astype(np.int64)
        m0 = np.frombuffer(raw[4 * T:8 * T], "<i4").astype(np.int64)
        shift = np.clip(np.frombuffer(raw[8 * T:9 * T], np.int8).astype(np.int64), -31, 30)
        self.epi_col, self.epi_par, self.epi_fetch = f["col"], (bias, m0, shift), None
        self.ev("epi", "loaded", col=f["col"])
        if self.drain is not None and self.drain.get("epi") and self.drain["ready"] is None:
            self._epi_plan(self.cycle)

    def _epi_plan(self, t):
        """Requantize the draining tile with the loaded parameters (spec 10.1, gemmlet.requant)
        and time its rows. Groups of L values enter the lanes one per cycle from the first cycle
        the bank and the parameters are both ready (base_ready - 1 is when a plain drain would
        stage its first word); a row is written latency cycles after its last group entered, and
        each later row G cycles after the previous row's write (_issue_write)."""
        d, out = self.drain, self.drain["epi_out"]
        zp, lo, hi = (int(np.int8(np.uint8((out >> s) & 0xFF))) for s in (0, 8, 16))
        bias, m0, shift = self.epi_par
        cols = d["vals"].shape[1]
        q = requant.requantize(d["vals"], bias[:cols], m0[:cols], shift[:cols], zp, lo, hi, d["rounding"])
        if d.get("chain"):
            rows_d, w, cpw = q.shape[0], d["w"], d["cpw"]
            qp = np.zeros((w, cols), np.int8)
            qp[:rows_d, :cols] = q
            for cw in range(-(-cols // cpw)):
                lo_c = cw * cpw
                chunk = b"".join(qp[:, c].tobytes() for c in range(lo_c, min(lo_c + cpw, cols)))
                d["writes"].append((d["tbase"] + cw * self.W, chunk))
            g_steps = 2 * (self.T // self.epi_lanes)
            if self.p.chain_impl == "transpose":
                # a group's lanes read one bank row (w values): with more lanes than w (half-height
                # panel, epi_lanes = T) only w of them are used, W/w groups per word
                g_steps = self.W // min(self.epi_lanes, w)
        else:
            for rr in range(q.shape[0]):
                d["writes"].append((d["base"] + rr * self.cfg[isa.C_LD], q[rr].tobytes()))
            g_steps = self.T // self.epi_lanes
            if "c_rows_cum" in d:
                # a row's groups enter the lanes once its C words are in: write g_steps - 1 +
                # epi_latency cycles after the cycle following the last one's arrival
                d["c_need"] = deque(d["c_rows_cum"])
                d["c_lat"] = g_steps + self.p.epi_latency
        d["g_steps"] = g_steps
        d["ready"] = max(d["base_ready"] - 1, t) + g_steps - 1 + self.p.epi_latency
        if d.get("lanes_sim"):
            # groups enter one per cycle from max(bank stable, parameters loaded); the NS = 4 lane
            # stages and the row buffer (epi_latency 5) are held while a finished row waits
            d["ready"] = None
            d["ls"] = {"from": max(d["base_ready"] - 1, t), "row": 0, "g": 0, "G": g_steps,
                       "rows": q.shape[0], "edone": False, "erow_v": False,
                       "pv": [None] * (self.p.epi_latency - 1)}

    def start_load_c(self, bank, tile):
        """Start loading int32 C of `tile` from (C_BASE, C_LD) into `bank` (LOAD_C, opcode 0xA)."""
        m, n, *_ = self.dims
        T = self.T
        ti, tj = self.tile_coords(tile)
        rows, cols = min(T, m - T * ti), min(T, n - T * tj)
        if self.cfg[isa.C_BASE] % self.W or self.cfg[isa.C_LD] % self.W:
            self.err_align = True
        lanes_per_word = min(T, self.W // 4)
        wpr = -(-cols // lanes_per_word)
        base = self.cfg[isa.C_BASE] + T * ti * self.cfg[isa.C_LD] + 4 * T * tj
        addrs = deque()
        for rr in range(rows):
            for v in range(wpr):
                addrs.append((rr, v * lanes_per_word, base + rr * self.cfg[isa.C_LD] + v * self.W))
        self.sum[bank] = 0
        self.carry[bank] = 0
        self.ldc = {"bank": bank, "tile": tile, "cols": cols, "lanes": lanes_per_word,
                    "addrs": addrs, "pend": len(addrs), "infl": 0, "from": self.cycle + 1}
        self.ev("mac", "load_start", bank=bank, tile=tile, reads=len(addrs))

    def _ldc_arrive(self, payload):
        rr, lo, raw = payload
        d = self.ldc
        vals = raw.view("<i4")
        nlanes = min(d["lanes"], d["cols"] - lo)
        self.sum[d["bank"], rr, lo:lo + nlanes] = vals[:nlanes].view(np.uint32)
        d["infl"] -= 1
        d["pend"] -= 1
        if d["pend"] == 0:
            self.ev("mac", "load_done", bank=d["bank"], tile=d["tile"])
            self.ldc = None

    def step_mac(self):
        self.swap_wait = False
        self.beat_ran = False
        self._release_rows_done()
        st = self.stats.mac_state
        if self.cur is not None:
            self.beat_ran = True
            self.do_beat()
            st["busy"] += 1
            return
        if self.ldc is not None:
            st["wait_load"] += 1
            return
        ctl = False                                   # at most one ZERO_C / SWAP_C / LOAD_C per cycle
        while self.macq:
            cmd = self.macq[0]
            if cmd[0] in ("ZERO", "SWAP", "LOAD") and ctl:
                break
            if cmd[0] == "ZERO":
                if self.drain is not None:           # would clear the bank being drained
                    self.swap_wait = True
                    st["wait_drain"] += 1
                    return
                self.sum[:] = 0
                self.carry[:] = 0
                self.ldc_tile = [None, None]
                self.macq.popleft()
                self.ev("mac", "zero")
                ctl = True
                continue
            if cmd[0] == "SWAP":
                if self.drain is not None:          # idle bank still draining
                    self.swap_wait = True
                    st["wait_drain"] += 1
                    return
                old = self.active
                if self.p.banks == 2:
                    self.active ^= 1
                self.macq.popleft()
                self.ev("mac", "swap", tile=cmd[1], active=self.active)
                self.start_drain(old, cmd[1])
                ctl = True
                continue
            if cmd[0] == "LOAD":
                if (self.p.banks == 1 and self.drain is not None) or self.cycle < self.last_write[self.active]:
                    if self.p.banks == 1 and self.drain is not None:
                        self.swap_wait = True
                    st["wait_drain"] += 1
                    return
                self.macq.popleft()
                if self.p.ldc_impl == "drain":
                    # ZERO_C of the active bank that marks it: its drain adds the tile's C
                    if self.cfg[isa.C_BASE] % self.W or self.cfg[isa.C_LD] % self.W:
                        self.err_align = True
                    self.sum[self.active] = 0
                    self.carry[self.active] = 0
                    lti, ltj = self.tile_coords(cmd[1])          # the tile's int32 C[0][0]
                    self.ldc_tile[self.active] = (self.cfg[isa.C_BASE] + self.T * lti * self.cfg[isa.C_LD]
                                                  + 4 * self.T * ltj)
                    self.ev("mac", "load_mark", bank=self.active, tile=cmd[1])
                    ctl = True
                    continue
                self.start_load_c(self.active, cmd[1])
                st["wait_load"] += 1
                return
            _, r, c, d = cmd
            if self.p.banks == 1 and self.drain is not None:   # the only bank is draining
                st["wait_drain"] += 1
                return
            na, nb = 2 * d * r, (d * c if self.b_int4 else 2 * d * c)   # bytes for 2 beats
            oka, okb = self.fifo["A"].n >= na, self.fifo["B"].n >= nb
            if not (oka and okb):
                st["wait_A" if okb else "wait_B" if oka else "wait_AB"] += 1
                return
            self.macq.popleft()
            a = self.fifo["A"].pop(na)
            b = self.fifo["B"].pop(nb)
            self.cur = {"r": r, "c": c, "d": d, "a": a, "b": b, "beat": 0}
            self.stats.mac_ops[f"{r}x{c}x{d}"] += 1
            self.ev("mac", "start", shape=f"{r}x{c}x{d}", bank=self.active)
            self.beat_ran = True
            self.do_beat()
            st["busy"] += 1
            return
        st["wait_cmd" if not self.fence else "tail"] += 1

    # ---- stream engine + memory port(s) ---------------------------------------------------
    def _read_candidate(self):
        m, n, k, kpad, ntm, ntn = self.dims
        T, cap = self.T, self.p.fifo_depth * self.W
        for s in (self.rr, "B" if self.rr == "A" else "A"):
            if self.stream[s] is None and self.scmd[s]:
                tile = self.scmd[s].popleft()
                ti, tj = self.tile_coords(tile)
                if s == "A":
                    w = panel_width(m - T * ti, T)
                    self.stream[s] = [self.cfg[isa.A_BASE] + ti * T * kpad, w * kpad, "mem", 0]
                else:
                    w, sh = panel_width(n - T * tj, T), int(self.b_int4)     # 4-bit B: half the bytes
                    self.stream[s] = [self.cfg[isa.B_BASE] + (tj * T * kpad >> sh), w * kpad >> sh, "mem", 0]
                self.ev("se", "panel", s=s, tile=tile, addr=self.stream[s][0], bytes=self.stream[s][1])
                nbytes = self.stream[s][1]
                if s == self.ps and 0 < nbytes <= self.p.panel_bytes:
                    key = (s, self.stream[s][0], nbytes)
                    if key == self.panel_key:            # the buffered panel: replay it
                        self.stream[s][2] = "buf"
                        self.stats.panel_hits += 1
                        self.ev("se", "reuse", s=s, tile=tile)
                    else:                                # read it and keep it
                        self.stream[s][2] = "fill"
                        self.panel_key = key
                if self.stream[s][0] % self.W:
                    self.err_align = True            # ERR_ALIGN at the end of this cycle
                if self.stream[s][1] == 0:           # K = 0: an empty panel completes at once
                    self.stream[s] = None
            # QA takes vectors in order: an A read waits for replayed vectors still in flight
            # (and the replay waits for A reads, step_panel)
            if self.stream[s] is not None and self.stream[s][2] != "buf" \
                    and not (s == self.ps and self.pinflight) \
                    and self.fifo[s].n + self.inflight_n[s] + self.W <= cap:
                return s
        return None

    def step_panel(self):
        """Replay one vector of the buffered panel (A, or B with walk_cols) into its FIFO (no memory
        port). Waits until no read of that operand is in flight, so the FIFO receives the vectors in
        order."""
        ps = self.ps
        st = self.stream[ps]
        cap = self.p.fifo_depth * self.W
        pin = sum(len(d) for _, d in self.pinflight)
        if st is None or st[2] != "buf" or self.inflight_n[ps] - pin:
            return
        if self.fifo[ps].n + self.inflight_n[ps] + self.W > cap:
            return
        nb = min(self.W, st[1])
        data = self.panel_data[st[3]:st[3] + nb].copy()
        self.pinflight.append((self.cycle + self.p.panel_latency, data))
        self.inflight_n[ps] += nb
        self.ev("pb", "rd", off=st[3], n=nb)
        st[0] += nb
        st[1] -= nb
        st[3] += nb
        self.stats.panel_vectors += 1
        if st[1] == 0:
            self.stream[ps] = None

    def _issue_read(self, s):
        if s == "E":                                     # epilogue parameter word
            f = self.epi_fetch
            addr = f["addr"]
            if addr < 0 or addr + self.W > len(self.mem):
                raise ValueError(f"bus error: read out of bounds at 0x{addr:x} ({self.W} bytes, mem size 0x{len(self.mem):x})")
            self.inflight.append((self.cycle + self.p.mem_latency, "E", self.mem[addr:addr + self.W].copy()))
            f["addr"] += self.W
            f["left"] -= 1
            self.stats.read_vectors += 1
            self.stats.read_bytes += self.W
            self.stats.epi_reads += 1
            self.ev("port", "rd", s="E", addr=addr, n=self.W)
            return
        if s == "D":                                     # ldc_impl "drain": C word of the draining tile
            addr = self.dc["addrs"].popleft()
            self.inflight.append((self.cycle + self.p.mem_latency, "D", None))
            self.dc["infl"] += 1
            self.stats.read_vectors += 1
            self.stats.read_bytes += self.W
            self.stats.ldc_reads += 1
            self.ev("port", "rd", s="C", addr=addr, n=self.W)
            return
        if s == "C":                                     # LOAD_C int32 tile word
            rr, lo, addr = self.ldc["addrs"].popleft()
            if addr < 0 or addr + self.W > len(self.mem):
                raise ValueError(f"bus error: read out of bounds at 0x{addr:x} ({self.W} bytes, mem size 0x{len(self.mem):x})")
            self.inflight.append((self.cycle + self.p.mem_latency, "C", (rr, lo, self.mem[addr:addr + self.W].copy())))
            self.ldc["infl"] += 1
            self.stats.read_vectors += 1
            self.stats.read_bytes += self.W
            self.stats.ldc_reads += 1
            self.ev("port", "rd", s="C", addr=addr, n=self.W)
            return
        addr = self.stream[s][0]
        nb = min(self.W, self.stream[s][1])
        if addr < 0 or addr + nb > len(self.mem):
            raise ValueError(f"bus error: read out of bounds at 0x{addr:x} ({nb} bytes, mem size 0x{len(self.mem):x})")
        data = self.mem[addr:addr + nb].copy()
        self.inflight.append((self.cycle + self.p.mem_latency, s, data))
        if self.stream[s][2] == "fill":                  # keep it in the panel buffer
            off = self.stream[s][3]
            self.panel_data[off:off + nb] = data
        self.inflight_n[s] += nb
        self.stream[s][0] += nb
        self.stream[s][1] -= nb
        self.stream[s][3] += nb
        if self.stream[s][1] == 0:
            self.stream[s] = None
        self.rr = "B" if s == "A" else "A"
        self.stats.read_vectors += 1
        self.stats.read_bytes += nb
        self.ev("port", "rd", s=s, addr=addr, n=nb)

    def _issue_write(self):
        if self.drain_tail is not None:                  # a released drain's last word goes first
            addr, data = self.drain_tail
            self.drain_tail = None
            self._mem_write(addr, data)
            d = self.drain
            if d is not None and d.get("wr_at"):
                d["wr_at"][0] = max(d["wr_at"][0], self.cycle + d["wn"][0])
                d["ready"] = d["wr_at"][0]
            return
        addr, data = self.drain["writes"].popleft()
        self._fired = True
        if self.drain.get("wr_at"):
            self.drain["wr_at"].popleft()
            self.drain["wn"].popleft()
            if self.drain["wn"]:
                self.drain["wr_at"].append(self.cycle + self.drain["wn"][0])
        if self.drain.get("stg_sim"):
            self.drain["stg"] = None
        self._mem_write(addr, data)
        if self.drain.get("epi") and self.drain.get("ls") is None:   # the lanes resume: next word g_steps cycles on
            self.drain["ready"] = self.cycle + self.drain["g_steps"]
        if not self.drain["writes"]:
            bank = self.drain["bank"]
            self.sum[bank] = 0          # drain clears the bank
            self.carry[bank] = 0
            self.ev("mac", "drain_done", bank=bank, tile=self.drain["tile"])
            self.drain = None
            self.dc = None

    def _mem_write(self, addr, data):
        if addr < 0 or addr + len(data) > len(self.mem):
            raise ValueError(f"bus error: write out of bounds at 0x{addr:x} ({len(data)} bytes, mem size 0x{len(self.mem):x})")
        self.mem[addr:addr + len(data)] = np.frombuffer(data, np.uint8)  # byte-enable masked
        self.stats.write_vectors += 1
        self.stats.write_bytes += len(data)
        self.ev("port", "wr", addr=addr, n=len(data), data=data.hex())

    def _try_write(self, gnt):
        self.wr_pend = not gnt
        if gnt:
            self._issue_write()
            if self.p.wr_ack:
                self.wr_out += 1
                self.wr_done_at.append(self.cycle + self.p.wr_resp_latency)
        else:
            self.stats.port_stall["wr"] += 1

    def _try_read(self, s, gnt):
        self.rd_pend = None if gnt else s
        if gnt:
            self._issue_read(s)
        else:
            self.stats.port_stall["rd"] += 1

    def step_port(self):
        """Requests are decided without looking at gnt (OBI). A request without gnt is held
        unchanged until granted: a held read skips stream arbitration (and panel loads), and on a
        shared port a held read or write keeps the port."""
        rd_gnt, wr_gnt = self.gnt.next()
        self._fired = False
        epi_rd = (self.epi_fetch is not None and self.epi_fetch["left"] > 0
                  and self.cycle >= self.epi_fetch["from"])
        ldc_rd = (self.ldc is not None and len(self.ldc["addrs"]) > 0
                  and self.ldc["infl"] < self.p.fifo_depth and self.cycle >= self.ldc["from"])
        dc = self.dc
        dc_rd = (dc is not None and len(dc["addrs"]) > 0 and self.cycle >= dc["from"]
                 and dc["infl"] + dc["got"] - dc["consumed"] < self.p.ldc_buf)
        cand = self.rd_pend or ("E" if epi_rd else "C" if ldc_rd else "D" if dc_rd else self._read_candidate())
        room = self.wr_pend or not self.p.wr_ack or self.wr_out < self.p.wr_out_max
        d = self.drain
        dep = True
        if d is not None and d.get("wr_at"):
            dep = self.cycle >= d["wr_at"][0]
        can_write = (d is not None and d["ready"] is not None
                     and self.cycle >= d["ready"] and room and dep)
        if d is not None and d.get("stg_sim"):
            can_write = d["stg"] is not None and self.cycle >= d["stg"] and room
        elif d is not None and d.get("ls") is not None:
            can_write = d["ls"]["erow_v"] and room
        if self.drain_tail is not None:
            can_write = room
        if not self.p.shared_port:
            if can_write:
                self._try_write(wr_gnt)
            if cand:
                self._try_read(cand, rd_gnt)
        elif self.wr_pend or (not self.rd_pend and can_write and (self.swap_wait or cand is None)):
            self._try_write(wr_gnt)
        elif cand:
            self._try_read(cand, rd_gnt)
        fired = self._fired
        self._drain_step(fired)
        self.step_panel()
        # write responses due this cycle (wr_ack)
        while self.wr_done_at and self.wr_done_at[0] <= self.cycle:
            self.wr_done_at.popleft()
            self.wr_out -= 1

    def arrivals(self):
        while self.inflight and self.inflight[0][0] <= self.cycle:
            _, s, data = self.inflight.popleft()
            if s == "E":
                self._epi_arrive(data)
                continue
            if s == "C":
                self._ldc_arrive(data)
                continue
            if s == "D":
                self.dc["infl"] -= 1
                self.dc["got"] += 1
                continue
            self.inflight_n[s] -= len(data)
            self.fifo[s].push(data)
        while self.pinflight and self.pinflight[0][0] <= self.cycle:
            _, data = self.pinflight.popleft()
            self.inflight_n[self.ps] -= len(data)
            self.fifo[self.ps].push(data)

    # ---- top level ------------------------------------------------------------------------
    def step(self):
        """Advance the core by one cycle (arrivals -> MAC -> port -> front end)."""
        if self.halted:
            return
        prev = (self.stats.instructions, self.stats.beats, self.stats.read_vectors,
                self.stats.write_vectors, self.stats.panel_vectors, len(self.macq),
                len(self.scmd["A"]), len(self.scmd["B"]), self.stream["A"] is not None,
                self.stream["B"] is not None)
        self.arrivals()
        self.step_mac()
        self.step_port()
        self.step_front()
        if self.err_align and not self.stats.error:
            self.stop(isa.ERR_ALIGN)
        self.cycle += 1
        cur = (self.stats.instructions, self.stats.beats, self.stats.read_vectors,
               self.stats.write_vectors, self.stats.panel_vectors, len(self.macq),
               len(self.scmd["A"]), len(self.scmd["B"]), self.stream["A"] is not None,
               self.stream["B"] is not None)
        if (not self.halted and cur == prev and not self.inflight and not self.pinflight
                and self.drain is None and self.drain_tail is None and self.ldc is None and self.wr_out == 0 and self.cur is None
                and self.rd_pend is None and not self.wr_pend):
            self._no_progress += 1
            if self._no_progress > 64:
                raise RuntimeError("deadlock detected: no progress with no active requests or timers")
        else:
            self._no_progress = 0

    def run(self, max_cycles=50_000_000):
        while not self.halted:
            self.step()
            if self.cycle > max_cycles:
                raise RuntimeError("cycle limit exceeded (deadlock?)")
        self.stats.cycles = self.cycle
        return self.stats


# ---- convenience: run one GEMM end to end ---------------------------------------------------
def _align(x, a=64):
    return -(-x // a) * a


def reference(a: np.ndarray, b: np.ndarray, c_init: np.ndarray | None = None) -> np.ndarray:
    """int64 matmul (+ optional int32 c_init), then wrap to int32 exactly like a 32-bit accumulator."""
    full = a.astype(np.int64) @ b.astype(np.int64)
    if c_init is not None:
        full = full + np.asarray(c_init, dtype=np.int32).astype(np.int64)
    return ((full + 2**31) % 2**32 - 2**31).astype(np.int32)


def epi_table(epi: dict, n: int, tile: int, port_bytes: int) -> bytes:
    """The epilogue parameter table (spec 10.1): per tile column, T x int32 bias, T x int32 M0 and
    T x int8 shift, zero-padded to isa.EPI_WORDS port words. Columns past n are zero."""
    ntn, out = -(-n // tile), bytearray()
    for tj in range(ntn):
        sl = slice(tj * tile, min(n, (tj + 1) * tile))
        col = [np.zeros(tile, dt) for dt in ("<i4", "<i4", np.int8)]
        for arr, key in zip(col, ("bias", "m0", "shift")):
            arr[:sl.stop - sl.start] = np.asarray(epi[key])[sl]
        entry = b"".join(c.tobytes() for c in col)
        out += entry + bytes(isa.EPI_WORDS * port_bytes - len(entry))
    return bytes(out)


def build_gemm(a: np.ndarray, b: np.ndarray, params: Params | None = None, epi: dict | None = None,
               c_init: np.ndarray | None = None):
    """Pack operands and build the memory image and program. Returns (mem, prog, layout).
    epi: TFLite epilogue (MODE[9], needs out_bytes = 1): per-column bias, m0, shift (length n)
    and per-tensor zp, act_min, act_max; the parameter table follows C. epi["rounding"] = "single"
    sets MODE[10] (TFLITE_SINGLE_ROUNDING; default "double").
    c_init: optional (m, n) int32 initial C matrix accumulated in-place via LOAD_C (gemm_acc_kernel)."""
    from .packing import pack_a, pack_b, pack_b4
    p = params or Params()
    p.validate()
    m, k = a.shape
    k2, n = b.shape
    if not (k == k2 and m >= 0 and n >= 0 and k >= 0):
        raise ValueError(f"invalid GEMM dimensions: A={a.shape}, B={b.shape}")
    if p.k_depth > 2 and epi is not None:
        raise ValueError("k_depth > 2 does not support the epilogue")
    if c_init is not None:
        c_arr = np.asarray(c_init, dtype=np.int32)
        if c_arr.shape != (m, n):
            raise ValueError(f"c_init shape {c_arr.shape} does not match ({m}, {n})")
        if p.chain_c:
            raise ValueError("LOAD_C (c_init) does not combine with chain_c")
    kpad = kp(k, p.k_depth)
    pa = pack_a(a, kpad, p.tile)
    pb = pack_b4(b, kpad, p.tile) if p.b_int4 else pack_b(b, kpad, p.tile)
    al = math.lcm(64, int(p.port_bytes))     # bases and C rows aligned to the port width
    a_base = 0
    b_base = _align(a_base + len(pa), al)
    c_base = _align(b_base + len(pb), al)
    if p.chain_c:
        # One tile row is T rows x kp(n) bytes of the next layer's A panels; the tile walker
        # covers ceil(m/T) of them. C_LD is not used by the drain in this mode.
        c_ld = kp(n)
        c_bytes = -(-m // p.tile) * p.tile * c_ld
    else:
        row_elem_b = 4 if c_init is not None else p.out_bytes
        c_ld = _align(n * row_elem_b, int(p.port_bytes))   # C rows padded to whole port words
        c_bytes = m * c_ld
    table = b""
    if epi is not None:
        if p.out_bytes != 1:
            raise ValueError("the epilogue needs int8 output (out_bytes = 1)")
        table = epi_table(epi, n, p.tile, int(p.port_bytes))
    epi_base = _align(c_base + c_bytes, al)
    mem_end = epi_base + len(table) if epi is not None else c_base + c_bytes   # no table: v1 image size
    mem = np.zeros(_align(mem_end + 64, al), np.uint8)
    mem[epi_base:epi_base + len(table)] = np.frombuffer(table, np.uint8)
    mem[a_base:a_base + len(pa)] = pa
    mem[b_base:b_base + len(pb)] = pb
    if c_init is not None and m > 0 and n > 0:
        c_view = mem[c_base:c_base + m * c_ld].view("<i4").reshape(m, c_ld // 4)
        c_view[:, :n] = c_arr
    mode = (isa.MODE_A_SIGNED if a.dtype == np.int8 else 0) | (isa.MODE_B_SIGNED if b.dtype == np.int8 else 0)
    if p.out_bytes == 1:
        mode |= isa.mode_out_int8(p.out_shift)
    if p.walk_cols:
        mode |= isa.MODE_WALK_COLS
    if p.b_int4:
        mode |= isa.MODE_B_INT4
    if p.chain_c:
        mode |= isa.MODE_CHAIN_C
    if epi is not None:
        mode |= isa.MODE_EPI
        rounding = epi.get("rounding", "double")
        if rounding not in ("double", "single"):
            raise ValueError(f"epi rounding must be 'double' or 'single', not {rounding!r}")
        if rounding == "single":
            mode |= isa.MODE_ROUND1
        out_word = isa.epi_out(epi.get("zp", 0), epi.get("act_min", -128), epi.get("act_max", 127))
        prog = isa.gemm_config(a_base, b_base, c_base, c_ld, k, m, n, mode, epi_base, out_word)
    else:
        prog = isa.gemm_config(a_base, b_base, c_base, c_ld, k, m, n, mode)
    prog += isa.gemm_acc_kernel() if c_init is not None else isa.gemm_kernel()
    layout = dict(m=m, n=n, k=k, a_base=a_base, b_base=b_base, c_base=c_base, c_ld=c_ld, mode=mode,
                  out_bytes=p.out_bytes)
    if epi is not None:
        layout.update(epi_base=epi_base)
    if p.chain_c:                 # only the chaining layout needs these (read_c, trace consumers)
        layout.update(tile=p.tile, chain_c=True)
    return mem, prog, layout


def run_gemm(a: np.ndarray, b: np.ndarray, params: Params | None = None, trace=None,
             epi: dict | None = None, c_init: np.ndarray | None = None):
    p = params or Params()
    mem, prog, L = build_gemm(a, b, p, epi, c_init=c_init)
    core = GemmletCore(mem, prog, p, trace)
    stats = core.run()
    stats.useful_macs = L["m"] * L["n"] * L["k"]
    return read_c(mem, L), stats


def read_c(mem: np.ndarray, L: dict) -> np.ndarray:
    """Extract the m x n result (int32, or int8 with out_bytes = 1) from a memory image. Rows are
    C_LD bytes apart, or, with the chaining layout, T rows x kp(n) bytes of A panels."""
    ob = L.get("out_bytes", 4)
    if L["m"] == 0 or L["n"] == 0:
        return np.zeros((L["m"], L["n"]), np.int8 if ob == 1 else np.int32)
    if L.get("chain_c") or (L.get("mode", 0) & isa.MODE_CHAIN_C):
        t, npad = L.get("tile", 8), kp(L["n"])
        out = np.zeros((L["m"], L["n"]), np.uint8)
        for ti in range(-(-L["m"] // t)):
            rows = min(t, L["m"] - ti * t)
            base = L["c_base"] + ti * t * npad
            w = panel_width(rows, t)
            for c in range(L["n"]):
                out[ti * t:ti * t + rows, c] = mem[base + c * w:base + c * w + rows]
        return out.view(np.int8).copy()
    rows = mem[L["c_base"]:L["c_base"] + L["m"] * L["c_ld"]].view("<i4" if ob == 4 else "i1")
    return rows.reshape(L["m"], L["c_ld"] // ob)[:, :L["n"]].copy()
