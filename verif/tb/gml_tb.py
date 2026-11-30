# SPDX-FileCopyrightText: 2026 Harishankar Narayanan
# SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
"""cocotb driver for gml_top: register-port host, SRAM model, and transaction monitors.

Timing contract with the cycle model (docs/golden-vectors.md):
  * model cycle 0 is the first cycle the core is busy;
  * the SRAM returns read data `mem_latency - 1` cycles after the request, so the data is in the
    operand FIFO `mem_latency` cycles after the request, as in the model;
  * grants come from the model's GrantSource, one draw pair per busy cycle (always 1 otherwise),
    so stalled runs are cycle-exact too.
Everything is sampled at the falling edge, when the cycle's combinational values are stable.
"""
import random
from dataclasses import dataclass, field

import numpy as np
from gemmlet.core import GrantSource
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import FallingEdge, ReadOnly, RisingEdge

REG_CTRL, REG_STATUS = 0x008, 0x00C
REG_PERF = {"cycles": 0x020, "instret": 0x024, "beats": 0x028, "reads": 0x02C, "writes": 0x030}
REG_PROG = 0x100
PROG_BYTES = 64                                      # gml_top default in every configuration


def val(sig) -> int:
    return int(sig.value)


@dataclass
class RunRecord:
    cycles: int = 0
    reads: list = field(default_factory=list)       # (cycle, addr)
    writes: list = field(default_factory=list)      # (cycle, addr, n, data bytes)
    mac_starts: list = field(default_factory=list)  # (cycle, "r x c x d")
    perf: dict = field(default_factory=dict)
    status: int = 0


class GmlTb:
    """Drives gml_top through its native register port."""

    def __init__(self, dut, tile: int, prog_bytes: int = PROG_BYTES, k_depth: int = 1):
        self.dut = dut
        self.T = tile
        self.D = k_depth
        self.W = 2 * tile * k_depth
        self.prog_bytes = prog_bytes
        self.core = self.core_handle()

    def core_handle(self):
        return self.dut.u_core

    def host_inputs(self):
        d = self.dut
        return (d.reg_req_i, d.reg_we_i, d.reg_addr_i, d.reg_be_i, d.reg_wdata_i)

    async def start(self):
        d = self.dut
        Clock(d.clk_i, 10, unit="ns").start()
        for s in (*self.host_inputs(), d.rd_rvalid_i, d.rd_rdata_i, d.wr_done_i, d.bus_err_i):
            s.value = 0
        if hasattr(d, "ext_pending_i"):
            d.ext_pending_i.value = 0
        if hasattr(d, "test_en_i"):
            d.test_en_i.value = 0
        d.rd_gnt_i.value = 1
        d.wr_gnt_i.value = 1
        d.rst_ni.value = 0
        for _ in range(3):
            await RisingEdge(d.clk_i)
        await FallingEdge(d.clk_i)
        d.rst_ni.value = 1

    async def reg_write(self, addr: int, data: int, be: int = 0xF):
        d = self.dut
        d.reg_req_i.value, d.reg_we_i.value, d.reg_addr_i.value = 1, 1, addr
        d.reg_be_i.value, d.reg_wdata_i.value = be, data
        await FallingEdge(d.clk_i)
        d.reg_req_i.value, d.reg_we_i.value = 0, 0

    async def start_cmd(self):
        """Write CTRL.START and return at the falling edge after gml_regs took it (the core takes the
        registered command a cycle later)."""
        await self.reg_write(REG_CTRL, 1)

    async def reg_read(self, addr: int) -> int:
        d = self.dut
        d.reg_req_i.value, d.reg_we_i.value, d.reg_addr_i.value = 1, 0, addr
        await FallingEdge(d.clk_i)
        d.reg_req_i.value = 0
        assert val(d.reg_rvalid_o) == 1
        return val(d.reg_rdata_o)

    async def run(self, mem: np.ndarray, prog: bytes, mem_latency: int, max_cycles: int = 2_000_000,
                  stall: float = 0.0, seed: int = 0, wr_resp_latency=None, prog_poke=False) -> RunRecord:
        """Load `prog`, start, serve memory from `mem` (modified in place) until the core is idle.

        stall > 0 withholds each read and write grant with that probability (OBI back-pressure),
        drawn exactly as the model's GrantSource(stall, seed) draws them. wr_resp_latency (for a
        core built with WR_ACK) answers each granted write with a wr_done_i pulse that many
        cycles after its grant, like the model's wr_resp_latency. prog_poke writes the tile loop's body
        (PROG bytes 44-47) in the run's fourth cycle, which the core must ignore while busy.
        After the core stops, reads still in flight are answered (as real memory would; after an
        error stop the next START waits for them).
        """
        gnt = GrantSource(stall, seed)
        d, W, H = self.dut, self.W, self.T // 2
        assert mem_latency >= 1
        sram_lat = mem_latency - 1
        padded = prog + bytes(self.prog_bytes - len(prog))     # NOP-pad the whole buffer (as the model)
        for i in range(0, len(padded), 4):
            await self.reg_write(REG_PROG + i, int.from_bytes(padded[i:i + 4], "little"))
        await self.start_cmd()                                 # START: busy from the second cycle (registered CTRL)

        core = self.core
        rec = RunRecord()
        pending = []                                           # (due absolute cycle, data int)
        absc, cyc, started = 0, -1, False
        held_rd = held_wr = None                               # OBI: ungranted request to repeat
        wr_due = []                                            # absolute cycles of write responses
        while True:
            busy = val(core.busy_o)
            if busy:
                started = True
                cyc += 1
            elif started:
                break
            if not started and absc > 32:
                raise TimeoutError("BUSY never rose after START")
            if cyc > max_cycles or absc > max_cycles + 200:
                raise TimeoutError("core did not finish")
            if prog_poke:                                      # a host write to PROG while busy
                poke = busy and cyc == 3
                d.reg_req_i.value, d.reg_we_i.value = int(poke), int(poke)
                # bytes 44-47: the tile loop's body (STREAM_A STREAM_B LOOP_K VOUTER_MAC), which
                # the front end fetches again for every tile
                d.reg_addr_i.value, d.reg_be_i.value, d.reg_wdata_i.value = REG_PROG + 44, 0xF, 0xFFFFFFFF
            # grants for this cycle (driven before the rising edge that ends it)
            rd_gnt, wr_gnt = (int(g) for g in gnt.next()) if busy else (1, 1)
            d.rd_gnt_i.value = rd_gnt
            d.wr_gnt_i.value = wr_gnt
            # OBI request stability: an ungranted request is repeated unchanged
            rd_now = (val(d.rd_addr_o),) if val(d.rd_req_o) else None
            wr_now = (val(d.wr_addr_o), val(d.wr_be_o), val(d.wr_wdata_o)) if val(d.wr_req_o) else None
            assert held_rd is None or rd_now == held_rd, f"cycle {cyc}: read request changed before gnt"
            assert held_wr is None or wr_now == held_wr, f"cycle {cyc}: write request changed before gnt"
            held_rd = rd_now if rd_now and not rd_gnt else None
            held_wr = wr_now if wr_now and not wr_gnt else None
            # read requests
            if val(d.rd_req_o) and rd_gnt:
                addr = val(d.rd_addr_o)
                assert (addr % W == 0 or val(core.stream_align_err)) and 0 <= addr and addr + W <= len(mem), f"bad rd_addr {addr:#x} (mem {len(mem):#x})"
                word = int.from_bytes(mem[addr:addr + W].tobytes(), "little")
                pending.append((absc + sram_lat, word))
                rec.reads.append((cyc, addr))
            # write requests
            if val(d.wr_req_o) and wr_gnt:
                addr, be, data = val(d.wr_addr_o), val(d.wr_be_o), val(d.wr_wdata_o)
                raw = data.to_bytes(W, "little")
                assert addr % W == 0 and 0 <= addr and addr + W <= len(mem), f"bad wr_addr {addr:#x} (mem {len(mem):#x})"
                lo = (be & -be).bit_length() - 1 if be else 0
                n = be.bit_count()
                assert lo % self.T == 0 and 0 <= lo < W and be == ((1 << n) - 1) << lo, f"non-contiguous byte enables {be:#x}"
                for j in range(lo, lo + n):
                    mem[addr + j] = raw[j]
                rec.writes.append((cyc, addr + lo, n, raw[lo:lo + n]))
                if wr_resp_latency is not None:
                    wr_due.append(absc + wr_resp_latency)
            # write responses for this cycle (one grant per cycle, so at most one is due)
            done = bool(wr_due) and wr_due[0] == absc
            if done:
                wr_due.pop(0)
            d.wr_done_i.value = int(done)
            # MAC starts (internal, for the cycle-level comparison)
            if val(core.mac_start):
                rf, cf = val(core.beat_rf), val(core.beat_cf)    # packed struct fields are not visible
                r, c = (self.T if rf else H), (self.T if cf else H)
                rec.mac_starts.append((cyc, f"{r}x{c}x{self.T * self.T * self.D // (r * c)}"))
            # read responses for this cycle
            if pending and pending[0][0] == absc:
                d.rd_rvalid_i.value = 1
                d.rd_rdata_i.value = pending.pop(0)[1]
            else:
                d.rd_rvalid_i.value = 0
            assert not pending or pending[0][0] > absc
            await FallingEdge(d.clk_i)
            absc += 1
        if prog_poke:                                          # native register port only
            d.reg_req_i.value = d.reg_we_i.value = 0
        while pending:                                         # reads in flight when the core stopped
            if absc > max_cycles + 400:
                raise TimeoutError("post-stop pending read drain did not finish")
            due, word = pending[0]
            d.rd_rvalid_i.value = int(due == absc)
            if due == absc:
                d.rd_rdata_i.value = word
                pending.pop(0)
            await FallingEdge(d.clk_i)
            absc += 1
        while wr_due:                                          # write responses (error stop only)
            if absc > max_cycles + 400:
                raise TimeoutError("post-stop write response drain did not finish")
            d.wr_done_i.value = int(wr_due[0] == absc)
            if wr_due[0] == absc:
                wr_due.pop(0)
            await FallingEdge(d.clk_i)
            absc += 1
        d.rd_rvalid_i.value = 0
        d.wr_done_i.value = 0
        d.rd_gnt_i.value = 1
        d.wr_gnt_i.value = 1
        rec.cycles = cyc + 1
        rec.status = await self.reg_read(REG_STATUS)
        for k, a in REG_PERF.items():
            rec.perf[k] = await self.reg_read(a)
        return rec


