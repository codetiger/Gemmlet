# SPDX-FileCopyrightText: 2026 Harishankar Narayanan
# SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
"""Run gml_top through OpenROAD-flow-scripts (ORFS).

    python3 flow/ppa.py run sky130hd t8_csa              # full flow, RTL to routed layout
    python3 flow/ppa.py run sky130hd t8_csa --to synth   # stop after a stage
    python3 flow/ppa.py run asap7 t8_cpa --period 900    # override the clock period
    python3 flow/ppa.py --docker run sky130hd t8_csa     # the pinned Docker image instead
    python3 flow/ppa.py sweep asap7 t8_cpa 950 900 850   # one run per period, then a closure table
    python3 flow/ppa.py sweep-util asap7 t8_cpa 60 65 70 # sweep floorplan utilization (%)
    python3 flow/ppa.py list                             # platforms and configurations

The reference flow is a native ORFS build at ORFS_COMMIT in ORFS_HOME (see flow/README.md);
its runs work in build/orfs_native/<platform>/<config>/ (config.mk, logs, reports, results)
and stop before the GDS, which PPA does not need. --docker runs the same commit's image
(ORFS_IMAGE, amd64) in build/orfs_docker/...: close to the native results, not bit-identical.
"""
import argparse
import os
import shutil
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
ORFS_IMAGE = "openroad/orfs:26Q4-272-gd0e5b3c13"
ORFS_COMMIT = "d0e5b3c13"               # the image's ORFS commit; a native checkout must match
ORFS_HOME = Path(os.environ.get("ORFS_HOME", "~/Development/OpenROAD-flow-scripts")).expanduser()
# The OpenROAD binaries a native run may use (SHA-256 of tools/install/OpenROAD/bin/openroad).
# Both are OpenROAD f131605 at ORFS_COMMIT on macOS arm64 and give byte-identical layouts
# (sky130hd t8_cpa, 2026-11-24: every metric and the final DEF, netlist and SPEF equal); the
# second links mimalloc as the allocator (a local edit of tools/OpenROAD's Bazel files) and is ~4%
# faster. With it installed the OpenROAD submodule shows as modified, which check_native accepts.
OPENROAD_BINARIES = {
    "1137da10f53e62ee304aca972f96c835e3ccb2b86a8a2939055189593c718469": "f131605 (ORFS build)",
    "057291437256181b88cefe3d8b9c7a7adeb597d1939a4814d26b4961d8b522aa": "f131605 + mimalloc 3.7.0",
}
DOCKER_WORK = "/work"                   # ROOT is mounted here inside the container

