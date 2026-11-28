# SPDX-FileCopyrightText: 2026 Harishankar Narayanan
# SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
#
# make            model tests, driver tests, RTL lint, RTL regression, formal, synthesis check
# make <target>   one of the targets below

PYTHON    ?= python3
VERILATOR ?= verilator
YOSYS     ?= yosys
SBY       ?= sby

RTL       := $(shell cat rtl/files.f)
LINT_CFGS := "" "-GCLK_GATE=0" "-GROOT_CG=1" "-GBANKS=1" "-GK_DEPTH=2" "-GMAC_PIPE=3" "-GLOAD_C=0" "-GMEM_ADDR_W=64" "-GWR_ACK=1" "-GPANEL_BYTES=1024" "-GMAC_PIPE=1" "-GPERF=0" "-GT=4" "-GT=16" "-GT=32" "-GSHARED_PORT=1" "-GFIFO_DEPTH=2 -GMACQ_DEPTH=2" "-GEPI_LANES=4" "-GEPI_LANES=2"

.PHONY: all model-test sw-test e2e-test model-results results-check flow-results lock-check doc-check spdx-check rtl-lint rtl-test rtl-test-par quick quick-formal gate equiv rtl-coverage formal formal-nightly synth-check fpga ui-data ui-serve dist clean

all: model-test sw-test e2e-test spdx-check lock-check doc-check rtl-lint rtl-test formal synth-check

VERSION ?= $(shell sed -n 's/^__version__ = "\(.*\)"/\1/p' model/gemmlet/__init__.py | head -1)

model-test:
	cd model && $(PYTHON) -m pytest -q

# C driver (sw/) checked against the model's program builder and packing
sw-test:
	$(PYTHON) -m pytest sw -q

# DS-CNN and ResNet-8 end to end on the cycle model, bit-exact against TFLite (bench/e2e)
e2e-test:
	$(PYTHON) -m pytest bench/e2e -q

# Every checked-in source/config file carries an SPDX license identifier, consistent version, and synced IP packaging
spdx-check:
	$(PYTHON) tools/check_spdx.py
	$(PYTHON) tools/check_version.py
	$(PYTHON) tools/check_packaging.py

model-results:
	$(PYTHON) bench/model/bench.py > /dev/null && $(PYTHON) bench/model/dse.py > /dev/null
	$(PYTHON) bench/e2e/network.py > /dev/null

# Rewrites flow/results.md from the committed run records (flow/records/). Running the physical
# design flow itself is manual: flow/ppa.py, flow/power.py, then flow/results.py collect.
flow-results:
	$(PYTHON) flow/results.py > /dev/null

# The generated results are current (the CI "results up to date" job, run locally)
RESULT_FILES := bench/model/results.md bench/model/dse.md bench/amx/results.md bench/amx/ablation.md \
                bench/e2e/results.md flow/results.md ui/data/traces_data.js
results-check: model-results flow-results
	cd bench/amx && $(PYTHON) compare.py > /dev/null && $(PYTHON) ablation.py > /dev/null
	$(PYTHON) tools/ui/build_ui_data.py > /dev/null
	git diff --exit-code $(RESULT_FILES)

# Verifies that floorplan utilization, flow/records/, and 3D UI layouts match flow/LAYOUT_LOCK.json
lock-check:
	$(PYTHON) flow/check_lock.py

# Hand-written docs quote the flop counts and comparison figures of flow/results.md.
doc-check:
	$(PYTHON) tools/check_doc_numbers.py