class GmlTbAxil(GmlTb):
    """Drives gml_top_axil: the same runs, with the registers reached through AXI4-Lite. The
    AXI side is checked for the protocol rules a master relies on (VALID held until READY,
    exactly one response per request). Accesses are privileged and secure (AxPROT = 0b001, what
    CHECK_PROT = 1 requires) unless a call passes another `prot`."""

    PROT = 0b001

    def core_handle(self):
        return self.dut.u_gml.u_core

    def host_inputs(self):
        d = self.dut
        return (d.s_awaddr_i, d.s_awprot_i, d.s_awvalid_i, d.s_wdata_i, d.s_wstrb_i, d.s_wvalid_i,
                d.s_bready_i, d.s_araddr_i, d.s_arprot_i, d.s_arvalid_i, d.s_rready_i)

    async def _handshake(self, sig, what):
        """Called at a falling edge with this side's VALID/READY driven: wait until `sig` (the other
        side) is 1 in a cycle, then return at the falling edge after that cycle's rising edge."""
        for _ in range(20):
            await ReadOnly()
            ok = val(sig)
            await FallingEdge(self.dut.clk_i)
            if ok:
                return
        raise TimeoutError(what)

    async def _write_addr(self, addr: int, data: int, be: int, prot: int | None = None):
        """Present AW and W until accepted; return at the falling edge after the handshake."""
        d = self.dut
        if val(d.s_bvalid_o):
            await self._write_resp()
        d.s_bready_i.value = 0
        d.s_awprot_i.value = self.PROT if prot is None else prot
        d.s_awaddr_i.value, d.s_awvalid_i.value = addr, 1
        d.s_wdata_i.value, d.s_wstrb_i.value, d.s_wvalid_i.value = data, be, 1
        await self._handshake(d.s_awready_o, "AXI write not accepted")
        d.s_awvalid_i.value, d.s_wvalid_i.value = 0, 0

    async def _write_resp(self, expect: int = 0):
        """Take the B response (BRESP sampled in the handshake cycle) and check it is `expect`."""
        d = self.dut
        d.s_bready_i.value = 1
        for _ in range(20):
            await ReadOnly()
            ok, resp = val(d.s_bvalid_o), val(d.s_bresp_o)
            await FallingEdge(d.clk_i)
            if ok:
                break
        else:
            raise TimeoutError("no AXI write response")
        assert resp == expect, f"BRESP {resp}, expected {expect}"
        d.s_bready_i.value = 0
        assert not val(d.s_bvalid_o), "second write response"

    async def reg_write(self, addr: int, data: int, be: int = 0xF):
        await self._write_addr(addr, data, be)
        await self._write_resp()

    async def start_cmd(self):
        """START reaches gml_regs in the AW/W handshake cycle (the core a cycle later); the B response
        is taken while the core runs (BREADY stays high), so cycle counting starts as with the native port."""
        await self._write_addr(REG_CTRL, 1, 0xF)
        self.dut.s_bready_i.value = 1

    async def reg_read(self, addr: int, prot: int | None = None, expect: int = 0) -> int:
        d = self.dut
        if val(d.s_bvalid_o):
            await self._write_resp()
        d.s_bready_i.value = 0
        d.s_arprot_i.value = self.PROT if prot is None else prot
        d.s_araddr_i.value, d.s_arvalid_i.value, d.s_rready_i.value = addr, 1, 1
        await self._handshake(d.s_arready_o, "AXI read not accepted")
        d.s_arvalid_i.value = 0
        for _ in range(20):                                     # R: data is taken in the handshake cycle
            await ReadOnly()
            ok, data, resp = val(d.s_rvalid_o), val(d.s_rdata_o), val(d.s_rresp_o)
            await FallingEdge(d.clk_i)
            if ok:
                break
        else:
            raise TimeoutError("no AXI read response")
        assert resp == expect, f"RRESP {resp}, expected {expect}"
        d.s_rready_i.value = 0
        assert not val(d.s_rvalid_o), "second read response"
        return data


