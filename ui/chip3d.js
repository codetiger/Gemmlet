// SPDX-FileCopyrightText: 2026 Harishankar Narayanan
// SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
/**
 * Next-Generation Hybrid Procedural Solid-Manifold + MRT Deferred PBR WebGL 2.0 Silicon Renderer
 *
 * Renders 100% of post-route OpenROAD `6_final.def` silicon across the entire visible screen with
 * zero distance/spotlight cutoffs and zero coplanar overlap Z-fighting for both ASAP7 (7nm FinFET)
 * and Sky130HD (130nm Planar CMOS) at strict 1:1 physical scale:
 *   - Hybrid Procedural Solid Geometry (Web Worker off-thread synthesis):
 *       1. Metal Layers (M1–M7 / li1–met5 + 1.5M via landing collars + cell pin islands + FOLLOWPIN
 *          rails + PDN straps + I/O pin cutouts) are boolean-unioned & perpendicular-trimmed into
 *          100% disjoint, zero-overlap Damascene copper solids with seamless joint bevels.
 *       2. Vertical Tungsten Via & Contact Shafts (V0–V6) butt flush between solid metal plates
 *          as smooth-shaded CCW instanced plugs (stretching cleanly in 0 ms on Stack Explode).
 *       3. Nanoscale Transistors (77k FinFET / 65k Planar CMOS cells) use carved non-overlapping
 *          CCW saddle-gate manifold templates with Shallow Trench Isolation (STI) margins.
 *   - High-Throughput Zero-Overdraw GPU Pipeline:
 *       - Hardware Backface Culling (`gl.CULL_FACE` / `GL_CCW`) across all passes (-50% tris).
 *       - Tight View-Space AABB `[near, far]` + `DEPTH_COMPONENT32F` (>1,000× depth precision).
 *       - Single-Pass 3-Target MRT G-Buffer (1 geometry submission per moving camera frame, cached
 *         at 0 ms when camera & stack are stationary, including during RTL cycle playback).
 *       - Fixed-1.0 32-Sample Hemisphere SSAO + Separable 5+5 Cross-Bilateral Blur (cached).
 *       - Zero-Overdraw Fullscreen Cook-Torrance GGX PBR + 9-Tap PCF Shadow + Toksvig Specular AA
 *         + Sub-Pixel Luma FXAA 3.11 + ACES Filmic Tone Mapping.
 */
