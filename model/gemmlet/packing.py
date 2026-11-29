# SPDX-FileCopyrightText: 2026 Harishankar Narayanan
# SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
"""Host-side packing (spec section 5.3), for a T x T tile (T = 8 in the spec).

A -> column panels: T rows (T/2 for a final panel with <= T/2 rows left) x Kp, k-major.
B -> row panels:    Kp x T columns (T/2 for a final panel with <= T/2 cols left), k-major.
Kp = K rounded up to a multiple of 8 (the deepest shape, T/2 x T/2 x 4, covers 8 k steps per
instruction, for every T). All padding is zero.
With 4-bit B (MODE[11], pack_b4) each k row of a B panel holds two columns per byte, the even
column in the low nibble, so a panel is half the bytes and keeps the int8 element order.
"""
import numpy as np


def kp(k: int, depth: int = 1) -> int:
    """K padded to whole instructions: 8 k steps (x the k-depth D, a model study; Params.k_depth)."""
    step = 8 * depth
    return -(-k // step) * step


def panel_width(left: int, t: int = 8, arity: bool = True) -> int:
    """Width of the panel that holds the last `left` rows (columns): T/2 for a half tile, else T.
    Without the variable-arity scheme (Params.arity = False, a study) every panel is T wide."""
    return t // 2 if arity and left <= t // 2 else t


def auto_shape(rows_left: int, cols_left: int, t: int = 8):
    """(r, c, d) with r*c*d = t*t: full or half rows/cols, reduction depth 1, 2 or 4."""
    r, c = panel_width(rows_left, t), panel_width(cols_left, t)
    return r, c, t * t // (r * c)


def _as_u8(x: np.ndarray) -> np.ndarray:
    if x.dtype not in (np.int8, np.uint8):
        raise ValueError(f"unsupported operand dtype: {x.dtype}")
    return x.view(np.uint8)


def pack_a(a: np.ndarray, kpad: int, t: int = 8, arity: bool = True) -> np.ndarray:
    m, k = a.shape
    a = _as_u8(a)
    if m == 0 or kpad == 0:
        return np.zeros(0, np.uint8)
    panels = []
    for ti in range(-(-m // t)):
        rows = a[t * ti:t * ti + t]
        w = panel_width(m - t * ti, t, arity)
        p = np.zeros((kpad, w), np.uint8)
        p[:k, :rows.shape[0]] = rows.T
        panels.append(p.reshape(-1))
    return np.concatenate(panels)


def pack_b(b: np.ndarray, kpad: int, t: int = 8, arity: bool = True) -> np.ndarray:
    k, n = b.shape
    b = _as_u8(b)
    if n == 0 or kpad == 0:
        return np.zeros(0, np.uint8)
    panels = []
    for tj in range(-(-n // t)):
        cols = b[:, t * tj:t * tj + t]
        w = panel_width(n - t * tj, t, arity)
        p = np.zeros((kpad, w), np.uint8)
        p[:k, :cols.shape[1]] = cols
        panels.append(p.reshape(-1))
    return np.concatenate(panels)


def pack_b4(b: np.ndarray, kpad: int, t: int = 8, arity: bool = True) -> np.ndarray:
    """B as 4-bit values (int4 in [-8, 7] as int8, or uint4 in [0, 15] as uint8): the int8 panels
    with each pair of columns in one byte, the even column in the low nibble."""
    if b.dtype == np.int8:
        if b.size and (b.min() < -8 or b.max() > 7):
            raise ValueError("int4 B must be in [-8, 7]")
    elif b.dtype == np.uint8:
        if b.size and b.max() > 15:
            raise ValueError("uint4 B must be in [0, 15]")
    p = pack_b(b, kpad, t, arity)
    return (p[0::2] & 0xF) | ((p[1::2] & 0xF) << 4)


def unpack4(raw: np.ndarray, signed: bool) -> np.ndarray:
    """The core's B unpack (MODE[11]): each byte -> low nibble, high nibble, as int8 bit patterns
    (sign-extended when signed), so the 9-bit operand extension sees an int8 or uint8 value."""
    nib = np.empty(2 * len(raw), np.uint8)
    nib[0::2], nib[1::2] = raw & 0xF, raw >> 4
    if signed:
        nib = np.where(nib & 0x8, nib | 0xF0, nib).astype(np.uint8)
    return nib