class GmlTbAxi(GmlTbAxil):
    """Drives gml_top_axi: registers over AXI4-Lite, memory as an AXI4 slave. AR / AW / W ready
    come from the model's GrantSource draws (as the native port's gnt), R returns mem_latency - 1
    cycles after AR, and B returns wr_resp_latency (>= 1) cycles after the write, so the run is
    cycle-exact with the model (wr_ack). Checks the AXI rules a slave relies on: VALID and its
    payload held until READY, single-beat INCR of one port word, AW and W of a write together.

    reorder = True (gml_axi_mem WR_IDS > 0): each burst and each B gets a seeded random extra
    latency of 0-11 cycles, and every cycle a random one of the IDs whose next beat (or B) is due
    goes out, so responses of different IDs return out of order and R beats interleave; RID / BID
    echo the request's ID. Checks the adapter's promise of at most one transaction in flight on
    an ID (reads and writes together).

    aw_lag = True (WR_BURST_BEATS > 1): AWREADY comes one cycle after an address is offered while
    WREADY follows the grant, so a coalesced burst's W beats can complete before its AW."""

    reorder = False
    aw_lag = False
    expect_addr_hi = 0
    expect_mem_attr = None
    expect_mem_user = None

    def core_handle(self):
        return self.dut.u_gml.u_core

    def host_inputs(self):
        d = self.dut
        return (*super().host_inputs(), d.m_rvalid_i, d.m_rdata_i, d.m_rresp_i, d.m_rlast_i,
                d.m_bvalid_i, d.m_bresp_i)

    async def start(self):
        d = self.dut
        Clock(d.clk_i, 10, unit="ns").start()
        for s in self.host_inputs():
            s.value = 0
        if hasattr(d, "test_en_i"):
            d.test_en_i.value = 0
        if hasattr(d, "m_rid_i"):
            d.m_rid_i.value = 0
        if hasattr(d, "m_bid_i"):
            d.m_bid_i.value = 0
        d.m_rlast_i.value = 1
        d.m_arready_i.value = d.m_awready_i.value = d.m_wready_i.value = 1
        d.rst_ni.value = 0
        for _ in range(3):
            await RisingEdge(d.clk_i)
        await FallingEdge(d.clk_i)
        d.rst_ni.value = 1

    async def run(self, mem, prog, mem_latency, max_cycles=2_000_000, stall=0.0, seed=0, wr_resp_latency=None,
                  bus_err=None, rresp_err=None):
        """bus_err = i: the i-th write's B response is SLVERR (the data is still written).
        rresp_err = i: the i-th read beat's R response is SLVERR."""
        gnt = GrantSource(stall, seed)
        d, W, H = self.dut, self.W, self.T // 2
        AB = len(d.m_wstrb_o)
        assert mem_latency >= 1 and wr_resp_latency is not None and wr_resp_latency >= 1
        sram_lat = mem_latency - 1
        size = AB.bit_length() - 1
        padded = prog + bytes(self.prog_bytes - len(prog))     # NOP-pad the whole buffer (as the model)
        for i in range(0, len(padded), 4):
            await self.reg_write(REG_PROG + i, int.from_bytes(padded[i:i + 4], "little"))
        await self.start_cmd()

        core = self.core
        rec = RunRecord()
        r_due, b_due = [], []                  # (due, ID, beat word, last) and (due, ID), in issue order
        aw_q, w_q = [], []                     # accepted AW bursts (addr, beats, awid) and W beats (data, be, last)
        w_acc = bytearray()                    # reassembled bytes across narrow sub-beats for rec.writes
        w_acc_be = 0
        w_acc_addr = 0
        w_sub_cnt = 0
        ratio = W // AB
        rng = random.Random(seed * 7919 + 1)

        def pick(due, now):
            """Index of the response to send now: the oldest if in order, else a random one of the
            IDs whose oldest response is due."""
            if not self.reorder:
                return 0 if due and due[0][0] <= now else None
            seen, ready = set(), []
            for i, e in enumerate(due):
                if e[1] not in seen:
                    seen.add(e[1])
                    if e[0] <= now:
                        ready.append(i)
            return rng.choice(ready) if ready else None

        def in_flight():
            return {e[1] for e in r_due} | {e[1] for e in b_due} | {e[2] for e in aw_q}

        def drain_aw_w(now_absc, now_cyc):
            nonlocal w_acc, w_acc_be, w_acc_addr, w_sub_cnt
            while aw_q and len(w_q) >= aw_q[0][1]:
                base_a, nbeats, awid = aw_q.pop(0)
                assert (base_a & 0xFFF) + nbeats * AB <= 4096, f"cycle {now_cyc}: AW burst crosses 4 KiB ({base_a:#x}, {nbeats})"
                for bi in range(nbeats):
                    wdata, wstrb, wlast = w_q.pop(0)
                    assert wlast == int(bi == nbeats - 1), f"cycle {now_cyc}: bad WLAST {wlast} on beat {bi}/{nbeats}"
                    ba = base_a + bi * AB
                    raw = wdata.to_bytes(AB, "little")
                    assert ba % AB == 0 and 0 <= ba and ba + AB <= len(mem), f"bad wr_addr {ba:#x} (mem {len(mem):#x})"
                    for j in range(AB):
                        if (wstrb >> j) & 1:
                            mem[ba + j] = raw[j]
                    if w_sub_cnt == 0:
                        w_acc = bytearray()
                        w_acc_be = 0
                        w_acc_addr = ba
                    w_acc.extend(raw)
                    w_acc_be |= wstrb << (w_sub_cnt * AB)
                    w_sub_cnt += 1
                    if w_sub_cnt == ratio:
                        lo = (w_acc_be & -w_acc_be).bit_length() - 1 if w_acc_be else 0
                        n = w_acc_be.bit_count()
                        assert lo % self.T == 0 and 0 <= lo < W and w_acc_be == ((1 << n) - 1) << lo, f"non-contiguous byte enables {w_acc_be:#x}"
                        rec.writes.append((now_cyc, w_acc_addr + lo, n, bytes(w_acc[lo:lo + n])))
                        w_sub_cnt = 0
                if self.reorder:
                    b_due.append((now_absc + wr_resp_latency + rng.randrange(12), awid))
                else:
                    b_due.append((now_absc + wr_resp_latency, awid))

        n_r = n_b = 0
        absc, cyc, started = 0, -1, False
        held_ar = held_aw = held_w = None
        while True:
            busy = val(core.busy_o)
            if busy:
                started = True
                cyc += 1
            elif started and not val(d.u_axi.pending_o):
                break
            elif started:
                cyc += 1
            if not started and absc > 32:
                raise TimeoutError("BUSY never rose after START")
            if cyc > max_cycles or absc > max_cycles + 200:
                raise TimeoutError("core did not finish")
            rd_gnt, wr_gnt = (int(g) for g in gnt.next()) if busy else (1, 1)
            d.m_arready_i.value = rd_gnt
            # aw_lag: AWREADY only for an address already offered last cycle, so a burst's W beats
            # (WREADY follows the grant) can all land before its address, as AXI allows
            aw_rdy = wr_gnt and (not self.aw_lag or held_aw is not None)
            d.m_awready_i.value = int(aw_rdy)
            d.m_wready_i.value = wr_gnt
            arv, awv, wv = val(d.m_arvalid_o), val(d.m_awvalid_o), val(d.m_wvalid_o)
            ar = (val(d.m_araddr_o), val(d.m_arlen_o), val(d.m_arsize_o), val(d.m_arburst_o)) if arv else None
            aw = (val(d.m_awaddr_o), val(d.m_awlen_o), val(d.m_awsize_o), val(d.m_awburst_o)) if awv else None
            w = (val(d.m_wdata_o), val(d.m_wstrb_o), val(d.m_wlast_o)) if wv else None
            for name, now, held in (("AR", ar, held_ar), ("AW", aw, held_aw), ("W", w, held_w)):
                assert held is None or now == held, f"cycle {cyc}: {name} changed or dropped before READY"
            assert ar is None or (ar[2], ar[3]) == (size, 1), f"cycle {cyc}: bad AR size/burst {ar}"
            assert aw is None or (aw[2], aw[3]) == (size, 1), f"cycle {cyc}: bad AW size/burst {aw}"
            if arv and self.expect_mem_attr is not None:
                got_ar_attr = (val(d.m_arprot_o), val(d.m_arcache_o), val(d.m_arqos_o), val(d.m_arregion_o))
                assert got_ar_attr == self.expect_mem_attr, f"AR attr {got_ar_attr} != {self.expect_mem_attr}"
            if awv and self.expect_mem_attr is not None:
                got_aw_attr = (val(d.m_awprot_o), val(d.m_awcache_o), val(d.m_awqos_o), val(d.m_awregion_o))
                assert got_aw_attr == self.expect_mem_attr, f"AW attr {got_aw_attr} != {self.expect_mem_attr}"
            if arv and self.expect_mem_user is not None:
                assert val(d.m_aruser_o) == self.expect_mem_user, f"AR user {val(d.m_aruser_o):#x} != {self.expect_mem_user:#x}"
            if awv and self.expect_mem_user is not None:
                assert val(d.m_awuser_o) == self.expect_mem_user, f"AW user {val(d.m_awuser_o):#x} != {self.expect_mem_user:#x}"
            held_ar = ar if ar and not rd_gnt else None
            held_aw = aw if aw and not aw_rdy else None
            held_w = w if w and not wr_gnt else None
            if ar and rd_gnt:
                full_addr, beats = ar[0], ar[1] + 1
                assert (full_addr >> 32) == self.expect_addr_hi, f"bad AR addr_hi {full_addr:#x}"
                addr = full_addr & 0xFFFF_FFFF
                assert (addr % W == 0 or val(core.stream_align_err)) and 0 <= addr and addr + AB <= len(mem), f"bad AR addr {addr:#x} (mem {len(mem):#x})"
                arid = val(d.m_arid_o)
                if self.reorder:
                    assert arid not in in_flight(), f"cycle {cyc}: AR on ID {arid}, which has a transaction in flight"
                    base_due = absc + sram_lat + rng.randrange(12)
                else:
                    base_due = max(absc + sram_lat, r_due[-1][0] + 1 if r_due else 0)
                for b in range(beats):
                    ba = addr + b * AB
                    chunk = mem[ba:ba + AB].tobytes()
                    if len(chunk) < AB:
                        chunk += bytes(AB - len(chunk))
                    r_due.append((base_due + b, arid, int.from_bytes(chunk, "little"), int(b == beats - 1)))
            if (rd_gnt and val(d.u_axi.rd_req_i)) if ar else val(d.u_axi.rd_gnt_o):
                raddr_full = val(d.u_axi.rd_addr_i)
                assert (raddr_full >> 32) == self.expect_addr_hi, f"bad rd_addr_hi {raddr_full:#x}"
                raddr = raddr_full & 0xFFFF_FFFF
                assert (raddr % W == 0 or val(core.stream_align_err)) and 0 <= raddr and raddr + W <= len(mem), f"bad rd_addr {raddr:#x} (mem {len(mem):#x})"
                rec.reads.append((cyc, raddr))
            if aw and aw_rdy:
                full_waddr = aw[0]
                assert (full_waddr >> 32) == self.expect_addr_hi, f"bad AW addr_hi {full_waddr:#x}"
                awid = val(d.m_awid_o)
                if self.reorder:
                    assert awid not in in_flight(), f"cycle {cyc}: AW on ID {awid}, which has a transaction in flight"
                aw_q.append((full_waddr & 0xFFFF_FFFF, aw[1] + 1, awid))
            if w and wr_gnt:
                w_q.append(w)
            if (aw and aw_rdy) or (w and wr_gnt):
                drain_aw_w(absc, cyc)
            if val(core.mac_start):
                rf, cf = val(core.beat_rf), val(core.beat_cf)
                r, c = (self.T if rf else H), (self.T if cf else H)
                rec.mac_starts.append((cyc, f"{r}x{c}x{self.T * self.T * self.D // (r * c)}"))
            d.m_rresp_i.value = 0
            i = pick(r_due, absc)
            if i is not None:
                _, rid, rword, rlast = r_due.pop(i)
                d.m_rvalid_i.value = 1
                d.m_rid_i.value = rid
                d.m_rdata_i.value = rword
                d.m_rlast_i.value = rlast
                if rresp_err is not None and n_r == rresp_err:
                    d.m_rresp_i.value = 2                       # SLVERR
                n_r += 1
            else:
                d.m_rvalid_i.value = 0
                d.m_rlast_i.value = 1
            i = pick(b_due, absc)
            d.m_bvalid_i.value = int(i is not None)
            d.m_bresp_i.value = 0
            if i is not None:
                d.m_bid_i.value = b_due.pop(i)[1]
                if bus_err is not None and n_b == bus_err:
                    d.m_bresp_i.value = 2                   # SLVERR
                n_b += 1
            assert val(d.m_rready_o) and val(d.m_bready_o)
            await FallingEdge(d.clk_i)
            absc += 1
        while r_due or b_due or aw_q:                          # in flight when the core stopped (error)
            if absc > max_cycles + 400:
                raise TimeoutError("post-stop AXI drain did not finish")
            d.m_arready_i.value = d.m_awready_i.value = d.m_wready_i.value = 1
            if val(d.m_awvalid_o):
                aw_q.append((val(d.m_awaddr_o) & 0xFFFF_FFFF, val(d.m_awlen_o) + 1, val(d.m_awid_o)))
            if val(d.m_wvalid_o):
                w_q.append((val(d.m_wdata_o), val(d.m_wstrb_o), val(d.m_wlast_o)))
            drain_aw_w(absc, cyc)
            d.m_rresp_i.value = d.m_bresp_i.value = 0
            i = pick(r_due, absc)
            d.m_rvalid_i.value = int(i is not None)
            if i is not None:
                _, rid, rword, rlast = r_due.pop(i)
                d.m_rid_i.value = rid
                d.m_rdata_i.value = rword
                d.m_rlast_i.value = rlast
            i = pick(b_due, absc)
            d.m_bvalid_i.value = int(i is not None)
            if i is not None:
                d.m_bid_i.value = b_due.pop(i)[1]
            await FallingEdge(d.clk_i)
            absc += 1
        d.m_rvalid_i.value = d.m_bvalid_i.value = 0
        d.m_rresp_i.value = d.m_bresp_i.value = 0
        d.m_arready_i.value = d.m_awready_i.value = d.m_wready_i.value = 1
        rec.cycles = val(core.perf_cycles_o) if val(core.perf_cycles_o) else (cyc + 1)
        rec.status = await self.reg_read(REG_STATUS)
        for k, a in REG_PERF.items():
            rec.perf[k] = await self.reg_read(a)
        return rec