# name: gml_top parameters. CLK_GATE defaults to 1 (clock gates on, gml_cg). The reference
# configurations size the queues for the reference SRAMs (1-cycle read, model mem_latency 2):
# FIFO depth 4 and MAC queue depth 3 lose no cycle up to an SRAM latency of 3 in the cycle
# model; the RTL defaults (8 and 4) hide up to 8 cycles.
Q = dict(FIFO_DEPTH=4, MACQ_DEPTH=3)
CONFIGS = {
    "t8_csa":      dict(T=8, ACC_FORM=0, **Q),
    "t8_cpa":      dict(T=8, ACC_FORM=1, **Q),
    "t8_cpa_nocg": dict(T=8, ACC_FORM=1, CLK_GATE=0, **Q),
    "t8_shared":   dict(T=8, ACC_FORM=1, SHARED_PORT=1, **Q),
    # A panel buffer (spec 10.9, gml_sram_1rw): area and energy across 0.5-4 KiB
    "t8_panel512": dict(T=8, ACC_FORM=1, PANEL_BYTES=512, **Q),
    "t8_panel1k":  dict(T=8, ACC_FORM=1, PANEL_BYTES=1024, **Q),
    "t8_panel2k":  dict(T=8, ACC_FORM=1, PANEL_BYTES=2048, **Q),
    "t8_panel4k":  dict(T=8, ACC_FORM=1, PANEL_BYTES=4096, **Q),
    # k-depth D = 2 (spec 7.3, 128 MACs/cycle on a 256-bit W = 32 B port at T = 8)
    "t8_d2":       dict(T=8, ACC_FORM=1, K_DEPTH=2, **Q),
    # one MAC stage (no product register): fewer flops, a longer path (sky130 at 100 MHz)
    "t8_mac1":     dict(T=8, ACC_FORM=1, MAC_PIPE=1, **Q),
    # three MAC stages (registered operand select + product register): > 1 GHz ASAP7 target
    "t8_mac3":     dict(T=8, ACC_FORM=1, MAC_PIPE=3, **Q),
    # ultra-compact single-bank RV32 TCM MCU profiles (BANKS = 1, shared port, minimal queues, no epilogue)
    "t8_mcu":      dict(T=8, BANKS=1, ACC_FORM=1, FIFO_DEPTH=2, MACQ_DEPTH=2, SHARED_PORT=1, PERF=0, ROOT_CG=1),
    "t8_mcu_mac1": dict(T=8, BANKS=1, ACC_FORM=1, MAC_PIPE=1, FIFO_DEPTH=2, MACQ_DEPTH=2, SHARED_PORT=1, PERF=0, ROOT_CG=1),
    "t4_mcu":      dict(T=4, BANKS=1, ACC_FORM=1, FIFO_DEPTH=2, MACQ_DEPTH=2, SHARED_PORT=1, PERF=0, ROOT_CG=1),
    "t8_epi2":     dict(T=8, ACC_FORM=1, EPI_LANES=2, **Q),    # inference profile (T/4 lanes)
    "t8_epi4":     dict(T=8, ACC_FORM=1, EPI_LANES=4, **Q),    # maximum-speed epilogue (T/2)
    "t16_csa":     dict(T=16, ACC_FORM=0, **Q),
    "t16_cpa":     dict(T=16, ACC_FORM=1, **Q),
    "t32_csa":     dict(T=32, ACC_FORM=0, **Q),
    "t32_cpa":     dict(T=32, ACC_FORM=1, **Q),
    # gml_top with its AXI4-Lite register slave and AXI4 master (rtl/adapters/gml_top_axi.sv): the
    # bus-to-bus boundary of the Gemmini comparison (bench/chipyard/gemmini), whose engine includes
    # its DMA and bus interface
    "t8_axi":      dict(T=8, ACC_FORM=1, EPI_LANES=2, **Q),   # vs Gemmini (it scales outputs): with the epilogue
}

# Top module of a configuration other than gml_top. An adapter top has other ports than gml_top's,
# so it gets ORFS's default pin placement (as the Gemmini harness does) instead of tcl/io_constraints.tcl.
TOPS = {"t8_axi": "gml_top_axi"}

