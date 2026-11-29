# SPDX-FileCopyrightText: 2026 Harishankar Narayanan
# SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
"""cocotb test: run GEMM cases on gml_top and check each one against the cycle model.

Cases and the RTL configuration come from environment variables set by verif/test_rtl.py:
  GML_PARAMS  JSON of model Params fields matching the RTL parameters (tile, fifo_depth, ...)
  GML_CASES   JSON list of {m, n, k, a, b, seed, lat}, optionally prog (a gemmlet.programs
             edge program), misalign (a layout field moved off the port width), prog_poke
  GML_HOST    "axil": the top level is gml_top_axil, registers are reached through AXI4-Lite;
             "axi": gml_top_axi, AXI4-Lite registers and an AXI4 memory slave;
             "xif": gml_top_xif, registers reached with gml.wr / gml.rd through CV-X-IF

Checks per case (docs/golden-vectors.md, "How the RTL is checked against the model"):
  1. final memory bit-exact (and C equal to numpy)
  2. read and write transaction sequences, with cycles
  3. MAC start cycles and shapes
  4. counters: instructions, beats, reads, writes; total cycles
"""
import json
import os
import sys
from pathlib import Path

import cocotb
import numpy as np
from cocotb.triggers import FallingEdge, ReadOnly

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "model"))
from gemmlet import isa, requant  # noqa: E402
from gemmlet.core import Params, GemmletCore, build_gemm, read_c, reference  # noqa: E402
from gemmlet.programs import NOT_A_PRODUCT, edge_program, fuzz_program  # noqa: E402

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "bench" / "e2e"))

from gml_tb import REG_CTRL, REG_PROG, REG_STATUS, GmlTb, GmlTbApb, GmlTbAxi, GmlTbAxil, GmlTbObi, GmlTbRocc, GmlTbXif, val  # noqa: E402

DT = {"s8": np.int8, "u8": np.uint8, "s4": np.int8, "u4": np.uint8}    # s4 / u4: 4-bit B (MODE[11])
RANGE = {"s8": (-128, 128), "u8": (0, 256), "s4": (-8, 8), "u4": (0, 16)}


_LAYERS = {}


def layer_gemm(case):
    """A case with "layer": [net, op, seed]: that layer's GEMM (A after im2col, B, epilogue with
    the layer's kernel's rounding) from the TFLite golden reference of network net (bench/e2e),
    fed with TFLite's own input tensor. Returns (gemm, TFLite's output tensor as m x n)."""
    import tflite_ref
    name, op_i, seed = case["layer"]
    if name not in _LAYERS:
        _LAYERS[name] = tflite_ref.load(name)
    net = _LAYERS[name]
    op = net.ops[op_i]
    g = tflite_ref.lower(net, op, net.golden(seed, op["inputs"][0]))
    return g, net.golden(seed, op["outputs"][0]).reshape(g.a.shape[0], g.b.shape[1])


def operands(case):
    """Uniform random operands, or with dist="relu" a synthetic inference-like distribution:
    A as post-ReLU activations (uint8, about half zeros, half-normal magnitudes) and B as
    Gaussian int8 weights. Not data from a real network; it bounds the uniform case from below."""
    if "layer" in case:
        g, _ = layer_gemm(case)
        return g.a, g.b
    rng = np.random.default_rng(case["seed"])

    def rand(shape, dt):
        lo, hi = RANGE[dt]
        return rng.integers(lo, hi, shape).astype(DT[dt])

    m, n, k = case["m"], case["n"], case["k"]
    if case.get("dist") == "relu":
        assert (case["a"], case["b"]) == ("u8", "s8")
        a = np.clip(np.rint(np.maximum(rng.standard_normal((m, k)), 0) * 40), 0, 255).astype(np.uint8)
        b = np.clip(np.rint(rng.standard_normal((k, n)) * 24), -127, 127).astype(np.int8)
        return a, b
    return rand((m, k), case["a"]), rand((k, n), case["b"])


