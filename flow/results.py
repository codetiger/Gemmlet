# SPDX-FileCopyrightText: 2026 Harishankar Narayanan
# SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
"""Physical design results: record finished runs, and write flow/results.md from the records.

    python3 flow/results.py collect sky130hd t8_cpa    # record a finished native run + its power
    python3 flow/results.py                            # rewrite flow/results.md from flow/records/

A full flow run takes from half an hour to hours, too long for CI. So each finished run is
condensed into a small JSON record in flow/records/<platform>/<config>.json, which is committed,
and flow/results.md is generated from the records alone (CI checks that it is up to date).

`collect` reads the native run in build/orfs_native/<platform>/<config>/ (flow/ppa.py) and the
power results of every workload (flow/power.py). It refuses a run whose RTL is older than the
working tree's rtl/, whose rtl/ has uncommitted changes, whose config.mk differs from the
reference settings, or that is missing any `ppa`-tagged workload, unless --force (say why in the
commit). Metric definitions follow the ones in flow/README.md.
"""
import hashlib
import json
import math
import platform as host_platform
import re
import shutil
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
RECORDS = ROOT / "flow" / "records"
# Records of retired designs, kept with the record of the configuration they were compared against at
# the same RTL commit (flow/records/retired/<platform>/): shown in their own table, not the platform's.
RETIRED = RECORDS / "retired"
GEMMINI_RECORDS = ROOT / "bench" / "chipyard" / "gemmini" / "records"
RVV_RECORDS = ROOT / "bench" / "rvv" / "records"
RESULTS = ROOT / "flow" / "results.md"
LOCK_FILE = ROOT / "flow" / "LAYOUT_LOCK.json"

# Canonical 4-shape PPA suite (`ppa` tag in bench/workloads/gemm.csv) shared by every configuration.
# Additional operand/mode rows (*_relu, *_w4, *_epi, *_real) are shown individually and excluded from
# cross-configuration geometric means so EPI_LANES=0 and EPI_LANES>0 builds stay directly comparable.
SUITE_WORKLOADS = ("gemm64", "resnet8_conv32", "mbv1_pw8_16", "fcae_fc640_128")

# Area of the PDK's smallest 2-input NAND (LEF SIZE), the gate equivalent for kGE.
NAND2_UM2 = {
    "sky130hd": ("sky130_fd_sc_hd__nand2_1", 1.38 * 2.72),
    "asap7": ("NAND2xp33_ASAP7_75t_R", 0.216 * 0.27),
}

# Operand SRAM for the engine + SRAM line (flow/README.md, "Energy"): a macro from the ORFS platform, one per
# 128-bit slice of the W-byte port, with a read-write port (C writes) and a read port (A/B reads),
# like gml_top's separate ports. Only sky130hd has a characterized open macro (OpenRAM); ASAP7 has
# fakeram, whose generator calls its values not realistic, so ASAP7 gets no SRAM line.
SRAM_MACROS = {
    "sky130hd": ("sky130ram", "sky130_sram_1rw1r_128x256_8", "sky130_sram_1rw1r_128x256_8_TT_1p8V_25C.lib"),
}

# ORFS cell classes, grouped for the area table.
AREA_GROUPS = {
    "sequential": ["sequential_cell"],
    "logic": ["multi_input_combinational_cell", "inverter"],
    "clock tree": ["clock_buffer", "clock_inverter"],
    "timing buffers": ["timing_repair_buffer"],
    "other": ["tap_cell", "antenna_cell", "buffer", "tie_cell"],
}


def sh(*cmd):
    return subprocess.run(cmd, capture_output=True, text=True, check=True).stdout.strip()


def tool_versions(run_dir: Path | None = None, base: str | None = None):
    from ppa import ORFS_HOME
    openroad = None
    yosys = None
    if run_dir is not None and base is not None:
        ylog = run_dir / "logs" / base / "1_2_yosys.log"
        if ylog.exists():
            ym = re.search(r"Yosys (\S+) \(git sha1 (\w+)", ylog.read_text(errors="ignore"))
            if ym:
                yosys = f"{ym.group(1)} {ym.group(2)}"
        rlog = run_dir / "logs" / base / "6_report.log"
        if rlog.exists():
            om = re.search(r"OpenROAD (\S+)", rlog.read_text(errors="ignore"))
            if om:
                openroad = om.group(1)
    tools = ORFS_HOME / "tools" / "install"
    if not openroad:
        openroad = sh(str(tools / "OpenROAD" / "bin" / "openroad"), "-version")
    if not yosys:
        ym = re.search(r"Yosys (\S+) \(git sha1 (\w+)", sh(str(tools / "yosys" / "bin" / "yosys"), "-V"))
        yosys = f"{ym.group(1)} {ym.group(2)}"
    return openroad, yosys


def sim_versions():
    verilator = sh(shutil.which("verilator") or "verilator", "--version").splitlines()[0]
    import cocotb
    return verilator, cocotb.__version__


def host():
    if sys.platform == "darwin":
        return f"macOS {host_platform.mac_ver()[0]} {host_platform.machine()}"
    return f"{host_platform.system()} {host_platform.release()} {host_platform.machine()}"


def power_groups(rpt: str):
    """Total power (W) per OpenSTA group (Sequential, Combinational, Clock, ...)."""
    out = {}
    for line in rpt.splitlines():
        cols = line.split()
        if len(cols) >= 5 and cols[0] in ("Sequential", "Combinational", "Clock", "Macro", "Pad"):
            out[cols[0].lower()] = float(cols[4])
    return out