# Reference runs whose clock or floorplan utilization differs from the platform's. A config
# that cannot close the platform clock is recorded at one it closes, so its energy is measured
# at a clock it really runs at (found with `ppa.py sweep`).
PERIOD_OVERRIDE = {
    ("asap7", "t16_cpa"):     1350,
    ("asap7", "t8_mcu_mac1"): 1400,       # v0.3 netlist: S -6.2 ps at 1,350 ps (b1 flag -> acc[31]); S -6.0 ps at 1,400 ps with margin 45
    ("asap7", "t8_axi"):      1100,       # v0.3 netlist, margin 90: repair reached only +35 ps, finish S -32.7 ps at 1,050 ps
    ("asap7", "t8_csa"):      1200,       # v0.3 netlist: S -50.1 / -48.5 / -35.7 ps at 1,050 / 1,100 / 1,200 ps with margin 45
    ("asap7", "t8_epi2"):     1100,       # v0.3 netlist: S -12.0 ps at 1,050 ps
    ("asap7", "t8_epi4"):     1050,
    ("asap7", "t8_mac3"):     950,
    ("asap7", "t8_panel1k"):  1050,       # v0.3 netlist, margin 90: GRT WNS -37.9 ps, finish S -19.9 ps at 1,000 ps (pcf_q -> acc)
    # MAC_PIPE = 1: MODE -> 9x9 multiply -> accumulate in one cycle misses 10 ns by 1.79 ns and
    # 11.5 ns by 0.94 ns; 12.5 ns (80 MHz) closes (S +9 ps, H +265 ps, DRC 0)
    ("sky130hd", "t8_mcu_mac1"): 12.5,
    # 30% util (the 33% reference overflows global route): the larger die adds wire to the array paths.
    # t8_axi: S -815 ps at 10 ns, +565 ps / H +180 ps at 11 ns; t8_csa: S -537 ps at 11 ns, +451 ps /
    # H +63 ps at 12 ns (with HOLD_SLACK_MARGIN 0.4); DRC 0 in both
    ("sky130hd", "t8_axi"):      11,
    ("sky130hd", "t8_csa"):      12,
    # MAC_PIPE = 1 at T = 8: S -2.75 ns at 10 ns
    ("sky130hd", "t8_mac1"):     13,
}
# sky130hd at the platform's 33%: the widest T = 8 builds overflow global route (t8_csa, t8_epi2,
# t8_epi4, t8_axi). At 30% they route; t8_epi2 closes at 10 ns (S +403 ps, H +133 ps, DRC 0).
UTIL_OVERRIDE = {
    ("sky130hd", "t8_csa"):  30,
    ("sky130hd", "t8_epi2"): 30,
    # t8_epi4 at 30%: detailed route detours nets by up to 1.5 mm past global route's estimate in hot
    # spots (573 max-slew violations, S -3,744 ps on one 0.36 pF net); 28% relieves congestion
    ("sky130hd", "t8_epi4"): 28,
    ("sky130hd", "t8_axi"):  30,
}
# Extra ORFS variables for one reference run, on top of the platform's `extra`. t8_axi, t8_epi4 and
# t8_d2, the widest/most congested T = 8 builds, lose 0.36-0.53 ns of setup slack in detailed route
# (sky130hd, after global route), more than the platform's 0.5 ns repair margin covers, so their
# repair aims higher; on asap7, dense v0.3 T = 8 builds lose 30-35 ps in detailed route, and t8_mac3
# targets 950 ps (1,053 MHz) with 35 ps setup margin.
EXTRA_OVERRIDE = {
    ("sky130hd", "t8_axi"):      {"SETUP_SLACK_MARGIN": 1.4},
    ("sky130hd", "t8_epi4"):     {"SETUP_SLACK_MARGIN": 1.4, "HOLD_SLACK_MARGIN": 0.4},  # rd_rdata_i -> acc (OP_LOAD_C) H -3.5 ps at 28%, as t8_csa
    ("sky130hd", "t8_d2"):       {"SETUP_SLACK_MARGIN": 1.4},
    ("sky130hd", "t8_mac1"):     {"SETUP_SLACK_MARGIN": 1.4},
    # 30%, 11 ns: input-port hold (rd_rdata_i -> QA, 2.2 ns input delay against a ~2.5 ns clock
    # insertion delay on the 1.85 mm die) ends at H -270 ps after detailed route; repair aims higher.
    ("sky130hd", "t8_csa"):      {"HOLD_SLACK_MARGIN": 0.4},
    # The OpenRAM macro LEF (ORFS platforms/sky130ram) overlaps 516 of its vdd/gnd met3 pin squares,
    # so the final IR-drop analysis reports VDD shorted to gnd inside the macro and stops the flow.
    # The analysis is skipped for this build only; power-grid integrity to the macro is unverified.
    ("sky130hd", "t8_panel1k"):  {"PWR_NETS_VOLTAGES": "", "GND_NETS_VOLTAGES": ""},
    ("asap7", "t8_cpa"):         {"SETUP_SLACK_MARGIN": 45},
    ("asap7", "t8_shared"):      {"SETUP_SLACK_MARGIN": 45, "HOLD_SLACK_MARGIN": 5},
    ("asap7", "t8_csa"):         {"SETUP_SLACK_MARGIN": 90, "HOLD_SLACK_MARGIN": 5},  # GRT WNS +54 ps -> finish -35.7 ps at 1,200 ps (drain act_q -> stg_data_q, weak INVx1/HAxp5 left unsized)
    ("asap7", "t8_cpa_nocg"):    {"SETUP_SLACK_MARGIN": 45, "HOLD_SLACK_MARGIN": 5},
    ("asap7", "t8_mcu"):         {"SETUP_SLACK_MARGIN": 45, "HOLD_SLACK_MARGIN": 5},
    ("asap7", "t8_mcu_mac1"):    {"SETUP_SLACK_MARGIN": 90, "HOLD_SLACK_MARGIN": 5},  # detailed route costs ~51 ps on b1 -> acc; 45 left S -6 ps at 1,350 and 1,400 ps
    ("asap7", "t8_d2"):          {"SETUP_SLACK_MARGIN": 90, "HOLD_SLACK_MARGIN": 5},  # margin 45: S -12.8 ps at 1,000 ps
    ("asap7", "t8_epi2"):        {"SETUP_SLACK_MARGIN": 45, "HOLD_SLACK_MARGIN": 5},
    ("asap7", "t8_epi4"):        {"SETUP_SLACK_MARGIN": 90, "HOLD_SLACK_MARGIN": 5},  # margin 45: S -16.4 ps at 1,050 ps
    ("asap7", "t8_mac3"):        {"SETUP_SLACK_MARGIN": 35},
    # v0.3 netlists lose 30-90 ps of setup in asap7 detailed route (t8_csa, t8_mcu_mac1); the
    # platform's 15 ps margin left t8_panel1k at S -27.5 ps (reg_wdata_i -> g_prog, GRT +11 ps).
    ("asap7", "t8_panel1k"):     {"SETUP_SLACK_MARGIN": 90, "HOLD_SLACK_MARGIN": 5},
    ("asap7", "t8_axi"):         {"SETUP_SLACK_MARGIN": 90, "HOLD_SLACK_MARGIN": 5},
    ("asap7", "t16_cpa"):        {"SETUP_SLACK_MARGIN": 90, "HOLD_SLACK_MARGIN": 5},
}

