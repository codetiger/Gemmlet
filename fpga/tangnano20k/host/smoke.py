# SPDX-FileCopyrightText: 2026 Harishankar Narayanan
# SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
"""Phase 0 of the Tang Nano 20K bring-up: the UART link through the BL616 bridge, against the
echo design (fpga/tangnano20k/rtl/gmlb_smoke.sv; load it with board.py load smoke).

    python3 fpga/tangnano20k/host/smoke.py                 # find the port, then echo 1 MiB of random bytes
    python3 fpga/tangnano20k/host/smoke.py --bytes 4096 --port /dev/cu.usbserial-XXXX1

Sends seeded random bytes in chunks, reads each chunk back and compares. Exit status 0 only if every byte came back unchanged.
"""
import argparse
import glob
import random
import sys
import time

import serial



def probe(port, baud):
    """True if `port` echoes a short pattern (the BL616's UART interface)."""
    try:
        with serial.Serial(port, baud, timeout=0.3) as s:
            s.reset_input_buffer()
            s.write(b"\x55\xaa\x0f\xf0")
            return s.read(4) == b"\x55\xaa\x0f\xf0"
    except serial.SerialException:
        return False


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--port", help="serial device (default: probe /dev/cu.usbserial-*)")
    ap.add_argument("--baud", type=int, default=115_200)
    ap.add_argument("--bytes", type=int, default=1 << 20)
    ap.add_argument("--seed", type=int, default=1)
    ap.add_argument("--chunk", type=int, default=1024,
                    help="bytes written before reading them back (the FPGA sends 0.16%% faster than it "
                         "receives, so its 16-entry FIFO never fills; LED4 and the check would show it)")
    a = ap.parse_args()
    ports = [a.port] if a.port else sorted(glob.glob("/dev/cu.usbserial-*"))
    port = next((p for p in ports if probe(p, a.baud)), None)
    if port is None:
        sys.exit(f"[smoke] no port echoed at {a.baud} baud (tried {', '.join(ports) or 'none'})")
    print(f"[smoke] echo on {port} at {a.baud} baud")
    rng = random.Random(a.seed)
    data = bytes(rng.getrandbits(8) for _ in range(a.bytes))
    bad, first = 0, None
    t0 = time.time()
    with serial.Serial(port, a.baud, timeout=2) as s:
        s.reset_input_buffer()
        for i in range(0, len(data), a.chunk):
            out = data[i:i + a.chunk]
            s.write(out)
            back = s.read(len(out))
            if back != out:
                diff = sum(x != y for x, y in zip(back, out)) + abs(len(out) - len(back))
                bad += diff
                if first is None:
                    first = i
            if i and i % (128 * 1024) < a.chunk:
                print(f"[smoke]   {i // 1024} KiB, {bad} bad", flush=True)
    dt = time.time() - t0
    print(f"[smoke] {len(data)} bytes in {dt:.1f} s ({len(data) / dt / 1024:.1f} KiB/s round trip), "
          f"{bad} bad" + (f", first at byte {first}" if first is not None else ""))
    sys.exit(1 if bad else 0)


if __name__ == "__main__":
    main()