class GmlTbXif(GmlTb):
    """Drives gml_top_xif: registers reached with gml.wr / gml.rd through CV-X-IF, the way a CPU
    issues them. Register (operand) and commit transactions come a seeded random 0-3 cycles
    after the issue, in either order, and the result is taken a random 0-2 cycles after it is
    offered. Before every register write a speculative copy is issued and killed, and an
    instruction of another coprocessor is offered; neither may reach the core. Checks the
    rules a CPU relies on: one result per committed instruction, held until taken, with the
    issue's id and rd."""

    OPCODE = 0b0001011                                 # custom-0, funct7 = 0
    sync_mode = False                                  # X_ISSUE_REGISTER_SPLIT = 0 (CV32E40X)

    def __init__(self, dut, tile: int, prog_bytes: int = PROG_BYTES, k_depth: int = 1):
        super().__init__(dut, tile, prog_bytes, k_depth)
        self.rng = np.random.default_rng(7)
        self.next_id = 0

    def core_handle(self):
        return self.dut.u_gml.u_core

    def host_inputs(self):
        d = self.dut
        return (d.x_issue_valid_i, d.x_issue_req_instr_i, d.x_issue_req_hartid_i, d.x_issue_req_id_i,
                d.x_register_valid_i, d.x_register_hartid_i, d.x_register_id_i, d.x_register_rs0_i,
                d.x_register_rs1_i, d.x_register_rs_valid_i, d.x_commit_valid_i, d.x_commit_hartid_i,
                d.x_commit_id_i, d.x_commit_kill_i, d.x_result_ready_i)

    def _instr(self, read: bool, opcode=None) -> int:
        funct3, rd = (1, 10) if read else (0, 0)
        return (6 << 20) | (5 << 15) | (funct3 << 12) | (rd << 7) | (self.OPCODE if opcode is None else opcode)

    async def _op(self, read: bool, addr: int, data: int = 0, kill: bool = False, opcode=None,
                  at_access=False):
        """One instruction from issue to result. Returns the result data; with at_access, returns
        at the falling edge after the cycle the register port request was granted (the result
        is then taken later, x_result_ready_i stays 1)."""
        d, xif = self.dut, self.dut.u_xif
        if val(d.x_result_valid_o):
            d.x_result_ready_i.value = 1
            await FallingEdge(d.clk_i)
        ours = opcode is None
        xid = self.next_id
        self.next_id = (self.next_id + 1) % 16
        if self.sync_mode:
            # CV32E40X synchronized issue+register: stall one cycle if rs2 is not yet valid on a write
            d.x_issue_valid_i.value, d.x_issue_req_instr_i.value = 1, self._instr(read, opcode)
            d.x_issue_req_id_i.value, d.x_issue_req_hartid_i.value = xid, 0
            d.x_register_valid_i.value, d.x_register_id_i.value, d.x_register_hartid_i.value = 1, xid, 0
            d.x_register_rs0_i.value, d.x_register_rs1_i.value = addr, data
            d.x_result_ready_i.value = 0
            if ours and not read:
                d.x_register_rs_valid_i.value = 0b01
                d.x_commit_valid_i.value = 0
                await ReadOnly()
                assert not val(d.x_issue_ready_o) and not val(d.x_register_ready_o), "accepted without rs2 valid"
                await FallingEdge(d.clk_i)
            d.x_register_rs_valid_i.value = 0b11
            commit_at = int(self.rng.integers(0, 3))
            d.x_commit_valid_i.value = int(commit_at == 0)
            d.x_commit_id_i.value, d.x_commit_hartid_i.value, d.x_commit_kill_i.value = xid, 0, int(kill)
            await ReadOnly()
            assert val(d.x_issue_ready_o) and val(d.x_register_ready_o), "CV-X-IF sync issue not ready"
            assert val(d.x_issue_resp_accept_o) == int(ours)
            await FallingEdge(d.clk_i)
            d.x_issue_valid_i.value = d.x_register_valid_i.value = 0
            for t in range(1, commit_at + 1):
                d.x_commit_valid_i.value = int(t == commit_at)
                d.x_commit_id_i.value, d.x_commit_hartid_i.value, d.x_commit_kill_i.value = xid, 0, int(kill)
                await ReadOnly()
                access = val(xif.reg_req_o) and val(xif.reg_gnt_i)
                assert not (access and (kill or not ours))
                await FallingEdge(d.clk_i)
                if access and at_access:
                    d.x_commit_valid_i.value = 0
                    d.x_result_ready_i.value = 1
                    return 0
            d.x_commit_valid_i.value = 0
            if at_access and not kill and ours:
                await ReadOnly()
                access = val(xif.reg_req_o) and val(xif.reg_gnt_i)
                await FallingEdge(d.clk_i)
                d.x_result_ready_i.value = 1
                return 0
            reg_done = commit_done = True
            t = commit_at + 1
        else:
            reg_at, commit_at = (int(x) for x in self.rng.integers(0, 4, 2))
            d.x_issue_valid_i.value, d.x_issue_req_instr_i.value = 1, self._instr(read, opcode)
            d.x_issue_req_id_i.value, d.x_issue_req_hartid_i.value = xid, 0
            d.x_result_ready_i.value = 0
            reg_done = commit_done = False
            t = 0
        while not (reg_done and commit_done):
            if t > 0:
                d.x_issue_valid_i.value = 0
            d.x_register_valid_i.value = int(t >= reg_at and not reg_done)
            d.x_register_id_i.value, d.x_register_hartid_i.value = xid, 0
            d.x_register_rs0_i.value, d.x_register_rs1_i.value = addr, data
            d.x_register_rs_valid_i.value = 0b11
            d.x_commit_valid_i.value = int(t == commit_at)
            d.x_commit_id_i.value, d.x_commit_hartid_i.value, d.x_commit_kill_i.value = xid, 0, int(kill)
            await ReadOnly()
            if t == 0:
                assert val(d.x_issue_ready_o), "CV-X-IF issue not ready"
                assert val(d.x_issue_resp_accept_o) == int(ours), "wrong accept"
                assert val(d.x_issue_resp_writeback_o) == int(ours and read)
            if t >= reg_at and not reg_done and val(d.x_register_ready_o):
                reg_done = True
            commit_done = commit_done or t == commit_at
            access = val(xif.reg_req_o) and val(xif.reg_gnt_i)
            assert not (access and (kill or not ours)), "register access by a killed or foreign instruction"
            await FallingEdge(d.clk_i)
            t += 1
            if access and at_access:
                break
        d.x_issue_valid_i.value = d.x_register_valid_i.value = d.x_commit_valid_i.value = 0
        if at_access:
            d.x_result_ready_i.value = 1
            return 0
        if kill or not ours:
            for _ in range(4):                          # nothing happens for this instruction
                await ReadOnly()
                assert not val(d.x_result_valid_o), "result for a killed or foreign instruction"
                assert not val(xif.reg_req_o)
                await FallingEdge(d.clk_i)
            return None
        wait = int(self.rng.integers(0, 3))     # cycles x_result_ready_i stays low on a valid result
        held = 0
        for n in range(40):
            d.x_result_ready_i.value = int(held >= wait)
            await ReadOnly()
            if val(d.x_result_valid_o):
                assert val(d.x_result_id_o) == xid and val(d.x_result_we_o) == int(read)
                assert not read or val(d.x_result_rd_o) == 10
                held += 1
                if held > wait:
                    out = val(d.x_result_data_o)
                    await FallingEdge(d.clk_i)
                    d.x_result_ready_i.value = 0
                    await ReadOnly()
                    assert not val(d.x_result_valid_o), "second result"
                    await FallingEdge(d.clk_i)
                    return out
            await FallingEdge(d.clk_i)
        raise TimeoutError("no CV-X-IF result")

    async def _noise(self, addr: int, data: int):
        await self._op(False, addr, data, kill=True)              # speculative, killed
        await self._op(False, addr, data, opcode=0b0101011)       # custom-1: another coprocessor's

    async def reg_write(self, addr: int, data: int, be: int = 0xF):
        assert be == 0xF, "gml.wr writes whole registers"
        await self._noise(addr, data)
        await self._op(False, addr, data)

    async def start_cmd(self):
        await self._noise(REG_CTRL, 1)
        assert not val(self.core.busy_o), "killed START reached the core"
        await self._op(False, REG_CTRL, 1, at_access=True)

    async def reg_read(self, addr: int) -> int:
        return await self._op(True, addr)