rtl-lint:
	$(PYTHON) tools/check_rtl_subset.py
	@for p in $(LINT_CFGS); do \
	  echo "verilator lint $$p"; \
	  $(VERILATOR) --lint-only -Wall -f rtl/files.f --top-module gml_top $$p || exit 1; \
	done
	@echo "yosys elaborate PANEL_BYTES=1024"; $(YOSYS) -q -p "read_verilog -sv -DSYNTHESIS $(RTL); \
	  chparam -set PANEL_BYTES 1024 gml_top; hierarchy -check -top gml_top; proc; check -assert"
	@for t in gml_top_axil gml_top_apb gml_top_obi gml_top_axi gml_top_xif gml_top_rocc; do \
	  echo "verilator lint $$t"; $(VERILATOR) --lint-only -Wall -f rtl/files.f --top-module $$t || exit 1; \
	  echo "yosys elaborate $$t"; $(YOSYS) -q -p "read_verilog -sv -DSYNTHESIS $(RTL); \
	    hierarchy -check -top $$t; proc; check -assert" || exit 1; \
	done
	@for t in gml_top gml_top_axil gml_top_apb gml_top_obi gml_top_axi gml_top_xif gml_top_rocc; do \
	  echo "verilator lint $$t +define+GML_NO_PORT_DEFAULTS"; \
	  $(VERILATOR) --lint-only -Wall +define+GML_NO_PORT_DEFAULTS -f rtl/files.f --top-module $$t || exit 1; \
	done
	@echo "verilator lint gml_top_rocc -GXLEN=32 -GCHECK_PRIV=1"; $(VERILATOR) --lint-only -Wall -f rtl/files.f --top-module gml_top_rocc -GXLEN=32 -GCHECK_PRIV=1 || exit 1
	@echo "verilator lint gml_top_axi -GAXI_DATA_W=32 -GWR_BURST_BEATS=4 -GMEM_ADDR_W=48 -GUSER_W=8"; $(VERILATOR) --lint-only -Wall -f rtl/files.f --top-module gml_top_axi -GAXI_DATA_W=32 -GWR_BURST_BEATS=4 -GMEM_ADDR_W=48 -GUSER_W=8 || exit 1
	@echo "yosys elaborate gml_top_axi AXI_DATA_W=32 WR_BURST_BEATS=4 MEM_ADDR_W=48"; $(YOSYS) -q -p "read_verilog -sv -DSYNTHESIS $(RTL); \
	  chparam -set AXI_DATA_W 32 -set WR_BURST_BEATS 4 -set MEM_ADDR_W 48 gml_top_axi; hierarchy -check -top gml_top_axi; proc; check -assert" || exit 1
	@echo "verilator lint gml_top_xif -GX_ISSUE_REGISTER_SPLIT=0"; $(VERILATOR) --lint-only -Wall -f rtl/files.f --top-module gml_top_xif -GX_ISSUE_REGISTER_SPLIT=0 || exit 1
	@echo "verilator lint gml_top_obi -GOBI_DATA_W=64 -GWR_RVALID=0"; $(VERILATOR) --lint-only -Wall -f rtl/files.f --top-module gml_top_obi -GOBI_DATA_W=64 -GWR_RVALID=0 || exit 1
	@echo "verilator lint gml_top_axi -GBURST_BEATS=4"; $(VERILATOR) --lint-only -Wall -f rtl/files.f --top-module gml_top_axi -GBURST_BEATS=4 || exit 1
	@echo "yosys elaborate gml_top_axi BURST_BEATS=4"; $(YOSYS) -q -p "read_verilog -sv -DSYNTHESIS $(RTL); \
	  chparam -set BURST_BEATS 4 gml_top_axi; hierarchy -check -top gml_top_axi; proc; check -assert" || exit 1
	@echo "verilator lint gml_top_axi -GBURST_BEATS=4 -GID_W=3 -GWR_IDS=4"; $(VERILATOR) --lint-only -Wall -f rtl/files.f --top-module gml_top_axi -GBURST_BEATS=4 -GID_W=3 -GWR_IDS=4 || exit 1
	@echo "verilator lint gml_top_axi -GBURST_BEATS=4 -GID_W=4 -GLINES=8 -GWR_IDS=3"; $(VERILATOR) --lint-only -Wall -f rtl/files.f --top-module gml_top_axi -GBURST_BEATS=4 -GID_W=4 -GLINES=8 -GWR_IDS=3 || exit 1
	@echo "yosys elaborate gml_top_axi BURST_BEATS=4 ID_W=3 WR_IDS=4"; $(YOSYS) -q -p "read_verilog -sv -DSYNTHESIS $(RTL); \
	  chparam -set BURST_BEATS 4 -set ID_W 3 -set WR_IDS 4 gml_top_axi; hierarchy -check -top gml_top_axi; proc; check -assert" || exit 1

