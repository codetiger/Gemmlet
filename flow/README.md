<!-- SPDX-FileCopyrightText: 2026 Harishankar Narayanan -->
<!-- SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary -->

# Physical design flow

Runs `gml_top` from RTL to a routed layout with [OpenROAD-flow-scripts](https://github.com/The-OpenROAD-Project/OpenROAD-flow-scripts) (ORFS), then measures power from simulated switching activity.

The flow is pinned to one ORFS commit (`ORFS_COMMIT` in `ppa.py`), and every result names it. The reference build is native: ORFS built from source at that commit on macOS arm64. A Docker image of the same commit (`ORFS_IMAGE`, amd64) is available with `--docker` for Linux hosts. Its numbers are close to the native ones but not bit-identical (ABC breaks ties differently with another compiler and CPU), so the two are never mixed in one table.

## Native build (once per ORFS commit)

```
brew install bazelisk bison flex tcl-tk@8 make        # make: GNU make 4 as gmake
git clone https://github.com/The-OpenROAD-Project/OpenROAD-flow-scripts.git ~/Development/OpenROAD-flow-scripts
cd ~/Development/OpenROAD-flow-scripts
git checkout <ORFS_COMMIT>
git submodule update --init --recursive --depth 1 tools/OpenROAD tools/yosys
(cd tools/OpenROAD && bazelisk run --//:platform=cli --config=release //:install)
PATH="$(brew --prefix bison)/bin:$(brew --prefix flex)/bin:$PATH" \
  cmake -B tools/yosys/build tools/yosys -DCMAKE_BUILD_TYPE=Release \
        -DYOSYS_SKIP_ABC_SUBMODULE_CHECK=ON -DCMAKE_INSTALL_PREFIX="$PWD/tools/install/yosys"
cmake --build tools/yosys/build --target install -j
```

`ppa.py` looks for the checkout in `ORFS_HOME` (default `~/Development/OpenROAD-flow-scripts`) and stops if it is not at `ORFS_COMMIT`, a tool is missing, or the installed `openroad` is not one of the builds in `OPENROAD_BINARIES` (by SHA-256): the ORFS build of OpenROAD `f131605`, and the same source built with mimalloc as the macOS allocator, which gives byte-identical layouts about 4% faster. Native runs stop before the GDS (KLayout), which the metrics do not need.

## Files

| File | Purpose |
| --- | --- |
| `ppa.py` | Configurations (`CONFIGS`), platforms with their target clocks, deterministic thread counts, and locked floorplan utilization (`PLATFORMS`), plus the ORFS driver (`run`, `sweep`, `sweep-util`). |
| `tcl/constraint.sdc` | Clock on `clk_i` (period from `ppa.py`), 20% of the period as I/O delay, `rst_ni` untimed (asynchronous, synchronized in the SoC). |
| `tcl/logo.tcl` | Layout signature (ORFS `POST_TAPCELL_TCL`): "codetiger.in" in 5×7-pixel letters of physical-only cells, placed `FIRM` (never moved by the placers) right after the tap cells at the bottom centre of the core, where the south edge carries only the register readback pins. Decap cells draw the letters and filler cells the background, around the platform's tap cells. The netlist is unchanged; the box takes about 0.2% of the core. `ppa.py` (`LOGO`) sets the pixel size and cells per platform, and `results.py collect` keeps logo cells out of the cell area and count (sky130hd counts its decaps as cells). |
| `tcl/io_constraints.tcl` | Deterministic 4-edge perimeter pin assignment (`rd_*` West, `wr_*` East, host write/ctrl North, host readback South). |
| `activity.py` | Runs one workload in Verilator through the cocotb testbench (checked against the cycle model) and dumps SAIF. |
| `results.py` | `collect` condenses a finished native run and its power results into `records/<platform>/<config>.json` (committed); without arguments it writes `results.md` from the records (including the same-flow Gemmini comparison tables when `bench/chipyard/gemmini/records/` is populated). CI checks that `results.md` matches them. |
| `batch.py` | Resumable single-commit batch runner (`status`, `run`) across the reference `sky130hd` and `asap7` configurations and all applicable `activity.py` workloads. |
| `LAYOUT_LOCK.json`, `check_lock.py`, `release_layout.py` | Versioned SHA-256 lock over platform utilization, `records/`, `results.md`, and 1:1 3D UI layouts (`ui/data/chip_*.js`: generated and not in git, checked when present). Only an explicit `release_layout.py --version vX.Y.Z` bump can change locked silicon artifacts, or `--relock` at the same version while that version is unpublished (no git tag of its name). |
| `power.py`, `tcl/power.tcl` | Flattens the SAIF to the routed netlist's names, scales it to the flow clock, writes a register activity table, and reads both into OpenSTA with the routed parasitics. Reports power and energy per MAC, and power per functional block. |
| `blocks.py`, `census.py` | The functional blocks of `gml_top` (array multipliers, accumulator, drain, stream, FIFOs, queues, front end, registers, clock tree, I/O). `census.py` counts toggles per block and per beat from an activity SAIF, a pre-layout check of where an RTL change moves switching (seconds, no flow run). |

## Usage

```
python3 flow/ppa.py list
python3 flow/ppa.py run sky130hd t8_cpa              # full flow at locked utilization & threads
python3 flow/ppa.py run asap7 t8_cpa --to synth      # stop after a stage
python3 flow/ppa.py sweep asap7 t8_cpa 950 900 850   # clock sweep: one run per period, closure table
python3 flow/ppa.py sweep-util asap7 t8_cpa 60 66 72 # utilization sweep in isolated <config>_u<util> dirs
python3 flow/power.py sky130hd t8_cpa gemm64         # after the flow: activity-based power
python3 flow/results.py collect sky130hd t8_cpa      # record the run, rewrite results.md
python3 flow/census.py t8_cpa gemm64 mbv1_pw8_16    # toggles per block and beat, from the RTL simulation
python3 flow/release_layout.py --version vX.Y.Z      # extract 100% 1:1 3D layouts & update LAYOUT_LOCK.json
python3 flow/release_layout.py --version vX.Y.Z --relock   # re-freeze an unpublished version
python3 flow/check_lock.py                           # verify SHA-256 lock (run by `make` and CI)
```

`collect` refuses a run whose synthesis is older than `rtl/`, or when `rtl/` has uncommitted changes, so a record always names the RTL commit it was built from. A run made before an RTL change that cannot affect its netlist (a comment, or the default of a parameter the configuration sets) can be recorded with `--force`; say so in the commit.

### On a second machine

`tools/remote.sh` runs long jobs on another Mac over SSH. The checkout and the ORFS checkout must sit at the same paths relative to `$HOME` on both machines. Copy the ORFS checkout with its built `tools/install/` rather than rebuilding it, so the binaries are identical. Then reproduce one existing record there before collecting anything it runs.

```
git config --local gml.remote <ssh-host>                    # once (or set GML_REMOTE)
tools/remote.sh push                                       # working tree, uncommitted changes included, no build/
tools/remote.sh run t8 python3 flow/ppa.py run sky130hd t8_cpa
tools/remote.sh status                                     # or: wait t8, log t8
tools/remote.sh pull build/orfs_native/sky130hd/t8_cpa     # then power.py / results.py collect here
```

## How the numbers are produced

- **Area:** post-route standard-cell area of `gml_top` (logic, flops, clock tree, buffers, taps; no fill). The operand SRAM is outside `gml_top`, so this is the engine only. kGE divides it by the PDK's smallest NAND2 (`NAND2_UM2` in `results.py`).
- **Clock gates:** the RTL's `gml_icg` cells (`CLK_GATE = 1`) become the platform's integrated clock-gating cell through ORFS's `OPENROAD_CLKGATE` map (`-DOPENROAD_CLKGATE`): `sky130_fd_sc_hd__dlclkp_1`, `ICGx1_ASAP7_75t_R`. CTS builds a subtree below each gate.
- **Timing:** post-route STA at the target clock in `PLATFORMS`, typical corner of the platform. Fmax is 1 ÷ (period − worst setup slack), from ORFS. `ppa.py sweep` reruns a config at other periods (work directories `<config>_p<period>`, never recorded) to find the fastest period that closes.
  On sky130hd the flow repairs setup with a 0.5 ns margin (`SETUP_SLACK_MARGIN`, `PLATFORMS["sky130hd"]["extra"]`): repair otherwise stops near 0 slack after global routing, and detailed routing then costs 0.15–0.56 ns, which left every configuration short of 100 MHz. With it, repair buffers are 3.3% of `t8_cpa`'s cell area at `v0.3.0` (without it: 4.7% at `v0.2.0`). `t8_axi`, the most congested build, gets 0.8 ns (`EXTRA_OVERRIDE`): at 0.5 ns detailed routing took it from +0.505 ns after global routing to −24 ps on one endpoint; at 0.8 ns it finishes at +0.456 ns. On asap7 the flow repairs with a 15 ps margin (1.5% of the 1 GHz period): without one, detailed routing cost 5–31 ps after global routing and the worst path moved between builds (t8_csa −1.9 ps, then −19 ps on another path; t16_cpa −0.6 ps at its 1,350 ps clock); with it every asap7 configuration closes.
- **Power:** OpenSTA with SAIF from an RTL simulation of the workload. Nets that kept their RTL names are annotated from the SAIF, and every register's output pin is annotated by its cell name (the RTL bit plus a Yosys suffix), with the duty inverted on `QN`. That covers flops whose named net is gone, such as asap7's QN-only flops after ABC absorbs the inverter. Other combinational nets are propagated by OpenSTA. Operands are uniform random int8, which switches more than real data. The SAIF is re-simulated whenever the RTL is newer.
- **Clock-gate enables** are annotated from the simulated `en_i` of each `gml_cg` instance. OpenSTA scales the gated clock's activity by the enable's duty, so the gated subtree and its flops' clock pins are charged only for the cycles the gate is open.
- **Power per block** (`power_blocks_w` in records made since the field was added): the power of every cell, summed by block. Registers and clock gates keep their RTL names in the flattened netlist and are classified by them (`blocks.py`). Combinational cells lose theirs in synthesis, so each takes the block of the nearest register or clock gate it drives: the product register's input cone is the operand select and the multipliers, the banks' cone the accumulate adders, the drain staging register's cone the array read mux and requantization. Clock buffers are their own block, and logic that reaches only output ports is `io`. `power.py` keeps the split only if it adds up to the total within 0.1%.
- **Energy:** average power × the whole simulated window (the run plus a few dozen setup cycles), charged to the workload's useful MACs (M × N × K).
- **Engine + SRAM (sky130hd only):** each workload's read and write transactions (from the cycle model, which the activity run matches transaction for transaction) × the energy per access of ORFS's OpenRAM macro `sky130_sram_1rw1r_128x256_8` (128-bit word, one per 16 bytes of port), plus its leakage over the window. OpenRAM's liberty gives one energy per clock edge whatever the macro does, so an access is charged one clock cycle and the macro clock is assumed gated while idle. ASAP7 has only fakeram, whose values its generator calls not realistic, so it has no SRAM line.