def sram_macro(platform):
    """Area, energy per access and leakage of the platform's SRAM macro, from its liberty file.

    OpenRAM's liberty gives one internal energy per clock edge, the same whether the macro reads,
    writes or is deselected. An access is charged one rise and one fall of its clock (the SRAM
    clock is assumed gated while the port is idle), and leakage runs for the whole window.
    """
    if platform not in SRAM_MACROS:
        return None
    from ppa import ORFS_HOME
    pdir, cell, lib = SRAM_MACROS[platform]
    text = (ORFS_HOME / "flow" / "platforms" / pdir / cell / lib).read_text()
    assert '"1V"' in text and "capacitive_load_unit(1, pF)" in text, "expected pJ energy units"
    word = int(re.search(r"word_width\s*:\s*(\d+)", text).group(1))
    words = 2 ** int(re.search(r"address_width\s*:\s*(\d+)", text).group(1))
    clk = text[text.index("pin(clk1)"):]                       # the read-only port's clock
    rise = float(re.search(r"rise_power\(scalar\)\{\s*values\(\"([^\"]+)\"", clk).group(1))
    fall = float(re.search(r"fall_power\(scalar\)\{\s*values\(\"([^\"]+)\"", clk).group(1))
    return dict(cell=cell, source=f"OpenRAM liberty ({lib})", word_bits=word, kbytes=word * words / 8 / 1024,
                area_um2=float(re.search(r"area\s*:\s*([\d.]+)", text).group(1)),
                access_pj=rise + fall,
                leakage_w=float(re.search(r"(?m)^\s*cell_leakage_power\s*:\s*([\d.eE+-]+)", text).group(1)) * 1e-3)


def sram_traffic(config, params, wl_spec):
    """Read and write transactions of one workload, from the cycle model (the activity run checks
    the RTL's transactions against it)."""
    import numpy as np
    sys.path.insert(0, str(ROOT / "model"))
    from activity import HOSTS, TOPS, model_params
    from gemmlet.core import Params, run_gemm
    m, n, k = wl_spec["m"], wl_spec["n"], wl_spec["k"]
    mp = model_params(params, config)
    case_extra = HOSTS.get(TOPS.get(config, "gml_top"), ("native", {}, {}))[2]
    w = dict(wl_spec, **case_extra)
    has_epi = bool(w.get("epi"))
    p = Params(
        **mp,
        mem_latency=w.get("lat", 2),
        **({"out_bytes": 1, "out_shift": w["shift"]} if "shift" in w else {}),
        **({"out_bytes": 1} if has_epi else {}),
        **({"walk_cols": w["walk"]} if "walk" in w else {}),
        **({"b_int4": True} if w.get("b") in ("s4", "u4") else {}),
        **({"wr_resp_latency": w["wr_lat"]} if "wr_lat" in w else {}),
    )
    epi_arg = (
        dict(
            bias=np.zeros(n, np.int32),
            m0=np.full(n, 1 << 30, np.int32),
            shift=np.zeros(n, np.int32),
            zp=0,
            act_min=-128,
            act_max=127,
            rounding="single" if w.get("round1") else "double",
        )
        if has_epi
        else None
    )
    _, st = run_gemm(np.zeros((m, k), np.int8), np.zeros((k, n), np.int8), p, epi=epi_arg)
    return st.read_vectors, st.write_vectors


def cts_repair(log: Path) -> dict | None:
    """The post-CTS repair_timing outcome (4_1_cts.log): cells resized and buffers inserted for
    setup, endpoints still below SETUP_SLACK_MARGIN at the end and the worst of them, and hold
    buffers. violators > 0 means the repair did not converge: it then keeps resizing every endpoint
    below the margin, so energy comparisons with such a run need care."""
    if not log.exists():
        return None
    t = log.read_text(errors="replace")
    i = t.find("Iter   | Removed")
    row = re.search(r"^\s+final \|\s*\d+\s*\|\s*(\d+)\s*\|\s*(\d+)\s*\|(?:[^|\n]*\|){5}\s*(\d+)\s*\|\s*(\S+)",
                    t[i:], re.M) if i >= 0 else None
    if not row:
        return None
    hold = re.search(r"Inserted (\d+) hold buffers", t)
    return dict(resized=int(row.group(1)), inserted=int(row.group(2)), violators=int(row.group(3)),
                worst=row.group(4).replace("\\", ""), hold_buffers=int(hold.group(1)) if hold else 0)


