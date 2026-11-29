# SPDX-FileCopyrightText: 2026 Harishankar Narayanan
# SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
"""Model `Params` fields for an RTL build: the one mapping from gml_top (or adapter top) parameters
to the cycle model, used by the PPA flow (flow/activity.py) and checked against every RTL regression
configuration (verif/test_rtl.py).

Only build parameters map here. Run-time settings (memory latency, gnt stalls, write response
latency, output mode, walk order, 4-bit B) belong to each case, not to the build.
"""

# gml_top parameter -> Params field
RTL_TO_MODEL = {
    "T": "tile", "K_DEPTH": "k_depth", "BANKS": "banks", "SHARED_PORT": "shared_port",
    "FIFO_DEPTH": "fifo_depth", "MACQ_DEPTH": "mac_queue_depth", "PANEL_BYTES": "panel_bytes",
    "MAC_PIPE": "mac_pipe", "LOAD_C": "load_c", "WR_ACK": "wr_ack", "WR_OUT_MAX": "wr_out_max",
    "PROG_BYTES": "prog_bytes", "ARITY": "arity",
}
BOOL_FIELDS = {"SHARED_PORT", "WR_ACK", "LOAD_C", "ARITY"}

# Adapter tops that build gml_top with WR_ACK = 1 and WR_OUT_MAX = their own WR_OUT_MAX, which
# defaults to MAX_OUT (16)
WR_ACK_TOPS = {"gml_top_axi", "gml_top_obi"}


def params_from_rtl(rtl: dict, top: str = "gml_top") -> dict:
    """Params keyword arguments for the build `rtl` (parameter -> value) of `top`.

    EPI_LANES maps to `epilogue` (a build without lanes has MODE[9] reserved) and, when set,
    `epi_lanes`."""
    out = {RTL_TO_MODEL[k]: (bool(v) if k in BOOL_FIELDS else v) for k, v in rtl.items() if k in RTL_TO_MODEL}
    if top in WR_ACK_TOPS:
        out["wr_ack"] = True
        out["wr_out_max"] = rtl.get("WR_OUT_MAX", rtl.get("MAX_OUT", 16))
    lanes = rtl.get("EPI_LANES", 0)
    out["epilogue"] = lanes > 0
    if lanes:
        out["epi_lanes"] = lanes
    return out
