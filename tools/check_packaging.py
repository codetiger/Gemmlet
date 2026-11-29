#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 Harishankar Narayanan
# SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
"""Verify that commercial EDA/IP packaging collateral matches RTL and C headers (`T6.7`).

Checks:
  1. `gemmlet.core` (FuseSoC), `Bender.yml`, and `hw/gemmlet_axi.xml` (IP-XACT) list the exact
     compile-ordered RTL source files from `rtl/files.f`.
  2. `hw/gemmlet.rdl` (SystemRDL 2.0), `hw/gemmlet.svd` (CMSIS-SVD), and `hw/gemmlet_axi.xml`
     register offsets match `GML_REG_*` in `sw/gml.h` and `rtl/core/gml_regs.sv`.
  3. `hw/gemmlet_axi.xml` `<ipxact:ports>` matches every top-level port of `rtl/adapters/gml_top_axi.sv`.
  4. `hw/devicetree/gemmlet,gml-1.yaml` and `hw/devicetree/gemmlet.dtsi` match Chipyard's
     `"gemmlet,gml-1"` compatible string.
  5. Register bit fields: every field of `hw/gemmlet.rdl` (LSB, width, name) equals `hw/gemmlet.svd`'s;
     the read layout of `HW_CONFIG`, `STATUS`, `IRQ_EN`, `IRQ_STATUS`, `HW_CONFIG2`, `HW_CONFIG3` and
     `MEM_ATTR` in `gml_regs.sv` / `gml_attr_regs.sv` puts a non-constant value exactly on each RDL
     field and nowhere else; and every field `sw/gml.c` decodes (`(hw >> n) & mask`) or `sw/gml.h`
     defines (`GML_STATUS_*`, `GML_CTRL_*`, `GML_MEM_ATTR`) is an RDL field. IP-XACT lists registers
     without fields, so it has only the offset check.
"""
from __future__ import annotations

import re
import sys
import xml.etree.ElementTree as ET
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
IPXACT_NS = {"ipxact": "http://www.accellera.org/XMLSchema/IPXACT/1685-2014"}


def parse_c_regs() -> dict[str, int]:
    text = (ROOT / "sw" / "gml.h").read_text()
    regs = {}
    for m in re.finditer(r"^#define\s+GML_REG_([A-Z0-9_]+)\s+(0x[0-9A-Fa-f]+)u\b", text, re.M):
        regs[m.group(1)] = int(m.group(2), 16)
    regs["CFG"] = 0x040
    return regs


def parse_rdl_regs() -> dict[str, int]:
    text = (ROOT / "hw" / "gemmlet.rdl").read_text()
    regs = {}
    for m in re.finditer(r"}\s*([A-Z0-9_]+)(?:\[[^\]]+\])?\s*@\s*(0x[0-9A-Fa-f]+)", text):
        regs[m.group(1)] = int(m.group(2), 16)
    return regs


Field = tuple[int, int, str]          # (lsb, width, name)


def parse_rdl_fields() -> dict[str, list[Field]]:
    """Fields per register: `} NAME[msb:lsb]` inside each `reg { ... } REG @ offset` block."""
    text = re.sub(r"//[^\n]*", "", (ROOT / "hw" / "gemmlet.rdl").read_text())
    regs: dict[str, list[Field]] = {}
    for chunk in re.split(r"\breg\s*\{", text)[1:]:
        end = re.search(r"\}\s*([A-Z0-9_]+)(?:\[[^\]]+\])?\s*@\s*0x", chunk)
        assert end, "gemmlet.rdl: register block without a name"
        body = chunk[:end.start()]
        fields = [(int(lsb), int(msb) - int(lsb) + 1, name)
                  for name, msb, lsb in re.findall(r"\}\s*([A-Z0-9_]+)\[(\d+):(\d+)\]", body)]
        regs[end.group(1)] = sorted(fields)
    return regs


def parse_svd_fields() -> dict[str, list[Field]]:
    tree = ET.parse(ROOT / "hw" / "gemmlet.svd")
    regs: dict[str, list[Field]] = {}
    for reg in tree.findall(".//peripheral/registers/register"):
        fields = [(int(f.findtext("bitOffset", "0")), int(f.findtext("bitWidth", "0")), f.findtext("name", ""))
                  for f in reg.findall("fields/field")]
        # a register without <fields> is one 32-bit value
        regs[reg.findtext("name", "").split("[")[0]] = sorted(fields) or [(0, 32, "")]
    return regs


