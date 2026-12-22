<!-- SPDX-FileCopyrightText: 2026 Harishankar Narayanan -->
<!-- SPDX-License-Identifier: Apache-2.0 -->

# Gemmlet Interactive RTL & Silicon Explorer (`ui/`)

A static, browser-based hardware viewer connecting three levels of the design:

1. **Logical RTL Architecture (`gml_top`)** — Interactive block schematic with live bus handshakes, clock-gating cells (`gml_cg`), SystemVerilog source inspector, and formal verification badges.
2. **Cycle Dataflow** — Cycle-accurate visualizer showing the 10-byte GEMM kernel (`LOOP_T`, `LOOP_K`), `QA` / `QB` operand FIFOs, `MAC_CMD_Q`, 8×8 outer-product beats, variable-arity quadrant folding, ping-pong accumulator banks, and 3-way overlap timeline.
3. **3D Silicon Die & Layer Stackup (`OpenROAD 6_final.def`)** — WebGL 2.0 3D viewer of the routed **ASAP7 (7 nm)** and **Sky130HD (130 nm)** layouts at 1:1 physical scale, with layer-stack explode, discrete layer peel, and turntable/free-flight navigation.

## Running Locally

```sh
make ui-data      # rebuild deterministic RTL traces (ui/data/traces_data.js)
make ui-serve     # serve at http://localhost:8080
```

## 3D Silicon Layout Bundles

The 3D layout bundles (`ui/data/chip_asap7.js`, `ui/data/chip_sky130hd.js`, `ui/data/detail_asap7.js`, `ui/data/detail_sky130hd.js`, ~16 MB total) are not checked into git. Their SHA-256 hashes are locked in [`flow/LAYOUT_LOCK.json`](../flow/LAYOUT_LOCK.json) and verified by `make lock-check` when present:

- **Pre-built:** Download `gemmlet-ui-3d-v1.0.0.tar.gz` from the GitHub Release and extract into `ui/data/` (or use a locally built `make dist` tarball).
- **From OpenROAD builds:** Extract from routed layouts (`build/orfs_native/<platform>/t8_cpa`) using `tools/ui/extract_layout.py` and `tools/ui/extract_detail.py` (or `python3 flow/release_layout.py --version vX.Y.Z`).
- Without the bundles, the RTL Schematic and Cycle Dataflow tabs work normally and the 3D Silicon tab indicates which bundle is missing.

## GitHub Pages Deployment

Pushes to `main` download `gemmlet-ui-3d-<release_version>.tar.gz` from the matching GitHub Release, verify its SHA-256 digests against `flow/LAYOUT_LOCK.json`, rebuild deterministic RTL traces via `tools/ui/build_ui_data.py`, and deploy `ui/` via [`.github/workflows/pages.yml`](../.github/workflows/pages.yml).
