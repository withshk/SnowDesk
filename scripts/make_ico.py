#!/usr/bin/env python3
"""Packages PNG images (16, 32, 48, 64, 128, 256) into a multi-size Windows .ico file."""
import struct
import sys

def build_ico(png_paths, out_path):
    entries = []
    for path in png_paths:
        with open(path, "rb") as f:
            data = f.read()
        # Parse PNG IHDR width & height (bytes 16..24)
        w, h = struct.unpack(">II", data[16:24])
        entries.append((w, h, data))

    count = len(entries)
    header = struct.pack("<HHH", 0, 1, count)  # reserved=0, type=1 (ICO), count
    offset = 6 + 16 * count
    directory = bytearray()
    payload = bytearray()

    for w, h, data in entries:
        bw = 0 if w >= 256 else w
        bh = 0 if h >= 256 else h
        directory += struct.pack("<BBBBHHII", bw, bh, 0, 0, 1, 32, len(data), offset)
        payload += data
        offset += len(data)

    with open(out_path, "wb") as f:
        f.write(header)
        f.write(directory)
        f.write(payload)

if __name__ == "__main__":
    if len(sys.argv) < 3:
        print("Usage: make_ico.py <out.ico> <png1> [png2 ...]")
        sys.exit(1)
    build_ico(sys.argv[2:], sys.argv[1])
    print(f"Created {sys.argv[1]}")