# name: clock period (platform time unit), floorplan utilization (%), deterministic reference
# thread count (`jobs`), Docker thread cap, extra ORFS variables. Pinning `jobs`, random seeds,
# and `SYNTH_REPEATABLE_BUILD` keeps native reference runs deterministic across invocations.
PLATFORMS = {
    # sky130hd at 33%: the v0.3 T = 8 netlist (84.6k cells) does not global-route at 40% (GRT
    # overflow 1,234 GCells) or 36% (212, single-track spots on met4); 33% routes with none.
    "sky130hd": dict(
        period=10.0,
        unit="ns",
        util=33,
        jobs=6,
        max_jobs=8,
        extra={
            "SETUP_SLACK_MARGIN": 1.2,
            "HOLD_SLACK_MARGIN": 0.1,
            "CELL_PAD_IN_SITES_GLOBAL_PLACEMENT": 1,
            "SKIP_ANTENNA_REPAIR_POST_DRT": 1,
        },
    ),
    "asap7":    dict(period=1000, unit="ps", util=70, jobs=4, max_jobs=3, extra={"SETUP_SLACK_MARGIN": 15}),
}

# Layout signature (flow/tcl/logo.tcl): the text in 5x7-pixel letters of physical-only cells, placed
# FIXED after the tap cells at the bottom centre of the core. Square pixels: one row high, this many
# sites wide. Decap cells draw the letters, filler cells the background.
LOGO_TEXT = "codetiger.in"
LOGO = {
    "sky130hd": dict(pixel_sites=6, row0=2,
                     decaps=[f"sky130_fd_sc_hd__decap_{w}" for w in (12, 8, 6, 4, 3)],
                     fillers=[f"sky130_fd_sc_hd__fill_{w}" for w in (8, 4, 2, 1)]),
    "asap7":    dict(pixel_sites=5, row0=4,
                     decaps=["DECAPx1_ASAP7_75t_R"],
                     fillers=["FILLER_ASAP7_75t_R", "FILLERxp5_ASAP7_75t_R"]),
}

STAGES = ("synth", "floorplan", "place", "cts", "route", "finish")


def base(native):
    """Path of the repository root as the flow sees it."""
    return str(ROOT) if native else DOCKER_WORK