(function () {
  "use strict";

  const MODULE_META = [
    { id: 0,  key: "mac_bank0",  short: "Bank X",   name: "Accumulator Bank X (u_array.v0)",          rgb: [0.51, 0.79, 0.58], hex: "#81c995" },
    { id: 1,  key: "mac_bank1",  short: "Bank Y",   name: "Accumulator Bank Y (u_array.v1)",          rgb: [0.95, 0.55, 0.51], hex: "#f28b82" },
    { id: 2,  key: "mac_prod",   short: "9×9 MUL",  name: "9×9 Multipliers & Prod Reg (u_array)",     rgb: [0.77, 0.54, 0.98], hex: "#c58af9" },
    { id: 3,  key: "qa_fifo",    short: "QA FIFO",  name: "QA Operand FIFO (u_qa)",                   rgb: [0.54, 0.71, 0.97], hex: "#8ab4f8" },
    { id: 4,  key: "qb_fifo",    short: "QB FIFO",  name: "QB Operand FIFO (u_qb)",                   rgb: [0.99, 0.84, 0.39], hex: "#fdd663" },
    { id: 5,  key: "mac_cmd_q",  short: "MAC CmdQ", name: "MAC Command Queue (u_macq)",               rgb: [0.84, 0.68, 0.98], hex: "#d7aefb" },
    { id: 6,  key: "stream_eng", short: "Stream",   name: "Stream Engine & Tags (u_stream)",          rgb: [0.47, 0.85, 0.93], hex: "#78d9ec" },
    { id: 7,  key: "frontend",   short: "FrontEnd", name: "Front-End Decoder & Loops (u_fe)",         rgb: [0.99, 0.89, 0.58], hex: "#fde293" },
    { id: 8,  key: "drain_unit", short: "Drain",    name: "Drain Sequencer & Staging (u_drain)",      rgb: [0.96, 0.68, 0.66], hex: "#f6aea9" },
    { id: 9,  key: "regs_prog",  short: "HostRegs", name: "Host Regs & 64B Program Buf (u_regs)",     rgb: [0.66, 0.85, 0.71], hex: "#a8dab5" },
    { id: 10, key: "core_ctrl",  short: "Ctrl/B1",  name: "Beat-1 Latches & MAC Ctrl (u_core)",       rgb: [0.75, 0.62, 0.96], hex: "#bfa0f5" },
    { id: 11, key: "clock_tree", short: "CTS/ICG",  name: "CTS Clock Tree & Substrate Fill",          rgb: [0.52, 0.82, 0.88], hex: "#85d1e0" },
  ];

  // Strict 1:1 physical layer stacks (in µm, 1 world unit = 1.000 µm identically across X, Y, and Z)
  const PLATFORM_STACKS = {
    asap7: {
      techScale: 1.0,
      logoCenterUm: [58.89, 3.10],
      v0Geom: [0.084, 0.1856, 0.019], // [z0_um (flush on HKMG gate top), height_um (flush to M1 bottom), diam_um]
      groups: [
        { slot: 0, id: "sub",  short: "Substrate", name: "SUBSTRATE", desc: "Monocrystalline Silicon Wafer", color: "#3b4659", zRef: -0.06 },
        { slot: 1, id: "diff", short: "Diff/Fins", name: "DIFFUSION", desc: "N+/P+ Active & 7nm SiGe Fins",  color: "#e06d3b", zRef: 0.025 },
        { slot: 2, id: "poly", short: "Poly Gate", name: "POLY GATE", desc: "HKMG Saddle Gates (54nm CPP)",  color: "#f2c15a", zRef: 0.062 },
        { slot: 3, id: "cont", short: "Contacts",  name: "CONTACT",   desc: "Tungsten Trench & V0 Pillars",  color: "#cbd5e1", zRef: 0.160 },
        { slot: 4, id: "m1",   short: "M1 Local",  name: "METAL 1",   desc: "Cell Pin Islands & VDD/VSS",    color: "#67d4ff", zRef: 0.288 },
        { slot: 5, id: "m2",   short: "M2 (E-W)",  name: "METAL 2",   desc: "Horizontal Copper Routing",     color: "#f09a67", zRef: 0.363 },
        { slot: 6, id: "m3",   short: "M3 (N-S)",  name: "METAL 3",   desc: "Vertical Copper Routing",       color: "#e58954", zRef: 0.439 },
        { slot: 7, id: "m4",   short: "M4 (E-W)",  name: "METAL 4",   desc: "Horizontal Bus Interconnect",   color: "#f3aa6b", zRef: 0.520 },
        { slot: 8, id: "m5",   short: "M5 (N-S)",  name: "METAL 5",   desc: "Vertical Clock & Array Spine",  color: "#f6bc77", zRef: 0.621 },
        { slot: 9, id: "m67",  short: "M6–M7",     name: "METAL 6–7", desc: "Top Copper Straps & Global",    color: "#fad18c", zRef: 0.800 },
      ],
      // [z0_um, thickness_um, min_width_um, stack_slot]
      metals: [
        [0.2696, 0.036, 0.018, 4], // M1 (N-S)
        [0.3452, 0.036, 0.018, 5], // M2 (E-W)
        [0.4208, 0.036, 0.018, 6], // M3 (N-S)
        [0.4964, 0.048, 0.024, 7], // M4 (E-W)
        [0.5972, 0.048, 0.024, 8], // M5 (N-S)
        [0.6980, 0.064, 0.032, 9], // M6 (E-W)
        [0.8324, 0.064, 0.032, 9], // M7 (N-S)
      ],
    },
    sky130hd: {
      techScale: 8.8,
      logoCenterUm: [516.9, 17.8],
      v0Geom: [0.380, 0.3499, 0.170], // [z0_um (flush on poly top), height_um (flush to li1 bottom), diam_um]
      groups: [
        { slot: 0, id: "sub",  short: "Substrate", name: "SUBSTRATE", desc: "P-Silicon Wafer & N-Wells",     color: "#3b4659", zRef: -0.45 },
        { slot: 1, id: "diff", short: "Diffusion", name: "DIFFUSION", desc: "Planar N+/P+ Active Regions",   color: "#e06d3b", zRef: 0.090 },
        { slot: 2, id: "poly", short: "Poly Gate", name: "POLY GATE", desc: "150nm Polysilicon Gates",       color: "#f2c15a", zRef: 0.280 },
        { slot: 3, id: "cont", short: "licon",     name: "CONTACT",   desc: "Tungsten licon1 Contacts",      color: "#cbd5e1", zRef: 0.540 },
        { slot: 4, id: "m1",   short: "li1 Local", name: "LOCAL LI1", desc: "TiN Local Interconnect",        color: "#67d4ff", zRef: 0.780 },
        { slot: 5, id: "m2",   short: "met1 (X)",  name: "METAL 1",   desc: "Horizontal Routing & Rails",    color: "#f09a67", zRef: 1.350 },
        { slot: 6, id: "m3",   short: "met2 (Y)",  name: "METAL 2",   desc: "Vertical Interconnect",         color: "#e58954", zRef: 1.980 },
        { slot: 7, id: "m4",   short: "met3 (X)",  name: "METAL 3",   desc: "Horizontal Bus Routing",        color: "#f3aa6b", zRef: 3.000 },
        { slot: 8, id: "m5",   short: "met4 (Y)",  name: "METAL 4",   desc: "Vertical Clock & PDN Straps",   color: "#f6bc77", zRef: 4.240 },
        { slot: 9, id: "m67",  short: "met5 PDN",  name: "METAL 5",   desc: "Thick Top Metal & Power",       color: "#fad18c", zRef: 5.795 },
      ],
      metals: [
        [0.7299, 0.100, 0.170, 4], // li1  (Y)
        [1.1699, 0.360, 0.140, 5], // met1 (X)
        [1.7999, 0.360, 0.140, 6], // met2 (Y)
        [2.5799, 0.845, 0.300, 7], // met3 (X)
        [3.8149, 0.845, 0.300, 8], // met4 (Y)
        [5.1649, 1.260, 1.600, 9], // met5 (X)
      ],
    },
  };

  const FOV_RAD = (42 * Math.PI) / 180;
  const TAN_HALF_FOV = Math.tan(FOV_RAD * 0.5);
  const TILE_N = 6;
  const CELL_GATE_BUCKETS = [3, 5, 9];
  const INST_FLOATS = 8; // 32 bytes per instance

  // ===========================================================================
  // MATRIX & FRUSTUM MATH
  // ===========================================================================
  function mat4Mul(a, b) {
    const o = new Float32Array(16);
    for (let i = 0; i < 4; i++) {
      const a0 = a[i], a1 = a[i + 4], a2 = a[i + 8], a3 = a[i + 12];
      o[i]      = a0 * b[0]  + a1 * b[1]  + a2 * b[2]  + a3 * b[3];
      o[i + 4]  = a0 * b[4]  + a1 * b[5]  + a2 * b[6]  + a3 * b[7];
      o[i + 8]  = a0 * b[8]  + a1 * b[9]  + a2 * b[10] + a3 * b[11];
      o[i + 12] = a0 * b[12] + a1 * b[13] + a2 * b[14] + a3 * b[15];
    }
    return o;
  }

  function mat4Invert(m) {
    const inv = new Float32Array(16);
    inv[0]  =  m[5]*m[10]*m[15] - m[5]*m[11]*m[14] - m[9]*m[6]*m[15] + m[9]*m[7]*m[14] + m[13]*m[6]*m[11] - m[13]*m[7]*m[10];
    inv[4]  = -m[4]*m[10]*m[15] + m[4]*m[11]*m[14] + m[8]*m[6]*m[15] - m[8]*m[7]*m[14] - m[12]*m[6]*m[11] + m[12]*m[7]*m[10];
    inv[8]  =  m[4]*m[9]*m[15]  - m[4]*m[11]*m[13] - m[8]*m[5]*m[15] + m[8]*m[7]*m[13] + m[12]*m[5]*m[11] - m[12]*m[7]*m[9];
    inv[12] = -m[4]*m[9]*m[14]  + m[4]*m[10]*m[13] + m[8]*m[5]*m[14] - m[8]*m[6]*m[13] - m[12]*m[5]*m[10] + m[12]*m[6]*m[9];
    inv[1]  = -m[1]*m[10]*m[15] + m[1]*m[11]*m[14] + m[9]*m[2]*m[15] - m[9]*m[3]*m[14] - m[13]*m[2]*m[11] + m[13]*m[3]*m[10];
    inv[5]  =  m[0]*m[10]*m[15] - m[0]*m[11]*m[14] - m[8]*m[2]*m[15] + m[8]*m[3]*m[14] + m[12]*m[2]*m[11] - m[12]*m[3]*m[10];
    inv[9]  = -m[0]*m[9]*m[15]  + m[0]*m[11]*m[13] + m[8]*m[1]*m[15] - m[8]*m[3]*m[13] - m[12]*m[1]*m[11] + m[12]*m[3]*m[9];
    inv[13] =  m[0]*m[9]*m[14]  - m[0]*m[10]*m[13] - m[8]*m[1]*m[14] + m[8]*m[2]*m[13] + m[12]*m[1]*m[10] - m[12]*m[2]*m[9];
    inv[2]  =  m[1]*m[6]*m[15]  - m[1]*m[7]*m[14]  - m[5]*m[2]*m[15] + m[5]*m[3]*m[14] + m[13]*m[2]*m[7]  - m[13]*m[3]*m[6];
    inv[6]  = -m[0]*m[6]*m[15]  + m[0]*m[7]*m[14]  + m[4]*m[2]*m[15] - m[4]*m[3]*m[14] - m[12]*m[2]*m[7]  + m[12]*m[3]*m[6];
    inv[10] =  m[0]*m[5]*m[15]  - m[0]*m[7]*m[13]  - m[4]*m[1]*m[15] + m[4]*m[3]*m[13] + m[12]*m[1]*m[7]  - m[12]*m[3]*m[5];
    inv[14] = -m[0]*m[5]*m[14]  + m[0]*m[6]*m[13]  + m[4]*m[1]*m[14] - m[4]*m[2]*m[13] - m[12]*m[1]*m[6]  + m[12]*m[2]*m[5];
    inv[3]  = -m[1]*m[6]*m[11]  + m[1]*m[7]*m[10]  + m[5]*m[2]*m[11] - m[5]*m[3]*m[10] - m[9]*m[2]*m[7]   + m[9]*m[3]*m[6];
    inv[7]  =  m[0]*m[6]*m[11]  - m[0]*m[7]*m[10]  - m[4]*m[2]*m[11] + m[4]*m[3]*m[10] + m[8]*m[2]*m[7]   - m[8]*m[3]*m[6];
    inv[11] = -m[0]*m[5]*m[11]  + m[0]*m[7]*m[9]   + m[4]*m[1]*m[11] - m[4]*m[3]*m[9]  - m[8]*m[1]*m[7]   + m[8]*m[3]*m[5];
    inv[15] =  m[0]*m[5]*m[10]  - m[0]*m[6]*m[9]   - m[4]*m[1]*m[10] + m[4]*m[2]*m[9]  + m[8]*m[1]*m[6]   - m[8]*m[2]*m[5];
    const det = m[0]*inv[0] + m[1]*inv[4] + m[2]*inv[8] + m[3]*inv[12];
    const id = det !== 0 ? 1.0 / det : 1.0;
    for (let i = 0; i < 16; i++) inv[i] *= id;
    return inv;
  }

  function mat4Persp(fov, asp, near, far) {
    const f = 1.0 / Math.tan(fov * 0.5), nf = 1.0 / (near - far);
    return new Float32Array([
      f / asp, 0, 0, 0,
      0, f, 0, 0,
      0, 0, (far + near) * nf, -1,
      0, 0, 2 * far * near * nf, 0,
    ]);
  }

  function mat4Ortho(l, r, b, t, n, f) {
    return new Float32Array([
      2 / (r - l), 0, 0, 0,
      0, 2 / (t - b), 0, 0,
      0, 0, -2 / (f - n), 0,
      -(r + l) / (r - l), -(t + b) / (t - b), -(f + n) / (f - n), 1,
    ]);
  }

  function mat4LookAt(eye, ctr, up) {
    let zx = eye[0] - ctr[0], zy = eye[1] - ctr[1], zz = eye[2] - ctr[2];
    let l = Math.hypot(zx, zy, zz) || 1;
    zx /= l; zy /= l; zz /= l;
    let xx = up[1] * zz - up[2] * zy;
    let xy = up[2] * zx - up[0] * zz;
    let xz = up[0] * zy - up[1] * zx;
    l = Math.hypot(xx, xy, xz) || 1;
    xx /= l; xy /= l; xz /= l;
    const yx = zy * xz - zz * xy;
    const yy = zz * xx - zx * xz;
    const yz = zx * xy - zy * xx;
    return new Float32Array([
      xx, yx, zx, 0,
      xy, yy, zy, 0,
      xz, yz, zz, 0,
      -(xx * eye[0] + xy * eye[1] + xz * eye[2]),
      -(yx * eye[0] + yy * eye[1] + yz * eye[2]),
      -(zx * eye[0] + zy * eye[1] + zz * eye[2]),
      1,
    ]);
  }

  function camBasis(yaw, pitch) {
    const cp = Math.cos(pitch), sp = Math.sin(pitch);
    const cy = Math.cos(yaw),   sy = Math.sin(yaw);
    return {
      fwd:   [cp * cy, cp * sy, sp],
      right: [sy, -cy, 0],
      up:    [-sp * cy, -sp * sy, cp],
    };
  }

  function eyeFromState(piv, yaw, pitch, dist) {
    const { fwd } = camBasis(yaw, pitch);
    return [piv[0] - fwd[0] * dist, piv[1] - fwd[1] * dist, piv[2] - fwd[2] * dist];
  }

  function extractFrustumPlanes(m) {
    const planes = new Float32Array(24);
    const setPlane = (off, a, b, c, d) => {
      const invL = 1.0 / (Math.hypot(a, b, c) || 1.0);
      planes[off]     = a * invL;
      planes[off + 1] = b * invL;
      planes[off + 2] = c * invL;
      planes[off + 3] = d * invL;
    };
    setPlane(0,  m[3] + m[0], m[7] + m[4], m[11] + m[8],  m[15] + m[12]);
    setPlane(4,  m[3] - m[0], m[7] - m[4], m[11] - m[8],  m[15] - m[12]);
    setPlane(8,  m[3] + m[1], m[7] + m[5], m[11] + m[9],  m[15] + m[13]);
    setPlane(12, m[3] - m[1], m[7] - m[5], m[11] - m[9],  m[15] - m[13]);
    setPlane(16, m[3] + m[2], m[7] + m[6], m[11] + m[10], m[15] + m[14]);
    setPlane(20, m[3] - m[2], m[7] - m[6], m[11] - m[10], m[15] - m[14]);
    return planes;
  }

  function aabbIntersectsFrustum(planes, x0, y0, z0, x1, y1, z1) {
    for (let p = 0; p < 24; p += 4) {
      const a = planes[p], b = planes[p + 1], c = planes[p + 2], d = planes[p + 3];
      const px = a >= 0 ? x1 : x0;
      const py = b >= 0 ? y1 : y0;
      const pz = c >= 0 ? z1 : z0;
      if (a * px + b * py + c * pz + d < 0) return false;
    }
    return true;
  }

  function computeTightNearFar(view, hx, hy, z0, z1, ts) {
    let minD = 1e18, maxD = -1e18;
    const xs = [-hx, hx], ys = [-hy, hy], zs = [z0, z1];
    for (let ix = 0; ix < 2; ix++) {
      for (let iy = 0; iy < 2; iy++) {
        for (let iz = 0; iz < 2; iz++) {
          const d = -(view[2] * xs[ix] + view[6] * ys[iy] + view[10] * zs[iz] + view[14]);
          if (d < minD) minD = d;
          if (d > maxD) maxD = d;
        }
      }
    }
    const nearPlane = Math.max(0.005 * ts, minD * 0.82);
    const farPlane  = Math.max(nearPlane + 2.0 * ts, maxD * 1.08);
    return [nearPlane, farPlane];
  }

  function packRgbaRough(r, g, b, rough) {
    const ri = Math.max(0, Math.min(255, (r * 255 + 0.5) | 0));
    const gi = Math.max(0, Math.min(255, (g * 255 + 0.5) | 0));
    const bi = Math.max(0, Math.min(255, (b * 255 + 0.5) | 0));
    const ai = Math.max(0, Math.min(255, (rough * 255 + 0.5) | 0));
    return ((ri | (gi << 8) | (bi << 16) | (ai << 24)) >>> 0);
  }

  // Bits [0..3]: slotLo, [4..7]: slotHi, [8..12]: matId, [13..17]: modEnc (mod+1),
  // Bit 19: twoCut, [20..22]: loIdx, [23..26]: connectedEndMask (-X, +X, -Y, +Y)
  function packMetaBits(slotLo, slotHi, matId, modId, twoCut, loIdx, connMask) {
    return (
      ((slotLo & 15) |
      ((slotHi & 15) << 4) |
      ((matId & 31) << 8) |
      (((modId + 1) & 31) << 13) |
      ((twoCut ? 1 : 0) << 19) |
      ((loIdx & 7) << 20) |
      (((connMask || 0) & 15) << 23)) >>> 0
    );
  }

  // ===========================================================================
  // STRICTLY COUNTER-CLOCKWISE (GL_CCW) MANIFOLD MESH TEMPLATES
  // ===========================================================================
  class MeshBuilder {
    constructor() {
      this.verts = [];
      this.indices = [];
    }

    addVert(px, py, pz, nx, ny, nz, pk, pa, pb, pc) {
      const idx = (this.verts.length / 10) | 0;
      this.verts.push(px, py, pz, nx, ny, nz, pk, pa, pb, pc);
      return idx;
    }

    addQuad(i0, i1, i2, i3) {
      this.indices.push(i0, i1, i2, i0, i2, i3);
    }

    // Strict GL_CCW box; omitBottom skips -Z face when sitting flush on opaque substrate/layer
    addBox(cx, cy, z0, sx, sy, z1, pk, pa, pb, pc, bevelAmt, omitBottom) {
      const hx = sx * 0.5, hy = sy * 0.5;
      const x0 = cx - hx, x1 = cx + hx;
      const y0 = cy - hy, y1 = cy + hy;
      const bv = bevelAmt || 0.0;
      const zMid = (z0 + z1) * 0.5;
      const emitFace = (p0, p1, p2, p3, nx, ny, nz) => {
        const pushC = (pt) => {
          let vx = nx, vy = ny, vz = nz;
          if (bv > 0.0) {
            const sxn = pt[0] > cx ? 1 : -1;
            const syn = pt[1] > cy ? 1 : -1;
            const szn = pt[2] > zMid ? 1 : -1;
            vx += (1 - Math.abs(nx)) * sxn * bv;
            vy += (1 - Math.abs(ny)) * syn * bv;
            vz += (1 - Math.abs(nz)) * szn * bv;
            const l = Math.hypot(vx, vy, vz) || 1;
            vx /= l; vy /= l; vz /= l;
          }
          return this.addVert(pt[0], pt[1], pt[2], vx, vy, vz, pk, pa, pb, pc);
        };
        this.addQuad(pushC(p0), pushC(p1), pushC(p2), pushC(p3));
      };

      emitFace([x0, y0, z1], [x1, y0, z1], [x1, y1, z1], [x0, y1, z1],  0,  0,  1); // +Z
      if (!omitBottom) {
        emitFace([x0, y0, z0], [x0, y1, z0], [x1, y1, z0], [x1, y0, z0],  0,  0, -1); // -Z
      }
      emitFace([x0, y0, z0], [x1, y0, z0], [x1, y0, z1], [x0, y0, z1],  0, -1,  0); // -Y
      emitFace([x0, y1, z0], [x0, y1, z1], [x1, y1, z1], [x1, y1, z0],  0,  1,  0); // +Y
      emitFace([x1, y0, z0], [x1, y1, z0], [x1, y1, z1], [x1, y0, z1],  1,  0,  0); // +X
      emitFace([x0, y0, z0], [x0, y0, z1], [x0, y1, z1], [x0, y1, z0], -1,  0,  0); // -X
    }

    // Strict GL_CCW smooth-normal tapered tungsten shaft
    addShaft(cx, cy, z0, rx, ry, z1, segs, pk, pa, pb, stretchFlag, withTopCap) {
      const botTap = 0.92, topTap = 1.05;
      const pcBot = stretchFlag > 0 ? 0.0 : -1.0;
      const pcTop = stretchFlag > 0 ? 1.0 : -1.0;
      const botRing = [];
      const topRing = [];
      for (let i = 0; i < segs; i++) {
        const a = ((i + 0.5) / segs) * Math.PI * 2.0;
        const ca = Math.cos(a), sa = Math.sin(a);
        const nl = Math.hypot(ca, sa, 0.12);
        const nx = ca / nl, ny = sa / nl, nz = 0.12 / nl;
        botRing.push(this.addVert(cx + ca * rx * botTap, cy + sa * ry * botTap, z0, nx, ny, nz, pk, pa, pb, pcBot));
        topRing.push(this.addVert(cx + ca * rx * topTap, cy + sa * ry * topTap, z1, nx, ny, nz, pk, pa, pb, pcTop));
      }
      for (let i = 0; i < segs; i++) {
        const j = (i + 1) % segs;
        this.addQuad(botRing[i], botRing[j], topRing[j], topRing[i]);
      }
      if (withTopCap) {
        const cTop = this.addVert(cx, cy, z1, 0, 0, 1, pk, pa, pb, pcTop);
        const capRing = [];
        for (let i = 0; i < segs; i++) {
          const a = ((i + 0.5) / segs) * Math.PI * 2.0;
          capRing.push(this.addVert(cx + Math.cos(a) * rx * topTap, cy + Math.sin(a) * ry * topTap, z1, 0, 0, 1, pk, pa, pb, pcTop));
        }
        for (let i = 0; i < segs; i++) {
          this.indices.push(cTop, capRing[i], capRing[(i + 1) % segs]);
        }
      }
    }

    finish() {
      return {
        verts: new Float32Array(this.verts),
        indices: new Uint16Array(this.indices),
      };
    }
  }

  function buildUnitBoxMesh() {
    const mb = new MeshBuilder();
    mb.addBox(0, 0, -0.5, 1, 1, 0.5, 0, 0, 0, 0, 0.0, false);
    return mb.finish();
  }

  function buildLogoCylMesh() {
    const mb = new MeshBuilder();
    mb.addShaft(0, 0, -0.5, 0.5, 0.5, 0.5, 8, 0, 1, 0, 0, true);
    return mb.finish();
  }

  // Pure Flush-Butted Inter-Metal Via Shaft (V2..V6: pads are boolean-unioned into M_lo & M_hi!)
  function buildViaShaftMesh() {
    const mb = new MeshBuilder();
    mb.addShaft(0, 0, -0.5, 0.5, 0.5, 0.5, 6, 1, 3, 0, 0, false);
    return mb.finish();
  }

  // Pure Flush-Butted V1 + V0 Dual Shaft Stack (M1 pin & M2 pad are boolean-unioned into M1 & M2!)
  function buildV1V0StackMesh() {
    const mb = new MeshBuilder();
    mb.addShaft(0, 0, -0.5, 0.5, 0.5, 0.5, 6, 1, 3, 0, 0, false); // sub 3: V1/L1M1 Tungsten Shaft
    mb.addShaft(0, 0, -0.5, 0.5, 0.5, 0.5, 6, 1, 5, 0, 0, true);  // sub 5: V0/licon Tungsten Contact + Cap
    return mb.finish();
  }

  // Carved Non-Overlapping Saddle-Gate Transistor Manifold Template (strictly GL_CCW, zero negative scale!)
  function buildCellTemplateMesh(nGates, isAsap7, isFlippedRow) {
    const mb = new MeshBuilder();
    const flip = isFlippedRow ? -1.0 : 1.0;

    if (isAsap7) {
      const cpp = 0.054, refW = nGates * cpp, refH = 0.270;
      const uDiffW = Math.max(0.76, 1.0 - 0.032 / refW);
      const uFinH = 0.009 / refH;
      const uPitch = 0.027 / refH;
      const uGateW = 0.018 / refW;
      const uLisdW = 0.016 / refW;

      // 1. STI-Inset Active Silicon Bed (z: 0.000 -> 0.010, omit buried -Z bottom face)
      mb.addBox(0, 0, 0.0, 0.91, 0.80, 0.010, 2, 1, 1, -1.0, 0.14, true);

      // 2. 6 × 3D SiGe FinFET Fins sitting FLUSH on top of bed (z: 0.010 -> 0.048, zero overlap!)
      for (const fo of [-uPitch, 0.0, uPitch]) {
        mb.addBox(0,  0.24 + fo, 0.010, uDiffW, uFinH, 0.048, 2, 1, 2, -1.0, 0.24, true);
        mb.addBox(0, -0.24 + fo, 0.010, uDiffW, uFinH, 0.048, 2, 1, 2, -1.0, 0.24, true);
      }

      // 3. Carved HKMG Saddle Gates: top bridge (z: 0.048 -> 0.084) + center pillar between PMOS/NMOS fins!
      for (let gi = 0; gi < nGates; gi++) {
        const ux = -0.5 + (gi + 0.5) / nGates;
        if ((gi === 0 || gi === nGates - 1) && nGates >= 3) {
          mb.addBox(ux, 0, 0.048, uGateW * 0.80, 0.84, 0.068, 2, 2, 33, -1.0, 0.20, false);
          mb.addBox(ux, 0, 0.010, uGateW * 0.80, 0.20, 0.048, 2, 2, 33, -1.0, 0.16, true);
        } else if (gi === 1 && nGates >= 5) {
          mb.addBox(ux,  0.24 * flip, 0.048, uGateW, 0.38, 0.084, 2, 2, 3, -1.0, 0.22, false);
          mb.addBox(ux, -0.24 * flip, 0.048, uGateW, 0.38, 0.084, 2, 2, 3, -1.0, 0.22, false);
        } else {
          mb.addBox(ux, 0, 0.048, uGateW, 0.82, 0.084, 2, 2, 3, -1.0, 0.22, false);
          mb.addBox(ux, 0, 0.010, uGateW, 0.20, 0.048, 2, 2, 3, -1.0, 0.18, true);
        }
      }

      // 4. Tungsten LISD Source/Drain Trench Bars sitting FLUSH on fins between gates (z: 0.048 -> 0.112)
      const stp = nGates > 6 ? 2 : 1;
      for (let si = 1; si < nGates; si += stp) {
        const sx = -0.5 + si / nGates;
        const vy = ((si & 1) === 0 ? 0.24 : -0.24) * flip;
        mb.addBox(sx, vy, 0.048, uLisdW, 0.36, 0.112, 2, 3, 4, -1.0, 0.20, true);
      }
    } else {
      // Sky130HD 130nm Planar CMOS: strictly non-overlapping vertical Z stack (0..0.06 -> 0.06..0.19 -> 0.19..0.38 -> 0.19..0.728)
      const cpp = 0.480, refW = nGates * cpp, refH = 2.720;
      const uDiffW = Math.max(0.75, 1.0 - 0.28 / refW);
      const uGateW = 0.150 / refW;
      const rx = (0.170 / refW) * 0.5, ry = (0.170 / refH) * 0.5;
      const pY = 0.24 * flip, nY = -0.24 * flip;

      mb.addBox(0, 0, 0.0, 0.91, 0.80, 0.06, 2, 1, 1, -1.0, 0.14, true);
      mb.addBox(0, pY, 0.06, uDiffW, 0.37, 0.19, 2, 1, 2, -1.0, 0.20, true);
      mb.addBox(0, nY, 0.06, uDiffW, 0.25, 0.19, 2, 1, 2, -1.0, 0.20, true);

      for (let gi = 0; gi < nGates; gi++) {
        const ux = -0.5 + (gi + 0.5) / nGates;
        mb.addBox(ux, 0, 0.19, uGateW, 0.80, 0.38, 2, 2, 3, -1.0, 0.22, false);
      }

      const stp = nGates > 6 ? 2 : 1;
      for (let si = 1; si < nGates; si += stp) {
        const sx = -0.5 + si / nGates;
        mb.addShaft(sx, pY, 0.19, rx, ry, 0.728, 6, 2, 3, 4, 1.0, true);
        mb.addShaft(sx, nY, 0.19, rx, ry, 0.728, 6, 2, 3, 4, 1.0, true);
      }
    }
    return mb.finish();
  }

  // ===========================================================================
  // PROCEDURAL 2D BOOLEAN TRACK-UNION + PERPENDICULAR TRIM SOLID SYNTHESIZER
  // Runs inside a parallel Web Worker (with automatic in-process fallback).
  // ===========================================================================
  function synthesizeDisjointCopperPayload(job) {
    const {
      isAsap7, dieW, dieH, metals, umPerQ,
      nw, nv, wFlag, wFix, wC0, wLen, vFlag, vX, vY,
      pdnList, railList, pinList, logoBoxes,
    } = job;

    const S = isAsap7 ? 2000 : 200; // 0.5 nm (ASAP7) / 5 nm (Sky130HD) exact integer grid
    const invS = 1.0 / S;
    const ox = dieW * 0.5, oy = dieH * 0.5;
    const nLayers = metals.length;

    // Each layer holds:
    //   Htracks: Map<key = yc * 65536 + hw, number[]>  ([x0, x1, ...])
    //   Vtracks: Map<key = xc * 65536 + hw, number[]>  ([y0, y1, ...])
    //   cutouts: number[]                              ([x0, y0, x1, y1, ...] for pins & gold logo M1)
    const Htracks = Array.from({ length: nLayers }, () => new Map());
    const Vtracks = Array.from({ length: nLayers }, () => new Map());
    const cutouts = Array.from({ length: nLayers }, () => []);

    const pushTrack = (map, fix, hw, a, b) => {
      if (b <= a || hw <= 0) return;
      const key = fix * 65536 + hw;
      let arr = map.get(key);
      if (!arr) { arr = []; map.set(key, arr); }
      arr.push(a, b);
    };

    // 1. Cutouts for I/O Pins and `codetiger.in` 24k Gold M1 Decap Cells (prevents any rail/wire overlap!)
    for (let i = 0; i < pinList.length; i += 5) {
      const pl = pinList[i] | 0;
      if (pl >= 0 && pl < nLayers) {
        cutouts[pl].push(
          Math.round(pinList[i + 1] * S), Math.round(pinList[i + 2] * S),
          Math.round(pinList[i + 3] * S), Math.round(pinList[i + 4] * S)
        );
      }
    }
    for (let i = 0; i < logoBoxes.length; i += 4) {
      cutouts[0].push(
        Math.round(logoBoxes[i] * S), Math.round(logoBoxes[i + 1] * S),
        Math.round(logoBoxes[i + 2] * S), Math.round(logoBoxes[i + 3] * S)
      );
    }

    // 2. Global PDN Straps + Standard-Cell Row FOLLOWPIN Power Rails
    const ingestSpanList = (flat) => {
      for (let i = 0; i < flat.length; i += 6) {
        const x1 = flat[i], y1 = flat[i + 1], x2 = flat[i + 2], y2 = flat[i + 3], wUm = flat[i + 4];
        const li = Math.min(nLayers - 1, Math.max(0, flat[i + 5] | 0));
        const hw = Math.max(1, Math.round(wUm * 0.5 * S));
        const dx = Math.abs(x2 - x1), dy = Math.abs(y2 - y1);
        if (dx >= dy) {
          const yc = Math.round((y1 + y2) * 0.5 * S);
          pushTrack(Htracks[li], yc, hw, Math.round(Math.min(x1, x2) * S), Math.round(Math.max(x1, x2) * S));
        } else {
          const xc = Math.round((x1 + x2) * 0.5 * S);
          pushTrack(Vtracks[li], xc, hw, Math.round(Math.min(y1, y2) * S), Math.round(Math.max(y1, y2) * S));
        }
      }
    };
    ingestSpanList(pdnList);
    ingestSpanList(railList);

    // 3. 100% of Routed Wires
    for (let i = 0; i < nw; i++) {
      const fl = wFlag[i];
      const li = Math.min(fl >> 1, nLayers - 1);
      const isV = (fl & 1) === 1;
      const hw = Math.max(1, Math.round(metals[li][2] * 0.5 * S));
      const fx = Math.round(wFix[i] * umPerQ * S);
      const c0 = Math.round(wC0[i] * umPerQ * S);
      const c1 = c0 + Math.round(wLen[i] * umPerQ * S);
      pushTrack(isV ? Vtracks[li] : Htracks[li], fx, hw, c0 - hw, c1 + hw);
    }

    // 4. 100% of Via Bottom & Top Line-On-Line Enclosures + M1/li1 Cell Pin Islands
    // Preferred vertical parity is (li % 2 === 0) on both ASAP7 (M1,M3,M5,M7) and Sky130HD (li1,met2,met4)
    for (let i = 0; i < nv; i++) {
      const fl = vFlag[i];
      const lo = fl & 7;
      if (lo + 1 >= nLayers) continue;
      const two = ((fl >> 3) & 3) >= 1;
      const vx = Math.round(vX[i] * umPerQ * S);
      const vy = Math.round(vY[i] * umPerQ * S);
      for (let step = 0; step < 2; step++) {
        const li = lo + step;
        const w = metals[li][2];
        const hw = Math.max(1, Math.round(w * 0.5 * S));
        const ext = li === 0
          ? Math.round(w * 2.02 * S)
          : Math.round(w * (two ? 1.15 : 0.78) * S);
        if ((li & 1) === 0) pushTrack(Vtracks[li], vx, hw, vy - ext, vy + ext);
        else                pushTrack(Htracks[li], vy, hw, vx - ext, vx + ext);
      }
    }

    const merge1D = (pairs) => {
      const n = pairs.length >> 1;
      if (n <= 1) return pairs;
      const idx = new Int32Array(n);
      for (let i = 0; i < n; i++) idx[i] = i;
      idx.sort((a, b) => pairs[2 * a] - pairs[2 * b]);
      const out = [pairs[2 * idx[0]], pairs[2 * idx[0] + 1]];
      for (let k = 1; k < n; k++) {
        const a = pairs[2 * idx[k]], b = pairs[2 * idx[k] + 1];
        const last = out.length - 1;
        if (a <= out[last]) {
          if (b > out[last]) out[last] = b;
        } else {
          out.push(a, b);
        }
      }
      return out;
    };

    // Subtract interval [ca, cb] from array of [a, b, mask] triples; sets connected-end bit on cut ends!
    const subtractIntervalWithMask = (segs, ca, cb, bitStart, bitEnd) => {
      const next = [];
      for (let s = 0; s < segs.length; s += 3) {
        const a = segs[s], b = segs[s + 1], m = segs[s + 2];
        if (cb <= a || ca >= b) {
          next.push(a, b, m);
        } else {
          if (a < ca) next.push(a, ca, m | bitEnd);
          if (cb < b) next.push(cb, b, m | bitStart);
        }
      }
      return next;
    };

    // Per-tile collectors for Upper (li>=3), Mid (li 1..2), FEOL (li 0), plus global long spans
    const nTiles = TILE_N * TILE_N;
    const invTileW = TILE_N / dieW, invTileH = TILE_N / dieH;
    const longThreshUm = (dieW / TILE_N) * 0.85;
    const colWire = packRgbaRough(0.90, 0.72, 0.58, 0.17);

    const makeGrowBuf = (cap) => ({
      count: 0,
      cap,
      buf: new ArrayBuffer(cap * 32),
      f32: null,
      u32: null,
    });
    const initViews = (g) => { g.f32 = new Float32Array(g.buf); g.u32 = new Uint32Array(g.buf); return g; };
    const pushInst = (g, cx, cy, z0, sx, sy, sz, col, meta) => {
      if (g.count >= g.cap) {
        g.cap *= 2;
        const nb = new ArrayBuffer(g.cap * 32);
        new Uint8Array(nb).set(new Uint8Array(g.buf));
        g.buf = nb; g.f32 = new Float32Array(nb); g.u32 = new Uint32Array(nb);
      }
      const o = g.count * 8;
      g.f32[o] = cx; g.f32[o + 1] = cy; g.f32[o + 2] = z0; g.f32[o + 3] = sx;
      g.f32[o + 4] = sy; g.f32[o + 5] = sz;
      g.u32[o + 6] = col; g.u32[o + 7] = meta;
      g.count++;
    };

    const globUpper = initViews(makeGrowBuf(2048));
    const globMid   = initViews(makeGrowBuf(2048));
    const tileUpper = Array.from({ length: nTiles }, () => initViews(makeGrowBuf(1500)));
    const tileMid   = Array.from({ length: nTiles }, () => initViews(makeGrowBuf(7500)));
    const tileFeol  = Array.from({ length: nTiles }, () => initViews(makeGrowBuf(4500)));
    const tileBounds = new Float32Array(nTiles * 12); // [ub0..3, mb0..3, fb0..3] per tile
    for (let ti = 0; ti < nTiles; ti++) {
      const tx = ti % TILE_N, ty = (ti / TILE_N) | 0;
      const x0 = (tx / TILE_N) * dieW - ox, x1 = ((tx + 1) / TILE_N) * dieW - ox;
      const y0 = (ty / TILE_N) * dieH - oy, y1 = ((ty + 1) / TILE_N) * dieH - oy;
      for (let s = 0; s < 3; s++) {
        const b = ti * 12 + s * 4;
        tileBounds[b] = x0; tileBounds[b + 1] = y0; tileBounds[b + 2] = x1; tileBounds[b + 3] = y1;
      }
    }

    const emitSolidRect = (li, x0i, y0i, x1i, y1i, connMask) => {
      if (x1i <= x0i || y1i <= y0i) return;
      const L = metals[li];
      const sx = (x1i - x0i) * invS;
      const sy = (y1i - y0i) * invS;
      const umCx = (x0i + x1i) * 0.5 * invS;
      const umCy = (y0i + y1i) * 0.5 * invS;
      const cx = umCx - ox, cy = umCy - oy;
      const meta = packMetaBits(L[3], L[3], li === 0 ? 5 : (6 + li), -1, false, li, connMask);

      if (Math.max(sx, sy) > longThreshUm) {
        pushInst(li >= 3 ? globUpper : globMid, cx, cy, L[0], sx, sy, L[1], colWire, meta);
        return;
      }
      const tx = Math.max(0, Math.min(TILE_N - 1, (umCx * invTileW) | 0));
      const ty = Math.max(0, Math.min(TILE_N - 1, (umCy * invTileH) | 0));
      const ti = ty * TILE_N + tx;
      const slab = li >= 3 ? 0 : (li >= 1 ? 1 : 2);
      const bo = ti * 12 + slab * 4;
      const hx = sx * 0.5, hy = sy * 0.5;
      if (cx - hx < tileBounds[bo])     tileBounds[bo]     = cx - hx;
      if (cy - hy < tileBounds[bo + 1]) tileBounds[bo + 1] = cy - hy;
      if (cx + hx > tileBounds[bo + 2]) tileBounds[bo + 2] = cx + hx;
      if (cy + hy > tileBounds[bo + 3]) tileBounds[bo + 3] = cy + hy;
      const dst = slab === 0 ? tileUpper[ti] : (slab === 1 ? tileMid[ti] : tileFeol[ti]);
      pushInst(dst, cx, cy, L[0], sx, sy, L[1], colWire, meta);
    };

    // 5. Execute Disjoint Union + Wide-Rail Deduplication + Perpendicular Butt-Trimming per Layer
    for (let li = 0; li < nLayers; li++) {
      const stdHw = Math.max(1, Math.round(metals[li][2] * 0.5 * S));
      const cuts = cutouts[li];

      // Gather H tracks sorted widest-first so wide power rails dominate overlapping parallel stubs
      const hEntries = [];
      for (const [key, pairs] of Htracks[li]) {
        const hw = key & 65535;
        const yc = Math.round((key - hw) / 65536);
        hEntries.push({ yc, hw, m: merge1D(pairs) });
      }
      hEntries.sort((a, b) => b.hw - a.hw || a.yc - b.yc);

      const wideH = []; // [y0, y1, x0, x1]
      for (let c = 0; c < cuts.length; c += 4) {
        wideH.push(cuts[c + 1], cuts[c + 3], cuts[c], cuts[c + 2]);
      }
      let wideHSorted = false;
      let whMaxSpan = 0;

      const sortWideBy0 = (arr) => {
        const cnt = (arr.length / 4) | 0;
        const ord = new Int32Array(cnt);
        for (let i = 0; i < cnt; i++) ord[i] = i;
        ord.sort((a, b) => arr[4 * a] - arr[4 * b]);
        const copy = new Int32Array(arr.length);
        let mSpan = 0;
        for (let i = 0; i < cnt; i++) {
          const o = ord[i] * 4, d = i * 4;
          copy[d] = arr[o]; copy[d + 1] = arr[o + 1]; copy[d + 2] = arr[o + 2]; copy[d + 3] = arr[o + 3];
          if (copy[d + 1] - copy[d] > mSpan) mSpan = copy[d + 1] - copy[d];
        }
        for (let i = 0; i < copy.length; i++) arr[i] = copy[i];
        return mSpan;
      };

      const hRectsRaw = []; // [y0, y1, x0, x1, mask]
      for (let e = 0; e < hEntries.length; e++) {
        const { yc, hw, m } = hEntries[e];
        const y0 = yc - hw, y1 = yc + hw;
        const isWide = hw > stdHw + 2;
        if (!isWide && !wideHSorted) {
          whMaxSpan = sortWideBy0(wideH);
          wideHSorted = true;
        }
        for (let i = 0; i < m.length; i += 2) {
          let segs = [m[i], m[i + 1], 0];
          if (isWide) {
            for (let c = 0; c < cuts.length; c += 4) {
              if (cuts[c + 3] > y0 && cuts[c + 1] < y1) {
                segs = subtractIntervalWithMask(segs, cuts[c], cuts[c + 2], 1, 2);
                if (segs.length === 0) break;
              }
            }
          } else if (wideH.length > 0) {
            const cnt = (wideH.length / 4) | 0;
            let lo = 0, hi = cnt;
            const tgt = y0 - whMaxSpan;
            while (lo < hi) {
              const mid = (lo + hi) >> 1;
              if (wideH[mid * 4] < tgt) lo = mid + 1;
              else hi = mid;
            }
            for (let k = lo; k < cnt && wideH[k * 4] < y1; k++) {
              const w = k * 4;
              if (wideH[w + 1] > y0) {
                segs = subtractIntervalWithMask(segs, wideH[w + 2], wideH[w + 3], 1, 2);
                if (segs.length === 0) break;
              }
            }
          }
          for (let s = 0; s < segs.length; s += 3) {
            hRectsRaw.push(y0, y1, segs[s], segs[s + 1], segs[s + 2]);
            if (isWide) wideH.push(y0, y1, segs[s], segs[s + 1]);
          }
        }
      }

      // Sort all finalized H rects + cutouts by y0 for O(log N) binary-search subtraction against V!
      const nh = (hRectsRaw.length / 5) | 0;
      const nCut = (cuts.length / 4) | 0;
      const nObs = nh + nCut;
      const obsOrder = new Int32Array(nObs);
      const tmpY0 = new Int32Array(nObs);
      for (let i = 0; i < nh; i++) {
        obsOrder[i] = i;
        tmpY0[i] = hRectsRaw[i * 5];
        emitSolidRect(li, hRectsRaw[i * 5 + 2], hRectsRaw[i * 5], hRectsRaw[i * 5 + 3], hRectsRaw[i * 5 + 1], hRectsRaw[i * 5 + 4]);
      }
      for (let i = 0; i < nCut; i++) {
        obsOrder[nh + i] = nh + i;
        tmpY0[nh + i] = cuts[i * 4 + 1];
      }
      obsOrder.sort((a, b) => tmpY0[a] - tmpY0[b]);

      const oY0 = new Int32Array(nObs), oY1 = new Int32Array(nObs);
      const oX0 = new Int32Array(nObs), oX1 = new Int32Array(nObs);
      let maxSpanY = 0;
      for (let i = 0; i < nObs; i++) {
        const idx = obsOrder[i];
        if (idx < nh) {
          const o = idx * 5;
          oY0[i] = hRectsRaw[o]; oY1[i] = hRectsRaw[o + 1]; oX0[i] = hRectsRaw[o + 2]; oX1[i] = hRectsRaw[o + 3];
        } else {
          const o = (idx - nh) * 4;
          oY0[i] = cuts[o + 1]; oY1[i] = cuts[o + 3]; oX0[i] = cuts[o]; oX1[i] = cuts[o + 2];
        }
        if (oY1[i] - oY0[i] > maxSpanY) maxSpanY = oY1[i] - oY0[i];
      }

      // Process V tracks widest-first, subtracting wide V overlaps AND all H obstacles -> 100% disjoint!
      const vEntries = [];
      for (const [key, pairs] of Vtracks[li]) {
        const hw = key & 65535;
        const xc = Math.round((key - hw) / 65536);
        vEntries.push({ xc, hw, m: merge1D(pairs) });
      }
      vEntries.sort((a, b) => b.hw - a.hw || a.xc - b.xc);

      const wideV = [];
      let wideVSorted = false;
      let wvMaxSpan = 0;
      for (let e = 0; e < vEntries.length; e++) {
        const { xc, hw, m } = vEntries[e];
        const vx0 = xc - hw, vx1 = xc + hw;
        const isWide = hw > stdHw + 2;
        if (!isWide && !wideVSorted) {
          wvMaxSpan = sortWideBy0(wideV);
          wideVSorted = true;
        }
        for (let i = 0; i < m.length; i += 2) {
          const vy0 = m[i], vy1 = m[i + 1];
          let segs = [vy0, vy1, 0];

          if (!isWide && wideV.length > 0) {
            const cnt = (wideV.length / 4) | 0;
            let lo = 0, hi = cnt;
            const tgt = vx0 - wvMaxSpan;
            while (lo < hi) {
              const mid = (lo + hi) >> 1;
              if (wideV[mid * 4] < tgt) lo = mid + 1;
              else hi = mid;
            }
            for (let k = lo; k < cnt && wideV[k * 4] < vx1; k++) {
              const w = k * 4;
              if (wideV[w + 1] > vx0) {
                segs = subtractIntervalWithMask(segs, wideV[w + 2], wideV[w + 3], 4, 8);
                if (segs.length === 0) break;
              }
            }
          }
          if (isWide) wideV.push(vx0, vx1, vy0, vy1);
          if (segs.length === 0) continue;

          // Binary search first obstacle with oY0 >= vy0 - maxSpanY (bits 4 = -Y south, 8 = +Y north)
          let lo = 0, hi = nObs;
          const target = vy0 - maxSpanY;
          while (lo < hi) {
            const mid = (lo + hi) >> 1;
            if (oY0[mid] < target) lo = mid + 1;
            else hi = mid;
          }
          for (let k = lo; k < nObs && oY0[k] < vy1; k++) {
            if (oY1[k] <= vy0 || oX1[k] <= vx0 || oX0[k] >= vx1) continue;
            segs = subtractIntervalWithMask(segs, oY0[k], oY1[k], 4, 8);
            if (segs.length === 0) break;
          }

          for (let s = 0; s < segs.length; s += 3) {
            emitSolidRect(li, vx0, segs[s], vx1, segs[s + 1], segs[s + 2]);
          }
        }
      }
    }

    const trim = (g) => g.buf.slice(0, g.count * 32);
    const out = {
      globUpper: trim(globUpper),
      globMid:   trim(globMid),
      tileUpper: tileUpper.map(trim),
      tileMid:   tileMid.map(trim),
      tileFeol:  tileFeol.map(trim),
      tileBounds,
    };
    return out;
  }

  // Create singleton background Web Worker from function source (falls back cleanly on file:// or Node)
  let _solidWorker = null;
  let _solidWorkerSeq = 1;
  const _solidCallbacks = new Map();

  function runSolidSynthesizerAsync(job) {
    if (typeof Worker !== "undefined" && typeof Blob !== "undefined" && typeof URL !== "undefined") {
      try {
        if (!_solidWorker) {
          const src = `
            const TILE_N = ${TILE_N};
            const packRgbaRough = ${packRgbaRough.toString()};
            const packMetaBits = ${packMetaBits.toString()};
            const synthesizeDisjointCopperPayload = ${synthesizeDisjointCopperPayload.toString()};
            self.onmessage = function(e) {
              const { id, job } = e.data;
              const res = synthesizeDisjointCopperPayload(job);
              const transfers = [res.globUpper, res.globMid, res.tileBounds.buffer, ...res.tileUpper, ...res.tileMid, ...res.tileFeol];
              self.postMessage({ id, res }, transfers);
            };
          `;
          const url = URL.createObjectURL(new Blob([src], { type: "application/javascript" }));
          _solidWorker = new Worker(url);
          _solidWorker.onmessage = (e) => {
            const cb = _solidCallbacks.get(e.data.id);
            if (cb) {
              _solidCallbacks.delete(e.data.id);
              cb(e.data.res);
            }
          };
        }
        const id = _solidWorkerSeq++;
        return new Promise((resolve) => {
          _solidCallbacks.set(id, resolve);
          _solidWorker.postMessage({ id, job });
        });
      } catch (_err) {
        _solidWorker = null;
      }
    }
    return Promise.resolve(synthesizeDisjointCopperPayload(job));
  }

  // Direct TypedArray Instance Collector
  class InstanceWriter {
    constructor(cap) {
      this.count = 0;
      this.cap = Math.max(16, cap | 0);
      this.buf = new ArrayBuffer(this.cap * 32);
      this.f32 = new Float32Array(this.buf);
      this.u32 = new Uint32Array(this.buf);
    }

    _grow() {
      this.cap = Math.max(this.cap * 2, this.count + 64);
      const nb = new ArrayBuffer(this.cap * 32);
      new Uint8Array(nb).set(new Uint8Array(this.buf));
      this.buf = nb;
      this.f32 = new Float32Array(nb);
      this.u32 = new Uint32Array(nb);
    }

    push(cx, cy, z0, sx, sy, sz, rgbaU32, metaU32) {
      if (this.count >= this.cap) this._grow();
      const o = this.count * INST_FLOATS;
      const f = this.f32, u = this.u32;
      f[o]     = cx;
      f[o + 1] = cy;
      f[o + 2] = z0;
      f[o + 3] = sx;
      f[o + 4] = sy;
      f[o + 5] = sz;
      u[o + 6] = rgbaU32;
      u[o + 7] = metaU32;
      this.count++;
    }

    byteView() {
      return new Uint8Array(this.buf, 0, this.count * 32);
    }
  }

  async function decompressDetailBundle(detailObj) {
    if (!detailObj || !detailObj.packed_deflate_b64) return null;
    if (detailObj._decoded) return detailObj._decoded;
    if (typeof DecompressionStream === "undefined") return null;

    const binStr = atob(detailObj.packed_deflate_b64);
    const compBytes = new Uint8Array(binStr.length);
    for (let i = 0; i < binStr.length; i++) compBytes[i] = binStr.charCodeAt(i);

    const ds = new DecompressionStream("deflate");
    const stream = new Blob([compBytes]).stream().pipeThrough(ds);
    const ab = await new Response(stream).arrayBuffer();

    const dv = new DataView(ab);
    const nw = dv.getUint32(0, true);
    const nv = dv.getUint32(4, true);

    let off = 8;
    const wFlag = new Uint8Array(ab, off, nw); off += nw;
    const wDfix = new Uint16Array(ab.slice(off, off + nw * 2)); off += nw * 2;
    const wC0   = new Uint16Array(ab.slice(off, off + nw * 2)); off += nw * 2;
    const wLen  = new Uint16Array(ab.slice(off, off + nw * 2)); off += nw * 2;

    const vFlag = new Uint8Array(ab, off, nv); off += nv;
    const vDx   = new Uint16Array(ab.slice(off, off + nv * 2)); off += nv * 2;
    const vY    = new Uint16Array(ab.slice(off, off + nv * 2));

    const wFix = wDfix;
    let prevF = -1, curFix = 0;
    for (let i = 0; i < nw; i++) {
      if (wFlag[i] !== prevF) {
        curFix = wFix[i];
        prevF = wFlag[i];
      } else {
        curFix = (curFix + wFix[i]) & 0xffff;
        wFix[i] = curFix;
      }
    }

    const vX = vDx;
    let prevVF = -1, curVX = 0;
    for (let i = 0; i < nv; i++) {
      if (vFlag[i] !== prevVF) {
        curVX = vX[i];
        prevVF = vFlag[i];
      } else {
        curVX = (curVX + vX[i]) & 0xffff;
        vX[i] = curVX;
      }
    }

    detailObj._decoded = {
      nw, nv,
      umPerQ: detailObj.um_per_q,
      wFlag, wFix, wC0, wLen,
      vFlag, vX, vY,
      rows: detailObj.rows || [],
      pdnRails: detailObj.pdn_rails || [],
    };
    return detailObj._decoded;
  }

  // ===========================================================================
  // MAIN RENDERER CLASS
  // ===========================================================================
  class Chip3DRenderer {
    constructor(canvas, onHoverCallback, onSyncCallback) {
      this.canvas = canvas;
      this.calloutSvg = document.getElementById("chip3d-callouts");
      this.sectionEl = document.getElementById("section-chip3d");
      this.onHover = onHoverCallback;
      this.onSync = onSyncCallback;
      this.gl = canvas.getContext("webgl2", { antialias: false, alpha: false, depth: false, powerPreference: "high-performance" });

      this.chipData = null;
      this.decodedDetail = null;
      this.solidPayload = null;
      this.viewMode = "city";
      this.palette = 0;
      this.explodeNorm = 0.0;
      this.goalExplodeNorm = 0.0;
      this.peelSlot = 9;
      this.stretchVias = 1.0;
      this.highlightMod = -1;
      this.visSlots = new Array(10).fill(true);
      this.visMask = 0x3ff;

      this.live = false;
      this.actTarget = new Float32Array(MODULE_META.length);
      this.actLevel = new Float32Array(MODULE_META.length);
      this._lastNow = 0;

      this.cam = {
        pivot: [0, 0, 0.4],
        yaw: 1.12,
        pitch: -0.58,
        dist: 145,
        goalPivot: [0, 0, 0.4],
        goalYaw: 1.12,
        goalPitch: -0.58,
        goalDist: 145,
        pos: [-60, -110, 80],
        baseSpeedAsap7: 6.0,
      };

      this._sceneGen = 0;
      this._shadowKey = "";
      this._gbufKey = "";
      this._keyboardActive = false;

      this.substrateBatches = [];
      this.globalUpperBatches = [];
      this.globalMidBatches = [];
      this.tiles = [];

      if (this.gl) {
        this._initWebGL2();
      }
      this._bindEvents();
      this._startLoop();
    }

    stackDef() {
      const plat = (this.chipData && this.chipData.platform) || "asap7";
      return PLATFORM_STACKS[plat] || PLATFORM_STACKS.asap7;
    }

    techScale() {
      return this.stackDef().techScale;
    }

    flySpeedUmPerSec() {
      return this.cam.baseSpeedAsap7 * this.techScale();
    }

    _updateVisMask() {
      let m = 0;
      for (let i = 0; i < 10; i++) {
        if (this.visSlots[i]) m |= (1 << i);
      }
      this.visMask = m;
    }

    _dieFrame() {
      const die = this.chipData.die;
      const ox = die.width_um * 0.5;
      const oy = die.height_um * 0.5;
      return {
        ox, oy,
        w: die.width_um,
        h: die.height_um,
        X: (um) => um - ox,
        Y: (um) => um - oy,
      };
    }

    _initWebGL2() {
      const gl = this.gl;

      // Unified Strictly-CCW Vertex Shader Body shared by Shadow Pass & Single-Pass MRT G-Buffer
      const COMMON_VS_DECL = `
        layout(location = 0) in vec3 aPos;
        layout(location = 1) in vec3 aNormal;
        layout(location = 2) in vec4 aPart;
        layout(location = 3) in vec4 iGeom0;
        layout(location = 4) in vec2 iSize;
        layout(location = 5) in uvec2 iMeta;

        uniform vec4 uMetals[7];
        uniform vec3 uV0Geom;
        uniform float uExplode;
        uniform float uTechScale;
        uniform float uPeel;
        uniform float uStretchVias;
        uniform int uVisMask;
      `;

      const COMMON_VS_BODY = `
        uint mBits = iMeta.y;
        int peelI = int(uPeel + 0.1);
        float gapUm = uExplode * uTechScale;

        int slotLo   = int(mBits & 15u);
        int slotHi   = int((mBits >> 4u) & 15u);
        int matId    = int((mBits >> 8u) & 31u);
        int modId    = int((mBits >> 13u) & 31u) - 1;
        int connMask = int((mBits >> 23u) & 15u);

        vec3 worldPos = vec3(0.0, 0.0, -99999.0);
        vec3 outNorm = aNormal;
        vec3 boxLocal = aPos;
        vec3 boxScale = vec3(-1.0);
        float tintScale = 1.0;
        bool vis = false;

        if (aPart.x < 0.5) {
          // Mode 0: Disjoint Solid Copper Strip, Substrate, Pin, Fill, or 24k Gold Logo
          bool isSpan = (slotHi > slotLo);
          bool visLo = (slotLo <= peelI) && (((uVisMask >> slotLo) & 1) != 0);
          bool visHi = (slotHi <= peelI) && (((uVisMask >> slotHi) & 1) != 0);
          float t = aPos.z + 0.5;
          float zLift = float(slotLo) * gapUm;

          if (!isSpan) {
            vis = visLo;
          } else if (slotLo == 3 && slotHi == 4) {
            vis = visLo;
            if (uStretchVias > 0.5 && visHi) {
              zLift = mix(2.0 * gapUm, 4.0 * gapUm, t);
            }
          } else {
            vis = visLo && visHi && !(uExplode > 0.015 && uStretchVias < 0.5);
            if (uStretchVias > 0.5) {
              zLift = mix(float(slotLo) * gapUm, float(slotHi) * gapUm, t);
            }
          }

          if (vis) {
            float sx = iGeom0.w, sy = iSize.x, sz = iSize.y;
            worldPos = vec3(iGeom0.x + aPos.x * sx, iGeom0.y + aPos.y * sy, iGeom0.z + t * sz + zLift);
            if (aPart.y < 0.5) boxScale = vec3(sx, sy, sz);
          }
        } else if (aPart.x < 1.5) {
          // Mode 1: Flush-Butted Inter-Metal Via Shaft (sub 3) or V0/licon Contact Shaft (sub 5)
          int loIdx = int((mBits >> 20u) & 7u);
          bool twoCut = ((mBits >> 19u) & 1u) != 0u;
          bool horizLo = (loIdx & 1) == 1;
          vec4 lo = uMetals[loIdx];
          vec4 hi = uMetals[min(loIdx + 1, 6)];
          int sLo = int(lo.w + 0.5);
          int sHi = int(hi.w + 0.5);
          int sub = int(aPart.y + 0.5);

          bool visLo = (sLo <= peelI) && (((uVisMask >> sLo) & 1) != 0);
          bool visHi = (sHi <= peelI) && (((uVisMask >> sHi) & 1) != 0);
          float t = aPos.z + 0.5;
          float sx = 0.0, sy = 0.0, sz = 0.0, zBase = 0.0, zLift = 0.0;

          if (sub == 3) {
            // Tungsten Inter-Metal Via Shaft: spans strictly [lo.zTop, hi.zBot] (0.000 nm overlap!)
            bool spansGap = (sHi > sLo);
            vis = visLo && visHi && !(spansGap && uExplode > 0.015 && uStretchVias < 0.5);
            slotLo = sLo;
            matId = 6;
            float dVia = lo.z * 1.06;
            float dLong = twoCut ? (lo.z * 1.92) : dVia;
            float gapWiden = (spansGap && uStretchVias > 0.5) ? (gapUm * 0.045) : 0.0;
            sx = (horizLo ? dLong : dVia) + gapWiden;
            sy = (horizLo ? dVia : dLong) + gapWiden;
            zBase = lo.x + lo.y;
            sz = max(0.001 * uTechScale, hi.x - zBase);
            zLift = (spansGap && uStretchVias > 0.5)
              ? mix(float(sLo) * gapUm, float(sHi) * gapUm, t)
              : (float(sLo) * gapUm);
          } else {
            // sub == 5: V0 / licon Tungsten Contact Shaft: spans strictly [gateTop, M1.zBot]
            bool visCont = (3 <= peelI) && (((uVisMask >> 3) & 1) != 0);
            vis = visCont;
            slotLo = 3;
            matId = 4;
            float gapWiden = (uStretchVias > 0.5 && visLo) ? (gapUm * 0.032) : 0.0;
            sx = uV0Geom.z + gapWiden;
            sy = uV0Geom.z + gapWiden;
            zBase = uV0Geom.x;
            // Slightly inset top cap by 0.2nm when M1 is present so cap never touches M1 bottom
            sz = uV0Geom.y - (visLo ? 0.0002 * uTechScale : 0.0);
            zLift = (uStretchVias > 0.5 && visLo)
              ? mix(2.0 * gapUm, 4.0 * gapUm, t)
              : (3.0 * gapUm);
          }

          if (vis) {
            worldPos = vec3(iGeom0.x + aPos.x * sx, iGeom0.y + aPos.y * sy, zBase + t * sz + zLift);
          }
        } else {
          // Mode 2: Carved Saddle-Gate Standard-Cell Manifold (strictly GL_CCW, no negative scale!)
          slotLo = int(aPart.y + 0.5);
          int rawMat = int(aPart.z + 0.5);
          matId = (rawMat == 33) ? 3 : rawMat;
          tintScale = (rawMat == 33) ? 0.60 : 1.0;

          vis = (slotLo <= peelI) && (((uVisMask >> slotLo) & 1) != 0);
          if (vis) {
            float zLift = float(slotLo) * gapUm;
            if (slotLo == 3 && aPart.w >= -0.01 && uStretchVias > 0.5 && (4 <= peelI) && (((uVisMask >> 4) & 1) != 0)) {
              zLift = mix(2.0 * gapUm, 4.0 * gapUm, aPart.w);
            }
            worldPos = vec3(
              iGeom0.x + aPos.x * iGeom0.w,
              iGeom0.y + aPos.y * iSize.x,
              aPos.z + zLift
            );
          }
        }
      `;

      const shadowVs = `#version 300 es
        precision highp float;
        precision highp int;
        ${COMMON_VS_DECL}
        uniform mat4 uLightVP;
        void main() {
          ${COMMON_VS_BODY}
          gl_Position = vis ? (uLightVP * vec4(worldPos, 1.0)) : vec4(2.0, 2.0, 2.0, 1.0);
        }
      `;
      const shadowFs = `#version 300 es
        precision highp float;
        void main() {}
      `;

      // Single-Pass 3-Target MRT G-Buffer Shader (Beveled World Normal + Tint/Rough + IDs/SpecularAA)
      const gbufVs = `#version 300 es
        precision highp float;
        precision highp int;
        ${COMMON_VS_DECL}
        uniform mat4 uViewProj;

        out vec3 vNormal;
        out vec3 vLocalPos;
        out vec3 vPhysScale;
        out vec4 vTint;
        flat out ivec4 vIds; // (slotLo, matId, modId, connMask)

        void main() {
          ${COMMON_VS_BODY}
          uint c = iMeta.x;
          vec4 unpackedCol = vec4(
            float(c & 255u) * tintScale,
            float((c >> 8u) & 255u) * tintScale,
            float((c >> 16u) & 255u) * tintScale,
            float((c >> 24u) & 255u)
          ) / 255.0;

          vNormal = outNorm;
          vLocalPos = boxLocal;
          vPhysScale = boxScale;
          vTint = unpackedCol;
          vIds = ivec4(slotLo, matId, modId, connMask);
          gl_Position = vis ? (uViewProj * vec4(worldPos, 1.0)) : vec4(2.0, 2.0, 2.0, 1.0);
        }
      `;

      const gbufFs = `#version 300 es
        precision highp float;
        precision highp int;
        in vec3 vNormal;
        in vec3 vLocalPos;
        in vec3 vPhysScale;
        in vec4 vTint;
        flat in ivec4 vIds;

        uniform float uTechScale;

        layout(location = 0) out vec4 gNormal; // RGB10_A2: world normal * 0.5 + 0.5, a = 1.0
        layout(location = 1) out vec4 gTint;   // RGBA8:    tint.rgb, roughness
        layout(location = 2) out vec4 gMeta;   // RGBA8:    slot, matId, modId+1, specAAVariance

        void main() {
          int slot     = vIds.x;
          int matId    = vIds.y;
          int modId    = vIds.z;
          int connMask = vIds.w;

          // Physical micro-chamfer edge beveling, suppressing internal butt-joint seams!
          vec3 N = normalize(vNormal);
          if (vPhysScale.x > 0.0 && matId != 0) {
            vec3 distFromEdge = (0.5 - abs(vLocalPos)) * vPhysScale;
            if (vLocalPos.x < 0.0 && (connMask & 1) != 0) distFromEdge.x = 999.0;
            if (vLocalPos.x > 0.0 && (connMask & 2) != 0) distFromEdge.x = 999.0;
            if (vLocalPos.y < 0.0 && (connMask & 4) != 0) distFromEdge.y = 999.0;
            if (vLocalPos.y > 0.0 && (connMask & 8) != 0) distFromEdge.y = 999.0;
            float bevelR = 0.0045 * uTechScale;
            vec3 bev = clamp(1.0 - distFromEdge / bevelR, 0.0, 1.0);
            vec3 mask = 1.0 - abs(vNormal);
            N = normalize(N + sign(vLocalPos) * bev * mask * 0.62);
          }

          // Within-triangle Toksvig / Kaplanyan geometric normal variance (zero silhouette bleed!)
          vec3 dndu = dFdx(N);
          vec3 dndv = dFdy(N);
          float specVar = clamp((dot(dndu, dndu) + dot(dndv, dndv)) * 0.45, 0.0, 1.0);

          gNormal = vec4(N * 0.5 + 0.5, 1.0);
          gTint   = vTint;
          gMeta   = vec4(float(slot) / 255.0, float(matId) / 255.0, float(modId + 1) / 255.0, specVar);
        }
      `;

      const quadVs = `#version 300 es
        precision highp float;
        out vec2 vUv;
        void main() {
          vec2 p = vec2((gl_VertexID << 1) & 2, gl_VertexID & 2);
          vUv = p;
          gl_Position = vec4(p * 2.0 - 1.0, 0.0, 1.0);
        }
      `;

      // Fixed 1.0 32-Sample Golden-Spiral Hemisphere SSAO (reads world normal -> view normal)
      const ssaoFs = `#version 300 es
        precision highp float;
        in vec2 vUv;
        uniform sampler2D uNormalTex;
        uniform sampler2D uDepthTex;
        uniform sampler2D uNoiseTex;
        uniform vec3 uKernel[32];
        uniform mat3 uViewRot;
        uniform mat4 uProj;
        uniform vec4 uProjInfo;
        uniform vec2 uScreenSize;
        uniform float uTechScale;
        out vec4 fragAo;

        vec3 reconstructViewPos(vec2 uv, float rawDepth) {
          vec3 ndc = vec3(uv * 2.0 - 1.0, rawDepth * 2.0 - 1.0);
          float viewZ = -uProjInfo.w / (ndc.z + uProjInfo.z);
          return vec3(ndc.x * (-viewZ) / uProjInfo.x, ndc.y * (-viewZ) / uProjInfo.y, viewZ);
        }

        void main() {
          vec4 normSample = texture(uNormalTex, vUv);
          float rawDepth = texture(uDepthTex, vUv).r;
          if (normSample.a < 0.5 || rawDepth >= 0.99999) {
            fragAo = vec4(1.0);
            return;
          }
          vec3 P = reconstructViewPos(vUv, rawDepth);
          vec3 N = normalize(uViewRot * (normSample.xyz * 2.0 - 1.0));
          vec3 randVec = normalize(texture(uNoiseTex, vUv * (uScreenSize / 4.0)).xyz * 2.0 - 1.0);

          vec3 T = normalize(randVec - N * dot(randVec, N));
          vec3 B = cross(N, T);
          mat3 TBN = mat3(T, B, N);

          float radius = clamp(abs(P.z) * 0.052, 0.022 * uTechScale, 0.52 * uTechScale);
          float bias = radius * 0.032;

          float occ = 0.0;
          for (int i = 0; i < 32; i++) {
            vec3 samplePos = P + (TBN * uKernel[i]) * radius;
            vec4 clip = uProj * vec4(samplePos, 1.0);
            vec2 sUv = (clip.xy / clip.w) * 0.5 + 0.5;
            if (sUv.x < 0.0 || sUv.x > 1.0 || sUv.y < 0.0 || sUv.y > 1.0) continue;
            float sRawD = texture(uDepthTex, sUv).r;
            if (sRawD >= 0.99999) continue;
            float sViewZ = -uProjInfo.w / (sRawD * 2.0 - 1.0 + uProjInfo.z);
            float rangeCheck = smoothstep(0.0, 1.0, radius / max(abs(P.z - sViewZ), 0.0001));
            occ += (sViewZ >= samplePos.z + bias ? 1.0 : 0.0) * rangeCheck;
          }
          float ao = clamp(1.0 - (occ / 32.0), 0.0, 1.0);
          fragAo = vec4(vec3(ao), 1.0);
        }
      `;

      // Separable 1D (5-Tap Horizontal + 5-Tap Vertical = 10 taps vs 25!) Cross-Bilateral SSAO Blur
      const ssaoBlur1DFs = `#version 300 es
        precision highp float;
        in vec2 vUv;
        uniform sampler2D uAoIn;
        uniform sampler2D uNormalTex;
        uniform sampler2D uDepthTex;
        uniform vec4 uProjInfo;
        uniform vec2 uStepDir;
        out vec4 fragBlur;

        float linearZ(float d) {
          return -uProjInfo.w / (d * 2.0 - 1.0 + uProjInfo.z);
        }

        void main() {
          vec4 n0s = texture(uNormalTex, vUv);
          if (n0s.a < 0.5) {
            fragBlur = vec4(1.0);
            return;
          }
          vec3 n0 = normalize(n0s.xyz * 2.0 - 1.0);
          float z0 = linearZ(texture(uDepthTex, vUv).r);
          float zSigma = max(0.004, abs(z0) * 0.012);
          const float kW[5] = float[5](0.4026, 0.7991, 1.0, 0.7991, 0.4026);

          float sum = 0.0, wSum = 0.0;
          for (int k = -2; k <= 2; k++) {
            vec2 uv = vUv + float(k) * uStepDir;
            float ao = texture(uAoIn, uv).r;
            vec4 n1s = texture(uNormalTex, uv);
            vec3 n1 = normalize(n1s.xyz * 2.0 - 1.0);
            float z1 = linearZ(texture(uDepthTex, uv).r);

            float wNormal = pow(max(0.0, dot(n0, n1)), 16.0);
            float wDepth = exp(-abs(z0 - z1) / zSigma);
            float w = kW[k + 2] * wNormal * wDepth * step(0.5, n1s.a);
            sum += ao * w;
            wSum += w;
          }
          float res = wSum > 0.0001 ? (sum / wSum) : texture(uAoIn, vUv).r;
          fragBlur = vec4(vec3(res), 1.0);
        }
      `;

      // Zero-Overdraw Fullscreen Deferred Cook-Torrance GGX Metallic PBR Shader
      const deferredPbrFs = `#version 300 es
        precision highp float;
        precision highp int;
        in vec2 vUv;

        uniform sampler2D uNormalTex;
        uniform sampler2D uTintTex;
        uniform sampler2D uMetaTex;
        uniform sampler2D uDepthTex;
        uniform sampler2D uShadowMap;
        uniform sampler2D uSsaoMap;

        uniform mat4 uInvVP;
        uniform mat4 uLightVP;
        uniform vec3 uCamPos;
        uniform vec3 uLightDir;
        uniform int uPalette;
        uniform float uExplode;
        uniform float uTechScale;
        uniform float uHighlightMod;
        uniform float uLive;
        uniform float uAct[12];

        out vec4 fragColor;
        const float PI = 3.14159265359;

        vec3 sampleStudioEnv(vec3 R, float rough) {
          float up = clamp(R.z * 0.5 + 0.5, 0.0, 1.0);
          vec3 sky = mix(vec3(0.05, 0.06, 0.09), vec3(0.26, 0.32, 0.44), pow(up, 0.85));
          float box1 = pow(max(dot(R, normalize(vec3(0.42, -0.48, 0.77))), 0.0), mix(42.0, 4.0, rough));
          float box2 = pow(max(dot(R, normalize(vec3(-0.68, 0.45, 0.58))), 0.0), mix(28.0, 3.5, rough));
          float strip = smoothstep(0.55, 0.95, R.z) * smoothstep(-0.3, 0.5, sin((R.x * 5.0 + R.y * 3.0)));
          return sky
            + vec3(1.55, 1.36, 1.15) * box1 * mix(1.35, 0.35, rough)
            + vec3(0.65, 0.85, 1.25) * box2 * mix(0.85, 0.25, rough)
            + vec3(0.42, 0.38, 0.34) * strip * (1.0 - rough * 0.7);
        }

        float calcShadow(vec4 sc, vec3 N, vec3 L) {
          vec3 proj = sc.xyz / sc.w * 0.5 + 0.5;
          if (proj.z > 0.998 || proj.x < 0.002 || proj.x > 0.998 || proj.y < 0.002 || proj.y > 0.998) return 1.0;
          float bias = max(0.0018 * (1.0 - dot(N, L)), 0.00055);
          float texel = 1.0 / 2048.0;
          float sum = 0.0;
          for (int x = -1; x <= 1; x++) {
            for (int y = -1; y <= 1; y++) {
              float d = texture(uShadowMap, proj.xy + vec2(x, y) * texel).r;
              sum += (proj.z - bias <= d) ? 1.0 : 0.0;
            }
          }
          return mix(0.34, 1.0, sum / 9.0);
        }

        float hexGrid(vec2 p) {
          p *= (6.0 / uTechScale);
          const vec2 s = vec2(1.0, 1.7320508);
          vec4 hC = floor(vec4(p, p - vec2(0.5, 1.0)) / s.xyxy) + 0.5;
          vec4 h = vec4(p - hC.xy * s, p - (hC.zw + 0.5) * s);
          vec2 hc = dot(h.xy, h.xy) < dot(h.zw, h.zw) ? h.xy : h.zw;
          hc = abs(hc);
          float d = 0.5 - max(hc.x, dot(hc, s * 0.5));
          return 1.0 - smoothstep(0.0, 0.045, d);
        }

        void main() {
          ivec2 px = ivec2(gl_FragCoord.xy);
          vec4 nSample = texelFetch(uNormalTex, px, 0);
          float rawDepth = texelFetch(uDepthTex, px, 0).r;
          if (nSample.a < 0.5 || rawDepth >= 0.99999) {
            vec3 bg = vec3(0.032, 0.038, 0.052);
            fragColor = vec4(bg, dot(bg, vec3(0.299, 0.587, 0.114)));
            return;
          }

          vec4 clip = vec4(vUv * 2.0 - 1.0, rawDepth * 2.0 - 1.0, 1.0);
          vec4 wp4 = uInvVP * clip;
          vec3 worldPos = wp4.xyz / wp4.w;

          vec3 N = normalize(nSample.xyz * 2.0 - 1.0);
          vec4 vTint = texelFetch(uTintTex, px, 0);
          vec4 meta  = texelFetch(uMetaTex, px, 0);

          int slot  = int(meta.r * 255.0 + 0.5);
          int matId = int(meta.g * 255.0 + 0.5);
          int modId = int(meta.b * 255.0 + 0.5) - 1;
          float specVar = meta.a;

          vec3 baseCol = vec3(0.8);
          float metallic = 0.92;
          float roughness = vTint.a;

          if (matId == 0) {
            float hg = hexGrid(worldPos.xy);
            baseCol = vec3(0.045, 0.052, 0.068) + vec3(0.035, 0.042, 0.055) * hg;
            metallic = 0.18; roughness = 0.28;
          } else if (matId == 1) {
            baseCol = vec3(0.76, 0.34, 0.14);
            metallic = 0.28; roughness = 0.34;
          } else if (matId == 2) {
            baseCol = vec3(0.90, 0.50, 0.22);
            metallic = 0.62; roughness = 0.22;
          } else if (matId == 3) {
            baseCol = vec3(0.94, 0.75, 0.34) * clamp(length(vTint.rgb) * 0.95, 0.58, 1.05);
            metallic = 0.88; roughness = 0.20;
          } else if (matId == 4) {
            baseCol = (uPalette == 1) ? vec3(0.88, 0.72, 0.38) : vec3(0.76, 0.79, 0.84);
            metallic = 0.94; roughness = 0.20;
          } else if (matId == 6) {
            baseCol = (uPalette == 1) ? vec3(0.56, 0.82, 0.98) : vec3(0.80, 0.83, 0.88);
            metallic = 0.95; roughness = 0.18;
          } else if (matId == 13) {
            baseCol = vec3(1.00, 0.82, 0.24);
            metallic = 0.96; roughness = 0.13;
          } else if (matId == 14) {
            baseCol = vTint.rgb;
            metallic = 0.90; roughness = 0.20;
          } else {
            int mLvl = (matId == 5) ? 1 : (matId - 5);
            if (uPalette == 0) {
              vec3 cuRose = vec3(0.955, 0.615, 0.455);
              vec3 cuGold = vec3(0.975, 0.745, 0.495);
              baseCol = (mLvl == 1)
                ? vec3(0.82, 0.74, 0.68)
                : mix(cuRose, cuGold, clamp(float(mLvl - 2) / 4.5, 0.0, 1.0));
              float grain = sin((worldPos.x + worldPos.y) * (190.0 / uTechScale)) * 0.018;
              roughness = clamp(0.16 + grain, 0.11, 0.26);
              metallic = 0.96;
            } else {
              baseCol = (mLvl == 1)
                ? vec3(0.28, 0.74, 0.98)
                : mix(vec3(0.36, 0.64, 0.96), vec3(0.62, 0.82, 1.0), float(mLvl - 2) / 5.0);
              metallic = 0.88; roughness = 0.20;
            }
          }

          // Apply Toksvig geometric specular anti-aliasing (eliminates sub-pixel wire sparkle!)
          roughness = sqrt(clamp(roughness * roughness + specVar * 0.22, 0.01, 1.0));

          float dimFactor = 1.0;
          if (uLive > 0.5 && modId >= 0) {
            float act = uAct[min(modId, 11)];
            baseCol = mix(baseCol * 0.42, mix(baseCol, vTint.rgb, 0.72) * 1.18, act);
          } else if (uLive > 0.5 && slot >= 5 && matId != 13) {
            dimFactor = 0.62;
          }
          if (uHighlightMod >= -0.5 && matId != 0 && matId != 13) {
            int hMod = int(uHighlightMod + 0.5);
            if (modId == hMod) {
              baseCol = mix(baseCol, vTint.rgb, 0.65) * 1.22;
            } else {
              dimFactor *= 0.30;
            }
          }

          vec3 V = normalize(uCamPos - worldPos);
          vec3 L = normalize(uLightDir);
          vec3 H = normalize(V + L);
          vec3 R = reflect(-V, N);

          float NdotL = max(dot(N, L), 0.0);
          float NdotV = max(dot(N, V), 0.001);
          float NdotH = max(dot(N, H), 0.0);
          float VdotH = max(dot(V, H), 0.0);

          vec3 F0 = mix(vec3(0.04), baseCol, metallic);
          vec3 F = F0 + (1.0 - F0) * pow(1.0 - VdotH, 5.0);

          float a = roughness * roughness;
          float a2 = a * a;
          float denom = (NdotH * NdotH * (a2 - 1.0) + 1.0);
          float D_ggx = a2 / max(PI * denom * denom, 0.0001);
          float k = (roughness + 1.0) * (roughness + 1.0) / 8.0;
          float G = (NdotV / (NdotV * (1.0 - k) + k)) * (NdotL / (NdotL * (1.0 - k) + k));

          vec3 specBRDF = (D_ggx * G * F) / max(4.0 * NdotV * NdotL, 0.001);
          vec3 kD = (vec3(1.0) - F) * (1.0 - metallic);

          vec4 shadowCoord = uLightVP * vec4(worldPos, 1.0);
          float shadow = calcShadow(shadowCoord, N, L);
          float ssao = texture(uSsaoMap, vUv).r;
          float canopyFactor = 1.0 / (1.0 + uExplode * 1.4);
          float macroCanyon = mix(mix(0.68, 1.0, clamp(float(slot) / 8.0, 0.0, 1.0)), 1.0, 1.0 - canopyFactor * 0.65);
          float aoCombined = ssao * macroCanyon;
          vec3 multiBounceAO = aoCombined + aoCombined * (1.0 - aoCombined) * baseCol * (metallic * 0.70);

          vec3 sunRadiance = vec3(2.85, 2.65, 2.42) * shadow * mix(1.0, ssao, 0.30);
          vec3 Lo = (kD * baseCol / PI + specBRDF) * sunRadiance * NdotL;

          vec3 L2 = normalize(vec3(-0.65, 0.55, 0.45));
          float NdotL2 = max(dot(N, L2), 0.0);
          Lo += (kD * baseCol / PI + specBRDF * 0.25) * vec3(0.75, 0.85, 1.10) * NdotL2 * multiBounceAO;

          vec3 F_ibl = F0 + (max(vec3(1.0 - roughness), F0) - F0) * pow(1.0 - NdotV, 5.0);
          vec3 envSpec = sampleStudioEnv(R, roughness) * F_ibl;
          vec3 envDiff = baseCol * (1.0 - metallic) * vec3(0.16, 0.18, 0.22);
          vec3 color = (Lo + (envSpec + envDiff) * multiBounceAO) * dimFactor;

          color *= 0.92;
          vec3 x = color;
          color = clamp((x * (2.51 * x + 0.03)) / (x * (2.43 * x + 0.59) + 0.14), 0.0, 1.0);
          color = pow(color, vec3(1.0 / 2.2));
          float luma = dot(color, vec3(0.299, 0.587, 0.114));
          fragColor = vec4(color, luma);
        }
      `;

      // Crisp Luma-Guided Sub-Pixel Silhouette FXAA Pass -> Screen
      const fxaaFs = `#version 300 es
        precision highp float;
        in vec2 vUv;
        uniform sampler2D uLitTex;
        uniform vec2 uInvRes;
        out vec4 fragOut;

        void main() {
          vec4 m  = texture(uLitTex, vUv);
          float lNW = texture(uLitTex, vUv + vec2(-1.0, -1.0) * uInvRes).a;
          float lNE = texture(uLitTex, vUv + vec2( 1.0, -1.0) * uInvRes).a;
          float lSW = texture(uLitTex, vUv + vec2(-1.0,  1.0) * uInvRes).a;
          float lSE = texture(uLitTex, vUv + vec2( 1.0,  1.0) * uInvRes).a;
          float lM  = m.a;

          float lMin = min(lM, min(min(lNW, lNE), min(lSW, lSE)));
          float lMax = max(lM, max(max(lNW, lNE), max(lSW, lSE)));
          if (lMax - lMin < max(0.0312, lMax * 0.085)) {
            fragOut = vec4(m.rgb, 1.0);
            return;
          }

          vec2 dir;
          dir.x = -((lNW + lNE) - (lSW + lSE));
          dir.y =  ((lNW + lSW) - (lNE + lSE));
          float dirReduce = max((lNW + lNE + lSW + lSE) * (0.25 * 0.125), 1.0 / 128.0);
          float rcpDirMin = 1.0 / (min(abs(dir.x), abs(dir.y)) + dirReduce);
          dir = clamp(dir * rcpDirMin, vec2(-6.0), vec2(6.0)) * uInvRes;

          vec4 rgbA = 0.5 * (
            texture(uLitTex, vUv + dir * (1.0 / 3.0 - 0.5)) +
            texture(uLitTex, vUv + dir * (2.0 / 3.0 - 0.5))
          );
          vec4 rgbB = rgbA * 0.5 + 0.25 * (
            texture(uLitTex, vUv + dir * -0.5) +
            texture(uLitTex, vUv + dir *  0.5)
          );
          vec3 res = (rgbB.a < lMin || rgbB.a > lMax) ? rgbA.rgb : rgbB.rgb;
          fragOut = vec4(res, 1.0);
        }
      `;

      this.shadowProg   = this._compileProgram(shadowVs, shadowFs);
      this.gbufProg     = this._compileProgram(gbufVs, gbufFs);
      this.ssaoProg     = this._compileProgram(quadVs, ssaoFs);
      this.ssaoBlurProg = this._compileProgram(quadVs, ssaoBlur1DFs);
      this.pbrProg      = this._compileProgram(quadVs, deferredPbrFs);
      this.fxaaProg     = this._compileProgram(quadVs, fxaaFs);
      this.quadVao      = gl.createVertexArray();

      // Static Indexed CCW Mesh Templates
      this.meshBox      = this._uploadMeshTemplate(buildUnitBoxMesh());
      this.meshLogoCyl  = this._uploadMeshTemplate(buildLogoCylMesh());
      this.meshViaShaft = this._uploadMeshTemplate(buildViaShaftMesh());
      this.meshV1V0     = this._uploadMeshTemplate(buildV1V0StackMesh());
      this.meshCells = {
        asap7N:    CELL_GATE_BUCKETS.map((g) => this._uploadMeshTemplate(buildCellTemplateMesh(g, true, false))),
        asap7F:    CELL_GATE_BUCKETS.map((g) => this._uploadMeshTemplate(buildCellTemplateMesh(g, true, true))),
        sky130hdN: CELL_GATE_BUCKETS.map((g) => this._uploadMeshTemplate(buildCellTemplateMesh(g, false, false))),
        sky130hdF: CELL_GATE_BUCKETS.map((g) => this._uploadMeshTemplate(buildCellTemplateMesh(g, false, true))),
      };

      // 2048×2048 Directional Shadow Map FBO (DEPTH_COMPONENT32F)
      this.SHADOW_RES = 2048;
      this.shadowTex = gl.createTexture();
      gl.bindTexture(gl.TEXTURE_2D, this.shadowTex);
      gl.texImage2D(gl.TEXTURE_2D, 0, gl.DEPTH_COMPONENT32F, this.SHADOW_RES, this.SHADOW_RES, 0, gl.DEPTH_COMPONENT, gl.FLOAT, null);
      gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.NEAREST);
      gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.NEAREST);
      gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE);
      gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE);

      this.shadowFbo = gl.createFramebuffer();
      gl.bindFramebuffer(gl.FRAMEBUFFER, this.shadowFbo);
      gl.framebufferTexture2D(gl.FRAMEBUFFER, gl.DEPTH_ATTACHMENT, gl.TEXTURE_2D, this.shadowTex, 0);
      gl.drawBuffers([gl.NONE]);
      gl.readBuffer(gl.NONE);
      gl.bindFramebuffer(gl.FRAMEBUFFER, null);

      // SSAO 32-Sample Golden-Spiral Hemisphere Kernel + 4×4 Tangent Noise Texture
      const ssaoKernel = new Float32Array(32 * 3);
      for (let i = 0; i < 32; i++) {
        const t = (i + 0.5) / 32.0;
        const phi = i * 2.39996323;
        const cosT = 1.0 - t * 0.86;
        const sinT = Math.sqrt(Math.max(0.0, 1.0 - cosT * cosT));
        const sc = 0.10 + 0.90 * (i / 31.0) * (i / 31.0);
        ssaoKernel[i * 3 + 0] = Math.cos(phi) * sinT * sc;
        ssaoKernel[i * 3 + 1] = Math.sin(phi) * sinT * sc;
        ssaoKernel[i * 3 + 2] = cosT * sc;
      }

      const noiseData = new Uint8Array(16 * 4);
      for (let i = 0; i < 16; i++) {
        const a = (i / 16.0) * Math.PI * 2.0 + (i % 4) * 0.618;
        noiseData[i * 4 + 0] = Math.round((Math.cos(a) * 0.5 + 0.5) * 255);
        noiseData[i * 4 + 1] = Math.round((Math.sin(a) * 0.5 + 0.5) * 255);
        noiseData[i * 4 + 2] = 128;
        noiseData[i * 4 + 3] = 255;
      }
      this.noiseTex = gl.createTexture();
      gl.bindTexture(gl.TEXTURE_2D, this.noiseTex);
      gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA8, 4, 4, 0, gl.RGBA, gl.UNSIGNED_BYTE, noiseData);
      gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.NEAREST);
      gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.NEAREST);
      gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.REPEAT);
      gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.REPEAT);

      this.gbufW = 0; this.gbufH = 0;
      this.aoW = 0; this.aoH = 0;
      this.gbufFbo = null;
      this.gbufNormalTex = null;
      this.gbufTintTex = null;
      this.gbufMetaTex = null;
      this.gbufDepthTex = null;
      this.ssaoFbo = null; this.ssaoRawTex = null;
      this.ssaoTmpFbo = null; this.ssaoTmpTex = null;
      this.ssaoBlurFbo = null; this.ssaoBlurTex = null;
      this.litFbo = null; this.litTex = null;

      const commonU = (p) => ({
        metals:  gl.getUniformLocation(p, "uMetals"),
        v0Geom:  gl.getUniformLocation(p, "uV0Geom"),
        explode: gl.getUniformLocation(p, "uExplode"),
        tech:    gl.getUniformLocation(p, "uTechScale"),
        peel:    gl.getUniformLocation(p, "uPeel"),
        stretch: gl.getUniformLocation(p, "uStretchVias"),
        visMask: gl.getUniformLocation(p, "uVisMask"),
      });

      this.uSh = {
        ...commonU(this.shadowProg),
        lightVP: gl.getUniformLocation(this.shadowProg, "uLightVP"),
      };
      this.uGb = {
        ...commonU(this.gbufProg),
        vp: gl.getUniformLocation(this.gbufProg, "uViewProj"),
      };
      this.uAo = {
        normalTex:  gl.getUniformLocation(this.ssaoProg, "uNormalTex"),
        depthTex:   gl.getUniformLocation(this.ssaoProg, "uDepthTex"),
        noiseTex:   gl.getUniformLocation(this.ssaoProg, "uNoiseTex"),
        kernel:     gl.getUniformLocation(this.ssaoProg, "uKernel"),
        viewRot:    gl.getUniformLocation(this.ssaoProg, "uViewRot"),
        proj:       gl.getUniformLocation(this.ssaoProg, "uProj"),
        projInfo:   gl.getUniformLocation(this.ssaoProg, "uProjInfo"),
        screenSize: gl.getUniformLocation(this.ssaoProg, "uScreenSize"),
        tech:       gl.getUniformLocation(this.ssaoProg, "uTechScale"),
      };
      this.uBlur = {
        aoIn:      gl.getUniformLocation(this.ssaoBlurProg, "uAoIn"),
        normalTex: gl.getUniformLocation(this.ssaoBlurProg, "uNormalTex"),
        depthTex:  gl.getUniformLocation(this.ssaoBlurProg, "uDepthTex"),
        projInfo:  gl.getUniformLocation(this.ssaoBlurProg, "uProjInfo"),
        stepDir:   gl.getUniformLocation(this.ssaoBlurProg, "uStepDir"),
      };
      this.uPbr = {
        normalTex:    gl.getUniformLocation(this.pbrProg, "uNormalTex"),
        tintTex:      gl.getUniformLocation(this.pbrProg, "uTintTex"),
        metaTex:      gl.getUniformLocation(this.pbrProg, "uMetaTex"),
        depthTex:     gl.getUniformLocation(this.pbrProg, "uDepthTex"),
        shadowMap:    gl.getUniformLocation(this.pbrProg, "uShadowMap"),
        ssaoMap:      gl.getUniformLocation(this.pbrProg, "uSsaoMap"),
        invVP:        gl.getUniformLocation(this.pbrProg, "uInvVP"),
        lightVP:      gl.getUniformLocation(this.pbrProg, "uLightVP"),
        camPos:       gl.getUniformLocation(this.pbrProg, "uCamPos"),
        lightDir:     gl.getUniformLocation(this.pbrProg, "uLightDir"),
        palette:      gl.getUniformLocation(this.pbrProg, "uPalette"),
        explode:      gl.getUniformLocation(this.pbrProg, "uExplode"),
        tech:         gl.getUniformLocation(this.pbrProg, "uTechScale"),
        highlightMod: gl.getUniformLocation(this.pbrProg, "uHighlightMod"),
        live:         gl.getUniformLocation(this.pbrProg, "uLive"),
        act:          gl.getUniformLocation(this.pbrProg, "uAct"),
      };
      this.uFxaa = {
        litTex: gl.getUniformLocation(this.fxaaProg, "uLitTex"),
        invRes: gl.getUniformLocation(this.fxaaProg, "uInvRes"),
      };

      gl.useProgram(this.ssaoProg);
      gl.uniform3fv(this.uAo.kernel, ssaoKernel);
    }

    _compileProgram(vsSrc, fsSrc) {
      const gl = this.gl;
      const vs = gl.createShader(gl.VERTEX_SHADER);
      gl.shaderSource(vs, vsSrc);
      gl.compileShader(vs);
      if (!gl.getShaderParameter(vs, gl.COMPILE_STATUS)) console.error("VS:", gl.getShaderInfoLog(vs));
      const fs = gl.createShader(gl.FRAGMENT_SHADER);
      gl.shaderSource(fs, fsSrc);
      gl.compileShader(fs);
      if (!gl.getShaderParameter(fs, gl.COMPILE_STATUS)) console.error("FS:", gl.getShaderInfoLog(fs));
      const p = gl.createProgram();
      gl.attachShader(p, vs);
      gl.attachShader(p, fs);
      gl.linkProgram(p);
      if (!gl.getProgramParameter(p, gl.LINK_STATUS)) console.error("LINK:", gl.getProgramInfoLog(p));
      return p;
    }

    _uploadMeshTemplate(meshData) {
      const gl = this.gl;
      const vbo = gl.createBuffer();
      gl.bindBuffer(gl.ARRAY_BUFFER, vbo);
      gl.bufferData(gl.ARRAY_BUFFER, meshData.verts, gl.STATIC_DRAW);
      const ebo = gl.createBuffer();
      gl.bindBuffer(gl.ELEMENT_ARRAY_BUFFER, ebo);
      gl.bufferData(gl.ELEMENT_ARRAY_BUFFER, meshData.indices, gl.STATIC_DRAW);
      return { vbo, ebo, indexCount: meshData.indices.length };
    }

    _createStaticBatchFromBytes(meshTemplate, byteOrArrayBuf) {
      const byteLen = byteOrArrayBuf ? byteOrArrayBuf.byteLength : 0;
      if (byteLen < 32) return null;
      const gl = this.gl;
      const vao = gl.createVertexArray();
      gl.bindVertexArray(vao);

      gl.bindBuffer(gl.ARRAY_BUFFER, meshTemplate.vbo);
      gl.bindBuffer(gl.ELEMENT_ARRAY_BUFFER, meshTemplate.ebo);
      gl.enableVertexAttribArray(0);
      gl.vertexAttribPointer(0, 3, gl.FLOAT, false, 40, 0);
      gl.enableVertexAttribArray(1);
      gl.vertexAttribPointer(1, 3, gl.FLOAT, false, 40, 12);
      gl.enableVertexAttribArray(2);
      gl.vertexAttribPointer(2, 4, gl.FLOAT, false, 40, 24);

      const ibo = gl.createBuffer();
      gl.bindBuffer(gl.ARRAY_BUFFER, ibo);
      gl.bufferData(gl.ARRAY_BUFFER, byteOrArrayBuf, gl.STATIC_DRAW);

      gl.enableVertexAttribArray(3);
      gl.vertexAttribPointer(3, 4, gl.FLOAT, false, 32, 0);
      gl.vertexAttribDivisor(3, 1);
      gl.enableVertexAttribArray(4);
      gl.vertexAttribPointer(4, 2, gl.FLOAT, false, 32, 16);
      gl.vertexAttribDivisor(4, 1);
      gl.enableVertexAttribArray(5);
      gl.vertexAttribIPointer(5, 2, gl.UNSIGNED_INT, 32, 24);
      gl.vertexAttribDivisor(5, 1);

      gl.bindVertexArray(null);
      return { vao, ibo, indexCount: meshTemplate.indexCount, count: (byteLen / 32) | 0 };
    }

    _createStaticBatch(meshTemplate, writer) {
      if (!writer || writer.count === 0) return null;
      return this._createStaticBatchFromBytes(meshTemplate, writer.byteView());
    }

    _disposeSceneBuffers() {
      const gl = this.gl;
      if (!gl) return;
      const freeBatch = (b) => {
        if (!b) return;
        gl.deleteBuffer(b.ibo);
        gl.deleteVertexArray(b.vao);
      };
      this.substrateBatches.forEach(freeBatch);
      this.globalUpperBatches.forEach(freeBatch);
      this.globalMidBatches.forEach(freeBatch);
      for (const t of this.tiles) {
        t.upperBatches.forEach(freeBatch);
        t.midBatches.forEach(freeBatch);
        t.feolBatches.forEach(freeBatch);
      }
      this.substrateBatches = [];
      this.globalUpperBatches = [];
      this.globalMidBatches = [];
      this.tiles = [];
    }

    _ensureRenderTargets(w, h, cssW, cssH) {
      const aoW = Math.max(1, Math.max(Math.min(w, cssW), Math.round(w * 0.65)));
      const aoH = Math.max(1, Math.max(Math.min(h, cssH), Math.round(h * 0.65)));
      if (this.gbufW === w && this.gbufH === h && this.aoW === aoW && this.aoH === aoH) return;

      const gl = this.gl;
      this.gbufW = w; this.gbufH = h;
      this.aoW = aoW; this.aoH = aoH;
      this._gbufKey = "";

      [
        this.gbufNormalTex, this.gbufTintTex, this.gbufMetaTex, this.gbufDepthTex,
        this.ssaoRawTex, this.ssaoTmpTex, this.ssaoBlurTex, this.litTex,
      ].forEach((t) => t && gl.deleteTexture(t));
      [this.gbufFbo, this.ssaoFbo, this.ssaoTmpFbo, this.ssaoBlurFbo, this.litFbo].forEach((f) => f && gl.deleteFramebuffer(f));

      const makeTex = (tw, th, internalFmt, fmt, type, linear) => {
        const t = gl.createTexture();
        gl.bindTexture(gl.TEXTURE_2D, t);
        gl.texImage2D(gl.TEXTURE_2D, 0, internalFmt, tw, th, 0, fmt, type, null);
        gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, linear ? gl.LINEAR : gl.NEAREST);
        gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, linear ? gl.LINEAR : gl.NEAREST);
        gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE);
        gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE);
        return t;
      };

      // 3-Target MRT G-Buffer + 32-Bit Float Depth (100% Core WebGL 2.0 Renderable Formats!)
      this.gbufNormalTex = makeTex(w, h, gl.RGB10_A2, gl.RGBA, gl.UNSIGNED_INT_2_10_10_10_REV, false);
      this.gbufTintTex   = makeTex(w, h, gl.RGBA8, gl.RGBA, gl.UNSIGNED_BYTE, false);
      this.gbufMetaTex   = makeTex(w, h, gl.RGBA8, gl.RGBA, gl.UNSIGNED_BYTE, false);
      this.gbufDepthTex  = makeTex(w, h, gl.DEPTH_COMPONENT32F, gl.DEPTH_COMPONENT, gl.FLOAT, false);

      this.gbufFbo = gl.createFramebuffer();
      gl.bindFramebuffer(gl.FRAMEBUFFER, this.gbufFbo);
      gl.framebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, this.gbufNormalTex, 0);
      gl.framebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT1, gl.TEXTURE_2D, this.gbufTintTex, 0);
      gl.framebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT2, gl.TEXTURE_2D, this.gbufMetaTex, 0);
      gl.framebufferTexture2D(gl.FRAMEBUFFER, gl.DEPTH_ATTACHMENT, gl.TEXTURE_2D, this.gbufDepthTex, 0);
      gl.drawBuffers([gl.COLOR_ATTACHMENT0, gl.COLOR_ATTACHMENT1, gl.COLOR_ATTACHMENT2]);

      this.ssaoRawTex = makeTex(aoW, aoH, gl.RGBA8, gl.RGBA, gl.UNSIGNED_BYTE, false);
      this.ssaoFbo = gl.createFramebuffer();
      gl.bindFramebuffer(gl.FRAMEBUFFER, this.ssaoFbo);
      gl.framebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, this.ssaoRawTex, 0);

      this.ssaoTmpTex = makeTex(aoW, aoH, gl.RGBA8, gl.RGBA, gl.UNSIGNED_BYTE, false);
      this.ssaoTmpFbo = gl.createFramebuffer();
      gl.bindFramebuffer(gl.FRAMEBUFFER, this.ssaoTmpFbo);
      gl.framebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, this.ssaoTmpTex, 0);

      this.ssaoBlurTex = makeTex(aoW, aoH, gl.RGBA8, gl.RGBA, gl.UNSIGNED_BYTE, true);
      this.ssaoBlurFbo = gl.createFramebuffer();
      gl.bindFramebuffer(gl.FRAMEBUFFER, this.ssaoBlurFbo);
      gl.framebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, this.ssaoBlurTex, 0);

      this.litTex = makeTex(w, h, gl.RGBA8, gl.RGBA, gl.UNSIGNED_BYTE, true);
      this.litFbo = gl.createFramebuffer();
      gl.bindFramebuffer(gl.FRAMEBUFFER, this.litFbo);
      gl.framebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, this.litTex, 0);

      gl.bindFramebuffer(gl.FRAMEBUFFER, null);
    }

    setChipData(chipData, detailObj) {
      this.chipData = chipData;
      this.decodedDetail = null;
      this.solidPayload = null;
      this._shadowKey = "";
      this._gbufKey = "";
      this._updateVisMask();
      this._packMetalUniforms();

      this.flyToPreset(this.viewMode === "stack" ? "stack" : "iso", true);
      this.rebuildInstances();

      const reqPlat = chipData.platform;
      decompressDetailBundle(detailObj).then(async (decoded) => {
        if (!decoded || !this.chipData || this.chipData.platform !== reqPlat) return;
        this.decodedDetail = decoded;

        const st = this.stackDef();
        const d = this.chipData;
        const isDbu = d.cell_units === "dbu" && d.dbu > 0;
        const toUm = (v) => (isDbu ? v / d.dbu : v);

        const pdnList = [];
        if (d.pdn) {
          for (let i = 0; i < d.pdn.length; i++) {
            const p = d.pdn[i];
            pdnList.push(p[0], p[1], p[2], p[3], p[4], typeof p[5] === "number" ? p[5] : st.metals.length - 1);
          }
        }
        const railList = [];
        if (decoded.pdnRails) {
          for (let i = 0; i < decoded.pdnRails.length; i++) {
            const r = decoded.pdnRails[i];
            railList.push(r[0], r[1], r[2], r[3], r[4], r[5]);
          }
        }
        const pinList = [];
        if (d.pins) {
          for (let i = 0; i < d.pins.length; i++) {
            const p = d.pins[i];
            const pl = Math.min(typeof p.lidx === "number" ? p.lidx : 3, st.metals.length - 1);
            const ww = st.metals[pl][2];
            const hx = Math.max(ww * 2.5, p.w || 0.2) * 0.5;
            const hy = Math.max(ww * 2.5, p.h || 0.2) * 0.5;
            pinList.push(pl, p.x - hx, p.y - hy, p.x + hx, p.y + hy);
          }
        }
        const logoBoxes = [];
        for (let i = 0; i < d.cells.length; i++) {
          const c = d.cells[i];
          if (c[5] === 5) {
            const x0 = toUm(c[0]), y0 = toUm(c[1]), wu = toUm(c[2]), hu = toUm(c[3]);
            const pw = wu * 0.94, ph = hu * 0.72;
            const cx = x0 + wu * 0.5, cy = y0 + hu * 0.5;
            logoBoxes.push(cx - pw * 0.5, cy - ph * 0.5, cx + pw * 0.5, cy + ph * 0.5);
          }
        }

        const solid = await runSolidSynthesizerAsync({
          isAsap7: reqPlat !== "sky130hd",
          dieW: d.die.width_um,
          dieH: d.die.height_um,
          metals: st.metals,
          umPerQ: decoded.umPerQ,
          nw: decoded.nw,
          nv: decoded.nv,
          wFlag: decoded.wFlag,
          wFix: decoded.wFix,
          wC0: decoded.wC0,
          wLen: decoded.wLen,
          vFlag: decoded.vFlag,
          vX: decoded.vX,
          vY: decoded.vY,
          pdnList,
          railList,
          pinList,
          logoBoxes,
        });

        if (!this.chipData || this.chipData.platform !== reqPlat) return;
        this.solidPayload = solid;
        this.rebuildInstances();
      }).catch((err) => console.warn("Detail bundle synthesis fallback:", err));
    }

    _packMetalUniforms() {
      const st = this.stackDef();
      this.metalsUniform = new Float32Array(7 * 4);
      for (let i = 0; i < 7; i++) {
        const m = st.metals[Math.min(i, st.metals.length - 1)];
        this.metalsUniform[i * 4 + 0] = m[0];
        this.metalsUniform[i * 4 + 1] = m[1];
        this.metalsUniform[i * 4 + 2] = m[2];
        this.metalsUniform[i * 4 + 3] = m[3];
      }
      this.v0Uniform = new Float32Array(st.v0Geom);
    }

    // =========================================================================
    // HYBRID PROCEDURAL SOLID METAL + FLUSH SHAFTS + CARVED TRANSISTOR BUILDER
    // =========================================================================
    rebuildInstances() {
      if (!this.chipData || !this.gl) return;
      this._disposeSceneBuffers();
      this._sceneGen++;
      this._shadowKey = "";
      this._gbufKey = "";

      const d = this.chipData;
      const det = this.decodedDetail;
      const solid = this.solidPayload;
      const st = this.stackDef();
      const ts = st.techScale;
      const isAsap7 = d.platform !== "sky130hd";
      const cellsN = isAsap7 ? this.meshCells.asap7N : this.meshCells.sky130hdN;
      const cellsF = isAsap7 ? this.meshCells.asap7F : this.meshCells.sky130hdF;
      const cpp = isAsap7 ? 0.054 : 0.480;
      const diffThick = isAsap7 ? 0.014 : 0.140;
      const polyThick = isAsap7 ? 0.070 : 0.240;

      const { X, Y, w: dieW, h: dieH } = this._dieFrame();
      const isDbu = d.cell_units === "dbu" && d.dbu > 0;
      const toUm = (v) => (isDbu ? v / d.dbu : v);
      const invTileW = TILE_N / dieW, invTileH = TILE_N / dieH;
      const tileIdxOf = (umX, umY) => {
        const tx = Math.max(0, Math.min(TILE_N - 1, (umX * invTileW) | 0));
        const ty = Math.max(0, Math.min(TILE_N - 1, (umY * invTileH) | 0));
        return ty * TILE_N + tx;
      };

      const rowMap = new Map();
      if (det && det.rows) {
        for (let i = 0; i < det.rows.length; i++) {
          rowMap.set(Math.round(det.rows[i][0] * 20), det.rows[i][3] === 1);
        }
      }

      const colVia     = packRgbaRough(0.86, 0.88, 0.92, 0.17);
      const colGold1   = packRgbaRough(1.00, 0.82, 0.25, 0.15);
      const colGold2   = packRgbaRough(1.00, 0.84, 0.30, 0.13);
      const colFill    = packRgbaRough(0.22, 0.25, 0.30, 0.42);
      const modColors  = MODULE_META.map((m) => packRgbaRough(m.rgb[0], m.rgb[1], m.rgb[2], 0.22));

      // 1. Silicon Wafer Substrate + Perimeter Seal Ring + I/O Pins
      const subWriter = new InstanceWriter(8);
      const pinWriter = new InstanceWriter(256);

      const subThick = 0.32 * ts;
      subWriter.push(0, 0, -subThick, dieW + 3.0 * ts, dieH + 3.0 * ts, subThick - 0.002 * ts,
        packRgbaRough(0.04, 0.05, 0.07, 0.26), packMetaBits(0, 0, 0, -1, false, 0, 0));

      const ex = dieW * 0.5 + 0.45 * ts, ey = dieH * 0.5 + 0.45 * ts;
      const rw = 0.32 * ts, rh = 0.08 * ts;
      const sealMeta = packMetaBits(0, 0, 14, -1, false, 0, 0);
      // Trim vertical seal bars by rw so the 4 perimeter bars meet at crisp 0-overlap butt corners!
      subWriter.push(0, -ey, -0.02 * ts, dieW + 1.22 * ts, rw, rh, packRgbaRough(0.52, 0.62, 0.78, 0.22), sealMeta);
      subWriter.push(0,  ey, -0.02 * ts, dieW + 1.22 * ts, rw, rh, packRgbaRough(0.62, 0.76, 0.92, 0.20), sealMeta);
      subWriter.push(-ex, 0, -0.02 * ts, rw, dieH + 0.58 * ts, rh, packRgbaRough(0.52, 0.62, 0.78, 0.22), packMetaBits(0, 0, 14, -1, false, 0, 12));
      subWriter.push( ex, 0, -0.02 * ts, rw, dieH + 0.58 * ts, rh, packRgbaRough(0.52, 0.62, 0.78, 0.22), packMetaBits(0, 0, 14, -1, false, 0, 12));

      if (d.pins) {
        const colPin    = packRgbaRough(0.88, 0.72, 0.50, 0.18);
        const colPinClk = packRgbaRough(1.00, 0.86, 0.28, 0.18);
        for (let i = 0; i < d.pins.length; i++) {
          const p = d.pins[i];
          const pl = Math.min(typeof p.lidx === "number" ? p.lidx : 3, st.metals.length - 1);
          const L = st.metals[pl];
          const sx = Math.max(L[2] * 2.5, p.w || 0.2);
          const sy = Math.max(L[2] * 2.5, p.h || 0.2);
          pinWriter.push(X(p.x), Y(p.y), L[0], sx, sy, L[1] * 1.18,
            p.group === "clk_rst" ? colPinClk : colPin, packMetaBits(L[3], L[3], 14, -1, false, pl, 0));
        }
      }

      // 2. Per-Tile Collectors for Vias, Cells, Fill, and `codetiger.in` Gold Signature
      const makeBounds = (x0, y0, x1, y1) => ({ x0, y0, x1, y1 });
      const expandBounds = (b, cx, cy, hx, hy) => {
        if (cx - hx < b.x0) b.x0 = cx - hx;
        if (cx + hx > b.x1) b.x1 = cx + hx;
        if (cy - hy < b.y0) b.y0 = cy - hy;
        if (cy + hy > b.y1) b.y1 = cy + hy;
      };

      const nTiles = TILE_N * TILE_N;
      const tileBuilders = Array.from({ length: nTiles }, (_, ti) => {
        const tx = ti % TILE_N, ty = (ti / TILE_N) | 0;
        const x0 = X((tx / TILE_N) * dieW), x1 = X(((tx + 1) / TILE_N) * dieW);
        const y0 = Y((ty / TILE_N) * dieH), y1 = Y(((ty + 1) / TILE_N) * dieH);
        if (solid && solid.tileBounds) {
          const bo = ti * 12;
          return {
            ub: makeBounds(solid.tileBounds[bo],     solid.tileBounds[bo + 1], solid.tileBounds[bo + 2], solid.tileBounds[bo + 3]),
            mb: makeBounds(solid.tileBounds[bo + 4], solid.tileBounds[bo + 5], solid.tileBounds[bo + 6], solid.tileBounds[bo + 7]),
            fb: makeBounds(solid.tileBounds[bo + 8], solid.tileBounds[bo + 9], solid.tileBounds[bo + 10], solid.tileBounds[bo + 11]),
            upperVia: new InstanceWriter(900),
            midVia:   new InstanceWriter(10000),
            feolV1V0: new InstanceWriter(6500),
            feolMiscBox: new InstanceWriter(1200),
            feolLogoCyl: new InstanceWriter(16),
            feolCellsN: [new InstanceWriter(700), new InstanceWriter(500), new InstanceWriter(350)],
            feolCellsF: [new InstanceWriter(700), new InstanceWriter(500), new InstanceWriter(350)],
            prevUpperBox: null,
            prevMidBox: null,
            prevFeolBox: null,
          };
        }
        return {
          ub: makeBounds(x0, y0, x1, y1),
          mb: makeBounds(x0, y0, x1, y1),
          fb: makeBounds(x0, y0, x1, y1),
          upperVia: new InstanceWriter(16),
          midVia:   new InstanceWriter(16),
          feolV1V0: new InstanceWriter(16),
          feolMiscBox: new InstanceWriter(1200),
          feolLogoCyl: new InstanceWriter(16),
          feolCellsN: [new InstanceWriter(700), new InstanceWriter(500), new InstanceWriter(350)],
          feolCellsF: [new InstanceWriter(700), new InstanceWriter(500), new InstanceWriter(350)],
          prevUpperBox: new InstanceWriter(400),
          prevMidBox:   new InstanceWriter(400),
          prevFeolBox:  new InstanceWriter(200),
        };
      });

      // 3. Populate 100% of Carved Manifold Cells + STI-Inset Fill + Non-Overlapping `codetiger.in` Gold Signature
      const m1 = st.metals[0];
      const logoMetaDiff = packMetaBits(1, 1, 13, -1, false, 0, 0);
      const logoMetaPoly = packMetaBits(2, 2, 13, -1, false, 0, 0);
      const logoMetaCont = packMetaBits(3, 4, 13, -1, false, 0, 0);
      const logoMetaM1   = packMetaBits(4, 4, 13, -1, false, 0, 0);
      const fillMeta     = packMetaBits(1, 1, 1, -1, false, 0, 0);

      for (let i = 0; i < d.cells.length; i++) {
        const [rx, ry, rw, rh, mod, cclass] = d.cells[i];
        const x0u = toUm(rx), y0u = toUm(ry), wu = toUm(rw), hu = toUm(rh);
        const umCx = x0u + wu * 0.5, umCy = y0u + hu * 0.5;
        const cx = X(umCx), cy = Y(umCy);
        const tb = tileBuilders[tileIdxOf(umCx, umCy)];
        expandBounds(tb.fb, cx, cy, wu * 0.5, hu * 0.5);

        if (cclass === 5) {
          // `GML_LOGO_*` ("codetiger.in"): strictly stacked Z tiers (0 -> diffThick -> +polyThick -> m1[0]) + rail-inset M1!
          const pw = wu * 0.94, ph = hu * 0.72;
          const zPoly0 = diffThick;
          const zCont0 = diffThick + polyThick;
          tb.feolMiscBox.push(cx, cy, 0.0, pw, ph, diffThick, colGold1, logoMetaDiff);
          tb.feolMiscBox.push(cx, cy, zPoly0, pw * 0.92, ph * 0.90, polyThick, colGold1, logoMetaPoly);
          tb.feolLogoCyl.push(cx, cy, zCont0, Math.min(pw, ph) * 0.42, Math.min(pw, ph) * 0.42, Math.max(0.01, m1[0] - zCont0), colGold2, logoMetaCont);
          tb.feolMiscBox.push(cx, cy, m1[0], pw, ph, m1[1], colGold2, logoMetaM1);
          continue;
        }

        if (cclass === 4) {
          if (wu > 0.04 * ts) {
            tb.feolMiscBox.push(cx, cy, 0.0, wu * 0.90, hu * 0.64, diffThick * 0.60, colFill, fillMeta);
          }
          continue;
        }

        const nGates = Math.round(wu / cpp);
        const bucketIdx = nGates <= 3 ? 0 : (nGates <= 6 ? 1 : 2);
        const flipped = rowMap.size > 0 ? !!rowMap.get(Math.round(y0u * 20)) : false;
        const modSafe = (mod >= 0 && mod < MODULE_META.length) ? mod : 11;
        const dstCells = flipped ? tb.feolCellsF[bucketIdx] : tb.feolCellsN[bucketIdx];
        dstCells.push(cx, cy, 0.0, wu, hu, 1.0, modColors[modSafe], packMetaBits(1, 3, 1, modSafe, false, 0, 0));
      }

      // 4. Populate Flush-Butted Vertical Tungsten Via & Contact Shafts (or ~20ms startup wire preview)
      if (solid && det) {
        const umPerQ = det.umPerQ;
        const maxLi = st.metals.length - 1;
        const viaR = st.metals[maxLi][2];
        for (let i = 0; i < det.nv; i++) {
          const fl = det.vFlag[i];
          const loIdx = fl & 7;
          if (loIdx >= maxLi) continue;
          const twoCut = ((fl >> 3) & 3) >= 1;
          const umVx = det.vX[i] * umPerQ;
          const umVy = det.vY[i] * umPerQ;
          const vx = X(umVx), vy = Y(umVy);
          const lo = st.metals[loIdx], hi = st.metals[loIdx + 1];
          const meta = packMetaBits(lo[3], hi[3], 6, -1, twoCut, loIdx, 0);

          const tb = tileBuilders[tileIdxOf(umVx, umVy)];
          if (loIdx === 0) {
            expandBounds(tb.fb, vx, vy, viaR, viaR);
            tb.feolV1V0.push(vx, vy, 0.0, 1.0, 1.0, 1.0, colVia, meta);
          } else if (loIdx <= 2) {
            expandBounds(tb.mb, vx, vy, viaR, viaR);
            tb.midVia.push(vx, vy, 0.0, 1.0, 1.0, 1.0, colVia, meta);
          } else {
            expandBounds(tb.ub, vx, vy, viaR, viaR);
            tb.upperVia.push(vx, vy, 0.0, 1.0, 1.0, 1.0, colVia, meta);
          }
        }
      } else if (d.wires) {
        const colWire = packRgbaRough(0.90, 0.72, 0.58, 0.17);
        for (let i = 0; i < d.wires.length; i++) {
          const [x1, y1, x2, y2, lidx] = d.wires[i];
          const li = Math.min(lidx, st.metals.length - 1);
          const L = st.metals[li];
          const umCx = (x1 + x2) * 0.5, umCy = (y1 + y2) * 0.5;
          const ww = L[2];
          const sx = Math.abs(x2 - x1) + ww, sy = Math.abs(y2 - y1) + ww;
          const cx = X(umCx), cy = Y(umCy);
          const tb = tileBuilders[tileIdxOf(umCx, umCy)];
          const dst = li >= 3 ? tb.prevUpperBox : (li >= 1 ? tb.prevMidBox : tb.prevFeolBox);
          const bnd = li >= 3 ? tb.ub : (li >= 1 ? tb.mb : tb.fb);
          expandBounds(bnd, cx, cy, sx * 0.5, sy * 0.5);
          dst.push(cx, cy, L[0], sx, sy, L[1], colWire, packMetaBits(L[3], L[3], li === 0 ? 5 : (6 + li), -1, false, li, 0));
        }
      }

      // 5. Upload All Static GPU Batches
      const subBatch = this._createStaticBatch(this.meshBox, subWriter);
      if (subBatch) this.substrateBatches.push(subBatch);
      const pinBatch = this._createStaticBatch(this.meshBox, pinWriter);
      if (pinBatch) this.globalUpperBatches.push(pinBatch);

      if (solid) {
        const gu = this._createStaticBatchFromBytes(this.meshBox, solid.globUpper);
        if (gu) this.globalUpperBatches.push(gu);
        const gm = this._createStaticBatchFromBytes(this.meshBox, solid.globMid);
        if (gm) this.globalMidBatches.push(gm);
      }

      const pad = 0.25 * ts;
      this.tiles = tileBuilders.map((tb, ti) => {
        const upperBatches = [
          solid ? this._createStaticBatchFromBytes(this.meshBox, solid.tileUpper[ti]) : this._createStaticBatch(this.meshBox, tb.prevUpperBox),
          this._createStaticBatch(this.meshViaShaft, tb.upperVia),
        ].filter(Boolean);

        const midBatches = [
          solid ? this._createStaticBatchFromBytes(this.meshBox, solid.tileMid[ti]) : this._createStaticBatch(this.meshBox, tb.prevMidBox),
          this._createStaticBatch(this.meshViaShaft, tb.midVia),
        ].filter(Boolean);

        const feolBatches = [
          solid ? this._createStaticBatchFromBytes(this.meshBox, solid.tileFeol[ti]) : this._createStaticBatch(this.meshBox, tb.prevFeolBox),
          this._createStaticBatch(this.meshBox, tb.feolMiscBox),
          this._createStaticBatch(this.meshLogoCyl, tb.feolLogoCyl),
          this._createStaticBatch(this.meshV1V0, tb.feolV1V0),
          this._createStaticBatch(cellsN[0], tb.feolCellsN[0]),
          this._createStaticBatch(cellsN[1], tb.feolCellsN[1]),
          this._createStaticBatch(cellsN[2], tb.feolCellsN[2]),
          this._createStaticBatch(cellsF[0], tb.feolCellsF[0]),
          this._createStaticBatch(cellsF[1], tb.feolCellsF[1]),
          this._createStaticBatch(cellsF[2], tb.feolCellsF[2]),
        ].filter(Boolean);

        return {
          ub: { x0: tb.ub.x0 - pad, y0: tb.ub.y0 - pad, x1: tb.ub.x1 + pad, y1: tb.ub.y1 + pad },
          mb: { x0: tb.mb.x0 - pad, y0: tb.mb.y0 - pad, x1: tb.mb.x1 + pad, y1: tb.mb.y1 + pad },
          fb: { x0: tb.fb.x0 - pad, y0: tb.fb.y0 - pad, x1: tb.fb.x1 + pad, y1: tb.fb.y1 + pad },
          upperBatches,
          midBatches,
          feolBatches,
        };
      });
    }

    // =========================================================================
    // PUBLIC UI CONTROLS
    // =========================================================================
    setViewMode(mode) {
      this.viewMode = mode === "stack" ? "stack" : "city";
      if (this.viewMode === "stack") {
        this.palette = 1;
        this.goalExplodeNorm = 0.55;
        this.stretchVias = 1.0;
        this.flyToPreset("stack");
      } else {
        this.palette = 0;
        this.goalExplodeNorm = 0.0;
        this.stretchVias = 1.0;
        this.flyToPreset("iso");
      }
      if (this.onSync) this.onSync();
    }

    setLayerGap(normVal) {
      this.goalExplodeNorm = Math.max(0.0, Math.min(1.0, parseFloat(normVal) || 0.0));
    }

    setPeel(slotIdx) {
      this.peelSlot = Math.max(0, Math.min(9, Math.round(slotIdx)));
    }

    setStretchVias(on) {
      this.stretchVias = on ? 1.0 : 0.0;
      if (this.goalExplodeNorm < 0.02) {
        this.goalExplodeNorm = 0.40;
      }
      if (this.onSync) this.onSync();
    }

    setFlySpeedLog(logVal) {
      const clamped = Math.max(-0.8, Math.min(1.6, parseFloat(logVal) || 0));
      this.cam.baseSpeedAsap7 = Math.pow(10, clamped);
      if (this.onSync) this.onSync();
    }

    toggleSlot(slotIdx) {
      if (slotIdx >= 0 && slotIdx < 10) {
        this.visSlots[slotIdx] = !this.visSlots[slotIdx];
        this._updateVisMask();
      }
    }

    setHighlightModule(modId) {
      this.highlightMod = modId;
    }

    setActiveModules(keys) {
      const busy = new Set(keys);
      MODULE_META.forEach((m) => {
        this.actTarget[m.id] = busy.has(m.key) ? 1 : 0;
      });
    }

    setLive(on) {
      this.live = !!on;
    }

    flyToPreset(preset, instant) {
      if (!this.chipData) return;
      const dieW = this.chipData.die.width_um;
      const ts = this.techScale();
      const { X, Y } = this._dieFrame();

      if (preset === "iso") {
        this.cam.goalPivot = [0, -dieW * 0.03, 0.45 * ts];
        this.cam.goalYaw   = 1.15;
        this.cam.goalPitch = -0.58;
        this.cam.goalDist  = dieW * 1.18;
        this.highlightMod  = -1;
      } else if (preset === "stack") {
        this.cam.goalPivot = [0, 0, 2.6 * ts];
        this.cam.goalYaw   = 1.08;
        this.cam.goalPitch = -0.26;
        this.cam.goalDist  = dieW * 1.28;
      } else if (preset === "top") {
        this.cam.goalPivot = [0, 0, 0.3 * ts];
        this.cam.goalYaw   = Math.PI * 0.5;
        this.cam.goalPitch = -1.52;
        this.cam.goalDist  = dieW * 1.22;
      } else if (preset === "side") {
        this.cam.goalPivot = [0, 0, (0.45 + this.goalExplodeNorm * 4.5) * ts];
        this.cam.goalYaw   = Math.PI * 0.5;
        this.cam.goalPitch = -0.10;
        this.cam.goalDist  = dieW * 1.05;
      } else if (preset === "logo") {
        const lc = this.stackDef().logoCenterUm;
        this.cam.goalPivot = [X(lc[0]), Y(lc[1]), 0.25 * ts];
        this.cam.goalYaw   = Math.PI * 0.5;
        this.cam.goalPitch = -0.92;
        this.cam.goalDist  = 16.5 * ts;
        this.highlightMod  = -1;
      }

      if (instant) {
        this.cam.pivot = [...this.cam.goalPivot];
        this.cam.yaw   = this.cam.goalYaw;
        this.cam.pitch = this.cam.goalPitch;
        this.cam.dist  = this.cam.goalDist;
        this.explodeNorm = this.goalExplodeNorm;
      }
    }

    flyToModule(modKey) {
      if (!this.chipData || !this.chipData.bookmarks || !this.chipData.bookmarks[modKey]) {
        this.flyToPreset("iso");
        return;
      }
      const bm = this.chipData.bookmarks[modKey];
      const { X, Y } = this._dieFrame();
      const span = Math.max(12 * this.techScale(), Math.hypot(bm.x1 - bm.x0, bm.y1 - bm.y0));
      this.cam.goalPivot = [X(bm.cx), Y(bm.cy), 0.35 * this.techScale()];
      this.cam.goalDist  = span * 0.95;
      this.cam.goalPitch = -0.68;
      this.highlightMod  = bm.id;
    }

    // =========================================================================
    // INTERACTION: TURNTABLE ORBIT, 1:1 GRAB-PAN, ZOOM-TO-CURSOR, 6-DOF WASD
    // =========================================================================
    _cursorPointAtPivotDepth(clientX, clientY) {
      const rect = this.canvas.getBoundingClientRect();
      const nx = ((clientX - rect.left) / Math.max(1, rect.width)) * 2.0 - 1.0;
      const ny = 1.0 - ((clientY - rect.top) / Math.max(1, rect.height)) * 2.0;
      const aspect = rect.width / Math.max(1, rect.height);
      const { fwd, right, up } = camBasis(this.cam.goalYaw, this.cam.goalPitch);
      const eye = eyeFromState(this.cam.goalPivot, this.cam.goalYaw, this.cam.goalPitch, this.cam.goalDist);
      const ts = this.techScale();

      const sx = nx * aspect * TAN_HALF_FOV;
      const sy = ny * TAN_HALF_FOV;
      let rx = fwd[0] + sx * right[0] + sy * up[0];
      let ry = fwd[1] + sx * right[1] + sy * up[1];
      let rz = fwd[2] + sx * right[2] + sy * up[2];
      const rlen = Math.hypot(rx, ry, rz) || 1;
      rx /= rlen; ry /= rlen; rz /= rlen;

      const planeZ = Math.max(0.02 * ts, Math.min((0.88 + this.goalExplodeNorm * 4.5) * ts, this.cam.goalPivot[2]));
      if (rz < -0.18 && eye[2] > planeZ) {
        const t = (planeZ - eye[2]) / rz;
        if (t > 0.03 * ts && t < this.cam.goalDist * 3.0) {
          return [eye[0] + rx * t, eye[1] + ry * t, planeZ];
        }
      }
      const denom = rx * fwd[0] + ry * fwd[1] + rz * fwd[2];
      const tPlane = this.cam.goalDist / Math.max(0.2, denom);
      return [eye[0] + rx * tPlane, eye[1] + ry * tPlane, Math.max(-0.15 * ts, eye[2] + rz * tPlane)];
    }

    _bindEvents() {
      let dragging = false, dragMode = "orbit", lastX = 0, lastY = 0;
      this.keys = new Set();

      if (this.sectionEl) {
        this.sectionEl.addEventListener("mouseenter", () => { this._keyboardActive = true; });
        this.sectionEl.addEventListener("mouseleave", () => {
          if (!this.sectionEl.classList.contains("is-fullscreen")) {
            this._keyboardActive = false;
            this.keys.clear();
          }
        });
      }

      document.querySelectorAll('#section-chip3d input[type="range"]').forEach((inp) => {
        inp.addEventListener("change", () => inp.blur());
        inp.addEventListener("mouseup", () => inp.blur());
      });

      const FLY_KEYS = new Set(["KeyW", "KeyA", "KeyS", "KeyD", "KeyE", "KeyQ"]);
      window.addEventListener("keydown", (e) => {
        const isFs = this.sectionEl && this.sectionEl.classList.contains("is-fullscreen");
        if (!this._keyboardActive && !isFs) return;
        if (e.target.tagName === "INPUT" && e.target.type !== "range") return;

        if (FLY_KEYS.has(e.code)) {
          e.preventDefault();
          if (document.activeElement && document.activeElement.tagName === "INPUT") {
            document.activeElement.blur();
          }
          this.keys.add(e.code);
        } else if (e.code === "ShiftLeft" || e.code === "ShiftRight" || e.code === "AltLeft" || e.code === "AltRight") {
          this.keys.add(e.code);
        } else if (e.code === "BracketLeft") {
          this.setFlySpeedLog(Math.log10(this.cam.baseSpeedAsap7) - 0.14);
        } else if (e.code === "BracketRight") {
          this.setFlySpeedLog(Math.log10(this.cam.baseSpeedAsap7) + 0.14);
        } else if (e.code === "Digit1") {
          this.setViewMode("city");
        } else if (e.code === "Digit2") {
          this.setViewMode("stack");
        }
      });

      window.addEventListener("keyup", (e) => this.keys.delete(e.code));
      window.addEventListener("blur", () => this.keys.clear());

      this.canvas.addEventListener("contextmenu", (e) => e.preventDefault());
      this.canvas.addEventListener("mousedown", (e) => {
        this._keyboardActive = true;
        if (document.activeElement && document.activeElement !== document.body) {
          document.activeElement.blur();
        }
        dragging = true;
        dragMode = (e.button === 2 || e.button === 1 || e.shiftKey) ? "pan" : "orbit";
        lastX = e.clientX;
        lastY = e.clientY;
      });

      window.addEventListener("mouseup", () => { dragging = false; });

      window.addEventListener("mousemove", (e) => {
        if (!dragging) {
          this._handleHover(e);
          return;
        }
        const dx = e.clientX - lastX, dy = e.clientY - lastY;
        lastX = e.clientX; lastY = e.clientY;
        const ts = this.techScale();

        if (dragMode === "pan") {
          const cssH = Math.max(1, this.canvas.clientHeight || 500);
          const worldPerPx = (2.0 * this.cam.goalDist * TAN_HALF_FOV) / cssH;
          const { right, up } = camBasis(this.cam.goalYaw, this.cam.goalPitch);
          this.cam.goalPivot[0] += (-dx * right[0] + dy * up[0]) * worldPerPx;
          this.cam.goalPivot[1] += (-dx * right[1] + dy * up[1]) * worldPerPx;
          this.cam.goalPivot[2] = Math.max(-0.15 * ts, this.cam.goalPivot[2] + (-dx * right[2] + dy * up[2]) * worldPerPx);
        } else {
          this.cam.goalYaw -= dx * 0.0055;
          this.cam.goalPitch = Math.max(-1.52, Math.min(0.42, this.cam.goalPitch - dy * 0.0055));
          const testEye = eyeFromState(this.cam.goalPivot, this.cam.goalYaw, this.cam.goalPitch, this.cam.goalDist);
          const minEyeZ = -0.10 * ts;
          if (testEye[2] < minEyeZ && this.cam.goalDist > 0.04 * ts) {
            const maxSp = (this.cam.goalPivot[2] - minEyeZ) / this.cam.goalDist;
            if (maxSp <= 0.99) {
              this.cam.goalPitch = Math.min(this.cam.goalPitch, Math.asin(Math.max(-0.99, maxSp)));
            }
          }
        }
      });

      this.canvas.addEventListener("dblclick", (e) => {
        const ts = this.techScale();
        const hitPt = this._cursorPointAtPivotDepth(e.clientX, e.clientY);
        this.cam.goalPivot = [hitPt[0], hitPt[1], Math.max(0.02 * ts, hitPt[2])];
        this.cam.goalDist = Math.max(0.16 * ts, this.cam.goalDist * 0.45);
      });

      this.canvas.addEventListener(
        "wheel",
        (e) => {
          e.preventDefault();
          this._keyboardActive = true;
          const ts = this.techScale();
          const dieMax = (this.chipData ? this.chipData.die.width_um : 120) * 2.2;

          if (!e.ctrlKey && Math.abs(e.deltaX) > Math.abs(e.deltaY) * 0.8 && Math.abs(e.deltaX) > 1.5) {
            const cssH = Math.max(1, this.canvas.clientHeight || 500);
            const worldPerPx = (2.0 * this.cam.goalDist * TAN_HALF_FOV) / cssH;
            const { right, up } = camBasis(this.cam.goalYaw, this.cam.goalPitch);
            this.cam.goalPivot[0] += (e.deltaX * right[0] - e.deltaY * up[0]) * worldPerPx;
            this.cam.goalPivot[1] += (e.deltaX * right[1] - e.deltaY * up[1]) * worldPerPx;
            return;
          }

          const speedScale = Math.pow(this.cam.baseSpeedAsap7 / 6.0, 0.52);
          const rawStep = Math.min(0.34, Math.max(0.03, Math.abs(e.deltaY) * 0.0018 * speedScale));
          const factor = e.deltaY > 0 ? (1.0 + rawStep) : (1.0 / (1.0 + rawStep));
          const newDist = Math.max(0.055 * ts, Math.min(dieMax, this.cam.goalDist * factor));
          const ratio = newDist / this.cam.goalDist;

          const cursorPt = this._cursorPointAtPivotDepth(e.clientX, e.clientY);
          this.cam.goalPivot[0] = cursorPt[0] + (this.cam.goalPivot[0] - cursorPt[0]) * ratio;
          this.cam.goalPivot[1] = cursorPt[1] + (this.cam.goalPivot[1] - cursorPt[1]) * ratio;
          this.cam.goalPivot[2] = Math.max(-0.08 * ts, cursorPt[2] + (this.cam.goalPivot[2] - cursorPt[2]) * ratio);
          this.cam.goalDist = newDist;
        },
        { passive: false }
      );
    }

    _handleHover(e) {
      if (!this.chipData || !this.onHover) return;
      const rect = this.canvas.getBoundingClientRect();
      if (e.clientX < rect.left || e.clientX > rect.right || e.clientY < rect.top || e.clientY > rect.bottom) return;

      const hit = this._cursorPointAtPivotDepth(e.clientX, e.clientY);
      const { ox, oy, w, h } = this._dieFrame();
      const umX = Math.max(0, Math.min(w, hit[0] + ox));
      const umY = Math.max(0, Math.min(h, hit[1] + oy));

      const lc = this.stackDef().logoCenterUm;
      const ts = this.techScale();
      const isLogo = Math.abs(umX - lc[0]) < 9.5 * ts && Math.abs(umY - lc[1]) < 1.3 * ts;

      let bestBm = null, bestScore = 1e18;
      const bms = this.chipData.bookmarks || {};
      for (const k of Object.keys(bms)) {
        const b = bms[k];
        const inside = umX >= b.x0 && umX <= b.x1 && umY >= b.y0 && umY <= b.y1;
        const d2 = (umX - b.cx) ** 2 + (umY - b.cy) ** 2;
        const score = inside ? d2 * 0.15 : d2;
        if (score < bestScore) {
          bestScore = score;
          bestBm = b;
        }
      }
      this.onHover({
        x_um: umX.toFixed(1),
        y_um: umY.toFixed(1),
        z_um: Math.max(0, this.cam.pos[2]).toFixed(2),
        isLogo,
        module: bestBm,
      });
    }

    _easeActivity(dt) {
      const rise = 1 - Math.exp(-dt / 0.04);
      const fade = 1 - Math.exp(-dt / 0.30);
      for (let i = 0; i < this.actLevel.length; i++) {
        const t = this.actTarget[i], l = this.actLevel[i];
        this.actLevel[i] = Math.abs(t - l) < 1e-4 ? t : (l + (t - l) * (t > l ? rise : fade));
      }
    }

    _updateCallouts(vp, cssW, cssH) {
      if (!this.calloutSvg) return;
      if (this.explodeNorm < 0.22 || !this.chipData) {
        if (this.calloutSvg.innerHTML !== "") this.calloutSvg.innerHTML = "";
        return;
      }
      const st = this.stackDef();
      const gapUm = this.explodeNorm * st.techScale;
      const anchorX = this.chipData.die.width_um * 0.48;
      const anchorY = -this.chipData.die.height_um * 0.40;

      let html = "";
      for (let i = 0; i < st.groups.length; i++) {
        const g = st.groups[i];
        if (!this.visSlots[g.slot] || g.slot > this.peelSlot) continue;
        const wz = g.zRef + g.slot * gapUm;
        const cx = vp[0] * anchorX + vp[4] * anchorY + vp[8] * wz + vp[12];
        const cy = vp[1] * anchorX + vp[5] * anchorY + vp[9] * wz + vp[13];
        const cw = vp[3] * anchorX + vp[7] * anchorY + vp[11] * wz + vp[15];
        if (cw <= 0.1) continue;
        const sx = (cx / cw * 0.5 + 0.5) * cssW;
        const sy = (0.5 - cy / cw * 0.5) * cssH;
        if (sx < 24 || sx > cssW - 190 || sy < 44 || sy > cssH - 48) continue;

        const lx = Math.min(cssW - 188, sx + 34);
        html += `
          <circle cx="${sx.toFixed(1)}" cy="${sy.toFixed(1)}" r="3" fill="${g.color}"/>
          <polyline points="${sx.toFixed(1)},${sy.toFixed(1)} ${(sx + 16).toFixed(1)},${(sy - 6).toFixed(1)} ${lx.toFixed(1)},${(sy - 6).toFixed(1)}"
            fill="none" stroke="${g.color}" stroke-width="1.25" stroke-opacity="0.88"/>
          <rect x="${(lx + 3).toFixed(1)}" y="${(sy - 18).toFixed(1)}" width="176" height="24" rx="4.5"
            fill="rgba(10,13,20,0.88)" stroke="${g.color}" stroke-opacity="0.48"/>
          <text x="${(lx + 9).toFixed(1)}" y="${(sy - 7).toFixed(1)}" fill="${g.color}" font-family="monospace" font-size="9.5" font-weight="700">${g.name}</text>
          <text x="${(lx + 9).toFixed(1)}" y="${(sy + 2.5).toFixed(1)}" fill="#a9abb4" font-family="sans-serif" font-size="8">${g.desc}</text>
        `;
      }
      this.calloutSvg.innerHTML = html;
    }

    _drawCompass() {
      const c = document.getElementById("chip3d-compass");
      if (!c) return;
      const ctx = c.getContext("2d");
      const w = c.width, h = c.height;
      const cx = w * 0.5, cy = h * 0.5, rad = w * 0.36;
      ctx.clearRect(0, 0, w, h);

      ctx.fillStyle = "rgba(8, 13, 24, 0.84)";
      ctx.beginPath();
      ctx.arc(cx, cy, w * 0.46, 0, Math.PI * 2);
      ctx.fill();
      ctx.strokeStyle = "rgba(148, 163, 184, 0.25)";
      ctx.lineWidth = 1;
      ctx.stroke();

      const { right, up } = camBasis(this.cam.yaw, this.cam.pitch);
      const axes = [
        { label: "E", x: right[0], y: -up[0], color: "#8ab4f8" },
        { label: "N", x: right[1], y: -up[1], color: "#81c995" },
        { label: "Z", x: right[2], y: -up[2], color: "#fdd663" },
      ];

      ctx.font = "700 9px 'JetBrains Mono', monospace";
      ctx.textAlign = "center";
      ctx.textBaseline = "middle";
      for (const ax of axes) {
        const ex = cx + ax.x * rad, ey = cy + ax.y * rad;
        ctx.strokeStyle = ax.color;
        ctx.lineWidth = 2;
        ctx.beginPath();
        ctx.moveTo(cx, cy);
        ctx.lineTo(ex, ey);
        ctx.stroke();
        ctx.fillStyle = ax.color;
        ctx.fillText(ax.label, cx + ax.x * (rad + 8), cy + ax.y * (rad + 8));
      }
    }

    _startLoop() {
      const render = (now) => {
        const dt = this._lastNow ? Math.min(0.05, (now - this._lastNow) * 0.001) : 0.016;
        this._lastNow = now;
        this._easeActivity(dt);
        this._drawFrame(dt);
        requestAnimationFrame(render);
      };
      requestAnimationFrame(render);
    }

    _setCommonUniforms(gl, u, ts) {
      gl.uniform4fv(u.metals, this.metalsUniform);
      gl.uniform3fv(u.v0Geom, this.v0Uniform);
      gl.uniform1f(u.explode, this.explodeNorm);
      gl.uniform1f(u.tech, ts);
      gl.uniform1f(u.peel, this.peelSlot);
      gl.uniform1f(u.stretch, this.stretchVias);
      gl.uniform1i(u.visMask, this.visMask);
    }

    _drawBatchList(gl, list) {
      for (let i = 0; i < list.length; i++) {
        const b = list[i];
        gl.bindVertexArray(b.vao);
        gl.drawElementsInstanced(gl.TRIANGLES, b.indexCount, gl.UNSIGNED_SHORT, 0, b.count);
      }
    }

    _drawFrame(dt) {
      const gl = this.gl;
      if (!gl || !this.chipData) return;

      const st = this.stackDef();
      const ts = st.techScale;

      // 6-DOF Keyboard Free-Flight Movement (WASD + E/Q)
      if (this.keys.size > 0) {
        const { fwd, right } = camBasis(this.cam.goalYaw, this.cam.goalPitch);
        let mult = 1.0;
        if (this.keys.has("ShiftLeft") || this.keys.has("ShiftRight")) mult = 3.0;
        if (this.keys.has("AltLeft") || this.keys.has("AltRight")) mult = 0.2;
        const spd = this.flySpeedUmPerSec() * mult * dt;

        if (this.keys.has("KeyW")) {
          this.cam.goalPivot[0] += fwd[0] * spd;
          this.cam.goalPivot[1] += fwd[1] * spd;
          this.cam.goalPivot[2] = Math.max(-0.15 * ts, this.cam.goalPivot[2] + fwd[2] * spd);
        }
        if (this.keys.has("KeyS")) {
          this.cam.goalPivot[0] -= fwd[0] * spd;
          this.cam.goalPivot[1] -= fwd[1] * spd;
          this.cam.goalPivot[2] = Math.max(-0.15 * ts, this.cam.goalPivot[2] - fwd[2] * spd);
        }
        if (this.keys.has("KeyD")) {
          this.cam.goalPivot[0] += right[0] * spd;
          this.cam.goalPivot[1] += right[1] * spd;
        }
        if (this.keys.has("KeyA")) {
          this.cam.goalPivot[0] -= right[0] * spd;
          this.cam.goalPivot[1] -= right[1] * spd;
        }
        if (this.keys.has("KeyE")) this.cam.goalPivot[2] += spd;
        if (this.keys.has("KeyQ")) this.cam.goalPivot[2] = Math.max(-0.15 * ts, this.cam.goalPivot[2] - spd);
      }

      // Smooth damping with clean settle-snap so stationary G-Buffer + SSAO cache hits 100%!
      const damp = 1.0 - Math.exp(-dt * 15.0);
      const snapStep = (cur, goal, eps) => (Math.abs(goal - cur) <= eps ? goal : cur + (goal - cur) * damp);
      for (let i = 0; i < 3; i++) {
        this.cam.pivot[i] = snapStep(this.cam.pivot[i], this.cam.goalPivot[i], 1e-5 * ts);
      }
      this.cam.yaw     = snapStep(this.cam.yaw,     this.cam.goalYaw,     1e-6);
      this.cam.pitch   = snapStep(this.cam.pitch,   this.cam.goalPitch,   1e-6);
      this.cam.dist    = snapStep(this.cam.dist,    this.cam.goalDist,    1e-5 * ts);
      this.explodeNorm = snapStep(this.explodeNorm, this.goalExplodeNorm, 1e-5);

      this.cam.pos = eyeFromState(this.cam.pivot, this.cam.yaw, this.cam.pitch, this.cam.dist);
      if (this.cam.pos[2] < -0.12 * ts) this.cam.pos[2] = -0.12 * ts;

      const rawDpr = window.devicePixelRatio || 1;
      const dpr = Math.min(2, Math.max(1.5, rawDpr));
      const cssW = this.canvas.clientWidth;
      const cssH = this.canvas.clientHeight;
      const w = Math.floor(cssW * dpr);
      const h = Math.floor(cssH * dpr);
      if (w <= 0 || h <= 0) return;
      if (this.canvas.width !== w || this.canvas.height !== h) {
        this.canvas.width = w;
        this.canvas.height = h;
      }
      this._ensureRenderTargets(w, h, cssW, cssH);

      // Compute exact active stack Z bounds + tight view-space [near, far] for >100× depth precision
      const gapUm = this.explodeNorm * ts;
      const topM = st.metals[st.metals.length - 1];
      const upperOn = this.peelSlot >= 7 && (this.visMask & ((1 << 7) | (1 << 8) | (1 << 9))) !== 0;
      const midOn   = this.peelSlot >= 5 && (this.visMask & ((1 << 5) | (1 << 6) | (1 << 7))) !== 0;
      const feolOn  = this.peelSlot >= 1 && (this.visMask & ((1 << 1) | (1 << 2) | (1 << 3) | (1 << 4) | (1 << 5))) !== 0;
      const subOn   = (this.visMask & 1) !== 0;

      const upperZ0 = st.metals[3][0] + 7 * gapUm;
      const upperZ1 = topM[0] + topM[1] + 9 * gapUm + 0.04 * ts;
      const midZ0   = st.metals[1][0] + 5 * gapUm;
      const midZ1   = st.metals[3][0] + st.metals[3][1] + 7 * gapUm + 0.04 * ts;
      const feolZ0  = -0.01 * ts;
      const feolZ1  = st.metals[1][0] + st.metals[1][1] + 5 * gapUm + 0.06 * ts;

      const view = mat4LookAt(this.cam.pos, this.cam.pivot, [0, 0, 1]);
      const [nearPlane, farPlane] = computeTightNearFar(
        view,
        this.chipData.die.width_um * 0.56 + 2.0 * ts,
        this.chipData.die.height_um * 0.56 + 2.0 * ts,
        -0.40 * ts,
        upperZ1 + 0.5 * ts,
        ts
      );
      const proj = mat4Persp(FOV_RAD, w / Math.max(1, h), nearPlane, farPlane);
      const vp = mat4Mul(proj, view);
      const invVP = mat4Invert(vp);
      const projInfo = [proj[0], proj[5], proj[10], proj[14]];

      // Camera-Tracking Dynamic Shadow Frustum
      const lightDir = [0.46, -0.56, 0.69];
      const dieSpan = this.chipData.die.width_um * 0.78 + this.explodeNorm * ts * 5.0;
      const lightSpan = Math.max(2.0 * ts, Math.min(dieSpan, this.cam.dist * 0.92 + this.explodeNorm * ts * 4.0));
      const snap = (2.0 * lightSpan) / this.SHADOW_RES;
      const lx0 = Math.round(this.cam.pivot[0] / snap) * snap;
      const ly0 = Math.round(this.cam.pivot[1] / snap) * snap;
      const lz0 = (0.45 + 4.5 * this.explodeNorm) * ts;
      const lDist = lightSpan * 2.2 + 12.0 * ts;
      const lightEye = [lx0 + lightDir[0] * lDist, ly0 + lightDir[1] * lDist, lz0 + lightDir[2] * lDist];
      const lightView = mat4LookAt(lightEye, [lx0, ly0, lz0], [0, 0, 1]);
      const lightProj = mat4Ortho(-lightSpan, lightSpan, -lightSpan, lightSpan, 0.5 * ts, lDist * 2.2);
      const lightVP = mat4Mul(lightProj, lightView);

      // =======================================================================
      // PASS 1: DIRECTIONAL SHADOW MAP (GL_CCW Backface Culled + Cached)
      // =======================================================================
      const shKey = `${this._sceneGen}_${lx0.toFixed(4)}_${ly0.toFixed(4)}_${lightSpan.toFixed(4)}_${this.explodeNorm.toFixed(5)}_${this.peelSlot}_${this.stretchVias}_${this.visMask}`;
      if (shKey !== this._shadowKey) {
        this._shadowKey = shKey;
        const lightPlanes = extractFrustumPlanes(lightVP);
        const macroShadowSkipFeol = lightSpan > 35.0 * ts && this.explodeNorm < 0.02 && this.peelSlot >= 5;

        gl.bindFramebuffer(gl.FRAMEBUFFER, this.shadowFbo);
        gl.viewport(0, 0, this.SHADOW_RES, this.SHADOW_RES);
        gl.clear(gl.DEPTH_BUFFER_BIT);
        gl.enable(gl.DEPTH_TEST);
        gl.enable(gl.CULL_FACE);
        gl.cullFace(gl.BACK);
        gl.disable(gl.BLEND);
        gl.useProgram(this.shadowProg);
        gl.uniformMatrix4fv(this.uSh.lightVP, false, lightVP);
        this._setCommonUniforms(gl, this.uSh, ts);

        this._drawBatchList(gl, this.globalUpperBatches);
        this._drawBatchList(gl, this.globalMidBatches);
        for (let i = 0; i < this.tiles.length; i++) {
          const t = this.tiles[i];
          if (upperOn && t.upperBatches.length > 0 && aabbIntersectsFrustum(lightPlanes, t.ub.x0, t.ub.y0, upperZ0, t.ub.x1, t.ub.y1, upperZ1)) {
            this._drawBatchList(gl, t.upperBatches);
          }
          if (midOn && t.midBatches.length > 0 && aabbIntersectsFrustum(lightPlanes, t.mb.x0, t.mb.y0, midZ0, t.mb.x1, t.mb.y1, midZ1)) {
            this._drawBatchList(gl, t.midBatches);
          }
          if (feolOn && !macroShadowSkipFeol && t.feolBatches.length > 0 && aabbIntersectsFrustum(lightPlanes, t.fb.x0, t.fb.y0, feolZ0, t.fb.x1, t.fb.y1, feolZ1)) {
            this._drawBatchList(gl, t.feolBatches);
          }
        }
      }

      // =======================================================================
      // PASS 2 + 3 + 4: SINGLE-PASS MRT G-BUFFER + SSAO + SEPARABLE BLUR
      // 100% Skipped (0.00 ms) whenever camera & layer stack are stationary!
      // =======================================================================
      const gbKey = `${this._sceneGen}_${w}_${h}_${this.cam.pos[0].toFixed(5)}_${this.cam.pos[1].toFixed(5)}_${this.cam.pos[2].toFixed(5)}_${this.cam.yaw.toFixed(6)}_${this.cam.pitch.toFixed(6)}_${this.explodeNorm.toFixed(5)}_${this.peelSlot}_${this.stretchVias}_${this.visMask}`;
      if (gbKey !== this._gbufKey) {
        this._gbufKey = gbKey;
        const camPlanes = extractFrustumPlanes(vp);

        // PASS 2: Single-Pass MRT G-Buffer (Top-to-Bottom Early-Z + Hardware Backface Culling)
        gl.bindFramebuffer(gl.FRAMEBUFFER, this.gbufFbo);
        gl.viewport(0, 0, w, h);
        gl.enable(gl.DEPTH_TEST);
        gl.enable(gl.CULL_FACE);
        gl.cullFace(gl.BACK);
        gl.disable(gl.BLEND);
        gl.clearColor(0.5, 0.5, 1.0, 0.0);
        gl.clear(gl.COLOR_BUFFER_BIT | gl.DEPTH_BUFFER_BIT);

        gl.useProgram(this.gbufProg);
        gl.uniformMatrix4fv(this.uGb.vp, false, vp);
        this._setCommonUniforms(gl, this.uGb, ts);

        this._drawBatchList(gl, this.globalUpperBatches);
        for (let i = 0; i < this.tiles.length; i++) {
          const t = this.tiles[i];
          if (upperOn && t.upperBatches.length > 0 && aabbIntersectsFrustum(camPlanes, t.ub.x0, t.ub.y0, upperZ0, t.ub.x1, t.ub.y1, upperZ1)) {
            this._drawBatchList(gl, t.upperBatches);
          }
        }

        this._drawBatchList(gl, this.globalMidBatches);
        for (let i = 0; i < this.tiles.length; i++) {
          const t = this.tiles[i];
          if (midOn && t.midBatches.length > 0 && aabbIntersectsFrustum(camPlanes, t.mb.x0, t.mb.y0, midZ0, t.mb.x1, t.mb.y1, midZ1)) {
            this._drawBatchList(gl, t.midBatches);
          }
        }

        for (let i = 0; i < this.tiles.length; i++) {
          const t = this.tiles[i];
          if (feolOn && t.feolBatches.length > 0 && aabbIntersectsFrustum(camPlanes, t.fb.x0, t.fb.y0, feolZ0, t.fb.x1, t.fb.y1, feolZ1)) {
            this._drawBatchList(gl, t.feolBatches);
          }
        }

        if (subOn) {
          this._drawBatchList(gl, this.substrateBatches);
        }

        // PASS 3: Fixed 1.0 32-Sample Hemisphere SSAO
        gl.disable(gl.CULL_FACE);
        gl.disable(gl.DEPTH_TEST);
        gl.bindFramebuffer(gl.FRAMEBUFFER, this.ssaoFbo);
        gl.viewport(0, 0, this.aoW, this.aoH);
        gl.useProgram(this.ssaoProg);
        const viewRot = new Float32Array([
          view[0], view[1], view[2],
          view[4], view[5], view[6],
          view[8], view[9], view[10],
        ]);
        gl.uniformMatrix3fv(this.uAo.viewRot, false, viewRot);
        gl.uniformMatrix4fv(this.uAo.proj, false, proj);
        gl.uniform4fv(this.uAo.projInfo, projInfo);
        gl.uniform2f(this.uAo.screenSize, this.aoW, this.aoH);
        gl.uniform1f(this.uAo.tech, ts);
        gl.activeTexture(gl.TEXTURE0);
        gl.bindTexture(gl.TEXTURE_2D, this.gbufNormalTex);
        gl.uniform1i(this.uAo.normalTex, 0);
        gl.activeTexture(gl.TEXTURE1);
        gl.bindTexture(gl.TEXTURE_2D, this.gbufDepthTex);
        gl.uniform1i(this.uAo.depthTex, 1);
        gl.activeTexture(gl.TEXTURE2);
        gl.bindTexture(gl.TEXTURE_2D, this.noiseTex);
        gl.uniform1i(this.uAo.noiseTex, 2);
        gl.bindVertexArray(this.quadVao);
        gl.drawArrays(gl.TRIANGLES, 0, 3);

        // PASS 4a & 4b: Separable 5+5 Cross-Bilateral Depth + Normal Edge-Preserving SSAO Blur
        gl.useProgram(this.ssaoBlurProg);
        gl.uniform4fv(this.uBlur.projInfo, projInfo);
        gl.activeTexture(gl.TEXTURE1);
        gl.bindTexture(gl.TEXTURE_2D, this.gbufNormalTex);
        gl.uniform1i(this.uBlur.normalTex, 1);
        gl.activeTexture(gl.TEXTURE2);
        gl.bindTexture(gl.TEXTURE_2D, this.gbufDepthTex);
        gl.uniform1i(this.uBlur.depthTex, 2);

        gl.bindFramebuffer(gl.FRAMEBUFFER, this.ssaoTmpFbo);
        gl.uniform2f(this.uBlur.stepDir, 1.0 / this.aoW, 0.0);
        gl.activeTexture(gl.TEXTURE0);
        gl.bindTexture(gl.TEXTURE_2D, this.ssaoRawTex);
        gl.uniform1i(this.uBlur.aoIn, 0);
        gl.drawArrays(gl.TRIANGLES, 0, 3);

        gl.bindFramebuffer(gl.FRAMEBUFFER, this.ssaoBlurFbo);
        gl.uniform2f(this.uBlur.stepDir, 0.0, 1.0 / this.aoH);
        gl.activeTexture(gl.TEXTURE0);
        gl.bindTexture(gl.TEXTURE_2D, this.ssaoTmpTex);
        gl.uniform1i(this.uBlur.aoIn, 0);
        gl.drawArrays(gl.TRIANGLES, 0, 3);
      }

      // =======================================================================
      // PASS 5: ZERO-OVERDRAW FULLSCREEN DEFERRED METALLIC PBR -> FXAA RESOLVE
      // =======================================================================
      gl.disable(gl.DEPTH_TEST);
      gl.disable(gl.CULL_FACE);
      gl.bindVertexArray(this.quadVao);

      gl.bindFramebuffer(gl.FRAMEBUFFER, this.litFbo);
      gl.viewport(0, 0, w, h);
      gl.useProgram(this.pbrProg);
      gl.uniformMatrix4fv(this.uPbr.invVP, false, invVP);
      gl.uniformMatrix4fv(this.uPbr.lightVP, false, lightVP);
      gl.uniform3fv(this.uPbr.camPos, this.cam.pos);
      gl.uniform3fv(this.uPbr.lightDir, lightDir);
      gl.uniform1i(this.uPbr.palette, this.palette);
      gl.uniform1f(this.uPbr.explode, this.explodeNorm);
      gl.uniform1f(this.uPbr.tech, ts);
      gl.uniform1f(this.uPbr.highlightMod, this.highlightMod);
      gl.uniform1f(this.uPbr.live, this.live ? 1.0 : 0.0);
      gl.uniform1fv(this.uPbr.act, this.actLevel);

      gl.activeTexture(gl.TEXTURE0);
      gl.bindTexture(gl.TEXTURE_2D, this.gbufNormalTex);
      gl.uniform1i(this.uPbr.normalTex, 0);
      gl.activeTexture(gl.TEXTURE1);
      gl.bindTexture(gl.TEXTURE_2D, this.gbufTintTex);
      gl.uniform1i(this.uPbr.tintTex, 1);
      gl.activeTexture(gl.TEXTURE2);
      gl.bindTexture(gl.TEXTURE_2D, this.gbufMetaTex);
      gl.uniform1i(this.uPbr.metaTex, 2);
      gl.activeTexture(gl.TEXTURE3);
      gl.bindTexture(gl.TEXTURE_2D, this.gbufDepthTex);
      gl.uniform1i(this.uPbr.depthTex, 3);
      gl.activeTexture(gl.TEXTURE4);
      gl.bindTexture(gl.TEXTURE_2D, this.shadowTex);
      gl.uniform1i(this.uPbr.shadowMap, 4);
      gl.activeTexture(gl.TEXTURE5);
      gl.bindTexture(gl.TEXTURE_2D, this.ssaoBlurTex);
      gl.uniform1i(this.uPbr.ssaoMap, 5);
      gl.drawArrays(gl.TRIANGLES, 0, 3);

      // PASS 6: Sub-Pixel Silhouette FXAA Resolve to Screen
      gl.bindFramebuffer(gl.FRAMEBUFFER, null);
      gl.viewport(0, 0, w, h);
      gl.useProgram(this.fxaaProg);
      gl.uniform2f(this.uFxaa.invRes, 1.0 / w, 1.0 / h);
      gl.activeTexture(gl.TEXTURE0);
      gl.bindTexture(gl.TEXTURE_2D, this.litTex);
      gl.uniform1i(this.uFxaa.litTex, 0);
      gl.drawArrays(gl.TRIANGLES, 0, 3);
      gl.bindVertexArray(null);

      this._updateCallouts(vp, cssW, cssH);
      this._drawCompass();
    }
  }

  window.GemmletChip3D = {
    Chip3DRenderer,
    MODULE_META,
    PLATFORM_STACKS,
  };
})();