class GmlTbApb(GmlTb):
    """Drives gml_top_apb: registers reached through AMBA APB3/APB4 (PSEL/PENABLE/PREADY, PSTRB,
    PPROT). Checks 0-wait-state completion and PSLVERR rejection under CHECK_PROT = 1."""

    PROT = 0b001

    def core_handle(self):
        return self.dut.u_gml.u_core

    def host_inputs(self):
        d = self.dut
        return (d.s_psel_i, d.s_penable_i, d.s_paddr_i, d.s_pwrite_i, d.s_pwdata_i,
                d.s_pstrb_i, d.s_pprot_i)

    async def _finish_start_apb(self):
        d = self.dut
        d.s_penable_i.value = 1
        await ReadOnly()
        assert val(d.s_pready_o) == 1 and val(d.s_pslverr_o) == 0
        await FallingEdge(d.clk_i)
        d.s_psel_i.value = d.s_penable_i.value = 0

    async def reg_write(self, addr: int, data: int, be: int = 0xF, prot: int | None = None, expect_err: int = 0):
        d = self.dut
        if val(d.s_psel_i):
            await FallingEdge(d.clk_i)
        d.s_psel_i.value, d.s_penable_i.value = 1, 0
        d.s_paddr_i.value, d.s_pwrite_i.value, d.s_pwdata_i.value = addr, 1, data
        d.s_pstrb_i.value = be
        d.s_pprot_i.value = self.PROT if prot is None else prot
        await ReadOnly()
        assert val(d.s_pready_o) == 0, "PREADY high during SETUP"
        await FallingEdge(d.clk_i)
        d.s_penable_i.value = 1
        for _ in range(16):
            await ReadOnly()
            rdy, err = val(d.s_pready_o), val(d.s_pslverr_o)
            await FallingEdge(d.clk_i)
            if rdy:
                assert err == expect_err, f"PSLVERR {err}, expected {expect_err}"
                d.s_psel_i.value = d.s_penable_i.value = 0
                return
        raise TimeoutError("APB write hung")

    async def start_cmd(self):
        d = self.dut
        if val(d.s_psel_i):
            await FallingEdge(d.clk_i)
        d.s_psel_i.value, d.s_penable_i.value = 1, 0
        d.s_paddr_i.value, d.s_pwrite_i.value, d.s_pwdata_i.value = REG_CTRL, 1, 1
        d.s_pstrb_i.value, d.s_pprot_i.value = 0xF, self.PROT
        await FallingEdge(d.clk_i)
        cocotb.start_soon(self._finish_start_apb())

    async def reg_read(self, addr: int, prot: int | None = None, expect_err: int = 0) -> int:
        d = self.dut
        if val(d.s_psel_i):
            await FallingEdge(d.clk_i)
        d.s_psel_i.value, d.s_penable_i.value = 1, 0
        d.s_paddr_i.value, d.s_pwrite_i.value, d.s_pstrb_i.value = addr, 0, 0
        d.s_pprot_i.value = self.PROT if prot is None else prot
        await ReadOnly()
        assert val(d.s_pready_o) == 0, "PREADY high during SETUP"
        await FallingEdge(d.clk_i)
        d.s_penable_i.value = 1
        for _ in range(16):
            await ReadOnly()
            rdy, data, err = val(d.s_pready_o), val(d.s_prdata_o), val(d.s_pslverr_o)
            await FallingEdge(d.clk_i)
            if rdy:
                assert err == expect_err, f"PSLVERR {err}, expected {expect_err}"
                d.s_psel_i.value = d.s_penable_i.value = 0
                return data
        raise TimeoutError("APB read hung")