def config_mk(platform, config, period, util=None, native=False, nick=None):
    WORK = base(native)
    p = PLATFORMS[platform]
    if isinstance(period, float) and period.is_integer():
        period = int(period)            # one spelling (10, not 10.0) for runs and results.py checks
    use_util = util if util is not None else reference_util(platform, config)
    files = [f"{WORK}/{line}" for line in (ROOT / "rtl" / "files.f").read_text().split()]
    cfg = CONFIGS[config]
    pb = cfg.get("PANEL_BYTES", 0)
    w_bytes = 2 * cfg["T"] * cfg.get("K_DEPTH", 1)
    depth = pb // w_bytes
    w_bits = w_bytes * 8
    vdefs = "-DSYNTHESIS -DOPENROAD_CLKGATE"
    sram_lines = []
    if pb > 128:
        if platform == "sky130hd":
            vdefs += " -DGML_SRAM_SKY130"
            sdir = "$(PLATFORM_DIR)/../sky130ram/sky130_sram_1rw1r_128x256_8"
            sram_lines = [
                f"export ADDITIONAL_LEFS        = {sdir}/sky130_sram_1rw1r_128x256_8.lef",
                f"export ADDITIONAL_LIBS        = {sdir}/sky130_sram_1rw1r_128x256_8_TT_1p8V_25C.lib",
                f"export PDN_TCL                = {WORK}/flow/tcl/pdn_sky130_sram.tcl",
                "export RTLMP_MIN_CHANNEL_SIZE = 80 80",
            ]
        elif platform == "asap7":
            vdefs += " -DGML_SRAM_ASAP7"
            if w_bits == 128 and depth <= 128:
                mname = "fakeram7_128x64"
            elif w_bits == 128 and depth <= 256:
                mname = "fakeram_256x128"
            elif w_bits == 256 and depth <= 64:
                mname = "fakeram7_64x256"
            else:
                mname = "fakeram7_256x256"
            sram_lines = [
                f"export ADDITIONAL_LEFS        = $(PLATFORM_DIR)/lef/{mname}.lef",
                f"export ADDITIONAL_LIBS        = $(PLATFORM_DIR)/lib/NLDM/{mname}.lib",
                "export RTLMP_MIN_CHANNEL_SIZE = 10 10",
            ]
    params = " ".join(f"{k} {v}" for k, v in cfg.items())
    lines = [
        "# Generated by flow/ppa.py. Do not edit.",
        f"export DESIGN_NAME            = {TOPS.get(config, 'gml_top')}",
        f"export DESIGN_NICKNAME        = gml_{nick or config}",
        f"export PLATFORM               = {platform}",
        f"export VERILOG_FILES          = {' '.join(files)}",
        # OPENROAD_CLKGATE maps gml_icg to the platform's clock-gating cell (rtl/common/gml_icg.sv)
        f"export VERILOG_DEFINES        = {vdefs}",
        f"export VERILOG_TOP_PARAMS     = {params}",
        *sram_lines,
        f"export SDC_FILE               = {WORK}/flow/tcl/constraint.sdc",
        *([f"export IO_CONSTRAINTS         = {WORK}/flow/tcl/io_constraints.tcl"] if config not in TOPS else []),
        "export PLACE_PINS_ARGS        = -min_distance 2 -min_distance_in_tracks",
        f"export GML_CLK_PERIOD          = {period}",
        f"export CORE_UTILIZATION       = {use_util}",
        "export PLACE_DENSITY_LB_ADDON = 0.12",
        "export SYNTH_REPEATABLE_BUILD = 1",
        "export GPL_RANDOM_SEED        = 1",
        "export OR_SEED                = 1",
    ]
    logo = LOGO[platform]
    lines += [
        f"export POST_TAPCELL_TCL       = {WORK}/flow/tcl/logo.tcl",
        f"export GML_LOGO_TEXT           = {LOGO_TEXT}",
        f"export GML_LOGO_PIXEL_SITES    = {logo['pixel_sites']}",
        f"export GML_LOGO_ROW0           = {logo['row0']}",
        f"export GML_LOGO_DECAPS         = {' '.join(logo['decaps'])}",
        f"export GML_LOGO_FILLERS        = {' '.join(logo['fillers'])}",
    ]
    if platform == "sky130hd":
        pad_tcl = f"{WORK}/flow/tcl/dpl_pad_sky130.tcl"
        lines += [
            f"export POST_DETAIL_PLACE_TCL  = {pad_tcl}",
            f"export PRE_CTS_TCL            = {pad_tcl}",
        ]
    lines += [f"export {k} = {v}" for k, v in {**p["extra"], **EXTRA_OVERRIDE.get((platform, config), {})}.items()]
    return "\n".join(lines) + "\n"


def work_dir(platform, config, native=False):
    return Path("build") / ("orfs_native" if native else "orfs_docker") / platform / config


def reference_period(platform, config):
    return PERIOD_OVERRIDE.get((platform, config), PLATFORMS[platform]["period"])


def reference_util(platform, config):
    return UTIL_OVERRIDE.get((platform, config), PLATFORMS[platform]["util"])


def sweep_name(config, period):
    """Run name of one clock-sweep point: its own work directory, never a reference run."""
    return f"{config}_p{period:g}"


def sweep_util_name(config, util):
    """Run name of one utilization-sweep point: its own work directory, never a reference run."""
    return f"{config}_u{util:g}"