rtl-test:
	$(PYTHON) -m pytest verif -q

# the same regression, one test per process, several at a time (wall time = the longest test)
rtl-test-par:
	$(PYTHON) tools/rtl_par.py

# The quick check while the RTL changes (minutes, not hours): lint, the clock-gate pattern, the
# regression in parallel, the block proofs that take seconds, and the core proof's split setup
# bounded to depth 16. The unbounded proofs (make formal, formal-nightly) and the flows stay the
# gate before a commit that freezes the RTL.
quick: rtl-lint
	$(PYTHON) verif/formal/check_cg_pattern.py
	$(MAKE) -j2 quick-formal rtl-test-par

# The local gate before a commit or push (CI does not run while the repository is private): every
# CI job except the long formal proofs, which `make formal` / `make formal-nightly` keep.
gate: model-test sw-test e2e-test spdx-check lock-check doc-check results-check quick synth-check

# Proves the working tree's RTL elaborates to the same logic as the v0.3.0 freeze (9cd0d99) for
# t8_cpa, t8_epi2, t8_mcu, t8_d2 and t16_cpa (t8_axi changed: tools/netlist_equiv.py), so a cleanup keeps that release's layout records valid
# (tools/netlist_equiv.py; ~15 min). EQUIV_BASE=<commit> compares against another commit.
EQUIV_BASE ?= 9cd0d99
equiv:
	$(PYTHON) tools/netlist_equiv.py --base $(EQUIV_BASE)

quick-formal:
	cd verif/formal && $(SBY) -f gml_fifo.sby && $(SBY) -f gml_mac_array.sby cpa2 cpa2_b1 cpa1 cpa1_b1 && $(SBY) -f gml_requant.sby pre post && $(SBY) -f gml_core.sby epi split_bmc

# The regression again with Verilator line + toggle coverage (build/rtl-cov/), merged into
# build/rtl-cov/summary.md, coverage.info (lcov) and annotated/. A report, not a gate (manual nightly.yml workflow).
rtl-coverage:
	rm -rf build/rtl-cov
	GML_COVERAGE=1 $(PYTHON) -m pytest verif -q
	$(PYTHON) tools/rtl_coverage.py

# formal: clock-gating template (pattern check + gml_cg.sby), FIFO, AXI4-Lite/APB/CV-X-IF/RoCC/OBI adapters, AXI master (cover, burst BMC, unbounded prove/narrow_prove/wburst_prove/wburst_ids_prove/burst_prove, and with an ID per line slot and write: ids_cover, ids BMC, ids_prove including read data at MAX_OUT = 3), lazy accumulator clear for BANKS = 1/2, K_DEPTH = 1/2, MAC_PIPE = 1/2/3 (gml_mac_array.sby), epilogue lane equal to TFLite's output stage in both roundings (gml_requant.sby), core proof (split port). formal-nightly: unbounded int4 (4-bit B, MODE[11]), core proofs for single-bank (bank1_split, bank1), shared port, WR_ACK and panel buffer, bounded depth-16 epilogue/int4/chain/deadlock, and single-ID AXI burst read data at MAX_OUT = 3 (burst_data).
formal:
	$(PYTHON) verif/formal/check_cg_pattern.py
	cd verif/formal && $(SBY) -f gml_cg.sby && $(SBY) -f gml_fifo.sby && $(SBY) -f gml_axil_regs.sby && $(SBY) -f gml_apb_regs.sby && $(SBY) -f gml_xif_regs.sby && $(SBY) -f gml_rocc_regs.sby && $(SBY) -f gml_obi_mem.sby && $(SBY) -f gml_axi_mem.sby cover burst prove narrow_prove wburst_cover wburst_prove wburst_ids_prove burst_prove ids_cover ids ids_prove && $(SBY) -f gml_mac_array.sby cpa2 cpa2_b1 cpa2_d2 cpa3 cpa1 cpa1_b1 && $(SBY) -f gml_requant.sby pre post && $(SBY) -f gml_core.sby epi_nw epi split