class GmlTbObi(GmlTb):
    """Drives gml_top_obi: native 32-bit OBI register slave + unified OBI_DATA_W-bit OBI memory
    master (gml_obi_mem, with WR_RVALID = 1 or 0)."""

    wr_rvalid = True

    def core_handle(self):
        return self.dut.u_gml.u_core

    def host_inputs(self):
        d = self.dut
        return (d.reg_req_i, d.reg_we_i, d.reg_addr_i, d.reg_be_i, d.reg_wdata_i,
                d.m_rvalid_i, d.m_rdata_i, d.m_err_i)

    async def start(self):
        d = self.dut
        Clock(d.clk_i, 10, unit="ns").start()
        for s in self.host_inputs():
            s.value = 0
        if hasattr(d, "test_en_i"):
            d.test_en_i.value = 0
        d.m_gnt_i.value = 1
        d.rst_ni.value = 0
        for _ in range(3):
            await RisingEdge(d.clk_i)
        await FallingEdge(d.clk_i)
        d.rst_ni.value = 1

    async def run(self, mem, prog, mem_latency, max_cycles=2_000_000, stall=0.0, seed=0,
                  wr_resp_latency=None, bus_err=None, rresp_err=None):
        gnt = GrantSource(stall, seed)
        d, W, H = self.dut, self.W, self.T // 2
        OB = len(d.m_be_o)
        ratio = W // OB
        sram_lat = max(mem_latency - 1, 1)
        w_lat = max(wr_resp_latency or 1, 1)
        padded = prog + bytes(self.prog_bytes - len(prog))
        for i in range(0, len(padded), 4):
            await self.reg_write(REG_PROG + i, int.from_bytes(padded[i:i + 4], "little"))
        await self.start_cmd()

        core = self.core
        rec = RunRecord()
        resp_due = []                          # (due_absc, word_int, is_wr)
        w_acc = bytearray()
        w_acc_be = 0
        w_acc_addr = 0
        w_sub_cnt = 0
        n_r = n_w = 0
        absc, cyc, started = 0, -1, False
        held_m = None
        while True:
            busy = val(core.busy_o)
            if busy:
                started = True
                cyc += 1
            elif started and not val(d.u_obi.pending_o):
                break
            elif started:
                cyc += 1
            if not started and absc > 32:
                raise TimeoutError("BUSY never rose after START")
            if cyc > max_cycles or absc > max_cycles + 400:
                raise TimeoutError("OBI core did not finish")
            mg, _ = (int(g) for g in gnt.next()) if busy else (1, 1)
            d.m_gnt_i.value = mg
            mreq = val(d.m_req_o)
            mcur = (val(d.m_addr_o), val(d.m_we_o), val(d.m_be_o), val(d.m_wdata_o)) if mreq else None
            assert held_m is None or mcur == held_m, f"cycle {cyc}: OBI master request changed before gnt"
            held_m = mcur if mcur and not mg else None

            if mcur and mg and not mcur[1] and val(d.u_obi.cur_sub) == 0 and not val(d.u_obi.cur_orph):
                rec.reads.append((cyc, val(d.u_obi.rd_addr_i)))

            if mcur and mg:
                maddr, mwe, mbe, mwdata = mcur
                assert maddr % OB == 0 and 0 <= maddr and maddr + OB <= len(mem), f"bad m_addr {maddr:#x}"
                if not mwe:
                    chunk = mem[maddr:maddr + OB].tobytes()
                    due = max(absc + sram_lat, resp_due[-1][0] + 1 if resp_due else 0)
                    resp_due.append((due, int.from_bytes(chunk, "little"), False))
                else:
                    raw = mwdata.to_bytes(OB, "little")
                    for j in range(OB):
                        if (mbe >> j) & 1:
                            mem[maddr + j] = raw[j]
                    if w_sub_cnt == 0:
                        w_acc = bytearray()
                        w_acc_be = 0
                        w_acc_addr = maddr
                    w_acc.extend(raw)
                    w_acc_be |= mbe << (w_sub_cnt * OB)
                    w_sub_cnt += 1
                    if w_sub_cnt == ratio:
                        lo = (w_acc_be & -w_acc_be).bit_length() - 1 if w_acc_be else 0
                        n = w_acc_be.bit_count()
                        assert lo % self.T == 0 and 0 <= lo < W and w_acc_be == ((1 << n) - 1) << lo
                        rec.writes.append((cyc, w_acc_addr + lo, n, bytes(w_acc[lo:lo + n])))
                        w_sub_cnt = 0
                    if self.wr_rvalid:
                        due = max(absc + w_lat, resp_due[-1][0] + 1 if resp_due else 0)
                        resp_due.append((due, 0, True))

            if val(core.mac_start):
                rf, cf = val(core.beat_rf), val(core.beat_cf)
                r, c = (self.T if rf else H), (self.T if cf else H)
                rec.mac_starts.append((cyc, f"{r}x{c}x{self.T * self.T * self.D // (r * c)}"))

            d.m_err_i.value = 0
            if resp_due and resp_due[0][0] <= absc:
                _, rword, is_wr = resp_due.pop(0)
                d.m_rvalid_i.value = 1
                d.m_rdata_i.value = rword
                if not is_wr:
                    if rresp_err is not None and n_r == rresp_err:
                        d.m_err_i.value = 1
                    n_r += 1
                else:
                    if bus_err is not None and n_w == bus_err:
                        d.m_err_i.value = 1
                    n_w += 1
            else:
                d.m_rvalid_i.value = 0
            await FallingEdge(d.clk_i)
            absc += 1

        while resp_due:
            d.m_err_i.value = 0
            if resp_due[0][0] <= absc:
                _, rword, _ = resp_due.pop(0)
                d.m_rvalid_i.value = 1
                d.m_rdata_i.value = rword
            else:
                d.m_rvalid_i.value = 0
            await FallingEdge(d.clk_i)
            absc += 1
        d.m_rvalid_i.value = d.m_err_i.value = 0
        d.m_gnt_i.value = 1
        rec.cycles = val(core.perf_cycles_o) if val(core.perf_cycles_o) else (cyc + 1)
        rec.status = await self.reg_read(REG_STATUS)
        for k, a in REG_PERF.items():
            rec.perf[k] = await self.reg_read(a)
        return rec