def check_native():
    head = subprocess.run(["git", "-C", str(ORFS_HOME), "rev-parse", "--short=9", "HEAD"],
                          capture_output=True, text=True).stdout.strip()
    if head != ORFS_COMMIT:
        sys.exit(f"[ppa] {ORFS_HOME} is at {head or '?'}, expected ORFS {ORFS_COMMIT}")
    for tool in ("OpenROAD/bin/openroad", "yosys/bin/yosys"):
        if not (ORFS_HOME / "tools" / "install" / tool).exists():
            sys.exit(f"[ppa] {ORFS_HOME}/tools/install/{tool} missing; build it (flow/README.md)")
    import hashlib
    exe = ORFS_HOME / "tools" / "install" / "OpenROAD" / "bin" / "openroad"
    digest = hashlib.sha256(exe.read_bytes()).hexdigest()
    if digest not in OPENROAD_BINARIES:
        sys.exit(f"[ppa] {exe} (SHA-256 {digest[:16]}...) is not a known reference build (OPENROAD_BINARIES)")
    dirty = subprocess.run(["git", "-C", str(ORFS_HOME), "status", "--porcelain", "--ignore-submodules=none"],
                           capture_output=True, text=True).stdout.splitlines()
    # the approved binary is what runs, so a modified OpenROAD source tree (its build files) is fine
    dirty = [line for line in dirty if line.strip() != "M tools/OpenROAD"]
    if dirty:
        sys.exit(f"[ppa] {ORFS_HOME} has uncommitted or submodule changes:\n" + "\n".join(dirty))


def finish_targets(platform, config, native):
    """`finish` without the GDS: final netlist, DEF, SDC, SPEF and reports."""
    w = f"{base(native)}/{work_dir(platform, config, native)}"
    d = f"{platform}/gml_{config}/base"
    return f"{w}/results/{d}/6_final.v {w}/results/{d}/6_final.sdc {w}/logs/{d}/6_report.log"


def orfs_make(platform, config, target, jobs, log, env=None, native=False):
    """Run `make <target>` with ORFS for a run directory that has a config.mk."""
    rel = work_dir(platform, config, native)
    WORK = base(native)
    extra = " ".join(f"{k}={v}" for k, v in (env or {}).items())
    args = (f"DESIGN_CONFIG={WORK}/{rel}/config.mk WORK_HOME={WORK}/{rel} NUM_CORES={jobs} "
            f"{extra} {target}")
    if native:
        check_native()
        make_bin = os.environ.get("MAKE") or shutil.which("gmake") or "make"
        cmd = ["bash", "-c", f"source {ORFS_HOME}/env.sh > /dev/null && "
               f"{make_bin} -C {ORFS_HOME}/flow {args}"]
    else:
        cmd = ["docker", "run", "--rm", "--platform", "linux/amd64",
               "-v", f"{ROOT}:{WORK}", ORFS_IMAGE,
               "bash", "-c", f"source /OpenROAD-flow-scripts/env.sh > /dev/null && "
               f"make -C /OpenROAD-flow-scripts/flow {args}"]
    with open(ROOT / rel / log, "w") as f:
        return subprocess.run(cmd, stdout=f, stderr=subprocess.STDOUT).returncode


def _seed_synth_cache(platform, src_name, dst_name, native):
    """Copy synthesis outputs (which are independent of CORE_UTILIZATION) from `src_name` to
    `dst_name` with monotonic timestamps newer than config.mk so `sweep-util` starts at floorplan."""
    import time
    src_base = ROOT / work_dir(platform, src_name, native)
    dst_base = ROOT / work_dir(platform, dst_name, native)
    src_res = src_base / "results" / platform / f"gml_{src_name}" / "base"
    dst_res = dst_base / "results" / platform / f"gml_{dst_name}" / "base"
    src_log = src_base / "logs" / platform / f"gml_{src_name}" / "base"
    dst_log = dst_base / "logs" / platform / f"gml_{dst_name}" / "base"
    needed = ("1_1_yosys_canonicalize.rtlil", "1_2_yosys.v", "1_2_yosys.sdc", "1_synth.odb", "1_synth.sdc")
    if not all((src_res / f).exists() for f in needed):
        return False
    dst_res.mkdir(parents=True, exist_ok=True)
    dst_log.mkdir(parents=True, exist_ok=True)
    t0 = max(time.time(), (dst_base / "config.mk").stat().st_mtime + 1.0)
    for idx, fname in enumerate(needed):
        dst_f = dst_res / fname
        shutil.copy2(src_res / fname, dst_f)
        ts = t0 + idx * 0.05
        os.utime(dst_f, (ts, ts))
    for lf in src_log.glob("1_*"):
        dst_lf = dst_log / lf.name
        shutil.copy2(lf, dst_lf)
        os.utime(dst_lf, (t0 + 0.5, t0 + 0.5))
    return True


