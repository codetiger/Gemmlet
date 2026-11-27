# SPDX-FileCopyrightText: 2026 Harishankar Narayanan
# SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
"""The Tang Nano 20K board design (fpga/tangnano20k/rtl/gmlb_board.sv) in Verilator, driven over
a bit-level UART model by the same protocol code as the board (fpga/tangnano20k/host/gml_board.py), so a
board failure is a hardware or tool problem, not a logic one.

    python3 fpga/tangnano20k/sim/sim_board.py                # info, a memory test, then a few GEMM cases
    python3 fpga/tangnano20k/sim/sim_board.py t4_epi         # plus that regression configuration's board cases
    python3 fpga/tangnano20k/sim/sim_board.py axi t4         # the AXI board (gmlb_axi_board) with an SDRAM model

The UART runs at clock / 8 here (the board: 27 MHz / 115,200), the only difference from the
board build (the other parameters are board.py's). Builds go to build/fpga/sim_board/ (or
sim_board_axi/: the AXI designs run against fpga/tangnano20k/sim/gmlb_sdram_model.sv, which stops the
simulation on any SDRAM command or timing the part does not allow).
"""
import json
import os
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "fpga" / "tangnano20k" / "host"))
DIV = 8


def build_and_run(configs):
    from cocotb_tools.runner import get_runner
    sys.path.insert(0, str(ROOT / "fpga" / "tangnano20k"))
    from board import AXI_CORE, AXI_SRC, BOARD_SRC, CORE, DESIGNS
    design = configs.pop(0) if configs and configs[0] in ("axi", "axi_burst") else "board"
    if design == "board":
        srcs, top, out = CORE + BOARD_SRC, "gmlb_board", ROOT / "build" / "fpga" / "sim_board"
    else:
        srcs, top = AXI_CORE + AXI_SRC + ["fpga/tangnano20k/sim/gmlb_sdram_model.sv"], "gmlb_axi_sim"
        out = ROOT / "build" / "fpga" / f"sim_board_{design}"
    r = get_runner("verilator")
    r.build(sources=[ROOT / f for f in srcs], hdl_toplevel=top, build_dir=out,
            parameters=dict(DESIGNS[design][3], CLK_HZ=27_000_000, BAUD=27_000_000 // DIV),
            build_args=["-Wno-fatal", "-Wno-lint", "-Wno-style", "--x-assign", "fast", "--x-initial", "fast",
                        "-O3"])
    res = r.test(hdl_toplevel=top, test_module="sim_board", test_dir=Path(__file__).parent,
                 build_dir=out, results_xml=str(out / "results.xml"), extra_env={"GMLB_CONFIGS": json.dumps(configs),
                                           "PYTHONPATH": os.pathsep.join(sys.path)})
    from cocotb_tools.runner import get_results
    num, failed = get_results(res)
    return 1 if (num == 0 or failed) else 0


try:
    import cocotb
    from cocotb.clock import Clock
    from cocotb.triggers import ClockCycles, FallingEdge, RisingEdge
except ImportError:                                  # imported outside a simulator
    cocotb = None

if cocotb is not None and os.environ.get("GMLB_CONFIGS") is not None:
    import gml_board as tb

    async def uart_send(dut, data: bytes):
        for byte in data:
            for bit in [0] + [(byte >> i) & 1 for i in range(8)] + [1]:
                dut.uart_rx_i.value = bit
                await ClockCycles(dut.clk_i, DIV)

    async def uart_recv(dut, n: int, out: list):
        for _ in range(n):
            while int(dut.uart_tx_o.value) == 1:
                await RisingEdge(dut.clk_i)
            await ClockCycles(dut.clk_i, DIV // 2)            # middle of the start bit
            v = 0
            for i in range(8):
                await ClockCycles(dut.clk_i, DIV)
                v |= int(dut.uart_tx_o.value) << i
            await ClockCycles(dut.clk_i, DIV)                 # stop bit
            out.append(v)

    async def drive(dut, gen):
        try:
            req, n = next(gen)
            while True:
                got = []
                rx = cocotb.start_soon(uart_recv(dut, 4 + n, got))
                await uart_send(dut, req)
                await rx
                r = bytes(got)
                assert r[0] == 0x5A and r[1] == req[1] and r[2] == n and tb.crc8(r[1:-1]) == r[-1], \
                    f"bad reply {r.hex()} to {req.hex()}"
                req, n = gen.send(r[3:-1])
        except StopIteration as stop:
            return stop.value

    @cocotb.test()
    async def board(dut):
        from test_rtl import CONFIGS, case
        Clock(dut.clk_i, 37, unit="ns").start()
        dut.uart_rx_i.value = 1
        dut.key_i.value = 1
        await ClockCycles(dut.clk_i, 40)
        hw = await drive(dut, tb.info())
        dut._log.info("info %s", hw)
        var = hw["version"] >= 2                             # the AXI board: SDRAM, variable timing
        assert hw["id"] == 0x474D_0001 and hw["T"] == 4 and hw["b_int4"] and hw["perf"], hw
        assert (hw["wr_ack"] and not hw["epi"]) if var else (hw["epi"] and not hw["wr_ack"]), hw
        # a corrupted frame is rejected (EE, code 1) and changes nothing
        bad = bytearray(tb.frame(0x02, (0x008).to_bytes(2, "little") + (1).to_bytes(4, "little")))
        bad[-1] ^= 0xFF
        got = []
        rx = cocotb.start_soon(uart_recv(dut, 5, got))
        await uart_send(dut, bytes(bad))
        await rx
        assert got[:4] == [0x5A, 0xEE, 1, 1], got
        st = await drive(dut, tb.rd_reg(tb.REG_STATUS))
        assert st & 0x3 == 0, f"STATUS {st:#x} after a rejected START"
        badb = await drive(dut, tb.memtest(2048))
        assert badb == 0, f"memtest: {badb} bad bytes"
        if hw["mem_kib"] > 64:
            # Verify 64 KiB boundary crossing and all 4 BSRAM banks (0..64K, 64..80K, 80..88K, 88..92K)
            for probe_addr in (0xFFE8, 0x13FE0, 0x15FE0, 0x16FC0):
                pat = bytes(((probe_addr + j * 13) & 0xFF) for j in range(64))
                await drive(dut, tb.wr_mem(probe_addr, pat))
                got_pat = await drive(dut, tb.rd_mem(probe_addr, 64))
                assert got_pat == pat, f"high-bank mem mismatch at {probe_addr:#x}"
        base = tb.model_params(hw)
        shadow, fails = {}, []
        cases = [("smoke", case(4, 4, 4, lat=2)), ("smoke", case(9, 7, 12, "u8", "s8", lat=2)),
                 ("smoke", dict(case(9, 9, 9, lat=2), epi=True)),
                 ("smoke", dict(case(8, 8, 8, lat=2), c_init=True)),
                 ("smoke", case(8, 8, 16, "s8", "s4", lat=2))]
        for cfg in json.loads(os.environ["GMLB_CONFIGS"]):
            if cfg.startswith("e2e:"):
                net_name = cfg.split(":", 1)[1]
                ok, msg, _ = await drive(dut, tb.run_network(net_name, 0, base, hw["mem_kib"] * 1024, shadow, variable=var))
                (dut._log.info if ok else dut._log.error)("%s e2e %s: %s", "ok" if ok else "FAIL", net_name, msg)
                if not ok:
                    fails.append(f"e2e:{net_name}")
            elif cfg.startswith("soak:"):
                cnt = int(cfg.split(":", 1)[1])
                cases += tb.make_soak_cases(cnt, 10_000, load_c=bool(hw.get("load_c", 1)), epi=bool(hw["epi"]))
            else:
                cases += [(cfg, c) for c in CONFIGS[cfg][2] if tb.board_case(c, var)]
        for cfg, c in cases:
            if c.get("epi") and not hw["epi"]:
                continue
            if c.get("c_init") and not hw.get("load_c", 1):
                continue
            ok, msg = await drive(dut, tb.run_case(c, base, hw["mem_kib"] * 1024, shadow, variable=var))
            name = f"{cfg}: {tb.case_name(c)}"
            if ok is None:
                dut._log.info("skip %s: %s", name, msg)
                continue
            (dut._log.info if ok else dut._log.error)("%s %s: %s", "ok" if ok else "FAIL", name, msg)
            if not ok:
                fails.append(name)
        assert not fails, f"{len(fails)} cases failed: {fails[:10]}"


if __name__ == "__main__":
    sys.exit(build_and_run(sys.argv[1:]))