class GmlTbRocc(GmlTb):
    """Drives gml_top_rocc: registers reached through Rocket's RoCC custom-0 interface
    (gml.wr / gml.rd / gml.irq). Injects foreign opcodes and unrecognized xd=1 instructions before
    every register write (checking that xd=1 still gets a zero response so Rocket's scoreboard
    never stalls, without touching reg_req_o), and applies seeded 0-2 cycle back-pressure on
    rocc_resp_ready_i."""

    OPCODE = 0b0001011
    FUNCT7 = 0
    PRV = 0b11

    def __init__(self, dut, tile: int, prog_bytes: int = PROG_BYTES, k_depth: int = 1):
        super().__init__(dut, tile, prog_bytes, k_depth)
        self.rng = np.random.default_rng(19)

    def core_handle(self):
        return self.dut.u_gml.u_core

    def host_inputs(self):
        d = self.dut
        return (d.rocc_cmd_valid_i, d.rocc_cmd_inst_funct_i, d.rocc_cmd_inst_rs2_i,
                d.rocc_cmd_inst_rs1_i, d.rocc_cmd_inst_xd_i, d.rocc_cmd_inst_xs1_i,
                d.rocc_cmd_inst_xs2_i, d.rocc_cmd_inst_rd_i, d.rocc_cmd_inst_opcode_i,
                d.rocc_cmd_rs1_i, d.rocc_cmd_rs2_i, d.rocc_cmd_status_prv_i, d.rocc_resp_ready_i)

    async def start(self):
        await super().start()
        self.dut.rocc_cmd_status_prv_i.value = self.PRV

    async def _cmd(self, funct: int, xflags: int, rs1: int = 0, rs2: int = 0, rd: int = 10,
                   opcode: int | None = None, prv: int | None = None, expect_reg: bool = True) -> int | None:
        d, rocc = self.dut, self.dut.u_rocc
        xd = (xflags >> 2) & 1
        xs1 = (xflags >> 1) & 1
        xs2 = xflags & 1
        d.rocc_cmd_valid_i.value = 1
        d.rocc_cmd_inst_funct_i.value = funct
        d.rocc_cmd_inst_rs1_i.value, d.rocc_cmd_inst_rs2_i.value = 5, 6
        d.rocc_cmd_inst_xd_i.value, d.rocc_cmd_inst_xs1_i.value, d.rocc_cmd_inst_xs2_i.value = xd, xs1, xs2
        d.rocc_cmd_inst_rd_i.value = rd
        d.rocc_cmd_inst_opcode_i.value = self.OPCODE if opcode is None else opcode
        d.rocc_cmd_rs1_i.value, d.rocc_cmd_rs2_i.value = rs1, rs2
        d.rocc_cmd_status_prv_i.value = self.PRV if prv is None else prv
        d.rocc_resp_ready_i.value = 0
        for _ in range(16):
            await ReadOnly()
            rdy = val(d.rocc_cmd_ready_o)
            await FallingEdge(d.clk_i)
            if rdy:
                break
        else:
            raise TimeoutError("RoCC cmd_ready never rose")
        d.rocc_cmd_valid_i.value = 0
        if not xd:
            for _ in range(16):
                await ReadOnly()
                assert not val(d.rocc_resp_valid_o), "unexpected RoCC response for xd=0"
                if not expect_reg:
                    assert not val(rocc.reg_req_o), "rejected RoCC command touched reg_req_o"
                busy = val(d.rocc_busy_o)
                await FallingEdge(d.clk_i)
                if not busy:
                    return None
            raise TimeoutError("RoCC xd=0 command stayed busy")
        wait = int(self.rng.integers(0, 3))
        held = 0
        held_data = None
        for _ in range(24):
            d.rocc_resp_ready_i.value = int(held >= wait)
            await ReadOnly()
            if not expect_reg:
                assert not val(rocc.reg_req_o), "rejected xd=1 RoCC command touched reg_req_o"
            if val(d.rocc_resp_valid_o):
                assert val(d.rocc_resp_rd_o) == rd, f"RoCC resp rd {val(d.rocc_resp_rd_o)} != {rd}"
                cur_data = val(d.rocc_resp_data_o)
                if held_data is not None:
                    assert cur_data == held_data, "RoCC resp_data changed before resp_ready"
                held_data = cur_data
                held += 1
                if held > wait:
                    await FallingEdge(d.clk_i)
                    d.rocc_resp_ready_i.value = 0
                    await ReadOnly()
                    assert not val(d.rocc_resp_valid_o) and not val(d.rocc_busy_o)
                    await FallingEdge(d.clk_i)
                    return cur_data
            await FallingEdge(d.clk_i)
        raise TimeoutError("no RoCC response")

    async def _noise(self, addr: int, data: int):
        await self._cmd(0, 0b011, addr, data, opcode=0b0101011, expect_reg=False)   # custom-1 xd=0
        out = await self._cmd(0x7F, 0b100, addr, data, rd=12, expect_reg=False)     # bad funct xd=1
        assert out == 0

    async def reg_write(self, addr: int, data: int, be: int = 0xF, prv: int | None = None):
        assert be == 0xF, "gml.wr writes whole registers"
        if prv is None:
            await self._noise(addr, data)
        await self._cmd(self.FUNCT7, 0b011, addr, data, rd=0, prv=prv, expect_reg=(prv is None or prv != 0))

    async def start_cmd(self):
        d = self.dut
        await self._noise(REG_CTRL, 1)
        assert not val(self.core.busy_o), "noise started core"
        d.rocc_cmd_valid_i.value = 1
        d.rocc_cmd_inst_funct_i.value = self.FUNCT7
        d.rocc_cmd_inst_xd_i.value, d.rocc_cmd_inst_xs1_i.value, d.rocc_cmd_inst_xs2_i.value = 0, 1, 1
        d.rocc_cmd_inst_rd_i.value = 0
        d.rocc_cmd_inst_opcode_i.value = self.OPCODE
        d.rocc_cmd_rs1_i.value, d.rocc_cmd_rs2_i.value = REG_CTRL, 1
        d.rocc_cmd_status_prv_i.value = self.PRV
        await ReadOnly()
        assert val(d.rocc_cmd_ready_o) == 1
        await FallingEdge(d.clk_i)                          # S_REQ: start_o fires in this cycle
        d.rocc_cmd_valid_i.value = 0
        await FallingEdge(d.clk_i)                          # cycle 0 of core.busy_o

    async def reg_read(self, addr: int, prv: int | None = None) -> int:
        return await self._cmd(self.FUNCT7, 0b110, addr, 0, rd=10, prv=prv,
                               expect_reg=(prv is None or prv != 0))

    async def rocc_irq(self, prv: int | None = None) -> int:
        return await self._cmd(self.FUNCT7 ^ 1, 0b100, 0, 0, rd=11, prv=prv, expect_reg=False)