def run(platform, config, period, to, jobs=None, native=True, name=None, util=None, synth_from=None):
    """One flow run. `name` (default: the config) names the work directory and the ORFS design
    nickname, so sweep points never overwrite the reference run of the config."""
    name = name or config
    use_util = util if util is not None else reference_util(platform, config)
    jobs = jobs if jobs is not None else PLATFORMS[platform]["jobs"]
    rel = work_dir(platform, name, native)
    (ROOT / rel).mkdir(parents=True, exist_ok=True)
    mk = ROOT / rel / "config.mk"
    text = config_mk(platform, config, period, util=use_util, native=native, nick=name)
    if not mk.exists() or mk.read_text() != text:     # an unchanged config.mk keeps make incremental
        # ORFS tracks file times, not config.mk contents: after a parameter or clock change it
        # would reuse the old netlist, so the run's outputs go and the flow starts from synthesis.
        for d in ("results", "logs", "reports", "objects", "power"):
            shutil.rmtree(ROOT / rel / d, ignore_errors=True)
        mk.write_text(text)
    if synth_from and synth_from != name:
        dst_res = ROOT / rel / "results" / platform / f"gml_{name}" / "base" / "1_synth.odb"
        if not dst_res.exists():
            _seed_synth_cache(platform, synth_from, name, native)
    if not native:                                    # the Docker VM's memory is the limit
        jobs = min(jobs, PLATFORMS[platform]["max_jobs"])
    target = finish_targets(platform, name, native) if native and to == "finish" else to
    print(f"[ppa] {platform} {name} period={period} util={use_util}% jobs={jobs} -> {rel} ({to})", flush=True)
    rc = orfs_make(platform, name, target, jobs, "flow.log", native=native)
    print(f"[ppa] {platform} {name}: exit {rc}, log {rel}/flow.log", flush=True)
    return rc


def sweep(platform, config, periods, jobs, native=True):
    """Run the full flow at each period, then print post-route timing for each: the fastest
    period that closes (worst setup slack >= 0) is the config's Fmax by closure."""
    import json
    rows = []
    for period in periods:
        name = sweep_name(config, period)
        rc = run(platform, config, period, "finish", jobs, native, name=name)
        rpt = ROOT / work_dir(platform, name, native) / "logs" / platform / f"gml_{name}" / "base" / "6_report.json"
        if rc or not rpt.exists():
            rows.append((period, None, None))
            continue
        m = json.loads(rpt.read_text())
        unit_ps = 1000 if PLATFORMS[platform]["unit"] == "ns" else 1
        rows.append((period, m["finish__timing__setup__ws"] * unit_ps, m["finish__timing__fmax"]))
    unit = PLATFORMS[platform]["unit"]
    print(f"[ppa] sweep {platform} {config}: period ({unit}) | worst setup slack (ps) | Fmax (MHz) | closes")
    for period, ws, fmax in rows:
        if ws is None:
            print(f"  {period:g} | failed")
        else:
            print(f"  {period:g} | {ws:.0f} | {fmax / 1e6:.1f} | {'yes' if ws >= 0 else 'no'}")
    return 0 if all(ws is not None for _, ws, _ in rows) else 1