formal-nightly:
	cd verif/formal && $(SBY) -f gml_core.sby int4 && $(SBY) -f gml_core.sby bank1_split && $(SBY) -f gml_core.sby bank1 && $(SBY) -f gml_core.sby shared && $(SBY) -f gml_core.sby ack && $(SBY) -f gml_core.sby ack_split && $(SBY) -f gml_core.sby panel && $(SBY) -f gml_core.sby epi_bmc && $(SBY) -f gml_core.sby int4_bmc && $(SBY) -f gml_core.sby chain_bmc && $(SBY) -f gml_core.sby loadc_bmc && $(SBY) -f gml_core.sby deadlock_bmc && $(SBY) -f gml_axi_mem.sby burst_data

# Synthesizability check with generic Yosys cells: no latches, no loops, no undriven nets.
# The clock-gating cell (gml_icg, a latch by design) is kept as its own module and is the only
# place a latch may appear. Gate counts here are technology-independent and are not area results.
synth-check:
	mkdir -p build/synth
	@echo "yosys synth T=8"; $(YOSYS) -q -l build/synth/gml_top_t8.log -p "read_verilog -sv -DSYNTHESIS $(RTL); \
	  hierarchy -check -top gml_top; setattr -mod -set keep_hierarchy 1 gml_icg; synth -top gml_top -flatten; \
	  check -assert -noinit; select -assert-none gml_top/t:\$$dlatch gml_top/t:\$$_DLATCH_*; \
	  tee -o build/synth/gml_top_t8_stat.txt stat"

# ECP5 out-of-context build (fpga/ecp5, needs nextpnr-ecp5; not part of all)
fpga:
	$(PYTHON) fpga/ecp5/fpga.py all t8_cpa

# Interactive RTL-to-Silicon UI Pipeline (ui/)
ui-data:
	$(PYTHON) tools/ui/build_ui_data.py

ui-serve:
	$(PYTHON) -m http.server 8080 --bind 127.0.0.1 --directory ui

# Release artifacts: source tarball, a representative golden-vector set, and reproducible checksums.
dist:
	rm -rf dist
	mkdir -p dist
	git archive --format=tar.gz --prefix=gemmlet-$(VERSION)/ -o dist/gemmlet-$(VERSION).tar.gz HEAD
	cd model && $(PYTHON) -m gemmlet.vectors --m 16 --n 16 --k 16 -o ../dist/vectors/16x16x16
	cd model && $(PYTHON) -m gemmlet.vectors --m 20 --n 9 --k 33 --out-int8 --out-shift 5 -o ../dist/vectors/20x9x33
	cd model && $(PYTHON) -m gemmlet.vectors --m 64 --n 64 --k 64 --panel-bytes 1024 --gnt-stall 0.2 --gnt-seed 7 -o ../dist/vectors/64x64x64
	$(PYTHON) -c "import gzip,os,subprocess,tarfile; ts=int(subprocess.check_output(['git','log','-1','--format=%ct','HEAD']).strip()); f=open('dist/gemmlet-$(VERSION)-vectors.tar.gz','wb'); gz=gzip.GzipFile(filename='',mode='wb',fileobj=f,mtime=ts); tf=tarfile.open(mode='w',fileobj=gz,format=tarfile.PAX_FORMAT); [tf.add(p,arcname=os.path.relpath(p,'dist'),recursive=False,filter=lambda ti:(setattr(ti,'uid',0),setattr(ti,'gid',0),setattr(ti,'uname',''),setattr(ti,'gname',''),setattr(ti,'mtime',ts),setattr(ti,'pax_headers',{}),ti)[-1]) for p in sorted(os.path.join(r,x) for r,ds,fs in os.walk('dist/vectors') for x in list(ds)+list(fs)+['']) if os.path.exists(p)]; tf.close(); gz.close(); f.close()"
	rm -rf dist/vectors
	cd dist && $(PYTHON) -c "import hashlib,glob,os; files=sorted(f for f in glob.glob('*') if os.path.isfile(f)); open('SHA256SUMS','w').write(''.join(hashlib.sha256(open(f,'rb').read()).hexdigest()+'  '+f+'\n' for f in files))"

clean:
	./tools/clean.sh