def concat_layout(expr: str, widths: dict[str, int]) -> list[tuple[int, int, bool]]:
    """`{a, b, ...}` (MSB first) -> (lsb, width, is_zero) per element. Widths come from size
    casts (`8'(x)`), sized literals (`3'd0`), `widths` for named signals, else 1 (a flag)."""
    parts, depth, cur = [], 0, ""
    for ch in expr.strip()[1:-1]:
        depth += ch in "({"
        depth -= ch in ")}"
        if ch == "," and depth == 0:
            parts.append(cur.strip())
            cur = ""
        else:
            cur += ch
    parts.append(cur.strip())
    out, lsb = [], 0
    for part in reversed(parts):
        m = re.fullmatch(r"(\d+)'(?:([dhb])([0-9A-Fa-f_]+)|\((.*)\))", part, re.S)
        if m:
            # only a zero literal is a reserved gap; a constant 1 is a field that is always set
            width = int(m.group(1))
            const = m.group(3) is not None and int(m.group(3), {"d": 10, "h": 16, "b": 2}[m.group(2)]) == 0
        else:
            width, const = widths.get(part, 1), False
        out.append((lsb, width, const))
        lsb += width
    assert lsb == 32, f"concatenation is {lsb} bits, not 32: {expr}"
    return out


def parse_rtl_layouts() -> dict[str, list[tuple[int, int, bool]]]:
    regs_sv = (ROOT / "rtl" / "core" / "gml_regs.sv").read_text()
    attr_sv = (ROOT / "rtl" / "adapters" / "gml_attr_regs.sv").read_text()
    widths = {"err_code_i": 4, "irq_en_q": 3, "irq_st_q": 3}

    def local(text: str, name: str) -> str:
        m = re.search(rf"localparam logic \[\d+:0\] {name}\s*=\s*(\{{.*?\}});", text, re.S)
        assert m, f"{name} not found"
        return m.group(1)

    def rd(addr: str) -> str:
        m = re.search(rf"12'h{addr}: rdata_q <= (\{{.*?\}});", regs_sv)
        assert m, f"gml_regs.sv: read of 0x{addr} not found"
        return m.group(1)

    out = {name: concat_layout(local(regs_sv, name), widths) for name in ("HW_CONFIG", "HW_CONFIG2")}
    out["STATUS"] = concat_layout(rd("00C"), widths)
    out["IRQ_EN"] = concat_layout(rd("010"), widths)
    out["IRQ_STATUS"] = concat_layout(rd("014"), widths)
    # HW_CONFIG3: gml_regs owns [3:0], gml_attr_regs ORs in [10:4]
    own = concat_layout(local(regs_sv, "HW_CONFIG3"), widths)
    axi = concat_layout(local(attr_sv, "CFG3_BITS"), widths)
    out["HW_CONFIG3"] = [e for e in own if not e[2]] + [e for e in axi if not e[2]]
    # MEM_ATTR: the reset value's layout ({AXREGION, AXQOS, AXCACHE, 1'b0, AXPROT}), 16 bits wide
    out["MEM_ATTR"] = concat_layout("{16'd0, " + local(attr_sv, "ATTR_RST")[1:], widths)
    return out


def parse_c_fields() -> list[tuple[str, str, int, int]]:
    """(source, register, lsb, width) for each field the driver decodes or defines."""
    c_src = (ROOT / "sw" / "gml.c").read_text()
    h_src = (ROOT / "sw" / "gml.h").read_text()
    var = {"hw": "HW_CONFIG", "hw2": "HW_CONFIG2", "hw3": "HW_CONFIG3", "st": "STATUS"}
    out = []
    for m in re.finditer(r"\((hw[23]?|st) >> (\d+)\) & (0x[0-9A-Fa-f]+)u", c_src):
        out.append(("gml.c", var[m.group(1)], int(m.group(2)), int(m.group(3), 16).bit_length()))
    for m in re.finditer(r"\b(hw[23]?) & (0x[0-9A-Fa-f]+)u", c_src):
        out.append(("gml.c", var[m.group(1)], 0, int(m.group(2), 16).bit_length()))
    for reg in ("STATUS", "CTRL"):
        for m in re.finditer(rf"#define GML_{reg}_\w+\s+(0x[0-9A-Fa-f]+)u", h_src):
            v = int(m.group(1), 16)
            out.append(("gml.h", reg, (v & -v).bit_length() - 1, 1))
    mem = re.search(r"#define GML_MEM_ATTR\(.*?\n(?:.*\\\n)*.*", h_src)
    assert mem, "gml.h: GML_MEM_ATTR not found"
    for mask, shift in re.findall(r"& (0x[0-9A-Fa-f]+)u\)(?: << (\d+))?", mem.group(0)):
        out.append(("gml.h GML_MEM_ATTR", "MEM_ATTR", int(shift or 0), int(mask, 16).bit_length()))
    return out