def sweep_util(platform, config, utils, period=None, jobs=None, native=True):
    """Sweep CORE_UTILIZATION (%) across `utils` in isolated `<config>_u<util>` work directories
    (reusing identical synthesis outputs from the first point) and print closure, area & DRC."""
    import json
    import re
    period = period if period is not None else reference_period(platform, config)
    unit_ps = 1000 if PLATFORMS[platform]["unit"] == "ns" else 1
    synth_donor = None
    rows = []
    for util in utils:
        name = sweep_util_name(config, util)
        rc = run(platform, config, period, "finish", jobs, native, name=name, util=util, synth_from=synth_donor)
        base_log = ROOT / work_dir(platform, name, native) / "logs" / platform / f"gml_{name}" / "base"
        base_res = ROOT / work_dir(platform, name, native) / "results" / platform / f"gml_{name}" / "base"
        if synth_donor is None and (base_res / "1_synth.odb").exists():
            synth_donor = name
        rpt = base_log / "6_report.json"
        rt_rpt = base_log / "5_2_route.json"
        if rc or not rpt.exists() or not rt_rpt.exists():
            rows.append((util, None))
            continue
        m = json.loads(rpt.read_text())
        rt = json.loads(rt_rpt.read_text())
        die_str = "?"
        def_p = base_res / "6_final.def"
        if def_p.exists():
            head = def_p.read_text(errors="ignore")[:4000]
            um = re.search(r"UNITS DISTANCE MICRONS\s+(\d+)", head)
            dm = re.search(r"DIEAREA\s+\(\s*\d+\s+\d+\s*\)\s+\(\s*(\d+)\s+(\d+)\s*\)", head)
            if um and dm:
                dbu = int(um.group(1))
                die_str = f"{int(dm.group(1))/dbu:.1f}x{int(dm.group(2))/dbu:.1f}"
        rows.append((util, dict(
            density=m["finish__design__instance__utilization"] * 100.0,
            core_um2=m["finish__design__core__area"],
            cell_um2=m["finish__design__instance__area__stdcell"],
            die=die_str,
            setup_ws=m["finish__timing__setup__ws"] * unit_ps,
            hold_ws=m["finish__timing__hold__ws"] * unit_ps,
            fmax_mhz=m["finish__timing__fmax"] / 1e6,
            wl_um=rt.get("detailedroute__route__wirelength", 0),
            drc=rt["detailedroute__route__drc_errors"],
        )))
    print(f"[ppa] sweep-util {platform} {config} (period={period} {PLATFORMS[platform]['unit']}):")
    print("  util% | post_dens% | core_um2 | die_um | setup_ws(ps) | hold_ws(ps) | Fmax(MHz) | wirelen(um) | DRC | clean")
    for util, info in rows:
        if info is None:
            print(f"  {util:5g} | FAILED")
        else:
            clean = "YES" if (info["drc"] == 0 and info["hold_ws"] >= 0) else "NO"
            print(f"  {util:5g} | {info['density']:9.1f}% | {info['core_um2']:8.0f} | {info['die']:13s} | "
                  f"{info['setup_ws']:12.1f} | {info['hold_ws']:11.1f} | {info['fmax_mhz']:9.1f} | "
                  f"{info['wl_um']:11.0f} | {info['drc']:3d} | {clean}")
    return 0 if any(info is not None and info["drc"] == 0 for _, info in rows) else 1


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--docker", action="store_true", help=f"use the Docker image {ORFS_IMAGE} "
                    f"instead of the native build in ORFS_HOME ({ORFS_HOME})")
    sub = ap.add_subparsers(dest="cmd", required=True)
    r = sub.add_parser("run")
    r.add_argument("platform", choices=PLATFORMS)
    r.add_argument("config", choices=CONFIGS)
    r.add_argument("--period", type=float, help="clock period in the platform's unit")
    r.add_argument("--util", type=int, help="override floorplan CORE_UTILIZATION (%)")
    r.add_argument("--to", choices=STAGES, default="finish")
    r.add_argument("--jobs", type=int, default=None, help="override platform's deterministic thread count")
    sw = sub.add_parser("sweep")
    sw.add_argument("platform", choices=PLATFORMS)
    sw.add_argument("config", choices=CONFIGS)
    sw.add_argument("periods", type=float, nargs="+", help="clock periods in the platform's unit")
    sw.add_argument("--jobs", type=int, default=None)
    su = sub.add_parser("sweep-util")
    su.add_argument("platform", choices=PLATFORMS)
    su.add_argument("config", choices=CONFIGS)
    su.add_argument("utils", type=int, nargs="+", help="floorplan CORE_UTILIZATION (%) values to sweep")
    su.add_argument("--period", type=float, help="clock period in the platform's unit")
    su.add_argument("--jobs", type=int, default=None)
    sub.add_parser("list")
    a = ap.parse_args()
    if a.cmd == "list":
        for k, v in PLATFORMS.items():
            print(f"{k:12s} period {v['period']} {v['unit']}, utilization {v['util']}%, jobs {v['jobs']}")
        for k, v in CONFIGS.items():
            print(f"{k:12s} {v}")
        return 0
    if a.cmd == "sweep":
        periods = [int(x) if float(x).is_integer() else x for x in a.periods]
        return sweep(a.platform, a.config, periods, a.jobs, native=not a.docker)
    if a.cmd == "sweep-util":
        period = a.period if a.period is not None else reference_period(a.platform, a.config)
        if isinstance(period, float) and period.is_integer():
            period = int(period)
        return sweep_util(a.platform, a.config, a.utils, period=period, jobs=a.jobs, native=not a.docker)
    period = a.period if a.period is not None else reference_period(a.platform, a.config)
    if isinstance(period, float) and period.is_integer():
        period = int(period)
    return run(a.platform, a.config, period, a.to, a.jobs, native=not a.docker, util=a.util)


if __name__ == "__main__":
    sys.exit(main())
