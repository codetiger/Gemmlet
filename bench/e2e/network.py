# SPDX-FileCopyrightText: 2026 Harishankar Narayanan
# SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
"""End-to-end int8 networks (MLPerf Tiny DS-CNN and ResNet-8) on Gemmlet cycle model.

The convolutions and the fully connected layers run on the core: the host builds A (im2col, or the
layer input itself for a stride-1 1x1 convolution) and packs it, and the core does the GEMM and the
TFLite epilogue (MODE[9]) from a parameter table built offline with the packed weights. Depthwise
convolutions, residual adds, average pools and reshapes run on the host (spec: they are out of
scope for the outer-product engine). Each op consumes the tensors computed here, and every tensor
is checked against the TFLite interpreter's (<net>_golden.npz, from export.py), bit for bit.
Softmax is left to the host; its input is checked.

    python3 bench/e2e/network.py            # rewrites bench/e2e/results.md (~2 min)
"""
import argparse
import sys
from pathlib import Path

import numpy as np

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
sys.path.insert(0, str(HERE.parents[1] / "model"))
import tflite_ref as tr  # noqa: E402
from gemmlet.core import Params, run_gemm  # noqa: E402
from gemmlet.packing import kp, pack_a  # noqa: E402

ENGINE = ("CONV_2D", "FULLY_CONNECTED")
TILES = (8, 4)
TITLE = {"dscnn": "DS-CNN keyword spotting (`kws_ref_model.tflite`)",
         "resnet8": "ResNet-8 image classification (`pretrainedResnet_quant.tflite`)"}


def walk_cols(m: int, tile: int) -> bool:
    """The driver's choice (sw/gml.c gml_layer_prepare): column walk with more than one tile row."""
    return m > tile


def host_op(net: tr.Net, op: dict, x: list) -> np.ndarray:
    """One op the core does not run, on the host reference kernels."""
    if op["kind"] == "DEPTHWISE_CONV_2D":
        return tr.depthwise(net, op, x[0])
    if op["kind"] == "ADD":
        return tr.add(net, op, x[0], x[1])
    if op["kind"] == "AVERAGE_POOL_2D":
        return tr.average_pool(net, op, x[0])
    if op["kind"] == "RESHAPE":
        return x[0].reshape(net.tensors[op["outputs"][0]]["shape"])
    raise NotImplementedError(op["kind"])


def activations(net: tr.Net, op: dict) -> list:
    """The op's non-constant inputs (ADD has two; the others one, then weights, bias or shape)."""
    return op["inputs"][:2] if op["kind"] == "ADD" else op["inputs"][:1]


def run_depthwise_on_core(net: tr.Net, op: dict, x: np.ndarray, tile: int):
    """Runs DEPTHWISE_CONV_2D on the core via channel-grouped block-diagonal B (sw/gml.c
    gml_depthwise_run): groups of grp = tile // 2 channels use the T x (T/2) x 2 half-column
    outer-product shape plus hardware MODE[9] per-channel requantization."""
    i_in, i_w, i_b = op["inputs"][:3]
    o = op["outputs"][0]
    (s_in,), (zp_in,) = net.q(i_in)
    w_scales, _ = net.q(i_w)
    (s_out,), (zp_out,) = net.q(o)
    w = net.const(i_w).astype(np.int8)[0]                # kh x kw x c
    _, h, wd, c = x.shape
    kh, kw, _ = w.shape
    sh, sw = op["options"]["stride"]
    if op["options"]["padding"] == "same":
        (ho, ph), (wo, pw) = tr.same_padding(h, kh, sh), tr.same_padding(wd, kw, sw)
    else:
        ho, wo, ph, pw = (h - kh) // sh + 1, (wd - kw) // sw + 1, 0, 0
    xp = np.full((h + kh + sh * ho, wd + kw + sw * wo, c), zp_in, np.int8)
    xp[ph:ph + h, pw:pw + wd] = x[0]
    m = ho * wo
    khw = kh * kw
    w2 = w.reshape(khw, c)
    raw_bias = net.const(i_b).astype(np.int64) if i_b >= 0 else np.zeros(c, np.int64)
    bias = tr.wrap32(raw_bias - zp_in * w2.astype(np.int64).sum(0))
    m0, shift = tr.multipliers(s_in, w_scales, s_out, c)
    lo, hi = tr.act_range(op["options"]["activation"], s_out, zp_out)

    grp = tile // 2
    out = np.zeros((m, c), np.int8)
    tot_cycles = 0
    tot_host_bytes = 0
    for c0 in range(0, c, grp):
        g_ch = min(grp, c - c0)
        patches = np.stack([xp[oy * sh:oy * sh + kh, ox * sw:ox * sw + kw, c0:c0 + g_ch].reshape(-1)
                            for oy in range(ho) for ox in range(wo)])
        b_blk = np.zeros((khw * g_ch, g_ch), np.int8)
        for tap in range(khw):
            for ch in range(g_ch):
                b_blk[tap * g_ch + ch, ch] = w2[tap, c0 + ch]
        epi = dict(bias=bias[c0:c0 + g_ch], m0=m0[c0:c0 + g_ch], shift=shift[c0:c0 + g_ch],
                   zp=zp_out, act_min=lo, act_max=hi, rounding="double")
        p = Params(tile=tile, out_bytes=1, out_shift=0, walk_cols=walk_cols(m, tile))
        yc, st = run_gemm(patches, b_blk, p, epi=epi)
        assert st.error == 0
        out[:, c0:c0 + g_ch] = yc
        tot_cycles += st.cycles
        tot_host_bytes += len(pack_a(patches, kp(khw * g_ch), tile)) + m * g_ch
    return out.reshape(1, ho, wo, c), tot_cycles, tot_host_bytes


