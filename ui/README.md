<!-- SPDX-FileCopyrightText: 2026 Harishankar Narayanan -->
<!-- SPDX-License-Identifier: Apache-2.0 -->

# Gemmlet Interactive RTL-to-Silicon Showcase (`ui/`)

A single-page interactive hardware visualization pipeline connecting:
1. **Logical RTL Architecture (`gml_top`)** — Interactive block schematic with live bus handshakes, the clock-gating cells (`gml_cg`), SystemVerilog source inspector, and SymbiYosys formal verification badges.
2. **Cycle Dataflow & Gemmlet Layout** — Cycle-accurate visualizer showing the 10-byte GEMM kernel (`LOOP_T`, `LOOP_K`), `QA` / `QB` operand FIFOs, `MAC_CMD_Q`, 8×8 outer-product beats (`64 × 9×9 → 17b`), variable-arity edge-tile quadrant folding (`8×8×1`, `8×4×2`, `4×8×2`, `4×4×4`), ping-pong `Bank X` / `Bank Y` accumulators, and the draggable 3-way overlap timeline.
3. **3D Silicon Die & Layer Stackup (`OpenROAD 6_final.def`)** — Hardware-accelerated WebGL 2.0 Hybrid Procedural Solid-Manifold + Single-Pass MRT Deferred Metallic PBR renderer of the routed **ASAP7 (7nm FinFET)** and **Sky130HD (130nm Planar)** layouts at strict 1:1 physical scale. Renders 100% of all visible screen layers (`495k+` / `523k+` routed wires + `778k+` / `606k+` vias boolean-unioned & butt-trimmed off-thread into zero-overlap Damascene copper solids, flush tungsten via/contact shafts, and `77k+` / `65k+` carved saddle-gate FinFET/CMOS manifold cells) with hardware backface culling (`GL_CCW`), tight view-space `DEPTH_COMPONENT32F`, fixed-1.0 separable bilateral SSAO, stationary frame caching, Toksvig specular AA, and sub-pixel FXAA. Includes the 24k-gold `codetiger.in` layout signature, `Copper City` & annotated `Layer Stack` modes (`0.00–1.00 µm` explode), discrete non-scaling layer peel, fullscreen theater mode, and CAD-grade turntable orbit / grab-pan / zoom-to-cursor / 6-DOF `WASD+E/Q` free-flight.

## Deterministic & Release-Locked Data Pipeline

- **Routine trace bundling** (`ui/data/traces_data.js` — never modifies `chip_*.js` or `detail_*.js`):
  ```bash
  make ui-data      # or: python3 tools/ui/build_ui_data.py
  ```
- **Silicon 3D layout bundles** (`ui/data/chip_asap7.js`, `ui/data/chip_sky130hd.js`) are extracted 1:1 from `6_final.def` + PDK LEFs + `6_final.v` (`tools/ui/extract_layout.py`) **only** when publishing a new versioned layout release via `python3 flow/release_layout.py --version vX.Y.Z`, and are integrity-locked by SHA-256 in [`flow/LAYOUT_LOCK.json`](../flow/LAYOUT_LOCK.json) (enforced by `make lock-check` and CI when the bundles are present). Full-die lossless wire/via & row-orientation detail bundles (`ui/data/detail_asap7.js`, `ui/data/detail_sky130hd.js`) are extracted from the same `def_sha256`-verified `6_final.def` via `python3 tools/ui/extract_detail.py`.
- **The layout bundles are not in git** (16 MB per release): generate them on a machine with the routed layouts (`build/orfs_native/<platform>/t8_cpa`) with the two commands above, or take them from a release tarball (`make dist` adds the ones present). `tools/remote.sh push` copies them to the build host. Without them the viewer's RTL and cycle views work and the 3D view says which bundle is missing. Checking out a commit from before they were untracked and then a later one deletes them; restore them from history with `for f in chip_asap7 chip_sky130hd detail_asap7 detail_sky130hd; do git show 6a74b80:ui/data/$f.js > ui/data/$f.js; done` (the v0.3.0 bundles; `make lock-check` verifies them).

Open `ui/index.html` directly in any browser, or serve locally:

```bash
make ui-serve     # serves http://localhost:8080
```

## GitHub Pages Deployment

Pushes to `main` automatically verify `flow/LAYOUT_LOCK.json`, rebuild deterministic RTL traces via `tools/ui/build_ui_data.py`, and deploy `ui/` to GitHub Pages via [`.github/workflows/pages.yml`](../.github/workflows/pages.yml).