def check_fields(errors: list[str]) -> int:
    rdl = parse_rdl_fields()
    n = sum(len(f) for f in rdl.values())
    # SVD: same fields, LSB, width and name (RDL's PROG_WORDS_F is named after the parameter it
    # reports); the SVD may split a single 32-bit RDL value (ID into REV and MAGIC)
    for reg, svd in parse_svd_fields().items():
        want = rdl.get(reg)
        if want is None:
            errors.append(f"hw/gemmlet.svd: register {reg} not in gemmlet.rdl")
            continue
        if len(want) == 1 and want[0][:2] == (0, 32):
            spans = [(lsb, w) for lsb, w, _ in svd]
            if sum(w for _, w in spans) != 32 or any(a + w != b for (a, w), (b, _) in zip(spans, spans[1:])):
                errors.append(f"hw/gemmlet.svd: {reg} fields {svd} do not tile gemmlet.rdl's [31:0]")
            continue
        norm = [(lsb, w, name.removesuffix("_F")) for lsb, w, name in want]
        if svd != norm:
            errors.append(f"hw/gemmlet.svd: {reg} fields {svd} != gemmlet.rdl {norm}")
    # RTL read layout: zeros exactly where the RDL has no field, and each other element is one
    # RDL field or several whole adjacent ones (irq_en_q[2:0] carries DONE, ERROR, BUS_ERR)
    for reg, layout in parse_rtl_layouts().items():
        live = sorted((lsb, w) for lsb, w, zero in layout if not zero)
        want = sorted((lsb, w) for lsb, w, _ in rdl[reg])
        inside = {e: [f for f in want if f[0] >= e[0] and f[0] + f[1] <= e[0] + e[1]] for e in live}
        if (any(sum(w for _, w in fs) != e[1] for e, fs in inside.items())
                or sorted(f for fs in inside.values() for f in fs) != want):
            errors.append(f"RTL {reg} read layout {live} != gemmlet.rdl fields {want}")
    # driver: every decoded or defined field is an RDL field
    for src, reg, lsb, w in parse_c_fields():
        if (lsb, w) not in {(f[0], f[1]) for f in rdl[reg]}:
            errors.append(f"sw/{src}: {reg}[{lsb + w - 1}:{lsb}] is not a gemmlet.rdl field")
    return n


def parse_svd_regs() -> dict[str, int]:
    tree = ET.parse(ROOT / "hw" / "gemmlet.svd")
    regs = {}
    for reg in tree.findall(".//peripheral/registers/register"):
        name = reg.findtext("name", "").split("[")[0]
        off = int(reg.findtext("addressOffset", "0"), 16)
        regs[name] = off
    return regs


def parse_ipxact() -> tuple[dict[str, int], list[tuple[str, str]], list[str]]:
    tree = ET.parse(ROOT / "hw" / "gemmlet_axi.xml")
    regs = {}
    for reg in tree.findall(".//ipxact:addressBlock/ipxact:register", IPXACT_NS):
        name = reg.findtext("ipxact:name", "", IPXACT_NS)
        off = int(reg.findtext("ipxact:addressOffset", "0", IPXACT_NS), 16)
        regs[name] = off
    ports = []
    for p in tree.findall(".//ipxact:model/ipxact:ports/ipxact:port", IPXACT_NS):
        pname = p.findtext("ipxact:name", "", IPXACT_NS)
        pdir = p.findtext("ipxact:wire/ipxact:direction", "", IPXACT_NS)
        ports.append((pname, pdir))
    files = [f.text.removeprefix("../") for f in tree.findall(".//ipxact:fileSet/ipxact:file/ipxact:name", IPXACT_NS)
             if f.text]
    return regs, ports, files


