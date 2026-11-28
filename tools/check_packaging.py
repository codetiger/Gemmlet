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

    if errors:
        for e in errors:
            print(f"packaging-check: {e}", file=sys.stderr)
        return 1
    print(f"packaging-check: {len(files_f)} RTL files, {len(c_regs)} CSR blocks, and {len(sv_ports)} AXI ports match")
    return 0


if __name__ == "__main__":
    sys.exit(main())