def case_epi(case, n):
    """Epilogue parameters of a case with "epi" (MODE[9]), drawn from the case seed: per-column
    bias, M0 and shift (with the edge values of the shift range), per-tensor zp and clamp. With
    "round1" the single rounding (MODE[10]) and shifts over the whole range [-31, 30]."""
    if not case.get("epi"):
        return None
    if "layer" in case:
        return layer_gemm(case)[0].epi
    rng = np.random.default_rng(case["seed"] + 77)
    shift = rng.integers(-31, 31, n) if case.get("round1") else rng.integers(-14, 3, n)
    shift[: min(n, 3)] = [-40, 31, 0][: min(n, 3)]            # clamped to [-31, 30] by the drain
    lo, hi = sorted(rng.integers(-128, 128, 2)) if case["epi"] == "clamp" else (-128, 127)
    return dict(bias=rng.integers(-20000, 20000, n), m0=rng.integers(1 << 30, 1 << 31, n),
                shift=shift, zp=int(rng.integers(-20, 21)), act_min=int(lo), act_max=int(hi),
                rounding="single" if case.get("round1") else "double")


def case_c_init(case, m: int, n: int):
    if not case.get("c_init"):
        return None
    rng = np.random.default_rng(case["seed"] + 313)
    return rng.integers(-50_000, 50_000, (m, n), dtype=np.int32)


def model_run(a, b, p: Params, case=None):
    case = case or {}
    c_init = case_c_init(case, a.shape[0], b.shape[1])
    mem, prog, layout = build_gemm(a, b, p, case_epi(case, b.shape[1]), c_init=c_init)
    if "prog" in case or "misalign" in case:
        L = dict(layout)
        if "misalign" in case:
            L[case["misalign"]] += 4
        cfg = isa.gemm_config(L["a_base"], L["b_base"], L["c_base"], L["c_ld"], L["k"], L["m"], L["n"], L["mode"])
        prog = edge_program(case["prog"], cfg) if "prog" in case else cfg + isa.gemm_kernel()
    if "fuzz" in case:                       # a seeded random program on this image (programs.fuzz_program)
        prog = fuzz_program(case["fuzz"], layout, p.prog_bytes)
    if case.get("k") == 0 and case.get("m", 0) > 0 and case.get("n", 0) > 0 and "misalign" not in case and c_init is None:
        c0 = layout["c_base"]
        mem[c0:c0 + layout["m"] * layout["c_ld"]] = 0xA5
    trace = []
    core = GemmletCore(mem.copy(), prog, p, trace)
    stats = core.run()
    ev = {"rd": [], "wr": [], "start": []}
    for line in trace:
        cyc, unit, event, *kv = line.split()
        kv = dict(x.split("=", 1) for x in kv)
        if (unit, event) == ("port", "rd"):
            ev["rd"].append((int(cyc), int(kv["addr"])))
        elif (unit, event) == ("port", "wr"):
            ev["wr"].append((int(cyc), int(kv["addr"]), int(kv["n"]), bytes.fromhex(kv["data"])))
        elif (unit, event) == ("mac", "start"):
            ev["start"].append((int(cyc), kv["shape"]))
    return mem, prog, layout, core.mem, stats, ev


def first_diff(xs, ys):
    for i, (x, y) in enumerate(zip(xs, ys)):
        if x != y:
            return f"#{i}: rtl {x} vs model {y}"
    return f"length rtl {len(xs)} vs model {len(ys)}" if len(xs) != len(ys) else None