def parse_sv_ports(sv_path: Path) -> list[tuple[str, str]]:
    text = sv_path.read_text()
    # Strip `else ... `endif duplicate branch of GML_NO_PORT_DEFAULTS so each port is counted once
    text = re.sub(r"`else\b.*?`endif", "`endif", text, flags=re.S)
    m = re.search(r"module\s+gml_top_axi\b.*?\)\s*\((.*?)\);", text, flags=re.S)
    assert m, "gml_top_axi port list not found"
    ports = []
    for line in m.group(1).splitlines():
        line = line.split("//")[0].strip()
        pm = re.match(r"^(input|output)\s+logic(?:\s*\[[^\]]+\])?\s+([a-zA-Z0-9_]+)", line)
        if pm:
            ports.append((pm.group(2), "in" if pm.group(1) == "input" else "out"))
    return ports


def parse_yaml_list(path: Path) -> list[str]:
    return [m.group(1) for m in re.finditer(r"^\s*-\s+(rtl/\S+\.sv)\s*$", path.read_text(), re.M)]


def main() -> int:
    errors: list[str] = []
    files_f = [ln.strip() for ln in (ROOT / "rtl" / "files.f").read_text().splitlines() if ln.strip()]

    # 1. File lists in FuseSoC, Bender, and IP-XACT
    fusesoc_files = parse_yaml_list(ROOT / "gemmlet.core")
    bender_files = parse_yaml_list(ROOT / "Bender.yml")
    ipx_regs, ipx_ports, ipx_files = parse_ipxact()
    for label, got in (("gemmlet.core", fusesoc_files), ("Bender.yml", bender_files), ("hw/gemmlet_axi.xml", ipx_files)):
        if got != files_f:
            errors.append(f"{label}: RTL file list differs from rtl/files.f")

    # 2. Register map consistency across sw/gml.h, SystemRDL, CMSIS-SVD, and IP-XACT
    c_regs = parse_c_regs()
    rdl_regs = parse_rdl_regs()
    svd_regs = parse_svd_regs()
    for label, got in (("hw/gemmlet.rdl", rdl_regs), ("hw/gemmlet.svd", svd_regs), ("hw/gemmlet_axi.xml", ipx_regs)):
        if got != c_regs:
            errors.append(f"{label}: register map {got} != sw/gml.h {c_regs}")

    # Every register offset is decoded by gml_regs.sv or, for the AXI-only MEM_ATTR / MEM_USER, by
    # gml_attr_regs.sv (gml_top_axi)
    decoders = {"rtl/core/gml_regs.sv": ("12'h034",),
                "rtl/adapters/gml_attr_regs.sv": ("12'h034", "12'h038", "12'h03c")}
    for rel, offsets in decoders.items():
        text = (ROOT / rel).read_text().lower()
        for hex_off in offsets:
            if hex_off not in text:
                errors.append(f"{rel}: missing offset {hex_off}")

    # 3. IP-XACT port list vs gml_top_axi.sv
    sv_ports = parse_sv_ports(ROOT / "rtl" / "adapters" / "gml_top_axi.sv")
    if ipx_ports != sv_ports:
        errors.append(f"hw/gemmlet_axi.xml: ports {ipx_ports} != gml_top_axi.sv {sv_ports}")

    # 4. DeviceTree compatible string
    for dt_rel in ("hw/devicetree/gemmlet,gml-1.yaml", "hw/devicetree/gemmlet.dtsi"):
        if "gemmlet,gml-1" not in (ROOT / dt_rel).read_text():
            errors.append(f"{dt_rel}: missing compatible 'gemmlet,gml-1'")

    # 5. Register bit fields across the RDL, SVD, RTL read layout and driver
    n_fields = check_fields(errors)

    if errors:
        for e in errors:
            print(f"packaging-check: {e}", file=sys.stderr)
        return 1
    print(f"packaging-check: {len(files_f)} RTL files, {len(c_regs)} CSR blocks, {n_fields} register fields, "
          f"and {len(sv_ports)} AXI ports match")
    return 0


if __name__ == "__main__":
    sys.exit(main())