def run(net: tr.Net, seed: int, tile: int, depthwise_core: bool = False):
    """Runs one input through the network. Returns (rows, mismatches): one row per op."""
    val = {net.inputs[0]: net.golden(seed, net.inputs[0])}
    rows, bad = [], []
    for k, op in enumerate(net.ops):
        o = op["outputs"][0]
        x = [val[i] for i in activations(net, op)]
        row = dict(idx=k, kind=op["kind"], host_bytes=0, host_macs=0, host_elems=0)
        if op["kind"] == "SOFTMAX":
            rows.append(dict(row, where="host", macs=0))
            break
        if op["kind"] in ENGINE:
            g = tr.lower(net, op, x[0])
            m, kk = g.a.shape
            n = g.b.shape[1]
            p = Params(tile=tile, out_bytes=1, out_shift=0, walk_cols=walk_cols(m, tile))
            c, s = run_gemm(g.a, g.b, p, epi=g.epi)
            assert s.error == 0
            if not np.array_equal(c, tr.gemm_reference(g)):
                bad.append((k, "core vs requant reference"))
            y = c.reshape(g.out_shape)
            if not np.array_equal(y, net.golden(seed, o)):
                bad.append((k, f"{op['kind']} vs TFLite"))
            row.update(where="core", m=m, n=n, k=kk, macs=m * n * kk, cycles=s.cycles, rounding=g.epi["rounding"],
                       util=m * n * kk / (s.cycles * tile * tile), walk="cols" if p.walk_cols else "rows",
                       host_bytes=len(pack_a(g.a, kp(kk), tile)))      # im2col fused into packing (gml_pack_a_conv)
        elif depthwise_core and op["kind"] == "DEPTHWISE_CONV_2D":
            y, dw_cyc, dw_hb = run_depthwise_on_core(net, op, x[0], tile)
            kh, kw, cin = net.tensors[op["inputs"][1]]["shape"][1:4]
            m_dw = y.size // cin
            if not np.array_equal(y, net.golden(seed, o)):
                bad.append((k, "DEPTHWISE_CONV_2D on core vs TFLite"))
            row.update(where="core", m=m_dw, n=cin, k=kh * kw * (tile // 2), macs=y.size * kh * kw,
                       cycles=dw_cyc, rounding="double", util=(y.size * kh * kw) / (dw_cyc * tile * tile),
                       walk="cols" if walk_cols(m_dw, tile) else "rows", host_bytes=dw_hb)
        else:
            y = host_op(net, op, x)
            row.update(where="host", macs=0)
            if op["kind"] == "DEPTHWISE_CONV_2D":
                kh, kw = net.tensors[op["inputs"][1]]["shape"][1:3]
                row.update(macs=y.size * kh * kw, host_macs=y.size * kh * kw)
            elif op["kind"] == "AVERAGE_POOL_2D":
                row.update(host_elems=x[0].size)
            elif op["kind"] == "ADD":
                row.update(host_elems=y.size)
            if not np.array_equal(y, net.golden(seed, o)):
                bad.append((k, f"{op['kind']} vs TFLite"))
        rows.append(row)
        val[o] = y
    return rows, bad


LABEL = {"CONV_2D": "conv", "DEPTHWISE_CONV_2D": "depthwise", "AVERAGE_POOL_2D": "average pool",
         "RESHAPE": "reshape", "FULLY_CONNECTED": "fully connected", "SOFTMAX": "softmax", "ADD": "add"}


def conv_label(net: tr.Net, op: dict) -> str:
    if op["kind"] != "CONV_2D":
        return LABEL[op["kind"]]
    _, kh, kw, _ = net.tensors[op["inputs"][1]]["shape"]
    s = op["options"]["stride"][0]
    return f"conv {kh}×{kw}" + (f" s{s}" if s > 1 else "")


def host_text(hb: int, hm: int, he: int, cyc: int) -> str:
    """The per-inference host work and its largest term."""
    does = ([f"{hm:,} depthwise MACs"] if hm else []) + [f"{he:,} element ops (residual adds, average pool)"]
    text = (f"writes {hb:,} bytes (A packing, im2col fused into it by gml_pack_a_conv; weights, B packing and the epilogue "
            f"tables are offline) and does {' and '.join(does)}")
    host = hb + hm + he
    top = max((hb, "A packing"), (hm, "the depthwise convolutions"), (he, "the element ops"))
    return (f"Per inference the host {text}. At an assumed scalar host "
            f"rate of one byte, MAC or element op per cycle that is about {host:,} host cycles, "
            f"{host / cyc:.1f}× the core's, most of it {top[1]} ({100 * top[0] / host:.0f}%).")


def section(name: str, net: tr.Net) -> list:
    out = [f"## {TITLE[name]}", ""]
    for tile in TILES:
        results = [run(net, s, tile) for s in net.seeds]
        bad = [b for _, bb in results for b in bb]
        rows = results[0][0]
        tensors = sum(len(r) for r, _ in results)
        status = f"**NO: {bad}**" if bad else f"**yes**, {tensors} tensors over {len(net.seeds)} inputs."
        out += [f"### T = {tile} ({tile * tile} MACs/cycle), default build", "",
                f"Bit-exact with TFLite: {status}", "",
                "| # | Op | Runs on | GEMM m × n × k | MACs | Walk | Rounding | Core cycles | Utilization "
                "| Host bytes (pack A) | Host MACs | Host element ops |",
                "| --- | --- | --- | --- | ---: | --- | --- | ---: | ---: | ---: | ---: | ---: |"]
        for r in rows:
            core = r["where"] == "core"
            out.append(f"| {r['idx']} | {conv_label(net, net.ops[r['idx']])} | {r['where']} | "
                       + (f"{r['m']} × {r['n']} × {r['k']}" if core else "–")
                       + f" | {r['macs']:,} | {r.get('walk', '–')} | {r.get('rounding', '–')} | "
                       + (f"{r['cycles']:,} | {100 * r['util']:.1f}%" if core else "– | –")
                       + f" | {r['host_bytes']:,} | {r['host_macs']:,} | {r['host_elems']:,} |")
        cyc = sum(r.get("cycles", 0) for r in rows)
        cmacs = sum(r["macs"] for r in rows if r["where"] == "core")
        hb, hm, he = (sum(r[f] for r in rows) for f in ("host_bytes", "host_macs", "host_elems"))
        out += [f"| | **total** | | | {cmacs + hm:,} | | | **{cyc:,}** | "
                f"**{100 * cmacs / (cyc * tile * tile):.1f}%** | {hb:,} | {hm:,} | {he:,} |", "",
                f"The core does {100 * cmacs / (cmacs + hm):.1f}% of the network's MACs in {cyc:,} cycles. "
                + host_text(hb, hm, he, cyc), ""]
    return out


def report(names=tr.NETS) -> str:
    out = ["<!-- Generated by bench/e2e/network.py; do not edit. -->", "",
           "# End-to-end int8 networks", "",
           "MLPerf Tiny reference models (int8, per-channel quantization) run layer by layer: "
           "convolutions and fully connected layers on Gemmlet cycle model (host im2col and "
           "packing of A, then GEMM + TFLite epilogue, `MODE[9]`), depthwise convolutions, residual "
           "adds and average pools on the host. Each op consumes this run's tensors, and every "
           "tensor is compared with the TFLite interpreter's (reference kernels).", "",
           "Host bytes are the packed A panels: the driver builds a convolution's im2col rows straight "
           "into the panel layout (`gml_pack_a_conv`, `gml_layer_prepare_conv_input`), so each A byte is "
           "written once.", ""]
    for name in names:
        out += section(name, tr.load(name))
    dscnn = tr.load("dscnn")
    out += ["## Depthwise convolution offload via block-diagonal B (`gml_depthwise_run`)", "",
            "Optional 100%-compute offload for MCU targets (`sw/gml.c` `gml_depthwise_run`): each "
            "`DEPTHWISE_CONV_2D` layer partitions its `C` channels into groups of `T / 2` channels "
            "and runs on the unmodified outer-product core (`T × (T/2) × 2` shape + hardware `MODE[9]` "
            "per-channel TFLite requantization) with an ~8 KiB SRAM workspace.", "",
            "| Tile | Engine + depthwise ops on core | Bit-exact vs TFLite | Depthwise core cycles (4 ops) "
            "| Total core cycles (all 10 MAC ops) | Scalar RV32IMC depthwise (~8 cyc/MAC + requant) |",
            "| --- | ---: | --- | ---: | ---: | ---: |"]
    for tile in TILES:
        res_dw = [run(dscnn, s, tile, depthwise_core=True) for s in dscnn.seeds]
        bad_dw = [b for _, bb in res_dw for b in bb]
        rows_dw = res_dw[0][0]
        dw_cyc = sum(r["cycles"] for r in rows_dw if r["kind"] == "DEPTHWISE_CONV_2D")
        all_cyc = sum(r.get("cycles", 0) for r in rows_dw)
        dw_macs = sum(r["macs"] for r in rows_dw if r["kind"] == "DEPTHWISE_CONV_2D")
        dw_out = sum(dscnn.tensors[dscnn.ops[r["idx"]]["outputs"][0]]["shape"][1]
                     * dscnn.tensors[dscnn.ops[r["idx"]]["outputs"][0]]["shape"][2]
                     * dscnn.tensors[dscnn.ops[r["idx"]]["outputs"][0]]["shape"][3]
                     for r in rows_dw if r["kind"] == "DEPTHWISE_CONV_2D")
        rv_est = 8 * dw_macs + 24 * dw_out
        ok_txt = f"yes ({sum(len(r) for r, _ in res_dw)} tensors)" if not bad_dw else f"NO: {bad_dw}"
        out.append(f"| T = {tile} | 10 / 10 (100% MACs) | {ok_txt} | {dw_cyc:,} | {all_cyc:,} | ~{rv_est:,} |")
    out.append("")
    out += ["## Notes", "",
            "**Rounding.** TFLite's reference int8 kernels do not all round the same way: in the "
            "LiteRT build used here (ai-edge-litert 2.1.6) `CONV_2D` uses the default "
            "`MultiplyByQuantizedMultiplier` (a rounding doubling high multiply, then a rounding "
            "right shift) and `FULLY_CONNECTED` the `TFLITE_SINGLE_ROUNDING` form (one 64-bit "
            "product, round half up). Over 2,000 random inputs per network every output where the "
            "two forms differ follows that split (82 classifier outputs for DS-CNN, 284 for "
            "ResNet-8, and thousands per convolution). The core does both (`MODE[10]` selects the "
            "single rounding), so each layer runs with its kernel's form (the Rounding column). "
            "With double rounding throughout, about 0.3% (DS-CNN) and 1.4% (ResNet-8) of the "
            "classifier outputs would be one LSB off. TFLite's optimized kernels round differently "
            "again (the optimized `CONV_2D` rounds once; XNNPACK matches neither form exactly), so "
            "a bit-exact claim names the kernel.", "",
            "Inputs are uniform random int8 (`export.py`, seeds 1, 2, 3), not audio features or "
            "images: bit-exactness does not depend on the data, and the cycle counts depend only on "
            "the shapes. The model's `mem_latency`, FIFO and queue depths are the defaults; no panel "
            "buffer. Host costs are counts, not a host simulation.", ""]
    return "\n".join(out)


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("-o", "--out", type=Path, default=HERE / "results.md")
    args = ap.parse_args(argv)
    text = report()
    args.out.write_text(text)
    print(text)
    if "NO:" in text:
        raise SystemExit("mismatch against TFLite")


if __name__ == "__main__":
    main()