def hw_config2(rtl: dict, host: str) -> int:
    """HW_CONFIG2 (spec 6.4) for these RTL parameters; gml_top_axi / gml_top_obi build with WR_ACK = 1."""
    t = rtl.get("T", 8)
    d = rtl.get("K_DEPTH", 1)
    w = 2 * t * d
    axi = host in ("axi", "axi_burst", "axi_ids", "axi_narrow", "axi_addr64", "axi_user", "obi", "obi_sram")
    wr_out = rtl.get("WR_OUT_MAX", rtl.get("MAX_OUT", 16) if axi else 15)
    lanes = rtl.get("EPI_LANES", 0)               # 0: no epilogue (MODE[9], MODE[10] reserved)
    b4 = int(d == 1) << 3
    return (0b0001 | b4 | (0b0110 if lanes else 0) | rtl.get("PERF", 1) << 4
            | (1 if axi else rtl.get("WR_ACK", 0)) << 5
            | int(rtl.get("MAC_PIPE", 2) == 1) << 7
            | min(wr_out, 255) << 8 | (max(lanes.bit_length() - 1, 0)) << 16
            | rtl.get("PANEL_BYTES", 0) // w << 20)


def hw_config3(rtl: dict, host: str) -> int:
    """HW_CONFIG3 (0x034): [0] LOAD_C, [2:1] log2(K_DEPTH), [3] MAC_PIPE==3, and on gml_top_axi
    (gml_attr_regs) [4] HAS_MEM_ATTR, [10:5] USER_W."""
    d = rtl.get("K_DEPTH", 1)
    axi = host in ("axi", "axi_burst", "axi_ids", "axi_narrow", "axi_addr64", "axi_user")
    return (int(rtl.get("LOAD_C", 0)) | ((d.bit_length() - 1) << 1)
            | (int(rtl.get("MAC_PIPE", 2) == 3) << 3) | (int(axi) << 4)
            | ((rtl.get("USER_W", 0) if axi else 0) << 5))


async def check_host_contract(tb, dut, params, host, perf_off: bool, check_prot: bool = False):
    assert await tb.reg_read(0x000) == 0x474D_0001
    hw = await tb.reg_read(0x004)
    assert (hw & 0xFF) == params["tile"]
    assert ((hw >> 8) & 0xFF) == params.get("fifo_depth", 8)
    assert ((hw >> 16) & 0xF) == params.get("mac_queue_depth", 4)
    assert ((hw >> 20) & 0x1) == int(params.get("shared_port", False))
    rtl_cfg = json.loads(os.environ.get("GML_RTL_PARAMS", "{}"))
    assert ((hw >> 21) & 0x1) == int(rtl_cfg.get("MEM_ADDR_W", 32) > 32)
    assert ((hw >> 22) & 0x1) == int(params.get("banks", 2) == 1)
    assert ((hw >> 23) & 0x1) == int(rtl_cfg.get("K_DEPTH", 1) == 1 and rtl_cfg.get("ARITY", 1) == 1)
    assert ((hw >> 24) & 0xFF) * 4 == params.get("prog_bytes", 64)
    hw2 = await tb.reg_read(0x018)
    want2 = hw_config2(rtl_cfg, host)
    assert hw2 == want2, f"HW_CONFIG2 {hw2:#010x}, expected {want2:#010x}"
    hw3 = await tb.reg_read(0x034)
    want3 = hw_config3(rtl_cfg, host)
    assert hw3 == want3, f"HW_CONFIG3 {hw3:#010x}, expected {want3:#010x}"
    if host == "axi_user":
        rst_attr = (rtl_cfg.get("AXPROT", 0) | (rtl_cfg.get("AXCACHE", 0) << 4)
                    | (rtl_cfg.get("AXQOS", 0) << 8) | (rtl_cfg.get("AXREGION", 0) << 12))
        assert await tb.reg_read(0x038) == rst_attr
        assert await tb.reg_read(0x03C) == rtl_cfg.get("AXUSER", 0)
        new_attr = 0b101 | (0xB << 4) | (0x4 << 8) | (0x9 << 12)
        await tb.reg_write(0x038, new_attr)
        await tb.reg_write(0x03C, 0xA5C)
        assert await tb.reg_read(0x038) == new_attr
        assert await tb.reg_read(0x03C) == 0xA5C
        # byte enables: a write updates only its enabled bytes (MEM_ATTR bit 3 always reads 0)
        await tb.reg_write(0x038, 0xFFFF, be=0b0010)
        assert await tb.reg_read(0x038) == (new_attr & 0x00FF) | 0xFF00
        await tb.reg_write(0x038, 0x0000, be=0b0001)
        assert await tb.reg_read(0x038) == 0xFF00
        await tb.reg_write(0x038, new_attr, be=0b0011)
        await tb.reg_write(0x03C, 0x0FF, be=0b0001)
        assert await tb.reg_read(0x03C) == 0xAFF
        await tb.reg_write(0x03C, 0xA5C, be=0b0011)
        assert await tb.reg_read(0x03C) == 0xA5C
        tb.expect_mem_attr = (0b101, 0xB, 0x4, 0x9)
        tb.expect_mem_user = 0xA5C
    if host not in ("xif", "xif_sync"):
        assert await tb.reg_read(0x000 + 2) == 0x474D_0001
        assert await tb.reg_read(0x004 + 1) == hw
    if rtl_cfg.get("MEM_ADDR_W", 32) > 32:
        await tb.reg_write(0x01C, 0x2345)
        assert await tb.reg_read(0x01C) == 0x2345
        hi_mask = (1 << (rtl_cfg["MEM_ADDR_W"] - 32)) - 1             # byte enables apply per byte
        await tb.reg_write(0x01C, 0xFFFF_FFFF, be=0b0010)
        assert await tb.reg_read(0x01C) == (0x2345 & 0xFF) | (0xFF00 & hi_mask)
        await tb.reg_write(0x01C, 0x2345)
        tb.expect_addr_hi = 0x2345
    else:
        assert await tb.reg_read(0x01C) == 0x0

    await tb.reg_write(0x010, 0x0)
    await tb.reg_write(0x014, 0x3)
    tiny_mem = np.zeros(tb.W, dtype=np.uint8)
    tiny_prog = (isa.cfg(isa.A_BASE, 0x12340) + isa.cfg(isa.EPI_BASE, 0x5670)
                 + isa.cfg(isa.EPI_OUT, 0x7F80F3) + isa.enc(isa.FENCE))
    wr_lat = 1 if params.get("wr_ack") else None
    await tb.run(tiny_mem, tiny_prog, 1, wr_resp_latency=wr_lat)
    assert await tb.reg_read(0x014) == 0x1 and val(dut.irq_o) == 0
    assert await tb.reg_read(0x040) == 0x12340
    assert await tb.reg_read(0x060) == 0x5670 and await tb.reg_read(0x064) == 0x7F80F3   # CFG 8, 9
    assert await tb.reg_read(0x068) == 0                                                 # unmapped
    await tb.reg_write(REG_CTRL, 2)
    assert await tb.reg_read(0x040) == 0x12340

    await tb.reg_write(0x010, 0x3)
    assert val(dut.irq_o) == 1
    if host == "rocc":
        assert val(dut.rocc_interrupt_o) == 1 and await tb.rocc_irq() == 1
    await tb.reg_write(0x014, 0x1)
    assert await tb.reg_read(0x014) == 0x0 and val(dut.irq_o) == 0
    if host == "rocc":
        assert val(dut.rocc_interrupt_o) == 0 and await tb.rocc_irq() == 0

    if host == "native":
        await tb.reg_write(REG_PROG, 0x00000090)
        await tb.start_cmd()
        while not val(dut.u_core.done_o):
            await FallingEdge(dut.clk_i)
        await tb.reg_write(0x014, 0x1)
        assert await tb.reg_read(0x014) == 0x1 and val(dut.irq_o) == 1
        await tb.reg_write(0x014, 0x1)

    await tb.run(tiny_mem, bytes([0xFF]), 1, wr_resp_latency=wr_lat)
    assert await tb.reg_read(0x014) == 0x3 and val(dut.irq_o) == 1
    await tb.reg_write(0x014, 0x3)
    await tb.reg_write(0x010, 0x0)
    assert await tb.reg_read(0x014) == 0x0 and val(dut.irq_o) == 0

    if host in ("axil", "axi", "axi_burst", "axi_ids"):
        dut.s_awaddr_i.value, dut.s_awvalid_i.value, dut.s_wvalid_i.value = 0x010, 1, 0
        await tb._handshake(dut.s_awready_o, "AW-only not accepted")
        dut.s_awvalid_i.value = 0
        dut.s_wdata_i.value, dut.s_wstrb_i.value, dut.s_wvalid_i.value = 0x2, 0xF, 1
        await tb._handshake(dut.s_wready_o, "W-after-AW not accepted")
        dut.s_wvalid_i.value = 0
        await tb._write_resp()
        assert await tb.reg_read(0x010) == 0x2

        dut.s_wdata_i.value, dut.s_wstrb_i.value, dut.s_wvalid_i.value, dut.s_awvalid_i.value = 0x0, 0xF, 1, 0
        await tb._handshake(dut.s_wready_o, "W-only not accepted")
        dut.s_wvalid_i.value = 0
        dut.s_awaddr_i.value, dut.s_awvalid_i.value = 0x010, 1
        await tb._handshake(dut.s_awready_o, "AW-after-W not accepted")
        dut.s_awvalid_i.value = 0
        await tb._write_resp()
        assert await tb.reg_read(0x010) == 0x0

    if check_prot:
        # CHECK_PROT / CHECK_PRIV = 1: unprivileged accesses are rejected without touching registers
        await tb.reg_write(0x010, 0x1)
        if host == "rocc":
            await tb.reg_write(0x010, 0x2, prv=0b00)
            assert await tb.reg_read(0x010, prv=0b00) == 0
            assert await tb.rocc_irq(prv=0b00) == 0
            assert await tb.reg_read(0x010, prv=0b01) == 0x1            # S-mode allowed
        else:
            for prot in (0b000, 0b011, 0b010):
                if host == "apb":
                    await tb.reg_write(0x010, 0x2, 0xF, prot=prot, expect_err=1)
                    assert await tb.reg_read(0x010, prot=prot, expect_err=1) == 0
                else:
                    await tb._write_addr(0x010, 0x2, 0xF, prot=prot)
                    await tb._write_resp(expect=2)
                    assert await tb.reg_read(0x010, prot=prot, expect=2) == 0
        assert await tb.reg_read(0x010) == 0x1
        await tb.reg_write(0x010, 0x0)

    if host == "xif":
        xid = tb.next_id
        tb.next_id = (tb.next_id + 1) % 16
        dut.x_issue_valid_i.value, dut.x_issue_req_instr_i.value = 1, tb._instr(True)
        dut.x_issue_req_id_i.value, dut.x_issue_req_hartid_i.value = xid, 0
        dut.x_register_valid_i.value, dut.x_register_id_i.value, dut.x_register_hartid_i.value = 1, xid, 0
        dut.x_register_rs0_i.value, dut.x_register_rs1_i.value, dut.x_register_rs_valid_i.value = 0x000, 0, 0b11
        dut.x_commit_valid_i.value = 0
        await FallingEdge(dut.clk_i)
        dut.x_issue_valid_i.value = dut.x_register_valid_i.value = 0
        dut.x_commit_valid_i.value, dut.x_commit_id_i.value, dut.x_commit_kill_i.value = 1, (xid - 1) % 16, 0
        await FallingEdge(dut.clk_i)
        dut.x_commit_valid_i.value, dut.x_commit_id_i.value, dut.x_commit_kill_i.value = 1, (xid + 1) % 16, 1
        await FallingEdge(dut.clk_i)
        dut.x_commit_valid_i.value, dut.x_commit_id_i.value, dut.x_commit_kill_i.value = 1, (xid + 2) % 16, 0
        await FallingEdge(dut.clk_i)
        dut.x_commit_valid_i.value = 0
        dut.x_result_ready_i.value = 1
        for _ in range(10):
            await ReadOnly()
            ok, rdata = val(dut.x_result_valid_o), val(dut.x_result_data_o)
            await FallingEdge(dut.clk_i)
            if ok:
                assert rdata == 0x474D_0001
                break
        else:
            raise TimeoutError("no batched-commit CV-X-IF result")
        dut.x_result_ready_i.value = 0


async def check_burst_special(tb, dut, params):
    p = Params(**params, mem_latency=2, wr_resp_latency=2)
    a1, b1 = operands({"m": 1, "n": 16, "k": 8, "a": "s8", "b": "s8", "seed": 101})
    a2, b2 = operands({"m": 1, "n": 16, "k": 8, "a": "s8", "b": "s8", "seed": 202})
    mem1, prog1, layout1 = build_gemm(a1, b1, p)
    mem2, _, _ = build_gemm(a2, b2, p)
    await tb.run(mem1, prog1, 2, wr_resp_latency=2)
    assert np.array_equal(read_c(mem1, layout1), reference(a1, b1))
    mem1[:layout1["c_base"]] = mem2[:layout1["c_base"]]
    await tb.run(mem1, prog1, 2, wr_resp_latency=2)
    assert np.array_equal(read_c(mem1, layout1), reference(a2, b2)), "stale burst line after START"

    padded = prog1 + bytes(tb.prog_bytes - len(prog1))
    for i in range(0, len(padded), 4):
        await tb.reg_write(REG_PROG + i, int.from_bytes(padded[i:i + 4], "little"))
    dut.m_arready_i.value = 0
    await tb.start_cmd()
    for _ in range(20):
        if val(dut.m_arvalid_o):
            break
        await FallingEdge(dut.clk_i)
    assert val(dut.m_arvalid_o), "expected AR valid before ABORT"
    ar_beats = val(dut.m_arlen_o) + 1
    dut.m_rid_i.value = val(dut.m_arid_o)                  # the orphan burst's ID
    await tb.reg_write(REG_CTRL, 2)
    dut.m_arready_i.value = 1
    await FallingEdge(dut.clk_i)
    st = await tb.reg_read(REG_STATUS)
    assert (st & 0x1) == 0 and (st & 0x10) != 0, f"expected BUSY=0, PENDING=1 after ABORT, got {st:#x}"
    for b in range(ar_beats):
        dut.m_rvalid_i.value = 1
        dut.m_rdata_i.value = 0xDEADBEEF
        dut.m_rresp_i.value = 2
        dut.m_rlast_i.value = int(b == ar_beats - 1)
        await FallingEdge(dut.clk_i)
    dut.m_rvalid_i.value = 0
    dut.m_rresp_i.value = 0
    dut.m_rlast_i.value = 1
    st = await tb.reg_read(REG_STATUS)
    assert (st & 0x10) == 0, f"expected PENDING=0 after orphan drain, got {st:#x}"
    assert (st & 0x8) == 0, f"orphan SLVERR must not set BUS_ERR, got {st:#x}"


@cocotb.test()
async def gemm_cases(dut):
    params = dict(json.loads(os.environ["GML_PARAMS"]))
    perf_off = params.pop("perf_off", False)
    check_prot = params.pop("check_prot", False)
    cases = json.loads(os.environ["GML_CASES"])
    host = os.environ.get("GML_HOST", "native")
    case_filter = os.environ.get("GML_CASE")
    burst = host in ("axi_burst", "axi_ids", "axi_narrow", "axi_user", "obi", "obi_sram")
    tb = {"axil": GmlTbAxil, "apb": GmlTbApb, "obi": GmlTbObi, "obi_sram": GmlTbObi,
          "axi": GmlTbAxi, "axi_burst": GmlTbAxi, "axi_ids": GmlTbAxi,
          "axi_narrow": GmlTbAxi, "axi_addr64": GmlTbAxi, "axi_user": GmlTbAxi,
          "xif": GmlTbXif, "xif_sync": GmlTbXif, "rocc": GmlTbRocc}.get(
        host, GmlTb
    )(dut, params["tile"], params.get("prog_bytes", 64), params.get("k_depth", 1))
    tb.reorder = host in ("axi_ids", "axi_user")
    tb.aw_lag = json.loads(os.environ.get("GML_RTL_PARAMS", "{}")).get("WR_BURST_BEATS", 1) > 1
    if host == "xif_sync":
        tb.sync_mode = True
    if host == "obi_sram":
        tb.wr_rvalid = False
    await tb.start()
    if not case_filter:
        await check_host_contract(tb, dut, params, host, perf_off, check_prot)
        if host in ("axi_burst", "axi_ids"):
            await check_burst_special(tb, dut, params)
    failures = []
    for case in cases:
        stall = case.get("stall", 0.0)
        p = Params(**params, mem_latency=case["lat"], gnt_stall=stall, gnt_seed=case["seed"],
                   **({"out_bytes": 1} if ("shift" in case or case.get("epi") or case.get("chain")) else {}),
                   **({"out_shift": case["shift"]} if "shift" in case else {}),
                   **({"chain_c": True} if case.get("chain") else {}),
                   **({"walk_cols": case["walk"]} if "walk" in case else {}),
                   **({"b_int4": True} if case["b"] in ("s4", "u4") else {}),
                   **({"wr_resp_latency": case["wr_lat"]} if "wr_lat" in case else {}))
        a, b = operands(case)
        mem0, prog, layout, mem_model, s, ev = model_run(a, b, p, case)
        mem = mem0.copy()
        name = f"{case['m']}x{case['n']}x{case['k']} {case['a']}/{case['b']} lat={case['lat']} seed={case['seed']}"
        for key in ("prog", "fuzz", "misalign", "prog_poke", "shift", "epi", "chain", "c_init", "layer", "walk", "dist", "bus_err", "rresp_err"):
            if key in case:
                name += f" {key}={case[key]}"
        if case.get("stall"):
            name += f" stall={case['stall']}"
        if "wr_lat" in case:
            name += f" wr_lat={case['wr_lat']}"
        if case_filter and case_filter not in name:
            continue
        try:
            rec = await tb.run(mem, prog, case["lat"], max_cycles=(8 if burst else 2) * s.cycles + 400,
                               stall=stall, seed=case["seed"],
                               wr_resp_latency=p.wr_resp_latency if p.wr_ack else None,
                               **({"bus_err": case["bus_err"]} if "bus_err" in case else {}),
                               **({"rresp_err": case["rresp_err"]} if "rresp_err" in case else {}),
                               **({"prog_poke": True} if case.get("prog_poke") else {}))
        except TimeoutError:
            failures.append(f"{name}: hang (model finishes in {s.cycles} cycles)")
            dut._log.error("%s: hang (model %d cycles)", name, s.cycles)
            await tb.reg_write(0x008, 2)                       # ABORT, continue with the next case
            for _ in range(4):
                await tb.reg_write(0xFFC, 0, 0)
            continue
        errs = []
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
                and not np.array_equal(read_c(mem, layout), want):
            errs.append("C differs from numpy")
        if "layer" in case and not np.array_equal(read_c(mem, layout), layer_gemm(case)[1]):
            errs.append("C differs from TFLite")
        if not np.array_equal(mem, mem_model):
            errs.append("final memory differs from model")
        if burst:
            b0 = layout["b_base"]
            c0 = layout["c_base"]
            e0 = layout.get("epi_base")
            checks = (("reads A", [a for _, a in rec.reads if a < b0], [a for _, a in ev["rd"] if a < b0]),
                      ("reads B", [a for _, a in rec.reads if b0 <= a < c0],
                       [a for _, a in ev["rd"] if b0 <= a < c0]),
                      ("reads C", [a for _, a in rec.reads if a >= c0 and (e0 is None or a < e0)],
                       [a for _, a in ev["rd"] if a >= c0 and (e0 is None or a < e0)]),
                      ("writes", [w[1:] for w in rec.writes], [w[1:] for w in ev["wr"]]),
                      ("mac starts", [m for _, m in rec.mac_starts], [m for _, m in ev["start"]]))
        else:
            checks = (("reads", rec.reads, ev["rd"]), ("writes", rec.writes, ev["wr"]),
                      ("mac starts", rec.mac_starts, ev["start"]))
        for label, xs, ys in checks:
            d = first_diff(xs, ys)
            if d:
                errs.append(f"{label} {d}")
        if perf_off:
            expect = {k_: 0 for k_ in rec.perf}
        else:
            expect = {"instret": s.instructions, "beats": s.beats, "reads": s.read_vectors,
                      "writes": s.write_vectors, "cycles": rec.cycles if burst else s.cycles}
        got = dict(rec.perf)
        if not burst and rec.cycles != s.cycles:
            errs.append(f"busy cycles rtl {rec.cycles} vs model {s.cycles}")
        for k_, v in expect.items():
            if got[k_] != v:
                errs.append(f"perf {k_} rtl {got[k_]} vs model {v}")
        got_err = (rec.status >> 8) & 0xF if rec.status & 0x4 else 0
        if got_err != s.error:
            errs.append(f"error code rtl {got_err} vs model {s.error} (STATUS {rec.status:#x})")
        want_bus_err = ("bus_err" in case) or ("rresp_err" in case)
        if bool(rec.status & 0x8) != want_bus_err:
            errs.append(f"STATUS.BUS_ERR {bool(rec.status & 0x8)}, expected {want_bus_err}")
        if errs:
            failures.append(f"{name}: " + "; ".join(errs))
            dut._log.error("%s: %s", name, "; ".join(errs))
        else:
            dut._log.info("%s: ok, %d cycles", name, rec.cycles)
    assert not failures, f"{len(failures)}/{len(cases)} cases failed:\n" + "\n".join(failures[:20])
