<!-- SPDX-FileCopyrightText: 2026 Harishankar Narayanan -->
<!-- SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary -->

# Cycle-model benchmarks & design-space exploration

Cycle-accurate utilization and architecture design-space exploration reports driven by [`model/gemmlet/`](../../model/README.md) over the canonical GEMM and network shapes in [`bench/workloads/gemm.csv`](../workloads/README.md). Every run is verified bit-exact against numpy (and `gemmlet/requant.py` for TFLite epilogue sweeps).

```sh
python3 bench/model/bench.py    # T = 8 spec claims & queue/latency sweeps -> bench/model/results.md
python3 bench/model/dse.py      # T = 8/16/32 scaling, networks, epilogue & W4A8 -> bench/model/dse.md
```