def collect(platform, config, force=False):
    sys.path.insert(0, str(ROOT / "flow"))
    from ppa import CONFIGS, ORFS_COMMIT, PLATFORMS, config_mk, reference_period, reference_util, work_dir
    from activity import WORKLOADS, applies

    run = ROOT / work_dir(platform, config, native=True)
    base = f"{platform}/gml_{config}/base"
    report = run / "logs" / base / "6_report.json"
    if not report.exists():
        sys.exit(f"[results] {report.relative_to(ROOT)} missing: run flow/ppa.py run {platform} {config}")
    m = json.loads(report.read_text())
    route = json.loads((run / "logs" / base / "5_2_route.json").read_text())

    synth = run / "logs" / base / "1_2_yosys.log"          # end of synthesis (results may be pruned)
    rtl = [ROOT / f for f in (ROOT / "rtl" / "files.f").read_text().split()]
    problems = []
    if max(f.stat().st_mtime for f in rtl) > synth.stat().st_mtime:
        problems.append("rtl/ changed after this run's synthesis")
    if sh("git", "-C", str(ROOT), "status", "--porcelain", "--", "rtl"):
        problems.append("rtl/ has uncommitted changes")

    mk = (run / "config.mk").read_text()
    norm_mk = re.sub(r"\S+(?=/(?:rtl|flow)/)", str(ROOT), mk)
    exp_mk = config_mk(platform, config, reference_period(platform, config),
                       util=reference_util(platform, config), native=True)
    if norm_mk != exp_mk:
        problems.append("config.mk differs from reference settings")

    period = float(re.search(r"GML_CLK_PERIOD\s*=\s*(\S+)", mk).group(1))
    util = int(re.search(r"CORE_UTILIZATION\s*=\s*(\S+)", mk).group(1))
    unit_ps = 1000 if PLATFORMS[platform]["unit"] == "ns" else 1
    cls = lambda c: m.get(f"finish__design__instance__area__class:{c}", 0.0)    # noqa: E731
    area_split = {g: round(sum(cls(c) for c in cs), 3) for g, cs in AREA_GROUPS.items()}
    power = {}
    missing_wl = []
    for wl, w in WORKLOADS.items():
        if not applies(config, wl):                 # epilogue workloads: epilogue builds only
            continue
        f = run / "power" / f"{wl}.json"
        if not f.exists():
            print(f"[results] {platform} {config}: no power for {wl} (flow/power.py {platform} {config} {wl})")
            missing_wl.append(wl)
            continue
        p = json.loads(f.read_text())
        power[wl] = dict(shape=[w["m"], w["n"], w["k"]], cycles=p["cycles"], useful_macs=p["useful_macs"],
                         utilization=p["utilization"], power_w=p["power_w"],
                         power_groups_w=power_groups(f.with_suffix(".rpt").read_text()), energy_j=p["energy_j"],
                         pj_per_mac=p["pj_per_mac"], tops_per_w=p["tops_per_w"])
        if "power_blocks_w" in p:                     # flow/blocks.py split; absent in older records
            power[wl]["power_blocks_w"] = p["power_blocks_w"]
    if missing_wl:
        problems.append(f"missing power workloads: {', '.join(missing_wl)}")
    if problems and not force:
        sys.exit(f"[results] {platform} {config}: " + "; ".join(problems) + " (rerun, or --force)")

    sram = sram_macro(platform)
    if sram:
        w_bits = 2 * CONFIGS[config]["T"] * CONFIGS[config].get("K_DEPTH", 1) * 8
        # whole macros: a port narrower than the macro word (T = 4: 64 bits against 128) still
        # takes one macro and pays a full-word access, so its SRAM energy is an upper bound
        assert w_bits % sram["word_bits"] == 0 or w_bits < sram["word_bits"]
        sram["macros_per_port_word"] = -(-w_bits // sram["word_bits"])
        for wl, p in power.items():
            reads, writes = sram_traffic(config, CONFIGS[config], WORKLOADS[wl])
            time_s = p["cycles"] * period * unit_ps * 1e-12
            e = ((reads + writes) * sram["access_pj"] * 1e-12 + sram["leakage_w"] * time_s) * sram["macros_per_port_word"]
            p["sram"] = dict(reads=reads, writes=writes, energy_j=e)
    # layout signature (flow/tcl/logo.tcl): its decaps are physical cells, but a platform whose decaps
    # are not filler class (sky130hd) counts them in the cell area and count; keep them out
    logo_f = run / "results" / base / "gml_logo.json"
    logo = json.loads(logo_f.read_text()) if logo_f.exists() else None
    logo_area = logo["logic_area_um2"] if logo else 0.0
    logo_cells = logo.get("logic_cells", 0) if logo else 0
    macro_area = round(m.get("finish__design__instance__area__macros", 0.0), 3)
    macro_cells = m.get("finish__design__instance__count__macros", 0)
    openroad, yosys = tool_versions(run, base)
    verilator_ver, cocotb_ver = sim_versions()
    rec = dict(
        flow="native", orfs_commit=ORFS_COMMIT, openroad=openroad, yosys=yosys,
        verilator=verilator_ver, cocotb=cocotb_ver, host=host(),
        rtl_commit=sh("git", "-C", str(ROOT), "log", "-1", "--format=%h", "--", "rtl"),
        repo_head=sh("git", "-C", str(ROOT), "rev-parse", "--short=7", "HEAD"),
        # collect's own outputs (other records, results.md) do not make the checkout dirty
        repo_dirty=bool(sh("git", "-C", str(ROOT), "status", "--porcelain", "--", ".",
                           ":!flow/records", ":!flow/results.md", ":!bench/chipyard/gemmini/records",
                           ":!bench/rvv/records")),
        config_mk_sha256=hashlib.sha256(re.sub(r"\S+(?=/(?:rtl|flow)/)", ".", mk).encode()).hexdigest(),
        jobs=PLATFORMS[platform]["jobs"],
        platform=platform, config=config, params=CONFIGS[config],
        clock_period_ps=period * unit_ps, core_utilization_pct=util,
        cell_area_um2=round(m["finish__design__instance__area__stdcell"] + macro_area - logo_area, 3),
        area_split_um2=area_split,
        **({"macro_area_um2": macro_area, "macros": macro_cells} if macro_area > 0 else {}),
        core_area_um2=m["finish__design__core__area"],
        placement_density=m["finish__design__instance__utilization"],
        cells=m["finish__design__instance__count__stdcell"] - logo_cells,  # without fill or logo cells
        flops=m.get("finish__design__instance__count__class:sequential_cell", 0),
        nand2_cell=NAND2_UM2[platform][0], nand2_um2=NAND2_UM2[platform][1],
        setup_ws_ps=m["finish__timing__setup__ws"] * unit_ps,
        setup_tns_ps=m["finish__timing__setup__tns"] * unit_ps,
        hold_ws_ps=m["finish__timing__hold__ws"] * unit_ps,
        # Fmax over every setup check (I/O and clock-gating checks too): 1 / (period - worst slack).
        # ORFS's own fmax is register-to-register only and can exceed what the clock closes at.
        fmax_hz=round(1e12 / (period * unit_ps - m["finish__timing__setup__ws"] * unit_ps), 1),
        # core_clock's own figure: the bare finish__timing__fmax is the last clock reported (the virtual
        # I/O clock vclk), which is not a register-to-register Fmax
        fmax_reg2reg_hz=m.get("finish__timing__fmax__clock:core_clock", m["finish__timing__fmax"]),
        drc_errors=route["detailedroute__route__drc_errors"],
        cts_repair=cts_repair(run / "logs" / base / "4_1_cts.log"),
        power=power,
        sram=sram,
    )
    if logo:
        rec["logo"] = logo
    if missing_wl:
        rec["missing_workloads"] = missing_wl
    dst = RECORDS / platform / f"{config}.json"
    dst.parent.mkdir(parents=True, exist_ok=True)
    dst.write_text(json.dumps(rec, indent=2) + "\n")
    print(f"[results] wrote {dst.relative_to(ROOT)}" + (f" (forced: {'; '.join(problems)})" if problems else ""))


# ---------------------------------------------------------------------------------------------
# flow/results.md


def num(x, digits=0):
    return f"{x:,.{digits}f}"


def area_str(um2):
    return f"{um2 / 1e6:.3f} mm²" if um2 >= 1e5 else f"{num(um2)} µm²"


def geomean(xs):
    return math.exp(sum(math.log(x) for x in xs) / len(xs))


def suite(power):
    """The workloads that enter geometric means: the four canonical `ppa` shapes (uniform int8 -> int32).
    Specialized operand/mode rows (*_relu, *_w4, *_epi, *_real) are shown on their own rows."""
    if any(wl in SUITE_WORKLOADS for wl in power):
        return {wl: p for wl, p in power.items() if wl in SUITE_WORKLOADS}
    return {wl: p for wl, p in power.items() if not wl.endswith("_relu")}


def derived(r):
    t = r["params"]["T"]
    d = r["params"].get("K_DEPTH", 1)
    macs = t * t * d
    kge = r["cell_area_um2"] / r["nand2_um2"] / 1e3
    peak_tops = 2 * macs * r["fmax_hz"] / 1e12
    return dict(macs=macs, kge=kge, macs_per_kge=macs / kge, tops_mm2=peak_tops / (r["cell_area_um2"] / 1e6))


def platform_section(platform, recs, row_fill_pct=None, retired=()):
    first = recs[0]
    out = [f"## {platform}", ""]
    clocks = sorted({r["clock_period_ps"] for r in recs})
    utils = sorted({r["core_utilization_pct"] for r in recs})
    clk = (f"Target clock {num(1e6 / clocks[0])} MHz ({clocks[0]:g} ps)" if len(clocks) == 1 else
           "Target clock per config (column *Clock*; a config that cannot close the platform's clock is "
           "run at one it closes)")
    util_hdr = (f"core utilization {utils[0]}%" if len(utils) == 1 else
                "core utilization per config (column *Util*)")
    fill_note = (f" Reference `t8_cpa` layout physical row fill: {row_fill_pct:.1f}% (active standard cells plus "
                 "physical decap/filler/tap cells)." if row_fill_pct is not None else "")
    out.append(f"{clk}, "
               f"{util_hdr}, typical corner of the platform. "
               f"Gate equivalent: `{first['nand2_cell']}` ({first['nand2_um2']:.4g} µm²)." + fill_note)
    mixed = len(clocks) > 1
    mixed_u = len(utils) > 1
    extra_cols = ("Clock | " if mixed else "") + ("Util | " if mixed_u else "")
    extra_seps = (" --- |" if mixed else "") + (" --- |" if mixed_u else "")
    out += ["", "### Area and timing", "",
            "| Config | Parameters | " + extra_cols + "Core area | Cell area | Density | kGE | Flops | Flops per MAC "
            "| MACs/cycle per kGE | Fmax (post-route) | Worst setup slack | Peak TOPS/mm² at Fmax | DRC |",
            "| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |" + extra_seps]
    for r in recs:
        d = derived(r)
        params = ", ".join(f"{k}={v}" for k, v in r["params"].items())
        clock = f"{num(1e6 / r['clock_period_ps'])} MHz | " if mixed else ""
        util_col = f"{r['core_utilization_pct']}% | " if mixed_u else ""
        dens = f"{r['placement_density'] * 100:.1f}%"
        out.append(f"| {r['config']} | {params} | {clock}{util_col}{area_str(r['core_area_um2'])} "
                   f"| {area_str(r['cell_area_um2'])} | {dens} | {num(d['kge'], 1)} "
                   f"| {num(r['flops'])} | {num(r['flops'] / d['macs'])} | {d['macs_per_kge']:.3f} "
                   f"| {num(r['fmax_hz'] / 1e6, 1)} MHz | {num(r['setup_ws_ps'])} ps "
                   f"| {d['tops_mm2']:.3f} | {r['drc_errors']} |")
    has_macro = any(r.get("macro_area_um2", 0) > 0 for r in recs)
    macro_hdr = " | sram macro" if has_macro else ""
    macro_sep = " --- |" if has_macro else ""
    out += ["", "### Cell area by class", "",
            "| Config | " + " | ".join(AREA_GROUPS) + macro_hdr + " |",
            "| --- |" + " --- |" * len(AREA_GROUPS) + macro_sep]
    for r in recs:
        a = r["area_split_um2"]
        m_col = f" | {r.get('macro_area_um2', 0.0) / r['cell_area_um2'] * 100:.1f}%" if has_macro else ""
        out.append(f"| {r['config']} | " + " | ".join(
            f"{a[g] / r['cell_area_um2'] * 100:.1f}%" for g in AREA_GROUPS) + m_col + " |")

    at = f"at {num(1e6 / clocks[0])} MHz" if len(clocks) == 1 else "at each config's target clock"
    out += ["", f"### Energy, engine only, {at}", "",
            "| Config | Workload | M×N×K | Utilization (simulated window) | Power | Clock tree | Registers "
            "| Logic | pJ/MAC | TOPS/W |",
            "| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |"]
    for r in recs:
        for wl, p in r["power"].items():
            out.append(f"| {r['config']} | {wl} | {'×'.join(map(str, p['shape']))} "
                       f"| {p['utilization'] * 100:.1f}% | {p['power_w']['total'] * 1e3:.2f} mW "
                       + "".join(f"| {p['power_groups_w'][g] / p['power_w']['total'] * 100:.1f}% "
                                 for g in ("clock", "sequential", "combinational"))
                       + f"| {p['pj_per_mac']:.3f} | {p['tops_per_w']:.3f} |")
        if len(suite(r["power"])) > 1:
            pj = geomean([p["pj_per_mac"] for p in suite(r["power"]).values()])
            tw = geomean([p["tops_per_w"] for p in suite(r["power"]).values()])
            out.append(f"| {r['config']} | geometric mean | | | | | | | {pj:.3f} | {tw:.3f} |")

    sr = [r for r in recs if r.get("sram") and any("sram" in p for p in r["power"].values())]
    if sr:
        m = sr[0]["sram"]
        out += ["", f"### Energy, engine + operand SRAM, {at}", "",
                f"SRAM: `{m['cell']}` ({m['word_bits']}-bit word, {m['kbytes']:g} KB, one read-write and one read "
                f"port), {m['macros_per_port_word']} per port word, {area_str(m['area_um2'] * m['macros_per_port_word'])} "
                f"of macro area, not included in the cell area above. Energy per access "
                f"{m['access_pj']:.1f} pJ, from the {m['source']}: OpenRAM gives the same energy for every clock "
                f"edge whether the macro reads, writes or is idle, so each access is charged one clock cycle "
                f"(SRAM clock gated when idle) plus leakage. Access counts are the workload's read and write "
                f"transactions. Capacity does not fit the workloads; this is the energy of the port's traffic.", "",
                "| Config | Workload | SRAM reads | SRAM writes | SRAM pJ/MAC | Engine pJ/MAC | Engine + SRAM pJ/MAC | TOPS/W |",
                "| --- | --- | --- | --- | --- | --- | --- | --- |"]
        for r in sr:
            tot = []
            for wl, p in r["power"].items():
                if "sram" not in p:
                    continue
                s_pj = p["sram"]["energy_j"] / p["useful_macs"] * 1e12
                t_pj = p["pj_per_mac"] + s_pj
                if wl in suite(r["power"]):
                    tot.append(t_pj)
                out.append(f"| {r['config']} | {wl} | {num(p['sram']['reads'])} | {num(p['sram']['writes'])} "
                           f"| {s_pj:.3f} | {p['pj_per_mac']:.3f} | {t_pj:.3f} | {2 / t_pj:.3f} |")
            if len(tot) > 1:
                g = geomean(tot)
                out.append(f"| {r['config']} | geometric mean | | | | | {g:.3f} | {2 / g:.3f} |")

    gated = [(c, k) for c in recs for k in recs
             if c["config"].endswith("_nocg") and k["config"] == c["config"][:-5]]
    if gated:
        cols = [wl for wl in gated[0][1]["power"] if any(wl in c["power"] and wl in k["power"] for c, k in gated)]
        out += ["", "### Clock gating: gated against ungated (CLK_GATE = 0)", "",
                "| Config | Cell area | Flops | Fmax | " + " | ".join(
                    f"Power, {wl}" for wl in cols) + " | Energy per MAC (geometric mean) |",
                "| --- | --- | --- | --- |" + " --- |" * (len(cols) + 1)]
        rel = lambda a, b: f"{(a / b - 1) * 100:+.1f}%"                              # noqa: E731
        pj = lambda r: geomean([p["pj_per_mac"] for p in suite(r["power"]).values()])      # noqa: E731
        for c, k in gated:
            out.append(f"| {k['config']} | {rel(k['cell_area_um2'], c['cell_area_um2'])} "
                       f"| {rel(k['flops'], c['flops'])} | {rel(k['fmax_hz'], c['fmax_hz'])} | "
                       + " | ".join(rel(k["power"][wl]["power_w"]["total"], c["power"][wl]["power_w"]["total"])
                                    if wl in c["power"] and wl in k["power"] else "–" for wl in cols)
                       + f" | {rel(pj(k), pj(c)) if c['power'] and k['power'] else '–'} |")

    pairs = [(c, k) for c in retired for k in retired
             if c["config"].endswith("_csa") and k["config"] == c["config"][:-4] + "_cpa"
             and k["rtl_commit"] == c["rtl_commit"]]
    if pairs:
        commits = ", ".join(sorted({f"`{c['rtl_commit']}`" for c, _ in pairs}))
        out += ["", "### Accumulator form: plain adder (cpa) against carry-save (csa)", "",
                f"The carry-save form is retired; both columns were placed and routed at RTL {commits} "
                "(`flow/records/retired/`).", "",
                "| T | Cell area | Flops | Fmax | Energy per MAC (geometric mean) |",
                "| --- | --- | --- | --- | --- |"]
        for c, k in pairs:
            pj = lambda r: geomean([p["pj_per_mac"] for p in suite(r["power"]).values()])    # noqa: E731
            rel = lambda a, b: f"{(a / b - 1) * 100:+.1f}%"                          # noqa: E731
            out.append(f"| {c['params']['T']} | {rel(k['cell_area_um2'], c['cell_area_um2'])} "
                       f"| {rel(k['flops'], c['flops'])} | {rel(k['fmax_hz'], c['fmax_hz'])} "
                       f"| {rel(pj(k), pj(c)) if c['power'] and k['power'] else '–'} |")
    return out + [""]


def gemmini_section(gm_recs, gml_recs, rvv_recs=None):
    """Same-flow comparison tables (engine-only, and engine + OpenRAM SRAM) from bench/chipyard/gemmini/records/
    and bench/rvv/records/."""
    rvv_by_plat = {r["platform"]: r for r in (rvv_recs or [])}
    title = ("## Same-flow baseline comparison: Gemmlet vs. Gemmini (8×8) and Vicuna RVV 1.0"
             if rvv_by_plat else "## Same-flow baseline comparison: Gemmlet vs. Gemmini (8×8)")
    rvv_intro = (
        " Vicuna (`vicuna_engine`, `Zve32x` RVV 1.0 coprocessor at `VLEN = 256`, `VMEM_W = 128` — the same "
        "128-bit memory port width as Gemmlet `T = 8`, 1 KiB VRF in flip-flops, 16 `17×17` multiplier blocks; "
        "`bench/rvv/`) runs the `64×64×64` int8 → int32 GEMM (`vle8.v` + `8× vwmul.vx` + `8× vwadd.wv`)."
        if rvv_by_plat else ""
    )
    out = [title, "",
           "All designs synthesize, place, and route with the same OpenROAD-flow-scripts commit, PDK, "
           "floorplan settings, seeds, and NAND2 gate equivalent (`bench/chipyard/gemmini/`, `bench/rvv/`). "
           "Gemmlet (`T = 8`) and Gemmini (`leanConfig`) have 64 int8 MACs/cycle peak (8×8). Gemmini keeps its "
           "16 KB scratchpad and 8 KB int32 accumulator in external black-box SRAM banks (`engine.py`) and "
           "outputs scaled int8 C; Gemmlet keeps its 8×8 int32 accumulator in flip-flops inside the engine and "
           "runs the 64×64×64 GEMM both as raw int32 (`t8_cpa`) and with its TFLite per-channel int8 epilogue "
           "(`gemm64_epi`, `EPI_LANES = 2`: `t8_epi2` native ports, `t8_axi` with AXI4-Lite + AXI4 bus "
           "adapters)." + rvv_intro, "",
           "Layout noise: on sky130hd the energy per MAC of one configuration moves by up to about ±5% between "
           "layouts of near-identical netlists (the clock tree alone by ~3 mW with its skew, and synthesis can map "
           "unchanged logic differently after an unrelated edit), so sky130hd differences below ~5% are not "
           "design differences. asap7 layouts vary less and are the reference for RTL-level energy comparisons.",
           ""]
    plats = list(dict.fromkeys([gm["platform"] for gm in gm_recs] + list(rvv_by_plat)))
    gm_by_plat = {gm["platform"]: gm for gm in gm_recs}
    for plat in plats:
        gm = gm_by_plat.get(plat)
        rv = rvv_by_plat.get(plat)
        peers = [r for r in gml_recs if r["platform"] == plat and r["config"] in ("t8_cpa", "t8_epi2", "t8_axi")]
        order = {"t8_cpa": 0, "t8_epi2": 1, "t8_axi": 2}
        peers.sort(key=lambda r: order.get(r["config"], 9))
        out += [f"### {plat} — Engine only (64×64×64 GEMM)", "",
                "| Design | Boundary & storage inside engine | Clock | Fmax (post-route) | Worst setup slack "
                "| Cell area | kGE | Flops | 64³ cycles (util) | Engine power | Engine pJ/MAC | DRC |",
                "| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |"]
        for r in peers:
            d = derived(r)
            wl_key = "gemm64_epi" if "gemm64_epi" in r["power"] else "gemm64"
            p = r["power"][wl_key]
            bdesc = {
                "t8_cpa": "`gml_top` (native ports, int32 C; 8×8 int32 acc in flops)",
                "t8_epi2": "`gml_top` (native ports, int8 epilogue; 8×8 int32 acc in flops)",
                "t8_axi": "`gml_top_axi` (AXI4-Lite + AXI4 bus; int8 epilogue; 8×8 int32 acc in flops)",
            }.get(r["config"], r["config"])
            out.append(
                f"| Gemmlet `{r['config']}` | {bdesc} | {num(1e6 / r['clock_period_ps'])} MHz "
                f"| {num(r['fmax_hz'] / 1e6, 1)} MHz | {num(r['setup_ws_ps'])} ps "
                f"| {area_str(r['cell_area_um2'])} | {num(d['kge'], 1)} | {num(r['flops'])} "
                f"| {num(p['cycles'])} ({p['utilization'] * 100:.1f}%) "
                f"| {p['power_w']['total'] * 1e3:.2f} mW | {p['pj_per_mac']:.3f} | {r['drc_errors']} |"
            )
        if gm:
            gm_kge = gm["cell_area_um2"] / gm["nand2_um2"] / 1e3
            gp = gm["power"]["gemm64"]
            out.append(
                f"| Gemmini `{gm['config']}` | `Gemmini` (RoCC + TileLink DMA, int8 scale; 24 KB spad+acc in SRAM) "
                f"| {num(1e6 / gm['clock_period_ps'], 1)} MHz | {num(gm['fmax_hz'] / 1e6, 1)} MHz "
                f"| {num(gm['setup_ws_ps'])} ps | {area_str(gm['cell_area_um2'])} | {num(gm_kge, 1)} "
                f"| {num(gm['flops'])} | {num(gp['gemm_cycles'])} ({gp['utilization_gemm'] * 100:.1f}%) "
                f"| {gp['power_w']['total'] * 1e3:.2f} mW | {gp['pj_per_mac']:.3f} | {gm['drc_errors']} |"
            )
        if rv:
            rv_kge = rv["cell_area_um2"] / rv["nand2_um2"] / 1e3
            rp = rv["power"]["gemm64"]
            out.append(
                f"| Vicuna `{rv['config']}` | `vicuna_engine` (CV-X-IF + 128-bit VLSU, int32 C; 1 KB VRF in flops) "
                f"| {num(1e6 / rv['clock_period_ps'], 1)} MHz | {num(rv['fmax_hz'] / 1e6, 1)} MHz "
                f"| {num(rv['setup_ws_ps'])} ps | {area_str(rv['cell_area_um2'])} | {num(rv_kge, 1)} "
                f"| {num(rv['flops'])} | {num(rp['gemm_cycles'])} ({rp['utilization_gemm'] * 100:.1f}%) "
                f"| {rp['power_w']['total'] * 1e3:.2f} mW | {rp['pj_per_mac']:.3f} | {rv['drc_errors']} |"
            )
        ms = (gm.get("sram") if gm else None) or (rv.get("sram") if rv else None)
        if ms and ((gm and "sram" in gm["power"]["gemm64"]) or (rv and rv["power"]["gemm64"].get("sram"))):
            out += ["", f"### {plat} — Engine + SRAM (`{ms['cell']}`, {ms['access_pj']:.1f} pJ/access)", "",
                    "| Design | SRAM macros (macro area) | Macro accesses (64³) | SRAM pJ/MAC "
                    "| Engine pJ/MAC | Engine + SRAM pJ/MAC | TOPS/W |",
                    "| --- | --- | --- | --- | --- | --- | --- |"]
            for r in peers:
                wl_key = "gemm64_epi" if "gemm64_epi" in r["power"] else "gemm64"
                p = r["power"][wl_key]
                if not r.get("sram") or "sram" not in p:
                    continue
                rs = r["sram"]
                n_mac = rs["macros_per_port_word"]
                m_acc = (p["sram"]["reads"] + p["sram"]["writes"]) * n_mac
                s_pj = p["sram"]["energy_j"] / p["useful_macs"] * 1e12
                t_pj = p["pj_per_mac"] + s_pj
                out.append(
                    f"| Gemmlet `{r['config']}` ({wl_key}) | {n_mac} operand port slice ({area_str(rs['area_um2'] * n_mac)}) "
                    f"| {num(m_acc)} | {s_pj:.3f} | {p['pj_per_mac']:.3f} | {t_pj:.3f} | {2 / t_pj:.3f} |"
                )
            if gm and "sram" in gm["power"]["gemm64"]:
                gp = gm["power"]["gemm64"]
                gs = gp["sram"]
                gt_pj = gp["pj_per_mac"] + gs["pj_per_mac"]
                out.append(
                    f"| Gemmini `{gm['config']}` | {gs['macros']} spad + acc ({area_str(ms['area_um2'] * gs['macros'])}) "
                    f"| {num(gs['macro_accesses'])} | {gs['pj_per_mac']:.3f} | {gp['pj_per_mac']:.3f} "
                    f"| {gt_pj:.3f} | {2 / gt_pj:.3f} |"
                )
            if rv and rv["power"]["gemm64"].get("sram"):
                rp = rv["power"]["gemm64"]
                rvs = rp["sram"]
                rt_pj = rp["pj_per_mac"] + rvs["pj_per_mac"]
                out.append(
                    f"| Vicuna `{rv['config']}` | {rvs['macros']} operand port slice ({area_str(ms['area_um2'] * rvs['macros'])}) "
                    f"| {num(rvs['macro_accesses'])} | {rvs['pj_per_mac']:.3f} | {rp['pj_per_mac']:.3f} "
                    f"| {rt_pj:.3f} | {2 / rt_pj:.3f} |"
                )
        out.append("")
    return out


def write_results():
    recs = [json.loads(f.read_text()) for f in sorted(RECORDS.glob("*/*.json"))]
    retired = [json.loads(f.read_text()) for f in sorted(RETIRED.glob("*/*.json"))]
    gm_recs = [json.loads(f.read_text()) for f in sorted(GEMMINI_RECORDS.glob("*.json"))] if GEMMINI_RECORDS.exists() else []
    rvv_recs = [json.loads(f.read_text()) for f in sorted(RVV_RECORDS.glob("*.json"))] if RVV_RECORDS.exists() else []
    order = {"sky130hd": 0, "asap7": 1}
    recs.sort(key=lambda r: (order.get(r["platform"], 9), r["params"]["T"], r["config"]))
    lock_plats = {}
    if LOCK_FILE.exists():
        lock_plats = json.loads(LOCK_FILE.read_text()).get("platforms", {})
    out = ["# Physical design results", "",
           "Generated by `flow/results.py` from the run records in `flow/records/`. Do not edit by hand.", "",
           "Post-route results of `gml_top` from OpenROAD-flow-scripts (`flow/ppa.py`), with power from "
           "simulated switching activity of each workload (`flow/power.py`). How each number is produced: "
           "`flow/README.md`.", "",
           "- **Engine only** unless a table says otherwise. The operand SRAM is outside `gml_top`; where an "
           "open macro with characterized power exists (sky130hd), a separate table adds its access energy.",
           "- **Core area and density**: Core area is the floorplan core bounding box; Cell area is the placed "
           "standard-cell area (logic, flops, clock tree, buffers, taps) without fill; Density is post-route "
           "standard-cell placement density (Cell area ÷ Core area). Adding physical decap/filler/tap cells "
           "brings row fill to 100.0%. kGE = cell area ÷ the PDK's NAND2 area.",
           "- **Fmax** is from post-route STA at the target clock: 1 ÷ (period − worst setup slack), over every "
           "setup check, clock-gating and I/O checks included (the records keep ORFS's register-to-register "
           "figure as `fmax_reg2reg_hz`). Peak TOPS/mm² = 2 × T² × Fmax ÷ cell area. Energy is measured at "
           "the target clock, including where post-route timing misses it by a few percent (negative slack).",
           "- **Workloads** (`ppa` tag in `bench/workloads/gemm.csv`) run in Verilator against the cycle model; "
           "operands are uniform random int8, more switching than real data. Energy and utilization cover the "
           "whole simulated window: the run plus about 100 cycles of reset, program load, the register-port "
           "checks the RTL regression makes first, and the counter reads (2.4% of the T = 8 `gemm64` window, "
           "about 8% of the T = 16 one). Energy is charged to the useful MACs (M × N × K), so the window can "
           "only overstate energy per MAC. `*_relu` workloads repeat a shape with synthetic inference-like "
           "operands (post-ReLU uint8 activations, about half zeros, and Gaussian int8 weights; not data from "
           "a real network) and are left out of the geometric means; the port-bound GEMV `fcae_fc640_128` "
           "(1×128×640) is in them.",
           "- **RTL**: each record names the RTL commit it was placed and routed at (table below).", ""]
    prov = sorted({(r["flow"], r["orfs_commit"], r["openroad"], r["yosys"], r["host"]) for r in recs})
    out += ["| Flow | ORFS | OpenROAD | Yosys | Host | Runs (RTL commit) |", "| --- | --- | --- | --- | --- | --- |"]
    for p in prov:
        runs = ", ".join(f"{r['platform']} {r['config']} ({r['rtl_commit']})" for r in recs
                         if (r["flow"], r["orfs_commit"], r["openroad"], r["yosys"], r["host"]) == p)
        out.append("| " + " | ".join(p) + f" | {runs} |")
    out.append("")
    for plat in dict.fromkeys(r["platform"] for r in recs):
        fill_pct = lock_plats.get(plat, {}).get("core_row_fill_pct")
        out += platform_section(plat, [r for r in recs if r["platform"] == plat], row_fill_pct=fill_pct,
                                retired=[r for r in retired if r["platform"] == plat])
    if gm_recs or rvv_recs:
        out += gemmini_section(gm_recs, recs, rvv_recs)
    RESULTS.write_text("\n".join(out).rstrip() + "\n")
    print(f"[results] wrote {RESULTS.relative_to(ROOT)} ({len(recs)} runs)")


def main():
    args = sys.argv[1:]
    if not args:
        write_results()
        return 0
    force = "--force" in args
    args = [a for a in args if a != "--force"]
    if len(args) == 3 and args[0] == "collect":
        collect(args[1], args[2], force)
        write_results()
        return 0
    print(__doc__)
    return 2


if __name__ == "__main__":
    sys.exit(main())
